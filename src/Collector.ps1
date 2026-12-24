# The collection script block that runs in a thread job: ping, connect, read each array.
# Dot-sourced by Start-HPEStorageDashboard.ps1 into its script scope: it uses that script's parameters
# and shares its $script: state, so files load in the order listed there.

# ----- Collection ------------------------------------------------------------------------------------------

# Helpers for code that runs in its own runspace (the collector below and the log collector in ArrayLogs.ps1),
# where the dashboard's functions don't exist. Sent along as text in $collectParams.RunspaceHelpers; each
# runspace dot-sources it with . ([scriptblock]::Create(...)).
$runspaceHelpers = {
    # Reads the first non-empty property from a list of candidate names. Toolkit objects are plain REST
    # payloads whose fields vary by NimbleOS version, so nothing is assumed to exist.
    $readProp = {
        param($Object, [string[]]$Names)
        foreach ($n in $Names) {
            $p = $Object.PSObject.Properties[$n]
            if ($null -ne $p -and $null -ne $p.Value -and "$($p.Value)" -ne '') { return $p.Value }
        }
        $null
    }

    # Reads a REST listing ('<resource>/detail') page by page through the toolkit's own helper, in the session
    # the connect script opened: whole pages, not one request per object as the toolkit's Get- cmdlets do.
    # -OnPage gets each page's rows and returns $true to stop early; the reading stops by itself at the last
    # page. startRow is sent only after the first page: some endpoints (controllers, shelves) reject it
    # outright, and they hold far fewer than a page of records anyway. -OnPage runs in a child scope, so it
    # keeps its results in collections or hashtables rather than assigning the caller's variables.
    $readRestPages = {
        param($Module, [string]$ResourcePath, [hashtable]$Query, [scriptblock]$OnPage)
        $restStart = 0
        while ($true) {
            $restQuery = $Query.Clone()
            if ($restStart -gt 0) { $restQuery.startRow = $restStart }
            $restResponse = & $Module {
                param($ResourcePath, $RequestParams)
                $ErrorActionPreference = 'Stop'
                Invoke-NimbleStorageRestAPI -ResourcePath $ResourcePath -Method GET -RequestParams $RequestParams
            } $ResourcePath $restQuery
            $restRows = @(& $readProp $restResponse 'data')
            if (& $OnPage @($restRows | Where-Object -FilterScript { $null -ne $_ })) { break }
            $restEnd   = (& $readProp $restResponse 'endRow') -as [int]
            $restTotal = (& $readProp $restResponse 'totalRows') -as [int]
            if ($restRows.Count -eq 0 -or $null -eq $restEnd -or $null -eq $restTotal -or $restEnd -ge $restTotal) { break }
            $restStart = $restEnd
        }
    }

    # Every row of a REST listing, asking for just -Fields. If the array rejects any of those names (an older
    # NimbleOS without one of them), it asks again for every field.
    $readRestList = {
        param($Module, [string]$ResourcePath, [string[]]$Fields)
        $listRows = [System.Collections.Generic.List[object]]::new()
        try {
            & $readRestPages $Module $ResourcePath @{ fields = $Fields } { param($Rows) $listRows.AddRange([object[]]$Rows) }
        }
        catch {
            $listRows.Clear()
            & $readRestPages $Module $ResourcePath @{} { param($Rows) $listRows.AddRange([object[]]$Rows) }
        }
        , $listRows
    }
}

# A row of the table as the collector starts it: every field a row has, with its starting value. The one place
# the row's fields are listed: Get-StatusJson builds its placeholder rows (arrays not read yet) from it too, and
# Merge-LastGoodData copies $LastGoodFields from the previous row. Sent to the collector's runspaces with the
# helpers.
$newDashRow = {
    param($Target)
    [ordered]@{
        Name          = $Target.Name
        Family        = $Target.Family
        Model         = $null           # distinct models of the group's member arrays
        ConsoleUrl    = $Target.ConsoleUrl
        IpAddress     = $null           # management IP: the active network config's mgmt_ip; until read, the address the name resolves to (ping reply, else DNS)
        Status        = 'Unknown'       # Up | Down | LoginFailed | Error (Stale is assigned on merge)
        GroupName     = $null
        Version       = $null           # NimbleOS version the group runs (version_current)
        CapacityBytes = $null
        UsedBytes     = $null
        FreeBytes     = $null
        FreePercent   = $null
        Severity      = 'down'
        Message       = $null
        PingMs        = $null           # average round-trip time of successful replies
        PingSent      = 0
        PingReplies   = 0
        AlarmCount    = 0               # active alarms that count (unacknowledged, unless -IncludeAcknowledgedAlarms)
        AlarmSeverity = $null           # most severe counted alarm: critical | warning | info
        AlarmTotal    = 0               # all active alarms, acknowledged included
        Alarms        = @()             # up to 50, counted ones first (tooltip shows 10); acknowledged ones included
        AlarmsAll     = $true           # Alarms includes acknowledged alarms (older rows didn't)
        Details       = $null           # detail-panel data, collected every -DetailRefreshMinutes
        DetailsAt     = $null
        AlarmError    = $null
        Perf          = $null           # last-5-minute performance summed over the group's volumes
        PerfError     = $null
        VolumeList    = $null           # every volume: capacity and last-5-minute performance (taken off the row on receipt)
        VolumeCount   = $null
        VolumeOffline = $null
        Hardware      = $null           # controllers, shelves and disks: status, problems, summary
        HardwareError = $null
        Attempts      = 0
        DataStale     = $false
        LastSuccessAt = $null
        Seconds       = $null
        CheckedAt     = $null
    }
}

$collectParams = @{
    RunspaceHelpers = $runspaceHelpers.ToString() + "`n`$newDashRow = {$newDashRow}"
    ConnectPath     = $connectPath
    MappingFile     = $MappingFile
    Credential      = $Credential
    PingCount       = $PingCount
    PingTimeoutMs   = $PingTimeoutMilliseconds
    ConnectAttempts = $ConnectAttempts
    LogDays         = $LogDays
    LogMaxEntries   = $LogMaxEntries
    IncludeAcked    = [bool]$IncludeAcknowledgedAlarms
    WarningPercent  = $WarningPercent
    CriticalPercent = $CriticalPercent
}

