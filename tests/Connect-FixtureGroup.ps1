#Requires -Version 7.1

<#
.SYNOPSIS
Stands in for Connect-HPEGroup.ps1 in tests: "logs in" to a folder of recorded responses instead of an array.

.DESCRIPTION
Takes the same parameters as Connect-HPEGroup.ps1, so the dashboard runs it unchanged
(Start-HPEStorageDashboard.ps1 -ConnectScript). It loads a small module with the toolkit commands the
dashboard uses (Get-NSGroup, Get-NSArray, Get-NSAlarm, Get-NSVolume, Get-NSEvent, Get-NSSoftwareVersion, Disconnect-NSGroup, and the
unexported REST helper Invoke-NimbleStorageRestAPI), each answering from a folder under tests\fixtures.

Which folder an array name gets, and anything that should go wrong with it, comes from the JSON file named in
$env:HPEDASH_FIXTURE_PLAN, read at every login, so a test can rewrite it between rounds:

    { "127.0.0.1": { "fixture": "C:\\...\\tests\\fixtures\\array1", "faults": [] },
      "127.0.0.2": { "fixture": "C:\\...\\tests\\fixtures\\array3", "faults": ["disk", "alarm"] } }

Faults (errors are thrown as the toolkit throws them: an array's refusal as its message text alone, without the
HTTP status; a server error without a message body as PowerShell's status line):
    login   the login is rejected
    rest    every REST page fails, so the dashboard falls back to the toolkit's cmdlets
    fields  a request for chosen fields fails (the volume list then asks for every field)
    sort    a sorted request fails (the log collection then reads every page)
    disk    the first disk reports failed
    psu     the first shelf reports a power supply fault
    alarm   an open critical alarm is present
    replbehind    the first replicating schedule of a periodic collection: its newest replicated snapshot collection
                  is 14 hours old
    replcritical  the same, 30 hours old
    partnerpaused the partner that schedule replicates to is paused, so its replication stopped 14 hours ago
    partnerdown   the same partner isn't alive (unreachable), its replication likewise stopped 14 hours ago
    vollag        the first online volume replicating from that schedule's collection last replicated 30 hours ago
                  (its own last replicated snapshot; the collection's snapshot collections are unchanged)
    replica       the last online volume replicating from that collection reports itself a downstream replica
    snaperror     the first snapshot collection request fails (503 Service Unavailable)
    snapmissed    the first schedule's newest snapshot collection is 3 hours old (and its replicas no newer)
    protread      every volume collection request fails (503 Service Unavailable), so protection can't be read
    unprotected   the first online volume in a volume collection that isn't a downstream replica leaves it (in no
                  volume collection), so it's unprotected
    newvolume     a new volume, vol-new, created in no volume collection (a copy of the first online one)
    noretain      every schedule of the first schedule's volume collection keeps no snapshots (num_retain 0)
    volumefail    every volume request fails (503 Service Unavailable), so no volume list is read

Event, alarm, snapshot collection and volume snapshot times are moved forward by the age of the capture, so the newest recorded
event always looks recent, entries don't fall out of the dashboard's -LogDays window as the fixtures get older,
and snapshots stay on schedule. Snapshot collections are answered from one page, filtered by sched_id and
repl_status, newest first, and cut to pageSize, as the array would.
#>

# -Credential and -MappingFile are accepted because the dashboard passes them to Connect-HPEGroup.ps1.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Credential', Justification = 'Same parameters as Connect-HPEGroup.ps1.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'MappingFile', Justification = 'Same parameters as Connect-HPEGroup.ps1.')]
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$ArrayNameOrIPAddress,

    [pscredential]$Credential,

    [string]$MappingFile
)

Set-StrictMode -Version Latest

if (-not $env:HPEDASH_FIXTURE_PLAN) { throw 'HPEDASH_FIXTURE_PLAN is not set: no fixture plan to connect with.' }
$plan  = Get-Content -LiteralPath $env:HPEDASH_FIXTURE_PLAN -Raw | ConvertFrom-Json
$entry = $plan.PSObject.Properties | Where-Object -FilterScript { $_.Name -ieq $ArrayNameOrIPAddress } | Select-Object -First 1
if ($null -eq $entry) { throw "No fixture planned for '$ArrayNameOrIPAddress'." }
$faults = @($entry.Value.faults)

if ($faults -contains 'login') {
    throw "Connect to '$ArrayNameOrIPAddress' failed: SM_http_unauthorized: invalid username or password (fixture fault)."
}

