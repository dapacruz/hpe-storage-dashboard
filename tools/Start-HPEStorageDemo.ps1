#!/usr/bin/env pwsh
#Requires -Version 7.1

<#
.SYNOPSIS
Runs the dashboard against the recorded arrays in tests\fixtures, to try the page without the toolkit or any array.

.DESCRIPTION
Uses the stub HPEStorage module in tests\stubs and tests\Connect-FixtureGroup.ps1 in place of Connect-HPEGroup.ps1,
so nothing real is contacted. Two arrays: 127.0.0.1 (healthy) and localhost (a failed disk and a critical alarm).
Runtime files go to a temporary folder, not the repo. Open http://localhost:<Port>/ and press Ctrl+C to stop.

.PARAMETER Port
TCP port to serve on. Defaults to 8080.

.PARAMETER Faults
Faults for the second array (localhost); see tests\Connect-FixtureGroup.ps1 for the list.

.EXAMPLE
./tools/Start-HPEStorageDemo.ps1

.EXAMPLE
./tools/Start-HPEStorageDemo.ps1 -Port 8090 -Faults replbehind, alarm
#>

[CmdletBinding()]
param(
    [ValidateRange(1, 65535)]
    [int]$Port = 8080,

    [string[]]$Faults = @('disk', 'alarm')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo     = Split-Path -Path $PSScriptRoot -Parent
$fixtures = Join-Path -Path $repo -ChildPath 'tests/fixtures'
$work     = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath 'hpe-storage-demo'
$null     = New-Item -ItemType Directory -Path $work -Force

$env:PSModulePath = (Join-Path -Path $repo -ChildPath 'tests/stubs') + [System.IO.Path]::PathSeparator + $env:PSModulePath

$plan = [ordered]@{
    '127.0.0.1' = @{ fixture = (Join-Path -Path $fixtures -ChildPath 'array1'); faults = @() }
    'localhost' = @{ fixture = (Join-Path -Path $fixtures -ChildPath 'array3'); faults = @($Faults) }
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
    -MappingFile $mapFile -ConnectScript (Join-Path -Path $repo -ChildPath 'tests/Connect-FixtureGroup.ps1') `
    -PingCount 1 -ConnectAttempts 1 `
    -CacheFile (& $data 'cache.json') -HistoryFile (& $data 'history.json') -LogCacheFile (& $data 'logs.json') `
    -PerfHistoryFile (& $data 'perf.json') -VolumePerfFile (& $data 'volperf.json') `
    -VolumeHistoryFile (& $data 'volhist.bin') -EventFile (& $data 'events.json') `
    -SummaryNotesFile (& $data 'summary-notes.json') -LogPath (& $data 'log')
