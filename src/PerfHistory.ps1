# Per-array performance history (20-minute slots) and its file.
# Dot-sourced by Start-HPEStorageDashboard.ps1 into its script scope: it uses that script's parameters
# and shares its $script: state, so files load in the order listed there.

# ----- Performance history ---------------------------------------------------------------------------------
# Kept 7 days in -PerfHistoryFile:
#   fleet:  one sample per round, [unix s, IOPS, throughput bytes/s, IOPS-weighted latency us or -1 with no I/O].
#           A round where any array that was read didn't return performance is skipped, so a failed lookup
#           never shows up as a dip in the fleet total.
#   arrays: one sample per array per round it was read, [unix s, read IOPS, write IOPS, read bytes/s,
#           write bytes/s, read latency us, write latency us] (latency -1 when that direction had no I/O).
# Written by hand rather than with ConvertTo-Json: 20 arrays x 7 days is ~40,000 samples, and building that
# through ConvertTo-Json every round would stall the web server for seconds.

$perfHistory  = [System.Collections.Generic.List[double[]]]::new()
$arrayPerf    = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[double[]]]]::new([System.StringComparer]::OrdinalIgnoreCase)
$perfVersion  = 0
if ($PerfHistoryFile -and (Test-Path -LiteralPath $PerfHistoryFile -PathType Leaf)) {
    try {
        $savedPerf = Get-Content -LiteralPath $PerfHistoryFile -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        # version 1 files had only the fleet samples, under 'samples'
        $fleetSaved = if ($savedPerf.ContainsKey('fleet')) { $savedPerf['fleet'] } else { $savedPerf['samples'] }
        foreach ($sample in @($fleetSaved)) { if ($null -ne $sample) { $perfHistory.Add([double[]]@($sample[0], $sample[1], $sample[2], $sample[3])) } }
        $arraySamples = 0
        if ($savedPerf.ContainsKey('arrays') -and $null -ne $savedPerf['arrays']) {
            foreach ($name in $savedPerf['arrays'].Keys) {
                $list = [System.Collections.Generic.List[double[]]]::new()
                foreach ($sample in @($savedPerf['arrays'][$name])) {
                    if ($null -ne $sample) { $list.Add([double[]]@($sample[0], $sample[1], $sample[2], $sample[3], $sample[4], $sample[5], $sample[6])) }
                }
                $arrayPerf[$name] = $list
                $arraySamples += $list.Count
            }
        }
        $perfVersion = 1
        Write-DashboardLog -Message "Loaded performance history from $PerfHistoryFile ($($perfHistory.Count) fleet samples, $arraySamples samples for $($arrayPerf.Count) arrays)."
    }
    catch {
        Write-DashboardLog -Level Warning -Message "Ignoring unreadable performance history $PerfHistoryFile : $($_.Exception.Message)"
    }
}

