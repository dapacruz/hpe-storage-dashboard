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
# The monthly email's state (see Invoke-SummarySchedule): LastMonth ("2026-12") is kept in the notes file too.
$summarySchedule = [pscustomobject]@{ LastMonth = $null; NextTry = [datetime]::MinValue; StartedAt = Get-Date }
# The fleet's headline figures, one per day, for the fleet summary's month over month (FleetSummary.ps1).
$fleetHistory = [System.Collections.Generic.List[object]]::new()
if ($SummaryNotesFile -and (Test-Path -LiteralPath $SummaryNotesFile -PathType Leaf)) {
    try {
        $savedNotes = Get-Content -LiteralPath $SummaryNotesFile -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        foreach ($noteArray in $savedNotes['arrays'].Keys) { $summaryNotes[$noteArray] = $savedNotes['arrays'][$noteArray] }
        if ($savedNotes.ContainsKey('schedule') -and $savedNotes['schedule'] -is [hashtable] -and $savedNotes['schedule'].ContainsKey('lastMonth')) {
            $summarySchedule.LastMonth = [string]$savedNotes['schedule']['lastMonth']
        }
        if ($savedNotes.ContainsKey('fleet')) {
            foreach ($day in @($savedNotes['fleet'])) { if ($day -is [hashtable] -and $day.ContainsKey('date')) { $fleetHistory.Add($day) } }
        }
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
    Save-SummaryNotesFile
    Get-SummaryNote -Name $Name
}

# Back to the default for the support cases (count 0, text "No open support cases.") of the named arrays, keeping
# every other note: they are opened afresh each time a summary page is opened. Saves only when something changed.
function Reset-SummarySupportCase {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)] [string[]]$Name)

    $changed = $false
    foreach ($n in $Name) {
        $saved = $null
        if (-not $script:summaryNotes.TryGetValue($n, [ref]$saved) -or $saved -isnot [System.Collections.IDictionary]) { continue }
        if (($saved.Contains('supportCases') -or $saved.Contains('supportNotes')) -and $PSCmdlet.ShouldProcess($n, 'Reset the support cases')) {
            $saved.Remove('supportCases'); $saved.Remove('supportNotes'); $changed = $true
        }
    }
    if ($changed) { Save-SummaryNotesFile }
}

