# LocalConfigTool

> **一个 Windows 驱动分析工具。给一个 `.sys`，说清它有什么能力、哪里会被搞坏。**
>
> 每条结论的裁判是**内核返回码**（VM 里真发 IOCTL），不是 AI 的推理。

---

## 零、它解决什么问题

**AI 读代码说「这里有个漏洞」→ 你没法验证 → 只能信，或者不信。**

而漏洞分析的误报代价特别高：

- 信了 → 可能白干两小时逆向，或者把假漏洞报给客户
- 不信 → 可能漏掉真漏洞

**本项目的核心主张：不信 AI 说的，信内核返回的。**

| AI 可能会说 | 本项目怎么回答 |
|---|---|
| "这个 IOCTL 码有效" | **VM 发一次** → `87`（参数不对）还是 `ok-data`（通了） |
| "这个分支能写任意地址" | **反汇编看**有没有 `mov [reg+reg], x` |
| "这个参数是 48 字节" | **看 `cmp edx, 48`** |
| "这个驱动能加载" | **`driver.load`** → 系统返回码 |
| "这个畸形输入会崩" | **VM 真崩了** → tools 掉线 |

**每一条结论，都能追到一个「内核返回的字节」。**

**而这是这个工具区别于"AI 代码审计"的地方**：**它不产生解释，它产生证据。**

> ⚠️ **但它只证明到 L2/L3。** 能证明"能读/能写/能提权"，
> 不能证明"能杀掉某个安全软件"——后者需要靶标、双 VM 和额外授权，
> 详见 [`docs/ATTRIBUTION.md`](docs/ATTRIBUTION.md)。

---

## 一、它做什么（三件事）

| 阶段 | 问题 | 怎么回答 |
|---|---|---|
| **分析** | 这个驱动能做什么？ | 静态反汇编 + VM 动态验证 |
| **发现** | 它哪里会被搞坏？ | 差分探测 + 变异测试（结构化 fuzzing） |
| **建模** | 怎么把结论变成可复用的？ | 自动生成 profile |

**三个阶段都做，不分家。**

---

## 二、九个能力

| # | 能力 | 代表 verb | 需要 VM |
|---|---|---|---|
| **A** | **漏洞分析**：攻击面 / 参数形状 / 危险判定 | `desasm.dispatchmap` / `branchparams` / `payloadmap` | 否（②③④） |
| **B** | **漏洞发现**：找出能被搞坏的地方 | `vm.fields` / `vm.matrix` / `vm.explore` / `ctl.probe` / `batch.scan` | 是 |
| **C** | **建模**：驱动 → 可复用 profile | `profile.fromprobe` / `profile.draft` | 部分 |
| **D** | **驱动生命周期**：加载/卸载/验证/清理 | `driver.use` / `release` / `cleanup` / `verify` | 否 |
| **E** | **VM 沙箱**：准备/推送/快照/配置；**防护状态对照组**（`-Witness` 只读采集 / `-Clean` 关闭实时保护） | `vm.prepare` / `push` / `snapshot` / `config` | — |
| **F** | **系统配置**：注册表/账户/进程/WDAC/备份 | `registry.*` / `account.*` / `process.*` / `wdac.*` | 否 |
| **G** | **AI 辅助**：大白话 → 计划 → 执行 | `ai.plan` / `ai.do` / `ai.auto` | 否 |
| **H** | **样本管理**：下载 + 哈希校验 | `samples.list` / `samples.get` | 否 |
| **I** | **VM 内核调试**：把双机调试的配置压成一条命令 | `vm.debug.status` / `prepare` / `script` / `attach` / `collect` | 是 |

**共 94 个 verb。`driver` 系占 45 个（48%）。**

> **防护状态对照组**：`vm.prepare -Witness` 只读采集 AV 状态与 Defender 事件，`-Clean` 关闭实时保护并回读确认。
> 用途是"见证轮（AV 开）/ 干净轮（AV 关）"差分——安全软件不能当检测器（新驱动不在库），但被真的杀掉是不可伪造的能力证明。
> 判据单向：杀掉 = 真；没反应 ≠ 假。详见 `docs/WORKFLOW.md` §4.10。

---

## 三、四步闭环（第二代核心方法论）

