# Protection judgement: each schedule's replication lag, against how often and when the schedule replicates.
# Dot-sourced by Start-HPEStorageDashboard.ps1 into its script scope: it uses that script's parameters
# and shares its $script: state, so files load in the order listed there. Get-ScheduleJudgement is pure (no I/O,
# no clock), so tests\Test-ProtectionSchedule.ps1 dot-sources this file (and Common.ps1) on its own.

$ScheduleUnitSeconds = @{ minutes = 60; hours = 3600; days = 86400; weeks = 604800 }

# One schedule's judgement at -Now (Unix seconds): its replication lag, or with -Snapshots, whether it missed
# snapshots (the same rule, judged on its newest snapshot against the snapshot period).
#
# The schedule replicates every ReplicateEvery-th snapshot, so its replication interval is Period x ReplicateEvery
# (with -Snapshots, the interval is the period). Its snapshots run from AtTime to UntilTime (seconds after midnight;
# an UntilTime before AtTime runs past midnight into the next day) on its Days, in the array's -TimeZone. The
# replica that should follow the newest one is due at the ReplicateEvery-th run after it. Until then nothing is
# late; after it, the judged lag is the time since it was due plus one interval, which is the plain lag on a
# schedule that runs around the clock, and leaves out the hours and days the schedule doesn't run (a weekday
# schedule isn't behind on Monday morning).
#
# Levels: warning above -WarnFactor x the interval; critical above -CritFactor x the interval or -CritHours,
# whichever is sooner. Schedules replicating every -CritHours / 2 or less often (12 hours by default) are capped at
# twice -CritHours instead (48 hours), and critical never comes sooner than warning. Every schedule has a warning
# before critical: where the warning would come at or after critical, it comes halfway between the interval and
# critical instead. So a 12-hourly schedule is amber above 24 hours and red above 48, a daily one amber above 36
# and red above 48, a weekly one amber above 10.5 days and red above 2 weeks.
# Nothing taken at all is judged from when the schedule was -Created, as if it had been taken then: new (not yet
# judged) until its first expected run plus the warning margin, then warning and critical as usual. Without
# -Created, nothing taken is critical.
#
# Returns Level (ok | warning | critical | new), Lag (seconds since the newest one, $null without one), JudgedLag,
# Interval, WarnAt and CritAt (seconds of judged lag), and Due (Unix seconds the next one was due, or $null).
function Get-ScheduleJudgement {
    [CmdletBinding()]
    param(
        # Period, PeriodUnit (minutes | hours | days | weeks), AtTime, UntilTime, Days ('all' or a comma-separated
        # list of weekday names) and ReplicateEvery.
        [Parameter(Mandatory)]
        [object]$Schedule,

        # Creation time of the newest replicated snapshot collection (with -Snapshots, the newest snapshot
        # collection) in Unix seconds, $null when there is none.
        [AllowNull()]
        [Nullable[long]]$Last,

        [Parameter(Mandatory)]
        [long]$Now,

        # When the schedule was created (Unix seconds), $null when not known.
        [AllowNull()]
        [Nullable[long]]$Created,

        # Judge snapshots taken, not replicas: every run counts, whatever ReplicateEvery says.
        [switch]$Snapshots,

        [System.TimeZoneInfo]$TimeZone = [System.TimeZoneInfo]::Local,

        [double]$WarnFactor = 2,

        [double]$CritFactor = 4,

        [double]$CritHours = 24
    )

    $field  = { param($Name) Get-FieldValue -Object $Schedule -Name $Name }
    $period = [double](& $field 'Period') * [double]$script:ScheduleUnitSeconds[[string](& $field 'PeriodUnit')]
    if ($period -le 0) { throw "Schedule has no period ($(& $field 'Period') $(& $field 'PeriodUnit'))." }
    $every    = if ($Snapshots) { 1 } else { [math]::Max(1, [int](& $field 'ReplicateEvery')) }
    $interval = $period * $every
    $warnAt   = $WarnFactor * $interval
    $capHours = if ($interval -ge $CritHours * 3600 / 2) { 2 * $CritHours } else { $CritHours }
    $critAt   = [math]::Max($warnAt, [math]::Min($CritFactor * $interval, $capHours * 3600))
    if ($warnAt -ge $critAt) { $warnAt = ($interval + $critAt) / 2 }

    $result = [ordered]@{ Level = 'critical'; Lag = $null; JudgedLag = $null; Interval = $interval; WarnAt = $warnAt; CritAt = $critAt; Due = $null }
    $from = if ($null -ne $Last) { [long]$Last } elseif ($null -ne $Created) { [long]$Created } else { return [pscustomobject]$result }

    if ($null -ne $Last) { $result.Lag = $Now - $from }
    $due = Get-ScheduleRun -Schedule $Schedule -After $from -Count $every -Until $Now -TimeZone $TimeZone
    $result.Due = $due
    $judged = if ($null -eq $due) { [math]::Min($Now - $from, $interval) } else { [math]::Max(0, $Now - $due + $interval) }
    $result.JudgedLag = $judged
    $result.Level = if ($judged -gt $critAt) { 'critical' } elseif ($judged -gt $warnAt) { 'warning' } elseif ($null -eq $Last) { 'new' } else { 'ok' }
    [pscustomobject]$result
}

