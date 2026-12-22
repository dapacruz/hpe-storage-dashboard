#Requires -Version 5.1
#Requires -RunAsAdministrator
#Requires -Modules ScheduledTasks

<#
.SYNOPSIS
Registers Start-HPEStorageDashboard.ps1 as a scheduled task that runs in the background at startup.

.DESCRIPTION
Creates (or replaces) a Task Scheduler task that runs the dashboard under your account, whether or not you
are logged on, with no time limit. Two triggers keep it running: one at startup and a watchdog every
5 minutes. The watchdog only starts the dashboard if it isn't already running (MultipleInstances
IgnoreNew), so it restarts the dashboard if it ever exits.

The task stores your Windows password with Task Scheduler (protected by LSA). The array login comes from the
DPAPI-encrypted -CredentialPath file, which only your account on this server can open. That works because
the task logs on with your stored password; "Do not store password" (S4U) would break it.

.PARAMETER TaskCredential
Windows account the task runs as, for example DOMAIN\USER. Prompts if omitted.

.PARAMETER ScriptDirectory
Folder containing Start-HPEStorageDashboard.ps1, its src and wwwroot folders and its data files. Defaults to this script's folder.
Connect-HPEGroup.ps1 and HPEArrayMap.psd1 are shared with your other HPE scripts and are expected in
$HOME\Scripts\HPEStorage, where the dashboard looks for them; run this script as the task's account so $HOME
points at the same profile.

.PARAMETER CredentialPath
Array credential file. Defaults to cred.xml in -ScriptDirectory.

.PARAMETER LogPath
Log folder for the dashboard. Defaults to a logs subfolder of -ScriptDirectory.

.PARAMETER Port
Port the dashboard listens on. Defaults to 8080.

.PARAMETER ListenAddress
Passed to the dashboard's -ListenAddress. Defaults to localhost. Anything else needs a URL reservation for the
task's account first (netsh http add urlacl url=http://<address>:<port>/ user=<DOMAIN\user>).

.PARAMETER SmtpServer
Email notifications: passed to the dashboard's -SmtpServer. Notifications are on when this and -MailTo are set.

.PARAMETER SmtpPort
Passed to -SmtpPort. Defaults to 25.

.PARAMETER SmtpUseSsl
Passed to -SmtpUseSsl.

.PARAMETER SmtpCredentialPath
Passed to -SmtpCredentialPath, for relays that need a login. Create it as the task's account (DPAPI).

.PARAMETER MailFrom
Passed to -MailFrom.

.PARAMETER MailTo
Passed to -MailTo. Several addresses are passed comma-separated.

.PARAMETER NotifyLevel
Passed to -NotifyLevel: Warning (default) or Critical.

.PARAMETER NotifyKinds
Passed to -NotifyKinds, for example status, hardware, protection. Defaults to all kinds.

.PARAMETER DashboardUrl
Passed to -DashboardUrl, the address the emails link to.

.PARAMETER PdfBrowserPath
Passed to -PdfBrowserPath: the Edge or Chrome that prints executive summaries as PDFs.

.PARAMETER SummaryHide
Passed to -SummaryHide: the sections left out of executive summaries (e.g. Protection,SupportCases).

.PARAMETER SummaryEmailDay
Passed to -SummaryEmailDay: the day of the month (1-28) the fleet executive summary is emailed. Needs
-SmtpServer and -MailTo.

.PARAMETER SummaryEmailTime
Passed to -SummaryEmailTime (H:mm, 24-hour). Defaults to 07:00.

.PARAMETER SummaryEmailFormat
Passed to -SummaryEmailFormat: Pdf (default) or Word.

.PARAMETER SummaryMailTo
Passed to -SummaryMailTo, the monthly email's recipients. Defaults to -MailTo.

.PARAMETER ProtectionWarnFactor
Passed to -ProtectionWarnFactor: replication lag above this many times the schedule's interval is a warning.
Defaults to the dashboard's (2).

.PARAMETER ProtectionCritFactor
Passed to -ProtectionCritFactor: replication lag above this many times the interval is critical. Defaults to
the dashboard's (4).

.PARAMETER ProtectionCritHours
Passed to -ProtectionCritHours: replication lag above this many hours is critical (twice this for schedules that
replicate every half this many hours or less often). Defaults to the dashboard's (24).

.PARAMETER TaskName
Defaults to HPEStorageDashboard.

.PARAMETER Start
Start the task immediately after registering it.

.EXAMPLE
Register-HPEStorageDashboardTask.ps1 -Start