New-Module -Name HPEFixtureArray -ArgumentList $entry.Value.fixture, $faults -ScriptBlock {
    param([string]$Folder, [string[]]$Faults)

    Set-StrictMode -Version Latest

    $fixtureFolder = $Folder
    $activeFaults  = @($Faults)
    $snapErrorSent = $false
    $manifest = Get-Content -LiteralPath (Join-Path -Path $Folder -ChildPath 'manifest.json') -Raw | ConvertFrom-Json
    $shift    = [long]([DateTimeOffset]::UtcNow - [DateTimeOffset]$manifest.captured).TotalSeconds
    $moveTime = [System.Text.RegularExpressions.MatchEvaluator] {
        param($match)
        '"{0}": {1}' -f $match.Groups[1].Value, ([long]$match.Groups[2].Value + $script:shift)
    }

    # A fixture file as the toolkit would hand it over (objects parsed from JSON), or $null when there is none.
    function Read-Fixture {
        param([string]$File)
        $path = Join-Path -Path $script:fixtureFolder -ChildPath $File
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
        $text = [regex]::Replace((Get-Content -LiteralPath $path -Raw), '"(timestamp|onset_time|creation_time|snap_creation_time)":\s*(\d{9,11})\b', $script:moveTime)
        , (ConvertFrom-Json -InputObject $text -NoEnumerate)
    }

    function Invoke-NimbleStorageRestAPI {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'APIVersion', Justification = 'Same parameters as the toolkit helper.')]
        param(
            [Parameter(Mandatory)][string]$ResourcePath,
            [string]$APIVersion = 'v1',
            [string]$Method = 'GET',
            [hashtable]$RequestParams = @{}
        )
        if ($Method -ne 'GET') { throw "Fixture arrays are read-only ($Method $ResourcePath)." }
        if ($script:activeFaults -contains 'rest') { throw 'The remote server returned an error: (503) Service Unavailable (fixture fault).' }
        $resource, $rest = $ResourcePath -split '/', 2
        if ($rest -ne 'detail') { throw "No fixture for $ResourcePath." }

        # As on a real array: controllers and shelves refuse startRow.
        if ($RequestParams.ContainsKey('startRow') -and $resource -in 'controllers', 'shelves') {
            throw "The remote server returned an error: (400) Bad Request: startRow is not supported for $resource."
        }
        if ($RequestParams.ContainsKey('fields') -and $script:activeFaults -contains 'fields') {
            throw 'Invalid value for parameter fields: unknown field (fixture fault).  '
        }
        if ($RequestParams.ContainsKey('sortBy') -and $script:activeFaults -contains 'sort') {
            throw 'Invalid value for parameter sortBy (fixture fault).  '
        }

        if ($resource -eq 'volumes' -and $script:activeFaults -contains 'volumefail') {
            throw 'Response status code does not indicate success: 503 (Service Unavailable) (fixture fault).'
        }
        if ($resource -eq 'volume_collections' -and $script:activeFaults -contains 'protread') {
            throw 'Response status code does not indicate success: 503 (Service Unavailable) (fixture fault).'
        }
        if ($resource -eq 'snapshot_collections') {
            if ($script:activeFaults -contains 'snaperror' -and -not $script:snapErrorSent) {
                $script:snapErrorSent = $true
                throw 'Response status code does not indicate success: 503 (Service Unavailable) (fixture fault).'
            }
            return Get-FixtureSnapshotCollection -RequestParams $RequestParams
        }

        if ($resource -eq 'replication_partners') { return Get-FixturePartner }

        $label = switch ($resource) {
            'events' { 'events-{0}' -f $RequestParams['severity'] }
            'volumes' { if ($RequestParams.ContainsKey('fields')) { 'volumes-fields' } else { 'volumes' } }
            default { $resource }
        }
        $startRow = if ($RequestParams.ContainsKey('startRow')) { [int]$RequestParams['startRow'] } else { 0 }
        $page     = Read-Fixture -File ('rest-{0}-{1}.json' -f $label, $startRow)
        if ($null -eq $page) {
            if ($startRow -eq 0) { throw "No fixture for $ResourcePath ($label)." }
            # Past the last recorded page: an empty one, which ends any paging loop.
            return [pscustomobject]@{ startRow = $startRow; endRow = $startRow; totalRows = $startRow; data = @() }
        }

        $rows = @($page.data)
        if ($rows.Count) {
            if ($resource -eq 'disks' -and $script:activeFaults -contains 'disk') { $rows[0].state = 'failed' }
            if ($resource -eq 'shelves' -and $script:activeFaults -contains 'psu') { $rows[0].psu_overall_status = 'Failed' }
            if ($resource -eq 'volumes') { Set-FixtureVolumeFault -Rows $rows }
            if ($resource -eq 'protection_schedules' -and $script:activeFaults -contains 'noretain') {
                $collection = $rows[0].volcoll_or_prottmpl_id
                foreach ($row in @($rows | Where-Object -FilterScript { $_.volcoll_or_prottmpl_id -eq $collection })) { $row.num_retain = 0 }
            }
        }
        if ($resource -eq 'volumes' -and $startRow -eq 0 -and $script:activeFaults -contains 'newvolume') {
            $copy = @($rows | Where-Object -FilterScript { $_.online }) | Select-Object -First 1 | ConvertTo-Json -Depth 6 | ConvertFrom-Json
            $copy.name = 'vol-new'; $copy.volcoll_name = ''; $copy.replication_role = 'no_replication'
            $page.data = @($rows) + $copy
            $page.endRow = [int]$page.endRow + 1; $page.totalRows = [int]$page.totalRows + 1
        }
        $page
    }

    # The schedule the replication faults act on: the first replicating schedule of a periodic (not synchronous)
    # volume collection, with its collection's name. $null when there's none.
    function Get-FixtureBehindSchedule {
        $periodic = @{}
        foreach ($vc in @((Read-Fixture -File 'rest-volume_collections-0.json').data)) {
            if ($vc.replication_type -ne 'synchronous') { $periodic[[string]$vc.id] = [string]$vc.name }
        }
        $schedule = @((Read-Fixture -File 'rest-protection_schedules-0.json').data | Where-Object -FilterScript {
                $_.downstream_partner -and $periodic.ContainsKey([string]$_.volcoll_or_prottmpl_id) }) | Select-Object -First 1
        if ($null -eq $schedule) { return $null }
        [pscustomobject]@{ Id = $schedule.id; Partner = $schedule.downstream_partner; Collection = $periodic[[string]$schedule.volcoll_or_prottmpl_id] }
    }

    # The replication partners, with the one the replication faults act on paused (partnerpaused) or not alive
    # (partnerdown).
    function Get-FixturePartner {
        $page = Read-Fixture -File 'rest-replication_partners-0.json'
        if ($null -eq $page) { throw 'No fixture for replication_partners/detail.' }
        $behind = Get-FixtureBehindSchedule
        foreach ($row in @($page.data)) {
            if ($null -eq $behind -or $row.name -ne $behind.Partner) { continue }
            if ($script:activeFaults -contains 'partnerpaused') { $row.paused = $true }
            if ($script:activeFaults -contains 'partnerdown') { $row.is_alive = $false }
        }
        $page
    }

    # vollag and replica on a volume page: the online volumes replicating from the faulted schedule's collection;
    # unprotected: the first online, non-replica volume in any collection.
    function Set-FixtureVolumeFault {
        param([object[]]$Rows)
        if ($script:activeFaults -contains 'unprotected') {
            $leaving = @($Rows | Where-Object -FilterScript { $_.volcoll_name -and $_.online -and "$($_.replication_role)" -notmatch 'downstream' }) | Select-Object -First 1
            if ($null -ne $leaving) { $leaving.volcoll_name = '' }
        }
        if (-not ($script:activeFaults -contains 'vollag' -or $script:activeFaults -contains 'replica')) { return }
        $behind = Get-FixtureBehindSchedule
        if ($null -eq $behind) { return }
        $members = @($Rows | Where-Object -FilterScript { $_.volcoll_name -eq $behind.Collection -and $_.online -and "$($_.replication_role)" -match 'upstream' })
        if (-not $members.Count) { return }
        if ($script:activeFaults -contains 'vollag') {
            $members[0].last_replicated_snap.snap_creation_time = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 30 * 3600
        }
        if ($script:activeFaults -contains 'replica') { $members[-1].replication_role = 'periodic_snapshot_downstream' }
    }

    # Snapshot collections matching the request's sched_id and repl_status, newest first, at most pageSize of them.
    # Under replbehind/replcritical, the faulted schedule's replicated ones are 14/30 hours old (14 under
    # partnerpaused and partnerdown too); under
    # snapmissed, the first schedule's are all 3 hours old.
    function Get-FixtureSnapshotCollection {
        param([hashtable]$RequestParams)
        $rows = @((Read-Fixture -File 'rest-snapshot_collections-0.json').data)
        foreach ($filter in 'sched_id', 'repl_status') {
            if ($RequestParams.ContainsKey($filter)) { $rows = @($rows | Where-Object -FilterScript { [string]$_.$filter -eq [string]$RequestParams[$filter] }) }
        }
        $age = if ($script:activeFaults -contains 'replcritical') { 30 }
               elseif (@($script:activeFaults | Where-Object -FilterScript { $_ -in 'replbehind', 'partnerpaused', 'partnerdown' }).Count) { 14 }
               else { 0 }
        if ($age -and $RequestParams['repl_status'] -eq 'completed') {
            $behind = Get-FixtureBehindSchedule
            if ($null -ne $behind -and $RequestParams['sched_id'] -eq $behind.Id) {
                $rows = @($rows | Select-Object -First 1)
                foreach ($row in $rows) { $row.creation_time = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $age * 3600 }
            }
        }
        if ($script:activeFaults -contains 'snapmissed') {
            $missed = @((Read-Fixture -File 'rest-protection_schedules-0.json').data) | Select-Object -First 1
            if ($null -ne $missed -and $RequestParams['sched_id'] -eq $missed.id) {
                $rows = @($rows | Select-Object -First 1)
                foreach ($row in $rows) { $row.creation_time = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 3 * 3600 }
            }
        }
        $rows = @($rows | Sort-Object -Property creation_time -Descending)
        if ($RequestParams.ContainsKey('pageSize')) { $rows = @($rows | Select-Object -First ([int]$RequestParams['pageSize'])) }
        [pscustomobject]@{ startRow = 0; endRow = $rows.Count; totalRows = $rows.Count; data = $rows }
    }

    function Get-NSGroup {
        <#
        .SYNOPSIS
        The recorded group.
        #>
        [CmdletBinding()]
        param()
        Read-Fixture -File 'group.json' | Write-Output
    }

    function Get-NSArray {
        <#
        .SYNOPSIS
        The recorded member arrays.
        #>
        [CmdletBinding()]
        param()
        Read-Fixture -File 'arrays.json' | Write-Output
    }

    function Get-NSAlarm {
        <#
        .SYNOPSIS
        The recorded alarms, plus an open critical one under the alarm fault.
        #>
        [CmdletBinding()]
        param()
        Read-Fixture -File 'alarms.json' | Write-Output
        if ($script:activeFaults -contains 'alarm') {
            [pscustomobject]@{
                id           = 'fixture-alarm'
                severity     = 'critical'
                category     = 'hardware'
                status       = 'open'
                acknowledged = $false
                onset_time   = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 600
                object_type  = 'disk'
                object_name  = 'A.0 slot 1'
                activity     = 'A disk has failed (fixture fault).'
                summary      = 'Disk failed'
            }
        }
    }

    function Get-NSVolume {
        <#
        .SYNOPSIS
        The recorded volumes: the real cmdlet lists every volume, the fixtures hold the few that were captured.
        #>
        [CmdletBinding()]
        param([string]$id, [string]$name)
        Read-Fixture -File 'volumes.json' | Write-Output |
            Where-Object -FilterScript { (-not $id -or $_.id -eq $id) -and (-not $name -or $_.name -eq $name) }
    }

    function Get-NSEvent {
        <#
        .SYNOPSIS
        The recorded events.
        #>
        [CmdletBinding()]
        param([string]$id, [string]$severity)
        Read-Fixture -File 'events.json' | Write-Output |
            Where-Object -FilterScript { (-not $id -or $_.id -eq $id) -and (-not $severity -or $_.severity -eq $severity) }
    }

    function Get-NSSoftwareVersion {
        <#
        .SYNOPSIS
        The recorded software versions (installed, downloaded, available); nothing when none were recorded.
        #>
        [CmdletBinding()]
        param()
        Read-Fixture -File 'software_versions.json' | Write-Output
    }

    function Disconnect-NSGroup {
        <#
        .SYNOPSIS
        Nothing to disconnect.
        #>
        [CmdletBinding()]
        param()
    }

    Export-ModuleMember -Function Get-NSGroup, Get-NSArray, Get-NSAlarm, Get-NSVolume, Get-NSEvent, Get-NSSoftwareVersion, Disconnect-NSGroup
} | Import-Module -Global -Force
