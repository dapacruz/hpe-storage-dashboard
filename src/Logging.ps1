# Writing the dashboard log (console and daily files) and describing where an error happened.
# Dot-sourced by Start-HPEStorageDashboard.ps1 into its script scope: it uses that script's parameters
# and shares its $script: state, so files load in the order listed there.

# ----- Logging ---------------------------------------------------------------------------------------------
# Each line is appended with Add-Content (open, write, close), so nothing is lost if the process is killed,
# which is how Task Scheduler stops a task.

$logDir  = $null
$logDate = $null
if ($LogPath) {
    $logDir = (New-Item -Path $LogPath -ItemType Directory -Force -ErrorAction Stop).FullName
}

function Write-DashboardLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Message,

        [ValidateSet('Info', 'Warning', 'Error')]
        [string]$Level = 'Info'
    )

    $now  = Get-Date
    $line = '{0:yyyy-MM-dd HH:mm:ss}  {1,-7}  {2}' -f $now, $Level.ToUpperInvariant(), $Message
    if ($Level -eq 'Info') { Write-Host $line -ForegroundColor Cyan } else { Write-Warning $Message }

    if ($null -eq $script:logDir) { return }
    try {
        if ($script:logDate -ne $now.Date) {
            $script:logDate = $now.Date
            $cutoff = $now.AddDays(-$LogRetentionDays)
            Get-ChildItem -LiteralPath $script:logDir -Filter 'HPEStorageDashboard_*.log' -File |
                Where-Object -FilterScript { $_.LastWriteTime -lt $cutoff } |
                Remove-Item -Force -ErrorAction Stop
        }
        $file = Join-Path -Path $script:logDir -ChildPath ('HPEStorageDashboard_{0:yyyyMMdd}.log' -f $now)
        Add-Content -LiteralPath $file -Value $line -Encoding utf8 -ErrorAction Stop
    }
    catch {
        # Logging must never take the dashboard down; surface it on the console and carry on.
        Write-Warning "Log write failed: $($_.Exception.Message)"
    }
}

# Where an error came from, as file:line, for log messages. The code is spread over several files, so a bare line
# number wouldn't say which.
function Get-ErrorLocation {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord]$ErrorRecord
    )

    $info = $ErrorRecord.InvocationInfo
    if ($null -eq $info) { return 'unknown location' }
    $file = if ($info.ScriptName) { [System.IO.Path]::GetFileName($info.ScriptName) } else { 'script' }
    '{0}:{1}' -f $file, $info.ScriptLineNumber
}
