# 四步闭环：驱动分析方法论

> **本文件是参考材料。项目入口在 [`README.md`](../README.md)（自包含，读完它就知道项目是什么）。**


> 这是本项目第二代的技术骨架。**读这一篇就够理解"为什么这么设计"**。
>
> 一句话：**不用猜，也不用盲试** —— 动态给静态一个精确起点，静态给出确定答案，再拿回去验证。
>
> **想先看"为什么这么设计"**：[`WHY.md`](WHY.md) —— 那里承认了"知识点都是基础"，
> 并解释了三个"反过来"，以及「用漏洞驱动分析漏洞驱动」的边界。

---

## 0. 为什么需要这套东西

### 旧路径的问题：每一层都在猜

```
① driver.profile.draft（静态）
   扫 PE 里的字符串/xref → 猜 6 个 IOCTL 候选，confidence 0.63
   ↓ 猜的

② driver.vm.discover（动态）
   暴力发 64 个 IOCTL 码 → 13 分钟 → accepted=2，58 个 87 不可区分
   ↓ 盲试的

③ rizin 全量 .text（静态）
   不知道从哪开始 → 只能全扫 → 5.6% 覆盖，100KB 要 90 秒（超时）
   ↓ 慢且不全的

④ driver.vm.matrix（动态）
   验证 ② 猜出来的码
   ↓ 验证的是"不确定的东西"
```

**误差层层累积**。最要命的是 ② 的 `87`（`ERROR_INVALID_PARAMETER`）：
驱动返回 87 可能是"不认这个码"，也可能是"认了但参数不对" —— **从外部无法区分**。

### 新路径：动态不是为了验证静态，是为了给静态一个起点

```
① 动态锚定    → 精确的 RVA（不是猜的）
② 静态精读    → 只反汇编那一个函数（不需要覆盖率）
③ 表枚举      → 表就是答案（不需要扫）
④ 反哺动态    → 验证确定的东西
```

**静态分析的角色变了**：从"全量扫描器"变成"单点精读器"。
**于是"覆盖率 5.6%"这个问题消失了** —— 因为只需要那一个函数。

---

## 1. ① 动态锚定：`driver.vm.anchor`

### 目标

拿到 `IRP_MJ_DEVICE_CONTROL` 分派函数的**精确地址**，以及这个驱动**支持哪些 IRP**。

### 原理

借一个已知可控的漏洞驱动（RTCore64）的 kread 原语，沿对象图走：

```
CreateFile("\\.\RTCore64")                              → handle
NtQuerySystemInformation(SystemExtendedHandleInformation) → 句柄记录
    .Object = FILE_OBJECT                               → FILE_OBJECT 的内核地址
FILE_OBJECT   + 0x08 = DEVICE_OBJECT
DEVICE_OBJECT + 0x08 = DRIVER_OBJECT
DRIVER_OBJECT + 0x18 = DriverStart      （== PE 的 ImageBase 重定位后）
DRIVER_OBJECT + 0x20 = DriverSize
DRIVER_OBJECT + 0x38 = DriverName       （UNICODE_STRING，\Driver\xxx）
DRIVER_OBJECT + 0x70 = MajorFunction[0..27]
DRIVER_OBJECT + 0xE0 = MajorFunction[14]  ← IRP_MJ_DEVICE_CONTROL
```

### 自校验（三条全过才认）

| 检查 | 期望 | 为什么 |
|---|---|---|
| `DRIVER_OBJECT.Type` (+0x00) | `== 4` | 结构偏移对不对 |
| `DriverStart` | `== KLDR_DATA_TABLE_ENTRY.DllBase`（交叉核对） | 拿到的是不是真基址 |
| `DriverStart` 处 | 有 `MZ` | 是不是真的 PE 映像 |
| `MajorFunction[14] - DriverStart` | 落在 `0..DriverSize` | 是不是真分派函数 |

**任一失败 → `ok=false`，不给结论。**

### 实测

