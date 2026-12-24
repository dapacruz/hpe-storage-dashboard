# HTTP responses and serving the web page from -WebRoot.
# Dot-sourced by Start-HPEStorageDashboard.ps1 into its script scope: it uses that script's parameters
# and shares its $script: state, so files load in the order listed there.

# ----- HTTP plumbing ---------------------------------------------------------------------------------------

function Send-HttpResponse {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Net.HttpListenerContext]$Context,

        [int]$StatusCode = 200,

        [string]$ContentType = 'text/plain; charset=utf-8',

        [AllowEmptyString()]
        [string]$Body = '',

        # Raw bytes to send instead of -Body (static files).
        [byte[]]$Data,

        [string]$CacheControl = 'no-store',

        [string]$ETag,

        # Offers the body as a download with this file name.
        [string]$FileName
    )

    # Plain assignments, not `$bytes = if (...) { ... }`: an if-statement's output goes through the pipeline,
    # which unrolls the byte array (an empty one becomes $null, a full one an object[] of single bytes).
    $bytes = $Data
    if ($null -eq $bytes) { $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body) }
    $response = $Context.Response
    # Large text bodies (the volume list, logs, the page's script) are gzipped when the browser accepts it:
    # several times smaller and quicker to send, for little CPU. Images are already compressed.
    if ($bytes.Length -gt 32KB -and $ContentType -notmatch '^image/|officedocument' -and
        [string]$Context.Request.Headers['Accept-Encoding'] -match '\bgzip\b') {
        $buffer = [System.IO.MemoryStream]::new()
        $gzip   = [System.IO.Compression.GZipStream]::new($buffer, [System.IO.Compression.CompressionLevel]::Fastest, $true)
        $gzip.Write($bytes, 0, $bytes.Length)
        $gzip.Dispose()
        $bytes = $buffer.ToArray()
        $response.AddHeader('Content-Encoding', 'gzip')
        $response.AddHeader('Vary', 'Accept-Encoding')
    }
    $response.StatusCode      = $StatusCode
    $response.ContentType     = $ContentType
    $response.ContentLength64 = $bytes.Length
    $response.Headers['Cache-Control'] = $CacheControl
    if ($ETag) { $response.AddHeader('ETag', $ETag) }
    if ($FileName) {
        $ascii = $FileName -replace '[^\x20-\x7e]', '_' -replace '"', ''
        $response.AddHeader('Content-Disposition', ('attachment; filename="{0}"; filename*=UTF-8''''{1}' -f $ascii, [uri]::EscapeDataString($FileName)))
    }
    $response.OutputStream.Write($bytes, 0, $bytes.Length)
}

# The web page: files under -WebRoot, kept in memory and re-read when they change on disk. The browser keeps a
# copy and checks it on each load (ETag), so a reload costs a 304 unless a file was edited.
$staticTypes = @{
    '.html' = 'text/html; charset=utf-8'
    '.css'  = 'text/css; charset=utf-8'
    '.js'   = 'text/javascript; charset=utf-8'
    '.png'  = 'image/png'
    '.svg'  = 'image/svg+xml'
    '.ico'  = 'image/x-icon'
}
$staticCache = @{}
$webRootFull = $WebRoot.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar

function Send-StaticFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Net.HttpListenerContext]$Context,

        # URL path, without the trailing slash; '' is the page itself.
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Path
    )

    $relative = if ($Path -eq '') { 'index.html' } else { $Path.TrimStart('/') }
    $fullPath = [System.IO.Path]::GetFullPath((Join-Path -Path $WebRoot -ChildPath $relative))
    $type     = $staticTypes[[System.IO.Path]::GetExtension($fullPath).ToLowerInvariant()]
    # Only known file types, and only inside the web root.
    if ($null -eq $type -or -not $fullPath.StartsWith($webRootFull, [System.StringComparison]::OrdinalIgnoreCase) -or
        -not [System.IO.File]::Exists($fullPath)) {
        Send-HttpResponse -Context $Context -StatusCode 404 -Body 'Not found'
        return
    }

    $file  = [System.IO.FileInfo]::new($fullPath)
    $stamp = '{0:x}-{1:x}' -f $file.LastWriteTimeUtc.Ticks, $file.Length
    $entry = $script:staticCache[$fullPath]
    if ($null -eq $entry -or $entry.Stamp -ne $stamp) {
        $entry = @{ Stamp = $stamp; Bytes = [System.IO.File]::ReadAllBytes($fullPath) }
        $script:staticCache[$fullPath] = $entry
    }
    $etag = '"{0}"' -f $stamp
    if ([string]$Context.Request.Headers['If-None-Match'] -eq $etag) {
        Send-HttpResponse -Context $Context -StatusCode 304 -CacheControl 'no-cache' -ETag $etag
        return
    }
    Send-HttpResponse -Context $Context -ContentType $type -Data $entry.Bytes -CacheControl 'no-cache' -ETag $etag
}

# ----- Request routing -------------------------------------------------------------------------------------
# One function per request, called by the server loop in Start-HPEStorageDashboard.ps1. The /api/ routes read
# the script-level state (snapshot, history, events, logs) and answer with JSON; anything else is a file from
# -WebRoot.

# A ?days= value from the query string: at least 1, at most -Maximum, 1 when missing or not a number.
function Get-QueryDays {
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)]
        [System.Net.HttpListenerRequest]$Request,

        [Parameter(Mandatory)]
        [int]$Maximum
    )

    $parsed = 0
    if ([int]::TryParse([string]$Request.QueryString['days'], [ref]$parsed) -and $parsed -ge 1) {
        return [math]::Min($parsed, $Maximum)
    }
    1
}

# A ?hours= value from the query string: 168 (7 days) or 720 (30 days) when asked for, otherwise 24.
function Get-QueryHours {
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)]
        [System.Net.HttpListenerRequest]$Request
    )

    switch ([string]$Request.QueryString['hours']) { '168' { return 168 } '720' { return 720 } }
    24
}

# Events from the last -Days days, newest first, as the /api/events JSON, with the kinds there are (for the filter's hint).
function Get-EventsJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [int]$Days
    )

    $since = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $Days * 86400
    $list  = [System.Collections.Generic.List[object]]::new()
    for ($i = $script:events.Count - 1; $i -ge 0; $i--) {
        if ([long]$script:events[$i].t -lt $since) { break }
        $list.Add($script:events[$i])
    }
    [ordered]@{ days = $Days; kinds = $script:EventKinds; events = $list } | ConvertTo-Json -Depth 4 -Compress
}

# One array's detail panel data as the /api/detail JSON: details, alarms, logs, capacity history and its
# events from the last -EventDays (at most 20). $null when the array isn't in the snapshot.
function Get-ArrayDetailJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Name
    )

    $row = $null
    foreach ($candidate in $script:snapshot.Rows) { if ($candidate.Name -eq $Name) { $row = $candidate; break } }
    if ($null -eq $row) { return $null }

    $since  = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $ForecastDays * 86400
    $points = [System.Collections.Generic.List[object]]::new()
    if ($script:history.ContainsKey($Name)) {
        foreach ($point in $script:history[$Name]) {
            if ($point[$CapacityPoint.At] -ge $since) {
                $points.Add(@([long]$point[$CapacityPoint.At], [long]$point[$CapacityPoint.Used], [long]$point[$CapacityPoint.Capacity]))
            }
        }
    }

    $eventsSince = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $EventDays * 86400
    $arrayEvents = [System.Collections.Generic.List[object]]::new()
    for ($i = $script:events.Count - 1; $i -ge 0 -and $arrayEvents.Count -lt 20; $i--) {
        if ([long]$script:events[$i].t -lt $eventsSince) { break }
        if ($script:events[$i].array -eq $Name) { $arrayEvents.Add($script:events[$i]) }
    }

    [ordered]@{
        name    = $row.Name
        details = Get-FieldValue -Object $row -Name 'Details'
        alarms  = @($row.Alarms)
        logs    = if ($script:arrayLogs.ContainsKey($Name)) { $script:arrayLogs[$Name] } else { $null }
        logsCollecting = $script:logRuns.Count -gt 0
        history = $points
        events  = $arrayEvents
        eventDays = $EventDays
    } | ConvertTo-Json -Depth 8 -Compress
}

# The JSON body of a POST, as a hashtable. Only application/json is accepted: a page on another site can't send
# that without the browser asking first (a CORS preflight this server never approves), so it can't make the
# dashboard save notes or send email.
function Read-JsonBody {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [System.Net.HttpListenerRequest]$Request)

    if ([string]$Request.ContentType -notmatch '^application/json') { throw [System.ArgumentException]::new('Expected a JSON body (Content-Type: application/json).') }
    if ($Request.ContentLength64 -gt 64KB) { throw [System.ArgumentException]::new('Request body too large.') }
    $reader = [System.IO.StreamReader]::new($Request.InputStream, [System.Text.Encoding]::UTF8)
    try { $text = $reader.ReadToEnd() } finally { $reader.Dispose() }
    try { $body = $text | ConvertFrom-Json -AsHashtable -ErrorAction Stop } catch { throw [System.ArgumentException]::new('The body is not valid JSON.') }
    if ($body -isnot [System.Collections.IDictionary]) { throw [System.ArgumentException]::new('Expected a JSON object.') }
    $body
}

# Answers one request and closes it. Errors are logged and answered with a 500, so one bad request never stops
# the server loop.
function Invoke-DashboardRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Net.HttpListenerContext]$Context
    )

    $request = $Context.Request
    $json    = 'application/json; charset=utf-8'
    $path    = $request.Url.AbsolutePath.TrimEnd('/')
    Write-Verbose ('{0} {1}' -f $request.HttpMethod, $request.Url.PathAndQuery)

    try {
        $postRoutes = '/api/summary/notes', '/api/summary/reset-support', '/api/summary/email', '/api/protection/silence'
        if ($request.HttpMethod -ne 'GET' -and -not ($request.HttpMethod -eq 'POST' -and $path -in $postRoutes)) {
            Send-HttpResponse -Context $Context -StatusCode 405 -Body 'Method not allowed'
            return
        }
        if ($request.HttpMethod -eq 'GET' -and $path -in $postRoutes) {
            Send-HttpResponse -Context $Context -StatusCode 405 -Body 'Use POST'
            return
        }

        switch ($path) {
            '/api/status' {
                if ($request.QueryString['refresh'] -eq '1') { Start-ArrayCollection -IncludeDetails }
                Send-HttpResponse -Context $Context -ContentType $json -Body (Get-StatusJson)
            }
            '/api/protection' {
                Send-HttpResponse -Context $Context -ContentType $json -Body (Get-ProtectionJson)
            }
            '/api/protection/silence' {
                # { array, collection, reason, until (yyyy-MM-dd, optional), untilAt (the end of that day where it was
                # picked, Unix seconds, optional) } silences a volume collection's protection alerts;
                # { array, collection, remove: true } ends its silence.
                try {
                    $body = Read-JsonBody -Request $request
                    $name = [string]$body['array']
                    if (-not ($inventory.Name -contains $name)) { throw [System.ArgumentException]::new("Unknown array: $name") }
                    $collection = [string]$body['collection']
                    if (-not $collection) { throw [System.ArgumentException]::new('Expected a volume collection.') }
                    $result = if ($body['remove'] -eq $true) {
                        if ($null -eq (Get-Silence -Array $name -Kind 'protection' -Subject $collection)) { throw [System.ArgumentException]::new("No silence on $collection on $name.") }
                        [ordered]@{ removed = Remove-Silence -Array $name -Subject $collection }
                    }
                    else {
                        [ordered]@{ silence = Set-Silence -Array $name -Subject $collection -Reason ([string]$body['reason']) -Until ([string]$body['until']) -UntilAt ([string]$body['untilAt']) }
                    }
                    Save-EventTimeline
                }
                catch [System.ArgumentException] {
                    Send-HttpResponse -Context $Context -StatusCode 400 -Body $_.Exception.Message
                    break
                }
                Write-DashboardLog -Message ('Protection alerts for {0} on {1} {2}.' -f $collection, $name, $(if ($body['remove'] -eq $true) { 'unsilenced' } else { 'silenced' }))
                Send-HttpResponse -Context $Context -ContentType $json -Body ($result | ConvertTo-Json -Depth 3 -Compress)
            }
            '/api/events' {
                $days = Get-QueryDays -Request $request -Maximum $EventDays
                Send-HttpResponse -Context $Context -ContentType $json -Body (Get-EventsJson -Days $days)
            }
            '/api/logs' {
                $days = Get-QueryDays -Request $request -Maximum $LogDays
                Send-HttpResponse -Context $Context -ContentType $json -Body (Get-FleetLogEntries -Days $days)
            }
            '/api/perfseries' {
                $seriesName = [string]$request.QueryString['name']
                if (-not ($inventory.Name -contains $seriesName)) {
                    Send-HttpResponse -Context $Context -StatusCode 404 -Body "Unknown array: $seriesName"
                    break
                }
                $hours = Get-QueryHours -Request $request
                Send-HttpResponse -Context $Context -ContentType $json -Body (Get-PerfSeries -Name $seriesName -Hours $hours)
            }
            '/api/volumes' {
                Send-HttpResponse -Context $Context -ContentType $json -Body (Get-VolumesJson)
            }
            '/api/volumeseries' {
                $key    = Get-VolumeKey -Array ([string]$request.QueryString['array']) -Name ([string]$request.QueryString['name'])
                $hours  = Get-QueryHours -Request $request
                $series = Get-VolumeSeriesJson -Key $key -Hours $hours
                if ($null -eq $series) {
                    Send-HttpResponse -Context $Context -StatusCode 404 -Body "No history for volume $key"
                    break
                }
                Send-HttpResponse -Context $Context -ContentType $json -Body $series
            }
            '/api/perfmap' {
                $metric = [string]$request.QueryString['metric']
                if ($metric -notin 'latency', 'iops', 'throughput') { $metric = 'latency' }
                $hours = Get-QueryHours -Request $request
                Send-HttpResponse -Context $Context -ContentType $json -Body (Get-PerfMap -Metric $metric -Hours $hours)
            }
            '/api/detail' {
                $name   = [string]$request.QueryString['name']
                $detail = Get-ArrayDetailJson -Name $name
                if ($null -eq $detail) {
                    Send-HttpResponse -Context $Context -StatusCode 404 -Body "Unknown array: $name"
                    break
                }
                Send-HttpResponse -Context $Context -ContentType $json -Body $detail
            }
            '/api/summary' {
                # hide=Protection,Health leaves sections out; without hide, the -SummaryHide default applies.
                $summary = Get-ExecutiveSummary -Name ([string]$request.QueryString['array']) -Hide (Resolve-SummaryHide -Query $request.QueryString['hide'])
                if ($null -eq $summary) {
                    Send-HttpResponse -Context $Context -StatusCode 404 -Body "Unknown array: $($request.QueryString['array'])"
                    break
                }
                $summary['mail'] = Get-SummaryMailStatus
                Send-HttpResponse -Context $Context -ContentType $json -Body ($summary | ConvertTo-Json -Depth 8 -Compress)
            }
            '/api/summary/docx' {
                $summary = Get-ExecutiveSummary -Name ([string]$request.QueryString['array']) -Hide (Resolve-SummaryHide -Query $request.QueryString['hide'])
                if ($null -eq $summary) {
                    Send-HttpResponse -Context $Context -StatusCode 404 -Body "Unknown array: $($request.QueryString['array'])"
                    break
                }
                Send-HttpResponse -Context $Context -ContentType 'application/vnd.openxmlformats-officedocument.wordprocessingml.document' `
                    -Data (New-SummaryDocx -Summary $summary) -FileName (Get-SummaryFileName -Summary $summary)
            }
            '/api/summary/fleet' {
                # ?arrays=1 adds every array's summary, for the combined document.
                $fleet = Get-FleetExecutiveSummary -IncludeArrays:($request.QueryString['arrays'] -eq '1') -Hide (Resolve-SummaryHide -Query $request.QueryString['hide'])
                $fleet['mail'] = Get-SummaryMailStatus
                Send-HttpResponse -Context $Context -ContentType $json -Body ($fleet | ConvertTo-Json -Depth 10 -Compress)
            }
            '/api/summary/fleet/docx' {
                $fleet = Get-FleetExecutiveSummary -IncludeArrays -Hide (Resolve-SummaryHide -Query $request.QueryString['hide'])
                Send-HttpResponse -Context $Context -ContentType 'application/vnd.openxmlformats-officedocument.wordprocessingml.document' `
                    -Data (New-FleetSummaryDocx -Fleet $fleet -Summaries $fleet.summaries) -FileName (Get-FleetFileName)
            }
            '/api/summary/mail' {
                Send-HttpResponse -Context $Context -ContentType $json -Body (Get-SummaryMailStatus | ConvertTo-Json -Depth 4 -Compress)
            }
            '/api/summary/notes' {
                try {
                    $body  = Read-JsonBody -Request $request
                    $name  = [string]$body['array']
                    if (-not ($inventory.Name -contains $name)) { throw [System.ArgumentException]::new("Unknown array: $name") }
                    $notes = $body['notes']
                    if ($notes -isnot [System.Collections.IDictionary]) { throw [System.ArgumentException]::new('Expected notes.') }
                    $saved = Set-SummaryNote -Name $name -Notes ([hashtable]$notes)
                }
                catch {
                    Send-HttpResponse -Context $Context -StatusCode 400 -Body $_.Exception.Message
                    break
                }
                Write-DashboardLog -Message "Executive summary notes saved for $name."
                Send-HttpResponse -Context $Context -ContentType $json -Body ($saved | ConvertTo-Json -Compress)
            }
            '/api/summary/reset-support' {
                try {
                    $body  = Read-JsonBody -Request $request
                    $names = if ([bool]$body['fleet']) { @($inventory.Name) } else { @([string]$body['array']) }
                    if (@($names | Where-Object -FilterScript { $inventory.Name -notcontains $_ }).Count) { throw [System.ArgumentException]::new('Unknown array.') }
                    Reset-SummarySupportCase -Name $names
                }
                catch {
                    Send-HttpResponse -Context $Context -StatusCode 400 -Body $_.Exception.Message
                    break
                }
                Send-HttpResponse -Context $Context -ContentType $json -Body '{}'
            }
            '/api/summary/email' {
                try {
                    $body  = Read-JsonBody -Request $request
                    # fleet: one document, the fleet summary then every array's summary.
                    $fleet = [bool]$body['fleet']
                    $names = @(if ($body['all'] -or $fleet) { $inventory.Name } else { $body['arrays'] | Where-Object -FilterScript { $inventory.Name -contains $_ } })
                    if ($names.Count -eq 0) { throw [System.ArgumentException]::new('No arrays chosen.') }
                    $format = if ([string]$body['format'] -eq 'pdf') { 'pdf' } else { 'docx' }
                    # hide: the sections to leave out (a list; empty for none); without it, the -SummaryHide default.
                    $hide = if ($body.ContainsKey('hide')) { ConvertTo-SummaryHide -Value @($body['hide']) } else { $script:SummaryHideDefault }
                    $status = Send-SummaryEmail -Names $names -To ([string]$body['to']) -Format $format -Fleet:$fleet -Hide $hide
                }
                catch {
                    Send-HttpResponse -Context $Context -StatusCode 400 -Body $_.Exception.Message
                    break
                }
                Send-HttpResponse -Context $Context -ContentType $json -Body ($status | ConvertTo-Json -Depth 4 -Compress)
            }
            '/favicon.ico' {
                Send-HttpResponse -Context $Context -StatusCode 204
            }
            default {
                # The page and its files; unknown /api/ paths fall through to a 404 here too.
                Send-StaticFile -Context $Context -Path $path
            }
        }
    }
    catch {
        Write-DashboardLog -Level Warning -Message "Request failed: $($_.Exception.Message)"
        try { Send-HttpResponse -Context $Context -StatusCode 500 -Body $_.Exception.Message } catch { Write-Verbose "Could not send the 500 response (the client has probably gone): $($_.Exception.Message)" }
    }
    finally {
        $Context.Response.Close()
    }
}
