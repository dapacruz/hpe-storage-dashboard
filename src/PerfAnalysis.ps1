# Spike detection, hourly baselines, sparklines, the heatmap and fleet trends.
# Dot-sourced by Start-HPEStorageDashboard.ps1 into its script scope: it uses that script's parameters
# and shares its $script: state, so files load in the order listed there.

# ----- Spike detection -------------------------------------------------------------------------------------
# Normal = an array's median for each hour of the day (local time) over the history kept (-PerfHistoryDays), leaving out the last
# hour so a spike in progress doesn't raise its own baseline. An hour needs samples from at least 2 days
# (18 or more); until then the all-day median is used once there are 24 hours of history, and before that
# nothing is flagged. Baselines are recomputed once an hour per array.
# A spike starts when a sample reaches -SpikeFactor x normal and clears the metric's absolute floor; it ends
# after two samples in a row back under that (about 10 minutes), so one quiet sample doesn't split it in two.

$SpikeFloor     = @{ latency = 2000.0; iops = 1000.0; throughput = 100.0 * 1MB }   # latency: level; others: increase over normal
$SpikeMinIops   = 100.0                       # latency from fewer IOPS than this is noise
$baselineCache  = @{}
$spikeState     = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)

function Get-Median {
    param([System.Collections.Generic.List[double]]$Values)
    if ($null -eq $Values -or $Values.Count -eq 0) { return $null }
    $copy = [double[]]$Values.ToArray()
    [array]::Sort($copy)
    $copy[[int][math]::Floor(($copy.Count - 1) / 2)]
}

# One sample's metric values: IOPS, throughput, and IOPS-weighted latency ($null with no I/O).
function Get-SampleMetrics {
    param([double[]]$Sample)
    # Sample layout: see $ArraySample in PerfHistory.ps1 (copied to locals: fast in loops).
    $iReadIops = $ArraySample.ReadIops; $iWriteIops = $ArraySample.WriteIops; $iReadBps = $ArraySample.ReadBps
    $iWriteBps = $ArraySample.WriteBps; $iReadLat = $ArraySample.ReadLatency
    $iWriteLat = $ArraySample.WriteLatency

    $w = 0.0; $sum = 0.0
    if ($Sample[$iReadLat] -ge 0 -and $Sample[$iReadIops] -gt 0) { $sum += $Sample[$iReadLat] * $Sample[$iReadIops]; $w += $Sample[$iReadIops] }
    if ($Sample[$iWriteLat] -ge 0 -and $Sample[$iWriteIops] -gt 0) { $sum += $Sample[$iWriteLat] * $Sample[$iWriteIops]; $w += $Sample[$iWriteIops] }
    @{
        iops       = $Sample[$iReadIops] + $Sample[$iWriteIops]
        throughput = $Sample[$iReadBps] + $Sample[$iWriteBps]
        latency    = if ($w -gt 0) { $sum / $w } else { $null }
    }
}

