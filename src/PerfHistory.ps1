# Per-array performance history (20-minute slots) and its file.
# Dot-sourced by Start-HPEStorageDashboard.ps1 into its script scope: it uses that script's parameters
# and shares its $script: state, so files load in the order listed there.

# ----- Performance history ---------------------------------------------------------------------------------
# Kept -PerfHistoryDays (30 by default) in -PerfHistoryFile, every sample (no thinning), so a monthly summary's
# peaks and percentiles are as exact as last week's:
#   fleet:  one sample per round, [unix s, IOPS, throughput bytes/s, IOPS-weighted latency us or -1 with no I/O].
#           A round where any array that was read didn't return performance is skipped, so a failed lookup
#           never shows up as a dip in the fleet total.
#   arrays: one sample per array per round it was read, [unix s, read IOPS, write IOPS, read bytes/s,
#           write bytes/s, read latency us, write latency us] (latency -1 when that direction had no I/O).
# Written by hand rather than with ConvertTo-Json: 20 arrays x 30 days is ~170,000 samples (~9 MB), and building
# that through ConvertTo-Json every round would stall the web server for many seconds. Each sample's JSON text is
# made once, when it's added, and kept in $perfText beside it (same order), so a save only joins strings: about
# 20 ms instead of a second of formatting numbers.
#
# Samples stay plain double[] (small, and quick to loop over and write). $ArraySample and $FleetSample name where
# each value sits. A function that reads samples copies the indexes it needs into locals first
# ($iAt = $ArraySample.At): in a loop over every sample a local is as fast as a literal 0, while reading the
# table each time is about five times slower.
$ArraySample = @{ At = 0; ReadIops = 1; WriteIops = 2; ReadBps = 3; WriteBps = 4; ReadLatency = 5; WriteLatency = 6 }
$FleetSample = @{ At = 0; Iops = 1; Bps = 2; Latency = 3 }