```
① driver.vm.anchor            9 秒    → IRP_MJ_DEVICE_CONTROL 的精确 RVA
② driver.desasm.function      247ms   → IOCTL 基址 + 表大小 + 跳转表位置
③ driver.desasm.dispatchmap   392ms   → 18 个码 → 各自 case 分支
④ driver.desasm.branchparams  <1 秒   → 每个分支要什么参数
⑤ driver.desasm.payloadmap    ~5 秒   → 每码一份 payload（危险分支跳过）
⑥ driver.vm.matrix            52 秒   → 每码的实际行为
```

**①②③④⑤ 是纯静态**（不需要 VM）；**①⑥ 需要 VM**。

**为什么顺序反直觉**：动态不是用来"验证静态"，是用来"给静态一个精确起点"。

一旦知道分派函数在 RVA `0x1450`：
- **"覆盖率 5.6%"** → 不需要覆盖率（只读那一个函数）
- **"58 个 87 不可区分"** → 不需要区分（表就是答案）
- **"全量反汇编 90 秒"** → 不需要全量（只读 400 字节）

**三个问题同时作废** —— 这是"换坐标系"，不是"优化"。

---

## 四、凭什么信它的结论：**VM 是裁判，不是沙箱**

| | AI 推理型工具 | 本项目 |
|---|---|---|
| 结论来源 | AI 读代码后的推理 | **内核返回的返回值** |
| 能否证伪 | ❌ 不能 | ✅ **能**（`ok-data` / `87` / `1450` / BSOD） |
| 错了会怎样 | 静默错，且看着有道理 | **立刻暴露** |

**实测数据（每一条都是"内核说的"）**：

| 结论 | 谁说的 |
|---|---|
| `0x80002048` 是 kread，inSize=48 | **VM：`ok-data, ret=48`** |
| `0x80002040` 资源不足 | **VM：`error 1450`** |
| `0x80002008` 要 2 字节端口号 | **VM：`error 87`** + 静态：分支有 `in al, dx` |
| **`addr=1 + readSize=4` 会挂起** | **VM：`timeout`**（**这是一个真实缺陷**，CWE-400/476 类） |

**"崩了不心疼"只是副产品和入场券，"可证伪"才是为什么要开庭。**

---

## 五、能力矩阵：按「你想知道什么」

| 你想知道 | 用哪个 |
|---|---|
| 这个驱动有几个 IOCTL 入口 | `desasm.dispatchmap` |
| 每个入口要什么参数 | `desasm.branchparams` |
| 哪些入口危险 | `desasm.payloadmap`（`dangerous`） |
| 每个入口实际怎么响应 | `vm.matrix` |
| **哪个字段没被检查** | **`vm.fields`**（差分探测 = 黑盒逆向，**不需要反汇编**） |
| **有没有边界缺失 / 挂起** | **`vm.matrix`（边界变异）** |
| **一堆驱动里哪些值得看** | **`batch.scan`**（L0/L1/L2/L3 分级） |
| **一个完全陌生的驱动** | **`vm.explore`**（14 分钟，一键全自动） |
| 怎么变成可复用 profile | `profile.fromprobe`（自动填 9 个字段） |
| **这个结论凭什么可信** | **VM 里的返回码** |

---

## 六、边界：**能证明到哪一级**

**"漏洞存在"和"漏洞能被利用"是两件事。** 而实测分两段 —— **先分析，再验证**：

| 层 | 在哪 | 用什么 | 干什么 | 证明了什么 |
|---|---|---|---|---|
| **L1** | **VM A** | **工具驱动**（RTCore64 等）的 kread | 读出被测驱动的起点（`DRIVER_OBJECT` / dispatch table） | **分析手段可用** —— 不是漏洞 |
| **L2** | **VM A** | 工具驱动 kread + 反汇编 | 分析接口形状（码 → 分支 → 参数要求） | **产出测试计划** —— 不是漏洞 |
| **L3** | **VM B** | **被测驱动自己的 IOCTL** | 发它，改 token → `whoami` 变 SYSTEM | **漏洞能实际生效** ← 第一次真验证 |
| **L4** | **VM B** | **被测驱动自己的 IOCTL** | 发它，对抗保护（PPL / 自保） | 漏洞强度 |
| **L5** | **VM B** | **被测驱动自己的 IOCTL** | 发它，击杀靶标 | 漏洞强度（需授权） |

**分界线在 L2/L3 之间**：