function Get-PerfBaseline {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Name)

    # Sample layout: see $ArraySample in PerfHistory.ps1 (copied to locals: fast in loops).
    $iAt = $ArraySample.At; $iReadIops = $ArraySample.ReadIops; $iWriteIops = $ArraySample.WriteIops
    $iReadBps = $ArraySample.ReadBps; $iWriteBps = $ArraySample.WriteBps; $iReadLat = $ArraySample.ReadLatency
    $iWriteLat = $ArraySample.WriteLatency
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $hourStamp = [long][math]::Floor($now / 3600)
    if ($script:baselineCache.ContainsKey($Name) -and $script:baselineCache[$Name].HourStamp -eq $hourStamp) {
        return $script:baselineCache[$Name].Value
    }

    $offset  = [TimeZoneInfo]::Local.GetUtcOffset([datetime]::UtcNow).TotalSeconds
    $cut     = $now - 3600
    $metrics = 'iops', 'throughput', 'latency'
    $byHour  = @{}; $days = @{}; $all = @{}
    foreach ($m in $metrics) {
        $byHour[$m] = [System.Collections.Generic.List[double][]]::new(24)
        $days[$m]   = [System.Collections.Generic.HashSet[long][]]::new(24)
        for ($h = 0; $h -lt 24; $h++) {
            $byHour[$m][$h] = [System.Collections.Generic.List[double]]::new()
            $days[$m][$h]   = [System.Collections.Generic.HashSet[long]]::new()
        }
        $all[$m] = [System.Collections.Generic.List[double]]::new()
    }

    $firstT = $null; $lastT = $null
    if ($script:arrayPerf.ContainsKey($Name)) {
        foreach ($p in $script:arrayPerf[$Name]) {
            if ($p[$iAt] -ge $cut) { continue }
            if ($null -eq $firstT) { $firstT = $p[$iAt] }
            $lastT = $p[$iAt]
            $local = $p[$iAt] + $offset
            $h   = [int]([math]::Floor($local / 3600) % 24)
            $day = [long][math]::Floor($local / 86400)
            # Same arithmetic as Get-SampleMetrics, inline: this loop covers every kept sample once an hour.
            $iops = $p[$iReadIops] + $p[$iWriteIops]; $tp = $p[$iReadBps] + $p[$iWriteBps]
            $byHour.iops[$h].Add($iops); [void]$days.iops[$h].Add($day); $all.iops.Add($iops)
            $byHour.throughput[$h].Add($tp); [void]$days.throughput[$h].Add($day); $all.throughput.Add($tp)
            $w = 0.0; $sum = 0.0
            if ($p[$iReadLat] -ge 0 -and $p[$iReadIops] -gt 0) { $sum += $p[$iReadLat] * $p[$iReadIops]; $w += $p[$iReadIops] }
            if ($p[$iWriteLat] -ge 0 -and $p[$iWriteIops] -gt 0) { $sum += $p[$iWriteLat] * $p[$iWriteIops]; $w += $p[$iWriteIops] }
            if ($w -gt 0) { $lat = $sum / $w; $byHour.latency[$h].Add($lat); [void]$days.latency[$h].Add($day); $all.latency.Add($lat) }
        }
    }

    $enoughForAllDay = $null -ne $firstT -and ($lastT - $firstT) -ge 86400
    $result = @{}
    foreach ($m in $metrics) {
        $hours = [object[]]::new(24)
        for ($h = 0; $h -lt 24; $h++) {
            if ($byHour[$m][$h].Count -ge 18 -and $days[$m][$h].Count -ge 2) { $hours[$h] = Get-Median -Values $byHour[$m][$h] }
        }
        $result[$m] = @{ Hours = $hours; AllDay = $(if ($enoughForAllDay) { Get-Median -Values $all[$m] } else { $null }) }
    }
    $value = [pscustomobject]@{ Metrics = $result; Offset = $offset }
    $script:baselineCache[$Name] = @{ HourStamp = $hourStamp; Value = $value }
    $value
}

# Normal for one metric at one moment: that hour's median, else the all-day median, else $null (still learning).
function Get-NormalAt {
    param($Baseline, [string]$Metric, [double]$Time)
    $h = [int]([math]::Floor(($Time + $Baseline.Offset) / 3600) % 24)
    $b = $Baseline.Metrics[$Metric]
    if ($null -ne $b.Hours[$h]) { return [pscustomobject]@{ Value = [double]$b.Hours[$h]; Basis = 'hour' } }
    if ($null -ne $b.AllDay) { return [pscustomobject]@{ Value = [double]$b.AllDay; Basis = 'all-day' } }
    $null
}

function Test-Spike {
    param([string]$Metric, $Value, [double]$Normal, [double]$Iops)
    if ($null -eq $Value -or $Normal -le 0) { return $false }
    $v = [double]$Value
    if ($v -lt $SpikeFactor * $Normal) { return $false }
    switch ($Metric) {
        'latency' { $v -ge $SpikeFloor.latency -and $Iops -ge $SpikeMinIops }
        default { ($v - $Normal) -ge $SpikeFloor[$Metric] }
    }
}

# How bad a spike is: critical at 5x normal or more, or latency of 10 ms or more; otherwise warning. The page
# colours the Spikes tile from this (the severity in /api/status spikes) rather than repeating the rule.
function Get-SpikeSeverity {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string]$Metric,
        [Parameter(Mandatory)] [double]$Value,
        [Parameter(Mandatory)] [double]$Normal
    )

    if (($Normal -gt 0 -and $Value / $Normal -ge 5) -or ($Metric -eq 'latency' -and $Value -ge 10000)) { 'critical' } else { 'warning' }
}

function Format-PerfValue {
    param([string]$Metric, [double]$Value)
    switch ($Metric) {
        'latency' { '{0:N1} ms' -f ($Value / 1000) }
        'iops' { '{0:N0} IOPS' -f $Value }
        'throughput' { '{0:N0} MiB/s' -f ($Value / 1MB) }
    }
}

