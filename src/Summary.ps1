# Executive summaries: one per array, built from the snapshot, the volume lists and the histories, plus the
# notes typed in on the summary page for what the arrays can't report (support cases, InfoSight's
# recommendation, controller CPU). Served as JSON for the printable page (summary.html), written as Word
# documents (SummaryDocx.ps1) and emailed.
# Dot-sourced by Start-HPEStorageDashboard.ps1 into its script scope: it uses that script's parameters
# and shares its $script: state, so files load in the order listed there.

# ----- Notes typed in on the summary page ---------------------------------------------------------------------
# Per array: supportCases (number; 0 when not entered), supportNotes (the Open support cases section's text; blank
# for the default, "No open support cases." or "N open support cases."), recommendation (the headline, e.g. "Add
# capacity"), recommendationDetail (e.g. "Populate drive Bank B"), cpuPercent (number or blank), comments (one
# finding per line).

$SummaryNoteFields = @{
    supportCases = 'number'; cpuPercent = 'number'
    supportNotes = 2000; recommendation = 60; recommendationDetail = 200; comments = 4000
}
$summaryNotes = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
if ($SummaryNotesFile -and (Test-Path -LiteralPath $SummaryNotesFile -PathType Leaf)) {
    try {
        $savedNotes = Get-Content -LiteralPath $SummaryNotesFile -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        foreach ($noteArray in $savedNotes['arrays'].Keys) { $summaryNotes[$noteArray] = $savedNotes['arrays'][$noteArray] }
        Write-DashboardLog -Message "Loaded executive summary notes for $($summaryNotes.Count) arrays from $SummaryNotesFile."
    }
    catch {
        Write-DashboardLog -Level Warning -Message "Ignoring unreadable summary notes file $SummaryNotesFile : $($_.Exception.Message)"
    }
}

function Get-SummaryNote {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)] [string]$Name)

    $saved = $null
    $notes = [ordered]@{}
    [void]$script:summaryNotes.TryGetValue($Name, [ref]$saved)
    foreach ($field in 'supportCases', 'supportNotes', 'recommendation', 'recommendationDetail', 'cpuPercent', 'comments', 'updatedAt') {
        $notes[$field] = if ($null -ne $saved -and $saved.ContainsKey($field)) { $saved[$field] } else { $null }
    }
    if ($null -eq $notes.supportCases) { $notes.supportCases = 0 }
    $notes
}

# Stores one array's notes from the page: unknown fields are dropped, text is trimmed and capped, numbers are
# numbers or blank. Returns the stored notes.
function Set-SummaryNote {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [string]$Name,
        [Parameter(Mandatory)] [hashtable]$Notes
    )

    $clean = @{}
    foreach ($field in $script:SummaryNoteFields.Keys) {
        $value = $Notes[$field]
        if ($null -eq $value -or "$value".Trim() -eq '') { continue }
        $rule = $script:SummaryNoteFields[$field]
        if ($rule -eq 'number') {
            $number = 0.0
            if (-not [double]::TryParse("$value".Trim().TrimEnd('%'), [System.Globalization.NumberStyles]::Float, [cultureinfo]::InvariantCulture, [ref]$number) -or $number -lt 0) {
                throw "$field must be a number."
            }
            $clean[$field] = $number
        }
        else {
            $text = "$value".Trim() -replace "`r`n", "`n"
            if ($text.Length -gt $rule) { $text = $text.Substring(0, $rule) }
            $clean[$field] = $text
        }
    }
    if (-not $PSCmdlet.ShouldProcess($Name, 'Save executive summary notes')) { return }
    $clean['updatedAt'] = (Get-Date).ToString('o')
    $script:summaryNotes[$Name] = $clean
    if ($SummaryNotesFile) {
        $null = Save-FileAtomic -Path $SummaryNotesFile -Description 'summary notes file' -Text {
            [ordered]@{ version = 1; arrays = $script:summaryNotes } | ConvertTo-Json -Depth 4
        }
    }
    Get-SummaryNote -Name $Name
}

# ----- Formatting shared by the document and the email --------------------------------------------------------

$invariant = [cultureinfo]::InvariantCulture

function Format-SummaryNumber {
    param([double]$Value, [int]$Decimals = 0)
    $Value.ToString("N$Decimals", $script:invariant)
}

# Bytes as TiB (GiB below 1 TiB): 2 decimals, or fewer with -Short for tiles ("1,839 TiB").
function Format-SummarySize {
    param($Bytes, [switch]$Short)
    if ($null -eq $Bytes) { return '—' }
    $b = [double]$Bytes
    $unit = 'TiB'; $v = $b / [math]::Pow(1024, 4)
    if ([math]::Abs($v) -lt 1) { $unit = 'GiB'; $v = $b / [math]::Pow(1024, 3) }
    $decimals = if (-not $Short) { 2 } elseif ([math]::Abs($v) -ge 100) { 0 } elseif ([math]::Abs($v) -ge 10) { 1 } else { 2 }
    '{0} {1}' -f (Format-SummaryNumber -Value $v -Decimals $decimals), $unit
}

# A share in the protection table: "–" for none, "<2%" for a sliver, otherwise a whole percent.
function Format-SummaryShare {
    param($Percent)
    if ($null -eq $Percent) { return 'n/a' }
    $p = [double]$Percent
    if ($p -le 0) { return '–' }
    if ($p -lt 2) { return '<2%' }
    '{0}%' -f [math]::Round($p)
}

# An interval or retention in seconds as words: "15 minutes", "1 hour", "6 hours", "1 day", "1 week", "24 weeks".
function Format-SummaryDuration {
    param([double]$Seconds)
    foreach ($unit in @(@(604800, 'week'), @(86400, 'day'), @(3600, 'hour'), @(60, 'minute'))) {
        $n = $Seconds / $unit[0]
        # Whole units only, except retention under a week, which reads better in days than as "1.3 weeks".
        if ($n -ge 1 -and [math]::Abs($n - [math]::Round($n)) -lt 0.05) {
            $n = [math]::Round($n)
            return '{0} {1}{2}' -f $n, $unit[1], $(if ($n -ne 1) { 's' } else { '' })
        }
    }
    $minutes = [math]::Max(1, [math]::Round($Seconds / 60))
    '{0} minute{1}' -f $minutes, $(if ($minutes -ne 1) { 's' } else { '' })
}

# Retention rounded to the unit people think in: weeks from 2 weeks up, days from 2 days, otherwise hours. Keeps
# 671 and 672 six-hourly snapshots in the same "24 weeks" column.
function Get-RetentionBucket {
    param([double]$Seconds)
    if ($Seconds -ge 13 * 86400) { return [math]::Max(2, [math]::Round($Seconds / 604800)) * 604800 }
    if ($Seconds -ge 6.5 * 86400) { return 604800 }
    if ($Seconds -ge 1.5 * 86400) { return [math]::Round($Seconds / 86400) * 86400 }
    [math]::Max(1, [math]::Round($Seconds / 3600)) * 3600
}

# "A", "A and B", "A, B and C".
function Join-SummaryList {
    param([string[]]$Items)
    $list = @($Items | Where-Object -FilterScript { $_ })
    switch ($list.Count) {
        0 { '' }
        1 { $list[0] }
        default { '{0} and {1}' -f ($list[0..($list.Count - 2)] -join ', '), $list[-1] }
    }
}

# ----- The summary --------------------------------------------------------------------------------------------

