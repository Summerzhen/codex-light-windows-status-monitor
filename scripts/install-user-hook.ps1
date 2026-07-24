param(
  [switch]$Force,
  [string]$TargetHooksPath
)

$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path -Parent $PSScriptRoot
$HookScript = Join-Path $RepoRoot "hooks\codex-light-hook.ps1"
$CodexHome = Join-Path $env:USERPROFILE ".codex"
$HooksPath = if ($TargetHooksPath) { $TargetHooksPath } else { Join-Path $CodexHome "hooks.json" }

if (-not (Test-Path -LiteralPath $HookScript)) {
  throw "Hook script not found: $HookScript"
}

New-Item -ItemType Directory -Force -Path (Split-Path -Parent $HooksPath) | Out-Null

if (Test-Path -LiteralPath $HooksPath) {
  try {
    $config = Get-Content -LiteralPath $HooksPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
  } catch {
    if (-not $Force) {
      throw "Existing hooks.json is not valid JSON. Fix it or rerun with -Force to replace it."
    }
    $config = New-Object psobject
  }

  $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
  $backupPath = "$HooksPath.$stamp.bak"
  Copy-Item -LiteralPath $HooksPath -Destination $backupPath -Force
  Write-Output "Backed up existing hooks.json to $backupPath"
} else {
  $config = New-Object psobject
}

if (-not $config.PSObject.Properties["hooks"]) {
  $config | Add-Member -MemberType NoteProperty -Name hooks -Value (New-Object psobject)
}

$command = 'powershell -NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $HookScript
$events = [ordered]@{
  SessionStart = "startup|resume|clear|compact"
  UserPromptSubmit = $null
  PreToolUse = "*"
  PostToolUse = "*"
  PermissionRequest = "*"
  Stop = $null
}

foreach ($eventName in $events.Keys) {
  $handler = [pscustomobject][ordered]@{
    type = "command"
    command = $command
    timeout = 5
  }
  $registration = [ordered]@{}
  if ($null -ne $events[$eventName]) {
    $registration.matcher = $events[$eventName]
  }
  $registration.hooks = @($handler)
  $registration = [pscustomobject]$registration

  $existing = @()
  if ($config.hooks.PSObject.Properties[$eventName]) {
    $existing = @($config.hooks.$eventName | Where-Object {
      $commands = @($_.hooks | ForEach-Object { [string]$_.command })
      $commands -notcontains $command
    })
    $config.hooks.$eventName = @($existing + $registration)
  } else {
    $config.hooks | Add-Member -MemberType NoteProperty -Name $eventName -Value @($registration)
  }
}

$tmpPath = "$HooksPath.tmp"
$config | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $tmpPath -Encoding UTF8
Move-Item -LiteralPath $tmpPath -Destination $HooksPath -Force

Write-Output "Merged Codex light hooks into $HooksPath"