- **L1/L2 在 VM A 上**：用已知漏洞驱动当"显微镜"，把被测驱动打开看一眼
  —— **这时候工具的能力（kread/kwrite）和"漏洞"无关**
- **L3 起在 VM B 上**：**被测驱动自己被发 IOCTL**，效果必须用户态可见
  —— **这才是"漏洞能力"**

**为什么 L1/L2 不能算"漏洞能力"**：

> **用 RTCore64 的 kread 读出 `MZ`，证明的是"RTCore64 能读"，不是"被测驱动能读"。**
>
> **把工具的读写当成漏洞的能力，是循环论证。**

**明确不做**：

- **不开 testsigning** —— 它让"谁加载了什么"不可审计（任何 4KB 内核代码都能进来）
- **不分析无签名驱动** —— 同上；**BYOVD 的驱动本来就有签名，不需要测试模式**
- **不对第三方安全产品做未授权测试** —— 那是攻击，不是分析

**为什么边界要写这么细**：

> **"火绒死了"证明"存在某个漏洞"，不证明"是那个分支干的"。**
>
> 后者要靠**归因**：A 出计划 → B 执行 → 效果用户态可见。
> 详见 [`docs/ATTRIBUTION.md`](docs/ATTRIBUTION.md)。
---

## 七、怎么用

### MCP（主入口，被任何 AI 宿主集成）

```
tools\McpServer.ps1   ← 4 个工具：lct_manifest / lct_status / lct_plan / lct_call
```

**已接入 DSH**（`~/.dsh/profiles/desktop/cordis.patch.yml`）。

**接入其他宿主**（Claude Desktop / Cursor / 自写程序）：见 `MCP-INTEGRATION.md`。

> **必须用 `pwsh.exe`** —— `powershell.exe` 5.1 在 node spawn 下会崩 `0xC0000005`。

### 命令行

```bat
engine.cmd -Verb <verb> [-ArgsFile <json>] [-Apply]
```

94 个 verb，与 MCP 等价。**测试和 CI 靠它**。

### 界面

**本项目没有图形界面。** 唯一入口是 MCP（见 `docs\MCP-INTEGRATION.md`）与 `engine.cmd`。

> 历史 UI（WinForms `ui\ConfigUI.ps1` 与 Java `ui-java\`）已于 2026-12-13 移除：
> 不在发布包里、不是主入口，且每次改 verb 都要跟着同步，维护成本高于收益。

---

## 八、文档（**只读这一份就够**）

**上面已经包含了：定位、能力、方法论、边界、用法。**

**`docs/` 主目录只有 7 个**（其余在子目录，不在入口上）：

| 文档 | 什么时候看 |
|---|---|
| `docs/WORKFLOW.md` | 四步闭环的每一步细节 + 实测数据 |
| `docs/PITFALLS.md` | **改代码之前扫一眼**（每个坑带判据） |
| `docs/CONTRACT.md` | 要改代码：Result 形状 / verb 清单 / 签名 / 铁律 |
| `docs/ARCHITECTURE.md` | 分层与依赖（19 个模块） |
| `docs/MCP-INTEGRATION.md` | 接进 DSH / Claude / Cursor 的具体配置 |
| `docs/DESIGN.md` | **设计背景**：为什么这个解法成立、排除了什么、什么条件下会失效 |
| `docs/ATTRIBUTION.md` | **归因**：怎么证明"是那个漏洞干的"（效果≠因果、双 VM、交叉验证、证据分级） |

**子目录（按需查，不在入口上）**：

| 目录 | 内容 |
|---|---|
| `docs/reference/` | 7 份专项：`DRIVER-ABI` / `PLUGIN-SDK` / `AI-INTERFACE` / `CAPABILITY-ROUTES` / `SAMPLES` / `CTL-SIMPLIFY` / `DESIGN-RIZIN` |
| `docs/history/` | `ANALYSIS-ROADMAP.md`（933 行日记，**不是使用文档**） |

## 九、验收

```bat
tests\Run-AllGates.ps1
```

**25 道门禁**全绿才算交付。（原 28 道；2026-12-13 移除 3 条与 UI 绑定的门禁：UiPageSmoke / JavaUiTest / SelfCheck）

---

## 十、一句话

> **它回答"这个驱动能做什么、哪里会被搞坏"，  
> 并且每一条都能被人在 VM 里重跑验证 ——  
> 这是"分析"和"讲故事"的区别。**