# Which application a volume belongs to: its performance policy's application category, or the policy's name
# when the category is unassigned (custom policies), as InfoSight derives applications from the policy.
function Get-SummaryAppName {
    param($Volume)
    $category = [string](Get-FieldValue -Object $Volume -Name 'AppCategory')
    if ($category -and $category -notmatch '^unassigned$') { return $category }
    $policy = [string](Get-FieldValue -Object $Volume -Name 'Policy')
    if (-not $policy) { return 'No policy' }
    if ($policy -eq 'default') { return 'Default' }
    $policy
}

# Data protection by application: each application's share of data by snapshot interval, by local retention, and
# by disaster recovery (replicated, local snapshots only, unprotected). Shares are of the application's used data
# (total_usage_bytes, volumes and snapshots); an application with no used data is weighed by volume count.
function Get-SummaryProtection {
    param([string]$Name)

    $result = [ordered]@{ available = $false; reason = $null }
    $latest = $null
    if (-not $script:volumeLatest.TryGetValue($Name, [ref]$latest) -or @($latest.Volumes).Count -eq 0) {
        $result.reason = 'No volume list has been collected from this array yet.'
        return $result
    }
    $volumes = @($latest.Volumes)
    if (@($volumes | Where-Object -FilterScript { $null -eq (Get-FieldValue -Object $_ -Name 'SnapEvery') }).Count) {
        $result.reason = 'The array''s snapshot schedules couldn''t be read in the last collection, so protection is unknown.'
        return $result
    }

    $groups = [ordered]@{}
    foreach ($v in $volumes) {
        $app = Get-SummaryAppName -Volume $v
        if (-not $groups.Contains($app)) { $groups[$app] = [System.Collections.Generic.List[object]]::new() }
        $groups[$app].Add($v)
    }

    # Columns: every interval and (bucketed) retention present, shortest first. More than 5 of either keeps the
    # 4 with the most data and folds the rest into "Other".
    $columnsOf = {
        param([scriptblock]$KeyOf, [scriptblock]$LabelOf)
        $weight = @{}
        foreach ($v in $volumes) {
            if ([double]$v.SnapEvery -le 0) { continue }
            $k = & $KeyOf $v
            $weight[$k] = [double]$weight[$k] + [math]::Max(1, [double]$v.UsedBytes)
        }
        $keys = @($weight.Keys | Sort-Object)
        $other = $false
        if ($keys.Count -gt 5) {
            $keys = @($weight.GetEnumerator() | Sort-Object -Property Value -Descending | Select-Object -First 4 | ForEach-Object -Process { $_.Key } | Sort-Object)
            $other = $true
        }
        $cols = @(foreach ($k in $keys) { [ordered]@{ key = $k; label = & $LabelOf $k } })
        if ($other) { $cols += [ordered]@{ key = -1; label = 'Other' } }
        , $cols
    }
    $everyKey  = { param($v) [math]::Round([double]$v.SnapEvery) }
    $retainKey = { param($v) Get-RetentionBucket -Seconds ([double]$v.SnapRetain) }
    $freqColumns   = & $columnsOf $everyKey { param($k) Format-SummaryDuration -Seconds $k }
    $retainColumns = & $columnsOf $retainKey { param($k) Format-SummaryDuration -Seconds $k }

    $shareRow = {
        param([string]$Label, $Members)
        $total = 0.0
        foreach ($v in $Members) { $total += [math]::Max(0, [double]$v.UsedBytes) }
        $byCount = $total -le 0
        if ($byCount) { $total = [double]@($Members).Count }
        $weightOf = { param($v) if ($byCount) { 1.0 } else { [math]::Max(0, [double]$v.UsedBytes) } }
        $freq = [double[]]::new($freqColumns.Count); $retain = [double[]]::new($retainColumns.Count)
        $local = 0.0; $replicated = 0.0; $unprotected = 0.0; $unprotectedCount = 0
        foreach ($v in $Members) {
            $w = & $weightOf $v
            if ([double]$v.SnapEvery -le 0) { $unprotected += $w; $unprotectedCount++; continue }
            if ($v.SnapReplicated) { $replicated += $w } else { $local += $w }
            foreach ($pair in @(@($freqColumns, $freq, $everyKey), @($retainColumns, $retain, $retainKey))) {
                $k = & $pair[2] $v
                $i = 0; $placed = $false
                for (; $i -lt $pair[0].Count; $i++) { if ($pair[0][$i].key -eq $k) { $placed = $true; break } }
                if (-not $placed) { $i = $pair[0].Count - 1 }    # folded into Other
                $pair[1][$i] += $w
            }
        }
        $pct = { param($x) if ($total -gt 0) { $x / $total * 100 } else { 0 } }
        [ordered]@{
            name        = $Label
            volumes     = @($Members).Count
            bytes       = if ($byCount) { 0 } else { $total }
            freq        = @($freq | ForEach-Object -Process { & $pct $_ })
            retain      = @($retain | ForEach-Object -Process { & $pct $_ })
            local       = & $pct $local
            replicated  = & $pct $replicated
            unprotected = & $pct $unprotected
            unprotectedVolumes = $unprotectedCount
        }
    }

    $apps = @(foreach ($app in $groups.Keys) { & $shareRow $app $groups[$app] }) |
        Sort-Object -Property @{ Expression = { $_.bytes }; Descending = $true }, @{ Expression = { $_.name } }
    $all = & $shareRow 'All data' $volumes
    $totalBytes = [double]$all.bytes
    foreach ($a in $apps) { $a['sharePct'] = if ($totalBytes -gt 0) { $a.bytes / $totalBytes * 100 } else { 0 } }

    $result.available     = $true
    $result.collectedAt   = [DateTimeOffset]::FromUnixTimeSeconds([long]$latest.At).ToString('o')
    $result.freqColumns   = $freqColumns
    $result.retainColumns = $retainColumns
    $result.apps          = @($apps)
    $result.all           = $all
    $result.partners      = @($volumes | Where-Object -FilterScript { $_.SnapReplicated -and $_.ReplicationPartner } |
                              ForEach-Object -Process { [string]$_.ReplicationPartner } | Sort-Object -Unique)
    $result
}

# The window the summary's performance covers: the last 7 days, weekdays only, from 5 AM to 5 PM on the server's
# Pacific clock, so nights and weekends (backups, idle hours) don't dilute or inflate the averages.
$SummaryPerfDays  = 7
$SummaryPerfHours = @(5, 17)    # from, to (24-hour, Pacific Time)
$SummaryPerfLabel = 'weekdays 5 AM to 5 PM Pacific Time'
$SummaryPerfZone  = $(foreach ($id in 'America/Los_Angeles', 'Pacific Standard Time') {
        try { [System.TimeZoneInfo]::FindSystemTimeZoneById($id); break } catch { Write-Verbose "No time zone $id." }
    })
if ($null -eq $SummaryPerfZone) { $SummaryPerfZone = [System.TimeZoneInfo]::Local }

