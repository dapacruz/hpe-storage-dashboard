#Requires -Version 7.1

<#
.SYNOPSIS
Checks which volumes are judged unprotected: online, not a downstream replica, with no snapshot schedule (in no
volume collection, or in one without a schedule, or whose schedules keep no snapshots), connected or not.

.DESCRIPTION
Dot-sources src\Common.ps1 and src\Protection.ps1 and calls Get-UnprotectedVolume on protection as a detail round
reads it. One line per problem; exits with 1 if it found any.

.EXAMPLE
.\tests\Test-UnprotectedVolumes.ps1
#>

[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$source = Join-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -ChildPath 'src'
. (Join-Path -Path $source -ChildPath 'Common.ps1')
. (Join-Path -Path $source -ChildPath 'Protection.ps1')

$problems = [System.Collections.Generic.List[string]]::new()

function New-Volume {
    param([string]$Name, [string]$Collection = '', [object]$Online = $true, [string]$Role = 'no_replication', [double]$Used = 1GB, [int]$Connections = 1)
    [ordered]@{ Name = $Name; Collection = $Collection; Online = $Online; ReplicationRole = $Role; LastReplicated = $null; UsedBytes = $Used; Connections = $Connections }
}

$protection = [ordered]@{
    CollectedAt = '2026-12-21T12:00:00Z'; TimeZone = 'UTC'; Error = $null; AllVolumes = $true
    Collections = @(
        [ordered]@{ Id = 'c1'; Name = 'scheduled' }
        [ordered]@{ Id = 'c2'; Name = 'empty' }
        [ordered]@{ Id = 'c3'; Name = 'keeps-none' }
    )
    # The hourly schedule was read before schedules carried num_retain (Retain): it counts.
    Schedules = @(
        [ordered]@{ Id = 's1'; Name = 'hourly'; CollectionId = 'c1'; Period = 1; PeriodUnit = 'hours' }
        [ordered]@{ Id = 's2'; Name = 'daily'; CollectionId = 'c3'; Period = 1; PeriodUnit = 'days'; Retain = 0; Created = 1 }
    )
    Partners  = @()
    Volumes   = @(
        New-Volume -Name 'in-scheduled' -Collection 'scheduled'
        New-Volume -Name 'in-empty' -Collection 'empty' -Used 3GB -Connections 0
        New-Volume -Name 'in-keeps-none' -Collection 'keeps-none'
        New-Volume -Name 'no-collection' -Used 2GB
        New-Volume -Name 'offline' -Online $false
        New-Volume -Name 'replica' -Role 'periodic_snapshot_downstream'
        New-Volume -Name 'unconnected' -Connections 0
    )
}

$got = Get-UnprotectedVolume -Protection $protection
$names = @($got | ForEach-Object -Process { $_.name }) -join ','
if ($names -ne 'in-empty,in-keeps-none,no-collection,unconnected') { $problems.Add("Unprotected volumes are '$names', expected 'in-empty,in-keeps-none,no-collection,unconnected' (by name)") }
$reasons = @($got | ForEach-Object -Process { '{0}={1}' -f $_.name, $_.reason }) -join '; '
$want = "in-empty=volume collection empty has no snapshot schedule; in-keeps-none=volume collection keeps-none's schedules keep no snapshots; no-collection=in no volume collection; unconnected=in no volume collection"
if ($reasons -ne $want) { $problems.Add("Reasons are '$reasons', expected '$want'") }
$empty = @($got | Where-Object -FilterScript { $_.name -eq 'in-empty' }) | Select-Object -First 1
if ($null -eq $empty -or $empty.collection -ne 'empty' -or $empty.usedBytes -ne 3GB -or $empty.connections -ne 0) {
    $problems.Add("in-empty is $($empty | ConvertTo-Json -Compress), expected its collection 'empty', 3 GiB used, no connections")
}
$noCollection = @($got | Where-Object -FilterScript { $_.name -eq 'no-collection' }) | Select-Object -First 1
if ($null -eq $noCollection -or $null -ne $noCollection.collection) { $problems.Add("no-collection is $($noCollection | ConvertTo-Json -Compress), expected no collection") }

# The Volumes view goes by the collection's judged level: a collection whose schedules keep no snapshots has none
# to judge, so its volumes search as unprotected there too.
$judged = @(Get-ArrayProtection -Array 'a' -Protection $protection)
$levels = @($judged | ForEach-Object -Process { '{0}={1}' -f $_.name, $_.level }) -join ','
if ($levels -notmatch '(^|,)keeps-none=none(,|$)' -or $levels -notmatch '(^|,)empty=none(,|$)') { $problems.Add("Collection levels are '$levels', expected keeps-none and empty at none (no snapshot schedule)") }

# Not known: no volume list, or protection read before every volume was kept (only those in a collection).
$noList = [ordered]@{} + $protection
$noList.Volumes = $null
if ($null -ne (Get-UnprotectedVolume -Protection $noList)) { $problems.Add('Without a volume list, unprotected volumes are judged; expected $null (unknown)') }
$older = [ordered]@{} + $protection
$older.Remove('AllVolumes')
if ($null -ne (Get-UnprotectedVolume -Protection $older)) { $problems.Add('Protection read before every volume was kept is judged; expected $null (unknown)') }

$failed = [ordered]@{} + $protection
$failed.Error = 'Protection lookup failed'
if ($null -ne (Get-UnprotectedVolume -Protection $failed)) { $problems.Add('Protection that couldn''t be read is judged; expected $null (unknown)') }

# What a round that can't tell them falls back to: the last protection that could, itself or what it kept.
$kept = [ordered]@{} + $noList
$kept.LastVolumes = $protection
if (-not [object]::ReferenceEquals((Get-LastVolumesProtection -Previous $protection), $protection)) { $problems.Add('Get-LastVolumesProtection of protection that tells them isn''t itself') }
if (-not [object]::ReferenceEquals((Get-LastVolumesProtection -Previous $kept), $protection)) { $problems.Add('Get-LastVolumesProtection of protection without volumes isn''t what it kept') }
if ($null -ne (Get-LastVolumesProtection -Previous $older)) { $problems.Add('Get-LastVolumesProtection of protection read before every volume was kept isn''t $null') }

# Nothing unprotected: an empty list, not $null.
$covered = [ordered]@{} + $protection
$covered.Volumes = @(New-Volume -Name 'in-scheduled' -Collection 'scheduled')
$none = Get-UnprotectedVolume -Protection $covered
if ($null -eq $none -or @($none).Count -ne 0) { $problems.Add("With every volume scheduled, got $($none | ConvertTo-Json -Compress); expected no unprotected volumes") }

# ----- Changes between two judgements (Get-UnprotectedChange) -----------------------------------------------------
# -Before: the names unprotected at the last judgement; -Now: the unprotected volumes now; -Judged: each judged
# volume's protection by volume key (Get-VolumeProtection). Returns unprotected (the volumes newly unprotected) and
# protected (names with a snapshot schedule again, and their collection).
function Test-Change {
    param([string]$Case, [string[]]$Before, [string[]]$Now, [hashtable]$Judged = @{}, [string]$Unprotected, [string]$Protected)
    $map = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($k in $Judged.Keys) { $map["a|$k"] = [pscustomobject]@{ Lag = $null; Level = $Judged[$k]; Collection = 'vc' } }
    $rows = @($Now | Where-Object -FilterScript { $_ } | ForEach-Object -Process { [ordered]@{ name = $_; reason = 'in no volume collection' } })
    try { $got = Get-UnprotectedChange -Array 'a' -Before $Before -Now $rows -Judged $map }
    catch { $script:problems.Add("${Case}: $($_.Exception.Message)"); return }
    $u = (@($got.unprotected | ForEach-Object -Process { $_.name }) | Sort-Object) -join ','
    $p = (@($got.protected | ForEach-Object -Process { '{0}@{1}' -f $_.name, $_.collection }) | Sort-Object) -join ','
    if ($u -ne $Unprotected -or $p -ne $Protected) { $script:problems.Add("${Case}: unprotected '$u', protected '$p'; expected '$Unprotected', '$Protected'") }
}
Test-Change 'None before, one now' -Before @() -Now @('v1') -Unprotected 'v1' -Protected ''
Test-Change 'One before, a name it contains now' -Before @('vol-15') -Now @('vol-15', 'vol-1') -Unprotected 'vol-1' -Protected ''
Test-Change 'The last one protected' -Before @('v1') -Now @() -Judged @{ v1 = 'ok' } -Unprotected '' -Protected 'v1@vc'
Test-Change 'A rename in case only' -Before @('V1', 'v2') -Now @('v1', 'v2') -Unprotected '' -Protected ''
Test-Change 'Gone, offline or a replica: not protected' -Before @('v1', 'v2', 'v3') -Now @() -Judged @{ v2 = 'none'; v3 = 'unread' } -Unprotected '' -Protected ''
Test-Change 'Unchanged' -Before @('v1', 'v2') -Now @('v2', 'v1') -Unprotected '' -Protected ''
Test-Change 'Several each way' -Before @('v1', 'v2') -Now @('v2', 'v3', 'v4') -Judged @{ v1 = 'warning' } -Unprotected 'v3,v4' -Protected 'v1@vc'

# A schedule with no period isn't one that keeps no snapshots: its collection has no snapshot schedule.
$noPeriod = [ordered]@{} + $protection
$noPeriod.Schedules = @([ordered]@{ Id = 's9'; Name = 'broken'; CollectionId = 'c2'; Period = 0; PeriodUnit = 'hours'; Retain = 5 })
$listed = Get-UnprotectedVolume -Protection $noPeriod
$reason = @($listed | Where-Object -FilterScript { $_.name -eq 'in-empty' } | ForEach-Object -Process { $_.reason })
if ($reason -ne 'volume collection empty has no snapshot schedule') { $problems.Add("A collection whose only schedule has no period gives '$reason', expected 'volume collection empty has no snapshot schedule'") }

foreach ($problem in $problems) { Write-Output "FAIL: $problem" }
if ($problems.Count) { exit 1 }
Write-Output 'Unprotected volumes: all checks passed.'
