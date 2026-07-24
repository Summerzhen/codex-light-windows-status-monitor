param(
  [switch]$SmokeTest,
  [switch]$StatusOnce,
  [switch]$PerformanceProbe,
  [string]$SessionsRoot
)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$ErrorActionPreference = "Stop"

$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$DataDir = Join-Path $Root "data"
$StatePath = Join-Path $DataDir "state.json"
$ReadyPath = Join-Path $DataDir "ready.json"
$SettingsPath = Join-Path $DataDir "settings.json"
$SessionStateDir = Join-Path $DataDir "session-states"
$CodexHome = Join-Path $env:USERPROFILE ".codex"
$CodexSessionsRoot = if ($SessionsRoot) { $SessionsRoot } else { Join-Path $CodexHome "sessions" }
$UseGlobalCodexState = -not [bool]$SessionsRoot
$CodexGlobalStatePath = Join-Path $CodexHome ".codex-global-state.json"
$CodexSessionIndexPath = Join-Path $CodexHome "session_index.jsonl"

New-Item -ItemType Directory -Force -Path $DataDir | Out-Null

function Write-LightState {
  param(
    [ValidateSet("idle", "thinking", "working", "waiting", "attention", "done", "error")]
    [string]$Mode,
    [string]$Detail = ""
  )

  $state = [ordered]@{
    mode = $Mode
    detail = $Detail
    updatedAt = (Get-Date).ToUniversalTime().ToString("o")
  }

  $tmpPath = "$StatePath.tmp"
  $state | ConvertTo-Json | Set-Content -LiteralPath $tmpPath -Encoding UTF8
  Move-Item -LiteralPath $tmpPath -Destination $StatePath -Force
}

if (-not (Test-Path -LiteralPath $StatePath)) {
  Write-LightState -Mode "idle" -Detail "ready"
}

$ModeText = @{
  idle = "待命"
  thinking = "思考中"
  working = "执行中"
  waiting = "等待中"
  attention = "等待中"
  done = "完成"
  error = "异常"
}

$LampDefs = @(
  @{ key = "waiting"; title = "等你"; active = [Drawing.Color]::FromArgb(232, 50, 43); idle = [Drawing.Color]::FromArgb(74, 35, 33) },
  @{ key = "thinking"; title = "思考"; active = [Drawing.Color]::FromArgb(245, 190, 42); idle = [Drawing.Color]::FromArgb(77, 61, 28) },
  @{ key = "working"; title = "执行"; active = [Drawing.Color]::FromArgb(54, 190, 98); idle = [Drawing.Color]::FromArgb(31, 71, 43) }
)

$CurrentState = @{
  mode = "idle"
  detail = "ready"
  updatedAt = (Get-Date).ToUniversalTime().ToString("o")
}

$ThreadTitleCache = @{}
$ThreadProjectCache = @{}
$FileStateCache = @{}
$ThreadTitleCacheAt = [DateTime]::MinValue
$LastMonitorAt = [DateTime]::MinValue
$LastSoundMode = ""
$SoundsEnabled = $true
$ShowIdleTasks = $false
$StateDirty = $true

if (Test-Path -LiteralPath $SettingsPath) {
  try {
    $settings = Get-Content -LiteralPath $SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -ne $settings.soundsEnabled) {
      $SoundsEnabled = [bool]$settings.soundsEnabled
    }
    if ($null -ne $settings.showIdleTasks) {
      $ShowIdleTasks = [bool]$settings.showIdleTasks
    }
  } catch {
  }
}

function Save-Settings {
  [ordered]@{
    soundsEnabled = $script:SoundsEnabled
    showIdleTasks = $script:ShowIdleTasks
  } | ConvertTo-Json | Set-Content -LiteralPath $SettingsPath -Encoding UTF8
}

function Update-ThreadTitleCache {
  $now = Get-Date
  if (($now - $script:ThreadTitleCacheAt).TotalSeconds -lt 15) {
    return
  }

  $script:ThreadTitleCacheAt = $now
  $script:ThreadTitleCache = @{}

  try {
    if (-not (Test-Path -LiteralPath $CodexSessionIndexPath)) {
      return
    }

    Get-FileTailLines -Path $CodexSessionIndexPath -MaxBytes 262144 -MaxLines 300 | ForEach-Object {
      try {
        $row = $_ | ConvertFrom-Json -ErrorAction Stop
        if ($row.id -and $row.thread_name) {
          $script:ThreadTitleCache[[string]$row.id] = [string]$row.thread_name
        }
      } catch {
      }
    }
  } catch {
  }
}

function Get-ThreadIdFromPath {
  param([string]$Path)

  if ($Path -match '([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})') {
    return $Matches[1]
  }

  return ""
}

