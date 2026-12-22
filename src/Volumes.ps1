# Per-volume history, latest volume lists, their file and the /api/volumes JSON.
# Dot-sourced by Start-HPEStorageDashboard.ps1 into its script scope: it uses that script's parameters
# and shares its $script: state, so files load in the order listed there.

# ----- Volumes ---------------------------------------------------------------------------------------------
# The table's Volumes view: every volume's latest capacity and performance, and its last 24 hours of
# performance in 72 slots of 20 minutes (the same shape as the arrays' row sparklines). Each slot keeps sums
# so several rounds in one slot average properly; latency is weighted by IOPS. Slots sit in a ring indexed by
# slot number mod 72, and a volume's slots it missed (array down) are cleared when it's next seen.
# An array that can't be read keeps its last volume list, marked with when it was read.
# Everything is plain arrays and string joins, no ConvertTo-Json: 1,600 volumes x 72 slots x 3 metrics is
# ~350,000 numbers, and the web server shares this thread.

$VolumeSlotSeconds = 1200
$VolumeSlots       = 72
$volumeLatest  = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
$volumeHist    = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
$volumeVersion = 0
$volumeJson    = @{ Version = -1; Body = $null }
$volumeError   = $null   # why the last update gave no volumes, shown in the Volumes view
$VolumeFields  = 'Name', 'Pool', 'Folder', 'Policy', 'Online', 'SizeBytes', 'UsedBytes', 'WrittenBytes', 'SnapBytes', 'Snaps', 'Connections',
                 'Encryption', 'Serial', 'Collection', 'ReplicationRole', 'ReplicationPartner', 'Description', 'Target',
                 'Compression', 'Dedupe', 'LimitPercent', 'AppCategory', 'SnapEvery', 'SnapRetain', 'SnapReplicated', 'ReadIops', 'WriteIops', 'ReadThroughput', 'WriteThroughput', 'ReadLatency', 'WriteLatency'
$nanRing       = [double[]]::new($VolumeSlots)
for ($i = 0; $i -lt $VolumeSlots; $i++) { $nanRing[$i] = [double]::NaN }

function New-VolumeHistory {
    param([long]$Last)
    $h = [pscustomobject]@{
        Last = $Last
        # Per slot: sums of this slot's rounds (IOPS, throughput, latency x IOPS, and the IOPS that weight it) and
        # how many rounds they hold ...
        IopsSum    = [double[]]::new($VolumeSlots); ThroughputSum = [double[]]::new($VolumeSlots)
        LatencySum = [double[]]::new($VolumeSlots); LatencyWeight = [double[]]::new($VolumeSlots); Rounds = [int[]]::new($VolumeSlots)
        # ... and the averages the page is sent (NaN where there's no data).
        Iops = [double[]]$script:nanRing.Clone(); Throughput = [double[]]$script:nanRing.Clone(); Latency = [double[]]$script:nanRing.Clone()
    }
    $h
}

# Clears the slots between the last one written and $Slot (at most a full ring), then makes $Slot current.
function Step-VolumeHistory {
    param($History, [long]$Slot)
    if ($History.Last -ge $Slot) { return }
    $from = [math]::Max($History.Last + 1, $Slot - $VolumeSlots + 1)
    for ($s = $from; $s -le $Slot; $s++) {
        $i = [int]($s % $VolumeSlots)
        $History.IopsSum[$i] = 0; $History.ThroughputSum[$i] = 0; $History.LatencySum[$i] = 0; $History.LatencyWeight[$i] = 0; $History.Rounds[$i] = 0
        $History.Iops[$i] = [double]::NaN; $History.Throughput[$i] = [double]::NaN; $History.Latency[$i] = [double]::NaN
    }
    $History.Last = $Slot
}

# A volume's 72 slots, oldest first, ending at slot $Slot; slots it has no data for are NaN.
function Get-VolumeWindow {
    param([double[]]$Ring, [long]$Last, [long]$Slot)
    $out   = [double[]]::new($VolumeSlots)
    $start = [int](($Slot + 1) % $VolumeSlots)
    [array]::Copy($Ring, $start, $out, 0, $VolumeSlots - $start)
    if ($start -gt 0) { [array]::Copy($Ring, 0, $out, $VolumeSlots - $start, $start) }
    $missing = [math]::Min($VolumeSlots, $Slot - $Last)    # slots after the volume was last seen
    for ($k = $VolumeSlots - $missing; $k -lt $VolumeSlots; $k++) { $out[$k] = [double]::NaN }
    $out
}

# ----- Volume used-space history ---------------------------------------------------------------------------
# Each volume's used space (as the Used column shows it) in 3-hour slots over -ForecastDays (at most 90 days), for the sparkline
# under it, like the arrays' used-space sparkline. A slot holds the last value read in it; NaN where it has none.
# Saved to -VolumeUsedFile every round, so a restart keeps it. Saved and sent in MiB (whole numbers) to keep
# 1,600 volumes x 240 slots to ~2.5 MB (30 days); the page multiplies it back.