# The array's performance in that window from the performance history: IOPS, throughput, latency (weighted by IOPS)
# and queue depth (IOPS x latency), average and peak, and the spikes recorded in the event timeline.
function Get-SummaryPerformance {
    param([string]$Name)

    $since   = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $SummaryPerfDays * 86400
    $samples = $null
    $iAt     = $ArraySample.At
    $iopsSum = 0.0; $tpSum = 0.0; $latSum = 0.0; $latWeight = 0.0; $qdSum = 0.0; $qdCount = 0; $n = 0
    $peakIops = 0.0; $peakTp = 0.0; $peakQd = 0.0
    $latencies = [System.Collections.Generic.List[double]]::new()
    $firstAt = $null
    if ($script:arrayPerf.TryGetValue($Name, [ref]$samples)) {
        foreach ($s in $samples) {
            if ($s[$iAt] -lt $since) { continue }
            if ($null -eq $firstAt) { $firstAt = $s[$iAt] }
            $local = [System.TimeZoneInfo]::ConvertTime([DateTimeOffset]::FromUnixTimeSeconds([long]$s[$iAt]), $SummaryPerfZone)
            if ($local.DayOfWeek -in [DayOfWeek]::Saturday, [DayOfWeek]::Sunday -or
                $local.Hour -lt $SummaryPerfHours[0] -or $local.Hour -ge $SummaryPerfHours[1]) { continue }
            $m = Get-SampleMetrics -Sample $s
            $n++
            $iopsSum += $m.iops; $tpSum += $m.throughput
            if ($m.iops -gt $peakIops) { $peakIops = $m.iops }
            if ($m.throughput -gt $peakTp) { $peakTp = $m.throughput }
            if ($null -ne $m.latency -and $m.iops -gt 0) {
                $latSum += $m.latency * $m.iops; $latWeight += $m.iops
                if ($m.iops -ge 100) { $latencies.Add($m.latency) }
                $qd = $m.iops * $m.latency / 1e6
                $qdSum += $qd; $qdCount++
                if ($qd -gt $peakQd) { $peakQd = $qd }
            }
        }
    }
    $p95 = $null
    if ($latencies.Count) {
        $sorted = $latencies.ToArray(); [array]::Sort($sorted)
        $p95 = $sorted[[int][math]::Min($sorted.Count - 1, [math]::Floor($sorted.Count * 0.95))]
    }
    $spikes = 0
    foreach ($e in $script:events) {
        if ([long]$e.t -ge $since -and $e.array -eq $Name -and $e.kind -eq 'performance' -and $e.level -in 'warn', 'crit') { $spikes++ }
    }
    [ordered]@{
        window         = $SummaryPerfLabel
        samples        = $n
        days           = if ($null -ne $firstAt) { [math]::Min($SummaryPerfDays, [math]::Round(([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $firstAt) / 86400, 1)) } else { 0 }
        avgIops        = if ($n) { $iopsSum / $n } else { $null }
        peakIops       = if ($n) { $peakIops } else { $null }
        avgThroughput  = if ($n) { $tpSum / $n } else { $null }
        peakThroughput = if ($n) { $peakTp } else { $null }
        avgLatencyUs   = if ($latWeight -gt 0) { $latSum / $latWeight } else { $null }
        p95LatencyUs   = $p95
        avgQueueDepth  = if ($qdCount) { $qdSum / $qdCount } else { $null }
        peakQueueDepth = if ($qdCount) { $peakQd } else { $null }
        spikes         = $spikes
    }
}

# Everything an array's executive summary shows, as one ordered dictionary (the /api/summary JSON, and the input to
# the Word document and the email). $null when the array isn't in the inventory.
function Get-ExecutiveSummary {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)] [AllowEmptyString()] [string]$Name)

    $item = $inventory | Where-Object -FilterScript { $_.Name -eq $Name } | Select-Object -First 1
    if ($null -eq $item) { return $null }
    $row = $null
    foreach ($candidate in $script:snapshot.Rows) { if ($candidate.Name -eq $Name) { $row = $candidate; break } }
    $field = { param($n) if ($null -ne $row) { Get-FieldValue -Object $row -Name $n } else { $null } }

    $group   = & $field 'GroupName'
    $display = if ($group) { $group } else { $item.Name -replace '\..*$', '' }
    $family  = switch -Regex ($item.Family) { 'Alletra' { 'Alletra 6000' } 'Nimble' { 'Nimble' } default { 'HPE' } }
    $notes   = Get-SummaryNote -Name $item.Name

    # Capacity
    $capacityBytes = & $field 'CapacityBytes'; $usedBytes = & $field 'UsedBytes'
    $forecast = & $field 'Forecast'
    $capacity = [ordered]@{
        capacityBytes = $capacityBytes
        usedBytes     = $usedBytes
        freeBytes     = & $field 'FreeBytes'
        usedPct       = if ($capacityBytes -gt 0) { [double]$usedBytes / $capacityBytes * 100 } else { $null }
        freePct       = & $field 'FreePercent'
        severity      = & $field 'Severity'
        state         = if ($forecast) { $forecast.State } else { 'collecting' }
        growthPerDay  = if ($forecast) { $forecast.GrowthPerDay } else { $null }
        daysToWarning = if ($forecast) { $forecast.DaysToWarning } else { $null }
        daysToFull    = if ($forecast) { $forecast.DaysToFull } else { $null }
        fullDate      = if ($forecast -and $null -ne $forecast.DaysToFull -and $forecast.DaysToFull -gt 0) { (Get-Date).AddDays($forecast.DaysToFull).ToString('yyyy-MM-dd') } else { $null }
        windowDays    = $ForecastDays
        warningPct    = $WarningPercent
        criticalPct   = $CriticalPercent
    }

    # Space savings: compression and deduplication on top of what's stored. Used is after savings.
    $details  = & $field 'Details'
    $groupDet = if ($details) { Get-FieldValue -Object $details -Name 'Group' } else { $null }
    $savings  = [ordered]@{ available = $false }
    if ($groupDet -and $null -ne $usedBytes) {
        $comp  = Get-FieldValue -Object $groupDet -Name 'CompressionBytes'
        $dedup = Get-FieldValue -Object $groupDet -Name 'DedupeBytes'
        if ($null -ne $comp -or $null -ne $dedup) {
            $comp = [double]$comp; $dedup = [double]$dedup
            $post = [double]$usedBytes; $pre = $post + $comp + $dedup
            $savings = [ordered]@{
                available        = $true
                preBytes         = $pre
                compressionBytes = $comp
                dedupeBytes      = $dedup
                totalBytes       = $comp + $dedup
                postBytes        = $post
                ratio            = if ($post -gt 0) { $pre / $post } else { $null }
                compressionPct   = if ($pre -gt 0) { $comp / $pre * 100 } else { 0 }
                dedupePct        = if ($pre -gt 0) { $dedup / $pre * 100 } else { 0 }
                totalPct         = if ($pre -gt 0) { ($comp + $dedup) / $pre * 100 } else { 0 }
                postPct          = if ($pre -gt 0) { $post / $pre * 100 } else { 0 }
                collectedAt      = & $field 'DetailsAt'
            }
        }
    }

    $perf       = Get-SummaryPerformance -Name $item.Name
    $protection = Get-SummaryProtection -Name $item.Name

    # Health the arrays report: unacknowledged alarms and hardware problems.
    $alarms = @(@(& $field 'Alarms') | Where-Object -FilterScript { $null -ne $_ -and -not $_.Acknowledged })
    $hw     = & $field 'Hardware'
    $hwProblems = if ($hw) { @(@(Get-FieldValue -Object $hw -Name 'Problems') | Where-Object -FilterScript { $null -ne $_ }) } else { @() }

    # Tiles. The recommendation is the one typed in (from InfoSight); without one, it is worked out from capacity.
    $capacityConcern = $capacity.severity -in 'warning', 'critical' -or
        ($capacity.state -eq 'growing' -and $null -ne $capacity.daysToFull -and $capacity.daysToFull -le 180)
    $cpu = $notes.cpuPercent
    $perfConcern = ($null -ne $perf.avgLatencyUs -and $perf.avgLatencyUs -ge 3000) -or
        ($null -ne $perf.p95LatencyUs -and $perf.p95LatencyUs -ge 10000) -or ($null -ne $cpu -and $cpu -ge 80)
    # A recommendation typed in from InfoSight counts too: adding capacity or drives is about capacity, a
    # controller or performance upgrade about performance.
    $advice = "$($notes.recommendation) $($notes.recommendationDetail)"
    if ($notes.recommendation -and $notes.recommendation -notmatch '^\s*none') {
        if ($advice -match 'capacity|drive|disk|shelf|expan|bank') { $capacityConcern = $true }
        if ($advice -match 'controller|cpu|performance|cache') { $perfConcern = $true }
    }
    $recommendation = if ($notes.recommendation) {
        [ordered]@{ headline = $notes.recommendation; label = 'Upgrade recommended'; detail = $notes.recommendationDetail; derived = $false }
    }
    elseif ($capacityConcern) {
        $why = if ($null -ne $capacity.daysToFull -and $capacity.daysToFull -gt 0) { 'Full in about {0} days at the current rate' -f [math]::Round($capacity.daysToFull) }
               else { '{0}% free' -f [math]::Round([double]$capacity.freePct, 1) }
        [ordered]@{ headline = 'Add capacity'; label = 'Upgrade recommended'; detail = $(if ($notes.recommendationDetail) { $notes.recommendationDetail } else { $why }); derived = $true }
    }
    else {
        [ordered]@{ headline = 'None'; label = 'Upgrade recommended'; detail = $(if ($notes.recommendationDetail) { $notes.recommendationDetail } else { 'Capacity and performance are within limits' }); derived = $true }
    }

    # Open support cases: the count (0 unless entered) and the section's text, typed in or the default for the count.
    $caseCount = [int]$notes.supportCases
    $defaultSupport = if ($caseCount -eq 0) { 'No open support cases.' } else { '{0} open support case{1}.' -f $caseCount, $(if ($caseCount -ne 1) { 's' } else { '' }) }
    $support = [ordered]@{
        cases       = $caseCount
        defaultText = $defaultSupport
        text        = if ($notes.supportNotes) { $notes.supportNotes } else { $defaultSupport }
        custom      = [bool]$notes.supportNotes
    }

    $summary = [ordered]@{
        array          = $item.Name
        group          = $display
        family         = $family
        title          = "$(if ($family -notmatch '^HPE\b') { 'HPE ' })$family Storage Executive Summary"
        model          = & $field 'Model'
        version        = & $field 'Version'
        status         = if ($null -ne $row) { $row.Status } else { 'Checking' }
        stale          = $null -ne $row -and $row.Status -ne 'Up'
        generatedAt    = (Get-Date).ToString('o')
        collectedAt    = & $field 'LastSuccessAt'
        capacity       = $capacity
        savings        = $savings
        performance    = $perf
        protection     = $protection
        alarms         = [ordered]@{ count = $alarms.Count; critical = @($alarms | Where-Object -FilterScript { $_.Severity -eq 'critical' }).Count }
        hardware       = @($hwProblems | ForEach-Object -Process { '{0}: {1}' -f (Get-FieldValue -Object $_ -Name 'Component'), (Get-FieldValue -Object $_ -Name 'Text') })
        notes          = $notes
        support        = $support
        recommendation = $recommendation
        concerns       = [ordered]@{ capacity = $capacityConcern; performance = $perfConcern }
    }
    $summary['findings']        = @(Get-SummaryFinding -Summary $summary)
    $summary['protectionNotes'] = @(Get-SummaryProtectionNote -Summary $summary)
    $summary
}

