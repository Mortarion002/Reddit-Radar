# Headless reply drafting: Claude Code runs /draft-replies on the latest leads, then send-drafts.
# Used by the Radar_Drafts scheduled task (19:30 IST, so drafts are ready for the 20:00 reply session).
#
# - Refreshes first (scan, then feedback), so drafts use the latest leads and taps even if the PC
#   woke late and the 19:15 scan hadn't run yet.
# - Skips drafting when data\leads\latest.json has no undrafted leads.
# - If `claude` fails quickly (e.g. a network blip) it is retried once after 60 seconds.
# - If `claude` is missing, fails twice or runs past 10 minutes: sends
#   "Drafts skipped (<reason>): run /draft-replies manually" to Telegram.
# - Every claude attempt's output is appended to data\logs\claude_drafts.log.
# - send-drafts runs at the end in every case, so drafts that failed to reach Telegram earlier
#   (saved in data\delivery_failures\) and any drafts file not sent yet always go out.
# - Always exits 0 so Task Scheduler doesn't mark the task as broken.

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
$ClaudeHistory = Join-Path $LogDir "claude_drafts.log"   # every attempt, appended
$ClaudeOut = Join-Path $LogDir "claude_attempt.out.log"  # the current attempt only
$ClaudeErr = Join-Path $LogDir "claude_attempt.err.log"
$TimeoutMs = 10 * 60 * 1000

function Write-TaskLog([string]$Message) {
    # Tasks that start together (e.g. when the PC wakes) write this file at the same instant, and
    # Add-Content fails while another process holds it; without this those lines were lost.
    $line = "{0} drafts: {1}" -f (Get-Date).ToString("yyyy-MM-dd HH:mm:ss", [Globalization.CultureInfo]::InvariantCulture), $Message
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

function Send-SkipNotice([string]$Reason) {
    Write-TaskLog "skipped ($Reason)"
    $short = if ($Reason.Length -gt 200) { $Reason.Substring(0, 200) + "..." } else { $Reason }
    & $Python -m radar notify --text ("Drafts skipped ({0}): run /draft-replies manually" -f $short) | Out-Null
}

# Delivers queued drafts/messages and any unsent drafts file, then the once-a-day summary
# ("radar is alive", even when there was nothing to draft). Runs on every exit path.
function Send-Drafts {
    & $Python -m radar send-drafts
    Write-TaskLog "send-drafts exit $LASTEXITCODE"
    & $Python -m radar daily-summary | Out-Null
    Write-TaskLog "daily-summary exit $LASTEXITCODE"
}

# Newest drafts file written at or after $Since, or $null.
function Get-NewDraftsFile([datetime]$Since) {
    $folder = Join-Path $Root "data\drafts"
    if (-not (Test-Path $folder)) { return $null }
    Get-ChildItem $folder -Filter *.json | Where-Object { $_.LastWriteTime -ge $Since } |
        Sort-Object LastWriteTime | Select-Object -Last 1
}

# Runs claude once. Returns "ok", "timeout", or the failure reason (with claude's own error text).
function Invoke-Claude($claudePath, [int]$Attempt) {
    $claudeArgs = @("-p", '"/draft-replies data/leads/latest.json"', "--allowedTools", '"Read,Write"')
    $started = Get-Date
    try {
        $proc = Start-Process -FilePath $claudePath -ArgumentList $claudeArgs -WorkingDirectory $Root `
            -NoNewWindow -PassThru -RedirectStandardOutput $ClaudeOut -RedirectStandardError $ClaudeErr
        # Windows PowerShell only fills in ExitCode if the process handle is opened while it runs.
        # Without this, WaitForExit(timeout) leaves ExitCode empty and every run looked failed.
        $null = $proc.Handle
    } catch {
        return ("claude failed to start: " + $_.Exception.Message)
    }
    if (-not $proc.WaitForExit($TimeoutMs)) {
        try { $proc.Kill() } catch { }
        Save-ClaudeOutput $Attempt "timeout"
        return "timeout"
    }
    $proc.WaitForExit()  # let the redirected output finish flushing
    $code = $proc.ExitCode
    $output = ((Get-Content $ClaudeOut, $ClaudeErr -ErrorAction SilentlyContinue) -join " ").Trim()
    Save-ClaudeOutput $Attempt $code

    $apiError = [regex]::Match($output, "API Error:[^\r\n]{0,300}")
    if ($apiError.Success) { return ("claude could not reach the API: " + $apiError.Value) }
    if ($code -eq 0) { return "ok" }
    if ($null -eq $code -or "$code" -eq "") {
        # Exit code still unknown: judge by whether a drafts file was written.
        if (Get-NewDraftsFile $started) { return "ok" }
        return "claude ended without writing a drafts file"
    }
    $tail = if ($output.Length -gt 150) { $output.Substring($output.Length - 150) } else { $output }
    return ("claude exit code {0}: {1}" -f $code, $tail)
}

# Appends one attempt's output to the history log.
function Save-ClaudeOutput([int]$Attempt, $Code) {
    $stamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss", [Globalization.CultureInfo]::InvariantCulture)
    Add-Content -Path $ClaudeHistory -Encoding UTF8 -Value ("===== {0} attempt {1}, exit {2}" -f $stamp, $Attempt, $Code)
    foreach ($f in $ClaudeOut, $ClaudeErr) {
        if (Test-Path $f) { Get-Content $f | Add-Content -Path $ClaudeHistory -Encoding UTF8 }
    }
}

# 0. Refresh leads and taps first, in this order, whatever the scheduled tasks managed to do.
& $Python -m radar scan | Out-Null
Write-TaskLog "pre-draft scan exit $LASTEXITCODE"
& $Python -m radar feedback | Out-Null
Write-TaskLog "pre-draft feedback exit $LASTEXITCODE"

# 1. Anything to draft?
$pendingText = (& $Python -m radar drafts-pending | Select-Object -Last 1)
$pending = 0
if (-not [int]::TryParse(("$pendingText").Trim(), [ref]$pending)) { $pending = 0 }
if ($pending -le 0) {
    Write-TaskLog "no undrafted leads in latest.json"
    Send-Drafts
    exit 0
}

# 2. Find the Claude Code CLI (npm installs claude.cmd, the native installer claude.exe).
$claude = Get-Command claude.exe, claude.cmd -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $claude) {
    Send-SkipNotice "claude not found on PATH"
    Send-Drafts
    exit 0
}

# 3. Run /draft-replies headless, with only Read and Write allowed, and a 10 minute limit.
$outcome = Invoke-Claude $claude.Source 1
if ($outcome -ne "ok" -and $outcome -ne "timeout") {
    Write-TaskLog "first claude attempt failed ($outcome); retrying in 60s"
    Start-Sleep -Seconds 60
    $outcome = Invoke-Claude $claude.Source 2
}
if ($outcome -eq "ok") {
    Write-TaskLog ("claude finished: " + ((Get-Content $ClaudeOut -Tail 1 -ErrorAction SilentlyContinue) -join " "))
} elseif ($outcome -eq "timeout") {
    Send-SkipNotice "claude timed out after 10 minutes"
} else {
    Send-SkipNotice $outcome
}

# 4. Validate and deliver the drafts (and anything queued from earlier failed sends).
Send-Drafts
exit 0
