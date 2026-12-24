#Requires -Version 7.1

<#
.SYNOPSIS
Starts the dashboard against the recorded arrays in tests\fixtures and checks what it serves.

.DESCRIPTION
Runs Start-HPEStorageDashboard.ps1 in a second PowerShell process on a free port, with
tests\Connect-FixtureGroup.ps1 in place of Connect-HPEGroup.ps1, so every array is a folder of recorded
responses and nothing real is contacted. It waits for the first collection, then checks each array's row
against its fixture, the fault scenarios (failed disk, power supply fault, open critical alarm, REST failures
and their fallbacks, a rejected login), and every route. Then it starts a second dashboard with email sent to
a fake SMTP relay inside this script, runs a clean round, switches on an alarm in the fixture plan, forces a
detail round and checks that exactly one alert email was sent. A third dashboard drives one array's protection
through fixture faults, checking the protection route each round: a missed snapshot, replication from on time to
warning to critical, protection that can't be read (Not read, keeping the last level, stale), and back. A fourth
runs an array with its monitored replication partner: the partner paused and unreachable (the reason it's behind),
impacted volumes, one volume lagging the rest, and each volume's lag and protection level. A fifth emails protection
through the fake relay: one baseline email, not sent again after a restart, then one email per level change and none
on unchanged rounds; with -NotifyLevel Critical only criticals and the recovery after one; and none at all without
protection in -NotifyKinds. A sixth silences a volume collection: the route's refusals, the silence kept
across a restart, no email while silenced, Cleared on recovery, and one email when a silence expires. A seventh lists
unprotected volumes and emails each change: one becoming unprotected (taken out of its collection, new, or its
schedules keeping no snapshots) and protected again, never those already unprotected; with the volume list unread it
keeps the last list, stale. One line per problem; exits
with 1 if it found any.

The dashboard pings an array before logging in, so each scenario needs a name that answers a ping from this
machine. Loopback addresses are used (127.0.0.1, 127.0.0.2, ...); where fewer answer (macOS), the scenarios
at the end of the list are skipped and named in the output.

Runtime files (cache, history, logs) go to a temporary folder, removed afterwards unless -Keep is given.

.PARAMETER FixturePath
The fixtures folder. Defaults to the fixtures folder next to this script.

.PARAMETER TimeoutSeconds
How long to wait for the server to start, and again for the collections to finish.

.PARAMETER Keep
Keeps the temporary folder (the server's output is in server.log) and prints its path.

.EXAMPLE
.\tests\Test-HPEStorageDashboardFixtures.ps1
#>

[CmdletBinding()]
param(
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Container })]
    [string]$FixturePath = (Join-Path -Path $PSScriptRoot -ChildPath 'fixtures'),

    [ValidateRange(10, 600)]
    [int]$TimeoutSeconds = 90,

    [switch]$Keep
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$appRoot  = Split-Path -Path $PSScriptRoot -Parent
$problems = [System.Collections.Generic.List[string]]::new()
$checks   = 0
$timeout  = $TimeoutSeconds

# A server log line that says something inside the dashboard failed: an error, or a step it caught and logged as a
# warning so the round could go on. (Not what the fixtures make fail on purpose: logins, REST requests, the relay.)
$logFailure = '\sERROR\s|(?:Event timeline update|Fleet trend|History/forecast update|Notification queueing|Protection events|Protection judgement before the round|Request|Resync tracking|Row sparklines|Spike detection|Volume list|Volume protection) failed'

function Assert-That {
    param([bool]$Condition, [string]$Message)
    $script:checks++
    if (-not $Condition) { $script:problems.Add($Message) }
}

function Read-Json {
    param([string]$Path)
    Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
}

# ----- Scenarios -------------------------------------------------------------------------------------------
# Most valuable first: with fewer pingable names, the ones at the end are dropped.

$scenarios = @(
    @{ Fixture = 'array3'; Faults = @(); Expect = 'healthy' }
    @{ Fixture = 'array3'; Faults = @('disk', 'psu', 'alarm'); Expect = 'hardware' }
    @{ Fixture = 'array2'; Faults = @('fields', 'sort'); Expect = 'healthy' }
    @{ Fixture = 'array4'; Faults = @('rest'); Expect = 'restDown' }
    @{ Fixture = 'array1'; Faults = @('login'); Expect = 'loginFailed' }
    @{ Fixture = 'array1'; Faults = @(); Expect = 'healthy' }
    @{ Fixture = 'array2'; Faults = @(); Expect = 'healthy' }
    @{ Fixture = 'array4'; Faults = @(); Expect = 'healthy' }
) | Where-Object -FilterScript { Test-Path -LiteralPath (Join-Path -Path $FixturePath -ChildPath $_.Fixture) -PathType Container }
$scenarios = @($scenarios)
if ($scenarios.Count -eq 0) { throw "No fixture folders in $FixturePath." }

$pinger  = [System.Net.NetworkInformation.Ping]::new()
$targets = foreach ($candidate in @(1..12 | ForEach-Object -Process { "127.0.0.$_" }) + 'localhost', '::1') {
    try {
        if ($pinger.Send($candidate, 500).Status -eq [System.Net.NetworkInformation.IPStatus]::Success) { $candidate }
    }
    catch { Write-Verbose "$candidate does not answer a ping: $($_.Exception.Message)" }
}
$pinger.Dispose()
$targets = @($targets | Select-Object -First $scenarios.Count)
if ($targets.Count -eq 0) { throw 'Nothing on this machine answers a ping (not even 127.0.0.1), so the dashboard would report every array as down.' }
if ($targets.Count -lt $scenarios.Count) {
    $skipped = $scenarios | Select-Object -Skip $targets.Count | ForEach-Object -Process { '{0} [{1}]' -f $_.Fixture, ($_.Faults -join ',') }
    Write-Warning "Only $($targets.Count) names answer a ping here; skipping: $($skipped -join '; ')"
    $scenarios = @($scenarios | Select-Object -First $targets.Count)
}
for ($i = 0; $i -lt $scenarios.Count; $i++) { $scenarios[$i].Target = $targets[$i] }

# ----- Harness ---------------------------------------------------------------------------------------------
# Start-FixtureDashboard runs the dashboard in a second process against a fixture plan; Get-Page, Get-Api and
# Wait-Until talk to the one last started ($dashboard). Set-FixturePlan rewrites the plan between rounds,
# Invoke-DetailRound runs a detail round now, and the fake SMTP relay captures what the dashboard emails.

$dashboard = $null

function Set-FixturePlan {
    # Which fixture and faults each scenario's target replays. The fixture connect script reads the plan at every
    # login, so a rewrite takes effect with the next round.
    param([string]$Path, [object[]]$Scenarios)
    $plan = [ordered]@{}
    foreach ($scenario in $Scenarios) {
        $plan[$scenario.Target] = @{ fixture = (Join-Path -Path $FixturePath -ChildPath $scenario.Fixture); faults = @($scenario.Faults) }
    }
    Set-Content -LiteralPath $Path -Value (ConvertTo-Json -InputObject $plan -Depth 5)
}

function Start-FixtureDashboard {
    # Starts the dashboard on a free port, its runtime files in $Work (seed any of them first) and its output in
    # $Work\server.log, monitoring each scenario's target. -Arguments is added to its command line. Sets $dashboard
    # (Process, Base URL, Log, PlanFile).
    param([string]$Work, [object[]]$Scenarios, [string]$Arguments = '')

    $planFile = Join-Path -Path $Work -ChildPath 'plan.json'
    $mapFile  = Join-Path -Path $Work -ChildPath 'map.psd1'
    Set-FixturePlan -Path $planFile -Scenarios $Scenarios
    Set-Content -LiteralPath $mapFile -Value ("@{`n" + (($Scenarios | ForEach-Object -Process { "    '$($_.Target)' = 'Nimble'`n" }) -join '') + '}')
    $env:HPEDASH_FIXTURE_PLAN = $planFile

    $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $probe.Start()
    $port = $probe.LocalEndpoint.Port
    $probe.Stop()

    $quote  = { param([string]$Text) "'" + $Text.Replace("'", "''") + "'" }
    $data   = { param([string]$Name) & $quote (Join-Path -Path $Work -ChildPath $Name) }
    $runner = Join-Path -Path $Work -ChildPath 'run.ps1'
    Set-Content -LiteralPath $runner -Value @"
`$credential = [pscredential]::new('fixture', (ConvertTo-SecureString -String 'fixture' -AsPlainText -Force))
& $(& $quote (Join-Path -Path $appRoot -ChildPath 'Start-HPEStorageDashboard.ps1')) -Credential `$credential -Port $port ``
    -MappingFile $(& $quote $mapFile) -ConnectScript $(& $quote (Join-Path -Path $PSScriptRoot -ChildPath 'Connect-FixtureGroup.ps1')) ``
    -PingCount 1 -PingTimeoutMilliseconds 500 -ConnectAttempts 1 -LogTimeoutSeconds 60 ``
    -CacheFile $(& $data 'cache.json') -HistoryFile $(& $data 'history.json') -LogCacheFile $(& $data 'logs.json') ``
    -PerfHistoryFile $(& $data 'perf.json') -VolumePerfFile $(& $data 'volperf.json') -VolumeUsedFile $(& $data 'volused.json') -VolumeHistoryFile $(& $data 'volhist.bin') ``
    -EventFile $(& $data 'events.json') -SummaryNotesFile $(& $data 'summary-notes.json') -SilenceFile $(& $data 'silences.json') -LogPath $(& $data 'log') $Arguments
"@

    $log     = Join-Path -Path $Work -ChildPath 'server.log'
    $process = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList '-NoProfile', '-NonInteractive', '-File', $runner `
        -RedirectStandardOutput $log -RedirectStandardError (Join-Path -Path $Work -ChildPath 'server.err') -PassThru
    $script:dashboard = [pscustomobject]@{ Process = $process; Base = "http://localhost:$port"; Log = $log; PlanFile = $planFile }
}

function Stop-FixtureDashboard {
    param($Dashboard)
    if (-not $Dashboard.Process.HasExited) { Stop-Process -Id $Dashboard.Process.Id -Force }
    $null = $Dashboard.Process.WaitForExit(5000)
}

function Get-Page {
    param([string]$Path, [string]$Method = 'GET')
    Invoke-WebRequest -Uri ($script:dashboard.Base + $Path) -Method $Method -SkipHttpErrorCheck -TimeoutSec 30
}

function Get-Api {
    param([string]$Path)
    $response = Get-Page -Path $Path
    Assert-That -Condition ($response.StatusCode -eq 200) -Message "$Path answered $($response.StatusCode)"
    if ($response.StatusCode -eq 200) { , ($response.Content | ConvertFrom-Json -NoEnumerate) }
}

function Wait-Until {
    param([scriptblock]$Condition, [string]$What)
    $deadline = [DateTime]::UtcNow.AddSeconds($script:timeout)
    $server   = $script:dashboard.Process
    while ([DateTime]::UtcNow -lt $deadline) {
        if ($server.HasExited) { throw "The dashboard stopped (exit code $($server.ExitCode)) while waiting for $What. See $($script:dashboard.Log)" }
        try { if (& $Condition) { return } } catch { Write-Verbose "Waiting for ${What}: $($_.Exception.Message)" }
        Start-Sleep -Milliseconds 500
    }
    throw "Timed out after $script:timeout s waiting for $What. See $($script:dashboard.Log)"
}

function Wait-FirstCollection {
    Wait-Until -What 'the server to start' -Condition { (Get-Page -Path '/api/status').StatusCode -eq 200 }
    Wait-Until -What 'the first collection' -Condition {
        $now = (Get-Page -Path '/api/status').Content | ConvertFrom-Json
        -not $now.collecting -and -not @($now.arrays | Where-Object -FilterScript { $_.Status -eq 'Checking' }).Count
    }
}

function Invoke-DetailRound {
    # Starts a detail round now, as the page's Refresh button does, and waits until it has landed. A round already
    # running is left to finish first: it may not be a detail round, and it logged in before any plan rewrite.
    Wait-Until -What 'the round in progress' -Condition { -not ((Get-Page -Path '/api/status').Content | ConvertFrom-Json).collecting }
    $asked = [DateTimeOffset]::Now
    Wait-Until -What 'a detail round' -Condition {
        $now    = (Get-Page -Path '/api/status').Content | ConvertFrom-Json
        $landed = @($now.arrays | Where-Object -FilterScript { $_.DetailsAt -and [DateTimeOffset]$_.DetailsAt -gt $asked }).Count
        if ($now.collecting) { return $false }
        if ($landed) { return $true }
        $null = Get-Page -Path '/api/status?refresh=1'
        $false
    }
}

function Start-FakeSmtpRelay {
    # An SMTP relay on a free loopback port (.Port) that accepts every message and keeps it, for Get-RelayMessage.
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $captured = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
    $job = Start-ThreadJob -Name 'FakeSmtpRelay' -ScriptBlock {
        $Listener = $using:listener
        $Captured = $using:captured
        while ($true) {
            try { $client = $Listener.AcceptTcpClient() } catch { return }    # Stop-FakeSmtpRelay stopped the listener
            try {
                $stream = $client.GetStream()
                $reader = [System.IO.StreamReader]::new($stream, [System.Text.Encoding]::Latin1)
                $writer = [System.IO.StreamWriter]::new($stream, [System.Text.Encoding]::Latin1)
                $writer.NewLine = "`r`n"; $writer.AutoFlush = $true
                $writer.WriteLine('220 localhost fake relay')
                $from = $null; $to = [System.Collections.Generic.List[string]]::new()
                while ($null -ne ($line = $reader.ReadLine())) {
                    if ($line -match '^(EHLO|HELO)\b') { $writer.WriteLine('250 localhost') }
                    elseif ($line -match '^MAIL FROM:\s*<?([^>\s]*)') { $from = $Matches[1]; $to.Clear(); $writer.WriteLine('250 OK') }
                    elseif ($line -match '^RCPT TO:\s*<?([^>\s]*)') { $to.Add($Matches[1]); $writer.WriteLine('250 OK') }
                    elseif ($line -match '^DATA\b') {
                        $writer.WriteLine('354 End data with <CR><LF>.<CR><LF>')
                        $raw = [System.Text.StringBuilder]::new()
                        while ($null -ne ($dataLine = $reader.ReadLine()) -and $dataLine -ne '.') {
                            [void]$raw.Append($(if ($dataLine.StartsWith('..')) { $dataLine.Substring(1) } else { $dataLine })).Append("`r`n")
                        }
                        $Captured.Enqueue([pscustomobject]@{ From = $from; Recipients = $to.ToArray(); Raw = $raw.ToString() })
                        $writer.WriteLine('250 OK')
                    }
                    elseif ($line -match '^QUIT\b') { $writer.WriteLine('221 Bye'); break }
                    else { $writer.WriteLine('250 OK') }
                }
            }
            catch { Write-Verbose "Fake SMTP relay connection failed: $($_.Exception.Message)" }
            finally { $client.Dispose() }
        }
    }
    [pscustomobject]@{ Port = $listener.LocalEndpoint.Port; Listener = $listener; Captured = $captured; Job = $job }
}

function Wait-RelayMessage {
    # Every message the fake relay has received (Get-RelayMessage), once the dashboard has nothing left to email:
    # its queue empty and no send in progress.
    param($Relay)
    Wait-Until -What 'the email queue to empty' -Condition { -not ((Get-Page -Path '/api/status').Content | ConvertFrom-Json).notify.queued }
    Start-Sleep -Seconds 1    # time for a send already started to reach the relay
    Get-RelayMessage -Relay $Relay
}

function Stop-FakeSmtpRelay {
    param($Relay)
    if ($null -eq $Relay) { return }
    $Relay.Listener.Stop()
    $null = Wait-Job -Job $Relay.Job -Timeout 5
    Remove-Job -Job $Relay.Job -Force
}

function ConvertFrom-MimeText {
    # A MIME part's body as text: transfer encoding (base64, quoted-printable) undone, then decoded in its charset.
    param([string]$Text, [string]$TransferEncoding, [string]$Charset)
    $bytes = switch -Regex ($TransferEncoding) {
        '^base64$' { [Convert]::FromBase64String(($Text -replace '\s', '')) }
        '^quoted-printable$' {
            $t = $Text -replace "=`r`n", ''
            $list = [System.Collections.Generic.List[byte]]::new()
            for ($i = 0; $i -lt $t.Length; $i++) {
                if ($t[$i] -eq '=' -and $i + 2 -lt $t.Length -and $t.Substring($i + 1, 2) -match '^[0-9A-Fa-f]{2}$') {
                    $list.Add([Convert]::ToByte($t.Substring($i + 1, 2), 16)); $i += 2
                }
                else { $list.Add([byte][char]$t[$i]) }
            }
            , $list.ToArray()
        }
        default { [System.Text.Encoding]::Latin1.GetBytes($Text) }
    }
    $encoding = try { [System.Text.Encoding]::GetEncoding($(if ($Charset) { $Charset } else { 'utf-8' })) } catch { [System.Text.Encoding]::UTF8 }
    $encoding.GetString([byte[]]$bytes)
}

function Read-MimeEntity {
    # The text/plain and text/html parts of a MIME entity (a whole message or one part of a multipart), with its
    # headers (lower-case names, folded lines joined).
    param([string]$Text)
    $split   = $Text.IndexOf("`r`n`r`n")
    $head    = if ($split -ge 0) { $Text.Substring(0, $split) } else { $Text }
    $body    = if ($split -ge 0) { $Text.Substring($split + 4) } else { '' }
    $headers = @{}
    foreach ($line in ($head -replace "`r`n[ `t]+", ' ') -split "`r`n") {
        if ($line -match '^([^:]+):\s*(.*)$') { $headers[$Matches[1].ToLowerInvariant()] = $Matches[2] }
    }
    $type     = [string]$headers['content-type']
    $entity   = [pscustomobject]@{ Headers = $headers; Text = $null; Html = $null }
    if ($type -match '^multipart/.*boundary="?([^";]+)"?') {
        $parts = $body -split ('(?m)^--' + [regex]::Escape($Matches[1]) + '(?:--)?\s*$')
        foreach ($part in $parts | Select-Object -Skip 1) {
            if (-not $part.Trim()) { continue }
            $inner = Read-MimeEntity -Text ($part -replace '^\r?\n', '')
            if ($null -eq $entity.Text) { $entity.Text = $inner.Text }
            if ($null -eq $entity.Html) { $entity.Html = $inner.Html }
        }
        return $entity
    }
    $charset = if ($type -match 'charset="?([^";]+)"?') { $Matches[1] } else { $null }
    $content = ConvertFrom-MimeText -Text $body -TransferEncoding ([string]$headers['content-transfer-encoding']).Trim().ToLowerInvariant() -Charset $charset
    if ($type -match '^text/html') { $entity.Html = $content } else { $entity.Text = $content }
    $entity
}

