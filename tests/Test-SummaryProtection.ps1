#Requires -Version 7.1

<#
.SYNOPSIS
Checks which volumes the summary's data protection counts: online volumes that aren't replicas, with the rest given
as excluded; and that month over month doesn't compare unprotected data with a day that counted every volume.

.DESCRIPTION
Dot-sources src\Common.ps1, defines Get-SummaryProtection, Get-FleetChangeRow and the helpers they call from
src\Summary.ps1 and src\FleetSummary.ps1 (taken from the files, not dot-sourced, as they need the whole server's
settings), and calls them on hand-made volume lists: one mixing online, offline and replica volumes with and without
a snapshot schedule, and one of replicas and offline volumes only; and on kept days before and after the change.
One line per problem; exits with 1 if it found any.

.EXAMPLE
.\tests\Test-SummaryProtection.ps1
#>

[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$source = Join-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -ChildPath 'src'
. (Join-Path -Path $source -ChildPath 'Common.ps1')

# Get-FleetChangeRow reads the area names the file defines outside any function.
$FleetHideAreas = @{ Capacity = 'capacity'; Performance = 'performance'; Protection = 'protection'; NimbleOS = 'software'; Health = 'health'; Recommendation = 'recommendation' }

$wanted = @{
    'Summary.ps1'      = 'Format-SummaryNumber', 'Format-SummaryShare', 'Format-SummaryUnprotectedVolumes', 'Reset-SummaryNote', 'Format-SummarySize', 'Format-SummaryDuration', 'Format-SummaryRate', 'Get-RetentionBucket',
                         'Join-SummaryList', 'Get-SummaryAppName', 'Get-SummaryProtection', 'Get-SummaryNothingToProtect'
    'FleetSummary.ps1' = @('Get-FleetChangeRow')
}
foreach ($file in $wanted.Keys) {
    $path = Join-Path -Path $source -ChildPath $file
    $ast  = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
    foreach ($name in $wanted[$file]) {
        $fn = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
        if ($null -eq $fn) { throw "No function $name in $path." }
        . ([scriptblock]::Create($fn.Extent.Text))
    }
}
$invariant    = [cultureinfo]::InvariantCulture
$volumeLatest = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)

$problems = [System.Collections.Generic.List[string]]::new()
$checks   = 0
function Assert-That {
    param([bool]$Condition, [string]$Message)
    $script:checks++
    if (-not $Condition) { $script:problems.Add($Message) }
}

$GiB = [double]1GB
function New-Volume {
    param([string]$Name, [double]$UsedGiB, [double]$Every = 3600, [bool]$Online = $true, [string]$Role = 'no_replication')
    [ordered]@{ Name = $Name; UsedBytes = $UsedGiB * $script:GiB; Online = $Online; ReplicationRole = $Role; Policy = 'default'
                SnapEvery = $Every; SnapRetain = $(if ($Every) { 86400 } else { 0 }); SnapReplicated = $false; ReplicationPartner = $null }
}

# Counted: a scheduled 30 GiB and an unscheduled 10 GiB (unprotected: 25% of 40). Left out, schedule or not: an
# offline volume, an offline replica and an online replica. Counted, so its data would make unprotected 75%, before.
$volumeLatest['mixed'] = [pscustomobject]@{ At = 1800000000; Volumes = @(
        New-Volume -Name 'scheduled' -UsedGiB 30
        New-Volume -Name 'unscheduled' -UsedGiB 10 -Every 0
        New-Volume -Name 'offline' -UsedGiB 50 -Every 0 -Online $false
        New-Volume -Name 'replica-offline' -UsedGiB 40 -Every 0 -Online $false -Role 'periodic_snapshot_downstream'
        New-Volume -Name 'replica-online' -UsedGiB 30 -Every 0 -Role 'periodic_snapshot_downstream'
    )
}
$p = Get-SummaryProtection -Name 'mixed'
Assert-That -Condition $p.available -Message "mixed: protection isn't available: $($p.reason)"
if ($p.available) {
    Assert-That -Condition ($p.all.volumes -eq 2 -and [math]::Abs($p.all.bytes - 40 * $GiB) -lt 1) -Message "mixed: counts $($p.all.volumes) volumes, $($p.all.bytes / $GiB) GiB; expected 2, 40 GiB"
    Assert-That -Condition ([math]::Abs($p.all.unprotected - 25) -lt 0.01 -and $p.all.unprotectedVolumes -eq 1) -Message "mixed: $($p.all.unprotected)% unprotected in $($p.all.unprotectedVolumes) volume(s); expected 25%, 1"
    Assert-That -Condition ([math]::Abs($p.all.local - 75) -lt 0.01) -Message "mixed: $($p.all.local)% local only; expected 75%"
}
Assert-That -Condition ($p.excluded.offline -eq 1 -and $p.excluded.replicas -eq 2 -and [math]::Abs($p.excluded.bytes - 120 * $GiB) -lt 1) -Message "mixed: excludes $($p.excluded.offline) offline, $($p.excluded.replicas) replicas, $($p.excluded.bytes / $GiB) GiB; expected 1, 2, 120 GiB"
Assert-That -Condition ($p.excluded.text -like 'Not counted: 1 offline volume and 2 replicas (*)*') -Message "mixed: footnote is '$($p.excluded.text)'"