```
driver.vm.anchor -Apply（rtcore64）
  9 秒（guest 内 4.4s，79 次 kread）
  driverName = \Driver\lctanchorE2E
  DriverStart = 0xFFFFF80A2EE70000  DriverSize = 0x6000
  ioctlDispatchRva = 0x1450

  MajorFunction（在驱动内的）:
    [0]  IRP_MJ_CREATE          RVA=0x1450
    [2]  IRP_MJ_CLOSE           RVA=0x1450
    [14] IRP_MJ_DEVICE_CONTROL  RVA=0x1450
```

**顺带拿到"能力面"**：`CREATE/CLOSE/DEVICE_CONTROL=true`，`READ/WRITE=false` ——
**在发第一个 IOCTL 之前就知道这个设备支不支持 IOCTL**，省掉一整轮无效测试。

### 两个致命坑

**① kread 单次只支持 1/2/4 字节**

```
size=1 → 4D           ✓      size=4 → 4D 5A 90 00  ✓
size=2 → 4D 5A        ✓      size=3/5/8/16/32/64 → 全 0  ✗
```

`DeviceIoControl` 返回 `True`、`bytesReturned=48`，**但驱动根本没读**。

**这个坑害过一次误判**：读 `FILE_OBJECT+0x08`（8 字节）得到全 0，于是断定
"Win10 19045 混淆了句柄表的 Object 字段"，还写进了文档。**真相是自己的读法错了。**

**判据**：先用 `size=4` 读 ntoskrnl 基址的 `MZ`，确认 kread 通，再谈别的。

**② 读"看起来像内核地址"的垃圾值 → 蓝屏**

曾写「dump entry，逐 qword 检查 Type==4」的逻辑，对每个负数都去读 ——
`0xFFFFFFFF002A0028` 这种垃圾值指向未映射页 → **BSOD 0x50**，VM 崩了两次。

**教训**：地址预检（负数 + 高 16 位全 F）、只读已知偏移、有风险的读只做一次。

---

## 2. ② 静态精读：`driver.desasm.function`

### 目标

给一个 RVA，**只反汇编那一个函数**（默认 512 字节），自动提取结论。

### 原理

**先手工解析 PE 拿映射**（不依赖 rizin）：

```
PE: ImageBase = 0x10000, .text VA = 0x1000
RVA 0x1450 → 文件偏移 0x850
```

**再用 rizin 反汇编那一段**（地址 = `ImageBase + RVA`）：

```bash
rizin -q -e asm.lines=false -e scr.color=0 \
      -c 'pD 512 @ 0x11450' x.sys
```

**然后从指令模式里读结论**：

```
mov  eax, [rax+0x18]        ← 读 IOCTL 码
add  eax, 0x7FFFE000        ← IOCTL 基址 = 0x100000000 - imm = 0x80002000
cmp  eax, 0x54              ← 表大小 = imm + 1 = 85
ja   ...
lea  r8, [0x11a20]          ← ① 字节表地址
movzx rax, byte [r8+rax]    ← 查 case 组
lea  r8, [0x119d4]          ← ② 偏移表地址
movsxd rax, dword [r8+rax*4]← 查 4 字节偏移
lea  r8, [0x114b6]          ← ③ case 基址
add  rax, r8
jmp  rax
```

**额外收获**：`cmp byte [rax], 0xe` → IRP 类型检查（`0x0E = IRP_MJ_DEVICE_CONTROL`）。

### 实测

```
driver.desasm.function -Rva 0x1450 -Bytes 400
  247ms（引擎内）  反汇编 106 条
  ioctlBase       0x80002000
  tableSize       85
  ioctlRange      0x80002000..0x80002054
  jumpTableKind   two-level
  irpTypeCheck    0xE = IRP_MJ_DEVICE_CONTROL
  leaTargets      0x11a20（字节表）, 0x119d4（偏移表）, 0x114b6（case 基址）
```

### 三个 rizin 坑

**① `pd` 遇跳转就停，`pD` 才是按字节**

```bash
pd 40 @ 0x11450   → 只出 13 条（遇到 jne 就断）
pD 400 @ 0x11450  → 出 106 条，能看到完整的 add/cmp/跳转表
```