$VolumeUsedSlotSeconds = 10800
$VolumeUsedSlots       = [math]::Min($ForecastDays, 90) * 8    # 3-hour slots, fine enough to show fast growth; capped at 90 days
$volumeUsed            = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)

# The Used column's figure: the data written to the volume, else total usage less snapshots.
function Get-VolumeUsedBytes {
    param($Volume)
    $written = $Volume.PSObject.Properties['WrittenBytes']
    if ($null -ne $written -and $null -ne $written.Value) { return [double]$written.Value }
    if ($null -ne $Volume.UsedBytes) { return [double][math]::Max(0.0, $Volume.UsedBytes - [double]$Volume.SnapBytes) }
    $null
}

function Update-VolumeUsedHistory {
    param([Parameter(Mandatory)] [hashtable]$Lists, [Parameter(Mandatory)] [long]$Now)
    $slot = [long][math]::Floor($Now / $VolumeUsedSlotSeconds)
    foreach ($array in $Lists.Keys) {
        foreach ($v in $Lists[$array]) {
            $used = Get-VolumeUsedBytes -Volume $v
            if ($null -eq $used) { continue }
            $key = Get-VolumeKey -Array $array -Name $v.Name
            $h = $null
            if (-not $script:volumeUsed.TryGetValue($key, [ref]$h)) { $h = [pscustomobject]@{ Last = $slot; Ring = [double[]]$script:nanRingUsed.Clone() }; $script:volumeUsed[$key] = $h }
            for ($s = [math]::Max($h.Last + 1, $slot - $VolumeUsedSlots + 1); $s -le $slot; $s++) { $h.Ring[[int]($s % $VolumeUsedSlots)] = [double]::NaN }
            $h.Last = [math]::Max($h.Last, $slot)
            $h.Ring[[int]($slot % $VolumeUsedSlots)] = $used
        }
    }
    foreach ($key in @($script:volumeUsed.Keys)) { if ($script:volumeUsed[$key].Last -le $slot - $VolumeUsedSlots) { [void]$script:volumeUsed.Remove($key) } }
    Save-VolumeUsedHistory -Slot $slot
}
$nanRingUsed = [double[]]::new($VolumeUsedSlots)
for ($i = 0; $i -lt $VolumeUsedSlots; $i++) { $nanRingUsed[$i] = [double]::NaN }

# A volume's slots, oldest first, ending at slot $Slot; NaN for slots it has no value for.
function Get-VolumeUsedWindow {
    param($History, [long]$Slot, [switch]$Mebibytes)
    $n   = $VolumeUsedSlots
    $out = [double[]]::new($n)
    for ($k = 0; $k -lt $n; $k++) {
        $s = $Slot - $n + 1 + $k
        $value = if ($s -le $History.Last -and $s -gt $History.Last - $n) { $History.Ring[[int]($s % $n)] } else { [double]::NaN }
        $out[$k] = if ($Mebibytes -and -not [double]::IsNaN($value)) { [math]::Round($value / 1MB) } else { $value }
    }
    $out
}

function Save-VolumeUsedHistory {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Slot', Justification = 'Used in the -Text script block.')]
    param([long]$Slot)
    if (-not $VolumeUsedFile) { return }
    $null = Save-FileAtomic -Path $VolumeUsedFile -Description 'volume used-space history' -Text {
        $sb = [System.Text.StringBuilder]::new()
        [void]$sb.Append('{"version":1,"slot":').Append($Slot).Append(',"slots":').Append($VolumeUsedSlots).Append(',"slotSeconds":').Append($VolumeUsedSlotSeconds).Append(',"unit":"MiB","volumes":{')
        $first = $true
        foreach ($key in $script:volumeUsed.Keys) {
            if (-not $first) { [void]$sb.Append(',') }
            $first = $false
            [void]$sb.Append((ConvertTo-JsonValue -Value $key)).Append(':[').Append((ConvertTo-JsonList -Values (Get-VolumeUsedWindow -History $script:volumeUsed[$key] -Slot $Slot -Mebibytes))).Append(']')
        }
        [void]$sb.Append('}}')
        $sb.ToString()
    }
}

