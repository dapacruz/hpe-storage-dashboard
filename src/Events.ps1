# The event timeline and email notifications.
# Dot-sourced by Start-HPEStorageDashboard.ps1 into its script scope: it uses that script's parameters
# and shares its $script: state, so files load in the order listed there.

# ----- Event timeline ---------------------------------------------------------------------------------------
# Events are { t = unix seconds; array; kind = status|capacity|hardware|alarm|performance|protection|test;
# level = crit|warn|ok|info|test; text }. A protection event also has subject (the volume collection), volumes (its
# impacted volumes) and protectionLevel (its new level: ok, warning or critical).

$events      = [System.Collections.Generic.List[object]]::new()
$eventsDirty = $false
# Protection email state, kept in the event file so a restart neither resends the baseline email nor forgets who
# was told about a problem: baseline, the arrays whose baseline email has gone out (array -> Unix seconds), and
# told, the volume collections emailed at warning or critical and not yet as recovered ('array|collection' -> Unix
# seconds), so their recovery is emailed however long ago that was.
$protectionAlerts = @{
    baseline = [System.Collections.Generic.Dictionary[string, long]]::new([System.StringComparer]::OrdinalIgnoreCase)
    told     = [System.Collections.Generic.Dictionary[string, long]]::new([System.StringComparer]::OrdinalIgnoreCase)
}
# Arrays whose baseline email is queued but not sent yet: marked in baseline once it is, so a restart before then
# sends it.
$protectionBaselineQueued = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$statusLabel = @{ Up = 'Online'; Stale = 'Stale'; Down = 'Unreachable'; LoginFailed = 'Login failed'; Error = 'Error'; Checking = 'Checking' }

