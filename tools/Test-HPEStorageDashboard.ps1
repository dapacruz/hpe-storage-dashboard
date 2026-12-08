#Requires -Version 7.1

<#
.SYNOPSIS
Checks the dashboard's files without starting it: PowerShell syntax, functions, and the web page's file references.

.DESCRIPTION
Run this after editing, before restarting the task. It reports one line per problem and exits with 1 if it found any.

  * Every .ps1 file parses without syntax errors.
  * Every file Start-HPEStorageDashboard.ps1 dot-sources exists, and every file in src is dot-sourced.
  * No function is defined twice across the files (a later copy would silently replace the earlier one).
  * index.html's stylesheet and script references, and every JavaScript import, point at files that exist.

.PARAMETER Path
The app folder. Defaults to the folder above this script.

.EXAMPLE
.\tools\Test-HPEStorageDashboard.ps1
#>

[CmdletBinding()]
param(
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Container })]
    [string]$Path = (Split-Path -Path $PSScriptRoot -Parent)
)

Set-StrictMode -Version Latest

$problems = [System.Collections.Generic.List[string]]::new()
$main     = Join-Path -Path $Path -ChildPath 'Start-HPEStorageDashboard.ps1'
$source   = Join-Path -Path $Path -ChildPath 'src'
$webRoot  = Join-Path -Path $Path -ChildPath 'wwwroot'

# PowerShell: parse each file and collect its top-level function names.
$functions = @{}
$scripts = @(Get-ChildItem -LiteralPath $Path -Filter '*.ps1' -File) + @(Get-ChildItem -LiteralPath $source -Filter '*.ps1' -File)
foreach ($file in $scripts) {
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
    foreach ($parseError in $errors) {
        $problems.Add(('{0}:{1}: {2}' -f $file.Name, $parseError.Extent.StartLineNumber, $parseError.Message))
    }
    $defined = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)
    foreach ($function in $defined) {
        # Only script-level functions: nested ones (inside script blocks run elsewhere) can repeat legitimately.
        # A file's own functions sit in its top-level script block, which has no parent.
        if ($null -ne $function.Parent.Parent.Parent) { continue }
        $where = '{0}:{1}' -f $file.Name, $function.Extent.StartLineNumber
        if ($functions.ContainsKey($function.Name)) {
            $problems.Add("Function $($function.Name) is defined twice: $($functions[$function.Name]) and $where")
        }
        else {
            $functions[$function.Name] = $where
        }
    }
}

# Every dot-sourced file exists, and nothing in src is left out.
$dotted = @(Select-String -LiteralPath $main -Pattern "ChildPath '([^']+\.ps1)'\)" |
    Where-Object -FilterScript { $_.Line -match '^\.\s' } |
    ForEach-Object -Process { $_.Matches[0].Groups[1].Value })
foreach ($name in $dotted) {
    if (-not (Test-Path -LiteralPath (Join-Path -Path $source -ChildPath $name) -PathType Leaf)) {
        $problems.Add("Start-HPEStorageDashboard.ps1 dot-sources src\$name, which doesn't exist")
    }
}
foreach ($file in Get-ChildItem -LiteralPath $source -Filter '*.ps1' -File) {
    if ($dotted -notcontains $file.Name) { $problems.Add("src\$($file.Name) is never dot-sourced") }
}

# Web page: index.html's references and the JavaScript imports.
$index = Join-Path -Path $webRoot -ChildPath 'index.html'
foreach ($match in [regex]::Matches((Get-Content -LiteralPath $index -Raw), '(?:href|src)="(?!data:|https?:)([^"]+)"')) {
    if (-not (Test-Path -LiteralPath (Join-Path -Path $webRoot -ChildPath $match.Groups[1].Value) -PathType Leaf)) {
        $problems.Add("index.html refers to $($match.Groups[1].Value), which doesn't exist")
    }
}
foreach ($file in Get-ChildItem -LiteralPath (Join-Path -Path $webRoot -ChildPath 'js') -Filter '*.js' -File) {
    foreach ($match in [regex]::Matches((Get-Content -LiteralPath $file.FullName -Raw), "from '(\./[^']+)'")) {
        if (-not (Test-Path -LiteralPath (Join-Path -Path $file.DirectoryName -ChildPath $match.Groups[1].Value) -PathType Leaf)) {
            $problems.Add("js\$($file.Name) imports $($match.Groups[1].Value), which doesn't exist")
        }
    }
}

if ($problems.Count) {
    $problems | ForEach-Object -Process { Write-Warning $_ }
    Write-Host "$($problems.Count) problem(s) found." -ForegroundColor Red
    exit 1
}
Write-Host ('OK: {0} PowerShell files, {1} functions, web page references resolve.' -f $scripts.Count, $functions.Count) -ForegroundColor Green