# The -Count-th run of -Schedule after -After (Unix seconds), or $null when it isn't due by -Until.
function Get-ScheduleRun {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object]$Schedule,
        [Parameter(Mandatory)] [long]$After,
        [Parameter(Mandatory)] [int]$Count,
        [Parameter(Mandatory)] [long]$Until,
        [Parameter(Mandatory)] [System.TimeZoneInfo]$TimeZone
    )

    $unit   = [string](Get-FieldValue -Object $Schedule -Name 'PeriodUnit')
    $amount = [double](Get-FieldValue -Object $Schedule -Name 'Period')
    $period = [long]($amount * [double]$script:ScheduleUnitSeconds[$unit])

    # Every few days or weeks: no calendar to go by, so simply every period.
    if ($unit -eq 'weeks' -or ($unit -eq 'days' -and $amount -ne 1)) {
        $run = $After + $Count * $period
        if ($run -le $Until) { return $run } else { return $null }
    }

    $from  = [long](Get-FieldValue -Object $Schedule -Name 'AtTime')
    $to    = [long](Get-FieldValue -Object $Schedule -Name 'UntilTime')
    $daily = $unit -eq 'days'
    $dayList = [string](Get-FieldValue -Object $Schedule -Name 'Days')
    $allowed = if (-not $dayList -or $dayList -eq 'all') { $null }
               else { @($dayList -split ',' | ForEach-Object -Process { $_.Trim().ToLowerInvariant() } | Where-Object -FilterScript { $_ }) }

    $localDate = { param([long]$Unix) [System.TimeZoneInfo]::ConvertTime([DateTimeOffset]::FromUnixTimeSeconds($Unix), $TimeZone).Date }
    # A local run time as Unix seconds. At a daylight-saving change, a time the clock skips has no run ($null), and
    # a time the clock repeats runs at its first occurrence (the larger offset).
    $toUnix    = {
        param([datetime]$Local)
        $Local = [datetime]::SpecifyKind($Local, [System.DateTimeKind]::Unspecified)
        if ($TimeZone.IsInvalidTime($Local)) { return $null }
        $offset = if ($TimeZone.IsAmbiguousTime($Local)) { ($TimeZone.GetAmbiguousTimeOffsets($Local) | Measure-Object -Property Ticks -Maximum).Maximum }
                  else { $TimeZone.GetUtcOffset($Local).Ticks }
        [DateTimeOffset]::new($Local, [timespan][long]$offset).ToUnixTimeSeconds()
    }

    # Windows that start the day before can run past midnight into the day of -After. Far back, at most a year.
    $day  = (& $localDate $After).AddDays(-1)
    $stop = & $localDate $Until
    if (($stop - $day).TotalDays -gt 400) { $day = $stop.AddDays(-400) }
    $seen = 0
    for (; $day -le $stop; $day = $day.AddDays(1)) {
        if ($null -ne $allowed -and $allowed -notcontains $day.DayOfWeek.ToString().ToLowerInvariant()) { continue }
        $start = $day.AddSeconds($from)
        $end   = if ($daily) { $start } elseif ($to -ge $from) { $day.AddSeconds($to) } else { $day.AddDays(1).AddSeconds($to) }
        for ($t = $start; $t -le $end; $t = $t.AddSeconds($period)) {
            $run = & $toUnix $t
            if ($null -eq $run -or $run -le $After) { continue }
            if ($run -gt $Until) { return $null }
            $seen++
            if ($seen -eq $Count) { return $run }
        }
    }
    $null
}

# Whether a protection schedule takes snapshots that protect anything: it has a period, and keeps at least one
# snapshot (Retain, num_retain; schedules read before it was kept count). One that keeps none is no snapshot schedule:
# its collection's volumes are unprotected, and it isn't judged.
function Test-SnapshotSchedule {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] [object]$Schedule)
    $unit   = [string](Get-FieldValue -Object $Schedule -Name 'PeriodUnit')
    $retain = Get-FieldValue -Object $Schedule -Name 'Retain'
    [double](Get-FieldValue -Object $Schedule -Name 'Period') -gt 0 -and $script:ScheduleUnitSeconds.ContainsKey($unit) -and
        ($null -eq $retain -or "$retain" -eq '' -or [double]$retain -gt 0)
}

# A volume collection's key across the fleet: its array and name (as Get-VolumeKey is a volume's).
function Get-CollectionKey {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Array,
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Name
    )
    "$Array|$Name"
}

