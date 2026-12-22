#!/usr/bin/env pwsh
#Requires -Version 7.1

<#
.SYNOPSIS
Runs the dashboard against the recorded arrays in tests\fixtures, to try the page without the toolkit or any array.

.DESCRIPTION
Uses the stub HPEStorage module in tests\stubs and tests\Connect-FixtureGroup.ps1 in place of Connect-HPEGroup.ps1,
so nothing real is contacted. Two arrays: 127.0.0.1 (healthy) and localhost (a failed disk and a critical alarm).
With -Replication, instead two arrays that replicate to each other: 127.0.0.1 (array2) and localhost (array4, its
monitored partner), with the faults on array2, to show replication problems in the Protection panel and Volumes view.
Runtime files go to a temporary folder, not the repo: one per mode and port, so the two modes' recorded history
(kept under the same names, 127.0.0.1 and localhost) never mixes, and two demos can run at once. Open http://localhost:<Port>/ and press Ctrl+C to stop.

.PARAMETER Port
TCP port to serve on. Defaults to 8080.

.PARAMETER Faults
Faults for the faulted array: localhost, or with -Replication array2 (127.0.0.1); see tests\Connect-FixtureGroup.ps1
for the list. Without -Replication defaults to disk and alarm; with it, to none. The replication faults (replbehind,
replcritical, partnerpaused, partnerdown, vollag, replica) need -Replication: localhost's array doesn't replicate.

.PARAMETER Replication
Serves array2 and array4, which replicate to each other, in place of the healthy and faulted arrays.

.PARAMETER SummaryHide
Passed to -SummaryHide: the sections left out of executive summaries (e.g. Protection,SupportCases).

.EXAMPLE
./tools/Start-HPEStorageDemo.ps1

.EXAMPLE
./tools/Start-HPEStorageDemo.ps1 -Port 8090 -Faults psu, alarm

.EXAMPLE
./tools/Start-HPEStorageDemo.ps1 -Replication -Faults partnerpaused, vollag
#>

[CmdletBinding()]
param(
    [ValidateRange(1, 65535)]
    [int]$Port = 8080,

    [string[]]$Faults,

    [switch]$Replication,

    [string[]]$SummaryHide
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo     = Split-Path -Path $PSScriptRoot -Parent
$fixtures = Join-Path -Path $repo -ChildPath 'tests/fixtures'
$work     = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('hpe-storage-demo-{0}-{1}' -f $(if ($Replication) { 'replication' } else { 'default' }), $Port)
$null     = New-Item -ItemType Directory -Path $work -Force

$env:PSModulePath = (Join-Path -Path $repo -ChildPath 'tests/stubs') + [System.IO.Path]::PathSeparator + $env:PSModulePath

# A comma list in one argument (pwsh -File from another shell passes it so) is several faults.
$Faults = @($Faults | ForEach-Object -Process { $_ -split ',' } | ForEach-Object -Process { $_.Trim() } | Where-Object -FilterScript { $_ })

# The faults Connect-FixtureGroup.ps1 knows: the names its help lists, one to a line, indented four spaces and
# followed by its description.
$connect = Join-Path -Path $repo -ChildPath 'tests/Connect-FixtureGroup.ps1'
$help    = (Get-Content -LiteralPath $connect -Raw) -replace '\r', ''
$known   = @([regex]::Match($help, '(?ms)^Faults \(.*?\n\n').Value -split '\n' |
    ForEach-Object -Process { if ($_ -match '^ {4}([a-z]+) +\S') { $Matches[1] } })
if ($known.Count -eq 0) { throw "Found no fault list in $connect's help." }
$unknown = @($Faults | Where-Object -FilterScript { $_ -notin $known })
if ($unknown.Count) { throw "Unknown fault(s): $($unknown -join ', '). Known: $($known -join ', ')." }
$replicationFaults = @($Faults | Where-Object -FilterScript { $_ -in 'replbehind', 'replcritical', 'partnerpaused', 'partnerdown', 'vollag', 'replica' })
if ($replicationFaults.Count -and -not $Replication) {
    Write-Warning "$($replicationFaults -join ', ') change nothing without -Replication: localhost's array doesn't replicate."
}

$plan = if ($Replication) {
    [ordered]@{
        '127.0.0.1' = @{ fixture = (Join-Path -Path $fixtures -ChildPath 'array2'); faults = @($Faults) }
        'localhost' = @{ fixture = (Join-Path -Path $fixtures -ChildPath 'array4'); faults = @() }
    }
}
else {
    if (-not $PSBoundParameters.ContainsKey('Faults')) { $Faults = @('disk', 'alarm') }
    [ordered]@{
        '127.0.0.1' = @{ fixture = (Join-Path -Path $fixtures -ChildPath 'array1'); faults = @() }
        'localhost' = @{ fixture = (Join-Path -Path $fixtures -ChildPath 'array3'); faults = @($Faults) }
    }
}
$planFile = Join-Path -Path $work -ChildPath 'plan.json'
Set-Content -LiteralPath $planFile -Value (ConvertTo-Json -InputObject $plan -Depth 5)
$env:HPEDASH_FIXTURE_PLAN = $planFile

$mapFile = Join-Path -Path $work -ChildPath 'map.psd1'
Set-Content -LiteralPath $mapFile -Value "@{ '127.0.0.1' = 'Nimble'; 'localhost' = 'Nimble' }"

$data = { param([string]$Name) Join-Path -Path $work -ChildPath $Name }
$credential = [pscredential]::new('fixture', (ConvertTo-SecureString -String 'fixture' -AsPlainText -Force))

Write-Host "Demo data in $work. Open http://localhost:$Port/ (Ctrl+C to stop)."

& (Join-Path -Path $repo -ChildPath 'Start-HPEStorageDashboard.ps1') -Credential $credential -Port $Port `
    -MappingFile $mapFile -ConnectScript $connect `
    -PingCount 1 -ConnectAttempts 1 `
    -CacheFile (& $data 'cache.json') -HistoryFile (& $data 'history.json') -LogCacheFile (& $data 'logs.json') `
    -PerfHistoryFile (& $data 'perf.json') -VolumePerfFile (& $data 'volperf.json') -VolumeUsedFile (& $data 'volused.json') `
    -VolumeHistoryFile (& $data 'volhist.bin') -EventFile (& $data 'events.json') `
    -SummaryNotesFile (& $data 'summary-notes.json') -SilenceFile (& $data 'silences.json') -LogPath (& $data 'log') `
    -SummaryHide $SummaryHide
