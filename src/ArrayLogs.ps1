# Collecting each array's log entries over remoting, and the log cache.
# Dot-sourced by Start-HPEStorageDashboard.ps1 into its script scope: it uses that script's parameters
# and shares its $script: state, so files load in the order listed there.

# ----- Array log entries -----------------------------------------------------------------------------------
# Events are read per severity through the toolkit's REST helper, newest first (see the collector). Each
# array is read in its own runspace, started together and timed separately (see Start-/Receive-LogCollection).
# Fields (toolkit 4.0): id, timestamp (epoch s), severity, summary, activity, category, target, target_type.

$logCollector = {
    param($Name, $Options)

    Set-StrictMode -Version Latest
    $logTarget = $Name
    $logOpt    = $Options
    $readProp  = {
        param($Object, [string[]]$Names)
        foreach ($n in $Names) {
            $p = $Object.PSObject.Properties[$n]
            if ($null -ne $p -and $null -ne $p.Value -and "$($p.Value)" -ne '') { return $p.Value }
        }
        $null
    }

    $since   = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $logOpt.LogDays * 86400
    # Entries dated more than an hour ahead (an array clock that was once wrong, or a bad timestamp) can't have
    # happened yet: they're skipped and counted. The hour allows for ordinary clock drift between servers.
    $until   = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + 3600
    $future  = 0
    $entries = [System.Collections.Generic.List[object]]::new()
    $errors  = [System.Collections.Generic.List[string]]::new()
    $methods = [System.Collections.Generic.List[string]]::new()
    $pages   = 0

    $addEntry = {
        param($Record, [long]$Epoch)
        $entries.Add([pscustomobject]@{
            Id         = [string](& $readProp $Record 'id')
            Epoch      = $Epoch
            Severity   = ([string](& $readProp $Record 'severity')).ToLowerInvariant()
            Summary    = [string](& $readProp $Record 'summary')
            Activity   = [string](& $readProp $Record 'activity')
            Category   = [string](& $readProp $Record 'category')
            Target     = [string](& $readProp $Record 'target')
            TargetType = [string](& $readProp $Record 'target_type')
        })
    }
    $epochOf = {
        param($Record)
        $value = & $readProp $Record 'timestamp'
        if (($value -as [long]) -gt 1000000000) { [long]$value } else { 0 }
    }

    # Get-NSEvent lists matching event IDs and then fetches every event with its own request (13,000 warnings
    # took 40 minutes). Instead, call the toolkit's own REST helper, in the session Connect-HPEGroup opened,
    # for 'events/detail': full records, 1024 per page (about 0.5 s each), sorted newest first with
    # sortBy=-timestamp so paging stops at the first entry older than -LogDays. Unsorted, the array returns
    # pages in no useful order, so if the sort is refused or ignored every page is read and filtered here;
    # if the call fails outright, Get-NSEvent is used as before.
    $readPage = {
        param($Module, [string]$Severity, [int]$StartRow, [bool]$Sorted)
        & $Module {
            param($Severity, $StartRow, $Sorted)
            $ErrorActionPreference = 'Stop'
            $query = @{ severity = $Severity; startRow = $StartRow }
            if ($Sorted) { $query.sortBy = '-timestamp' }   # leading '-' = descending; the API rejects sortOrder
            Invoke-NimbleStorageRestAPI -ResourcePath 'events/detail' -Method GET -RequestParams $query
        } $Severity $StartRow $Sorted
    }

    try {
        & $logOpt.ConnectPath -ArrayNameOrIPAddress $logTarget -Credential $logOpt.Credential -MappingFile $logOpt.MappingFile *> $null
        $toolkit = (Get-Command -Name Get-NSEvent -ErrorAction Stop).Module

        foreach ($severity in 'critical', 'warning', 'notice') {
            $done = $false
            foreach ($sorted in $true, $false) {
                if ($done) { break }
                $found    = [System.Collections.Generic.List[object]]::new()
                $startRow = 0
                $newest   = [long]::MaxValue
                $inOrder  = $sorted
                try {
                    while ($true) {
                        $response = & $readPage $toolkit $severity $startRow $sorted
                        $pages++
                        $rows = @(& $readProp $response 'data')
                        $reachedOld = $false
                        foreach ($row in $rows) {
                            if ($null -eq $row) { continue }
                            $epoch = & $epochOf $row
                            if ($epoch -gt $newest) { $inOrder = $false }   # the array ignored the sort
                            $newest = $epoch
                            if ($epoch -gt $until) { $future++ }
                            elseif ($epoch -ge $since) { $found.Add($row) } elseif ($inOrder) { $reachedOld = $true }
                        }
                        $endRow = (& $readProp $response 'endRow') -as [int]
                        $total  = (& $readProp $response 'totalRows') -as [int]
                        if ($reachedOld -or $rows.Count -eq 0 -or $null -eq $endRow -or $null -eq $total -or $endRow -ge $total) { break }
                        $startRow = $endRow
                    }
                    foreach ($row in $found) { & $addEntry $row (& $epochOf $row) }
                    $methods.Add("$severity`: $(if ($inOrder) { 'newest first' } else { 'all pages' })")
                    $done = $true
                }
                catch {
                    if (-not $sorted) { $errors.Add("$severity REST: $($_.Exception.Message)") }
                }
            }
            if (-not $done) {
                try {
                    foreach ($e in @(Get-NSEvent -severity $severity -ErrorAction Stop)) {
                        $epoch = & $epochOf $e
                        if ($epoch -gt $until) { $future++ }
                        elseif ($epoch -ge $since) { & $addEntry $e $epoch }
                    }
                    $methods.Add("$severity`: Get-NSEvent")
                }
                catch {
                    $errors.Add("$severity`: $($_.Exception.Message)")
                }
            }
        }
    }
    catch {
        $errors.Add("Connect: $($_.Exception.Message)")
    }
    finally {
        try { Disconnect-NSGroup -ErrorAction Stop *> $null } catch { Write-Verbose "Disconnect after log collection failed: $($_.Exception.Message)" }
    }

    $inRange = @($entries | Where-Object -FilterScript { $_.Epoch -ge $since } | Sort-Object -Property Epoch -Descending)
    $latest  = @($inRange | Select-Object -First $logOpt.LogMaxEntries | ForEach-Object -Process {
        [ordered]@{
            Id         = $_.Id
            Epoch      = $_.Epoch
            Time       = if ($_.Epoch) { [DateTimeOffset]::FromUnixTimeSeconds($_.Epoch).LocalDateTime.ToString('o') } else { $null }
            Severity   = $_.Severity
            Summary    = $_.Summary
            Activity   = $_.Activity
            Category   = $_.Category
            Target     = $_.Target
            TargetType = $_.TargetType
        }
    })
    [pscustomobject]@{
        Name        = $logTarget
        Entries     = $latest
        Truncated   = $inRange.Count -gt $logOpt.LogMaxEntries
        Error       = if ($errors.Count) { $errors -join '; ' } else { $null }
        Method      = ($methods -join ', ') + " ($pages page$(if ($pages -ne 1) { 's' }))"
        Future      = $future
        CollectedAt = (Get-Date).ToString('o')
    }
}