# The array's time zone (schedules run on the group's clock), or this server's when the name isn't known here.
function Get-ProtectionTimeZone {
    [CmdletBinding()]
    [OutputType([System.TimeZoneInfo])]
    param([AllowNull()] [AllowEmptyString()] [string]$Name)
    $zone = $null
    if ($Name -and [System.TimeZoneInfo]::TryFindSystemTimeZoneById($Name, [ref]$zone)) { return $zone }
    [System.TimeZoneInfo]::Local
}

# When a detail round read this protection (Details.Protection). A fresh round has it as text; one loaded from the
# cache file has it as a DateTime.
function Get-ProtectionCollectedAt {
    [CmdletBinding()]
    [OutputType([DateTimeOffset])]
    param([Parameter(Mandatory)] [object]$Protection)
    $collectedAt = Get-FieldValue -Object $Protection -Name 'CollectedAt'
    if ($collectedAt -is [datetime]) { return [DateTimeOffset]::new($collectedAt) }
    [DateTimeOffset]::Parse([string]$collectedAt, [cultureinfo]::InvariantCulture)
}

# Levels, worst first. A schedule is ok, new (not judged yet), warning or critical; a volume collection also
# unread (its array's protection couldn't be read this round), synchronous (not judged on lag), unjudged (it has a
# snapshot schedule, but none could be judged) or none (no schedule).
$ProtectionLevelRank = @{ critical = 0; warning = 1; unread = 2; ok = 3; synchronous = 4; new = 5; unjudged = 6; none = 7 }

# Sort-Object properties that put judged items (schedules or volume collections: level, judgedLag, critAt) worst
# first: by level, then by how far the judged lag has gone towards critical (never taken counts as furthest).
$ProtectionWorstFirst = @(
    @{ Expression = { $script:ProtectionLevelRank[$_.level] } }
    @{ Expression = { if ($null -ne $_.judgedLag -and $_.critAt) { $_.judgedLag / $_.critAt } elseif ($_.level -in 'critical', 'warning') { [double]::MaxValue } else { 0 } }; Descending = $true }
)