# Throughput (bytes/s) as "245.3 MiB/s" or "1.25 GiB/s".
function Format-SummaryRate {
    param($BytesPerSecond)
    if ($null -eq $BytesPerSecond) { return 'n/a' }
    $mib = [double]$BytesPerSecond / 1MB
    if ($mib -ge 1024) { return '{0} GiB/s' -f (Format-SummaryNumber -Value ($mib / 1024) -Decimals 2) }
    '{0} MiB/s' -f (Format-SummaryNumber -Value $mib -Decimals 1)
}

# Queue depth (outstanding I/Os): "0.42", "3.1", "27".
function Format-SummaryQueueDepth {
    param($Value)
    if ($null -eq $Value) { return 'n/a' }
    $v = [double]$Value
    Format-SummaryNumber -Value $v -Decimals $(if ($v -lt 1) { 2 } elseif ($v -lt 10) { 1 } else { 0 })
}

# The latency text used in findings: "1.2 ms".
function Format-SummaryLatency {
    param($Microseconds)
    if ($null -eq $Microseconds) { return 'n/a' }
    '{0} ms' -f (Format-SummaryNumber -Value ($Microseconds / 1000) -Decimals $(if ($Microseconds -lt 10000) { 2 } else { 1 }))
}

# "last day" or "last 6 days" for a span of history in days.
function Format-SummaryPeriod {
    param([double]$Days)
    $n = [math]::Max(1, [math]::Round($Days))
    if ($n -eq 1) { 'last day' } else { "last $n days" }
}

# A coverage percent in text: whole percent, "0%" for none.
function Format-SummaryCoverage {
    param([double]$Percent)
    if ($Percent -le 0) { return '0%' }
    Format-SummaryShare $Percent
}

# The column with the most data (index), from a share list.
function Get-SummaryTopColumn {
    param([double[]]$Shares)
    $best = -1; $bestValue = 0.0
    for ($i = 0; $i -lt $Shares.Count; $i++) { if ($Shares[$i] -gt $bestValue) { $best = $i; $bestValue = $Shares[$i] } }
    $best
}