function Get-RelayMessage {
    # Every message the fake relay has received, oldest first: From and Recipients (the SMTP envelope), Subject,
    # Body (the plain text part), Html (the HTML part) and Raw.
    param($Relay)
    foreach ($message in $Relay.Captured.ToArray()) {
        $entity  = Read-MimeEntity -Text $message.Raw
        $subject = [regex]::Replace(([string]$entity.Headers['subject'] -replace '\?=\s+=\?', '?==?'), '=\?([^?]+)\?([BbQq])\?([^?]*)\?=', {
                param($m)
                if ($m.Groups[2].Value -in 'B', 'b') { ConvertFrom-MimeText -Text $m.Groups[3].Value -TransferEncoding 'base64' -Charset $m.Groups[1].Value }
                else { ConvertFrom-MimeText -Text ($m.Groups[3].Value -replace '_', ' ') -TransferEncoding 'quoted-printable' -Charset $m.Groups[1].Value }
            })
        [pscustomobject]@{ From = $message.From; Recipients = $message.Recipients; Subject = $subject; Body = $entity.Text; Html = $entity.Html; Raw = $message.Raw }
    }
}

# ----- Main dashboard --------------------------------------------------------------------------------------

$work = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('hpedash-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$null = New-Item -Path $work -ItemType Directory

# The event timeline starts with the seeded events in tests\fixtures\dashboard-events.json, oldest first as the
# dashboard keeps them, each on the first target that replays its fixture (events for a fixture with no target
# here are left out).
$now        = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$seedSource = Get-Content -LiteralPath (Join-Path -Path $FixturePath -ChildPath 'dashboard-events.json') -Raw | ConvertFrom-Json
$seeded     = @(foreach ($seed in @($seedSource.events) | Sort-Object -Property ago -Descending) {
        $target = @($scenarios | Where-Object -FilterScript { $_.Fixture -eq $seed.array } | Select-Object -First 1)
        if (-not $target.Count) { continue }
        [ordered]@{ t = $now - [long]$seed.ago; array = $target[0].Target; kind = $seed.kind; level = $seed.level; text = $seed.text }
    })
Set-Content -LiteralPath (Join-Path -Path $work -ChildPath 'events.json') -Value (ConvertTo-Json -InputObject ([ordered]@{ version = 1; events = $seeded }) -Depth 4)

# Older history for the first target, to check the 30-day views and that the dashboard keeps more than 7 days:
#   perf.json: an hourly sample from 20 days ago to 8 days ago.
#   volhist.bin: the layout from before 30-day history (HPEVOLHIST1, 15-minute slots for 7 days), with one volume
#   filled for the last 6 days; it should still show in the volume's 30-day chart.
$oldTarget = $scenarios[0].Target
$oldPerf   = [System.Text.StringBuilder]::new()
for ($t = $now - 20 * 86400; $t -le $now - 8 * 86400; $t += 3600) {
    if ($oldPerf.Length) { [void]$oldPerf.Append(',') }
    [void]$oldPerf.Append("[$t,1000,500,40000000,20000000,400,800]")
}
Set-Content -LiteralPath (Join-Path -Path $work -ChildPath 'perf.json') -Value ('{"version":2,"fleet":[],"arrays":{' + (ConvertTo-Json -InputObject $oldTarget) + ':[' + $oldPerf + ']}}')
$oldVolume = (Read-Json -Path (Join-Path -Path (Join-Path -Path $FixturePath -ChildPath $scenarios[0].Fixture) -ChildPath 'volumes.json'))[0].name
$volFile   = [System.IO.File]::Create((Join-Path -Path $work -ChildPath 'volhist.bin'))
$volWriter = [System.IO.BinaryWriter]::new($volFile)
try {
    $volWriter.Write('HPEVOLHIST1'); $volWriter.Write([int]900); $volWriter.Write([int]672); $volWriter.Write([int]7); $volWriter.Write([int]1)
    $volWriter.Write("$oldTarget|$oldVolume")
    $lastSlot = [long][math]::Floor($now / 900)
    $volWriter.Write($lastSlot)
    $ring = [float[]]::new(7 * 672)
    for ($s = $lastSlot - 6 * 96; $s -le $lastSlot; $s++) {
        $i = [int]($s % 672)
        $ring[$i] = 1; $ring[672 + $i] = 50; $ring[2 * 672 + $i] = 25; $ring[3 * 672 + $i] = 1MB; $ring[4 * 672 + $i] = 512KB
        $ring[5 * 672 + $i] = 50 * 300; $ring[6 * 672 + $i] = 25 * 600
    }
    $bytes = [byte[]]::new($ring.Length * 4)
    [System.Buffer]::BlockCopy($ring, 0, $bytes, 0, $bytes.Length)
    $volWriter.Write($bytes)
}
finally { $volWriter.Dispose(); $volFile.Dispose() }

# The fleet's figures from 30 days ago, for the fleet summary's month over month.
$monthAgo = (Get-Date).AddDays(-30).ToString('yyyy-MM-dd')
$monthAgoFleet = [ordered]@{
    date = $monthAgo; arrays = 1; capacityBytes = 100TB; usedBytes = 40TB; savedBytes = 10TB; ratio = 1.5; iops = 1000
    throughput = 1e8; unprotectedPct = 5; attentionNow = 0; attentionPlan = 1; behind = 0; supportCases = 3
}
Set-Content -LiteralPath (Join-Path -Path $work -ChildPath 'summary-notes.json') -Value (ConvertTo-Json -Depth 4 -InputObject ([ordered]@{
            version = 1; arrays = @{}; fleet = @($monthAgoFleet)
        }))

# The dashboard requires the HPEStorage module. Where the toolkit isn't installed, an empty stand-in satisfies
# that; the commands themselves come from the fixture connect script either way.
if (-not (Get-Module -Name HPEStorage -ListAvailable)) {
    $env:PSModulePath = (Join-Path -Path $PSScriptRoot -ChildPath 'stubs') + [System.IO.Path]::PathSeparator + $env:PSModulePath
}

Start-FixtureDashboard -Work $work -Scenarios $scenarios
$base      = $dashboard.Base
$serverLog = $dashboard.Log

try {
    Wait-FirstCollection
    Wait-Until -What 'the array logs' -Condition {
        $now = (Get-Page -Path '/api/status').Content | ConvertFrom-Json
        -not $now.logsCollecting -and $now.logsVersion
    }

    # ----- Rows against their fixtures ---------------------------------------------------------------------

    $status = Get-Api -Path '/api/status'
    Assert-That -Condition (-not $status.error) -Message "/api/status reports a collection error: $($status.error)"
    Assert-That -Condition (@($status.arrays).Count -eq $scenarios.Count) -Message "/api/status lists $(@($status.arrays).Count) arrays, expected $($scenarios.Count)"

    foreach ($scenario in $scenarios) {
        $label  = '{0} ({1}{2})' -f $scenario.Target, $scenario.Fixture, $(if ($scenario.Faults) { ' + ' + ($scenario.Faults -join ', ') } else { '' })
        $folder = Join-Path -Path $FixturePath -ChildPath $scenario.Fixture
        $row    = @($status.arrays | Where-Object -FilterScript { $_.Name -eq $scenario.Target }) | Select-Object -First 1
        Assert-That -Condition ($null -ne $row) -Message "$label has no row"
        if ($null -eq $row) { continue }

        if ($scenario.Expect -eq 'loginFailed') {
            Assert-That -Condition ($row.Status -eq 'LoginFailed') -Message "$label status is $($row.Status), expected LoginFailed"
            Assert-That -Condition ($row.Attempts -eq 1) -Message "$label was tried $($row.Attempts) times; a rejected login must not be retried"
            continue
        }

        $group  = @(Read-Json -Path (Join-Path -Path $folder -ChildPath 'group.json'))[0]
        $member = @(Read-Json -Path (Join-Path -Path $folder -ChildPath 'arrays.json'))[0]
        $alarms = @(Read-Json -Path (Join-Path -Path $folder -ChildPath 'alarms.json'))
        $disks  = @((Read-Json -Path (Join-Path -Path $folder -ChildPath 'rest-disks-0.json')).data)
        $open   = @($alarms | Where-Object -FilterScript { $_.status -notmatch 'ack' })

        Assert-That -Condition ($row.Status -eq 'Up') -Message "$label status is $($row.Status): $($row.Message)"
        Assert-That -Condition ([double]$row.CapacityBytes -eq [double]$group.usable_capacity_bytes) -Message "$label capacity is $($row.CapacityBytes), fixture has $($group.usable_capacity_bytes)"
        Assert-That -Condition ([double]$row.UsedBytes -eq [double]$group.usage) -Message "$label used is $($row.UsedBytes), fixture has $($group.usage)"
        Assert-That -Condition ($row.Version -eq $group.version_current) -Message "$label version is $($row.Version), fixture has $($group.version_current)"
        Assert-That -Condition ($row.Model -eq $member.model) -Message "$label model is '$($row.Model)', fixture has '$($member.model)'"
        Assert-That -Condition (-not $row.AlarmError) -Message "$label alarm error: $($row.AlarmError)"

        $extraAlarm = [int]($scenario.Faults -contains 'alarm')
        Assert-That -Condition ($row.AlarmTotal -eq $alarms.Count + $extraAlarm) -Message "$label has $($row.AlarmTotal) alarms, expected $($alarms.Count + $extraAlarm)"
        Assert-That -Condition ($row.AlarmCount -eq $open.Count + $extraAlarm) -Message "$label counts $($row.AlarmCount) unacknowledged alarms, expected $($open.Count + $extraAlarm)"

        switch ($scenario.Expect) {
            'restDown' {
                # Hardware and performance come only from REST pages; capacity, model and alarms don't.
                Assert-That -Condition ([bool]$row.HardwareError) -Message "$label should report a hardware error when REST pages fail"
                Assert-That -Condition ([bool]$row.PerfError) -Message "$label should report a performance error when REST pages fail"
            }
            default {
                Assert-That -Condition (-not $row.HardwareError) -Message "$label hardware error: $($row.HardwareError)"
                Assert-That -Condition (-not $row.PerfError) -Message "$label performance error: $($row.PerfError)"
                Assert-That -Condition ($null -ne $row.Perf) -Message "$label has no performance reading"
                Assert-That -Condition ($null -ne $row.Hardware -and $row.Hardware.Disks.Total -eq $disks.Count) -Message "$label counts $($row.Hardware.Disks.Total) disks, fixture has $($disks.Count)"
            }
        }
        if ($scenario.Expect -eq 'healthy') {
            Assert-That -Condition ($row.Hardware.Status -eq 'ok') -Message "$label hardware is $($row.Hardware.Status): $(@($row.Hardware.Problems | ForEach-Object -Process { $_.Text }) -join '; ')"
        }
        if ($scenario.Expect -eq 'hardware') {
            $texts = @($row.Hardware.Problems | ForEach-Object -Process { '{0}: {1}' -f $_.Severity, $_.Text }) -join '; '
            Assert-That -Condition ($row.Hardware.Status -eq 'critical') -Message "$label hardware is $($row.Hardware.Status), expected critical"
            Assert-That -Condition ($texts -match 'critical: failed') -Message "$label doesn't report the failed disk as critical: $texts"
            Assert-That -Condition ($texts -match 'warning: power supplies: Failed') -Message "$label doesn't report the power supply fault: $texts"
            Assert-That -Condition ($row.AlarmSeverity -eq 'critical') -Message "$label alarm severity is '$($row.AlarmSeverity)', expected critical"
        }

        $detail = Get-Api -Path ('/api/detail?name=' + [uri]::EscapeDataString($scenario.Target))
        Assert-That -Condition ($null -ne $detail -and $null -ne $detail.details) -Message "$label has no details after a details round"
        $null = Get-Api -Path ('/api/perfseries?name=' + [uri]::EscapeDataString($scenario.Target))
    }

    # ----- Fleet-wide routes -------------------------------------------------------------------------------

    $up      = @($scenarios | Where-Object -FilterScript { $_.Expect -ne 'loginFailed' })
    $volumes = Get-Api -Path '/api/volumes'
    $rows    = @($volumes.volumes)
    # An online array without a volume list is reported, which is exactly what the REST-down scenario is.
    $restDown = @($up | Where-Object -FilterScript { $_.Expect -eq 'restDown' })
    if ($restDown.Count) {
        Assert-That -Condition ($status.volumeError -match "^$($restDown.Count) online array") -Message "Volume error should name $($restDown.Count) array(s) without a volume list: '$($status.volumeError)'"
    }
    else {
        Assert-That -Condition (-not $status.volumeError) -Message "Volume error: $($status.volumeError)"
    }
    foreach ($scenario in $up | Where-Object -FilterScript { $_.Expect -ne 'restDown' }) {
        $page  = if ($scenario.Faults -contains 'fields') { 'rest-volumes-0.json' } else { 'rest-volumes-fields-0.json' }
        $want  = @((Read-Json -Path (Join-Path -Path $FixturePath -ChildPath $scenario.Fixture -AdditionalChildPath $page)).data).Count
        $found = @($rows | Where-Object -FilterScript { $_.a -eq $scenario.Target }).Count
        Assert-That -Condition ($found -eq $want) -Message "/api/volumes has $found volumes for $($scenario.Target), fixture has $want"

        # Each volume's settings, with its partner from its volume collection and compression from its policy.
        $folder     = Join-Path -Path $FixturePath -ChildPath $scenario.Fixture
        $partnerOf  = @{}
        foreach ($vc in (Read-Json -Path (Join-Path -Path $folder -ChildPath 'rest-volume_collections-0.json')).data) { $partnerOf[$vc.name] = $vc.replication_partner }
        $compressOf = @{}
        foreach ($pp in (Read-Json -Path (Join-Path -Path $folder -ChildPath 'rest-performance_policies-0.json')).data) { $compressOf[$pp.name] = $pp.compress }
        foreach ($fv in (Read-Json -Path (Join-Path -Path $folder -ChildPath $page)).data) {
            $v = $rows | Where-Object -FilterScript { $_.a -eq $scenario.Target -and $_.n -eq $fv.name } | Select-Object -First 1
            if (-not $v) { continue }
            $orNull  = { param($x) if ("$x" -eq '') { $null } else { $x } }
            $expect  = [ordered]@{
                enc = & $orNull $fv.encryption_cipher; sn = & $orNull $fv.serial_number; vc = & $orNull $fv.volcoll_name
                rr = & $orNull $fv.replication_role; rp = & $orNull $(if ($fv.volcoll_name) { $partnerOf[$fv.volcoll_name] })
                desc = & $orNull $fv.description; tgt = & $orNull $fv.target_name; cmp = $compressOf[$fv.perfpolicy_name]
                dd = $fv.dedupe_enabled; lim = $fv.limit
            }
            foreach ($k in $expect.Keys) {
                Assert-That -Condition ("$($v.$k)" -eq "$($expect[$k])") -Message "$($scenario.Target) $($fv.name): /api/volumes $k is '$($v.$k)', fixture has '$($expect[$k])'"
            }
        }
    }
    if ($rows.Count) {
        $first  = $rows[0]
        $series = Get-Page -Path ('/api/volumeseries?array={0}&name={1}' -f [uri]::EscapeDataString($first.a), [uri]::EscapeDataString($first.n))
        Assert-That -Condition ($series.StatusCode -eq 200) -Message "/api/volumeseries answered $($series.StatusCode) for $($first.a)|$($first.n)"
    }

    # ----- Protection --------------------------------------------------------------------------------------
    # The hand-written fixtures replicate and take snapshots on time: each upstream collection is on time (judged on
    # its snapshots, and on replication where a schedule replicates), array2's synchronous volcoll-2 is Synchronous
    # (its schedule names a partner but never replicated: not judged on lag), collections holding only downstream
    # replicas aren't listed, and an array whose REST pages fail is an error.

    $protection = Get-Api -Path '/api/protection'
    $onTime = @{ array1 = @('volcoll-2'); array2 = @('volcoll-3'); array3 = @(); array4 = @('volcoll-4') }
    foreach ($scenario in $up) {
        $listed = @($protection.collections | Where-Object -FilterScript { $_.array -eq $scenario.Target })
        $label  = "/api/protection for $($scenario.Target) ($($scenario.Fixture))"
        if ($scenario.Expect -eq 'restDown') {
            Assert-That -Condition (@($protection.errors | Where-Object -FilterScript { $_.array -eq $scenario.Target }).Count -eq 1 -and -not $listed.Count) -Message "$label doesn't report its protection as unreadable"
            continue
        }
        $replicating = @($listed | Where-Object -FilterScript { @($_.schedules | Where-Object -FilterScript { $null -ne $_.replication }).Count } | ForEach-Object -Process { $_.name } | Sort-Object)
        Assert-That -Condition (($replicating -join ',') -eq ($onTime[$scenario.Fixture] -join ',')) -Message "$label judges replication of $($replicating -join ', '), expected $($onTime[$scenario.Fixture] -join ', ')"
        foreach ($c in $listed) {
            if ($scenario.Fixture -eq 'array2' -and $c.name -eq 'volcoll-2') {
                Assert-That -Condition ($c.level -eq 'synchronous' -and $c.synchronous -and $c.syncState -eq 'in_sync' -and $c.partner) -Message "$label volcoll-2 is $($c.level) (sync state '$($c.syncState)'), expected Synchronous, in sync"
                Assert-That -Condition (-not @($c.schedules | Where-Object -FilterScript { $_.level -in 'warning', 'critical' -or $null -ne $_.replication }).Count) -Message "$label judges synchronous volcoll-2's schedule on lag"
                continue
            }
            Assert-That -Condition ($c.level -eq 'ok' -and @($c.schedules).Count -and -not $c.stale) -Message "$label $($c.name) is $($c.level) with $(@($c.schedules).Count) schedule(s); expected on time"
            $expected = if ($onTime[$scenario.Fixture] -contains $c.name) { 'replication' } else { 'snapshots' }
            Assert-That -Condition ($c.problem -eq $expected) -Message "$label on-time $($c.name) reports its $($c.problem), expected its $expected"
            foreach ($sched in @($c.schedules)) {
                Assert-That -Condition ($sched.snapshot.level -eq 'ok' -and $sched.snapshot.lag -ge 0 -and $sched.snapshot.lag -le $sched.snapshot.warnAt) -Message "$label $($c.name) $($sched.name) snapshots are $($sched.snapshot.level), $($sched.snapshot.lag) s old; expected on time"
                if ($null -ne $sched.replication) {
                    Assert-That -Condition ($sched.replication.level -eq 'ok' -and $sched.replication.lag -gt 0 -and $sched.replication.lag -le $sched.replication.warnAt -and $c.partner) -Message "$label $($c.name) $($sched.name) replication is $($sched.replication.level), lag $($sched.replication.lag) s, partner '$($c.partner)'; expected on time"
                }
            }
        }
        Assert-That -Condition (-not @($listed | Where-Object -FilterScript { $_.name -eq 'volcoll-5' -and $scenario.Fixture -eq 'array4' }).Count) -Message "$label lists array4's downstream volcoll-5"
    }
    Assert-That -Condition ($status.protection.critical -eq 0 -and $status.protection.warning -eq 0) -Message "/api/status counts $($status.protection.critical) critical and $($status.protection.warning) warning collections on fixtures that are on time"

    # ----- 30-day history ---------------------------------------------------------------------------------

    $weekAgo = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 7 * 86400
    $month   = Get-Api -Path ('/api/perfseries?hours=720&name=' + [uri]::EscapeDataString($oldTarget))
    $older   = @($month.points | Where-Object -FilterScript { $_[0] -lt $weekAgo })
    Assert-That -Condition ($month.hours -eq 720 -and $month.interval -eq 7200) -Message "/api/perfseries?hours=720 answered for $($month.hours) hours at $($month.interval) s"
    Assert-That -Condition ($older.Count -ge 100) -Message "/api/perfseries?hours=720 has $($older.Count) points older than 7 days for $oldTarget; the seeded history has ~144"
    $week = Get-Api -Path ('/api/perfseries?hours=168&name=' + [uri]::EscapeDataString($oldTarget))
    Assert-That -Condition (-not @($week.points | Where-Object -FilterScript { $_[0] -lt $weekAgo - 1800 }).Count) -Message '/api/perfseries?hours=168 has points older than 7 days'
    $savedPerf = Get-Content -LiteralPath (Join-Path -Path $work -ChildPath 'perf.json') -Raw | ConvertFrom-Json -AsHashtable
    $kept      = @($savedPerf['arrays'][$oldTarget] | Where-Object -FilterScript { $_[0] -lt $weekAgo })
    Assert-That -Condition ($kept.Count -ge 280) -Message "perf.json keeps $($kept.Count) of $oldTarget's samples older than 7 days after a round; expected all ~289"
    $map30 = Get-Api -Path '/api/perfmap?metric=iops&hours=720'
    $row30 = @($map30.arrays | Where-Object -FilterScript { $_.name -eq $oldTarget }) | Select-Object -First 1
    Assert-That -Condition ($map30.slotSeconds -eq 14400 -and $map30.columns -ge 180) -Message "/api/perfmap?hours=720 has $($map30.columns) columns of $($map30.slotSeconds) s"
    Assert-That -Condition ($null -ne $row30 -and @($row30.values[66..126] | Where-Object -FilterScript { $null -ne $_ }).Count -ge 55) -Message "/api/perfmap?hours=720 doesn't show $oldTarget's history from 8-20 days ago"
    $oldSummary = Get-Api -Path ('/api/summary?array=' + [uri]::EscapeDataString($oldTarget))
    Assert-That -Condition ($oldSummary.performance.days -ge 19 -and [math]::Abs($oldSummary.performance.spikeDays - $oldSummary.performance.days) -lt 1) -Message "The summary for $oldTarget covers $($oldSummary.performance.days) days (spikes over $($oldSummary.performance.spikeDays)); expected ~20, the same for both, not the 30 it could"
    $volMonth = Get-Api -Path ('/api/volumeseries?hours=720&array={0}&name={1}' -f [uri]::EscapeDataString($oldTarget), [uri]::EscapeDataString($oldVolume))
    $volOld   = @($volMonth.points | Where-Object -FilterScript { $_[0] -lt [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 3 * 86400 })
    Assert-That -Condition ($volMonth.interval -eq 7200 -and $volOld.Count -ge 30) -Message "/api/volumeseries?hours=720 has $($volOld.Count) points older than 3 days from the old-layout volhist.bin; expected ~36"
    $detail = Get-Api -Path ('/api/detail?name=' + [uri]::EscapeDataString($oldTarget))
    Assert-That -Condition ($detail.eventDays -eq 30) -Message "/api/detail says its events cover $($detail.eventDays) days, expected -EventDays (30)"

    $logs = Get-Api -Path '/api/logs?days=30'
    Assert-That -Condition (@($logs.entries).Count -gt 0) -Message '/api/logs has no entries'
    foreach ($scenario in $up) {
        Assert-That -Condition (@($logs.arrays | Where-Object -FilterScript { $_.name -eq $scenario.Target }).Count -eq 1) -Message "/api/logs doesn't list $($scenario.Target)"
    }

    # The seeded events come back newest first, and ?days= limits them.
    foreach ($days in 1, 7) {
        $events   = Get-Api -Path "/api/events?days=$days"
        $since    = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $days * 86400
        $expected = @($seeded | Where-Object -FilterScript { $_.t -ge $since } | ForEach-Object -Process { $_.text })
        $listed   = @($events.events | Where-Object -FilterScript { $_.text -in $expected })
        Assert-That -Condition ($listed.Count -eq $expected.Count) -Message "/api/events?days=$days lists $($listed.Count) of the $($expected.Count) seeded events"
        $times = @($events.events | ForEach-Object -Process { [long]$_.t })
        Assert-That -Condition (($times -join ',') -eq (($times | Sort-Object -Descending) -join ',')) -Message "/api/events?days=$days isn't newest first"
    }
    foreach ($metric in 'latency', 'iops', 'throughput') {
        $perfMap = Get-Api -Path "/api/perfmap?metric=$metric"
        Assert-That -Condition ($null -ne $perfMap -and $perfMap.metric -eq $metric) -Message "/api/perfmap?metric=$metric answered for '$($perfMap.metric)'"
    }

    # ----- Executive summaries ----------------------------------------------------------------------------

    $excludedSeen = $false
    foreach ($scenario in $scenarios) {
        $summary = Get-Api -Path "/api/summary?array=$([uri]::EscapeDataString($scenario.Target))"
        if ($null -eq $summary) { continue }
        $label = "/api/summary for $($scenario.Target) ($($scenario.Fixture))"
        Assert-That -Condition ($summary.title -like 'HPE * Executive Summary') -Message "$label title '$($summary.title)' doesn't start with HPE"
        Assert-That -Condition ($null -ne $summary.recommendation.headline) -Message "$label has no recommendation"
        $expectedLabel = @{ none = 'Hardware or software upgrade'; hardware = 'Hardware upgrade recommended'; software = 'Software upgrade recommended'; both = 'Hardware and software upgrades recommended' }[$summary.recommendation.kind]
        Assert-That -Condition ($summary.recommendation.label -eq $expectedLabel) -Message "$label recommendation '$($summary.recommendation.headline)' is labeled '$($summary.recommendation.label)' for kind '$($summary.recommendation.kind)'"
        Assert-That -Condition ($summary.support.cases -eq 0 -and $summary.support.text -eq 'No open support cases.') -Message "$label doesn't default to no open support cases"
        Assert-That -Condition ($summary.performance.window -like '*Pacific Time') -Message "$label doesn't name its performance window in Pacific Time"
        Assert-That -Condition (-not @($summary.findings | Where-Object -FilterScript { $_.lead -like '*support case*' })) -Message "$label repeats no open support cases in its key findings"
        # The estate findings: each one appears when its data was collected.
        $leads = @($summary.findings | ForEach-Object -Process { $_.lead })
        Assert-That -Condition ($null -ne $summary.estate) -Message "$label has no estate data"
        if ($summary.estate.provisioning.available) { Assert-That -Condition (@($leads -match 'overcommitted').Count -eq 1) -Message "$label has no thin provisioning finding" }
        if ($summary.estate.snapshots.available) { Assert-That -Condition (@($leads -match '^Snapshot(s use| overhead)').Count -eq 1) -Message "$label has no snapshot overhead finding" }
        if ($summary.estate.drives.available) { Assert-That -Condition (@($leads -match '^Drives ').Count -eq 1) -Message "$label has no drive finding" }
        if ($summary.estate.firmware.available -and $summary.estate.firmware.fleet -gt 1) { Assert-That -Condition (@($leads -match 'NimbleOS').Count -eq 1) -Message "$label has no NimbleOS finding" }
        # NimbleOS: the array's own software update list decides when the fixture has one (the newest offered
        # release, older and installed ones ignored); without one, the newest version in the fleet does.
        $fw = $summary.estate.firmware
        $expectedFw = @{ array3 = @('array', $null, $null); array2 = @('array', '6.1.2.800', 'downloaded'); array1 = @('array', '6.1.2.800', 'available'); array4 = @('fleet', $null, $null) }[$scenario.Fixture]
        if ($fw.available -and $expectedFw) {
            Assert-That -Condition ($fw.source -eq $expectedFw[0] -and $fw.offered -eq $expectedFw[1] -and $fw.offeredState -eq $expectedFw[2]) -Message "$label NimbleOS is '$($fw.source)' offered '$($fw.offered)' ($($fw.offeredState)); expected $($expectedFw -join ', ')"
            if ($fw.source -eq 'array') {
                $want = if ($fw.offered) { 'A newer NimbleOS release is available.' } else { 'NimbleOS is up to date.' }
                Assert-That -Condition (@($leads -eq $want).Count -eq 1 -or $fw.mixedMembers.Count) -Message "$label has no '$want' finding"
                if ($fw.offered -and -not $summary.notes.recommendation) {
                    Assert-That -Condition ($summary.recommendation.kind -in 'software', 'both' -and $summary.recommendation.detail -like "* $($fw.offered) ($($fw.offeredState))*") -Message "$label recommendation '$($summary.recommendation.headline)' / '$($summary.recommendation.detail)' doesn't name the offered release"
                }
            }
        }
        if ($summary.estate.idle.available -and $summary.estate.idle.count -gt 0) { Assert-That -Condition (@($leads -match 'no host connections').Count -eq 1) -Message "$label has no unconnected volume finding" }
        if ($scenario.Expect -in 'healthy', 'hardware') {
            Assert-That -Condition ($summary.savings.available) -Message "$label has no space savings"
            Assert-That -Condition ($summary.protection.available) -Message "$label has no data protection: $($summary.protection.reason)"
            Assert-That -Condition (@($summary.findings).Count -ge 3) -Message "$label has $(@($summary.findings).Count) findings"
            Assert-That -Condition (@($summary.protectionNotes).Count -ge 3) -Message "$label has $(@($summary.protectionNotes).Count) protection notes"
            if ($summary.protection.available) {
                $all = $summary.protection.all
                $total = [double]$all.local + [double]$all.replicated + [double]$all.unprotected
                Assert-That -Condition ([math]::Abs($total - 100) -lt 0.01) -Message "$label protection adds up to $total%, not 100%"
                Assert-That -Condition (@($summary.protection.freqColumns).Count -ge 1) -Message "$label has no snapshot interval columns"
                # Only online volumes that aren't replicas are counted; the rest are given as excluded, with a footnote.
                $mine     = @($volumes.volumes | Where-Object -FilterScript { $_.a -eq $scenario.Target })
                $replicas = @($mine | Where-Object -FilterScript { "$($_.rr)" -match 'downstream' }).Count
                $offline  = @($mine | Where-Object -FilterScript { "$($_.rr)" -notmatch 'downstream' -and $_.on -eq $false }).Count
                $ex = $summary.protection.excluded
                Assert-That -Condition ([int]$all.volumes -eq $mine.Count - $replicas - $offline -and [int]$ex.replicas -eq $replicas -and [int]$ex.offline -eq $offline) -Message "$label protection counts $($all.volumes) volumes, excluding $($ex.offline) offline and $($ex.replicas) replicas; expected $($mine.Count - $replicas - $offline), $offline and $replicas"
                Assert-That -Condition ([bool]$ex.text -eq [bool]($replicas + $offline) -and (-not $ex.text -or $ex.text -like 'Not counted: *')) -Message "$label protection footnote is '$($ex.text)' with $offline offline and $replicas replicas"
                if ($offline) { $excludedSeen = $true }
            }
        }
        if ($scenario.Expect -eq 'restDown') {
            Assert-That -Condition (-not $summary.protection.available -and $summary.protection.reason) -Message "$label claims protection data without a volume list"
        }

        # The Word document: a zip whose document part parses as XML and names the array group.
        $docx = Get-Page -Path "/api/summary/docx?array=$([uri]::EscapeDataString($scenario.Target))"
        Assert-That -Condition ($docx.StatusCode -eq 200) -Message "$label .docx answered $($docx.StatusCode)"
        if ($docx.StatusCode -ne 200) { continue }
        Assert-That -Condition ([string]$docx.Headers['Content-Disposition'] -like 'attachment; filename=*.docx*') -Message "$label .docx isn't offered as a download"
        try {
            $zip = [System.IO.Compression.ZipArchive]::new([System.IO.MemoryStream]::new([byte[]]$docx.Content), [System.IO.Compression.ZipArchiveMode]::Read)
            $parts = @($zip.Entries.FullName)
            foreach ($part in '[Content_Types].xml', 'word/document.xml', 'word/styles.xml') {
                Assert-That -Condition ($parts -contains $part) -Message "$label .docx has no $part"
            }
            foreach ($entry in $zip.Entries) {
                $reader = [System.IO.StreamReader]::new($entry.Open())
                try { $xml = [xml]$reader.ReadToEnd() } finally { $reader.Dispose() }
                if ($entry.FullName -eq 'word/document.xml') {
                    Assert-That -Condition ($xml.OuterXml -match [regex]::Escape([System.Security.SecurityElement]::Escape($summary.group))) -Message "$label .docx doesn't name $($summary.group)"
                    if ($summary.protection.available -and $summary.protection.excluded.text) {
                        Assert-That -Condition ($xml.OuterXml -match [regex]::Escape([System.Security.SecurityElement]::Escape($summary.protection.excluded.text))) -Message "$label .docx has no protection footnote ('$($summary.protection.excluded.text)')"
                    }
                }
            }
            $zip.Dispose()
        }
        catch {
            Assert-That -Condition $false -Message "$label .docx is not a valid package: $($_.Exception.Message)"
        }
    }
    Assert-That -Condition $excludedSeen -Message 'No summary left offline volumes out of its protection: the fixtures no longer test it'

    # Notes: saved, cleaned, and used in the summary; JSON only; numbers checked.
    $noteTarget = $scenarios[0].Target
    $notesBody  = @{ array = $noteTarget; notes = @{ supportCases = '2'; recommendation = 'Add capacity'; recommendationDetail = 'Populate drive Bank B'; comments = 'Firmware is current. Nothing to do.'; bogus = 'x' } } | ConvertTo-Json
    $saved = Invoke-WebRequest -Uri "$base/api/summary/notes" -Method POST -ContentType 'application/json' -Body $notesBody -SkipHttpErrorCheck -TimeoutSec 30
    Assert-That -Condition ($saved.StatusCode -eq 200) -Message "Saving summary notes answered $($saved.StatusCode): $($saved.Content)"
    $after = Get-Api -Path "/api/summary?array=$([uri]::EscapeDataString($noteTarget))"
    Assert-That -Condition ($after.notes.supportCases -eq 2 -and $after.recommendation.headline -eq 'Add capacity' -and -not $after.recommendation.derived) -Message 'Saved summary notes are not used in the summary'
    Assert-That -Condition ($after.recommendation.label -eq 'Hardware upgrade recommended') -Message "A typed-in 'Add capacity' is labeled '$($after.recommendation.label)'"
    Assert-That -Condition (@($after.findings | Where-Object -FilterScript { $_.lead -eq 'Firmware is current.' }).Count -eq 1) -Message 'A typed-in finding is missing from the summary'
    Assert-That -Condition ($after.concerns.capacity) -Message 'An "Add capacity" recommendation does not count as a capacity concern'
    Assert-That -Condition ($after.support.text -eq '2 open support cases.' -and -not $after.support.custom) -Message "Open support cases text is '$($after.support.text)', expected the default for 2"
    foreach ($refusal in @(
            @{ Path = '/api/summary/notes'; Type = 'application/x-www-form-urlencoded'; Body = 'array=x'; Code = 400 }
            @{ Path = '/api/summary/notes'; Type = 'application/json'; Body = (@{ array = $noteTarget; notes = @{ supportCases = 'lots' } } | ConvertTo-Json); Code = 400 }
            @{ Path = '/api/summary/notes'; Type = 'application/json'; Body = (@{ array = 'no-such-array'; notes = @{} } | ConvertTo-Json); Code = 400 }
            @{ Path = '/api/summary/email'; Type = 'application/json'; Body = '{"all":true}'; Code = 400 }    # no -SmtpServer in this test
        )) {
        $r = Invoke-WebRequest -Uri ($base + $refusal.Path) -Method POST -ContentType $refusal.Type -Body $refusal.Body -SkipHttpErrorCheck -TimeoutSec 30
        Assert-That -Condition ($r.StatusCode -eq $refusal.Code) -Message "POST $($refusal.Path) ($($refusal.Type)) answered $($r.StatusCode), expected $($refusal.Code)"
    }
    # One array (a one-item list) gets as far as the email setup check.
    $one = Invoke-WebRequest -Uri "$base/api/summary/email" -Method POST -ContentType 'application/json' -Body (@{ arrays = @($noteTarget) } | ConvertTo-Json) -SkipHttpErrorCheck -TimeoutSec 30
    Assert-That -Condition ($one.StatusCode -eq 400 -and $one.Content -notmatch 'Count') -Message "Emailing one array answered $($one.StatusCode): $($one.Content)"
    $mailStatus = Get-Api -Path '/api/summary/mail'
    Assert-That -Condition (-not $mailStatus.enabled -and $mailStatus.why) -Message '/api/summary/mail says email is on without -SmtpServer'
    Assert-That -Condition ($null -eq $mailStatus.schedule) -Message '/api/summary/mail shows a monthly email without -SummaryEmailDay'
    Assert-That -Condition ($mailStatus.PSObject.Properties.Name -contains 'pdf' -and ($mailStatus.pdf -or $mailStatus.pdfWhy)) -Message '/api/summary/mail does not say whether PDF is available'

    # ----- Fleet summary -----------------------------------------------------------------------------------

    $statusNow  = Get-Api -Path '/api/status'
    $arrayCount = @($statusNow.arrays).Count
    # (The dashboard's fleet totals and the fleet summary are different things.)
    Assert-That -Condition ($statusNow.fleet.PSObject.Properties.Name -contains 'reductionSaved' -and $null -eq $statusNow.fleet.PSObject.Properties['attention']) -Message '/api/status has the fleet summary in place of the fleet totals'
    $fleet = Get-Api -Path '/api/summary/fleet'
    Assert-That -Condition ($fleet.arrays -eq $arrayCount -and @($fleet.rows).Count -eq $arrayCount) -Message "The fleet summary covers $($fleet.arrays) arrays ($(@($fleet.rows).Count) rows), expected $arrayCount"
    Assert-That -Condition (@($fleet.tiles).Count -eq 4 -and $fleet.legend) -Message 'The fleet summary has no tiles or legend'
    Assert-That -Condition ($null -eq $fleet.PSObject.Properties['summaries']) -Message 'The fleet summary includes every array''s summary without ?arrays=1'
    foreach ($row in @($fleet.rows)) {
        foreach ($area in 'capacity', 'performance', 'protection', 'software', 'health') {
            Assert-That -Condition ($row.$area.level -in 'ok', 'warn', 'crit', 'na' -and $row.$area.text) -Message "Fleet summary row $($row.array): $area is '$($row.$area.level)' / '$($row.$area.text)'"
        }
    }
    foreach ($item in @($fleet.attention.items)) {
        Assert-That -Condition ($item.level -in 'warn', 'crit' -and @($item.arrays).Count -ge 1 -and $item.issue -and $item.action) -Message "A fleet attention item is incomplete: $($item | ConvertTo-Json -Compress -Depth 4)"
    }
    Assert-That -Condition ($fleet.attention.now -eq @($fleet.attention.items | Where-Object -FilterScript { $_.level -eq 'crit' }).Count) -Message 'The fleet summary''s act-now count doesn''t match its items'
    $noteItem = @($fleet.attention.items | Where-Object -FilterScript { @($_.arrays.name) -contains $noteTarget -and $_.action -like 'Add capacity*' })
    Assert-That -Condition ($noteItem.Count -ge 1) -Message "The typed-in 'Add capacity' for $noteTarget isn't in the fleet summary's attention list"
    Assert-That -Condition ($fleet.change.since -eq $monthAgo -and @($fleet.changeRows).Count -ge 10) -Message "The fleet summary compares with $($fleet.change.since) ($(@($fleet.changeRows).Count) rows), expected the seeded $monthAgo"
    $casesRow = @($fleet.changeRows | Where-Object -FilterScript { $_.label -eq 'Open support cases' }) | Select-Object -First 1
    Assert-That -Condition ($casesRow -and $casesRow.before -eq '3') -Message "Month over month open support cases: $($casesRow | ConvertTo-Json -Compress)"
    $kept = Get-Content -LiteralPath (Join-Path -Path $work -ChildPath 'summary-notes.json') -Raw | ConvertFrom-Json
    Assert-That -Condition (@($kept.fleet.date) -contains (Get-Date).ToString('yyyy-MM-dd') -and @($kept.fleet.date) -contains $monthAgo) -Message "summary-notes.json keeps the fleet's figures for $(@($kept.fleet.date) -join ', '); expected $monthAgo and today"
    $withArrays = Get-Api -Path '/api/summary/fleet?arrays=1'
    Assert-That -Condition (@($withArrays.summaries).Count -eq $arrayCount) -Message "/api/summary/fleet?arrays=1 has $(@($withArrays.summaries).Count) array summaries, expected $arrayCount"

    # Sections left out (hide=): what is derived from them goes too (attention items and their counts, tiles, grid
    # figures, month over month rows, the legend, key findings); nothing is left out by default or with an empty hide=.
    Assert-That -Condition (@($fleet.hide).Count -eq 0) -Message "The fleet summary leaves out $(@($fleet.hide) -join ', ') without -SummaryHide"
    $hidden = Get-Api -Path '/api/summary/fleet?hide=Protection,SupportCases,nonsense'
    Assert-That -Condition ((@($hidden.hide) -join ',') -eq 'Protection,SupportCases') -Message "hide=Protection,SupportCases,nonsense gave '$(@($hidden.hide) -join ',')'"
    Assert-That -Condition (-not @($hidden.attention.items | Where-Object -FilterScript { $_.area -eq 'protection' })) -Message 'A hidden Protection still has attention items in the fleet summary'
    $shownItems = @($fleet.attention.items | Where-Object -FilterScript { $_.area -ne 'protection' })
    Assert-That -Condition (@($hidden.attention.items).Count -eq $shownItems.Count -and $hidden.attention.now -eq @($shownItems | Where-Object -FilterScript { $_.level -eq 'crit' }).Count) -Message "Hiding Protection leaves $(@($hidden.attention.items).Count) attention items ($($hidden.attention.now) now), expected $($shownItems.Count)"
    Assert-That -Condition (@($hidden.tiles).Count -eq 3 -and -not @($hidden.tiles | Where-Object -FilterScript { $_.label -eq 'Open support cases' })) -Message 'Hiding SupportCases leaves its tile in the fleet summary'
    Assert-That -Condition (-not @($hidden.changeRows | Where-Object -FilterScript { $_.label -in 'Unprotected data', 'Open support cases', 'Items to act on now', 'Items to plan' }) -and @($hidden.changeRows).Count -ge 5) -Message "Month over month after hiding Protection and SupportCases: $(@($hidden.changeRows.label) -join ', ')"
    Assert-That -Condition ($hidden.legend -notmatch 'Protection:' -and $fleet.legend -match 'Protection:') -Message 'The fleet legend doesn''t follow the sections shown'
    $none = Get-Api -Path '/api/summary/fleet?hide='
    Assert-That -Condition (@($none.hide).Count -eq 0 -and @($none.tiles).Count -eq 4) -Message 'An empty hide= leaves something out of the fleet summary'
    $hiddenArray = Get-Api -Path "/api/summary?array=$([uri]::EscapeDataString($noteTarget))&hide=Protection,Capacity"
    Assert-That -Condition (@($hiddenArray.protectionNotes).Count -eq 0 -and -not @($hiddenArray.findings | Where-Object -FilterScript { $_.lead -match 'snapshotted|coverage|replicated|capacity|Capacity' })) -Message "An array summary with Protection and Capacity hidden still has their findings: $(@($hiddenArray.findings.lead) -join ' | ')"
    $docxHidden = Get-Page -Path "/api/summary/docx?array=$([uri]::EscapeDataString($noteTarget))&hide=Protection"
    Assert-That -Condition ($docxHidden.StatusCode -eq 200) -Message "The array .docx with hide=Protection answered $($docxHidden.StatusCode)"

    # The Word document: the overview, then every array's summary, linked by bookmarks.
    $fleetDocx = Get-Page -Path '/api/summary/fleet/docx'
    Assert-That -Condition ($fleetDocx.StatusCode -eq 200 -and [string]$fleetDocx.Headers['Content-Disposition'] -like 'attachment; filename=*Fleet*.docx*') -Message "The fleet .docx answered $($fleetDocx.StatusCode)"
    if ($fleetDocx.StatusCode -eq 200) {
        try {
            $zip = [System.IO.Compression.ZipArchive]::new([System.IO.MemoryStream]::new([byte[]]$fleetDocx.Content), [System.IO.Compression.ZipArchiveMode]::Read)
            $documentXml = $null
            foreach ($entry in $zip.Entries) {
                $reader = [System.IO.StreamReader]::new($entry.Open())
                try { $xml = [xml]$reader.ReadToEnd() } finally { $reader.Dispose() }
                if ($entry.FullName -eq 'word/document.xml') { $documentXml = $xml.OuterXml }
            }
            $zip.Dispose()
            $bookmarks = @([regex]::Matches($documentXml, 'w:bookmarkStart w:id="\d+" w:name="([^"]+)"') | ForEach-Object -Process { $_.Groups[1].Value })
            $anchors   = @([regex]::Matches($documentXml, 'w:hyperlink w:anchor="([^"]+)"') | ForEach-Object -Process { $_.Groups[1].Value } | Sort-Object -Unique)
            Assert-That -Condition ($bookmarks -contains 'fleet' -and $bookmarks.Count -eq $arrayCount + 1) -Message "The fleet .docx has bookmarks $($bookmarks -join ', '); expected fleet and one per array"
            Assert-That -Condition (-not @($anchors | Where-Object -FilterScript { $bookmarks -notcontains $_ }).Count -and $anchors -contains 'fleet') -Message "The fleet .docx links to $($anchors -join ', '), not all of them bookmarks ($($bookmarks -join ', '))"
            foreach ($s in @($withArrays.summaries)) {
                Assert-That -Condition ($documentXml -match [regex]::Escape([System.Security.SecurityElement]::Escape($s.group))) -Message "The fleet .docx doesn't name $($s.group)"
            }
        }
        catch {
            Assert-That -Condition $false -Message "The fleet .docx is not a valid package: $($_.Exception.Message)"
        }
    }
    $fleetMail = Invoke-WebRequest -Uri "$base/api/summary/email" -Method POST -ContentType 'application/json' -Body '{"fleet":true}' -SkipHttpErrorCheck -TimeoutSec 30
    Assert-That -Condition ($fleetMail.StatusCode -eq 400 -and $fleetMail.Content -match 'SmtpServer') -Message "Emailing the fleet summary without -SmtpServer answered $($fleetMail.StatusCode): $($fleetMail.Content)"

    # ----- Pages, files and refusals -----------------------------------------------------------------------

    foreach ($expected in @(
            @{ Path = '/'; Code = 200; Type = 'text/html' }
            @{ Path = '/css/dashboard.css'; Code = 200; Type = 'text/css' }
            @{ Path = '/js/main.js'; Code = 200; Type = 'text/javascript' }
            @{ Path = '/img/hpe-logo-bar.png'; Code = 200; Type = 'image/png' }
            @{ Path = '/favicon.ico'; Code = 204 }
            @{ Path = '/api/nope'; Code = 404 }
            @{ Path = '/api/detail?name=no-such-array'; Code = 404 }
            @{ Path = '/api/perfseries?name=no-such-array'; Code = 404 }
            @{ Path = '/api/volumeseries?array=no-such-array&name=x'; Code = 404 }
            @{ Path = '/%2e%2e/README.md'; Code = 404 }
            @{ Path = '/summary.html'; Code = 200; Type = 'text/html' }
            @{ Path = '/js/summary.js'; Code = 200; Type = 'text/javascript' }
            @{ Path = '/css/summary.css'; Code = 200; Type = 'text/css' }
            @{ Path = '/api/summary?array=no-such-array'; Code = 404 }
            @{ Path = '/api/summary/docx?array=no-such-array'; Code = 404 }
            @{ Path = '/api/summary/notes'; Code = 405 }
            @{ Path = '/api/status'; Code = 405; Method = 'POST' }
        )) {
        $method   = if ($expected.ContainsKey('Method')) { $expected.Method } else { 'GET' }
        $response = Get-Page -Path $expected.Path -Method $method
        Assert-That -Condition ($response.StatusCode -eq $expected.Code) -Message "$method $($expected.Path) answered $($response.StatusCode), expected $($expected.Code)"
        if ($expected.ContainsKey('Type')) {
            $type = [string]$response.Headers['Content-Type']
            Assert-That -Condition ($type -like "$($expected.Type)*") -Message "$($expected.Path) is served as '$type', expected $($expected.Type)"
        }
    }

    $errors = @(Get-Content -LiteralPath $serverLog | Where-Object -FilterScript { $_ -match $logFailure })
    Assert-That -Condition ($errors.Count -eq 0) -Message "The server logged $($errors.Count) error(s), first: $($errors | Select-Object -First 1)"
}
catch {
    $problems.Add($_.Exception.Message)
}
finally {
    Stop-FixtureDashboard -Dashboard $dashboard
}

# ----- Alert email -----------------------------------------------------------------------------------------
# A second dashboard, with email on through the fake relay: a clean round sends nothing, an alarm switched on
# before the next detail round sends one alert email, and the round after that sends no more.

$alertScenario = @{ Fixture = 'array3'; Faults = @(); Target = $targets[0] }
if (Test-Path -LiteralPath (Join-Path -Path $FixturePath -ChildPath $alertScenario.Fixture) -PathType Container) {
    $alertWork = Join-Path -Path $work -ChildPath 'alert'
    $mailTo    = 'storage-team@example.com'
    $relay     = $null
    $dashboard = $null
    try {
        $null  = New-Item -Path $alertWork -ItemType Directory
        $relay = Start-FakeSmtpRelay
        Start-FixtureDashboard -Work $alertWork -Scenarios @($alertScenario) -Arguments "-SmtpServer localhost -SmtpPort $($relay.Port) -MailTo $mailTo"
        Wait-FirstCollection
        $sent = @(Get-RelayMessage -Relay $relay)
        Assert-That -Condition ($sent.Count -eq 0) -Message "A clean first round emailed: $(@($sent | ForEach-Object -Process { $_.Subject }) -join '; ')"

        $alertScenario.Faults = @('alarm')
        Set-FixturePlan -Path $dashboard.PlanFile -Scenarios @($alertScenario)
        Invoke-DetailRound
        Wait-Until -What 'the alert email' -Condition {
            $notify = ((Get-Page -Path '/api/status').Content | ConvertFrom-Json).notify
            @(Get-RelayMessage -Relay $relay).Count -and $notify.lastSent -and -not $notify.queued
        }
        Invoke-DetailRound
        Start-Sleep -Seconds 1    # time for a send the round started to reach the relay
        $sent = @(Get-RelayMessage -Relay $relay)
        Assert-That -Condition ($sent.Count -eq 1) -Message "Switching on an alarm and running two more rounds sent $($sent.Count) emails, expected 1: $(@($sent | ForEach-Object -Process { $_.Subject }) -join '; ')"
        $mail = $sent[0]
        Assert-That -Condition ($mail.Subject -like '`[HPE arrays`] 1 critical - *New critical alarm*') -Message "The alert email's subject is '$($mail.Subject)'"
        Assert-That -Condition ($mail.Recipients -contains $mailTo) -Message "The alert email went to $($mail.Recipients -join ', '), expected $mailTo"
        Assert-That -Condition ($mail.Body -match [regex]::Escape($alertScenario.Target) -and $mail.Body -match 'A disk has failed \(fixture fault\)') -Message "The alert email's body doesn't name the array and alarm: $($mail.Body)"
        Assert-That -Condition ($mail.Html -match 'New critical alarm') -Message "The alert email has no HTML view naming the alarm"

        # A summary email for an array whose data protection isn't available (its volume collections can't be read):
        # it's sent, its table showing no unprotected share and never All protected.
        $alertScenario.Faults = @('protread')
        Set-FixturePlan -Path $dashboard.PlanFile -Scenarios @($alertScenario)
        Invoke-DetailRound
        $prot = (Get-Api -Path "/api/summary?array=$([uri]::EscapeDataString($alertScenario.Target))").protection
        Assert-That -Condition (-not $prot.available) -Message "With protread, the summary's protection is available, so the summary email below doesn't test an array without it"
        $before = @(Wait-RelayMessage -Relay $relay).Count    # the alarm's Cleared email first
        $asked  = Invoke-WebRequest -Uri "$($dashboard.Base)/api/summary/email" -Method POST -ContentType 'application/json' -Body (@{ arrays = @($alertScenario.Target) } | ConvertTo-Json) -SkipHttpErrorCheck -TimeoutSec 30
        Assert-That -Condition ($asked.StatusCode -eq 200) -Message "The summary email was refused ($($asked.StatusCode)): $($asked.Content)"
        Wait-Until -What 'the summary email' -Condition { @(Get-RelayMessage -Relay $relay).Count -gt $before }
        $summaryMail = @(Get-RelayMessage -Relay $relay)[-1]
        # Its protection is the fleet grid's: no share without schedules, so at most its (stale) collections' level.
        Assert-That -Condition ($summaryMail.Body -match 'protection (Not read|Collections on time \(stale\))' -and $summaryMail.Body -notmatch 'All protected') -Message "The summary email's text doesn't show protection as not known: $($summaryMail.Body)"

        # With sections left out, the email's table leaves out their columns too.
        $before = @(Get-RelayMessage -Relay $relay).Count
        $asked  = Invoke-WebRequest -Uri "$($dashboard.Base)/api/summary/email" -Method POST -ContentType 'application/json' -Body (@{ arrays = @($alertScenario.Target); hide = @('Protection', 'Recommendation') } | ConvertTo-Json) -SkipHttpErrorCheck -TimeoutSec 30
        Assert-That -Condition ($asked.StatusCode -eq 200) -Message "The summary email with hide was refused ($($asked.StatusCode)): $($asked.Content)"
        Wait-Until -What 'the summary email with sections left out' -Condition { @(Get-RelayMessage -Relay $relay).Count -gt $before }
        $hiddenMail = @(Get-RelayMessage -Relay $relay)[-1]
        Assert-That -Condition ($hiddenMail.Body -match 'used ' -and $hiddenMail.Body -notmatch 'protection |recommendation ') -Message "The summary email with Protection and Recommendation hidden still has them: $($hiddenMail.Body)"

        $errors = @(Get-Content -LiteralPath $dashboard.Log | Where-Object -FilterScript { $_ -match $logFailure })
        Assert-That -Condition ($errors.Count -eq 0) -Message "The alert email run's dashboard logged $($errors.Count) error(s), first: $($errors | Select-Object -First 1)"
    }
    catch {
        $problems.Add("Alert email: $($_.Exception.Message)")
    }
    finally {
        if ($null -ne $dashboard) { Stop-FixtureDashboard -Dashboard $dashboard }
        Stop-FakeSmtpRelay -Relay $relay
    }
}

# ----- Replication lag, missed snapshots, Not read -------------------------------------------------------------
# A third dashboard on array1, whose volcoll-1 takes hourly and daily snapshots and whose volcoll-2 replicates every
# 6 hours, each step after a detail round: on time; volcoll-1's hourly snapshot 3 hours old (warning: its worst
# schedule's level, though the daily one is on time); volcoll-2 14 hours behind (warning), then 30 (critical, over
# 24); protection unreadable (every collection Not read, keeping critical as its stale last level), again through
# a failed snapshot collection request; and on time again.

$lagScenario = @{ Fixture = 'array1'; Faults = @(); Target = $targets[0] }
if (Test-Path -LiteralPath (Join-Path -Path $FixturePath -ChildPath $lagScenario.Fixture) -PathType Container) {
    $lagWork   = Join-Path -Path $work -ChildPath 'lag'
    $dashboard = $null
    try {
        $null = New-Item -Path $lagWork -ItemType Directory
        Start-FixtureDashboard -Work $lagWork -Scenarios @($lagScenario)
        Wait-FirstCollection
        foreach ($step in @(
                @{ Faults = @(); Level = 'ok'; Hours = $null; Snapshots = 'ok' }
                @{ Faults = @('snapmissed'); Level = 'ok'; Hours = $null; Snapshots = 'warning' }
                @{ Faults = @('replbehind'); Level = 'warning'; Hours = 14; Snapshots = 'ok' }
                @{ Faults = @('replcritical'); Level = 'critical'; Hours = 30; Snapshots = 'ok' }
                @{ Faults = @('protread'); Level = 'unread'; Hours = $null; Snapshots = 'unread' }
                @{ Faults = @('snaperror'); Level = 'unread'; Hours = $null; Snapshots = 'unread' }
                @{ Faults = @(); Level = 'ok'; Hours = $null; Snapshots = 'ok' }
            )) {
            $lagScenario.Faults = $step.Faults
            Set-FixturePlan -Path $dashboard.PlanFile -Scenarios @($lagScenario)
            Invoke-DetailRound
            $label = "Protection with faults [$($step.Faults -join ',')]"
            $fleetProtection = Get-Api -Path '/api/protection'
            $unread = @($fleetProtection.errors | Where-Object -FilterScript { $_.array -eq $lagScenario.Target })
            Assert-That -Condition ($unread.Count -eq [int]($step.Level -eq 'unread')) -Message "${label}: $($unread.Count) protection error(s) for the array: $(@($unread | ForEach-Object -Process { $_.error }) -join '; ')"

            $found = @($fleetProtection.collections | Where-Object -FilterScript { $_.name -eq 'volcoll-2' })
            Assert-That -Condition ($found.Count -eq 1) -Message "${label}: /api/protection lists volcoll-2 $($found.Count) times"
            if ($found.Count -ne 1) { continue }
            $c = $found[0]
            Assert-That -Condition ($c.level -eq $step.Level) -Message "${label}: volcoll-2 is $($c.level), expected $($step.Level)"
            if ($step.Level -eq 'unread') {
                # A read failure (including a failed snapshot collection request, rather than reading every snapshot
                # collection unsorted) is never a recovery: the last judgement is kept, marked stale.
                Assert-That -Condition ($c.stale -and $c.lastLevel -eq 'critical' -and $c.error) -Message "${label}: unread volcoll-2 keeps last level '$($c.lastLevel)' (stale: $($c.stale)), expected critical, stale"
            }
            else { Assert-That -Condition (-not $c.stale) -Message "${label}: volcoll-2 is marked stale" }
            # Its three volumes share the same (captured, long-past) last replicated snapshot, so none lags the rest:
            # they're impacted only while the collection is behind, and a Not read collection keeps its last list.
            $impacted = (@($c.impacted | ForEach-Object -Process { $_.name } | Sort-Object) -join ',')
            $want = if ($step.Level -in 'warning', 'critical' -or ($step.Level -eq 'unread' -and $c.lastLevel -eq 'critical')) { 'vol-31,vol-32,vol-34' } else { '' }
            Assert-That -Condition ($impacted -eq $want) -Message "${label}: volcoll-2's impacted volumes are '$impacted', expected '$want'"
            if ($null -ne $step.Hours) {
                Assert-That -Condition ($c.problem -eq 'replication' -and [math]::Abs($c.lag - $step.Hours * 3600) -lt 600) -Message "${label}: volcoll-2's $($c.problem) lag is $($c.lag) s, expected replication about $($step.Hours) hours"
                Assert-That -Condition ($c.interval -eq 6 * 3600 -and $c.critAt -eq 24 * 3600) -Message "${label}: volcoll-2 interval $($c.interval) s, critical at $($c.critAt) s; expected 6 and 24 hours"
            }

            # volcoll-1: two local schedules; the collection takes the worse one's level.
            $local = @($fleetProtection.collections | Where-Object -FilterScript { $_.name -eq 'volcoll-1' })
            Assert-That -Condition ($local.Count -eq 1) -Message "${label}: /api/protection lists volcoll-1 $($local.Count) times"
            if ($local.Count -eq 1) {
                $v1 = $local[0]
                Assert-That -Condition ($v1.level -eq $step.Snapshots) -Message "${label}: volcoll-1 is $($v1.level), expected $($step.Snapshots)"
                $levels = (@($v1.schedules | Sort-Object -Property name | ForEach-Object -Process { '{0}={1}' -f $_.name, $_.level }) -join ',')
                if ($step.Snapshots -eq 'warning') {
                    Assert-That -Condition ($levels -eq 'sched-1d-2=ok,sched-1h-1=warning' -and $v1.problem -eq 'snapshots' -and [math]::Abs($v1.lag - 3 * 3600) -lt 600) -Message "${label}: volcoll-1 schedules $levels, problem $($v1.problem), lag $($v1.lag) s; expected the hourly one's snapshots 3 hours old (warning), the daily one on time"
                }
            }

            $counts = (Get-Api -Path '/api/status').protection
            $warnings = [int]($step.Level -eq 'warning') + [int]($step.Snapshots -eq 'warning')
            Assert-That -Condition ($counts.warning -eq $warnings -and $counts.critical -eq [int]($step.Level -eq 'critical')) -Message "${label}: /api/status counts $($counts.warning) warning and $($counts.critical) critical"
            Assert-That -Condition ($counts.unread -eq 2 * [int]($step.Level -eq 'unread')) -Message "${label}: /api/status counts $($counts.unread) unread collections"

            # The summaries: the array's replication status (a Not read collection as last judged, marked stale), and
            # the fleet's protection level and Needs attention items. Its last level here: what volcoll-2 shows.
            $shown = if ($step.Level -eq 'unread') { 'critical' } else { $step.Level }
            $status = @{ ok = 'On time'; warning = 'Warning'; critical = 'Critical' }[$shown]
            $tone   = @{ ok = 'ok'; warning = 'warn'; critical = 'crit' }[$shown]
            $summary = Get-Api -Path "/api/summary?array=$([uri]::EscapeDataString($lagScenario.Target))"
            $repl = $summary.protection.replication
            $listed = @($repl.collections | Where-Object -FilterScript { $_.name -eq 'volcoll-2' })
            Assert-That -Condition ($repl.available -and $listed.Count -eq 1) -Message "${label}: the summary's replication lists volcoll-2 $($listed.Count) times (available: $($repl.available), $($repl.reason))"
            if ($listed.Count -eq 1) {
                $unreadStep = $step.Level -eq 'unread'
                Assert-That -Condition ($listed[0].status -eq $status -and [bool]$listed[0].stale -eq $unreadStep -and [bool]$repl.stale -eq $unreadStep -and [bool]$repl.note -eq $unreadStep) -Message "${label}: the summary shows volcoll-2 $($listed[0].status) (stale: $($listed[0].stale), note '$($repl.note)'); expected $status, stale $unreadStep"
                # The protection table's Replication column: all data shows the worst of volcoll-1 and volcoll-2.
                if ($summary.protection.available) {
                    $worst = if ($shown -eq 'critical') { 'Critical' } elseif ($shown -eq 'warning' -or $step.Snapshots -eq 'warning') { 'Warning' } else { 'On time' }
                    Assert-That -Condition ($summary.protection.all.replication.status -eq $worst) -Message "${label}: all data's replication column shows '$($summary.protection.all.replication.status)', expected $worst"
                }
            }
            $fleet = Get-Api -Path '/api/summary/fleet'
            $row = @($fleet.rows | Where-Object -FilterScript { $_.array -eq $lagScenario.Target }) | Select-Object -First 1
            $items = @($fleet.attention.items | Where-Object -FilterScript { $_.area -eq 'protection' -and $_.PSObject.Properties['collection'] -and $_.collection -eq 'volcoll-2' })
            $worse = @{ ok = 2; warn = 1; crit = 0; na = 3 }
            Assert-That -Condition ($null -ne $row -and $worse[$row.protection.level] -le $worse[$tone]) -Message "${label}: the fleet grid's protection is $($row.protection.level) '$($row.protection.text)', expected at least $tone"
            Assert-That -Condition ($fleet.protection.critical -eq [int]($shown -eq 'critical') -and $fleet.protection.warning -eq [int]($shown -eq 'warning') + [int]($step.Snapshots -eq 'warning')) -Message "${label}: the fleet summary counts $($fleet.protection.critical) critical and $($fleet.protection.warning) warning collections"
            if ($tone -eq 'ok') { Assert-That -Condition ($items.Count -eq 0) -Message "${label}: the fleet's Needs attention lists on-time volcoll-2" }
            else {
                Assert-That -Condition ($items.Count -eq 1 -and $items[0].level -eq $tone -and $items[0].issue -like 'Volume collection volcoll-2 is behind on replication*' -and $items[0].action -like 'Check replication to *') -Message "${label}: the fleet's Needs attention has $($items | ConvertTo-Json -Compress -Depth 4); expected volcoll-2 at $tone"
                if ($items.Count -eq 1) { Assert-That -Condition ([bool]($items[0].note -like 'Stale: last judged *') -eq ($step.Level -eq 'unread')) -Message "${label}: volcoll-2's attention note is '$($items[0].note)'" }
            }
            if ($step.Level -in 'critical', 'unread') {
                # The Word documents still build with protection items, a replication column and its table.
                foreach ($route in "/api/summary/docx?array=$([uri]::EscapeDataString($lagScenario.Target))", '/api/summary/fleet/docx') {
                    $docx = Get-Page -Path $route
                    Assert-That -Condition ($docx.StatusCode -eq 200) -Message "${label}: $route answered $($docx.StatusCode)"
                    if ($docx.StatusCode -ne 200) { continue }
                    $zip = [System.IO.Compression.ZipArchive]::new([System.IO.MemoryStream]::new([byte[]]$docx.Content), [System.IO.Compression.ZipArchiveMode]::Read)
                    try { $reader = [System.IO.StreamReader]::new($zip.GetEntry('word/document.xml').Open()); $documentXml = ([xml]$reader.ReadToEnd()).OuterXml; $reader.Dispose() }
                    finally { $zip.Dispose() }
                    Assert-That -Condition ($documentXml -match 'Replication status' -and $documentXml -match 'volcoll-2') -Message "${label}: $route doesn't show volcoll-2's replication status"
                }
            }
        }
        # A restart on the same cache judges the same protection, so its version is unchanged (the page doesn't refetch),
        # and protection that couldn't be read before it stays Not read with its last judgement (from the cache file).
        $lagScenario.Faults = @('protread')
        Set-FixturePlan -Path $dashboard.PlanFile -Scenarios @($lagScenario)
        Invoke-DetailRound
        $before = (Get-Api -Path '/api/status').protection.version
        $errors = @(Get-Content -LiteralPath $dashboard.Log | Where-Object -FilterScript { $_ -match $logFailure })
        Stop-FixtureDashboard -Dashboard $dashboard
        Start-FixtureDashboard -Work $lagWork -Scenarios @($lagScenario)
        Wait-FirstCollection
        $after = (Get-Api -Path '/api/status').protection.version
        Assert-That -Condition ($before -and $after -eq $before) -Message "The protection version changed across a restart on the same cache: '$before' then '$after'"
        $kept = @((Get-Api -Path '/api/protection').collections | Where-Object -FilterScript { $_.name -eq 'volcoll-2' })
        Assert-That -Condition ($kept.Count -eq 1 -and $kept[0].level -eq 'unread' -and $kept[0].stale -and $kept[0].lastLevel -eq 'ok') -Message "After a restart, unread volcoll-2 is $(@($kept | ForEach-Object -Process { '{0} (last {1}, stale {2})' -f $_.level, $_.lastLevel, $_.stale }) -join ', '); expected Not read, last on time, stale"
        $errors += @(Get-Content -LiteralPath $dashboard.Log | Where-Object -FilterScript { $_ -match $logFailure })
        Assert-That -Condition ($errors.Count -eq 0) -Message "The protection steps' dashboard logged $($errors.Count) error(s), first: $($errors | Select-Object -First 1)"
    }
    catch {
        $problems.Add("Protection steps: $($_.Exception.Message)")
    }
    finally {
        if ($null -ne $dashboard) { Stop-FixtureDashboard -Dashboard $dashboard }
    }
}

# ----- Impacted volumes and partner health ---------------------------------------------------------------------
# A fourth dashboard on array2 with array4, the partner its volcoll-3 replicates to (so the partner is monitored and
# cross-checked), each step after a detail round: on time with every partner healthy; the partner paused (its
# replication stops: warning, "behind: partner paused") with one member reporting itself a downstream replica; the
# partner unreachable; and one volume's own last replicated snapshot 30 hours behind the rest of an on-time collection.
# Impacted volumes are every online, upstream volume of a collection at warning or critical (volcoll-3's vol-170,
# vol-225 and vol-157 are offline), plus a single volume lagging the rest; none in an on-time collection otherwise.

$partnerScenarios = @(
    @{ Fixture = 'array2'; Faults = @(); Target = $targets[0] }
    @{ Fixture = 'array4'; Faults = @(); Target = $(if ($targets.Count -ge 2) { $targets[1] }) }
)
if ($targets.Count -lt 2) { Write-Warning 'Only one name answers a ping here; skipping the impacted volume and partner steps.' }
elseif (@($partnerScenarios | Where-Object -FilterScript { -not (Test-Path -LiteralPath (Join-Path -Path $FixturePath -ChildPath $_.Fixture) -PathType Container) }).Count -eq 0) {
    $partnerWork = Join-Path -Path $work -ChildPath 'partner'
    $dashboard   = $null
    $upstream    = $partnerScenarios[0]
    try {
        $null = New-Item -Path $partnerWork -ItemType Directory
        Start-FixtureDashboard -Work $partnerWork -Scenarios $partnerScenarios
        Wait-FirstCollection
        foreach ($step in @(
                @{ Faults = @(); Level = 'ok'; Paused = $false; Alive = $true; Reason = $null; Impacted = '' }
                @{ Faults = @('partnerpaused', 'replica'); Level = 'warning'; Paused = $true; Alive = $true; Reason = 'behind: partner paused'; Impacted = 'vol-119,vol-132,vol-141,vol-187' }
                @{ Faults = @('partnerdown'); Level = 'warning'; Paused = $false; Alive = $false; Reason = 'behind: partner unreachable'; Impacted = 'vol-119,vol-132,vol-141,vol-187,vol-199' }
                @{ Faults = @('vollag'); Level = 'ok'; Paused = $false; Alive = $true; Reason = $null; Impacted = 'vol-119'; Outlier = 'vol-119' }
            )) {
            $upstream.Faults = $step.Faults
            Set-FixturePlan -Path $dashboard.PlanFile -Scenarios $partnerScenarios
            Invoke-DetailRound
            $label = "Partner step [$($step.Faults -join ',')]"
            $fleetProtection = Get-Api -Path '/api/protection'
            $found = @($fleetProtection.collections | Where-Object -FilterScript { $_.array -eq $upstream.Target -and $_.name -eq 'volcoll-3' })
            Assert-That -Condition ($found.Count -eq 1) -Message "${label}: /api/protection lists array2's volcoll-3 $($found.Count) times"
            if ($found.Count -ne 1) { continue }
            $c = $found[0]
            Assert-That -Condition ($c.level -eq $step.Level) -Message "${label}: volcoll-3 is $($c.level), expected $($step.Level)"
            Assert-That -Condition ($null -ne $c.partnerHealth -and $c.partnerHealth.name -eq 'array4' -and $c.partnerHealth.paused -eq $step.Paused -and $c.partnerHealth.alive -eq $step.Alive) -Message "${label}: volcoll-3's partner health is $($c.partnerHealth | ConvertTo-Json -Compress); expected array4, paused $($step.Paused), alive $($step.Alive)"
            Assert-That -Condition ("$($c.reason)" -eq "$($step.Reason)") -Message "${label}: volcoll-3's reason is '$($c.reason)', expected '$($step.Reason)'"
            $impacted = (@($c.impacted | ForEach-Object -Process { $_.name } | Sort-Object) -join ',')
            Assert-That -Condition ($impacted -eq $step.Impacted) -Message "${label}: volcoll-3's impacted volumes are '$impacted', expected '$($step.Impacted)'"
            foreach ($v in @($c.impacted)) {
                if ($step.ContainsKey('Outlier') -and $v.name -eq $step.Outlier) {
                    Assert-That -Condition ($v.outlier -and [math]::Abs($v.lag - 30 * 3600) -lt 600) -Message "${label}: lagging $($v.name) is listed with outlier $($v.outlier), lag $($v.lag) s; expected its own lag, about 30 hours"
                }
                else {
                    Assert-That -Condition (-not $v.outlier -and [math]::Abs($v.lag - 14 * 3600) -lt 600) -Message "${label}: $($v.name) is listed with outlier $($v.outlier), lag $($v.lag) s; expected the collection's lag, about 14 hours"
                }
            }
            # The volume list carries each judged volume's lag and protection level (what lag:>6h and protection:warning
            # search): an impacted one its lag and the collection's level, a lagging one its own and warning; an
            # offline volume or a replica none, as volumes outside any collection.
            $listed = @{}
            foreach ($v in @((Get-Api -Path '/api/volumes').volumes | Where-Object -FilterScript { $_.a -eq $upstream.Target })) { $listed[$v.n] = $v }
            foreach ($name in 'vol-119', 'vol-132', 'vol-170', 'vol-199', 'vol-91') {
                $v = $listed[$name]
                $wantLevel = if ($name -in 'vol-170', 'vol-91' -or ($name -eq 'vol-199' -and $step.Faults -contains 'replica')) { $null }
                             elseif ($name -eq 'vol-119' -and $step.ContainsKey('Outlier')) { 'warning' }
                             else { $step.Level }
                $wantHours = if ($null -eq $wantLevel) { $null } elseif ($name -eq 'vol-119' -and $step.ContainsKey('Outlier')) { 30 } elseif ($step.Level -eq 'warning') { 14 } else { 0 }
                $lagOk = if ($null -eq $wantHours) { $null -eq $v.lag } elseif ($wantHours) { [math]::Abs($v.lag - $wantHours * 3600) -lt 600 } else { $null -ne $v.lag -and $v.lag -lt 6 * 3600 }
                Assert-That -Condition ($null -ne $v -and "$($v.pl)" -eq "$wantLevel" -and $lagOk) -Message "${label}: /api/volumes $name has protection level '$($v.pl)', lag $($v.lag) s; expected '$wantLevel', $(if ($null -eq $wantHours) { 'no lag' } elseif ($wantHours) { "about $wantHours hours" } else { 'under 6 hours' })"
            }

            # The partner is monitored: the cross-check names it and its state as this dashboard sees it.
            Assert-That -Condition ($c.partnerHealth.array -eq $partnerScenarios[1].Target -and $c.partnerHealth.arrayStatus -eq 'Up') -Message "${label}: volcoll-3's partner cross-check is array '$($c.partnerHealth.array)' ($($c.partnerHealth.arrayStatus)); expected $($partnerScenarios[1].Target), Up"
            # array2's other collection replicating to array4 is affected by the same partner; one to an unmonitored partner isn't cross-checked.
            $sync = @($fleetProtection.collections | Where-Object -FilterScript { $_.array -eq $upstream.Target -and $_.name -eq 'volcoll-2' }) | Select-Object -First 1
            Assert-That -Condition ($null -ne $sync -and $sync.partnerHealth.name -eq 'owned-by-group-1' -and $null -eq $sync.partnerHealth.array) -Message "${label}: synchronous volcoll-2's partner health is $($sync.partnerHealth | ConvertTo-Json -Compress); expected owned-by-group-1, not monitored"
        }
        $errors = @(Get-Content -LiteralPath $dashboard.Log | Where-Object -FilterScript { $_ -match $logFailure })
        Assert-That -Condition ($errors.Count -eq 0) -Message "The partner steps' dashboard logged $($errors.Count) error(s), first: $($errors | Select-Object -First 1)"
    }
    catch {
        $problems.Add("Partner steps: $($_.Exception.Message)")
    }
    finally {
        if ($null -ne $dashboard) { Stop-FixtureDashboard -Dashboard $dashboard }
    }
}

# ----- An unreadable array's last known alarms -------------------------------------------------------------------
# A dashboard on array1 with one alarm (its only one, the fault's), then its login rejected: the row keeps its last known alarm (DataStale),
# and /api/status still sends Alarms as a list, as the page's Alarms panel iterates it.

$staleScenario = @{ Fixture = 'array1'; Faults = @('alarm'); Target = $targets[0] }
if (Test-Path -LiteralPath (Join-Path -Path $FixturePath -ChildPath $staleScenario.Fixture) -PathType Container) {
    $staleWork = Join-Path -Path $work -ChildPath 'stale-alarms'
    $dashboard = $null
    try {
        $null = New-Item -Path $staleWork -ItemType Directory
        Start-FixtureDashboard -Work $staleWork -Scenarios @($staleScenario)
        Wait-FirstCollection
        $readCount = @(@(((Get-Page -Path '/api/status').Content | ConvertFrom-Json).arrays)[0].Alarms).Count
        Assert-That -Condition ($readCount -eq 1) -Message "array1 with the alarm fault reads $readCount alarms, expected 1 (the case under test)"
        $staleScenario.Faults = @('alarm', 'login')
        Set-FixturePlan -Path $dashboard.PlanFile -Scenarios @($staleScenario)
        Wait-Until -What 'the login to be rejected' -Condition {
            $now = (Get-Page -Path '/api/status').Content | ConvertFrom-Json
            if (@($now.arrays | Where-Object -FilterScript { $_.Status -eq 'LoginFailed' }).Count) { return $true }
            if (-not $now.collecting) { $null = Get-Page -Path '/api/status?refresh=1' }
            $false
        }
        $row = @(((Get-Page -Path '/api/status').Content | ConvertFrom-Json).arrays)[0]
        Assert-That -Condition ($row.DataStale -and $row.Alarms -is [array] -and @($row.Alarms).Count -eq 1) -Message "An unreadable array's last known alarm is sent as $(if ($null -eq $row.Alarms) { 'null' } else { $row.Alarms.GetType().Name }) (DataStale $($row.DataStale)), expected a list of 1"

        # A cache file from before the fix holds that alarm as a lone object: loaded, it's a list again.
        Stop-FixtureDashboard -Dashboard $dashboard
        $cacheFile = Join-Path -Path $staleWork -ChildPath 'cache.json'
        $cache = Get-Content -LiteralPath $cacheFile -Raw | ConvertFrom-Json
        $cache.arrays[0].Alarms = @($cache.arrays[0].Alarms)[0]
        Set-Content -LiteralPath $cacheFile -Value ($cache | ConvertTo-Json -Depth 8)
        Start-FixtureDashboard -Work $staleWork -Scenarios @($staleScenario)
        Wait-Until -What 'the server to start' -Condition { (Get-Page -Path '/api/status').StatusCode -eq 200 }
        $row = @(((Get-Page -Path '/api/status').Content | ConvertFrom-Json).arrays)[0]
        Assert-That -Condition ($row.Alarms -is [array] -and @($row.Alarms).Count -eq 1) -Message "From a cache file holding one alarm as an object, it's sent as $(if ($null -eq $row.Alarms) { 'null' } else { $row.Alarms.GetType().Name }), expected a list of 1"
    }
    catch {
        $problems.Add("Stale alarms: $($_.Exception.Message)")
    }
    finally {
        if ($null -ne $dashboard) { Stop-FixtureDashboard -Dashboard $dashboard }
    }
}

# ----- Protection alerts ---------------------------------------------------------------------------------------
# A fifth dashboard on array1, email on through the fake relay, volcoll-2's partner paused from the start: the first
# judged round sends one baseline email listing volcoll-2 (warning, behind: partner paused, its impacted volumes),
# and nothing more on an unchanged round or after a restart. Then each change of volcoll-2's level is one email and
# an unchanged round none; with -NotifyLevel Critical only criticals and the recovery after one; and without
# protection in -NotifyKinds none at all.

function Test-ProtectionAlertStep {
    # Runs a detail round per step with its faults on $Scenario, and checks it emailed one change (Change: the email's
    # level, Text: the event, Lag: the detail's lag) or nothing (Change $null).
    param($Relay, [hashtable]$Scenario, [object[]]$Steps, [string]$Label)
    foreach ($step in $Steps) {
        $stepLabel = "$Label [$($step.Faults -join ',')]"
        $before = @(Get-RelayMessage -Relay $Relay).Count
        $Scenario.Faults = $step.Faults
        Set-FixturePlan -Path $script:dashboard.PlanFile -Scenarios @($Scenario)
        Invoke-DetailRound
        $new = @(Wait-RelayMessage -Relay $Relay | Select-Object -Skip $before)
        Assert-That -Condition ($new.Count -eq [int]($null -ne $step.Change)) -Message "${stepLabel}: $($new.Count) email(s), expected $([int]($null -ne $step.Change)): $(@($new | ForEach-Object -Process { $_.Subject }) -join '; ')"
        if ($null -eq $step.Change -or $new.Count -ne 1) { continue }
        $mail = $new[0]
        Assert-That -Condition ($mail.Subject -notmatch 'baseline' -and $mail.Body -match "$($step.Change)\s.*\[protection\]\s+$([regex]::Escape($step.Text))\r?\n\s+Lag $($step.Lag)\b") -Message "${stepLabel}: the email doesn't report '$($step.Text)' as $($step.Change), lag $($step.Lag): $($mail.Body)"
        $impacted = $mail.Body -match 'Impacted volumes: vol-31, vol-32, vol-34'
        Assert-That -Condition ($impacted -eq ($step.Change -ne 'Cleared')) -Message "${stepLabel}: the email $(if ($impacted) { 'lists' } else { "doesn't list" }) the impacted volumes: $($mail.Body)"
    }
}

$protectionScenario = @{ Fixture = 'array1'; Faults = @('partnerpaused'); Target = $targets[0] }
if (Test-Path -LiteralPath (Join-Path -Path $FixturePath -ChildPath $protectionScenario.Fixture) -PathType Container) {
    $protectionWork = Join-Path -Path $work -ChildPath 'protection-alerts'
    $mailTo    = 'storage-team@example.com'
    $relay     = $null
    $dashboard = $null
    $errors    = @()
    try {
        $null  = New-Item -Path $protectionWork -ItemType Directory
        $relay = Start-FakeSmtpRelay
        $mailArguments = "-SmtpServer localhost -SmtpPort $($relay.Port) -MailTo $mailTo"
        Start-FixtureDashboard -Work $protectionWork -Scenarios @($protectionScenario) -Arguments $mailArguments
        Wait-FirstCollection
        Wait-Until -What 'the baseline email' -Condition { @(Get-RelayMessage -Relay $relay).Count }
        Invoke-DetailRound
        $sent = @(Wait-RelayMessage -Relay $relay)
        Assert-That -Condition ($sent.Count -eq 1) -Message "The first judged round and an unchanged one sent $($sent.Count) emails, expected 1 baseline email: $(@($sent | ForEach-Object -Process { $_.Subject }) -join '; ')"
        $baseline = $sent[0]
        Assert-That -Condition ($baseline.Subject -match 'Protection baseline') -Message "The baseline email's subject is '$($baseline.Subject)'"
        Assert-That -Condition ($baseline.Body -match 'volcoll-2 is Warning' -and $baseline.Body -notmatch 'volcoll-1') -Message "The baseline email doesn't list only volcoll-2 (warning): $($baseline.Body)"
        Assert-That -Condition ($baseline.Body -match 'behind: partner paused' -and $baseline.Html -match 'behind: partner paused') -Message "The baseline email doesn't give the partner reason: $($baseline.Body)"
        Assert-That -Condition ($baseline.Body -match 'vol-31, vol-32, vol-34' -and $baseline.Html -match 'vol-31, vol-32, vol-34') -Message "The baseline email doesn't list the impacted volumes: $($baseline.Body)"
        Assert-That -Condition ($baseline.Body -match 'Lag 14h') -Message "The baseline email doesn't give the lag: $($baseline.Body)"

        # A restart doesn't send the baseline again.
        Stop-FixtureDashboard -Dashboard $dashboard
        Start-FixtureDashboard -Work $protectionWork -Scenarios @($protectionScenario) -Arguments $mailArguments
        Wait-FirstCollection
        Invoke-DetailRound
        $sent = @(Wait-RelayMessage -Relay $relay)
        Assert-That -Condition ($sent.Count -eq 1) -Message "After a restart, $($sent.Count - 1) more email(s) were sent, expected none: $(@($sent | Select-Object -Skip 1 | ForEach-Object -Process { $_.Subject }) -join '; ')"

        # Changes only. The first recovery comes after the restart, so who was emailed about the warning is kept across it.
        Test-ProtectionAlertStep -Relay $relay -Scenario $protectionScenario -Label 'Protection alerts' -Steps @(
            @{ Faults = @(); Change = 'Cleared'; Text = 'volcoll-2: Warning -> On time'; Lag = '\d+[mh]' }
            @{ Faults = @(); Change = $null }
            @{ Faults = @('replbehind'); Change = 'Warning'; Text = 'volcoll-2: On time -> Warning (behind)'; Lag = '14h' }
            @{ Faults = @('replcritical'); Change = 'Critical'; Text = 'volcoll-2: Warning -> Critical (behind)'; Lag = '30h' }
            @{ Faults = @('replcritical'); Change = $null }
            @{ Faults = @(); Change = 'Cleared'; Text = 'volcoll-2: Critical -> On time'; Lag = '\d+[mh]' }
        )

        # Each change is in the event timeline, as a protection event about volcoll-2 with its detail, and protection is
        # one of the kinds the Events panel's filter hint names.
        $timeline = Get-Api -Path '/api/events?days=1'
        Assert-That -Condition ((@($timeline.kinds) -join ',') -eq 'status,capacity,alarm,hardware,performance,protection') -Message "/api/events lists kinds '$(@($timeline.kinds) -join ',')'"
        $recorded = @($timeline.events | Where-Object -FilterScript { $_.kind -eq 'protection' -and $_.subject -eq 'volcoll-2' })
        Assert-That -Condition ($recorded.Count -eq 4 -and @($recorded | Where-Object -FilterScript { $_.detail -like 'Lag *' }).Count -eq 4) -Message "/api/events has $($recorded.Count) protection events about volcoll-2, expected 4 with a lag: $(@($recorded | ForEach-Object -Process { '{0} [{1}]' -f $_.text, $_.detail }) -join '; ')"
        $errors += @(Get-Content -LiteralPath $dashboard.Log | Where-Object -FilterScript { $_ -match $logFailure })
        Stop-FixtureDashboard -Dashboard $dashboard

        # -NotifyLevel Critical: a baseline of warnings only sends nothing, nor does critical -> warning; the recovery
        # after a critical that was emailed is.
        $criticalWork = Join-Path -Path $work -ChildPath 'protection-critical'
        $null = New-Item -Path $criticalWork -ItemType Directory
        $before = @(Get-RelayMessage -Relay $relay).Count
        $protectionScenario.Faults = @('replbehind')
        Start-FixtureDashboard -Work $criticalWork -Scenarios @($protectionScenario) -Arguments "$mailArguments -NotifyLevel Critical"
        Wait-FirstCollection
        $sent = @(Wait-RelayMessage -Relay $relay)
        Assert-That -Condition ($sent.Count -eq $before) -Message "With -NotifyLevel Critical, a baseline of warnings sent $($sent.Count - $before) email(s), expected none"
        Test-ProtectionAlertStep -Relay $relay -Scenario $protectionScenario -Label 'Protection alerts at -NotifyLevel Critical' -Steps @(
            @{ Faults = @('replcritical'); Change = 'Critical'; Text = 'volcoll-2: Warning -> Critical (behind)'; Lag = '30h' }
        )
        # A restart without the cache file (no judgement to compare with) goes by what was emailed: still critical is no
        # change, so nothing is emailed; its recovery still is.
        $errors += @(Get-Content -LiteralPath $dashboard.Log | Where-Object -FilterScript { $_ -match $logFailure })
        Stop-FixtureDashboard -Dashboard $dashboard
        Remove-Item -LiteralPath (Join-Path -Path $criticalWork -ChildPath 'cache.json')
        $before = @(Get-RelayMessage -Relay $relay).Count
        Start-FixtureDashboard -Work $criticalWork -Scenarios @($protectionScenario) -Arguments "$mailArguments -NotifyLevel Critical"
        Wait-FirstCollection
        $sent = @(Wait-RelayMessage -Relay $relay)
        Assert-That -Condition ($sent.Count -eq $before) -Message "After a restart without the cache, a still-critical collection sent $($sent.Count - $before) email(s), expected none: $(@($sent | Select-Object -Skip $before | ForEach-Object -Process { $_.Subject }) -join '; ')"
        Test-ProtectionAlertStep -Relay $relay -Scenario $protectionScenario -Label 'Protection alerts at -NotifyLevel Critical, after losing the cache' -Steps @(
            @{ Faults = @('replbehind'); Change = $null }
            @{ Faults = @(); Change = 'Cleared'; Text = 'volcoll-2: Warning -> On time'; Lag = '\d+[mh]' }
            @{ Faults = @('replbehind'); Change = $null }
        )
        # Again without the cache, now at warning (never emailed at this level): no change, so nothing is recorded either.
        $changes = { @((Get-Api -Path '/api/events?days=1').events | Where-Object -FilterScript { $_.kind -eq 'protection' -and $_.subject -eq 'volcoll-2' }).Count }
        $recordedBefore = & $changes
        $errors += @(Get-Content -LiteralPath $dashboard.Log | Where-Object -FilterScript { $_ -match $logFailure })
        Stop-FixtureDashboard -Dashboard $dashboard
        Remove-Item -LiteralPath (Join-Path -Path $criticalWork -ChildPath 'cache.json')
        Start-FixtureDashboard -Work $criticalWork -Scenarios @($protectionScenario) -Arguments "$mailArguments -NotifyLevel Critical"
        Wait-FirstCollection
        $recordedAfter = & $changes
        Assert-That -Condition ($recordedAfter -eq $recordedBefore) -Message "After a restart without the cache, a collection still at warning added $($recordedAfter - $recordedBefore) protection event(s), expected none"
        $errors += @(Get-Content -LiteralPath $dashboard.Log | Where-Object -FilterScript { $_ -match $logFailure })
        Stop-FixtureDashboard -Dashboard $dashboard

        # Without protection in -NotifyKinds: no baseline email and no change emailed, though the change is recorded.
        $quietWork = Join-Path -Path $work -ChildPath 'protection-quiet'
        $null = New-Item -Path $quietWork -ItemType Directory
        $before = @(Get-RelayMessage -Relay $relay).Count
        $protectionScenario.Faults = @('replbehind')
        Start-FixtureDashboard -Work $quietWork -Scenarios @($protectionScenario) -Arguments "$mailArguments -NotifyKinds status,capacity,alarm,hardware,performance"
        Wait-FirstCollection
        $protectionScenario.Faults = @('replcritical')
        Set-FixturePlan -Path $dashboard.PlanFile -Scenarios @($protectionScenario)
        Invoke-DetailRound
        $sent = @(Wait-RelayMessage -Relay $relay)
        Assert-That -Condition ($sent.Count -eq $before) -Message "Without protection in -NotifyKinds, $($sent.Count - $before) email(s) were sent, expected none: $(@($sent | Select-Object -Skip $before | ForEach-Object -Process { $_.Subject }) -join '; ')"
        $recorded = @((Get-Api -Path '/api/events?days=1').events | Where-Object -FilterScript { $_.kind -eq 'protection' -and $_.text -like 'volcoll-2: Warning -> Critical*' })
        Assert-That -Condition ($recorded.Count -eq 1) -Message "Without protection in -NotifyKinds, /api/events has $($recorded.Count) 'Warning -> Critical' events for volcoll-2, expected 1"

        $errors += @(Get-Content -LiteralPath $dashboard.Log | Where-Object -FilterScript { $_ -match $logFailure })
        Assert-That -Condition ($errors.Count -eq 0) -Message "The protection alert runs' dashboards logged $($errors.Count) error(s), first: $($errors | Select-Object -First 1)"
    }
    catch {
        $problems.Add("Protection alerts: $($_.Exception.Message)")
    }
    finally {
        if ($null -ne $dashboard) { Stop-FixtureDashboard -Dashboard $dashboard }
        Stop-FakeSmtpRelay -Relay $relay
    }
}

# ----- Silences --------------------------------------------------------------------------------------------------
# A sixth dashboard on array1, email on through the fake relay, everything on time at first (an empty baseline). The
# silence route refuses a silence with no reason, one until more than 90 days ahead and one on an unknown collection;
# a silence set on volcoll-2 shows on /api/protection and is kept across a restart. Silenced, volcoll-2 going to
# warning and critical emails nothing; its recovery emails Cleared and ends the silence. A silence that expires (its
# until rewritten into the past while the dashboard is stopped) on volcoll-2 at warning sends one email, and no more.
# Unsilencing by hand ends a silence.

function Send-Silence {
    # POSTs a silence request (a hashtable) to the dashboard last started; returns the response.
    param([hashtable]$Body)
    Invoke-WebRequest -Uri ($script:dashboard.Base + '/api/protection/silence') -Method POST -ContentType 'application/json' `
        -Body ($Body | ConvertTo-Json) -SkipHttpErrorCheck -TimeoutSec 30
}

function Get-CollectionSilence {
    # volcoll-2's silence on /api/protection ($null when it has none).
    $listed = @((Get-Api -Path '/api/protection').collections | Where-Object -FilterScript { $_.name -eq 'volcoll-2' })
    if ($listed.Count -ne 1) { throw "/api/protection lists volcoll-2 $($listed.Count) times" }
    $silence = $listed[0].PSObject.Properties['silence']
    if ($null -ne $silence) { $silence.Value }
}

$silenceScenario = @{ Fixture = 'array1'; Faults = @(); Target = $targets[0] }
if (Test-Path -LiteralPath (Join-Path -Path $FixturePath -ChildPath $silenceScenario.Fixture) -PathType Container) {
    $silenceWork = Join-Path -Path $work -ChildPath 'silences'
    $mailTo    = 'storage-team@example.com'
    $relay     = $null
    $dashboard = $null
    $errors    = @()
    try {
        $null  = New-Item -Path $silenceWork -ItemType Directory
        $relay = Start-FakeSmtpRelay
        $mailArguments = "-SmtpServer localhost -SmtpPort $($relay.Port) -MailTo $mailTo"
        Start-FixtureDashboard -Work $silenceWork -Scenarios @($silenceScenario) -Arguments $mailArguments
        Wait-FirstCollection
        $array = $silenceScenario.Target

        foreach ($refusal in @(
                @{ Why = 'no reason'; Body = @{ array = $array; collection = 'volcoll-2' } }
                @{ Why = 'a blank reason'; Body = @{ array = $array; collection = 'volcoll-2'; reason = '  ' } }
                @{ Why = 'until 91 days ahead'; Body = @{ array = $array; collection = 'volcoll-2'; reason = 'Partner move'; until = (Get-Date).AddDays(91).ToString('yyyy-MM-dd') } }
                @{ Why = 'until in the past'; Body = @{ array = $array; collection = 'volcoll-2'; reason = 'Partner move'; until = (Get-Date).AddDays(-1).ToString('yyyy-MM-dd') } }
                @{ Why = 'until not a date'; Body = @{ array = $array; collection = 'volcoll-2'; reason = 'Partner move'; until = 'soon' } }
                @{ Why = 'an unknown collection'; Body = @{ array = $array; collection = 'no-such-collection'; reason = 'Partner move' } }
                @{ Why = 'an unknown array'; Body = @{ array = 'no-such-array'; collection = 'volcoll-2'; reason = 'Partner move' } }
                @{ Why = 'a removal with no silence'; Body = @{ array = $array; collection = 'volcoll-2'; remove = $true } }
                @{ Why = 'a removal on an unknown collection'; Body = @{ array = $array; collection = 'no-such-collection'; remove = $true } }
            )) {
            $r = Send-Silence -Body $refusal.Body
            Assert-That -Condition ($r.StatusCode -eq 400) -Message "A silence with $($refusal.Why) answered $($r.StatusCode), expected 400: $($r.Content)"
        }
        Assert-That -Condition ($null -eq (Get-CollectionSilence)) -Message 'A refused silence still shows on /api/protection'

        # Set with the default until (30 days) and shown, then kept across a restart.
        $r = Send-Silence -Body @{ array = $array; collection = 'volcoll-2'; reason = 'Partner move' }
        Assert-That -Condition ($r.StatusCode -eq 200) -Message "Setting a silence answered $($r.StatusCode): $($r.Content)"
        $silence = Get-CollectionSilence
        $days = if ($null -ne $silence) { ([DateTimeOffset]::FromUnixTimeSeconds([long]$silence.until) - [DateTimeOffset]::UtcNow).TotalDays } else { 0 }
        Assert-That -Condition ($null -ne $silence -and $silence.reason -eq 'Partner move' -and $days -gt 29 -and $days -le 31 -and $silence.set) -Message "volcoll-2's silence on /api/protection is $($silence | ConvertTo-Json -Compress), expected 'Partner move' for 30 days"
        Stop-FixtureDashboard -Dashboard $dashboard
        Start-FixtureDashboard -Work $silenceWork -Scenarios @($silenceScenario) -Arguments $mailArguments
        Wait-FirstCollection
        $kept = Get-CollectionSilence
        Assert-That -Condition ($null -ne $kept -and $kept.reason -eq 'Partner move' -and $kept.until -eq $silence.until) -Message "After a restart, volcoll-2's silence is $($kept | ConvertTo-Json -Compress)"

        # Silenced: going to warning, then critical, emails nothing, though both are recorded and counted; recovery
        # emails Cleared (never emailed about it, so outside the usual rule) and ends the silence.
        $before = @(Wait-RelayMessage -Relay $relay).Count
        Assert-That -Condition ($before -eq 0) -Message "An on-time baseline sent $before email(s): $(@(Get-RelayMessage -Relay $relay | ForEach-Object -Process { $_.Subject }) -join '; ')"
        Test-ProtectionAlertStep -Relay $relay -Scenario $silenceScenario -Label 'Silenced' -Steps @(
            @{ Faults = @('replbehind'); Change = $null }
            @{ Faults = @('replcritical'); Change = $null }
        )
        $counts = (Get-Api -Path '/api/status').protection
        Assert-That -Condition ($counts.critical -eq 1) -Message "/api/status counts $($counts.critical) critical collections with volcoll-2 silenced at critical, expected 1"
        # Silenced, it's still in the summaries: in the fleet's Needs attention, marked with the reason and until date.
        $fleet = Get-Api -Path '/api/summary/fleet'
        $item = @($fleet.attention.items | Where-Object -FilterScript { $_.area -eq 'protection' -and $_.PSObject.Properties['collection'] -and $_.collection -eq 'volcoll-2' })
        Assert-That -Condition ($item.Count -eq 1 -and $item[0].level -eq 'crit' -and $item[0].note -like 'Silenced: Partner move, until *') -Message "Silenced volcoll-2 in the fleet's Needs attention: $($item | ConvertTo-Json -Compress -Depth 4)"
        Assert-That -Condition ($fleet.protection.silenced -eq 1) -Message "The fleet summary counts $($fleet.protection.silenced) silenced collections, expected 1"
        $listed = @((Get-Api -Path "/api/summary?array=$([uri]::EscapeDataString($array))").protection.replication.collections | Where-Object -FilterScript { $_.name -eq 'volcoll-2' })
        Assert-That -Condition ($listed.Count -eq 1 -and $listed[0].silence.reason -eq 'Partner move' -and $listed[0].silence.untilDate) -Message "Silenced volcoll-2 in the array's summary: $($listed | ConvertTo-Json -Compress -Depth 4)"
        $recorded = @((Get-Api -Path '/api/events?days=1').events | Where-Object -FilterScript { $_.kind -eq 'protection' -and $_.text -like 'volcoll-2: * -> *' })
        Assert-That -Condition ($recorded.Count -eq 2) -Message "/api/events has $($recorded.Count) level changes for silenced volcoll-2, expected 2"
        Test-ProtectionAlertStep -Relay $relay -Scenario $silenceScenario -Label 'Silenced, recovering' -Steps @(
            @{ Faults = @(); Change = 'Cleared'; Text = 'volcoll-2: Critical -> On time'; Lag = '\d+[mh]' }
        )
        Assert-That -Condition ($null -eq (Get-CollectionSilence)) -Message 'A silence still holds after its collection recovered'

        # An expired silence on a collection still at warning: one email saying so, then nothing more.
        # The page sends the day picked and the end of that day where the browser is (untilAt): the silence runs to that
        # moment and shows that day, wherever the browser is; one where the browser's day is already the server's
        # tomorrow (UTC+14), or still its yesterday (UTC-12), is today there.
        foreach ($hours in 14, -12) {
            $offset = [TimeSpan]::FromHours($hours)
            $there  = [DateTimeOffset]::UtcNow.ToOffset($offset)
            $endAt  = [DateTimeOffset]::new($there.Date.AddDays(1).AddSeconds(-1), $offset).ToUnixTimeSeconds()
            $r = Send-Silence -Body @{ array = $array; collection = 'volcoll-2'; reason = 'Partner move'; until = $there.ToString('yyyy-MM-dd'); untilAt = $endAt }
            $got = Get-CollectionSilence
            Assert-That -Condition ($r.StatusCode -eq 200 -and $got.untilDate -eq $there.ToString('yyyy-MM-dd') -and $got.until -eq $endAt) -Message "A silence until today at UTC$($hours.ToString('+0;-0')) answered $($r.StatusCode) and shows $($got | ConvertTo-Json -Compress), expected $($there.ToString('yyyy-MM-dd')) ending at $endAt"
        }
        foreach ($refusal in @(
                @{ Why = 'an untilAt already past'; Body = @{ array = $array; collection = 'volcoll-2'; reason = 'Partner move'; until = (Get-Date).ToString('yyyy-MM-dd'); untilAt = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 60 } }
                @{ Why = 'an untilAt days away from its date'; Body = @{ array = $array; collection = 'volcoll-2'; reason = 'Partner move'; until = (Get-Date).ToString('yyyy-MM-dd'); untilAt = [DateTimeOffset]::UtcNow.AddDays(5).ToUnixTimeSeconds() } }
            )) {
            $r = Send-Silence -Body $refusal.Body
            Assert-That -Condition ($r.StatusCode -eq 400) -Message "A silence with $($refusal.Why) answered $($r.StatusCode), expected 400: $($r.Content)"
        }
        $r = Send-Silence -Body @{ array = $array; collection = 'volcoll-2'; reason = 'Partner move'; until = (Get-Date).AddDays(5).ToString('yyyy-MM-dd') }
        Assert-That -Condition ($r.StatusCode -eq 200 -and (Get-CollectionSilence).untilDate -eq (Get-Date).AddDays(5).ToString('yyyy-MM-dd')) -Message "Setting a silence with an until answered $($r.StatusCode) ($((Get-CollectionSilence).untilDate)): $($r.Content)"
        Test-ProtectionAlertStep -Relay $relay -Scenario $silenceScenario -Label 'Silenced again' -Steps @(@{ Faults = @('replbehind'); Change = $null })
        Stop-FixtureDashboard -Dashboard $dashboard
        $silenceFile = Join-Path -Path $silenceWork -ChildPath 'silences.json'
        $stored = Get-Content -LiteralPath $silenceFile -Raw | ConvertFrom-Json
        foreach ($s in @($stored.silences)) { $s.until = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 60 }
        Set-Content -LiteralPath $silenceFile -Value ($stored | ConvertTo-Json -Depth 3)
        $before = @(Get-RelayMessage -Relay $relay).Count
        Start-FixtureDashboard -Work $silenceWork -Scenarios @($silenceScenario) -Arguments $mailArguments
        Wait-FirstCollection
        Invoke-DetailRound
        Assert-That -Condition ($null -eq (Get-CollectionSilence)) -Message 'An expired silence still shows on /api/protection after a detail round'
        $new = @(Wait-RelayMessage -Relay $relay | Select-Object -Skip $before)
        Assert-That -Condition ($new.Count -eq 1 -and $new[0].Body -match 'Warning\s.*\[protection\]\s+volcoll-2: silence expired, still Warning \(behind\)') -Message "An expired silence on a collection at warning sent $($new.Count) email(s), expected 1 saying so: $(@($new | ForEach-Object -Process { $_.Body }) -join ' / ')"
        Test-ProtectionAlertStep -Relay $relay -Scenario $silenceScenario -Label 'After the silence expired' -Steps @(@{ Faults = @('replbehind'); Change = $null })

        # Unsilenced by hand.
        $r = Send-Silence -Body @{ array = $array; collection = 'volcoll-2'; reason = 'Partner move' }
        Assert-That -Condition ($r.StatusCode -eq 200 -and $null -ne (Get-CollectionSilence)) -Message "Silencing volcoll-2 again answered $($r.StatusCode): $($r.Content)"
        $r = Send-Silence -Body @{ array = $array; collection = 'volcoll-2'; remove = $true }
        Assert-That -Condition ($r.StatusCode -eq 200 -and $null -eq (Get-CollectionSilence)) -Message "Unsilencing volcoll-2 answered $($r.StatusCode) and left it $(if ($null -eq (Get-CollectionSilence)) { 'unsilenced' } else { 'silenced' }): $($r.Content)"
        $errors += @(Get-Content -LiteralPath $dashboard.Log | Where-Object -FilterScript { $_ -match $logFailure })
        Stop-FixtureDashboard -Dashboard $dashboard

        # -NotifyLevel Critical: a silenced collection's recovery from a warning (which that level never emails) sends
        # nothing; its recovery from a critical held back by the silence sends Cleared.
        $criticalWork = Join-Path -Path $silenceWork -ChildPath 'critical'
        $null = New-Item -Path $criticalWork -ItemType Directory
        $silenceScenario.Faults = @()
        Start-FixtureDashboard -Work $criticalWork -Scenarios @($silenceScenario) -Arguments "$mailArguments -NotifyLevel Critical"
        Wait-FirstCollection
        $r = Send-Silence -Body @{ array = $array; collection = 'volcoll-2'; reason = 'Partner move' }
        Assert-That -Condition ($r.StatusCode -eq 200) -Message "Silencing volcoll-2 at -NotifyLevel Critical answered $($r.StatusCode): $($r.Content)"
        Test-ProtectionAlertStep -Relay $relay -Scenario $silenceScenario -Label 'Silenced at -NotifyLevel Critical' -Steps @(
            @{ Faults = @('replbehind'); Change = $null }
            @{ Faults = @(); Change = $null }
        )
        $r = Send-Silence -Body @{ array = $array; collection = 'volcoll-2'; reason = 'Partner move' }
        Test-ProtectionAlertStep -Relay $relay -Scenario $silenceScenario -Label 'Silenced at -NotifyLevel Critical, through critical' -Steps @(
            @{ Faults = @('replcritical'); Change = $null }
            @{ Faults = @(); Change = 'Cleared'; Text = 'volcoll-2: Critical -> On time'; Lag = '\d+[mh]' }
        )

        $errors += @(Get-Content -LiteralPath $dashboard.Log | Where-Object -FilterScript { $_ -match $logFailure })
        Assert-That -Condition ($errors.Count -eq 0) -Message "The silence runs' dashboards logged $($errors.Count) error(s), first: $($errors | Select-Object -First 1)"
    }
    catch {
        $problems.Add("Silences: $($_.Exception.Message)")
    }
    finally {
        if ($null -ne $dashboard) { Stop-FixtureDashboard -Dashboard $dashboard }
        Stop-FakeSmtpRelay -Relay $relay
    }
}

# ----- Unprotected volumes ------------------------------------------------------------------------------------------
# A seventh dashboard on array1, email on through the fake relay. Its 14 volumes in no volume collection are listed
# as unprotected and never emailed. Then one email per round that changes them: vol-16 leaving volcoll-1
# (unprotected), and back (protected), twice within the repeat window; a new volume with no schedule; volcoll-1, late
# on snapshots, then its schedules keeping no snapshots (a warning for it, not "On time", and its three volumes in
# one email), and back. Unchanged rounds and a restart email nothing. With the volume list unread,
# the last list stays listed, stale, and nothing is emailed. After a restart without the cache file, a change is still
# found (the event file keeps the list) and emailed.

function Test-UnprotectedStep {
    # Runs a detail round per step with its faults on $Scenario, and checks the protection events it emailed (Want:
    # the emailed '<Level> ... [protection] <text>' lines, as regexes, all in one email; none, no email).
    param($Relay, [hashtable]$Scenario, [object[]]$Steps)
    foreach ($step in $Steps) {
        $stepLabel = "Unprotected volumes [$($step.Faults -join ',')]"
        $before = @(Get-RelayMessage -Relay $Relay).Count
        $Scenario.Faults = $step.Faults
        Set-FixturePlan -Path $script:dashboard.PlanFile -Scenarios @($Scenario)
        Invoke-DetailRound
        $new = @(Wait-RelayMessage -Relay $Relay | Select-Object -Skip $before)
        $want = @($step.Want)
        Assert-That -Condition ($new.Count -eq [int]($want.Count -gt 0)) -Message "${stepLabel}: $($new.Count) email(s), expected $([int]($want.Count -gt 0)): $(@($new | ForEach-Object -Process { $_.Body }) -join ' / ')"
        if ($new.Count -ne 1) { continue }
        $lines = @([regex]::Matches($new[0].Body, '(?m)^\S.*\[protection\].*$') | ForEach-Object -Process { $_.Value.TrimEnd() })
        $missing = @($want | Where-Object -FilterScript { $w = $_; -not @($lines | Where-Object -FilterScript { $_ -match $w }).Count })
        Assert-That -Condition ($lines.Count -eq $want.Count -and -not $missing.Count) -Message "${stepLabel}: the email's protection lines are '$($lines -join "' '")', expected $($want.Count) matching '$($want -join "' '")'"
    }
}

$unprotectedScenario = @{ Fixture = 'array1'; Faults = @(); Target = $targets[0] }
if (Test-Path -LiteralPath (Join-Path -Path $FixturePath -ChildPath $unprotectedScenario.Fixture) -PathType Container) {
    $unprotectedWork = Join-Path -Path $work -ChildPath 'unprotected'
    $mailTo    = 'storage-team@example.com'
    $relay     = $null
    $dashboard = $null
    $errors    = @()
    try {
        $null  = New-Item -Path $unprotectedWork -ItemType Directory
        $relay = Start-FakeSmtpRelay
        # The default repeat window: vol-16 is protected again twice, in the same words, within minutes, and both are
        # emailed (protection isn't held back by it).
        $mailArguments = "-SmtpServer localhost -SmtpPort $($relay.Port) -MailTo $mailTo"
        Start-FixtureDashboard -Work $unprotectedWork -Scenarios @($unprotectedScenario) -Arguments $mailArguments
        Wait-FirstCollection
        $array = $unprotectedScenario.Target
        # The array's unprotected volumes on /api/protection.
        $listed = {
            $entry = @((Get-Api -Path '/api/protection').unprotected | Where-Object -FilterScript { $_.array -eq $array }) | Select-Object -First 1
            if ($null -eq $entry) { throw "/api/protection lists no unprotected volumes for $array" }
            $entry
        }
        $names = { param($Entry) (@($Entry.volumes | ForEach-Object -Process { $_.name }) | Sort-Object) -join ',' }
        $loose = 'vol-1,vol-12,vol-19,vol-20,vol-22,vol-24,vol-25,vol-27,vol-28,vol-3,vol-4,vol-5,vol-6,vol-9'

        $clean = & $listed
        $vol1  = @($clean.volumes | Where-Object -FilterScript { $_.name -eq 'vol-1' }) | Select-Object -First 1
        Assert-That -Condition ((& $names $clean) -eq $loose -and $clean.known -and -not $clean.stale -and $vol1.reason -eq 'in no volume collection' -and $null -eq $vol1.collection -and $vol1.usedBytes -gt 0 -and $vol1.connections -eq 60) -Message "array1 lists unprotected volumes $(& $names $clean) (known $($clean.known), stale $($clean.stale)), vol-1 $($vol1 | ConvertTo-Json -Compress); expected $loose, vol-1 in no volume collection with 60 connections"
        $count = (Get-Api -Path '/api/status').protection.unprotected
        Assert-That -Condition ($count -eq 14) -Message "/api/status counts $count unprotected volumes, expected 14"
        $sent = @(Wait-RelayMessage -Relay $relay)
        Assert-That -Condition ($sent.Count -eq 0) -Message "Volumes already unprotected sent $($sent.Count) email(s): $(@($sent | ForEach-Object -Process { $_.Subject }) -join '; ')"

        $three = 'vol-15', 'vol-16', 'vol-17' | ForEach-Object -Process { "Warning\s.*\[protection\]\s+${_}: unprotected, volume collection volcoll-1's schedules keep no snapshots$" }
        $threeBack = 'vol-15', 'vol-16', 'vol-17' | ForEach-Object -Process { "Cleared\s.*\[protection\]\s+${_}: protected, in volume collection volcoll-1$" }
        Test-UnprotectedStep -Relay $relay -Scenario $unprotectedScenario -Steps @(
            @{ Faults = @(); Want = @() }
            @{ Faults = @('unprotected'); Want = @('Warning\s.*\[protection\]\s+vol-16: unprotected, in no volume collection$') }
            @{ Faults = @('unprotected'); Want = @() }
        )
        $errors += @(Get-Content -LiteralPath $dashboard.Log | Where-Object -FilterScript { $_ -match $logFailure })
        Stop-FixtureDashboard -Dashboard $dashboard
        Start-FixtureDashboard -Work $unprotectedWork -Scenarios @($unprotectedScenario) -Arguments $mailArguments
        Wait-FirstCollection
        Test-UnprotectedStep -Relay $relay -Scenario $unprotectedScenario -Steps @(
            @{ Faults = @('unprotected'); Want = @() }
            @{ Faults = @(); Want = @('Cleared\s.*\[protection\]\s+vol-16: protected, in volume collection volcoll-1$') }
            @{ Faults = @('newvolume'); Want = @('Warning\s.*\[protection\]\s+vol-new: unprotected, in no volume collection$') }
            @{ Faults = @('newvolume', 'snapmissed'); Want = @('Warning\s.*\[protection\]\s+volcoll-1: On time -> Warning \(missed snapshots\)$') }
            # Late, then its schedules keep no snapshots: a warning saying so, not "On time".
            @{ Faults = @('newvolume', 'noretain'); Want = @($three) + 'Warning\s.*\[protection\]\s+volcoll-1: Warning -> no snapshot schedule \(its volumes are unprotected\)$' }
        )
        $now = & $listed
        $wantNow = (@($loose -split ',') + 'vol-15', 'vol-16', 'vol-17', 'vol-new' | Sort-Object) -join ','
        Assert-That -Condition ((& $names $now) -eq $wantNow) -Message "With volcoll-1 keeping no snapshots array1 lists $(& $names $now), expected $wantNow"
        $judged = @((Get-Api -Path '/api/volumes').volumes | Where-Object -FilterScript { $_.a -eq $array -and $_.n -eq 'vol-15' }) | Select-Object -First 1
        Assert-That -Condition ($null -ne $judged -and "$($judged.pl)" -eq 'none') -Message "With volcoll-1 keeping no snapshots, /api/volumes gives vol-15 protection level '$($judged.pl)', expected none (unprotected)"

        # The volume list unread: the last list, stale, and nothing emailed; read again, back to what it is.
        $lastRead = & $names $now
        Test-UnprotectedStep -Relay $relay -Scenario $unprotectedScenario -Steps @(@{ Faults = @('newvolume', 'noretain', 'volumefail'); Want = @() })
        $stale = & $listed
        Assert-That -Condition ($stale.known -and $stale.stale -and $stale.asOf -and (& $names $stale) -eq $lastRead) -Message "With the volume list unread array1 lists $(& $names $stale) (known $($stale.known), stale $($stale.stale), as of $($stale.asOf)); expected the last list ($lastRead), stale"
        Test-UnprotectedStep -Relay $relay -Scenario $unprotectedScenario -Steps @(
            @{ Faults = @('newvolume', 'noretain'); Want = @() }
            @{ Faults = @('newvolume'); Want = $threeBack }
        )

        # Without the cache file: the event file's list is compared with, so vol-16 leaving is still emailed.
        $errors += @(Get-Content -LiteralPath $dashboard.Log | Where-Object -FilterScript { $_ -match $logFailure })
        Stop-FixtureDashboard -Dashboard $dashboard
        Remove-Item -LiteralPath (Join-Path -Path $unprotectedWork -ChildPath 'cache.json')
        $before = @(Get-RelayMessage -Relay $relay).Count
        $unprotectedScenario.Faults = @('newvolume', 'unprotected')
        Start-FixtureDashboard -Work $unprotectedWork -Scenarios @($unprotectedScenario) -Arguments $mailArguments
        Wait-FirstCollection
        $new = @(Wait-RelayMessage -Relay $relay | Select-Object -Skip $before)
        Assert-That -Condition ($new.Count -eq 1 -and $new[0].Body -match 'Warning\s.*\[protection\]\s+vol-16: unprotected, in no volume collection' -and $new[0].Body -notmatch 'vol-new:') -Message "After a restart without the cache, vol-16 leaving volcoll-1 sent $($new.Count) email(s), expected 1 naming only it: $(@($new | ForEach-Object -Process { $_.Body }) -join ' / ')"
        $recorded = @((Get-Api -Path '/api/events?days=1').events | Where-Object -FilterScript { $_.kind -eq 'protection' -and $_.PSObject.Properties['volume'] -and $_.volume -eq 'vol-16' })
        Assert-That -Condition ($recorded.Count -eq 5) -Message "/api/events has $($recorded.Count) events about vol-16, expected 5 (unprotected and protected twice, then unprotected)"

        $errors += @(Get-Content -LiteralPath $dashboard.Log | Where-Object -FilterScript { $_ -match $logFailure })
        Assert-That -Condition ($errors.Count -eq 0) -Message "The unprotected volume dashboards logged $($errors.Count) error(s), first: $($errors | Select-Object -First 1)"
    }
    catch {
        $problems.Add("Unprotected volumes: $($_.Exception.Message)")
    }
    finally {
        if ($null -ne $dashboard) { Stop-FixtureDashboard -Dashboard $dashboard }
        Stop-FakeSmtpRelay -Relay $relay
    }
}

if ($Keep -or $problems.Count) { Write-Host "Server output and runtime files kept in $work" }
else { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }

if ($problems.Count) {
    $problems | ForEach-Object -Process { Write-Warning $_ }
    Write-Host "$($problems.Count) problem(s) found in $checks checks." -ForegroundColor Red
    exit 1
}
Write-Host ('OK: {0} checks across {1} scenarios ({2}).' -f $checks, $scenarios.Count, (($scenarios | ForEach-Object -Process { $_.Fixture + $(if ($_.Faults) { '+' + ($_.Faults -join '+') } else { '' }) }) -join ', ')) -ForegroundColor Green
