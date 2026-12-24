# The fleet executive summary: every array's summary (Get-ExecutiveSummary) rolled up into one overview, to see
# where to look first: fleet totals, what needs attention (act now / plan), a status grid of every array, and
# per-array figures for the charts. Served as JSON for the summary page (summary.html?fleet), written as one Word
# document with every array's summary after the overview (New-FleetSummaryDocx), and emailed monthly.
# Month over month: once a day, the fleet's headline figures are kept in -SummaryNotesFile ($fleetHistory, from
# Summary.ps1); the summary compares today with the day nearest 30 days ago (at least 21 days ago).
# Dot-sourced by Start-HPEStorageDashboard.ps1 into its script scope: it uses that script's parameters
# and shares its $script: state, so files load in the order listed there.

# Status levels: ok, warn (plan), crit (act now), na (not known yet). Thresholds beyond the array summary's own
# concerns (Get-ExecutiveSummary): act now when an array is full within 90 days, at the critical free space, has
# average latency of 5 ms or more, p95 of 20 ms or more, CPU of 90% or more, half its data unprotected, a critical
# alarm or a hardware problem, or couldn't be read. Plan when it's full within 180 days or at the warning level,
# latency is over 3 ms average or 10 ms p95, CPU is 80% or more, 10% of its data is unprotected, NimbleOS is
# behind, it has (non-critical) alarms, or InfoSight recommends something.
$FleetRunwayCritDays = 90
$FleetRunwayWarnDays = 180
$FleetUnprotectedWarn = 10
$FleetUnprotectedCrit = 50
$FleetBaselineDays = 30       # month over month: compare with the day nearest this many days ago...
$FleetBaselineMinDays = 21    # ...that is at least this old
$FleetHistoryKeepDays = 400

# Short version text: "6.1.2.502".
function Format-FleetVersion {
    param([string]$Text)
    $v = ConvertTo-SummaryVersion $Text
    if ($null -ne $v) { $v.ToString() } elseif ($Text) { $Text } else { '—' }
}

# One array's row in the status grid, and the attention items it raises.
function Get-FleetArrayStatus {
    param($Summary, [string[]]$Hide)

    $s = $Summary; $cap = $s.capacity; $perf = $s.performance; $prot = $s.protection; $fw = $s.estate.firmware
    $rec = $s.recommendation; $cpu = $s.notes.cpuPercent
    $items = [System.Collections.Generic.List[object]]::new()
    $item = {
        param([string]$Level, [string]$Area, [string]$Issue, [string]$Action)
        $items.Add([ordered]@{ level = $Level; area = $Area; arrays = @([ordered]@{ name = $s.array; group = $s.group }); issue = $Issue; action = $Action })
    }
    $typed = -not $rec.derived -and $rec.kind -ne 'none' -and 'Recommendation' -notin $Hide
    $typedAction = if ($typed) { $rec.headline + $(if ($rec.detail) { " ($($rec.detail))" } else { '' }) } else { $null }
    $usedTyped = $false

    # Capacity
    $runway = if ($cap.state -eq 'growing' -and $null -ne $cap.daysToFull) { [double]$cap.daysToFull } else { $null }
    $capLevel = if ($null -eq $cap.usedPct) { 'na' }
        elseif ($cap.severity -eq 'critical' -or ($null -ne $runway -and $runway -le $FleetRunwayCritDays)) { 'crit' }
        elseif ($cap.severity -eq 'warning' -or ($null -ne $runway -and $runway -le $FleetRunwayWarnDays) -or $s.concerns.capacity) { 'warn' }
        else { 'ok' }
    $capText = if ($null -eq $cap.usedPct) { 'Not read' } else {
        '{0}% used{1}' -f [math]::Round($cap.usedPct), $(if ($null -ne $runway -and $runway -gt 0 -and $runway -le 365) { ' · full ~{0} d' -f [math]::Round($runway) } elseif ($null -ne $runway -and $runway -le 0) { ' · full' } else { '' })
    }
    if ($capLevel -in 'crit', 'warn') {
        $issue = if ($null -ne $runway -and $runway -le 0) { 'Capacity is full ({0}% free).' -f (Format-SummaryNumber -Value $cap.freePct -Decimals 1) }
            elseif ($null -ne $runway -and $runway -le $FleetRunwayWarnDays) {
                'Full in about {0} days ({1}) at {2} a day; {3}% free.' -f [math]::Round($runway), ([datetime]$cap.fullDate).ToString('d MMM yyyy', $script:invariant),
                    (Format-SummarySize -Bytes $cap.growthPerDay -Short), (Format-SummaryNumber -Value $cap.freePct -Decimals 1)
            }
            elseif ($cap.severity -in 'warning', 'critical') { '{0}% free, at the {1} level.' -f (Format-SummaryNumber -Value $cap.freePct -Decimals 1), $cap.severity }
            else { '{0}% used.' -f [math]::Round($cap.usedPct) }
        $action = if ($typed -and $rec.kind -in 'hardware', 'both') { $usedTyped = $usedTyped -or 'Capacity' -notin $Hide; $typedAction } else { 'Add capacity or free space' }
        & $item $capLevel 'capacity' $issue $action
    }

    # Performance
    $perfLevel = if (-not $perf.samples -and $null -eq $cpu) { 'na' }
        elseif (($null -ne $perf.avgLatencyUs -and $perf.avgLatencyUs -ge 5000) -or ($null -ne $perf.p95LatencyUs -and $perf.p95LatencyUs -ge 20000) -or ($null -ne $cpu -and $cpu -ge 90)) { 'crit' }
        elseif ($s.concerns.performance) { 'warn' }
        else { 'ok' }
    $perfText = if ($null -ne $perf.avgLatencyUs) { '{0} avg' -f (Format-SummaryLatency $perf.avgLatencyUs) } elseif ($null -ne $cpu) { 'CPU {0}%' -f [math]::Round($cpu) } else { 'No data' }
    if ($perfLevel -in 'crit', 'warn') {
        $bits = @()
        if ($null -ne $perf.avgLatencyUs) { $bits += 'latency {0} average, {1} p95' -f (Format-SummaryLatency $perf.avgLatencyUs), (Format-SummaryLatency $perf.p95LatencyUs) }
        if ($null -ne $cpu) { $bits += 'controller CPU about {0}%' -f [math]::Round($cpu) }
        $issue = if ($bits.Count) { $t = Join-SummaryList $bits; $t.Substring(0, 1).ToUpper() + $t.Substring(1) + '.' } else { 'InfoSight flags performance.' }
        $action = if ($typed -and $rec.kind -in 'hardware', 'both' -and "$($rec.headline) $($rec.detail)" -match 'controller|cpu|performance|cache') { $usedTyped = $usedTyped -or 'Performance' -notin $Hide; $typedAction } else { 'Review the workload and controller headroom' }
        & $item $perfLevel 'performance' $issue $action
    }

    # Protection
    $protStatus = Get-FleetProtectionStatus -Summary $s
    foreach ($i in $protStatus.items) { $items.Add($i) }

    # NimbleOS: an update is grouped across arrays (Get-FleetExecutiveSummary); mixed group members are listed per array.
    $osLevel = 'na'; $osText = 'Not read'; $update = $null
    if ($fw.available) {
        $due = $fw.behind -or @($fw.mixedMembers).Count
        $osLevel = if ($due) { 'warn' } else { 'ok' }
        $target = if ($fw.source -eq 'array') { $fw.offered } else { $fw.newest }
        $osText = (Format-FleetVersion $fw.version) + $(if ($fw.behind -and $target) { " → $target" } elseif (@($fw.mixedMembers).Count) { ' (mixed)' } else { '' })
        if ($fw.behind -and $target) { $update = [ordered]@{ from = Format-FleetVersion $fw.version; to = $target; state = $fw.offeredState } }
        if (@($fw.mixedMembers).Count) { & $item 'warn' 'software' ('Group members run different NimbleOS versions ({0}).' -f (@($fw.mixedMembers) -join ', ')) 'Update the members to one version' }
    }

    # Health: reachability, alarms, hardware.
    $hw = @($s.hardware)
    $healthLevel = if ($s.stale -or $s.alarms.critical -or $hw.Count) { 'crit' } elseif ($s.alarms.count) { 'warn' } else { 'ok' }
    $healthText = if ($s.stale) { switch ($s.status) { 'Down' { 'Unreachable' } 'LoginFailed' { 'Login failed' } 'Checking' { 'Checking' } default { "$($s.status)" } } }
        elseif ($hw.Count) { '{0} hardware' -f $hw.Count }
        elseif ($s.alarms.count) { '{0} alarm{1}' -f $s.alarms.count, $(if ($s.alarms.count -ne 1) { 's' } else { '' }) }
        else { 'OK' }
    if ($s.stale) {
        $last = if ($s.collectedAt) { ([datetime]::Parse($s.collectedAt, $script:invariant)).ToString('d MMM yyyy HH:mm', $script:invariant) } else { 'never' }
        & $item 'crit' 'health' ("Not read in the last collection ($healthText); figures are from $last.") 'Check the array''s network and login'
    }
    if ($hw.Count) {
        & $item 'crit' 'health' ($hw[0].TrimEnd('.') + $(if ($hw.Count -gt 1) { ' (and {0} more)' -f ($hw.Count - 1) } else { '' }) + '.') $(if ($s.support.cases -and 'SupportCases' -notin $Hide) { 'Follow up the open support case' } else { 'Open a support case' })
    }
    if ($s.alarms.count) {
        $what = if ($s.alarms.critical) { '{0} critical alarm{1}' -f $s.alarms.critical, $(if ($s.alarms.critical -ne 1) { 's' } else { '' }) } else { '{0} alarm{1}' -f $s.alarms.count, $(if ($s.alarms.count -ne 1) { 's' } else { '' }) }
        & $item $(if ($s.alarms.critical) { 'crit' } else { 'warn' }) 'health' "$what not acknowledged." 'Review the alarms'
    }

    # InfoSight's recommendation, when nothing above carries it.
    if ($typed -and -not $usedTyped) {
        & $item 'warn' 'recommendation' ('InfoSight recommends: {0}.' -f $typedAction) $rec.headline
    }

    # The Action column: the recommendation (capacity, NimbleOS, or what was typed in), then what the protection, performance
    # and health items above say to do, so a red or amber cell always has its action. "None needed" gives way to them.
    $hiddenHere = @($Hide | ForEach-Object -Process { $FleetHideAreas[$_] } | Where-Object -FilterScript { $_ })
    $extra = @($items | Where-Object -FilterScript { $_.area -in 'protection', 'performance', 'health' -and $_.action -and $_.area -notin $hiddenHere } | ForEach-Object -Process { [string]$_.action } | Select-Object -Unique)
    # One line each in the table. The recommendation's own words can already name an action (Add capacity, update NimbleOS).
    $actions = @(@(if ($rec.kind -ne 'none' -or -not $extra.Count) { [string]$rec.headline }) + @($extra | Where-Object -FilterScript { $rec.kind -eq 'none' -or "$($rec.headline)" -notmatch [regex]::Escape($_) }) | Where-Object -FilterScript { $_ })

    [ordered]@{
        row = [ordered]@{
            array          = $s.array
            group          = $s.group
            model          = $s.model
            status         = $s.status
            capacity       = [ordered]@{ level = $capLevel; text = $capText }
            performance    = [ordered]@{ level = $perfLevel; text = $perfText }
            protection     = [ordered]@{ level = $protStatus.level; text = $protStatus.text; title = $protStatus.title }
            software       = [ordered]@{ level = $osLevel; text = $osText }
            health         = [ordered]@{ level = $healthLevel; text = $healthText }
            cases          = $s.support.cases
            recommendation = $actions -join '; '
            actions        = $actions
            recKind        = $rec.kind
            # For the charts
            capacityBytes  = $cap.capacityBytes
            usedBytes      = $cap.usedBytes
            usedPct        = $cap.usedPct
            daysToFull     = $runway
            growthPerDay   = if ($cap.state -eq 'growing') { $cap.growthPerDay } else { $null }
            ratio          = if ($s.savings.available) { $s.savings.ratio } else { $null }
            avgIops        = $perf.avgIops
            peakIops       = $perf.peakIops
            avgThroughput  = $perf.avgThroughput
            avgLatencyUs   = $perf.avgLatencyUs
            avgQueueDepth  = $perf.avgQueueDepth
            p95LatencyUs   = $perf.p95LatencyUs
            spikes         = $perf.spikes
            cpuPercent     = $cpu
            version        = if ($fw.available) { Format-FleetVersion $fw.version } else { Format-FleetVersion $s.version }
        }
        items  = $items.ToArray()
        update = $update
    }
}