function Get-ThreadLabel {
  param([string]$ThreadId)

  Update-ThreadTitleCache
  if ($ThreadId -and $ThreadTitleCache.ContainsKey($ThreadId)) {
    return $ThreadTitleCache[$ThreadId]
  }
  if ($ThreadId.Length -gt 8) {
    return $ThreadId.Substring(0, 8)
  }
  return "Codex"
}

function Get-QueuedFollowUpCount {
  param([datetime]$Now = (Get-Date))

  try {
    if (-not (Test-Path -LiteralPath $CodexGlobalStatePath)) {
      return 0
    }

    $global = Get-Content -LiteralPath $CodexGlobalStatePath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    $queued = $global.'queued-follow-ups'
    if ($null -eq $queued) {
      return 0
    }

    $count = 0
    foreach ($property in $queued.PSObject.Properties) {
      $items = @($property.Value)
      foreach ($item in $items) {
        $createdAt = [double]0
        if ($item.createdAt) {
          [void][double]::TryParse([string]$item.createdAt, [ref]$createdAt)
        }
        if ($createdAt -gt 0) {
          $ageMinutes = (($Now.ToUniversalTime() - ([DateTimeOffset]::FromUnixTimeMilliseconds([int64]$createdAt)).UtcDateTime).TotalMinutes)
          if ($ageMinutes -le 30) {
            $count += 1
          }
        }
      }
    }
    return $count
  } catch {
    return 0
  }
}

function Get-FileTailLines {
  param(
    [string]$Path,
    [int]$MaxBytes = 262144,
    [int]$MaxLines = 120
  )

  $stream = New-Object IO.FileStream(
    $Path,
    [IO.FileMode]::Open,
    [IO.FileAccess]::Read,
    [IO.FileShare]::ReadWrite
  )
  try {
    $length = $stream.Length
    $count = [int][Math]::Min([int64]$MaxBytes, $length)
    [void]$stream.Seek(-$count, [IO.SeekOrigin]::End)
    $buffer = New-Object byte[] $count
    $read = $stream.Read($buffer, 0, $count)
    $text = [Text.Encoding]::UTF8.GetString($buffer, 0, $read)
    return @($text -split "`r?`n" | Select-Object -Last $MaxLines)
  } finally {
    $stream.Dispose()
  }
}

function Get-ThreadProject {
  param(
    [string]$ThreadId,
    [string]$Path
  )

  if ($ThreadId -and $ThreadProjectCache.ContainsKey($ThreadId)) {
    return $ThreadProjectCache[$ThreadId]
  }

  $project = "未知项目"
  try {
    $stream = New-Object IO.FileStream(
      $Path,
      [IO.FileMode]::Open,
      [IO.FileAccess]::Read,
      [IO.FileShare]::ReadWrite
    )
    try {
      $count = [int][Math]::Min([int64]65536, $stream.Length)
      $buffer = New-Object byte[] $count
      $read = $stream.Read($buffer, 0, $count)
      $head = [Text.Encoding]::UTF8.GetString($buffer, 0, $read)
      if ($head -match '"cwd":"((?:\\.|[^"])*)"') {
        $cwd = ('"{0}"' -f $Matches[1]) | ConvertFrom-Json
        $leaf = Split-Path -Leaf $cwd
        if ($leaf) {
          $project = $leaf
        }
      }
    } finally {
      $stream.Dispose()
    }
  } catch {
  }

  if ($ThreadId) {
    $ThreadProjectCache[$ThreadId] = $project
  }
  return $project
}