# Called after each round's samples are added. Starts, extends and ends spike episodes and records events.
function Update-SpikeState {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Names)

    # Sample layout: see $ArraySample in PerfHistory.ps1 (copied to locals: fast in loops).
    $iAt = $ArraySample.At

    $label = @{ latency = 'Latency'; iops = 'IOPS'; throughput = 'Throughput' }
    foreach ($name in $Names) {
        $list = $script:arrayPerf[$name]
        if ($null -eq $list -or $list.Count -eq 0) { continue }
        $sample   = $list[$list.Count - 1]
        $values   = Get-SampleMetrics -Sample $sample
        $baseline = Get-PerfBaseline -Name $name
        foreach ($metric in 'latency', 'iops', 'throughput') {
            $key    = "$name|$metric"
            $normal = Get-NormalAt -Baseline $baseline -Metric $metric -Time $sample[$iAt]
            $active = $script:spikeState.ContainsKey($key)
            if ($null -eq $normal) { continue }    # still learning this array
            $isSpike = Test-Spike -Metric $metric -Value $values[$metric] -Normal $normal.Value -Iops $values.iops

            if ($isSpike) {
                $v = [double]$values[$metric]
                if (-not $active) {
                    $script:spikeState[$key] = [pscustomobject]@{
                        Array = $name; Metric = $metric; Since = $sample[$iAt]; Value = $v; Peak = $v
                        Normal = $normal.Value; Basis = $normal.Basis; Quiet = 0
                    }
                    $ratio = $v / $normal.Value
                    $level = ConvertTo-EventLevel -Severity (Get-SpikeSeverity -Metric $metric -Value $v -Normal $normal.Value)
                    $basisText = if ($normal.Basis -eq 'hour') { 'at this hour' } else { 'all-day' }
                    Add-DashboardEvent -Array $name -Kind performance -Level $level -Text (
                        '{0} spike: {1} ({2:N1}x normal, ~{3} {4})' -f $label[$metric], (Format-PerfValue -Metric $metric -Value $v),
                        $ratio, (Format-PerfValue -Metric $metric -Value $normal.Value), $basisText)
                }
                else {
                    $state = $script:spikeState[$key]
                    $state.Value = $v; $state.Quiet = 0
                    if ($v -gt $state.Peak) { $state.Peak = $v }
                }
            }
            elseif ($active) {
                $state = $script:spikeState[$key]
                $state.Quiet++
                $state.Value = $values[$metric]
                if ($state.Quiet -ge 2) {
                    $minutes = [math]::Max(5, [math]::Round(($sample[$iAt] - $state.Since) / 60))
                    Add-DashboardEvent -Array $name -Kind performance -Level ok -Text (
                        '{0} back to normal after about {1} min (peak {2})' -f $label[$metric], $minutes, (Format-PerfValue -Metric $metric -Value $state.Peak))
                    [void]$script:spikeState.Remove($key)
                }
            }
        }
    }

    # An array that stops reporting (down, removed) has its open spikes closed quietly after 30 minutes.
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    foreach ($key in @($script:spikeState.Keys)) {
        $name = $script:spikeState[$key].Array
        $list = $script:arrayPerf[$name]
        if ($null -eq $list -or $list.Count -eq 0 -or ($now - $list[$list.Count - 1][$iAt]) -gt 1800) {
            Write-DashboardLog -Message "$name : closing $($script:spikeState[$key].Metric) spike, no performance data for 30 minutes."
            [void]$script:spikeState.Remove($key)
        }
    }
}

function Get-ActiveSpikes {
    foreach ($state in $script:spikeState.Values) {
        $now = if ($null -ne $state.Value) { $state.Value } else { $state.Peak }
        [ordered]@{
            array  = $state.Array; metric = $state.Metric; since = [long]$state.Since
            value  = $state.Value; peak = $state.Peak; normal = $state.Normal; basis = $state.Basis
            severity = Get-SpikeSeverity -Metric $state.Metric -Value $now -Normal $state.Normal
        }
    }
}

# One array's performance over 24 hours (every 5-minute sample), 7 days (30-minute averages) or 30 days (2-hour
# averages) for the detail panel chart, with that array's normal for each point (same hour of day) and which points meet the spike rule.
# Point: [unix s, read IOPS, write IOPS, read bytes/s, write bytes/s, read latency us, write latency us]
# (latency $null when that direction had no I/O). Cached per array and range until the next round.
$perfSeriesCache = @{}

