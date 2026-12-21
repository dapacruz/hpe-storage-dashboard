# The event timeline and email notifications.
# Dot-sourced by Start-HPEStorageDashboard.ps1 into its script scope: it uses that script's parameters
# and shares its $script: state, so files load in the order listed there.

# ----- Event timeline ---------------------------------------------------------------------------------------
# Events are { t = unix seconds; array; kind = one of $EventKinds, or test; level = crit|warn|ok|info|test; text },
# and optionally subject (what on the array it's about: a protection event's volume collection), volume (an
# unprotected volume's protection event: the volume) and detail (more for its email and tooltip: a protection
# event's lag and impacted volumes, or why a volume is unprotected).

# The kinds of event, which -NotifyKinds chooses from (all of them by default).
$EventKinds = 'status', 'capacity', 'alarm', 'hardware', 'performance', 'protection'

$events      = [System.Collections.Generic.List[object]]::new()
$eventsDirty = $false
# Protection alert state, kept in the event file so a restart neither resends the baseline email, forgets who was
# emailed about a problem, nor loses what changes are judged against:
#   baseline: the arrays whose baseline email has gone out (array -> Unix seconds).
#   emailed:  the volume collections emailed at warning or critical and not yet as back on time (Get-CollectionKey ->
#             the level emailed), so their recovery is emailed however long ago that was (docs/adr/0001).
#   levels:   every judged volume collection's last alert level (Get-CollectionKey -> ok, warning or critical), what
#             a round compares with when it has no judgement from before it (the cache file lost, or rewritten by a
#             run on other arrays).
#   emailedVolumes: the volumes emailed as unprotected and not yet as protected again (Get-VolumeKey -> warning), so
#             that is emailed however long ago it was, as for a collection.
#   unprotected: each array's unprotected volumes when last known (array -> names), what a round compares with when
#             it has no judgement from before it, as levels is for collections.
$protectionAlerts = @{
    baseline = [System.Collections.Generic.Dictionary[string, long]]::new([System.StringComparer]::OrdinalIgnoreCase)
    emailed  = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    levels   = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    emailedVolumes = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    unprotected    = [System.Collections.Generic.Dictionary[string, string[]]]::new([System.StringComparer]::OrdinalIgnoreCase)
}
# What each queued protection event's subject was emailed as before it (Register-EmailedEvent), by the event
# itself, for Undo-EmailedEvent; forgotten with the event.
$emailedBefore = [System.Runtime.CompilerServices.ConditionalWeakTable[object, object]]::new()
# The queued warnings that take back a critical (-EvenAtCritical): dropped from a full queue last, as baselines are.
$takesBack = [System.Runtime.CompilerServices.ConditionalWeakTable[object, object]]::new()
# Arrays whose baseline email is queued but not sent yet: marked in baseline once it is, so a restart before then
# sends it.
$protectionBaselineQueued = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$statusLabel = @{ Up = 'Online'; Stale = 'Stale'; Down = 'Unreachable'; LoginFailed = 'Login failed'; Error = 'Error'; Checking = 'Checking' }

if ($EventFile -and (Test-Path -LiteralPath $EventFile -PathType Leaf)) {
    try {
        $savedEvents = Get-Content -LiteralPath $EventFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        foreach ($savedEvent in @($savedEvents.events)) { $events.Add($savedEvent) }
        & {
            $savedAlerts = Get-FieldValue -Object $savedEvents -Name 'protection'
            $saved = Get-FieldValue -Object $savedAlerts -Name 'baseline'
            if ($null -ne $saved) { foreach ($p in $saved.PSObject.Properties) { $protectionAlerts.baseline[$p.Name] = [long]$p.Value } }
            # Levels only (emailed: warning or critical); anything else (hand-edited, or from a development build) is left out.
            foreach ($kept in @{ Name = 'emailed'; Levels = 'warning', 'critical' }, @{ Name = 'levels'; Levels = 'ok', 'warning', 'critical' }, @{ Name = 'emailedVolumes'; Levels = 'warning' }) {
                $saved = Get-FieldValue -Object $savedAlerts -Name $kept.Name
                if ($null -eq $saved) { continue }
                foreach ($p in $saved.PSObject.Properties) { if ($p.Value -in $kept.Levels) { $protectionAlerts[$kept.Name][$p.Name] = ([string]$p.Value).ToLowerInvariant() } }
            }
            $saved = Get-FieldValue -Object $savedAlerts -Name 'unprotected'
            if ($null -ne $saved) { foreach ($p in $saved.PSObject.Properties) { $protectionAlerts.unprotected[$p.Name] = [string[]]@($p.Value | Where-Object -FilterScript { $_ }) } }
        }
        Write-DashboardLog -Message "Loaded $($events.Count) events from $EventFile."
    }
    catch {
        Write-DashboardLog -Level Warning -Message "Ignoring unreadable event file $EventFile : $($_.Exception.Message)"
    }
}

# ----- Email notifications ---------------------------------------------------------------------------------
# Events are queued as they're recorded (Add-DashboardEvent) and sent as one email per collection round by
# Send-PendingNotification, asynchronously, so a slow or unreachable relay never holds up the web server.