function Get-RecentFileState {
  param(
    [System.IO.FileInfo]$File,
    [datetime]$Now = (Get-Date)
  )

  try {
    $lines = @(Get-FileTailLines -Path $File.FullName)
    $lastStart = [DateTime]::MinValue
    $lastAttention = [DateTime]::MinValue
    $lastUserMessage = [DateTime]::MinValue
    $lastWaiting = [DateTime]::MinValue
    $lastWork = [DateTime]::MinValue
    $lastTool = [DateTime]::MinValue

    foreach ($line in $lines) {
      $timestamp = [DateTime]::MinValue
      if ($line -match '"timestamp":"([^"]+)"') {
        try {
          $timestamp = [DateTime]::Parse($Matches[1]).ToUniversalTime()
        } catch {
        }
      }

      if ($line -match '"type":"task_started"') {
        $lastStart = $timestamp
      }

      if ($line -match '"type":"user_message"|"role":"user"') {
        $lastUserMessage = $timestamp
      }

      if ($line -match '"type":"tool_call"|"type":"tool_result"|"type":"function_call"|"type":"custom_tool_call"|"type":"function_call_output"') {
        $lastTool = $timestamp
        $lastWork = $timestamp
      }

      if ($line -match '"phase":"commentary"|"type":"task_started"') {
        $lastWork = $timestamp
      }

      if ($line -match 'needs_follow_up=true|pausedReason|Interrupted before|PermissionRequest|"type":"approval_request"|"status":"needs_approval"') {
        $lastWaiting = $timestamp
      }

      if ($line -match '"type":"task_complete"|"phase":"final_answer"|已编辑\s*\d+\s*个文件|BUILD SUCCESSFUL|BUILD FAILED') {
        $lastAttention = $timestamp
      }
    }

    $ageSeconds = ($Now - $File.LastWriteTime).TotalSeconds

    if (
      $lastWaiting -gt $lastUserMessage -and
      $lastWaiting -ge $lastWork -and
      ($Now.ToUniversalTime() - $lastWaiting).TotalMinutes -le 30
    ) {
      return @{ mode = "waiting"; reason = "approval"; timestamp = $lastWaiting }
    }

    if ($ageSeconds -le 45 -and ($lastAttention -eq [DateTime]::MinValue -or $lastWork -gt $lastAttention)) {
      if ($lastTool -ge $lastStart -and $lastTool -ne [DateTime]::MinValue) {
        return @{ mode = "working"; reason = "active"; timestamp = $File.LastWriteTimeUtc }
      }
      return @{ mode = "thinking"; reason = "thinking"; timestamp = $File.LastWriteTimeUtc }
    }

    if (
      $lastAttention -ne [DateTime]::MinValue -and
      $lastAttention -ge $lastStart -and
      $lastAttention -gt $lastUserMessage -and
      ($Now.ToUniversalTime() - $lastAttention).TotalMinutes -le 30
    ) {
      return @{ mode = "waiting"; reason = "review"; timestamp = $lastAttention }
    }

    return @{ mode = "idle"; reason = "idle"; timestamp = $File.LastWriteTimeUtc }
  } catch {
    return @{ mode = "error"; reason = "unreadable"; timestamp = $File.LastWriteTimeUtc }
  }
}

function Get-CachedRecentFileState {
  param(
    [System.IO.FileInfo]$File,
    [datetime]$Now = (Get-Date)
  )

  $key = $File.FullName
  if ($FileStateCache.ContainsKey($key)) {
    $cached = $FileStateCache[$key]
    if (
      $cached.lastWriteTicks -eq $File.LastWriteTimeUtc.Ticks -and
      ($Now - $cached.checkedAt).TotalSeconds -lt 3
    ) {
      return $cached.state
    }
  }

  $state = Get-RecentFileState -File $File -Now $Now
  $FileStateCache[$key] = @{
    lastWriteTicks = $File.LastWriteTimeUtc.Ticks
    checkedAt = $Now
    state = $state
  }
  return $state
}

function Merge-SessionHookState {
  param(
    [string]$ThreadId,
    [hashtable]$Observed,
    [datetime]$Now = (Get-Date)
  )

  if (-not $ThreadId) {
    return $Observed
  }

  $path = Join-Path $SessionStateDir "$ThreadId.json"
  if (-not (Test-Path -LiteralPath $path)) {
    return $Observed
  }

  try {
    $hook = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    $updated = [DateTime]::Parse([string]$hook.updatedAt).ToUniversalTime()
    $ageSeconds = ($Now.ToUniversalTime() - $updated).TotalSeconds
    $mode = [string]$hook.mode

    if ($mode -in @("waiting", "error") -and $ageSeconds -le 1800) {
      return @{ mode = $mode; reason = "hook"; timestamp = $updated }
    }
    if ($mode -eq "thinking" -and $ageSeconds -le 15) {
      return @{ mode = "thinking"; reason = "hook"; timestamp = $updated }
    }
    if ($mode -in @("working", "done") -and $ageSeconds -le 5) {
      return @{ mode = $mode; reason = "hook"; timestamp = $updated }
    }
  } catch {
  }

  return $Observed
}