# One array's volume collections judged from what its last detail round read (Details.Protection), as of that
# round. Each schedule is judged twice by Get-ScheduleJudgement: for missed snapshots, and when it replicates (and
# its collection isn't synchronous) for replication lag; the schedule takes the worse, and a collection its worst
# schedule's (none without schedules; one that keeps no snapshots doesn't count, Test-SnapshotSchedule). A synchronous collection is synchronous unless a schedule missed snapshots.
# Collections holding only downstream replicas are the partner's to judge and are left out.
#
# A collection's partnerHealth is its replication partner as the array reports it (paused, alive: $null when the
# partner list didn't name it), and its reason says why it is amber or red in a few words: "behind" (replication
# lag) or "missed snapshots", with a paused or unreachable partner given as the cause ("behind: partner paused").
# A paused or unreachable partner of a collection that isn't behind is still given ("partner paused").
#
# Its impacted volumes are the volumes that are exposed: every online volume that isn't a downstream replica, in a
# collection at warning or critical (lag: the collection's), plus any single one whose own last replicated snapshot
# lags the newest of the rest of its collection by more than the amber margin of its most frequent replicating
# schedule (outlier, lag: its own). Each is { name, lag, outlier }, by name. Its members are the same volumes, each
# with the lag and level a volume search finds them by (Get-FleetProtection takes them off for /api/volumes).
function Get-ArrayProtection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Array,
        [Parameter(Mandatory)] [object]$Protection,
        [double]$WarnFactor = 2,
        [double]$CritFactor = 4,
        [double]$CritHours = 24
    )

    $now  = (Get-ProtectionCollectedAt -Protection $Protection).ToUnixTimeSeconds()
    $zone = Get-ProtectionTimeZone -Name ([string](Get-FieldValue -Object $Protection -Name 'TimeZone'))
    $schedules = @(Get-FieldValue -Object $Protection -Name 'Schedules') | Where-Object -FilterScript { $null -ne $_ -and (Test-SnapshotSchedule -Schedule $_) }
    $options   = @{ Now = $now; TimeZone = $zone; WarnFactor = $WarnFactor; CritFactor = $CritFactor; CritHours = $CritHours }
    $asLong    = { param($Value) if ($null -ne $Value -and "$Value" -ne '') { [long]$Value } else { $null } }
    $judgement = { param($Problem, $J) [ordered]@{ problem = $Problem; level = $J.Level; lag = $J.Lag; judgedLag = $J.JudgedLag; interval = $J.Interval; warnAt = $J.WarnAt; critAt = $J.CritAt } }
    $byCollection = @{}
    foreach ($v in @(Get-FieldValue -Object $Protection -Name 'Volumes')) {
        if ($null -eq $v) { continue }
        $vc = [string](Get-FieldValue -Object $v -Name 'Collection')
        if (-not $byCollection.ContainsKey($vc)) { $byCollection[$vc] = [System.Collections.Generic.List[object]]::new() }
        $byCollection[$vc].Add($v)
    }
    # Whether the volume list was read: present and not $null (a failed read leaves the key there, $null). An empty list
    # is read, with no volumes. Read straight off the object: Get-FieldValue would turn an empty list into $null.
    $hasVolumes = $false
    if ($Protection -is [System.Collections.IDictionary]) { if ($Protection.Contains('Volumes')) { $hasVolumes = $null -ne $Protection['Volumes'] } }
    elseif ($null -ne $Protection.PSObject.Properties['Volumes']) { $hasVolumes = $null -ne $Protection.PSObject.Properties['Volumes'].Value }
    $partners  = @{}
    foreach ($p in @(Get-FieldValue -Object $Protection -Name 'Partners')) {
        if ($null -ne $p) { $partners[[string](Get-FieldValue -Object $p -Name 'Name')] = $p }
    }

    foreach ($collection in @(Get-FieldValue -Object $Protection -Name 'Collections')) {
        if ($null -eq $collection) { continue }
        $volumes  = Get-FieldValue -Object $collection -Name 'Volumes'
        $upstream = Get-FieldValue -Object $collection -Name 'Upstream'
        if ($null -ne $volumes -and [int]$volumes -gt 0 -and [int]$upstream -eq 0) { continue }
        $id = [string](Get-FieldValue -Object $collection -Name 'Id')
        $synchronous = [string](Get-FieldValue -Object $collection -Name 'ReplicationType') -eq 'synchronous'

        $ownSchedules = @($schedules | Where-Object -FilterScript { [string](Get-FieldValue -Object $_ -Name 'CollectionId') -eq $id })

        $judged = @(foreach ($schedule in $ownSchedules) {
            $created = & $asLong (Get-FieldValue -Object $schedule -Name 'Created')
            $partner = Get-FieldValue -Object $schedule -Name 'Partner'
            # Protection cached before schedules carried a creation time can't tell a new schedule from one that never
            # ran, so its snapshots aren't judged until the next detail round reads them again.
            $hasCreated = if ($schedule -is [System.Collections.IDictionary]) { $schedule.Contains('Created') } else { $null -ne $schedule.PSObject.Properties['Created'] }
            # A schedule that can't be judged is left out rather than failing its whole array.
            try {
                $snapshot = if ($hasCreated) {
                    & $judgement 'snapshots' (Get-ScheduleJudgement -Schedule $schedule -Snapshots -Created $created `
                        -Last (& $asLong (Get-FieldValue -Object $schedule -Name 'LastSnapshot')) @options)
                }
                $replication = if ($partner -and -not $synchronous) {
                    & $judgement 'replication' (Get-ScheduleJudgement -Schedule $schedule -Created $created `
                        -Last (& $asLong (Get-FieldValue -Object $schedule -Name 'LastReplicated')) @options)
                }
            }
            catch { continue }
            if ($null -eq $snapshot -and $null -eq $replication) { continue }
            # The worse of the two; when neither is amber or red, replication at the same level (what the panel's lag
            # is about), so an on-time line doesn't switch between snapshot age and replication lag from round to round.
            $worst = @($replication, $snapshot) | Where-Object -FilterScript { $null -ne $_ } | Sort-Object -Property $script:ProtectionWorstFirst -Stable | Select-Object -First 1
            if ($null -ne $replication -and $worst.level -notin 'critical', 'warning' -and $replication.level -eq $worst.level) { $worst = $replication }
            $row = [ordered]@{ name = Get-FieldValue -Object $schedule -Name 'Name'; partner = $partner; newestAny = Get-FieldValue -Object $schedule -Name 'NewestAny' }
            foreach ($key in $worst.Keys) { $row[$key] = $worst[$key] }
            $row.snapshot    = $snapshot
            $row.replication = $replication
            $row
        })
        $worst = $judged | Sort-Object -Property $script:ProtectionWorstFirst -Stable | Select-Object -First 1
        # Likewise across schedules: when none is amber or red, the collection shows its replication.
        if ($null -ne $worst -and $worst.level -notin 'critical', 'warning') {
            $replicating = $judged | Where-Object -FilterScript { $_.problem -eq 'replication' -and $_.level -eq $worst.level } |
                Sort-Object -Property $script:ProtectionWorstFirst -Stable | Select-Object -First 1
            if ($null -ne $replicating) { $worst = $replicating }
        }
        if ($null -eq $worst) { $worst = @{ level = 'none'; problem = $null; lag = $null; judgedLag = $null; interval = $null; warnAt = $null; critAt = $null } }
        $level = $worst.level
        if ($synchronous -and $level -notin 'critical', 'warning') { $level = 'synchronous' }
        if ($ownSchedules.Count -and -not $judged.Count) { $level = 'unjudged' }

        $partnerName = [string](Get-FieldValue -Object $collection -Name 'Partner')
        $health = $null
        if ($partnerName) {
            $reported = $partners[$partnerName]
            $health = [ordered]@{
                name   = $partnerName
                paused = if ($null -ne $reported) { [bool](Get-FieldValue -Object $reported -Name 'Paused') } else { $null }
                alive  = if ($null -ne $reported -and $null -ne (Get-FieldValue -Object $reported -Name 'Alive')) { [bool](Get-FieldValue -Object $reported -Name 'Alive') } else { $null }
                array  = $null    # the monitored array that is the partner, and its status: set by Get-FleetProtection
                arrayStatus = $null
            }
        }
        $partnerProblem = if ($null -eq $health) { $null } elseif ($health.paused) { 'partner paused' } elseif ($false -eq $health.alive) { 'partner unreachable' } else { $null }
        $reason = if ($level -in 'critical', 'warning') {
            if ($worst.problem -eq 'snapshots') { 'missed snapshots' }
            elseif ($partnerProblem) { "behind: $partnerProblem" }
            else { 'behind' }
        }
        else { $partnerProblem }

        # Impacted volumes. Online upstream volumes only (an offline volume or a replica isn't exposed here).
        $exposed  = $level -in 'critical', 'warning'
        $members  = @($byCollection[[string](Get-FieldValue -Object $collection -Name 'Name')] | Where-Object -FilterScript { Test-OnlineNonReplicaVolume -Volume $_ } |
                Sort-Object -Property @{ Expression = { [string](Get-FieldValue -Object $_ -Name 'Name') } })
        $margin   = @($judged | Where-Object -FilterScript { $null -ne $_.replication } | ForEach-Object -Process { $_.replication.warnAt } | Measure-Object -Minimum)
        $lastRepl = @($members | ForEach-Object -Process { & $asLong (Get-FieldValue -Object $_ -Name 'LastReplicated') })
        $memberRows = for ($i = 0; $i -lt $members.Count; $i++) {
            $own = $lastRepl[$i]
            $outlier = $false
            if ($null -ne $margin[0].Minimum -and $null -ne $own) {
                $rest = @(for ($j = 0; $j -lt $members.Count; $j++) { if ($j -ne $i -and $null -ne $lastRepl[$j]) { $lastRepl[$j] } })
                $outlier = $rest.Count -gt 0 -and (($rest | Measure-Object -Maximum).Maximum - $own) -gt $margin[0].Minimum
            }
            [ordered]@{
                name    = [string](Get-FieldValue -Object $members[$i] -Name 'Name')
                lag     = if ($outlier) { $now - $own } else { $worst.lag }
                level   = if ($outlier -and $level -notin 'critical', 'warning') { 'warning' } else { $level }
                outlier = $outlier
                impacted = $exposed -or $outlier
            }
        }
        $impacted = @($memberRows | Where-Object -FilterScript { $_.impacted } | ForEach-Object -Process { [ordered]@{ name = $_.name; lag = $_.lag; outlier = $_.outlier } })

        # No volume exposed (the collection is empty, or holds only offline volumes and replicas) is no problem, however
        # late its schedules are: nothing is left unprotected. Only when the volumes were read, so a cache without them isn't taken for empty.
        if ($exposed -and -not $impacted.Count -and $hasVolumes) {
            $level = 'none'
            $worst = @{ level = 'none'; problem = $null; lag = $null; judgedLag = $null; interval = $null; warnAt = $null; critAt = $null }
            $reason = $partnerProblem
        }

        [ordered]@{
            array       = $Array
            name        = Get-FieldValue -Object $collection -Name 'Name'
            partner     = Get-FieldValue -Object $collection -Name 'Partner'
            partnerHealth = $health
            impacted    = $impacted
            members     = @($memberRows)
            memberCount = $members.Count    # online volumes of its own: none, and there is nothing in it to report
            reason      = $reason
            synchronous = $synchronous
            syncState   = if ($synchronous) { Get-FieldValue -Object $collection -Name 'SyncState' } else { $null }
            level       = $level
            # Why a replication problem has no lag: no completed replica was found for the schedule, and what the array does
            # hold for it (its newest snapshot collection, any replication status).
            detail      = $(if ($level -in 'critical', 'warning' -and $worst.problem -eq 'replication' -and $null -eq $worst.lag) {
                    $ns = @($judged | Where-Object -FilterScript { $null -ne $_.replication -and $null -eq $_.replication.lag })[0]
                    $any = if ($null -ne $ns) { $ns.newestAny } else { $null }
                    if ($null -ne $any -and $null -ne $any.At) {
                        'No completed replica found for schedule {0}; its newest snapshot collection is {1} old, replication status "{2}".' -f $ns.name, (Format-DurationText -Seconds ([math]::Max(0, $now - [long]$any.At))), $any.Status
                    }
                    elseif ($null -ne $ns) { 'No completed replica found for schedule {0}, and no snapshot collection of it was found.' -f $ns.name }
                })
            problem     = $worst.problem
            lag         = $worst.lag
            judgedLag   = $worst.judgedLag
            interval    = $worst.interval
            warnAt      = $worst.warnAt
            critAt      = $worst.critAt
            schedules   = $judged
            judgedAt    = $now
            stale       = $false
            lastLevel   = $null
        }
    }
}