$logRuns     = [System.Collections.Generic.List[object]]::new()   # one per array in the current round
$logHung     = [System.Collections.Generic.List[object]]::new()   # timed-out runs still stopping
$logRound    = $null
$logsVersion = 0
$arrayLogs   = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)

function Get-LogField {
    # Reads a field from a collected entry (ordered dictionary) or a loaded one (pscustomobject), StrictMode-safe.
    param($Entry, [string]$Name)
    if ($Entry -is [System.Collections.IDictionary]) { if ($Entry.Contains($Name)) { return $Entry[$Name] } return $null }
    $property = $Entry.PSObject.Properties[$Name]
    if ($null -ne $property) { $property.Value } else { $null }
}

function Merge-LogEntries {
    # Combines newly collected entries with saved ones: de-duplicated (event id, or time + text when there is
    # no id), limited to -LogDays and the newest -LogMaxEntries.
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()] [object[]]$New = @(),
        [AllowEmptyCollection()] [object[]]$Old = @()
    )

    $since = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $LogDays * 86400
    $until = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + 3600     # not yet happened: see the log collector
    $seen  = [System.Collections.Generic.HashSet[string]]::new()
    $all   = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in @($New) + @($Old)) {
        if ($null -eq $entry) { continue }
        $epoch = (Get-LogField -Entry $entry -Name 'Epoch') -as [long]
        if (-not $epoch) {
            $time = Get-LogField -Entry $entry -Name 'Time'
            if ($time) { $epoch = ([DateTimeOffset][datetime]$time).ToUnixTimeSeconds() }
        }
        if (-not $epoch -or $epoch -lt $since -or $epoch -gt $until) { continue }
        $id  = Get-LogField -Entry $entry -Name 'Id'
        $key = if ($id) { "id:$id" } else {
            'x:{0}|{1}|{2}|{3}|{4}' -f $epoch, (Get-LogField -Entry $entry -Name 'Severity'),
                (Get-LogField -Entry $entry -Name 'Summary'), (Get-LogField -Entry $entry -Name 'Target'),
                (Get-LogField -Entry $entry -Name 'Activity')
        }
        if (-not $seen.Add($key)) { continue }
        $all.Add([ordered]@{
            Id         = $id
            Epoch      = $epoch
            Time       = [DateTimeOffset]::FromUnixTimeSeconds($epoch).LocalDateTime.ToString('o')
            Severity   = Get-LogField -Entry $entry -Name 'Severity'
            Summary    = Get-LogField -Entry $entry -Name 'Summary'
            Activity   = Get-LogField -Entry $entry -Name 'Activity'
            Category   = Get-LogField -Entry $entry -Name 'Category'
            Target     = Get-LogField -Entry $entry -Name 'Target'
            TargetType = Get-LogField -Entry $entry -Name 'TargetType'
        })
    }
    $sorted = @($all | Sort-Object -Property { $_.Epoch } -Descending)
    [pscustomobject]@{
        Entries   = @($sorted | Select-Object -First $LogMaxEntries)
        Truncated = $sorted.Count -gt $LogMaxEntries
    }
}