function Get-CodexObservedState {
  try {
    if (-not (Test-Path -LiteralPath $CodexSessionsRoot)) {
      return @{ mode = "idle"; detail = "no sessions"; tasks = @() }
    }

    $now = Get-Date
    $recentFiles = @(Get-ChildItem -LiteralPath $CodexSessionsRoot -Recurse -File -Filter "rollout-*.jsonl" -ErrorAction SilentlyContinue |
      Sort-Object LastWriteTime -Descending |
      Select-Object -First 20)

    $sessionStates = @($recentFiles | ForEach-Object {
      $threadId = Get-ThreadIdFromPath -Path $_.FullName
      $state = Get-CachedRecentFileState -File $_ -Now $now
      $state = Merge-SessionHookState -ThreadId $threadId -Observed $state -Now $now
      [pscustomobject]@{
        state = $state
        file = $_
        task = [pscustomobject]@{
          threadId = $threadId
          title = Get-ThreadLabel -ThreadId $threadId
          project = Get-ThreadProject -ThreadId $threadId -Path $_.FullName
          mode = [string]$state.mode
          reason = [string]$state.reason
          updatedAt = $_.LastWriteTimeUtc.ToString("o")
        }
      }
    })

    $tasks = @($sessionStates |
      Sort-Object @{ Expression = {
        switch ($_.state.mode) {
          "waiting" { 4 }
          "working" { 3 }
          "thinking" { 2 }
          "error" { 1 }
          default { 0 }
        }
      }; Descending = $true }, @{ Expression = { $_.file.LastWriteTimeUtc }; Descending = $true } |
      ForEach-Object { $_.task })

    $queuedCount = if ($UseGlobalCodexState) { Get-QueuedFollowUpCount -Now $now } else { 0 }
    if ($queuedCount -gt 0) {
      return @{
        mode = "waiting"
        detail = "{0} queued follow-up" -f $queuedCount
        tasks = $tasks
      }
    }

    $approval = @($sessionStates | Where-Object { $_.state.reason -eq "approval" })
    if ($approval.Count -gt 0) {
      $label = Get-ThreadLabel -ThreadId (Get-ThreadIdFromPath -Path $approval[0].file.FullName)
      return @{
        mode = "waiting"
        detail = "approval: $label"
        tasks = $tasks
      }
    }

    $active = @($sessionStates | Where-Object { $_.state.mode -in @("working", "thinking") })
    if ($active.Count -gt 0) {
      $labels = @($active | Select-Object -First 2 | ForEach-Object {
        Get-ThreadLabel -ThreadId (Get-ThreadIdFromPath -Path $_.file.FullName)
      })
      $workingCount = @($active | Where-Object { $_.state.mode -eq "working" }).Count
      $thinkingCount = @($active | Where-Object { $_.state.mode -eq "thinking" }).Count
      $summary = if ($workingCount -gt 0) {
        "{0} executing" -f $workingCount
      } else {
        "{0} thinking" -f $thinkingCount
      }
      return @{
        mode = if ($workingCount -gt 0) { "working" } else { "thinking" }
        detail = "{0}: {1}" -f $summary, ($labels -join ", ")
        tasks = $tasks
      }
    }

    $attention = @($sessionStates | Where-Object { $_.state.reason -eq "review" })
    if ($attention.Count -gt 0) {
      $label = Get-ThreadLabel -ThreadId (Get-ThreadIdFromPath -Path $attention[0].file.FullName)
      return @{
        mode = "waiting"
        detail = "review: $label"
        tasks = $tasks
      }
    }

    return @{
      mode = "idle"
      detail = "all tasks idle"
      tasks = $tasks
    }
  } catch {
    return @{
      mode = "error"
      detail = "monitor failed"
      tasks = @()
    }
  }
}

if ($StatusOnce) {
  Get-CodexObservedState | ConvertTo-Json -Compress -Depth 5
  return
}

if ($PerformanceProbe) {
  $samples = @(1..5 | ForEach-Object {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $null = Get-CodexObservedState
    $watch.Stop()
    $watch.ElapsedMilliseconds
  })
  [ordered]@{
    samplesMs = $samples
    cachedAverageMs = [Math]::Round((($samples | Select-Object -Skip 1 | Measure-Object -Average).Average), 1)
  } | ConvertTo-Json -Compress
  return
}

$SingleInstanceMutex = $null
if (-not $SmokeTest) {
  $createdNew = $false
  $SingleInstanceMutex = New-Object Threading.Mutex($true, "Local\CodexLight", [ref]$createdNew)
  if (-not $createdNew) {
    return
  }
}

function Read-LightState {
  try {
    $raw = Get-Content -LiteralPath $StatePath -Raw -ErrorAction Stop
    $json = $raw | ConvertFrom-Json -ErrorAction Stop
    if ($ModeText.ContainsKey([string]$json.mode)) {
      $script:CurrentState = @{
        mode = if ([string]$json.mode -eq "attention") { "waiting" } else { [string]$json.mode }
        detail = [string]$json.detail
        updatedAt = [string]$json.updatedAt
      }
    }
  } catch {
    $script:CurrentState = @{
      mode = "error"
      detail = "state file unreadable"
      updatedAt = (Get-Date).ToUniversalTime().ToString("o")
    }
  }
}

function Get-EffectiveState {
  param(
    [hashtable]$Observed,
    [datetime]$Now = (Get-Date)
  )

  if (@($Observed.tasks).Count -gt 0) {
    return $Observed
  }

  Read-LightState
  $updated = [DateTime]::MinValue
  try {
    $updated = [DateTime]::Parse([string]$CurrentState.updatedAt).ToUniversalTime()
  } catch {
  }

  $ageSeconds = ($Now.ToUniversalTime() - $updated).TotalSeconds
  $mode = [string]$CurrentState.mode

  if ($mode -in @("waiting", "error") -and $ageSeconds -le 120) {
    return @{ mode = $mode; detail = [string]$CurrentState.detail; tasks = $Observed.tasks }
  }
  if ($mode -eq "thinking" -and $ageSeconds -le 8) {
    return @{ mode = "thinking"; detail = [string]$CurrentState.detail; tasks = $Observed.tasks }
  }
  if ($mode -in @("working", "done") -and $ageSeconds -le 3) {
    return @{ mode = $mode; detail = [string]$CurrentState.detail; tasks = $Observed.tasks }
  }

  return $Observed
}