# Nothing left out: no footnote.
$volumeLatest['online'] = [pscustomobject]@{ At = 1800000000; Volumes = @(New-Volume -Name 'scheduled' -UsedGiB 30) }
$p = Get-SummaryProtection -Name 'online'
Assert-That -Condition ($p.available -and $p.excluded.replicas -eq 0 -and $p.excluded.offline -eq 0 -and $null -eq $p.excluded.text) -Message "online: excluded is $($p.excluded | ConvertTo-Json -Compress); expected none, no footnote"

# Replicas and offline volumes only (a DR array): no shares, a reason, and what was left out.
$volumeLatest['replicas'] = [pscustomobject]@{ At = 1800000000; Volumes = @(
        New-Volume -Name 'replica' -UsedGiB 30 -Every 0 -Role 'periodic_snapshot_downstream'
        New-Volume -Name 'offline' -UsedGiB 5 -Every 0 -Online $false
    )
}
$p = Get-SummaryProtection -Name 'replicas'
Assert-That -Condition (-not $p.available -and $p.reason -like 'Every volume on this array is a replica or offline*') -Message "replicas: available $($p.available), reason '$($p.reason)'"
Assert-That -Condition ($p.excluded.replicas -eq 1 -and $p.excluded.offline -eq 1) -Message "replicas: excludes $($p.excluded.offline) offline, $($p.excluded.replicas) replicas; expected 1, 1"
$nothing = Get-SummaryNothingToProtect -Protection $p
Assert-That -Condition ($nothing -eq 'Replicas and offline only') -Message "replicas: the fleet shows '$nothing'; expected 'Replicas and offline only'"
$p.excluded.offline = 0
Assert-That -Condition ((Get-SummaryNothingToProtect -Protection $p) -eq 'Replicas only') -Message "replicas: with no offline volumes the fleet shows '$(Get-SummaryNothingToProtect -Protection $p)'; expected 'Replicas only'"
$p.excluded.offline = 1; $p.excluded.replicas = 0
Assert-That -Condition ((Get-SummaryNothingToProtect -Protection $p) -eq 'Offline only') -Message "replicas: with no replicas the fleet shows '$(Get-SummaryNothingToProtect -Protection $p)'; expected 'Offline only'"
Assert-That -Condition ($null -eq (Get-SummaryNothingToProtect -Protection (Get-SummaryProtection -Name 'mixed'))) -Message 'mixed: the fleet would show it has nothing to protect'

# Schedules that couldn't be read still say so, before anything is left out.
$unread = New-Volume -Name 'unread' -UsedGiB 1
$unread.SnapEvery = $null
$volumeLatest['unread'] = [pscustomobject]@{ At = 1800000000; Volumes = @($unread) }
$p = Get-SummaryProtection -Name 'unread'
Assert-That -Condition (-not $p.available -and $p.reason -like '*snapshot schedules couldn''t be read*' -and -not $p.Contains('excluded')) -Message "unread: available $($p.available), reason '$($p.reason)'"

