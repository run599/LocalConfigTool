
# ==================== README.md ====================
# LocalConfigTool

> **一个 Windows 驱动分析工具。给一个 `.sys`，说清它有什么能力、哪里会被搞坏。**
>
> 每条结论的裁判是**内核返回码**（VM 里真发 IOCTL），不是 AI 的推理。

---

## 一、它做什么（三件事）

| 阶段 | 问题 | 怎么回答 |
|---|---|---|
| **分析** | 这个驱动能做什么？ | 静态反汇编 + VM 动态验证 |
| **发现** | 它哪里会被搞坏？ | 差分探测 + 变异测试（结构化 fuzzing） |
| **建模** | 怎么把结论变成可复用的？ | 自动生成 profile |

**三个阶段都做，不分家。**

---

## 二、八个能力

| # | 能力 | 代表 verb | 需要 VM |
|---|---|---|---|
| **A** | **漏洞分析**：攻击面 / 参数形状 / 危险判定 | `desasm.dispatchmap` / `branchparams` / `payloadmap` | 否（②③④） |
| **B** | **漏洞发现**：找出能被搞坏的地方 | `vm.fields` / `vm.matrix` / `vm.explore` / `ctl.probe` / `batch.scan` | 是 |
| **C** | **建模**：驱动 → 可复用 profile | `profile.fromprobe` / `profile.draft` | 部分 |
| **D** | **驱动生命周期**：加载/卸载/验证/清理 | `driver.use` / `release` / `cleanup` / `verify` | 否 |
| **E** | **VM 沙箱**：准备/推送/快照/配置 | `vm.prepare` / `push` / `snapshot` / `config` | — |
| **F** | **系统配置**：注册表/账户/进程/WDAC/备份 | `registry.*` / `account.*` / `process.*` / `wdac.*` | 否 |
| **G** | **AI 辅助**：大白话 → 计划 → 执行 | `ai.plan` / `ai.do` / `ai.auto` | 否 |
| **H** | **样本管理**：下载 + 哈希校验 | `samples.list` / `samples.get` | 否 |

**共 88 个 verb。`driver` 系占 40 个（45%）。**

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

## 六、边界：分析完整，**利用链不做**

| 漏洞分析要回答的 | 本项目 |
|---|---|
| ① 攻击面多大 | ✅ |
| ② 每个入口能做什么 | ✅ |
| ③ 哪些能力超出合理边界 | ✅ `dangerous` 判定 |
| ④ **这些结论对不对** | ✅ **VM 真发 IOCTL** |
| ⑤ 串成利用链 / 生成 PoC | ❌ **不做** |

**①②③ 就是漏洞分析，④ 让它可证伪，只有 ⑤ 是"漏洞利用"。**

**"不利用"和"不分析"是两件事。这个工具不做前者，后者做得很完整。**

**不做的还有**：判断这个洞是不是全网首例（CVE 流程）。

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

88 个 verb，与 MCP 等价。**测试和 CI 靠它**。

### Java UI（可选，**不在发布包里**）

`ui-java\build.cmd` 单独构建。给"想看图"的人（批量分诊表 / 分析报告 / 矩阵视图）。

---

## 八、文档（**只读这一份就够**）

**上面已经包含了：定位、能力、方法论、边界、用法。**

**`docs/` 主目录只有 6 个**（其余在子目录，不在入口上）：

| 文档 | 什么时候看 |
|---|---|
| `docs/WORKFLOW.md` | 四步闭环的每一步细节 + 实测数据 |
| `docs/PITFALLS.md` | **改代码之前扫一眼**（每个坑带判据） |
| `docs/CONTRACT.md` | 要改代码：Result 形状 / verb 清单 / 签名 / 铁律 |
| `docs/ARCHITECTURE.md` | 分层与依赖（19 个模块） |
| `docs/MCP-INTEGRATION.md` | 接进 DSH / Claude / Cursor 的具体配置 |
| `docs/DESIGN.md` | **设计背景**：为什么这个解法成立、排除了什么、什么条件下会失效 |

**子目录（按需查，不在入口上）**：

| 目录 | 内容 |
|---|---|
| `docs/reference/` | 8 份专项：`DRIVER-ABI` / `PLUGIN-SDK` / `AI-INTERFACE` / `CAPABILITY-ROUTES` / `SAMPLES` / `CTL-SIMPLIFY` / `UI-JAVA` / `DESIGN-RIZIN` |
| `docs/history/` | `ANALYSIS-ROADMAP.md`（933 行日记，**不是使用文档**） |

## 九、验收

```bat
tests\Run-AllGates.ps1
```

**28 道门禁**全绿才算交付。

---

## 十、一句话

> **它回答"这个驱动能做什么、哪里会被搞坏"，  
> 并且每一条都能被人在 VM 里重跑验证 ——  
> 这是"分析"和"讲故事"的区别。**
# ==================== END README.md ====================