**IOCTL 分派函数开头就有一个 `jne`**，所以用 `pd` 永远看不到后面的关键指令 ——
会误判成"没有 IOCTL 分派"。

**② 必须关两个开关**

```bash
-e asm.lines=false   # 否则行首是 ┌─< │ 图形字符，正则全废
-e scr.color=0       # 否则行里混 ESC[32m，肉眼看不见但正则匹配不到
```

**③ `@ 11450` 会被当十进制**

`@ 11450` = `0x2CBA`，反汇编出来全是 `invalid`。必须 `@ 0x11450`。

---

## 3. ③ 表枚举：`driver.desasm.dispatchmap`

### 目标

把 ② 找到的表读出来，**直接算出"哪个码进哪个分支"**。这一步不需要再反汇编。

### 原理：是**两级**表，不是一级

```
字节表[85]     每个码 -> case 组号        （movzx，每项 1 字节）
偏移表[group]  组号   -> 相对 case 基址的偏移（movsxd，每项 4 字节）
target = caseBase + offset[group]
```

**只看到 `movsxd ... jmp rax` 就以为是"一级跳转表"会算错** ——
`byte[rax]` 是**组号**，必须先过字节表。

### 实测

```
表            RVA      内容
字节表        0x1A20   85 项，值域 0..18（18 = 默认分支）
偏移表        0x19D4   19 项 dword
case 基址     0x14B6

driver.desasm.dispatchmap -Rva 0x1450
  392ms
  18 个有效分支 / 18 个有效码 / 67 个无效码 → 默认分支 0x19B6

  0x80002048 (kread)  → 0x14B6   ← 和手写 profile 完全一致
  0x8000204C (kwrite) → 0x1526   ← 同上
  0x80002000 → 0x1607    0x80002004 → 0x1633
  ...（另 14 个码各有独立分支）
```

**交叉验证**：已知的 kread/kwrite 码落在正确分支 → 逻辑正确。

### 这一步的真正意义

**它替代了 `driver.vm.discover`**：

| | `vm.discover` | `dispatchmap` |
|---|---|---|
| 耗时 | **13 分钟** | **392ms** |
| 找到的码 | 2 个 | **18 个** |
| 每个码去哪 | 不知道 | **精确 RVA** |
| `87` 不可区分 | 58 个 | **不存在** |

---

## 4. ④ 反哺动态：`driver.vm.matrix -Codes`

### 目标

用 ③ 的精确码列表跑矩阵，**每个码一条任务**。不再盲扫。

### 用法

```bat
echo {"profile":"my-profile","action":"kread","codes":"0x80002000,0x80002048"} > c.json
engine.cmd -Verb driver.vm.matrix -ArgsFile c.json -Apply
```

### 实测

```
3 个码，13 秒
  code-0x80002048  verdict=ok-data  ret=48    ← kread 读到内核地址
  code-0x80002000  verdict=error   err=87     ← 这个码有效，但需要不同的参数
  code-0x80002001  verdict=error   err=87     ← 无效码，符合预期
```

**`0x80002048` 用 kread 的 payload 拿到 `ok-data`** → 证明"精确码 + 正确 payload"这条链通了。

### 三个坑

**① `presets` 从 profile 读出来是 `OrderedDictionary`**

```powershell
# ✗ 遍历 PSObject.Properties 拿到的是字典自己的属性
foreach ($p in $raw.PSObject.Properties) { ... }
#   → Count/IsReadOnly/Keys/Values/IsFixedSize/SyncRoot/IsSynchronized
#   → readSize/offset 一个都没拿到 → payload 全 0

# ✓
if ($raw -is [System.Collections.IDictionary]) {
    foreach ($k in $raw.Keys) { $vals[[string]$k] = $raw[$k] }
}
```

**后果链**：`presets` 丢 → `readSize=0` → **驱动空转** → 每个码看起来都"成功" → **结论全假**。

**判据**：payload 编码出来后，**先看 `readSize` 字段的字节是不是非 0**
（RTCore64 在 offset 24）。如果全 0，先怀疑 presets 没进来。

