# Silences: time-limited, reasoned instructions not to email about one subject (for now, one volume collection's
# protection). A silence stops email only: the problem still shows in the panel, counts and summaries.
# Dot-sourced by Start-HPEStorageDashboard.ps1 into its script scope: it uses that script's parameters
# and shares its $script: state, so files load in the order listed there.
#
# Each silence is { array; kind; subject; reason; until; set } (until and set in Unix seconds), keyed by
# Get-SilenceKey and kept in -SilenceFile so a restart doesn't re-alert silenced problems. One stays here, and holds
# (no email, still shown), past its until until the collection's next judgement ends it (Update-ProtectionEvent).

$silences = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
$SilenceMaxDays     = 90
$SilenceDefaultDays = 30

# A silence's key in $silences and the silence file: array, kind and subject.
function Get-SilenceKey {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string]$Array,
        [Parameter(Mandatory)] [string]$Kind,
        [Parameter(Mandatory)] [string]$Subject
    )
    '{0}|{1}|{2}' -f $Array, $Kind, $Subject
}

# A subject's silence, expired or not; $null when it has none.
function Get-Silence {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Array,
        [Parameter(Mandatory)] [string]$Kind,
        [Parameter(Mandatory)] [string]$Subject
    )
    $found = $null
    if ($script:silences.TryGetValue((Get-SilenceKey -Array $Array -Kind $Kind -Subject $Subject), [ref]$found)) { $found }
}

# A version of the silences, the same in every process: it changes when one is set or ends.
function Get-SilenceVersion {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    $held = @($script:silences.Values |
        ForEach-Object -Process { '{0}|{1}|{2}|{3}|{4}' -f $_.array, $_.kind, $_.subject, $_.until, $_.reason } | Sort-Object)
    if (-not $held.Count) { return '' }
    [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($held -join "`n")), 0, 4).ToLowerInvariant()
}

