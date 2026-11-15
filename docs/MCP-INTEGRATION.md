# MCP 接入指南

> **本文件是参考材料。项目入口在 [`README.md`](../README.md)（自包含，读完它就知道项目是什么）。**


> **本项目的主入口是 MCP，不是 UI。**
>
> 引擎（88 个 verb）→ MCP 服务器（4 个工具）→ 任意 MCP 宿主（DSH / Claude Desktop / Cursor / 自己写的程序）。
>
> 这份文档给你**怎么接**，以及**一个会让它崩溃的坑**。

---

## 一、实测结论（2026-11-15）

用 **`@modelcontextprotocol/sdk` 1.29.0** 的官方 Client 实测：

```
CONNECTED in 1907ms
serverInfo: {"name":"local-config-tool","version":"1.0.0"}
tools (4): lct_manifest / lct_status / lct_plan / lct_call
lct_manifest: isError=false, 完整 JSON 解析成功
lct_status:   {"ok":true,"verb":"capability.status",...}
=== ALL OK ===
```

**协议 `2024-11-05` 被 SDK 1.29.0 接受**（向后兼容），不需要升级也能用。

---

## 二、★ 推荐用 `pwsh.exe`（但 `powershell.exe` 不是绝对不能用）

> **2026-11-15 重启后修正**：下面这些崩溃**只在"污染态"下复现**，重启后
> `powershell.exe` 在 node spawn 下实测 `exitCode: 0`、正常返回 `ok-A`。
> 所以这不是"powershell.exe 不能用"，而是"**污染态下它会崩，而 pwsh 不会**"。
>
> **仍然推荐 pwsh**：理由是"减少变量"（多一个不受污染影响的运行时），不是"只有它能用"。

**同一个服务器，两种启动方式，结果完全不同**：

| 启动方式 | 结果 |
|---|---|
| `powershell.exe -File McpServer.ps1`（**污染态**） | **进程崩溃 `0xC0000005` (ACCESS_VIOLATION)** |
| `powershell.exe -Command "& '...'"` | 崩溃 |
| `cmd /c powershell.exe ...` | 崩溃 |
| `powershell.exe -File McpServer.ps1`（**干净状态**） | 正常（实测 `exitCode: 0`） |
| **`pwsh.exe -File McpServer.ps1`** | **始终正常（推荐）** |

**为什么**：

Node 的 `child_process.spawn` 用 `CreateProcess` + **匿名管道**配 stdin/stdout。
**Windows PowerShell 5.1 的 `[Console]::In.ReadLine()` 在管道（非交互）环境下有缺陷**，
会把进程打成 `0xC0000005`。**PowerShell 7 (`pwsh`) 没有这个问题**。

**验证**：`pwsh.exe` 路径 `C:\Program Files\PowerShell\7\pwsh.exe`（实测 7.6.3）。

> **注意**：崩过之后，该会话里所有 `powershell.exe -File` 调用都会报 `Cannot dot-source`
> （连空脚本都挂），直到重启才恢复 —— 所以别把这种"污染态"当成独立 bug（见 PITFALLS §2.12）。
>
> **任何 MCP 宿主（DSH / Claude Desktop / Cursor）走的都是 node spawn 这条路** ——
> 所以**一律用 `pwsh.exe`**。

---

## 三、DSH 配置（✅ 2026-11-15 已接入本机）

> **本机状态**：已写入 `~/.dsh/profiles/desktop/cordis.patch.yml`
> （备份：`cordis.patch.yml.bak-localconfig-mcp-20261115-135504`）。
> **重启 DSH 后生效**，工具名会是 `mcp__localconfig__lct_manifest` 等。
>
> **回滚**：把备份文件复制回去，重启 DSH。

## 三、DSH 配置

DSH 的 MCP 客户端是 `@deepseek-ai/dsh-mcp-client`，配置写在 profile 的 `cordis.patch.yml` 里。

**位置**：`~/.dsh/profiles/<profile>/cordis.patch.yml`（当前是 `desktop`）

**加一段 `- insert:`**：

```yaml
# ── LocalConfigTool（BYOVD 驱动分析 + 系统配置，88 个 verb / 4 个 MCP 工具）──
- insert:
    - id: mcp-localconfig
      name: '@deepseek-ai/dsh-mcp-client'
      config:
        command: C:\Program Files\PowerShell\7\pwsh.exe
        args:
          - -NoProfile
          - -ExecutionPolicy
          - Bypass
          - -File
          - C:\Users\时\Desktop\LocalConfigTool\tools\McpServer.ps1
```