$notify = $null
if ($SmtpServer -or $MailTo) {
    if (-not ($SmtpServer -and $MailTo)) { throw 'Email notifications need both -SmtpServer and -MailTo.' }
    $recipients = @($MailTo | ForEach-Object -Process { $_ -split '[,;]' } | ForEach-Object -Process { $_.Trim() } | Where-Object -FilterScript { $_ })
    foreach ($address in $recipients) {
        try { [void][System.Net.Mail.MailAddress]::new($address) } catch { throw "-MailTo: '$address' is not a valid email address." }
    }
    # Not given: every kind. Given empty: none.
    $kinds = @(if ($null -eq $NotifyKinds) { $EventKinds }
               else { $NotifyKinds | ForEach-Object -Process { $_ -split '[,;\s]+' } | Where-Object -FilterScript { $_ } | ForEach-Object -Process { $_.ToLowerInvariant() } })
    $badKinds = @($kinds | Where-Object -FilterScript { $_ -notin $EventKinds })
    if ($badKinds.Count) { throw "-NotifyKinds: unknown kind(s) $($badKinds -join ', '). Use $($EventKinds -join ', ')." }

    $smtpCredential = $null
    if ($SmtpCredentialPath) {
        try { $smtpCredential = Import-Clixml -LiteralPath $SmtpCredentialPath -ErrorAction Stop }
        catch { throw "Could not read -SmtpCredentialPath $SmtpCredentialPath as $runAs : $($_.Exception.Message)" }
    }
    $fromAddress = $MailFrom
    if (-not $fromAddress) {
        $domain = [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().DomainName
        $fromAddress = 'hpe-storage-dashboard@{0}' -f $(if ($domain) { $domain } else { [Environment]::MachineName })
    }
    $notify = [pscustomobject]@{
        Recipients = $recipients
        From       = $fromAddress
        Kinds      = $kinds
        Critical   = $NotifyLevel -eq 'Critical'
        Credential = $smtpCredential
        Queue      = [System.Collections.Generic.List[object]]::new()
        Recent     = [System.Collections.Generic.Dictionary[string, datetime]]::new([System.StringComparer]::OrdinalIgnoreCase)
        Notified   = [System.Collections.Generic.Dictionary[string, datetime]]::new([System.StringComparer]::OrdinalIgnoreCase)
        Pending    = $null
        LastSent   = $null
        LastError  = $null
        Sent       = 0
    }
    Write-DashboardLog -Message ('Email notifications on: {0} via {1}:{2}{3}, level {4}, kinds {5}.' -f
        ($recipients -join ', '), $SmtpServer, $SmtpPort, $(if ($SmtpUseSsl) { ' (TLS)' } else { '' }), $NotifyLevel, ($kinds -join ', '))
}

function Add-NotificationEvent {
    # Decides whether a newly recorded event goes into the next email. A failure is logged, never thrown.
    # -EvenAtCritical: a warning that -NotifyLevel Critical emails too, since it takes back a critical already emailed.
    param($Entry, [switch]$EvenAtCritical)
    try {
        $n = $script:notify
        if ($null -eq $n -or $Entry.kind -notin $n.Kinds) { return }
        $now = Get-Date
        switch ($Entry.level) {
            'crit' { }
            'warn' { if ($n.Critical -and -not $EvenAtCritical) { return } }
            'ok' { if (-not (Test-RecoveryNews -Entry $Entry -Now $now)) { return } }
            default { return }
        }
        # A silenced volume collection's problems aren't emailed, but count as emailed (Register-EmailedEvent), so its
        # recovery is: one the level would have emailed but for the silence. (Volumes have no silences.)
        if ($Entry.kind -eq 'protection' -and $Entry.level -ne 'ok' -and (Get-FieldValue -Object $Entry -Name 'subject') -and
            $null -ne (Get-Silence -Array $Entry.array -Kind 'protection' -Subject $Entry.subject)) {
            Register-EmailedEvent -Entry $Entry -Now $now
            return
        }
        # The same text for an array isn't emailed again within -NotifyRepeatMinutes, except protection: recorded on
        # changes only, so each one is news, and holding one back would leave the last email saying the opposite.
        $key = '{0}|{1}' -f $Entry.array, $Entry.text
        if ($Entry.kind -ne 'protection' -and $NotifyRepeatMinutes -gt 0 -and $n.Recent.ContainsKey($key) -and ($now - $n.Recent[$key]).TotalMinutes -lt $NotifyRepeatMinutes) { return }
        $n.Recent[$key] = $now
        Register-EmailedEvent -Entry $Entry -Now $now
        $n.Queue.Add($Entry)
        if ($EvenAtCritical) { $script:takesBack.AddOrUpdate($Entry, $true) }
        # At most 200 waiting (the relay down a long time): the oldest go first; baseline emails and warnings taking
        # back a critical last, since nothing would queue them again. Not those in a send in progress (Send-PendingNotification removes them when sent).
        # One dropped was never emailed after all (Undo-EmailedEvent).
        while ($n.Queue.Count -gt 200) {
            $sending = if ($null -ne $n.Pending) { $n.Pending.Items } else { @() }
            $drop = @($n.Queue | Where-Object -FilterScript { $sending -notcontains $_ })
            $oldest = @($drop | Where-Object -FilterScript { -not ((Get-FieldValue -Object $_ -Name 'baseline') -or $script:takesBack.TryGetValue($_, [ref]$null)) }) + $drop | Select-Object -First 1
            if ($null -eq $oldest) { break }
            $at = $n.Queue.IndexOf($oldest)
            $n.Queue.RemoveAt($at)
            Undo-EmailedEvent -Entry $oldest -Later @($n.Queue | Select-Object -Skip $at)
        }
    }
    catch { Write-DashboardLog -Level Warning -Message "Notification queueing failed: $($_.Exception.Message)" }
}

# Where a protection event's emailed state is kept: a volume collection's (subject) in emailed, an unprotected
# volume's (volume) in emailedVolumes. Returns { Emailed (the dictionary), Key }, or $null for any other event.
function Get-ProtectionAlertKey {
    param($Entry)
    if ($Entry.kind -ne 'protection') { return $null }
    $volume = Get-FieldValue -Object $Entry -Name 'volume'
    if ($volume) { return [pscustomobject]@{ Emailed = $script:protectionAlerts.emailedVolumes; Key = Get-VolumeKey -Array $Entry.array -Name $volume } }
    $subject = Get-FieldValue -Object $Entry -Name 'subject'
    if ($subject) { return [pscustomobject]@{ Emailed = $script:protectionAlerts.emailed; Key = Get-CollectionKey -Array $Entry.array -Name $subject } }
    $null
}

# Whether a Cleared event is news: someone was emailed about the problem. A volume collection's recovery, or a volume
# protected again, is news whenever its problem was emailed, or would have been but for a silence (docs/adr/0001); an
# array's other recoveries only within 24 hours.
function Test-RecoveryNews {
    param($Entry, [datetime]$Now)
    $alert = Get-ProtectionAlertKey -Entry $Entry
    if ($null -ne $alert) { return $alert.Emailed.ContainsKey($alert.Key) }
    $notified = $script:notify.Notified
    $notified.ContainsKey($Entry.array) -and ($Now - $notified[$Entry.array]).TotalHours -le 24
}

# Remembers an event going into an email, for Test-RecoveryNews: a problem on the array (warning or critical), or a
# volume collection's protection until it is emailed back on time, or an unprotected volume's until it is emailed
# protected again (kept in the event file).
function Register-EmailedEvent {
    param($Entry, [datetime]$Now)
    $alert = Get-ProtectionAlertKey -Entry $Entry
    if ($null -ne $alert) {
        # What was emailed before, for Undo-EmailedEvent.
        $before = $null
        [void]$alert.Emailed.TryGetValue($alert.Key, [ref]$before)
        $script:emailedBefore.AddOrUpdate($Entry, [pscustomobject]@{ Level = $before })
        if ($Entry.level -eq 'ok') { [void]$alert.Emailed.Remove($alert.Key) }
        else { $alert.Emailed[$alert.Key] = Get-EmailedLevel -Entry $Entry }
        $script:eventsDirty = $true
    }
    elseif ($Entry.level -ne 'ok') { $script:notify.Notified[$Entry.array] = $Now }
}

# The level a protection event records as emailed: critical or warning ($null for a recovery, which ends it).
function Get-EmailedLevel {
    param($Entry)
    switch ($Entry.level) { 'crit' { 'critical' } 'ok' { $null } default { 'warning' } }
}

# Takes back Register-EmailedEvent for a protection event dropped from the queue unsent (-Later: the events queued
# after it). When a later one is about the same volume collection or volume, it still decides what is emailed, and
# takes over what was emailed before the dropped one (for when it is dropped too). Otherwise what was emailed before
# it is what was emailed, unless something since changed it.
function Undo-EmailedEvent {
    param($Entry, [object[]]$Later = @())
    $alert = Get-ProtectionAlertKey -Entry $Entry
    $kept  = $null
    if ($null -eq $alert -or -not $script:emailedBefore.TryGetValue($Entry, [ref]$kept)) { return }
    $next = $Later | Where-Object -FilterScript {
        $other = Get-ProtectionAlertKey -Entry $_
        $null -ne $other -and [object]::ReferenceEquals($other.Emailed, $alert.Emailed) -and $other.Key -eq $alert.Key -and $script:emailedBefore.TryGetValue($_, [ref]$null)
    } | Select-Object -First 1
    if ($null -ne $next) {
        $script:emailedBefore.AddOrUpdate($next, $kept)
        # At -NotifyLevel Critical, a warning taking back this critical goes too, when no critical was emailed before.
        if ($script:notify.Critical -and $kept.Level -ne 'critical' -and $script:takesBack.TryGetValue($next, [ref]$null)) { [void]$script:notify.Queue.Remove($next) }
        return
    }
    $now = $null
    [void]$alert.Emailed.TryGetValue($alert.Key, [ref]$now)
    if ($now -ne (Get-EmailedLevel -Entry $Entry)) { return }
    if ($null -eq $kept.Level) { [void]$alert.Emailed.Remove($alert.Key) } else { $alert.Emailed[$alert.Key] = $kept.Level }
    $script:eventsDirty = $true
}

function Get-NotificationUrl {
    if ($DashboardUrl) { return $DashboardUrl }
    $hostName = $ListenAddress
    if ($hostName -in '+', '*') {
        $hostName = try { [System.Net.Dns]::GetHostEntry('').HostName } catch { [Environment]::MachineName }
    }
    'http://{0}:{1}/' -f $hostName, $Port
}

function Send-PendingNotification {
    [CmdletBinding()]
    param()

    $n = $script:notify
    if ($null -eq $n) { return }

    # Finish a send in progress.
    if ($null -ne $n.Pending) {
        $p = $n.Pending
        if (-not $p.Task.IsCompleted) {
            if (((Get-Date) - $p.Started).TotalSeconds -lt 60) { return }
            $n.LastError = 'Timed out after 60 s'
            Write-DashboardLog -Level Warning -Message "Notification email to $($n.Recipients -join ', ') timed out; will retry."
        }
        elseif ($p.Task.IsFaulted) {
            $inner = $p.Task.Exception
            while ($null -ne $inner.InnerException) { $inner = $inner.InnerException }
            $n.LastError = $inner.Message
            Write-DashboardLog -Level Warning -Message "Notification email failed: $($inner.Message) (will retry with the next round)."
        }
        else {
            $n.LastSent = Get-Date
            $n.LastError = $null
            $n.Sent++
            foreach ($e in $p.Items) {
                [void]$n.Queue.Remove($e)
                if (-not (Get-FieldValue -Object $e -Name 'baseline')) { continue }
                $script:protectionAlerts.baseline[[string]$e.array] = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                [void]$script:protectionBaselineQueued.Remove([string]$e.array)
                $script:eventsDirty = $true
            }
            Write-DashboardLog -Message "Notification emailed to $($n.Recipients -join ', '): $($p.Subject)"
            Save-EventTimeline
        }
        try { $p.Message.Dispose() } catch { Write-Verbose "Disposing a sent email failed: $($_.Exception.Message)" }
        try { $p.Client.Dispose() } catch { Write-Verbose "Disposing the SMTP client failed: $($_.Exception.Message)" }
        $n.Pending = $null
        if ($n.LastError) { $n | Add-Member -NotePropertyName RetryAfter -NotePropertyValue (Get-Date).AddMinutes(5) -Force }
    }

    if ($n.Queue.Count -eq 0) { return }
    $retryAfter = $n.PSObject.Properties['RetryAfter']
    if ($null -ne $retryAfter -and (Get-Date) -lt $retryAfter.Value) { return }

    $items = @($n.Queue)
    $crit  = @($items | Where-Object -FilterScript { $_.level -eq 'crit' }).Count
    $warn  = @($items | Where-Object -FilterScript { $_.level -eq 'warn' }).Count
    $ok    = @($items | Where-Object -FilterScript { $_.level -eq 'ok' }).Count
    $test  = @($items | Where-Object -FilterScript { $_.level -eq 'test' }).Count
    $first = $items | Sort-Object -Property @{ Expression = { @{ crit = 0; warn = 1; test = 2; ok = 3 }[$_.level] } } | Select-Object -First 1
    $parts = @()
    if ($crit) { $parts += "$crit critical" }
    if ($warn) { $parts += "$warn warning$(if ($warn -ne 1) { 's' })" }
    if ($ok) { $parts += "$ok cleared" }
    $headline = '{0}: {1}' -f ($first.array -replace '\..*$', ''), $first.text
    if ($headline.Length -gt 110) { $headline = $headline.Substring(0, 107) + '...' }
    $baseline = @($items | Where-Object -FilterScript { Get-FieldValue -Object $_ -Name 'baseline' }).Count
    $subject = if ($test -and $items.Count -eq $test) { '[HPE arrays] Test notification' }
               else { '[HPE arrays] {0}{1} - {2}' -f $(if ($baseline -eq $items.Count - $test) { 'Protection baseline: ' } else { '' }), ($parts -join ', '), $headline }

    $url = Get-NotificationUrl
    $enc = { param($t) [System.Net.WebUtility]::HtmlEncode([string]$t) }
    $color = @{ crit = '#b91c1c'; warn = '#b45309'; ok = '#15803d'; test = '#0f766e' }
    $label = @{ crit = 'Critical'; warn = 'Warning'; ok = 'Cleared'; test = 'Test' }
    $html = [System.Text.StringBuilder]::new()
    [void]$html.Append('<div style="font-family:Segoe UI,Arial,sans-serif;font-size:14px;color:#18202c">')
    [void]$html.Append("<p style=""margin:0 0 12px"">$(& $enc ($parts -join ', ')) from the HPE Storage Dashboard.</p>")
    $text = [System.Text.StringBuilder]::new()
    if ($baseline) {
        $note = 'Protection baseline: the volume collections listed as protection (baseline) were already at warning or critical when their protection was first judged. From now on, protection is emailed only when a collection''s level changes.'
        [void]$html.Append("<p style=""margin:0 0 12px"">$(& $enc $note)</p>")
        [void]$text.AppendLine($note).AppendLine()
    }
    [void]$html.Append('<table cellpadding="6" cellspacing="0" style="border-collapse:collapse;font-size:13px">')
    [void]$html.Append('<tr style="background:#f3f5f8;text-align:left"><th>Time</th><th>Level</th><th>Array</th><th>Kind</th><th>Event</th></tr>')
    foreach ($e in ($items | Sort-Object -Property @{ Expression = { @{ crit = 0; warn = 1; test = 2; ok = 3 }[$_.level] } }, t)) {
        $when = [DateTimeOffset]::FromUnixTimeSeconds([long]$e.t).LocalDateTime.ToString('g')
        $kind = if (Get-FieldValue -Object $e -Name 'baseline') { "$($e.kind) (baseline)" } else { $e.kind }
        $detail = [string](Get-FieldValue -Object $e -Name 'detail')
        [void]$html.Append(('<tr style="border-top:1px solid #e2e6ec"><td style="white-space:nowrap">{0}</td><td style="color:{1};font-weight:600">{2}</td><td>{3}</td><td>{4}</td><td>{5}{6}</td></tr>' -f
            (& $enc $when), $color[$e.level], $label[$e.level], (& $enc $e.array), (& $enc $kind), (& $enc ($e.text -replace ' -> ', ' → ')),
            $(if ($detail) { '<br><span style="color:#5b6573">{0}</span>' -f (& $enc $detail) } else { '' })))
        [void]$text.AppendLine(('{0}  {1,-8}  {2}  [{3}]  {4}' -f $when, $label[$e.level], $e.array, $kind, $e.text))
        if ($detail) { [void]$text.AppendLine("    $detail") }
    }
    [void]$html.Append("</table><p style=""margin:14px 0 0""><a href=""$(& $enc $url)"">Open the dashboard</a></p></div>")
    [void]$text.AppendLine().AppendLine("Dashboard: $url")

    try {
        $message = [System.Net.Mail.MailMessage]::new()
        $message.From = [System.Net.Mail.MailAddress]::new($n.From, 'HPE Storage Dashboard')
        foreach ($to in $n.Recipients) { $message.To.Add($to) }
        $message.Subject = $subject
        $message.Body = $text.ToString()
        $message.AlternateViews.Add([System.Net.Mail.AlternateView]::CreateAlternateViewFromString($html.ToString(), [System.Text.Encoding]::UTF8, 'text/html'))
        $client = [System.Net.Mail.SmtpClient]::new($SmtpServer, $SmtpPort)
        $client.EnableSsl = [bool]$SmtpUseSsl
        $client.Timeout = 30000
        if ($null -ne $n.Credential) { $client.Credentials = $n.Credential.GetNetworkCredential() }
        $n.Pending = [pscustomobject]@{
            Task = $client.SendMailAsync($message); Client = $client; Message = $message
            Items = $items; Subject = $subject; Started = Get-Date
        }
    }
    catch {
        $n.LastError = $_.Exception.Message
        $n | Add-Member -NotePropertyName RetryAfter -NotePropertyValue (Get-Date).AddMinutes(5) -Force
        Write-DashboardLog -Level Warning -Message "Notification email could not be started: $($_.Exception.Message)"
    }
}

if ($null -ne $notify -and $SendTestNotification) {
    $notify.Queue.Add([pscustomobject]@{
        t = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); array = [Environment]::MachineName; kind = 'test'; level = 'test'
        text = "Test notification. Email alerts are set up: level $NotifyLevel, kinds $($notify.Kinds -join ', ')."
    })
}

