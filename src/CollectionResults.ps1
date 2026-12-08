# Taking in a finished collection round: last-good data, resync tracking, the schedule.
# Dot-sourced by Start-HPEStorageDashboard.ps1 into its script scope: it uses that script's parameters
# and shares its $script: state, so files load in the order listed there.

function Receive-ArrayCollection {
    [CmdletBinding()]
    param()

    $job = $script:collectJob
    if ($null -eq $job -or $job.State -notin 'Completed', 'Failed', 'Stopped') { return }

    try {
        if ($job.State -eq 'Completed') {
            # Per-array failures are caught inside the collector and reported on the row; anything that still
            # reaches the job's error stream is logged without discarding the rows that did come back.
            $rows = @(Receive-Job -Job $job -ErrorAction SilentlyContinue -ErrorVariable jobErrors)
            foreach ($jobError in $jobErrors) { Write-DashboardLog -Level Warning -Message "Collector: $jobError" }
            # The full volume lists go to the Volumes view's own store, not into the rows (which are sent with every
            # status poll and saved to the cache file).
            $volumeLists = @{}
            foreach ($row in $rows) {
                $prop = $row.PSObject.Properties['VolumeList']
                if ($null -eq $prop) { continue }
                if ($null -ne $prop.Value) { $volumeLists[[string]$row.Name] = $prop.Value }
                $row.PSObject.Properties.Remove('VolumeList')
            }
            $rows = @(Merge-LastGoodData -Rows $rows)
            try {
                Update-VolumeState -Lists $volumeLists -Names @($inventory.Name)
                $volumeCount = 0
                foreach ($list in $volumeLists.Values) { $volumeCount += @($list).Count }
                $noList = @($rows | Where-Object -FilterScript { $_.Status -eq 'Up' -and -not $volumeLists.ContainsKey([string]$_.Name) })
                Write-DashboardLog -Message ('Volumes: {0} from {1} of {2} arrays.' -f $volumeCount, $volumeLists.Count, $rows.Count)
                $script:volumeError = $null
                if ($noList.Count) {
                    $why = @($noList | ForEach-Object -Process { $perfProp = $_.PSObject.Properties['PerfError']; if ($null -ne $perfProp) { $perfProp.Value } } | Where-Object -FilterScript { $_ }) | Select-Object -First 1
                    $script:volumeError = '{0} online array(s) returned no volume list{1}' -f $noList.Count, $(if ($why) { ": $why" } else { '.' })
                    Write-DashboardLog -Level Warning -Message "Volumes: $($script:volumeError) ($(@($noList.Name) -join ', '))"
                }
            }
            catch {
                $script:volumeError = "Volume update failed: $($_.Exception.Message) (at $(Get-ErrorLocation -ErrorRecord $_))"
                Write-DashboardLog -Level Warning -Message $script:volumeError
            }
            try { Update-ResyncTracking -Rows $rows }
            catch { Write-DashboardLog -Level Warning -Message "Resync tracking failed: $($_.Exception.Message) (at $(Get-ErrorLocation -ErrorRecord $_))" }

            # History/forecast and events are extras: a failure there is logged, never fatal to the dashboard.
            try {
                Update-CapacityHistory -Rows $rows
                Update-PerfHistory -Rows $rows
                foreach ($row in $rows) {
                    $forecast = if ($null -ne $row.CapacityBytes) {
                        Get-CapacityForecast -Name $row.Name -Capacity $row.CapacityBytes -Used $row.UsedBytes
                    }
                    else { $null }
                    $row | Add-Member -NotePropertyName Forecast -NotePropertyValue $forecast -Force
                    $row | Add-Member -NotePropertyName Trend -NotePropertyValue (Get-CapacityTrend -Name $row.Name) -Force
                }
            }
            catch {
                Write-DashboardLog -Level Warning -Message "History/forecast update failed: $($_.Exception.Message) (at $(Get-ErrorLocation -ErrorRecord $_))"
            }

            try {
                Update-EventTimeline -Previous @($script:snapshot.Rows) -Current $rows
                Save-EventTimeline
            }
            catch {
                Write-DashboardLog -Level Warning -Message "Event timeline update failed: $($_.Exception.Message) (at $(Get-ErrorLocation -ErrorRecord $_))"
            }

            $script:snapshot     = [pscustomobject]@{ GeneratedAt = Get-Date; Rows = $rows }
            $script:collectError = $null
            $counts = $rows | Group-Object -Property Status -NoElement | ForEach-Object -Process { '{0} {1}' -f $_.Count, $_.Name }
            Write-DashboardLog -Message ('Collected in {0:N1} s; {1}.' -f
                ((Get-Date) - $script:lastStart).TotalSeconds, ($counts -join ', '))
            foreach ($row in $rows | Where-Object -FilterScript { $_.Status -ne 'Up' }) {
                Write-DashboardLog -Level Warning -Message ('{0}: {1} - {2}' -f $row.Name, $row.Status, $row.Message)
            }

            # Log entries follow a detail round, from the arrays that just read cleanly.
            if ($script:collectWithDetails) {
                Start-LogCollection -Names @($rows | Where-Object -FilterScript { $_.Status -eq 'Up' } | ForEach-Object -Process { [string]$_.Name })
            }

            if ($CacheFile) {
                # Write to a temp file and swap it in, so a process killed mid-write never leaves a
                # half-written cache behind.
                $tempFile = "$CacheFile.tmp"
                try {
                    [ordered]@{ generatedAt = $script:snapshot.GeneratedAt.ToString('o'); arrays = $rows } |
                        ConvertTo-Json -Depth 8 |
                        Set-Content -LiteralPath $tempFile -Encoding utf8 -ErrorAction Stop
                    [System.IO.File]::Move($tempFile, $CacheFile, $true)
                }
                catch {
                    Write-DashboardLog -Level Warning -Message "Could not write cache file $CacheFile : $($_.Exception.Message)"
                }
            }
        }
        else {
            $reason = $job.ChildJobs[0].JobStateInfo.Reason
            $script:collectError = "Background collection $($job.State.ToString().ToLower()): $(if ($reason) { $reason.Message } else { 'no reason given' })"
            Write-DashboardLog -Level Warning -Message $script:collectError
        }
    }
    finally {
        Remove-Job -Job $job -Force
        $script:collectJob = $null
    }
}

