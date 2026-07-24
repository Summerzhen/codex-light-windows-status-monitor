$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path -Parent $PSScriptRoot
$App = Join-Path $RepoRoot "CodexLight.ps1"
$Hook = Join-Path $RepoRoot "hooks\codex-light-hook.ps1"
$InstallHook = Join-Path $RepoRoot "scripts\install-user-hook.ps1"
$UninstallHook = Join-Path $RepoRoot "scripts\uninstall-user-hook.ps1"
$FixtureRoot = Join-Path $RepoRoot "data\test-fixtures"

function Assert-Equal {
  param($Actual, $Expected, [string]$Name)
  if ($Actual -ne $Expected) {
    throw "$Name failed: expected '$Expected', got '$Actual'"
  }
  Write-Output "PASS $Name"
}

function Reset-Fixtures {
  if (Test-Path -LiteralPath $FixtureRoot) {
    Remove-Item -LiteralPath $FixtureRoot -Recurse -Force
  }
  New-Item -ItemType Directory -Force -Path $FixtureRoot | Out-Null
}

function Write-Rollout {
  param([string]$Name, [string[]]$Lines, [datetime]$LastWriteTime = (Get-Date))
  $path = Join-Path $FixtureRoot "rollout-$Name.jsonl"
  $Lines | Set-Content -LiteralPath $path -Encoding UTF8
  (Get-Item -LiteralPath $path).LastWriteTime = $LastWriteTime
}

function Get-FixtureStatus {
  $raw = & powershell -NoProfile -ExecutionPolicy Bypass -File $App -StatusOnce -SessionsRoot $FixtureRoot
  return $raw | ConvertFrom-Json
}

Reset-Fixtures
$now = (Get-Date).ToUniversalTime()
$old = $now.AddMinutes(-1).ToString("o")
$recent = $now.ToString("o")
Write-Rollout -Name "old" -LastWriteTime (Get-Date).AddMinutes(-1) -Lines @(
  "{`"timestamp`":`"$old`",`"type`":`"task_started`"}",
  "{`"timestamp`":`"$old`",`"phase`":`"final_answer`"}"
)
Write-Rollout -Name "active" -Lines @(
  "{`"timestamp`":`"$recent`",`"type`":`"task_started`"}",
  "{`"timestamp`":`"$recent`",`"type`":`"function_call`"}"
)
$mixedStatus = Get-FixtureStatus
Assert-Equal $mixedStatus.mode "working" "active beats old completion"
Assert-Equal @($mixedStatus.tasks).Count 2 "mixed tasks remain separate"
Assert-Equal @($mixedStatus.tasks | Where-Object { $_.mode -eq "working" }).Count 1 "working task keeps green state"
Assert-Equal @($mixedStatus.tasks | Where-Object { $_.mode -eq "waiting" }).Count 1 "completed task keeps red state"

Reset-Fixtures
Write-Rollout -Name "thinking" -Lines @(
  "{`"timestamp`":`"$recent`",`"type`":`"task_started`"}"
)
Assert-Equal (Get-FixtureStatus).tasks[0].mode "thinking" "new task shows thinking state"

Reset-Fixtures
Write-Rollout -Name "approval" -Lines @(
  "{`"timestamp`":`"$recent`",`"type`":`"task_started`"}",
  "{`"timestamp`":`"$recent`",`"type`":`"approval_request`"}"
)
Assert-Equal (Get-FixtureStatus).mode "waiting" "approval needs attention"

Reset-Fixtures
Write-Rollout -Name "complete" -LastWriteTime (Get-Date).AddSeconds(-50) -Lines @(
  "{`"timestamp`":`"$old`",`"type`":`"task_started`"}",
  "{`"timestamp`":`"$recent`",`"phase`":`"final_answer`"}"
)
Assert-Equal (Get-FixtureStatus).mode "waiting" "completion needs review"

Reset-Fixtures
Assert-Equal (Get-FixtureStatus).mode "idle" "empty sessions are idle"

$testSessionId = "019f8f2c-a429-7a41-a488-a22e59c0cf62"
$testStatePath = Join-Path $FixtureRoot "$testSessionId.json"
$hookOutput = "{`"hook_event_name`":`"PermissionRequest`",`"tool_name`":`"shell`",`"session_id`":`"$testSessionId`"}" |
  & powershell -NoProfile -ExecutionPolicy Bypass -File $Hook -TargetStateDirectory $FixtureRoot
$hookState = Get-Content -LiteralPath $testStatePath -Raw -Encoding UTF8 | ConvertFrom-Json
Assert-Equal $hookState.mode "waiting" "hook event mapping"
Assert-Equal $hookState.sessionId $testSessionId "hook state is stored per session"

$hooksPath = Join-Path $FixtureRoot "hooks.json"
'{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"existing-command"}]}]}}' |
  Set-Content -LiteralPath $hooksPath -Encoding UTF8
& $InstallHook -TargetHooksPath $hooksPath | Out-Null
$installed = Get-Content -LiteralPath $hooksPath -Raw -Encoding UTF8 | ConvertFrom-Json
Assert-Equal @($installed.hooks.Stop).Count 2 "hook install preserves existing registrations"
& $UninstallHook -TargetHooksPath $hooksPath | Out-Null
$uninstalled = Get-Content -LiteralPath $hooksPath -Raw -Encoding UTF8 | ConvertFrom-Json
Assert-Equal @($uninstalled.hooks.Stop).Count 1 "hook uninstall preserves existing registrations"

Write-Output "All tests passed."
