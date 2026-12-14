#Requires -Version 7.1

<#
.SYNOPSIS
Checks the schedule judgement behind replication lag: given a schedule, its newest replicated snapshot and "now",
the level and lag it returns.

.DESCRIPTION
Dot-sources src\Common.ps1 and src\Protection.ps1 and calls Get-ScheduleJudgement with fixed times (UTC, so no time zone shifts in
the expectations). One line per problem; exits with 1 if it found any.

.EXAMPLE
.\tests\Test-ProtectionSchedule.ps1
#>

[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$source = Join-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -ChildPath 'src'
. (Join-Path -Path $source -ChildPath 'Common.ps1')
. (Join-Path -Path $source -ChildPath 'Protection.ps1')

$problems = [System.Collections.Generic.List[string]]::new()
$checks   = 0
$utc      = [System.TimeZoneInfo]::Utc

# Unix seconds of a UTC time written as 'yyyy-MM-dd HH:mm'. 2026-12-14 is a Monday.
function At {
    param([string]$Text)
    [DateTimeOffset]::ParseExact($Text, 'yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal).ToUnixTimeSeconds()
}

function New-Schedule {
    param([double]$Period = 1, [string]$Unit = 'hours', [int]$From = 0, [int]$Until = 86399, [string]$Days = 'all', [int]$Every = 1)
    [pscustomobject]@{ Period = $Period; PeriodUnit = $Unit; AtTime = $From; UntilTime = $Until; Days = $Days; ReplicateEvery = $Every }
}

# Judges -Schedule at -Now with the last replica at -Replicated, and checks the level (and the lag, in hours, when given).
function Test-Judgement {
    param([string]$Case, $Schedule, [string]$Replicated, [string]$Now, [string]$Level, [double]$LagHours = -1, [hashtable]$Options = @{},
          [System.TimeZoneInfo]$Zone = $utc, [string]$Created)
    $script:checks++
    $last = if ($Replicated) { At $Replicated } else { $null }
    if ($Created) { $Options = $Options + @{ Created = At $Created } }
    try { $got = Get-ScheduleJudgement -Schedule $Schedule -Last $last -Now (At $Now) -TimeZone $Zone @Options }
    catch { $script:problems.Add("${Case}: $($_.Exception.Message)"); return }
    if ($got.Level -ne $Level) { $script:problems.Add("${Case}: level is $($got.Level), expected $Level (judged lag $($got.JudgedLag) s)") }
    if ($LagHours -ge 0 -and $got.Lag -ne [long]($LagHours * 3600)) { $script:problems.Add("${Case}: lag is $($got.Lag) s, expected $($LagHours * 3600)") }
}

# ----- Days and hours --------------------------------------------------------------------------------------
# Hourly, 08:00 to 18:00, weekdays: the weekend isn't lag.
$weekdays = New-Schedule -From 28800 -Until 64800 -Days 'monday,tuesday,wednesday,thursday,friday'
Test-Judgement 'Weekday schedule on Monday morning' $weekdays '2026-12-11 18:00' '2026-12-14 08:30' ok 62.5
Test-Judgement 'Weekday schedule, Monday 08:00-10:00 missed' $weekdays '2026-12-11 18:00' '2026-12-14 10:30' warning 64.5
Test-Judgement 'Weekday schedule, Monday morning all missed' $weekdays '2026-12-11 18:00' '2026-12-14 13:30' critical
Test-Judgement 'Weekday schedule on Saturday' $weekdays '2026-12-11 18:00' '2026-12-12 20:00' ok

# Hourly, 22:00 to 02:00: the runs after midnight belong to the evening before.
$night = New-Schedule -From 79200 -Until 7200
Test-Judgement 'Night window, just after midnight' $night '2026-12-15 01:00' '2026-12-15 01:30' ok 0.5
Test-Judgement 'Night window, during the day' $night '2026-12-15 02:00' '2026-12-15 12:00' ok 10
Test-Judgement 'Night window, 22:00 missed' $night '2026-12-15 02:00' '2026-12-15 23:30' warning
$mondayNight = New-Schedule -From 79200 -Until 7200 -Days 'monday'
Test-Judgement 'Monday-night window, Tuesday 00:00 missed' $mondayNight '2026-12-14 23:00' '2026-12-15 01:30' warning
Test-Judgement 'Monday-night window, Tuesday afternoon' $mondayNight '2026-12-15 02:00' '2026-12-15 15:00' ok

# ----- Replicate every Nth snapshot ------------------------------------------------------------------------
# Hourly snapshots, every 4th replicated: replication is every 4 hours, warning above 8.
$every4 = New-Schedule -Every 4
Test-Judgement 'Replicate every 4, 5 hours ago' $every4 '2026-12-14 03:00' '2026-12-14 08:00' ok 5
Test-Judgement 'Replicate every 4, 8 hours ago' $every4 '2026-12-14 00:00' '2026-12-14 08:00' ok 8
Test-Judgement 'Replicate every 4, 9 hours ago' $every4 '2026-12-14 00:00' '2026-12-14 09:00' warning 9

# ----- Thresholds ------------------------------------------------------------------------------------------
# Every 6 hours: warning above 12 hours, critical above 24 (4 x 6, and the 24-hour cap).
$six = New-Schedule -Period 6
Test-Judgement 'Six-hourly at exactly 2x' $six '2026-12-13 12:00' '2026-12-14 00:00' ok 12
Test-Judgement 'Six-hourly just over 2x' $six '2026-12-13 12:00' '2026-12-14 00:01' warning
Test-Judgement 'Six-hourly at 14 hours' $six '2026-12-13 10:00' '2026-12-14 00:00' warning 14
Test-Judgement 'Six-hourly at exactly 4x' $six '2026-12-13 00:00' '2026-12-14 00:00' warning 24
Test-Judgement 'Six-hourly just over 4x' $six '2026-12-13 00:00' '2026-12-14 00:01' critical
Test-Judgement 'Factors are parameters' $six '2026-12-13 10:00' '2026-12-14 00:00' ok 14 @{ WarnFactor = 3 }

# ----- The 24-hour cap -------------------------------------------------------------------------------------
# Schedules replicating more often than every 12 hours (half of -CritHours) are critical above 24 hours, sooner
# than 4x when that's longer. Every 12 hours or less often, the cap is 48 hours (twice -CritHours), as for daily.
# Every 8 hours: 4x is 32 hours, but critical comes at 24.
$eight = New-Schedule -Period 8
Test-Judgement '8-hourly at 24 hours' $eight '2026-12-13 00:00' '2026-12-14 00:00' warning 24
Test-Judgement '8-hourly just over 24 hours' $eight '2026-12-13 00:00' '2026-12-14 00:01' critical
Test-Judgement '8-hourly, cap is a parameter' $eight '2026-12-13 00:00' '2026-12-14 00:01' warning -1 @{ CritHours = 30 }
# Every 11 hours: still under 12, so critical above 24 hours.
$eleven = New-Schedule -Period 11
Test-Judgement '11-hourly just over 24 hours' $eleven '2026-12-12 00:00' '2026-12-13 00:01' critical
# Every 12 hours: warning above 24 hours, critical above 48.
$twelve = New-Schedule -Period 12
Test-Judgement '12-hourly just over 24 hours' $twelve '2026-12-12 00:00' '2026-12-13 00:01' warning 24.0166666666667
Test-Judgement '12-hourly at 48 hours' $twelve '2026-12-12 00:00' '2026-12-14 00:00' warning 48
Test-Judgement '12-hourly just over 48 hours' $twelve '2026-12-12 00:00' '2026-12-14 00:01' critical
Test-Judgement '12-hourly at 40 hours' $twelve '2026-12-12 00:00' '2026-12-13 16:01' warning
Test-Judgement '12-hourly at 40 hours, cap follows the parameter (twice 20)' $twelve '2026-12-12 00:00' '2026-12-13 16:01' critical -1 @{ CritHours = 20 }
# Every schedule has a warning before critical: where 2x the interval would reach critical (daily, weekly), warning
# comes halfway between the interval and critical instead.
# Daily: critical above 48 hours, warning above 36 (halfway from 24), so one late replica isn't critical.
$daily = New-Schedule -Period 1 -Unit 'days'
Test-Judgement 'Daily at 25 hours' $daily '2026-12-13 00:00' '2026-12-14 01:00' ok 25
Test-Judgement 'Daily at 36 hours' $daily '2026-12-12 00:00' '2026-12-13 12:00' ok 36
Test-Judgement 'Daily just over 36 hours' $daily '2026-12-12 00:00' '2026-12-13 12:01' warning
Test-Judgement 'Daily at 2 days' $daily '2026-12-12 00:00' '2026-12-14 00:00' warning 48
Test-Judgement 'Daily just over 2 days' $daily '2026-12-12 00:00' '2026-12-14 00:01' critical
# Weekly: critical above 2 weeks, warning above 10.5 days.
$weekly = New-Schedule -Period 1 -Unit 'weeks'
Test-Judgement 'Weekly at 10.5 days' $weekly '2026-11-29 00:00' '2026-12-09 12:00' ok 252
Test-Judgement 'Weekly just over 10.5 days' $weekly '2026-11-29 00:00' '2026-12-09 12:01' warning
Test-Judgement 'Weekly at 2 weeks' $weekly '2026-11-29 00:00' '2026-12-13 00:00' warning 336
# A warning factor that reaches critical: 8-hourly at 3x is 24 hours, so warning comes at 16.
Test-Judgement '8-hourly, warning factor at the cap' $eight '2026-12-13 00:00' '2026-12-13 16:01' warning -1 @{ WarnFactor = 3 }
Test-Judgement 'Weekly just over 2 weeks' $weekly '2026-11-29 00:00' '2026-12-13 00:01' critical

# ----- Daylight saving ------------------------------------------------------------------------------------
# On the array's clock (Pacific Time). Times below are UTC; levels follow the real time elapsed.
$pacific = [System.TimeZoneInfo]::FindSystemTimeZoneById('America/Los_Angeles')
# 2026-03-08: 02:00 doesn't exist (01:59 PST -> 03:00 PDT), so there's no 02:00 run. Hourly, every 4th replicated:
# after a replica at 00:00 PST (08:00Z), the 4th run is 05:00 PDT (12:00Z). At 15:30Z, 7.5 hours on, it's on time.
$springEvery4 = New-Schedule -Every 4
Test-Judgement 'Spring forward, skipped hour not counted' $springEvery4 '2026-03-08 08:00' '2026-03-08 15:30' ok 7.5 -Zone $pacific
Test-Judgement 'Spring forward, 8.5 hours on' $springEvery4 '2026-03-08 08:00' '2026-03-08 16:30' warning 8.5 -Zone $pacific
# 2026-11-01: 01:00 happens twice (PDT, then PST). Its run is the first one, 08:00Z. After a replica at 00:00 PDT
# (07:00Z), at 11:30Z, 4.5 hours on, an hourly schedule is critical (above 4 hours).
Test-Judgement 'Fall back, repeated hour at its first time' (New-Schedule) '2026-11-01 07:00' '2026-11-01 11:30' critical 4.5 -Zone $pacific
Test-Judgement 'Fall back, 3.5 hours on' (New-Schedule) '2026-11-01 07:00' '2026-11-01 10:30' warning 3.5 -Zone $pacific

# ----- Never replicated ------------------------------------------------------------------------------------
Test-Judgement 'No replicated snapshot' $six '' '2026-12-14 00:00' critical

# ----- New schedules ---------------------------------------------------------------------------------------
# A schedule with nothing taken yet isn't judged until its first expected run plus the warning margin. Six-hourly,
# created at 01:00: its first run is 06:00, and it would turn amber 6 hours after that (12 hours of judged lag).
Test-Judgement 'New schedule before its first run' $six '' '2026-12-14 03:00' new -Created '2026-12-14 01:00'
Test-Judgement 'New schedule, first run missed, within the margin' $six '' '2026-12-14 12:00' new -Created '2026-12-14 01:00'
Test-Judgement 'New schedule, past the margin' $six '' '2026-12-14 12:01' warning -Created '2026-12-14 01:00'
Test-Judgement 'New schedule, long past the margin' $six '' '2026-12-15 01:00' critical -Created '2026-12-14 01:00'
# Replicating every 4th of hourly snapshots: the first replica is due at the 4th run (05:00), amber after 09:00.
Test-Judgement 'New schedule, replicate every 4, first replica not yet due' $every4 '' '2026-12-14 04:30' new -Created '2026-12-14 01:00'
Test-Judgement 'New schedule, replicate every 4, within the margin' $every4 '' '2026-12-14 09:00' new -Created '2026-12-14 01:00'
Test-Judgement 'New schedule, replicate every 4, past the margin' $every4 '' '2026-12-14 09:01' warning -Created '2026-12-14 01:00'
# A weekday schedule created on Friday evening isn't judged over the weekend.
Test-Judgement 'New weekday schedule over the weekend' $weekdays '' '2026-12-13 12:00' new -Created '2026-12-11 19:00'
Test-Judgement 'New weekday schedule, Monday morning missed' $weekdays '' '2026-12-14 10:30' warning -Created '2026-12-11 19:00'
# Once something was taken, the schedule is judged as usual.
Test-Judgement 'Schedule with a replica is judged, however new' $six '2026-12-14 06:00' '2026-12-14 19:00' warning -Created '2026-12-14 01:00'

# ----- Missed snapshots ------------------------------------------------------------------------------------
# -Snapshots judges the newest snapshot by the same rule against the snapshot period, ignoring replicate-every.
Test-Judgement 'Snapshots, hourly with every 4th replicated, 2 hours old' $every4 '2026-12-14 06:00' '2026-12-14 08:00' ok 2 @{ Snapshots = $true }
Test-Judgement 'Snapshots, hourly with every 4th replicated, 3 hours old' $every4 '2026-12-14 05:00' '2026-12-14 08:00' warning 3 @{ Snapshots = $true }
Test-Judgement 'Snapshots, hourly, 5 hours old' (New-Schedule) '2026-12-14 03:00' '2026-12-14 08:00' critical 5 @{ Snapshots = $true }
Test-Judgement 'Snapshots, weekday schedule on Monday morning' $weekdays '2026-12-11 18:00' '2026-12-14 08:30' ok -1 @{ Snapshots = $true }
Test-Judgement 'Snapshots, none taken by a new schedule' (New-Schedule) '' '2026-12-14 02:00' new -1 @{ Snapshots = $true } -Created '2026-12-14 00:30'

if ($problems.Count) {
    $problems | ForEach-Object -Process { Write-Warning $_ }
    Write-Host "$($problems.Count) problem(s) found in $checks checks." -ForegroundColor Red
    exit 1
}
Write-Host "OK: $checks schedule judgements." -ForegroundColor Green
