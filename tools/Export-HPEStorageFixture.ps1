#Requires -Version 7.1
#Requires -Modules HPEStorage

<#
.SYNOPSIS
Captures sample responses from live arrays, scrubbed, as test fixtures for the dashboard.

.DESCRIPTION
Logs in to each array through Connect-HPEGroup.ps1, exactly as the dashboard does, and saves what the dashboard
reads: the group, member arrays, alarms, and the controllers, shelves, disks, volumes, volume collections,
performance policies and events pages. It only
ever sends GET requests, so it changes nothing on the array.

Everything is scrubbed in memory before it is written, so no real names reach the disk:

  * Text is replaced unless it is known to be harmless. A string is kept only when its field is a state, status,
    type, model, version or similar, or when the value is a plain word such as true, online or a number.
    Everything else (names, serial numbers, descriptions, servers, contacts, ...) becomes a stand-in such as
    vol-3 or SN-2. The same real value always gets the same stand-in, across files and arrays, so volumes,
    pools and arrays still line up.
  * Event and alarm messages are kept, with every name found above, and anything shaped like an IP address,
    host name, email address, DOMAIN\user login, IQN, WWN or MAC address, replaced inside them.
  * The arrays' internal ids (42 hex digits) are replaced too: all but the leading object-type digits, which
    say only that an id belongs to a volume, a pool and so on. They carry a value unique to the group, which
    would otherwise tie the fixtures to your array.
  * Numbers, booleans and timestamps are kept as they are.

Each array gets a folder under -OutputPath, with manifest.json (what was captured, and what failed) and
review-kept-strings.txt (every distinct string that was kept as it was). Read that file and skim the events
files before committing: a name written only inside a message, such as a user who logged in, can't be
recognised. Pass such names to -AlsoReplace and run again.

.PARAMETER ArrayNameOrIPAddress
The arrays to capture, as you would name them to the dashboard.

.PARAMETER Credential
Credential for every array. Defaults to the global $cred variable; asks when there is none.

.PARAMETER ConnectScript
Path to Connect-HPEGroup.ps1. Defaults to the copy in $HOME\Scripts\HPEStorage, then shared\, then the PATH.

.PARAMETER MappingFile
Path to HPEArrayMap.psd1. Defaults to the copy in $HOME\Scripts\HPEStorage, then shared\.

.PARAMETER OutputPath
Folder the fixture folders are written to. Defaults to tests\fixtures.

.PARAMETER FixtureName
Stand-in names for the arrays, in the same order; also the folder names. Defaults to array1, array2, ...

.PARAMETER MaxPages
Most pages to fetch of each paged list (volumes, events, disks, ...). Defaults to 2, enough to test paging.

.PARAMETER MaxRows
Most rows to keep from any one list or page; the rest are dropped after scrubbing. 0 keeps them all. Defaults
to 100, which keeps every disk of most arrays and nearly every kind of event.

.PARAMETER MaxVolumeRows
The same limit for volumes, which are by far the largest rows (about a hundred fields each). Defaults to 20.

.PARAMETER CmdletSamples
How many volumes and events to also read through Get-NSVolume and Get-NSEvent (the dashboard's fallback
path). They take one request each. 0 skips them.

.PARAMETER AlsoReplace
Extra text to replace wherever it appears, for names that only occur inside messages.

.PARAMETER NoScrub
Writes the responses as they came. For comparing against the scrubbed output; never commit the result.

.PARAMETER Force
Overwrites an existing fixture folder.

.EXAMPLE
.\tools\Export-HPEStorageFixture.ps1 -ArrayNameOrIPAddress nimble01, alletra02

.EXAMPLE
.\tools\Export-HPEStorageFixture.ps1 -ArrayNameOrIPAddress nimble01 -AlsoReplace 'jsmith', 'CONTOSO' -Force
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [Alias('Group')]
    [string[]]$ArrayNameOrIPAddress,

    [pscredential]$Credential = (Get-Variable -Name cred -Scope Global -ValueOnly -ErrorAction Ignore),

    [string]$ConnectScript,

    [string]$MappingFile,

    [string]$OutputPath = (Join-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -ChildPath 'tests' -AdditionalChildPath 'fixtures'),

    [string[]]$FixtureName,

    [ValidateRange(1, 20)]
    [int]$MaxPages = 2,

    [ValidateRange(0, 5000)]
    [int]$MaxRows = 100,

    [ValidateRange(0, 5000)]
    [int]$MaxVolumeRows = 20,

    [ValidateRange(0, 50)]
    [int]$CmdletSamples = 5,

    [string[]]$AlsoReplace,

    [switch]$NoScrub,

    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$appRoot    = Split-Path -Path $PSScriptRoot -Parent