function Test-LampActive {
  param([string]$LampKey)

  switch ($CurrentState.mode) {
    "thinking" { return $LampKey -eq "thinking" }
    "working" { return $LampKey -eq "working" }
    "waiting" { return $LampKey -eq "waiting" }
    "attention" { return $LampKey -eq "waiting" }
    "error" { return $LampKey -eq "waiting" }
    "done" { return $LampKey -eq "working" }
    default { return $false }
  }
}

function Get-LampColor {
  param([hashtable]$Def)

  if (Test-LampActive -LampKey $Def.key) {
    if ($CurrentState.mode -eq "done") {
      return [Drawing.Color]::FromArgb(88, 207, 146)
    }
    return $Def.active
  }

  return $Def.idle
}

function Play-StatusSound {
  param([string]$Mode)

  if (-not $script:SoundsEnabled) {
    return
  }

  try {
    switch ($Mode) {
      "waiting" { [System.Media.SystemSounds]::Exclamation.Play() }
      "error" { [System.Media.SystemSounds]::Hand.Play() }
      "thinking" { [System.Media.SystemSounds]::Asterisk.Play() }
      "working" { [System.Media.SystemSounds]::Beep.Play() }
      default { }
    }
  } catch {
  }
}

function Set-DisplayState {
  param(
    [string]$Mode,
    [string]$Detail,
    [string]$UpdatedAt = (Get-Date).ToUniversalTime().ToString("o")
  )

  if ($Mode -eq "attention") {
    $Mode = "waiting"
  }

  $script:CurrentState = @{
    mode = $Mode
    detail = $Detail
    updatedAt = $UpdatedAt
  }

  $Status.Text = "{0}  ·  {1}" -f $ModeText[$Mode], $Detail
  foreach ($lamp in $LampControls) { $lamp.Invalidate() }

  if ($script:LastSoundMode -and $script:LastSoundMode -ne $Mode) {
    Play-StatusSound -Mode $Mode
  }
  $script:LastSoundMode = $Mode
}

$Form = New-Object Windows.Forms.Form
$Form.Text = "Codex 指示灯"
$Form.StartPosition = "CenterScreen"
$Form.Size = New-Object Drawing.Size(680, 500)
$Form.MinimumSize = New-Object Drawing.Size(650, 450)
$Form.BackColor = [Drawing.Color]::FromArgb(18, 20, 22)
$Form.ForeColor = [Drawing.Color]::FromArgb(244, 240, 232)
$Form.Font = New-Object Drawing.Font("Microsoft YaHei UI", 9)
$Form.TopMost = $true

$Header = New-Object Windows.Forms.Label
$Header.Text = "Codex 指示灯"
$Header.AutoSize = $true
$Header.Font = New-Object Drawing.Font("Microsoft YaHei UI", 16, [Drawing.FontStyle]::Bold)
$Header.Location = New-Object Drawing.Point(22, 18)
$Form.Controls.Add($Header)

$Status = New-Object Windows.Forms.Label
$Status.AutoEllipsis = $true
$Status.ForeColor = [Drawing.Color]::FromArgb(172, 179, 184)
$Status.Size = New-Object Drawing.Size(240, 42)
$Status.Location = New-Object Drawing.Point(24, 53)
$Form.Controls.Add($Status)

$Divider = New-Object Windows.Forms.Panel
$Divider.BackColor = [Drawing.Color]::FromArgb(48, 52, 55)
$Divider.Location = New-Object Drawing.Point(294, 20)
$Divider.Size = New-Object Drawing.Size(1, 420)
$Divider.Anchor = [Windows.Forms.AnchorStyles]::Top -bor [Windows.Forms.AnchorStyles]::Bottom -bor [Windows.Forms.AnchorStyles]::Left
$Form.Controls.Add($Divider)

$TasksHeader = New-Object Windows.Forms.Label
$TasksHeader.Text = "各任务状态"
$TasksHeader.AutoSize = $true
$TasksHeader.Font = New-Object Drawing.Font("Microsoft YaHei UI", 14, [Drawing.FontStyle]::Bold)
$TasksHeader.Location = New-Object Drawing.Point(320, 20)
$Form.Controls.Add($TasksHeader)

$TasksHint = New-Object Windows.Forms.Label
$TasksHint.Text = "红：等你  ·  黄：思考  ·  绿：执行  ·  灰：空闲"
$TasksHint.AutoSize = $true
$TasksHint.ForeColor = [Drawing.Color]::FromArgb(145, 152, 158)
$TasksHint.Location = New-Object Drawing.Point(322, 53)
$Form.Controls.Add($TasksHint)