# One array's protection level in the status grid, and the attention items it raises: the worse of its share of
# unprotected data (amber from $FleetUnprotectedWarn%, red from $FleetUnprotectedCrit%) and its worst volume
# collection (protection.replication, Get-SummaryReplication), either one alone when the other isn't known. Every
# volume collection at warning or critical is an item of its own, naming it and what to do; a silenced one stays
# listed (a silence stops email only) and a stale one too, each marked in its note. Returns { level, text, title, items }.
function Get-FleetProtectionStatus {
    param($Summary)

    $s = $Summary; $prot = $s.protection
    $repl = Get-FieldValue -Object $prot -Name 'replication'
    $items = [System.Collections.Generic.List[object]]::new()
    $item = {
        param([string]$Level, [string]$Issue, [string]$Action, [string]$Collection, [string]$Note)
        $i = [ordered]@{ level = $Level; area = 'protection'; arrays = @([ordered]@{ name = $s.array; group = $s.group }); issue = $Issue; action = $Action }
        if ($Collection) { $i.collection = $Collection; $i.note = $(if ($Note) { $Note } else { $null }) }
        $items.Add($i)
    }

    $unprotected = if ($prot.available) { [double]$prot.all.unprotected } else { $null }
    $shareLevel = if ($null -eq $unprotected) { 'na' } elseif ($unprotected -ge $script:FleetUnprotectedCrit) { 'crit' } elseif ($unprotected -ge $script:FleetUnprotectedWarn) { 'warn' } else { 'ok' }
    if ($shareLevel -in 'crit', 'warn') {
        & $item $shareLevel ('{0} of the data ({1}) has no snapshot schedule.' -f (Format-SummaryShare $unprotected), (Format-SummaryUnprotectedVolumes $prot.all)) 'Add the volumes to a protection schedule'
    }
    $replLevel = if ($null -ne $repl -and $repl.available) { $repl.level } else { 'na' }
    $rank  = @{ crit = 0; warn = 1; ok = 2; na = 3 }
    $level = if ($rank[$replLevel] -lt $rank[$shareLevel]) { $replLevel } else { $shareLevel }

    $critical = 0; $warning = 0; $stale = $false
    if ($replLevel -ne 'na') {
        $critical = $repl.counts.critical; $warning = $repl.counts.warning; $stale = $repl.stale
        foreach ($c in @($repl.collections | Where-Object -FilterScript { $_.level -in 'critical', 'warning' })) {
            $partner = if ($c.partner) { $c.partner } else { 'its partner' }
            $interval = if ($c.intervalText) { ', against every {0}' -f $c.intervalText } else { '' }
            if ($c.reason -eq 'missed snapshots') {
                $issue  = 'Volume collection {0} missed snapshots: {1}{2}.' -f $c.name, $(if ($c.lagText) { "the newest is $($c.lagText) old" } else { 'none taken yet' }), $interval
                $action = 'Check the collection''s snapshot schedule'
            }
            else {
                $issue = 'Volume collection {0} is behind on replication to {1}: {2}{3}.' -f $c.name, $partner, $(if ($c.lagText) { "last replicated $($c.lagText) ago" } else { 'nothing replicated yet' }), $interval
                $action = switch ($c.reason) {
                    'behind: partner paused' { $issue += ' The partner is paused.'; "Resume replication to $partner" }
                    'behind: partner unreachable' { $issue += ' The partner is unreachable.'; "Check the replication link to $partner" }
                    'behind: partner array down' { $issue += ' The partner array can''t be read here either.'; "Check $partner" }
                    default { "Check replication to $partner" }
                }
            }
            if ($c.impacted) { $issue += ' {0} impacted volume{1}.' -f $c.impacted, $(if ($c.impacted -ne 1) { 's' } else { '' }) }
            $notes = @(
                if ($null -ne $c.silence) {
                    $until = [datetime]::MinValue
                    $untilText = if ([datetime]::TryParseExact([string]$c.silence.untilDate, 'yyyy-MM-dd', $script:invariant, 'None', [ref]$until)) { $until.ToString('d MMM yyyy', $script:invariant) } else { [string]$c.silence.untilDate }
                    'Silenced: {0}, until {1}.' -f $c.silence.reason, $untilText
                }
                if ($c.stale) {
                    'Stale: last judged {0}.' -f $(if ($null -ne $c.judgedAt) { [DateTimeOffset]::FromUnixTimeSeconds([long]$c.judgedAt).ToLocalTime().ToString('d MMM yyyy HH:mm', $script:invariant) } else { 'before the last collection' })
                }
            )
            & $item $(if ($c.level -eq 'critical') { 'crit' } else { 'warn' }) $issue $action $c.name ($notes -join ' ')
        }
    }

    # An array of replicas and offline volumes only (excluded, with no data counted) has nothing of its own to protect.
    $nothing = Get-SummaryNothingToProtect -Protection $prot
    $parts = @(
        if ($critical) { "$critical critical" }
        if ($warning) { "$warning warning" }
        if ($null -ne $unprotected -and $unprotected -gt 0) { '{0} unprotected' -f (Format-SummaryShare $unprotected) }
    )
    # All protected only when the share is known: collections on time say nothing of volumes with no schedule.
    # Nor when no collection could be judged yet: then only the schedules are known.
    $text = if ($parts.Count) { $parts -join ' · ' }
        elseif ($null -ne $unprotected -and $replLevel -eq 'na' -and $null -ne $repl -and -not $repl.available) { 'None unprotected · replication not read' }
        elseif ($null -ne $unprotected) { 'All protected' }
        elseif ($nothing) { $nothing }
        elseif ($replLevel -eq 'ok') { 'Collections on time' }
        else { 'Not read' }
    if ($stale) { $text += ' (stale)' }
    $title = @(
        'The worse of unprotected data and the worst volume collection'
        if ($null -ne $unprotected) { '{0} of the data has no snapshot schedule' -f (Format-SummaryCoverage $unprotected) }
        elseif ($nothing) { 'No online volumes of its own to protect: replicas are protected through their source volumes, and offline volumes serve no data' }
        if ($replLevel -ne 'na') { $repl.text.TrimEnd('.') }
        elseif ($null -ne $repl -and -not $repl.available) { $repl.reason.TrimEnd('.') }
        if ($stale) { 'Stale: protection couldn''t be read in the last collection, so collections are as last judged' }
    ) -join '. '
    [ordered]@{ level = $level; text = $text; title = $title + '.'; items = $items.ToArray() }
}