# Key findings: { lead = bold first sentence; text = the rest }.
function Get-SummaryFinding {
    param($Summary)

    $s = $Summary; $sv = $s.savings; $cap = $s.capacity; $perf = $s.performance; $prot = $s.protection
    $notes = $s.notes

    # Efficiency
    if ($sv.available -and $null -ne $sv.ratio) {
        $grade = if ($sv.ratio -ge 1.5) { 'good' } elseif ($sv.ratio -ge 1.2) { 'moderate' } else { 'low' }
        $text = 'Compression and deduplication reduce {0} of data to {1} on disk, a {2}x reduction.' -f
            (Format-SummarySize -Bytes $sv.preBytes -Short), (Format-SummarySize -Bytes $sv.postBytes -Short), (Format-SummaryNumber -Value $sv.ratio -Decimals 2)
        $c = [double]$sv.compressionBytes; $d = [double]$sv.dedupeBytes
        $text += if ($d -le 0) { ' All of the savings come from compression; deduplication saves nothing on this array.' }
                 elseif ($c -le 0) { ' All of the savings come from deduplication.' }
                 elseif ($d / $c -ge 2.5) { ' Deduplication contributes about {0} times as much as compression.' -f [math]::Round($d / $c) }
                 elseif ($d / $c -ge 1.7) { ' Deduplication contributes nearly twice as much as compression.' }
                 elseif ($d / $c -ge 1.2) { ' Deduplication contributes more than compression.' }
                 elseif ($c / $d -ge 2.5) { ' Compression contributes about {0} times as much as deduplication.' -f [math]::Round($c / $d) }
                 elseif ($c / $d -ge 1.7) { ' Compression contributes nearly twice as much as deduplication.' }
                 elseif ($c / $d -ge 1.2) { ' Compression contributes more than deduplication.' }
                 else { ' Compression and deduplication contribute about equally.' }
        [ordered]@{ lead = "Storage efficiency is $grade."; text = $text }
    }

    # Capacity and performance
    if ($null -ne $cap.usedPct) {
        $lead = switch ('{0}{1}' -f [int]$s.concerns.capacity, [int]$s.concerns.performance) {
            '10' { 'Capacity is the constraint, not performance.' }
            '11' { 'Capacity and performance both need attention.' }
            '01' { 'Performance needs attention; capacity is fine.' }
            default { 'Capacity and performance are healthy.' }
        }
        $trend = switch ($cap.state) {
            'growing' {
                if ($null -ne $cap.daysToFull -and $cap.daysToFull -le 0) { 'and already full' }
                elseif ($null -ne $cap.daysToFull) {
                    'and growing about {0} a day, which would fill it in about {1} days (around {2})' -f (Format-SummarySize -Bytes $cap.growthPerDay -Short),
                        (Format-SummaryNumber -Value $cap.daysToFull), ([datetime]$cap.fullDate).ToString('d MMMM yyyy', $script:invariant)
                }
                else { 'and growing' }
            }
            'flat' { 'and not growing over the last {0} days' -f $cap.windowDays }
            default { 'with too little history yet for a growth trend' }
        }
        $text = '{0} is about {1}% full {2}' -f $s.group, [math]::Round($cap.usedPct), $trend
        $perfBits = @()
        if ($null -ne $perf.avgLatencyUs) {
            $perfBits += 'average latency on {0} over the {1} is {2} at {3} IOPS' -f $perf.window, (Format-SummaryPeriod $perf.days),
                (Format-SummaryLatency $perf.avgLatencyUs), (Format-SummaryNumber -Value $perf.avgIops)
        }
        if ($null -ne $notes.cpuPercent) { $perfBits += 'controller CPU sits at about {0}%' -f [math]::Round($notes.cpuPercent) }
        if ($perfBits.Count) { $text += ', while ' + (Join-SummaryList $perfBits) }
        $text += '.'
        if ($perf.spikes -gt 0) { $text += ' {0} performance spike{1} were recorded in the last 7 days.' -f $perf.spikes, $(if ($perf.spikes -ne 1) { 's' } else { '' }) }
        if (-not $s.recommendation.derived) {
            $advice = $s.recommendation.headline
            if ($s.recommendation.detail) { $advice += " ($($s.recommendation.detail))" }
            $text += " InfoSight recommends: $advice."
        }
        [ordered]@{ lead = $lead; text = $text }
    }

    # Protection
    if ($prot.available) {
        $all = $prot.all
        $fi = Get-SummaryTopColumn -Shares $all.freq; $ri = Get-SummaryTopColumn -Shares $all.retain
        if ($fi -ge 0 -and $ri -ge 0) {
            $freqLabel = $prot.freqColumns[$fi].label; $retainLabel = $prot.retainColumns[$ri].label
            $lead = 'Most protected data is snapshotted every {0} and kept for {1}.' -f $freqLabel, $retainLabel
            $text = $null
            # Applications with a real share (10%+) on a shorter interval than the usual one.
            if ($fi -gt 0) {
                $faster = @($prot.apps | Where-Object -FilterScript { $_.sharePct -ge 1 -and (($_.freq[0..($fi - 1)] | Measure-Object -Sum).Sum) -ge 10 } |
                    ForEach-Object -Process { $_.name } | Select-Object -First 4)
                if ($faster.Count) { $text = '{0} also {1} a meaningful share on snapshots every {2}.' -f (Join-SummaryList $faster), $(if ($faster.Count -eq 1) { 'has' } else { 'have' }), $prot.freqColumns[0].label }
            }
            [ordered]@{ lead = $lead; text = $text }

            # Short retention: an application whose data mostly keeps snapshots shorter than the usual retention.
            foreach ($a in $prot.apps) {
                if ($a.sharePct -lt 1 -or $ri -le 0) { continue }
                $top = Get-SummaryTopColumn -Shares $a.retain
                if ($top -ge 0 -and $top -lt $ri -and $prot.retainColumns[$top].key -ne -1) {
                    $protected = $a.local + $a.replicated
                    $share = if ($protected -gt 0) { $a.retain[$top] / $protected * 100 } else { 0 }
                    [ordered]@{
                        lead = "$($a.name) uses short retention."
                        text = 'About {0}% of {1}''s protected data keeps snapshots for only {2}, versus {3} for most other data.' -f [math]::Round($share), $a.name, $prot.retainColumns[$top].label, $retainLabel
                    }
                }
            }
        }

        # Coverage gaps: applications with a quarter or more of their data on no snapshot schedule.
        $gaps = @($prot.apps | Where-Object -FilterScript { $_.sharePct -ge 1 -and $_.unprotected -ge 25 } | Select-Object -First 4)
        if ($gaps.Count) {
            $parts = @($gaps | ForEach-Object -Process { '{0}% of {1} data' -f [math]::Round(100 - $_.unprotected), $_.name })
            [ordered]@{
                lead = 'Check {0} coverage.' -f (Join-SummaryList @($gaps.name))
                text = 'Only about {0} {1} a snapshot schedule. Confirm the rest is protected another way (host backups, for example) or add those volumes to a protected volume collection.' -f (Join-SummaryList $parts), $(if ($gaps.Count -eq 1) { 'has' } else { 'have' })
            }
        }
        elseif ($all.unprotected -lt 3) {
            [ordered]@{ lead = 'Snapshot coverage is complete.'; text = 'Every application has at least 97% of its data on a snapshot schedule.' }
        }
        if ($all.replicated -ge 1) {
            [ordered]@{
                lead = 'About {0}% of data is replicated.' -f [math]::Round($all.replicated)
                text = if ($prot.partners.Count) { 'Replication partner{0}: {1}.' -f $(if ($prot.partners.Count -ne 1) { 's' } else { '' }), (Join-SummaryList $prot.partners) } else { '' }
            }
        }
    }
    elseif ($prot.reason) {
        [ordered]@{ lead = 'Data protection not available.'; text = $prot.reason }
    }

    # Array health
    if ($s.alarms.count -gt 0 -or $s.hardware.Count -gt 0) {
        $bits = @()
        if ($s.alarms.count) { $bits += '{0} unacknowledged alarm{1}{2}' -f $s.alarms.count, $(if ($s.alarms.count -ne 1) { 's' } else { '' }), $(if ($s.alarms.critical) { " ($($s.alarms.critical) critical)" } else { '' }) }
        if ($s.hardware.Count) { $bits += '{0} hardware problem{1} ({2})' -f $s.hardware.Count, $(if ($s.hardware.Count -ne 1) { 's' } else { '' }), (($s.hardware | Select-Object -First 3) -join '; ') }
        [ordered]@{ lead = 'The array reports open issues.'; text = (Join-SummaryList $bits) + '.' }
    }

    # Support cases (typed in); none is left to section 2 rather than repeated here.
    $support = $s.support
    if ($support.cases -gt 0) {
        [ordered]@{ lead = $support.defaultText; text = if ($support.custom -and $support.text -ne $support.defaultText) { $support.text -replace '\s*\n\s*', ' ' } else { $null } }
    }

    # Comments (typed in), one finding per line; "Lead. rest" keeps the first sentence bold.
    foreach ($line in @("$($notes.comments)" -split "`n" | ForEach-Object -Process { $_.Trim() } | Where-Object -FilterScript { $_ })) {
        $m = [regex]::Match($line, '^(.+?[.!?:])\s+(.+)$')
        if ($m.Success) { [ordered]@{ lead = $m.Groups[1].Value; text = $m.Groups[2].Value } }
        else { [ordered]@{ lead = ''; text = $line } }
    }
}