function Update-VolumeState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable]$Lists,
        [string[]]$Names
    )

    $now  = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $slot = [long][math]::Floor($now / $VolumeSlotSeconds)
    $idx  = [int]($slot % $VolumeSlots)

    foreach ($array in $Lists.Keys) {
        $script:volumeLatest[$array] = [pscustomobject]@{ At = $now; Volumes = $Lists[$array] }
        foreach ($v in $Lists[$array]) {
            $key = Get-VolumeKey -Array $array -Name $v.Name
            $h = $null
            if (-not $script:volumeHist.TryGetValue($key, [ref]$h)) { $h = New-VolumeHistory -Last ($slot - 1); $script:volumeHist[$key] = $h }
            Step-VolumeHistory -History $h -Slot $slot
            if ($null -eq $v.ReadIops) { continue }
            $iops = $v.ReadIops + $v.WriteIops
            $h.Rounds[$idx]++
            $h.IopsSum[$idx] += $iops
            $h.ThroughputSum[$idx] += $v.ReadThroughput + $v.WriteThroughput
            if ($iops -gt 0) {
                $h.LatencySum[$idx] += [double]$v.ReadLatency * $v.ReadIops + [double]$v.WriteLatency * $v.WriteIops
                $h.LatencyWeight[$idx] += $iops
            }
            $n = $h.Rounds[$idx]
            $h.Iops[$idx] = [math]::Round($h.IopsSum[$idx] / $n, 1)
            $h.Throughput[$idx] = [math]::Round($h.ThroughputSum[$idx] / $n)
            $h.Latency[$idx] = if ($h.LatencyWeight[$idx] -gt 0) { [math]::Round($h.LatencySum[$idx] / $h.LatencyWeight[$idx]) } else { [double]::NaN }
        }
    }

    # Arrays no longer in the map, and volumes not seen for 24 hours, are dropped.
    foreach ($array in @($script:volumeLatest.Keys)) { if ($Names -notcontains $array) { [void]$script:volumeLatest.Remove($array) } }
    foreach ($key in @($script:volumeHist.Keys)) { if ($script:volumeHist[$key].Last -le $slot - $VolumeSlots) { [void]$script:volumeHist.Remove($key) } }
    Update-VolumeDetailHistory -Lists $Lists -Now $now
    Update-VolumeUsedHistory -Lists $Lists -Now $now
    $script:volumeVersion++
    Save-VolumeHistory -Slot $slot
}