function Save-LogCache {
    [CmdletBinding()]
    param()

    if (-not $LogCacheFile) { return }
    $tempFile = "$LogCacheFile.tmp"
    try {
        $arrays = [ordered]@{}
        foreach ($name in $script:arrayLogs.Keys) {
            $log = $script:arrayLogs[$name]
            $arrays[$name] = [ordered]@{ CollectedAt = $log.CollectedAt; Truncated = $log.Truncated; Entries = @($log.Entries) }
        }
        [ordered]@{ version = 1; savedAt = (Get-Date).ToString('o'); arrays = $arrays } |
            ConvertTo-Json -Depth 6 -Compress |
            Set-Content -LiteralPath $tempFile -Encoding utf8 -ErrorAction Stop
        [System.IO.File]::Move($tempFile, $LogCacheFile, $true)
    }
    catch {
        Write-DashboardLog -Level Warning -Message "Could not write log cache $LogCacheFile : $($_.Exception.Message)"
    }
}

if ($LogCacheFile -and (Test-Path -LiteralPath $LogCacheFile -PathType Leaf)) {
    try {
        $savedLogs  = Get-Content -LiteralPath $LogCacheFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        $knownNames = [System.Collections.Generic.HashSet[string]]::new([string[]]@($inventory.Name), [System.StringComparer]::OrdinalIgnoreCase)
        $loadedCount = 0
        foreach ($property in $savedLogs.arrays.PSObject.Properties) {
            if (-not $knownNames.Contains($property.Name)) { continue }   # array no longer in the mapping file
            $saved  = $property.Value
            $merged = Merge-LogEntries -Old @($saved.Entries)
            $arrayLogs[$property.Name] = [pscustomobject]@{
                Entries     = $merged.Entries
                Truncated   = [bool]$saved.Truncated -or $merged.Truncated
                KeptDays    = $LogDays
                CollectedAt = $saved.CollectedAt
                Error       = $null
                Stale       = $false
                Saved       = $true          # loaded from the cache file; cleared by the next collection
            }
            $loadedCount += $merged.Entries.Count
        }
        if ($arrayLogs.Count) { $logsVersion++ }
        Write-DashboardLog -Message "Loaded $loadedCount log entries for $($arrayLogs.Count) arrays from $LogCacheFile."
    }
    catch {
        Write-DashboardLog -Level Warning -Message "Ignoring unreadable log cache $LogCacheFile : $($_.Exception.Message)"
    }
}