# What -SummaryHide sections take out of the attention list: the area each attention item belongs to.
$FleetHideAreas = @{ Capacity = 'capacity'; Performance = 'performance'; Protection = 'protection'; NimbleOS = 'software'; Health = 'health'; Recommendation = 'recommendation' }

# The fleet summary. -Summaries: the arrays' summaries when they're already built. -IncludeArrays adds them to the
# result (summaries), for the combined document. -Hide: sections to leave out (ConvertTo-SummaryHide; the
# -SummaryHide default when not given): the attention list, tiles, month over month and legend leave them out. The
# fleet's figures kept for month over month are always the complete ones.
function Get-FleetExecutiveSummary {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([object[]]$Summaries, [switch]$IncludeArrays, [string[]]$Hide)
    $Hide = if ($PSBoundParameters.ContainsKey('Hide')) { ConvertTo-SummaryHide -Value $Hide } else { $script:SummaryHideDefault }
    # An empty list comes out of the if as $null, and piping $null runs a loop body once with $_ unset.
    if ($null -eq $Hide) { $Hide = [string[]]@() }

    if ($null -eq $Summaries) {
        $Summaries = @(foreach ($item in $inventory) { $s = Get-ExecutiveSummary -Name $item.Name -Hide $Hide; if ($null -ne $s) { $s } })
    }
    $Summaries = @($Summaries | Sort-Object -Property { $_.group })
    $statuses  = @(foreach ($s in $Summaries) { Get-FleetArrayStatus -Summary $s -Hide $Hide })
    $rows      = @($statuses | ForEach-Object -Process { $_.row })

    # Attention: per-array items, then NimbleOS updates grouped by the version offered. Act now first.
    $items = [System.Collections.Generic.List[object]]::new()
    foreach ($st in $statuses) { foreach ($i in $st.items) { $items.Add($i) } }
    $updates = @($statuses | Where-Object -FilterScript { $null -ne $_.update })
    foreach ($g in @($updates | Group-Object -Property { $_.update.to } | Sort-Object -Property Name -Descending)) {
        $from = @($g.Group | ForEach-Object -Process { $_.update.from } | Sort-Object -Unique)
        $items.Add([ordered]@{
                level  = 'warn'
                area   = 'software'
                arrays = @($g.Group | ForEach-Object -Process { [ordered]@{ name = $_.row.array; group = $_.row.group } })
                issue  = ('NimbleOS {0} → {1} is offered.' -f ($from -join ', '), $g.Name)
                action = 'Update NimbleOS'
            })
    }
    $levelRank = @{ crit = 0; warn = 1 }
    $areaRank  = @{ health = 0; capacity = 1; performance = 2; protection = 3; software = 4; recommendation = 5 }
    $attention = @($items | Sort-Object -Stable -Property { $levelRank[$_.level] }, { $areaRank[$_.area] }, { $_.arrays[0].group })
    $flagged   = @($attention | ForEach-Object -Process { $_.arrays } | ForEach-Object -Process { $_.name } | Sort-Object -Unique)
    $quiet     = @($rows | Where-Object -FilterScript { $flagged -notcontains $_.array } | ForEach-Object -Process { $_.group })

    # Totals
    $sum = { param($Values) $t = 0.0; foreach ($v in $Values) { if ($null -ne $v) { $t += [double]$v } }; $t }
    $withCap = @($Summaries | Where-Object -FilterScript { $null -ne $_.capacity.usedPct })
    $capBytes = & $sum @($withCap | ForEach-Object -Process { $_.capacity.capacityBytes })
    $usedBytes = & $sum @($withCap | ForEach-Object -Process { $_.capacity.usedBytes })
    $growing = @($withCap | Where-Object -FilterScript { $_.capacity.state -eq 'growing' })
    $withSv = @($Summaries | Where-Object -FilterScript { $_.savings.available })
    $pre = & $sum @($withSv | ForEach-Object -Process { $_.savings.preBytes })
    $post = & $sum @($withSv | ForEach-Object -Process { $_.savings.postBytes })
    $withPerf = @($Summaries | Where-Object -FilterScript { $_.performance.samples })
    $withProt = @($Summaries | Where-Object -FilterScript { $_.protection.available })
    $protBytes = 0.0; $unprotBytes = 0.0; $unprotVolumes = 0
    foreach ($s in $withProt) {
        $protBytes += [double]$s.protection.all.bytes
        $unprotBytes += [double]$s.protection.all.bytes * [double]$s.protection.all.unprotected / 100
        $unprotVolumes += [int]$s.protection.all.unprotectedVolumes
    }
    $worst = @($withPerf | Where-Object -FilterScript { $null -ne $_.performance.p95LatencyUs } | Sort-Object -Property { $_.performance.p95LatencyUs } -Descending) | Select-Object -First 1
    $versions = @($rows | Where-Object -FilterScript { $_.version -ne '—' } | Group-Object -Property { $_.version } |
        Sort-Object -Property @{ Expression = { $v = ConvertTo-SummaryVersion $_.Name; if ($null -ne $v) { $v } else { [version]'0.0' } }; Descending = $true } |
        ForEach-Object -Process { [ordered]@{ version = $_.Name; arrays = @($_.Group | ForEach-Object -Process { $_.group }) } })
    $kinds = [ordered]@{ none = 0; software = 0; hardware = 0; both = 0 }
    foreach ($s in $Summaries) { $kinds[$s.recommendation.kind]++ }

    $fleet = [ordered]@{
        title       = 'HPE Storage Fleet Executive Summary'
        generatedAt = (Get-Date).ToString('o')
        hide        = $Hide
        arrays      = $Summaries.Count
        reachable   = @($Summaries | Where-Object -FilterScript { -not $_.stale }).Count
        perfWindow  = $SummaryPerfLabel
        perfDays    = if ($withPerf.Count) { ($withPerf | ForEach-Object -Process { [double]$_.performance.days } | Measure-Object -Maximum).Maximum } else { 0 }
        capacity    = [ordered]@{
            arrays        = $withCap.Count
            capacityBytes = $capBytes
            usedBytes     = $usedBytes
            freeBytes     = $capBytes - $usedBytes
            usedPct       = if ($capBytes -gt 0) { $usedBytes / $capBytes * 100 } else { $null }
            growthPerDay  = & $sum @($growing | ForEach-Object -Process { $_.capacity.growthPerDay })
            growing       = $growing.Count
            warning       = @($withCap | Where-Object -FilterScript { $_.capacity.severity -eq 'warning' }).Count
            critical      = @($withCap | Where-Object -FilterScript { $_.capacity.severity -eq 'critical' }).Count
            within90      = @($rows | Where-Object -FilterScript { $null -ne $_.daysToFull -and $_.daysToFull -le $FleetRunwayCritDays }).Count
            within180     = @($rows | Where-Object -FilterScript { $null -ne $_.daysToFull -and $_.daysToFull -le $FleetRunwayWarnDays }).Count
            warningPct    = $WarningPercent
            criticalPct   = $CriticalPercent
            windowDays    = $(if ($withCap.Count) { [int](@($withCap | ForEach-Object -Process { [double]$_.capacity.windowDays }) | Measure-Object -Maximum).Maximum } else { $ForecastDays })
        }
        savings     = [ordered]@{
            arrays     = $withSv.Count
            preBytes   = $pre
            postBytes  = $post
            savedBytes = $pre - $post
            ratio      = if ($post -gt 0) { $pre / $post } else { $null }
        }
        performance = [ordered]@{
            arrays        = $withPerf.Count
            iops          = & $sum @($withPerf | ForEach-Object -Process { $_.performance.avgIops })
            throughput    = & $sum @($withPerf | ForEach-Object -Process { $_.performance.avgThroughput })
            spikes        = & $sum @($Summaries | ForEach-Object -Process { $_.performance.spikes })
            worstP95Us    = if ($worst) { $worst.performance.p95LatencyUs } else { $null }
            worstP95Array = if ($worst) { $worst.group } else { $null }
        }
        protection  = [ordered]@{
            arrays             = $withProt.Count
            unprotectedPct     = if ($protBytes -gt 0) { $unprotBytes / $protBytes * 100 } else { $null }
            unprotectedVolumes = $unprotVolumes
            # Volume collections at warning and critical (as last judged where protection couldn't be read), and how
            # many of those are silenced.
            critical           = [int](& $sum @($Summaries | ForEach-Object -Process { if ($_.protection.replication.available) { $_.protection.replication.counts.critical } }))
            warning            = [int](& $sum @($Summaries | ForEach-Object -Process { if ($_.protection.replication.available) { $_.protection.replication.counts.warning } }))
            silenced           = [int](& $sum @($Summaries | ForEach-Object -Process { if ($_.protection.replication.available) { $_.protection.replication.counts.silenced } }))
        }
        software    = [ordered]@{
            versions = $versions
            behind   = @($rows | Where-Object -FilterScript { $_.software.level -eq 'warn' }).Count
        }
        health      = [ordered]@{
            unreachable = @($Summaries | Where-Object -FilterScript { $_.stale }).Count
            alarms      = & $sum @($Summaries | ForEach-Object -Process { $_.alarms.count })
            critical    = & $sum @($Summaries | ForEach-Object -Process { $_.alarms.critical })
            hardware    = & $sum @($Summaries | ForEach-Object -Process { @($_.hardware).Count })
        }
        support     = [ordered]@{
            cases  = [int](& $sum @($Summaries | ForEach-Object -Process { $_.support.cases }))
            arrays = @($Summaries | Where-Object -FilterScript { $_.support.cases -gt 0 }).Count
        }
        recommendations = $kinds
        attention   = [ordered]@{
            now   = @($attention | Where-Object -FilterScript { $_.level -eq 'crit' }).Count
            plan  = @($attention | Where-Object -FilterScript { $_.level -eq 'warn' }).Count
            items = $attention
            quiet = $quiet
        }
        rows        = $rows
        thresholds  = [ordered]@{
            runwayCritDays = $FleetRunwayCritDays; runwayWarnDays = $FleetRunwayWarnDays
            latencyAvgUs   = 3000; latencyP95Us = 10000
            unprotectedWarn = $FleetUnprotectedWarn; unprotectedCrit = $FleetUnprotectedCrit
        }
    }
    $figures = Get-FleetHeadline -Fleet $fleet
    Update-FleetHistory -Figures $figures
    $fleet['change'] = Get-FleetChange -Figures $figures

    # What's left out takes its attention items with it, and the counts, the arrays with nothing to do and the tiles follow.
    $hiddenAreas = @($Hide | ForEach-Object -Process { $FleetHideAreas[$_] } | Where-Object -FilterScript { $_ })
    if ($hiddenAreas.Count) {
        $attention = @($attention | Where-Object -FilterScript { $_.area -notin $hiddenAreas })
        $flagged   = @($attention | ForEach-Object -Process { $_.arrays } | ForEach-Object -Process { $_.name } | Sort-Object -Unique)
        $fleet['attention'] = [ordered]@{
            now   = @($attention | Where-Object -FilterScript { $_.level -eq 'crit' }).Count
            plan  = @($attention | Where-Object -FilterScript { $_.level -eq 'warn' }).Count
            items = $attention
            quiet = @($rows | Where-Object -FilterScript { $flagged -notcontains $_.array } | ForEach-Object -Process { $_.group })
        }
    }
    # Wording shared by the page and the document.
    $fleet['changeRows'] = @(Get-FleetChangeRow -Change $fleet.change -Hide $Hide)
    $fleet['changeNote'] = Get-FleetChangeNote -Change $fleet.change
    $fleet['tiles']      = @(Get-FleetTile -Fleet $fleet -Hide $Hide)
    $fleet['legend']     = Get-FleetLegend -Fleet $fleet -Hide $Hide
    if ($IncludeArrays) { $fleet['summaries'] = $Summaries }
    $fleet
}

