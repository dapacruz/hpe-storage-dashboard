# The snapshot shown to the page and starting a background collection round.
# Dot-sourced by Start-HPEStorageDashboard.ps1 into its script scope: it uses that script's parameters
# and shares its $script: state, so files load in the order listed there.

# ----- Snapshot and background collection ------------------------------------------------------------------

$snapshot = [pscustomobject]@{ GeneratedAt = $null; Rows = @() }
$collectJob   = $null
$collectError = $null
$lastDetailStart = [datetime]::MinValue
$collectWithDetails = $false
$lastStart    = [datetime]::MinValue

if ($CacheFile -and (Test-Path -LiteralPath $CacheFile -PathType Leaf)) {
    try {
        $saved = Get-Content -LiteralPath $CacheFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $saved.generatedAt) { throw 'File has no generatedAt timestamp.' }
        # ConvertFrom-Json may hand back a DateTime (Local or Utc kind) or a string; normalize to local time
        # so the freshness check below compares like with like.
        $generated = if ($saved.generatedAt -is [datetime]) {
            if ($saved.generatedAt.Kind -eq [System.DateTimeKind]::Utc) { $saved.generatedAt.ToLocalTime() } else { $saved.generatedAt }
        }
        else {
            [datetimeoffset]::Parse([string]$saved.generatedAt, [cultureinfo]::InvariantCulture).LocalDateTime
        }
        $snapshot = [pscustomobject]@{ GeneratedAt = $generated; Rows = @($saved.arrays) }
        # Caches written before hardware severities used the array's words say crit/warn.
        & {
            $oldSeverity = @{ crit = 'critical'; warn = 'warning' }
            foreach ($row in $snapshot.Rows) {
                $hardware = Get-FieldValue -Object $row -Name 'Hardware'
                if ($null -eq $hardware) { continue }
                $status = [string](Get-FieldValue -Object $hardware -Name 'Status')
                if ($oldSeverity.ContainsKey($status)) { $hardware.Status = $oldSeverity[$status] }
                foreach ($problem in @(Get-FieldValue -Object $hardware -Name 'Problems')) {
                    $severity = [string](Get-FieldValue -Object $problem -Name 'Severity')
                    if ($oldSeverity.ContainsKey($severity)) { $problem.Severity = $oldSeverity[$severity] }
                }
            }
        }
        # Caches written before the fix in Merge-LastGoodData hold an unreadable row's one last known alarm as an object,
        # not a list (the page iterates it).
        & {
            foreach ($row in $snapshot.Rows) {
                $alarms = $row.PSObject.Properties['Alarms']
                if ($null -ne $alarms) { $alarms.Value = @(if ($null -ne $alarms.Value) { $alarms.Value }) }
            }
        }
        # A snapshot younger than the interval isn't re-collected at startup.
        $lastStart = $snapshot.GeneratedAt
        Write-DashboardLog -Message "Loaded snapshot from $CacheFile (collected $($snapshot.GeneratedAt))."
    }
    catch {
        Write-DashboardLog -Level Warning -Message "Ignoring unreadable cache file $CacheFile : $($_.Exception.Message)"
    }
}

function Start-ArrayCollection {
    [CmdletBinding()]
    param(
        # Collect detail-panel data now regardless of -DetailRefreshMinutes (the Refresh button).
        [switch]$IncludeDetails
    )

    if ($null -ne $script:collectJob) { return }
    $withDetails = $IncludeDetails -or ((Get-Date) - $script:lastDetailStart).TotalMinutes -ge $DetailRefreshMinutes
    if ($withDetails) { $script:lastDetailStart = Get-Date }

    $jobParams = $collectParams.Clone()
    $jobParams.CollectDetails = [bool]$withDetails
    $script:collectWithDetails = [bool]$withDetails

    $script:lastStart  = Get-Date
    $script:collectJob = Start-ThreadJob -Name 'HPEStorageDashboard' -ScriptBlock $collector `
        -ArgumentList $inventory, $jobParams, $ThrottleLimit
    Write-DashboardLog -Message ('Collecting from {0} arrays (throttle {1}){2}...' -f
        $inventory.Count, $ThrottleLimit, $(if ($withDetails) { ', with details' } else { '' }))
}