# Numbers for JSON: invariant culture, NaN and $null as null.
function ConvertTo-JsonList {
    param([double[]]$Values)
    # -join, not [string]::Join: with a double[] PowerShell may pick the params object[] overload and write
    # "System.Double[]". -join converts each number with the invariant culture.
    ($Values -join ',') -replace 'NaN', 'null'
}
function ConvertTo-JsonValue {
    param($Value)
    if ($null -eq $Value) { return 'null' }
    if ($Value -is [bool]) { return $(if ($Value) { 'true' } else { 'false' }) }
    if ($Value -is [string]) { return '"' + ($Value.Replace('\', '\\').Replace('"', '\"') -replace '[\x00-\x1f]', ' ') + '"' }
    $d = [double]$Value
    if ([double]::IsNaN($d) -or [double]::IsInfinity($d)) { return 'null' }
    $d.ToString('R', [cultureinfo]::InvariantCulture)
}

function Save-VolumeHistory {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Slot', Justification = 'Used in the -Text script block.')]
    param([long]$Slot)
    if (-not $VolumePerfFile) { return }
    $null = Save-FileAtomic -Path $VolumePerfFile -Description 'volume history' -Text {
        $sb = [System.Text.StringBuilder]::new()
        [void]$sb.Append('{"version":1,"slot":').Append($Slot).Append(',"volumes":{')
        $first = $true
        foreach ($key in $script:volumeHist.Keys) {
            $h = $script:volumeHist[$key]
            if (-not $first) { [void]$sb.Append(',') }
            $first = $false
            [void]$sb.Append((ConvertTo-JsonValue -Value $key)).Append(':[[')
            [void]$sb.Append((ConvertTo-JsonList -Values (Get-VolumeWindow -Ring $h.Iops -Last $h.Last -Slot $Slot))).Append('],[')
            [void]$sb.Append((ConvertTo-JsonList -Values (Get-VolumeWindow -Ring $h.Throughput -Last $h.Last -Slot $Slot))).Append('],[')
            [void]$sb.Append((ConvertTo-JsonList -Values (Get-VolumeWindow -Ring $h.Latency -Last $h.Last -Slot $Slot))).Append(']]')
        }
        # Each array's last volume list too, so the Volumes view isn't empty after a restart.
        [void]$sb.Append('},"latest":{')
        $first = $true
        foreach ($array in $script:volumeLatest.Keys) {
            $entry = $script:volumeLatest[$array]
            if (-not $first) { [void]$sb.Append(',') }
            $first = $false
            [void]$sb.Append((ConvertTo-JsonValue -Value $array)).Append(':{"at":').Append($entry.At).Append(',"volumes":[')
            $firstVolume = $true
            foreach ($v in $entry.Volumes) {
                if (-not $firstVolume) { [void]$sb.Append(',') }
                $firstVolume = $false
                [void]$sb.Append('{')
                $firstField = $true
                foreach ($field in $VolumeFields) {
                    if (-not $firstField) { [void]$sb.Append(',') }
                    $firstField = $false
                    [void]$sb.Append('"').Append($field).Append('":').Append((ConvertTo-JsonValue -Value $v.$field))
                }
                [void]$sb.Append('}')
            }
            [void]$sb.Append(']}')
        }
        [void]$sb.Append('}}')
        $sb.ToString()
    }
}

# Saved slots become single samples again (count 1, IOPS as the latency weight), placed at their slot numbers.
if ($VolumePerfFile -and (Test-Path -LiteralPath $VolumePerfFile -PathType Leaf)) {
    try {
        $savedVolumes = Get-Content -LiteralPath $VolumePerfFile -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        $savedSlot = [long]$savedVolumes['slot']
        foreach ($key in $savedVolumes['volumes'].Keys) {
            $series = $savedVolumes['volumes'][$key]
            $h = New-VolumeHistory -Last $savedSlot
            for ($k = 0; $k -lt $VolumeSlots; $k++) {
                $i = [int](($savedSlot - $VolumeSlots + 1 + $k) % $VolumeSlots)
                $iops = $series[0][$k]; $tp = $series[1][$k]; $lat = $series[2][$k]
                if ($null -eq $iops) { continue }
                $h.Rounds[$i] = 1; $h.IopsSum[$i] = $iops; $h.Iops[$i] = $iops
                if ($null -ne $tp) { $h.ThroughputSum[$i] = $tp; $h.Throughput[$i] = $tp }
                if ($null -ne $lat -and $iops -gt 0) { $h.LatencySum[$i] = $lat * $iops; $h.LatencyWeight[$i] = $iops; $h.Latency[$i] = $lat }
            }
            $volumeHist[$key] = $h
        }
        # Last volume lists (files from before this was saved have none). Shown with their read time, so the page
        # marks them stale until the first round after startup replaces them.
        $savedLatest = $savedVolumes['latest']
        if ($savedLatest -is [System.Collections.IDictionary]) {
            foreach ($array in $savedLatest.Keys) {
                if (@($inventory.Name) -notcontains $array) { continue }
                $list = foreach ($saved in @($savedLatest[$array]['volumes'])) {
                    $props = [ordered]@{}
                    foreach ($field in $VolumeFields) { $props[$field] = $saved[$field] }
                    [pscustomobject]$props
                }
                $volumeLatest[$array] = [pscustomobject]@{ At = [long]$savedLatest[$array]['at']; Volumes = @($list) }
            }
        }
        Write-DashboardLog -Message "Loaded volume history from $VolumePerfFile ($($volumeHist.Count) volumes, last lists for $($volumeLatest.Count) arrays)."
    }
    catch {
        Write-DashboardLog -Level Warning -Message "Ignoring unreadable volume history $VolumePerfFile : $($_.Exception.Message)"
    }
}

# /api/volumes: every volume's latest figures plus its 24-hour series, built once per round and cached. A failure
# is logged here and rethrown, so the request answers with a 500.
function Get-VolumesJson {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    # Built again when the volumes or their protection (judged on detail rounds) change. Protection that can't be
    # judged leaves the volumes without it rather than failing the list.
    try { $protectionOf = Get-VolumeProtection; $protectionVersion = $script:fleetProtection.Value.version }
    catch {
        Write-DashboardLog -Level Warning -Message "Volume protection failed: $($_.Exception.Message) (at $(Get-ErrorLocation -ErrorRecord $_))"
        $protectionOf = [System.Collections.Generic.Dictionary[string, object]]::new(); $protectionVersion = 'none'
    }
    $version = '{0}/{1}' -f $script:volumeVersion, $protectionVersion
    if ($script:volumeJson.Version -eq $version -and $null -ne $script:volumeJson.Body) { return $script:volumeJson.Body }
    $now  = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $slot = [long][math]::Floor($now / $VolumeSlotSeconds)
    $usedSlot = [long][math]::Floor($now / $VolumeUsedSlotSeconds)
    $thread  = [System.Threading.Thread]::CurrentThread
    $culture = $thread.CurrentCulture
    try {
        $thread.CurrentCulture = [cultureinfo]::InvariantCulture
        $sb = [System.Text.StringBuilder]::new()
        [void]$sb.Append('{"version":').Append($script:volumeVersion).Append(',"slot":').Append($slot)
        [void]$sb.Append(',"slotSeconds":').Append($VolumeSlotSeconds)
        [void]$sb.Append(',"usedSlot":').Append($usedSlot).Append(',"usedSlotSeconds":').Append($VolumeUsedSlotSeconds).Append(',"usedUnit":1048576,"volumes":[')
        $first = $true
        foreach ($array in $script:volumeLatest.Keys) {
            $entry = $script:volumeLatest[$array]
            foreach ($v in $entry.Volumes) {
                if (-not $first) { [void]$sb.Append(',') }
                $first = $false
                [void]$sb.Append('{"a":').Append((ConvertTo-JsonValue $array)).Append(',"n":').Append((ConvertTo-JsonValue $v.Name))
                [void]$sb.Append(',"pool":').Append((ConvertTo-JsonValue $v.Pool)).Append(',"folder":').Append((ConvertTo-JsonValue $v.Folder))
                [void]$sb.Append(',"pp":').Append((ConvertTo-JsonValue $v.Policy)).Append(',"on":').Append((ConvertTo-JsonValue $v.Online))
                [void]$sb.Append(',"size":').Append((ConvertTo-JsonValue $v.SizeBytes)).Append(',"used":').Append((ConvertTo-JsonValue $v.UsedBytes))
                [void]$sb.Append(',"wr":').Append((ConvertTo-JsonValue $(if ($v.PSObject.Properties['WrittenBytes']) { $v.WrittenBytes } else { $null })))
                [void]$sb.Append(',"snap":').Append((ConvertTo-JsonValue $v.SnapBytes)).Append(',"snaps":').Append((ConvertTo-JsonValue $v.Snaps))
                [void]$sb.Append(',"conns":').Append((ConvertTo-JsonValue $v.Connections))
                [void]$sb.Append(',"enc":').Append((ConvertTo-JsonValue $v.Encryption)).Append(',"sn":').Append((ConvertTo-JsonValue $v.Serial))
                [void]$sb.Append(',"vc":').Append((ConvertTo-JsonValue $v.Collection)).Append(',"rr":').Append((ConvertTo-JsonValue $v.ReplicationRole))
                [void]$sb.Append(',"rp":').Append((ConvertTo-JsonValue $v.ReplicationPartner)).Append(',"desc":').Append((ConvertTo-JsonValue $v.Description))
                [void]$sb.Append(',"tgt":').Append((ConvertTo-JsonValue $v.Target)).Append(',"cmp":').Append((ConvertTo-JsonValue $v.Compression))
                [void]$sb.Append(',"dd":').Append((ConvertTo-JsonValue $v.Dedupe)).Append(',"lim":').Append((ConvertTo-JsonValue $v.LimitPercent))
                [void]$sb.Append(',"ri":').Append((ConvertTo-JsonValue $v.ReadIops)).Append(',"wi":').Append((ConvertTo-JsonValue $v.WriteIops))
                [void]$sb.Append(',"rt":').Append((ConvertTo-JsonValue $v.ReadThroughput)).Append(',"wt":').Append((ConvertTo-JsonValue $v.WriteThroughput))
                [void]$sb.Append(',"rl":').Append((ConvertTo-JsonValue $v.ReadLatency)).Append(',"wl":').Append((ConvertTo-JsonValue $v.WriteLatency))
                [void]$sb.Append(',"at":').Append($entry.At)
                # Protection: lag in seconds and level, for lag:>6h and protection:warning; null when not judged.
                $prot = $null
                [void]$protectionOf.TryGetValue((Get-VolumeKey -Array $array -Name $v.Name), [ref]$prot)
                if ($null -ne $prot) { [void]$sb.Append(',"lag":').Append((ConvertTo-JsonValue $prot.Lag)).Append(',"pl":').Append((ConvertTo-JsonValue $prot.Level)) }
                else { [void]$sb.Append(',"lag":null,"pl":null') }
                $u = $null
                if ($script:volumeUsed.TryGetValue((Get-VolumeKey -Array $array -Name $v.Name), [ref]$u)) {
                    [void]$sb.Append(',"u":[').Append((ConvertTo-JsonList -Values (Get-VolumeUsedWindow -History $u -Slot $usedSlot -Mebibytes))).Append(']')
                }
                $h = $null
                if ($script:volumeHist.TryGetValue((Get-VolumeKey -Array $array -Name $v.Name), [ref]$h)) {
                    [void]$sb.Append(',"s":[[').Append((ConvertTo-JsonList -Values (Get-VolumeWindow -Ring $h.Iops -Last $h.Last -Slot $slot)))
                    [void]$sb.Append('],[').Append((ConvertTo-JsonList -Values (Get-VolumeWindow -Ring $h.Throughput -Last $h.Last -Slot $slot)))
                    [void]$sb.Append('],[').Append((ConvertTo-JsonList -Values (Get-VolumeWindow -Ring $h.Latency -Last $h.Last -Slot $slot))).Append(']]')
                }
                [void]$sb.Append('}')
            }
        }
        [void]$sb.Append(']}')
        $script:volumeJson = @{ Version = $version; Body = $sb.ToString() }
        $script:volumeJson.Body
    }
    catch {
        Write-DashboardLog -Level Warning -Message "Volume list failed: $($_.Exception.Message) (at $(Get-ErrorLocation -ErrorRecord $_))"
        throw
    }
    finally {
        $thread.CurrentCulture = $culture
    }
}

if ($VolumeUsedFile -and (Test-Path -LiteralPath $VolumeUsedFile -PathType Leaf)) {
    try {
        $savedUsed = Get-Content -LiteralPath $VolumeUsedFile -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        # A file from another slot length (12-hour slots in bytes, or hourly) can't be mapped onto these: start again.
        if ($savedUsed['slotSeconds'] -ne $VolumeUsedSlotSeconds -or $savedUsed['unit'] -ne 'MiB') { throw 'it was written with a different slot length' }
        $savedSlot = [long]$savedUsed['slot']
        foreach ($key in $savedUsed['volumes'].Keys) {
            $series = @($savedUsed['volumes'][$key])
            $h = [pscustomobject]@{ Last = $savedSlot; Ring = [double[]]$nanRingUsed.Clone() }
            # The saved window ends at its slot; a window of another length keeps its newest slots.
            for ($k = 0; $k -lt [math]::Min($series.Count, $VolumeUsedSlots); $k++) {
                $value = $series[$series.Count - 1 - $k]
                if ($null -ne $value) { $h.Ring[[int](($savedSlot - $k) % $VolumeUsedSlots)] = [double]$value * 1MB }
            }
            $volumeUsed[$key] = $h
        }
        Write-DashboardLog -Message "Loaded volume used-space history from $VolumeUsedFile ($($volumeUsed.Count) volumes)."
    }
    catch {
        $volumeUsed.Clear()
        Write-DashboardLog -Level Warning -Message "Ignoring unreadable volume used-space history $VolumeUsedFile : $($_.Exception.Message)"
    }
}

# ----- Volume detail history -------------------------------------------------------------------------------
# For a volume's expanded details: read and write IOPS, throughput and latency, so its charts can show read,
# write and total lines over 24 hours, 7 days or 30 days like an array's. Two rings per volume, both filled every
# round:
#   short: 15-minute slots for 7 days (672 slots), for the 24-hour and 7-day charts.
#   long:  1-hour slots for -PerfHistoryDays (720 slots for 30 days), for the 30-day chart. Where the short ring
#          still covers a point, the 30-day chart uses it instead, so after an upgrade from a dashboard that had
#          only the short ring the 30-day chart still shows the week already collected.
# Each slot keeps sums ([float], to halve the memory): the number of rounds, read and write IOPS and throughput,
# and read and write latency times their IOPS (so averages weight latency by IOPS). A ring is indexed by slot mod
# its length. About 30 MB per ring for 1,600 volumes. Saved as binary (one block copy per ring, not a number at a
# time) once per 15-minute slot and when the dashboard stops.

$VolumeDetailRings  = @(
    [pscustomobject]@{ Seconds = 900; Slots = 672 }
    [pscustomobject]@{ Seconds = 3600; Slots = $PerfHistoryDays * 24 }
)
$VolumeDetailFields = 7     # rounds, read IOPS, write IOPS, read and write throughput, read and write latency x IOPS
$volumeDetail       = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
$volumeDetailSaved  = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$VolumeDetailMagic  = 'HPEVOLHIST2'
$VolumeDetailMagic1 = 'HPEVOLHIST1'    # the short ring only (before 30-day history); still read

# An empty ring whose current slot is the one before -Slot.
function New-VolumeDetailRing {
    param([pscustomobject]$Definition, [long]$Slot)
    [pscustomobject]@{ Last = $Slot - 1; Data = [float[]]::new($VolumeDetailFields * $Definition.Slots) }
}

function Update-VolumeDetailHistory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable]$Lists,
        [Parameter(Mandatory)] [long]$Now
    )

    $ringCount = $VolumeDetailRings.Count
    $slots     = [long[]]::new($ringCount)
    for ($r = 0; $r -lt $ringCount; $r++) { $slots[$r] = [long][math]::Floor($Now / $VolumeDetailRings[$r].Seconds) }
    foreach ($array in $Lists.Keys) {
        foreach ($v in $Lists[$array]) {
            if ($null -eq $v.ReadIops) { continue }
            $key = Get-VolumeKey -Array $array -Name $v.Name
            $h = $null
            if (-not $script:volumeDetail.TryGetValue($key, [ref]$h)) {
                $h = [pscustomobject]@{ Rings = @(for ($r = 0; $r -lt $ringCount; $r++) { New-VolumeDetailRing -Definition $VolumeDetailRings[$r] -Slot $slots[$r] }) }
                $script:volumeDetail[$key] = $h
            }
            $ri = [double]$v.ReadIops
            $wi = [double]$v.WriteIops
            for ($r = 0; $r -lt $ringCount; $r++) {
                $ring   = $h.Rings[$r]
                $slot   = $slots[$r]
                $stride = $VolumeDetailRings[$r].Slots
                # Clear the slots since the volume was last seen (at most the whole ring), then make $slot current.
                if ($slot - $ring.Last -ge $stride) {
                    # Away longer than the ring: start it again rather than clearing it number by number.
                    $ring.Data = [float[]]::new($VolumeDetailFields * $stride)
                    $ring.Last = $slot
                }
                elseif ($ring.Last -lt $slot) {
                    for ($s = $ring.Last + 1; $s -le $slot; $s++) {
                        $i = [int]($s % $stride)
                        for ($f = 0; $f -lt $VolumeDetailFields; $f++) { $ring.Data[$f * $stride + $i] = 0 }
                    }
                    $ring.Last = $slot
                }
                $d   = $ring.Data
                $idx = [int]($slot % $stride)
                $d[$idx] += 1
                $d[$stride + $idx] += $ri
                $d[2 * $stride + $idx] += $wi
                $d[3 * $stride + $idx] += [double]$v.ReadThroughput
                $d[4 * $stride + $idx] += [double]$v.WriteThroughput
                if ($null -ne $v.ReadLatency) { $d[5 * $stride + $idx] += [double]$v.ReadLatency * $ri }
                if ($null -ne $v.WriteLatency) { $d[6 * $stride + $idx] += [double]$v.WriteLatency * $wi }
            }
        }
    }
    # A volume not seen for as long as the longest ring holds is dropped.
    $long = $ringCount - 1
    foreach ($key in @($script:volumeDetail.Keys)) {
        if ($script:volumeDetail[$key].Rings[$long].Last -le $slots[$long] - $VolumeDetailRings[$long].Slots) { [void]$script:volumeDetail.Remove($key) }
    }
    # Saved once per 15-minute slot (on the first round of a new one), so a restart that skips the shutdown save
    # (stopping the scheduled task ends the process) loses at most the slot in progress.
    if ([long][math]::Floor($script:volumeDetailSaved / $VolumeDetailRings[0].Seconds) -lt $slots[0]) { Save-VolumeDetailHistory }
}