function Update-PerfHistory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Rows
    )

    $now    = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $cutoff = $now - 7 * 86400
    $num    = { param($v) if ($null -eq $v) { -1.0 } else { [double]$v } }

    $up       = @($Rows | Where-Object -FilterScript { $_.Status -eq 'Up' })
    $withPerf = @($up | Where-Object -FilterScript { $null -ne (Get-RowValue -Row $_ -Name 'Perf') })
    if ($withPerf.Count -eq 0) { return }

    # Per array: every array that returned performance this round.
    foreach ($row in $withPerf) {
        $perf = $row.Perf
        if (-not $script:arrayPerf.ContainsKey($row.Name)) { $script:arrayPerf[$row.Name] = [System.Collections.Generic.List[double[]]]::new() }
        $list = $script:arrayPerf[$row.Name]
        # Rounded here so the file stays compact and saving needs no per-number work.
        $list.Add([double[]]@(
            $now,
            [math]::Round([double](Get-LogField -Entry $perf -Name 'ReadIops'), 1),
            [math]::Round([double](Get-LogField -Entry $perf -Name 'WriteIops'), 1),
            [math]::Round([double](Get-LogField -Entry $perf -Name 'ReadThroughput')),
            [math]::Round([double](Get-LogField -Entry $perf -Name 'WriteThroughput')),
            [math]::Round((& $num (Get-LogField -Entry $perf -Name 'ReadLatency')), 1),
            [math]::Round((& $num (Get-LogField -Entry $perf -Name 'WriteLatency')), 1)))
        while ($list.Count -and $list[0][0] -lt $cutoff) { $list.RemoveAt(0) }
    }
    foreach ($name in @($script:arrayPerf.Keys)) {
        $list = $script:arrayPerf[$name]
        while ($list.Count -and $list[0][0] -lt $cutoff) { $list.RemoveAt(0) }
        if ($list.Count -eq 0) { [void]$script:arrayPerf.Remove($name) }
    }

    try { Update-SpikeState -Names @($withPerf | ForEach-Object -Process { [string]$_.Name }) }
    catch { Write-DashboardLog -Level Warning -Message "Spike detection failed: $($_.Exception.Message) (at $(Get-ErrorLocation -ErrorRecord $_))" }

    # Fleet: only rounds where every array that was read returned performance.
    if ($withPerf.Count -eq $up.Count) {
        $iops = 0.0; $throughput = 0.0; $latencyWeighted = 0.0
        foreach ($row in $withPerf) {
            $rowIops = [double](Get-LogField -Entry $row.Perf -Name 'Iops')
            $latency = Get-LogField -Entry $row.Perf -Name 'Latency'
            $iops += $rowIops
            $throughput += [double](Get-LogField -Entry $row.Perf -Name 'Throughput')
            if ($null -ne $latency) { $latencyWeighted += [double]$latency * $rowIops }
        }
        $script:perfHistory.Add([double[]]@($now, [math]::Round($iops, 1), [math]::Round($throughput),
            $(if ($iops -gt 0) { [math]::Round($latencyWeighted / $iops, 1) } else { -1 })))
    }
    while ($script:perfHistory.Count -and $script:perfHistory[0][0] -lt $cutoff) { $script:perfHistory.RemoveAt(0) }
    $script:perfVersion++

    if (-not $PerfHistoryFile) { return }
    $tempFile = "$PerfHistoryFile.tmp"
    # Numbers are written with the invariant culture (a decimal point, never a comma) whatever the server's
    # regional settings.
    $thread  = [System.Threading.Thread]::CurrentThread
    $culture = $thread.CurrentCulture
    try {
        $thread.CurrentCulture = [cultureinfo]::InvariantCulture
        $sb = [System.Text.StringBuilder]::new()
        $writeList = {
            param($List)
            $firstSample = $true
            foreach ($p in $List) {
                if (-not $firstSample) { [void]$sb.Append(',') }
                $firstSample = $false
                [void]$sb.Append('[').Append($p -join ',').Append(']')
            }
        }
        [void]$sb.Append('{"version":2,"fleet":[')
        & $writeList $script:perfHistory
        [void]$sb.Append('],"arrays":{')
        $first = $true
        foreach ($name in $script:arrayPerf.Keys) {
            if (-not $first) { [void]$sb.Append(',') }
            $first = $false
            [void]$sb.Append((ConvertTo-Json -InputObject $name -Compress)).Append(':[')
            & $writeList $script:arrayPerf[$name]
            [void]$sb.Append(']')
        }
        [void]$sb.Append('}}')
        [System.IO.File]::WriteAllText($tempFile, $sb.ToString(), [System.Text.UTF8Encoding]::new($false))
        [System.IO.File]::Move($tempFile, $PerfHistoryFile, $true)
    }
    catch {
        Write-DashboardLog -Level Warning -Message "Could not write performance history $PerfHistoryFile : $($_.Exception.Message)"
    }
    finally {
        $thread.CurrentCulture = $culture
    }
}