if ($EventFile -and (Test-Path -LiteralPath $EventFile -PathType Leaf)) {
    try {
        $savedEvents = Get-Content -LiteralPath $EventFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        foreach ($savedEvent in @($savedEvents.events)) { $events.Add($savedEvent) }
        $savedAlerts = Get-FieldValue -Object $savedEvents -Name 'protection'
        foreach ($name in @('baseline', 'told')) {
            $saved = Get-FieldValue -Object $savedAlerts -Name $name
            if ($null -eq $saved) { continue }
            foreach ($p in $saved.PSObject.Properties) { $protectionAlerts[$name][$p.Name] = [long]$p.Value }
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
    $kinds = @($NotifyKinds | ForEach-Object -Process { $_ -split '[,;\s]+' } | Where-Object -FilterScript { $_ } | ForEach-Object -Process { $_.ToLowerInvariant() })
    $badKinds = @($kinds | Where-Object -FilterScript { $_ -notin 'status', 'capacity', 'alarm', 'hardware', 'performance', 'protection' })
    if ($badKinds.Count) { throw "-NotifyKinds: unknown kind(s) $($badKinds -join ', '). Use status, capacity, alarm, hardware, performance, protection." }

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
    # Decides whether a newly recorded event goes into the next email.
    param($Entry)
    $n = $script:notify
    if ($null -eq $n -or $Entry.kind -notin $n.Kinds) { return }
    $now = Get-Date
    # A volume collection's protection is told per collection: its recovery is emailed when its problem was, however
    # long ago (an array's other recoveries only within 24 hours).
    $protection = $Entry.kind -eq 'protection'
    $subject    = if ($protection) { '{0}|{1}' -f $Entry.array, (Get-FieldValue -Object $Entry -Name 'subject') }
    switch ($Entry.level) {
        'crit' { }
        'warn' { if ($n.Critical) { return } }
        'ok' {
            # A recovery only matters if we told someone about the problem.
            if ($protection) { if (-not $script:protectionAlerts.told.ContainsKey($subject)) { return } }
            elseif (-not $n.Notified.ContainsKey($Entry.array) -or ($now - $n.Notified[$Entry.array]).TotalHours -gt 24) { return }
        }
        default { return }
    }
    # A protection event's text carries its lag, so it repeats by the change alone (the text before its details).
    $key = '{0}|{1}' -f $Entry.array, $(if ($protection) { ($Entry.text -split ' \(', 2)[0] } else { $Entry.text })
    if ($NotifyRepeatMinutes -gt 0 -and $n.Recent.ContainsKey($key) -and ($now - $n.Recent[$key]).TotalMinutes -lt $NotifyRepeatMinutes) { return }
    $n.Recent[$key] = $now
    if ($protection) {
        if ($Entry.level -ne 'ok') { $script:protectionAlerts.told[$subject] = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }
        elseif ((Get-FieldValue -Object $Entry -Name 'protectionLevel') -eq 'ok') { [void]$script:protectionAlerts.told.Remove($subject) }
        $script:eventsDirty = $true
    }
    elseif ($Entry.level -ne 'ok') { $n.Notified[$Entry.array] = $now }
    $n.Queue.Add($Entry)
    if ($n.Queue.Count -gt 200) { $n.Queue.RemoveRange(0, $n.Queue.Count - 200) }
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
            $sentCount = [math]::Min($p.Count, $n.Queue.Count)
            foreach ($e in $n.Queue.GetRange(0, $sentCount)) {
                if (-not (Get-FieldValue -Object $e -Name 'baseline')) { continue }
                $script:protectionAlerts.baseline[[string]$e.array] = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                [void]$script:protectionBaselineQueued.Remove([string]$e.array)
                $script:eventsDirty = $true
            }
            $n.Queue.RemoveRange(0, $sentCount)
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
        $note = 'Protection baseline: these volume collections were already at warning or critical when their protection was first judged. From now on, protection is emailed only when a collection''s level changes.'
        [void]$html.Append("<p style=""margin:0 0 12px"">$(& $enc $note)</p>")
        [void]$text.AppendLine($note).AppendLine()
    }
    [void]$html.Append('<table cellpadding="6" cellspacing="0" style="border-collapse:collapse;font-size:13px">')
    [void]$html.Append('<tr style="background:#f3f5f8;text-align:left"><th>Time</th><th>Level</th><th>Array</th><th>Kind</th><th>Event</th></tr>')
    foreach ($e in ($items | Sort-Object -Property @{ Expression = { @{ crit = 0; warn = 1; test = 2; ok = 3 }[$_.level] } }, t)) {
        $when = [DateTimeOffset]::FromUnixTimeSeconds([long]$e.t).LocalDateTime.ToString('g')
        $kind = if (Get-FieldValue -Object $e -Name 'baseline') { "$($e.kind) (baseline)" } else { $e.kind }
        $volumes = @(Get-FieldValue -Object $e -Name 'volumes') | Where-Object -FilterScript { $_ }
        $impacted = if ($volumes) { 'Impacted volumes: ' + ($volumes -join ', ') }
        [void]$html.Append(('<tr style="border-top:1px solid #e2e6ec"><td style="white-space:nowrap">{0}</td><td style="color:{1};font-weight:600">{2}</td><td>{3}</td><td>{4}</td><td>{5}{6}</td></tr>' -f
            (& $enc $when), $color[$e.level], $label[$e.level], (& $enc $e.array), (& $enc $kind), (& $enc ($e.text -replace ' -> ', ' → ')),
            $(if ($impacted) { '<br><span style="color:#5b6573">{0}</span>' -f (& $enc $impacted) } else { '' })))
        [void]$text.AppendLine(('{0}  {1,-8}  {2}  [{3}]  {4}' -f $when, $label[$e.level], $e.array, $kind, $e.text))
        if ($impacted) { [void]$text.AppendLine("    $impacted") }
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
            Count = $items.Count; Subject = $subject; Started = Get-Date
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

function Add-DashboardEvent {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Array,
        [Parameter(Mandatory)] [ValidateSet('status', 'capacity', 'alarm', 'performance', 'hardware', 'protection')] [string]$Kind,
        [Parameter(Mandatory)] [ValidateSet('crit', 'warn', 'ok', 'info')] [string]$Level,
        [Parameter(Mandatory)] [string]$Text,
        # Extra fields for the entry (a protection event's subject, volumes and protectionLevel).
        [System.Collections.IDictionary]$Detail,
        # Record it in the timeline without emailing it.
        [switch]$NoNotify
    )

    if ($Text.Length -gt 240) { $Text = $Text.Substring(0, 237) + '...' }
    $entry = [ordered]@{
        t     = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        array = $Array
        kind  = $Kind
        level = $Level
        text  = $Text
    }
    if ($null -ne $Detail) { foreach ($key in $Detail.Keys) { $entry[$key] = $Detail[$key] } }
    $script:events.Add([pscustomobject]$entry)
    $script:eventsDirty = $true
    Write-DashboardLog -Message ('Event {0} [{1}]: {2}' -f $Array, $Kind, $Text)
    if ($NoNotify) { return }
    try { Add-NotificationEvent -Entry $script:events[$script:events.Count - 1] }
    catch { Write-DashboardLog -Level Warning -Message "Notification queueing failed: $($_.Exception.Message)" }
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
            [ordered]@{ version = 1; events = $script:events; protection = $script:protectionAlerts } | ConvertTo-Json -Depth 4 -Compress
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

# A lag for an event's text: minutes, hours, or days past 2 days.
function Format-ProtectionLag {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()] [object]$Seconds)
    if ($null -eq $Seconds) { return 'nothing taken yet' }
    $s = [double]$Seconds
    if ($s -lt 3600) { return '{0:N0} min' -f [math]::Max(0, $s / 60) }
    if ($s -lt 172800) { return '{0:N0} h' -f ($s / 3600) }
    '{0:N1} days' -f ($s / 86400)
}

# Records each volume collection whose level changed between two judgements of the fleet's protection
# (Get-FleetProtection, before and after a round) as a protection event at its new level: warning or critical, or
# Cleared when back on time (critical -> warning is a warning). Only the level counts (on time, warning, critical;
# new, synchronous and no schedule count as on time), so nothing is emailed while it stays the same. A collection
# Not read now is skipped (a read failure is never a change), and one Not read before is compared by its last level.
# Arrays not judged before (first run, newly added) have no changes.
#
# The first time an array's protection is judged with protection emailed (-NotifyKinds), it gets its baseline: every
# collection already at warning or critical goes into the next email, once (marked in the event file when it is sent,
# so a restart doesn't send it again). That round's changes on the array are recorded but not emailed, since the baseline already lists them.
function Update-ProtectionEvent {
    [CmdletBinding()]
    param(
        [AllowNull()] [object]$Previous,
        [Parameter(Mandatory)] [object]$Current
    )

    $bucket = { param($Level) if ($Level -in 'critical', 'warning') { $Level } else { 'ok' } }
    $word   = @{ ok = 'On time'; warning = 'Warning'; critical = 'Critical' }
    $before = @{}
    $judgedBefore = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($c in @(Get-FieldValue -Object $Previous -Name 'collections')) {
        if ($null -eq $c) { continue }
        $level = if ($c.level -eq 'unread') { $c.lastLevel } else { $c.level }
        if ($null -eq $level) { continue }
        $before['{0}|{1}' -f $c.array, $c.name] = & $bucket $level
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
    $describe = {
        param($C, [string]$Level)
        $why = @()
        if ($Level -ne 'ok' -and $C.reason) { $why += $C.reason }
        $why += 'lag ' + (Format-ProtectionLag -Seconds $C.lag)
        '({0})' -f ($why -join ', ')
    }
    $detail = {
        param($C, [string]$Level)
        [ordered]@{ subject = [string]$C.name; volumes = @($C.impacted | ForEach-Object -Process { [string]$_.name }); protectionLevel = $Level }
    }

    foreach ($c in $judged) {
        $key = '{0}|{1}' -f $c.array, $c.name
        $old = if ($before.ContainsKey($key)) { $before[$key] } elseif ($judgedBefore.Contains([string]$c.array)) { 'ok' } else { $null }
        $new = & $bucket $c.level
        if ($null -eq $old -or $old -eq $new) { continue }
        # Better but still warning (from critical) is a warning, not Cleared.
        $level = switch ($new) { 'ok' { 'ok' } 'critical' { 'crit' } default { 'warn' } }
        Add-DashboardEvent -Array $c.array -Kind protection -Level $level -Detail (& $detail $c $new) -NoNotify:($baselineArrays.Contains([string]$c.array)) `
            -Text ('{0}: {1} -> {2} {3}' -f $c.name, $word[$old], $word[$new], (& $describe $c $new))
    }

    # Collections no longer there (deleted or renamed) on an array judged now are no longer told about.
    $listed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($c in @($Current.collections)) { if ($null -ne $c) { [void]$listed.Add(('{0}|{1}' -f $c.array, $c.name)) } }
    $judgedArrays = @($judged | ForEach-Object -Process { [string]$_.array } | Sort-Object -Unique)
    foreach ($key in @($script:protectionAlerts.told.Keys)) {
        if ($judgedArrays -contains $key.Split('|')[0] -and -not $listed.Contains($key)) { [void]$script:protectionAlerts.told.Remove($key); $script:eventsDirty = $true }
    }

    # Baseline emails: marked sent when they are (Send-PendingNotification); an array with nothing to list at once.
    foreach ($array in $baselineArrays) {
        $queued = if ($null -ne $n) { $n.Queue.Count } else { 0 }
        foreach ($c in @($judged | Where-Object -FilterScript { $_.array -eq $array -and $_.level -in 'critical', 'warning' })) {
            $entry = [ordered]@{
                t        = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                array    = [string]$c.array
                kind     = 'protection'
                level    = if ($c.level -eq 'critical') { 'crit' } else { 'warn' }
                text     = '{0} is {1} {2}' -f $c.name, $word[$c.level], (& $describe $c $c.level)
                baseline = $true
            }
            foreach ($pair in (& $detail $c $c.level).GetEnumerator()) { $entry[$pair.Key] = $pair.Value }
            try { Add-NotificationEvent -Entry ([pscustomobject]$entry) }
            catch { Write-DashboardLog -Level Warning -Message "Notification queueing failed: $($_.Exception.Message)" }
        }
        if ($n.Queue.Count -gt $queued) {
            [void]$script:protectionBaselineQueued.Add($array)
            Write-DashboardLog -Message "Protection baseline email for $array queued."
        }
        else {
            $script:protectionAlerts.baseline[$array] = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            $script:eventsDirty = $true
        }
    }
}