# One volume's chart data as JSON, in the same shape as an array's /api/perfseries: points of
# [time, read IOPS, write IOPS, read throughput, write throughput, read latency, write latency], 15-minute points
# for 24 hours, 30-minute points for 7 days and 2-hour points for 30 days. $null when the volume has no history.
function Get-VolumeSeriesJson {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string]$Key,
        [ValidateSet(24, 168, 720)] [int]$Hours
    )

    $h = $null
    if (-not $script:volumeDetail.TryGetValue($Key, [ref]$h)) { return $null }
    $now      = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $step     = switch ($Hours) { 24 { 900 } 168 { 1800 } default { 7200 } }    # seconds per point
    $short    = $VolumeDetailRings[0]
    $shortOld = ($h.Rings[0].Last - $short.Slots + 1) * $short.Seconds    # where the short ring's data starts
    $lat      = { param($sum, $w) if ($w -gt 0) { [math]::Round($sum / $w, 1) } else { $null } }
    $points   = [System.Collections.Generic.List[object]]::new()
    # Points start on a step boundary, so 7-day points are whole half hours and 30-day points whole 2 hours.
    $last  = [long][math]::Floor($now / $step)
    $first = [long][math]::Floor(($now - $Hours * 3600) / $step) + 1
    for ($p = $first; $p -le $last; $p++) {
        $from = $p * $step
        # The short ring where it covers the whole point, else the long ring.
        $r    = if ($from -ge $shortOld -or $Hours -ne 720) { 0 } else { $VolumeDetailRings.Count - 1 }
        $def  = $VolumeDetailRings[$r]
        $ring = $h.Rings[$r]
        $d    = $ring.Data
        $stride = $def.Slots
        $n = 0.0; $ri = 0.0; $wi = 0.0; $rt = 0.0; $wt = 0.0; $rl = 0.0; $wl = 0.0
        for ($s = [long][math]::Floor($from / $def.Seconds); $s * $def.Seconds -lt $from + $step; $s++) {
            # Only slots the ring still holds for this volume: none after it was last seen, none overwritten.
            if ($s -gt $ring.Last -or $s -le $ring.Last - $stride) { continue }
            $i = [int]($s % $stride)
            if ($d[$i] -le 0) { continue }
            $n += $d[$i]; $ri += $d[$stride + $i]; $wi += $d[2 * $stride + $i]
            $rt += $d[3 * $stride + $i]; $wt += $d[4 * $stride + $i]
            $rl += $d[5 * $stride + $i]; $wl += $d[6 * $stride + $i]
        }
        if ($n -eq 0) { continue }
        # Placed mid-point; the point in progress is placed at now, not in the future.
        $points.Add(@([math]::Min([long]($from + $step / 2), $now),
                [math]::Round($ri / $n, 1), [math]::Round($wi / $n, 1), [math]::Round($rt / $n), [math]::Round($wt / $n),
                (& $lat $rl $ri), (& $lat $wl $wi)))
    }
    [ordered]@{
        name = $Key; hours = $Hours; start = $now - $Hours * 3600; end = $now
        interval = $step; spikeFactor = $SpikeFactor
        points = $points; normals = @{}; flags = @{}
    } | ConvertTo-Json -Depth 4 -Compress
}

