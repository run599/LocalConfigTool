
# ==================== docs\MCP-INTEGRATION.md ====================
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
          - <项目根>\tools\McpServer.ps1
```

**注意**：
- **`command` 必须是 `pwsh.exe`**（见第二节）
- 路径含中文（`C:\Users\<you>\...`）**实测没问题**（Node 走 UTF-8）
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
        "-File", "<项目根>\\tools\\McpServer.ps1"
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
$psi.Arguments = '-NoProfile -File "<项目根>\tools\McpServer.ps1"'
$psi.UseShellExecute = $false
$psi.RedirectStandardInput = $true
$psi.RedirectStandardOutput = $true
$p = [Diagnostics.Process]::Start($psi)
$p.StandardInput.WriteLine('{"jsonrpc":"2.0","id":1,"method":"tools/list"}')
$p.StandardInput.Close()
$p.StandardOutput.ReadToEnd()
```
# ==================== END docs\MCP-INTEGRATION.md ====================

# ==================== docs\history\ANALYSIS-ROADMAP.md ====================
# 驱动分析的现状、粗糙程度与演进方向

> **本文件是历史日记（933 行），不是入口，也不是使用文档。入口在 [README.md](../README.md)。**


> **⚠ 这是历史演进记录（日记），不是使用文档。**
>
> 它记录的是"怎么从覆盖率 5.6% 走到 18 个精确码"的真实过程 —— 包括走过的弯路和错误结论。
> 里面有些**阶段性结论已被推翻**（比如某些"系统混淆"的判断其实是自己的读法错）。
>
> **要看现状**：`README.md` + `docs/WORKFLOW.md`
> **要看坑**：`docs/PITFALLS.md`
> **本文档的价值**：理解"为什么最终选了这条路"，以及哪些弯路不值得再走一遍。
>


> **本文回答三个问题**：当前的驱动分析能力有多粗糙（可量化）、为什么粗糙、接下来该往哪走。
> **本文不包含**：具体实现（在 `core\DriverProfiles.psm1` / `core\DriverAudit.psm1`）、VM 方案细节、反汇编方案（明确不做，见 §6）。

---

## 0. 结论先行

1. **静态分析（`driver.profile.draft` / `driver.batch.scan`）是粗筛，不是判定。** 它的精度只够"把 500 个缩到 25 个"，不够说"这个有漏洞"。
2. **动态验证（`driver.use` + `ctl.send`）才是判定。** "我发了命令，它执行了"是事实；"我看了代码觉得没校验"是猜测。
3. **所以：静态粗糙不致命，动态能力才是这个项目的护城河。**
4. **当前最大的缺口不是精度，是"精度测试"** —— 24 道门禁全是结构测试（ok=true / 字段齐全 / 不崩），没有一道测"判断准不准"。

---

## 1. 现状：三处可量化的粗糙

### 1.1 IOCTL 候选 = 字节模式匹配，完全不看控制流

```powershell
# core\DriverProfiles.psm1 L1612
$rxCmp = [regex]'\x3D[\s\S]{4}|\x81[\xF8-\xFF][\s\S]{4}|...'
```

扫描机器码里像 `CMP reg, imm32` 的字节，把那个立即数当 IOCTL 码。这意味着：

- 不知道这个常量**是否真的被用于 dispatch 比较**
- 不知道这个函数**是否从 `IRP_MJ_DEVICE_CONTROL` 可达**
- 实测：`acpi.sys` 64 个候选、`rtcore64` 6 个候选，**tier 全是 `possible`** —— 分层规则实际没起到区分作用

**这不是"分析"，是"找长得像的东西"。**

### 1.2 `confidence` 的权重是拍的，且各项高度相关

```
0.10 基础 + 0.15 PE解析 + 0.10 导入表 + 0.05 内核API
+ 0.08 设备名 + 0.15 xref + 0.20 高可信IOCTL + 0.05 输入提示
```

- **没有任何校准依据**（没跑过 ground truth）
- `PE 解析成功 → 导入表 → 有内核 API` 是几乎必然的链条，**同一件事计了三次分**
- 结果：`0.63` vs `0.68` 的差距**不反映危险度**，只反映"文件结构完整度"

### 1.3 【已修】IOCTL 候选的 tier 分层其实从未生效（符号 bug）

`$imm` 是 `uint32`（正数），旧代码 `$high = $imm64 -band 0xF0000000` 算出来是 `+2147483648`；
而比较用的字面量 `0x80000000` 在 PowerShell 里是 **Int32 = -2147483648**。
**符号不一致 → 永远不相等**，于是所有候选都掉进 `possible`，`likely` 分支形同虚设。

- 修前实测：`acpi.sys` 64 个候选 **全 possible**、`rtcore64` 6 个 **全 possible**
- 修法：改用高 4 位判断（`($imm -shr 28) -band 0xF ∈ {8,9,A,C}` + DeviceType 合理 + Function 非 0），绕开符号问题
- 修后实测：`rtcore64` 2 likely / 5 possible，`acpi` 14 likely / 50 possible

> **附：签名统计经实测是正确的。** `acpi.sys` / `ntfs.sys` / `tcpip.sys` 批量扫均返回 `Valid` + `microsoft-signed`。
> 早期本文里"批量路径读空签名"的判断是基于旧版本数据的**误判**，已纠正——这也是"没有精度测试就容易误判"的实例。

### 1.5 【踩坑】OrderedDictionary 的键不在 `PSObject.Properties` 里

`profile` 和 `presets` 解析出来都是 `OrderedDictionary`。对它取 `PSObject.Properties.Name`
拿到的是**字典自身的属性**（`Count` / `Keys` / `Values` / `IsReadOnly`…），**不是字段名**。

后果：`Get-LctProbeProp $prof 'actions'` 永远返回 `$null`，表现为"profile 里没有 actions"。

修法：先判 `$Bag -is [System.Collections.IDictionary]`，用 `$Bag.Contains($Name)` + `$Bag[$Name]` 取值。
遍历同理（用 `.Keys`，不要用 `.PSObject.Properties`）。

### 1.4 `confidence` 度量的是"分析完整度"，不是"危险度"

修完 tier 后暴露一个更根本的问题：

| 驱动 | confidence | 实际情况 |
|---|---|---|
| `rtcore64.sys` | **0.83** | 真有任意内核读漏洞 |
| `acpi.sys` | **0.93** | 正常系统驱动 |
| `ntfs.sys` | **0.93** | 正常系统驱动 |

**正常驱动分更高**——因为它文件大、导入表完整、设备名多、xref 多。
`confidence` 度量的是"我把它看懂了多少"，**不是"它有多危险"**。

修法：新增独立的 `riskScore`（只由危险信号构成），`triage` 改用它判定：

```
criticalDevice（暴露物理内存）   +0.60
likely IOCTL 数量                +0.05 × N（上限 +0.20）
命中已知样本                     +0.10
系统自带驱动（System32\drivers）  -0.20
```

修后实测：

| 驱动 | riskScore | confidence | triage |
|---|---|---|---|
| `rtcore64.sys` | **0.8** | 0.83 | **investigate** |
| `acpi.sys` | 0.2 | 0.93 | weak |
| `ntfs.sys` | 0.2 | 0.93 | weak |

**顺序正确了。** 两个指标各司其职：`confidence` 说明分析可靠性，`riskScore` 说明危险度。

---

## 2. 为什么会粗糙：不是技术不够，是开发方式

| 现实 | 后果 |
|---|---|
| **任务驱动**：功能"能跑通 + 门禁过"就算完成 | 精度无人验收 |
| **24 道门禁全是结构测试** | **没有一道测判断准确率** |
| **没有 ground truth**（无标注驱动集） | 所有权重、阈值都是猜的 |
| **广度优先**：69 个 verb | 每个都是浅实现 |

**"门禁全绿" ≠ "判断准确"。** 这是当前最危险的状态：项目看起来质量很高（24 道门禁全过），但它验证的是"功能存在"，不是"结论正确"。

---

## 3. 对"漏洞分析"定位的影响

用粗糙的静态分析直接冒充漏洞判定，会出现：

| 失效 | 原因 |
|---|---|
| **漏报** | 真正的入口可能是 `MOV` 而非 `CMP`，提取不到 |
| **误报** | 正常功能驱动的 IOCTL 被当危险（不看控制流） |
| **不可解释** | `0.63` 说不出为什么，无法申诉也无法复核 |

用户如果拿这个结果去筛驱动，**会被误导**——这比"没有工具"更糟。

---

## 4. 关键判断：动态验证绕过静态粗糙

| 静态分析（粗糙） | 动态验证（不依赖静态精度） |
|---|---|
| "猜这个常量是 IOCTL 码" | **直接把码发过去，看有没有反应** |
| "猜这个设备名是入口" | **枚举 `\Device\` 下的对象，逐个试打开** |
| "猜参数结构" | **发畸形包，看崩不崩 / 越不越界** |

**fuzzing 的本质就是"不需要精确知道，发一堆过去看哪个有反应"。**

`ERROR_INVALID_FUNCTION` = 不认这个码；`ERROR_INVALID_PARAMETER` = 认了但参数不对；返回数据 = 通了；蓝屏 = 校验缺失的铁证。

**IOCTL 码甚至可以暴力枚举**：从驱动常量里提取一批候选码 → 全发一遍看哪个返回不是 `ERROR_INVALID_FUNCTION`。**这一步不需要任何静态精度。**

---

## 5. 修正清单

### 5.1 该修（粗糙直接造成的硬伤）

| # | 项 | 说明 | 成本 | 状态 |
|---|---|---|---|---|
| 1 | ~~签名统计 bug~~ | 实测无误（早期文档误判），无需修 | — | ✅ 已核实 |
| 2 | **IOCTL 候选 tier 分层** | 真 bug：符号不一致导致全掉 `possible`；已改用高 4 位判断 | 1 小时 | ✅ **已修** |
| 3 | **`confidence` / `riskScore` 分离** | confidence 测分析完整度、riskScore 测危险度；triage 改用 riskScore | 半天 | ✅ **已做** |
| 4 | **ground truth 校准** | 22 个 CVE 驱动哈希（LOLDrivers CSV）+ 30 个系统驱动做基线；实测安全驱动 riskScore ≤ 0.2、rtcore64 = 0.8，阈值 0.4 有 2 倍边际 | 半天 | ✅ **已做** |
| 5 | **精度门禁** | `tests\DriverAccuracyTest.ps1`（11 断言）：零假阳性 / 真阳性 / ground truth 合法 / 阈值自洽 / 已知样本命中 / 不刷屏 | 半天 | ✅ **已做（第 25 道门禁）** |

### 5.2 不该修（动态验证会绕过）

- 反汇编器（不需要）
- 精确控制流 / 数据流分析（不需要）
- 完美的设备名自动发现（枚举 + 逐个试打开就够）

### 5.3 该补（当前完全缺失）

**精度测试**：门禁里加一道"用 ground truth 跑分类，准确率必须 ≥ 阈值"。

> 没有这道，永远不知道粗糙到什么程度；有了它，粗糙程度变成一个**可观测的数字**，而不是"感觉"。

---

### 5.4 第一版校准结果（2026-11-12 实测）

**ground truth 构成**：
- 已知安全：30 个微软签名系统驱动（`%SystemRoot%\System32\drivers`，零风险）
- 已知有洞：22 个 CVE 驱动哈希（LOLDrivers CSV，`tests\fixtures\accuracy\known-cve-sha256.txt`）
- 本地真样本：`rtcore64-01aa278b.sys`（之前实测过 kread 成功读回内核 MZ）

**实测分布**：

| 对象 | riskScore | 判定 |
|---|---|---|
| 30 个系统驱动 | max **0.2**（32 个里 30 个都是 0.2） | 全部 benign/weak |
| `rtcore64.sys` | **0.8** | investigate |

**结论**：
- 假阳性 = **0**（系统驱动无一 ≥ 0.4）
- 阈值 0.4 有 **2 倍安全边际**（安全上限 0.2，真漏洞 0.8）
- 分界自洽：`<0.15` benign / `0.15-0.4` weak / `≥0.4` investigate（门禁 ACC-4 校验）

**诚实的局限**：
- 召回率**未验证**——只有 1 个本地真样本（rtcore64）。22 个 CVE 哈希目前只用于"如果本地恰好有这些文件则必须被判高危"，**没有下载它们的二进制**（避免杀软拦截和体积成本）
- 要验证召回，需要把 22 个漏洞驱动下载到隔离环境跑一遍——**这是下一步可选动作**

### 5.5 【已完成】VM 沙箱层（driver.vm.*，2026-11-12）

**为什么必须有它**：静态分析只能猜"这可能是 IOCTL"，真正的判定是把命令发过去。但内核驱动出错 = 整机蓝屏，所以执行必须放在**一次性 VM** 里。

**落地形态**（主机编排 + guest 执行，全部走 vmrun）：

```
主机 driver.vm.*                       VM (guest)
┌────────────────────┐   vmrun 调用    ┌──────────────────────┐
│ config / status    │ ──────────────►│ guest-probe.ps1      │
│ prepare / push     │  copyFile       │  - sc create/start   │
│ probe / snapshot   │  runProgram     │  - 取 ntoskrnl 基址  │
│                    │ ◄────────────── │  - 发 IOCTL          │
└────────────────────┘  结果/超时      │  - 写 result.json    │
                                        └──────────────────────┘
```

**实测结果**（rtcore64，Win10 1809 guest）：

```
driver.vm.probe -Apply
  → verdict = ok-data    crashed = False
  → guest: device=\\.\RTCore64  ioctl=0x80002048  ret=48  err=0
  → outHex = ... 4D-5A-90-00 ...        ← MZ 头，内核内存真读出来了