$TaskList = New-Object Windows.Forms.FlowLayoutPanel
$TaskList.FlowDirection = [Windows.Forms.FlowDirection]::TopDown
$TaskList.WrapContents = $false
$TaskList.AutoScroll = $true
$TaskList.Location = New-Object Drawing.Point(316, 80)
$TaskList.Size = New-Object Drawing.Size(335, 360)
$TaskList.Anchor = [Windows.Forms.AnchorStyles]::Top -bor [Windows.Forms.AnchorStyles]::Bottom -bor [Windows.Forms.AnchorStyles]::Left -bor [Windows.Forms.AnchorStyles]::Right
$TaskList.BackColor = $Form.BackColor
$Form.Controls.Add($TaskList)

$TaskListSignature = ""

function Update-TaskList {
  param($Tasks)

  $allTasks = @($Tasks)
  $visibleTasks = if ($script:ShowIdleTasks) {
    @($allTasks | Select-Object -First 20)
  } else {
    @($allTasks | Where-Object { $_.mode -ne "idle" } | Select-Object -First 20)
  }
  $redCount = @($visibleTasks | Where-Object { $_.mode -in @("waiting", "error") }).Count
  $yellowCount = @($visibleTasks | Where-Object { $_.mode -eq "thinking" }).Count
  $greenCount = @($visibleTasks | Where-Object { $_.mode -eq "working" }).Count
  $TasksHeader.Text = "各任务状态  ·  红 $redCount  黄 $yellowCount  绿 $greenCount"
  $signature = ($visibleTasks | ForEach-Object {
    "{0}|{1}|{2}|{3}" -f $_.threadId, $_.mode, $_.title, $_.project
  }) -join ";"

  if ($signature -eq $script:TaskListSignature) {
    return
  }
  $script:TaskListSignature = $signature

  $TaskList.SuspendLayout()
  try {
    $TaskList.Controls.Clear()

    if ($visibleTasks.Count -eq 0) {
      $empty = New-Object Windows.Forms.Label
      $empty.Text = if ($allTasks.Count -gt 0) { "当前没有活动任务（空闲任务已折叠）" } else { "还没有可显示的任务" }
      $empty.ForeColor = [Drawing.Color]::FromArgb(145, 152, 158)
      $empty.AutoSize = $true
      $empty.Margin = New-Object Windows.Forms.Padding(8, 12, 0, 0)
      $TaskList.Controls.Add($empty)
      return
    }

    foreach ($task in $visibleTasks) {
      $row = New-Object Windows.Forms.Panel
      $row.Size = New-Object Drawing.Size(305, 58)
      $row.Margin = New-Object Windows.Forms.Padding(3, 2, 3, 4)
      $row.BackColor = [Drawing.Color]::FromArgb(27, 30, 33)
      $row.Tag = [string]$task.threadId
      $row.Cursor = [Windows.Forms.Cursors]::Hand
      $row.Add_DoubleClick({
        param($sender)
        if ([string]$sender.Tag) {
          [Windows.Forms.Clipboard]::SetText([string]$sender.Tag)
          $Status.Text = "已复制任务 ID  ·  $($sender.Tag)"
        }
      })

      $color = switch ([string]$task.mode) {
        "waiting" { [Drawing.Color]::FromArgb(232, 50, 43) }
        "error" { [Drawing.Color]::FromArgb(232, 50, 43) }
        "thinking" { [Drawing.Color]::FromArgb(245, 190, 42) }
        "working" { [Drawing.Color]::FromArgb(54, 190, 98) }
        default { [Drawing.Color]::FromArgb(93, 101, 108) }
      }

      $dot = New-Object Windows.Forms.Panel
      $dot.Size = New-Object Drawing.Size(20, 20)
      $dot.Location = New-Object Drawing.Point(12, 18)
      $dot.Tag = $color
      $dot.Cursor = [Windows.Forms.Cursors]::Hand
      $dot.Add_Paint({
        param($sender, $event)
        $event.Graphics.SmoothingMode = [Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $brush = New-Object Drawing.SolidBrush([Drawing.Color]$sender.Tag)
        $event.Graphics.FillEllipse($brush, 2, 2, 16, 16)
        $brush.Dispose()
      })
      $row.Controls.Add($dot)

      $title = New-Object Windows.Forms.Label
      $title.Text = [string]$task.title
      $title.AutoEllipsis = $true
      $title.Font = New-Object Drawing.Font("Microsoft YaHei UI", 10, [Drawing.FontStyle]::Bold)
      $title.ForeColor = [Drawing.Color]::FromArgb(239, 237, 232)
      $title.Location = New-Object Drawing.Point(43, 8)
      $title.Size = New-Object Drawing.Size(246, 23)
      $title.Tag = [string]$task.threadId
      $title.Cursor = [Windows.Forms.Cursors]::Hand
      $title.Add_DoubleClick({
        param($sender)
        [Windows.Forms.Clipboard]::SetText([string]$sender.Tag)
        $Status.Text = "已复制任务 ID  ·  $($sender.Tag)"
      })
      $row.Controls.Add($title)

      $meta = New-Object Windows.Forms.Label
      $meta.Text = "{0}  ·  {1}" -f [string]$task.project, $ModeText[[string]$task.mode]
      $meta.AutoEllipsis = $true
      $meta.ForeColor = [Drawing.Color]::FromArgb(145, 152, 158)
      $meta.Location = New-Object Drawing.Point(44, 32)
      $meta.Size = New-Object Drawing.Size(245, 19)
      $meta.Tag = [string]$task.threadId
      $meta.Cursor = [Windows.Forms.Cursors]::Hand
      $meta.Add_DoubleClick({
        param($sender)
        [Windows.Forms.Clipboard]::SetText([string]$sender.Tag)
        $Status.Text = "已复制任务 ID  ·  $($sender.Tag)"
      })
      $row.Controls.Add($meta)

      $TaskList.Controls.Add($row)
    }
  } finally {
    $TaskList.ResumeLayout()
  }
}

$LampControls = @()

for ($i = 0; $i -lt $LampDefs.Count; $i++) {
  $def = $LampDefs[$i]
  $panel = New-Object Windows.Forms.Panel
  $panel.Size = New-Object Drawing.Size(220, 84)
  $panel.Location = New-Object Drawing.Point(32, (92 + ($i * 92)))
  $panel.BackColor = [Drawing.Color]::FromArgb(18, 20, 22)
  $panel.Tag = $def

  $panel.Add_Paint({
    param($sender, $event)

    $graphics = $event.Graphics
    $graphics.SmoothingMode = [Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $def = [hashtable]$sender.Tag
    $color = Get-LampColor -Def $def
    $active = Test-LampActive -LampKey $def.key

    $glowAlpha = if ($active) { 92 } else { 16 }
    $glowBrush = New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb($glowAlpha, $color.R, $color.G, $color.B))
    $graphics.FillEllipse($glowBrush, 5, 6, 72, 72)
    $glowBrush.Dispose()

    $lampBrush = New-Object Drawing.Drawing2D.LinearGradientBrush(
      (New-Object Drawing.Rectangle(14, 14, 56, 56)),
      [Drawing.Color]::FromArgb(245, [Math]::Min($color.R + 24, 255), [Math]::Min($color.G + 24, 255), [Math]::Min($color.B + 24, 255)),
      [Drawing.Color]::FromArgb(255, [Math]::Max($color.R - 60, 0), [Math]::Max($color.G - 60, 0), [Math]::Max($color.B - 60, 0)),
      [Drawing.Drawing2D.LinearGradientMode]::ForwardDiagonal
    )
    $graphics.FillEllipse($lampBrush, 14, 14, 56, 56)
    $lampBrush.Dispose()

    $ringPen = New-Object Drawing.Pen([Drawing.Color]::FromArgb(150, 255, 255, 255), 1)
    $graphics.DrawEllipse($ringPen, 14, 14, 56, 56)
    $ringPen.Dispose()

    $font = New-Object Drawing.Font("Microsoft YaHei UI", 13, [Drawing.FontStyle]::Bold)
    $textBrush = New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(244, 240, 232))
    $format = New-Object Drawing.StringFormat
    $format.Alignment = [Drawing.StringAlignment]::Near
    $format.LineAlignment = [Drawing.StringAlignment]::Center
    $graphics.DrawString([string]$def.title, $font, $textBrush, (New-Object Drawing.RectangleF(92, 0, 120, 84)), $format)
    $format.Dispose()
    $textBrush.Dispose()
    $font.Dispose()
  })

  $LampControls += $panel
  $Form.Controls.Add($panel)
}