function Save-VolumeDetailHistory {
    [CmdletBinding()]
    param()

    $script:volumeDetailSaved = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if (-not $VolumeHistoryFile) { return }
    $null = Save-FileAtomic -Path $VolumeHistoryFile -Description 'volume detail history' -Stream {
        param($File)
        $writer = [System.IO.BinaryWriter]::new($File, [System.Text.Encoding]::UTF8, $true)
        try {
            $writer.Write([string]$VolumeDetailMagic)
            $writer.Write([int]$VolumeDetailFields)
            $writer.Write([int]$VolumeDetailRings.Count)
            foreach ($def in $VolumeDetailRings) { $writer.Write([int]$def.Seconds); $writer.Write([int]$def.Slots) }
            $writer.Write([int]$script:volumeDetail.Count)
            $buffers = @(foreach ($def in $VolumeDetailRings) { , [byte[]]::new($VolumeDetailFields * $def.Slots * 4) })
            foreach ($key in $script:volumeDetail.Keys) {
                $h = $script:volumeDetail[$key]
                $writer.Write([string]$key)
                for ($r = 0; $r -lt $VolumeDetailRings.Count; $r++) {
                    $writer.Write([long]$h.Rings[$r].Last)
                    [System.Buffer]::BlockCopy($h.Rings[$r].Data, 0, $buffers[$r], 0, $buffers[$r].Length)
                    $writer.Write($buffers[$r])
                }
            }
        }
        finally {
            $writer.Dispose()
        }
    }
}