.EXAMPLE
Register-HPEStorageDashboardTask.ps1 -ListenAddress storage.domain.com -Port 8091 -SmtpServer smtp.domain.com -MailTo storage-team@domain.com -Start

.EXAMPLE
Register-HPEStorageDashboardTask.ps1 -SmtpServer smtp.domain.com -MailTo storage-team@domain.com -SummaryEmailDay 1 -SummaryMailTo it-managers@domain.com -Start

.EXAMPLE
Register-HPEStorageDashboardTask.ps1 -ScriptDirectory C:\Users\user\Apps\HPEStorageDashboard -Port 8090 -WhatIf
#>

# -CredentialPath and -SmtpCredentialPath are paths to credential files, not passwords.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'CredentialPath', Justification = 'Path to an Export-Clixml credential file, not a secret.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'SmtpCredentialPath', Justification = 'Path to an Export-Clixml credential file, not a secret.')]
[CmdletBinding(SupportsShouldProcess)]
param(
    [pscredential]$TaskCredential,

    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Container })]
    [string]$ScriptDirectory = $PSScriptRoot,

    [string]$CredentialPath,

    [string]$LogPath,

    [ValidateRange(1024, 65535)]
    [int]$Port = 8080,

    [ValidateNotNullOrEmpty()]
    [string]$ListenAddress = 'localhost',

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

    [string]$DashboardUrl,

    [string]$PdfBrowserPath,

    [string[]]$SummaryHide,

    [ValidateRange(0, 28)]
    [int]$SummaryEmailDay = 0,

    [ValidatePattern('^([01]?\d|2[0-3]):[0-5]\d$')]
    [string]$SummaryEmailTime = '07:00',

    [ValidateSet('Pdf', 'Word')]
    [string]$SummaryEmailFormat = 'Pdf',

    [string[]]$SummaryMailTo,

    [ValidateRange(1.1, 100)]
    [double]$ProtectionWarnFactor,

    [ValidateRange(1.2, 200)]
    [double]$ProtectionCritFactor,

    [ValidateRange(1, 8760)]
    [double]$ProtectionCritHours,

    [ValidateNotNullOrEmpty()]
    [string]$TaskName = 'HPEStorageDashboard',

    [switch]$Start
)

Set-StrictMode -Version Latest

$ScriptDirectory = (Resolve-Path -LiteralPath $ScriptDirectory).ProviderPath
if (-not $CredentialPath) { $CredentialPath = Join-Path -Path $ScriptDirectory -ChildPath 'cred.xml' }
if (-not $LogPath) { $LogPath        = Join-Path -Path $ScriptDirectory -ChildPath 'logs' }

$dashboard = Join-Path -Path $ScriptDirectory -ChildPath 'Start-HPEStorageDashboard.ps1'
# Connect-HPEGroup.ps1 and the array map live in the shared folder the dashboard reads them from.
$sharedDirectory = Join-Path -Path $HOME -ChildPath 'Scripts\HPEStorage'
foreach ($required in $dashboard, (Join-Path -Path $ScriptDirectory -ChildPath 'src\Logging.ps1'),
                      (Join-Path -Path $ScriptDirectory -ChildPath 'wwwroot\index.html'),
                      (Join-Path -Path $sharedDirectory -ChildPath 'Connect-HPEGroup.ps1'),
                      (Join-Path -Path $sharedDirectory -ChildPath 'HPEArrayMap.psd1'), $CredentialPath) {
    if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
        throw "Missing $required"
    }
}