$sharedHome = Join-Path -Path $HOME -ChildPath 'Scripts' -AdditionalChildPath 'HPEStorage'
$sharedRepo = Join-Path -Path $appRoot -ChildPath 'shared'

function Resolve-SharedFile {
    param([string]$Given, [string]$Name, [switch]$SearchPath)
    if ($Given) { return (Resolve-Path -LiteralPath $Given).ProviderPath }
    foreach ($folder in $sharedHome, $sharedRepo) {
        $candidate = Join-Path -Path $folder -ChildPath $Name
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    if ($SearchPath) {
        $found = Get-Command -Name $Name -CommandType ExternalScript -ErrorAction Ignore | Select-Object -First 1
        if ($found) { return $found.Source }
    }
    throw "Could not find $Name in $sharedHome or $sharedRepo. Pass its path."
}

$ConnectScript = Resolve-SharedFile -Given $ConnectScript -Name 'Connect-HPEGroup.ps1' -SearchPath
$MappingFile   = Resolve-SharedFile -Given $MappingFile -Name 'HPEArrayMap.psd1'
if ($null -eq $Credential) { $Credential = Get-Credential -Message 'Array login' }

$fixtureNames = for ($i = 0; $i -lt $ArrayNameOrIPAddress.Count; $i++) {
    if ($FixtureName -and $i -lt $FixtureName.Count) { $FixtureName[$i] } else { 'array{0}' -f ($i + 1) }
}
$fixtureNames = @($fixtureNames)
foreach ($name in $fixtureNames) {
    $folder = Join-Path -Path $OutputPath -ChildPath $name
    if ((Test-Path -LiteralPath $folder) -and -not $Force) { throw "$folder already exists. Use -Force to overwrite it, or -FixtureName to pick another name." }
}

# ----- Capture ---------------------------------------------------------------------------------------------
# Responses are held in memory as JSON text until every array has been read, so one set of stand-ins covers
# them all.

$captures = [System.Collections.Generic.List[object]]::new()

function Get-Property {
    param($InputObject, [string]$Name)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) { return $InputObject[$Name] }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($property) { $property.Value }
}

function Add-Capture {
    param([string]$Fixture, [string]$File, [string]$Resource, [string]$Call, $Data, [string]$Failure)
    $json = if ($Failure) { $null } else { ConvertTo-Json -InputObject $Data -Depth 30 -Compress }
    $captures.Add([pscustomobject]@{ Fixture = $Fixture; File = $File; Resource = $Resource; Call = $Call; Json = $json; Failure = $Failure })
    $state = if ($Failure) { "FAILED: $Failure" } else { 'ok' }
    Write-Host ('  {0,-34} {1}' -f $File, $state)
}

# The cmdlets come back as one object or several; fixtures always hold a list.
function Save-Cmdlet {
    param([string]$Fixture, [string]$File, [string]$Resource, [string]$Call, [scriptblock]$Script)
    try {
        Add-Capture -Fixture $Fixture -File $File -Resource $Resource -Call $Call -Data @(& $Script)
    }
    catch {
        Add-Capture -Fixture $Fixture -File $File -Resource $Resource -Call $Call -Failure $_.Exception.Message
    }
}

# The toolkit's REST helper isn't exported, so it is called inside the toolkit's own module, in the session
# Connect-HPEGroup opened. This is how the dashboard reads these pages.
function Invoke-ArrayRest {
    param([string]$Resource, [hashtable]$Query)
    if (Get-Command -Name Invoke-NimbleStorageRestAPI -ErrorAction Ignore) {
        return Invoke-NimbleStorageRestAPI -ResourcePath "$Resource/detail" -Method GET -RequestParams $Query
    }
    $toolkit = (Get-Command -Name Get-NSGroup -ErrorAction Stop).Module
    & $toolkit {
        param($R, $Q)
        $ErrorActionPreference = 'Stop'
        Invoke-NimbleStorageRestAPI -ResourcePath "$R/detail" -Method GET -RequestParams $Q
    } $Resource $Query
}

