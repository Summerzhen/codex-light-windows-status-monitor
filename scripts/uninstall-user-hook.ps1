param([string]$TargetHooksPath)

$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path -Parent $PSScriptRoot
$HookScript = Join-Path $RepoRoot "hooks\codex-light-hook.ps1"
$HooksPath = if ($TargetHooksPath) { $TargetHooksPath } else { Join-Path (Join-Path $env:USERPROFILE ".codex") "hooks.json" }

if (-not (Test-Path -LiteralPath $HooksPath)) {
  Write-Output "No user hooks.json found."
  exit 0
}

$config = Get-Content -LiteralPath $HooksPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
$command = 'powershell -NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $HookScript
$removed = 0

if ($config.PSObject.Properties["hooks"]) {
  foreach ($property in @($config.hooks.PSObject.Properties)) {
    $before = @($property.Value)
    $after = @($before | Where-Object {
      $commands = @($_.hooks | ForEach-Object { [string]$_.command })
      $commands -notcontains $command
    })
    $removed += $before.Count - $after.Count
    $property.Value = $after
  }
}

if ($removed -eq 0) {
  Write-Output "No Codex light hook registrations found."
  exit 0
}

$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
Copy-Item -LiteralPath $HooksPath -Destination "$HooksPath.$stamp.bak" -Force
$tmpPath = "$HooksPath.tmp"
$config | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $tmpPath -Encoding UTF8
Move-Item -LiteralPath $tmpPath -Destination $HooksPath -Force
Write-Output "Removed $removed Codex light hook registrations."
