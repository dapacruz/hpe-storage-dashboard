#Requires -Version 7.1
#Requires -Modules HPEStorage

<#
.SYNOPSIS
Serves a localhost web dashboard showing reachability and capacity for HPE Nimble/Alletra 6000 groups.

.DESCRIPTION
Reads the array list and each array's PowerShell ArrayType from HPEArrayMap.psd1, connects to each array in parallel through
Connect-HPEGroup.ps1, and serves the results as a sortable table at http://localhost:<Port>/. Arrays at or
below -WarningPercent free are flagged as warning, and arrays at or below -CriticalPercent free are flagged as
critical. The Model column is read from each group's member arrays (Get-NSArray); the mapping file's
PowerShell ArrayType (Nimble / Alletra6000) is still used to connect and is shown when hovering over the model.
Active (status not acknowledged) alarms from Get-NSAlarm are shown as a ! badge next to the array name, and the row is
tinted by the most severe alarm; hovering over the badge lists them.

Each successful read also adds a capacity sample to -HistoryFile (at most one per array per
-HistoryIntervalMinutes). A straight-line fit of used space over the last -ForecastDays projects when each
array will reach the warning level, the critical level and full; the next one is shown under the Free % bar.
The same history drives a used-space sparkline under the Used value (last -ForecastDays), with the change over
the last 7 days, or over the last 24 hours when that alone is at least 1% of capacity.

After each collection, every array is compared with its previous state, and changes are recorded in
-EventFile: status changes (e.g. Online -> Unreachable), capacity crossing the warning/critical levels or
recovering, and alarms appearing or clearing. The page shows them in a collapsible Events panel.

Hardware health is read every round: controller state (active/standby), power, fans and temperature; shelf
chassis status and disk sets; and every disk's state, RAID rebuild state and SMART thresholds. Problems tint the
row and show as an HW badge, are counted in the Hardware tile, listed in the detail panel's Hardware card, and
recorded in the Events panel when they appear and clear, along with any controller failover.

Performance spikes are flagged per array when latency, IOPS or throughput reaches -SpikeFactor times what is
normal for that array at that hour of day. Each spike is recorded in the Events panel when it starts and when it
ends, counted in the fleet Spikes tile, marked with a badge in the table and outlined on the heatmap.

The collapsible Logs panel shows every array's kept log entries together. Grouped by issue (message),
it shows which arrays report each one, how often, and when it was first and last seen on each; or it lists
every entry newest first. Both views filter by regex (! = not) across array, message, target and severity.

Clicking a row opens a detail panel: capacity chart and forecast, data reduction, volume vs snapshot usage,
member arrays (model, serial, NimbleOS version), the top 10 volumes by used space, all active alarms and the
array's recent events. Those details (Get-NSArray, Get-NSVolume) are collected every -DetailRefreshMinutes, or
immediately when Refresh is pressed, and fetched by the page only when a panel is opened.

After each detail round, the array logs' latest critical, warning and notice entries (the array's event log, newest first, one request per
severity) are collected in the background, every array at the same time in its own runspace, each with its
own -LogTimeoutSeconds limit, so a slow array can never hold up capacity, alarm data or the other arrays. Entries from the last -LogDays (at most -LogMaxEntries per array) are
kept; the detail panel filters them by time range and text, and clicking an entry shows every occurrence of
that issue with when it was first and last seen. The entries are saved to -LogCacheFile and loaded at startup,
so a restart doesn't lose them; each collection merges new entries into the saved ones, so the history can
reach further back than the array itself keeps.

Reachability is decided by ICMP ping rather than a TCP probe, because endpoint application control
(ThreatLocker) can intermittently block TCP connects from pwsh. Data collection retries transient failures
(-ConnectAttempts); if a reachable array still can't be read, its last good numbers are kept and marked
Stale, and unreachable arrays keep their last-known numbers too, so one blocked round never blanks a row.