# "What the table shows": one note each on frequency, retention, coverage and unprotected data.
function Get-SummaryProtectionNote {
    param($Summary)

    $prot = $Summary.protection
    if (-not $prot.available) { return }
    $apps = @($prot.apps | Where-Object -FilterScript { $_.sharePct -ge 1 -or $prot.apps.Count -le 8 })
    $all  = $prot.all
    $fi = Get-SummaryTopColumn -Shares $all.freq; $ri = Get-SummaryTopColumn -Shares $all.retain

    if ($fi -ge 0) {
        $text = 'Snapshots every {0} are the norm.' -f $prot.freqColumns[$fi].label
        if ($fi -gt 0) {
            $top = @($apps | Where-Object -FilterScript { $_.freq[0] -ge 5 } | Sort-Object -Property @{ Expression = { $_.freq[0] }; Descending = $true } |
                Select-Object -First 3 | ForEach-Object -Process { '{0} ({1})' -f $_.name, (Format-SummaryShare $_.freq[0]) })
            if ($top.Count) { $text += ' {0} {1} on snapshots every {2}.' -f (Join-SummaryList $top), $(if ($top.Count -eq 1) { 'has the largest share' } else { 'have the largest shares' }), $prot.freqColumns[0].label }
        }
        [ordered]@{ lead = 'Frequency:'; text = $text }
    }
    if ($ri -ge 0) {
        $usual = $prot.retainColumns[$ri].label
        $exceptions = @($apps | Where-Object -FilterScript { $t = Get-SummaryTopColumn -Shares $_.retain; $t -ge 0 -and $t -ne $ri })
        $standard = @($apps | Where-Object -FilterScript { (Get-SummaryTopColumn -Shares $_.retain) -eq $ri }).Count
        $text = '{0} is the standard for {1}.' -f $usual, $(if ($exceptions.Count -eq 0) { 'every application' } elseif ($standard -ge $apps.Count - 1) { 'nearly every application' } else { 'most data' })
        # Exceptions grouped by the retention they mostly use: "SQL Server (100%) and Default (100%) are kept for 1 week."
        $byBucket = [ordered]@{}
        foreach ($a in $exceptions) {
            $t = Get-SummaryTopColumn -Shares $a.retain
            $label = $prot.retainColumns[$t].label
            if (-not $byBucket.Contains($label)) { $byBucket[$label] = [System.Collections.Generic.List[string]]::new() }
            $byBucket[$label].Add(('{0} ({1})' -f $a.name, (Format-SummaryShare $a.retain[$t])))
        }
        foreach ($label in $byBucket.Keys) {
            $names = @($byBucket[$label] | Select-Object -First 4)
            $text += ' {0} {1} for {2}.' -f (Join-SummaryList $names), $(if ($names.Count -eq 1) { 'is the exception, mostly kept' } else { 'are exceptions, mostly kept' }), $label
        }
        $last = $prot.retainColumns.Count - 1
        if ($last -gt $ri -and $prot.retainColumns[$last].key -ne -1) {
            $text += if ($all.retain[$last] -lt 2) { ' Almost nothing is kept for {0}.' -f $prot.retainColumns[$last].label }
                     else { ' {0} of data is kept for {1}.' -f (Format-SummaryShare $all.retain[$last]), $prot.retainColumns[$last].label }
        }
        [ordered]@{ lead = 'Retention:'; text = $text }
    }

    $full    = @($apps | Where-Object -FilterScript { $_.unprotected -lt 5 } | ForEach-Object -Process { $_.name })
    $partial = @($apps | Where-Object -FilterScript { $_.unprotected -ge 5 -and $_.unprotected -lt 25 } | ForEach-Object -Process { '{0} is at {1}' -f $_.name, (Format-SummaryCoverage (100 - $_.unprotected)) })
    $low     = @($apps | Where-Object -FilterScript { $_.unprotected -ge 25 } | ForEach-Object -Process { '{0} ({1} covered)' -f $_.name, (Format-SummaryCoverage (100 - $_.unprotected)) })
    $bits = @()
    if ($full.Count) { $bits += '{0} {1} close to fully covered by snapshots.' -f (Join-SummaryList $full), $(if ($full.Count -eq 1) { 'is' } else { 'are' }) }
    if ($partial.Count) { $bits += (Join-SummaryList $partial) + '.' }
    if ($low.Count) { $bits += '{0} {1} with no snapshot schedule.' -f (Join-SummaryList $low), $(if ($low.Count -eq 1) { 'has a large share' } else { 'have large shares' }) }
    if ($all.replicated -gt 0) { $bits += '{0} of all data is also replicated.' -f (Format-SummaryShare $all.replicated) }
    if ($bits.Count) { [ordered]@{ lead = 'Coverage:'; text = $bits -join ' ' } }

    $text = if ($all.unprotected -le 3) { 'This is negligible, at {0} of all data.' -f $(if ($all.unprotected -le 0) { 'none' } else { (Format-SummaryShare $all.unprotected) }) }
            else {
                $worst = $apps | Sort-Object -Property @{ Expression = { $_.unprotected * [math]::Max($_.sharePct, 0.01) }; Descending = $true } | Select-Object -First 1
                '{0} of all data ({1} volume{2}) has no snapshot schedule; the most is in {3}.' -f (Format-SummaryShare $all.unprotected), $all.unprotectedVolumes,
                    $(if ($all.unprotectedVolumes -ne 1) { 's' } else { '' }), $worst.name
            }
    [ordered]@{ lead = 'Unprotected data:'; text = $text }
}

# ----- Emailing summaries -------------------------------------------------------------------------------------
# One email holding a document per array, as Word or PDF, sent asynchronously like the alert emails (the server
# loop checks on it through Receive-SummaryEmail). Uses the alert settings: -SmtpServer, -MailFrom and -MailTo as
# the default recipients, so it is available only when email alerts are set up.
#
# PDFs are the summary page printed by a headless Edge or Chrome on this server (-PdfBrowserPath, or found in the
# usual places), so they look like the page's Print / PDF. The browser loads the page from this server, so it runs
# in the background while the server loop keeps answering; Receive-SummaryEmail sends once every PDF is written.

$summaryMail = [pscustomobject]@{ Pending = $null; Last = $null }
$SummaryPdfSeconds = 90    # how long the browser may take for all the PDFs of one email

