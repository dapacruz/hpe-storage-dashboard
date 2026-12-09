#Requires -Version 7
#Requires -Modules HPEStorage

<#
.SYNOPSIS
    Connects to an HPE Nimble or Alletra 6000 array, resolving -ArrayType from a
    name/IP -> type mapping file. Defaults -Credential to $cred from the caller's
    session if not supplied.

.DESCRIPTION
    Connect-HPESAN writes banners and swallowed-error text straight to the host. This script captures
    every stream from it, drops the boilerplate, and reports anything else as a single warning that
    names the array. A successful connect is silent (use -Verbose to see the toolkit's own messages);
    a failed connect throws one clean error.

.EXAMPLE
    $cred = Get-Credential
    Connect-HPEGroup.ps1 -ArrayNameOrIPAddress nimble01.example.com

.EXAMPLE
    Connect-HPEGroup.ps1 -ArrayNameOrIPAddress nimble01 -Credential $otherCred
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)]
    [string] $ArrayNameOrIPAddress,

    [pscredential] $Credential = (Get-Variable -Name cred -Scope Global -ValueOnly -ErrorAction SilentlyContinue),

    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string] $MappingFile = (Join-Path $PSScriptRoot 'HPEArrayMap.psd1')
)

Set-StrictMode -Version Latest

if ($null -eq $Credential) {
    throw "No -Credential supplied and no `$cred variable found in the global scope. Pass -Credential explicitly, or run `$cred = Get-Credential first."
}

$map = Import-PowerShellDataFile -LiteralPath $MappingFile -ErrorAction Stop

# Case-insensitive lookup - hostnames aren't case-sensitive
$lookup = [System.Collections.Generic.Dictionary[string, string]]::new(
    [System.StringComparer]::OrdinalIgnoreCase)
foreach ($key in $map.Keys) {
    $lookup[$key] = $map[$key]
}

$resolved = $null
if (-not $lookup.TryGetValue($ArrayNameOrIPAddress, [ref] $resolved)) {
    throw "No mapping entry for '$ArrayNameOrIPAddress' in $MappingFile. Add it and retry."
}

# Runtime guard against typos in the mapping file
[ValidateSet('Nimble', 'Alletra6000')]
[string] $arrayType = $resolved

Write-Verbose "Resolved '$ArrayNameOrIPAddress' -> ArrayType '$arrayType'"

# The toolkit's messages contain a literal '.Exception.Message' (an unexpanded variable in its source) and
# hard line breaks; strip both so each message reads as one line.
$cleanText = { param($Text) ("$Text" -replace '\.Exception\.Message', '' -replace '\s+', ' ').Trim() }

try {
    $captured = & {
        Connect-HPESAN -ArrayNameOrIPAddress $ArrayNameOrIPAddress `
            -Credential $Credential `
            -ArrayType $arrayType `
            -ErrorAction Stop
    } *>&1
}
catch {
    throw "Connect to '$ArrayNameOrIPAddress' failed: $(& $cleanText $_.Exception.Message)"
}

$messages = @($captured |
    Where-Object { $_ -is [string] -or
                   $_ -is [System.Management.Automation.InformationRecord] -or
                   $_ -is [System.Management.Automation.WarningRecord] -or
                   $_ -is [System.Management.Automation.ErrorRecord] } |
    ForEach-Object { & $cleanText $_ } |
    Where-Object { $_ })

# Known toolkit chatter: banners, plus the certificate-hostname complaint it prints and then connects anyway.
# These go to -Verbose; any other message still surfaces as a warning.
$bannerPattern = '^(Successfully connected to array|To View the list of commands|Unable to resolve the certificate hostname)'

foreach ($message in $messages | Where-Object { $_ -match $bannerPattern }) {
    Write-Verbose "${ArrayNameOrIPAddress}: $message"
}

$notable = @($messages | Where-Object { $_ -notmatch $bannerPattern } | Select-Object -Unique)
if ($notable.Count -gt 0) {
    Write-Warning "${ArrayNameOrIPAddress}: $($notable -join ' ')"
}