# The headline figures kept each day for month over month.
function Get-FleetHeadline {
    param($Fleet)
    [ordered]@{
        date           = (Get-Date).ToString('yyyy-MM-dd')
        arrays         = $Fleet.arrays
        capacityBytes  = $Fleet.capacity.capacityBytes
        usedBytes      = $Fleet.capacity.usedBytes
        savedBytes     = $Fleet.savings.savedBytes
        ratio          = $Fleet.savings.ratio
        iops           = $Fleet.performance.iops
        throughput     = $Fleet.performance.throughput
        unprotectedPct = $Fleet.protection.unprotectedPct
        # Unprotected data counts online volumes that aren't replicas since this was added; a day kept before then
        # (no protectionBasis) counted every volume, so it isn't compared (see Get-FleetChangeRow).
        protectionBasis = 'online'
        attentionNow   = $Fleet.attention.now
        attentionPlan  = $Fleet.attention.plan
        behind         = $Fleet.software.behind
        supportCases   = $Fleet.support.cases
    }
}

# Keeps today's figures (the first of the day, once a collection has run since the dashboard started, so they're
# not from the saved cache alone), and saves them with the notes.
function Update-FleetHistory {
    param($Figures)
    if ($null -eq $script:snapshot.GeneratedAt -or $script:snapshot.GeneratedAt -lt $script:summarySchedule.StartedAt) { return }
    $last = if ($script:fleetHistory.Count) { $script:fleetHistory[$script:fleetHistory.Count - 1] } else { $null }
    if ($null -ne $last -and $last['date'] -eq $Figures.date) { return }
    $script:fleetHistory.Add($Figures)
    $oldest = (Get-Date).AddDays(-$FleetHistoryKeepDays).ToString('yyyy-MM-dd')
    while ($script:fleetHistory.Count -and [string]$script:fleetHistory[0]['date'] -lt $oldest) { $script:fleetHistory.RemoveAt(0) }
    Save-SummaryNotesFile
}

# Called from the server loop: records today's figures once a day, without anyone opening the fleet summary.
function Invoke-FleetHistory {
    [CmdletBinding()]
    param()
    $today = (Get-Date).ToString('yyyy-MM-dd')
    $last = if ($script:fleetHistory.Count) { $script:fleetHistory[$script:fleetHistory.Count - 1] } else { $null }
    if ($null -ne $last -and $last['date'] -eq $today) { return }
    if ($null -eq $script:snapshot.GeneratedAt -or $script:snapshot.GeneratedAt -lt $script:summarySchedule.StartedAt) { return }
    if ((Get-Date) -lt $script:fleetHistoryNextTry) { return }
    $script:fleetHistoryNextTry = (Get-Date).AddMinutes(30)
    try { $null = Get-FleetExecutiveSummary }
    catch { Write-DashboardLog -Level Warning -Message "Couldn't record the fleet's figures for month over month: $($_.Exception.Message)" }
}
$fleetHistoryNextTry = [datetime]::MinValue

# Month over month: today's figures against the kept day nearest $FleetBaselineDays ago (at least
# $FleetBaselineMinDays ago). $null fields when there's none yet; historyFrom says since when figures are kept.
function Get-FleetChange {
    param($Figures)
    $today = (Get-Date).Date
    $best = $null; $bestGap = [double]::MaxValue
    foreach ($h in $script:fleetHistory) {
        $d = [datetime]::ParseExact([string]$h['date'], 'yyyy-MM-dd', $script:invariant)
        $age = ($today - $d).TotalDays
        if ($age -lt $FleetBaselineMinDays) { continue }
        $gap = [math]::Abs($age - $FleetBaselineDays)
        if ($gap -lt $bestGap) { $best = $h; $bestGap = $gap }
    }
    [ordered]@{
        since       = if ($best) { [string]$best['date'] } else { $null }
        before      = $best
        now         = $Figures
        historyFrom = if ($script:fleetHistory.Count) { [string]$script:fleetHistory[0]['date'] } else { $null }
        minDays     = $FleetBaselineMinDays
    }
}

function Get-FleetFileName {
    param([ValidateSet('docx', 'pdf')] [string]$Extension = 'docx')
    'Fleet Executive Summary - {0}.{1}' -f (Get-Date).ToString('yyyy-MM-dd'), $Extension
}