**② 码表模式下 `addr=0` 会让每个码都返回 87**

RTCore64 对地址做了 NULL 检查。而 profile 的 `presets` 通常只有 `readSize`/`offset`，
**没有 `addr`**（地址是运行时才知道的）。

**所以码表模式必须自动给"地址类字段"填 `@ntoskrnl`**：

```
字段名匹配 (?i)^(addr|address|base|ptr|pointer|target)$ 且 presets 里没有 → 填 '@ntoskrnl'
```

**③ 同一个 payload 不能用于所有码**

`0x80002000` 是**有效码**（有独立分支），但用 kread 的 payload 发出去是 `error 87`。

**这不是 bug** —— 它说明不同分支需要不同参数。要做完整的码表验证，
需要**每个分支自己的 payload**（这是下一步的方向）。

---

## 4.5 分支反推：`driver.desasm.branchparams`（③ 的延伸）

③ 给出"每个码进哪个分支"，这一步读**那个分支的代码**，反推它要什么参数。

### 实测（三个分支）

| 分支 | 推理结果 |
|---|---|
| `0x14B6`（kread） | `inSize=48`；读 `0x8`(u64)、`0x18`、`0x14`、`0x1C`；写 `0x1C`；`0x8` 有 NULL 检查 |
| `0x1526`（kwrite） | `inSize=48`；读同样 4 个；**不写 in buffer**（写内核地址 `[rcx+rdx]`） |
| `0x1633` | `inSize=8`；读 `0x4`；**调 `ZwUnmapViewOfSection`** |
| `0x1607` | `inSize=8`；**转发到 `0x11120`**（二级分派） |

### 它解决了什么

**① 解开"kread 只支持 1/2/4 字节"这个长期误解**

`+0x18` 是**类型选择器**（1=byte / 2=word / 4=dword），传 8 无匹配 → 跳过读 → value=0。
**不是驱动限制长度，是类型化读取。**

**② 揭示了每个码的真实能力**

`0x80002004` → `ZwUnmapViewOfSection` —— 这是"解除内存映射"的能力，不是普通读写。

**③ 给"每个分支自己的 payload"提供了依据**

`inSize` 要求 + 必须非 0 的字段 + 读的偏移 → 直接能拼出该分支需要的 payload。

### 用法

```bat
echo {"path":"D:\\x.sys","rva":"0x14B6"} > d.json
engine.cmd -Verb driver.desasm.branchparams -ArgsFile d.json
```

**注意**：`bytes` 参数要**小**（160 左右）。`pD` 按字节数反汇编，
不会在分支边界停 —— 给 400 会把后面几个分支的代码也读进来（见 PITFALLS §6.6）。

## 4.6 自动拼 payload：`driver.desasm.payloadmap`

把 ③④ 的结果拼成 ⑤ 能吃的输入 —— **这是"静态直接产出动态输入"的完整闭环**。

### 它做什么

```
dispatchmap（18 个码 + 分支 RVA）
  → 分支排序、算相邻间距（避免 pD 跨分支）
  → 每分支跑 branchparams（inSize / 读偏移 / 宽度 / NULL 检查）
  → 按偏移直接拼 inHex（不依赖 profile 的字段名）
  → 标出危险分支（写任意地址 / 调敏感 API），默认跳过
```

### 实测输出（rtcore64）

**15 个 payload + 3 个危险分支**：

```
0x80002048  inSize=48  patch=8:8          ← kread，addr 留 0 由 guest 填
0x80002008  inSize=8   reads=0x0/2B,0x4/4B  ← 端口 I/O 读（in al, dx）
0x80002050  inSize=24  calls=HalGetBusDataByOffset   ← PCI 配置空间读
0x80002054  inSize=39  calls=HalSetBusDataByOffset   ← PCI 配置空间写

危险（跳过）：
0x8000204C  会写任意地址（kwrite）
0x80002044  调 MmUnmapIoSpace
0x80002004  调 ZwUnmapViewOfSection
```