function Get-PerfSeries {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Name,
        [ValidateSet(24, 168, 720)] [int]$Hours
    )

    # Sample layout: see $ArraySample in PerfHistory.ps1 (copied to locals: fast in loops).
    $iAt = $ArraySample.At; $iReadIops = $ArraySample.ReadIops; $iWriteIops = $ArraySample.WriteIops
    $iReadBps = $ArraySample.ReadBps; $iWriteBps = $ArraySample.WriteBps; $iReadLat = $ArraySample.ReadLatency
    $iWriteLat = $ArraySample.WriteLatency
    $cacheKey = "$Name|$Hours"
    if ($script:perfSeriesCache.ContainsKey($cacheKey) -and $script:perfSeriesCache[$cacheKey].Version -eq $script:perfVersion) {
        return $script:perfSeriesCache[$cacheKey].Value
    }

    $now    = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $since  = $now - $Hours * 3600
    $points = [System.Collections.Generic.List[object]]::new()
    # Assigned directly, not through an if expression: that would unroll a one-sample list into its numbers.
    $source = [System.Collections.Generic.List[double[]]]::new()
    if ($script:arrayPerf.ContainsKey($Name)) { $source = $script:arrayPerf[$Name] }
    $lat    = { param($sum, $w) if ($w -gt 0) { [math]::Round($sum / $w, 1) } else { $null } }

    if ($Hours -eq 24) {
        foreach ($p in $source) {
            if ($p[$iAt] -lt $since) { continue }
            $points.Add(@([long]$p[$iAt], $p[$iReadIops], $p[$iWriteIops], $p[$iReadBps], $p[$iWriteBps], $(if ($p[$iReadLat] -ge 0) { $p[$iReadLat] } else { $null }), $(if ($p[$iWriteLat] -ge 0) { $p[$iWriteLat] } else { $null })))
        }
    }
    else {
        # 30-minute (7 days) or 2-hour (30 days) averages; latency weighted by that direction's IOPS.
        $slot = if ($Hours -eq 168) { 1800 } else { 7200 }
        $acc  = [ordered]@{}
        foreach ($p in $source) {
            if ($p[$iAt] -lt $since) { continue }
            $b = [string][math]::Floor($p[$iAt] / $slot)
            # Per slot: [samples, read IOPS, write IOPS, read bytes/s, write bytes/s, read latency x IOPS, read IOPS weight,
            #            write latency x IOPS, write IOPS weight, last sample time]
            if (-not $acc.Contains($b)) { $acc[$b] = [double[]]::new(10) }
            $a = $acc[$b]
            $a[0]++; $a[1] += $p[$iReadIops]; $a[2] += $p[$iWriteIops]; $a[3] += $p[$iReadBps]; $a[4] += $p[$iWriteBps]
            if ($p[$iReadLat] -ge 0) { $a[5] += $p[$iReadLat] * $p[$iReadIops]; $a[6] += $p[$iReadIops] }
            if ($p[$iWriteLat] -ge 0) { $a[7] += $p[$iWriteLat] * $p[$iWriteIops]; $a[8] += $p[$iWriteIops] }
            $a[9] = $p[$iAt]
        }
        foreach ($k in $acc.Keys) {
            $a = $acc[$k]; $n = $a[0]
            $points.Add(@(([long]$k * $slot + $slot / 2), [math]::Round($a[1] / $n, 1), [math]::Round($a[2] / $n, 1),
                [math]::Round($a[3] / $n), [math]::Round($a[4] / $n), (& $lat $a[5] $a[6]), (& $lat $a[7] $a[8])))
        }
    }

    $normals = @{ iops = [object[]]::new($points.Count); throughput = [object[]]::new($points.Count); latency = [object[]]::new($points.Count) }
    $flags   = @{ iops = [int[]]::new($points.Count); throughput = [int[]]::new($points.Count); latency = [int[]]::new($points.Count) }
    if ($points.Count) {
        $baseline = Get-PerfBaseline -Name $Name
        for ($i = 0; $i -lt $points.Count; $i++) {
            $pt = $points[$i]
            $iops = $pt[$iReadIops] + $pt[$iWriteIops]
            $w = 0.0; $sum = 0.0
            if ($null -ne $pt[$iReadLat] -and $pt[$iReadIops] -gt 0) { $sum += $pt[$iReadLat] * $pt[$iReadIops]; $w += $pt[$iReadIops] }
            if ($null -ne $pt[$iWriteLat] -and $pt[$iWriteIops] -gt 0) { $sum += $pt[$iWriteLat] * $pt[$iWriteIops]; $w += $pt[$iWriteIops] }
            $value = @{ iops = $iops; throughput = $pt[$iReadBps] + $pt[$iWriteBps]; latency = $(if ($w -gt 0) { $sum / $w } else { $null }) }
            foreach ($metric in 'iops', 'throughput', 'latency') {
                $normal = Get-NormalAt -Baseline $baseline -Metric $metric -Time $pt[$iAt]
                if ($null -eq $normal) { continue }
                $normals[$metric][$i] = [math]::Round($normal.Value, 1)
                if (Test-Spike -Metric $metric -Value $value[$metric] -Normal $normal.Value -Iops $iops) { $flags[$metric][$i] = 1 }
            }
        }
    }

    $result = [ordered]@{
        name = $Name; hours = $Hours; start = $since; end = $now
        interval = $(switch ($Hours) { 24 { 300 } 168 { 1800 } default { 7200 } }); spikeFactor = $SpikeFactor
        points = $points; normals = $normals; flags = $flags
    } | ConvertTo-Json -Depth 4 -Compress
    $script:perfSeriesCache[$cacheKey] = @{ Version = $script:perfVersion; Value = $result }
    $result
}

