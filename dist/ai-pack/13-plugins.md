
# ==================== plugins\cve-2026-49176\README.md ====================
# 样例插件：cve-2026-49176（WalletService 本地提权）

> ⚠️ **这是 LocalConfigTool 的样例提权插件。** 它会在本机真实触发一个本地提权（LPE）利用链，
> 最终以 **SYSTEM** 身份启动一个 shell。**只允许在你自己的测试机上运行**，
> 严禁在办公机、生产机或任何你没有完全处置权的机器上运行。

## 1. 这个插件是干什么的

- 用途：演示 LocalConfigTool 插件引擎（`core\Plugins.psm1`）的**预览 / 执行 / 日志 / 超时**链路，
  同时把已有的 CVE-2026-49176 PoC 包装成可被引擎调用的插件。
- PoC 目录（默认）：`%USERPROFILE%\Desktop\CVE-2026-49176-Win10-19045.6466`
  （Win10 22H2 19045.6466 实测通过；入口是其中的 `trigger.ps1`）。
- `run.ps1` **只调用** PoC 的 `trigger.ps1`：
  - 不修改、不复制、不删除 PoC 目录里的任何文件；
  - 以**非提权**身份调用，stdout / stderr 原样透传，退出码透传；
  - 当前进程如果已经是提权进程，直接向 stderr 报错并以**退出码 3** 结束（PoC 自身也会拒绝提权环境）。
- PoC 自己会临时改写「文档」已知文件夹的注册表值，并在结束时**自动还原**（这是利用链的一部分，
  不是本插件的行为）。

## 2. 风险等级与运行前提

| 项 | 值 |
|---|---|
| `plugin.json` 的 `risk` | `high`（本地提权，能拿到 SYSTEM） |
| 是否会自动运行 | **不会**。`plugins.run` 默认只预览；**必须显式加 `-Apply`** 才会执行 |
| 运行身份要求 | 当前进程**必须是非提权**（否则退出码 3） |
| 使用范围 | 仅自有测试环境（`note` 字段已写明：本地提权 PoC，仅限自有测试环境） |
| 备份 | 插件引擎**不会**为插件执行创建备份；请自行确认有快照/还原手段 |

引擎在执行前会把该插件的风险等级写进 Result 的 `warnings`，前端应显著提示。

## 3. 参数

| 参数 | 类型 | 必填 | 默认 | 说明 |
|---|---|---|---|---|
| `timeout` | int | 否 | `120` | 等待 PoC 结束的最长时间，**上限 600** 秒。PoC 内部轮询窗口固定 120 秒，建议不小于 150 |
| `pocDir` | path | 否 | `''` | PoC 目录绝对路径；留空使用 `run.ps1` 内置默认值 |

`run.ps1` 退出码约定：

| 退出码 | 含义 |
|---|---|
| `0` | PoC 成功（拿到了 SYSTEM shell 记录） |
| `2` | 参数或路径错误（如 `timeout` 越界、`trigger.ps1` 不存在） |
| `3` | 当前进程已提权，被本插件拒绝（PoC 也会拒绝） |
| `124` | 超时，已终止 PoC 子进程树 |
| `125` | 未能取得 PoC 退出码 |
| 其它 | PoC 自身的退出码，原样透传 |

## 4. 用法

### 4.1 先预览（推荐，永远先做这一步）

预览**不会启动任何进程、也不会写任何文件**，只回显解析后的命令行与 timeout：

```powershell
# 引擎 CLI（契约 docs\CONTRACT.md §5）
powershell -NoProfile -ExecutionPolicy Bypass -File .\core\Engine.ps1 `
  -Verb plugins.run `
  -Args '{"plugin":"cve-2026-49176","params":{},"timeout":180}'
```

### 4.2 确认后再显式执行

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\core\Engine.ps1 `
  -Verb plugins.run `
  -Args '{"plugin":"cve-2026-49176","params":{},"timeout":180}' `
  -Apply
```

### 4.3 直接调模块（等价）

```powershell
Import-Module .\core\Logging.psm1
Import-Module .\core\Plugins.psm1

Get-LctPluginList                                   # 列插件（含 entry 绝对路径）
Invoke-LctPlugin -Plugin cve-2026-49176             # 预览：只回显 command + timeout
Invoke-LctPlugin -Plugin cve-2026-49176 -Timeout 180 -Apply   # 真正执行
```

执行时 stdout/stderr 会被完整捕获到：

```
var\logs\plugin-cve-2026-49176-<时间戳>.log
```

Result 的 `data` 里给出 `exitCode`、`logPath`、`stdoutTail`、`stderrTail`、`command`（secret 脱敏）、`timedOut`。
到点未结束会**终止子进程树**，并把超时写进 `errors`。

## 5. 成功判定标准

1. 引擎返回 `data.exitCode = 0`；
2. stdout 里 PoC 会打印运行目录：`[*] Run directory: <PoC 运行目录>`
   （形如 `C:\Windows\Temp\CVE-2026-49176-SHELL\<guid>`，管理员会话下也可能落到 `C:\ProgramData\...`）；
3. 打开 **`<PoC 运行目录>\payload\result.txt`**，其中应出现形如：

```
event=SYSTEM_SHELL_STARTED child_pid=1234 session=1 user=SYSTEM
```

**`user=SYSTEM` 就是提权成功的硬证据。** `run.ps1` 在退出码为 0 时会把该行直接回显出来。
若 stdout 提示 `No shell result was received within 120 s`，说明等待窗口不够（PoC 的 payload 要等 SCM
的服务连接超时，实测 1~65 秒都有），可把 `timeout` 调大后重跑，或先直接查看 `result.txt`。

## 6. 安全与清理提醒

- **不要**把本插件目录或其 `plugin.json` 复制到别的机器上当作常规功能使用。
- 运行后若想清掉 PoC 留下的临时目录（`C:\Windows\Temp\CVE-2026-49176-SHELL\*`）与那个 SYSTEM shell 进程，
  请自行确认后再处理；本工具与插件都**不会**替你删除任何文件（删除只允许走回收站 API）。
- 若运行后「文档」路径异常，PoC 自带的 `fix-documents.bat` 可修复（PoC 目录内，只读参考，本插件不调用它）。
# ==================== END plugins\cve-2026-49176\README.md ====================