### 跑全 15 码的真实结果

```
ok-data      1  （kread）
error 1450   1  （码有效，资源不足）
error 87    13  （形状对了，参数语义没填对）
```

**87 的真因**：这些分支要的是**端口号 / 物理地址**这种语义值，自动生成只会填 0。
比如 `0x80002008` 的 `mov dx, word [r10]; in al, dx` —— 填端口 0 无效。

**这就是自动化的上限**：**形状能自动推，语义必须靠规则或人**。

### 但它仍然值钱

它把每个码从"完全未知"变成了：

- **精确的 inSize**
- **精确的偏移 + 宽度**
- **哪些字段必须非 0**
- **它到底在做什么**（`in al, dx` / `HalGetBusDataByOffset` / `ZwUnmapViewOfSection`）

**下一步不是继续盲试，而是给每个分支配语义规则。**

## 4.7 语义规则：实测 11 个码从 0 到 10

**2026-11-15 实测，三小时走完「验证这条路径值不值得投」。**

### 起点

`payloadmap` 给出 15 份 payload，但跑 `vm.matrix` 只有 **1 个 ok-data，14 个 error 87**。
87 = `STATUS_INVALID_PARAMETER` 的 Win32 映射。

### 三个修复（按发现顺序）

| # | 根因 | 修法 | 效果 |
|---|---|---|---|
| **1** | `guest-probe.ps1` 把 `nInBufferSize` **硬编码成 48** | 改用 `$inBuf.Length` | **0 → 6** |
| **2** | 手工构造时 `0x28`/`0x2C` 的 inSize 写成 12（实际是 8） | 改回 8 | — |
| **3** | PCI 类 `offset 0x10` 是 `Length`，必须 1-4（填 0 被拒） | 填 4 | **6 → 10** |

**第 1 条是根因**：`vm.matrix` 的 `inSize` 参数**从未真正生效**。
所以「之前 15 码只 1 个 ok-data」不是"语义缺口"，是**探测工具有 bug**。

### 语义规则（从反汇编直接读出，不需要人猜）

| 模式 | 特征 | 语义 |
|---|---|---|
| **端口读** | `in al/ax/eax, dx` | offset 0 = **端口号**（2B） |
| **端口写** | `out dx, al/ax/eax` | offset 0 = 端口号，offset 4 = **值**（带 `call` 白名单检查） |
| **MSR 读** | `rdmsr` | offset 0 = **MSR 索引** |
| **MSR 写** | `wrmsr` | offset 0 = MSR 索引，offset 4 = 值高 32，offset 8 = 值低 32 |
| **PCI 配置** | `HalGet/SetBusDataByOffset` | offset 0=BusDataType, 4=BusNumber, 8=SlotNumber, 0xC=Offset, 0x10=**Length(1-4)**, 0x14=Buffer |

**这些语义全都写在反汇编里** —— 不需要 AI 猜，也不需要人查文档。

### 结论

**「把语义规则做成数据」这条路成立，成本约半天**（不是 3-5 天）。

**但暴露了两个更严重的问题**：

1. **`guest-probe` 的 `inSize` 硬编码** → 之前所有 `inSize≠48` 的结论都不可信
2. **`dangerous` 判定漏了特权指令**（`rdmsr`/`wrmsr`/`in`/`out`）→ 安全护栏有洞
   - `0x80002030` = `rdmsr`、`0x80002034` = `wrmsr`，**这两个能任意读写 MSR**，
     比写内存危险得多，但 `payloadmap` 完全没标它（只看 `call`，不看指令）

**这两个比「规则」更该优先修。**

## 4.8 危险判定分级：从「只看 call」到「看指令」

**2026-11-17 修。这是安全护栏的洞，不是功能缺失。**

### 修之前

`payloadmap` 的 `dangerous` 只看两个来源：

```
① mov [regA + regB], x   → 写任意地址
② call 到敏感 API 列表     → MmUnmapIoSpace / ZwUnmapViewOfSection / ...
```