# Controller internal RAID resyncs: the collector reports them without flagging them, because they come and
# go routinely. One that's still running after an hour becomes a hardware warning on that array. The start
# times are kept in memory, so after a restart the hour starts again.
$resyncSince = [System.Collections.Generic.Dictionary[string, datetime]]::new([System.StringComparer]::OrdinalIgnoreCase)
$ResyncWarnMinutes = 60

function Update-ResyncTracking {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Rows)

    $now  = Get-Date
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($row in $Rows) {
        if ($row.Status -ne 'Up') { continue }
        $hw = Get-RowValue -Row $row -Name 'Hardware'
        if ($null -eq $hw) { continue }
        [void]$seen.Add([string]$row.Name)
        $current = @(Get-LogField -Entry $hw -Name 'Resyncing')
        $keys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $long = [System.Collections.Generic.List[object]]::new()
        foreach ($r in $current) {
            if ($null -eq $r) { continue }
            $component = Get-LogField -Entry $r -Name 'Component'
            $raidId    = Get-LogField -Entry $r -Name 'RaidId'
            $key = '{0}|{1}|{2}' -f $row.Name, $component, $raidId
            [void]$keys.Add($key)
            if (-not $script:resyncSince.ContainsKey($key)) { $script:resyncSince[$key] = $now }
            elseif (($now - $script:resyncSince[$key]).TotalMinutes -ge $ResyncWarnMinutes) {
                # Fixed wording (no running time), so the event timeline sees one problem, not a new one each round.
                $long.Add([pscustomobject]@{ Severity = 'warn'; Component = $component; Text = "internal RAID $raidId resynchronizing for over an hour" })
            }
        }
        # Resyncs on this array that have finished.
        foreach ($key in @($script:resyncSince.Keys)) {
            if ($key.StartsWith("$($row.Name)|", [System.StringComparison]::OrdinalIgnoreCase) -and -not $keys.Contains($key)) { [void]$script:resyncSince.Remove($key) }
        }
        if ($long.Count) {
            $problems = @(@(Get-LogField -Entry $hw -Name 'Problems') | Where-Object -FilterScript { $null -ne $_ }) + $long
            $status   = if (@($problems | Where-Object -FilterScript { (Get-LogField -Entry $_ -Name 'Severity') -eq 'crit' }).Count) { 'crit' } else { 'warn' }
            if ($hw -is [System.Collections.IDictionary]) { $hw['Problems'] = $problems; $hw['Status'] = $status }
            else { $hw.Problems = $problems; $hw.Status = $status }
        }
    }
    # Arrays that are no longer read at all (removed from the map) drop their entries.
    foreach ($key in @($script:resyncSince.Keys)) {
        $name = $key.Split('|')[0]
        if (-not ($inventory.Name -contains $name)) { [void]$script:resyncSince.Remove($key) }
    }
}