# A new event (see the top of this file), its text cut to 240 characters.
function New-DashboardEvent {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Array,
        [Parameter(Mandatory)] [ValidateScript({ $_ -in $script:EventKinds })] [string]$Kind,
        [Parameter(Mandatory)] [ValidateSet('crit', 'warn', 'ok', 'info')] [string]$Level,
        [Parameter(Mandatory)] [string]$Text,
        [string]$Subject,
        [string]$Volume,
        [string]$Detail
    )

    if ($Text.Length -gt 240) { $Text = $Text.Substring(0, 237) + '...' }
    $entry = [ordered]@{
        t     = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        array = $Array
        kind  = $Kind
        level = $Level
        text  = $Text
    }
    if ($Subject) { $entry.subject = $Subject }
    if ($Volume) { $entry.volume = $Volume }
    if ($Detail) { $entry.detail = $Detail }
    [pscustomobject]$entry
}

# Records an event in the timeline and, unless -NoNotify, offers it to the next email.
function Add-DashboardEvent {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Array,
        [Parameter(Mandatory)] [string]$Kind,
        [Parameter(Mandatory)] [string]$Level,
        [Parameter(Mandatory)] [string]$Text,
        [string]$Subject,
        [string]$Volume,
        [string]$Detail,
        [switch]$NoNotify,
        [switch]$EvenAtCritical
    )

    $fields = @{} + $PSBoundParameters
    $fields.Remove('NoNotify')
    $fields.Remove('EvenAtCritical')
    $entry = New-DashboardEvent @fields
    $script:events.Add($entry)
    $script:eventsDirty = $true
    Write-DashboardLog -Message ('Event {0} [{1}]: {2}' -f $Array, $Kind, $entry.text)
    if (-not $NoNotify) { Add-NotificationEvent -Entry $entry -EvenAtCritical:$EvenAtCritical }
}