# Per-row sparklines for the table: each array's latency, IOPS and throughput over the last 24 hours in 20-minute slots
# (latency IOPS-weighted), its latest sample, and its normal for the current hour. Cached until the next round.
$rowSparkCache = @{ Version = -1; Value = $null }

function Get-RowSparks {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param()

    # Sample layout: see $ArraySample in PerfHistory.ps1 (copied to locals: fast in loops).
    $iAt = $ArraySample.At; $iReadIops = $ArraySample.ReadIops; $iWriteIops = $ArraySample.WriteIops
    $iReadBps = $ArraySample.ReadBps; $iWriteBps = $ArraySample.WriteBps; $iReadLat = $ArraySample.ReadLatency
    $iWriteLat = $ArraySample.WriteLatency
    if ($script:rowSparkCache.Version -eq $script:perfVersion) { return $script:rowSparkCache.Value }
    $now   = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $slot  = 1200
    $first = [long][math]::Floor(($now - 86400) / $slot) + 1
    $cols  = [int]([long][math]::Floor($now / $slot) - $first + 1)
    $out   = [ordered]@{}
    foreach ($item in $inventory) {
        if (-not $script:arrayPerf.ContainsKey($item.Name)) { continue }
        $list = $script:arrayPerf[$item.Name]
        if ($list.Count -eq 0) { continue }
        $iSum = [double[]]::new($cols); $iN = [int[]]::new($cols); $tSum = [double[]]::new($cols)
        $lSum = [double[]]::new($cols); $lW = [double[]]::new($cols)
        foreach ($p in $list) {
            $c = [long][math]::Floor($p[$iAt] / $slot) - $first
            if ($c -lt 0 -or $c -ge $cols) { continue }
            $iSum[$c] += $p[$iReadIops] + $p[$iWriteIops]; $tSum[$c] += $p[$iReadBps] + $p[$iWriteBps]; $iN[$c]++
            if ($p[$iReadLat] -ge 0 -and $p[$iReadIops] -gt 0) { $lSum[$c] += $p[$iReadLat] * $p[$iReadIops]; $lW[$c] += $p[$iReadIops] }
            if ($p[$iWriteLat] -ge 0 -and $p[$iWriteIops] -gt 0) { $lSum[$c] += $p[$iWriteLat] * $p[$iWriteIops]; $lW[$c] += $p[$iWriteIops] }
        }
        $iops = [object[]]::new($cols); $lat = [object[]]::new($cols); $tp = [object[]]::new($cols)
        for ($c = 0; $c -lt $cols; $c++) {
            if ($iN[$c]) { $iops[$c] = [math]::Round($iSum[$c] / $iN[$c], 1); $tp[$c] = [math]::Round($tSum[$c] / $iN[$c]) }
            if ($lW[$c] -gt 0) { $lat[$c] = [math]::Round($lSum[$c] / $lW[$c], 1) }
        }
        $last  = $list[$list.Count - 1]
        $fresh = ($now - $last[$iAt]) -le 900          # 'now' values only from a sample in the last 15 minutes
        $lastMetrics = Get-SampleMetrics -Sample $last
        $baseline = Get-PerfBaseline -Name $item.Name
        $nLat  = Get-NormalAt -Baseline $baseline -Metric latency -Time $now
        $nIops = Get-NormalAt -Baseline $baseline -Metric iops -Time $now
        $nTp   = Get-NormalAt -Baseline $baseline -Metric throughput -Time $now
        $out[$item.Name] = [ordered]@{
            start = $first * $slot; slot = $slot
            lat = $lat; iops = $iops; tp = $tp
            latNow  = $(if ($fresh -and $null -ne $lastMetrics.latency) { [math]::Round($lastMetrics.latency, 1) } else { $null })
            iopsNow = $(if ($fresh) { [math]::Round($lastMetrics.iops, 1) } else { $null })
            latNormal  = $(if ($null -ne $nLat) { [math]::Round($nLat.Value, 1) } else { $null })
            iopsNormal = $(if ($null -ne $nIops) { [math]::Round($nIops.Value, 1) } else { $null })
            tpNow    = $(if ($fresh) { [math]::Round($lastMetrics.throughput) } else { $null })
            tpNormal = $(if ($null -ne $nTp) { [math]::Round($nTp.Value) } else { $null })
        }
    }
    $script:rowSparkCache = @{ Version = $script:perfVersion; Value = $out }
    $out
}