**漏了什么**：**`rdmsr` / `wrmsr` / `in` / `out` / `cli` / `hlt` / `lgdt` 这些「指令级」能力**。

### 实测漏判

```
0x80002030  =  rdmsr   （读 MSR）      → 之前被标成「安全」
0x80002034  =  wrmsr   （写 MSR）      → 之前被标成「安全」
```

**写 MSR 能改内核行为、绕过保护 —— 比写内存危险得多。**

### 修之后：三级表

| 级别 | 指令 | 含义 |
|---|---|---|
| **critical** | `wrmsr` / `cli` / `hlt` / `lgdt` / `lidt` / `vmcall` / `vmlaunch` | 能破坏系统或绕过保护 |
| **high** | `rdmsr` / `sti` / `lldt` / `ltr` / `out` / `wrpkru` / `invept` / `invvpid` | 能改内核/硬件状态 |
| **medium** | `in` / `invlpg` / `rdpkru` / `swapgs` | 探测 / 信息泄露 |

**判定**：`critical` / `high` → `dangerous=true`（跳过）；`medium` → 只标注不跳过。

**为什么 `in` 放行**：读端口是"探测硬件"，不改变状态。否则端口分析没法做。

### 实测效果

**危险分支从 3 个 → 8 个**：

```
0x8000204C  会写任意地址（[reg+reg]）          ← 原有
0x80002044  调用敏感 API: MmUnmapIoSpace       ← 原有
0x80002004  调用敏感 API: ZwUnmapViewOfSection ← 原有
0x80002014  特权指令 out（high）               ← ★新增
0x80002018  特权指令 out（high）               ★新增
0x8000201C  特权指令 out（high）               ★新增
0x80002030  特权指令 rdmsr（high）             ★新增
0x80002034  特权指令 wrmsr（critical）         ★新增
```

**`DriverDisasmTest` D-6a..g 七条断言锁住这个行为**（45/45 PASS）。

### 两个副产物（都记进 PITFALLS 了）

1. **`? :` 三元运算符只有 PS 7 支持** —— 用它在 5.1 下会让整个模块静默不加载（§2.13）
2. **反汇编 `Bytes` 不能用「相邻分支间距」** —— 相邻分支可能是同一函数的中间入口，用间距会漏掉分支里的 call（§2.15）

## 4.9 VM + 内核调试器：把「双机调试」的配置压成一条命令

**2026-11-22 新增 4 个 verb。这是「不造断点，只造通道」路线。**

### 为什么需要双机

**断点的本质是「让目标停下来，然后由别人决定它什么时候继续」** —— 而「别人」不能是停下来的人自己。

```
本地内核调试（bcdedit /debug on + local）
  → 能做：!process / !drvobj / dt / 读内存 / 反汇编
  → 不能做：bp（断点）、p/t（单步）
  → 原因：目标暂停 → 调试器也在同一个内核里 → 也暂停 → 没人按继续 → 死锁
```

**所以在 VM 里做内核调试，需要「host 上的调试器」+「guest 里的内核」+「一条通道」。**

### 这条通道是什么

**VMware 虚拟串口管道**（`.vmx` 里加 6 行）：

```ini
serial0.present = "TRUE"
serial0.fileType = "pipe"
serial0.fileName = "\\.\pipe\lct-kd"
serial0.pipe.endPoint = "server"
serial0.tryNoRxLoss = "FALSE"
serial0.yieldOnMsrRead = "TRUE"
```

**guest 侧**：`bcdedit /debug on` + `bcdedit /dbgsettings serial debugport:1`

**host 侧**：`cdb -k com:pipe,port=\\.\pipe\lct-kd,resets=0,reconnect`

### 4 个 verb 的分工