$perfHistory  = [System.Collections.Generic.List[double[]]]::new()
$arrayPerf    = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[double[]]]]::new([System.StringComparer]::OrdinalIgnoreCase)
$perfText     = @{
    Fleet  = [System.Collections.Generic.List[string]]::new()
    Arrays = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[string]]]::new([System.StringComparer]::OrdinalIgnoreCase)
}
$perfVersion  = 0
if ($PerfHistoryFile -and (Test-Path -LiteralPath $PerfHistoryFile -PathType Leaf)) {
    try {
        $savedPerf = Get-Content -LiteralPath $PerfHistoryFile -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        # version 1 files had only the fleet samples, under 'samples'
        # @(): a file holding one sample would otherwise come out of the if as that sample's numbers, not a list of one sample.
        $fleetSaved = @(if ($savedPerf.ContainsKey('fleet')) { $savedPerf['fleet'] } else { $savedPerf['samples'] })
        foreach ($sample in @($fleetSaved)) {
            if ($null -eq $sample) { continue }
            $p = [double[]]@($sample[0], $sample[1], $sample[2], $sample[3])
            $perfHistory.Add($p); $perfText.Fleet.Add('[' + ($p -join ',') + ']')
        }
        $arraySamples = 0
        if ($savedPerf.ContainsKey('arrays') -and $null -ne $savedPerf['arrays']) {
            foreach ($name in $savedPerf['arrays'].Keys) {
                $list = [System.Collections.Generic.List[double[]]]::new()
                $text = [System.Collections.Generic.List[string]]::new()
                foreach ($sample in @($savedPerf['arrays'][$name])) {
                    if ($null -eq $sample) { continue }
                    $p = [double[]]@($sample[0], $sample[1], $sample[2], $sample[3], $sample[4], $sample[5], $sample[6])
                    $list.Add($p); $text.Add('[' + ($p -join ',') + ']')
                }
                $arrayPerf[$name] = $list
                $perfText.Arrays[$name] = $text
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
    $cutoff = $now - $PerfHistoryDays * 86400
    $num    = { param($v) if ($null -eq $v) { -1.0 } else { [double]$v } }
    $iAt    = $ArraySample.At

    $up       = @($Rows | Where-Object -FilterScript { $_.Status -eq 'Up' })
    $withPerf = @($up | Where-Object -FilterScript { $null -ne (Get-FieldValue -Object $_ -Name 'Perf') })
    if ($withPerf.Count -eq 0) { return }

    # Per array: every array that returned performance this round.
    foreach ($row in $withPerf) {
        $perf = $row.Perf
        if (-not $script:arrayPerf.ContainsKey($row.Name)) {
            $script:arrayPerf[$row.Name] = [System.Collections.Generic.List[double[]]]::new()
            $script:perfText.Arrays[$row.Name] = [System.Collections.Generic.List[string]]::new()
        }
        $list = $script:arrayPerf[$row.Name]
        $text = $script:perfText.Arrays[$row.Name]
        # In $ArraySample order. Rounded here so the file stays compact.
        $p = [double[]]@(
            $now,
            [math]::Round([double](Get-FieldValue -Object $perf -Name 'ReadIops'), 1),
            [math]::Round([double](Get-FieldValue -Object $perf -Name 'WriteIops'), 1),
            [math]::Round([double](Get-FieldValue -Object $perf -Name 'ReadThroughput')),
            [math]::Round([double](Get-FieldValue -Object $perf -Name 'WriteThroughput')),
            [math]::Round((& $num (Get-FieldValue -Object $perf -Name 'ReadLatency')), 1),
            [math]::Round((& $num (Get-FieldValue -Object $perf -Name 'WriteLatency')), 1))
        $list.Add($p); $text.Add('[' + ($p -join ',') + ']')
    }
    foreach ($name in @($script:arrayPerf.Keys)) {
        $list = $script:arrayPerf[$name]
        $text = $script:perfText.Arrays[$name]
        while ($list.Count -and $list[0][$iAt] -lt $cutoff) { $list.RemoveAt(0); $text.RemoveAt(0) }
        if ($list.Count -eq 0) { [void]$script:arrayPerf.Remove($name); [void]$script:perfText.Arrays.Remove($name) }
    }

    try { Update-SpikeState -Names @($withPerf | ForEach-Object -Process { [string]$_.Name }) }
    catch { Write-DashboardLog -Level Warning -Message "Spike detection failed: $($_.Exception.Message) (at $(Get-ErrorLocation -ErrorRecord $_))" }

    # Fleet: only rounds where every array that was read returned performance.
    if ($withPerf.Count -eq $up.Count) {
        $iops = 0.0; $throughput = 0.0; $latencyWeighted = 0.0
        foreach ($row in $withPerf) {
            $rowIops = [double](Get-FieldValue -Object $row.Perf -Name 'Iops')
            $latency = Get-FieldValue -Object $row.Perf -Name 'Latency'
            $iops += $rowIops
            $throughput += [double](Get-FieldValue -Object $row.Perf -Name 'Throughput')
            if ($null -ne $latency) { $latencyWeighted += [double]$latency * $rowIops }
        }
        $p = [double[]]@($now, [math]::Round($iops, 1), [math]::Round($throughput),
            $(if ($iops -gt 0) { [math]::Round($latencyWeighted / $iops, 1) } else { -1 }))
        $script:perfHistory.Add($p); $script:perfText.Fleet.Add('[' + ($p -join ',') + ']')
    }
    while ($script:perfHistory.Count -and $script:perfHistory[0][$FleetSample.At] -lt $cutoff) {
        $script:perfHistory.RemoveAt(0); $script:perfText.Fleet.RemoveAt(0)
    }
    $script:perfVersion++

    if (-not $PerfHistoryFile) { return }
    $null = Save-FileAtomic -Path $PerfHistoryFile -Description 'performance history' -Text {
        $sb = [System.Text.StringBuilder]::new()
        [void]$sb.Append('{"version":2,"fleet":[').Append([string]::Join(',', $script:perfText.Fleet)).Append('],"arrays":{')
        $first = $true
        foreach ($name in $script:arrayPerf.Keys) {
            if (-not $first) { [void]$sb.Append(',') }
            $first = $false
            [void]$sb.Append((ConvertTo-Json -InputObject $name -Compress)).Append(':[')
            [void]$sb.Append([string]::Join(',', $script:perfText.Arrays[$name])).Append(']')
        }
        [void]$sb.Append('}}')
        $sb.ToString()
    }
}
