# Run any Reddit Radar command with the project's venv and log the exit code.
# Usage: scripts\run_radar.ps1 feedback
#        scripts\run_radar.ps1 stats --days 7
# Used by the Radar_Feedback and Radar_Weekly_Stats scheduled tasks.

$ErrorActionPreference = "Continue"
$Root = Split-Path -Parent $PSScriptRoot
Set-Location $Root

$Activate = Join-Path $Root ".venv\Scripts\Activate.ps1"
if (Test-Path $Activate) { . $Activate }
$Python = Join-Path $Root ".venv\Scripts\python.exe"
if (-not (Test-Path $Python)) { $Python = "python" }

$LogDir = Join-Path $Root "data\logs"
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$TaskLog = Join-Path $LogDir "tasks.log"

function Write-TaskLog([string]$Message) {
    # Tasks that start together (e.g. when the PC wakes) write this file at the same instant, and
    # Add-Content fails while another process holds it; without this those lines were lost.
    $line = "{0} {1}" -f (Get-Date).ToString("yyyy-MM-dd HH:mm:ss", [Globalization.CultureInfo]::InvariantCulture), $Message
    # A named lock makes the scripts take turns; the retry covers anything else holding the file.
    $mutex = New-Object System.Threading.Mutex($false, "Local\RedditRadarTaskLog")
    $owned = $false
    try {
        try { $owned = $mutex.WaitOne(10000) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
        for ($i = 0; $i -lt 10; $i++) {
            try { Add-Content -Path $TaskLog -Encoding UTF8 -Value $line -ErrorAction Stop; return }
            catch { Start-Sleep -Milliseconds 100 }
        }
    } finally {
        if ($owned) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

& $Python -m radar @args
$code = $LASTEXITCODE
Write-TaskLog ("radar {0} exit {1}" -f ($args -join " "), $code)
exit $code