# Month over month as rows (measure, then, now, change) and the tiles' notes, formatted for the page and the
# document alike.
function Get-FleetChangeRow {
    param($Change, [string[]]$Hide)
    $b = $Change.before; $n = $Change.now
    if ($null -eq $b) { return @() }
    # Items to act on count what every section raises, so they're left out when any of those is.
    $attentionHidden = 'NeedsAttention' -in $Hide -or @($Hide | Where-Object -FilterScript { $FleetHideAreas.ContainsKey($_) }).Count -gt 0
    $num  = { param($v) if ($null -eq $v) { $null } else { [double]$v } }
    $sign = { param([double]$d, [string]$Text) if ([math]::Abs($d) -lt 1e-9) { 'no change' } elseif ($d -gt 0) { "+$Text" } else { "$([char]0x2212)$Text" } }
    $rows = [System.Collections.Generic.List[object]]::new()
    $add = {
        param([string]$Label, $Before, $Now, [scriptblock]$Fmt, [string]$Kind, [string]$Section)
        if ($Section -eq 'Attention') { if ($attentionHidden) { return } }
        elseif ($Section -and $Section -in $Hide) { return }
        $bv = & $num $Before; $nv = & $num $Now
        $delta = if ($null -eq $bv -or $null -eq $nv) { '—' } else {
            $d = $nv - $bv
            switch ($Kind) {
                'size'  { & $sign $d (Format-SummarySize -Bytes ([math]::Abs($d)) -Short) }
                'pct'   { & $sign ([math]::Round($d, 1)) ('{0} pts' -f (Format-SummaryNumber -Value ([math]::Abs($d)) -Decimals 1)) }
                'rel'   { if ($bv -gt 0) { & $sign ([math]::Round($d / $bv * 100)) ('{0}%' -f [math]::Round([math]::Abs($d / $bv * 100))) } else { '—' } }
                'ratio' { & $sign ([math]::Round($d, 2)) ('{0}x' -f (Format-SummaryNumber -Value ([math]::Abs($d)) -Decimals 2)) }
                default { & $sign $d ('{0}' -f [math]::Abs($d)) }
            }
        }
        $rows.Add([ordered]@{
                label  = $Label
                before = if ($null -eq $bv) { '—' } else { & $Fmt $bv }
                now    = if ($null -eq $nv) { '—' } else { & $Fmt $nv }
                change = $delta
            })
    }
    $size = { param($v) Format-SummarySize -Bytes $v -Short }
    $count = { param($v) '{0}' -f [math]::Round($v) }
    & $add 'Arrays' $b['arrays'] $n.arrays $count 'count'
    & $add 'Capacity' $b['capacityBytes'] $n.capacityBytes $size 'size' 'Capacity'
    & $add 'Used' $b['usedBytes'] $n.usedBytes $size 'size' 'Capacity'
    & $add 'Used (% of capacity)' $(if ($b['capacityBytes']) { [double]$b['usedBytes'] / [double]$b['capacityBytes'] * 100 }) $(if ($n.capacityBytes) { [double]$n.usedBytes / [double]$n.capacityBytes * 100 }) { param($v) '{0}%' -f (Format-SummaryNumber -Value $v -Decimals 1) } 'pct' 'Capacity'
    & $add 'Saved by data reduction' $b['savedBytes'] $n.savedBytes $size 'size' 'SpaceSavings'
    & $add 'Data reduction' $b['ratio'] $n.ratio { param($v) '{0}x' -f (Format-SummaryNumber -Value $v -Decimals 2) } 'ratio' 'SpaceSavings'
    & $add 'IOPS (business hours, all arrays)' $b['iops'] $n.iops { param($v) Format-SummaryNumber -Value $v } 'rel' 'Performance'
    & $add 'Throughput (business hours, all arrays)' $b['throughput'] $n.throughput { param($v) Format-SummaryRate $v } 'rel' 'Performance'
    & $add 'Unprotected data' $(if ($b['protectionBasis'] -eq $n.protectionBasis) { $b['unprotectedPct'] }) $n.unprotectedPct { param($v) '{0}%' -f (Format-SummaryNumber -Value $v -Decimals 1) } 'pct' 'Protection'
    & $add 'Items to act on now' $b['attentionNow'] $n.attentionNow $count 'count' 'Attention'
    & $add 'Items to plan' $b['attentionPlan'] $n.attentionPlan $count 'count' 'Attention'
    & $add 'Arrays behind on NimbleOS' $b['behind'] $n.behind $count 'count' 'NimbleOS'
    & $add 'Open support cases' $b['supportCases'] $n.supportCases $count 'count' 'SupportCases'
    $rows.ToArray()
}

# ----- Word ---------------------------------------------------------------------------------------------------

$FleetLevelFill  = @{ ok = 'E5F3EA'; warn = 'FCEFD6'; crit = 'FADCD9'; na = 'F3F5F7' }
$FleetLevelColor = @{ ok = '3C9D5D'; warn = 'D99A1E'; crit = 'C8392F'; na = 'B8C2CC' }

# Horizontal bars, categories top to bottom in the order given, values labeled at the bar ends. Each series:
# @{ name; values; color; colors (one per bar, optional) }.
function New-DocxHBarChart {
    param([string]$Title, [string]$Subtitle, [string[]]$Categories, [object[]]$Series, [string]$Format = 'General', [string]$LabelFormat, $Max)
    if (-not $LabelFormat) { $LabelFormat = $Format }
    $plot = [System.Text.StringBuilder]::new()
    [void]$plot.Append('<c:barChart><c:barDir val="bar"/><c:grouping val="clustered"/><c:varyColors val="0"/>')
    for ($i = 0; $i -lt $Series.Count; $i++) {
        $s = $Series[$i]
        [void]$plot.Append("<c:ser><c:idx val=""$i""/><c:order val=""$i""/><c:tx><c:v>$(ConvertTo-DocxText $s.name)</c:v></c:tx>")
        [void]$plot.Append((New-DocxFill -Color $s.color)).Append('<c:invertIfNegative val="0"/>')
        if ($s.ContainsKey('colors') -and $s.colors) {
            for ($p = 0; $p -lt $s.colors.Count; $p++) {
                [void]$plot.Append("<c:dPt><c:idx val=""$p""/><c:invertIfNegative val=""0""/><c:bubble3D val=""0""/>$(New-DocxFill -Color $s.colors[$p])</c:dPt>")
            }
        }
        [void]$plot.Append(('<c:dLbls><c:numFmt formatCode="{0}" sourceLinked="0"/><c:spPr><a:noFill/><a:ln><a:noFill/></a:ln></c:spPr>' -f (ConvertTo-DocxText $LabelFormat)))
        [void]$plot.Append((New-DocxChartText -Size 7.5 -Color $script:DocxColor.Text))
        [void]$plot.Append('<c:dLblPos val="outEnd"/><c:showLegendKey val="0"/><c:showVal val="1"/><c:showCatName val="0"/><c:showSerName val="0"/><c:showPercent val="0"/><c:showBubbleSize val="0"/></c:dLbls>')
        [void]$plot.Append((New-DocxChartData -Categories $Categories -Values ([double[]]$s.values) -Format $Format))
        [void]$plot.Append('</c:ser>')
    }
    [void]$plot.Append('<c:gapWidth val="45"/><c:overlap val="0"/><c:axId val="5001"/><c:axId val="5002"/></c:barChart>')
    $grid = '<c:majorGridlines><c:spPr><a:ln w="6350"><a:solidFill><a:srgbClr val="E1E6EB"/></a:solidFill></a:ln></c:spPr></c:majorGridlines>'
    $axisLine = '<c:spPr><a:ln w="9525"><a:solidFill><a:srgbClr val="B8C2CC"/></a:solidFill></a:ln></c:spPr>'
    $maxXml = if ($null -ne $Max) { '<c:max val="{0}"/><c:min val="0"/>' -f $Max } else { '<c:min val="0"/>' }
    # Categories read top down (maxMin), so the value axis crosses at the last category to stay at the bottom.
    [void]$plot.Append((('<c:catAx><c:axId val="5001"/><c:scaling><c:orientation val="maxMin"/></c:scaling><c:delete val="0"/><c:axPos val="l"/><c:numFmt formatCode="General" sourceLinked="0"/>' +
        '<c:majorTickMark val="none"/><c:minorTickMark val="none"/><c:tickLblPos val="nextTo"/>{0}{1}<c:crossAx val="5002"/><c:crosses val="autoZero"/><c:auto val="1"/><c:lblAlgn val="ctr"/><c:lblOffset val="100"/><c:noMultiLvlLbl val="0"/></c:catAx>') -f
        $axisLine, (New-DocxChartText -Size 8 -Color $script:DocxColor.Text)))
    [void]$plot.Append((('<c:valAx><c:axId val="5002"/><c:scaling><c:orientation val="minMax"/>{0}</c:scaling><c:delete val="0"/><c:axPos val="b"/>{1}<c:numFmt formatCode="{2}" sourceLinked="0"/>' +
        '<c:majorTickMark val="none"/><c:minorTickMark val="none"/><c:tickLblPos val="nextTo"/><c:spPr><a:ln><a:noFill/></a:ln></c:spPr>{3}<c:crossAx val="5001"/><c:crosses val="max"/><c:crossBetween val="between"/></c:valAx>') -f
        $maxXml, $grid, (ConvertTo-DocxText $Format), (New-DocxChartText -Size 8)))
    New-DocxChartSpace -Title $Title -Subtitle $Subtitle -Plot $plot.ToString() -Legend:($Series.Count -gt 1)
}