# Saves up to -MaxPages pages, each with its data/startRow/endRow/totalRows wrapper, and returns the first.
function Save-RestPages {
    param([string]$Fixture, [string]$Label, [string]$Resource, [hashtable]$Query = @{}, [switch]$OmitFirstStartRow)
    $startRow = 0
    $first    = $null
    for ($page = 1; $page -le $MaxPages; $page++) {
        $pageQuery = $Query.Clone()
        # Controllers and shelves reject startRow outright, so the dashboard leaves it off the first page.
        if ($startRow -gt 0 -or -not $OmitFirstStartRow) { $pageQuery.startRow = $startRow }
        $file = 'rest-{0}-{1}.json' -f $Label, $startRow
        $call = '{0}/detail?{1}' -f $Resource, (($pageQuery.Keys | Sort-Object | ForEach-Object -Process { '{0}={1}' -f $_, (@($pageQuery[$_]) -join ',') }) -join '&')
        try {
            $response = Invoke-ArrayRest -Resource $Resource -Query $pageQuery
        }
        catch {
            Add-Capture -Fixture $Fixture -File $file -Resource $Resource -Call $call -Failure $_.Exception.Message
            break
        }
        Add-Capture -Fixture $Fixture -File $file -Resource $Resource -Call $call -Data $response
        if ($null -eq $first) { $first = $response }
        $rows   = @(Get-Property -InputObject $response -Name 'data').Count
        $endRow = (Get-Property -InputObject $response -Name 'endRow') -as [int]
        $total  = (Get-Property -InputObject $response -Name 'totalRows') -as [int]
        if (-not $endRow -or -not $total -or $endRow -ge $total -or $rows -eq 0) { break }
        $startRow = $endRow
    }
    $first
}

# The field lists the dashboard asks for (Collector.ps1).
$volumeFields = @('name', 'avg_stats_last_5mins', 'size', 'total_usage_bytes', 'snap_usage_uncompressed_bytes', 'num_snaps',
    'num_connections', 'perfpolicy_name', 'online', 'pool_name', 'folder_name', 'vol_usage_uncompressed_bytes',
    'encryption_cipher', 'serial_number', 'volcoll_name', 'replication_role', 'description', 'target_name', 'dedupe_enabled', 'limit')
$volcollFields = @('name', 'replication_partner')
$policyFields  = @('name', 'compress')

