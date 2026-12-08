# PSScriptAnalyzer rules for this project, used by the PowerShell extension in VS Code (see .vscode\settings.json)
# and by Invoke-ScriptAnalyzer -Settings .\PSScriptAnalyzerSettings.psd1 -Path . -Recurse.
@{
    Severity     = @('Error', 'Warning', 'Information')

    ExcludeRules = @(
        # The console log line is deliberately Write-Host (colored, not part of any output stream).
        'PSAvoidUsingWriteHost'
        # Internal helpers like Update-SpikeState and Save-LogCache change only the dashboard's own memory
        # and files; -WhatIf/-Confirm would mean nothing for them.
        'PSUseShouldProcessForStateChangingFunctions'
        # Names such as Get-ActiveSpikes and Merge-LogEntries read better plural; they aren't exported.
        'PSUseSingularNouns'
        # The src files are dot-sourced into one script scope, so a variable set at the top of one file is
        # used in another. This rule can't see across files and would flag every one of them.
        'PSUseDeclaredVarsMoreThanAssignments'
        # The code lines up continuation lines (multi-line -f arguments, splats, pipelines) with what they
        # continue, which this rule counts as inconsistent on hundreds of lines. Indentation is still 4 spaces.
        'PSUseConsistentIndentation'
    )

    Rules = @{
        PSPlaceOpenBrace = @{
            Enable             = $true
            OnSameLine         = $true
            NewLineAfter       = $true
            IgnoreOneLineBlock = $true
        }
        PSPlaceCloseBrace = @{
            Enable             = $true
            # The code puts else/catch/finally on the line after the closing brace.
            NewLineAfter       = $true
            IgnoreOneLineBlock = $true
            NoEmptyLineBefore  = $false
        }
        PSUseConsistentWhitespace = @{
            Enable          = $true
            CheckInnerBrace = $true
            CheckOpenBrace  = $true
            CheckOpenParen  = $true
            CheckPipe       = $true
            CheckSeparator  = $true
            # Off: the code lines up = and values in columns, which this check would flag.
            CheckOperator   = $false
        }
        PSAvoidUsingCmdletAliases = @{ Enable = $true }
        PSAvoidUsingPositionalParameters = @{ Enable = $true }
        PSUseCorrectCasing = @{ Enable = $true }
    }
}