# Writes -SummaryNotesFile: every array's notes, the month the monthly email last went out and the fleet's daily
# figures.
function Save-SummaryNotesFile {
    if (-not $SummaryNotesFile) { return }
    $null = Save-FileAtomic -Path $SummaryNotesFile -Description 'summary notes file' -Text {
        [ordered]@{
            version  = 1
            arrays   = $script:summaryNotes
            schedule = @{ lastMonth = $script:summarySchedule.LastMonth }
            fleet    = @($script:fleetHistory)
        } | ConvertTo-Json -Depth 4
    }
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

# A share in the protection table: "–" for none, a whole percent from 2% to 98%, and the real value at either end
# so the columns still add up: one decimal below 2% and above 98% ("0.4%", "98.7%"), two within 0.1% of none or
# all ("0.04%", "99.96%"), "<0.01%" and ">99.99%" past that. 100% only when it is exactly 100.
function Format-SummaryShare {
    param($Percent)
    if ($null -eq $Percent) { return 'n/a' }
    $p = [double]$Percent
    if ($p -le 0) { return '–' }
    if ($p -ge 100) { return '100%' }
    $edge = [math]::Min($p, 100 - $p)
    if ($edge -ge 2) { return '{0}%' -f [math]::Round($p, [MidpointRounding]::AwayFromZero) }
    $inv = [cultureinfo]::InvariantCulture
    if ($edge -ge 0.1) { return '{0}%' -f ([math]::Round($p, 1, [MidpointRounding]::AwayFromZero).ToString('0.0', $inv)) }
    if ($edge -ge 0.01) { return '{0}%' -f ([math]::Round($p, 2, [MidpointRounding]::AwayFromZero).ToString('0.00', $inv)) }
    if ($p -lt 50) { '<0.01%' } else { '>99.99%' }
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

# The protection an array of replicas and offline volumes only shows in place of a share (its data protection isn't
# available, but its volumes were read): 'Replicas only', 'Offline only' or 'Replicas and offline only'; $null for
# any other array.
function Get-SummaryNothingToProtect {
    param($Protection)
    $excluded = Get-FieldValue -Object $Protection -Name 'excluded'
    if ($null -eq $excluded -or $Protection.available) { return $null }
    $replicas = [int](Get-FieldValue -Object $excluded -Name 'replicas'); $offline = [int](Get-FieldValue -Object $excluded -Name 'offline')
    if ($replicas -and $offline) { 'Replicas and offline only' } elseif ($offline) { 'Offline only' } else { 'Replicas only' }
}

# Data protection by application: each application's share of data by snapshot interval, by local retention, and
# by disaster recovery (replicated, local snapshots only, unprotected). Shares are of the application's used data
# (total_usage_bytes, volumes and snapshots); an application with no used data is weighed by volume count.
# Only online volumes that aren't downstream replicas are counted (see Unprotected volume in GLOSSARY.md): a replica
# is protected through its source, which is counted on its own array, and an offline volume serves no data. Those
# left out are given in excluded (and its text, the footnote under the table).
function Get-SummaryProtection {
    param([string]$Name, $VolumeLevel)

    $result = [ordered]@{ available = $false; reason = $null }
    $levelOf = $VolumeLevel    # each volume's replication level, for the shares' replication column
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

    $replicas  = @($volumes | Where-Object -FilterScript { Test-ReplicaVolume -Volume $_ })
    $offline   = @($volumes | Where-Object -FilterScript { -not (Test-ReplicaVolume -Volume $_) -and (Get-FieldValue -Object $_ -Name 'Online') -eq $false })
    $excludedBytes = 0.0
    foreach ($v in @($replicas) + @($offline)) { $excludedBytes += [math]::Max(0, [double](Get-FieldValue -Object $v -Name 'UsedBytes')) }
    $result.excluded = [ordered]@{ replicas = $replicas.Count; offline = $offline.Count; bytes = $excludedBytes; text = $null }
    if ($replicas.Count + $offline.Count) {
        $what = @(
            if ($offline.Count) { '{0} offline volume{1}' -f $offline.Count, $(if ($offline.Count -ne 1) { 's' } else { '' }) }
            if ($replicas.Count) { '{0} replica{1}' -f $replicas.Count, $(if ($replicas.Count -ne 1) { 's' } else { '' }) }
        )
        $result.excluded.text = 'Not counted: {0} ({1}). A replica is protected through its source volume, counted on its own array, and an offline volume serves no data.' -f (Join-SummaryList $what), (Format-SummarySize -Bytes $excludedBytes)
    }
    $volumes = @($volumes | Where-Object -FilterScript { Test-OnlineNonReplicaVolume -Volume $_ })
    if ($volumes.Count -eq 0) {
        $result.reason = 'Every volume on this array is a replica or offline, so it holds no data of its own to protect. A replica is protected through its source volume, counted on its own array.'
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
        # Replication: the members' worst level (-VolumeLevel), "—" with none judged.
        $replication = $null
        if ($null -ne $levelOf) {
            $judged = @(foreach ($v in $Members) { $l = $null; if ($levelOf.TryGetValue([string]$v.Name, [ref]$l)) { $l } })
            $worst = @($judged | Sort-Object -Stable -Property { (Get-SummaryReplicationStatus -Level $_.level)[2] }) | Select-Object -First 1
            $status = if ($null -ne $worst) { Get-SummaryReplicationStatus -Level $worst.level } else { @([string][char]0x2014, 'na') }
            $replication = [ordered]@{ status = $status[0]; tone = $status[1]; stale = @($judged | Where-Object -FilterScript { $_.stale }).Count -gt 0 }
        }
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
            replication = $replication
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

# A volume collection's (or volume's) level as the summaries show it: its words, its tone (the fleet grid's ok, warn,
# crit, na) and its rank (worst first).
function Get-SummaryReplicationStatus {
    param([string]$Level)
    switch ($Level) {
        'critical' { 'Critical', 'crit', 0 }
        'warning' { 'Warning', 'warn', 1 }
        'unread' { 'Not read', 'na', 2 }
        'ok' { 'On time', 'ok', 3 }
        'synchronous' { 'Synchronous', 'ok', 4 }
        'new' { 'New', 'na', 5 }
        'unjudged' { "Can't be judged", 'na', 6 }
        'none' { 'No schedule', 'na', 7 }
        default { $Level, 'na', 8 }
    }
}

# Each judged volume's replication level on array -Name, by volume name (ignoring case): its own level from
# -VolumeProtection (Get-VolumeProtection: its collection's, or warning alone lagging the rest), or when its
# protection wasn't read, its collection's last level, marked stale (as every one is with -Stale). Each is { level, stale }.
function Get-SummaryVolumeReplication {
    param([string]$Name, $Fleet, $VolumeProtection, [switch]$Stale)
    $collections = @{}
    foreach ($c in @($Fleet.collections | Where-Object -FilterScript { $_.array -eq $Name })) { $collections[[string]$c.name] = $c }
    $levels = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $prefix = Get-VolumeKey -Array $Name -Name ''
    foreach ($entry in @($VolumeProtection.GetEnumerator())) {
        if (-not $entry.Key.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $c = $collections[[string]$entry.Value.Collection]
        $level = $entry.Value.Level; $isStale = [bool]$Stale
        if ($null -ne $c -and $c.stale) { $isStale = $true }
        if ($level -eq 'unread' -and $null -ne $c -and $c.lastLevel) { $level = $c.lastLevel }
        $levels[$entry.Key.Substring($prefix.Length)] = [ordered]@{ level = $level; stale = $isStale }
    }
    $levels
}

# Replication status for an array's summary: its volume collections as judged (-Fleet, Get-FleetProtection), worst
# first. Each is { name, partner, level, status, tone, reason, lag, lagText, interval, intervalText, impacted (how
# many volumes), stale, silence ({ reason, untilDate } while silenced: a silence stops email only, so it's shown) }.
# One whose protection couldn't be read keeps its last judgement, marked stale (as does every one with -Stale: the
# array itself wasn't read in the last collection); one never judged is Not read. level is the worst tone (crit,
# warn, ok; na with nothing judged), text a sentence on how many need attention, and note says when it's stale.
function Get-SummaryReplication {
    # -NothingToProtect: the array's volumes are all replicas or offline (Get-SummaryNothingToProtect), so no collection of
    # it has anything to report, whatever the judged collections say (they read their volumes in a different round).
    param([string]$Name, $Fleet, [switch]$Stale, [switch]$NothingToProtect)

    $result = [ordered]@{ available = $false; reason = $null }
    # A collection with no online volume of its own (empty, or only offline volumes and replicas) has nothing to report.
    $ofArray = @($Fleet.collections | Where-Object -FilterScript { $_.array -eq $Name })
    $mine = @($ofArray | Where-Object -FilterScript { -not $NothingToProtect -and -not ($_ -is [System.Collections.IDictionary] -and $_.Contains('memberCount') -and $_['memberCount'] -eq 0) })
    $readError = @($Fleet.errors | Where-Object -FilterScript { $_.array -eq $Name }) | Select-Object -First 1
    if ($mine.Count -eq 0 -and $null -ne $readError) {
        $result.reason = 'The array''s replication couldn''t be read yet ({0}).' -f ([string]$readError.error).TrimEnd('.')
        return $result
    }
    if ($ofArray.Count -eq 0 -and @($Fleet.unprotected | ForEach-Object -Process { $_.array }) -notcontains $Name) {
        $result.reason = 'Replication status isn''t known yet: it''s read with the detail data (every few minutes after startup).'
        return $result
    }

    $collections = @(foreach ($c in $mine) {
        $level = if ($c.level -eq 'unread' -and $c.lastLevel) { $c.lastLevel } else { $c.level }
        $status = Get-SummaryReplicationStatus -Level $level
        $silence = Get-Silence -Array $Name -Kind 'protection' -Subject $c.name
        [ordered]@{
            name         = $c.name
            partner      = $c.partner
            level        = $level
            status       = $status[0]
            tone         = $status[1]
            reason       = $c.reason
            lag          = $c.lag
            lagText      = if ($null -ne $c.lag) { Format-DurationText -Seconds $c.lag } else { $null }
            interval     = $c.interval
            intervalText = if ($c.interval) { Format-SummaryDuration -Seconds $c.interval } else { $null }
            impacted     = @($c.impacted).Count
            detail       = Get-FieldValue -Object $c -Name 'detail'
            stale        = [bool]$c.stale -or [bool]$Stale
            judgedAt     = $c.judgedAt
            silence      = if ($null -ne $silence) { [ordered]@{ reason = $silence.reason; untilDate = $silence.untilDate } } else { $null }
        }
    })
    # Worst first by the level shown (the fleet's order, with Not read ones moved to their last level).
    $collections = @($collections | Sort-Object -Stable -Property { (Get-SummaryReplicationStatus -Level $_.level)[2] })
    $count = { param($Level) @($collections | Where-Object -FilterScript { $_.level -eq $Level }).Count }
    $critical = & $count 'critical'; $warning = & $count 'warning'
    $result.available   = $true
    $result.level       = if ($critical) { 'crit' } elseif ($warning) { 'warn' } elseif (@($collections | Where-Object -FilterScript { $_.tone -eq 'ok' }).Count) { 'ok' } else { 'na' }
    $result.counts      = [ordered]@{ total = $collections.Count; critical = $critical; warning = $warning; silenced = @($collections | Where-Object -FilterScript { $null -ne $_.silence }).Count }
    $result.collections = $collections
    $plural = { param([int]$N, [string]$Word) '{0} {1}{2}' -f $N, $Word, $(if ($N -ne 1) { 's' } else { '' }) }
    $result.text = if ($collections.Count -eq 0 -and $NothingToProtect) { 'No volumes to replicate: this array has no online volume of its own (every volume is a replica or offline).' }
        elseif ($collections.Count -eq 0 -and $ofArray.Count) { 'No volumes to replicate: its volume collections hold no online volumes.' }
        elseif ($collections.Count -eq 0) { 'No volume collections of its own to judge (a collection holding only replicas is judged on its upstream array).' }
        elseif ($critical + $warning) {
            '{0} of {1} need{2} attention: {3}.' -f ($critical + $warning), (& $plural $collections.Count 'volume collection'), $(if ($critical + $warning -eq 1) { 's' } else { '' }),
                (Join-SummaryList @($(if ($critical) { "$critical critical" }), $(if ($warning) { "$warning warning" })))
        }
        else {
            $parts = @($collections | Group-Object -Property { $_.status } | ForEach-Object -Process { '{0} {1}' -f $_.Count, $_.Name.ToLowerInvariant() })
            'No volume collection needs attention ({0}).' -f (Join-SummaryList $parts)
        }
    $result.stale = @($collections | Where-Object -FilterScript { $_.stale }).Count -gt 0
    $result.note  = if ($result.stale) {
        $at = @($collections | Where-Object -FilterScript { $_.stale -and $null -ne $_.judgedAt } | ForEach-Object -Process { [long]$_.judgedAt } | Measure-Object -Minimum)
        $when = if ($at.Count) { ' on ' + [DateTimeOffset]::FromUnixTimeSeconds($at.Minimum).ToLocalTime().ToString('d MMM yyyy HH:mm', $script:invariant) } else { '' }
        'Stale: the array''s protection couldn''t be read in the last collection, so its replication is shown as last judged{0}.' -f $when
    }
    $result
}

# The window the summary's performance covers: the last -SummaryDays (30 by default, for a monthly report),
# weekdays only, from 5 AM to 5 PM Pacific Time, so nights and weekends (backups, idle hours) don't dilute or
# inflate the averages.
$SummaryPerfDays  = $SummaryDays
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
    $coveredDays = if ($null -ne $firstAt) { [math]::Min($SummaryPerfDays, [math]::Round(([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $firstAt) / 86400, 1)) } else { 0 }
    [ordered]@{
        window         = $SummaryPerfLabel
        samples        = $n
        days           = $coveredDays
        avgIops        = if ($n) { $iopsSum / $n } else { $null }
        peakIops       = if ($n) { $peakIops } else { $null }
        avgThroughput  = if ($n) { $tpSum / $n } else { $null }
        peakThroughput = if ($n) { $peakTp } else { $null }
        avgLatencyUs   = if ($latWeight -gt 0) { $latSum / $latWeight } else { $null }
        p95LatencyUs   = $p95
        avgQueueDepth  = if ($qdCount) { $qdSum / $qdCount } else { $null }
        peakQueueDepth = if ($qdCount) { $peakQd } else { $null }
        spikes         = $spikes
        spikeDays      = [math]::Min($coveredDays, $EventDays)    # the days of data there are, and the events kept may cover less
    }
}

# A NimbleOS version string ("6.1.2.502-1057650-opt") as a comparable [version], or $null.
function ConvertTo-SummaryVersion {
    param([string]$Text)
    $m = [regex]::Match("$Text", '^\d+(\.\d+){1,3}')
    if ($m.Success) { [version]$m.Value } else { $null }
}

# What the extra key findings need, from data already collected: thin provisioning (volume sizes against
# capacity), snapshot overhead, volumes no host is connected to, drive health, and whether a newer NimbleOS is
# offered: from the array's own software update list (Get-NSSoftwareVersion: installed, downloaded, available),
# or, when that couldn't be read, from the newest version on the other monitored arrays.
function Get-SummaryEstate {
    param([string]$Name, $Row, $GroupDetails, $Savings, $Protection)

    $field = { param($o, $n) if ($null -ne $o) { Get-FieldValue -Object $o -Name $n } else { $null } }
    $volumes = @()
    $latest = $null
    if ($script:volumeLatest.TryGetValue($Name, [ref]$latest)) { $volumes = @($latest.Volumes) }
    $capacityBytes = [double](& $field $Row 'CapacityBytes')

    # Thin provisioning: what the volumes promise against the space the array has. At the current data reduction,
    # filling them would need provisioned / reduction ratio of physical space.
    $provisioning = [ordered]@{ available = $false }
    if ($volumes.Count -and $capacityBytes -gt 0) {
        $provisioned = 0.0; $written = 0.0
        foreach ($v in $volumes) { $provisioned += [double](& $field $v 'SizeBytes'); $written += [double](& $field $v 'UsedBytes') }
        if ($provisioned -gt 0) {
            $ratio = if ($Savings.available -and $Savings.ratio -gt 0) { [double]$Savings.ratio } else { $null }
            $provisioning = [ordered]@{
                available        = $true
                provisionedBytes = $provisioned
                capacityBytes    = $capacityBytes
                overcommit       = $provisioned / $capacityBytes
                reductionRatio   = $ratio
                effective        = if ($ratio) { $provisioned / $ratio / $capacityBytes } else { $null }
            }
        }
    }

    # Snapshot overhead: the group's snapshot usage against volume usage (both after data reduction), and the
    # application holding the most snapshot data (by the volumes' snapshot usage).
    $snapshots = [ordered]@{ available = $false }
    $snap = & $field $GroupDetails 'SnapshotUsageBytes'; $vol = & $field $GroupDetails 'VolumeUsageBytes'
    if ($null -ne $snap -and $null -ne $vol -and ([double]$snap + [double]$vol) -gt 0) {
        $byApp = @{}; $totalSnap = 0.0
        foreach ($v in $volumes) {
            $b = [double](& $field $v 'SnapBytes')
            if ($b -le 0) { continue }
            $app = Get-SummaryAppName -Volume $v
            $byApp[$app] = [double]$byApp[$app] + $b; $totalSnap += $b
        }
        $topApp = $null; $topPct = $null; $topRetain = $null
        if ($totalSnap -gt 0) {
            $topApp = @($byApp.Keys | Sort-Object -Property { $byApp[$_] } -Descending)[0]
            $topPct = $byApp[$topApp] / $totalSnap * 100
            if ($Protection.available) {
                $a = @($Protection.apps | Where-Object -FilterScript { $_.name -eq $topApp }) | Select-Object -First 1
                if ($a) {
                    $ri = Get-SummaryTopColumn -Shares $a.retain
                    if ($ri -ge 0) { $topRetain = $Protection.retainColumns[$ri].label }
                }
            }
        }
        $snapshots = [ordered]@{
            available   = $true
            snapBytes   = [double]$snap
            volumeBytes = [double]$vol
            pct         = [double]$snap / ([double]$snap + [double]$vol) * 100
            topApp      = $topApp
            topAppPct   = $topPct
            topRetain   = $topRetain
        }
    }

    # Volumes no host is connected to (online, not a replication destination), and offline volumes.
    $idle = [ordered]@{ available = $false }
    if ($volumes.Count -and @($volumes | Where-Object -FilterScript { $null -ne (& $field $_ 'Connections') }).Count) {
        $unconnected = @($volumes | Where-Object -FilterScript {
                (Test-OnlineNonReplicaVolume -Volume $_) -and $null -ne (& $field $_ 'Connections') -and [int](& $field $_ 'Connections') -eq 0
            } | Sort-Object -Property { [double](& $field $_ 'UsedBytes') } -Descending)
        $used = 0.0; foreach ($v in $unconnected) { $used += [double](& $field $v 'UsedBytes') }
        $idle = [ordered]@{
            available = $true
            volumes   = $volumes.Count
            count     = $unconnected.Count
            online    = @($volumes | Where-Object -FilterScript { Test-OnlineNonReplicaVolume -Volume $_ }).Count
            usedBytes = $used
            top       = @($unconnected | Select-Object -First 3 | ForEach-Object -Process { [ordered]@{ name = [string](& $field $_ 'Name'); usedBytes = [double](& $field $_ 'UsedBytes') } })
            # (a replication destination's replicas are offline by design)
            offline   = @($volumes | Where-Object -FilterScript { (& $field $_ 'Online') -eq $false -and -not (Test-ReplicaVolume -Volume $_) }).Count
        }
    }

    # Drives, from the hardware scan: counts, rebuilds, the most-worn SSD (SMART 177, 100 = new) and drive problems.
    $drives = [ordered]@{ available = $false }
    $hw = & $field $Row 'Hardware'
    $disks = & $field $hw 'Disks'
    if ($null -ne $disks -and [int](& $field $disks 'Total') -gt 0) {
        $problems = @(@(& $field $hw 'Problems') | Where-Object -FilterScript { $null -ne $_ -and "$(& $field $_ 'Component')" -like 'Disk *' } |
            ForEach-Object -Process { '{0}: {1}' -f (& $field $_ 'Component'), (& $field $_ 'Text') })
        $drives = [ordered]@{
            available  = $true
            total      = [int](& $field $disks 'Total')
            inUse      = [int](& $field $disks 'InUse')
            spare      = [int](& $field $disks 'Spare')
            ssd        = [int](& $field $disks 'Ssd')
            rebuilding = [int](& $field $disks 'Rebuilding')
            minSsdLife = & $field $disks 'MinSsdLife'
            problems   = $problems
        }
    }

    # NimbleOS: a newer release the array offers (the newest; downloaded before available; withdrawn ones left
    # out), else the newest version on any monitored array; and whether the group's members differ.
    $firmware = [ordered]@{ available = $false }
    $mine = ConvertTo-SummaryVersion (& $field $Row 'Version')
    $software = @(@(& $field (& $field $Row 'Details') 'Software') | Where-Object -FilterScript { $null -ne $_ })
    $installed = @($software | Where-Object -FilterScript { (& $field $_ 'Name') -eq 'installed' }) | Select-Object -First 1
    if ($installed) {
        $iv = ConvertTo-SummaryVersion (& $field $installed 'Version')
        if ($null -ne $iv) { $mine = $iv } else { $installed = $null }
    }
    $offer = $null
    if ($installed) {
        $offer = @($software | Where-Object -FilterScript {
                (& $field $_ 'Name') -in 'downloaded', 'available' -and -not (& $field $_ 'Blacklist') -and
                $null -ne ($v = ConvertTo-SummaryVersion (& $field $_ 'Version')) -and $v -gt $mine
            } | Sort-Object -Property @{ Expression = { ConvertTo-SummaryVersion (& $field $_ 'Version') }; Descending = $true },
                @{ Expression = { (& $field $_ 'Name') -eq 'downloaded' }; Descending = $true }) | Select-Object -First 1
    }
    if ($null -ne $mine) {
        $others = @(foreach ($r in $script:snapshot.Rows) {
                if ($r.Name -eq $Name) { continue }
                $v = ConvertTo-SummaryVersion (Get-FieldValue -Object $r -Name 'Version')
                if ($null -ne $v) { $v }
            })
        $newest = @(@($others) + $mine | Sort-Object -Descending)[0]
        $members = @(@(& $field (& $field $Row 'Details') 'Members') | Where-Object -FilterScript { $null -ne $_ } |
            ForEach-Object -Process { "$(& $field $_ 'Version')" } | Where-Object -FilterScript { $_ } | Sort-Object -Unique)
        $firmware = [ordered]@{
            available    = $true
            version      = $(if ($installed) { [string](& $field $installed 'Version') } else { [string](& $field $Row 'Version') })
            source       = $(if ($installed) { 'array' } else { 'fleet' })    # where "newer" comes from
            offered      = $(if ($offer) { (ConvertTo-SummaryVersion (& $field $offer 'Version')).ToString() } else { $null })
            offeredState = $(if ($offer) { [string](& $field $offer 'Name') } else { $null })    # downloaded or available
            fleet        = $others.Count + 1
            newest       = $newest.ToString()
            behind       = $(if ($installed) { $null -ne $offer } else { $mine -lt $newest })
            onNewest     = @($others | Where-Object -FilterScript { $_ -eq $newest }).Count
            sameAsMine   = @($others | Where-Object -FilterScript { $_ -eq $mine }).Count
            mixedMembers = @(if ($members.Count -gt 1) { $members })
        }
    }

    [ordered]@{ provisioning = $provisioning; snapshots = $snapshots; idle = $idle; drives = $drives; firmware = $firmware }
}

# The sections an executive summary can leave out (-SummaryHide; the Sections list on the summary page and in
# Executive Summaries). Hiding one removes it from the page, the Word document, the PDF and the email, and from
# whatever else is derived from it (key findings, the fleet's needs attention list, status grid, tiles and month over
# month). The dashboard's own views are not affected.
$SummarySections = @(
    [ordered]@{ key = 'Capacity'; label = 'Capacity'; detail = 'Used and free space, growth and runway (summary and fleet charts), and the findings on thin provisioning, snapshot overhead and idle volumes' }
    [ordered]@{ key = 'Performance'; label = 'Performance'; detail = 'IOPS, throughput, latency, queue depth, spikes and controller CPU' }
    [ordered]@{ key = 'SpaceSavings'; label = 'Space savings'; detail = 'Data reduction: section 3, its tiles and charts' }
    [ordered]@{ key = 'Protection'; label = 'Data protection'; detail = 'Snapshots and replication: section 4, its charts, its findings, and the fleet grid column, attention items and unprotected-data trend' }
    [ordered]@{ key = 'SupportCases'; label = 'Support cases'; detail = 'Section 2, the tile, and the fleet count' }
    [ordered]@{ key = 'Recommendation'; label = 'Recommendation'; detail = 'The recommendation tile, the fleet Action column, and the InfoSight recommendation text' }
    [ordered]@{ key = 'KeyFindings'; label = 'Key findings'; detail = 'The list of findings under the tiles' }
    [ordered]@{ key = 'Appendix'; label = 'Appendix charts'; detail = 'The chart pages after each array summary' }
    [ordered]@{ key = 'MonthOverMonth'; label = 'Month over month'; detail = 'The fleet overview''s comparison with a month earlier' }
    [ordered]@{ key = 'NeedsAttention'; label = 'Needs attention'; detail = 'The fleet overview''s list of what to act on, and its tile' }
    [ordered]@{ key = 'NimbleOS'; label = 'NimbleOS versions'; detail = 'Versions in use, updates offered, and the findings about them' }
    [ordered]@{ key = 'Health'; label = 'Array health'; detail = 'Alarms, hardware and drive problems (findings, and the fleet grid column and attention items)' }
)

# A list of section keys (an array, or one comma-separated string) as the known keys in their canonical spelling,
# without repeats. -Strict throws on one it doesn't know (a parameter); otherwise it's ignored (a link).
function ConvertTo-SummaryHide {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()] [string[]]$Value, [switch]$Strict)
    $known = @($SummarySections | ForEach-Object -Process { $_.key })
    $out = [System.Collections.Generic.List[string]]::new()
    foreach ($word in @($Value | ForEach-Object -Process { $_ -split '[,;\s]+' } | Where-Object -FilterScript { $_ })) {
        $key = $known | Where-Object -FilterScript { $_ -eq $word } | Select-Object -First 1
        if ($null -eq $key) {
            if ($Strict) { throw "-SummaryHide: unknown section '$word'. Use $($known -join ', ')." }
            continue
        }
        if (-not $out.Contains($key)) { $out.Add($key) }
    }
    , $out.ToArray()
}

$SummaryHideDefault = ConvertTo-SummaryHide -Value $SummaryHide -Strict
if ($SummaryHideDefault.Count) { Write-DashboardLog -Message "Executive summaries leave out: $($SummaryHideDefault -join ', ')." }

# The sections to hide for a request: the one it names (hide=Protection,Health; an empty hide= shows everything), else
# the -SummaryHide default.
function Resolve-SummaryHide {
    [CmdletBinding()]
    [OutputType([string[]])]
    # Untyped: a [string] parameter would turn a missing hide into an empty one (everything shown).
    param([AllowNull()] $Query)
    if ($null -eq $Query) { return , $script:SummaryHideDefault }
    ConvertTo-SummaryHide -Value ([string]$Query)
}

# Everything an array's executive summary shows, as one ordered dictionary (the /api/summary JSON, and the input to
# the Word document and the email). $null when the array isn't in the inventory.
function Get-ExecutiveSummary {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Name,
        # Sections to leave out (ConvertTo-SummaryHide); the -SummaryHide default when not given.
        [string[]]$Hide
    )
    $Hide = if ($PSBoundParameters.ContainsKey('Hide')) { ConvertTo-SummaryHide -Value $Hide } else { $script:SummaryHideDefault }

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
        # The days of history the growth rests on (up to -ForecastDays), not the most it could.
        windowDays    = if ($forecast -and $forecast.WindowDays -ge 1) { [int][math]::Min($ForecastDays, [math]::Round($forecast.WindowDays)) } else { $ForecastDays }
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
    # Replication: the fleet's judged protection for this array (stale too when the array wasn't read last time).
    $fleetProtection = Get-FleetProtection
    $arrayStale = $null -ne $row -and $row.Status -ne 'Up'
    $protection = Get-SummaryProtection -Name $item.Name -VolumeLevel (Get-SummaryVolumeReplication -Name $item.Name -Fleet $fleetProtection -VolumeProtection (Get-VolumeProtection) -Stale:$arrayStale)
    $protection.replication = Get-SummaryReplication -Name $item.Name -Fleet $fleetProtection -Stale:$arrayStale -NothingToProtect:($null -ne (Get-SummaryNothingToProtect -Protection $protection))
    $estate     = Get-SummaryEstate -Name $item.Name -Row $row -GroupDetails $groupDet -Savings $savings -Protection $protection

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
    # The upgrade tile: what to do (headline), whether it's a hardware or software upgrade (label) and why (detail).
    # A recommendation typed in from InfoSight is classified by its wording; without one, adding capacity is worked
    # out from capacity, and updating NimbleOS from the version being behind the newest one in the fleet.
    $fw = $estate.firmware
    $softwareDue = $fw.available -and ($fw.behind -or $fw.mixedMembers.Count)
    $labelOf = {
        param([bool]$Hardware, [bool]$Software)
        if ($Hardware -and $Software) { 'Hardware and software upgrades recommended' }
        elseif ($Software) { 'Software upgrade recommended' }
        elseif ($Hardware) { 'Hardware upgrade recommended' }
        else { 'Hardware or software upgrade' }    # under "None needed"
    }
    $recommendation = if ($notes.recommendation) {
        $none = $notes.recommendation -match '^\s*(none|no\b|n/a)'
        $isSoftware = -not $none -and $advice -match 'nimbleos|firmware|software|release|\bos\b|patch'
        $isHardware = -not $none -and $advice -match 'capacity|drive|disk|shelf|expan|bank|controller|cpu|cache|hardware|memory|ssd|flash'
        if (-not $none -and -not $isSoftware -and -not $isHardware) { $isHardware = $true }    # unclear wording: an upgrade of the array
        [ordered]@{
            headline = $notes.recommendation
            label    = & $labelOf $isHardware $isSoftware
            detail   = $notes.recommendationDetail
            derived  = $false
            kind     = if ($isHardware -and $isSoftware) { 'both' } elseif ($isSoftware) { 'software' } elseif ($isHardware) { 'hardware' } else { 'none' }
        }
    }
    elseif ($capacityConcern -or $softwareDue) {
        $why = @()
        if ($capacityConcern) {
            $why += if ($null -ne $capacity.daysToFull -and $capacity.daysToFull -gt 0) { 'full in about {0} days at the current rate' -f [math]::Round($capacity.daysToFull) }
                    else { '{0}% free' -f [math]::Round([double]$capacity.freePct, 1) }
        }
        if ($softwareDue) {
            $why += if ($fw.mixedMembers.Count) { 'group members run different NimbleOS versions' }
                    elseif ($fw.source -eq 'array') { 'NimbleOS {0} → {1} ({2})' -f (ConvertTo-SummaryVersion $fw.version), $fw.offered, $fw.offeredState }
                    else { 'NimbleOS {0} → {1} (newest in the fleet)' -f (ConvertTo-SummaryVersion $fw.version), $fw.newest }
        }
        $detail = if ($notes.recommendationDetail) { $notes.recommendationDetail } else { $t = $why -join '; '; $t.Substring(0, 1).ToUpper() + $t.Substring(1) }
        [ordered]@{
            headline = if ($capacityConcern -and $softwareDue) { 'Add capacity, update NimbleOS' } elseif ($capacityConcern) { 'Add capacity' } else { 'Update NimbleOS' }
            label    = & $labelOf $capacityConcern $softwareDue
            detail   = $detail
            derived  = $true
            kind     = if ($capacityConcern -and $softwareDue) { 'both' } elseif ($capacityConcern) { 'hardware' } else { 'software' }
        }
    }
    else {
        $ok = if ($fw.available -and ($fw.source -eq 'array' -or $fw.fleet -gt 1)) { 'Capacity, performance and NimbleOS are fine' } else { 'Capacity and performance are fine' }
        [ordered]@{ headline = 'None needed'; label = & $labelOf $false $false; detail = $(if ($notes.recommendationDetail) { $notes.recommendationDetail } else { $ok }); derived = $true; kind = 'none' }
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
        hide           = $Hide
        capacity       = $capacity
        savings        = $savings
        performance    = $perf
        protection     = $protection
        estate         = $estate
        alarms         = [ordered]@{ count = $alarms.Count; critical = @($alarms | Where-Object -FilterScript { $_.Severity -eq 'critical' }).Count }
        hardware       = @($hwProblems | ForEach-Object -Process { '{0}: {1}' -f (Get-FieldValue -Object $_ -Name 'Component'), (Get-FieldValue -Object $_ -Name 'Text') })
        notes          = $notes
        support        = $support
        recommendation = $recommendation
        concerns       = [ordered]@{ capacity = $capacityConcern; performance = $perfConcern }
    }
    $summary['findings']        = @(Get-SummaryFinding -Summary $summary)
    $summary['protectionNotes'] = @(if ('Protection' -notin $Hide) { Get-SummaryProtectionNote -Summary $summary })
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

# The volumes with no snapshot schedule, from a share row (All data): "21 volumes", or "21 of 22 volumes" when some
# volume has a schedule, so a share that rounds to 100% (the protected one holds almost or exactly no data) still reads true.
function Format-SummaryUnprotectedVolumes {
    param($Row)
    $n = [int](Get-FieldValue -Object $Row -Name 'unprotectedVolumes'); $of = [int](Get-FieldValue -Object $Row -Name 'volumes')
    if ($of -gt $n) { '{0} of {1} volumes' -f $n, $of } else { '{0} volume{1}' -f $n, $(if ($n -ne 1) { 's' } else { '' }) }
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
    # What the summary leaves out (-SummaryHide) has no finding either.
    $hide = @($s.hide)
    $show = { param([string]$Section) $Section -notin $hide }

    # Efficiency
    if ((& $show 'SpaceSavings') -and $sv.available -and $null -ne $sv.ratio) {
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

    # Capacity and performance (one finding; with one of them left out, about the other)
    $showCap = & $show 'Capacity'; $showPerf = & $show 'Performance'
    if ($null -ne $cap.usedPct -and ($showCap -or $showPerf)) {
        $lead = if ($showCap -and $showPerf) {
            switch ('{0}{1}' -f [int]$s.concerns.capacity, [int]$s.concerns.performance) {
                '10' { 'Capacity is the constraint, not performance.' }
                '11' { 'Capacity and performance both need attention.' }
                '01' { 'Performance needs attention; capacity is fine.' }
                default { 'Capacity and performance are healthy.' }
            }
        }
        elseif ($showCap) { if ($s.concerns.capacity) { 'Capacity needs attention.' } else { 'Capacity is healthy.' } }
        else { if ($s.concerns.performance) { 'Performance needs attention.' } else { 'Performance is healthy.' } }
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
        $perfBits = @()
        if ($showPerf -and $null -ne $perf.avgLatencyUs) {
            $perfBits += 'average latency on {0} over the {1} is {2} at {3} IOPS' -f $perf.window, (Format-SummaryPeriod $perf.days),
                (Format-SummaryLatency $perf.avgLatencyUs), (Format-SummaryNumber -Value $perf.avgIops)
        }
        if ($showPerf -and $null -ne $notes.cpuPercent) { $perfBits += 'controller CPU sits at about {0}%' -f [math]::Round($notes.cpuPercent) }
        if ($showCap) {
            $text = '{0} is about {1}% full {2}' -f $s.group, [math]::Round($cap.usedPct), $trend
            if ($perfBits.Count) { $text += ', while ' + (Join-SummaryList $perfBits) }
            $text += '.'
        }
        elseif ($perfBits.Count) { $t = Join-SummaryList $perfBits; $text = $t.Substring(0, 1).ToUpper() + $t.Substring(1) + '.' }
        else { $text = '' }
        if ($showPerf -and $perf.spikes -gt 0) {
            $text += ' {0} performance spike{1} recorded in the {2}.' -f $perf.spikes, $(if ($perf.spikes -ne 1) { 's were' } else { ' was' }), (Format-SummaryPeriod $perf.spikeDays)
        }
        if ((& $show 'Recommendation') -and -not $s.recommendation.derived) {
            $advice = $s.recommendation.headline
            if ($s.recommendation.detail) { $advice += " ($($s.recommendation.detail))" }
            $text += " InfoSight recommends: $advice."
        }
        [ordered]@{ lead = $lead; text = $text.TrimStart() }
    }

    $est = $s.estate

    # Thin provisioning
    $tp = $est.provisioning
    if ((& $show 'Capacity') -and $tp.available) {
        $x = { param($v) '{0}x' -f (Format-SummaryNumber -Value $v -Decimals 1) }
        $text = 'Volumes are provisioned at {0} on {1} of capacity' -f (Format-SummarySize -Bytes $tp.provisionedBytes -Short), (Format-SummarySize -Bytes $tp.capacityBytes -Short)
        if ($tp.overcommit -le 1) {
            $lead = 'Volumes are not overcommitted.'
            $text += ' ({0}%), so they fit even if filled.' -f [math]::Round($tp.overcommit * 100)
        }
        else {
            $text += ', {0} the physical space.' -f (& $x $tp.overcommit)
            if ($null -eq $tp.effective) { $lead = 'Thin provisioning is overcommitted.' }
            elseif ($tp.effective -le 1) {
                $lead = 'Thin provisioning is overcommitted, but within data reduction.'
                $text += ' At the current {0} data reduction they would still fit if filled.' -f (& $x $tp.reductionRatio)
            }
            else {
                $lead = if ($tp.effective -ge 2) { 'Thin provisioning is heavily overcommitted.' } else { 'Thin provisioning is overcommitted.' }
                $text += ' Even at the current {0} data reduction, filling them would need about {1} the capacity, so watch growth closely.' -f (& $x $tp.reductionRatio), (& $x $tp.effective)
            }
        }
        [ordered]@{ lead = $lead; text = $text }
    }

    # Snapshot overhead
    $sn = $est.snapshots
    if ((& $show 'Capacity') -and $sn.available) {
        $lead = if ($sn.pct -ge 40) { 'Snapshots use a large share of capacity.' } elseif ($sn.pct -ge 15) { 'Snapshots use a moderate share of capacity.' } else { 'Snapshot overhead is low.' }
        # Both are after compression but before deduplication, so together they can exceed the used capacity.
        $text = 'Snapshots are {0} of the data the array stores: {1} of snapshot data against {2} of volume data (after compression, before deduplication).' -f
            (Format-SummaryShare $sn.pct), (Format-SummarySize -Bytes $sn.snapBytes -Short), (Format-SummarySize -Bytes $sn.volumeBytes -Short)
        # Which application holds them says something only when snapshots are a real share: 99% of next to nothing isn't a finding.
        if ($sn.topApp -and $sn.topAppPct -ge 40 -and $sn.pct -ge 2) {
            $text += ' {0} holds {1} of the snapshot data{2}.' -f $sn.topApp, $(if ($sn.topAppPct -ge 99.5) { 'all' } else { 'about {0}%' -f [math]::Round($sn.topAppPct) }), $(if ($sn.topRetain) { ", mostly kept for $($sn.topRetain)" } else { '' })
            if ($sn.pct -ge 15) { $text += ' Shorter retention there would free the most space.' }
        }
        [ordered]@{ lead = $lead; text = $text }
    }

    # Protection
    if ((& $show 'Protection') -and $prot.available) {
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
            # Complete only when nothing is unprotected; otherwise nearly, and with the real lowest share (an application can be below the fleet's).
            $lowest = [double](($prot.apps | ForEach-Object -Process { 100 - [double]$_.unprotected } | Measure-Object -Minimum).Minimum)
            if ($all.unprotected -le 0) {
                [ordered]@{ lead = 'Snapshot coverage is complete.'; text = 'Every application has all of its data on a snapshot schedule.' }
            }
            else {
                [ordered]@{
                    lead = 'Snapshot coverage is nearly complete.'
                    text = '{0} of all data is on a snapshot schedule; the application with the least has {1} of its data covered.' -f (Format-SummaryCoverage (100 - [double]$all.unprotected)), (Format-SummaryCoverage $lowest)
                }
            }
        }
        if ($all.replicated -ge 1) {
            [ordered]@{
                lead = 'About {0}% of data is replicated.' -f [math]::Round($all.replicated)
                text = if ($prot.partners.Count) { 'Replication partner{0}: {1}.' -f $(if ($prot.partners.Count -ne 1) { 's' } else { '' }), (Join-SummaryList $prot.partners) } else { '' }
            }
        }
    }
    elseif ((& $show 'Protection') -and $prot.reason) {
        $lead = if ($null -ne (Get-FieldValue -Object $prot -Name 'excluded')) { 'No data of its own to protect.' } else { 'Data protection not available.' }
        [ordered]@{ lead = $lead; text = $prot.reason }
    }

    # Volumes no host is connected to
    $idle = $est.idle
    if ((& $show 'Capacity') -and $idle.available -and ($idle.count -gt 0 -or $idle.offline -gt 0)) {
        if ($idle.count -gt 0) {
            $names = @($idle.top | ForEach-Object -Process { '{0} ({1})' -f $_.name, (Format-SummarySize -Bytes $_.usedBytes -Short) })
            if ($idle.count -eq 1) {
                $lead = '1 volume has no host connections.'
                $text = '{0} holds {1}. Reclaim it, or confirm it is meant to be idle (staged or kept for recovery).' -f $idle.top[0].name, (Format-SummarySize -Bytes $idle.usedBytes -Short)
            }
            else {
                $lead = '{0} volumes have no host connections.' -f $idle.count
                $text = 'Together they hold {0}{1}. Reclaim them, or confirm they are meant to be idle (staged or kept for recovery).' -f
                    (Format-SummarySize -Bytes $idle.usedBytes -Short), $(if ($idle.count -gt $names.Count) { '; the largest are ' + (Join-SummaryList $names) } else { ': ' + (Join-SummaryList $names) })
            }
            if ($idle.offline) { $text += ' {0} volume{1} offline.' -f $idle.offline, $(if ($idle.offline -ne 1) { 's are' } else { ' is' }) }
        }
        else {
            $lead = '{0} volume{1} offline.' -f $idle.offline, $(if ($idle.offline -ne 1) { 's are' } else { ' is' })
            $text = if ($idle.online -eq 1) { 'The 1 online volume is connected to a host.' } elseif ($idle.online) { 'All {0} online volumes are connected to a host.' -f $idle.online } else { 'No volume of its own is online: any others are replicas.' }
        }
        [ordered]@{ lead = $lead; text = $text }
    }

    # Drives
    $dr = $est.drives
    if ((& $show 'Health') -and $dr.available) {
        $wear = if ($null -ne $dr.minSsdLife) { 'the most-worn SSD reports a wear level of {0} (100 = new)' -f $dr.minSsdLife } else { '' }
        if ($dr.rebuilding -gt 0 -or $dr.problems.Count -gt 0) {
            $bits = @()
            if ($dr.rebuilding) { $bits += '{0} drive{1} rebuilding' -f $dr.rebuilding, $(if ($dr.rebuilding -ne 1) { 's are' } else { ' is' }) }
            $other = @($dr.problems | Where-Object -FilterScript { $_ -notmatch ': RAID ' })
            if ($other.Count) { $bits += ($other | Select-Object -First 3) -join '; ' }
            [ordered]@{ lead = 'Drives need attention.'; text = (Join-SummaryList $bits) + '.' + $(if ($wear) { " Also, $wear." } else { '' }) }
        }
        else {
            [ordered]@{ lead = 'Drives are healthy.'; text = '{0} drives in use{1}, none rebuilding{2}.' -f $dr.inUse, $(if ($dr.spare) { " and $($dr.spare) spare" } else { '' }), $(if ($wear) { "; $wear" } else { '' }) }
        }
    }

    # NimbleOS version
    $fw = $est.firmware
    if ((& $show 'NimbleOS') -and $fw.available -and ($fw.source -eq 'array' -or $fw.fleet -gt 1 -or $fw.mixedMembers.Count)) {
        $mine = (ConvertTo-SummaryVersion $fw.version).ToString()
        if ($fw.mixedMembers.Count) {
            [ordered]@{ lead = 'Group members run different NimbleOS versions.'; text = '{0}. Finish the upgrade so every member runs the same release.' -f (Join-SummaryList $fw.mixedMembers) }
        }
        elseif ($fw.source -eq 'array' -and $fw.behind) {
            [ordered]@{
                lead = 'A newer NimbleOS release is available.'
                text = 'This array runs {0}; {1} is {2}. Review the release notes on HPE InfoSight before upgrading.' -f $mine, $fw.offered,
                    $(if ($fw.offeredState -eq 'downloaded') { 'downloaded to the array and ready to install' } else { 'available from HPE' })
            }
        }
        elseif ($fw.source -eq 'array') {
            [ordered]@{ lead = 'NimbleOS is up to date.'; text = 'This array runs {0}; its software update list offers no newer release.' -f $mine }
        }
        elseif ($fw.behind) {
            [ordered]@{
                lead = 'NimbleOS is behind the rest of the fleet.'
                text = 'This array runs {0}; {1} other monitored array{2} {3}. Check HPE InfoSight for the recommended release.' -f $mine, $fw.onNewest, $(if ($fw.onNewest -ne 1) { 's run' } else { ' runs' }), $fw.newest
            }
        }
        else {
            [ordered]@{
                lead = 'NimbleOS matches the newest release in the fleet.'
                text = 'This array runs {0}, the newest version on the {1} monitored arrays. HPE InfoSight shows whether a newer recommended release exists.' -f $mine, $fw.fleet
            }
        }
    }

    # Array health
    # (drive problems are in the drive finding when there is one)
    $hardware = @(if ($dr.available) { $s.hardware | Where-Object -FilterScript { $_ -notlike 'Disk *' } } else { $s.hardware })
    if ((& $show 'Health') -and ($s.alarms.count -gt 0 -or $hardware.Count -gt 0)) {
        $bits = @()
        if ($s.alarms.count) { $bits += '{0} unacknowledged alarm{1}{2}' -f $s.alarms.count, $(if ($s.alarms.count -ne 1) { 's' } else { '' }), $(if ($s.alarms.critical) { " ($($s.alarms.critical) critical)" } else { '' }) }
        if ($hardware.Count) { $bits += '{0} hardware problem{1} ({2})' -f $hardware.Count, $(if ($hardware.Count -ne 1) { 's' } else { '' }), (($hardware | Select-Object -First 3) -join '; ') }
        [ordered]@{ lead = 'The array reports open issues.'; text = (Join-SummaryList $bits) + '.' }
    }

    # Support cases (typed in); none is left to section 2 rather than repeated here.
    $support = $s.support
    if ((& $show 'SupportCases') -and $support.cases -gt 0) {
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
        $coveredText = Format-SummaryCoverage (100 - [double]$all.unprotected)
        $text = if ($all.unprotected -ge 50) { 'Only {0} of all data has a snapshot schedule; its snapshots are mostly every {1}.' -f $coveredText, $prot.freqColumns[$fi].label }
                else { 'Snapshots every {0} are the norm.' -f $prot.freqColumns[$fi].label }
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
        $text = if ($all.unprotected -ge 50) { 'Of the {0} of all data with a snapshot schedule, {1} is the most common retention.' -f (Format-SummaryCoverage (100 - [double]$all.unprotected)), $usual }
                else { '{0} is the standard for {1}.' -f $usual, $(if ($exceptions.Count -eq 0) { 'every application' } elseif ($standard -ge $apps.Count - 1) { 'nearly every application' } else { 'most data' }) }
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

    $text = if ($all.unprotected -le 0) { 'None. All data has a snapshot schedule.' }
            elseif ($all.unprotected -le 3) { 'This is negligible, at {0} of all data.' -f (Format-SummaryShare $all.unprotected) }
            else {
                $worst = $apps | Sort-Object -Property @{ Expression = { $_.unprotected * [math]::Max($_.sharePct, 0.01) }; Descending = $true } | Select-Object -First 1
                $t = '{0} of all data ({1}) has no snapshot schedule; the most is in {2}.' -f (Format-SummaryShare $all.unprotected), (Format-SummaryUnprotectedVolumes $all), $worst.name
                if ($all.unprotected -ge 100 -and [int]$all.volumes -gt [int]$all.unprotectedVolumes) {
                    $left = [int]$all.volumes - [int]$all.unprotectedVolumes
                    $t += if ($left -eq 1) { ' The other volume has a schedule but holds no data.' } else { " The other $left volumes have a schedule but hold no data." }
                }
                $t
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
        schedule   = Get-SummaryScheduleStatus
        # The sections that can be left out, and the server's default (-SummaryHide).
        sections   = $SummarySections
        hide       = $script:SummaryHideDefault
    }
}

# The address the browser loads summary pages from: this server, on the name it listens on. -Fleet: the fleet
# summary with every array's summary after it (one document).
function Get-SummaryPageUrl {
    param([string]$Name, [switch]$Fleet, [string[]]$Hide)
    $hostName = if ($ListenAddress -in '+', '*', '0.0.0.0', '') { 'localhost' } else { $ListenAddress }
    # hide= always says which sections to leave out (empty: none), so the page never falls back to a browser's choice.
    $hideQuery = '&hide=' + (@($Hide) -join ',')
    # keep=1: the server's own load (PDF or email), which must see the notes as entered and never resets them.
    if ($Fleet) { return 'http://{0}:{1}/summary.html?fleet=1&all=1{2}&keep=1' -f $hostName, $Port, $hideQuery }
    'http://{0}:{1}/summary.html?array={2}{3}&keep=1' -f $hostName, $Port, [uri]::EscapeDataString($Name), $hideQuery
}

# Starts a headless browser printing one summary page (an array's, or with -Fleet the fleet's) to a PDF file;
# returns the process.
function Invoke-SummaryPdf {
    param([string]$Name, [string]$Path, [string]$ProfileDir, [switch]$Fleet, [string[]]$Hide)
    $info = [System.Diagnostics.ProcessStartInfo]::new($script:summaryBrowser)
    foreach ($arg in @(
            '--headless=new', '--disable-gpu', '--no-first-run', '--no-default-browser-check', '--disable-extensions',
            '--no-proxy-server', "--user-data-dir=$ProfileDir",
            # It only loads this server's own page; the sandbox can't start under a service account or root.
            '--no-sandbox',
            # Wait for the page's data to load and draw before printing; no browser header or footer.
            '--virtual-time-budget=20000', '--run-all-compositor-stages-before-draw',
            '--no-pdf-header-footer', '--print-to-pdf-no-header', "--print-to-pdf=$Path",
            (Get-SummaryPageUrl -Name $Name -Fleet:$Fleet -Hide $Hide))) { $info.ArgumentList.Add($arg) }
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
# background); with -Fleet, one document instead: the fleet summary, then every array's summary. Throws when it
# can't start (email not set up, PDF unavailable, a send already in progress, bad recipients, no arrays).
function Send-SummaryEmail {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [string[]]$Names,
        [string]$To,
        [ValidateSet('docx', 'pdf')] [string]$Format = 'docx',
        [string]$Scheduled,    # the month ("2026-12") when this is the monthly email
        [switch]$Fleet,
        # Sections to leave out (ConvertTo-SummaryHide); the -SummaryHide default when not given.
        [string[]]$Hide
    )
    $Hide = if ($PSBoundParameters.ContainsKey('Hide')) { ConvertTo-SummaryHide -Value $Hide } else { $script:SummaryHideDefault }

    $n = $script:notify
    if ($null -eq $n) { throw (Get-SummaryMailStatus).why }
    if ($Format -eq 'pdf' -and -not $script:summaryBrowser) { throw (Get-SummaryMailStatus).pdfWhy }
    if ($null -ne $script:summaryMail.Pending) { throw 'Summaries are already being emailed; try again when that finishes.' }
    $recipients = @(if ($To) { $To -split '[,;\s]+' | Where-Object -FilterScript { $_ } } else { $n.Recipients })
    if ($recipients.Count -eq 0) { throw 'No recipients.' }
    foreach ($address in $recipients) {
        try { [void][System.Net.Mail.MailAddress]::new($address) } catch { throw "'$address' is not a valid email address." }
    }
    $summaries = @(foreach ($name in $Names) { $s = Get-ExecutiveSummary -Name $name -Hide $Hide; if ($null -ne $s) { $s } })
    if ($summaries.Count -eq 0) { throw 'None of those arrays are in the dashboard.' }
    if ($Fleet) { $summaries = @($summaries | Sort-Object -Property { $_.group }) }
    if (-not $PSCmdlet.ShouldProcess(($recipients -join ', '), $(if ($Fleet) { 'Email the fleet executive summary' } else { "Email $($summaries.Count) executive summaries" }))) { return }

    $pending = [pscustomobject]@{
        Format = $Format; Summaries = $summaries; Arrays = @($summaries.group); To = $recipients; Started = Get-Date
        Files = $null; Folder = $null; Task = $null; Client = $null; Message = $null; Scheduled = $Scheduled
        Fleet = $(if ($Fleet) { Get-FleetExecutiveSummary -Summaries $summaries -Hide $Hide } else { $null })
    }
    if ($Format -eq 'pdf') {
        $pending.Folder = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('hpe-summary-' + [guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $pending.Folder -Force)
        try {
            $i = 0
            $pending.Files = if ($Fleet) {
                $path = Join-Path -Path $pending.Folder -ChildPath 'fleet.pdf'
                @([pscustomobject]@{ Summary = $null; Path = $path; Process = Invoke-SummaryPdf -Fleet -Hide $Hide -Path $path -ProfileDir (Join-Path -Path $pending.Folder -ChildPath 'profile') })
            }
            else { @(foreach ($s in $summaries) {
                    $i++
                    $path = Join-Path -Path $pending.Folder -ChildPath "summary$i.pdf"
                    [pscustomobject]@{
                        Summary = $s; Path = $path
                        Process = Invoke-SummaryPdf -Name $s.array -Hide $Hide -Path $path -ProfileDir (Join-Path -Path $pending.Folder -ChildPath "profile$i")
                    }
                }) }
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
    Write-DashboardLog -Message ('Emailing {0}executive summaries ({1}) for {2} to {3}.' -f $(if ($Fleet) { 'the fleet ' } else { '' }), $Format.ToUpperInvariant(), ($pending.Arrays -join ', '), ($recipients -join ', '))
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
    $fleet = $Pending.Fleet
    # What the summaries leave out (-SummaryHide) is left out of the email body too.
    $hide = @($summaries[0].hide)
    [void]$html.Append('<div style="font-family:Segoe UI,Arial,sans-serif;font-size:14px;color:#1f2933">')
    if ($fleet) {
        $intro = 'The fleet executive summary for {0} array{1} is attached as one {2} document: the fleet overview, then each array''s summary.' -f $summaries.Count, $(if ($summaries.Count -ne 1) { 's' } else { '' }), $what
        [void]$html.Append(('<p style="margin:0 0 12px">{0}</p>' -f (& $enc $intro)))
        [void]$text.AppendLine($intro).AppendLine()
        # What needs attention, as on the summary's first page.
        $items = if ('NeedsAttention' -in $hide) { @() } else { @($fleet.attention.items) }
        $head = if ('NeedsAttention' -in $hide) { $null } elseif ($items.Count) { 'Needs attention: {0} to act on now, {1} to plan' -f $fleet.attention.now, $fleet.attention.plan } else { 'Nothing needs attention.' }
        if ($head) {
            [void]$html.Append(('<p style="margin:0 0 6px"><b>{0}</b></p>' -f (& $enc $head)))
            [void]$text.AppendLine($head)
        }
        if ($items.Count) {
            [void]$html.Append('<ul style="margin:0;padding-left:20px">')
            foreach ($a in $items) {
                $who = @($a.arrays | ForEach-Object -Process { $_.group }) -join ', '
                $dot = if ($a.level -eq 'crit') { '#c0392b' } else { '#d68910' }
                [void]$html.Append(('<li style="margin-bottom:3px"><span style="color:{0}">&#9679;</span> <b>{1}</b>: {2} &rarr; {3}</li>' -f $dot, (& $enc $who), (& $enc $a.issue), (& $enc $a.action)))
                [void]$text.AppendLine(('  {0} {1}: {2} -> {3}' -f $(if ($a.level -eq 'crit') { '[now]' } else { '[plan]' }), $who, $a.issue, $a.action))
            }
            [void]$html.Append('</ul>')
        }
        # A gap before the table. Outlook ignores a list's margins, so an empty block of fixed height makes it.
        [void]$html.Append('<div style="height:14px;line-height:14px;font-size:14px">&nbsp;</div>')
        [void]$text.AppendLine()
    }
    else {
        [void]$html.Append(('<p style="margin:0 0 12px">Executive summaries for {0} array{1} are attached as {2} documents.</p>' -f $summaries.Count, $(if ($summaries.Count -ne 1) { 's' } else { '' }), $what))
        [void]$text.AppendLine("Executive summaries for $($summaries.Count) array(s) are attached as $what documents.").AppendLine()
    }
    # The table's columns: the array, then what isn't left out.
    $columns = @(
        if ('Capacity' -notin $hide) { 'Used' }
        if ('SpaceSavings' -notin $hide) { 'Data reduction' }
        if ('Recommendation' -notin $hide) { 'Recommendation' }
        if ('Protection' -notin $hide) { 'Protection' }
    )
    [void]$html.Append('<table cellpadding="6" cellspacing="0" style="border-collapse:collapse;font-size:13px">')
    [void]$html.Append(('<tr style="background:#1f2933;color:#fff;text-align:left"><th>Array</th>{0}</tr>' -f (($columns | ForEach-Object -Process { "<th>$_</th>" }) -join '')))
    $message = [System.Net.Mail.MailMessage]::new()
    try {
        if ($fleet) {
            if ($Pending.Format -eq 'pdf') {
                $bytes = [System.IO.File]::ReadAllBytes($Pending.Files[0].Path)
                $type  = 'application/pdf'
            }
            else {
                $bytes = New-FleetSummaryDocx -Fleet $fleet -Summaries $summaries
                $type  = 'application/vnd.openxmlformats-officedocument.wordprocessingml.document'
            }
            $message.Attachments.Add([System.Net.Mail.Attachment]::new([System.IO.MemoryStream]::new($bytes), (Get-FleetFileName -Extension $Pending.Format), $type))
        }
        for ($i = 0; $i -lt $summaries.Count; $i++) {
            $s = $summaries[$i]
            $used = if ($null -ne $s.capacity.usedPct) { '{0}%' -f [math]::Round($s.capacity.usedPct) } else { '—' }
            $dr   = if ($s.savings.available -and $s.savings.ratio) { '{0}x' -f (Format-SummaryNumber -Value $s.savings.ratio -Decimals 2) } else { '—' }
            $rec  = $s.recommendation.headline + $(if ($s.recommendation.detail) { " ($($s.recommendation.detail))" } else { '' })
            # Protection as the fleet grid gives it: the worse of unprotected data and the worst volume collection.
            $prot = if ('Protection' -notin $hide) { (Get-FleetProtectionStatus -Summary $s).text }
            $values = [ordered]@{ 'Used' = $used; 'Data reduction' = $dr; 'Recommendation' = $rec; 'Protection' = $prot }
            [void]$html.Append(('<tr style="border-top:1px solid #d5dbe1"><td><b>{0}</b></td>{1}</tr>' -f
                (& $enc $s.group), (($columns | ForEach-Object -Process { '<td>{0}</td>' -f (& $enc $values[$_]) }) -join '')))
            [void]$text.AppendLine(($s.group + $(if ($columns.Count) { ': ' + (($columns | ForEach-Object -Process { '{0} {1}' -f $_.ToLowerInvariant(), $values[$_] }) -join ', ') } else { '' })))
            if ($fleet) { continue }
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
        $message.Subject = if ($fleet) { "[HPE arrays] Fleet executive summary - $($summaries.Count) arrays" } elseif ($summaries.Count -eq 1) { "[HPE arrays] Executive summary - $($summaries[0].group)" } else { "[HPE arrays] Executive summaries - $($summaries.Count) arrays" }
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
            if ($missing.Count) {
                $which = @($missing | ForEach-Object -Process { if ($_.Summary) { $_.Summary.group } else { 'the fleet summary' } }) -join ', '
                $failure = "The browser wrote no PDF for $which (exit code $($missing[0].Process.ExitCode))"
            }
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
    $what = if ($p.Fleet) { 'the fleet summary ({0} arrays) as {1} to {2}' -f $p.Arrays.Count, $(if ($p.Format -eq 'pdf') { 'PDF' } else { 'Word' }), ($p.To -join ', ') }
    else { '{0} summar{1} as {2} ({3}) to {4}' -f $p.Arrays.Count, $(if ($p.Arrays.Count -ne 1) { 'ies' } else { 'y' }), $(if ($p.Format -eq 'pdf') { 'PDF' } else { 'Word' }), ($p.Arrays -join ', '), ($p.To -join ', ') }
    $script:summaryMail.Last = [ordered]@{ at = (Get-Date).ToString('o'); ok = -not $failure; text = if ($failure) { "Could not email $what`: $failure" } else { "Emailed $what." } }
    if ($failure) { Write-DashboardLog -Level Warning -Message $script:summaryMail.Last.text } else { Write-DashboardLog -Message $script:summaryMail.Last.text }
    if ($p.Scheduled) {
        # The monthly email: done for the month once sent; tried again in 30 minutes when it failed.
        if ($failure) { $script:summarySchedule.NextTry = (Get-Date).AddMinutes(30) }
        else { $script:summarySchedule.LastMonth = $p.Scheduled; Save-SummaryNotesFile }
    }
    if ($null -ne $p.Message) { try { $p.Message.Dispose() } catch { Write-Verbose "Disposing a summary email failed: $($_.Exception.Message)" } }
    if ($null -ne $p.Client) { try { $p.Client.Dispose() } catch { Write-Verbose "Disposing the SMTP client failed: $($_.Exception.Message)" } }
    Close-SummaryMailWork -Pending $p
    $script:summaryMail.Pending = $null
}

# ----- Monthly email ----------------------------------------------------------------------------------------------
# With -SummaryEmailDay set, the fleet summary (with every array's summary after it, one document) is emailed once a
# month: on that day at -SummaryEmailTime (this server's clock), as -SummaryEmailFormat (Word when no browser can print PDFs), to -SummaryMailTo or else -MailTo.
# If the dashboard isn't running then, it goes out when it next is, up to 3 days late; after that the month is
# skipped rather than sent long after anyone expects it. It waits for the first collection after a start, so the
# summaries aren't built from the saved cache alone, and for any email already being sent. A failed send is tried
# again every 30 minutes within those 3 days. The month sent is kept in -SummaryNotesFile, so a restart doesn't
# send it twice.

if ($SummaryEmailDay -and $null -eq $notify) {
    throw 'The monthly summary email (-SummaryEmailDay) needs email set up: -SmtpServer and -MailTo.'
}
$SummaryScheduleTime = [timespan]::ParseExact($SummaryEmailTime, [string[]]@('h\:mm', 'hh\:mm'), [cultureinfo]::InvariantCulture)
$SummaryScheduleTo   = @($SummaryMailTo | ForEach-Object -Process { $_ -split '[,;]' } | ForEach-Object -Process { $_.Trim() } | Where-Object -FilterScript { $_ })
foreach ($address in $SummaryScheduleTo) {
    try { [void][System.Net.Mail.MailAddress]::new($address) } catch { throw "-SummaryMailTo: '$address' is not a valid email address." }
}
if ($SummaryEmailDay) {
    Write-DashboardLog -Message ('The fleet executive summary is emailed monthly on day {0} at {1} to {2}.' -f $SummaryEmailDay, $SummaryEmailTime,
        $(if ($SummaryScheduleTo.Count) { $SummaryScheduleTo -join ', ' } else { $notify.Recipients -join ', ' }))
}

# When this month's email is due (local time).
function Get-SummaryScheduleDue {
    param([datetime]$Now)
    [datetime]::new($Now.Year, $Now.Month, $SummaryEmailDay).Add($SummaryScheduleTime)
}

# The monthly email's settings and state, for the Executive Summaries dialog. $null when it's off.
function Get-SummaryScheduleStatus {
    if (-not $SummaryEmailDay) { return $null }
    $now = Get-Date
    $due = Get-SummaryScheduleDue -Now $now
    if ($now -ge $due -and ($script:summarySchedule.LastMonth -eq $due.ToString('yyyy-MM') -or ($now - $due).TotalDays -gt 3)) { $due = Get-SummaryScheduleDue -Now $now.AddMonths(1) }
    [ordered]@{
        day        = $SummaryEmailDay
        time       = $SummaryEmailTime
        format     = if ($SummaryEmailFormat -eq 'Pdf' -and $script:summaryBrowser) { 'pdf' } else { 'docx' }
        recipients = if ($SummaryScheduleTo.Count) { $SummaryScheduleTo -join ', ' } else { $script:notify.Recipients -join ', ' }
        next       = ([datetimeoffset]$due).ToString('o')
        lastMonth  = $script:summarySchedule.LastMonth
    }
}

# Called from the server loop: starts the monthly email when it's due.
function Invoke-SummarySchedule {
    [CmdletBinding()]
    param()

    if (-not $SummaryEmailDay) { return }
    $now = Get-Date
    if ($now -lt $script:summarySchedule.NextTry) { return }
    $due = Get-SummaryScheduleDue -Now $now
    if ($now -lt $due -or ($now - $due).TotalDays -gt 3) { return }
    $month = $due.ToString('yyyy-MM')
    if ($script:summarySchedule.LastMonth -eq $month) { return }
    if ($null -eq $script:snapshot.GeneratedAt -or $script:snapshot.GeneratedAt -lt $script:summarySchedule.StartedAt) { return }
    if ($null -ne $script:summaryMail.Pending) { return }

    $format = if ($SummaryEmailFormat -eq 'Pdf' -and $script:summaryBrowser) { 'pdf' } else { 'docx' }
    if ($SummaryEmailFormat -eq 'Pdf' -and $format -eq 'docx') {
        Write-DashboardLog -Level Warning -Message 'Monthly summary email: no browser to print PDFs, so it goes out as Word documents.'
    }
    try {
        Write-DashboardLog -Message "Monthly summary email for $month is due."
        $null = Send-SummaryEmail -Names @($inventory.Name) -To ($SummaryScheduleTo -join ',') -Format $format -Scheduled $month -Fleet -Confirm:$false
    }
    catch {
        $script:summarySchedule.NextTry = $now.AddMinutes(30)
        Write-DashboardLog -Level Warning -Message "Monthly summary email for $month couldn't start: $($_.Exception.Message) Trying again in 30 minutes."
    }
}