# Compares each array's new row with its previous one. Arrays with no previous row (first collection with no
# cache, or newly added to the map) are skipped, so a restart never floods the timeline. Capacity and alarm
# changes are only judged on fresh reads; stale rows just repeat old numbers.
function Update-EventTimeline {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()] [object[]]$Previous = @(),
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Current
    )

    $before = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($old in $Previous) { $before[[string]$old.Name] = $old }
    $rank = @{ ok = 0; warning = 1; critical = 2 }

    foreach ($row in $Current) {
        if (-not $before.ContainsKey($row.Name)) { continue }
        $old       = $before[$row.Name]
        $oldStatus = [string](Get-FieldValue -Object $old -Name 'Status')

        # Status
        if ($oldStatus -and $oldStatus -ne 'Checking' -and $oldStatus -ne $row.Status) {
            $level = switch ($row.Status) { 'Up' { 'ok' } 'Stale' { 'warn' } default { 'crit' } }
            $text  = '{0} -> {1}' -f $statusLabel[$oldStatus], $statusLabel[$row.Status]
            if ($row.Status -ne 'Up' -and $row.Message) { $text += " ($($row.Message))" }
            Add-DashboardEvent -Array $row.Name -Kind status -Level $level -Text $text
        }
        if ($row.Status -ne 'Up') { continue }

        # Capacity level
        $oldSeverity = [string](Get-FieldValue -Object $old -Name 'Severity')
        $newSeverity = [string]$row.Severity
        if ($rank.ContainsKey($oldSeverity) -and $rank.ContainsKey($newSeverity) -and $oldSeverity -ne $newSeverity) {
            $pct = '{0:N1}% free' -f $row.FreePercent
            if ($rank[$newSeverity] -gt $rank[$oldSeverity]) {
                $limit = if ($newSeverity -eq 'critical') { $CriticalPercent } else { $WarningPercent }
                Add-DashboardEvent -Array $row.Name -Kind capacity -Level (ConvertTo-EventLevel -Severity $newSeverity) -Text "Reached $newSeverity level: $pct (at or below $limit%)"
            }
            else {
                Add-DashboardEvent -Array $row.Name -Kind capacity -Level ok -Text "Improved from $oldSeverity to $newSeverity`: $pct"
            }
        }

        # Hardware: problems appearing or clearing (keyed by component + text), and controller failovers.
        # Skipped when either read has no hardware data, since "no problems" would then just mean "unknown".
        $oldHw = Get-FieldValue -Object $old -Name 'Hardware'
        $newHw = Get-FieldValue -Object $row -Name 'Hardware'
        if ($null -ne $oldHw -and $null -ne $newHw -and -not (Get-FieldValue -Object $row -Name 'HardwareError')) {
            $problemKey = { param($p) '{0}|{1}' -f (Get-FieldValue -Object $p -Name 'Component'), (Get-FieldValue -Object $p -Name 'Text') }
            $oldProblems = @{}
            foreach ($p in @(Get-FieldValue -Object $oldHw -Name 'Problems')) { if ($null -ne $p) { $oldProblems[(& $problemKey $p)] = $p } }
            $newProblems = @{}
            foreach ($p in @(Get-FieldValue -Object $newHw -Name 'Problems')) { if ($null -ne $p) { $newProblems[(& $problemKey $p)] = $p } }
            foreach ($key in $newProblems.Keys) {
                if ($oldProblems.ContainsKey($key)) { continue }
                $p = $newProblems[$key]
                Add-DashboardEvent -Array $row.Name -Kind hardware -Level (ConvertTo-EventLevel -Severity (Get-FieldValue -Object $p -Name 'Severity')) -Text (
                    '{0}: {1}' -f (Get-FieldValue -Object $p -Name 'Component'), (Get-FieldValue -Object $p -Name 'Text'))
            }
            foreach ($key in $oldProblems.Keys) {
                if ($newProblems.ContainsKey($key)) { continue }
                $p = $oldProblems[$key]
                Add-DashboardEvent -Array $row.Name -Kind hardware -Level ok -Text (
                    'Cleared - {0}: {1}' -f (Get-FieldValue -Object $p -Name 'Component'), (Get-FieldValue -Object $p -Name 'Text'))
            }
            $oldActive = @(Get-FieldValue -Object $oldHw -Name 'Active') -join ', '
            $newActive = @(Get-FieldValue -Object $newHw -Name 'Active') -join ', '
            if ($oldActive -and $newActive -and $oldActive -ne $newActive) {
                Add-DashboardEvent -Array $row.Name -Kind hardware -Level warn -Text "Controller failover: active controller $oldActive -> $newActive"
            }
        }

        # Alarms, keyed by severity + object + text (stable across reads). Skipped when either read's
        # alarm lookup failed, since "no alarms" would then just mean "unknown".
        if ((Get-FieldValue -Object $old -Name 'AlarmError') -or $row.AlarmError) { continue }
        # Acknowledged alarms are listed too. They don't count as new (info level, so no notification), acknowledging
        # one is recorded as such rather than as "cleared", and the first round after an upgrade, when the old row's
        # list didn't include acknowledged alarms, leaves them out so they don't all appear as new.
        $alarmKey  = { param($a) '{0}|{1}|{2}' -f $a.Severity, $a.Object, $a.Description }
        $bothAll   = [bool](Get-FieldValue -Object $old -Name 'AlarmsAll')
        $oldAlarms = @{}
        foreach ($a in @(Get-FieldValue -Object $old -Name 'Alarms')) { if ($null -ne $a) { $oldAlarms[(& $alarmKey $a)] = $a } }
        $newAlarms = @{}
        foreach ($a in @($row.Alarms)) { if ($null -ne $a -and ($bothAll -or -not $a.Acknowledged)) { $newAlarms[(& $alarmKey $a)] = $a } }

        foreach ($key in $newAlarms.Keys) {
            $a    = $newAlarms[$key]
            $what = if ($a.Object) { "$($a.Object): $($a.Description)" } else { $a.Description }
            if ($oldAlarms.ContainsKey($key)) {
                if ($a.Acknowledged -and -not $oldAlarms[$key].Acknowledged) {
                    Add-DashboardEvent -Array $row.Name -Kind alarm -Level info -Text "Alarm acknowledged ($($a.Severity)) - $what"
                }
                continue
            }
            if ($a.Acknowledged) {
                Add-DashboardEvent -Array $row.Name -Kind alarm -Level info -Text "New $($a.Severity) alarm, already acknowledged - $what"
                continue
            }
            Add-DashboardEvent -Array $row.Name -Kind alarm -Level (ConvertTo-EventLevel -Severity $a.Severity) -Text "New $($a.Severity) alarm - $what"
        }
        if (-not $bothAll) { continue }
        foreach ($key in $oldAlarms.Keys) {
            if ($newAlarms.ContainsKey($key)) { continue }
            $a    = $oldAlarms[$key]
            $what = if ($a.Object) { "$($a.Object): $($a.Description)" } else { $a.Description }
            Add-DashboardEvent -Array $row.Name -Kind alarm -Level ok -Text "Alarm cleared ($($a.Severity)) - $what"
        }
    }
}