$Menu = New-Object Windows.Forms.ContextMenuStrip

$ShowItem = New-Object Windows.Forms.ToolStripMenuItem("显示/隐藏")
$ShowItem.Add_Click({
  if ($Form.Visible) {
    $Form.Hide()
  } else {
    $Form.Show()
    $Form.Activate()
  }
})
$Menu.Items.Add($ShowItem) | Out-Null

$SoundItem = New-Object Windows.Forms.ToolStripMenuItem("声音提醒")
$SoundItem.Checked = $SoundsEnabled
$SoundItem.CheckOnClick = $true
$SoundItem.Add_Click({
  $script:SoundsEnabled = $SoundItem.Checked
  Save-Settings
})
$Menu.Items.Add($SoundItem) | Out-Null

$IdleItem = New-Object Windows.Forms.ToolStripMenuItem("显示空闲任务")
$IdleItem.Checked = $ShowIdleTasks
$IdleItem.CheckOnClick = $true
$IdleItem.Add_Click({
  $script:ShowIdleTasks = $IdleItem.Checked
  $script:TaskListSignature = ""
  $script:StateDirty = $true
  Save-Settings
})
$Menu.Items.Add($IdleItem) | Out-Null

$Menu.Items.Add((New-Object Windows.Forms.ToolStripSeparator)) | Out-Null
$ExitItem = New-Object Windows.Forms.ToolStripMenuItem("退出")
$ExitItem.Add_Click({ $Form.Close() })
$Menu.Items.Add($ExitItem) | Out-Null
$Form.ContextMenuStrip = $Menu