function Start-LogCollection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Names
    )

    if ($script:logRuns.Count -or $Names.Count -eq 0) { return }   # previous round still running

    # An array whose earlier call is still hung is skipped rather than stacking another runspace on it.
    $hungNames = @($script:logHung | ForEach-Object -Process { $_.Name })
    $skipped   = @($Names | Where-Object -FilterScript { $_ -in $hungNames })
    $script:logRound = [pscustomobject]@{ Started = Get-Date; Total = $Names.Count - $skipped.Count; Done = 0; Late = [System.Collections.Generic.List[string]]::new() }

    foreach ($name in $Names) {
        if ($name -in $skipped) { continue }
        $runspace = [runspacefactory]::CreateRunspace()
        $runspace.ThreadOptions = [System.Management.Automation.Runspaces.PSThreadOptions]::ReuseThread
        $runspace.Open()
        $shell = [powershell]::Create()
        $shell.Runspace = $runspace
        [void]$shell.AddScript($logCollector.ToString()).AddArgument($name).AddArgument($collectParams)
        $script:logRuns.Add([pscustomobject]@{
            Name     = $name
            Shell    = $shell
            Runspace = $runspace
            Handle   = $shell.BeginInvoke()
            Started  = Get-Date
        })
    }
    Write-DashboardLog -Message ('Collecting log entries from {0} arrays at once (limit {1} s each){2}...' -f $script:logRuns.Count, $LogTimeoutSeconds,
        $(if ($skipped.Count) { "; skipped, previous call still stuck: $($skipped -join ', ')" } else { '' }))
    foreach ($name in $skipped) { if ($script:arrayLogs.ContainsKey($name)) { $script:arrayLogs[$name].Stale = $true } }
}

function Close-LogRun {
    # Disposes a finished run; a stop that is still pending is left for the next check.
    param($Run)
    try { $Run.Shell.Dispose() } catch { Write-Verbose "Disposing a log run's shell failed: $($_.Exception.Message)" }
    try { $Run.Runspace.Dispose() } catch { Write-Verbose "Disposing a log run's runspace failed: $($_.Exception.Message)" }
}

