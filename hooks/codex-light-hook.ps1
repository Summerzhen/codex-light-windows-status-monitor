param(
  [ValidateSet("idle", "thinking", "working", "waiting", "attention", "done", "error")]
  [string]$Mode,
  [string]$Detail,
  [string]$TargetStatePath,
  [string]$TargetStateDirectory
)

$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path -Parent $PSScriptRoot
$DataRoot = Join-Path $RepoRoot "data"
$SessionId = ""

function Convert-EventToState {
  param($Event)

  $name = [string]$Event.hook_event_name
  $tool = [string]$Event.tool_name
  $source = [string]$Event.source

  switch ($name) {
    "SessionStart" {
      return @{ mode = "idle"; detail = if ($source) { "session $source" } else { "ready" } }
    }
    "UserPromptSubmit" {
      return @{ mode = "thinking"; detail = "prompt submitted" }
    }
    "PreToolUse" {
      return @{ mode = "working"; detail = if ($tool) { "using $tool" } else { "using tool" } }
    }
    "PostToolUse" {
      return @{ mode = "working"; detail = if ($tool) { "$tool finished" } else { "tool finished" } }
    }
    "PermissionRequest" {
      return @{ mode = "waiting"; detail = if ($tool) { "approval for $tool" } else { "approval needed" } }
    }
    "Stop" {
      return @{ mode = "waiting"; detail = "review or continue" }
    }
    "SubagentStart" {
      return @{ mode = "thinking"; detail = "subagent started" }
    }
    "SubagentStop" {
      return @{ mode = "waiting"; detail = "subagent stopped" }
    }
    default {
      return @{ mode = "working"; detail = if ($name) { $name } else { "Codex" } }
    }
  }
}

if (-not $Mode) {
  $stdin = [Console]::In.ReadToEnd()
  if ($stdin.Trim()) {
    try {
      $event = $stdin | ConvertFrom-Json -ErrorAction Stop
      $SessionId = [string]$event.session_id
      if (-not $SessionId) {
        $SessionId = [string]$event.thread_id
      }
      $mapped = Convert-EventToState -Event $event
      $Mode = [string]$mapped.mode
      $Detail = [string]$mapped.detail
    } catch {
      $Mode = "error"
      $Detail = "bad hook input"
    }
  } else {
    $Mode = "working"
    $Detail = "Codex"
  }
}

if (-not $Detail) {
  $Detail = "Codex"
}

if ($Mode -eq "attention") {
  $Mode = "waiting"
}

$safeSessionId = if ($SessionId -match '^[0-9a-fA-F-]{36}$') { $SessionId.ToLowerInvariant() } else { "" }
$StatePath = if ($TargetStatePath) {
  $TargetStatePath
} elseif ($safeSessionId) {
  $directory = if ($TargetStateDirectory) { $TargetStateDirectory } else { Join-Path $DataRoot "session-states" }
  Join-Path $directory "$safeSessionId.json"
} else {
  Join-Path $DataRoot "state.json"
}
$DataDir = Split-Path -Parent $StatePath
$TmpPath = Join-Path $DataDir ("state.{0}.{1}.tmp" -f $PID, [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $DataDir | Out-Null

[ordered]@{
  sessionId = $safeSessionId
  mode = $Mode
  detail = $Detail
  updatedAt = (Get-Date).ToUniversalTime().ToString("o")
} | ConvertTo-Json | Set-Content -LiteralPath $TmpPath -Encoding UTF8

for ($attempt = 1; $attempt -le 12; $attempt++) {
  try {
    Move-Item -LiteralPath $TmpPath -Destination $StatePath -Force -ErrorAction Stop
    exit 0
  } catch {
    if ($attempt -eq 12) {
      Remove-Item -LiteralPath $TmpPath -Force -ErrorAction SilentlyContinue
      throw
    }
    Start-Sleep -Milliseconds 50
  }
}