$Tray = New-Object Windows.Forms.NotifyIcon
$Tray.Icon = [Drawing.SystemIcons]::Information
$Tray.Text = "Codex 指示灯"
$Tray.Visible = $true
$Tray.ContextMenuStrip = $Menu
$Tray.Add_DoubleClick({
  $Form.Show()
  $Form.Activate()
})

$Form.Add_Resize({
  if ($Form.WindowState -eq [Windows.Forms.FormWindowState]::Minimized) {
    $Form.Hide()
  }
})

$SessionWatcher = $null
if (Test-Path -LiteralPath $CodexSessionsRoot) {
  $SessionWatcher = New-Object IO.FileSystemWatcher($CodexSessionsRoot, "rollout-*.jsonl")
  $SessionWatcher.IncludeSubdirectories = $true
  $SessionWatcher.NotifyFilter = [IO.NotifyFilters]::LastWrite -bor [IO.NotifyFilters]::FileName
  $SessionWatcher.SynchronizingObject = $Form
  $SessionWatcher.Add_Changed({ $script:StateDirty = $true })
  $SessionWatcher.Add_Created({ $script:StateDirty = $true })
  $SessionWatcher.Add_Renamed({ $script:StateDirty = $true })
  $SessionWatcher.EnableRaisingEvents = $true
}

New-Item -ItemType Directory -Force -Path $SessionStateDir | Out-Null
$HookStateWatcher = New-Object IO.FileSystemWatcher($SessionStateDir, "*.json")
$HookStateWatcher.IncludeSubdirectories = $false
$HookStateWatcher.NotifyFilter = [IO.NotifyFilters]::LastWrite -bor [IO.NotifyFilters]::FileName
$HookStateWatcher.SynchronizingObject = $Form
$HookStateWatcher.Add_Changed({ $script:StateDirty = $true })
$HookStateWatcher.Add_Created({ $script:StateDirty = $true })
$HookStateWatcher.EnableRaisingEvents = $true

$Timer = New-Object Windows.Forms.Timer
$Timer.Interval = 300
$Timer.Add_Tick({
  try {
    $now = Get-Date
    $sinceMonitor = ($now - $script:LastMonitorAt).TotalSeconds
    if (($script:StateDirty -and $sinceMonitor -ge 3) -or $sinceMonitor -ge 30) {
      $script:LastMonitorAt = $now
      $script:StateDirty = $false
      $observed = Get-CodexObservedState
      $effective = Get-EffectiveState -Observed $observed -Now $now
      Set-DisplayState -Mode ([string]$effective.mode) -Detail ([string]$effective.detail) -UpdatedAt $now.ToUniversalTime().ToString("o")
      Update-TaskList -Tasks @($effective.tasks)
      $trayText = "{0}: {1}" -f $ModeText[[string]$effective.mode], [string]$effective.detail
      $Tray.Text = $trayText.Substring(0, [Math]::Min(63, $trayText.Length))
    }
  } catch {
    $Status.Text = "异常  ·  cannot read state"
  }
})

$Form.Add_Shown({
  Read-LightState
  [ordered]@{
    pid = $PID
    startedAt = (Get-Date).ToUniversalTime().ToString("o")
  } | ConvertTo-Json | Set-Content -LiteralPath $ReadyPath -Encoding UTF8
  $Timer.Start()
})

$Form.Add_FormClosing({
  $Timer.Stop()
  $Tray.Visible = $false
  $Tray.Dispose()
  if ($SessionWatcher) {
    $SessionWatcher.Dispose()
  }
  if ($HookStateWatcher) {
    $HookStateWatcher.Dispose()
  }
  Remove-Item -LiteralPath $ReadyPath -Force -ErrorAction SilentlyContinue
  if ($SingleInstanceMutex) {
    $SingleInstanceMutex.ReleaseMutex()
    $SingleInstanceMutex.Dispose()
  }
})

if ($SmokeTest) {
  foreach ($lamp in $LampControls) {
    $bitmap = New-Object Drawing.Bitmap($lamp.Width, $lamp.Height)
    $bounds = New-Object Drawing.Rectangle(0, 0, $lamp.Width, $lamp.Height)
    $lamp.DrawToBitmap($bitmap, $bounds)
    $bitmap.Dispose()
  }
  Write-Output "smoke-ok"
  return
}

[Windows.Forms.Application]::EnableVisualStyles()
[Windows.Forms.Application]::Run($Form)














