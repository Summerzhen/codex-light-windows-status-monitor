# Codex Light - Windows Codex Status Monitor / Codex 指示灯

Codex Light 是一个 Windows 桌面端 Codex 状态监控工具，用红黄绿三盏灯实时显示
Codex agent 的思考、执行、等待审核和异常状态。它适合想在本地桌面、系统托盘或
多任务工作流里快速查看 Codex 运行状态的用户。

关键词：Codex status monitor, Codex hooks, Codex desktop light, Windows agent monitor,
Codex 指示灯, Codex 状态监控, Codex 桌面提醒, AI agent 状态灯。

一个 Windows 桌面小软件，只有三个灯：

- `思考`：Codex 收到新任务、正在规划。
- `执行`：Codex 正在编辑文件、运行命令或测试。
- `等你`：Codex 已经停住，等待继续、审核、确认、输入，或发生异常。

颜色按交通灯：

- 红灯：等你 / 异常
- 黄灯：思考
- 绿灯：执行

窗口也是竖向交通灯布局：上红、中黄、下绿。

状态变化时会播放 Windows 系统提示音。

## 运行

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Start-CodexLight.ps1
```

也可以双击 `Start-CodexLight.bat`。

窗口默认置顶。左侧三盏灯显示所有任务的汇总状态，右侧列表为每个最近任务显示
独立的状态灯、任务名和所属项目。不同任务可以同时分别显示红、黄、绿或灰色，
不会再被压缩成同一个状态。

最小化后窗口进入系统托盘；
双击托盘图标可恢复窗口，右键菜单可以显示/隐藏、开关声音或退出。
空闲任务默认折叠，可在右键菜单勾选 `显示空闲任务`。双击任务名称会把对应
Codex 任务 ID 复制到剪贴板。

程序使用单实例锁，重复启动不会打开多个交通灯窗口。

窗口使用文件变化监听来追踪 `~\.codex\sessions` 下的 rollout 日志；只有文件发生
变化时刷新，静止时每 30 秒做一次兜底检查。扫描只读取文件尾部，并缓存没有变化
的任务，不会把整个大型日志载入内存。任何项目/任务窗口近期还在写入都会点亮 `执行`。
这比只依赖 hooks 更接近 Codex 侧边栏里的旋转状态。

启动日志在 `data/start.log`，如果窗口没出现，先看这里。

## 自动状态逻辑

这个逻辑参考 Codex hooks 的事件语义：

- `SessionStart` -> `待命`
- `UserPromptSubmit` -> `思考`
- `PreToolUse` / `PostToolUse` -> `执行`
- `PermissionRequest` -> `等你`
- `Stop` -> `等你`
- 全局 rollout 日志近期写入 -> `执行`
- queued follow-up / interrupted / approval 尾部事件 -> `等你`

`Stop` 不是“正在执行”，通常是本轮输出停住，等你继续、审核或输入。

多任务聚合的优先级是：

1. 明确需要批准 / queued follow-up
2. 至少一个任务正在执行
3. 已完成、等待查看
4. 全部空闲

因此，一个旧任务的“已完成”不会再盖住另一个正在运行的任务。

逐任务列表的颜色含义：

- 红色：该任务需要批准、输入，或已完成等待查看
- 黄色：该任务已经开始，正在思考且尚未调用工具
- 绿色：该任务正在调用工具、执行命令或编辑文件
- 灰色：该任务近期没有活动

## 从命令测试状态

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\hooks\codex-light-hook.ps1 thinking "new prompt"
powershell -NoProfile -ExecutionPolicy Bypass -File .\hooks\codex-light-hook.ps1 working "editing files"
powershell -NoProfile -ExecutionPolicy Bypass -File .\hooks\codex-light-hook.ps1 waiting "review or continue"
powershell -NoProfile -ExecutionPolicy Bypass -File .\hooks\codex-light-hook.ps1 done "complete"
```

状态保存在 `data/state.json`，桌面窗口每 300ms 读取一次。

带 `session_id` 的 Hook 状态会分别保存在：

```text
data/session-states/<session-id>.json
```

主程序只会把状态合并到对应任务，不会用一个任务的 Hook 结果覆盖其他任务。

## 接到 Codex hooks

安装到用户层 Codex hooks：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\install-user-hook.ps1
```

安装脚本会把本项目的 handler 合并到 `~\.codex\hooks.json`，保留已有 Hook，
并在修改前创建带时间戳的备份。重复安装不会重复注册同一 handler。

Codex 会要求你审查并信任新 hook；按官方文档，非托管 hooks 在信任前会被跳过。

卸载本项目的 Hook：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\uninstall-user-hook.ps1
```

卸载只移除指向本项目脚本的注册，不删除其他 Hook。

`examples/hooks.example.json` 是同等配置的示例版，方便查看或手动合并。

## 测试

运行完整的本地状态测试：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-CodexLight.ps1
```

运行界面烟雾测试：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\CodexLight.ps1 -SmokeTest
```

测试覆盖并发任务优先级、批准请求、完成待查看、空闲、Hook 事件映射，
逐 session 状态隔离，以及 Hook 安装和卸载时保留用户已有配置。

性能探测：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\CodexLight.ps1 -PerformanceProbe
```

## 网上参考

这版借鉴的是“状态可视化”的思路，不做外接硬件：

- OpenAI x Work Louder 的 Codex Micro 用发光键提示 agent 忙碌、完成、需要关注等状态：<https://openai.com/supply/co-lab/work-louder/>
- Work Louder 的产品页强调用实体按键监控 Codex agents 状态：<https://worklouder.cc/codex-micro>
- 官方 Codex hooks 文档说明 hooks 是 Codex 的扩展机制，适合把生命周期事件接到本地脚本：<https://learn.chatgpt.com/docs/hooks>