# The fleet summary, then each array's summary (New-SummaryDocxBody), as one Word document. Array names link to
# their summaries, and each summary links back to the overview.
function New-FleetSummaryDocx {
    [CmdletBinding()]
    [OutputType([byte[]])]
    param([Parameter(Mandatory)] $Fleet, [object[]]$Summaries)

    $f = $Fleet; $c = $script:DocxColor
    $body   = [System.Text.StringBuilder]::new()
    $charts = [System.Collections.Generic.List[string]]::new()
    $muted  = { param($t) New-DocxParagraph -Runs (New-DocxRun -Text $t -Color $c.Muted -Size 9.5) }
    $h1     = { param($t) New-DocxParagraph -Style 'Heading1' -Runs (New-DocxRun -Text $t) }
    $when   = [datetime]::Parse($f.generatedAt, $script:invariant)
    # Sections left out (-SummaryHide) are not written.
    $hide   = @($f.hide)
    $shown  = { param([string]$Section) $Section -notin $hide }
    $anchorOf = @{}; $n = 0
    foreach ($s in @($Summaries)) { $n++; $anchorOf[$s.array] = "array_$n" }
    $nameRun = {
        param($Array, [switch]$Bold, [double]$Size)
        if ($anchorOf.ContainsKey($Array.name)) { New-DocxLink -Text $Array.group -Anchor $anchorOf[$Array.name] -Bold:$Bold -Size $Size }
        else { New-DocxRun -Text $Array.group -Bold:$Bold -Size $Size }
    }
    $chartHeight = { param([int]$Bars) [math]::Min(8.4, 0.75 + 0.24 * $Bars) }

    # Title, source, tiles
    [void]$body.Append((New-DocxParagraph -Style 'Title' -Runs @((New-DocxBookmark -Name 'fleet' -Id 0), (New-DocxRun -Text $f.title))))
    $details = '{0} array{1}' -f $f.arrays, $(if ($f.arrays -ne 1) { 's' } else { '' })
    if ($f.reachable -lt $f.arrays) { $details += ' ({0} not read in the last collection)' -f ($f.arrays - $f.reachable) }
    $details += '  ·  Performance: {0}, {1}' -f (Format-SummaryPeriod $f.perfDays), $f.perfWindow
    [void]$body.Append((New-DocxParagraph -After 0 -Runs (New-DocxRun -Text $details -Color $c.Muted -Size 9.5)))
    [void]$body.Append((New-DocxParagraph -After 6 -Runs (New-DocxRun -Text ('Source: HPE Storage Dashboard, generated {0}' -f $when.ToString('d MMMM yyyy', $script:invariant)) -Color $c.Muted -Size 9.5)))
    if (@($Summaries).Count) {
        [void]$body.Append((& $muted 'Each array''s own summary follows this overview; click an array''s name to go to it.'))
    }
    [void]$body.Append((New-DocxParagraph -After 4 -Runs ''))
    $tile = {
        param($Value, $Label, $Sub)
        New-DocxCell -Width $tileWidth -Fill $c.TileFill -Paragraphs @(
            (New-DocxParagraph -Before 6 -After 2 -Runs (New-DocxRun -Text $Value -Bold -Color $c.Accent -Size 17)),
            (New-DocxParagraph -After 1 -Runs (New-DocxRun -Text $Label -Bold -Size 9)),
            (New-DocxParagraph -After 6 -Runs (New-DocxRun -Text $Sub -Color $c.Muted -Size 8))
        )
    }
    if (@($f.tiles).Count) {
        $tileWidth = [int](9648 / @($f.tiles).Count)
        $tiles = ''
        foreach ($x in $f.tiles) { $tiles += & $tile $x.value $x.label $x.sub }
        [void]$body.Append((New-DocxTable -Widths @($f.tiles | ForEach-Object -Process { $tileWidth }) -Rows @($tiles) -Borders Tiles))
    }

    # Needs attention
    if (& $shown 'NeedsAttention') {
        [void]$body.Append((& $h1 'Needs attention'))
        $items = @($f.attention.items)
        if ($items.Count -eq 0) { [void]$body.Append((New-DocxParagraph -Runs (New-DocxRun -Text 'Nothing needs attention.'))) }
        foreach ($a in $items) {
            $runs = @(New-DocxRun -Text "$([char]0x25CF) " -Color $script:FleetLevelColor[$a.level] -Size 11)
            $first = $true
            foreach ($arr in $a.arrays) {
                if (-not $first) { $runs += New-DocxRun -Text ', ' -Bold }
                $runs += & $nameRun $arr -Bold
                $first = $false
            }
            $runs += New-DocxRun -Text ": $($a.issue) "
            $runs += New-DocxRun -Text "$([char]0x2192) $($a.action)" -Bold -Color $c.Accent
            if ($a['note']) { $runs += New-DocxRun -Text " $($a['note'])" -Color $c.Muted -Size 9 }
            [void]$body.Append((New-DocxParagraph -After 3 -Runs $runs))
        }
        if (@($f.attention.quiet).Count) {
            [void]$body.Append((New-DocxParagraph -Before 4 -Runs (New-DocxRun -Text ('Nothing to do on {0}: {1}.' -f $(if (@($f.attention.quiet).Count -eq 1) { '1 array' } else { "$(@($f.attention.quiet).Count) arrays" }), (Join-SummaryList @($f.attention.quiet))) -Color $c.Muted -Size 9.5)))
        }
        [void]$body.Append((New-DocxParagraph -Runs (New-DocxRun -Text ("$([char]0x25CF) red: act now   $([char]0x25CF) amber: plan within 6 months") -Color $c.Muted -Size 8)))
    }

    # The status grid
    [void]$body.Append((& $h1 'Arrays'))
    $head = { param($t, $w, $align = 'left') New-DocxCell -Width $w -Fill $c.Head -Paragraphs (New-DocxParagraph -Runs (New-DocxRun -Text $t -Bold -Color 'FFFFFF' -Size 8) -Align $align -Before 2 -After 2 -Tight) }
    $cell = {
        param($Status, [int]$Width)
        New-DocxCell -Width $Width -Fill $script:FleetLevelFill[$Status.level] -Paragraphs (New-DocxParagraph -Runs (New-DocxRun -Text $Status.text -Size 8 -NoProof) -Before 2 -After 2 -Tight)
    }
    # The columns shown: heading, relative width, and the row's status (Key) or a cell of its own.
    $columns = @(
        @{ Head = 'Array'; Width = 1300; Cell = { param($r, [int]$w) New-DocxCell -Width $w -Paragraphs (New-DocxParagraph -Runs (& $nameRun ([ordered]@{ name = $r.array; group = $r.group }) -Bold -Size 8.5) -Before 2 -After 2 -Tight) } }
        if (& $shown 'Capacity') { @{ Head = 'Capacity'; Width = 1150; Key = 'capacity' } }
        if (& $shown 'Performance') { @{ Head = 'Performance'; Width = 1500; Key = 'performance' } }
        if (& $shown 'Protection') { @{ Head = 'Protection'; Width = 1500; Key = 'protection' } }
        if (& $shown 'NimbleOS') { @{ Head = 'NimbleOS'; Width = 1350; Key = 'software' } }
        if (& $shown 'Health') { @{ Head = 'Health'; Width = 850; Key = 'health' } }
        if (& $shown 'SupportCases') { @{ Head = 'Cases'; Width = 800; Align = 'right'; Cell = { param($r, [int]$w) New-DocxCell -Width $w -Paragraphs (New-DocxParagraph -Runs (New-DocxRun -Text ([string]$r.cases) -Size 8) -Align right -Before 2 -After 2 -Tight) } } }
        if (& $shown 'Recommendation') { @{ Head = 'Action'; Width = 1900; Cell = { param($r, [int]$w) New-DocxCell -Width $w -Paragraphs @(foreach ($a in @($r.actions)) { New-DocxParagraph -Runs ((New-DocxRun -Text ([string][char]0x2022) -Size 8) + '<w:r><w:tab/></w:r>' + (New-DocxRun -Text $a -Size 8)) -Hanging 150 -Before 2 -After 2 -Tight }) } } }
    )
    $total = ($columns | ForEach-Object -Process { $_['Width'] } | Measure-Object -Sum).Sum
    $widths = @($columns | ForEach-Object -Process { [int]($_['Width'] * 9648 / $total) })
    $rows = [System.Collections.Generic.List[object]]::new()
    $line = ''
    for ($k = 0; $k -lt $columns.Count; $k++) { $line += & $head $columns[$k]['Head'] $widths[$k] $(if ($columns[$k]['Align']) { $columns[$k]['Align'] } else { 'left' }) }
    $rows.Add($line)
    foreach ($r in @($f.rows)) {
        $line = ''
        for ($k = 0; $k -lt $columns.Count; $k++) {
            $line += if ($columns[$k]['Key']) { & $cell $r.($columns[$k]['Key']) $widths[$k] } else { & $columns[$k]['Cell'] $r $widths[$k] }
        }
        $rows.Add($line)
    }
    [void]$body.Append((New-DocxTable -Widths $widths -Rows $rows.ToArray() -HeaderRows 1 -Borders Spaced))
    [void]$body.Append((New-DocxParagraph -Before 4 -Runs (New-DocxRun -Text $f.legend -Color $c.Muted -Size 8)))

    # Page 2: month over month and the figures behind the grid
    if (@('MonthOverMonth', 'Capacity', 'Performance', 'SpaceSavings', 'NimbleOS' | Where-Object -FilterScript { & $shown $_ }).Count) {
        [void]$body.Append('<w:p><w:r><w:br w:type="page"/></w:r></w:p>')
    }
    if (& $shown 'MonthOverMonth') {
        [void]$body.Append((& $h1 'Month over month'))
        $change = $f.change
        $changeRows = @($f.changeRows)
        if ($changeRows.Count) {
            $since = ([datetime]::ParseExact($change.since, 'yyyy-MM-dd', $script:invariant)).ToString('d MMM yyyy', $script:invariant)
            $w = @(4248, 1800, 1800, 1800)
            $mk = { param($t, $align, [switch]$Bold) New-DocxParagraph -Runs (New-DocxRun -Text $t -Size 9 -Bold:$Bold) -Align $align -After 0 -Tight }
            $trows = @((& $head 'Measure' $w[0]) + (& $head $since $w[1] 'right') + (& $head 'Now' $w[2] 'right') + (& $head 'Change' $w[3] 'right'))
            foreach ($r in $changeRows) {
                $trows += (New-DocxCell -Width $w[0] -Paragraphs (& $mk $r.label 'left')) + (New-DocxCell -Width $w[1] -Paragraphs (& $mk $r.before 'right')) +
                          (New-DocxCell -Width $w[2] -Paragraphs (& $mk $r.now 'right')) + (New-DocxCell -Width $w[3] -Paragraphs (& $mk $r.change 'right' -Bold))
            }
            [void]$body.Append((New-DocxTable -Widths $w -Rows $trows -HeaderRows 1))
        }
        else { [void]$body.Append((& $muted $f.changeNote)) }
    }

    $rowsOf = { param([scriptblock]$Where) @(@($f.rows) | Where-Object -FilterScript $Where) }
    if (& $shown 'Capacity') {
        [void]$body.Append((& $h1 'Capacity'))
        $cap = & $rowsOf { $null -ne $_.usedPct }
        if ($cap.Count) {
            $charts.Add((New-DocxHBarChart -Title 'Capacity used' -Subtitle ('% of each array''s capacity  ·  warning at {0}% used, critical at {1}%' -f (100 - $f.capacity.warningPct), (100 - $f.capacity.criticalPct)) `
                        -Categories @($cap | ForEach-Object -Process { $_.group }) -Format '0' -LabelFormat '0"%"' -Max 100 `
                        -Series @(@{ name = 'Used'; color = $c.Blue; values = [double[]]@($cap | ForEach-Object -Process { $_.usedPct }); colors = @($cap | ForEach-Object -Process { $script:FleetLevelColor[$_.capacity.level] }) })))
            [void]$body.Append((New-DocxParagraph -After 6 -Runs (New-DocxChartDrawing -RelationshipId "rIdChart$($charts.Count)" -Id $charts.Count -Width 6.7 -Height (& $chartHeight $cap.Count))))
        }
        $run = @(& $rowsOf { $null -ne $_.daysToFull } | Sort-Object -Property { $_.daysToFull })
        if ($run.Count) {
            $charts.Add((New-DocxHBarChart -Title 'Capacity runway' -Subtitle ('Days until full at the last {0} days'' growth (365 = a year or more)  ·  act now within {1} days, plan within {2}' -f $f.capacity.windowDays, $f.thresholds.runwayCritDays, $f.thresholds.runwayWarnDays) `
                        -Categories @($run | ForEach-Object -Process { $_.group }) -Format '0' -Max 365 `
                        -Series @(@{ name = 'Days'; color = $c.Blue; values = [double[]]@($run | ForEach-Object -Process { [math]::Max(0, [math]::Min(365, [double]$_.daysToFull)) }); colors = @($run | ForEach-Object -Process { $script:FleetLevelColor[$_.capacity.level] }) })))
            [void]$body.Append((New-DocxParagraph -After 2 -Runs (New-DocxChartDrawing -RelationshipId "rIdChart$($charts.Count)" -Id $charts.Count -Width 6.7 -Height (& $chartHeight $run.Count))))
        }
        $flat = @($f.rows).Count - $run.Count
        [void]$body.Append((& $muted $(if ($run.Count) { "$flat of $(@($f.rows).Count) arrays aren't growing (or have too little history) and are left out of the runway chart." } else { 'No array is growing, so there''s no runway to show.' })))
    }

    if (& $shown 'Performance') {
        [void]$body.Append((& $h1 'Performance'))
        $period = Format-SummaryPeriod $f.perfDays
        [void]$body.Append((& $muted ('{0}{1}, {2}. Ranked by average IOPS.' -f $period.Substring(0, 1).ToUpper(), $period.Substring(1), $f.perfWindow)))
        $perf = @(& $rowsOf { $null -ne $_.avgIops } | Sort-Object -Property { [double]$_.avgIops } -Descending)
        if ($perf.Count) {
            $w = @(1900, 1150, 1150, 1450, 1200, 1500, 1298)
            $mk = { param($t, $align) New-DocxParagraph -Runs (New-DocxRun -Text $t -Size 8.5 -NoProof) -Align $align -After 0 -Tight }
            $trows = @((& $head 'Array' $w[0]) + (& $head 'Avg IOPS' $w[1] 'right') + (& $head 'Peak IOPS' $w[2] 'right') + (& $head 'Avg throughput' $w[3] 'right') +
                       (& $head 'Avg latency' $w[4] 'right') + (& $head 'Avg queue depth' $w[5] 'right') + (& $head 'Spikes' $w[6] 'right'))
            foreach ($r in $perf) {
                $trows += (New-DocxCell -Width $w[0] -Paragraphs (New-DocxParagraph -Runs (& $nameRun ([ordered]@{ name = $r.array; group = $r.group }) -Size 8.5) -After 0 -Tight)) +
                          (New-DocxCell -Width $w[1] -Paragraphs (& $mk (Format-SummaryNumber $r.avgIops) 'right')) +
                          (New-DocxCell -Width $w[2] -Paragraphs (& $mk (Format-SummaryNumber $r.peakIops) 'right')) +
                          (New-DocxCell -Width $w[3] -Paragraphs (& $mk (Format-SummaryRate $r.avgThroughput) 'right')) +
                          (New-DocxCell -Width $w[4] -Fill $(if ($null -ne $r.avgLatencyUs -and $r.avgLatencyUs -ge $f.thresholds.latencyAvgUs) { $script:FleetLevelFill.warn }) -Paragraphs (& $mk (Format-SummaryLatency $r.avgLatencyUs) 'right')) +
                          (New-DocxCell -Width $w[5] -Paragraphs (& $mk (Format-SummaryQueueDepth $r.avgQueueDepth) 'right')) +
                          (New-DocxCell -Width $w[6] -Paragraphs (& $mk ([string]$r.spikes) 'right'))
            }
            [void]$body.Append((New-DocxTable -Widths $w -Rows $trows -HeaderRows 1))
            $lat = @($perf | Where-Object -FilterScript { $null -ne $_.avgLatencyUs } | Sort-Object -Property { [double]$_.p95LatencyUs } -Descending)
            if ($lat.Count) {
                [void]$body.Append((New-DocxParagraph -After 0 -Runs ''))
                $charts.Add((New-DocxHBarChart -Title 'Latency' -Subtitle ('Milliseconds  ·  target: under {0} ms average and under {1} ms at the 95th percentile' -f ($f.thresholds.latencyAvgUs / 1000), ($f.thresholds.latencyP95Us / 1000)) `
                            -Categories @($lat | ForEach-Object -Process { $_.group }) -Format '0.0' -LabelFormat '0.00' `
                            -Series @(
                                @{ name = 'Average'; color = '2E7DD7'; values = [double[]]@($lat | ForEach-Object -Process { [double]$_.avgLatencyUs / 1000 }) },
                                @{ name = '95th percentile'; color = 'F05A7E'; values = [double[]]@($lat | ForEach-Object -Process { if ($null -ne $_.p95LatencyUs) { [double]$_.p95LatencyUs / 1000 } else { 0 } }) })))
                [void]$body.Append((New-DocxParagraph -After 6 -Runs (New-DocxChartDrawing -RelationshipId "rIdChart$($charts.Count)" -Id $charts.Count -Width 6.7 -Height ([math]::Min(8.4, 0.95 + 0.36 * $lat.Count)))))
            }
        }
        else { [void]$body.Append((& $muted 'No performance samples yet.')) }
    }

    if (& $shown 'SpaceSavings') {
        $dr = @(& $rowsOf { $null -ne $_.ratio } | Sort-Object -Property { [double]$_.ratio } -Descending)
        [void]$body.Append((& $h1 'Data reduction'))
        if ($dr.Count) {
            [void]$body.Append((& $muted ('{0} written takes {1} on disk across the fleet ({2}x).' -f (Format-SummarySize -Bytes $f.savings.preBytes -Short), (Format-SummarySize -Bytes $f.savings.postBytes -Short), (Format-SummaryNumber -Value $f.savings.ratio -Decimals 2))))
            $charts.Add((New-DocxHBarChart -Title 'Data reduction by array' -Subtitle 'Compression and deduplication: data written ÷ space it takes' `
                        -Categories @($dr | ForEach-Object -Process { $_.group }) -Format '0.0' -LabelFormat '0.00"x"' `
                        -Series @(@{ name = 'Ratio'; color = $c.Accent; values = [double[]]@($dr | ForEach-Object -Process { $_.ratio }) })))
            [void]$body.Append((New-DocxParagraph -After 6 -Runs (New-DocxChartDrawing -RelationshipId "rIdChart$($charts.Count)" -Id $charts.Count -Width 6.7 -Height (& $chartHeight $dr.Count))))
        }
        else { [void]$body.Append((& $muted 'Not collected yet.')) }
    }

    if (& $shown 'NimbleOS') {
        [void]$body.Append((& $h1 'NimbleOS'))
        $versions = @($f.software.versions)
        if ($versions.Count) {
            $w = @(2000, 900, 6748)
            $trows = @((& $head 'Version' $w[0]) + (& $head 'Arrays' $w[1] 'right') + (& $head 'Arrays running it' $w[2]))
            foreach ($v in $versions) {
                $trows += (New-DocxCell -Width $w[0] -Paragraphs (New-DocxParagraph -Runs (New-DocxRun -Text $v.version -Bold -Size 9) -After 0 -Tight)) +
                          (New-DocxCell -Width $w[1] -Paragraphs (New-DocxParagraph -Runs (New-DocxRun -Text ([string]@($v.arrays).Count) -Size 9) -Align right -After 0 -Tight)) +
                          (New-DocxCell -Width $w[2] -Paragraphs (New-DocxParagraph -Runs (New-DocxRun -Text (@($v.arrays) -join ', ') -Size 9) -After 0 -Tight))
            }
            [void]$body.Append((New-DocxTable -Widths $w -Rows $trows -HeaderRows 1))
            [void]$body.Append((& $muted ('{0} of {1} arrays have a newer release offered (or group members on different versions). Releases on HPE''s denied list for an array are not counted.' -f $f.software.behind, $f.arrays)))
        }
        else { [void]$body.Append((& $muted 'Not read yet.')) }
    }

    # Each array's summary, each starting on a new page.
    $final = $script:DocxPortraitSection
    $n = 0
    foreach ($s in @($Summaries)) {
        $n++
        [void]$body.Append("<w:p><w:pPr>$final</w:pPr></w:p>")
        $part = New-SummaryDocxBody -Summary $s -Charts $charts -Anchor $anchorOf[$s.array] -BookmarkId $n -BackAnchor 'fleet'
        [void]$body.Append($part.Body)
        $final = $part.Final
    }
    New-DocxPackage -Body $body.ToString() -FinalSection $final -Charts $charts -Title $f.title -Subject "$($f.arrays) arrays" -Footer 'Fleet executive summary'
}