# One array's unprotected volumes (see GLOSSARY.md), from what a detail round read (Details.Protection): online
# volumes, not downstream replicas, with no snapshot schedule (in no volume collection, or in one without a schedule
# that keeps snapshots, Test-SnapshotSchedule), connected or not. Each is { name, collection ($null when in none),
# reason (why it has no schedule, as emails and the page say it), usedBytes, connections }, by name. $null when not
# known: protection that couldn't be read, no volume list, or protection read before every volume was kept
# (AllVolumes; until then only those in a collection were).
function Get-UnprotectedVolume {
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)] [object]$Protection)

    $volumes = Get-FieldValue -Object $Protection -Name 'Volumes'
    if ($null -eq $volumes -or -not (Get-FieldValue -Object $Protection -Name 'AllVolumes') -or (Get-FieldValue -Object $Protection -Name 'Error')) { return $null }
    # Each collection's schedules: a snapshot schedule, only ones that keep no snapshots (num_retain 0), or none (no
    # schedule, or only ones that can't run: no period).
    $scheduleOf = @{}
    foreach ($s in @(Get-FieldValue -Object $Protection -Name 'Schedules')) {
        if ($null -eq $s) { continue }
        $id = [string](Get-FieldValue -Object $s -Name 'CollectionId')
        $retain = Get-FieldValue -Object $s -Name 'Retain'
        if (Test-SnapshotSchedule -Schedule $s) { $scheduleOf[$id] = 'snapshots' }
        elseif ($null -ne $retain -and "$retain" -ne '' -and [double]$retain -le 0 -and $scheduleOf[$id] -ne 'snapshots') { $scheduleOf[$id] = 'none kept' }
    }
    $collectionSchedule = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($c in @(Get-FieldValue -Object $Protection -Name 'Collections')) {
        if ($null -ne $c) { $collectionSchedule[[string](Get-FieldValue -Object $c -Name 'Name')] = $scheduleOf[[string](Get-FieldValue -Object $c -Name 'Id')] }
    }
    $unprotected = [System.Collections.Generic.List[object]]::new()
    foreach ($v in @($volumes | Where-Object -FilterScript { Test-OnlineNonReplicaVolume -Volume $_ } |
            Sort-Object -Property @{ Expression = { [string](Get-FieldValue -Object $_ -Name 'Name') } })) {
        $collection = [string](Get-FieldValue -Object $v -Name 'Collection')
        $schedule = if ($collection) { $collectionSchedule[$collection] }
        if ($schedule -eq 'snapshots') { continue }
        $unprotected.Add([ordered]@{
            name        = [string](Get-FieldValue -Object $v -Name 'Name')
            collection  = if ($collection) { $collection } else { $null }
            reason      = if (-not $collection) { 'in no volume collection' }
                          elseif ($schedule -eq 'none kept') { "volume collection $collection's schedules keep no snapshots" }
                          else { "volume collection $collection has no snapshot schedule" }
            usedBytes   = Get-FieldValue -Object $v -Name 'UsedBytes'
            connections = Get-FieldValue -Object $v -Name 'Connections'
        })
    }
    , $unprotected.ToArray()
}