for ($i = 0; $i -lt $ArrayNameOrIPAddress.Count; $i++) {
    $target  = $ArrayNameOrIPAddress[$i].Trim()
    $fixture = $fixtureNames[$i]
    Write-Host "$target -> $fixture"
    try {
        & $ConnectScript -ArrayNameOrIPAddress $target -Credential $Credential -MappingFile $MappingFile *> $null
        # Connect-HPESAN can fail without throwing, so the login is judged by Get-NSGroup, as in the dashboard.
        $group = @(Get-NSGroup -ErrorAction Stop)
        if ($group.Count -eq 0) { throw 'Login did not produce a session (Get-NSGroup returned nothing).' }
    }
    catch {
        Add-Capture -Fixture $fixture -File 'group.json' -Resource 'group' -Call 'Get-NSGroup' -Failure "Could not log in: $($_.Exception.Message)"
        continue
    }

    try {
        Add-Capture -Fixture $fixture -File 'group.json' -Resource 'group' -Call 'Get-NSGroup' -Data $group
        Save-Cmdlet -Fixture $fixture -File 'arrays.json' -Resource 'arrays' -Call 'Get-NSArray' -Script { Get-NSArray -ErrorAction Stop }
        Save-Cmdlet -Fixture $fixture -File 'alarms.json' -Resource 'alarms' -Call 'Get-NSAlarm' -Script { Get-NSAlarm -ErrorAction Stop }
        Save-Cmdlet -Fixture $fixture -File 'software_versions.json' -Resource 'software_versions' -Call 'Get-NSSoftwareVersion' -Script { Get-NSSoftwareVersion -ErrorAction Stop }

        foreach ($resource in 'controllers', 'shelves', 'disks') {
            $null = Save-RestPages -Fixture $fixture -Label $resource -Resource $resource -OmitFirstStartRow
        }

        # Volumes: the short field list the dashboard asks for first, then every field (its fallback).
        $null       = Save-RestPages -Fixture $fixture -Label 'volumes-fields' -Resource 'volumes' -Query @{ fields = $volumeFields }
        $volumePage = Save-RestPages -Fixture $fixture -Label 'volumes' -Resource 'volumes'
        # Each volume's replication partner comes from its volume collection, its compression from its policy.
        $null = Save-RestPages -Fixture $fixture -Label 'volume_collections' -Resource 'volume_collections' -Query @{ fields = $volcollFields }
        $null = Save-RestPages -Fixture $fixture -Label 'performance_policies' -Resource 'performance_policies' -Query @{ fields = $policyFields }

        $eventPage = $null
        foreach ($severity in 'critical', 'warning', 'notice') {
            $page = Save-RestPages -Fixture $fixture -Label "events-$severity" -Resource 'events' -Query @{ severity = $severity; sortBy = '-timestamp' }
            if ($null -eq $eventPage -and @(Get-Property -InputObject $page -Name 'data').Count) { $eventPage = $page }
        }

        # Get-NSVolume and Get-NSEvent fetch every object with a request of its own (thousands on a busy array),
        # so only a few are read, picked from the pages above. They come back in the same shape as a full list.
        if ($CmdletSamples -gt 0) {
            $volumeNames = @(Get-Property -InputObject $volumePage -Name 'data' | Select-Object -First $CmdletSamples | ForEach-Object -Process { Get-Property -InputObject $_ -Name 'name' })
            Save-Cmdlet -Fixture $fixture -File 'volumes.json' -Resource 'volumes' -Call 'Get-NSVolume -name <each>' -Script {
                foreach ($volumeName in $volumeNames) { Get-NSVolume -name $volumeName -ErrorAction Stop }
            }
            $eventIds = @(Get-Property -InputObject $eventPage -Name 'data' | Select-Object -First $CmdletSamples | ForEach-Object -Process { Get-Property -InputObject $_ -Name 'id' })
            Save-Cmdlet -Fixture $fixture -File 'events.json' -Resource 'events' -Call 'Get-NSEvent -id <each>' -Script {
                foreach ($eventId in $eventIds) { Get-NSEvent -id $eventId -ErrorAction Stop }
            }
        }
    }
    finally {
        try { Disconnect-NSGroup -ErrorAction Stop *> $null } catch { Write-Verbose "Disconnect from $target failed: $($_.Exception.Message)" }
    }
}

# ----- Scrub -----------------------------------------------------------------------------------------------

$fakes    = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$counters = @{}
$kept     = @{}
$skipIp   = $false
$idGroup  = 1

# The stand-in for a real value: the one it already has, or the next of its kind.
function Get-Fake {
    param([string]$Value, [string]$Prefix)
    if ($script:fakes.ContainsKey($Value)) { return $script:fakes[$Value] }
    $n = 1 + [int]$script:counters[$Prefix]
    $script:counters[$Prefix] = $n
    $fake = switch ($Prefix) {
        'ip' { '198.18.{0}.{1}' -f [math]::Floor($n / 250), ($n % 250 + 1) }
        'email' { "user$n@example.com" }
        'iqn' { "iqn.2007-11.com.example:target-$n" }
        'wwn' { '50:00:00:00:00:00:{0:x2}:{1:x2}' -f (($n -shr 8) -band 255), ($n -band 255) }
        'mac' { '02:00:00:00:{0:x2}:{1:x2}' -f (($n -shr 8) -band 255), ($n -band 255) }
        'host' { "host-$n.example.com" }
        'aduser' { "DOMAIN\user$n" }
        # Object type (2), a made-up group value per fixture (16), then a counter (24).
        'nsid' { '{0}fa{1:x2}000000000000{2:x24}' -f $Value.Substring(0, 2).ToLowerInvariant(), $script:idGroup, $n }
        default { "$Prefix-$n" }
    }
    $script:fakes[$Value] = $fake
    $fake
}