function Receive-LogCollection {
    [CmdletBinding()]
    param()

    # Timed-out runs: dispose once they have actually stopped.
    for ($i = $script:logHung.Count - 1; $i -ge 0; $i--) {
        $run = $script:logHung[$i]
        if ($run.Handle.IsCompleted) {
            Write-DashboardLog -Message "$($run.Name): stuck log call ended after $([int]((Get-Date) - $run.Started).TotalSeconds) s."
            Close-LogRun -Run $run
            $script:logHung.RemoveAt($i)
        }
    }

    if (-not $script:logRuns.Count) { return }
    $changed = $false
    for ($i = $script:logRuns.Count - 1; $i -ge 0; $i--) {
        $run     = $script:logRuns[$i]
        $elapsed = ((Get-Date) - $run.Started).TotalSeconds

        if ($run.Handle.IsCompleted) {
            $script:logRuns.RemoveAt($i)
            $result = $null
            try {
                $result = @($run.Shell.EndInvoke($run.Handle)) | Select-Object -Last 1
                foreach ($streamError in $run.Shell.Streams.Error) { Write-DashboardLog -Level Warning -Message "$($run.Name): log collector - $streamError" }
            }
            catch {
                Write-DashboardLog -Level Warning -Message "$($run.Name): log collector failed - $($_.Exception.Message)"
            }
            finally {
                Close-LogRun -Run $run
            }

            if ($null -ne $result) {
                # Merge with what was kept before, so entries the array no longer returns are not lost.
                $previous = if ($script:arrayLogs.ContainsKey($run.Name)) { @($script:arrayLogs[$run.Name].Entries) } else { @() }
                $merged   = Merge-LogEntries -New @($result.Entries) -Old $previous
                $script:arrayLogs[$run.Name] = [pscustomobject]@{
                    Entries     = $merged.Entries
                    Truncated   = [bool]$result.Truncated -or $merged.Truncated
                    KeptDays    = $LogDays
                    CollectedAt = $result.CollectedAt
                    Error       = $result.Error
                    Stale       = $false
                    Saved       = $false
                }
                Write-DashboardLog -Message ('{0}: {1} log entries read in {2:N1} s - {3}.' -f $run.Name, @($result.Entries).Count, $elapsed, $result.Method)
                $futureCount = if ($null -ne $result.PSObject.Properties['Future']) { [int]$result.Future } else { 0 }
                if ($futureCount) { Write-DashboardLog -Level Warning -Message "$($run.Name): skipped $futureCount log entr$(if ($futureCount -eq 1) { 'y' } else { 'ies' }) dated in the future (check the array's clock/NTP)." }
                if ($result.Error) { Write-DashboardLog -Level Warning -Message "$($run.Name): log collection - $($result.Error)" }
            }
            elseif ($script:arrayLogs.ContainsKey($run.Name)) {
                $script:arrayLogs[$run.Name].Stale = $true
            }
            $script:logRound.Done++
            $changed = $true
        }
        elseif ($elapsed -ge $LogTimeoutSeconds) {
            # Over its own limit: ask it to stop without waiting (a blocked call may not stop at once) and keep
            # the array's previous entries, marked as not refreshed.
            $script:logRuns.RemoveAt($i)
            try { [void]$run.Shell.BeginStop($null, $null) } catch { Write-Verbose "Stopping a timed-out log run failed: $($_.Exception.Message)" }
            $script:logHung.Add($run)
            $script:logRound.Late.Add($run.Name)
            if ($script:arrayLogs.ContainsKey($run.Name)) { $script:arrayLogs[$run.Name].Stale = $true }
            else {
                $script:arrayLogs[$run.Name] = [pscustomobject]@{ Entries = @(); Truncated = $false; KeptDays = $LogDays; CollectedAt = $null; Error = $null; Stale = $true; Saved = $false }
            }
            Write-DashboardLog -Level Warning -Message "$($run.Name): log collection timed out after $LogTimeoutSeconds s; keeping the previous entries."
            $changed = $true
        }
    }

    if ($changed) { $script:logsVersion++ }
    if (-not $script:logRuns.Count) {
        $round = $script:logRound
        Write-DashboardLog -Message ('Log round finished in {0:N1} s: {1} of {2} arrays read{3}.' -f ((Get-Date) - $round.Started).TotalSeconds,
            $round.Done, $round.Total, $(if ($round.Late.Count) { "; timed out: $($round.Late -join ', ')" } else { '' }))
        Save-LogCache
    }
}
