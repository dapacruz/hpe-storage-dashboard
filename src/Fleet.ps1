# Fleet-wide views: array log summary, fleet totals and the /api/status payload.
# Dot-sourced by Start-HPEStorageDashboard.ps1 into its script scope: it uses that script's parameters
# and shares its $script: state, so files load in the order listed there.

# ----- Fleet-wide array log view ---------------------------------------------------------------------------
# /api/logs returns every array's kept log entries in a range (compact keys); the page groups them by issue.
# Both the list and the 24-hour summary are cached until the logs change or 5 minutes pass.

$logViewCache = @{}

function Get-FleetLogEntries {
    [CmdletBinding()]
    param([int]$Days)

    $key = '{0}|{1}|{2}' -f $Days, $script:logsVersion, [math]::Floor([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() / 300)
    if ($script:logViewCache.ContainsKey("list|$Days") -and $script:logViewCache["list|$Days"].Key -eq $key) { return $script:logViewCache["list|$Days"].Value }

    $since   = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $Days * 86400
    $entries = [System.Collections.Generic.List[object]]::new()
    $arrays  = [System.Collections.Generic.List[object]]::new()
    foreach ($name in @($script:arrayLogs.Keys | Sort-Object)) {
        $log = $script:arrayLogs[$name]
        $arrays.Add([ordered]@{
            name        = $name
            collectedAt = $log.CollectedAt
            stale       = [bool]$log.Stale
            saved       = [bool](Get-FieldValue -Object $log -Name 'Saved')
            truncated   = [bool]$log.Truncated
            error       = $log.Error
        })
        foreach ($e in $log.Entries) {
            $epoch = [long](Get-FieldValue -Object $e -Name 'Epoch')
            if ($epoch -lt $since) { continue }
            $entries.Add([ordered]@{
                a = $name
                t = $epoch
                s = Get-FieldValue -Object $e -Name 'Severity'
                m = Get-FieldValue -Object $e -Name 'Summary'
                x = Get-FieldValue -Object $e -Name 'Activity'
                c = Get-FieldValue -Object $e -Name 'Category'
                g = Get-FieldValue -Object $e -Name 'Target'
                y = Get-FieldValue -Object $e -Name 'TargetType'
            })
        }
    }
    $value = [ordered]@{ days = $Days; arrays = $arrays; entries = $entries } | ConvertTo-Json -Depth 4 -Compress
    $script:logViewCache["list|$Days"] = @{ Key = $key; Value = $value }
    $value
}

function Get-FleetLogSummary {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param()

    $key = '{0}|{1}' -f $script:logsVersion, [math]::Floor([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() / 300)
    if ($script:logViewCache.ContainsKey('summary') -and $script:logViewCache['summary'].Key -eq $key) { return $script:logViewCache['summary'].Value }

    $since    = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 86400
    $count    = 0
    $critical = 0
    $issues   = @{}
    foreach ($name in $script:arrayLogs.Keys) {
        foreach ($e in $script:arrayLogs[$name].Entries) {
            if ([long](Get-FieldValue -Object $e -Name 'Epoch') -lt $since) { continue }
            $count++
            if ((Get-FieldValue -Object $e -Name 'Severity') -eq 'critical') { $critical++ }
            $summary = [string](Get-FieldValue -Object $e -Name 'Summary')
            if (-not $issues.ContainsKey($summary)) { $issues[$summary] = [System.Collections.Generic.HashSet[string]]::new() }
            [void]$issues[$summary].Add($name)
        }
    }
    $top = $issues.GetEnumerator() | Sort-Object -Property { $_.Value.Count } -Descending | Select-Object -First 1
    $value = [ordered]@{
        last24h  = $count
        critical = $critical
        issues   = $issues.Count
        top      = if ($top) { [ordered]@{ summary = $top.Key; arrays = $top.Value.Count } } else { $null }
        version  = $script:logsVersion
    }
    $script:logViewCache['summary'] = @{ Key = $key; Value = $value }
    $value
}

# Fleet-wide capacity totals from the latest snapshot. Arrays without capacity numbers are left out; arrays
# showing last-known (stale) numbers are included and counted, so the page can say so. Data reduction is
# fleet-weighted: (used + bytes saved by dedupe/compression) / used, over arrays that report it.
function Get-FleetSummary {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param()

    $inScope = [System.Collections.Generic.HashSet[string]]::new([string[]]@($inventory.Name), [System.StringComparer]::OrdinalIgnoreCase)
    $fleet = [ordered]@{
        arrays = 0; stale = 0; capacity = 0.0; used = 0.0; free = 0.0
        growthPerDay = 0.0; growthArrays = 0
        reductionUsed = 0.0; reductionSaved = 0.0; reductionArrays = 0
        soonest = $null
        perfArrays = 0; readIops = 0.0; writeIops = 0.0; throughput = 0.0; readThroughput = 0.0; writeThroughput = 0.0
        latencyWeighted = 0.0; busiest = $null; slowest = $null; fastest = $null; deepest = $null
        trend = $null
    }
    try { $fleet.trend = Get-FleetTrend }
    catch { Write-DashboardLog -Level Warning -Message "Fleet trend failed: $($_.Exception.Message) (at $(Get-ErrorLocation -ErrorRecord $_))" }
    foreach ($row in $script:snapshot.Rows) {
        if (-not $inScope.Contains([string]$row.Name)) { continue }
        $capacity = Get-FieldValue -Object $row -Name 'CapacityBytes'
        if ($null -eq $capacity -or [double]$capacity -le 0) { continue }
        $used = [double](Get-FieldValue -Object $row -Name 'UsedBytes')
        $fleet.arrays++
        if (Get-FieldValue -Object $row -Name 'DataStale') { $fleet.stale++ }
        $fleet.capacity += [double]$capacity
        $fleet.used     += $used
        $fleet.free     += [double](Get-FieldValue -Object $row -Name 'FreeBytes')

        $forecast = Get-FieldValue -Object $row -Name 'Forecast'
        if ($null -ne $forecast) {
            $state = Get-FieldValue -Object $forecast -Name 'State'
            if ($state -in 'growing', 'flat') {
                $fleet.growthPerDay += [double](Get-FieldValue -Object $forecast -Name 'GrowthPerDay')
                $fleet.growthArrays++
            }
            $toFull = Get-FieldValue -Object $forecast -Name 'DaysToFull'
            if ($state -eq 'growing' -and $null -ne $toFull -and ($null -eq $fleet.soonest -or [double]$toFull -lt $fleet.soonest.days)) {
                $fleet.soonest = [ordered]@{ name = [string]$row.Name; days = [double]$toFull }
            }
        }

        # Performance only from arrays read this round; last-known numbers would be a stale snapshot of load.
        $perf = Get-FieldValue -Object $row -Name 'Perf'
        if ($null -ne $perf -and $row.Status -eq 'Up') {
            $iops    = [double](Get-FieldValue -Object $perf -Name 'Iops')
            $latency = Get-FieldValue -Object $perf -Name 'Latency'
            $fleet.perfArrays++
            $fleet.readIops        += [double](Get-FieldValue -Object $perf -Name 'ReadIops')
            $fleet.writeIops       += [double](Get-FieldValue -Object $perf -Name 'WriteIops')
            $fleet.readThroughput  += [double](Get-FieldValue -Object $perf -Name 'ReadThroughput')
            $fleet.writeThroughput += [double](Get-FieldValue -Object $perf -Name 'WriteThroughput')
            $fleet.throughput      += [double](Get-FieldValue -Object $perf -Name 'Throughput')
            if ($null -ne $latency) { $fleet.latencyWeighted += [double]$latency * $iops }
            if ($iops -gt 0 -and ($null -eq $fleet.busiest -or $iops -gt $fleet.busiest.iops)) {
                $fleet.busiest = [ordered]@{ name = [string]$row.Name; iops = $iops }
            }
            # Highest latency among arrays doing real work, so a nearly idle array's odd number doesn't win.
            if ($null -ne $latency -and $iops -ge 100 -and ($null -eq $fleet.slowest -or [double]$latency -gt $fleet.slowest.latency)) {
                $fleet.slowest = [ordered]@{ name = [string]$row.Name; latency = [double]$latency; iops = $iops }
            }
            $rowThroughput = [double](Get-FieldValue -Object $perf -Name 'Throughput')
            if ($rowThroughput -gt 0 -and ($null -eq $fleet.fastest -or $rowThroughput -gt $fleet.fastest.throughput)) {
                $fleet.fastest = [ordered]@{ name = [string]$row.Name; throughput = $rowThroughput }
            }
            # Queue depth (outstanding I/Os) by Little's Law: IOPS x latency in seconds (latency is in microseconds).
            if ($null -ne $latency -and $iops -gt 0) {
                $queueDepth = $iops * [double]$latency / 1e6
                if ($null -eq $fleet.deepest -or $queueDepth -gt $fleet.deepest.qd) {
                    $fleet.deepest = [ordered]@{ name = [string]$row.Name; qd = $queueDepth }
                }
            }
        }

        $details = Get-FieldValue -Object $row -Name 'Details'
        $group   = if ($null -ne $details) { Get-FieldValue -Object $details -Name 'Group' } else { $null }
        $saved   = if ($null -ne $group) { Get-FieldValue -Object $group -Name 'DataReductionBytes' } else { $null }
        if ($null -ne $saved -and $used -gt 0) {
            $fleet.reductionUsed  += $used
            $fleet.reductionSaved += [double]$saved
            $fleet.reductionArrays++
        }
    }
    $fleet
}

# The /api/status JSON: the latest snapshot merged onto the current inventory (arrays never collected yet show
# as Checking, cached rows for arrays no longer in scope are dropped) plus the fleet-wide settings and summaries.
function Get-StatusJson {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $byName = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($row in $script:snapshot.Rows) { $byName[[string]$row.Name] = $row }

    $rows = foreach ($item in $inventory) {
        if ($byName.ContainsKey($item.Name)) {
            # Details stay server-side; the page fetches them from /api/detail when a panel is opened.
            $byName[$item.Name] | Select-Object -Property * -ExcludeProperty Details
        }
        else {
            [pscustomobject]@{
                Name = $item.Name; Family = $item.Family; Model = $null; ConsoleUrl = $item.ConsoleUrl; Status = 'Checking'
                GroupName = $null; Version = $null; CapacityBytes = $null; UsedBytes = $null; FreeBytes = $null; FreePercent = $null
                Severity = $null; Message = $null; PingMs = $null; PingSent = 0; PingReplies = 0; Attempts = 0; DataStale = $false
                AlarmCount = 0; AlarmSeverity = $null; AlarmTotal = 0; Alarms = @(); AlarmsAll = $true; AlarmError = $null; Perf = $null; PerfError = $null; VolumeCount = $null; VolumeOffline = $null
                Hardware = $null; HardwareError = $null
                LastSuccessAt = $null; Seconds = $null; CheckedAt = $null; Forecast = $null; Trend = $null; DetailsAt = $null
            }
        }
    }

    [ordered]@{
        generatedAt    = if ($null -ne $script:snapshot.GeneratedAt) { $script:snapshot.GeneratedAt.ToString('o') } else { $null }
        collecting     = $null -ne $script:collectJob
        error          = $script:collectError
        refreshMinutes = $RefreshMinutes
        detailMinutes  = $DetailRefreshMinutes
        thresholds     = [ordered]@{ warning = $WarningPercent; critical = $CriticalPercent }
        forecast       = [ordered]@{ enabled = [bool]$HistoryFile; days = $ForecastDays; minimumHours = $ForecastMinimumHours }
        events         = Get-EventSummary
        logsVersion    = $logsVersion
        logsCollecting = $logRuns.Count -gt 0
        logSummary     = Get-FleetLogSummary
        fleet          = Get-FleetSummary
        perfVersion    = $perfVersion
        volumeVersion  = $volumeVersion
        volumeError    = $volumeError
        spikes         = @(Get-ActiveSpikes)
        sparks         = $(try { Get-RowSparks } catch { Write-DashboardLog -Level Warning -Message "Row sparklines failed: $($_.Exception.Message)"; $null })
        spikeFactor    = $SpikeFactor
        notify         = $(if ($null -ne $notify) {
            [ordered]@{
                enabled    = $true
                recipients = $notify.Recipients.Count
                level      = $NotifyLevel
                lastSent   = $(if ($notify.LastSent) { $notify.LastSent.ToString('o') } else { $null })
                lastError  = $notify.LastError
                queued     = $notify.Queue.Count
            }
        }
        else { [ordered]@{ enabled = $false } })
        arrays         = @($rows)
    } | ConvertTo-Json -Depth 8 -Compress
}