# The browser that prints PDFs: -PdfBrowserPath, else Edge or Chrome where they are usually installed. $null when
# there is none.
$summaryBrowser = $(
    $candidates = if ($PdfBrowserPath) { @($PdfBrowserPath) } else {
        @(foreach ($root in @(${env:ProgramFiles(x86)}, $env:ProgramFiles, $env:LOCALAPPDATA) | Where-Object -FilterScript { $_ }) {
                Join-Path -Path $root -ChildPath 'Microsoft\Edge\Application\msedge.exe'
                Join-Path -Path $root -ChildPath 'Google\Chrome\Application\chrome.exe'
            }) +
        @('/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge', '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome') +
        @(Get-Command -Name 'msedge', 'microsoft-edge', 'google-chrome', 'chromium', 'chromium-browser' -CommandType Application -ErrorAction SilentlyContinue | ForEach-Object -Process { $_.Source })
    }
    $candidates | Where-Object -FilterScript { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) } | Select-Object -First 1
)
if ($PdfBrowserPath -and -not $summaryBrowser) { throw "-PdfBrowserPath: $PdfBrowserPath was not found." }
if ($summaryBrowser) { Write-DashboardLog -Message "Executive summary PDFs are printed with $summaryBrowser." }

# A file name for an array's document: "Executive Summary - FLASH02 - 2026-12-10.docx".
function Get-SummaryFileName {
    param($Summary, [ValidateSet('docx', 'pdf')] [string]$Extension = 'docx')
    $safe = ($Summary.group -replace '[\\/:*?"<>|]', '-').Trim()
    'Executive Summary - {0} - {1}.{2}' -f $safe, (Get-Date).ToString('yyyy-MM-dd'), $Extension
}

function Get-SummaryMailStatus {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param()
    [ordered]@{
        enabled    = $null -ne $script:notify
        why        = if ($null -eq $script:notify) { 'Emailing needs email alerts set up: start the dashboard with -SmtpServer and -MailTo.' } else { $null }
        pdf        = [bool]$script:summaryBrowser
        pdfWhy     = if ($script:summaryBrowser) { $null } else { 'PDF needs Microsoft Edge or Google Chrome on the dashboard server (or -PdfBrowserPath).' }
        recipients = if ($null -ne $script:notify) { $script:notify.Recipients -join ', ' } else { '' }
        sending    = $null -ne $script:summaryMail.Pending
        last       = $script:summaryMail.Last
    }
}

# The address the browser loads summary pages from: this server, on the name it listens on.
function Get-SummaryPageUrl {
    param([string]$Name)
    $hostName = if ($ListenAddress -in '+', '*', '0.0.0.0', '') { 'localhost' } else { $ListenAddress }
    'http://{0}:{1}/summary.html?array={2}' -f $hostName, $Port, [uri]::EscapeDataString($Name)
}

# Starts a headless browser printing one summary page to a PDF file; returns the process.
function Invoke-SummaryPdf {
    param([string]$Name, [string]$Path, [string]$ProfileDir)
    $info = [System.Diagnostics.ProcessStartInfo]::new($script:summaryBrowser)
    foreach ($arg in @(
            '--headless=new', '--disable-gpu', '--no-first-run', '--no-default-browser-check', '--disable-extensions',
            '--no-proxy-server', "--user-data-dir=$ProfileDir",
            # It only loads this server's own page; the sandbox can't start under a service account or root.
            '--no-sandbox',
            # Wait for the page's data to load and draw before printing; no browser header or footer.
            '--virtual-time-budget=20000', '--run-all-compositor-stages-before-draw',
            '--no-pdf-header-footer', '--print-to-pdf-no-header', "--print-to-pdf=$Path",
            (Get-SummaryPageUrl -Name $Name))) { $info.ArgumentList.Add($arg) }
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $process = [System.Diagnostics.Process]::Start($info)
    # Drain the output so a chatty browser never blocks on a full pipe.
    [void]$process.StandardOutput.ReadToEndAsync(); [void]$process.StandardError.ReadToEndAsync()
    $process
}

# Starts emailing a summary document for each named array, as Word (built here) or PDF (printed in the
# background). Throws when it can't start (email not set up, PDF unavailable, a send already in progress, bad
# recipients, no arrays).
function Send-SummaryEmail {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [string[]]$Names,
        [string]$To,
        [ValidateSet('docx', 'pdf')] [string]$Format = 'docx'
    )

    $n = $script:notify
    if ($null -eq $n) { throw (Get-SummaryMailStatus).why }
    if ($Format -eq 'pdf' -and -not $script:summaryBrowser) { throw (Get-SummaryMailStatus).pdfWhy }
    if ($null -ne $script:summaryMail.Pending) { throw 'Summaries are already being emailed; try again when that finishes.' }
    $recipients = @(if ($To) { $To -split '[,;\s]+' | Where-Object -FilterScript { $_ } } else { $n.Recipients })
    if ($recipients.Count -eq 0) { throw 'No recipients.' }
    foreach ($address in $recipients) {
        try { [void][System.Net.Mail.MailAddress]::new($address) } catch { throw "'$address' is not a valid email address." }
    }
    $summaries = @(foreach ($name in $Names) { $s = Get-ExecutiveSummary -Name $name; if ($null -ne $s) { $s } })
    if ($summaries.Count -eq 0) { throw 'None of those arrays are in the dashboard.' }
    if (-not $PSCmdlet.ShouldProcess(($recipients -join ', '), "Email $($summaries.Count) executive summaries")) { return }

    $pending = [pscustomobject]@{
        Format = $Format; Summaries = $summaries; Arrays = @($summaries.group); To = $recipients; Started = Get-Date
        Files = $null; Folder = $null; Task = $null; Client = $null; Message = $null
    }
    if ($Format -eq 'pdf') {
        $pending.Folder = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('hpe-summary-' + [guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $pending.Folder -Force)
        try {
            $i = 0
            $pending.Files = @(foreach ($s in $summaries) {
                    $i++
                    $path = Join-Path -Path $pending.Folder -ChildPath "summary$i.pdf"
                    [pscustomobject]@{
                        Summary = $s; Path = $path
                        Process = Invoke-SummaryPdf -Name $s.array -Path $path -ProfileDir (Join-Path -Path $pending.Folder -ChildPath "profile$i")
                    }
                })
        }
        catch {
            Close-SummaryMailWork -Pending $pending
            throw "Could not start $script:summaryBrowser to print the PDF: $($_.Exception.Message)"
        }
        $script:summaryMail.Pending = $pending
    }
    else {
        $script:summaryMail.Pending = $pending
        try { Invoke-SummaryMailSend -Pending $pending }
        catch { $script:summaryMail.Pending = $null; throw }
    }
    Write-DashboardLog -Message ('Emailing executive summaries ({0}) for {1} to {2}.' -f $Format.ToUpperInvariant(), ($pending.Arrays -join ', '), ($recipients -join ', '))
    Get-SummaryMailStatus
}