function Save-EventTimeline {
    [CmdletBinding()]
    param()

    if (-not $script:eventsDirty) { return }
    $cutoff = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $EventDays * 86400
    $kept   = [System.Collections.Generic.List[object]]::new()
    foreach ($e in $script:events) { if ([long]$e.t -ge $cutoff) { $kept.Add($e) } }
    if ($kept.Count -gt 5000) { $kept.RemoveRange(0, $kept.Count - 5000) }
    $script:events = $kept

    if ($EventFile) {
        $saved = Save-FileAtomic -Path $EventFile -Description 'event file' -Text {
            [ordered]@{ version = 1; events = $script:events; protection = $script:protectionAlerts } | ConvertTo-Json -Depth 5 -Compress
        }
        if (-not $saved) { return }
    }
    $script:eventsDirty = $false
}

# The event level for a severity: critical -> crit, warning -> warn, anything else (info, notice) -> info.
# Severities (alarms, array log entries, hardware problems, spikes) use the array's words; event levels are the
# timeline's own short ones, which also name its CSS classes.
function ConvertTo-EventLevel {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Severity
    )

    switch ($Severity) {
        'critical' { 'crit' }
        'warning' { 'warn' }
        default { 'info' }
    }
}

function Get-EventSummary {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param()

    $dayAgo = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 86400
    $recent = 0
    foreach ($e in $script:events) { if ([long]$e.t -ge $dayAgo) { $recent++ } }
    $latest = if ($script:events.Count) { $script:events[$script:events.Count - 1] } else { $null }
    [ordered]@{
        total   = $script:events.Count
        last24h = $recent
        latest  = $latest
        version = if ($latest) { '{0}-{1}' -f $script:events.Count, $latest.t } else { '0' }
    }
}