# Identifiers recognisable by shape, wherever they appear. The IP pattern leaves version numbers alone
# (6.1.2.400-1030562 has an octet over 255 and a build suffix).
$shapes = @(
    '(?<email>[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,})'
    '(?<iqn>iqn\.\d{4}-\d{2}\.[^\s,;"''\)\]]+)'
    '(?<wwn>(?<![0-9A-Fa-f:])(?:[0-9A-Fa-f]{2}:){7}[0-9A-Fa-f]{2}(?![0-9A-Fa-f:]))'
    '(?<mac>(?<![0-9A-Fa-f:])(?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}(?![0-9A-Fa-f:]))'
    '(?<aduser>(?<![A-Za-z0-9\\])[A-Za-z][A-Za-z0-9-]{1,14}\\[A-Za-z0-9._$-]{2,})'
    '(?<nsid>(?<![0-9A-Fa-f])[0-9A-Fa-f]{42}(?![0-9A-Fa-f]))'
    '(?<ip>(?<![\d.])(?:\d{1,3}\.){3}\d{1,3}(?![\d.]|-\d))'
    '(?<host>(?<![A-Za-z0-9.-])(?:[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\.)+(?:com|net|org|edu|gov|mil|local|lan|corp|internal|intra|priv|private|cloud|io|us|uk|de|fr|ca|au|nl|eu)(?![A-Za-z0-9-]))'
) -join '|'
$regexOptions = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
$shapeOnly    = [regex]::new("^(?:$shapes)$", $regexOptions)
$scrubber     = [regex]::new($shapes, $regexOptions)

$replaceMatch = [System.Text.RegularExpressions.MatchEvaluator] {
    param($match)
    if ($match.Groups['known'].Success) { return $script:fakes[$match.Value] }
    foreach ($shape in 'email', 'iqn', 'wwn', 'mac', 'aduser', 'nsid', 'ip', 'host') {
        if (-not $match.Groups[$shape].Success) { continue }
        if ($shape -eq 'ip') {
            if ($script:skipIp -or @($match.Value.Split('.') | Where-Object -FilterScript { [int]$_ -gt 255 }).Count) { return $match.Value }
        }
        return Get-Fake -Value $match.Value -Prefix $shape
    }
    $match.Value
}

# Replaces identifiers inside text that is otherwise kept.
function Protect-Text {
    param([string]$Text, [string]$Key)
    $script:skipIp = $Key -match 'version|model|firmware'
    $script:scrubber.Replace($Text, $script:replaceMatch)
}

$safeKey   = '(^|_)(state|status|type|model|version|severity|category|role|cipher|side|slot|mode|level|protocol|raid|health|vendor|firmware|partial|speed|bank|tier|encoding|units?|format)(_|$)|^(shelf_location|apply_to|iscsi_target_scope|offline_reason)$'
$safeValue = '^(true|false|yes|no|none|null|n/a|ok|okay|normal|good|unknown|online|offline|active|standby|enabled|disabled|[A-Za-z]|[-+]?\d+([.:]\d+)*)$'
# Lists whose entries are named by the array itself (fan1, "reallocated sector count"), not by a person.
$safeParent = 'sensors?$|^fans$|^power_supplies$|^smart_attribute_list$'
# The array's own vocabulary. A field such as an event's target or scope usually holds a name but sometimes just
# one of these words, and replacing the word would also replace it inside every message ("Volume ... on array").
# Besides this list, any value seen in a state/type/category field counts: it is kept there anyway.
$vocabulary = '^(group|arrays?|volumes?|pools?|folders?|users?|test|partners?|service|controller( [AB])?|shel(f|ves)|disks?|snapshots?|default|all|everything|hpe|nimble|storage)$'
$seenWords  = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$nameKind   = @{ group = 'group'; arrays = 'array'; volumes = 'vol'; controllers = 'ctrlr'; shelves = 'shelf'; disks = 'disk'; alarms = 'object'; events = 'object' }

