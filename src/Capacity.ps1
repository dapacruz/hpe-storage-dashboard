# Capacity history and the days-to-full forecast.
# Dot-sourced by Start-HPEStorageDashboard.ps1 into its script scope: it uses that script's parameters
# and shares its $script: state, so files load in the order listed there.

# ----- Capacity history and forecast -----------------------------------------------------------------------
# Samples are [unix seconds, used bytes, capacity bytes]. Kept in memory per array and saved compactly.

$history      = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[double[]]]]::new([System.StringComparer]::OrdinalIgnoreCase)
$historyDirty = $false

if ($HistoryFile -and (Test-Path -LiteralPath $HistoryFile -PathType Leaf)) {
    try {
        $savedHistory = Get-Content -LiteralPath $HistoryFile -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        $sampleCount  = 0
        foreach ($name in $savedHistory['arrays'].Keys) {
            $list = [System.Collections.Generic.List[double[]]]::new()
            foreach ($point in $savedHistory['arrays'][$name]) {
                $list.Add([double[]]@($point[0], $point[1], $point[2]))
            }
            $history[$name] = $list
            $sampleCount   += $list.Count
        }
        Write-DashboardLog -Message "Loaded capacity history from $HistoryFile ($($history.Count) arrays, $sampleCount samples)."
    }
    catch {
        Write-DashboardLog -Level Warning -Message "Ignoring unreadable history file $HistoryFile : $($_.Exception.Message)"
    }
}

function Update-CapacityHistory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Rows
    )

    if (-not $HistoryFile) { return }
    $now      = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $interval = $HistoryIntervalMinutes * 60

    # Only fresh reads are recorded; stale or failed rows would just repeat old numbers.
    foreach ($row in $Rows) {
        if ($row.Status -ne 'Up' -or $null -eq $row.CapacityBytes -or $null -eq $row.UsedBytes) { continue }
        if (-not $script:history.ContainsKey($row.Name)) {
            $script:history[$row.Name] = [System.Collections.Generic.List[double[]]]::new()
        }
        $points = $script:history[$row.Name]
        # 30 s of slack so a collection that runs slightly early still lands in the next interval.
        if ($points.Count -eq 0 -or ($now - $points[$points.Count - 1][0]) -ge ($interval - 30)) {
            $points.Add([double[]]@($now, [double]$row.UsedBytes, [double]$row.CapacityBytes))
            $script:historyDirty = $true
        }
    }
    if (-not $script:historyDirty) { return }

    # Retention: drop samples older than -HistoryDays; past 14 days keep only the last sample of each day.
    $cutoff  = $now - $HistoryDays * 86400
    $compact = $now - 14 * 86400
    foreach ($name in @($script:history.Keys)) {
        $daily  = [ordered]@{}
        $recent = [System.Collections.Generic.List[double[]]]::new()
        foreach ($point in $script:history[$name]) {
            if ($point[0] -lt $cutoff) { continue }
            if ($point[0] -lt $compact) { $daily[[string][math]::Floor($point[0] / 86400)] = $point }
            else { $recent.Add($point) }
        }
        $kept = [System.Collections.Generic.List[double[]]]::new()
        foreach ($point in $daily.Values) { $kept.Add($point) }
        $kept.AddRange($recent)
        if ($kept.Count -gt 0) { $script:history[$name] = $kept } else { [void]$script:history.Remove($name) }
    }

    # Temp file + swap, like the cache, so a kill mid-write can't corrupt the history.
    $tempFile = "$HistoryFile.tmp"
    try {
        $arrays = [ordered]@{}
        foreach ($name in $script:history.Keys) {
            $out = [System.Collections.Generic.List[object]]::new()
            foreach ($point in $script:history[$name]) { $out.Add(@([long]$point[0], [long]$point[1], [long]$point[2])) }
            $arrays[$name] = $out
        }
        [ordered]@{ version = 1; arrays = $arrays } |
            ConvertTo-Json -Depth 5 -Compress |
            Set-Content -LiteralPath $tempFile -Encoding utf8 -ErrorAction Stop
        [System.IO.File]::Move($tempFile, $HistoryFile, $true)
        $script:historyDirty = $false
    }
    catch {
        Write-DashboardLog -Level Warning -Message "Could not write history file $HistoryFile : $($_.Exception.Message)"
    }
}