$pwsh = (Get-Command -Name pwsh -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source

if ($null -eq $TaskCredential) {
    $TaskCredential = Get-Credential -UserName ('{0}\{1}' -f $env:USERDOMAIN, $env:USERNAME) -Message 'Windows account the dashboard task runs as'
}

$argumentLine = '-NoProfile -NonInteractive -File "{0}" -CredentialPath "{1}" -LogPath "{2}" -Port {3} -ListenAddress {4}' -f
    $dashboard, $CredentialPath, $LogPath, $Port, $ListenAddress

# Email notifications, only what was given. Lists go comma-separated in one quoted argument: with -File,
# pwsh passes each argument as plain text, and the dashboard splits them.
if ($SmtpServer -or $MailTo) {
    if (-not ($SmtpServer -and $MailTo)) { throw 'Email notifications need both -SmtpServer and -MailTo.' }
    if ($SmtpCredentialPath -and -not (Test-Path -LiteralPath $SmtpCredentialPath -PathType Leaf)) { throw "Missing $SmtpCredentialPath" }
    $argumentLine += ' -SmtpServer "{0}" -SmtpPort {1} -MailTo "{2}" -NotifyLevel {3}' -f $SmtpServer, $SmtpPort, ($MailTo -join ','), $NotifyLevel
    if ($SmtpUseSsl) { $argumentLine += ' -SmtpUseSsl' }
    if ($SmtpCredentialPath) { $argumentLine += ' -SmtpCredentialPath "{0}"' -f $SmtpCredentialPath }
    if ($MailFrom) { $argumentLine += ' -MailFrom "{0}"' -f $MailFrom }
    if ($NotifyKinds) { $argumentLine += ' -NotifyKinds "{0}"' -f ($NotifyKinds -join ',') }
    if ($DashboardUrl) { $argumentLine += ' -DashboardUrl "{0}"' -f $DashboardUrl }
}
if ($PdfBrowserPath) { $argumentLine += ' -PdfBrowserPath "{0}"' -f $PdfBrowserPath }
if ($SummaryHide) { $argumentLine += ' -SummaryHide "{0}"' -f ($SummaryHide -join ',') }

# The monthly executive summary email.
if ($SummaryEmailDay) {
    if (-not ($SmtpServer -and $MailTo)) { throw 'The monthly summary email (-SummaryEmailDay) needs -SmtpServer and -MailTo.' }
    $argumentLine += ' -SummaryEmailDay {0} -SummaryEmailTime {1} -SummaryEmailFormat {2}' -f $SummaryEmailDay, $SummaryEmailTime, $SummaryEmailFormat
    if ($SummaryMailTo) { $argumentLine += ' -SummaryMailTo "{0}"' -f ($SummaryMailTo -join ',') }
}

# Protection thresholds, only those given (the dashboard has its own defaults). Invariant culture, so a decimal
# factor isn't written with a comma.
foreach ($threshold in 'ProtectionWarnFactor', 'ProtectionCritFactor', 'ProtectionCritHours') {
    if ($PSBoundParameters.ContainsKey($threshold)) {
        $argumentLine += ' -{0} {1}' -f $threshold, ([double]$PSBoundParameters[$threshold]).ToString([cultureinfo]::InvariantCulture)
    }
}

$action = New-ScheduledTaskAction -Execute $pwsh -Argument $argumentLine -WorkingDirectory $ScriptDirectory

# Startup trigger, delayed a minute so networking and DNS are up before the first collection.
$atStartup = New-ScheduledTaskTrigger -AtStartup
$atStartup.Delay = 'PT1M'

# Watchdog: fires every 5 minutes; ignored while the dashboard is running, restarts it if it has exited.
$watchdog = New-ScheduledTaskTrigger -Once -At (Get-Date).Date `
    -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)

$settingsParams = @{
    ExecutionTimeLimit         = [TimeSpan]::Zero      # run indefinitely
    MultipleInstances          = 'IgnoreNew'
    StartWhenAvailable         = $true
    RestartCount               = 3
    RestartInterval            = New-TimeSpan -Minutes 1
    AllowStartIfOnBatteries    = $true
    DontStopIfGoingOnBatteries = $true
}
$settings = New-ScheduledTaskSettingsSet @settingsParams

$registerParams = @{
    TaskName    = $TaskName
    TaskPath    = '\'
    Action      = $action
    Trigger     = @($atStartup, $watchdog)
    Settings    = $settings
    User        = $TaskCredential.UserName
    Password    = $TaskCredential.GetNetworkCredential().Password
    RunLevel    = 'Limited'
    Description = 'Web dashboard of HPE Nimble/Alletra array status, capacity and performance (Start-HPEStorageDashboard.ps1).'
    Force       = $true
}

if ($PSCmdlet.ShouldProcess("$TaskName as $($TaskCredential.UserName)", 'Register scheduled task')) {
    $task = Register-ScheduledTask @registerParams -ErrorAction Stop
    if ($Start) {
        Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop
    }
    [pscustomobject]@{
        TaskName  = $task.TaskName
        State     = (Get-ScheduledTask -TaskName $TaskName).State
        RunsAs    = $TaskCredential.UserName
        Execute   = $pwsh
        Arguments = $argumentLine
        Url       = 'http://{0}:{1}/' -f $(if ($ListenAddress -eq '+') { $env:COMPUTERNAME } else { $ListenAddress }), $Port
        Logs      = $LogPath
    }
}
