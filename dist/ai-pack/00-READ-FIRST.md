
# ==================== AI-PACK-README ====================
# LocalConfigTool —— AI 特供阅读包

> **这不是可执行版本，是"一次上传就能让 AI 读懂整个项目"的材料包。**
>
> 正常发布包（`LocalConfigTool-final-*.zip`，47 文件）才是可运行的。
> 这个包把源码按「阅读主题」合并成 **13 个文件**，因为有些 AI 平台单次上传上限是 20 个文件。

---

## 这个包里有什么

| 文件 | 内容 | 建议读法 |
|---|---|---|
| `01-README.md` | 项目总览：两代定位、四步闭环、三种用法、88 个 verb 分类 | **先读** |
| `02-methodology.md` | 为什么这么设计（WHY + DECISIONS + WORKFLOW） | **再读**，理解"为什么" |
| `03-core-engine.ps1` | 引擎入口（`Engine.ps1` + `Engine.psm1`）：verb 表 + 派发 | 想知道"有哪些 verb、怎么派发" |
| `04-core-driver.psm1` | 驱动分析六个模块（Drivers / DriverProfiles / DriverVm / DriverMap / DriverProbe / DriverAudit） | **第二代核心**，四步闭环的实现 |
| `05-core-system.psm1` | 系统配置模块（Registry / Accounts / Processes / Wdac / WatchHost / Capabilities / Samples） | 第一代能力 |
| `06-core-support.psm1` | 支撑模块（Logging / Backup / Plugins / PluginSdk / Ai） | 基础设施 |
| `07-tools.ps1` | MCP 服务器 + 辅助脚本（`McpServer.ps1` 等） | 看"怎么被集成" |
| `08-docs-contract.md` | 接口契约（Result 形状、verb 清单、模块签名、铁律）+ 架构分层 | 想改代码必读 |
| `09-docs-pitfalls.md` | 踩坑速查（§1-§9 按主题），每个坑带判据 | **改之前扫一眼** |
| `10-docs-integration.md` | MCP 接入指南 + 文档地图 + 关键决策速查 | 想接进别的程序 |
| `11-presets.json` | 预设包（`presets/account-login.json`） | 数据结构样例 |
| `12-samples.json` | 样本库目录（`samples/`） | 数据结构样例 |
| `13-plugins.md` | 插件说明（`plugins/cve-2026-49176/README.md`） | 提权插件长什么样 |

---

## 30 秒了解这个项目

**它是什么**：一个 Windows 本地工具的引擎，**88 个 verb**，通过 **MCP**（4 个工具）暴露给任何 AI 宿主。

**两代能力**：

```
第一代（46 verb）：系统配置 / 提权 / 进程 / WDAC / 驱动加载
第二代（40 verb）：BYOVD 驱动分析 —— 用 kread 读 DRIVER_OBJECT，反汇编分派函数，
                  枚举跳转表，反推每个 IOCTL 码要什么参数
```

**核心方法论（四步闭环）**：

```
① driver.vm.anchor            9 秒    → IRP_MJ_DEVICE_CONTROL 的精确 RVA
② driver.desasm.function      247ms   → IOCTL 基址 + 表大小 + 跳转表位置
③ driver.desasm.dispatchmap   392ms   → 18 个码 → 各自 case 分支
④ driver.desasm.branchparams  <1 秒   → 每个分支要什么参数（inSize/偏移/宽度/必填）
⑤ driver.desasm.payloadmap    ~5 秒   → 每码一份 payload（危险分支自动跳过）
⑥ driver.vm.matrix            52 秒   → 每码的实际行为
```

**静态部分（②③④⑤）不需要 VM**，纯 rizin + PE 解析。

**为什么这个顺序反直觉**：动态不是用来"验证静态"，是用来"给静态一个精确起点"。
一旦知道分派函数在 RVA `0x1450`，"覆盖率 5.6%"、"58 个 87 不可区分"、"全量反汇编 90 秒"
这三个问题同时作废。

---

## 读代码的入口

**如果你只读一个文件**：`04-core-driver.psm1` 里的这四个函数（按调用顺序）：

```
Get-LctVmAnchor（在 DriverVm 里，实际叫 Invoke-LctVmAnchor）
  ↓ 给出 ioctlDispatchRva
Get-LctPrfFunctionDisasm
  ↓ 给出 ioctlBase / tableSize / jumpTableKind / leaTargets
Get-LctPrfDispatchMap
  ↓ 给出 handlers（每个码 → 分支 RVA）
Get-LctPrfBranchParams
  ↓ 给出 inSize / reads / writes / nullChecks / calls
Get-LctPrfPayloadMap
  ↓ 给出每码的 inSize + inHex + patch + dangerous
```

**再往下**：`Invoke-LctVmMatrix` 吃 `payloadMap` 跑动态验证。

---

## 与其他版本的差别

| | 本包（AI 特供） | 发布包（可运行） |
|---|---|---|
| 文件数 | **13** | 47 |
| 用途 | **让 AI 读懂** | **让人跑起来** |
| 代码 | 已合并（带边界标记） | 原始结构 |
| UI | 无 | 无（已排除） |
| 能否运行 | **不能**（合并后结构变了） | 能 |

**代码合并时保留了文件边界标记**，形如：

```powershell
# ==================== core/DriverProfiles.psm1 ====================
# （原文件内容）
# ==================== END core/DriverProfiles.psm1 ====================
```

**所以 AI 能清楚看到"这段代码原来属于哪个文件"。**
# ==================== END AI-PACK-README ====================
