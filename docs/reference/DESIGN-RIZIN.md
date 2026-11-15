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