# The four tiles, for the page and the document: capacity, data reduction, needs attention, support cases.
function Get-FleetTile {
    param($Fleet, [string[]]$Hide)
    $f = $Fleet; $ch = $f.change
    $since = if ($ch.since) { ([datetime]::ParseExact($ch.since, 'yyyy-MM-dd', $script:invariant)).ToString('d MMM', $script:invariant) } else { $null }
    $delta = {
        param([string]$Key, [string]$Kind)
        if (-not $since -or $null -eq $ch.before[$Key] -or $null -eq $ch.now[$Key]) { return '' }
        $d = [double]$ch.now[$Key] - [double]$ch.before[$Key]
        $text = switch ($Kind) {
            'size' { Format-SummarySize -Bytes ([math]::Abs($d)) -Short }
            default { '{0}' -f [math]::Abs($d) }
        }
        if ([math]::Abs($d) -lt 1e-9) { "; no change since $since" } else { '; {0}{1} since {2}' -f $(if ($d -gt 0) { '+' } else { [char]0x2212 }), $text, $since }
    }
    $cap = $f.capacity; $sv = $f.savings; $at = $f.attention
    $tiles = @(
        [ordered]@{
            section = 'Capacity'
            value = if ($null -ne $cap.usedPct) { '{0}%' -f [math]::Round($cap.usedPct) } else { '—' }
            label = 'Capacity used'
            sub   = if ($null -ne $cap.usedPct) { '{0} of {1}{2}' -f (Format-SummarySize -Bytes $cap.usedBytes -Short), (Format-SummarySize -Bytes $cap.capacityBytes -Short), (& $delta 'usedBytes' 'size') } else { 'Not read yet' }
        },
        [ordered]@{
            section = 'SpaceSavings'
            value = if ($sv.ratio) { '{0}x' -f (Format-SummaryNumber -Value $sv.ratio -Decimals 2) } else { '—' }
            label = 'Data reduction'
            sub   = if ($sv.ratio) { '{0} saved' -f (Format-SummarySize -Bytes $sv.savedBytes -Short) } else { 'Not collected yet' }
        },
        [ordered]@{
            section = 'NeedsAttention'
            value = if ($at.now) { '{0} now' -f $at.now } elseif ($at.plan) { '{0} to plan' -f $at.plan } else { 'None' }
            label = if ($at.now) { 'To act on now' } else { 'Needs attention' }
            sub   = '{0}{1} of {2} arrays need nothing' -f $(if ($at.now -and $at.plan) { "$($at.plan) more to plan; " } else { '' }), @($at.quiet).Count, $f.arrays
        },
        [ordered]@{
            section = 'SupportCases'
            value = [string]$f.support.cases
            label = 'Open support cases'
            sub   = if ($f.support.cases) { 'On {0} array{1}{2}' -f $f.support.arrays, $(if ($f.support.arrays -ne 1) { 's' } else { '' }), (& $delta 'supportCases' 'count') } else { 'Tracked with HPE support' }
        }
    )
    foreach ($t in $tiles) { if ($t.section -notin $Hide) { $t.Remove('section'); $t } }
}