function ConvertTo-Scrubbed {
    param($Node, [string]$Key, [string]$Parent, [string]$Resource)
    if ($null -eq $Node) { return $null }
    if ($Node -is [System.Collections.IDictionary]) {
        $out = [ordered]@{}
        foreach ($name in @($Node.Keys)) { $out[$name] = ConvertTo-Scrubbed -Node $Node[$name] -Key $name -Parent $Key -Resource $Resource }
        return $out
    }
    if ($Node -is [System.Collections.IList]) {
        $list = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Node) { $list.Add((ConvertTo-Scrubbed -Node $item -Key $Key -Parent $Parent -Resource $Resource)) }
        return , $list.ToArray()
    }
    if ($Node -isnot [string] -or $Node.Length -eq 0) { return $Node }

    # Messages: kept, with the identifiers inside them replaced. A description is the array's own wording
    # only on events and alarms; on a volume or pool it is whatever someone typed.
    if ($Key -in 'summary', 'activity' -or ($Key -eq 'description' -and $Resource -in 'events', 'alarms')) {
        return Protect-Text -Text $Node -Key $Key
    }
    $keep = if ($script:shapeOnly.IsMatch($Node) -and $Key -notmatch 'version|model|firmware') { $false }
    elseif ($Key -match $script:safeKey) { $null = $script:seenWords.Add($Node); $true }
    elseif ($Node -match $script:safeValue) { $true }
    elseif ($Key -in 'name', 'display_name', 'location' -and $Parent -match $script:safeParent) { $true }
    else { $Node -match $script:vocabulary -or $script:seenWords.Contains($Node) }
    if ($keep) {
        $text = Protect-Text -Text $Node -Key $Key
        if ($text.Length -gt 1 -and $text -notmatch '^[-+\d.:]+$') { $script:kept["$Key`t$text"] = $true }
        return $text
    }
    if ($script:shapeOnly.IsMatch($Node)) { return Protect-Text -Text $Node -Key '' }
    $prefix = switch -Regex ($Key) {
        'serial' { 'SN'; break }
        '^(name|full_name|search_name)$' { $script:nameKind[$Resource] ?? 'name'; break }
        '^(target|object_name|scope)$' { 'object'; break }
        '^(.+)_name$' { $Matches[1]; break }
        default { $Key }
    }
    Get-Fake -Value $Node -Prefix (($prefix -replace '[^A-Za-z0-9]+', '-').Trim('-'))
}

$parsed = foreach ($capture in $captures) {
    if ($capture.Json) { , (ConvertFrom-Json -InputObject $capture.Json -AsHashtable -Depth 100 -NoEnumerate) } else { $null }
}
$parsed = @($parsed)

if (-not $NoScrub) {
    # Two collecting passes before the one that writes. The first only learns the arrays' vocabulary; the second
    # gives every other value its stand-in. Those are then also replaced inside messages, longest first, where
    # they stand as a whole word.
    foreach ($pass in 1, 2) {
        $fakes.Clear()
        $counters.Clear()
        # Known in advance: the arrays as they were named here, the login, and anything passed to -AlsoReplace.
        for ($i = 0; $i -lt $ArrayNameOrIPAddress.Count; $i++) {
            $target = $ArrayNameOrIPAddress[$i].Trim()
            $fakes[$target] = $fixtureNames[$i]
            # Given a full host name, the short name is the same array.
            $short = $target.Split('.')[0]
            if ($target -notmatch '^[\d.]+$' -and $short.Length -ge 3 -and -not $fakes.ContainsKey($short)) { $fakes[$short] = $fixtureNames[$i] }
        }
        $login = ($Credential.UserName -split '[\\@]') | Where-Object -FilterScript { $_.Length -ge 3 }
        foreach ($text in @($login) + @($AlsoReplace)) {
            if ($text -and -not $fakes.ContainsKey($text)) { $null = Get-Fake -Value $text -Prefix 'redacted' }
        }
        for ($i = 0; $i -lt $captures.Count; $i++) {
            $idGroup = 1 + [array]::IndexOf($fixtureNames, $captures[$i].Fixture)
            $null = ConvertTo-Scrubbed -Node $parsed[$i] -Key '' -Parent '' -Resource $captures[$i].Resource
        }
    }
    $known = @($fakes.Keys | Where-Object -FilterScript { $_.Length -ge 3 -and $_ -notmatch '^\d+$' } | Sort-Object -Property Length -Descending | ForEach-Object -Process { [regex]::Escape($_) })
    if ($known.Count) {
        $scrubber = [regex]::new("$shapes|(?<known>(?<![A-Za-z0-9])(?:$($known -join '|'))(?![A-Za-z0-9]))", $regexOptions)
    }
    $kept.Clear()
}

