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

foreach ($problem in $problems) { Write-Output "FAIL: $problem" }
if ($problems.Count) { exit 1 }
Write-Output 'Unprotected volumes: all checks passed.'
