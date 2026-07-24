$ErrorActionPreference = "Stop"

$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$App = Join-Path $Root "CodexLight.ps1"
$DataDir = Join-Path $Root "data"
$LogPath = Join-Path $DataDir "start.log"
$ReadyPath = Join-Path $DataDir "ready.json"

New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
if ((Test-Path -LiteralPath $LogPath) -and (Get-Item -LiteralPath $LogPath).Length -gt 1MB) {
  Move-Item -LiteralPath $LogPath -Destination "$LogPath.previous" -Force
}

function Write-StartLog {
  param([string]$Message)
  "$(Get-Date -Format o) $Message" | Add-Content -LiteralPath $LogPath -Encoding UTF8
}

Write-StartLog "starting"
Remove-Item -LiteralPath $ReadyPath -Force -ErrorAction SilentlyContinue

$statusRaw = & powershell -NoProfile -ExecutionPolicy Bypass -File $App -StatusOnce
$status = $statusRaw | ConvertFrom-Json
$taskCount = @($status.tasks).Count
$waitingCount = @($status.tasks | Where-Object { $_.mode -eq "waiting" }).Count
$activeCount = @($status.tasks | Where-Object { $_.mode -in @("thinking", "working") }).Count
Write-StartLog "observed mode=$($status.mode) tasks=$taskCount active=$activeCount waiting=$waitingCount"

$process = Start-Process powershell -WorkingDirectory $Root -WindowStyle Hidden -PassThru -ArgumentList @(
  "-STA",
  "-NoProfile",
  "-ExecutionPolicy",
  "Bypass",
  "-File",
  "`"$App`""
)

Write-StartLog "spawned pid=$($process.Id)"

$deadline = (Get-Date).AddSeconds(8)
do {
  Start-Sleep -Milliseconds 250

  if ($process.HasExited) {
    Write-StartLog "failed exit_code=$($process.ExitCode)"
    throw "Codex light exited during startup. See $LogPath"
  }

  if (Test-Path -LiteralPath $ReadyPath) {
    $ready = Get-Content -LiteralPath $ReadyPath -Raw -Encoding UTF8 | ConvertFrom-Json
    Write-StartLog "ready pid=$($ready.pid)"
    Write-Output "Codex light started. PID: $($ready.pid)"
    exit 0
  }
} while ((Get-Date) -lt $deadline)

Write-StartLog "warning ready marker not detected spawned_pid=$($process.Id)"
Write-Output "Codex light process is running, but readiness was not confirmed. PID: $($process.Id)"