**注意**：
- **`command` 必须是 `pwsh.exe`**（见第二节）
- 路径含中文（`C:\Users\时\...`）**实测没问题**（Node 走 UTF-8）
- 改完 `cordis.patch.yml` 需要重启 DSH（或按 profile 热加载机制）

---

## 四、其他宿主的配置

### Claude Desktop（`claude_desktop_config.json`）

```json
{
  "mcpServers": {
    "localconfig": {
      "command": "C:\\Program Files\\PowerShell\\7\\pwsh.exe",
      "args": [
        "-NoProfile", "-ExecutionPolicy", "Bypass",
        "-File", "C:\\Users\\时\\Desktop\\LocalConfigTool\\tools\\McpServer.ps1"
      ]
    }
  }
}
```

### Cursor（`~/.cursor/mcp.json`）

格式同上（`mcpServers`）。

### 自己写的程序

用官方 SDK：

```js
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';

const transport = new StdioClientTransport({
  command: 'pwsh.exe',        // ★ 不是 powershell.exe
  args: ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', '<path>/McpServer.ps1'],
});
const client = new Client({ name: 'my-host', version: '1.0.0' }, { capabilities: {} });
await client.connect(transport);

const tools = await client.listTools();               // 4 个
const r = await client.callTool({ name: 'lct_status', arguments: {} });
```

---

## 五、暴露的 4 个 MCP 工具

| 工具 | 作用 | 为什么需要它 |
|---|---|---|
| `lct_manifest` | 能力清单：88 个 verb 的 `mutating` / `needsElevation` / `blockedNow` + 预置流程 + 安全规则 | **AI 先调它才知道"现在能做什么"** |
| `lct_status` | 权限画像：`isAdmin` / `integrityLevel` / `canLoadDriver` | 判断"该不该尝试需要管理员的动作" |
| `lct_plan` | 一句话目标 → 有序步骤 + 为第一个写步骤发一次性确认短语 | **顺序不能猜**（比如提权必须在加载驱动之前） |
| `lct_call` | 执行 verb；`mutating` + `apply=true` **必须**带人给的 `confirm` 短语 | **人在回路**的唯一落点 |

**为什么不是"把 88 个 verb 全暴露成 88 个工具"**：

MCP 宿主会把每个工具的 schema 塞进上下文。88 个 verb ≈ 几万 token ——
**对"改代码"这类任务，工具清单会挤爆上下文**。

所以设计成 **4 个工具 + 渐进披露**：
AI 先 `lct_manifest` 拿到清单（**它自己决定要不要读全**），再 `lct_call` 具体调。

---

## 六、为什么"UI 不是必需的"

这个项目有 3 个入口，**优先级应该是**：

| 入口 | 定位 | 必要性 |
|---|---|---|
| **MCP** | **主入口** —— 被 DSH / Claude / Cursor / 任何程序集成 | **核心** |
| 命令行（`engine.cmd`） | 调试 / 脚本 / CI | 必要（测试靠它） |
| **Java UI** | **可选** —— 给"想看图"的人 | **可降级** |

**理由**：

1. **MCP 才是"工具"的形态** —— 它被集成，而不是独立运行
2. **UI 的维护成本高**（Java + 7 页 + 每次改 verb 都要同步）
3. **但 UI 有不可替代的场景** —— 批量分诊的表格、驱动分析的报告、`vm.matrix` 的矩阵视图，
   **这些用文本看很难受**

**所以建议**：
- **MCP 做成一等公民**（配置、文档、测试优先）
- **UI 保留但不作为交付标准**（坏了不影响主链路）

---

## 七、自检

想确认能不能接，跑这个（不需要 DSH）：

```powershell
# 用官方 SDK 连一次
cd ~/.dsh/profiles
node mcp-compat-test.mjs
```

或者**最原始的方式**（手发 JSON-RPC）：

```powershell
# 用 .NET 的 ProcessStartInfo（这个方式 powershell.exe 也能跑，因为不是 node spawn）
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = 'pwsh.exe'
$psi.Arguments = '-NoProfile -File "C:\Users\时\Desktop\LocalConfigTool\tools\McpServer.ps1"'
$psi.UseShellExecute = $false
$psi.RedirectStandardInput = $true
$psi.RedirectStandardOutput = $true
$p = [Diagnostics.Process]::Start($psi)
$p.StandardInput.WriteLine('{"jsonrpc":"2.0","id":1,"method":"tools/list"}')
$p.StandardInput.Close()
$p.StandardOutput.ReadToEnd()
```