Collection runs in a background thread job every -RefreshMinutes, so page loads never wait on the arrays:
the page is always served the latest snapshot and picks up new results when they land. The snapshot is
saved to -CacheFile, so after a restart the page shows the last known data immediately while the first
fresh collection runs. The page's Refresh button starts a collection on demand. Press Ctrl+C to stop.

.PARAMETER ArrayNameOrIPAddress
Limits the dashboard to these arrays. Defaults to every array in the mapping file.

.PARAMETER Credential
Credential used for every array. Defaults to the global $cred variable when one is set.

.PARAMETER CredentialPath
Path to a credential file created with Get-Credential | Export-Clixml. Use this when running in the background.
On Windows the file is DPAPI-encrypted and only opens for the same user on the same computer that created it.

.PARAMETER Port
TCP port to serve on. Defaults to 8080.

.PARAMETER ListenAddress
Host part of the address to listen on. Defaults to localhost (this machine only; no setup needed). Use + to
answer on any name the server is reached by, or a specific host name. Anything other than localhost needs a
one-time URL reservation from an elevated prompt, for example:
    netsh http add urlacl url=http://+:8080/ user=DOMAIN\user
plus a firewall rule if other machines should reach it. The page has no login, so limit who can reach it.

.PARAMETER WebRoot
Folder holding the web page (index.html, css, js, img). Defaults to the wwwroot folder next to this script.
Files are read from disk when they change, so page edits show on the next browser reload without a restart.

.PARAMETER MappingFile
Array name/IP to array type map. Defaults to HPEArrayMap.psd1 in $HOME\Scripts\HPEStorage, shared with
Connect-HPEGroup.ps1.

.PARAMETER ConnectScript
The script that logs in to one array. Defaults to Connect-HPEGroup.ps1 in $HOME\Scripts\HPEStorage, then the
one on the PATH. The tests pass a stand-in that serves recorded responses instead of a real array.

.PARAMETER ThrottleLimit
Maximum concurrent array connections for capacity, alarm and detail collection. Defaults to 10. Log
collection is not limited by this: every array's log is read at the same time.

.PARAMETER RefreshMinutes
Interval between background collections. Defaults to 5.

.PARAMETER CacheFile
Where the last snapshot is saved and reloaded at startup. Defaults to cache.json next to
this script. Pass an empty string to keep the snapshot in memory only.

.PARAMETER HistoryFile
Where capacity samples are kept for forecasting. Defaults to history.json next to this
script. Pass an empty string to disable history and forecasts.

.PARAMETER HistoryIntervalMinutes
Minimum time between capacity samples for an array. Defaults to 60. Lower it (with
-ForecastMinimumHours) only to try forecasting quickly; hourly is plenty for day-scale trends.

.PARAMETER HistoryDays
How long samples are kept. Samples older than 14 days are thinned to one per day. Defaults to 90.

.PARAMETER ForecastDays
How many days of history the growth trend is fitted over and the sparkline shows. Defaults to 30.

.PARAMETER ForecastMinimumHours
How much history (time between first and last sample, with at least 6 samples) is needed before a forecast
is shown. Defaults to 24.

.PARAMETER DetailRefreshMinutes
How often the detail-panel data (member arrays and volumes) is collected. Defaults to 30. The Refresh button
always collects it.

.PARAMETER LogTimeoutSeconds
Time limit for collecting one array's log entries, counted separately for each array (they run at the same
time). An array not finished in time keeps its previous entries, marked as not refreshed. Defaults to 180.

.PARAMETER LogDays
How many days of critical, warning and notice log entries are kept per array. Defaults to 30.

.PARAMETER LogMaxEntries
Most log entries kept per array (newest first). Defaults to 500.

.PARAMETER LogCacheFile
Where collected log entries are saved. Defaults to logs.json next to this script. Pass an
empty string to keep them in memory only (recollected after a restart).