# ----- Write -----------------------------------------------------------------------------------------------

$toolkitVersion = (Get-Module -Name HPEStorage -ListAvailable | Sort-Object -Property Version -Descending | Select-Object -First 1).Version.ToString()
$utf8           = [System.Text.UTF8Encoding]::new($false)
$failed         = 0

foreach ($fixture in $fixtureNames) {
    $folder = Join-Path -Path $OutputPath -ChildPath $fixture
    if (Test-Path -LiteralPath $folder) { Remove-Item -LiteralPath $folder -Recurse -Force }
    $null = New-Item -Path $folder -ItemType Directory -Force
    $kept.Clear()
    $idGroup = 1 + [array]::IndexOf($fixtureNames, $fixture)
    $files = [System.Collections.Generic.List[object]]::new()

    for ($i = 0; $i -lt $captures.Count; $i++) {
        $capture = $captures[$i]
        if ($capture.Fixture -ne $fixture) { continue }
        $entry = [ordered]@{ file = $capture.File; call = $capture.Call }
        if ($capture.Failure) {
            $failed++
            $entry.error = if ($NoScrub) { $capture.Failure } else { Protect-Text -Text $capture.Failure -Key '' }
            $files.Add($entry)
            continue
        }
        $data = if ($NoScrub) { $parsed[$i] } else { ConvertTo-Scrubbed -Node $parsed[$i] -Key '' -Parent '' -Resource $capture.Resource }

        # Trim long lists: the rows of a page (its wrapper keeps the array's own endRow and totalRows) or the list itself.
        $isPage = $data -is [System.Collections.IDictionary] -and $data.Contains('data')
        $rows   = @(if ($isPage) { $data['data'] } else { $data })
        $entry.rows = $rows.Count
        $limit = if ($capture.Resource -eq 'volumes') { $MaxVolumeRows } else { $MaxRows }
        if ($limit -gt 0 -and $rows.Count -gt $limit) {
            $rows = @($rows | Select-Object -First $limit)
            $entry.keptRows = $limit
            if ($isPage) { $data['data'] = $rows } else { $data = $rows }
        }
        if ($isPage) {
            $entry.startRow  = $data['startRow']
            $entry.endRow    = $data['endRow']
            $entry.totalRows = $data['totalRows']
        }
        [System.IO.File]::WriteAllText((Join-Path -Path $folder -ChildPath $capture.File), (ConvertTo-Json -InputObject $data -Depth 100), $utf8)
        $files.Add($entry)
    }

    $manifest = [ordered]@{
        fixture  = $fixture
        captured = [DateTimeOffset]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
        toolkit  = "HPEStorage $toolkitVersion"
        scrubbed = -not $NoScrub
        maxPages = $MaxPages
        maxRows  = $MaxRows
        maxVolumeRows = $MaxVolumeRows
        files    = $files.ToArray()
    }
    [System.IO.File]::WriteAllText((Join-Path -Path $folder -ChildPath 'manifest.json'), (ConvertTo-Json -InputObject $manifest -Depth 10), $utf8)
    if (-not $NoScrub) {
        $review = @('# Every distinct string kept as it was (field, then value). Anything that identifies your site should not be here.') + @($kept.Keys | Sort-Object)
        [System.IO.File]::WriteAllLines((Join-Path -Path $folder -ChildPath 'review-kept-strings.txt'), [string[]]$review, $utf8)
    }
    Write-Host "Wrote $($files.Count) entries to $folder"
}

if ($NoScrub) {
    Write-Warning "NOT scrubbed: $OutputPath now holds real names. Don't commit it."
}
else {
    Write-Host ("Replaced {0} distinct values. Before committing, read review-kept-strings.txt in each folder and skim the events files; pass anything that slipped through to -AlsoReplace." -f $fakes.Count) -ForegroundColor Green
}
if ($failed) { Write-Warning "$failed call(s) failed; see manifest.json." }