# Heatmap data for one metric: each array's values in time slots (15 minutes over 24 hours, 1 hour over 7
# days, 4 hours over 30 days), plus that array's normal level (median over the history kept) so the page can color each slot by how
# far it is from what's usual for that array. Latency is IOPS-weighted within a slot and leaves out samples
# with no I/O. Cached until the next round.
$perfMapCache = @{}

function Get-PerfMap {
    [CmdletBinding()]
    param(
        [ValidateSet('latency', 'iops', 'throughput')] [string]$Metric,
        [ValidateSet(24, 168, 720)] [int]$Hours
    )

    # Sample layout: see $ArraySample in PerfHistory.ps1 (copied to locals: fast in loops).
    $iAt = $ArraySample.At; $iReadIops = $ArraySample.ReadIops; $iWriteIops = $ArraySample.WriteIops
    $iReadBps = $ArraySample.ReadBps; $iWriteBps = $ArraySample.WriteBps; $iReadLat = $ArraySample.ReadLatency
    $iWriteLat = $ArraySample.WriteLatency
    $cacheKey = "$Metric|$Hours"
    if ($script:perfMapCache.ContainsKey($cacheKey) -and $script:perfMapCache[$cacheKey].Version -eq $script:perfVersion) {
        return $script:perfMapCache[$cacheKey].Value
    }

    $slot    = switch ($Hours) { 24 { 900 } 168 { 3600 } default { 14400 } }
    $now     = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $first   = [long][math]::Floor(($now - $Hours * 3600) / $slot) + 1
    $last    = [long][math]::Floor($now / $slot)
    $columns = [int]($last - $first + 1)

    $isLatency = $Metric -eq 'latency'
    $readAt    = if ($Metric -eq 'iops') { $iReadIops } else { $iReadBps }     # where the read and write values sit
    $writeAt   = if ($Metric -eq 'iops') { $iWriteIops } else { $iWriteBps }

    $arrays = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $inventory) {
        $sums    = [double[]]::new($columns)
        $weights = [double[]]::new($columns)
        # Read and write separately too, for the Lines view's read/write split: IOPS and throughput are
        # averaged per slot; latency is weighted by that direction's IOPS.
        $rSum = [double[]]::new($columns); $rW = [double[]]::new($columns)
        $wSum = [double[]]::new($columns); $wW = [double[]]::new($columns)
        $all     = [System.Collections.Generic.List[double]]::new()
        if ($script:arrayPerf.ContainsKey($item.Name)) {
            # Inline rather than through a helper script block: this runs for every kept sample of every array.
            foreach ($p in $script:arrayPerf[$item.Name]) {
                if ($isLatency) {
                    $w = 0.0; $sum = 0.0
                    if ($p[$iReadLat] -ge 0 -and $p[$iReadIops] -gt 0) { $sum += $p[$iReadLat] * $p[$iReadIops]; $w += $p[$iReadIops] }
                    if ($p[$iWriteLat] -ge 0 -and $p[$iWriteIops] -gt 0) { $sum += $p[$iWriteLat] * $p[$iWriteIops]; $w += $p[$iWriteIops] }
                    if ($w -le 0) { continue }
                    $v = $sum / $w
                }
                else {
                    $v = $p[$readAt] + $p[$writeAt]; $w = 1.0
                }
                $all.Add($v)
                $col = [long][math]::Floor($p[$iAt] / $slot) - $first
                if ($col -lt 0 -or $col -ge $columns) { continue }
                $sums[$col]    += $v * $w
                $weights[$col] += $w
                if ($isLatency) {
                    if ($p[$iReadLat] -ge 0 -and $p[$iReadIops] -gt 0) { $rSum[$col] += $p[$iReadLat] * $p[$iReadIops]; $rW[$col] += $p[$iReadIops] }
                    if ($p[$iWriteLat] -ge 0 -and $p[$iWriteIops] -gt 0) { $wSum[$col] += $p[$iWriteLat] * $p[$iWriteIops]; $wW[$col] += $p[$iWriteIops] }
                }
                else {
                    $rSum[$col] += $p[$readAt]; $rW[$col]++
                    $wSum[$col] += $p[$writeAt]; $wW[$col]++
                }
            }
        }
        $values = [object[]]::new($columns)
        $reads  = [object[]]::new($columns)
        $writes = [object[]]::new($columns)
        for ($c = 0; $c -lt $columns; $c++) {
            if ($weights[$c] -gt 0) { $values[$c] = [math]::Round($sums[$c] / $weights[$c], 1) }
            if ($rW[$c] -gt 0) { $reads[$c] = [math]::Round($rSum[$c] / $rW[$c], 1) }
            if ($wW[$c] -gt 0) { $writes[$c] = [math]::Round($wSum[$c] / $wW[$c], 1) }
        }

        # Normal for each slot (same hour of day) and whether the slot meets the spike rule. For latency the
        # slot's IOPS also counts, so slots doing almost no I/O aren't flagged.
        $baselines = [object[]]::new($columns)
        $flags     = [int[]]::new($columns)
        if ($script:arrayPerf.ContainsKey($item.Name)) {
            $baseline = Get-PerfBaseline -Name $item.Name
            $slotIops = [double[]]::new($columns); $slotCount = [int[]]::new($columns)
            if ($isLatency) {
                foreach ($p in $script:arrayPerf[$item.Name]) {
                    $col = [long][math]::Floor($p[$iAt] / $slot) - $first
                    if ($col -ge 0 -and $col -lt $columns) { $slotIops[$col] += $p[$iReadIops] + $p[$iWriteIops]; $slotCount[$col]++ }
                }
            }
            for ($c = 0; $c -lt $columns; $c++) {
                # A slot longer than an hour (30 days) compares with the average of its hours' normals.
                $nSum = 0.0; $nCount = 0
                for ($t = ($first + $c) * $slot; $t -lt ($first + $c + 1) * $slot; $t += 3600) {
                    $normal = Get-NormalAt -Baseline $baseline -Metric $Metric -Time $t
                    if ($null -ne $normal) { $nSum += $normal.Value; $nCount++ }
                }
                if ($nCount -eq 0) { continue }
                $normalValue = $nSum / $nCount
                $baselines[$c] = [math]::Round($normalValue, 1)
                $iopsHere = if ($slotCount[$c]) { $slotIops[$c] / $slotCount[$c] } else { 0 }
                if ($null -ne $values[$c] -and (Test-Spike -Metric $Metric -Value $values[$c] -Normal $normalValue -Iops $(if ($isLatency) { $iopsHere } else { 0 }))) { $flags[$c] = 1 }
            }
        }
        $normal = $null; $p95 = $null
        if ($all.Count) {
            $all.Sort()
            $normal = $all[[int][math]::Floor(($all.Count - 1) / 2)]
            $p95    = $all[[int][math]::Floor(($all.Count - 1) * 0.95)]
        }
        $arrays.Add([ordered]@{
            name      = $item.Name
            normal    = $normal
            p95       = $p95
            samples   = $all.Count
            recorded  = $(if ($script:arrayPerf.ContainsKey($item.Name)) { $script:arrayPerf[$item.Name].Count } else { 0 })
            values    = $values
            reads     = $reads
            writes    = $writes
            baselines = $baselines
            flags     = $flags
        })
    }

    $value = [ordered]@{
        metric = $Metric; hours = $Hours; slotSeconds = $slot; start = $first * $slot; columns = $columns
        version = $script:perfVersion; spikeFactor = $SpikeFactor; arrays = $arrays
    } | ConvertTo-Json -Depth 4 -Compress
    $script:perfMapCache[$cacheKey] = @{ Version = $script:perfVersion; Value = $value }
    $value
}