# Month over month: unprotected data is compared only with a day kept on the same basis (online volumes, not
# replicas); a day kept before (no protectionBasis, as loaded from summary-notes.json) shows no earlier figure.
$now = [ordered]@{ arrays = 2; capacityBytes = $null; usedBytes = $null; savedBytes = $null; ratio = $null; iops = $null; throughput = $null
                  unprotectedPct = 4.0; attentionNow = 0; attentionPlan = 0; behind = 0; supportCases = 0; protectionBasis = 'online' }
foreach ($case in @(
        @{ Name = 'same basis'; Before = @{ arrays = 2; unprotectedPct = 6.0; protectionBasis = 'online' }; Want = @('6.0%', ([char]0x2212 + '2.0 pts')) }
        @{ Name = 'older day'; Before = @{ arrays = 2; unprotectedPct = 30.0 }; Want = @('—', '—') }
    )) {
    $row = @(Get-FleetChangeRow -Hide @() -Change @{ before = $case.Before; now = $now }) | Where-Object -FilterScript { $_.label -eq 'Unprotected data' }
    Assert-That -Condition ($null -ne $row -and $row.before -eq $case.Want[0] -and $row.change -eq $case.Want[1] -and $row.now -eq '4.0%') -Message "month over month, $($case.Name): unprotected data '$($row.before)' to '$($row.now)', change '$($row.change)'; expected '$($case.Want[0])' to '4.0%', '$($case.Want[1])'"
}

# Shares show their real value at both ends, so unprotected never reads 100% while some data is protected.
foreach ($case in @(@(0, '–'), @(0.004, '<0.01%'), @(0.04, '0.04%'), @(0.4, '0.4%'), @(1.3, '1.3%'), @(52.4, '52%'), @(98.7, '98.7%'), @(99.6, '99.6%'), @(99.96, '99.96%'), @(99.995, '>99.99%'), @(100, '100%'), @(52.5, '53%'), @(0.25, '0.3%'), @(97.5, '98%'))) {
    $got = Format-SummaryShare $case[0]
    $checks++
    if ($got -ne $case[1]) { $problems.Add("Format-SummaryShare $($case[0]) is '$got', expected '$($case[1])'") }
}

# The unprotected volumes as a count of all the volumes when some have a schedule ("21 of 22 volumes").
foreach ($case in @(@(21, 22, '21 of 22 volumes'), @(22, 22, '22 volumes'), @(1, 1, '1 volume'), @(0, 5, '0 of 5 volumes'))) {
    $got = Format-SummaryUnprotectedVolumes @{ unprotectedVolumes = $case[0]; volumes = $case[1] }
    $checks++
    if ($got -ne $case[2]) { $problems.Add("Format-SummaryUnprotectedVolumes $($case[0]) of $($case[1]) is '$got', expected '$($case[2])'") }
}

# Opening a summary clears every note of the arrays it names, and saves once; others are kept.
$script:summaryNotes = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
$script:summaryNotes['a'] = @{ supportCases = 3; supportNotes = 'x'; recommendation = 'Add capacity'; cpuPercent = 50; comments = 'y'; updatedAt = 't' }
$script:summaryNotes['b'] = @{ supportCases = 1 }
$script:saves = 0
function Save-SummaryNotesFile { $script:saves++ }
Reset-SummaryNote -Name 'a', 'missing' -Confirm:$false
$checks++
if ($script:summaryNotes.ContainsKey('a') -or -not $script:summaryNotes.ContainsKey('b') -or $script:saves -ne 1) { $problems.Add("Reset-SummaryNote left 'a' (present $($script:summaryNotes.ContainsKey('a'))), lost 'b' (present $($script:summaryNotes.ContainsKey('b'))) or saved $($script:saves) times, expected cleared, kept and 1") }
Reset-SummaryNote -Name 'a' -Confirm:$false
$checks++
if ($script:saves -ne 1) { $problems.Add("Reset-SummaryNote on nothing saved again ($($script:saves) saves)") }

if ($problems.Count) {
    $problems | ForEach-Object -Process { Write-Host "FAIL: $_" }
    exit 1
}
Write-Host "OK: $checks summary protection checks."