# Loading: a ring saved with the layout in use now is kept; one saved with a different layout (another
# -PerfHistoryDays) starts empty. A file from before the long ring (HPEVOLHIST1) gives the short ring.
if ($VolumeHistoryFile -and (Test-Path -LiteralPath $VolumeHistoryFile -PathType Leaf)) {
    try {
        $stream = [System.IO.File]::OpenRead($VolumeHistoryFile)
        $reader = [System.IO.BinaryReader]::new($stream)
        $resetRings = [System.Collections.Generic.List[string]]::new()
        try {
            $magic = $reader.ReadString()
            if ($magic -eq $VolumeDetailMagic1) {
                $savedRings = @([pscustomobject]@{ Seconds = $reader.ReadInt32(); Slots = $reader.ReadInt32() })
                if ($reader.ReadInt32() -ne $VolumeDetailFields) { throw 'it was written with a different layout' }
            }
            elseif ($magic -eq $VolumeDetailMagic) {
                if ($reader.ReadInt32() -ne $VolumeDetailFields) { throw 'it was written with a different layout' }
                $savedRings = @(for ($r = $reader.ReadInt32(); $r -gt 0; $r--) { [pscustomobject]@{ Seconds = $reader.ReadInt32(); Slots = $reader.ReadInt32() } })
            }
            else { throw 'it was written with a different layout' }
            # Which ring now each saved ring fills ($null: read past and dropped).
            $target = @(foreach ($saved in $savedRings) {
                    $match = $null
                    for ($r = 0; $r -lt $VolumeDetailRings.Count; $r++) {
                        if ($VolumeDetailRings[$r].Seconds -eq $saved.Seconds -and $VolumeDetailRings[$r].Slots -eq $saved.Slots) { $match = $r }
                    }
                    if ($null -eq $match) { $resetRings.Add(('{0}-minute x {1}' -f ($saved.Seconds / 60), $saved.Slots)) }
                    $match
                })
            $volumeCount = $reader.ReadInt32()
            $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            for ($n = 0; $n -lt $volumeCount; $n++) {
                $key   = $reader.ReadString()
                $rings = @(for ($r = 0; $r -lt $VolumeDetailRings.Count; $r++) {
                        New-VolumeDetailRing -Definition $VolumeDetailRings[$r] -Slot ([long][math]::Floor($now / $VolumeDetailRings[$r].Seconds))
                    })
                for ($k = 0; $k -lt $savedRings.Count; $k++) {
                    $last   = $reader.ReadInt64()
                    $length = $VolumeDetailFields * $savedRings[$k].Slots * 4
                    $bytes  = $reader.ReadBytes($length)
                    if ($bytes.Length -ne $length) { throw 'it ends early' }
                    if ($null -eq $target[$k]) { continue }
                    $rings[$target[$k]].Last = $last
                    [System.Buffer]::BlockCopy($bytes, 0, $rings[$target[$k]].Data, 0, $length)
                }
                $volumeDetail[$key] = [pscustomobject]@{ Rings = $rings }
            }
        }
        finally {
            $reader.Dispose()
            $stream.Dispose()
        }
        Write-DashboardLog -Message "Loaded volume detail history from $VolumeHistoryFile ($($volumeDetail.Count) volumes)."
        if ($resetRings.Count) { Write-DashboardLog -Message "Volume detail history: the saved $($resetRings -join ', ') slots don't match the current layout; that part starts again." }
    }
    catch {
        $volumeDetail.Clear()
        Write-DashboardLog -Level Warning -Message "Ignoring volume detail history $VolumeHistoryFile : $($_.Exception.Message)"
    }
}