.PARAMETER PerfHistoryFile
Where performance samples are saved: the fleet total and each array's figures, one per collection round,
kept -PerfHistoryDays. They drive the fleet sparklines, the Performance heatmap, the detail panel's charts and
the executive summaries' performance. About 9 MB for 20 arrays over 30 days.
Defaults to perf.json next to this script. Pass an empty string to keep them in memory only.

.PARAMETER PerfHistoryDays
How long performance history is kept, every sample: arrays (-PerfHistoryFile) and volumes' hourly figures
(-VolumeHistoryFile). The heatmap and charts offer 24 hours, 7 days and 30 days. Defaults to 30.

.PARAMETER VolumePerfFile
Where each volume's last 24 hours of performance is saved (20-minute averages of IOPS, throughput and
latency), for the sparklines in the table's Volumes view. Rewritten every round; about 2 MB for 1,600 volumes.
Defaults to volperf.json next to this script. Pass an empty string to keep it in memory only.

.PARAMETER VolumeUsedFile
Where each volume's used space is saved (3-hour values over -ForecastDays, at most 90 days, in MiB), for the sparkline and 24-hour change
under Used in the table's Volumes view. Rewritten every round; about 2.5 MB for 1,600 volumes at the 30-day default (7.5 MB at the 90-day cap). Defaults to volused.json next to this
script. Pass an empty string to keep it in memory only.

.PARAMETER VolumeHistoryFile
Where each volume's read and write performance is saved, for the charts in a volume's expanded details:
15-minute averages for 7 days and hourly averages for -PerfHistoryDays. Binary, about 60 MB for 1,600 volumes;
written every 15 minutes and when the dashboard stops, so a restart loses at most the 15 minutes in progress. Defaults to volhist.bin next to this script. Pass an
empty string to keep it in memory only.

.PARAMETER SpikeFactor
How many times its normal level an array's latency, IOPS or throughput must reach to be flagged as a spike.
Normal is that array's median for the same hour of day over the history kept (-PerfHistoryDays). Defaults to 3. A spike also needs
a meaningful absolute level: latency of at least 2 ms with at least 100 IOPS, IOPS at least 1,000 above
normal, or throughput at least 100 MiB/s above normal.