# How one array's unprotected volumes changed between two judgements: -Before, the names unprotected then; -Now,
# the unprotected volumes now (Get-UnprotectedVolume); -Judged, each judged volume's protection by volume key
# (Get-VolumeProtection). Names are compared ignoring case, as the array does. Returns unprotected (the -Now rows
# not unprotected before) and protected ({ name, collection } for each one unprotected before that is in a
# collection judged on a snapshot schedule now; one gone, offline or a replica isn't).
function Get-UnprotectedChange {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Array,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowNull()] [string[]]$Before,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [AllowNull()] [object[]]$Now,
        [Parameter(Mandatory)] [System.Collections.Generic.IDictionary[string, object]]$Judged
    )
    $was = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($name in @($Before)) { if ($name) { [void]$was.Add($name) } }
    $is = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($v in @($Now)) { if ($null -ne $v) { [void]$is.Add([string]$v.name) } }
    $protected = foreach ($name in @($was | Where-Object -FilterScript { -not $is.Contains($_) } | Sort-Object)) {
        $volume = $null
        if ($Judged.TryGetValue((Get-VolumeKey -Array $Array -Name $name), [ref]$volume) -and $volume.Level -notin 'none', 'unread') {
            [ordered]@{ name = $name; collection = $volume.Collection }
        }
    }
    [ordered]@{
        unprotected = @(@($Now) | Where-Object -FilterScript { $null -ne $_ -and -not $was.Contains([string]$_.name) })
        protected   = @($protected)
    }
}

# What protection to keep when a detail round couldn't read it: the last protection that was read, from the
# array's previous Details.Protection (itself, or what it kept). $null when nothing was ever read.
function Get-LastGoodProtection {
    [CmdletBinding()]
    param([AllowNull()] [object]$Previous)
    if ($null -eq $Previous) { return $null }
    if (Get-FieldValue -Object $Previous -Name 'Error') { return Get-FieldValue -Object $Previous -Name 'LastGood' }
    $Previous
}