# Builds the email (a table of the arrays, and the documents attached) and starts sending it.
function Invoke-SummaryMailSend {
    param($Pending)
    $n = $script:notify
    $summaries = $Pending.Summaries
    $what = if ($Pending.Format -eq 'pdf') { 'PDF' } else { 'Word' }
    $enc  = { param($t) [System.Net.WebUtility]::HtmlEncode([string]$t) }
    $url  = Get-NotificationUrl
    $html = [System.Text.StringBuilder]::new()
    $text = [System.Text.StringBuilder]::new()
    [void]$html.Append('<div style="font-family:Segoe UI,Arial,sans-serif;font-size:14px;color:#1f2933">')
    [void]$html.Append(('<p style="margin:0 0 12px">Executive summaries for {0} array{1} are attached as {2} documents.</p>' -f $summaries.Count, $(if ($summaries.Count -ne 1) { 's' } else { '' }), $what))
    [void]$html.Append('<table cellpadding="6" cellspacing="0" style="border-collapse:collapse;font-size:13px">')
    [void]$html.Append('<tr style="background:#1f2933;color:#fff;text-align:left"><th>Array</th><th>Used</th><th>Data reduction</th><th>Recommendation</th><th>Unprotected data</th></tr>')
    [void]$text.AppendLine("Executive summaries for $($summaries.Count) array(s) are attached as $what documents.").AppendLine()
    $message = [System.Net.Mail.MailMessage]::new()
    try {
        for ($i = 0; $i -lt $summaries.Count; $i++) {
            $s = $summaries[$i]
            $used = if ($null -ne $s.capacity.usedPct) { '{0}%' -f [math]::Round($s.capacity.usedPct) } else { '—' }
            $dr   = if ($s.savings.available -and $s.savings.ratio) { '{0}x' -f (Format-SummaryNumber -Value $s.savings.ratio -Decimals 2) } else { '—' }
            $rec  = $s.recommendation.headline + $(if ($s.recommendation.detail) { " ($($s.recommendation.detail))" } else { '' })
            $unp  = if ($s.protection.available) { Format-SummaryShare $s.protection.all.unprotected } else { '—' }
            [void]$html.Append(('<tr style="border-top:1px solid #d5dbe1"><td><b>{0}</b></td><td>{1}</td><td>{2}</td><td>{3}</td><td>{4}</td></tr>' -f
                (& $enc $s.group), $used, $dr, (& $enc $rec), (& $enc $unp)))
            [void]$text.AppendLine(('{0}: used {1}, data reduction {2}, recommendation {3}, unprotected {4}' -f $s.group, $used, $dr, $rec, $unp))
            if ($Pending.Format -eq 'pdf') {
                $bytes = [System.IO.File]::ReadAllBytes($Pending.Files[$i].Path)
                $type  = 'application/pdf'
            }
            else {
                $bytes = New-SummaryDocx -Summary $s
                $type  = 'application/vnd.openxmlformats-officedocument.wordprocessingml.document'
            }
            $message.Attachments.Add([System.Net.Mail.Attachment]::new([System.IO.MemoryStream]::new($bytes), (Get-SummaryFileName -Summary $s -Extension $Pending.Format), $type))
        }
        [void]$html.Append("</table><p style=""margin:14px 0 0""><a href=""$(& $enc $url)"">Open the dashboard</a></p></div>")
        [void]$text.AppendLine().AppendLine("Dashboard: $url")

        $message.From = [System.Net.Mail.MailAddress]::new($n.From, 'HPE Storage Dashboard')
        foreach ($address in $Pending.To) { $message.To.Add($address) }
        $message.Subject = if ($summaries.Count -eq 1) { "[HPE arrays] Executive summary - $($summaries[0].group)" } else { "[HPE arrays] Executive summaries - $($summaries.Count) arrays" }
        $message.Body = $text.ToString()
        $message.AlternateViews.Add([System.Net.Mail.AlternateView]::CreateAlternateViewFromString($html.ToString(), [System.Text.Encoding]::UTF8, 'text/html'))
        $client = [System.Net.Mail.SmtpClient]::new($SmtpServer, $SmtpPort)
        $client.EnableSsl = [bool]$SmtpUseSsl
        $client.Timeout = 60000
        if ($null -ne $n.Credential) { $client.Credentials = $n.Credential.GetNetworkCredential() }
        $Pending.Message = $message
        $Pending.Client = $client
        $Pending.Started = Get-Date
        $Pending.Task = $client.SendMailAsync($message)
    }
    catch {
        $message.Dispose()
        throw
    }
}

function Close-SummaryMailWork {
    param($Pending)
    foreach ($f in @($Pending.Files)) {
        if ($null -ne $f -and $null -ne $f.Process) {
            try { if (-not $f.Process.HasExited) { $f.Process.Kill($true) } } catch { Write-Verbose "Stopping the PDF browser failed: $($_.Exception.Message)" }
            $f.Process.Dispose()
        }
    }
    if ($Pending.Folder -and (Test-Path -LiteralPath $Pending.Folder)) {
        try { Remove-Item -LiteralPath $Pending.Folder -Recurse -Force -ErrorAction Stop }
        catch { Write-Verbose "Removing $($Pending.Folder) failed: $($_.Exception.Message)" }
    }
}

# Called from the server loop: once the PDFs are printed, sends the email; once it's sent, records how it went.
function Receive-SummaryEmail {
    [CmdletBinding()]
    param()

    $p = $script:summaryMail.Pending
    if ($null -eq $p) { return }
    $failure = $null
    if ($null -eq $p.Task) {
        # Printing PDFs.
        $running = @($p.Files | Where-Object -FilterScript { -not $_.Process.HasExited })
        if ($running.Count) {
            if (((Get-Date) - $p.Started).TotalSeconds -lt $SummaryPdfSeconds) { return }
            $failure = "The browser didn't finish the PDF in $SummaryPdfSeconds s"
        }
        else {
            $missing = @($p.Files | Where-Object -FilterScript { -not (Test-Path -LiteralPath $_.Path) -or (Get-Item -LiteralPath $_.Path).Length -eq 0 })
            if ($missing.Count) { $failure = "The browser wrote no PDF for $((@($missing.Summary.group)) -join ', ') (exit code $($missing[0].Process.ExitCode))" }
            else {
                try { Invoke-SummaryMailSend -Pending $p; Close-SummaryMailWork -Pending $p; $p.Files = $null; $p.Folder = $null; return }
                catch { $failure = $_.Exception.Message }
            }
        }
    }
    elseif (-not $p.Task.IsCompleted) {
        if (((Get-Date) - $p.Started).TotalSeconds -lt 120) { return }
        $failure = 'Timed out after 120 s'
    }
    elseif ($p.Task.IsFaulted) {
        $inner = $p.Task.Exception
        while ($null -ne $inner.InnerException) { $inner = $inner.InnerException }
        $failure = $inner.Message
    }
    $what = '{0} summar{1} as {2} ({3}) to {4}' -f $p.Arrays.Count, $(if ($p.Arrays.Count -ne 1) { 'ies' } else { 'y' }), $(if ($p.Format -eq 'pdf') { 'PDF' } else { 'Word' }), ($p.Arrays -join ', '), ($p.To -join ', ')
    $script:summaryMail.Last = [ordered]@{ at = (Get-Date).ToString('o'); ok = -not $failure; text = if ($failure) { "Could not email $what`: $failure" } else { "Emailed $what." } }
    if ($failure) { Write-DashboardLog -Level Warning -Message $script:summaryMail.Last.text } else { Write-DashboardLog -Message $script:summaryMail.Last.text }
    if ($null -ne $p.Message) { try { $p.Message.Dispose() } catch { Write-Verbose "Disposing a summary email failed: $($_.Exception.Message)" } }
    if ($null -ne $p.Client) { try { $p.Client.Dispose() } catch { Write-Verbose "Disposing the SMTP client failed: $($_.Exception.Message)" } }
    Close-SummaryMailWork -Pending $p
    $script:summaryMail.Pending = $null
}