.PARAMETER SmtpServer
SMTP relay for email notifications. Notifications are on when this and -MailTo are both set. Each collection
round sends at most one email, holding every new event at or above -NotifyLevel: an array going down or
recovering, new alarms, hardware problems and controller failovers, capacity crossing a level, performance
spikes, and a volume collection's protection level changing. A problem that clears is reported for arrays that
were emailed about in the last 24 hours (a volume collection's recovery whenever it was emailed about). The first
time an array's protection is judged, one baseline email lists its collections already at warning or critical. The same
message for the same array isn't repeated within -NotifyRepeatMinutes (protection excepted). Sending never holds up the dashboard;
if the relay can't be reached, the events wait and are retried with the next round.

.PARAMETER SmtpPort
SMTP port. Defaults to 25.

.PARAMETER SmtpUseSsl
Use TLS (STARTTLS) with the relay.

.PARAMETER SmtpCredentialPath
Credential file (Get-Credential | Export-Clixml) for relays that need a login. Omit for an anonymous relay.

.PARAMETER MailFrom
Sender address. Defaults to hpe-storage-dashboard@<this server's DNS domain>.

.PARAMETER MailTo
Recipient addresses. Separate several with commas or semicolons (needed when passing them through a
scheduled task's command line).

.PARAMETER NotifyLevel
Warning (default) emails warnings and criticals; Critical emails criticals only (and recoveries, and the warning that a
volume collection last emailed as critical lost its snapshot schedules).

.PARAMETER NotifyKinds
Which kinds of event to email, separated by commas: status, capacity, alarm, hardware, performance, protection. Defaults to
all of them; an empty string emails none.

.PARAMETER NotifyRepeatMinutes
How long the same message for the same array is held back after it was emailed. Defaults to 60. Protection emails
are never held back: they go out on changes only, so each one is news.

.PARAMETER DashboardUrl
Address the emails link to. Defaults to this listener's address, with + or * replaced by this server's name.

.PARAMETER SendTestNotification
Send a test email when the dashboard starts, to check the relay and recipients.

.PARAMETER EventFile
Where the event timeline is kept, with which arrays' protection baseline email has gone out, which volume
collections' problems were emailed (so their recovery is) and each volume collection's last protection level (what
changes are judged against after a restart). Defaults to events.json next to this script. Pass an empty
string to keep events in memory only (lost on restart, when the baseline email is sent again).

.PARAMETER SummaryNotesFile
Where the notes typed in on executive summary pages are kept (support cases, InfoSight's recommendation,
controller CPU, comments), with the month the monthly email last went out and the fleet's daily figures (for the
fleet summary's month over month). Defaults to summary-notes.json next to this script. Pass an empty string to
keep them in memory only.

.PARAMETER SilenceFile
Where silences are kept: the volume collections whose protection alerts are silenced, each with its reason, when it
was set and until when (set and removed in the Protection panel). Defaults to silences.json next to this script.
Pass an empty string to keep them in memory only (lost on restart).

.PARAMETER SummaryDays
How many days of performance an executive summary covers (weekdays, 5 AM to 5 PM Pacific Time). Defaults to 30,
for a monthly report; at most -PerfHistoryDays.

.PARAMETER SummaryEmailDay
Day of the month (1-28) to email the fleet executive summary, with every array's summary after it, as one
document. 0 (the default) turns it off.
Needs email set up (-SmtpServer, -MailTo). If the dashboard isn't running at the time, the email goes out when it
next starts, up to 3 days late.

.PARAMETER SummaryEmailTime
Time of day for -SummaryEmailDay, on this server's clock, as H:mm (24-hour). Defaults to 07:00.

.PARAMETER SummaryEmailFormat
Pdf (the default) or Word. PDF needs Edge or Chrome on this server (-PdfBrowserPath); without one, Word is sent.

.PARAMETER SummaryMailTo
Recipients of the monthly email, separated by commas or semicolons. Defaults to -MailTo.

.PARAMETER SummaryHide
Sections to leave out of executive summaries (the page, Word, PDF and email; the dashboard's own views are
unaffected). Nothing is left out by default. This is the default for the monthly email and for the summary page
until someone ticks other sections there (the Sections list on the summary page and in Executive Summaries).
Capacity, Performance, SpaceSavings, Protection, SupportCases, Recommendation, KeyFindings, Appendix,
MonthOverMonth, NeedsAttention, NimbleOS, Health. Hiding one also removes it from the fleet overview's needs
attention list, status grid, tiles and month over month, and from the key findings. Example: -SummaryHide Protection.

.PARAMETER PdfBrowserPath
The Microsoft Edge or Google Chrome that prints executive summaries as PDFs for email (headless, from this
server's own summary page). Defaults to Edge or Chrome where they are usually installed; without either, summaries
are emailed as Word documents only.

.PARAMETER EventDays
How long events are kept. Defaults to 30 (at most 5000 events).

.PARAMETER LogPath
Folder for daily log files (HPEStorageDashboard_yyyyMMdd.log). Use this when running in the background, where
there is no console. Created if missing. Omit to log to the console only.

.PARAMETER LogRetentionDays
Log files older than this are deleted. Defaults to 14.

.PARAMETER WarningPercent
Free-space percentage at or below which an array is flagged as warning. Defaults to 15.

.PARAMETER CriticalPercent
Free-space percentage at or below which an array is flagged as critical. Defaults to 10.

.PARAMETER ProtectionWarnFactor
A volume collection's replication is a warning when its lag is more than this many times its schedule's
replication interval (period x replicate-every), counting only the days and hours the schedule runs. Where that
would come at or after critical (daily and weekly schedules), the warning comes halfway between the interval and
critical instead, so every schedule warns before it goes critical. Defaults to 2.

.PARAMETER ProtectionCritFactor
Replication is critical when its lag is more than this many times the replication interval. Defaults to 4.

.PARAMETER ProtectionCritHours
Replication is also critical when its lag is more than this many hours, if that comes sooner. Schedules that
replicate every half this many hours or less often (12 by default) are capped at twice this instead (48 hours),
and critical never comes sooner than the warning: a 12-hourly schedule is amber above 24 hours and red above 48,
a daily one amber above 36 and red above 48. Defaults to 24.

.PARAMETER PingCount
ICMP echoes sent per array. The array counts as reachable if any reply succeeds, and the average round-trip
time of the replies is shown under its status. Defaults to 3.

.PARAMETER PingTimeoutMilliseconds
Timeout for each ping. Defaults to 1000.

.PARAMETER ConnectAttempts
Login/collection attempts per reachable array before it is reported Stale (or Error with no prior data).
Login rejections are never retried. Defaults to 3.

.PARAMETER IncludeAcknowledgedAlarms
Also count acknowledged alarms in the table's alarm badge, the Alarms tile and filter, and alarm events and
notifications. By default those count only unacknowledged alarms. The Alarms panel always lists acknowledged
alarms too, marked as acknowledged.

.PARAMETER ConsoleUrlFormat
Format string for the admin console link; {0} is the array name. Defaults to 'https://{0}/'.

.EXAMPLE
Start-HPEStorageDashboard.ps1

.EXAMPLE
Start-HPEStorageDashboard.ps1 -Port 8090 -ThrottleLimit 4 -RefreshMinutes 10

.EXAMPLE
Start-HPEStorageDashboard.ps1 -Group array1.example.com, array2.example.com

.EXAMPLE
Start-HPEStorageDashboard.ps1 -CredentialPath C:\Users\user\Apps\HPEStorageDashboard\cred.xml -LogPath C:\Users\user\Apps\HPEStorageDashboard\logs

.NOTES
To run in the background at startup, register it as a scheduled task with Register-HPEStorageDashboardTask.ps1.
#>

# -CredentialPath and -SmtpCredentialPath are paths to DPAPI-encrypted credential files, not passwords; the
# analyzer goes by the word Credential in the name.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'CredentialPath', Justification = 'Path to an Export-Clixml credential file, not a secret.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'SmtpCredentialPath', Justification = 'Path to an Export-Clixml credential file, not a secret.')]
[CmdletBinding()]
param(
    [Alias('Group')]
    [string[]]$ArrayNameOrIPAddress,

    [pscredential]$Credential = (Get-Variable -Name cred -Scope Global -ValueOnly -ErrorAction Ignore),

    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$CredentialPath,

    [ValidateRange(1024, 65535)]
    [int]$Port = 8080,

    [ValidateNotNullOrEmpty()]
    [string]$ListenAddress = 'localhost',

    [ValidateScript({ Test-Path -LiteralPath (Join-Path -Path $_ -ChildPath 'index.html') -PathType Leaf })]
    [string]$WebRoot = (Join-Path -Path $PSScriptRoot -ChildPath 'wwwroot'),

    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$MappingFile = (Join-Path -Path "$HOME\Scripts\HPEStorage" -ChildPath 'HPEArrayMap.psd1'),

    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$ConnectScript,

    [ValidateRange(1, 32)]
    [int]$ThrottleLimit = 10,

    [Alias('CacheMinutes')]
    [ValidateRange(1, 1440)]
    [int]$RefreshMinutes = 5,

    [AllowEmptyString()]
    [string]$CacheFile = (Join-Path -Path $PSScriptRoot -ChildPath 'cache.json'),

    [AllowEmptyString()]
    [string]$HistoryFile = (Join-Path -Path $PSScriptRoot -ChildPath 'history.json'),

    [ValidateRange(1, 1440)]
    [int]$HistoryIntervalMinutes = 60,

    [ValidateRange(7, 730)]
    [int]$HistoryDays = 90,

    [ValidateRange(1, 365)]
    [int]$ForecastDays = 30,

    [ValidateRange(0.1, 720)]
    [double]$ForecastMinimumHours = 24,

    [ValidateRange(5, 1440)]
    [int]$DetailRefreshMinutes = 30,

    [ValidateRange(30, 1800)]
    [int]$LogTimeoutSeconds = 180,

    [ValidateRange(1, 365)]
    [int]$LogDays = 30,

    [ValidateRange(10, 5000)]
    [int]$LogMaxEntries = 500,

    [AllowEmptyString()]
    [string]$LogCacheFile = (Join-Path -Path $PSScriptRoot -ChildPath 'logs.json'),

    [AllowEmptyString()]
    [string]$PerfHistoryFile = (Join-Path -Path $PSScriptRoot -ChildPath 'perf.json'),

    [ValidateRange(30, 90)]
    [int]$PerfHistoryDays = 30,

    [string]$VolumePerfFile = (Join-Path -Path $PSScriptRoot -ChildPath 'volperf.json'),

    [AllowEmptyString()]
    [string]$VolumeUsedFile = (Join-Path -Path $PSScriptRoot -ChildPath 'volused.json'),

    [AllowEmptyString()]
    [string]$VolumeHistoryFile = (Join-Path -Path $PSScriptRoot -ChildPath 'volhist.bin'),

    [ValidateRange(1.5, 20)]
    [double]$SpikeFactor = 3,

    [string]$SmtpServer,

    [ValidateRange(1, 65535)]
    [int]$SmtpPort = 25,

    [switch]$SmtpUseSsl,

    [string]$SmtpCredentialPath,

    [string]$MailFrom,

    [string[]]$MailTo,

    [ValidateSet('Warning', 'Critical')]
    [string]$NotifyLevel = 'Warning',

    [string[]]$NotifyKinds,

    [ValidateRange(0, 1440)]
    [int]$NotifyRepeatMinutes = 60,

    [string]$DashboardUrl,

    [switch]$SendTestNotification,

    [AllowEmptyString()]
    [string]$EventFile = (Join-Path -Path $PSScriptRoot -ChildPath 'events.json'),

    [AllowEmptyString()]
    [string]$SummaryNotesFile = (Join-Path -Path $PSScriptRoot -ChildPath 'summary-notes.json'),

    [AllowEmptyString()]
    [string]$SilenceFile = (Join-Path -Path $PSScriptRoot -ChildPath 'silences.json'),

    [string]$PdfBrowserPath,

    [string[]]$SummaryHide,

    [ValidateRange(1, 90)]
    [int]$SummaryDays = 30,

    [ValidateRange(0, 28)]
    [int]$SummaryEmailDay = 0,

    [ValidatePattern('^([01]?\d|2[0-3]):[0-5]\d$')]
    [string]$SummaryEmailTime = '07:00',

    [ValidateSet('Pdf', 'Word')]
    [string]$SummaryEmailFormat = 'Pdf',

    [string[]]$SummaryMailTo,

    [ValidateRange(1, 365)]
    [int]$EventDays = 30,

    [string]$LogPath,

    [ValidateRange(1, 365)]
    [int]$LogRetentionDays = 14,

    [ValidateRange(1, 99)]
    [int]$WarningPercent = 15,

    [ValidateRange(0, 98)]
    [int]$CriticalPercent = 10,

    [ValidateRange(1.1, 100)]
    [double]$ProtectionWarnFactor = 2,

    [ValidateRange(1.2, 200)]
    [double]$ProtectionCritFactor = 4,

    [ValidateRange(1, 8760)]
    [double]$ProtectionCritHours = 24,

    [ValidateRange(1, 10)]
    [int]$PingCount = 3,

    [ValidateRange(100, 10000)]
    [int]$PingTimeoutMilliseconds = 1000,

    [ValidateRange(1, 10)]
    [int]$ConnectAttempts = 3,

    [switch]$IncludeAcknowledgedAlarms,

    [ValidateNotNullOrEmpty()]
    [string]$ConsoleUrlFormat = 'https://{0}/'
)

Set-StrictMode -Version Latest

# The dashboard's code lives in src. Each file is dot-sourced into this script's scope, in the order below, so
# it sees the parameters above and they all share one set of $script: state.
$dashboardSource = Join-Path -Path $PSScriptRoot -ChildPath 'src'

. (Join-Path -Path $dashboardSource -ChildPath 'Logging.ps1')

# Anything fatal (bad credential file, port in use, ...) reaches the log before the process exits, so a
# background run that dies at startup leaves a reason behind.
trap {
    Write-DashboardLog -Level Error -Message "Fatal: $($_.Exception.Message)"
    break
}

$runAs = '{0}\{1}' -f [Environment]::UserDomainName, [Environment]::UserName

if ($PSBoundParameters.ContainsKey('CredentialPath')) {
    if ($PSBoundParameters.ContainsKey('Credential')) {
        throw 'Specify -Credential or -CredentialPath, not both.'
    }
    try {
        $imported = Import-Clixml -LiteralPath $CredentialPath -ErrorAction Stop
    }
    catch {
        throw "Could not read $CredentialPath as $runAs. A credential file only opens for the same user on the same computer that exported it. $($_.Exception.Message)"
    }
    if ($imported -isnot [pscredential]) {
        throw "$CredentialPath does not contain a PSCredential. Recreate it with: Get-Credential | Export-Clixml -Path '$CredentialPath'"
    }
    $Credential = $imported
}

if ($null -eq $Credential) {
    throw 'No credential. Pass -CredentialPath (background task) or -Credential, or run $cred = Get-Credential first.'
}
if ($CriticalPercent -ge $WarningPercent) {
    throw "-CriticalPercent ($CriticalPercent) must be lower than -WarningPercent ($WarningPercent)."
}
if ($ProtectionCritFactor -le $ProtectionWarnFactor) {
    throw "-ProtectionCritFactor ($ProtectionCritFactor) must be higher than -ProtectionWarnFactor ($ProtectionWarnFactor)."
}
if ($SummaryDays -gt $PerfHistoryDays) {
    throw "-SummaryDays ($SummaryDays) can't be more than -PerfHistoryDays ($PerfHistoryDays): there would be no data for the rest."
}

# Prefer the shared copy in $HOME\Scripts\HPEStorage: a background task doesn't get your interactive PATH.
$localConnect = Join-Path -Path "$HOME\Scripts\HPEStorage" -ChildPath 'Connect-HPEGroup.ps1'
$connectPath  = if ($ConnectScript) {
    (Resolve-Path -LiteralPath $ConnectScript).ProviderPath
}
elseif (Test-Path -LiteralPath $localConnect -PathType Leaf) {
    $localConnect
}
else {
    (Get-Command -Name 'Connect-HPEGroup.ps1' -CommandType ExternalScript -ErrorAction Stop).Source
}
$MappingFile = (Resolve-Path -LiteralPath $MappingFile).ProviderPath
$WebRoot     = (Resolve-Path -LiteralPath $WebRoot).ProviderPath

# ----- Array inventory -------------------------------------------------------------------------------------

$map = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$mapData = Import-PowerShellDataFile -LiteralPath $MappingFile
foreach ($key in $mapData.Keys) { $map[[string]$key] = [string]$mapData[$key] }

$names = if ($PSBoundParameters.ContainsKey('ArrayNameOrIPAddress')) {
    @($ArrayNameOrIPAddress | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object -Process { $_.Trim() })
}
else {
    @($map.Keys)
}

$inventory = @(
    $names | Sort-Object -Unique | ForEach-Object -Process {
        $family = if ($map.ContainsKey($_)) { $map[$_] } else { 'Not in map' }
        [pscustomobject]@{
            Name       = $_
            Family     = $family
            ConsoleUrl = $ConsoleUrlFormat -f $_
        }
    }
)

if ($inventory.Count -eq 0) {
    throw "No arrays to monitor. Check $MappingFile or -ArrayNameOrIPAddress."
}

# ----- Dashboard code ----------------------------------------------------------------------------------------

. (Join-Path -Path $dashboardSource -ChildPath 'Common.ps1')
. (Join-Path -Path $dashboardSource -ChildPath 'Protection.ps1')
. (Join-Path -Path $dashboardSource -ChildPath 'Collector.ps1')
. (Join-Path -Path $dashboardSource -ChildPath 'Capacity.ps1')
. (Join-Path -Path $dashboardSource -ChildPath 'PerfHistory.ps1')
. (Join-Path -Path $dashboardSource -ChildPath 'Volumes.ps1')
. (Join-Path -Path $dashboardSource -ChildPath 'PerfAnalysis.ps1')
. (Join-Path -Path $dashboardSource -ChildPath 'Collection.ps1')
. (Join-Path -Path $dashboardSource -ChildPath 'ArrayLogs.ps1')
. (Join-Path -Path $dashboardSource -ChildPath 'CollectionResults.ps1')
. (Join-Path -Path $dashboardSource -ChildPath 'Fleet.ps1')
. (Join-Path -Path $dashboardSource -ChildPath 'Events.ps1')
. (Join-Path -Path $dashboardSource -ChildPath 'Silences.ps1')
. (Join-Path -Path $dashboardSource -ChildPath 'Summary.ps1')
. (Join-Path -Path $dashboardSource -ChildPath 'SummaryDocx.ps1')
. (Join-Path -Path $dashboardSource -ChildPath 'FleetSummary.ps1')
. (Join-Path -Path $dashboardSource -ChildPath 'Http.ps1')

# ----- Server loop -----------------------------------------------------------------------------------------

$prefix   = 'http://{0}:{1}/' -f $ListenAddress, $Port
$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add($prefix)
try {
    $listener.Start()
}
catch {
    $hint = if ($ListenAddress -ne 'localhost' -and $_.Exception.Message -match 'denied') {
        "Listening on anything but localhost needs a URL reservation. From an elevated prompt: netsh http add urlacl url=$prefix user=$runAs"
    }
    else {
        "Try a different -Port, or check for another process on that port (Get-NetTCPConnection -LocalPort $Port)."
    }
    throw "Could not listen on $prefix : $($_.Exception.Message) $hint"
}

Write-DashboardLog -Message ('Serving {0} arrays at {1} as {2}, array login {3} (PID {4})' -f
    $inventory.Count, $prefix, $runAs, $Credential.UserName, $PID)

try {
    Invoke-CollectionSchedule

    while ($listener.IsListening) {
        # Poll instead of blocking on GetContext() so Ctrl+C is honored and the collection schedule keeps
        # ticking between requests.
        $pending = $listener.GetContextAsync()
        while (-not $pending.AsyncWaitHandle.WaitOne(250)) { Invoke-CollectionSchedule }
        $context = $pending.GetAwaiter().GetResult()
        Invoke-CollectionSchedule

        Invoke-DashboardRequest -Context $context
    }
}
finally {
    if ($null -ne $collectJob) { Remove-Job -Job $collectJob -Force }
    try { Save-VolumeDetailHistory } catch { Write-DashboardLog -Level Warning -Message "Could not save volume detail history: $($_.Exception.Message)" }
    foreach ($run in @($logRuns) + @($logHung)) { try { [void]$run.Shell.BeginStop($null, $null) } catch { Write-Verbose "Stopping a log run at shutdown failed: $($_.Exception.Message)" } }
    $listener.Stop()
    $listener.Close()
    Write-DashboardLog -Message 'Dashboard stopped.'
}