# ----- Protection events -------------------------------------------------------------------------------------

# A volume collection's level as alerts see it: critical, warning, or ok (on time; new, synchronous and no schedule
# count as on time).
function Get-ProtectionAlertLevel {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()] [AllowEmptyString()] [string]$Level)
    if ($Level -in 'critical', 'warning') { $Level } else { 'ok' }
}

# Records each volume collection whose level changed between two judgements of the fleet's protection
# (Get-FleetProtection, before and after a round) as a protection event at its new level: warning or critical, or
# Cleared when back on time (critical -> warning is a warning). Only the alert level counts (Get-ProtectionAlertLevel),
# so nothing is emailed while it stays the same. A collection Not read now is skipped (a read failure is never a
# change), and one Not read before is compared by its last level. With no judgement from before the round, each
# collection is compared with its last level kept in the event file (levels); arrays never judged (first run, newly
# added) have no changes. The event's text gives the change and its reason; its detail the lag and impacted volumes.
#
# The first time an array's protection is judged with protection emailed (-NotifyKinds), it gets its baseline: every
# collection already at warning or critical goes into the next email, once (marked in the event file when it is sent,
# so a restart doesn't send it again). That round's changes on the array are recorded but not emailed, since the
# baseline already lists them.
#
# A silenced collection (src/Silences.ps1) has its changes recorded but not emailed (Add-NotificationEvent), and is
# left out of the baseline. Back on time, its Cleared is emailed (Test-RecoveryNews) and the silence ends. A silence
# whose until has passed ends at the collection's next judgement: still at warning or critical with no change, one
# event says so ("silence expired, still Warning"), emailed like a change; a change that round is emailed as usual.
# A collection Not read keeps its silence, expired or not, until it is read again.
#
# A volume unprotected now (Get-UnprotectedVolume) that wasn't in the judgement before (a schedule removed, a new
# volume created without one, one back online) is a protection event at warning about that volume, emailed under the
# usual rules; one unprotected before that has a snapshot schedule now is Cleared, emailed when its warning was
# (Test-RecoveryNews). Volumes have no silences. With no judgement from before the round, the array's unprotected
# volumes kept in the event file are compared with; an array never judged has no changes, so volumes already
# unprotected when first judged are never emailed. Arrays whose unprotected volumes aren't known now (stale) are
# skipped, and compared when they are again.
function Update-ProtectionEvent {
    [CmdletBinding()]
    param(
        [AllowNull()] [object]$Previous,
        [Parameter(Mandatory)] [object]$Current
    )

    $levelName = @{ ok = 'On time'; warning = 'Warning'; critical = 'Critical' }
    $reasonText = { param($Collection, [string]$Level) if ($Level -ne 'ok' -and $Collection.reason) { " ($($Collection.reason))" } else { '' } }
    $detailText = {
        param($Collection)
        $volumes = @($Collection.impacted | ForEach-Object -Process { [string]$_.name })
        $lines = @('Lag ' + $(if ($null -ne $Collection.lag) { Format-DurationText -Seconds $Collection.lag } else { 'unknown: nothing taken yet' }))
        if ($volumes.Count) { $lines += 'Impacted volumes: ' + ($volumes -join ', ') }
        $lines -join '. '
    }

    $before = @{}
    $judgedBefore = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($c in @(Get-FieldValue -Object $Previous -Name 'collections')) {
        if ($null -eq $c) { continue }
        $level = if ($c.level -eq 'unread') { $c.lastLevel } else { $c.level }
        if ($null -eq $level) { continue }
        $key = Get-CollectionKey -Array $c.array -Name $c.name
        # One that couldn't be judged (bad data, an old cache) keeps its last level.
        if ($level -ne 'unjudged') { $before[$key] = Get-ProtectionAlertLevel -Level $level }
        elseif ($script:protectionAlerts.levels.ContainsKey($key)) { $before[$key] = $script:protectionAlerts.levels[$key] }
        [void]$judgedBefore.Add([string]$c.array)
    }

    $judged = @(@($Current.collections) | Where-Object -FilterScript { $null -ne $_ -and $_.level -ne 'unread' })
    $n = $script:notify
    $baselineArrays = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if ($null -ne $n -and $n.Kinds -contains 'protection') {
        foreach ($c in $judged) {
            $array = [string]$c.array
            if (-not ($script:protectionAlerts.baseline.ContainsKey($array) -or $script:protectionBaselineQueued.Contains($array))) { [void]$baselineArrays.Add($array) }
        }
    }

    $levels = $script:protectionAlerts.levels
    $knownArrays = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($key in $levels.Keys) { [void]$knownArrays.Add($key.Split('|')[0]) }
    foreach ($c in $judged) {
        if ($c.level -eq 'unjudged') { continue }
        $key = Get-CollectionKey -Array $c.array -Name $c.name
        # Not judged before this round: its last level kept (levels), or on time if its array was judged (a new
        # collection). An array with no levels yet but its baseline sent (an event file from before levels were kept)
        # goes by the level emailed, else on time. Otherwise the array is new and has no changes.
        $old = if ($before.ContainsKey($key)) { $before[$key] }
               elseif ($judgedBefore.Contains([string]$c.array)) { 'ok' }
               elseif ($levels.ContainsKey($key)) { $levels[$key] }
               elseif ($knownArrays.Contains([string]$c.array)) { 'ok' }
               elseif ($script:protectionAlerts.baseline.ContainsKey([string]$c.array)) {
                   if ($script:protectionAlerts.emailed.ContainsKey($key)) { $script:protectionAlerts.emailed[$key] } else { 'ok' }
               }
               else { $null }
        $new = Get-ProtectionAlertLevel -Level $c.level
        if (-not $levels.ContainsKey($key) -or $levels[$key] -ne $new) { $levels[$key] = $new; $script:eventsDirty = $true }
        $changed = $null -ne $old -and $old -ne $new
        $expired = $false
        $silence = Get-Silence -Array $c.array -Kind 'protection' -Subject $c.name
        if ($null -ne $silence -and $new -ne 'ok' -and $silence.until -le [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) {
            # Expired while still a problem: ended before the event, so the event is emailed.
            $null = Remove-Silence -Array $c.array -Subject $c.name -Why expired -NoRecord
            $silence = $null
            $expired = $true
            if (-not $changed) {
                Add-DashboardEvent -Array $c.array -Kind protection -Level (ConvertTo-EventLevel -Severity $new) `
                    -Text ('{0}: silence expired, still {1}{2}' -f $c.name, $levelName[$new], (& $reasonText $c $new)) `
                    -Subject $c.name -Detail (& $detailText $c) -NoNotify:($baselineArrays.Contains([string]$c.array))
            }
        }
        # Late, then no snapshot schedule (deleted, or set to keep no snapshots): not judged any more, but not back on
        # time either. A warning, emailed (its silence, about being late, ends first); its volumes are unprotected and
        # alerted on their own. It isn't emailed as late any more, so a later recovery isn't news. A synchronous
        # collection stays synchronous without schedules. -NotifyLevel Critical sends it too after a critical email.
        if ($changed -and $new -eq 'ok' -and @($c.schedules).Count -eq 0) {
            $emailedCritical = $script:protectionAlerts.emailed.ContainsKey($key) -and $script:protectionAlerts.emailed[$key] -eq 'critical'
            if ($null -ne $silence) { $null = Remove-Silence -Array $c.array -Subject $c.name -Why unscheduled; $silence = $null }
            Add-DashboardEvent -Array $c.array -Kind protection -Level warn `
                -Text ('{0}: {1} -> no snapshot schedule (its volumes are unprotected)' -f $c.name, $levelName[$old]) `
                -Subject $c.name -NoNotify:($baselineArrays.Contains([string]$c.array)) -EvenAtCritical:$emailedCritical
            if ($script:protectionAlerts.emailed.Remove($key)) { $script:eventsDirty = $true }
        }
        elseif ($changed) {
            Add-DashboardEvent -Array $c.array -Kind protection -Level $(if ($new -eq 'ok') { 'ok' } else { ConvertTo-EventLevel -Severity $new }) `
                -Text ('{0}: {1} -> {2}{3}{4}' -f $c.name, $levelName[$old], $levelName[$new], (& $reasonText $c $new), $(if ($expired) { ' (silence expired)' } else { '' })) `
                -Subject $c.name -Detail (& $detailText $c) -NoNotify:($baselineArrays.Contains([string]$c.array))
        }
        # Back on time: the silence ends (after its Cleared, which it made news), as does one that ran out while on time.
        if ($null -ne $silence -and $new -eq 'ok' -and ($changed -or $silence.until -le [DateTimeOffset]::UtcNow.ToUnixTimeSeconds())) {
            $null = Remove-Silence -Array $c.array -Subject $c.name -Why $(if ($changed) { 'recovered' } else { 'expired' })
        }
    }

    # Volumes becoming unprotected, and protected again (Get-UnprotectedChange).
    $unprotectedBefore = @{}
    foreach ($a in @(Get-FieldValue -Object $Previous -Name 'unprotected')) {
        if ($null -ne $a -and (Get-FieldValue -Object $a -Name 'known')) { $unprotectedBefore[[string]$a.array] = [string[]]@($a.volumes | ForEach-Object -Process { [string]$_.name }) }
    }
    $volumeProtection = Get-VolumeProtection
    $keptLists = $script:protectionAlerts.unprotected
    foreach ($a in @($Current.unprotected)) {
        if ($null -eq $a -or $a.stale -or -not $a.known) { continue }
        $array = [string]$a.array
        $names = [string[]]@($a.volumes | ForEach-Object -Process { [string]$_.name })
        # Compared with the judgement before the round, else the list kept in the event file (an empty list is a
        # list); never judged, nothing to compare with.
        $hasBefore = $unprotectedBefore.ContainsKey($array) -or $keptLists.ContainsKey($array)
        if ($hasBefore) {
            $before = if ($unprotectedBefore.ContainsKey($array)) { $unprotectedBefore[$array] } else { $keptLists[$array] }
            $change = Get-UnprotectedChange -Array $array -Before $before -Now @($a.volumes) -Judged $volumeProtection
            foreach ($v in $change.unprotected) {
                Add-DashboardEvent -Array $array -Kind protection -Level warn -Text ('{0}: unprotected, {1}' -f $v.name, $v.reason) `
                    -Volume $v.name -NoNotify:($baselineArrays.Contains($array))
            }
            foreach ($v in $change.protected) {
                Add-DashboardEvent -Array $array -Kind protection -Level ok -Text ('{0}: protected, in volume collection {1}' -f $v.name, $v.collection) `
                    -Volume $v.name -NoNotify:($baselineArrays.Contains($array))
            }
        }
        if (-not $keptLists.ContainsKey($array) -or ($keptLists[$array] -join '|') -cne ($names -join '|')) { $keptLists[$array] = $names; $script:eventsDirty = $true }
        # Volumes on it no longer unprotected (protected, gone, offline) are forgotten as emailed.
        $unprotectedKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($name in $names) { [void]$unprotectedKeys.Add((Get-VolumeKey -Array $array -Name $name)) }
        $prefix = Get-VolumeKey -Array $array -Name ''
        foreach ($key in @($script:protectionAlerts.emailedVolumes.Keys)) {
            if ($key.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase) -and -not $unprotectedKeys.Contains($key)) {
                [void]$script:protectionAlerts.emailedVolumes.Remove($key); $script:eventsDirty = $true
            }
        }
    }

    # Collections no longer there (deleted or renamed) on an array judged now are forgotten. Arrays not monitored now
    # keep theirs: a run on some arrays (-ArrayNameOrIPAddress) mustn't lose the others' state.
    $listed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($c in @($Current.collections)) { if ($null -ne $c) { [void]$listed.Add((Get-CollectionKey -Array $c.array -Name $c.name)) } }
    $judgedArrays = @($judged | ForEach-Object -Process { [string]$_.array } | Sort-Object -Unique)
    foreach ($kept in $script:protectionAlerts.emailed, $levels) {
        foreach ($key in @($kept.Keys)) {
            if ($judgedArrays -contains $key.Split('|')[0] -and -not $listed.Contains($key)) { [void]$kept.Remove($key); $script:eventsDirty = $true }
        }
    }
    foreach ($silence in @($script:silences.Values | Where-Object -FilterScript { $_.kind -eq 'protection' -and $judgedArrays -contains $_.array })) {
        if (-not $listed.Contains((Get-CollectionKey -Array $silence.array -Name $silence.subject))) {
            $null = Remove-Silence -Array $silence.array -Subject $silence.subject -Why gone
        }
    }

    # Baseline emails: marked sent when they are (Send-PendingNotification); an array with nothing to list at once.
    foreach ($array in $baselineArrays) {
        $entries = @()
        foreach ($c in @($judged | Where-Object -FilterScript { $_.array -eq $array })) {
            # One that can't be judged now is listed at the level it was last judged.
            $key = Get-CollectionKey -Array $c.array -Name $c.name
            $level = if ($c.level -ne 'unjudged') { $c.level } elseif ($levels.ContainsKey($key)) { $levels[$key] } else { 'ok' }
            if ((Get-ProtectionAlertLevel -Level $level) -eq 'ok') { continue }
            $detail = if ($c.level -eq 'unjudged') { "Its snapshot schedules can't be judged now; as last judged." } else { & $detailText $c }
            $entry = New-DashboardEvent -Array $array -Kind protection -Level (ConvertTo-EventLevel -Severity $level) `
                -Text ('{0} is {1}{2}' -f $c.name, $levelName[$level], (& $reasonText $c $level)) -Subject $c.name -Detail $detail
            $entry | Add-Member -NotePropertyName baseline -NotePropertyValue $true
            Add-NotificationEvent -Entry $entry
            $entries += $entry
        }
        if (@($entries | Where-Object -FilterScript { $n.Queue -contains $_ }).Count) {
            [void]$script:protectionBaselineQueued.Add($array)
            Write-DashboardLog -Message "Protection baseline email for $array queued."
        }
        else {
            $script:protectionAlerts.baseline[$array] = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            $script:eventsDirty = $true
        }
    }
}