# What protection to judge unprotected volumes by when a detail round couldn't (Get-UnprotectedVolume knows nothing
# from it: protection or the volume list not read): the last protection that could, from the array's previous
# Details.Protection (itself, or what it kept as LastVolumes). $null when none ever could.
function Get-LastVolumesProtection {
    [CmdletBinding()]
    param([AllowNull()] [object]$Previous)
    if ($null -eq $Previous) { return $null }
    if ($null -ne (Get-UnprotectedVolume -Protection $Previous)) { return $Previous }
    Get-FieldValue -Object $Previous -Name 'LastVolumes'
}

# Every array's judged volume collections, worst first (by $ProtectionLevelRank: critical, warning, Not read, on
# time, synchronous, new, no schedule; then the most overdue for its schedule), each array's unprotected volumes,
# and the arrays whose protection couldn't be read. Judged again only when a detail round has read protection anew,
# so the status poll's counts cost nothing in between.
$fleetProtection = @{ Key = $null; Value = $null }

function Get-FleetProtection {
    [CmdletBinding()]
    param()

    $read = @(foreach ($row in $script:snapshot.Rows) {
        if (-not ($inventory.Name -contains [string]$row.Name)) { continue }
        $protection = Get-FieldValue -Object (Get-FieldValue -Object $row -Name 'Details') -Name 'Protection'
        if ($null -ne $protection) { [pscustomobject]@{ Array = [string]$row.Name; Protection = $protection } }
    })
    # Monitored arrays by group name, to cross-check a replication partner that is one of them: its status here.
    $monitored = @{}
    foreach ($row in $script:snapshot.Rows) {
        $group = [string](Get-FieldValue -Object $row -Name 'GroupName')
        if ($group -and $inventory.Name -contains [string]$row.Name -and -not $monitored.ContainsKey($group)) {
            $monitored[$group] = [pscustomobject]@{ Array = [string]$row.Name; Status = [string](Get-FieldValue -Object $row -Name 'Status') }
        }
    }
    # What was read, the monitored partners' status and the thresholds it's judged by (a restart with new ones judges again).
    $stamps = @($read | ForEach-Object -Process { '{0}@{1}' -f $_.Array, (Get-ProtectionCollectedAt -Protection $_.Protection).ToUnixTimeMilliseconds() })
    $stamps += @($monitored.Keys | Sort-Object | ForEach-Object -Process { '{0}={1}:{2}' -f $_, $monitored[$_].Array, $monitored[$_].Status })
    $key = "$ProtectionWarnFactor/$ProtectionCritFactor/$ProtectionCritHours|" + ($stamps -join '|')
    if ($script:fleetProtection.Key -eq $key -and $null -ne $script:fleetProtection.Value) { return $script:fleetProtection.Value }

    $collections = [System.Collections.Generic.List[object]]::new()
    $errors      = [System.Collections.Generic.List[object]]::new()
    $volumes     = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $unprotected = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $read) {
        # Protection that couldn't be read: its collections are unread, with the level they had when last read
        # (stale), so a read failure never looks like a recovery.
        $readError = Get-FieldValue -Object $item.Protection -Name 'Error'
        # Its unprotected volumes: as last known (stale) when this round couldn't tell them (protection or the volume
        # list not read); an array where they never were known is listed as such, never left out.
        $source = $item.Protection
        $known  = Get-UnprotectedVolume -Protection $source
        if ($null -eq $known) {
            $source = Get-FieldValue -Object $item.Protection -Name 'LastVolumes'
            $known  = if ($null -ne $source) { Get-UnprotectedVolume -Protection $source }
        }
        $unprotected.Add([ordered]@{
            array   = $item.Array
            known   = $null -ne $known
            stale   = -not [object]::ReferenceEquals($source, $item.Protection)
            asOf    = if ($null -ne $known) { (Get-ProtectionCollectedAt -Protection $source).ToUnixTimeSeconds() } else { $null }
            volumes = @($known)
        })
        $judge = $item.Protection
        if ($readError) {
            $errors.Add([ordered]@{ array = $item.Array; error = $readError })
            $judge = Get-FieldValue -Object $item.Protection -Name 'LastGood'
            if ($null -eq $judge) { continue }
        }
        try {
            foreach ($collection in Get-ArrayProtection -Array $item.Array -Protection $judge -WarnFactor $ProtectionWarnFactor -CritFactor $ProtectionCritFactor -CritHours $ProtectionCritHours) {
                # The cross-check: a partner this dashboard monitors, and whether it can read it now. Behind, with the
                # partner reported healthy but down here, the reason says so.
                $partnerRow = if ($null -ne $collection.partnerHealth) { $monitored[[string]$collection.partnerHealth.name] }
                if ($null -ne $partnerRow) {
                    $collection.partnerHealth.array       = $partnerRow.Array
                    $collection.partnerHealth.arrayStatus = $partnerRow.Status
                    if ($collection.reason -eq 'behind' -and $partnerRow.Status -in 'Down', 'Error', 'LoginFailed') { $collection.reason = 'behind: partner array down' }
                }
                if ($readError) {
                    $collection.lastLevel = $collection.level
                    $collection.level     = 'unread'
                    $collection.stale     = $true
                    $collection.error     = $readError
                }
                # Its volumes' lag and level, for the volume list (an unread collection's are Not read too).
                foreach ($member in $collection.members) {
                    $volumes[(Get-VolumeKey -Array $item.Array -Name $member.name)] = [pscustomobject]@{ Lag = $member.lag; Level = $(if ($readError) { 'unread' } else { $member.level }); Collection = $collection.name }
                }
                $collection.Remove('members')
                $collections.Add($collection)
            }
        }
        catch {
            # An unread array is already listed, with the reason it couldn't be read.
            if (-not $readError) { $errors.Add([ordered]@{ array = $item.Array; error = "Protection judgement failed: $($_.Exception.Message)" }) }
        }
    }
    $value = [ordered]@{
        # A hash of what was judged, the same in every process, so a restart alone doesn't make the page refetch.
        version     = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($key)), 0, 8).ToLowerInvariant()
        thresholds  = [ordered]@{ warnFactor = $ProtectionWarnFactor; critFactor = $ProtectionCritFactor; critHours = $ProtectionCritHours }
        collections = @($collections | Sort-Object -Property ($script:ProtectionWorstFirst + @{ Expression = { $_.array } }, @{ Expression = { $_.name } }))
        errors      = $errors.ToArray()
        # Each array's unprotected volumes (Get-UnprotectedVolume), by array: { array, known (never known: no volumes),
        # stale (as last known: this round couldn't tell them), asOf (Unix seconds they were read), volumes }.
        unprotected = @($unprotected | Sort-Object -Property @{ Expression = { $_.array } })
    }
    $script:fleetProtection = @{ Key = $key; Value = $value; Volumes = $volumes }
    $value
}