# What the grid's colors mean (only for the columns shown).
function Get-FleetLegend {
    param($Fleet, [string[]]$Hide)
    $t = $Fleet.thresholds
    $parts = [System.Collections.Generic.List[string]]::new()
    $parts.Add('Red: act now. Amber: plan.')
    if ('Capacity' -notin $Hide) {
        $parts.Add(('Capacity: red when full within {0} days or at the critical free space, amber within {1} days or at the warning level.' -f $t.runwayCritDays, $t.runwayWarnDays))
    }
    if ('Performance' -notin $Hide) {
        $parts.Add(('Performance: average latency (business hours); amber from {0} ms average, {1} ms p95 or 80% CPU.' -f ($t.latencyAvgUs / 1000), ($t.latencyP95Us / 1000)))
    }
    if ('Protection' -notin $Hide) {
        $parts.Add(('Protection: the worse of the share of data with no snapshot schedule (counting online volumes that aren''t replicas; amber from {0}%, red from {1}%) and the worst volume collection (critical or warning: behind on replication or missed snapshots).' -f $t.unprotectedWarn, $t.unprotectedCrit))
    }
    if ('NimbleOS' -notin $Hide) { $parts.Add('NimbleOS: amber when a newer release is offered.') }
    if ('Health' -notin $Hide) { $parts.Add('Health: red when the array couldn''t be read, has a critical alarm or a hardware problem.') }
    $parts -join ' '
}

# When there's no month-over-month comparison yet, why.
function Get-FleetChangeNote {
    param($Change)
    if ($Change.historyFrom) {
        $from = [datetime]::ParseExact($Change.historyFrom, 'yyyy-MM-dd', $script:invariant)
        $ready = $from.AddDays($Change.minDays)
        'The fleet''s figures are kept once a day since {0}; the comparison with a month earlier starts on {1}.' -f $from.ToString('d MMMM yyyy', $script:invariant), $ready.ToString('d MMMM yyyy', $script:invariant)
    }
    else { 'The fleet''s figures are kept once a day from the first collection; the comparison with a month earlier starts {0} days later.' -f $Change.minDays }
}