# When a silence asked for runs until, in Unix seconds: the end of the day given (yyyy-MM-dd, this server's time), or
# of the day $SilenceDefaultDays from now when none is given. Throws an ArgumentException for one that isn't such a
# date, is before today, or is more than $SilenceMaxDays days ahead.
function ConvertTo-SilenceUntil {
    [CmdletBinding()]
    [OutputType([long])]
    param([AllowNull()] [AllowEmptyString()] [string]$Until)

    $now = [DateTimeOffset]::Now
    if (-not $Until) { return [DateTimeOffset]::new($now.Date.AddDays($script:SilenceDefaultDays + 1).AddSeconds(-1)).ToUnixTimeSeconds() }
    $day = [datetime]::MinValue
    if (-not [datetime]::TryParseExact($Until, 'yyyy-MM-dd', [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$day)) {
        throw [System.ArgumentException]::new("Until '$Until' is not a date (yyyy-MM-dd).")
    }
    if ($day.Date -lt $now.Date) { throw [System.ArgumentException]::new("Until $Until is in the past.") }
    if ($day.Date -gt $now.Date.AddDays($script:SilenceMaxDays)) { throw [System.ArgumentException]::new("Until $Until is more than $script:SilenceMaxDays days ahead.") }
    [DateTimeOffset]::new($day.Date.AddDays(1).AddSeconds(-1)).ToUnixTimeSeconds()
}

# The dates the Silence dialog offers, this server's (yyyy-MM-dd): today (the earliest), the default and the latest.
function Get-SilenceDateRange {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param()
    $today = (Get-Date).Date
    [ordered]@{
        today   = $today.ToString('yyyy-MM-dd')
        default = $today.AddDays($script:SilenceDefaultDays).ToString('yyyy-MM-dd')
        max     = $today.AddDays($script:SilenceMaxDays).ToString('yyyy-MM-dd')
    }
}

# Silences one volume collection's protection alerts with a reason, until a date (ConvertTo-SilenceUntil), replacing
# any silence it had, and records it in the event timeline. Throws an ArgumentException for a request it refuses: no
# reason, a bad until, or a collection the fleet's protection doesn't list. Returns the silence.
function Set-Silence {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Array,
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Subject,
        [AllowNull()] [AllowEmptyString()] [string]$Reason,
        [AllowNull()] [AllowEmptyString()] [string]$Until
    )

    $Reason = ([string]$Reason).Trim()
    if (-not $Reason) { throw [System.ArgumentException]::new('A silence needs a reason.') }
    if ($Reason.Length -gt 200) { throw [System.ArgumentException]::new('The reason is longer than 200 characters.') }
    $untilAt = ConvertTo-SilenceUntil -Until $Until
    $judged = @((Get-FleetProtection).collections | Where-Object -FilterScript { $_.array -eq $Array -and $_.name -eq $Subject })
    if (-not $judged.Count) { throw [System.ArgumentException]::new("Unknown volume collection: $Subject on $Array.") }
    $Array = [string]$judged[0].array
    $Subject = [string]$judged[0].name

    $silence = [pscustomobject]@{
        array = $Array; kind = 'protection'; subject = $Subject; reason = $Reason
        until = $untilAt; set = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    }
    if (-not $PSCmdlet.ShouldProcess("$Subject on $Array", 'Silence protection alerts')) { return }
    $script:silences[(Get-SilenceKey -Array $Array -Kind 'protection' -Subject $Subject)] = $silence
    Save-Silence
    Add-DashboardEvent -Array $Array -Kind protection -Level info -Subject $Subject `
        -Text ('{0}: silenced until {1} ({2})' -f $Subject, [DateTimeOffset]::FromUnixTimeSeconds($untilAt).LocalDateTime.ToString('yyyy-MM-dd'), $Reason)
    $silence
}

# Ends a volume collection's silence. -Why says why, in the event timeline ('by hand', 'expired', 'recovered', 'gone':
# the collection is no longer there), unless -NoRecord (another event already says so). Returns whether it had one.
function Remove-Silence {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [string]$Array,
        [Parameter(Mandatory)] [string]$Subject,
        [ValidateSet('by hand', 'expired', 'recovered', 'gone')] [string]$Why = 'by hand',
        [switch]$NoRecord
    )

    $key = Get-SilenceKey -Array $Array -Kind 'protection' -Subject $Subject
    if (-not $script:silences.ContainsKey($key)) { return $false }
    if (-not $PSCmdlet.ShouldProcess("$Subject on $Array", 'Remove the silence')) { return $false }
    $silence = $script:silences[$key]
    [void]$script:silences.Remove($key)
    Save-Silence
    if (-not $NoRecord) {
        Add-DashboardEvent -Array $silence.array -Kind protection -Level info -Subject $silence.subject -NoNotify `
            -Text $(switch ($Why) {
                'by hand' { '{0}: silence removed' -f $silence.subject }
                'expired' { '{0}: silence expired' -f $silence.subject }
                'recovered' { '{0}: silence ended, back on time' -f $silence.subject }
                'gone' { '{0}: silence ended, the volume collection is gone' -f $silence.subject }
            })
    }
    $true
}

# Writes the silences to -SilenceFile (nothing without one).
function Save-Silence {
    [CmdletBinding()]
    param()
    if (-not $SilenceFile) { return }
    $null = Save-FileAtomic -Path $SilenceFile -Description 'silence file' -Text {
        [ordered]@{ version = 1; silences = @($script:silences.Values) } | ConvertTo-Json -Depth 3 -Compress
    }
}

# The silences kept from before a restart.
if ($SilenceFile -and (Test-Path -LiteralPath $SilenceFile -PathType Leaf)) {
    try {
        $savedSilences = Get-Content -LiteralPath $SilenceFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        # One missing a field it needs (hand-edited) is left out.
        foreach ($saved in @(Get-FieldValue -Object $savedSilences -Name 'silences')) {
            $field = @{}
            foreach ($name in 'array', 'kind', 'subject', 'reason', 'until', 'set') { $field[$name] = Get-FieldValue -Object $saved -Name $name }
            if ($null -eq $saved -or -not $field.array -or $field.kind -ne 'protection' -or -not $field.subject -or -not $field.reason -or $null -eq $field.until) { continue }
            $kept = [pscustomobject]@{
                array = [string]$field.array; kind = 'protection'; subject = [string]$field.subject
                reason = [string]$field.reason; until = [long]$field.until; set = [long]$field.set
            }
            $silences[(Get-SilenceKey -Array $kept.array -Kind $kept.kind -Subject $kept.subject)] = $kept
        }
        Write-DashboardLog -Message "Loaded $($silences.Count) silences from $SilenceFile."
    }
    catch {
        Write-DashboardLog -Level Warning -Message "Ignoring unreadable silence file $SilenceFile : $($_.Exception.Message)"
    }
}
