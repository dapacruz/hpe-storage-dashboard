#Requires -Version 7.1

<#
.SYNOPSIS
Checks which protection events go into an email: the repeat window, and what a queue too long to send forgets.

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

# No silences; a log line is a failure here.
function Get-Silence { $null }
function Write-DashboardLog { throw "Logged: $args" }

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

# What was emailed before stays out of the event itself (it's saved in the timeline and served by /api/events).
$leaked = @($script:notify.Queue | Where-Object -FilterScript { $_.PSObject.Properties.Name -contains 'emailedBefore' }).Count
if ($leaked) { $problems.Add("$leaked queued event(s) carry emailedBefore") }

foreach ($problem in $problems) { Write-Output "FAIL: $problem" }
if ($problems.Count) { exit 1 }
Write-Output 'Protection notifications: all checks passed.'
