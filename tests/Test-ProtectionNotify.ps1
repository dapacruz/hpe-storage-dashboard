#Requires -Version 7.1

<#
.SYNOPSIS
Checks which protection events go into an email: the repeat window, what a queue too long to send forgets, and a
collection losing its snapshot schedules.

.DESCRIPTION
Dot-sources src\Common.ps1, src\Protection.ps1 and src\Events.ps1 (with email off, then a notification state of its
own, no relay), and calls Add-NotificationEvent as a round does. One line per problem; exits with 1 if it found any.

.EXAMPLE
.\tests\Test-ProtectionNotify.ps1
#>

[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# The server's parameters Events.ps1 reads as it loads: no event file, email off.
$EventFile = $null; $SmtpServer = $null; $MailTo = $null; $NotifyRepeatMinutes = 60

$source = Join-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -ChildPath 'src'
. (Join-Path -Path $source -ChildPath 'Common.ps1')
. (Join-Path -Path $source -ChildPath 'Protection.ps1')
. (Join-Path -Path $source -ChildPath 'Events.ps1')

# No silences; a logged warning or error is a failure here.
function Get-Silence { $null }
function Write-DashboardLog { param($Message, $Level) if ($Level) { throw "Logged: $Message" } }

$problems = [System.Collections.Generic.List[string]]::new()

# A fresh notification state: email on for every kind, at warning, nothing sent yet.
function Reset-Notify {
    $script:notify = [pscustomobject]@{
        Kinds = $script:EventKinds; Critical = $false; Pending = $null
        Queue = [System.Collections.Generic.List[object]]::new()
        Recent = [System.Collections.Generic.Dictionary[string, datetime]]::new([System.StringComparer]::OrdinalIgnoreCase)
        Notified = [System.Collections.Generic.Dictionary[string, datetime]]::new([System.StringComparer]::OrdinalIgnoreCase)
    }
    foreach ($kept in 'emailed', 'emailedVolumes') { $script:protectionAlerts[$kept].Clear() }
}

# Offers an event to the next email, as a round does; returns whether it went in.
function Send-Event {
    param([string]$Kind = 'protection', [string]$Level, [string]$Text, [string]$Volume, [string]$Subject)
    $entry = New-DashboardEvent -Array 'a' -Kind $Kind -Level $Level -Text $Text -Volume $Volume -Subject $Subject
    Add-NotificationEvent -Entry $entry
    $script:notify.Queue -contains $entry
}

# The repeat window holds back the same text for an array within -NotifyRepeatMinutes, but not protection events,
# which are recorded on changes only: a volume unprotected, protected, unprotected and protected again within the
# hour sends all four, so the last email always says how it is.
Reset-Notify
$sent = @(
    Send-Event -Level warn -Text 'v1: unprotected, in no volume collection' -Volume 'v1'
    Send-Event -Level ok -Text 'v1: protected, in volume collection vc' -Volume 'v1'
    Send-Event -Level warn -Text 'v1: unprotected, in no volume collection' -Volume 'v1'
    Send-Event -Level ok -Text 'v1: protected, in volume collection vc' -Volume 'v1'
) -join ','
if ($sent -ne 'True,True,True,True') { $problems.Add("A volume unprotected and protected twice within the repeat window went into email $sent, expected True,True,True,True") }
$sent = @(
    Send-Event -Level warn -Text 'vc: On time -> Warning (behind)' -Subject 'vc'
    Send-Event -Level ok -Text 'vc: Warning -> On time' -Subject 'vc'
    Send-Event -Level warn -Text 'vc: On time -> Warning (behind)' -Subject 'vc'
) -join ','
if ($sent -ne 'True,True,True') { $problems.Add("A volume collection going to warning twice within the repeat window went into email $sent, expected True,True,True") }
$sent = @(
    Send-Event -Kind alarm -Level warn -Text 'Disk failed'
    Send-Event -Kind alarm -Level warn -Text 'Disk failed'
) -join ','
if ($sent -ne 'True,False') { $problems.Add("The same alarm twice within the repeat window went into email $sent, expected True,False (the window still holds for other kinds)") }

# A queue past 200 drops its oldest: a protection problem dropped was never emailed, so its recovery isn't news;
# one emailed before keeps that (its level as then emailed).
Reset-Notify
$null = Send-Event -Level warn -Text 'vc: On time -> Warning (behind)' -Subject 'vc'
$script:notify.Queue.Clear()    # sent
$null = Send-Event -Level crit -Text 'vc: Warning -> Critical (behind)' -Subject 'vc'
$null = Send-Event -Level warn -Text 'v1: unprotected, in no volume collection' -Volume 'v1'
for ($i = 0; $i -lt 200; $i++) { $null = Send-Event -Kind alarm -Level warn -Text "Alarm $i" }
$left = @($script:notify.Queue | Where-Object -FilterScript { $_.kind -eq 'protection' }).Count
if ($left -ne 0) { $problems.Add("A queue past 200 kept $left protection event(s), expected the two oldest dropped") }
$was = if ($script:protectionAlerts.emailed.ContainsKey('a|vc')) { $script:protectionAlerts.emailed['a|vc'] } else { 'nothing' }
if ($was -ne 'warning') { $problems.Add("vc's critical dropped from the queue leaves it emailed as '$was', expected 'warning' (as emailed before)") }
if ($script:protectionAlerts.emailedVolumes.ContainsKey('a|v1')) { $problems.Add('v1 dropped from the queue still counts as emailed') }
if (Send-Event -Level ok -Text 'v1: protected, in volume collection vc' -Volume 'v1') { $problems.Add("v1's recovery went into email though its warning was dropped, never sent") }

# The oldest dropped while a later event about the same volume waits: the later one now carries what was emailed
# before both, so v1's last warning (still to be sent) keeps it emailed, and its recovery is news.
Reset-Notify
$null = Send-Event -Level warn -Text 'v1: unprotected, in no volume collection' -Volume 'v1'
$null = Send-Event -Level ok -Text 'v1: protected, in volume collection vc' -Volume 'v1'
$null = Send-Event -Level warn -Text 'v1: unprotected, in no volume collection' -Volume 'v1'
for ($i = 0; $i -lt 198; $i++) { $null = Send-Event -Kind alarm -Level warn -Text "Alarm $i" }
$queued = @($script:notify.Queue | Where-Object -FilterScript { $_.kind -eq 'protection' } | ForEach-Object -Process { $_.level }) -join ','
if ($queued -ne 'ok,warn') { $problems.Add("After dropping v1's first warning the queue holds v1's '$queued', expected 'ok,warn'") }
if (-not $script:protectionAlerts.emailedVolumes.ContainsKey('a|v1')) { $problems.Add("v1's first warning dropped while its last one still waits forgot that v1 is emailed") }
# Now the recovery and the last warning dropped too: nothing about v1 is sent, so nothing counts as emailed.
for ($i = 0; $i -lt 2; $i++) { $null = Send-Event -Kind alarm -Level warn -Text "More $i" }
if (@($script:notify.Queue | Where-Object -FilterScript { $_.kind -eq 'protection' }).Count) { $problems.Add('v1 still has events queued after 200 later ones') }
if ($script:protectionAlerts.emailedVolumes.ContainsKey('a|v1')) { $problems.Add("v1's warning, recovery and warning all dropped unsent still leave it emailed") }

# A collection: emailed at warning, then critical and warning again queued; dropping the critical keeps warning
# emailed (the later warning still waits); dropping that too leaves it as emailed before both: warning.
Reset-Notify
$null = Send-Event -Level warn -Text 'vc: On time -> Warning (behind)' -Subject 'vc'
$script:notify.Queue.Clear()    # sent
$null = Send-Event -Level crit -Text 'vc: Warning -> Critical (behind)' -Subject 'vc'
$null = Send-Event -Level warn -Text 'vc: Critical -> Warning (behind)' -Subject 'vc'
for ($i = 0; $i -lt 199; $i++) { $null = Send-Event -Kind alarm -Level warn -Text "Alarm $i" }
$was = if ($script:protectionAlerts.emailed.ContainsKey('a|vc')) { $script:protectionAlerts.emailed['a|vc'] } else { 'nothing' }
if ($was -ne 'warning') { $problems.Add("vc's critical dropped while its next warning waits leaves it emailed as '$was', expected 'warning'") }
$null = Send-Event -Kind alarm -Level warn -Text 'One more'
$was = if ($script:protectionAlerts.emailed.ContainsKey('a|vc')) { $script:protectionAlerts.emailed['a|vc'] } else { 'nothing' }
if ($was -ne 'warning') { $problems.Add("vc's critical and warning both dropped leave it emailed as '$was', expected 'warning' (as emailed before them)") }

# A late collection that loses its snapshot schedules is a warning saying so, not back on time: a synchronous one too,
# which stays judged synchronous; and at -NotifyLevel Critical it's sent when the last email said critical, so that
# doesn't stand. A synchronous collection that still has its schedules is back on time.
$script:silences = @{}
function Get-VolumeProtection { @{} }
function Update-Collection {
    param([string]$Was, [string]$Level, [object[]]$Schedules, [switch]$Critical)
    Reset-Notify
    $script:notify.Critical = [bool]$Critical
    $script:protectionAlerts.levels.Clear()
    $script:protectionAlerts.baseline['a'] = 1
    $script:protectionAlerts.emailed['a|vc'] = $Was
    $previous = @{ collections = @(@{ array = 'a'; name = 'vc'; level = $Was }); unprotected = @() }
    $collection = @{ array = 'a'; name = 'vc'; level = $Level; schedules = $Schedules; reason = $null; impacted = @(); lag = $null }
    Update-ProtectionEvent -Previous $previous -Current @{ collections = @($collection); unprotected = @() }
    @($script:notify.Queue | ForEach-Object -Process { '{0} {1}' -f $_.level, $_.text }) -join ', '
}
$unscheduled = 'warn vc: {0} -> no snapshot schedule (its volumes are unprotected)'
foreach ($case in @(
        @{ Label = 'no schedule'; Run = @{ Was = 'warning'; Level = 'none'; Schedules = @() }; Want = $unscheduled -f 'Warning' }
        @{ Label = 'synchronous, no schedule'; Run = @{ Was = 'warning'; Level = 'synchronous'; Schedules = @() }; Want = $unscheduled -f 'Warning' }
        @{ Label = 'synchronous, scheduled'; Run = @{ Was = 'warning'; Level = 'synchronous'; Schedules = @(@{ name = 's' }) }; Want = 'ok vc: Warning -> On time' }
        @{ Label = 'schedules not judged'; Run = @{ Was = 'warning'; Level = 'unjudged'; Schedules = @() }; Want = '' }
        @{ Label = 'critical, no schedule, at Critical'; Run = @{ Was = 'critical'; Level = 'none'; Schedules = @(); Critical = $true }; Want = $unscheduled -f 'Critical' }
        @{ Label = 'warning, no schedule, at Critical'; Run = @{ Was = 'warning'; Level = 'none'; Schedules = @(); Critical = $true }; Want = '' }
    )) {
    $run = $case.Run
    $got = Update-Collection @run
    if ($got -ne $case.Want) { $problems.Add("$($case.Label): emailed '$got', expected '$($case.Want)'") }
}

# A round that can't judge a collection's schedules keeps its level, so the next judged one, still late, isn't news.
$null = Update-Collection -Was warning -Level unjudged -Schedules @()
$script:protectionAlerts.levels['a|vc'] = 'warning'    # as the round that judged it late left it
$late = @{ array = 'a'; name = 'vc'; level = 'warning'; schedules = @(@{ name = 's' }); reason = $null; impacted = @(); lag = $null }
$unjudged = @{ array = 'a'; name = 'vc'; level = 'unjudged'; schedules = @() }
Update-ProtectionEvent -Previous @{ collections = @($unjudged); unprotected = @() } -Current @{ collections = @($late); unprotected = @() }
if ($script:notify.Queue.Count) { $problems.Add("Still late after a round that couldn't judge it went into email: $($script:notify.Queue.text -join ', ')") }

# A synchronous collection whose only schedule can't be judged (no creation time) still has a schedule.
$read = @{
    CollectedAt = [datetime]::UtcNow; TimeZone = 'UTC'; Volumes = @(); Partners = @()
    Collections = @(@{ Id = '1'; Name = 'vc'; ReplicationType = 'synchronous' })
    Schedules   = @(@{ Name = 's'; CollectionId = '1'; Period = 1; PeriodUnit = 'hours'; Retain = 5 })
}
$sync = Get-ArrayProtection -Array 'a' -Protection $read -WarnFactor 2 -CritFactor 4 -CritHours 24
if ($sync.level -ne 'unjudged') { $problems.Add("A synchronous collection with a schedule that can't be judged is $($sync.level), expected unjudged") }

# A collection that is late but has no volume exposed (empty, or only offline volumes and replicas) is no problem; one
# with an online volume is, and lists it as impacted.
$nowUnix = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$lateRead = {
    param([object[]]$Volumes)
    @{
        CollectedAt = [datetime]::UtcNow; TimeZone = 'UTC'; Partners = @(); Volumes = $Volumes
        Collections = @(@{ Id = '1'; Name = 'vc'; Volumes = $Volumes.Count; Upstream = $Volumes.Count })
        Schedules   = @(@{ Name = 's'; CollectionId = '1'; Period = 1; PeriodUnit = 'hours'; Retain = 5; Created = $nowUnix - 864000; LastSnapshot = $nowUnix - 259200 })
    }
}
# A volume list that wasn't read (null, as a failed read leaves it) never turns a late collection into a quiet one.
$unread = & $lateRead @(); $unread.Volumes = $null
$got = @(Get-ArrayProtection -Array 'a' -Protection $unread -WarnFactor 2 -CritFactor 4 -CritHours 24)[0]
if ($got.level -ne 'critical') { $problems.Add("Late collection with an unread volume list is $($got.level), expected critical") }
foreach ($case in @(
        @{ Label = 'empty'; Volumes = @(); Level = 'none'; Impacted = 0 }
        @{ Label = 'only an offline volume'; Volumes = @(@{ Name = 'v'; Collection = 'vc'; Online = $false }); Level = 'none'; Impacted = 0 }
        @{ Label = 'an online volume'; Volumes = @(@{ Name = 'v'; Collection = 'vc'; Online = $true }); Level = 'critical'; Impacted = 1 }
    )) {
    $got = @(Get-ArrayProtection -Array 'a' -Protection (& $lateRead $case.Volumes) -WarnFactor 2 -CritFactor 4 -CritHours 24)[0]
    if ($got.level -ne $case.Level -or @($got.impacted).Count -ne $case.Impacted) {
        $problems.Add("Late collection with $($case.Label) is $($got.level) with $(@($got.impacted).Count) impacted, expected $($case.Level) with $($case.Impacted)")
    }
}

# A replicating schedule is judged on its own newest completed replicated snapshot collection, never on its volumes'
# (another schedule's replicas would hide it). With none found it is behind, and says what the array does hold for it.
$replRead = {
    param($VolumeLastReplicated)
    @{
        CollectedAt = [datetime]::UtcNow; TimeZone = 'UTC'; Partners = @()
        Volumes     = @(@{ Name = 'v'; Collection = 'vc'; Online = $true; LastReplicated = $VolumeLastReplicated })
        Collections = @(@{ Id = '1'; Name = 'vc'; Partner = 'dr'; Volumes = 1; Upstream = 1 })
        Schedules   = @(@{ Name = 's'; CollectionId = '1'; Partner = 'dr'; Period = 1; PeriodUnit = 'hours'; ReplicateEvery = 1; Retain = 5; Created = $nowUnix - 864000; LastSnapshot = $nowUnix - 600; LastReplicated = $null })
    }
}
$got = @(Get-ArrayProtection -Array 'a' -Protection (& $replRead ($nowUnix - 900)) -WarnFactor 2 -CritFactor 4 -CritHours 24)[0]
if ($got.level -ne 'critical') { $problems.Add("Replicating schedule with no replica of its own is $($got.level) though its volumes replicated recently, expected critical") }
# And says what the array does hold for the schedule when it finds no completed replica.
$noReplica = & $replRead $null
$noReplica.Schedules[0].NewestAny = @{ At = $nowUnix - 7200; Status = 'pending' }
$got = @(Get-ArrayProtection -Array 'a' -Protection $noReplica -WarnFactor 2 -CritFactor 4 -CritHours 24)[0]
if ($got.detail -notlike '*No completed replica found for schedule s*newest snapshot collection is 2h old*"pending"*') { $problems.Add("A schedule with no replica says '$($got.detail)'") }

# The warning taking back a critical is dropped from a full queue last, like a baseline: nothing would queue it again.
$null = Update-Collection -Was critical -Level none -Schedules @() -Critical
for ($i = 0; $i -lt 200; $i++) { $null = Send-Event -Kind alarm -Level crit -Text "Alarm $i" }
if (-not @($script:notify.Queue | Where-Object -FilterScript { $_.kind -eq 'protection' }).Count) { $problems.Add('A full queue dropped the warning taking back a critical before later alarms') }

# A baseline lists a collection that can't be judged now at the level it was last judged.
Reset-Notify
$script:protectionAlerts.baseline.Clear()
$script:protectionAlerts.levels.Clear()
$script:protectionAlerts.levels['a|vc'] = 'warning'
Update-ProtectionEvent -Previous $null -Current @{ collections = @($unjudged + @{ reason = $null; impacted = @(); lag = $null }); unprotected = @() }
$got = @($script:notify.Queue | ForEach-Object -Process { '{0} {1}' -f $_.level, $_.text }) -join ', '
if ($got -ne 'warn vc is Warning') { $problems.Add("A baseline with a warning collection that can't be judged emailed '$got', expected 'warn vc is Warning'") }

# At -NotifyLevel Critical, a critical dropped from a full queue takes the warning retracting it along: nothing to
# retract. One whose critical was sent stays.
foreach ($sentBefore in $false, $true) {
    Reset-Notify
    $script:notify.Critical = $true
    if ($sentBefore) {
        $null = Send-Event -Level crit -Text 'vc: On time -> Critical (behind)' -Subject 'vc'
        $script:notify.Queue.Clear()    # sent
    }
    $null = Send-Event -Level crit -Text 'vc: Warning -> Critical (behind)' -Subject 'vc'
    $retraction = New-DashboardEvent -Array 'a' -Kind protection -Level warn -Text 'vc: Critical -> no snapshot schedule' -Subject 'vc'
    Add-NotificationEvent -Entry $retraction -EvenAtCritical
    for ($i = 0; $i -lt 199; $i++) { $null = Send-Event -Kind alarm -Level crit -Text "Alarm $i" }
    $kept = $script:notify.Queue -contains $retraction
    if ($kept -ne $sentBefore) { $problems.Add("Critical dropped from the queue (sent before: $sentBefore): retraction kept $kept") }
}

# What was emailed before stays out of the event itself (it's saved in the timeline and served by /api/events).
$leaked = @($script:notify.Queue | Where-Object -FilterScript { $_.PSObject.Properties.Name -contains 'emailedBefore' }).Count
if ($leaked) { $problems.Add("$leaked queued event(s) carry emailedBefore") }

foreach ($problem in $problems) { Write-Output "FAIL: $problem" }
if ($problems.Count) { exit 1 }
Write-Output 'Protection notifications: all checks passed.'
