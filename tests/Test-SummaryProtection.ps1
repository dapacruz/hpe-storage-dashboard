#Requires -Version 7.1

<#
.SYNOPSIS
Checks which volumes the summary's data protection counts: online volumes that aren't replicas, with the rest given
as excluded.

.DESCRIPTION
Dot-sources src\Common.ps1, defines Get-SummaryProtection and the helpers it calls from src\Summary.ps1 (taken from
the file, not dot-sourced, as the file needs the whole server's settings), and calls it on hand-made volume lists:
one mixing online, offline and replica volumes with and without a snapshot schedule, and one of replicas and
offline volumes only. One line per problem; exits with 1 if it found any.

.EXAMPLE
.\tests\Test-SummaryProtection.ps1
#>

[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$source = Join-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -ChildPath 'src'
. (Join-Path -Path $source -ChildPath 'Common.ps1')

$summaryFile = Join-Path -Path $source -ChildPath 'Summary.ps1'
$ast = [System.Management.Automation.Language.Parser]::ParseFile($summaryFile, [ref]$null, [ref]$null)
$wanted = 'Format-SummaryNumber', 'Format-SummarySize', 'Format-SummaryDuration', 'Get-RetentionBucket', 'Join-SummaryList',
          'Get-SummaryAppName', 'Get-SummaryProtection'
foreach ($name in $wanted) {
    $fn = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
    if ($null -eq $fn) { throw "No function $name in $summaryFile." }
    . ([scriptblock]::Create($fn.Extent.Text))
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

# Schedules that couldn't be read still say so, before anything is left out.
$unread = New-Volume -Name 'unread' -UsedGiB 1
$unread.SnapEvery = $null
$volumeLatest['unread'] = [pscustomobject]@{ At = 1800000000; Volumes = @($unread) }
$p = Get-SummaryProtection -Name 'unread'
Assert-That -Condition (-not $p.available -and $p.reason -like '*snapshot schedules couldn''t be read*' -and -not $p.Contains('excluded')) -Message "unread: available $($p.available), reason '$($p.reason)'"

if ($problems.Count) {
    $problems | ForEach-Object -Process { Write-Host "FAIL: $_" }
    exit 1
}
Write-Host "OK: $checks summary protection checks."