```

**崩溃语义**：`runProgramInGuest` 超时 / VMware Tools 掉线 / result.json 不更新 → 判 `crash`。**崩溃是结论，不是失败。**

**踩坑（全部实测，不在 VM 里重踩一遍会白费半天）**：

| # | 坑 | 症状 | 修法 |
|---|---|---|---|
| 1 | vmrun 空密码被拒 | `does not support empty passwords` | 给账号设密码（VIX API 硬限制） |
| 2 | 中文用户名乱码 | `C:\Users\鏃禱lct` | 全部用 ASCII 路径 |
| 3 | `runProgramInGuest -File` 不生效 | 返回空、脚本没跑 | 用 `-Command "& '<path>'"` |
| 4 | `[uint32]0x80002048` 抛异常 | 所有 IOCTL 假 87 | `[Convert]::ToUInt32('80002048',16)` |
| 5 | `[UInt64]` 转内核地址抛异常 | 地址写不进 buffer | 用 `[Int64]`（位模式相同） |
| 6 | PowerShell 调 C# `out` 参数抛 | 全 -1002 | C# 返回**结果对象** |
| 7 | Defender 拦驱动加载 | `sc start 失败 225` | `Add-MpPreference -ExclusionPath`，然后**重新 push**（旧文件被隔离） |
| 8 | `ArrayList.Add()` 返回值污染 | `data` 变成 `[0,1,{...}]` | 所有 `.Add(` 前加 `$null = ` |

### 5.6 【已完成】完整变异矩阵（driver.vm.matrix，2026-11-12）

一条命令把 `ctl.variants` 生成的变异**逐个送进 VM 执行**，输出完整矩阵。

```powershell
'{"profile":"rtcore64-01aa278b","action":"kread"}' > a.json
engine.cmd -Verb driver.vm.matrix -ArgsFile a.json -Apply
```

**实测结果（rtcore64 kread，Win10 1809 guest）**：

| 变异 | 结果 | 结论 |
|---|---|---|
| `baseline` | ok-data, ret=48, 含 `4D 5A 90 00` | 功能确认，读到内核 MZ |
| `size-zero` | ok-data, 全 0 | **不检查 0 长度** |
| `size-one` | ok-data, 只回 1 字节 `4D` | 精确按请求长度返回 |
| `size-over` (5) | ok-data, 5 字节 | 不检查越界 |
| `size-max` (0xFFFFFFFF) | ok-data | **不检查 4GB 长度** |
| `addr-null` | **error, Win32=87** | **检查了 NULL 指针**（这块校验做对了） |
| `addr-low` (0x1) | **timeout 30s，VM 还活着** | **没校验低地址有效性** |

**这是"校验不完整"的动态实证**：驱动防住了 `addr == 0`，但没防 `addr == 1`。静态反汇编只能看到"有个 cmp"，动态才能看到"cmp 之后还是崩了"。

**crash 与 timeout 必须分开**（实测教训）：
- `crash` = VMware Tools 掉线，VM 真被打死
- `timeout` = 单条超时但 VM 存活（IOCTL 挂起）
- 两者都是缺陷证据，但严重程度不同，混在一起会夸大结论

**其他工程细节**：
- 每条**独立超时**（默认 60s），一条挂起不会拖死整个矩阵
- 一旦 `crash`/`timeout` 就**停止后续**（已经挂了，继续跑没意义）
- 执行前**自动刷新** guest 的 probe.ps1（踩过坑：主机脚本改了但 guest 是旧版，旧版静默忽略新参数，表现为所有变异结果一模一样）

**安全边界**：
- 密码只存 DPAPI 加密文件（`var\vm\secret.dat`），解出来只用于 `-gp`，**不写日志**
- `push`/`probe`/`snapshot` 默认只预览，`-Apply` 才执行
- **不做自动回滚**（回滚会丢弃 VM 当前状态，必须由人决定）

### 5.7 【已完成】动态结论反哺静态分诊（2026-11-13）

**问题**：`batch.scan` 的 `riskScore` 是静态猜的；`vm.matrix` 是动态实测的。两者各说各话。

**闭环**：`vm.matrix` 跑完把结论落到 `var\vm\driver-dynamic\<sha256>.json`，
`batch.scan` 扫同一个文件时读它，算出 `finalRisk`（证据级危险度）并升级 `triage`。

**反哺规则**（动态 > 静态，因为实测结论强一个数量级）：

| 动态结论 | finalRisk | triage | 含义 |
|---|---|---|---|
| `crash` / `timeout` | **1.0** | **`confirmed`** | 实测确认有缺陷，静态分不重要了 |
| `error`（畸形包被拒） | riskScore × 0.5 | investigate / weak | 驱动**有**校验，静态猜测降权 |
| `ok-data` 全成功 | min(1, riskScore+0.35) | investigate | 畸形包也照单全收 = **无校验** |
| `no-device` | 不变 | 不变 | 设备没打开，结论不适用 |

**实测闭环**：

```
driver.vm.matrix -Apply
  → 落盘 01AA278B...F1FD.json（worst=timeout，7 条结果）

driver.batch.scan（同一个 rtcore64）
  → riskScore(静态) = 0.8      ← 保留，便于对比
  → finalRisk(综合) = 1.0
  → triage = confirmed          ← 从 investigate 升级
  → reason = 「动态确认：timeout（rtcore64-01aa278b/kread）」
```

**为什么保留两个分**：`riskScore` 是静态猜测，`finalRisk` 是证据级。留着对比才能看出"静态猜得准不准"——这本身就是校准数据。

**分诊优先级**：`confirmed`（实测确认）> `investigate`（静态可疑）> `weak` > `benign`。

### 5.8 【已完成】静态模型重定位：从"判定器"到"排序器"（2026-11-13）

**触发问题**：「静态是不是太弱了？」

**用数据回答**——拆开 rtcore64 的 `riskScore = 0.8`：

| 分项 | 分值 | 性质 |
|---|---|---|
| `criticalDevice`（设备名含 PhysicalMemory） | **0.60** | 一个**字符串匹配** |
| `likelyIoctl`（正则数出 2 个候选） | 0.10 | 唯一算"分析"的部分 |
| `knownSample`（哈希命中清单） | 0.10 | **查表** |

**75% 来自字符串匹配，真正的分析只占 12.5%。**

**致命假阴性**：一个和 rtcore64 同类、但设备不叫 `PhysicalMemory`、哈希不在清单里的驱动
→ `riskScore = 0.1` → `benign` → **根本不值得看**。

**但"加危险 API 计数"是错的方向**（差点做错）。实测：

| 驱动 | 危险 API 个数 | 实际情况 |
|---|---|---|
| tcpip.sys | **3**（KeStackAttachProcess / MmProbeAndLockPages / ZwOpenProcess） | 完全正常 |
| rtcore64 | **1**（MmMapIoSpace） | 漏洞 |

**正常网络驱动比漏洞驱动更可疑**——因为那些 API 是常规操作。

**真正有区分度的是组合**（三项同时满足，是逻辑推理不是过拟合）：

```
① 导入 MmMapIoSpace（非 Ex 变体）  → 有能力映射物理内存
② 有设备名候选                    → 暴露设备给用户态（没有 = 用户态够不着 = 不可能 BYOVD）
③ 导入总数 < 4                    → 实现极简
```

实测四项完全分开：

| 驱动 | ① | ② | ③ | 判定 |
|---|---|---|---|---|
| rtcore64 | ✓ | ✓ RTCore64 | 2 | **命中** |
| amdgpio2 | ✓ | **✗ 无设备名** | 2 | 不命中 |
| amdsbs | ✓ | **✗ 无设备名** | 2 | 不命中 |
| amdpsp | ✓ | ✓ amdpsp | 2 | 命中（值得测） |
| acpi / ntfs / tcpip | ✗ | — | — | 不命中 |

**改后效果（61 个驱动实测）**：`investigate = 2`（rtcore64 + amdpsp）、`confirmed = 1`、**待测率 3.3%**。
即使把 `criticalDevice` 和 `knownSample` 都抹掉，rtcore64 仍能靠 `0.4 + 0.1 = 0.5` 判 `investigate`。

**阈值同时从 0.40 降到 0.25**：静态的 KPI 应该是**召回**不是精度——VM 里多测一个驱动 40 秒，漏掉一个漏洞的代价是无穷。

**为什么不做反汇编**（关键决策）：

| 方案 | 依赖 | 部署影响 |
|---|---|---|
| IDA Pro | 商业授权 | 不可分发 |
| radare2 | ~50MB 二进制 | 要装、要配路径 |
| Ghidra | JDK + ~500MB | 客户机没有 |
| Capstone | .dll / Python 包 | PowerShell 调不了 |

而"分析 IOCTL 分派"最低限度需要 **x86-64 指令长度解码器**（300–500 行，覆盖子集，永远不完美）。
更关键的是：**收益已被动态覆盖**——`vm.matrix` 已经在用实测拿"校验缺失"的结论（`addr-null→87`、`addr-low→timeout`），比静态推断硬。

**结论**：静态不追求"分析"，只做**排序**（决定先测谁）；判定交给动态。
将来若做反汇编，只做**可选插件**（检测到 rizin 就用，没有就降级），绝不进主路径。

### 5.9 【已完成】诚实性修正：IOCTL 候选不再参与打分（2026-11-13）

**触发**：用 rizin 实测发现 `ioctlCandidates` 是**结构性失效**，不是精度低。

**证据链**（详见 `docs/DESIGN-RIZIN.md`）：

| 检查 | 结果 |
|---|---|
| 文件里搜 `0x80002048` 小端字节 | **0 处** |
| 反汇编 33 条 `cmp` 里 | 没有它 |
| 真实分派 | `add eax,-0x80002000` + `cmp eax,0x54` + **跳转表** + `jmp rax` |
| 动态验证 | 官方码 ok-data；随机码 `0xDEADBEEF` → 87 |

**跳转表是编译器对 `switch` 的默认生成方式**，所以这个正则在整个真实驱动世界里基本没信息量。

**改了什么**：

| 位置 | 改动 |
|---|---|
| `evidence.ioctlCandidates[].xrefHint` | `heuristic` → `heuristic-cmp` |
| `evidence` 新增 | `ioctlCandidatesMethod='heuristic-cmp'`、`ioctlCandidatesReliability='low'` |
| `draft.notes` 新增 | 明确写"对跳转表分派的驱动完全失效" |
| `confidence` | IOCTL 候选 `+0.20/+0.05` → **`+0.05`**（"扫到了"是事实，但不可靠） |
| `riskScore` | likelyIoctl **不再参与打分** |
| `batch.scan` 输出 | 新增 `ioctlReliability` 字段 |

**效果对比**：

| 驱动 | 改前 riskScore | 改后 | 原因 |
|---|---|---|---|
| rtcore64 | 1.0 | **1.0** | criticalDevice 0.6 + importSignal 0.4（真信号） |
| acpi | 0.2（weak） | **0（benign）** | 0.2 全来自 14 个噪音候选 |
| ntfs | 0.2（weak） | **0（benign）** | 0.2 全来自 38 个噪音候选 |

**代价与收益**：
- 代价：静态分只剩 **3 个真信号**（`criticalDevice` / `knownSample` / `importSignal`），对大多数驱动都是 0 分，**区分度下降**
- 收益：不再用"这个驱动有 38 个 IOCTL 候选"骗自己——那是噪音

**回归锁**：`DriverBatchTest` 新增 TB-14（4 断言）——候选多的驱动 `riskScore` 必须仍为 0，且必须带 `ioctlReliability=low`。

### 5.10 【已完成】跳转表分派识别（2026-11-13）

**目标**：把 `ioctlCandidates` 从"噪音"修成"真实的 IOCTL 码范围"。

**最终方案**（不是纯 rizin，也不是纯字节扫描）：

```
① 字节扫描找锚点：movsxd reg, dword [base+reg*4] 的编码（快，全文件毫秒级）
② rizin 只反汇编锚点前 104 字节（有指令边界，准）
③ 从反汇编文本读 add/sub(eax,imm) → 基址；cmp(eax,N) → 表大小
```

**为什么不能纯字节扫描算基址**：`3B 05 00 00 8B 40` 里的 `05` 是 **ModRM 字节**，
会被误当成 `add eax, imm32`——实测把基址算成 `0xBF750000`（真值 `0x80002000`）。
**没有指令边界就必然误匹配。**

**为什么不能 rizin 全量反汇编**：实测 20KB `.text` 要 16 秒、100KB 超 90 秒。
而且**去掉 `-A` 反而慢 6 倍**（101 秒 vs 16 秒）——`-A` 先建代码边界，之后 `pD` 才快。

**性能对比**：

| 方案 | rtcore64 | 20KB 驱动 | 100KB 驱动 |
|---|---|---|---|
| rizin 全量 `pD` | 0.5s | 16s | **>90s 超时** |
| 字节锚点 + 104 字节窗口 | **336ms** | ~340ms | ~340ms |

**实测结果（rtcore64，14KB）**：

```
dispatch.hit   = True
dispatch.base  = 0x80002000
dispatch.count = 85
dispatch.range = 0x80002000..0x80002054      ← 真值（动态验证：0x80002048 = kread）
method         = bytes-anchor+rizin-window
```

**覆盖率实测（18 个"有设备名"的驱动）**：**命中 1 / 18（5.6%）**

| 情况 | 数量 | 说明 |
|---|---|---|
| 命中 | 1（rtcore64） | 有完整跳转表 |
| 有 `movsxd` 但链条不全 | 4（ntfs/tcpip/ClipSp/AppvVemgr/FsWriteBack64） | 可能用了别的分派形态 |
| 完全没有 `movsxd` | 13 | 不用 jmp-table 分派 |

**这是真实情况**：漏洞驱动通常**小而简**（rtcore64 才 14KB，只做读写内存），
功能驱动（fltMgr/ntfs/tcpip）不需要简单分派。所以能力对**目标人群**有效，但覆盖面窄。

**降级路径**：没有 rizin 时只报 `hit=true`（确认有跳转表结构）+ `degraded=true`，
**不猜基址**（`base='?'`）。**识别不出就说不知道，不编造。**

**边界验证的诚实结论（重要局限）**：

动态实测静态提取的范围边界：

| IOCTL 码 | 动态结果 |
|---|---|
| `0x80002048`（范围内，已知 kread） | **ok-data，读到 MZ** ✓ |
| `0x80002000` / `0x80002054`（范围内边界） | error 87 |
| `0x80002055` / `0x80001FFF`（范围外） | error 87 |

**87 无法区分"码不在表里"和"码在表里但参数不对"**——所以
"边界内外可区分"这个更强的验证**不成立**。
能确认的只有：**范围来自真实反汇编，且必含已知有效码**。
"范围内每个码都有有效 handler"仍需逐条动态验证。

### 5.11 【已完成】差分探测推字段布局（driver.vm.fields，2026-11-13）

**目标**：profile 的另一半——`in` 字段布局——能不能自动推出来。

**方法**（纯动态，零依赖）：
```
1. 建立 baseline（addr 用 guest 内核基址、readSize=4）
2. 逐 4 字节块改动，重发 IOCTL
3. 比较：verdict/返回值变 → 强有效；只有该块自身输出变 → 回填噪音；全不变 → padding
```

**实测（rtcore64，48 字节 payload，12 块，66.7 秒）**：

| 块 | 判定 | 对应 profile 字段 |
|---|---|---|
| offset 0 / 4 | active-weak（回填噪音） | pad0 |
| offset 8 / 12 | **masked**（被 patch 遮罩） | addr（确实是字段，但被 addr patch 覆盖） |
| offset 16 | active-weak | pad1 |
| **offset 20** | **active-strong** | **offset** ✓ |
| **offset 24** | **active-strong** | **readSize** ✓ |
| offset 28 | padding | value（可能只写不读） |
| offset 32..44 | active-weak | pad3 |

**自动推出 3/4 个真字段**（offset / readSize / addr），只有 `value` 漏掉。

## 三条血泪教训（都是踩出来的）

**① 扰动量决定生死 —— 不要用 0xFF**

第一次用 `0xFF` 扰动 `offset` 字段（20）→ 驱动按 4GB 偏移访问 → **直接 BSOD，VM 进了恢复界面**。

改成 **`+1` 温和扰动**后：同样的字段能被识别为 `active-strong`，**且不崩**。

`-Aggressive` 才用 0xFF（能探出"无边界检查"这类最严重问题，但会 BSOD）。

**② `crashed` 判定不能只看 `checkToolsState`**

BSOD 后 Windows 在重启，`checkToolsState` 可能**短暂仍报 running**。当时我们据此判定"只是挂起"，于是继续探测 → 连撞两次。

修正：超时后**多等 6 秒**复查 + 用 `vmrun list` 确认 VM 是否真的消失。

**③ 输出比较必须排除「自身回填区」**

很多 buffered IOCTL 会把整个输入结构回填到输出（rtcore64 的 out 和 in 布局完全一样）。
那样改**任何**字节都会改 outHex —— 全被判成 active。

修正：只比较该块**之外**的输出字节变了没有。真影响内容的才算 `active-strong`。

**降级保护**：
- `-SafeMode` 只探前 16 字节（相对不容易越界）
- 遇到崩溃**立刻停**（不再"尝试恢复继续"——那个假设是错的）

**局限（诚实）**：推得出「哪些偏移是字段、多宽」，推不出**语义**（是 addr 还是 size）。那个还得人命名。

### 5.12 【已完成】批量矩阵 + 崩溃自动恢复（driver.vm.batch，2026-11-14）

**目标**：从"一次测一个驱动"到"扫一个目录自动测完"。

**两件事必须解决**：

**① 任务收集**：只有**有 profile** 的驱动才可测（profile 是执行的前提）

```
-Dir <目录>       扫 .sys → 算 sha256 → 匹配 var\driver-profiles\*.json 的 target.sha256
-Profiles <id列表> 直接给 profile id（在 var\samples\ 找对应 .sys）
```

实测 `-Dir` 扫 2 个驱动 → 只有 rtcore64 有 profile，acpi **正确跳过**并说明原因。

**② 崩溃自动恢复**

```
检测到 crash → revertToSnapshot → 启动 VM → 等 tools → 重建环境 → 继续下一个
```

**踩的坑（关键）**：`revertToSnapshot` 会把 VM **关机再恢复，但不自动启动**。

实测症状：回滚后 `vmrun list` 显示 0 台在跑、`checkToolsState` 返回 **`installed`**（不是 running），后续所有 guest 操作报 `The virtual machine is not powered on`。

修法：回滚后**主动 `vmrun start <vmx> nogui`**，再等 tools（给足 3 分钟）。

**实测结果（1 个驱动，含崩溃）**：

```
总耗时 1.3 分钟
rtcore64: crashed=True  recovered=True  okData=5 error=1 timeout=1
VM: running（恢复后继续可用）
```

**恢复时间预算**：revert ~5s + start ~5s + 等 tools ~5-40s + 重建环境 ~10s ≈ **20-60 秒/次崩溃**。

**安全设计**：
- 没给 `-Snapshot` 时，崩溃**直接停**（无法把 VM 恢复到干净状态，继续只会连锁失败）
- `-MaxMinutes` 兜底（防止跑飞）
- `-MaxDrivers` 限制批量规模

**局限**：目前只有 rtcore64 一个 profile，所以批量实际只测 1 个。要真正批量，得先有更多审定过的 profile（`driver.profile.draft` + 人工确认 + `driver.vm.fields` 辅助）。

### 5.13 【已完成】破解「没 profile 就没法测」的死结（2026-11-14）

**问题**：动态能力全建好了，但只有 1 个 profile 可测。静态挑出来的驱动，正因为没 profile 而测不了。

**两条破解路径都实现了**：

**① `driver.vm.discover`（暴力扫 IOCTL 码）**

不需要任何前提，遍历码范围 + 观察响应：

| 响应 | 判定 |
|---|---|
| `ok-data` | **确定是这个码**（功能执行成功） |
| `ERROR_INVALID_FUNCTION(1)` | 确定不认这个码 |
| 其他错误码（如 1450 ERROR_NO_SYSTEM_RESOURCES） | **码有效**但调用失败（强信号） |
| `ERROR_INVALID_PARAMETER(87)` | **无法区分**"认了但参数不对"和"不认" |
| 崩溃/超时 | 该码越界/死锁（有效证据但危险） |

**候选分两档**（诚实标注不确定性）：
- `strongCandidates`：accepted / other-error / timeout
- `weakCandidates`：87 —— 可能包含被 NULL 检查掩盖的真码

**实测（rtcore64，16 码，69 秒）**：
```
0x80002040  1450（强）    0x80002048  87（弱，但这是真的 kread！）
0x8000204C  1450（强）    其余        87
```
**已知限制**：全 0 payload 会被 NULL 检查掩盖（kread 在 addr=0 时返回 87，看起来和不认码一样）。要确认弱候选得配合 `vm.fields`。

**② `driver.profile.fromprobe`（探测 → 可审定 profile）**

自动填的部分（**从 107 行降到改 3 行**）：

| 字段 | 来源 |
|---|---|
| `target.sha256` / `fileName` | 算 |
| `locate.candidates` | 静态扫（注意：是 PSCustomObject，要取 `.text`） |
| `actions[].ioctl` | 参数 / dispatch 范围 |
| `actions[].in` | 两轮差分探测 + **相邻块合并** |
| `actions[].out` | **默认不写 = in 的镜像**（实测 rtcore64 7 个字段完全一致） |
| `layout.method` | **`ioctl & 3`**（0=buffered 1=in-direct 2=out-direct 3=neither） |
| `presets` | baseline |

**两轮探测是必需的**（实测）：
```
轮 1 无 patch：payload 全 0 → 能探到 addr（addr=0 得 87，addr=1 行为变）
轮 2 有 patch：把 addr 槽位换成 guest 内核基址 → baseline 才能成功 → 探到 readSize 等
```

**自动推导 patch**：用轮 1 合并后的第一个确认字段当 patch 偏移 —— rtcore64 实测自动得到 `8:8`（正好是 addr 的正确位置和宽度）。

**相邻块合并**（关键）：探测粒度是 4 字节，一个 u64 字段会表现成两块相邻 active-strong。不合并会把 `addr(u64@8)` 拆成 `field_8 + field_12`，而且**自动推导的 patch 只剩 4 字节 → baseline 必失败**（踩过）。

**实测结果（rtcore64，117 秒，自动推导 patch）**：
```
no-patch:        strong=2  → 8/12 → 合并成 field_8 (u64)
with-patch(8:8): strong=1  → 24

生成布局: pad_0(8) + field_8(u64) + pad_16(8) + field_24(u32) + pad_28(20)
真实对照: pad0(8) + addr(u64) + pad1(4) + offset(4) + readSize(4) + value(4) + pad3(16)
```

**自动找出 addr 和 readSize**（2/5 个真字段），漏了 `offset`（改动不改变"是否 87" → 看起来像 padding）和 `value`（只写不读）。

**安全设计**：产物带 `source.needsReview=true` + `probeGenerated=true` —— **不能直接执行**，必须先人工改字段名 + 确认 risk 再删掉 needsReview。

**P3（一次性 profile，不落盘）现状**：`fromprobe` 已覆盖核心需求（探测 → 落盘 → 审定）；"完全不落盘直接测"的形态尚未实现，因为审定这一步本身就是安全边界。

### 5.14 【已完成】不再要求「人工审定」（2026-11-14，定位修正）

**用户指出一个根本问题**：

> VM 存在的意义就是「不用审定也不会出事」。要求人审定 = 要求他懂 Windows 内核 = 这恰恰是工具该消除的门槛。

**这个批评是对的，而且我错在更基础的地方** —— 查下来那套「不能直接执行」的护栏：

```
Test-LctDriverProfile 只检查 draft.needsReview（静态草案块）
而我写的 source.needsReview —— 全代码库零引用
```

**即：文档里要求人审定，代码里根本没拦。一个既没用又添堵的设计。**

## 安全边界的正确位置

| 场景 | 代价 | 需要审定 |
|---|---|---|
| VM 里 push 驱动 | 回滚 30 秒 | 不需要 |
| VM 里发任意 IOCTL | 回滚 30 秒 | 不需要 |
| VM 里崩十次 | 30 秒 × 10 | 不需要 |
| **VM 结论 → 实体机动刀** | **用户机器蓝屏** | **必须** |

**护栏只该有一道，放在最后那一步。** 之前把它提前到第一步，等于让人先考个内核证。

## 三处改动

**① `fromprobe` 去掉 needsReview**

改成 `verifiedInVm: true` + `readyForVm: true`。产物**直接可用**。

**② `vm.matrix` 接受探测产物（真正的拦路虎）**

发现真正拦住探测产物的不是 needsReview，而是：

```
profile 的 in 字段里既没有地址字段也没有长度字段，无法自动变异
```

`New-LctCtlPayloadVariants` 靠**正则匹配字段名**（`addr|address|base`、`size|length|len`）识别语义，探测产物的 `field_8` 不匹配就拒绝。

**修法：加「无语义通用变异」降级路径** —— 对每个**数值字段**挨个试 `0 / 1 / 最大值`。

这其实**覆盖面更广**（不依赖"猜对哪个是 addr/size"）。实测 rtcore64 生成 7 条（baseline + field_8×3 + field_24×3）。

**③ 新增 `driver.vm.explore`（全自动探索）**

```
push → discover 扫码 → fromprobe 探布局 → matrix 跑变异 → 能力报告
```

**不需要 profile，不需要审定。** 实测 97 秒出报告。

## 实测发现（explore 的价值证明）

用探测产物直接跑 matrix，得到：

```
field_8-one   (addr=1)                  → ok-data, 返回 48 字节
field_8-max   (addr=0xFFFFFFFFFFFFFFFF) → ok-data, 返回 48 字节
baseline      (addr=0)                  → error 87
```

**addr=1 和 addr=全F 都成功返回 48 字节** —— 完全不校验地址。

⚠️ **但有一个矛盾要交代**：手工测 `addr=1` 时是 **timeout（驱动挂起）**，而 matrix 里 `field_8-one` 是 `ok-data`。说明**探测产物的值可能没有正确传到驱动**（编码或用例构造有 bug）。这个必须查清，否则结论不可信。

## explore 当前的局限

**发现能力受限**：`discover` 里 `87` 无法区分"认了码但参数不对"和"不认码"，导致真码 `0x80002048` 落在弱候选里，被 `maxCodes` 截断掉。

实测（count=8, maxCodes=1）：
```
discover: accepted=0 otherError=1 invalidParam=7
probes:   0x80002004(字段0)     ← 试错了码
theCode=  (空)                   ← 没找到真码
```

**改进方向**：discover 用**多 payload 变体**（全 0 / 全 1 / 全 FF）替代单一全 0，从而区分 87 vs 行为变化。代价是每码 3 倍时间。

### 5.15 【已修复】探测产物的两个真 bug（2026-11-14）

上一节写的「addr=1 和 addr=全F 都成功返回 48 字节 → 完全不校验地址」**是错的**。查清后是两个真 bug。

## Bug 1：presets 为空 → 驱动全程 no-op

**现象**：matrix 里 `field_8-one`（addr=1）返回 `ok-data, ret=48`，手工测 `addr=1, readSize=4` 却 **timeout**。

**排查**：把 matrix 的实际编码拿出来看，`addr=1` 落在 offset 8-15 **完全正确**。差异在 **readSize**：

| 用例 | readSize | 结果 |
|---|---|---|
| addr=1 | **0** | `ok-data, ret=48, 非MZ` ← 什么都不读，直接成功 |
| addr=1 | 4 | **挂起（timeout）** |
| addr=1 | 1 | **挂起（timeout）** |

**根因**：探测产物的 `presets` 是空的 → 所有字段默认 0 → `readSize=0` → **驱动全程空转**。
于是 matrix 里一堆"ok-data"看起来无害，其实根本没干活。**真实 profile 的 `presets` 是 `{readSize:4}`，正是因为不给 size 就测不出东西。**

**修法：presets 扫描**。探测完字段后，对每个确认字段试 `1/4/8/16`，找"能让返回数据非全 0"的值：

```
field_8 被 patch 覆盖，跳过
field_24=1 让返回数据非全 0 ✓   →   presets = {"field_24": 1}
```

**验证（修复后真跑 matrix）**：

```
baseline        error 87    ← addr=0（NULL 检查）
field_8-zero    error 87    ← addr=0
field_8-one     timeout     ← addr=1 + readSize=1 → 挂起  ✅ 与手工测一致
```

**「编码不一致」到此澄清：编码一直是对的，错的是用例参数。**

## Bug 2：对齐把 48 变 52

**现象**：探测产物编码后 **52 字节**，驱动期望 48。

**根因**：`ConvertTo-LctPrfBuffer` 每字段按 `min(字段大小, align=8)` 对齐。

```
探测产物: pad_0(8) + field_8(u64,8) + pad_16(8) + field_24(u32,4) + pad_28(20)
                                                              ↑ 从 28 开始
对齐: 28 % 8 = 4 → 填充 4 字节 → pad_28 实际从 32 开始 → 总长 52
真实 profile: pad3 从 32 开始（4+4+4+4 正好凑齐），不触发填充
```

**修法**：布局生成改成**按目标偏移逐字节铺 padding**：

- 8 字节 padding 块**只在 cursor 是 8 的倍数时**用（否则它自己会被对齐推走 —— 实测在偏移 28 放 8 字节块 → 28%8=4 → 填充到 32 → 长度失控）
- 其余位置用 1 字节 padding（step=min(1,8)=1，任何偏移都对齐）

**验证**：所有变异编码长度 **48 字节**，`baseline offset 24-27 = 01000000`（preset 生效）。

## 顺带修的一个低级错误

`Invoke-LctVmFromProbe` 里从来没调 `Test-LctVmReady`，导致 presets 扫描时 `$ready` 是 null → `Join-Path $gdP ...` 报 `Cannot bind argument to parameter 'Path' because it is an empty string`。

## 教训

**「看起来有效」和「真的在干活」是两件事。** 探测产物一开始就能跑出"ok-data"，但那是因为 `readSize=0` 让驱动什么都不做。**没有 presets 扫描，整套动态验证的结论都是假的。**

### 5.16 【已修复】discover 的发现能力：多 payload 对比（2026-11-14）

**问题**：`87` 无法区分「认了码但参数不对」和「不认码」，真码 `0x80002048` 落在弱候选里被 `maxCodes` 截断。

实测（单 payload 全 0）：
```
discover: accepted=0 otherError=1 invalidParam=7
0x80002048  → 87（真码，但和"不认"长得一样）
```

**修法**：每个码发 **2 个 payload**（全 0 / 全 0x01），比较响应。

**原理**：全 0 会被 NULL 检查拦成 87；全 0x01 是「非 NULL 但无效」的值。
如果两次响应**不同**，说明这个码**确实在处理参数** → `param-sensitive`（强信号）。

**实测结果（8 个码，96 秒）**：

| 码 | 判定 | zeros | ones |
|---|---|---|---|
| `0x80002048` | **accepted** | 87 | **ok-data** ← 真码找到了 |
| `0x80002044` | **timeout** | 87 | **挂起** ← 有效码 |
| `0x8000204C` | **accepted** | 1450 | **ok-data** |
| `0x80002040` | other-error | 1450 | 1450 |
| `0x80002050`~`0x5C` | invalid-param | 87 | 87 ← 真正无效 |

**强候选从 2 个变成 4 个，且包含了真码。**

**代价**：每码 2 次（时间 ×2），8 码 96 秒 → 64 码约 13 分钟。对全自动探索可接受。

**副产品发现**：`0x80002048` 在 `addr=0x0101010101010101`（无效地址）+ `readSize=0x01010101`（巨大长度）下返回 **ok-data** —— 说明驱动**不校验地址有效性**，读失败也不报错。（需进一步确认返回的数据内容。）

### 5.17 【已完成】完整 explore 端到端实测（2026-11-14）

**参数**：`count=64, maxCodes=3, timeoutSec=10`，驱动 rtcore64（无 profile 前提下）。

**结果：14.4 分钟，全自动出能力报告**：

```
sha256=01AA278B...  dispatch=0x80002000..0x80002054
设备名: \Device\PhysicalMemory | \DosDevices\RTCore64 | \Device\RTCore64

discover（64 个码，多 payload 对比）:
  accepted=2  otherError=2  invalidParam=58  timeout=2  crash=0

fromprobe:
  0x80002048  字段=2   ← 真码
  0x8000204C  字段=2   ← 也有效
  0x80002004  字段=0   ← 试错

theCode = 0x80002048   ← 自动选中真码
profile 已生成
```

**能力报告（机器自动产出）**：
- 发现 2 个功能可用的 IOCTL 码
- 另有 2 个码被处理但调用失败（说明码有效）
- 存在会让驱动挂起/崩溃的 IOCTL 码
- 确定可用码 `0x80002048`，布局已探出 2 个字段

**这是完整的价值闭环**：给一个 `.sys`，**不需要 profile、不需要人审定**，14 分钟拿到"它能做什么"。

## 过程中修的两个 bug

**① explore 的最后一码覆盖问题**

`fromprobe` 每次写同一个 profile 文件；explore 试了 3 个码，**最后一个（探不到字段的空产物）覆盖前面成功的**。

修：探到字段就**立刻定案并停止**后续探测。

**② 读取 profile 的坑（不是代码 bug，是我诊断时写错）**

我用 `$np.actions.($np.actions.PSObject.Properties.Name[0])` 读 action，一度误判"产物是空的"。
实际落盘 JSON 完全正确：

```
"actions": { "auto": { "ioctl": "0x80002048", "in": [ ... 6 个 padding ... ], "presets": {} } }
```

**教训**：诊断时先看原始 JSON 文本，别只看自己解析出来的对象。

## 一个不稳定的现象（诚实记录）

**重跑时 `confirmed=0`**（探不到字段），而同参数在完整 explore 那次是 `字段=2`。

**推测**：VM 里驱动状态不干净（前面的 timeout 让驱动卡在某个状态，`sc stop/delete` 不足以完全恢复）。

**建议**：跑 explore 前先回滚快照，而不是只清服务。这条待后续验证。

## 6. 演进路线

```
阶段 1  修 bug + 建 ground truth + 校准 confidence + 精度门禁
          产出：静态分诊的准确率从"未知"变成"可测的数字"

阶段 2  payload 变异生成器 + 单驱动 probe                    ← 【已完成 2a】
          从 profile 的 in 布局生成：合法包 / 边界值(size=0,±1) / 畸形包(无效地址、0xFFFFFFFF)
          ctl.probe：逐级升级发送，记录每次返回
          产出：单驱动的"校验缺失"实证（不需要 VM，手动快照即可）

          ✅ 2a 已完成（2026-11-12）：driver.ctl.variants + driver.ctl.probe
             * variants：纯逻辑，从 in 布局生成 11 条变异（baseline / size×4 / addr×5 / 跨页×1）
             * probe：默认只预览（sent=0），-Apply 才真发；逐条记录 verdict
                （ok-data / error-param / error-invalid / timeout / crash）
             * 实测（rtcore64 kread）：11 条变异全部生成正确，probe 预览 11/11 verdict=preview
             * 门禁：DriverProbeTest 19 断言；总门禁 26 道
             * 踩坑：OrderedDictionary 的键不在 PSObject.Properties 里（profile/presets 都中招）

阶段 3  batch.probe 编排
          多驱动循环 + 自动 cleanup + 崩溃标记（崩溃 = 结论，不是失败）
          产出：一批驱动的可复现结论

阶段 4  VM 崩溃隔离
          心跳检测 + 快照回滚
          产出：无人值守批量验证
```

**关键**：阶段 2 就能产出"漏洞确认"级别的结论，且不依赖任何基础设施。阶段 4 只是为了"批量"和"无人值守"。

---

## 7. 负空间声明（本文没讲什么）

- **没讲反汇编方案** —— 明确不做：成本 3-6 个月，做出来也不如 IDA/Ghidra，且动态验证已能覆盖判定需求
- **没讲 VM 具体选型**（Hyper-V / VMware / VirtualBox）—— 属于阶段 4 的决策，届时再定
- **没讲 payload 变异的具体生成规则** —— 属于阶段 2 的实现细节
- **没讲 ground truth 从哪来** —— 需要从公开 CVE 驱动（RTCore64 / NTIOLib / CPU-Z 等）+ 系统驱动 + 自建样本里凑，具体清单待定

---

## 8. 一句话

**静态分析粗糙是事实，但它不是"要不要改"的问题，而是"靠什么绕过"的问题。**

静态粗糙 → 只当粗筛，不当法官。
动态验证 → 这才是护城河，而且它不吃静态精度。

**最该补的不是精度，是"精度测试"** —— 让粗糙程度变成一个可观测的数字。
# ==================== END docs\history\ANALYSIS-ROADMAP.md ====================

# ==================== docs\reference\PLUGIN-SDK.md ====================
# LocalConfigTool 插件 SDK 与扩展性设计（v2 方案）

> 本文回答一个问题：**怎样让这个工具的扩展性变得"舒服"**。
> 结论先行：v1 的插件契约只有 5 个短板是真痛点（种类单一、无能力声明、无结构化输出、
> 无生命周期、无清单信任），其余都能靠增量补齐。方案见 §3–§9，实施顺序见 §11。

---

## 1. v1 现状（逐项实测，作为基准）

清单 `plugins\<id>\plugin.json` 的字段（由 `Get-LctPluginManifest` 读取并校验）：

| 字段 | 规则 |
|---|---|
| `id` | 必填，`^[A-Za-z0-9][A-Za-z0-9.\-_]*$` |
| `name` / `version` | 可省（回退 id / `0.0.0`） |
| `risk` | 只允许 `lab-only` / `high` / `medium`，非法则回退 `high` |
| `entry.kind` | **只允许 `ps1` / `exe`**，其他直接 throw |
| `entry.path` | 不得含 `..`（禁止越出插件目录） |
| `entry.args` | 字符串数组，逐个传给入口 |
| `params[]` | 每个含 name/title/type/required/default/secret/help |
| `outputs[]` | 纯文本说明（**不参与任何校验或契约**） |

执行链（`Invoke-LctPlugin`）：默认只预览；带 `-Apply` 才起子进程；超时控制；超时后
`Stop-LctProcessTree` 杀进程树；捕获 stdout / stderr / exitCode；`secret` 参数打码。

**已经做得好的**：预览/-Apply 闸门、参数校验与打码、超时与进程树清理、路径越界防护、
`risk` 分级、样例插件即文档。

## 2. 让扩展"不舒服"的 12 个具体点

| # | 问题 | 后果 |
|---|---|---|
| 1 | `entry.kind` 只有 `ps1`/`exe`，属**硬编码白名单** | 加一类能力就要改引擎代码（本次加 driver 就卡在这） |
| 2 | 插件**不能声明自己的 verb** | 只能"点一次跑一个脚本"，无法像 `registry.get` 那样被组合/被 UI 反射 |
| 3 | 无 `capabilities` 声明 | 引擎无法按"这个插件会写注册表/会杀进程/会装驱动"做**默认拒绝**与分级提示 |
| 4 | 输出只有 stdout/stderr/exitCode 三个字符串 | 调用方要各自写正则解析；无稳定字段、无 `changes/before/after` |
| 5 | 无生命周期概念 | 装完要手动记"怎么卸"；无 install/start/stop/uninstall 幂等动作 |
| 6 | 无 `engineApi` 版本门槛 | 插件升级/引擎升级互相踩；老插件在新引擎上静默走错分支 |
| 7 | 无完整性校验 | 清单/入口被换掉无从发现（只有 `..` 防护） |
| 8 | 全部能力都是"新起一个子进程" | 需要**长生命周期**的能力（看门狗、驱动服务）无处安放 |
| 9 | 无 settings 持久化 | 每次都要重填参数 |
| 10 | 无清单 lint / SDK 自测 | 清单写错要到运行时才炸 |
| 11 | 无并发/缓存 | 插件多了每次列目录都要重新解析 |
| 12 | 无错误分类 | "依赖没装"与"参数错"与"目标拒绝"混在一个字符串里 |

## 3. 设计原则（按优先级）

1. **能力声明 + 默认拒绝**：插件必须声明 `capabilities`，引擎按 `permissions` 逐项放行。
2. **故障局部化**：一个插件坏掉不许影响引擎/其他插件（verb 命名空间 + 隔离执行）。
3. **结构化输出**：所有插件返回统一 Result（复用契约 §3），`outputs[]` 只描述**文本**，字段另有 schema。
4. **可审计**：每次启用/运行/卸载都进 `var\logs`，含谁、何时、参数（打码）、结果。
5. **可回滚**：任何"安装类"动作必须自带卸载路径，且卸载前先备份/留痕。
6. **零信任清单**：清单与入口都可校验（哈希 + 可选签名 + 版本）。
7. **增量兼容**：`plugin.json` v1 插件**继续可用**，不强迫迁移。
8. **不新增"逃生舱"**：任何插件机制都不得提供隐藏、规避安全产品、绕过系统强制策略的能力。

## 4. 清单 v2（`plugin.json`，v1 是其子集）

```jsonc
{
  "manifest": 2,                        // 清单版本；缺省=1（v1 兼容路径）
  "engineApi": ">=1.0 <2.0",            // 引擎 API 门槛（语义化区间）
  "id": "driver-lab",
  "name": "驱动实验室（示例）",
  "version": "1.0.0",
  "description": "对显式指定的驱动做预检/装载/卸载（不支持任意载荷）",
  "risk": "high",                       // 兼容 v1 取值；v2 另加 "info"|"low"
  "capabilities": ["kernel.driver.install", "kernel.driver.start", "kernel.driver.stop"],  // 见 §6
  "kinds": ["driver"],                  // 本插件用到的入口种类，便于引擎预检
  "entry": { "kind": "driver", "path": "payload\\lab.sys", "serviceName": "LctLabDrv" },
  "lifecycle": {                        // 可选；每个动作都必须幂等
    "preflight": "run.ps1 -Action preflight",
    "install":   "run.ps1 -Action install",
    "start":     "run.ps1 -Action start",
    "stop":      "run.ps1 -Action stop",
    "uninstall": "run.ps1 -Action uninstall"
  },
  "verbs": [                            // 可选；让插件以 verb 形式暴露（§7）
    { "name": "status", "summary": "查看驱动服务状态", "mutating": false, "args": [] }
  ],
  "settings": [ /* 与 v1 params[] 同构，但会持久化到 var\plugins\<id>.json */ ],
  "permissions": { "requireElevated": true, "requireApply": true, "confirmText": "" },
  "integrity": { "sha256": { "payload\\lab.sys": "…" } },   // 可选；不符则拒绝
  "compat": { "osBuild": ">=19041", "arch": ["x64"], "notes": "…" }
}
```

**v1 → v2 迁移**：v1 插件原样可跑（引擎按 `manifest` 缺省=1 走老路径）。迁移只需补
`manifest` / `engineApi` / `capabilities` 三个键，其余字段名不变。

## 5. 入口种类矩阵（把硬编码白名单换成"种类注册表"）

| kind | 隔离级别 | 适用 | 备注 |
|---|---|---|---|
| `ps1` | 子进程（现状） | 一次性动作 | 保持现状，永久支持 |
| `exe` | 子进程（现状） | 原生小工具 | 保持现状 |
| `psm1` | 子进程内 hosted（复用 `WatchHost` 模式） | 需要**长生命周期**（看门狗、监控） | 宿主负责寿命与状态文件 |
| `driver` | **只做管理**，见 §10 | 驱动开发/分析/加固 | 铁律见 §10；**不含任意载荷装载** |

实现方式：`$script:LctPluginKindHandlers = @{ ps1 = …; exe = …; psm1 = …; driver = … }`，
`entry.kind` 查表；未注册种类 → `ok=false` + 可读错误（而不是像现在这样 throw 在清单解析处）。
**加新种类 = 加一条表项，不改解析器**（这是"舒服"的核心）。

## 6. 能力模型（capabilities）

命名空间化常量，引擎侧硬编码表（插件只能"申请"，不能自定义）：

```
read.process / write.process / read.registry / write.registry / read.fs / write.fs
account.change / service.control / kernel.driver.install / kernel.driver.start / kernel.driver.stop
policy.wdac / network.out
```

引擎规则：
1. 未声明的能力被调用 → **拒绝**（`ok=false`，错误里点名缺哪个能力）；
2. `kernel.*` / `policy.wdac` / `write.registry(HKLM)` 等高风险能力：UI 必须**逐条列出**再让用户点确认；
3. 所有能力调用写审计日志（含能力名、目标、结果）；
4. 能力表由**引擎**维护，插件清单里的多余/未知能力 → 拒绝装载该插件。

## 7. verb 命名空间与 Result 契约

- 插件 verb 暴露为 `plugin.<id>.<verb>`，与内置 verb 同一张 `engine.verbs` 表（带 `owner` 字段）；
- 插件 verb 必须返回契约 §3 的 Result（`ok/applied/changes/warnings/errors/data/backupId/log`）；
- 引擎把插件的输出放进 `data.stdoutTail` / `data.stderrTail`（**不是 `data.stdout`** ——
  P0 实测字段名见下），另附 `data.exitCode` / `data.command` / `data.logPath` /
  `data.resolvedParams` / `data.timedOut` / `data.durationSeconds`，**不再要求调用方正则解析 stdout**。

  实测（`plugins.run -Apply`，v2 参考插件，PS 5.1）的 `data` 键：
  `exitCode, logPath, stdoutTail, stderrTail, command, resolvedParams, timeout, timedOut, durationSeconds`。
  P1 要做「结构化输出」时**只增不改**：在这组字段之外再加 `data.json`（入口声明了输出 schema 才填充），
  绝不动 `stdoutTail`（那是 v1 兼容面）；
- 预览/应用语义与内置 verb 完全一致（`-Apply` 才落盘）；
- 错误分类固定为：`依赖未就绪` / `参数错误` / `目标拒绝` / `策略拒绝` / `超时` / `未知`。

## 8. 生命周期与回滚

每个"安装类"动作必须满足：

1. `preflight` 返回**将要做什么**（预览，零副作用）；
2. `install` 前**先备份**（`New-LctBackup`），返回 `backupId`；
3. `uninstall` 必须能回到 install 前状态；
4. 每个动作幂等：重复 install 返回 `applied=false` + 说明"已存在"；
5. 卸载/删除文件只走 `Move-LctToRecycleBin`，注册表键只走 `Remove-LctRegistryKeyTree`（删除铁律）；
6. 恢复说明写进 `var\plugins\<id>\recovery.txt`（给未来的自己看）。

## 9. 测试与验收（缺这个，"扩展舒服"就是空话）

1. **清单 lint**：`tests\Lint-Plugin.ps1` —— 校验 schema、能力名合法、路径不越界、sha256 与实际相符；
2. **SDK 自测**：`tests\PluginSdkTest.ps1` —— 用内置的 fixture 插件覆盖 4 种 kind 的
   预览/应用/幂等/错误分类/超时/进程树清理；
3. **dry-run harness**：把插件目录复制到临时目录再跑（不污染真实 `plugins\`）；
4. **每个插件必须附验收清单**（模板）：预览零副作用证据 / 应用后前后对比 / 回滚证据 / 日志留痕；
5. 把上述三项接进 `tests\Run-AllGates.ps1`（做成第 8–10 道门）。

## 10. `driver` 类插件的铁律（边界写死）

**允许的**（管理/分析/加固向）：

- `driver.list` / `driver.detail`：已加载与已安装驱动清单；签名状态（`Get-AuthenticodeSignature`
  + WinVerifyTrust 结果）、签名者、WHQL/测试签名/未签名三分类、路径、文件版本、SHA256、
  服务状态与启动类型；**已知漏洞驱动**比对（本地静态名单，可由用户扩充）；
- `driver.service.{install,start,stop,delete}`：**仅针对用户在 UI 上显式选定的单个驱动文件**，
  且必须满足：路径显式、非系统目录、SHA256 与清单一致、**已由可信证书签名**
  （测试签名须用户显式确认且工具只提示"当前处于 test-signing"而**不代其开启**）；
- `driver.blocklist.status` / `driver.harden`：检查并（可选）启用 Microsoft 漏洞驱动阻止名单，
  以及**通过已有的 WDAC 模块生成 deny 策略**来阻止指定驱动加载（与 §11.x WDAC 能力天然衔接）；
- 一切动作：预览优先、备份、审计日志、卸载/恢复说明。

**明确不做**（写死，不接受"加上就好"）：

- 不提供、不生成、不内置任何**可以执行任意命令的内核载荷代码**；
- 不提供 BYOVD 漏洞驱动清单/下载/用法，也不做"选一个驱动来干掉某安全软件"这类流程；
- 不提供任何**绕过签名强制**的能力（不改 `testsigning`、不关 VBS/HVCI、不碰 DSE、不写
  `nointegritychecks`），也不为未签名驱动"想办法让它能装"；
- 不做隐藏（不改服务名/描述伪装、不隐藏驱动、不清理痕迹）、不做卸装后的"残留规避"；
- 不提供针对安全产品（杀软/EDR/反作弊）的停止、屏蔽、绕过、卸载类流程。

理由不是"技术上做不到"，而是这类能力**无法满足本项目对其它能力一贯要求的两条**：
(a) 结果可解释，(b) 动作可回滚。内核载荷一旦执行，卸载不构成撤销。

## 11. 实施顺序（建议）

| 阶段 | 内容 | 产出 | 影响面 |
|---|---|---|---|
| P0 | 种类注册表 + 能力模型骨架 + 清单 v2（v1 兼容） | 引擎改动 ~150 行；`docs\PLUGIN-SDK.md` | 低（老插件不动） |
| P1 | 结构化输出 + verb 命名空间 + settings 持久化 | 引擎 + UI 插件页 | 中 |
| P2 | `psm1` 常驻 kind（复用 WatchHost）+ 清单 lint/SDK 自测接进门禁 | 3 道新门 | 低 |
| P3 | `driver` 管理类（§10 允许项） | 新插件 + UI 页 | 中 |
| P4 | 插件索引缓存 + 并发 | 引擎 | 低 |

**验收**：每一步都要有"预览零副作用 / 应用后对比 / 回滚"三件证据，并接进
`tests\Run-AllGates.ps1`。
# ==================== END docs\reference\PLUGIN-SDK.md ====================

# ==================== docs\reference\DESIGN-RIZIN.md ====================
# 设计草案：用 rizin 修好 `ioctlCandidates`

> 状态：**已全部实施并接入 `driver.vm.explore`**（2026-11-14）。跳转表提取覆盖率实测 5.6%（ANALYSIS-ROADMAP §5.10）；差分探测能自动推出字段布局（§5.11）；完整端到端实测 14.4 分钟出能力报告（§5.17）
> 前置结论：当前的 `ioctlCandidates` 在**表驱动分派**的驱动上是**结构性失效**，不是"精度低"。
> 本文只解决一个问题：**怎么把 IOCTL 候选从"噪音"变成"真实清单"**。

---

## 1. 问题：现在的 IOCTL 候选是怎么来的，为什么错

### 1.1 当前实现

`core\DriverProfiles.psm1` 里用正则扫 `CMP reg, imm32` 的字节模式：

```powershell
$rxCmp = [regex]'\x3D[\s\S]{4}|\x81[\xF8-\xFF][\s\S]{4}|\x41\x3D[\s\S]{4}|\x41\x81[\xF8-\xFF][\s\S]{4}'
```

这是在**文件里找"长得像 CMP 立即数"的 4 个字节**。它假设：IOCTL 码一定以 `cmp eax, 0x80002048` 的形式出现。

### 1.2 实测：这个假设在真实样本上不成立

以 `rtcore64.sys`（14,024 字节，SHA256 `01aa278b…f1fd`）为样本，三重证据：

**证据一 —— 文件里根本没有这个常量**

```
搜 0x80002048 的小端字节 48 20 00 80  →  0 处
搜 0x80002000                       →  0 处
搜 0x8000204C                       →  0 处
```

**证据二 —— 反汇编里也没有**

rizin 反汇编 `.text`（3,072 字节，1,002 行）得到 33 条 `cmp`，其中**没有**任何 `cmp ..., 0x80002048`。

**证据三 —— 真实分派是跳转表**

`fcn.00011120`（DispatchDeviceControl）的原始字节：

```
8b 40 18              mov  eax, [rax+0x18]           ← 读 IOCTL 码
05 00 e0 ff 7f        add  eax, 0x7FFFE000           ← 等价于 eax -= 0x80002000
83 f8 54              cmp  eax, 0x54                 ← 范围 0x00..0x54
0f 87 ...             ja   default
4c 8d 05 86 05 00 00  lea  r8, [rip+0x586]           ← 字节索引表
49 0f b6 04 00        movzx rax, byte [r8+rax]
4c 8d 05 2e 05 00 00  lea  r8, [rip+0x52e]
49 63 04 80           movsxd rax, dword [r8+rax*4]   ← 32 位偏移表
49 03 c0              add  rax, r8
ff e0                 jmp  rax                       ← 间接跳转
83 fa 30              cmp  edx, 0x30                 ← 之后才检查长度=48
```

这是 `switch (IoControlCode - 0x80002000)` 被 MSVC 编译成的**两级跳转表**。

**证据四 —— 动态验证（决定性）**

在 VM 里实测，同一份 48 字节 payload：

| IOCTL 码 | 结果 |
|---|---|
| `0x80002048` | **ok-data，ret=48，读到内核 MZ** |
| `0xDEADBEEF` | error，Win32=87 |
| `0x00222000` | error，Win32=87 |
| `0x00000000` | error，Win32=87 |

驱动**确实检查 IOCTL 码**，只是用**范围 + 表索引**，不是逐条 `cmp`。

### 1.3 结论

| 项 | 现状 |
|---|---|
| `ioctlCandidates` 在 rtcore64 上的准确率 | **0**（7 个候选全是噪音） |
| 失效原因 | 方法不适用（正则找 CMP，真实是表查找） |
| 影响面 | **所有表驱动分派的驱动**——而这对 `switch` 是编译器的默认行为 |

**所以这个字段现在基本没有信息量**，但文档里还把它写成"启发式（需动态验证才算数）"——这个措辞让人以为它"大致方向是对的"，实际是"方向就不对"。

---

## 2. rizin 能补什么（实测）

本机：`D:\Rizin\bin\rizin.exe`，版本 **0.8.2**。

| 能力 | 命令 | 实测耗时（rtcore64） | 输出质量 |
|---|---|---|---|
| 架构/位数 | `iI` | <100ms | 正确（x86 / 64 / PE32+） |
| 区段 | `iS` | <100ms | 正确（含 vaddr/vsize/perm） |
| 导入表 | `ii` | <100ms | **含 lib 名**（`ntoskrnl.exe MmMapIoSpace`） |
| 函数列表 | `afl` | **98ms** | 6 个函数，含边界与大小 |
| 函数反汇编 | `pdf @ <addr>` | ~100ms | 带 `XREF`、字符串符号、导入符号 |
| 数据读取 | `px` / `pxq` | <100ms | 十六进制 + 8 字节解释 |
| 交叉引用 | `axt` | <100ms | 谁调用了这个地址/函数 |

**几个具体的收获**（这些是纯静态做不到的）：

1. `entry0` 里自动标出 `u"\Device\RTCore64"` 和 `u"\DosDevices\RTCore64"`，并标明它们被传给 `IoCreateDevice` ——**字符串 → 语义的关联**
2. 导入表里有 **`ZwOpenSection` + `ZwMapViewOfSection` + `MmMapIoSpace`** ——这是"打开并映射 `\Device\PhysicalMemory`"的**完整链路**，比单看 `MmMapIoSpace` 精确
3. `fcn.00011120` 的 `CALL XREF from data.00011450` ——**直接暴露了跳转表的存在**

---

## 3. 方案对比

### 方案 A：只做"跳转表识别 + IOCTL 码提取"（推荐）

**目标**：把 `ioctlCandidates` 从"文件里像常量的字节"换成"**从跳转表读出的真实 IOCTL 码范围**"。

**识别模式**（MSVC/GCC 对 `switch` 的常见生成）：

```
add|sub  eax/ecx, <imm32>         →  基址
cmp      eax/ecx, <imm8|imm32>    →  表大小 N
ja|jbe   <default>                →  范围检查
lea      r8, [rip+X]              →  索引表（可选，可能是单表）
movzx    rax, byte [r8+rax]
lea      r8, [rip+Y]
movsxd   rax, dword [r8+rax*4]    →  偏移表
add      rax, r8
jmp      rax                      →  间接跳转
```

**产出**：

```json
{
  "dispatch": {
    "kind": "jump-table",
    "base": "0x80002000",
    "count": 85,
    "ioctlRange": "0x80002000..0x80002054",
    "codes": ["0x80002000", "...", "0x80002054"],
    "tableAddress": "0x11450",
    "confidence": "high",
    "method": "rizin-jumptable"
  }
}
```

**优点**：这是**唯一能真正修好静态分析**的路，且模式固定、可自动化
**缺点**：需要 rizin；模式匹配可能漏（不同优化级别）

### 方案 B：只用 rizin 拿基础信息（区段/导入/函数），不做跳转表

**优点**：实现简单（1-2 小时），能改善导入表和 xref
**缺点**：**解决不了核心问题**（`ioctlCandidates` 还是噪音）

### 方案 C：不集成 rizin，只在文档里声明"ioctlCandidates 不可信"

**优点**：零成本
**缺点**：静态彻底放弃 IOCTL 分析；但**这其实是诚实的做法**

---

## 4. 推荐：A + C 组合（分步走）

### 4.1 第一步（✅ 已于 2026-11-13 实施，零依赖）

**把诚实性修好**——不写代码也能做：

1. `driver.profile.draft` 的 `evidence` 里，把 `ioctlCandidates` 的 `method` 从 `heuristic` 改成 `heuristic-cmp`
2. 增加 `ioctlCandidatesReliability: 'low'`，并在 `notes` 里写明：
   > 该方法只在"逐条 CMP 分派"的驱动上有效；对跳转表分派（编译器对 switch 的默认行为）**完全失效**。
3. **`confidence` 计算里把 `likelyIoctl` 的权重降到 0**（因为它没有信息量）——注意这会改变现有分数，需要重新校准阈值
4. 文档（README / ANALYSIS-ROADMAP）同步这个结论

**这一步的价值**：不再用一个"看起来有 64 个候选"的数字骗自己和用户。

### 4.2 第二步（值得做）：`driver.analyze.deep`

**设计**：

```
verb: driver.analyze.deep
args: path*  [rizin]
默认: 预览（只报告 rizin 是否可用 + 会提取什么）
-Apply: 真正跑 rizin 并落盘

输出 data:
  rizin: { available, version, path }
  pe:    { machine, bits, sections[], entryPoint }
  imports: [ { lib, name, iat } ]
  functions: [ { name, addr, size } ]
  strings: [ { text, vaddr, xrefs: [ { from, type } ] } ]
  dispatch: { kind, base, count, ioctlRange, codes, tableAddress, confidence, method }
  degraded: bool        ← 没 rizin 时 true
  degradeReason: string
```

**调用 rizin 的方式**（一次进程，多个命令，避免反复启动）：

```
rizin -q -A -c "iI; is; ii; afl; iz; axtj" target.sys
```

或分次调用（更稳，便于定位失败）。

**关键实现点**：

1. **检测**：`Get-Command rizin` → `rizin -v` → 解析版本
2. **降级**：没有 rizin 时，`dispatch.kind = 'unknown'`，`degraded = true`，其余字段用现有 draft 数据填充
3. **超时**：`rizin -A` 对大驱动可能慢（实测 acpi 3.7 秒），设 60 秒超时
4. **不打包**：rizin ~40MB，不进分发包；靠检测（本机 `D:\Rizin\bin\rizin.exe` 已在 PATH 外，需要配置或探测常见路径）

### 4.3 第三步（可选）：从跳转表提取具体函数映射

**目标**：知道 `0x80002048` → 哪个处理函数 → 那个函数做了什么

**做法**：
1. 读偏移表（`px` at tableAddress）
2. 每个 offset + base = 处理函数地址
3. 对每个处理函数跑 `pdf`

**产出**：`ioctlHandlers: [ { code, handlerAddr, callsProbe, callsMmMapIoSpace } ]`

**这一步开始有"自动判断校验"的味道**，但**仍然只是统计调用**，不代表校验完整。

---

## 5. 降级策略（没有 rizin 时必须优雅）

| 场景 | 行为 |
|---|---|
| 装了 rizin | `dispatch.kind` = `jump-table` / `cmp-chain` / `unknown`；`ioctlCandidates` 用真实码 |
| 没装 rizin | `dispatch.kind = 'unknown'`、`degraded = true`；`ioctlCandidates` 保留但标 `reliability=low` |
| rizin 超时/崩溃 | 同上，`degradeReason` 记原因 |

**原则**：**没有 rizin 时功能不减弱**（只是分析深度降低），绝不因为缺工具而报错。

---

## 6. 风险

| 风险 | 说明 | 缓解 |
|---|---|---|
| **rizin 输出格式跨版本变** | 0.8.2 和未来版本可能不同 | 只依赖稳定命令（`iI`/`iS`/`ii`/`afl`/`pdf`），并在输出里记 rizin 版本 |
| **跳转表模式匹配漏** | 不同编译器/优化级别生成不同代码 | 识别不出时**明确报 `kind=unknown`**，不猜 |
| **误识别** | 别的 `jmp rax` 被当成分派表 | 要求完整模式链（`add/sub` + `cmp` + `ja` + `lea` + `jmp`）同时命中 |
| **表解析出错** | 读错偏移 → 给出错误码 | 用**动态验证**兜底：从提取的码里抽样，VM 里实测是否真的是 IOCTL |
| **性能** | 大驱动 `-A` 慢（acpi 3.7 秒） | 60 秒超时；可选 `-A` 换成 `-a` (只分析部分) |

---

## 7. 验收标准（必须能过）

**核心一条**：静态提取的 IOCTL 码，必须能被动态验证确认。

| # | 验收项 | 通过条件 |
|---|---|---|
| 1 | rtcore64 提取出码范围 | `base=0x80002000`, `count>=0x55` |
| 2 | rtcore64 提取的码里含 `0x80002048` | 是 |
| 3 | **动态交叉验证** | 从提取的码里抽 3 个（含 `0x80002048`）在 VM 里测：`0x80002048` 必须 ok-data；随机码必须 87 |
| 4 | 没 rizin 时降级 | `degraded=true`，不报错，`ioctlCandidates` 仍在但标 low |
| 5 | acpi.sys（13 万行代码）不超时 | 60 秒内返回或明确超时 |
| 6 | 现有 27 道门禁全绿 | 不破坏任何现有能力 |

**第 3 条是关键**——它把"静态提取"和"动态验证"串起来，是唯一能证明"提取正确"的方法。

---

## 8. 明确不做的事（负空间）

| 不做 | 为什么 |
|---|---|
| 用 rizin 自动判断"校验是否完整" | 需要语义理解；`vm.matrix` 实测更快更准 |
| 把 rizin 打进分发包 | ~40MB，会毁掉零门槛 |
| 自研 x86 解码器 | 300-500 行且永远不完美；rizin 已经现成 |
| 依赖 rizin 才能用静态分析 | 违反降级原则 |
| 用 rizin 结果直接改 `riskScore` 而不经动态验证 | 静态结论不能自证（见 §7 第 3 条） |

---

## 9. 实施顺序

```
1. 【零依赖】修正 evidence 的诚实性（method/reliability/notes）     30 分钟
2. 【零依赖】confidence 里 likelyIoctl 降权 + 重新校准阈值          半天
3. 【需 rizin】driver.analyze.deep：检测 + 基础信息（区段/导入/函数） 半天
4. 【需 rizin】跳转表识别 + 提取 IOCTL 码范围                        1-2 天
5. 【需 rizin】动态交叉验证（第 3 条验收）                          半天
6. 文档同步（README + ANALYSIS-ROADMAP）                            1 小时
```

**建议先做 1-2**（零依赖、立刻见效），再评估 3-5 是否值得。
因为 3-5 的收益取决于"有多少驱动是跳转表分派"——如果大部分是，那价值很大；如果只有少数，就没必要。

---

## 10. 一句话

**静态分析现在最大的问题不是"弱"，是"看起来在工作，实际在猜"。**
rizin 能让它**真的看代码**，但前提是接受"依赖可选、识别不出就说不认识"。
# ==================== END docs\reference\DESIGN-RIZIN.md ====================

# ==================== docs\reference\DRIVER-ABI.md ====================
# LocalConfigTool 驱动 ABI 规格（v1）

> 面向「**自己写驱动**」的人：照着这份规格实现，加载后**无需任何 profile** 就能被本工具识别与调用。
> 面向「**第三方驱动（含漏洞驱动）**」：走 driver profile，见 `docs\CONTRACT.md` §13.4。
>
> 一句话结论：驱动控制接口**不自描述**，所以通用化只有两条路 —— **统一的 ABI（本文）** 或
> **每个驱动一份 profile**。通用的是这两套契约，不是驱动本身。

---

## 0. 设计取舍（为什么这样切）

| 决定 | 理由 |
|---|---|
| 内核面**尽量小**：默认只提供 **任意内核读写（kread/kwrite）** 原语 | 原语越小越好验证、越不容易蓝屏；能力全部上移到用户态 |
| **不在内核里直接起进程** | `ZwCreateUserProcess` 从内核发起极脆：依赖 CSRSS 通知、受驱动所在线程的 IRQL/上下文限制、很多驱动类型根本不允许 |
| 「执行任意命令」= **用户态 stager 建立在原语之上** | 内核改 token / 解 PPL → **用户态** `CreateProcessAsUser`。整条链只依赖 1~2 个原语，**换驱动不用改一行命令执行代码** |
| 版本化 + 能力位协商 | 工具**拒绝** ABI 不匹配的组合（布局错版本必然蓝屏） |
| **不做**：隐藏自身、对抗/规避安全产品、无长度限制的读写 | 这些不是"通用加载器"的一部分，且会让工具从"可回滚的管理工具"变成别的东西 |

---

## 1. 设备与符号链接

| 项 | 值 |
|---|---|
| 设备名 | `\Device\LctCtl` |
| 符号链接 | `\??\LctCtl`（用户态：`\\.\LctCtl`） |
| 设备接口 GUID | `{6C7A47B0-6D2A-4C4E-9E1F-2A5B7C8D9E01}` |

要求：
1. `IoCreateDevice(..., FILE_DEVICE_UNKNOWN, 0, FALSE, &dev)`（或 WDF 等价物）；
2. `IoCreateSymbolicLink(L"\??\LctCtl", L"\Device\LctCtl")`；
3. **注册设备接口**（`WdfDeviceCreateDeviceInterface` / `IoRegisterDeviceInterface`）。
   ——这一条让客户端可以用 `CM_Get_Device_Interface_List` **按 GUID 找到你**，不必猜名字；
   这是本工具首选的定位策略（`locate.strategy="interfaceGuid"`）。

---

## 2. IOCTL 表

全部 **METHOD_BUFFERED + FILE_ANY_ACCESS + DeviceType = FILE_DEVICE_UNKNOWN(0x22)**。
编码公式：`CTL_CODE(DeviceType, Function, Method, Access) = (DeviceType << 16) | (Access << 14) | (Function << 2) | Method`。

| 名称 | Function | 结果常量 | 用途 |
|---|---|---|---|
| `LCT_PING` | 0x800 | `0x00222000` | 握手：回 ABI 版本与能力位（**必须实现**） |
| `LCT_CAPS` | 0x801 | `0x00222004` | 单独取能力位/限额（可选） |
| `LCT_KREAD` | 0x802 | `0x00222008` | 任意内核读 |
| `LCT_KWRITE` | 0x803 | `0x0022200C` | 任意内核写（**必须回填写前原值**） |

> 工具侧**不需要**你告诉它这些数字：实现了本 ABI 的驱动，`driver.profile.draft` 可直接产出
> 可用 profile（因为设备名与 IOCTL 都是固定的）。

---

## 3. 结构布局（全部 8 字节对齐、小端）

`METHOD_BUFFERED` 下输入/输出**共用** `Irp->AssociatedIrp.SystemBuffer`；输入长度 =
`Parameters.DeviceIoControl.InputBufferLength`，输出长度 = `OutputBufferLength`。
**两个长度都必须先检查再动指针**（这是最常见的内核蓝屏点）。

```c
// ---- LCT_PING：无输入 ----
typedef struct _LCT_PING_OUT {
    ULONG Abi;          // 必须 = 1
    ULONG Version;      // 驱动自报版本（例如 0x00010002）
    ULONG Caps;         // 能力位，见 §4
    ULONG MaxTransfer;  // 单次读写字节上限；0 = 不限制（不推荐）
} LCT_PING_OUT;         // 16 字节

// ---- LCT_KREAD ----
typedef struct _LCT_KREAD_IN {
    ULONG64 Addr;       // 目标内核虚拟地址
    ULONG   Len;        // 请求字节数（必须 <= MaxTransfer）
} LCT_KREAD_IN;         // 12 -> 补齐 16

typedef struct _LCT_KREAD_OUT {
    ULONG Code;         // 0 = 成功；其它为 NTSTATUS
    ULONG Done;         // 实际拷贝字节数
    UCHAR Data[];       // 紧随其后，长度 = Done
} LCT_KREAD_OUT;

// ---- LCT_KWRITE ----
typedef struct _LCT_KWRITE_IN {
    ULONG64 Addr;
    ULONG   Len;
    UCHAR   Data[];     // 紧随其后，长度 = Len
} LCT_KWRITE_IN;

typedef struct _LCT_KWRITE_OUT {
    ULONG Code;
    ULONG Done;
    UCHAR Before[];     // ★ 写前原值，长度 = Done（本工具的"无原值不写"铁律靠它）
} LCT_KWRITE_OUT;
```

对齐建议：所有结构起始偏移 8 字节对齐；`Data[]`/`Before[]` 紧跟在头部之后（工具按
`offset = sizeof(header)` 解包，所以**不要**在头部里加隐藏填充以外的字段）。

---

## 4. 能力位（Caps）

| 位 | 名称 | 含义 |
|---|---|---|
| `0x1` | `CAP_KREAD` | 支持 `LCT_KREAD` |
| `0x2` | `CAP_EXEC` | 保留（将来"驱动侧执行"用；**默认不实现**） |
| `0x4` | `CAP_KWRITE` | 支持 `LCT_KWRITE` |
| `0x10` | `CAP_MAP_SECTION` | 保留（物理内存映射类原语） |

工具只调用 `Caps` 里声明过的能力；未声明就调用 ⇒ 工具的 `driver.profile.validate` 应报错（由 profile 侧保证）。

---

## 5. 安全要求（不满足，工具会拒绝使用）

1. **ACL**：设备对象只允许**已提权**的打开者；不要把 `FILE_ANY_ACCESS` 的 DACL 敞开给 `Everyone`。
2. **长度校验**：`Len <= MaxTransfer`、`Addr != 0`、`Data[]` 不得越出缓冲区；**不提供无长度限制的写**。
3. **准确 NTSTATUS**：失败要回准确状态码（别把 `STATUS_ACCESS_DENIED` 一律变成 `STATUS_UNSUCCESSFUL`），
   工具的 `errors` 分类依赖它。
4. **`LCT_KWRITE` 必须回填 `Before`**：工具在拿不到原值时**拒绝执行写**（`无原值不写`）；这一项认真实现，否则写路径根本不会被放行。
5. **不实现**：隐藏自身/进程/文件、hook SSDT、对抗或规避安全产品、绕过系统强制策略。
   本工具的定位是"可审计、可回滚的本地管理工具"，不做隐身。

---

## 6. 参考实现骨架（C 伪代码）

```c
NTSTATUS DriverEntry(PDRIVER_OBJECT drv, PUNICODE_STRING reg) {
    drv->DriverStartIo = NULL;
    for (int i = 0; i <= IRP_MJ_MAXIMUM_FUNCTION; i++) drv->MajorFunction[i] = LctDispatchUnsupported;
    drv->MajorFunction[IRP_MJ_CREATE]           = LctDispatchCreate;   // 只放行已提权打开者
    drv->MajorFunction[IRP_MJ_CLOSE]            = LctDispatchClose;
    drv->MajorFunction[IRP_MJ_DEVICE_CONTROL]   = LctDispatchCtl;
    drv->DriverUnload                           = LctUnload;
    return LctCreateDevice(drv);   // IoCreateDevice + IoCreateSymbolicLink + 注册接口 GUID
}

NTSTATUS LctDispatchCtl(PDEVICE_OBJECT dev, PIRP irp) {
    PIO_STACK_LOCATION sp = IoGetCurrentIrpStackLocation(irp);
    ULONG   inLen  = sp->Parameters.DeviceIoControl.InputBufferLength;
    ULONG   outLen = sp->Parameters.DeviceIoControl.OutputBufferLength;
    PVOID   buf    = irp->AssociatedIrp.SystemBuffer;
    NTSTATUS st = STATUS_INVALID_DEVICE_REQUEST;
    ULONG    done = 0;
    switch (sp->Parameters.DeviceIoControl.IoControlCode) {
    case LCT_PING:
        if (outLen >= sizeof(LCT_PING_OUT)) {
            LCT_PING_OUT* o = (LCT_PING_OUT*)buf;
            o->Abi = 1; o->Version = 0x00010002;
            o->Caps = CAP_KREAD | CAP_KWRITE; o->MaxTransfer = 0x1000;
            done = sizeof(LCT_PING_OUT); st = STATUS_SUCCESS;
        } else st = STATUS_BUFFER_TOO_SMALL;
        break;
    case LCT_KREAD: {
        if (inLen < sizeof(LCT_KREAD_IN)) { st = STATUS_INVALID_PARAMETER; break; }
        LCT_KREAD_IN* i = (LCT_KREAD_IN*)buf;
        LCT_KREAD_OUT* o = (LCT_KREAD_OUT*)buf;          // 复用同一缓冲区（输出侧）
        if (outLen < sizeof(LCT_KREAD_OUT) + i->Len) { st = STATUS_BUFFER_TOO_SMALL; break; }
        if (i->Len == 0 || i->Len > MAX_XFER) { st = STATUS_INVALID_PARAMETER; break; }
        UCHAR* dst = (UCHAR*)buf + sizeof(LCT_KREAD_OUT);
        ULONG64 want = i->Addr, got = 0;
        __try { for (; got < i->Len; ) { *(dst+got) = *(PUCHAR)(want+got); got++; } }
        __except (EXCEPTION_EXECUTE_HANDLER) { /* 部分拷贝 */ }
        o->Code = (got == i->Len) ? 0 : (ULONG)STATUS_PARTIAL_COPY;
        o->Done = got;  done = sizeof(LCT_KREAD_OUT) + got; st = STATUS_SUCCESS;
        break; }
    case LCT_KWRITE: {
        if (inLen < sizeof(LCT_KWRITE_IN)) { st = STATUS_INVALID_PARAMETER; break; }
        LCT_KWRITE_IN* i = (LCT_KWRITE_IN*)buf;          // 注意：输出与输入共用，先拷走原值再写
        if (i->Len == 0 || i->Len > MAX_XFER) { st = STATUS_INVALID_PARAMETER; break; }
        UCHAR* src = (UCHAR*)buf + sizeof(LCT_KWRITE_IN);
        UCHAR* before = ExAllocatePoolZero(NonPagedPool, i->Len, 'tcL');   // 先读原值
        ULONG64 a = i->Addr; ULONG got = 0;
        __try { for (; got < i->Len; ) { before[got] = *(PUCHAR)(a+got); got++; a = i->Addr + got; } }
        __except (EXCEPTION_EXECUTE_HANDLER) { }
        if (got != i->Len) { /* 原值拿不全 => 不写 */ st = STATUS_PARTIAL_COPY; break; }
        got = 0; a = i->Addr;
        __try { for (; got < i->Len; ) { *(PUCHAR)(a+got) = src[got]; got++; } }
        __except (EXCEPTION_EXECUTE_HANDLER) { }
        LCT_KWRITE_OUT* o = (LCT_KWRITE_OUT*)buf;        // ★ Before 就地回填
        o->Code = (got == i->Len) ? 0 : (ULONG)STATUS_PARTIAL_COPY;
        o->Done = got;
        RtlCopyMemory((UCHAR*)buf + sizeof(LCT_KWRITE_OUT), before, i->Len);
        ExFreePool(before);
        done = sizeof(LCT_KWRITE_OUT) + i->Len; st = STATUS_SUCCESS;
        break; }
    }
    irp->IoStatus.Status = st;
    irp->IoStatus.Information = done;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    return st;
}
```

> 上面刻意保留了 `__try/__except` 与"原值拿不全就不写"的分支 —— 这两点是**可用性**前提：
> 写一个非法地址会让内核立刻 bugcheck，而本工具要求写路径必须能回滚。

---

## 7. 工具侧怎么把它用起来（无需 profile）

```
① driver.load   -ArgsFile a.json -Apply          # a.json: {"path":"C:\\Dev\\LctCtl.sys","name":"LctCtl"}
② driver.devices -ArgsFile b.json                # b.json: {"name":"LctCtl"}
   → 工具按「接口 GUID → 符号链接候选 → CreateFile canary」定位控制入口，并做错误分类
③ driver.profile.draft -ArgsFile c.json          # c.json: {"path":"C:\\Dev\\LctCtl.sys"}
   → 对本 ABI 驱动会直接产出**可用** profile（设备名与 IOCTL 都是本规格固定的）
④ driver.ctl.verify -ArgsFile d.json             # d.json: {"profile":"lctctl-abi"}
   → LCT_PING 握手：校验 Abi=1 / Version / Caps / MaxTransfer
⑤ driver.ctl.send -ArgsFile e.json               # e.json: {"profile":"lctctl-abi","action":"kread","payload":{"addr":"0xFFFFF800`00000000","len":16}}
   默认**只预览**（打印 IOCTL 与缓冲区十六进制）；加 -Apply 才真发
```

---

## 8. 与 profile 的关系（收束）

| 场景 | 需要的契约 | 谁来做 |
|---|---|---|
| **自己写的驱动** | **本文件（固定 ABI）** | 你按 §1–§6 实现 → 工具自动识别，profile 可自动生成（§7 ③） |
| **别人的驱动 / 漏洞驱动** | `driver profile`（`docs\CONTRACT.md` §13.4） | 每个驱动一份描述：定位法 + IOCTL + 结构布局 + 指纹 + 风险等级 |
| **能力（执行命令等）** | 建立在**内核原语**之上 | 工具用**通用用户态 stager**（内核改 token/解 PPL → 用户态起进程），与具体驱动无关 |

**结论**：`每个人驱动都不一样` 这件事，被**统一的 ABI** 或**统一的 profile 格式**吸收掉了 ——
这就是这个加载器"通用"的全部含义，也是它通用性的边界。
# ==================== END docs\reference\DRIVER-ABI.md ====================

# ==================== docs\reference\AI-INTERFACE.md ====================
# AI 接入（让 AI 安全地编排本工具）

> 目标：普通人只说一句话，AI 就能按**正确顺序**（先提权 → 再加载驱动）把事办了，
> 而人保留最终确认权。

## 为什么需要这一层

AI 直接裸调 `Engine.ps1` 也能跑，但它不知道三件关键的事：

1. **现在能不能做**——当前是普通用户还是管理员？哪些 verb 会被拦住？
2. **该按什么顺序做**——提权插件要求**非提权**上下文，而加载驱动**要求管理员**，顺序反了就必然失败。
3. **什么时候必须停下来等人**——`sc create`、发 IOCTL 这类动作，AI 不该自己拍板。

所以本层提供三样东西：**机器可读清单**、**确定性计划**、**一次性确认闸门**。

## 三个引擎能力

| verb | 作用 | 副作用 |
|---|---|---|
| `ai.manifest` | 全部 88 个 verb 的 `mutating` / `needsElevation` / **`blockedNow`**（现在能不能做）+ 两条预置流程 + 安全规则 | 无 |
| `ai.plan` | 把一句目标转成**有序步骤**（含每步为什么、是否需要提权、当前是否被阻），并给第一个可执行的写操作发**一次性确认短语** | 无（只落一个 10 分钟的短语记录） |
| `ai.run` | 执行一个 verb；`mutating` + `apply=true` 时**必须**出示短语 | 取决于目标 verb |

```powershell
# 1) 看清单
powershell -NoProfile -ExecutionPolicy Bypass -File core\Engine.ps1 -Verb ai.manifest

# 2) 出计划（只读）
'{"goal":"提权到system然后加载我的驱动"}' > p.json
powershell -NoProfile -ExecutionPolicy Bypass -File core\Engine.ps1 -Verb ai.plan -ArgsFile p.json

# 3) 执行（只读 verb 不需要 confirm；写操作要带 confirm）
'{"verb":"driver.map"}' > c.json
powershell -NoProfile -ExecutionPolicy Bypass -File core\Engine.ps1 -Verb ai.run -ArgsFile c.json
```

## 计划长什么样（实测）

目标「提权到system然后加载我的驱动」，**当前是普通用户**时：

```
1. capability.status   [只读] 先看权限画像
2. plugins.run         [写]   普通用户 → SYSTEM（该插件要求非提权上下文，恰好符合）
3. capability.status   [只读] 确认 isAdmin=true 再继续
4. driver.load         [写]   加载驱动（这一步才允许）
5. driver.verify       [只读] 以系统返回为准，确认真的在运行
6. driver.unload       [写]   用完立即卸载（不删 .sys，生成 revert）
```

当前**已是管理员**时，第 2/3 步会被跳过，并在 `notes` 里说明「不需要再跑提权插件」——
这就是 `blockedNow` 与 `isAdmin` 的用处：AI 不用猜。

## 确认闸门（人在回路）

- `ai.plan` 为第一个可执行的写步骤发 `I-UNDERSTAND-<8hex>`；记录写在 `var\ai\pending\<hex>.json`，
  **10 分钟有效、绑定 verb+args、用后即焚**（改参数就必须重新 plan）。
- `ai.run` 在 `mutating && apply` 时校验：没有短语 → `confirmRequired=true` 拒绝；短语给错 verb/args → 拒绝；
  重复使用 → 拒绝。
- **诚实的边界**：有执行权的 AI 理论上能自己把短语回填。真正的护栏是「界面每次都弹确认框 + 审计日志」，
  本模块能做到的是**要求显式确认 + 全量留痕**，不假装能拦住自主 AI。

## MCP 服务器（推荐给 AI 宿主用）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools\McpServer.ps1
```

JSON-RPC 2.0 over stdio（每行一条消息），暴露 **4 个工具**（渐进披露，不把 88 个 verb 塞给模型）：

| 工具 | 说明 |
|---|---|
| `lct_manifest` | 能力清单（含 `blockedNow`） |
| `lct_status` | 当前权限画像 |
| `lct_plan` | 目标 → 有序计划 + 确认短语 |
| `lct_call` | 执行 verb（写操作必须 `apply=true` + `confirm`） |

标准调用序列：`initialize` → `notifications/initialized`（通知，服务器**不回包**）→ `tools/list` → `tools/call`。
启动导入模块约 1.9 秒（一次性），之后每次调用毫秒级。每次调用都写 `var\logs\ai-mcp-<日期>.log`。

## VM 探索类 verb 的 AI 用法（2026-11 新增）

`driver.vm.*` 这组 verb 的性质和其他 verb 不同：**单次耗时 2~15 分钟**，
而且**会故意让目标崩溃**（那是数据，不是故障）。

所以对 AI 的建议是：

| 场景 | 建议做法 |
|---|---|
| 只是想知道"这个驱动能做什么" | 直接 `lct_call` 调 `driver.vm.explore`，**不要**先走 `ai.plan` |
| 探索期间 | 用 `apply=true`，但**不要**中途取消（会留下半完成的 VM 状态） |
| 拿到结果后 | `capabilities[]` 是机器写的结论；**要复核时**看 `discover` 的原始 counts，别只看结论句 |
| 崩溃了 | 用 `driver.vm.batch` 的 `-Snapshot` 让它自己恢复；或手动 `driver.vm.snapshot -RevertTo` |

**为什么不需要人工审定**：VM 内的一切崩了回滚快照即可（30 秒）。
**只有"把 VM 结论用到实体机"这一步需要人确认** —— 这一条已写进 `CONTRACT.md §14.3`。

**一个必须告诉使用者的前提**：`driver.vm.explore` 需要本地有 VMware + 一个已开的 VM。
没有 VM 时它会明确报"未配置"，不会静默降级成"假装测过"。

---

## 界面入口（Java UI 第 7 页「AI 助手」）

输入一句话 → `ai.plan` → 显示有序步骤与「当前是否被阻」→ **逐步执行**：
只读步骤直接跑；写步骤弹确认框并把 plan 给的短语传给 `ai.run`。

## 安全红线（写进 `ai.manifest.rules`）

1. 写操作默认只预览，执行必须 `-Apply` + 人工确认短语。
2. 驱动类写操作需要管理员；未提权时不要重试，先去提权。
3. **不要对未知驱动盲发 IOCTL**（可能蓝屏）：draft → 人审 → validate 过指纹 → 预览核对字节 → 才发。
4. 不做隐藏/规避安全产品；所有动作写审计日志。
5. 提权后留下的 SYSTEM 会话必须清理（`plugins.run` 的 PoC 会留 `cmd /K "title … SYSTEM Shell"`）。

## 测试

`tests\AiTest.ps1`（26 断言，已进 `Run-AllGates`）：
清单完整性、流程顺序、`needsElevation` 判定、计划只读且有顺序、短语落盘/校验/用后即焚、
`ai.run` 拒绝无确认与递归、以及 **MCP 全链路**（`tests\McpSmoke.ps1` 起真进程跑 initialize/tools/list/tools/call）。

## 大白话 → goal（本地 Ollama 翻译）

界面「AI 助手」页顶部可以填 **Ollama 地址**（本机 `http://127.0.0.1:11434`，或局域网，例如 `http://192.168.1.100:11434`）和**模型名**（如 `qwen2.5:7b`），配置会自动记住。

按钮「☁ 翻译成目标」把你说的大白话翻成工具认的 goal，并回填到输入框；然后点「★ 一键跑完」。

```powershell
# 命令行等价用法
'{"text":"帮我把 rtcore64 挂上去读一下内核头","endpoint":"http://127.0.0.1:11434","model":"qwen2.5:7b"}' > t.json
core\Engine.ps1 -Verb ai.translate -ArgsFile t.json
# → {"goal":"加载 rtcore64 驱动读内核头，最后清理", "mode":"llm", ...}
```

设计要点（都是故意的）：

- **只做翻译，不执行**：`ai.translate` 不碰系统、不写盘，产物只是"一句话目标"；
  真正执行仍走 `ai.plan` / `ai.do`，而写操作**必须由人确认一次性短语**。LLM 绕不过闸门。
- **连不上就明说**：`mode=error` + 错误里带地址与原因；加 `-Fallback` 则用原文当目标（不假装翻译过）。
- **输出清洗**：去代码块、去「目标：」前缀、去引号、只取第一行、限 80 字（`ConvertTo-LctAiGoalText`）。
- **编码**：不用 `Invoke-RestMethod`（响应头缺 charset 时会把 UTF-8 当 Latin-1，中文变乱码），
  改为拿原始字节 + 强制 UTF-8 解码。
- **测试不需要装 Ollama**：`tests\FakeOllama.ps1` 起一个假的 `/api/generate`（含 `Expect: 100-continue` 处理），
  `tests\AiTranslateTest.ps1` 用它验证正常/不可达/兜底/清洗/端到端。
## 云端 API（OpenAI 兼容 / Anthropic）

`ai.translate` 与 `ai.auto` 都支持三种协议，`provider` 可显式给，也可从地址自动推断：

| provider | 地址示例 | 协议路径 | 鉴权头 |
|---|---|---|---|
| `ollama` | `http://127.0.0.1:11434`（或局域网） | `/api/generate` | 无（有 key 时带 Bearer） |
| `openai` | `https://api.deepseek.com/v1`、`https://api.openai.com/v1`、`https://api.moonshot.cn/v1`、`https://open.bigmodel.cn/api/paas/v4` | `/v1/chat/completions`（或你给的完整 URL） | `Authorization: Bearer <key>` |
| `anthropic` | `https://api.anthropic.com` | `/v1/messages` | `x-api-key` + `anthropic-version: 2023-06-01` |

地址里出现 `openai`/`deepseek`/`moonshot`/`bigmodel`/`dashscope`/`/v1` ⇒ 自动按 openai 协议；
出现 `anthropic`/`claude` ⇒ anthropic；否则 ollama。

### 密钥怎么存

```powershell
# 保存（DPAPI 当前用户加密，写 var\ai\credential.json，磁盘上没有明文）
'{"action":"set","provider":"openai","key":"sk-你的key"}' > k.json
core\Engine.ps1 -Verb ai.cred -ArgsFile k.json

# 查看（只显示 provider / 长度 / 时间，不返回明文）
core\Engine.ps1 -Verb ai.cred

# 清除
'{"action":"clear","provider":"openai"}' > k.json
core\Engine.ps1 -Verb ai.cred -ArgsFile k.json
```

调用时**不用再传 key**：`Get-LctAiCredential` 会按 provider 解密注入。
换 Windows 用户或换机器需重新配（DPAPI 是用户/机器绑定的）。

### 一键完成（ai.auto）

```powershell
'{"text":"把 rtcore64 挂上去读一下内核头","endpoint":"https://api.deepseek.com/v1","model":"deepseek-chat"}' > a.json
core\Engine.ps1 -Verb ai.auto -ArgsFile a.json            # 翻译 + 出计划（不执行）
core\Engine.ps1 -Verb ai.auto -ArgsFile a.json -Apply      # 无 confirm ⇒ needConfirm
```

流程：`text → (配了模型就翻译) → goal → plan → (apply+confirm 才执行)`。
翻译失败不会挡住后面：按原文当目标继续，`translated=false` 会标出来。

### 错误提示

- `HTTP 401/403` → 提示用 `ai.cred` 配 Key
- `HTTP 404` → 提示 OpenAI 兼容要写到 `/v1` 这一级
- `HTTP 429` → 限流/额度
- 连不上 → 直接说“连不上”并给地址

### 界面

AI 页新增：**服务下拉**（本地 Ollama / OpenAI 兼容 / Anthropic / 自定义，切换自动填地址与模型）、
**密钥框**、**🔑 保存密钥**（走 `ai.cred`）、**🔌 测试连接**、**⚡ 一键完成**（翻译→计划→人确认→执行）。
地址/模型/服务选择存 Java Preferences；密钥只进 DPAPI 文件。
# ==================== END docs\reference\AI-INTERFACE.md ====================

# ==================== docs\reference\UI-JAVA.md ====================
# Java UI（Swing）— 架构与实测

> 目标：把"每次动作 2.2 秒、界面假死"的 WinForms 前端，换成一个**常驻 worker + 异步 + 批量填充 + 懒加载**的 Java 界面。
> 后端一行没改：仍然走 `core/Engine.psm1` 的 88 个 verb，测试门禁全部保留。

## 目录

```
ui-java/
  build.cmd           javac 编译（JDK only，无第三方依赖）
  run.cmd             启动界面（会把工作目录切到项目根，worker 才能找到 core\worker.ps1）
  selftest.cmd        无界面自检（打印 METRIC，供门禁断言）
  src/lctui/
    Json.java         极简 JSON 解析/序列化（JDK 没有 JSON，引 Gson 就要下载 jar）
    WorkerClient.java 常驻 worker 客户端：起一次 powershell.exe，之后 stdin/stdout 一行一条 JSON
    Engine.java       异步门面：线程池执行 → 结果回 Swing EDT（界面永不冻结）
    Ui.java           Swing 界面：懒加载页面 / 忙碌条 / 批量表格 / 6 个页面
    SelfTest.java     无界面性能自检
core/worker.ps1       常驻引擎 worker（导入模块一次，循环处理请求）
tests/JavaUiTest.ps1  门禁（编译 + 自检 + 延迟阈值 + 无残留）
```

## 四条需求的落点

| 需求 | 实现 | 实测 |
|---|---|---|
| ① 常驻 worker | `core/worker.ps1` + `WorkerClient`：进程只起一次，模块只导入一次；每条请求 stdout 一行 JSON | 启动导入 **1625 ms**（一次性），之后 `engine.verbs` 连续 20 次平均 **5.65 ms**（原架构 2200 ms/次） |
| ② 异步 + 忙碌提示 | 所有调用走 `Engine.callUi`（后台线程池 → `invokeLater` 回 EDT）；调用期间状态栏显示不确定进度条 + "执行 xxx …" | UI 线程从不阻塞；`run()` 里统一 `busy()/idle()` |
| ③ 表格批量填充 | `Ui.ItemModel extends AbstractTableModel`，`setItems()` 一次性 `fireTableStructureChanged` | 445 条驱动服务 / 251 进程 / 394 设备对象，一次填充 |
| ④ 按页懒构建 | `showPage()` 第一次选中某页时才 `build(key)`，之后复用 | 启动只建导航；6 个页面按需创建 |

## 协义（worker ⇄ UI）

```
→ {"verb":"engine.verbs"}
← {"ok":true,"verb":"engine.verbs","data":{...},"warnings":[],"errors":[],"workerMs":93}
→ {"verb":"driver.ctl.send","args":{"profile":"x","action":"kread","payload":"{...}"},"apply":true}
→ {"verb":"__ping"}                       ← 就绪探测（worker 回 {"ok":true,"pong":true}）
```

- 一律 **UTF-8**（worker 显式设置 `[Console]::Input/OutputEncoding`；否则 Windows 控制台默认 GBK，中文会乱码）。
- worker 的 **stdout 只允许出现 JSON 行**：`Import-Module` 的"未获批准动词"提示会污染协议，已在 worker 里把 verbose/warning/information 全掐掉；客户端还额外跳过任何非 `{` 开头的行（记进 stderr 尾巴），不让协议被一条提示判死。
- 单线程串行处理（引擎本身不是并发的）；Java 侧用线程池排队，保证 UI 不阻塞。

## 界面

左侧导航 6 页：概览 / 驱动加载 / 驱动 Profile / 对象图映射 / 进程 / 通用控制台。

- **概览**：`engine.verbs` 能力表 + availability + worker 启动耗时。
- **驱动加载**：`driver.status` / `driver.list`（批量表格）/ 行详情。
- **驱动 Profile**：`driver.profile.list` 表格 → 选中后 `profile.show` / `validate`（可带 .sys 做指纹比对）/ `driver.devices` / `profile.draft` / `ctl.send` **预览**（不发 IOCTL）/ **应用**（二次确认对话框后才 `-Apply`）。
- **对象图映射**：`driver.map`，可填服务名（留空=全量），结果表 + PnP 权威旁证 + 引擎的边界说明原文。
- **进程**：`process.list` 批量表格。
- **通用控制台**：任意 verb + args JSON，预览/应用两段式 —— 保证 88 个 verb 全都可达，不会因为界面没做页面而缺席。

## 已知边界 / 注意

1. **worker 是单例串行**：多个请求会排队（每条几毫秒，够用）；要真正并发得开 worker 池，目前不需要。
2. **首次启动要等 1.6 秒**（导入 12 个模块）。期间界面已可见、导航禁用、状态栏显示 "worker 启动中…"，不冻结（启动在后台线程）。
3. **`driver.map` 单次约 0.7–1.1 秒**是它自己的活（枚举对象目录 + CIM 查询），不是 IPC 开销。
4. **WinForms 界面（`ui/ConfigUI.ps1`）保留未删**：两者共用同一后端与同一套测试；Java UI 是并行新增，不是替换。
5. 首次运行需要 JDK 21（本机 `D:\DevTools\jdk`，Temurin 21.0.11）；`javac` 必须带 `-encoding UTF-8`（源码含中文），且 **Java 源码不能带 BOM**（javac 会报 `非法字符: '\ufeff'`）。

## 怎么跑

```bat
ui-java\build.cmd        rem 编译（改完源码后）
ui-java\run.cmd         rem 启动界面
ui-java\selftest.cmd    rem 无界面自检（打印 METRIC）
```

门禁：`tests\JavaUiTest.ps1` 已登记进 `tests\Run-AllGates.ps1`。
# ==================== END docs\reference\UI-JAVA.md ====================

# ==================== docs\reference\CAPABILITY-ROUTES.md ====================
# 两条能力路线与前置条件（冲突处理）

> 一句话：**提权路线从普通用户起步，加载驱动路线起点就要管理员** —— 所以顺序只能是「先提权，再加载驱动」。
> 工具默认以普通权限运行，未提权时任何驱动写操作都会被拦住，并告诉你下一步该做什么。

## 两条路线

| | 路线 B：提权 | 路线 A：加载驱动 |
|---|---|---|
| 形态 | 把**漏洞组件当插件**用（`plugins\cve-2026-49176`） | `driver.load` 注册并启动内核驱动 |
| 起点 | 普通用户 | **管理员 / SYSTEM** |
| 终点 | 管理员 / SYSTEM | 内核能力（任意读写 / 执行） |
| 需要先提权吗 | 不需要（它本身就是提权） | **需要** |
| 工具里怎么触发 | 插件调用（预览 → 明确 `-Apply`） | 驱动页 / 通用控制台，预览 → 二次确认 → `-Apply` |

```
普通用户 ──(路线B：提权插件)──> 管理员/SYSTEM ──(路线A：driver.load)──> 内核原语
          ↑ 起点低                       ↑ 这里才允许写驱动
```

## 冲突在哪

- 工具本身**不包含**提权或内核能力，它只是把外部组件编排起来。
- 但 `sc create` / `sc start` / `bcdedit /set` 这些动作**必须**管理员权限才能做。
- 于是：普通权限下点「加载驱动」必然失败。旧实现只回一句「需要管理员权限」，用户不清楚是工具坏了还是缺了什么步骤 —— **这就是要修的冲突**。

## 工具怎么处理（已实现）

### 1) 新只读能力：`capability.status`

```
engine.cmd capability.status
→ data = {
    user, isAdmin, integrityLevel(Low|Medium|High|System), integritySid, integrityRid,
    canLoadDriver,                       // = isAdmin（决定驱动写操作能不能做）
    routes: [ {id:'elevate', requiresElevation:false, from:'普通用户',   to:'管理员/SYSTEM'},
              {id:'driver',  requiresElevation:true,  from:'管理员',     to:'内核能力'} ],
    prerequisite: { order:['elevate','driver'], ok, message, hint },
    capabilityMatrix: [ 每个能力是否需要提权、当前是否可用、原因 ],
    testsigning, secureBoot
  }
```

### 2) 统一闸门与提示（写操作被拦住时）

`core\Capabilities.psm1` 提供**纯函数** `Test-LctCapabilityDriverLoad -IsAdmin <bool>`；
`core\Drivers.psm1` 的三个写操作入口（`driver.load` / `driver.start` / `driver.unload`）都用它生成同一条提示：

> 需要管理员/SYSTEM 权限才能注册 / 启动内核驱动服务：当前进程是 Medium（未提权）；本次未做任何改动。
> 本工具默认以普通权限运行，无法注册/启动内核驱动 —— 请**先**用「提权」路线（把漏洞组件当插件加载，例如
> `plugins\cve-2026-49176`）把自己提升到管理员/SYSTEM，**再**回到本工具执行该操作；**顺序不能反**。

### 3) 界面（Java UI，页面「驱动加载」）

- 顶部**权限横幅**：绿色「管理员（High）· 可以加载驱动」/ 红色「普通用户（Medium）· 不能加载驱动 —— 请先提权」。
- 新增「加载驱动」表单（路径 / 服务名 / startType / ① 预览 / ② 应用+二次确认）。
- 应用失败且错误里含「提权」时，弹窗直接给出**顺序提示**，而不是让用户去猜。

## 验证

`tests\CapabilityTest.ps1`（21 断言，已登记进 `Run-AllGates`）：

- CT-1..3：`capability.status` 字段齐全、完整性级别与 `isAdmin` 自洽（S-1-16 的十进制映射）、两条路线与前置条件正确
- CT-4/5：纯函数闸门的**两个分支**（未提权 ⇒ 拦住 + `need-elevation` + 提示含「提权」「先」；已提权 ⇒ 放行）
- CT-6：`driver.load` 用的统一文案含动作顺序
- CT-7：只读，没有创建任何服务
- CT-8：verb 表登记且 `mutating=false`

## 实测结论（2026-10-29，真非管理员上下文）

用 `tools\RunAsStandardUser.ps1`（explorer 降权技巧，见该文件头注释）以 **Medium 完整性**跑引擎，实测：

| 项 | 结果 |
|---|---|
| 上下文 | `isAdmin=False`、`integrityLevel=Medium`（SID 十进制 8192） |
| `capability.status` | `canLoadDriver=False`、`prerequisite.ok=False`，提示含「请**先**提权…**再**加载…顺序不能反」 |
| `driver.load -Apply` | `ok=False`、`applied=False`、`elevated=False`；服务键 **未被创建**（零副作用） |
| 提权路线（`plugins.run -Apply`） | `exitCode=0`；PoC `payload\result.txt` 出现 `event=SYSTEM_SHELL_STARTED … user=SYSTEM` |
| 副作用 | PoC 会留下 **SYSTEM 身份 cmd.exe**（`cmd /K "title … & whoami"`），验证后必须手动终止；文档注册表已自动还原为原值（ExpandString） |

**结论：提权路线在普通权限下确实成立，因此「先提权、再加载驱动」这条顺序不是空话。**

走不通的方案（别再试）：`runas /trustlevel:0x20000`（受限令牌里 PowerShell 起不来）、
`TokenLinkedToken + DuplicateTokenEx + CreateProcessWithTokenW`（本机 1346/5）。
# ==================== END docs\reference\CAPABILITY-ROUTES.md ====================

# ==================== docs\reference\SAMPLES.md ====================
# 样本库（预置规则）：不会自己找驱动的人，也能拿到能用的驱动

> 这个工具是给**不想/不会自己去找漏洞驱动**的人用的。所以"预置规则"是必须的：
> 打开界面就能看到有哪些驱动可用、对应什么 CVE、能干什么、风险多高，点一下就能拿到。

## 边界（这条线必须一直守住）

| 仓库里放什么 | 仓库里**不放**什么 |
|---|---|
| ✅ 规则：名称、CVE、来源 URL、SHA256、适用系统、能力、风险等级 | ❌ 可执行的漏洞驱动二进制、CVE 利用载荷 |

原因很简单：**规则是知识，载荷是武器**。规则的再分发没有法律风险，把厂商的漏洞驱动打包进你的仓库分发则有；
而用户拿到的体验是一样的——点一下就下载、校验、可用。

## 用起来长什么样

```
界面 第 3 页「样本库」
  ① 刷新目录（samples.list）        看到所有条目 + 本机是否已获取 + 哈希是否对得上
  ② 预览（不下载）                   只打印计划：从哪下、期望哈希、落到哪
  ③ 获取并校验                      真下载 → 强制 SHA256 → 不符直接丢弃（回收站）
  ④ 生成 profile                    拿到文件后立刻静态起草（confidence / needsReview）

命令行
  core\Engine.ps1 -Verb samples.list
  '{"id":"rtcore64-01aa278b"}' > a.json
  core\Engine.ps1 -Verb samples.get -ArgsFile a.json          # 预览
  core\Engine.ps1 -Verb samples.get -ArgsFile a.json -Apply   # 真下载 + 校验

AI
  ai.manifest 里已经包含这两个 verb；AI 可以直接"帮我取 RTCore64 并起草 profile"
```

获取成功后：

```
var\samples\<id>.sys     ← 载荷本体
var\samples\<id>.json    ← 来源记录（URL / 哈希 / 大小 / 时间 / 审计用）
```

## 目录格式（`samples\catalog.json`）

```json
{
  "schema": 1,
  "entries": [
    {
      "id": "rtcore64-01aa278b",
      "name": "RTCore64.sys（MSI Afterburner 4.6.2.15658）",
      "cve": ["CVE-2019-16098"],
      "tags": ["byovd", "lpe", "kernel-rw"],
      "os": ["Windows 10 19045"],
      "capability": ["任意内核内存读写"],
      "risk": "high",
      "verified": true,
      "url": "https://github.com/magicsword-io/LOLDrivers/raw/main/drivers/2d8e4f38b36c334d0a32a7324832501d.bin",
      "sha256": "01aa278b07b58dc46c84bd0b1b5c8e9ee4e62ea0bf7a695862444af32e87f1fd",
      "notes": "本机已实测：driver.load 成功、kread 读回 ntoskrnl MZ"
    }
  ]
}
```

- **`sha256` 是硬门槛**：空哈希的条目（占位）会被拒绝，错误信息直接告诉你"没有哈希就没法校验"。
- 用户可以在 `var\samples\catalog.local.json` 里追加/覆盖条目（同 id 以本地为准），不需要改仓库文件。

## 加一个条目的正确姿势

1. 拿到文件（自己合法取得的），`Get-FileHash <file> -Algorithm SHA256` 算哈希；
2. 把 `id / name / cve / risk / url / sha256` 填进 `samples\catalog.json`（或 `var\samples\catalog.local.json`）；
3. 跑一次 `samples.get` 预览确认 URL 与哈希；
4. 真获取一次，确认哈希门通过、`var\samples\<id>.sys` 出现；
5. 实测 `driver.load`（本机 testsigning 已开），确认行为后把 `verified` 改成 `true`，并在 `notes` 写清实测结论。

## 安全提醒（会写进条目 notes）

- 加载漏洞驱动后，**本机任何用户都能借此拿到内核权限**；测完立刻 `driver.unload`。
- 未知 IOCTL 不要盲发：先 `driver.profile.draft`（只读）→ 人审定 → `profile.validate` 过指纹 → `ctl.send` 预览核对字节 → 才 `-Apply`。
- 加载/卸载需要管理员；普通权限下引擎会拦住并提示"请先提权"（见 `docs\CAPABILITY-ROUTES.md`）。

## 内置条目

| id | 状态 | 说明 |
|---|---|---|
| `rtcore64-01aa278b` | ✅ 可用（verified） | RTCore64，本机实测过：load 成功、kread 读回 ntoskrnl `MZ`、设备 `\Device\RTCore64` |
| `placeholder-intel-ntiolib` | ⬜ 占位 | 无 URL/哈希，`samples.get` 会拒绝；填好后启用 |
| `placeholder-cpuz` | ⬜ 占位 | 同上 |

## 测试

`tests\SamplesTest.ps1`（24 断言，已进 `Run-AllGates`）：
目录可读、id 严格校验（穿越/盘符/分隔符/超长全拒）、哈希格式校验、**预览不落盘**、
占位条目拒、**哈希不符丢弃且无残骸**、哈希正确才落盘并写来源记录、未知 id 拒、只写 `var\samples`。
全部用本地临时文件，**不访问网络**、不加载驱动、不发 IOCTL。
# ==================== END docs\reference\SAMPLES.md ====================

# ==================== docs\reference\CTL-SIMPLIFY.md ====================
# IOCTL 操作简化（A + B + C）

> 目标：**不让小白写结构体 JSON**。以前发一个 IOCTL 要手写 48 字节结构体，现在最少的写法是一行
> `addr=@ntoskrnl`。

## B：payload 三种写法（都收）

```powershell
# ① JSON（老写法，仍然支持）
-Payload '{"addr":"0xFFFFF80142A00000","readSize":4}'

# ② 简写（推荐给小白）：key=value，逗号/分号/换行分隔
-Payload 'addr=0xFFFFF80142A00000,readSize=4'

# ③ 全省略：用 profile 里 action.presets 的默认值
-Payload ''            # 等价于不传
```

并且值里支持 **`@ntoskrnl`**：自动取内核基址（`psapi!EnumDeviceDrivers`），省掉"自己去查地址"：

```
-Payload 'addr=@ntoskrnl'      → addr 自动变成 0xFFFFF80142A00000（本机实测值）
```

也可以单独查：`Engine.ps1 -Verb driver.kernelbase`（只读）。

## A：profile 里的 `presets` 与 `require`

```json
"actions": {
  "kread": {
    "ioctl": "0x80002048",
    "require": ["addr"],                    // 必须由人给，预设不能代替
    "presets": { "readSize": 4, "offset": 0 },   // 其余字段自动补
    "in": [ ... 7 个字段 ... ],
    "out": [ ... ]
  }
}
```

- `presets` 降低输入量：只给 `addr`，`readSize`/`offset` 自动补。
- `require` 是**安全门**：这些字段不能靠默认值，必须人显式给。
- **额外硬门（本次新增）**：如果 action 既没有 `presets` 也没给 payload，而动作确实需要输入 ⇒ **拒绝执行**。
  原因很直接：字段会按 0 填充，等于向 **0 地址**发 IOCTL，几乎必然立刻蓝屏。

## C：目录条目自带已验证 profile，下载后自动落盘

`samples\catalog.json` 的条目可以带一个 `profile`（纯数据）。`samples.get -Apply` 在哈希校验通过后：

1. 把 profile 的 `target.sha256` 改成**实际文件的哈希**（目录里只是声明）；
2. `driver.profile.save` 落盘到 `var\driver-profiles\<id>.json`（内部先过 schema 校验）；
3. 若同名 profile 已存在 ⇒ **跳过**（不覆盖人工审定过的版本）。

于是「下载样本 → 立刻能发 action」这中间**没有手工步骤**。

配套改动：`driver.ctl.send` 定位 `.sys` 时，候选里新增了
`var\samples\<文件名>` 与 `var\samples\*.sys`（按 SHA256 精确匹配）——刚下载的样本不需要再手动指路。

## 小白完整流程（现在）

```powershell
# 1) 取样本（哈希不符直接丢弃）
'{"id":"rtcore64-01aa278b"}' > a.json
Engine.ps1 -Verb samples.get -ArgsFile a.json -Apply
#    → var\samples\rtcore64-01aa278b.sys + 自动落 profile

# 2) 加载（服务名自动推导）
'{"path":"<上面的 .sys>"}' > u.json
Engine.ps1 -Verb driver.use -ArgsFile u.json -Apply

# 3) 发一个动作（只预览；加 -Apply 才真发）
'{"profile":"rtcore64-01aa278b","action":"kread","payload":"addr=@ntoskrnl"}' > c.json
Engine.ps1 -Verb driver.ctl.send -ArgsFile c.json

# 4) 清理
Engine.ps1 -Verb driver.cleanup -Apply
```

## 测试

`tests\CtlSimplifyTest.ps1`（16 断言，已进 `Run-AllGates`）：本地目录条目（不联网）+ 假驱动文件，
验证 **C 自动落盘**、**A 的 require 拦截**（缺 addr 必须拒）、**B 简写/JSON/@ntoskrnl/presets**、
坏简写拒绝、`kernelbase`、重复获取不覆盖、清理无残留。**全程不发送任何 IOCTL、不加载驱动。**
# ==================== END docs\reference\CTL-SIMPLIFY.md ====================

# ==================== core\driver-profiles\README.md ====================
# core\driver-profiles\ —— 内置驱动 profile 目录

本目录放**随工具分发**的驱动 profile（`*.json`，纯数据）。它允许为空。

## 为什么需要 profile

驱动控制接口**不自描述**：`.sys` 里没有 IOCTL 元数据，设备名也没有标准。所以"通用加载器"只有两条路：

1. **自研驱动遵守我们发布的 ABI**（那么 ABI 就是文档，profile 只是把它写成数据）；
2. **每个第三方/漏洞驱动一份 profile**，描述"怎么调用它"。

通用的是**格式 + 执行引擎**，不是驱动本身。任何声称"任意驱动拿来就能执行任意命令"的说法都在骗人。

## profile 的三条来路（2026-11 更新，按代价从高到低）

| 来路 | 命令 | 代价 | 用在哪 |
|---|---|---|---|
| **① 手写** | 编辑 JSON | 需要读懂驱动的 IOCTL 结构 | 需要长期维护、要精确语义的场合 |
| **② draft + 审定** | `driver.profile.draft` → 人工补 `actions` | 中等 | **实体机**使用前的标准路径 |
| **③ 探测生成** | `driver.profile.fromprobe`（或 `driver.vm.explore` 全自动） | 约 2 分钟 / 14 分钟 | **虚拟机里**实测 |

**关键区分 —— 要不要人工审定，取决于「在哪里用」**：

```
在 VM 里测         →  不需要审定。崩了回滚快照 30 秒（见 CONTRACT.md §14.3）
应用到实体机        →  必须审定。这里的错误代价是用户机器蓝屏
```

所以 `fromprobe` 的产物带的是：

```json
"source": { "generatedBy": "driver.profile.fromprobe",
            "probeGenerated": true,
            "verifiedInVm": true }     // 注意：没有 needsReview
```

**它能直接喂给 `driver.vm.matrix`**。但要拿到真实系统上跑，请自己负责复核。

### 探测产物能自动填什么

| 字段 | 来源 |
|---|---|
| `target.sha256` / `fileName` | 算 |
| `locate.candidates` | 静态扫（UTF-16 字符串 + xref） |
| `actions[].ioctl` | `vm.discover` 暴力扫 / `dispatch` 跳转表识别 / 显式指定 |
| `actions[].in` | `vm.fields` 差分探测（逐块改 payload，看哪块影响行为） |
| `actions[].out` | **不写** —— 实测多数 buffered 驱动的 out 与 in 同构，执行器按 in 推导 |
| `presets` | 探测时扫 `1/4/8/16`，取"能让返回数据非全 0"的值 |
| `layout.method` | **`ioctl & 3`**（0=buffered 1=in-direct 2=out-direct 3=neither） |
| `risk.level` | `method==3` 或探测中出现崩溃 ⇒ `bsod` |

**⚠ 最容易踩的坑**：探测产物的 `presets` 如果是空的，所有字段默认 0 → `readSize=0` →
**驱动什么都不读直接返回成功**，于是矩阵里一堆 `ok-data` 看起来"无害"，其实根本没干活。
`fromprobe` 现在会扫 preset，扫不到会**明确警告结论不可信**（详见 `docs\PITFALLS.md` A1）。

---

## 本版不预置任何真实驱动的 profile

**这是刻意的**：一个未经人工确认 IOCTL 语义与输入结构的 profile，`-Apply` 一下就可能立刻蓝屏。
所以内置目录留空，请用 `driver.profile.draft` 生成草案、人工审定后再收藏：

```
driver.profile.draft  -Path <某.sys>          # 静态、只读：PE 解析 → 设备名候选 → IOCTL 候选 → confidence
driver.profile.fromprobe -SysPath <某.sys> -Ioctl <码>   # 差分探测 → 自动合成可用 profile（约 2 分钟）
driver.profile.save   -Id <id> -Json <草案>   # 默认只预览；-Apply 写 user 来源：var\driver-profiles\<id>.json
driver.profile.validate -Id <id> -Path <.sys> # schema + target.sha256 指纹门 + 内存沙盒（不碰内核）
driver.devices        -Name <service>         # 注册表解 .sys 路径 + 候选入口 CreateFile 可用性（不发 IOCTL）
driver.ctl.send       -Profile <id> -Action <a> -Payload <json>   # 默认只预览（打印 IOCTL + 缓冲区十六进制）
driver.ctl.send       ... -Apply              # 真发 DeviceIoControl
```

三个来源（`driver.profile.list -Source builtin|user|plugin`）：

| 来源 | 目录 | 谁写 |
|---|---|---|
| `builtin` | `core\driver-profiles\*.json`（本目录） | 随工具分发，`driver.profile.save` **不会**写这里 |
| `user` | `var\driver-profiles\*.json` | `driver.profile.save`（写入 UTF-8 **无 BOM** JSON） |
| `plugin` | `plugins\<id>\driver-profiles\*.json` | 插件自带 |

读取侧对 BOM 容错（`TrimStart([char]0xFEFF)` 之后再 `ConvertFrom-Json`）。

## profile 形状（契约 docs\CONTRACT.md §13.4）

```jsonc
{
  "id": "rtcore64-1.3.1",
  "kind": "driver-profile",
  "engineApi": 2,
  "target": { "sha256": "<.sys 的 SHA-256，必填>", "sha256AnyOf": ["<可选：多个受支持版本>"], "fileName": "RTCore64.sys" },
  "locate": { "strategy": "symlink|interfaceGuid|serviceImagePath", "candidates": ["\\??\\RTCore64"], "interfaceGuid": "{...}", "serviceNameHint": "RTCore64" },
  "handshake": { "action": "ping", "expect": { "ioctl": "0x80002000", "minOutBytes": 4 } },
  "actions": {
    "kread":  { "ioctl": "0x80002048", "kind": "read",  "in": [{"name":"addr","type":"u64"}], "out": [{"name":"value","type":"bytes","len":8}] },
    "kwrite": { "ioctl": "0x8000204C", "kind": "write", "readBack": "kread",
                "in": [{"name":"addr","type":"u64"},{"name":"value","type":"bytes","len":8}] }
  },
  "layout": { "method": "buffered|neither|inout", "align": 8, "endian": "little" },
  "risk": { "level": "low|medium|bsod", "notes": "写坏地址立刻蓝屏；写前必须记录原值" },
  "requires": { "restart": false, "admin": true, "elevation": "admin|system" }
}
```

* **纯数据**：不含任何可执行代码。schema 会拒绝 `$(`、反引号、`Invoke-*`、`Add-Type` 等片段，引擎**永不 eval** profile 内容。
* **类型（首版）**：`u8/u16/u32/u64/i32/i64/bytes(len|lenFrom|lenOf)/cstr(可带 len 容量)/guid/handle`。
  * `len`：定长；`lenFrom`：长度 = **前一个字段的值**（长度前缀）；`lenOf`：长度 = 前一个字段的**字节大小**。
  * **小端**打包；每个字段按 `min(字段大小, layout.align)` 对齐（`align` 必须是 2 的幂，≤ 64）。
    （`guid` 用 Windows 内存布局：Data1/2/3 小端、Data4 原序。）
* **动作闸门**：
  * `risk.level=bsod` 的动作默认禁用，必须显式 `-OverrideBsod`（结果里红字/`[高危]` 提示 + 审计日志）。
  * `kind=blindscan`（盲扫）另需 `-IUnderstand`；首版不允许 `-Apply` 盲扫。
  * `layout.method=neither`（METHOD_NEITHER：驱动直接解引用用户指针）自动按 bsod 风险处理。
  * **写类动作无原值不写**：`readBack`（或 `kind=read` 且输入字段重合的动作）读不到原值 ⇒ 拒绝执行写；
    写成功后必生成还原脚本（`var\driver-profiles\restore\` 下的 `.ps1` / `.cmd` / `.json`）。
* **指纹门**：`target.sha256` 与实际 `.sys` 不符 ⇒ 一律拒绝（布局错版本必蓝屏），`-SkipFingerprint`
  只在"文件定位不到"时可用；`.sys` 缺失时默认拒绝执行。

## 安全语义（必须遵守）

1. `driver.ctl.send` **默认只预览**：不 `CreateFile` 设备、不发任何 IOCTL，只打印将发送的 IOCTL 与缓冲区十六进制。
2. **预览/校验/设备探测永不对真实设备发未知 IOCTL**（未知 IOCTL 可能立刻蓝屏）。
3. 执行路径**只用 profile 声明的候选入口**；`driver.devices` 里那些按服务名派生的候选只用于排查，
   不会拿去写。
4. 设备对象名 ↔ 驱动服务名在用户态**没有权威映射**，工具只按名字匹配并如实报告（匹配不上就是 0），不猜。
# ==================== END core\driver-profiles\README.md ====================