# Each judged volume's protection, by its volume key (Get-VolumeKey): Lag (seconds, $null when not known), Level
# (its collection's, or warning for one lagging the rest of an otherwise on-time collection) and Collection. Volumes not judged
# (offline, replicas, in no collection) aren't in it.
function Get-VolumeProtection {
    [CmdletBinding()]
    param()
    $null = Get-FleetProtection
    $script:fleetProtection.Volumes
}

# The /api/protection JSON: Get-FleetProtection, its version that of the summary (Get-ProtectionSummary), with each
# silenced collection's silence ({ reason, until, untilDate, set }; one past its until still holds until the
# collection is next judged, Update-ProtectionEvent; untilDate is the day picked, which the page shows as it is).
function Get-ProtectionJson {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    $fleet = Get-FleetProtection
    $value = [ordered]@{}
    foreach ($key in $fleet.Keys) { $value[$key] = $fleet[$key] }
    $value.version = Get-ProtectionVersion -Fleet $fleet
    $value.collections = @(foreach ($c in $fleet.collections) {
        $silence = Get-Silence -Array $c.array -Kind 'protection' -Subject $c.name
        if ($null -eq $silence) { $c; continue }
        $copy = [ordered]@{}
        foreach ($key in $c.Keys) { $copy[$key] = $c[$key] }
        $copy.silence = [ordered]@{
            reason = $silence.reason; until = $silence.until; set = $silence.set
            untilDate = $silence.untilDate
        }
        $copy
    })
    $value | ConvertTo-Json -Depth 6 -Compress
}

# The version the page refetches /api/protection by: what was judged, and the silences.
function Get-ProtectionVersion {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] $Fleet)
    $silenced = Get-SilenceVersion
    if ($silenced) { '{0}-{1}' -f $Fleet.version, $silenced } else { $Fleet.version }
}

# The fleet's protection for the status poll: how many volume collections are at warning and critical, how many
# volumes are unprotected, and a version that changes when any array's protection was read again (the page fetches /api/protection when it does).
function Get-ProtectionSummary {
    [CmdletBinding()]
    param()
    $fleet = Get-FleetProtection
    [ordered]@{
        version  = Get-ProtectionVersion -Fleet $fleet
        critical = @($fleet.collections | Where-Object -FilterScript { $_.level -eq 'critical' }).Count
        warning  = @($fleet.collections | Where-Object -FilterScript { $_.level -eq 'warning' }).Count
        unread   = @($fleet.collections | Where-Object -FilterScript { $_.level -eq 'unread' }).Count
        total    = @($fleet.collections).Count
        errors   = @($fleet.errors).Count
        unprotected = [int](@($fleet.unprotected | ForEach-Object -Process { @($_.volumes).Count }) | Measure-Object -Sum).Sum
    }
}
