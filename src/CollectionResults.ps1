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
            # Protection as judged before this round, to compare with after it (judged from the snapshot).
            $previousProtection = $null
            try { $previousProtection = Get-FleetProtection }
            catch { Write-DashboardLog -Level Warning -Message "Protection judgement before the round failed: $($_.Exception.Message) (at $(Get-ErrorLocation -ErrorRecord $_))" }

            $script:snapshot     = [pscustomobject]@{ GeneratedAt = Get-Date; Rows = $rows }
            try {
                Update-ProtectionEvent -Previous $previousProtection -Current (Get-FleetProtection)
                Save-EventTimeline
            }
            catch {
                Write-DashboardLog -Level Warning -Message "Protection events failed: $($_.Exception.Message) (at $(Get-ErrorLocation -ErrorRecord $_))"
            }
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
                $null = Save-FileAtomic -Path $CacheFile -Description 'cache file' -Text {
                    [ordered]@{ generatedAt = $script:snapshot.GeneratedAt.ToString('o'); arrays = $rows } | ConvertTo-Json -Depth 8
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
        $hw = Get-FieldValue -Object $row -Name 'Hardware'
        if ($null -eq $hw) { continue }
        [void]$seen.Add([string]$row.Name)
        $current = @(Get-FieldValue -Object $hw -Name 'Resyncing')
        $keys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $long = [System.Collections.Generic.List[object]]::new()
        foreach ($r in $current) {
            if ($null -eq $r) { continue }
            $component = Get-FieldValue -Object $r -Name 'Component'
            $raidId    = Get-FieldValue -Object $r -Name 'RaidId'
            $key = '{0}|{1}|{2}' -f $row.Name, $component, $raidId
            [void]$keys.Add($key)
            if (-not $script:resyncSince.ContainsKey($key)) { $script:resyncSince[$key] = $now }
            elseif (($now - $script:resyncSince[$key]).TotalMinutes -ge $ResyncWarnMinutes) {
                # Fixed wording (no running time), so the event timeline sees one problem, not a new one each round.
                $long.Add([pscustomobject]@{ Severity = 'warning'; Component = $component; Text = "internal RAID $raidId resynchronizing for over an hour" })
            }
        }
        # Resyncs on this array that have finished.
        foreach ($key in @($script:resyncSince.Keys)) {
            if ($key.StartsWith("$($row.Name)|", [System.StringComparison]::OrdinalIgnoreCase) -and -not $keys.Contains($key)) { [void]$script:resyncSince.Remove($key) }
        }
        if ($long.Count) {
            $problems = @(@(Get-FieldValue -Object $hw -Name 'Problems') | Where-Object -FilterScript { $null -ne $_ }) + $long
            $status   = if (@($problems | Where-Object -FilterScript { (Get-FieldValue -Object $_ -Name 'Severity') -eq 'critical' }).Count) { 'critical' } else { 'warning' }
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

# Arrays that couldn't be read this round keep their last good capacity numbers (from the previous
# snapshot, which includes the cache file after a restart). A reachable array becomes Stale; Down and
# LoginFailed keep their status but still show the last-known numbers, flagged with DataStale.
# What a row that couldn't be read keeps from its last good read (see Merge-LastGoodData).
$LastGoodFields = 'GroupName', 'IpAddress', 'Version', 'Model', 'Alarms', 'AlarmCount', 'AlarmSeverity', 'AlarmTotal', 'AlarmsAll',
                  'VolumeCount', 'VolumeOffline', 'Hardware', 'CapacityBytes', 'UsedBytes', 'FreeBytes', 'FreePercent'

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
            $row.Details   = Get-FieldValue -Object $previous[$row.Name] -Name 'Details'
            $row.DetailsAt = Get-FieldValue -Object $previous[$row.Name] -Name 'DetailsAt'
        }
        # Protection this detail round couldn't read keeps the last that was, to be judged as unread (stale); and
        # when it can't tell the unprotected volumes (protection or the volume list not read), the last that could.
        elseif ($null -ne $row.Details -and $previous.ContainsKey($row.Name)) {
            $protection = Get-FieldValue -Object $row.Details -Name 'Protection'
            $oldDetails = Get-FieldValue -Object $previous[$row.Name] -Name 'Details'
            $oldProtection = if ($null -ne $oldDetails) { Get-FieldValue -Object $oldDetails -Name 'Protection' }
            if ($protection -is [System.Collections.IDictionary] -and $protection['Error']) {
                $lastGood   = Get-LastGoodProtection -Previous $oldProtection
                if ($null -ne $lastGood) { $protection['LastGood'] = $lastGood }
            }
            if ($protection -is [System.Collections.IDictionary] -and $null -eq (Get-UnprotectedVolume -Protection $protection)) {
                $lastVolumes = Get-LastVolumesProtection -Previous $oldProtection
                if ($null -ne $lastVolumes) { $protection['LastVolumes'] = $lastVolumes }
            }
        }
        if ($row.Status -ne 'Up' -and $previous.ContainsKey($row.Name)) {
            $old = $previous[$row.Name]
            if ($null -ne (Get-FieldValue -Object $old -Name 'CapacityBytes')) {
                $lastSuccess = Get-FieldValue -Object $old -Name 'LastSuccessAt'
                if ($null -eq $lastSuccess) { $lastSuccess = Get-FieldValue -Object $old -Name 'CheckedAt' }

                foreach ($field in $script:LastGoodFields) { $row.$field = Get-FieldValue -Object $old -Name $field }
                # Older cache files may lack these; keep their types as a fresh row has them.
                # @() outside: an if's output is unrolled, so one alarm would be a lone object and none $null.
                $row.Alarms        = @(if ($null -ne $row.Alarms) { $row.Alarms })
                $row.AlarmCount    = [int]$row.AlarmCount
                $row.AlarmTotal    = [int]$row.AlarmTotal
                $row.AlarmsAll     = [bool]$row.AlarmsAll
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
    Receive-SummaryEmail
    Invoke-SummarySchedule
    Invoke-FleetHistory
    if ($null -eq $script:collectJob -and ((Get-Date) - $script:lastStart).TotalMinutes -ge $RefreshMinutes) {
        Start-ArrayCollection
    }
}
