# Small helpers the other files share: reading a field that may be missing, and writing a file safely.
# Dot-sourced by Start-HPEStorageDashboard.ps1 into its script scope: it uses that script's parameters
# and shares its $script: state, so files load in the order listed there.

# A field of a row, entry or problem, or $null when it has none, without tripping StrictMode. Works on
# collected data (ordered dictionaries) and on data loaded from a file (objects), which may be from an older
# version and lack newer fields.
function Get-FieldValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        [object]$Object,

        [Parameter(Mandatory)]
        [string]$Name
    )

    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $null
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { $property.Value } else { $null }
}

# A volume's key across the fleet, in protection, the history and detail stores and detail stores, the saved files and /api/volumeseries: "<array>|<volume>"
# (volume names are unique within an array, not across arrays). The page builds the same key (volumeKey in
# volumedetail.js).
function Get-VolumeKey {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Array,
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Name
    )

    "$Array|$Name"
}

# Whether a volume (from a volume list, or as protection keeps it) is a downstream replica: a copy replicated to
# this array, protected through its source volume on the upstream array.
function Test-ReplicaVolume {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] [AllowNull()] [object]$Volume)
    [string](Get-FieldValue -Object $Volume -Name 'ReplicationRole') -match 'downstream'
}

# Whether a volume is one protection is judged on (see Unprotected volume in GLOSSARY.md): online (or not known to
# be offline) and not a downstream replica.
function Test-OnlineNonReplicaVolume {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] [AllowNull()] [object]$Volume)
    $null -ne $Volume -and $false -ne (Get-FieldValue -Object $Volume -Name 'Online') -and -not (Test-ReplicaVolume -Volume $Volume)
}

# A duration as the page writes it (format.js durationText): 45m, 3h 20m, 14h, 2d 6h.
function Format-DurationText {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [double]$Seconds)
    $minutes = [long][math]::Floor($Seconds / 60 + 0.5)
    if ($minutes -lt 60) { return "${minutes}m" }
    $hours = [math]::Floor($minutes / 60)
    $rest  = $minutes % 60
    if ($hours -lt 10) { return $(if ($rest) { "${hours}h ${rest}m" } else { "${hours}h" }) }
    if ($hours -lt 48) { return '{0}h' -f [math]::Floor($minutes / 60 + 0.5) }
    $days = [math]::Floor($hours / 24)
    $dayHours = $hours % 24
    if ($dayHours) { "${days}d ${dayHours}h" } else { "${days}d" }
}

# Writes -Path through a temp file that is then swapped in, so a process killed mid-write never leaves a
# half-written file behind. -Text returns the content (written as UTF-8); -Stream writes to the open temp
# file itself (for binary files). Either runs with the invariant culture, so numbers always get a decimal
# point whatever the server's regional settings. A failure is logged as "Could not write <Description>" and
# returns $false.
# The script blocks run in this function's scope: they see the caller's variables, except $Path,
# $Description, $Text and $Stream, which are this function's.
function Save-FileAtomic {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$Description,

        [Parameter(Mandatory, ParameterSetName = 'Text')]
        [scriptblock]$Text,

        [Parameter(Mandatory, ParameterSetName = 'Stream')]
        [scriptblock]$Stream
    )

    $tempPath    = "$Path.tmp"
    $thread      = [System.Threading.Thread]::CurrentThread
    $userCulture = $thread.CurrentCulture
    try {
        $thread.CurrentCulture = [cultureinfo]::InvariantCulture
        if ($PSCmdlet.ParameterSetName -eq 'Text') {
            [System.IO.File]::WriteAllText($tempPath, [string](& $Text), [System.Text.UTF8Encoding]::new($false))
        }
        else {
            $tempStream = [System.IO.File]::Create($tempPath)
            try { & $Stream $tempStream } finally { $tempStream.Dispose() }
        }
        [System.IO.File]::Move($tempPath, $Path, $true)
        $true
    }
    catch {
        Write-DashboardLog -Level Warning -Message "Could not write $Description $Path : $($_.Exception.Message)"
        $false
    }
    finally {
        $thread.CurrentCulture = $userCulture
    }
}
