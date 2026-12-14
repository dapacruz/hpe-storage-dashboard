# Protection judgement: each schedule's replication lag, against how often and when the schedule replicates.
# Dot-sourced by Start-HPEStorageDashboard.ps1 into its script scope: it uses that script's parameters
# and shares its $script: state, so files load in the order listed there. Get-ScheduleJudgement is pure (no I/O,
# no clock), so tests\Test-ProtectionSchedule.ps1 dot-sources this file (and Common.ps1) on its own.

$ScheduleUnitSeconds = @{ minutes = 60; hours = 3600; days = 86400; weeks = 604800 }

# One schedule's replication judgement at -Now (Unix seconds).
#
# The schedule replicates every ReplicateEvery-th snapshot, so its replication interval is Period x ReplicateEvery.
# Its snapshots run from AtTime to UntilTime (seconds after midnight; an UntilTime before AtTime runs past midnight
# into the next day) on its Days, in the array's -TimeZone. The replica that should follow the newest one is due
# at the ReplicateEvery-th run after it. Until then nothing is late; after it, the judged lag is the time since it
# was due plus one interval, which is the plain lag on a schedule that runs around the clock, and leaves out the
# hours and days the schedule doesn't run (a weekday schedule isn't behind on Monday morning).
#
# Levels: warning above -WarnFactor x the interval; critical above -CritFactor x the interval or -CritHours,
# whichever is sooner. Schedules replicating every -CritHours / 2 or less often (12 hours by default) are capped at
# twice -CritHours instead (48 hours), and critical never comes sooner than warning. Every schedule has a warning
# before critical: where the warning would come at or after critical, it comes halfway between the interval and
# critical instead. So a 12-hourly schedule is amber above 24 hours and red above 48, a daily one amber above 36
# and red above 48, a weekly one amber above 10.5 days and red above 2 weeks.
# No replicated snapshot at all is critical.
#
# Returns Level (ok | warning | critical), Lag (seconds since the newest replica, $null without one), JudgedLag,
# Interval, WarnAt and CritAt (seconds of judged lag), and Due (Unix seconds the next replica was due, or $null).
function Get-ScheduleJudgement {
    [CmdletBinding()]
    param(
        # Period, PeriodUnit (minutes | hours | days | weeks), AtTime, UntilTime, Days ('all' or a comma-separated
        # list of weekday names) and ReplicateEvery.
        [Parameter(Mandatory)]
        [object]$Schedule,

        # Creation time of the newest replicated snapshot collection (Unix seconds), $null when there is none.
        [AllowNull()]
        [Nullable[long]]$LastReplicated,

        [Parameter(Mandatory)]
        [long]$Now,

        [System.TimeZoneInfo]$TimeZone = [System.TimeZoneInfo]::Local,

        [double]$WarnFactor = 2,

        [double]$CritFactor = 4,

        [double]$CritHours = 24
    )

    $field  = { param($Name) Get-FieldValue -Object $Schedule -Name $Name }
    $period = [double](& $field 'Period') * [double]$script:ScheduleUnitSeconds[[string](& $field 'PeriodUnit')]
    if ($period -le 0) { throw "Schedule has no period ($(& $field 'Period') $(& $field 'PeriodUnit'))." }
    $every    = [math]::Max(1, [int](& $field 'ReplicateEvery'))
    $interval = $period * $every
    $warnAt   = $WarnFactor * $interval
    $capHours = if ($interval -ge $CritHours * 3600 / 2) { 2 * $CritHours } else { $CritHours }
    $critAt   = [math]::Max($warnAt, [math]::Min($CritFactor * $interval, $capHours * 3600))
    if ($warnAt -ge $critAt) { $warnAt = ($interval + $critAt) / 2 }

    $result = [ordered]@{ Level = 'critical'; Lag = $null; JudgedLag = $null; Interval = $interval; WarnAt = $warnAt; CritAt = $critAt; Due = $null }
    if ($null -eq $LastReplicated) { return [pscustomobject]$result }

    $last = [long]$LastReplicated
    $result.Lag = $Now - $last
    $due = Get-ScheduleRun -Schedule $Schedule -After $last -Count $every -Until $Now -TimeZone $TimeZone
    $result.Due = $due
    $judged = if ($null -eq $due) { [math]::Min($Now - $last, $interval) } else { [math]::Max(0, $Now - $due + $interval) }
    $result.JudgedLag = $judged
    $result.Level = if ($judged -gt $critAt) { 'critical' } elseif ($judged -gt $warnAt) { 'warning' } else { 'ok' }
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

$ProtectionLevelRank = @{ critical = 0; warning = 1; ok = 2; none = 3 }

# Sort-Object properties that put judged items (schedules or volume collections: level, judgedLag, critAt) worst
# first: by level, then by how far the judged lag has gone towards critical (never replicated counts as furthest).
$ProtectionWorstFirst = @(
    @{ Expression = { $script:ProtectionLevelRank[$_.level] } }
    @{ Expression = { if ($null -ne $_.judgedLag -and $_.critAt) { $_.judgedLag / $_.critAt } elseif ($_.level -ne 'none') { [double]::MaxValue } else { 0 } }; Descending = $true }
)

# One array's volume collections judged from what its last detail round read (Details.Protection), as of that
# round: each collection's level is its worst replicating schedule's (none when nothing replicates), with that
# schedule's lag. Collections holding only downstream replicas are the partner's to judge and are left out.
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
    $schedules = @(Get-FieldValue -Object $Protection -Name 'Schedules') | Where-Object -FilterScript { $null -ne $_ }

    foreach ($collection in @(Get-FieldValue -Object $Protection -Name 'Collections')) {
        if ($null -eq $collection) { continue }
        $volumes  = Get-FieldValue -Object $collection -Name 'Volumes'
        $upstream = Get-FieldValue -Object $collection -Name 'Upstream'
        if ($null -ne $volumes -and [int]$volumes -gt 0 -and [int]$upstream -eq 0) { continue }
        $id = [string](Get-FieldValue -Object $collection -Name 'Id')

        $judged = @(foreach ($schedule in @($schedules | Where-Object -FilterScript { [string](Get-FieldValue -Object $_ -Name 'CollectionId') -eq $id })) {
            if (-not (Get-FieldValue -Object $schedule -Name 'Partner')) { continue }
            $last = Get-FieldValue -Object $schedule -Name 'LastReplicated'
            $judgement = Get-ScheduleJudgement -Schedule $schedule -LastReplicated $(if ($null -ne $last) { [long]$last } else { $null }) -Now $now `
                -TimeZone $zone -WarnFactor $WarnFactor -CritFactor $CritFactor -CritHours $CritHours
            [ordered]@{
                name      = Get-FieldValue -Object $schedule -Name 'Name'
                partner   = Get-FieldValue -Object $schedule -Name 'Partner'
                level     = $judgement.Level
                lag       = $judgement.Lag
                judgedLag = $judgement.JudgedLag
                interval  = $judgement.Interval
                warnAt    = $judgement.WarnAt
                critAt    = $judgement.CritAt
            }
        })
        $worst = $judged | Sort-Object -Property $script:ProtectionWorstFirst | Select-Object -First 1
        if ($null -eq $worst) { $worst = @{ level = 'none'; lag = $null; judgedLag = $null; interval = $null; warnAt = $null; critAt = $null } }
        [ordered]@{
            array     = $Array
            name      = Get-FieldValue -Object $collection -Name 'Name'
            partner   = Get-FieldValue -Object $collection -Name 'Partner'
            level     = $worst.level
            lag       = $worst.lag
            judgedLag = $worst.judgedLag
            interval  = $worst.interval
            warnAt    = $worst.warnAt
            critAt    = $worst.critAt
            schedules = $judged
            judgedAt  = $now
        }
    }
}

# Every array's judged volume collections, worst first (critical, warning, on time, not replicated; then the most
# overdue for its schedule), and the arrays whose protection couldn't be read. Judged again only when a detail
# round has read protection anew, so the status poll's counts cost nothing in between.
$fleetProtection = @{ Key = $null; Value = $null }

function Get-FleetProtection {
    [CmdletBinding()]
    param()

    $read = @(foreach ($row in $script:snapshot.Rows) {
        if (-not ($inventory.Name -contains [string]$row.Name)) { continue }
        $protection = Get-FieldValue -Object (Get-FieldValue -Object $row -Name 'Details') -Name 'Protection'
        if ($null -ne $protection) { [pscustomobject]@{ Array = [string]$row.Name; Protection = $protection } }
    })
    # What was read, and the thresholds it's judged by (a restart with new ones judges again).
    $stamps = @($read | ForEach-Object -Process { '{0}@{1}' -f $_.Array, (Get-ProtectionCollectedAt -Protection $_.Protection).ToUnixTimeMilliseconds() })
    $key = "$ProtectionWarnFactor/$ProtectionCritFactor/$ProtectionCritHours|" + ($stamps -join '|')
    if ($script:fleetProtection.Key -eq $key -and $null -ne $script:fleetProtection.Value) { return $script:fleetProtection.Value }

    $collections = [System.Collections.Generic.List[object]]::new()
    $errors      = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $read) {
        $readError = Get-FieldValue -Object $item.Protection -Name 'Error'
        if ($readError) { $errors.Add([ordered]@{ array = $item.Array; error = $readError }); continue }
        try {
            foreach ($collection in Get-ArrayProtection -Array $item.Array -Protection $item.Protection -WarnFactor $ProtectionWarnFactor -CritFactor $ProtectionCritFactor -CritHours $ProtectionCritHours) {
                $collections.Add($collection)
            }
        }
        catch { $errors.Add([ordered]@{ array = $item.Array; error = "Protection judgement failed: $($_.Exception.Message)" }) }
    }
    $value = [ordered]@{
        # A hash of what was judged, the same in every process, so a restart alone doesn't make the page refetch.
        version     = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($key)), 0, 8).ToLowerInvariant()
        thresholds  = [ordered]@{ warnFactor = $ProtectionWarnFactor; critFactor = $ProtectionCritFactor; critHours = $ProtectionCritHours }
        collections = @($collections | Sort-Object -Property ($script:ProtectionWorstFirst + @{ Expression = { $_.array } }, @{ Expression = { $_.name } }))
        errors      = $errors.ToArray()
    }
    $script:fleetProtection = @{ Key = $key; Value = $value }
    $value
}

# The /api/protection JSON.
function Get-ProtectionJson {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    Get-FleetProtection | ConvertTo-Json -Depth 6 -Compress
}

# The fleet's protection for the status poll: how many volume collections are at warning and critical, and a
# version that changes when any array's protection was read again (the page fetches /api/protection when it does).
function Get-ProtectionSummary {
    [CmdletBinding()]
    param()
    $fleet = Get-FleetProtection
    [ordered]@{
        version  = $fleet.version
        critical = @($fleet.collections | Where-Object -FilterScript { $_.level -eq 'critical' }).Count
        warning  = @($fleet.collections | Where-Object -FilterScript { $_.level -eq 'warning' }).Count
        total    = @($fleet.collections).Count
        errors   = @($fleet.errors).Count
    }
}