# Sparkline series for the fleet tiles, cached until a new snapshot lands.
#   used: fleet used bytes over the last -ForecastDays, at up to 60 points. Each point sums every array's latest
#         sample at that time, starting once every array with history has a sample, so arrays added later
#         don't show up as a jump.
#   perf: [t, IOPS, throughput, latency] over the last 24 hours, averaged into up to 72 slots (20 minutes).
$fleetTrendCache = @{ Key = $null; Value = $null }

function Get-FleetTrend {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param()

    # Sample layouts: see $CapacityPoint (Capacity.ps1) and $FleetSample (PerfHistory.ps1).
    $iCapAt = $CapacityPoint.At; $iUsed = $CapacityPoint.Used
    $iAt = $FleetSample.At; $iIops = $FleetSample.Iops; $iBps = $FleetSample.Bps; $iLat = $FleetSample.Latency

    $key = '{0}|{1}' -f $script:snapshot.GeneratedAt, $script:perfHistory.Count
    if ($script:fleetTrendCache.Key -eq $key) { return $script:fleetTrendCache.Value }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()

    $used = [System.Collections.Generic.List[object]]::new()
    if ($HistoryFile) {
        $since  = $now - $ForecastDays * 86400
        # A List, not pipeline output: with a single array, output would unroll its points into one flat list.
        $series = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $inventory) {
            if (-not $script:history.ContainsKey($item.Name)) { continue }
            $points = [System.Collections.Generic.List[double[]]]::new()
            foreach ($point in $script:history[$item.Name]) { if ($point[$iCapAt] -ge $since) { $points.Add($point) } }
            if ($points.Count) { $series.Add($points) }
        }
        if ($series.Count) {
            $start = 0.0; $end = 0.0
            foreach ($pts in $series) {
                $start = [math]::Max($start, $pts[0][$iCapAt])
                $end   = [math]::Max($end, $pts[$pts.Count - 1][$iCapAt])
            }
            if ($end -gt $start) {
                $steps = 60
                $index = [int[]]::new($series.Count)
                for ($i = 0; $i -le $steps; $i++) {
                    $t = $start + ($end - $start) * $i / $steps
                    $sum = 0.0
                    for ($a = 0; $a -lt $series.Count; $a++) {
                        $pts = $series[$a]
                        while ($index[$a] + 1 -lt $pts.Count -and $pts[$index[$a] + 1][$iCapAt] -le $t) { $index[$a]++ }
                        $sum += $pts[$index[$a]][$iUsed]
                    }
                    $used.Add(@([long]$t, [long]$sum))
                }
            }
        }
    }

    $perf  = [System.Collections.Generic.List[object]]::new()
    $since = $now - 86400
    $slot  = 1200
    $buckets = [ordered]@{}
    foreach ($p in $script:perfHistory) {
        if ($p[$iAt] -lt $since) { continue }
        $b = [string][math]::Floor($p[$iAt] / $slot)
        if (-not $buckets.Contains($b)) { $buckets[$b] = [System.Collections.Generic.List[double[]]]::new() }
        $buckets[$b].Add($p)
    }
    foreach ($list in $buckets.Values) {
        $latencies = @($list | Where-Object -FilterScript { $_[$iLat] -ge 0 } | ForEach-Object -Process { $_[$iLat] })
        $perf.Add(@(
            [long]$list[$list.Count - 1][$iAt],
            [math]::Round(($list | ForEach-Object -Process { $_[$iIops] } | Measure-Object -Average).Average, 1),
            [long]($list | ForEach-Object -Process { $_[$iBps] } | Measure-Object -Average).Average,
            $(if ($latencies.Count) { [math]::Round(($latencies | Measure-Object -Average).Average, 1) } else { -1 })
        ))
    }

    $value = [ordered]@{ used = $used; perf = $perf }
    $script:fleetTrendCache = @{ Key = $key; Value = $value }
    $value
}