# Runs inside a thread job, so the HTTP loop keeps answering instantly while arrays are polled.
$collector = {
    param($Inventory, $CollectParams, $ThrottleLimit)

    # Options ride along on each pipeline item rather than via $using:, which keeps the parallel block
    # independent of how the thread job resolves $using: in nested script blocks.
    # -UseNewRunspace: each array gets a clean runspace, so a toolkit session left behind by a previous
    # array (or previous collection) can never answer Get-NSGroup for the wrong array.
    $Inventory |
        ForEach-Object -Process { [pscustomobject]@{ Target = $_; Options = $CollectParams } } |
        ForEach-Object -ThrottleLimit $ThrottleLimit -UseNewRunspace -Parallel {
        Set-StrictMode -Version Latest
        $dashTarget = $_.Target
        $dashOpt    = $_.Options
        $dashTimer  = [System.Diagnostics.Stopwatch]::StartNew()
        . ([scriptblock]::Create($dashOpt.RunspaceHelpers))    # $readProp, $readRestPages, $newDashRow

        $dashRow = & $newDashRow $dashTarget

        # 1. Reachability by ICMP ping. ICMP isn't a TCP connect, so it isn't subject to the intermittent
        #    TCP blocking that endpoint application control can apply to pwsh. All -PingCount echoes are
        #    sent so the average round-trip time is meaningful.
        $pingNote  = $null
        $rtts      = [System.Collections.Generic.List[long]]::new()
        $pinger    = [System.Net.NetworkInformation.Ping]::new()
        try {
            for ($try = 1; $try -le $dashOpt.PingCount; $try++) {
                try {
                    $reply = $pinger.Send($dashTarget.Name, $dashOpt.PingTimeoutMs)
                    if ($reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) {
                        $rtts.Add($reply.RoundtripTime)
                        if (-not $dashRow.IpAddress -and $reply.Address) { $dashRow.IpAddress = $reply.Address.ToString() }
                    }
                    else {
                        $pingNote = "Ping: $($reply.Status)"
                    }
                }
                catch {
                    $inner = $_.Exception
                    while ($null -ne $inner.InnerException) { $inner = $inner.InnerException }
                    $pingNote = "Ping: $($inner.Message)"
                }
            }
        }
        finally {
            $pinger.Dispose()
        }

        if (-not $dashRow.IpAddress) {
            try {
                $addresses = @([System.Net.Dns]::GetHostAddresses($dashTarget.Name))
                $resolved  = @($addresses | Where-Object AddressFamily -eq 'InterNetwork' | Select-Object -First 1)
                if ($resolved.Count -eq 0) { $resolved = @($addresses | Select-Object -First 1) }
                if ($resolved.Count -gt 0) { $dashRow.IpAddress = $resolved[0].ToString() }
            }
            catch { $null = $_ }    # unresolvable: the column stays empty
        }

        $reachable           = $rtts.Count -gt 0
        $dashRow.PingSent    = $dashOpt.PingCount
        $dashRow.PingReplies = $rtts.Count
        if ($reachable) {
            $dashRow.PingMs = [math]::Round(($rtts | Measure-Object -Average).Average, 1)
        }

        if (-not $reachable) {
            $dashRow.Status  = 'Down'
            $dashRow.Message = "No ping reply ($($dashOpt.PingCount) x $($dashOpt.PingTimeoutMs) ms). $pingNote".Trim()
        }
        else {
            # 2. Log in and read group capacity, retrying transient failures (blocked or dropped connects).
            #    Connect-HPESAN can fail without throwing, so success is judged by Get-NSGroup returning a
            #    group. Login rejections are not retried: retrying a bad password only risks a lockout.
            for ($attempt = 1; $attempt -le $dashOpt.ConnectAttempts; $attempt++) {
                $dashRow.Attempts = $attempt
                try {
                    & $dashOpt.ConnectPath -ArrayNameOrIPAddress $dashTarget.Name -Credential $dashOpt.Credential -MappingFile $dashOpt.MappingFile *> $null

                    $nsGroup = @(Get-NSGroup -ErrorAction Stop) | Select-Object -First 1
                    if ($null -eq $nsGroup) {
                        throw 'Login did not produce a session (Get-NSGroup returned nothing).'
                    }

                    $capacity = [double]$nsGroup.usable_capacity_bytes
                    $used     = [double]$nsGroup.usage
                    $free     = [double]$nsGroup.free_space

                    $dashRow.Status        = 'Up'
                    $dashRow.Message       = $null
                    $dashRow.GroupName     = $nsGroup.name
                    $dashRow.Version       = & $readProp $nsGroup 'version_current', 'version'
                    $dashRow.CapacityBytes = $capacity
                    $dashRow.UsedBytes     = $used
                    $dashRow.FreeBytes     = $free
                    $dashRow.LastSuccessAt = (Get-Date).ToString('o')

                    # Model is best-effort: a group can hold several member arrays, so list the distinct
                    # models. A failure here is recorded on the row but never fails the capacity read.
                    $members = @()
                    try {
                        $members = @(Get-NSArray -ErrorAction Stop)
                        $models  = foreach ($member in $members) {
                            foreach ($propName in 'model', 'extended_model') {
                                $prop = $member.PSObject.Properties[$propName]
                                if ($null -ne $prop -and -not [string]::IsNullOrWhiteSpace([string]$prop.Value)) {
                                    [string]$prop.Value
                                    break
                                }
                            }
                        }
                        $modelText     = (@($models) | Sort-Object -Unique) -join ', '
                        $dashRow.Model = if ($modelText) { $modelText } else { $null }
                    }
                    catch {
                        $dashRow.Message = "Model lookup failed: $($_.Exception.Message)"
                    }

                    # Management IP, also best-effort: the active network configuration's mgmt_ip. Failing keeps
                    # the resolved address set above.
                    try {
                        $mgmtIp = & $readProp (Get-NSNetworkConfig -name active -ErrorAction Stop | Select-Object -First 1) 'mgmt_ip'
                        if ($mgmtIp) { $dashRow.IpAddress = [string]$mgmtIp }
                    }
                    catch { $null = $_ }

                    # Active alarms, also best-effort. Fields per Get-NSAlarm's filter parameters (toolkit 4.0):
                    # activity = alarm text, status = open/acknowledged, severity, category, object_name/_type.
                    # onset_time isn't filterable so it isn't listed there; it's used if present (epoch seconds).
                    try {
                        $rank = @{ critical = 3; warning = 2; info = 1 }

                        $active = foreach ($alarm in @(Get-NSAlarm -ErrorAction Stop)) {
                            $status = [string](& $readProp $alarm 'status')
                            $acked  = ($status -match 'ack') -or ((& $readProp $alarm 'acknowledged') -eq $true)

                            $severity = ([string](& $readProp $alarm 'severity')).ToLowerInvariant()
                            if (-not $rank.ContainsKey($severity)) { $severity = 'info' }

                            $onset = & $readProp $alarm 'onset_time', 'creation_time'
                            $onsetIso = if (($onset -as [long]) -gt 1000000000) {
                                [DateTimeOffset]::FromUnixTimeSeconds([long]$onset).LocalDateTime.ToString('o')
                            }
                            else { $null }

                            $objectType = [string](& $readProp $alarm 'object_type')
                            $objectName = [string](& $readProp $alarm 'object_name')

                            [pscustomobject]@{
                                Severity     = $severity
                                Category     = [string](& $readProp $alarm 'category')
                                Description  = [string](& $readProp $alarm 'activity', 'description', 'type')
                                Object       = ("$objectType $objectName").Trim()
                                Onset        = $onsetIso
                                Acknowledged = $acked
                                Counted      = $dashOpt.IncludeAcked -or -not $acked
                                Rank         = $rank[$severity]
                            }
                        }
                        # Counted alarms first, so acknowledged ones never crowd them out of the 50 kept.
                        $active  = @($active | Sort-Object -Property @{ Expression = 'Counted'; Descending = $true },
                            @{ Expression = 'Rank'; Descending = $true }, @{ Expression = 'Onset'; Descending = $true })
                        $counted = @($active | Where-Object -Property Counted)

                        $dashRow.AlarmCount    = $counted.Count
                        $dashRow.AlarmSeverity = if ($counted.Count) { $counted[0].Severity } else { $null }
                        $dashRow.AlarmTotal    = $active.Count
                        # Up to 50 kept: the tooltip lists 10, the Alarms panel lists them all, the event timeline diffs them.
                        $dashRow.Alarms        = @($active | Select-Object -First 50 -Property Severity, Category, Description, Object, Onset, Acknowledged, Counted)
                    }
                    catch {
                        $dashRow.AlarmError = "Alarm lookup failed: $($_.Exception.Message)"
                    }

                    # Hardware health, every round and best-effort: controllers, shelves and disks, read as whole pages
                    # through the toolkit's REST helper (three requests per array). Anything not in a known-good
                    # state becomes a problem: critical for a failed controller, disk or disk set, warning for
                    # the rest (power, fans, temperature, RAID rebuilds, SMART thresholds, no standby controller).
                    try {
                        $hwToolkit = (Get-Command -Name Get-NSGroup -ErrorAction Stop).Module
                        $readAllPages = {
                            param([string]$Resource)
                            $out = [System.Collections.Generic.List[object]]::new()
                            & $readRestPages $hwToolkit "$Resource/detail" @{} { param($Rows) $out.AddRange([object[]]$Rows) }
                            $out
                        }
                        $problems = [System.Collections.Generic.List[object]]::new()
                        $addProblem = {
                            param([string]$Severity, [string]$Component, [string]$Text)
                            $problems.Add([pscustomobject]@{ Severity = $Severity; Component = $Component; Text = $Text })
                        }
                        # Names of sensors in a list whose state/status isn't OK. Callers wrap it in @(): a script block
                        # that finds nothing returns $null, and .Count on $null fails under StrictMode.
                        $notOk = {
                            param($List, [string]$Field, [string]$Good)
                            @(@($List) | Where-Object -FilterScript { $null -ne $_ -and [string](& $readProp $_ $Field) -ne $Good } |
                                ForEach-Object -Process { '{0} ({1})' -f (& $readProp $_ 'display_name', 'name'), (& $readProp $_ $Field) })
                        }

                        # Controllers
                        $resyncing      = [System.Collections.Generic.List[object]]::new()
                        $controllerInfo = [System.Collections.Generic.List[object]]::new()
                        $byArray = @{}
                        foreach ($c in @(& $readAllPages 'controllers')) {
                            $arrayName = [string](& $readProp $c 'array_name')
                            $cName     = [string](& $readProp $c 'name')
                            $cState    = [string](& $readProp $c 'state')
                            $label     = "Controller $arrayName-$cName"
                            $info = [ordered]@{
                                Array = $arrayName; Name = $cName; Hostname = [string](& $readProp $c 'hostname'); State = $cState
                                Power = [string](& $readProp $c 'power_status'); Fans = [string](& $readProp $c 'fan_status')
                                Temperature = [string](& $readProp $c 'temperature_status')
                            }
                            $controllerInfo.Add($info)
                            if (-not $byArray.ContainsKey($arrayName)) { $byArray[$arrayName] = [System.Collections.Generic.List[string]]::new() }
                            $byArray[$arrayName].Add($cState)

                            if ($cState -notin 'active', 'standby') { & $addProblem 'critical' $label "state is $cState" }
                            if ($info.Power -and $info.Power -ne 'ps_okay') {
                                $bad = @(& $notOk (& $readProp $c 'power_supplies') 'state' 'sensor_ok')
                                & $addProblem 'warning' $label ("power: {0}{1}" -f $info.Power, $(if ($bad.Count) { ' - ' + ($bad -join ', ') } else { '' }))
                            }
                            if ($info.Fans -and $info.Fans -ne 'fan_okay') {
                                $bad = @(& $notOk (& $readProp $c 'fans') 'state' 'sensor_ok')
                                & $addProblem 'warning' $label ("fans: {0}{1}" -f $info.Fans, $(if ($bad.Count) { ' - ' + ($bad -join ', ') } else { '' }))
                            }
                            if ($info.Temperature -and $info.Temperature -ne 'temperature_okay') {
                                $bad = @(& $notOk (& $readProp $c 'temperature_sensors') 'state' 'sensor_ok')
                                & $addProblem 'warning' $label ("temperature: {0}{1}" -f $info.Temperature, $(if ($bad.Count) { ' - ' + ($bad -join ', ') } else { '' }))
                            }
                            # Controller system partitions resync routinely in the background, so a resync isn't a
                            # problem here: it's reported in Resyncing, and the dashboard flags it only if it lasts
                            # more than an hour (Update-ResyncTracking). Fewer copies than expected while not
                            # resyncing is a real fault and is flagged at once.
                            foreach ($part in @(& $readProp $c 'partition_status')) {
                                if ($null -eq $part) { continue }
                                $cur = (& $readProp $part 'cur_copies') -as [int]; $max = (& $readProp $part 'max_copies') -as [int]
                                $raidId = & $readProp $part 'raid_id'
                                if ((& $readProp $part 'is_resyncing') -eq $true) {
                                    $resyncing.Add([ordered]@{ Component = $label; RaidId = [string]$raidId })
                                }
                                elseif ($null -ne $cur -and $null -ne $max -and $cur -lt $max) { & $addProblem 'warning' $label "internal RAID $raidId degraded ($cur of $max copies)" }
                            }
                        }
                        foreach ($arrayName in $byArray.Keys) {
                            $states = $byArray[$arrayName]
                            $activeCount = @($states | Where-Object -FilterScript { $_ -eq 'active' }).Count
                            if ($activeCount -eq 0) { & $addProblem 'critical' "Array $arrayName" 'no active controller' }
                            elseif (-not ($states -contains 'standby')) { & $addProblem 'warning' "Array $arrayName" 'no standby controller (no failover protection)' }
                        }

                        # Shelves
                        $shelfCount = 0; $shelfOk = 0
                        foreach ($sh in @(& $readAllPages 'shelves')) {
                            $shelfCount++
                            $serial = [string](& $readProp $sh 'serial')
                            $label  = "Shelf $serial"
                            $before = $problems.Count
                            foreach ($pair in @(('psu_overall_status', 'power supplies'), ('fan_overall_status', 'fans'), ('temp_overall_status', 'temperature'))) {
                                $v = [string](& $readProp $sh $pair[0])
                                if ($v -and $v -ne 'OK') { & $addProblem 'warning' $label "$($pair[1]): $v" }
                            }
                            $bad = @(& $notOk (& $readProp $sh 'chassis_sensors') 'status' 'OK')
                            if ($bad.Count) { & $addProblem 'warning' $label ("chassis sensors: " + ($bad -join ', ')) }
                            $diskSet = & $readProp $sh 'disk_sets'
                            $swState = if ($null -ne $diskSet) { [string](& $readProp $diskSet 'sw_state') } else { '' }
                            if ($swState -and $swState -ne 'online') { & $addProblem 'critical' $label "disk set is $swState" }
                            foreach ($sc in @(& $readProp $sh 'ctrlrs')) {
                                if ($null -eq $sc) { continue }
                                $side = & $readProp $sc 'ctrlr_side'
                                if ((& $readProp $sc 'hw_mship_failure') -eq $true) { & $addProblem 'warning' $label "controller $side reports a hardware membership failure" }
                                $bad = @(& $notOk (& $readProp $sc 'ctrlr_sensors') 'status' 'OK')
                                if ($bad.Count) { & $addProblem 'warning' $label ("controller $side sensors: " + ($bad -join ', ')) }
                                foreach ($attr in @(& $readProp $sc 'ctrlr_attrset_list')) {
                                    $hw = if ($null -ne $attr) { [string](& $readProp $attr 'hw_state') } else { '' }
                                    if ($hw -and $hw -ne 'ready') { & $addProblem 'warning' $label "controller $side hardware state is $hw" }
                                }
                            }
                            if ($problems.Count -eq $before) { $shelfOk++ }
                        }

                        # Disks
                        $disks = @(& $readAllPages 'disks')
                        $diskSummary = [ordered]@{ Total = $disks.Count; Hdd = 0; Ssd = 0; InUse = 0; Spare = 0; Other = 0; Rebuilding = 0; MinSsdLife = $null }
                        foreach ($dk in $disks) {
                            $type  = [string](& $readProp $dk 'type')
                            $state = [string](& $readProp $dk 'state')
                            $raid  = [string](& $readProp $dk 'raid_state')
                            $where = 'Disk {0} slot {1}' -f (& $readProp $dk 'shelf_location'), (& $readProp $dk 'slot')
                            $what  = '{0}, {1}' -f $type, (& $readProp $dk 'serial')
                            if ($type -eq 'ssd') { $diskSummary.Ssd++ } elseif ($type -eq 'hdd') { $diskSummary.Hdd++ }
                            switch ($state) {
                                'in use' { $diskSummary.InUse++ }
                                'spare' { $diskSummary.Spare++ }
                                default {
                                    $diskSummary.Other++
                                    & $addProblem $(if ($state -match 'fail|fault|absent|missing|removed') { 'critical' } else { 'warning' }) $where "$state ($what)"
                                }
                            }
                            if ($raid -and $raid -notin 'okay', 'N/A') {
                                $diskSummary.Rebuilding++
                                $pct = & $readProp $dk 'raid_resync_percent'
                                & $addProblem 'warning' $where ("RAID {0}{1} ({2})" -f $raid, $(if ($pct) { " $pct%" } else { '' }), $what)
                            }
                            foreach ($attr in @(& $readProp $dk 'smart_attribute_list')) {
                                if ($null -eq $attr) { continue }
                                $threshold = (& $readProp $attr 'threshold') -as [int]
                                $current   = (& $readProp $attr 'cur_value') -as [int]
                                if ($threshold -gt 0 -and $null -ne $current -and $current -le $threshold) {
                                    & $addProblem 'warning' $where ("SMART {0} at threshold ({1} <= {2}; {3})" -f (& $readProp $attr 'name'), $current, $threshold, $what)
                                }
                                if ($type -eq 'ssd' -and (& $readProp $attr 'smart_id') -eq 177 -and $null -ne $current) {
                                    if ($null -eq $diskSummary.MinSsdLife -or $current -lt $diskSummary.MinSsdLife) { $diskSummary.MinSsdLife = $current }
                                }
                            }
                        }

                        $status = if (@($problems | Where-Object -Property Severity -EQ 'critical').Count) { 'critical' }
                                  elseif ($problems.Count) { 'warning' } else { 'ok' }
                        $dashRow.Hardware = [ordered]@{
                            Status      = $status
                            Problems    = @($problems | Sort-Object -Property @{ Expression = { if ($_.Severity -eq 'critical') { 0 } else { 1 } } }, Component | Select-Object -First 50)
                            Controllers = @($controllerInfo)
                            Resyncing   = @($resyncing)
                            Active      = @($controllerInfo | Where-Object -FilterScript { $_.State -eq 'active' } | ForEach-Object -Process { "$($_.Array):$($_.Name)" })
                            Shelves     = [ordered]@{ Count = $shelfCount; Ok = $shelfOk }
                            Disks       = $diskSummary
                            CollectedAt = (Get-Date).ToString('o')
                        }
                    }
                    catch {
                        $dashRow.HardwareError = "Hardware lookup failed: $($_.Exception.Message)"
                    }

                    $volumeList = $null    # set by the performance reading below; protection uses it on detail rounds
                    # Performance, every round and best-effort: each volume's avg_stats_last_5mins, read through
                    # the toolkit's REST helper from 'volumes/detail' (whole pages, not one request per volume).
                    # IOPS and throughput are summed; latency is weighted by IOPS so idle volumes don't count.
                    # Units are as the array reports them: throughput in bytes/s, latency in microseconds.
                    try {
                        $toolkit     = (Get-Command -Name Get-NSVolume -ErrorAction Stop).Module
                        $volumeStats = & $readRestList $toolkit 'volumes/detail' @('name', 'avg_stats_last_5mins', 'size',
                            'total_usage_bytes', 'snap_usage_uncompressed_bytes', 'num_snaps', 'num_connections', 'perfpolicy_name',
                            'online', 'pool_name', 'folder_name', 'vol_usage_uncompressed_bytes', 'encryption_cipher',
                            'serial_number', 'volcoll_name', 'replication_role', 'description', 'target_name', 'dedupe_enabled', 'limit',
                            'last_snap', 'last_replicated_snap')

                        $ri = 0.0; $wi = 0.0; $rt = 0.0; $wt = 0.0; $rl = 0.0; $wl = 0.0
                        $perVolume = foreach ($v in $volumeStats) {
                            $st = & $readProp $v 'avg_stats_last_5mins'
                            if ($null -eq $st) { continue }
                            $vri = [double](& $readProp $st 'read_iops'); $vwi = [double](& $readProp $st 'write_iops')
                            $vrt = [double](& $readProp $st 'read_throughput'); $vwt = [double](& $readProp $st 'write_throughput')
                            $vrl = [double](& $readProp $st 'read_latency'); $vwl = [double](& $readProp $st 'write_latency')
                            $ri += $vri; $wi += $vwi; $rt += $vrt; $wt += $vwt; $rl += $vrl * $vri; $wl += $vwl * $vwi
                            [pscustomobject]@{
                                Name       = [string](& $readProp $v 'name')
                                Iops       = $vri + $vwi
                                Throughput = $vrt + $vwt
                                Latency    = if (($vri + $vwi) -gt 0) { ($vrl * $vri + $vwl * $vwi) / ($vri + $vwi) } else { $null }
                            }
                        }
                        # A volume's replication partner is its volume collection's, and its compression and application
                        # category its performance policy's. Both lists are small; without them those details show as unknown.
                        $partnerOf  = @{}
                        $compressOf = @{}
                        $appOf      = @{}
                        $volcollIds = @{}    # volume collection id -> name, to place protection schedules
                        try {
                            foreach ($vc in (& $readRestList $toolkit 'volume_collections/detail' @('id', 'name', 'replication_partner'))) {
                                $vcName = [string](& $readProp $vc 'name')
                                $partnerOf[$vcName] = & $readProp $vc 'replication_partner'
                                $vcId = & $readProp $vc 'id'
                                if ($vcId) { $volcollIds[[string]$vcId] = $vcName }
                            }
                        }
                        catch { $partnerOf = $null }
                        try {
                            foreach ($policyRow in (& $readRestList $toolkit 'performance_policies/detail' @('name', 'compress', 'app_category'))) {
                                $policyName = [string](& $readProp $policyRow 'name')
                                $compressOf[$policyName] = & $readProp $policyRow 'compress'
                                $appOf[$policyName]      = & $readProp $policyRow 'app_category'
                            }
                        }
                        catch { $compressOf = $null; $appOf = $null }

                        # Snapshot schedules, for the executive summary's data protection: per volume collection, the
                        # shortest snapshot interval, the longest local retention and whether any schedule replicates.
                        # Retention is how long num_retain snapshots last at the schedule's rate, counting only its
                        # hours (at_time..until_time) and days. $null when the schedules can't be read (unknown).
                        $protectionOf = @{}
                        try {
                            $unitSeconds = @{ minutes = 60; hours = 3600; days = 86400; weeks = 604800 }
                            $scheduleFields = @('volcoll_or_prottmpl_type', 'volcoll_or_prottmpl_id', 'period', 'period_unit', 'num_retain',
                                'at_time', 'until_time', 'days', 'downstream_partner')
                            foreach ($sched in (& $readRestList $toolkit 'protection_schedules/detail' $scheduleFields)) {
                                if ([string](& $readProp $sched 'volcoll_or_prottmpl_type') -ne 'volume_collection') { continue }
                                $vcName = $volcollIds[[string](& $readProp $sched 'volcoll_or_prottmpl_id')]
                                if ($null -eq $vcName) { continue }
                                $periodSec = [double](& $readProp $sched 'period') * [double]$unitSeconds[[string](& $readProp $sched 'period_unit')]
                                $retain    = [double](& $readProp $sched 'num_retain')
                                if ($periodSec -le 0) { continue }
                                $dayList  = [string](& $readProp $sched 'days')
                                $dayCount = if (-not $dayList -or $dayList -eq 'all') { 7 } else { @($dayList -split ',' | Where-Object -FilterScript { $_.Trim() }).Count }
                                if ($dayCount -lt 1) { $dayCount = 7 }
                                $perWeek = if ($periodSec -lt 86400) {
                                    $from = [double](& $readProp $sched 'at_time'); $until = [double](& $readProp $sched 'until_time')
                                    $perDay = if ($until -gt $from) { [math]::Floor(($until - $from) / $periodSec) + 1 } else { 86400 / $periodSec }
                                    $perDay * $dayCount
                                }
                                elseif ($periodSec -eq 86400) { $dayCount }
                                else { 604800 / $periodSec }
                                $retainSec = if ($perWeek -gt 0) { $retain / $perWeek * 604800 } else { 0 }
                                $p = $protectionOf[$vcName]
                                if ($null -eq $p) { $p = @{ Every = [double]::MaxValue; Retain = 0.0; Replicated = $false }; $protectionOf[$vcName] = $p }
                                if ($retain -gt 0 -and $periodSec -lt $p.Every) { $p.Every = $periodSec }
                                if ($retainSec -gt $p.Retain) { $p.Retain = $retainSec }
                                if (& $readProp $sched 'downstream_partner') { $p.Replicated = $true }
                            }
                        }
                        catch { $protectionOf = $null }

                        # Every volume, for the table's Volumes view. Volumes without stats (offline) are listed too.
                        # Units: size is MiB on the REST API, usage in bytes; stats as above.
                        $volumeList = [System.Collections.Generic.List[object]]::new()
                        $snapTime   = { param($Volume, [string]$Name) $snap = & $readProp $Volume $Name; if ($null -ne $snap) { (& $readProp $snap 'snap_creation_time') -as [long] } }
                        foreach ($v in $volumeStats) {
                            $st = & $readProp $v 'avg_stats_last_5mins'
                            $sizeMib = & $readProp $v 'size'
                            $vri = $null; $vwi = $null; $vrt = $null; $vwt = $null; $vrl = $null; $vwl = $null
                            if ($null -ne $st) {
                                $vri = [double](& $readProp $st 'read_iops'); $vwi = [double](& $readProp $st 'write_iops')
                                $vrt = [double](& $readProp $st 'read_throughput'); $vwt = [double](& $readProp $st 'write_throughput')
                                $vrl = & $readProp $st 'read_latency'; $vwl = & $readProp $st 'write_latency'
                            }
                            $policy  = & $readProp $v 'perfpolicy_name'
                            $volcoll = & $readProp $v 'volcoll_name'
                            # Snapshot interval and retention in seconds: 0 when the volume has no snapshot schedule,
                            # $null when unknown (the schedules couldn't be read).
                            $snapEvery = $null; $snapRetain = $null; $snapReplicated = $null
                            if ($null -ne $protectionOf -and $null -ne $partnerOf) {
                                $prot = if ($volcoll) { $protectionOf[[string]$volcoll] } else { $null }
                                $hasSnaps = $null -ne $prot -and $prot.Every -lt [double]::MaxValue
                                $snapEvery      = if ($hasSnaps) { $prot.Every } else { 0 }
                                $snapRetain     = if ($hasSnaps) { [math]::Round($prot.Retain) } else { 0 }
                                $snapReplicated = ($null -ne $prot -and $prot.Replicated) -or [bool]($volcoll -and $partnerOf[[string]$volcoll])
                            }
                            $volumeList.Add([pscustomobject]@{
                                Name        = [string](& $readProp $v 'name')
                                Pool        = & $readProp $v 'pool_name'
                                Folder      = & $readProp $v 'folder_name'
                                Policy      = $policy
                                Online      = & $readProp $v 'online'
                                SizeBytes   = if ($null -ne $sizeMib) { [double]$sizeMib * 1MB } else { $null }
                                UsedBytes   = & $readProp $v 'total_usage_bytes'
                                WrittenBytes = & $readProp $v 'vol_usage_uncompressed_bytes'    # data in the volume as the host wrote it (for Free)
                                SnapBytes   = & $readProp $v 'snap_usage_uncompressed_bytes'    # the array UI's Snapshot Usage (compressed is smaller; populated is their logical size)
                                Snaps       = & $readProp $v 'num_snaps'
                                Connections = & $readProp $v 'num_connections'
                                Encryption  = & $readProp $v 'encryption_cipher'    # 'none' or the cipher, e.g. 'aes_256_xts'
                                Serial      = & $readProp $v 'serial_number'
                                Collection  = $volcoll
                                ReplicationRole    = & $readProp $v 'replication_role'    # e.g. 'no_replication', 'periodic_snapshot_upstream'
                                ReplicationPartner = if ($volcoll -and $partnerOf) { $partnerOf[[string]$volcoll] } else { $null }
                                Description = & $readProp $v 'description'
                                Target      = & $readProp $v 'target_name'    # iSCSI IQN or Fibre Channel WWNN
                                Compression = if ($policy -and $compressOf) { $compressOf[[string]$policy] } else { $null }
                                AppCategory = if ($policy -and $appOf) { $appOf[[string]$policy] } else { $null }    # e.g. 'Exchange', 'Virtual Server'
                                SnapEvery   = $snapEvery
                                SnapRetain  = $snapRetain
                                SnapReplicated = $snapReplicated
                                Dedupe      = & $readProp $v 'dedupe_enabled'
                                LimitPercent = & $readProp $v 'limit'    # usage limit, % of size
                                # When the volume's own newest snapshot, and newest replicated one, were taken (Unix seconds).
                                LastSnapshot   = & $snapTime $v 'last_snap'
                                LastReplicated = & $snapTime $v 'last_replicated_snap'
                                ReadIops    = $vri; WriteIops = $vwi; ReadThroughput = $vrt; WriteThroughput = $vwt
                                ReadLatency = $vrl; WriteLatency = $vwl
                            })
                        }
                        $dashRow.VolumeList    = $volumeList.ToArray()
                        $dashRow.VolumeCount   = $volumeList.Count
                        $dashRow.VolumeOffline = @($volumeList | Where-Object -FilterScript { $_.Online -eq $false }).Count

                        $dashRow.Perf = [ordered]@{
                            ReadIops        = $ri
                            WriteIops       = $wi
                            Iops            = $ri + $wi
                            ReadThroughput  = $rt
                            WriteThroughput = $wt
                            Throughput      = $rt + $wt
                            ReadLatency     = if ($ri -gt 0) { $rl / $ri } else { $null }
                            WriteLatency    = if ($wi -gt 0) { $wl / $wi } else { $null }
                            Latency         = if (($ri + $wi) -gt 0) { ($rl + $wl) / ($ri + $wi) } else { $null }
                            Volumes         = $volumeStats.Count
                            Busiest         = @($perVolume | Where-Object -FilterScript { $_.Iops -gt 0 } |
                                                Sort-Object -Property Iops -Descending | Select-Object -First 5)
                            CollectedAt     = (Get-Date).ToString('o')
                        }
                    }
                    catch {
                        $dashRow.PerfError = "Performance lookup failed: $($_.Exception.Message)"
                    }

                    # Detail-panel data, only on detail rounds. Each part is best-effort and reports its own
                    # error; volume size is in MiB on the REST API, the usage fields in bytes.
                    if ($dashOpt.CollectDetails) {
                        $detailErrors = [System.Collections.Generic.List[string]]::new()

                        $groupInfo = [ordered]@{
                            # Ratios and savings as the array reports them. savings_ratio includes thin
                            # provisioning, so it isn't shown as data reduction.
                            DataReductionRatio = & $readProp $nsGroup 'data_reduction_ratio'
                            DataReductionBytes = & $readProp $nsGroup 'savings_data_reduction'
                            DedupeRatio        = & $readProp $nsGroup 'dedupe_ratio'
                            DedupeBytes        = & $readProp $nsGroup 'savings_dedupe'
                            CompressionRatio   = & $readProp $nsGroup 'compression_ratio'
                            CompressionBytes   = & $readProp $nsGroup 'savings_compression'
                            CloneRatio         = & $readProp $nsGroup 'clone_ratio'
                            CloneBytes         = & $readProp $nsGroup 'savings_clone'
                            ThinRatio          = & $readProp $nsGroup 'vol_thin_provisioning_ratio'
                            ThinBytes          = & $readProp $nsGroup 'savings_vol_thin_provisioning'
                            SavingsRatio       = & $readProp $nsGroup 'savings_ratio'
                            VolumeUsageBytes   = & $readProp $nsGroup 'compressed_vol_usage_bytes'
                            SnapshotUsageBytes = & $readProp $nsGroup 'compressed_snap_usage_bytes'
                            Version            = & $readProp $nsGroup 'version_current', 'version'
                        }

                        $memberInfo = @(foreach ($member in $members) {
                            [ordered]@{
                                Name    = & $readProp $member 'name'
                                Model   = & $readProp $member 'model', 'extended_model'
                                Serial  = & $readProp $member 'serial'
                                Version = & $readProp $member 'version'
                                Role    = & $readProp $member 'role'
                            }
                        })

                        $volumeInfo = $null
                        try {
                            $volumes = @(Get-NSVolume -ErrorAction Stop)
                            $top = $volumes |
                                Sort-Object -Property @{ Expression = { [double](& $readProp $_ 'total_usage_bytes') }; Descending = $true } |
                                Select-Object -First 10
                            $volumeInfo = [ordered]@{
                                Count   = $volumes.Count
                                Offline = @($volumes | Where-Object -FilterScript { (& $readProp $_ 'online') -eq $false }).Count
                                Top     = @(foreach ($v in $top) {
                                    [ordered]@{
                                        Name        = & $readProp $v 'name'
                                        UsedBytes   = & $readProp $v 'total_usage_bytes'
                                        SizeBytes   = if ($null -ne ($mib = & $readProp $v 'size')) { [double]$mib * 1MB } else { $null }
                                        SnapBytes   = & $readProp $v 'snap_usage_uncompressed_bytes'    # the array UI's Snapshot Usage (compressed is smaller; populated is their logical size)
                                        Snaps       = & $readProp $v 'num_snaps'
                                        Connections = & $readProp $v 'num_connections'
                                        PerfPolicy  = & $readProp $v 'perfpolicy_name'
                                        Online      = & $readProp $v 'online'
                                    }
                                })
                            }
                        }
                        catch {
                            $detailErrors.Add("Volumes: $($_.Exception.Message)")
                        }
                        if ($members.Count -eq 0) { $detailErrors.Add('Member arrays: not available (see the model lookup).') }

                        # NimbleOS versions as the array's software update page lists them: the installed one and
                        # any downloaded or available (as of the array's last check with HPE).
                        $softwareInfo = $null
                        if (Get-Command -Name Get-NSSoftwareVersion -ErrorAction SilentlyContinue) {
                            try {
                                $softwareInfo = @(foreach ($sv in @(Get-NSSoftwareVersion -ErrorAction Stop)) {
                                    if ($null -eq $sv) { continue }
                                    [ordered]@{
                                        Name      = [string](& $readProp $sv 'name')       # installed, downloaded, available
                                        Version   = [string](& $readProp $sv 'version')
                                        Blacklist = & $readProp $sv 'blacklist_reason'      # set when HPE withdrew the release
                                    }
                                })
                            }
                            catch {
                                $detailErrors.Add("Software versions: $($_.Exception.Message)")
                            }
                        }

                        # Protection, judged on the server (Protection.ps1): the volume collections, their
                        # schedules, and for each schedule its newest snapshot collection and, when it replicates,
                        # its newest replicated one (creation times in Unix seconds), and the replication partners'
                        # health. Error says why it couldn't be read.
                        $protectionInfo = [ordered]@{ CollectedAt = (Get-Date).ToString('o'); TimeZone = & $readProp $nsGroup 'timezone'; Error = $null; Collections = @(); Schedules = @(); Partners = @(); Volumes = $null; AllVolumes = $true }
                        try {
                            $toolkit = (Get-Command -Name Get-NSVolume -ErrorAction Stop).Module
                            # The newest snapshot collection matching -Filter: one sorted row, or (on arrays that
                            # refuse sorting or the field list) every matching row, newest kept. The toolkit hands over
                            # an array's refusal as its message text alone, without the HTTP status, so it can't be
                            # recognized; a failure that is clearly temporary can, and isn't retried as a larger read:
                            # a server error (5xx), a timeout or dropped connection, or the toolkit giving up on its
                            # own retries. Protection is then left unread this round.
                            $readNewest = {
                                param([hashtable]$Filter)
                                $newest = [System.Collections.Generic.List[object]]::new()
                                $query  = $Filter.Clone()
                                $query.sortBy = '-creation_time'; $query.pageSize = 1; $query.fields = @('id', 'creation_time')
                                try { & $readRestPages $toolkit 'snapshot_collections/detail' $query { param($Rows) $newest.AddRange([object[]]$Rows); $true } }
                                catch {
                                    if ("$($_.Exception.Message)" -match '(?:success: |\()5\d\d\b|Service Unavailable|Gateway|Internal Server Error|timed? ?out|connection|Please retry') { throw }
                                    $newest.Clear()
                                    & $readRestPages $toolkit 'snapshot_collections/detail' $Filter.Clone() { param($Rows) $newest.AddRange([object[]]$Rows); $false }
                                }
                                $times = @($newest | ForEach-Object -Process { (& $readProp $_ 'creation_time') -as [long] } | Where-Object -FilterScript { $null -ne $_ })
                                if ($times.Count) { ($times | Measure-Object -Maximum).Maximum -as [long] } else { $null }
                            }
                            # For a replicating schedule with no completed replica found: the newest snapshot collection of
                            # any replication status, so the summary can say what the array does hold for it.
                            $readNewestAny = {
                                param([string]$SchedId)
                                try {
                                    $any = [System.Collections.Generic.List[object]]::new()
                                    try { & $readRestPages $toolkit 'snapshot_collections/detail' @{ sched_id = $SchedId; sortBy = '-creation_time'; pageSize = 1; fields = @('id', 'creation_time', 'repl_status') } { param($Rows) $any.AddRange([object[]]$Rows); $true } }
                                    catch {
                                        # Arrays that refuse a sorted page (the sort is taken for a pagination cursor): every row, newest kept.
                                        $any.Clear()
                                        & $readRestPages $toolkit 'snapshot_collections/detail' @{ sched_id = $SchedId } { param($Rows) $any.AddRange([object[]]$Rows); $false }
                                    }
                                    $newestRow = @($any | Sort-Object -Property { (& $readProp $_ 'creation_time') -as [long] } -Descending | Select-Object -First 1)[0]
                                    if ($null -ne $newestRow) { [ordered]@{ At = (& $readProp $newestRow 'creation_time') -as [long]; Status = [string](& $readProp $newestRow 'repl_status') } }
                                }
                                catch { $null }
                            }
                            # Volumes per collection, upstream copies (not downstream replicas) apart: a collection with
                            # only downstream replicas belongs to the partner's protection, not this array's.
                            # Every volume, in a collection or not (AllVolumes), for impacted and unprotected volumes:
                            # online or not, upstream or a replica, when each last replicated, its used data and connections.
                            $upstreamCount = @{}; $volumeCount = @{}
                            $collectionVolumes = [System.Collections.Generic.List[object]]::new()
                            foreach ($v in @($volumeList)) {
                                if ($null -eq $v) { continue }
                                $collectionVolumes.Add([ordered]@{
                                    Name = $v.Name; Collection = $v.Collection; Online = $v.Online; ReplicationRole = $v.ReplicationRole
                                    LastReplicated = $v.LastReplicated; UsedBytes = $v.UsedBytes; Connections = $v.Connections
                                })
                                if (-not $v.Collection) { continue }
                                $vcKey = [string]$v.Collection
                                $volumeCount[$vcKey] = 1 + [int]$volumeCount[$vcKey]
                                if ([string]$v.ReplicationRole -notmatch 'downstream') { $upstreamCount[$vcKey] = 1 + [int]$upstreamCount[$vcKey] }
                            }
                            if ($null -ne $volumeList) { $protectionInfo.Volumes = $collectionVolumes.ToArray() }
                            $protectionInfo.Collections = @(foreach ($vc in (& $readRestList $toolkit 'volume_collections/detail' @('id', 'name', 'replication_partner', 'replication_type', 'synchronous_replication_state'))) {
                                $vcName = [string](& $readProp $vc 'name')
                                [ordered]@{
                                    Id              = [string](& $readProp $vc 'id')
                                    Name            = $vcName
                                    Partner         = & $readProp $vc 'replication_partner'
                                    ReplicationType = & $readProp $vc 'replication_type'    # periodic_snapshot | synchronous
                                    SyncState       = & $readProp $vc 'synchronous_replication_state'    # in_sync | out_of_sync | unknown | not_applicable
                                    Volumes         = if ($null -ne $volumeList) { [int]$volumeCount[$vcName] } else { $null }
                                    Upstream        = if ($null -ne $volumeList) { [int]$upstreamCount[$vcName] } else { $null }
                                }
                            })
                            $scheduleFields = @('id', 'name', 'volcoll_or_prottmpl_type', 'volcoll_or_prottmpl_id', 'period', 'period_unit',
                                'at_time', 'until_time', 'days', 'downstream_partner', 'replicate_every', 'creation_time', 'num_retain')
                            $protectionInfo.Schedules = @(foreach ($sched in (& $readRestList $toolkit 'protection_schedules/detail' $scheduleFields)) {
                                if ([string](& $readProp $sched 'volcoll_or_prottmpl_type') -ne 'volume_collection') { continue }
                                $schedId = [string](& $readProp $sched 'id')
                                $partner = & $readProp $sched 'downstream_partner'
                                # A snapshot collection's repl_status reads "complete" once it has replicated on the arrays seen ("completed" is
                                # tried too, in case a release spells it so).
                                $lastReplicated = $null
                                if ($partner) {
                                    foreach ($done in 'complete', 'completed') {
                                        $lastReplicated = & $readNewest @{ sched_id = $schedId; repl_status = $done }
                                        if ($null -ne $lastReplicated) { break }
                                    }
                                }
                                [ordered]@{
                                    Id             = $schedId
                                    Name           = & $readProp $sched 'name'
                                    CollectionId   = [string](& $readProp $sched 'volcoll_or_prottmpl_id')
                                    Period         = & $readProp $sched 'period'
                                    PeriodUnit     = & $readProp $sched 'period_unit'
                                    AtTime         = & $readProp $sched 'at_time'
                                    UntilTime      = & $readProp $sched 'until_time'
                                    Days           = & $readProp $sched 'days'
                                    Partner        = $partner
                                    ReplicateEvery = & $readProp $sched 'replicate_every'
                                    Retain         = & $readProp $sched 'num_retain'    # snapshots kept; 0 protects nothing (Test-SnapshotSchedule)
                                    Created        = (& $readProp $sched 'creation_time') -as [long]
                                    LastSnapshot   = & $readNewest @{ sched_id = $schedId }
                                    LastReplicated = $lastReplicated
                                    NewestAny      = if ($partner -and $null -eq $lastReplicated) { & $readNewestAny $schedId } else { $null }
                                }
                            })
                            $protectionInfo.Partners = @(foreach ($rp in (& $readRestList $toolkit 'replication_partners/detail' @('id', 'name', 'paused', 'is_alive'))) {
                                [ordered]@{ Name = & $readProp $rp 'name'; Paused = & $readProp $rp 'paused'; Alive = & $readProp $rp 'is_alive' }
                            })
                        }
                        catch {
                            $protectionInfo.Error = "Protection lookup failed: $($_.Exception.Message)"
                            $detailErrors.Add("Protection: $($_.Exception.Message)")
                        }

                        $dashRow.DetailsAt = (Get-Date).ToString('o')
                        $dashRow.Details   = [ordered]@{
                            CollectedAt = $dashRow.DetailsAt
                            Group       = $groupInfo
                            Members     = $memberInfo
                            Volumes     = $volumeInfo
                            Software    = $softwareInfo
                            Protection  = $protectionInfo
                            Errors      = $detailErrors.ToArray()
                        }
                    }

                    if ($capacity -gt 0) {
                        $pct = [math]::Round($free / $capacity * 100, 1)
                        $dashRow.FreePercent = $pct
                        $dashRow.Severity = if ($pct -le $dashOpt.CriticalPercent) { 'critical' }
                                            elseif ($pct -le $dashOpt.WarningPercent) { 'warning' }
                                            else { 'ok' }
                    }
                    else {
                        $dashRow.Severity = 'ok'
                        $dashRow.Message  = 'Array reported zero usable capacity.'
                    }

                    $validProp = $nsGroup.PSObject.Properties['usage_valid']
                    if ($null -ne $validProp -and $validProp.Value -eq $false) {
                        $dashRow.Message = 'Array reports usage_valid = False; capacity figures may be stale.'
                    }
                    break
                }
                catch {
                    $failure = $_.Exception.Message
                    if ($failure -match 'SM_auth|SM_http_unauthorized|unauthori[sz]ed|authenticat') {
                        $dashRow.Status  = 'LoginFailed'
                        $dashRow.Message = "Login rejected (not retried): $failure"
                        break
                    }
                    $dashRow.Status  = 'Error'
                    $dashRow.Message = "Collection failed after $attempt attempt(s): $failure"
                    if ($attempt -lt $dashOpt.ConnectAttempts) { Start-Sleep -Seconds (2 * $attempt) }
                }
                finally {
                    try { Disconnect-NSGroup -ErrorAction Stop *> $null } catch { Write-Verbose "Disconnect after collection failed: $($_.Exception.Message)" }
                }
            }
        }

        $dashTimer.Stop()
        $dashRow.Seconds   = [math]::Round($dashTimer.Elapsed.TotalSeconds, 1)
        $dashRow.CheckedAt = (Get-Date).ToString('o')
        [pscustomobject]$dashRow
    }
}