| verb | 做什么 | 有副作用 |
|---|---|---|
| `driver.vm.debug.status` | 检查就绪到哪一步（三档：`no-channel` / `channel-only` / `ready`） | 无（只读） |
| `driver.vm.debug.prepare` | 改 `.vmx` + guest `bcdedit`（**改前备份 .vmx**；VM 在跑会先软关机） | **有**（默认预览） |
| `driver.vm.debug.script` | 把「可疑 RVA」翻译成 WinDbg `bp` 命令脚本 | 无（只生成文件） |
| `driver.vm.debug.attach` | 启动调试器连上（**cdb 优先**，无 GUI；`-Gui` 切 windbg） | 有（默认预览） |
| `driver.vm.debug.collect` | 解析 `-logo` 日志 → 结构化 JSON（命中/寄存器/栈/异常/bugcheck） | 无（只读文件） |

### 完整链路

```powershell
# ① 看现在缺什么
engine.cmd -Verb driver.vm.debug.status

# ② 一次性配好（改 .vmx + guest bcdedit；会软关机）
engine.cmd -Verb driver.vm.debug.prepare -Apply

# ③ 重启 guest 让 bcdedit 生效（prepare 不自动重启，避免丢状态）
#    → 然后打一个「调试就绪」快照，以后从它恢复就是 0 配置
engine.cmd -Verb driver.vm.snapshot -ArgsFile a.json -Apply   # a.json = {"create":"kd-ready"}

# ④ 从 desasm 的结论生成断点脚本
engine.cmd -Verb driver.vm.debug.script -ArgsFile b.json
#    b.json = {"module":"rtcore64","breakAt":["0x14B6","0x1526"],"withAnalyze":true}

# ⑤ 连上（cdb 无 GUI，输出进日志）
engine.cmd -Verb driver.vm.debug.attach -ArgsFile c.json -Apply
#    c.json = {"script":"var\\vm\\kd-script-xxx.txt"}

# ⑥ 解析结果
engine.cmd -Verb driver.vm.debug.collect -ArgsFile d.json
#    d.json = {"logPath":"var\\vm\\kd-log-xxx.log"}
```

### 它和「自己造断点」的区别

**这两件事不是一回事**：

| | 自己造断点 | 本方案 |
|---|---|---|
| 断点能力 | 需要接管 `#BP` 异常（改 IDT / 拿 DebugPort） | **用调试器的** |
| 风险 | 改内核基础设施 → 本质上已经是 rootkit | **零**（调试器是微软签名的） |
| 能不能做 | 技术上可能，但**越界**（违反「不做隐藏/规避」） | ✅ |

**所以这里的选择是**：**不造断点，造通道**。

### 为什么优先 cdb 而不是 windbg

| | cdb | windbg |
|---|---|---|
| GUI | 无 | 有窗口 |
| 输出 | 可捕获（stdout + `-logo`） | 主要给人看 |
| 适合 AI 操作 | ✅ | ⚠️ |

**本机实测两个都装了**（`C:\Program Files (x86)\Windows Kits\10\Debuggers\x64\`）。

### 诚实的边界

- **`prepare` 之后必须重启 guest**（`bcdedit /debug on` 不重启不生效）—— 本 verb 不自动重启，因为重启会丢状态
- **调试模式下的 VM 会明显变慢**（断点命中时整个系统暂停）
- **`attach` 只是「连上」，不保证「能断」** —— guest 没重启过的话，连上也没反应，这点 `status` 能提前提示
- **栈回溯用的是 WinDbg 自己的引擎**（它有符号），不是本工具实现的 —— 我们只负责把输出变成 JSON

## 4.10 见证轮 / 干净轮：把「防护状态」变成对照组

### 为什么要两轮

静态回答"这个驱动有什么接口"，动态回答"它实际做了什么"，但两者都回答不了一个问题：

> **这个能力在真实防线里会不会被拦住？**

而安全软件**不能当检测器**：新发现的漏洞驱动不在任何库里，主动防御不会触发
（"加载一个合法签名的驱动"本身也不是恶意行为）。
但它可以当**靶子**——把一个 PPL 受保护进程杀掉，这件事用户态做不到、脚本也伪造不了。

所以拆成两轮：

```
① 见证轮（AV 开）   prepare -Witness → push → probe
   记录：AV 是否在跑、实时保护状态、Defender 事件（1116/1117/1118/5007）