# Least-squares straight line through used space over the last -ForecastDays, projected forward to the
# warning level, the critical level and full. State: collecting (not enough history yet), flat (not growing),
# or growing. Days are 0 when the level has already been reached.
function Get-CapacityForecast {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Name,

        [double]$Capacity,

        [double]$Used
    )

    $result = [ordered]@{
        State          = 'collecting'
        GrowthPerDay   = $null
        DaysToWarning  = $null
        DaysToCritical = $null
        DaysToFull     = $null
        WindowDays     = 0
        WindowHours    = 0
        Points         = 0
    }
    if (-not $HistoryFile -or $Capacity -le 0 -or -not $script:history.ContainsKey($Name)) { return [pscustomobject]$result }

    $since  = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $ForecastDays * 86400
    $points = [System.Collections.Generic.List[double[]]]::new()
    foreach ($point in $script:history[$Name]) { if ($point[0] -ge $since) { $points.Add($point) } }

    # The span check uses the unrounded value; the rounded ones are only for display.
    $spanDays = 0.0
    if ($points.Count -ge 2) { $spanDays = ($points[$points.Count - 1][0] - $points[0][0]) / 86400 }
    $result.Points      = $points.Count
    $result.WindowDays  = [math]::Round($spanDays, 1)
    $result.WindowHours = [math]::Round($spanDays * 24, 1)
    if ($points.Count -lt 6 -or ($spanDays * 24) -lt $ForecastMinimumHours) { return [pscustomobject]$result }

    $t0 = $points[0][0]
    $n  = $points.Count
    $sumX = 0.0; $sumY = 0.0
    foreach ($point in $points) { $sumX += ($point[0] - $t0) / 86400; $sumY += $point[1] }
    $meanX = $sumX / $n; $meanY = $sumY / $n
    $sxy = 0.0; $sxx = 0.0
    foreach ($point in $points) {
        $dx   = ($point[0] - $t0) / 86400 - $meanX
        $sxy += $dx * ($point[1] - $meanY)
        $sxx += $dx * $dx
    }
    if ($sxx -le 0) { return [pscustomobject]$result }

    $slope = $sxy / $sxx                       # bytes per day
    $result.GrowthPerDay = [math]::Round($slope)
    if ($slope -le 0) {
        $result.State = 'flat'
        return [pscustomobject]$result
    }

    $result.State = 'growing'
    foreach ($level in @(
            @{ Key = 'DaysToWarning'; FreePercent = $WarningPercent },
            @{ Key = 'DaysToCritical'; FreePercent = $CriticalPercent },
            @{ Key = 'DaysToFull'; FreePercent = 0 })) {
        $targetUsed = $Capacity * (1 - $level.FreePercent / 100)
        $result[$level.Key] = if ($Used -ge $targetUsed) { 0 } else { [math]::Round(($targetUsed - $Used) / $slope, 1) }
    }
    [pscustomobject]$result
}

# Sparkline points and recent change for one array. The sparkline covers the last -ForecastDays, thinned to
# at most 60 evenly spaced slots (last sample in each). Day/Week compare the newest sample with the newest one
# at least 24 h / 7 d older; when history is shorter than that, they fall back to the oldest sample and are
# marked Full = $false so the page can say over how many hours the change was measured.
function Get-CapacityTrend {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Name
    )

    if (-not $HistoryFile -or -not $script:history.ContainsKey($Name)) { return $null }
    $all = $script:history[$Name]
    if ($all.Count -eq 0) { return $null }

    $now    = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $latest = $all[$all.Count - 1]
    $since  = $now - $ForecastDays * 86400

    $window = [System.Collections.Generic.List[double[]]]::new()
    foreach ($point in $all) { if ($point[0] -ge $since) { $window.Add($point) } }

    $slots = 60
    $spark = [System.Collections.Generic.List[object]]::new()
    if ($window.Count -gt 0) {
        $first    = $window[0][0]
        $span     = [math]::Max(1, $latest[0] - $first)
        $lastSlot = -1
        foreach ($point in $window) {
            $slot  = [math]::Min($slots - 1, [math]::Floor(($point[0] - $first) / $span * $slots))
            $entry = @([long]$point[0], [long]$point[1])
            if ($slot -ne $lastSlot) { $spark.Add($entry); $lastSlot = $slot }
            else { $spark[$spark.Count - 1] = $entry }
        }
    }

    $changeOver = {
        param([double]$Seconds)
        $target = $now - $Seconds
        $base   = $null
        foreach ($point in $all) {
            if ($point[0] -le $target) { $base = $point } else { break }
        }
        $fullPeriod = $null -ne $base
        if (-not $fullPeriod) { $base = $all[0] }
        if ($base[0] -ge $latest[0]) { return $null }
        [pscustomobject]@{
            Bytes = [long]($latest[1] - $base[1])
            Hours = [math]::Round(($latest[0] - $base[0]) / 3600, 1)
            Full  = $fullPeriod
        }
    }

    [pscustomobject]@{
        Points   = $spark
        Day      = & $changeOver 86400
        Week     = & $changeOver (7 * 86400)
        Capacity = [long]$latest[2]
    }
}