# Reads a property that older cache files may not have, without tripping StrictMode.
function Get-RowValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Row,

        [Parameter(Mandatory)]
        [string]$Name
    )

    $prop = $Row.PSObject.Properties[$Name]
    if ($null -eq $prop) { $null } else { $prop.Value }
}

# Arrays that couldn't be read this round keep their last good capacity numbers (from the previous
# snapshot, which includes the cache file after a restart). A reachable array becomes Stale; Down and
# LoginFailed keep their status but still show the last-known numbers, flagged with DataStale.
function Merge-LastGoodData {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Rows
    )

    $previous = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($old in $script:snapshot.Rows) { $previous[[string]$old.Name] = $old }

    foreach ($row in $Rows) {
        # Details are only collected every -DetailRefreshMinutes; in between, keep the last ones.
        if ($null -eq $row.Details -and $previous.ContainsKey($row.Name)) {
            $row.Details   = Get-RowValue -Row $previous[$row.Name] -Name 'Details'
            $row.DetailsAt = Get-RowValue -Row $previous[$row.Name] -Name 'DetailsAt'
        }
        if ($row.Status -ne 'Up' -and $previous.ContainsKey($row.Name)) {
            $old = $previous[$row.Name]
            if ($null -ne (Get-RowValue -Row $old -Name 'CapacityBytes')) {
                $lastSuccess = Get-RowValue -Row $old -Name 'LastSuccessAt'
                if ($null -eq $lastSuccess) { $lastSuccess = Get-RowValue -Row $old -Name 'CheckedAt' }

                $row.GroupName     = Get-RowValue -Row $old -Name 'GroupName'
                $row.Version       = Get-RowValue -Row $old -Name 'Version'
                $row.Model         = Get-RowValue -Row $old -Name 'Model'
                $oldAlarms         = Get-RowValue -Row $old -Name 'Alarms'
                $row.Alarms        = if ($null -ne $oldAlarms) { @($oldAlarms) } else { @() }
                $row.AlarmCount    = [int](Get-RowValue -Row $old -Name 'AlarmCount')
                $row.AlarmSeverity = Get-RowValue -Row $old -Name 'AlarmSeverity'
                $row.AlarmTotal    = [int](Get-RowValue -Row $old -Name 'AlarmTotal')
                $row.VolumeCount   = Get-RowValue -Row $old -Name 'VolumeCount'
                $row.VolumeOffline = Get-RowValue -Row $old -Name 'VolumeOffline'
                $row.AlarmsAll     = [bool](Get-RowValue -Row $old -Name 'AlarmsAll')
                $row.Hardware      = Get-RowValue -Row $old -Name 'Hardware'
                $row.CapacityBytes = Get-RowValue -Row $old -Name 'CapacityBytes'
                $row.UsedBytes     = Get-RowValue -Row $old -Name 'UsedBytes'
                $row.FreeBytes     = Get-RowValue -Row $old -Name 'FreeBytes'
                $row.FreePercent   = Get-RowValue -Row $old -Name 'FreePercent'
                $row.LastSuccessAt = $lastSuccess
                $row.DataStale     = $true

                if ($row.Status -eq 'Error') {
                    $row.Status   = 'Stale'
                    $pct          = $row.FreePercent
                    $row.Severity = if ($null -eq $pct) { 'ok' }
                                    elseif ($pct -le $CriticalPercent) { 'critical' }
                                    elseif ($pct -le $WarningPercent) { 'warning' }
                                    else { 'ok' }
                }
            }
        }
        $row
    }
}

function Invoke-CollectionSchedule {
    [CmdletBinding()]
    param()

    Receive-ArrayCollection
    Receive-LogCollection
    Send-PendingNotification
    if ($null -eq $script:collectJob -and ((Get-Date) - $script:lastStart).TotalMinutes -ge $RefreshMinutes) {
        Start-ArrayCollection
    }
}

# Latest snapshot merged onto the current inventory: arrays never collected yet show as Checking, and
# cached rows for arrays no longer in scope are dropped.