② 干净轮（AV 关）   prepare -Clean  → push → probe
   记录：同样的动作在无防护环境下的真实结果
③ 差分             两轮并排对比
```

### 命令

```powershell
# ① 见证轮（只读采集，不动环境）
#    a.json = {"witness":true}
powershell -File core\Engine.ps1 -Verb driver.vm.prepare -ArgsFile a.json -Apply

# ② 干净轮（关实时保护 + 停 WinDefend，并回读确认到底关没关）
#    b.json = {"clean":true}
powershell -File core\Engine.ps1 -Verb driver.vm.prepare -ArgsFile b.json -Apply

# ③ 任何时候都可以看 AV 画像（data.guest.av）
powershell -File core\Engine.ps1 -Verb driver.vm.status
```

### 三种组合怎么读

| 见证轮 | 干净轮 | 结论 |
|---|---|---|
| AV 有反应（事件 / 拦截） | 跑通 | 能力真实，**且会被现有防护拦住** |
| AV 无反应 | 跑通 | 能力真实，**现有防护没有覆盖**（更值钱） |
| AV 无反应 | 跑不通 | 不是被 AV 拦的 —— 回头查参数、签名、设备名 |

### 边界（必须随文档携带）

- **单向判据**：杀掉 / 被拦 = 真；没反应 **≠** 假（可能只有读能力、可能自保护太强、可能只部分生效）
- `-Clean` 会真的关掉 guest 的实时保护：**只应在一次性测试 VM 里做，用完回滚快照**
- 最强的证明是把它当**靶子**而不是检测器：`driver.vm.killtest`（**待实现**）——
  用已确认的内核原语终止 `MsMpEng`，返回 `dead / survived / partial`，并用独立路径核对进程/服务/保护状态

---
## 5. 什么时候走兜底

四步闭环依赖两个前提：

1. **有一个能用的 kread 原语**（一个已知漏洞驱动的 profile）
2. **驱动有 `DEVICE_OBJECT`**（能 `CreateFile` 打开）

**任一不满足** → 退回 `driver.vm.discover`（暴力扫，14 分钟）。

| 场景 | 走哪条 |
|---|---|
| 有 RTCore64 之类的 kread 驱动 | **四步闭环**（~1 分钟） |
| 目标驱动不创建设备（minifilter / 纯回调） | 无 IOCTL 接口，本来也不是目标 |
| 目标驱动打不开设备 | `vm.discover` + 其他入口 |
| 只是想粗筛一批文件 | `driver.batch.scan`（纯静态） |

---

## 6. 已知局限（必须随文档携带）

| 局限 | 说明 |
|---|---|
| **依赖 kread 原语** | 没有已知可控的漏洞驱动 → 整个闭环不可用 |
| **只覆盖有设备的传统 WDM 驱动** | minifilter / WFP callout / 纯回调驱动没有 `DEVICE_OBJECT` |
| **结构偏移版本相关** | `DRIVER_OBJECT`/`DEVICE_OBJECT` 各版本不同，靠三项自校验兜住 |
| **kread 带宽 4 字节/次** | 读 100KB 约 6.4 秒（但只需要读几百字节） |
| **码表验证需要每分支 payload** | 现在只有 kread 的 payload，其余码会 87 |
| **x86 / ARM64 未验证** | 偏移都是 x64 的 |
| **读错地址会崩** | 所以只在 VM 里做；地址预检是硬要求 |

---

## 7. 附：完整实测时间线（rtcore64 / Win10 19045）

```
① anchor            9.0s    → ioctlDispatchRva 0x1450
② desasm.function   0.25s   → 基址 0x80002000 / 表 85 / 两级表
③ dispatchmap       0.39s   → 18 个码 + 18 个分支
   ─────────────────────────
   小计             9.6s

④ matrix（3 码）    13s     → 1 个 ok-data，2 个 87
④ matrix（18 码）   约 60s  → （未跑，线性估算）
```

**对比**：`vm.discover` 13 分钟 → 2 个 accepted；rizin 全量 90 秒 → 5.6% 覆盖。
