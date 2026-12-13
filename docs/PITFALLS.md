# 踩坑速查

> **本文件是参考材料。项目入口在 [`README.md`](../README.md)（自包含，读完它就知道项目是什么）。**


> **这份文档只记录"不报错但结论错"和"直接崩"的坑。**
> 每一个都真实发生过，都带**判据**（怎么一眼看出自己踩了）。
>
> **改代码前扫一眼对应的分类**；遇到"数据看着对但结论不对"时，来 §9 看看。

---

## 目录

| 分类 | 什么时候看 |
|---|---|
| [§1 编码与序列化](#1-编码与序列化) | 中文乱码、文件解析失败、`.cmd` 报错 |
| [§2 PowerShell 语言陷阱](#2-powershell-语言陷阱) | 值不对、循环不执行、判断恒假 |
| [§3 驱动与内核（实体机）](#3-驱动与内核实体机) | 加载/卸载驱动、kread 读不到数据 |
| [§4 VM 沙箱（vmrun / guest）](#4-vm-沙箱vmrun--guest) | vmrun 静默失败、guest 不响应 |
| [§5 kread 读内核对象](#5-kread-读内核对象) | 拿不到 DRIVER_OBJECT |
| [§6 静态反汇编（rizin）](#6-静态反汇编rizin) | 反汇编结果不对、识别不到跳转表 |
| [§7 动态验证（matrix / payload）](#7-动态验证matrix--payload) | 每个码都"成功"或都 87 |
| [§8 测试与门禁](#8-测试与门禁) | 门禁突然红了 |
| [§9 方法论级教训](#9-方法论级教训) | **最值钱的一节** |

---

## §1 编码与序列化

### 1.1 中文变乱码 / `The string is missing the terminator`

**症状**：解析器报一堆 `using`/`DllImport` 的假错；引擎表现为 `availability.X=false`、
`loadErrors` 有原文、verb 返回"依赖未就绪"。

**原因**：文件丢了 UTF-8 BOM，PS 5.1 按 GBK 解析 → 中文吞引号 → 整份文件解析失败。

**修法**：跑 `tests\Fix-Encoding.ps1`。

**纪律**：**编辑工具（edit/write）每次重写都会丢 BOM**，改完立刻跑 `Fix-Encoding`。

**判据**：先看 BOM 字节与 `Parser::ParseFile` 的 `parseErrors` 数，
**不要先怀疑语法/here-string**。

### 1.2 `.cmd` 必须纯 ASCII

`.cmd` 出现在 `Fix-Encoding` 的检查范围里（`badCmd=0` 要求）。中文注释会破坏批处理解析。

### 1.3 profile 的 `out` 不必写

实测 rtcore64 的 `out` 与 `in` **7 个字段完全一致**（驱动把整个输入回填）。
默认"= in 的镜像"即可；`layout.method` 也能从码算出：`ioctl & 3`。

---

## §2 PowerShell 语言陷阱

### 2.1 只读自动变量（`$pid` / `$home` / `$host` …）

```powershell
$pid = 123    # ✗ Cannot overwrite variable PID（只读）
```

**PS 5.1 只读名单**：`$pid`、`$host`、`$home`、`$true`、`$false`、`$ExecutionContext`、
`$PSVersionTable`、`$PSCulture`、`$PSUICulture`、`$PSHome`、`$ShellId`、`$ConsoleFileName`。

`tests\Lint-PowerShell.ps1` 会提前抓出来。

### 2.2 `$Args` 阴影

简单函数里用 `$Args` 当形参 → **被自动变量 `$args` 静默顶掉**（绑成空 `Object[]`，不报错）。

**修法**：`[Alias('Args')][object]$ArgBag`；高级函数（带 `[Parameter()]`）不受影响。

**历史事故**：`Add-LctPending` 因此让**全站"应用"发空 `{}`**，而 7 道门禁全绿照不出来。

### 2.3 `0xFFFFFFFF` 是 `int32 = -1`

```powershell
if ($c -gt 0xFFFFFFFF) { ... }        # ✗ 对任何正数都成立 → 循环立刻 break
[uint64]0xFFFFFFFF                    # ✗ 抛 Cannot convert "-1" to UInt64
[math]::Pow(2, 32)                    # ✓ 或直接写 4294967296
```

**实测**：`vm.discover` 的 `count=0` 就是这个。

### 2.4 `0xC0000000` 是 `int32 = -1073741824`

```powershell
[K]::CreateFileW($path, 0xC0000000, ...)                    # ✗ 传给 uint32 形参抛异常 → 静默失败
$access = [System.Convert]::ToUInt32('C0000000', 16)        # ✓
```

### 2.5 `[ordered]@{ x = @() }` 是固定大小数组

对它 `.Add()` 抛 `Collection was of a fixed size`。

**修法**：用独立的 `New-Object System.Collections.ArrayList` 收集，最后赋给 hash 的 key。

### 2.6 ★ `[pscustomobject]` ≠ `IDictionary` —— 最隐蔽的一个

**这是本轮最贵的坑**，直接导致"每个码都返回 87，看起来全无效"。

```powershell
# profile 里写的是： "presets": { "readSize": 4, "offset": 0 }
# 读出来是 OrderedDictionary（不是 PSCustomObject）

# ✗ 遍历 PSObject.Properties 拿到的是字典自己的属性：
foreach ($p in $raw.PSObject.Properties) { $vals[$p.Name] = $p.Value }
#   → Count=2, IsReadOnly=False, Keys=..., Values=..., IsFixedSize=..., SyncRoot=..., IsSynchronized=...
#   → 键值对（readSize/offset）一个都没拿到 → payload 全 0

# ✓
if ($raw -is [System.Collections.IDictionary]) {
    foreach ($k in $raw.Keys) { $vals[[string]$k] = $raw[$k] }
} else {
    foreach ($p in $raw.PSObject.Properties) { $vals[[string]$p.Name] = $p.Value }
}
```

**后果链**：`presets` 丢 → `readSize=0` → **驱动空转** → 结论全假。

**判据**：payload 编码出来后，**先看 `readSize` 字段的字节是不是非 0**
（RTCore64 在 offset 24）。全 0 就先怀疑 presets 没进来。

**同一种数据在两条路径上处理不一致** —— `Get-LctVmProp` 判了 `IDictionary`，
`New-LctVmPack` 没判。**看到"某个值在 A 处能读到、B 处读不到"时，先查类型分派**。

### 2.7 单引号字符串不能跨行

```powershell
$n = '第一行
第二行'          # ✗ ParserError: Unexpected token
```

跨行用 here-string，或数组 `-join`。

**here-string 开头必须紧跟换行**：`@'` + 立刻换行（`@''` 或 `@'''` 都会报
`No characters are allowed after a here-string header`）。

### 2.8 `$(...)` 在双引号字符串里会被宿主立即求值

生成"含 `$(if ...)` 的 PowerShell 代码"时，如果外层用双引号，`$(...)` 会被**当前进程**算掉
（报 `$x is not recognized`）。用单引号 here-string，或拆成中间变量。

### 2.9 `-LeafBase` 是 PowerShell 6+ 的参数

PS 5.1 用 `[IO.Path]::GetFileNameWithoutExtension()`。

### 2.10 ★ `$内核地址 -gt 0` 恒为 false

判断"是不是有效内核地址"时**不能写 `-gt 0`**（内核地址作为 `Int64` 是负数）。

```powershell
# ✗
if ([LctAnchor]::IsKernel($fp) -and $drvStart -gt 0) { $rva = $fp - $drvStart }
# ✓
if ([LctAnchor]::IsKernel($fp) -and [LctAnchor]::IsKernel($drvStart)) { $rva = $fp - $drvStart }
```

**实测后果**：`RVA` 恒为 -1 → 28 项 `MajorFunction` 全部被判成"不在驱动内"，
而**实际读出来的值是对的** —— 数据对、判断错，特别误导。

### 2.11 `ArrayList.Add` 会污染函数返回值

`$list.Add($x)` 返回新索引 → 如果这是函数的最后一句，返回就变成 `[0,1,{...}]`。

**一律写**：`$null = $list.Add($x)`。

**同类**：函数里写 `return , @($arrayList)` 时，调用方 `@(f)` 只有 1 个元素
（`@()` 不会递归展开）。需要"把数组作为整体塞进 JSON 值"才用 `,`，否则 `return $collection`。

---

### 2.12 ★★ `powershell.exe` 在 node spawn 下崩溃，并会**污染整个会话**

**这一条是把"自己的问题归因成系统行为"的第二次犯**（第一次是 `kread` 那次，见 §9.1）。

**现象链**：

```
① MCP 服务器用 powershell.exe -File 启动（Node 的 child_process.spawn）
   → 进程崩 0xC0000005 (ACCESS_VIOLATION)
② 崩了之后，**同一台机器该会话里**再跑 powershell.exe -File
   → 全部报 "Cannot dot-source this command because it was defined
      in a different language mode"
   → 连"只有 param 块、什么都不做"的空脚本都挂
③ 28 道门禁里 22 个测试全红（它们都硬编码 powershell.exe）
④ 重启机器 → 全部恢复
```

**关键判据（三步分清"真 bug"和"污染"）**：

| 现象 | 真 bug | 污染 |
|---|---|---|
| `-File` 挂 | ✓ | ✓ **都挂** |
| `-Command "& script.ps1"` | ✗ 也挂 | **✓ 正常** |
| `pwsh -File` | ✗ 也挂 | **✓ 正常** |
| **重启后** | **还挂** | **恢复** |

**实测数据**（污染状态下）：

```
powershell.exe -File A-params-only.ps1      ✗ Cannot dot-source
powershell.exe -Command "& A-params-only.ps1"  ✔ ok-A
pwsh -File A-params-only.ps1                ✔ ok-A
```

**结论（2026-11-15 重启后修正，务必看这一段）**：

- **崩溃和"会话内 `-File` 全坏"是同一个污染态的两个面，都不是固有 bug**
- **重启后实测**：`powershell.exe` 在 node spawn 下 **`exitCode: 0`、`ok-A`，不崩了**
- 所以 **MCP 用 `powershell.exe` 很可能也能工作** —— 之前"必须用 pwsh"的判断**过头了**

**但仍然推荐 `pwsh.exe`**，理由是"减少变量"而不是"powershell.exe 不能用"：

| | `powershell.exe` 5.1 | `pwsh.exe` 7 |
|---|---|---|
| 干净状态下 | 正常 | 正常 |
| 污染态下 | ✗ 崩 | ✓ 一直正常 |
| 版本 | 系统自带 | 需另装 |

**真正的教训不是"用哪个"，是**：

> **一个"必现"的故障，如果半小时前还是全绿，那它大概率不是代码问题，也不是系统问题，
> 而是"刚才那个操作留下的状态"。**
>
> **验证方法：重启后再试。重启能恢复的，就不是 bug。**

**教训**：
> **一个"必现"的故障，如果半小时前还是全绿，那它大概率不是代码问题，也不是系统问题，
> 而是"刚才那个操作留下的状态"。**
>
> **验证方法：重启后再试。重启能恢复的，就不是 bug。**

**另一个必须记住的**：**做"故意让它崩"的测试要有隔离概念**。
我为了测 MCP 兼容性，让 `powershell.exe` 崩了十几次 —— 那十几次崩溃把会话搞坏了，
然后我拿坏掉的状态当"环境 bug"写进了报告。**这个错误的代价是浪费了一整轮排查。**

### 2.13 ★★ PowerShell **5.1 不支持三元运算符** `? :`，且 `pwsh` 的 ParseFile 查不出来

**2026-11-17 踩到，代价是「整个模块静默不加载」。**

```powershell
severity = $isDanger ? 'high' : ''   # ← 只有 PS 7 支持
```

**在 `powershell.exe` 5.1 下**：

```
DriverProfiles: At ...:4494 char:34
  severity = $isDanger ? 'high' : ''
                          ~
  Unexpected token '?' in expression or statement.
```

**后果链**：

```
① DriverProfiles.psm1 解析失败 → 整个模块不加载
② 它的 16 个导出函数全部不可见
③ 依赖它的 4 个 verb 全报 "Get-LctPrfXxx is not recognized"
④ 但 Engine.psm1 的加载循环用 try/catch 吞掉了错误 → 只有 Get-LctLoadErrors 能看到
```

**最阴的地方**：**`Parser::ParseFile` 在 `pwsh` 下通过**（7 支持三元）→ 语法检查说 OK → **继续跑门禁，直到某个 verb 报"不可用"才发现**。

**判据**：
```powershell
# 用 5.1 解析，而不是 pwsh
powershell.exe -NoProfile -Command "[System.Management.Automation.Language.Parser]::ParseFile('<file>', [ref]$null, [ref]$err)"
```

**纪律**：**本项目要在 5.1 上跑，所有代码必须按 5.1 的语法写**：
- ❌ `? :` 三元
- ❌ `??` / `??=` 空合并
- ❌ `&&` / `||`（7.3+）
- ❌ `-Parallel`
- ✅ 用 `if/else` / `@()` + `-ne $null` 代替

**`Lint` 也应该用 5.1 解析**（现在用 `pwsh`，抓不到这类问题）。

### 2.14 ★★ 用「行索引批量替换」改代码会**静默把文件搞成两倍长**

**2026-11-17 实际发生，代价是一次完整回滚。**

**做法**：先 `$L = Get-Content`，再 `$L[$i] = '...'`、`$L[0..$a] + $new + $L[$b..]`，最后 `WriteAllText`。

**翻车过程**：

```powershell
# 意图：替换 L4370..L4381
$L = @($L[0..4368]) + $fix + @($L[4381..($L.Count-1)])
```

**问题**：`$L[4381]` 不是我以为的位置（前一步已经把行号偏移了），
于是**把文件开头一大段又复制了一遍** → **4514 行变成 8908 行**。

**更糟的**：语法检查只报 `Missing closing '}'`（不指出真正原因），
我连续三次"修复"都在错误的位置上继续叠加，越修越坏。

**判据**：**改完立刻看行数**

```powershell
# 如果行数变化量和你的预期不一致 → 立刻停手，从备份恢复
"$($L.Count) -> $($newL.Count)"
```

**纪律**：
1. **改之前先 `Copy-Item` 备份**（这次靠备份从 ai-pack 恢复）
2. **一次只改一处，改完立刻验语法 + 验行数增量**
3. **不要用"行号区间"拼接** —— 用 `-replace`（定长替换）或"定位标记 + 精确切片"
4. **语法错误里的行号可能是假的**（`L8708` 超过了文件总行数）

### 2.15 反汇编的 `Bytes` 不能用「相邻分支间距」

**2026-11-17**：`payloadmap` 曾用"下一个分支 RVA - 当前"作为反汇编长度（避免跨分支）。
**实测踩坑**：`0x1596 → 0x15CF` 只差 **57 字节**，但 `0x1596` 分支里的 `MmUnmapIoSpace` call 在 57 之后
—— 用间距限制**漏掉了 import**，导致**危险分支被误判成安全**。

**根因**：**相邻分支 RVA 不是分支边界** —— 它们可能是**同一段代码的不同入口**（跳转表里多个目标指向同一函数的不同位置）。

**修法**：**安全优先，固定 256**（宁误报不漏报）。
误报的代价是"跳过一个本来安全的码"，漏报的代价是"把危险码当安全跑"。

### 2.16 ★ 静默 bug 必须有回归测试：`nInBufferSize` 硬编码 48

**2026-11-17 补的回归测试（VM-19a..g）。**

**那个 bug 的形状**：

```powershell
DeviceIoControl($h, $code, $inBuf, 48, $outBuf, 48, ...)
#                                    ↑ 硬编码，不管 $inBuf 实际多长
```

**为什么不报错**：`DeviceIoControl` 返回 `True`、`bytesReturned=48`、**驱动只是按 48 字节读**。
一切"看起来正常"，**只是 `cmp edx, imm` 全部失败 → 全返回 87**。

**为什么难发现**：87 被当成"这个码不认"（语义缺口），**实际是"工具没把长度传对"**。
这个误判持续了整个项目周期。

**回归测试写了两层**：

| 层 | 断言 | 抓什么 |
|---|---|---|
| **静态**（VM-19a..d） | `DeviceIoControl` 的 `nInBufferSize` 必须是变量、必须等于 `$inBuf.Length`、全文不能有 `$inBuf, 48,` | 有人把硬编码改回来 |
| **动态**（VM-19e..g） | 发 `inSize=8` 的码必须 `ok-data`、`bytesReturned=8`、`outHex` 非空 | 参数在链路上丢了 |

**动态那条的铁证**：`outHex = F8-0C-00-00-FF-FF-FF-FF`
—— **把端口号 `0x0CF8` 原样回填 + 读到 `0xFF`**，说明驱动真的收到了 8 字节。

**教训（可推广）**：

> **一个"看起来是理论局限"的问题，先怀疑底层工具的硬编码。**
>
> **判据**：如果某个能力"从来就没成功过"，而不是"偶尔失败"，
> 那大概率不是能力不存在，是**某处常量写死了**。

### 2.17 ★ `error` 和 `ok-data` 的语义相反，不能都叫「不严重」

**2026-11-17 踩到（`DriverAccuracyTest` ACC-2e）。**

**两个动态结论**：

| worst | 含义 | 对风险的影响 |
|---|---|---|
| **`error`** | 畸形包**被拒** | **有输入校验** → `finalRisk` **降权** |
| **`ok-data`** | 畸形包**全部成功** | **无输入校验** → `finalRisk` **升权**（能稳定利用，比崩溃更危险） |

**测试断言的错误**：

```powershell
# 错：把两者都当"非严重"
} else {
    Check 'ACC-2e 非严重动态记录 → finalRisk 不上顶' ($finalRisk -lt 0.99)
}
```

**实际**：`rtcore64` 的动态记录是 `ok-data`（所有变异都成功）→ `finalRisk = min(1.0, riskScore + 0.35) = 1.0`
→ **断言说"不能顶满"，但顶满才是对的**。

**修法**：按 `worst` 分别断言

```powershell
if ($dw -eq 'error') {
    Check 'error 记录 → finalRisk 降权（有校验）' ($finalRisk -lt $riskScore)
} else {
    Check 'ok-data 记录 → finalRisk 升权（无校验=更危险）' ($finalRisk -ge $riskScore)
}
```

**教训**：
> **`error` 和 `ok-data` 在"是否危险"这个维度上是对立的 ——
> 一个说明"挡住了"，一个说明"全放行了"。**
>
> **把两个对立的东西归进同一档，是分类错误，不是精度问题。**

### 2.18 生成「另一种语言的脚本」时，换行符会静默消失

**2026-11-23 踩到（`driver.vm.debug.script`）。**

**症状**：生成的 WinDbg 脚本 13 行**全挤成一行**：

```
.echo ===LCT KD SCRIPT START===.symfix.reload!analyze -v...
```

**原因**：

```powershell
$txt = (@($lines) -join $nl)      # $nl 在模块里根本没定义
                                  # → -join $null = 空字符串 = 没有分隔符
```

**为什么没被很快发现**：脚本文件**生成成功了**（466~551 字节）、**内容看着对**、`ok=true`
—— 只有真的喂给 WinDbg 才会报语法错。

**修法**：模块里要么定义 `$script:LctNl = "`r`n"`，要么**每处直接写 `-join "`r`n"`**。

**纪律**：**生成「非 PowerShell 语言」的文件时（WinDbg 脚本 / JSON / CMD / XML），
一定要 `Get-Content` 回来看一眼行数**：

```powershell
@(Get-Content $outFile).Count   # 应该等于你预期的行数
```

**判据**：如果行数是 1 而内容有多个 `;` —— 就是分隔符丢了。

### 2.19 `$args` 陷阱**第三次踩**：测试脚本本身就栽在这上面

**2026-11-23**：写 E2E 脚本时写了

```powershell
function Run-Eng($verb, $args, $apply)   # ← $args 被自动变量顶掉
```

**后果**：`$args` 变成"未绑定参数数组"（`@()`），调用方传的 `$null` 和 `@{...}` **全被替换成 `[]`**
→ 引擎收到空数组 → 一半的 verb 报"参数缺失" → **E2E 假红 14 条**，而产品代码其实是对的。

**这次的新认识**：**这个坑不只影响产品代码，影响任何"写测试/写脚本"的人**。
**因为 `$args` 是 PowerShell 的自动变量，它在**所有**函数里都存在。**

**纪律**：**永远不要用 `$args` 作形参名**。用 `$ArgBag` / `$ArgList` / `$Parameters`。

### 2.20 测试用例不能依赖「上一次测试留下的文件」

**2026-11-23**：`VM-19`（inSize 回归）之前一直 PASS，VM 回滚后变成 `sys-missing`。

**原因**：它调 `driver.vm.matrix` 时**既没传 `sysPath`，也没自己推 `.sys`**
→ `matrix` 用默认 `C:\lct\target.sys` → 那个文件是**11-17 那次测试留下的** → 被回滚后没了。

**修法**：用例自己推 `.sys`（调 `driver.vm.push`），再用它返回的 `guestSys` 传给 `matrix`。

**纪律**：**测试的"前置状态"必须由测试自己建立**。
**"上次跑留下的"不是前置状态，是巧合。**

## §3 驱动与内核（实体机）

### 3.1 ★ kread 单次只支持 1/2/4 字节

```
size=1 → 4D           ✓      size=4 → 4D 5A 90 00  ✓
size=2 → 4D 5A        ✓      size=3/5/8/16/32/64 → 全 0  ✗
```

`DeviceIoControl` 返回 `True`、`bytesReturned=48`，**但驱动根本没读**。

**这个坑害过一次严重误判**：读 `FILE_OBJECT+0x08`（8 字节）得到全 0，于是断定
"Win10 19045 混淆了句柄表的 `Object` 字段"，还写进了文档。**真相是自己的读法错了。**

**判据**：先用 `size=4` 读 ntoskrnl 基址的 `MZ`，确认 kread 通，再谈别的。

**读任意长度必须循环**（按 4 字节对齐再切片），实测 **4ms / 64 字节**。

**★ 后来反汇编分支代码，发现真相不是"驱动限制长度"**：

```asm
cmp  eax, 1 ; je → 读 1 字节（byte）
cmp  eax, 2 ; je → 读 2 字节（word）
cmp  eax, 4 ; je → 读 4 字节（dword）
             jne → 不读，返回成功但 value=0     ← 传 8 就落这里
```

**`+0x18` 是个"类型选择器"，只接受 1/2/4**。传 8 没有匹配分支 → 跳过读 →
`DeviceIoControl` 仍返回 `True`、`bytesReturned=48`、`value=0`。

**所以"读出来全 0"的真实含义是"选择器无匹配"，不是"地址无效"也不是"长度超限"。**

（并且 profile 的字段名是反的：`offset`(20) 实际是**地址偏移**，`readSize`(24) 实际是**读宽度**。）

### 3.2 读"看起来像内核地址"的垃圾值 → 蓝屏

曾写「dump entry，逐 qword 检查 `Type==4`」的逻辑，对 entry 里**每个负数**都去读 ——
`0xFFFFFFFF002A0028` 这种垃圾值指向未映射页 → **BSOD 0x50 (PAGE_FAULT_IN_NONPAGED_AREA)**，
VM 崩了两次。

**教训**：
- 地址预检：**负数 + 高 16 位全 F**（`$v -lt 0 -and ((($v -shr 48) -band 0xFFFF) -eq 0xFFFF)`）
- **不要"逐 qword 扫"**，只读**已知偏移**
- 有风险的读**只做一次**，不要放在循环里

### 3.3 `sc stop` 后立即 `sc delete` → 服务卡在"标记删除"

下次 `sc create` 失败，表现成"驱动没加载"，但错误被 `$null =` 吞掉看不见。

**修法**：服务名加随机后缀，或 `stop` 后 `Start-Sleep` 再 `delete`。

### 3.4 ★ 僵尸驱动占设备名

反复加载同一驱动，`sc delete` 后 `\Device\<name>` 符号链接**可能还在**
（`DriverObject` 引用计数没归零，通常是测试脚本异常退出时泄漏了 `CreateFile` 的 handle）。

**症状**：`driverName` 显示的是**上一次**的服务名（而不是这次创建的）；
`MajorFunction: 28 项中 0 个落在驱动内`。

**修法**：
- **`CloseHandle` 必须放 `finally`**（异常也要关）
- 每次测试用**唯一的服务名**
- 状态可疑时**回滚快照**（比反复 `sc stop/delete` 可靠）

### 3.5 自定义驱动加载的口径

**不做签名或状态的前置校验** —— 交给操作系统判定：
- test-signing 未开 ⇒ 未签名驱动被拒（`577 Windows cannot verify the digital signature`）
- test-signing 已开 ⇒ 正常加载

`applied=true` 只代表**动作已执行**，**是否真的加载成功以系统返回为准**。

**保留的约束（都与签名无关，只为「不出事 / 能回滚」）**：
1. 启动类型默认 `demand`；`system`/`boot` 必须显式 override
2. 同名服务已存在 ⇒ 默认拒绝覆盖（先备份注册表键与画像）
3. 卸载**只删服务项、不删 `.sys` 文件**，并生成 `revert.cmd`
4. Secure Boot 开启时**拒绝开启 test-signing**（协议不允许）

---

## §4 VM 沙箱（vmrun / guest）

### 4.1 中文用户名在 vmrun 命令行里乱码

`C:\Users\<you>\lct` 传到 guest 变成 `C:\Users\鏃禱lct`。**guest 侧所有路径必须 ASCII**（用 `C:\lct\`）。

### 4.2 `runProgramInGuest -File <脚本>` 静默不执行

必须用 `-Command "& '<path>'"`。

### 4.3 空密码不行

`vmrun` 拒绝空密码（VIX API 硬限制）：`Error: The guest OS does not support empty passwords`。

### 4.4 Defender 拦截驱动加载（`sc start` 返回 225）

`225 = ERROR_VIRUS_INFECTED`。修法：`Add-MpPreference -ExclusionPath 'C:\lct'`，
**然后重新 push 驱动文件**（被拦的那个已被隔离/删除，光加排除不够）。

### 4.5 guest 侧脚本过旧 ⇒ 所有变异结果一模一样

主机改了 `guest-probe.ps1` 但 guest 还是旧版，旧版静默忽略新参数（`LCT_INHEX`）。

**修法**：`vm.matrix` / `vm.batch` 每次跑前都自动重新 push 一遍 probe 脚本。

### 4.6 `revertToSnapshot` 会关机再恢复，但**不会自动启动**

回滚后症状：`vmrun list` 显示 0 台在跑、`checkToolsState` 返回 **`installed`**、
后续所有 guest 操作报 `The virtual machine is not powered on`。

**修法**：回滚后**主动 `vmrun start <vmx> nogui`**，再等 tools（给足 3 分钟）。

### 4.7 BSOD 之后 `checkToolsState` 可能短暂仍报 `running`

据此判断"只是挂起"并继续探测 → 连撞两次，把 VM 打进恢复界面。

**修法**：超时后**多等 6 秒**复查 + 用 `vmrun list` 确认 VM 是否真的消失。

### 4.8 `Start-Process` 传中文路径会被 mangle

子进程读不到 VM 配置（报"未配置 guest 用户或密码"），而直接调用同一个函数报 `ready=True`。
**修法**：用 harness 自己的后台 job，或全程走 `Invoke-LctVmRun`。

---

## §5 kread 读内核对象

### 5.1 完整链路（实测通过）

```
CreateFile("\\.\RTCore64")                              → handle
NtQuerySystemInformation(SystemExtendedHandleInformation) → 句柄记录
    .Object = FILE_OBJECT
FILE_OBJECT   + 0x08 = DEVICE_OBJECT
DEVICE_OBJECT + 0x08 = DRIVER_OBJECT
DRIVER_OBJECT + 0x18 = DriverStart      (== DllBase)
DRIVER_OBJECT + 0x20 = DriverSize
DRIVER_OBJECT + 0x38 = DriverName       (UNICODE_STRING)
DRIVER_OBJECT + 0x70 = MajorFunction[0..27]
DRIVER_OBJECT + 0xE0 = MajorFunction[14]  ← IRP_MJ_DEVICE_CONTROL
```

**`KLDR_DATA_TABLE_ENTRY` 实测偏移**（Win10 19045 x64）：

```
+0x00 InLoadOrderLinks    +0x30 DllBase       ← 已验证
+0x18 ExceptionTableSize  +0x40 SizeOfImage   ← 已验证
+0x58 BaseDllName         ← 已验证
+0x70 Spare               ← 不是 DRIVER_OBJECT（见 5.3）
```

**自校验（四条，全过才认）**：

| 检查 | 期望 |
|---|---|
| `DRIVER_OBJECT.Type` (+0x00) | `== 4` |
| `DriverStart` | `== KLDR_DATA_TABLE_ENTRY.DllBase` |
| `DriverStart` 处 | 有 `MZ` |
| `MajorFunction[14] - DriverStart` | 落在 `0..DriverSize` |

### 5.2 `_DEVICE_OBJECT` 里没有 `DeviceName` 字段

`DEVICE_OBJECT + 0x30` 读到的不是名字。设备名走 `DRIVER_OBJECT.DriverName`(+0x38)，
或解析 `OBJECT_HEADER` 的 NameInfo。

### 5.3 两条**走不通**的路（别再试）

**路径 A（句柄表 → 一切）**：Win10 19045 上 `SystemExtendedHandleInformation.Object`
**其实是有效的**（实测 `0xFFFFAD0884B70320`，`ObjectTypeIndex=0x24`）。
**之前判断"被混淆"是错的** —— 是 §3.1 的读法错。

**路径 B（`KLDR_DATA_TABLE_ENTRY + 0x70`）**：`Spare` 指向
`{+0x30=0x6000, +0x40="PEAU"}` 的内部结构，**不是 `DRIVER_OBJECT`**。

### 5.4 `PsLoadedModuleList` 的地址要解析导出表

解析 ntoskrnl 的 PE 导出表（**二分查找**，导出名按字节序排列）：
**3ms / 191 次 kread**。然后用 `EnumDeviceDrivers` 按名字找 ntoskrnl 基址
（**不要用 `SystemModuleInformation(11).ImageBase`** —— 那个地址读出来全 0）。

---

## §6 静态反汇编（rizin）

### 6.1 ★ `pd` 遇跳转就停；`pD` 才是按字节

```bash
rizin -q -c 'pd 40 @ 0x11450' x.sys    # 40 条指令，但遇到 jne 就停 → 只出 13 条
rizin -q -c 'pD 400 @ 0x11450' x.sys   # 400 字节 → 出 106 条，能看到完整 add/cmp/跳转表
```

**IOCTL 分派函数开头就有一个 `jne`**（`cmp byte [rax], 0xe; jne ...`），
所以用 `pd` 永远看不到后面的 `add eax, imm32` / `cmp eax, imm` ——
会误判成"没有 IOCTL 分派"。

### 6.2 必须关两个开关

```bash
-e asm.lines=false   # 否则行首是 ┌─< │ 图形字符，正则全废
-e scr.color=0       # 否则行里混 ESC[32m，肉眼看不见但正则匹配不到
```

### 6.3 `@ 11450` 会被当十进制

`@ 11450` = `0x2CBA`，反汇编出来全是 `invalid`。必须 `@ 0x11450`。

### 6.4 跳转表是**两级**的，不是教科书式一级

```
movzx  rax, byte [r8 + rax]        ← ① 字节表：每项是 case 组号（不是偏移！）
movsxd rax, dword [r8 + rax*4]     ← ② 偏移表：每组一个 4 字节偏移
add    rax, r8                     ← ③ target = caseBase + offset
jmp    rax
```

**只看到 `movsxd ... jmp rax` 就当成一级表会算错**。

**实测（rtcore64）**：

| 表 | RVA | 内容 |
|---|---|---|
| 字节表 | `0x1A20` | 85 项，值域 0..18（18 = 默认分支） |
| 偏移表 | `0x19D4` | 19 项 dword |
| case 基址 | `0x14B6` | |

**映射结果**：18 个有效码 → 18 个分支；67 个无效码 → 默认分支 `0x19B6`。

---

### 6.5 ★ `$matches` 会被**任何** `-match` 覆盖 —— 这轮踩了四次

PowerShell 的 `$matches` 是**全局自动变量**，每次 `-match` 都会覆盖它。四种典型翻车：

**① `-and` 的两个条件都用 `-match`**

```powershell
# ✗ $matches 是第二个（$mn）的结果 → $matches[1] = "mov"
if ($op -match '\[r10 \+ (0x\w+)\]' -and $mn -match '^(mov|movzx)$') {
    $off = $matches[1]          # ← "mov"，不是 offset
}

# ✓ 用 [regex]::Match 拿结果
$m = [regex]::Match($op, '\[r10 \+ (0x\w+)\]')
if ($m.Success -and $mn -match '^(mov|movzx)$') {
    $off = $m.Groups[1].Value
}
```

**② `if` 条件里的 `-match` 覆盖前一次的结果**

```powershell
# ✗ 第二行的 -match 把 $matches 换成了无捕获组的匹配结果 → $matches[1] = null
$v = [int64]($matches[1])
if ([string]$matches[1] -match '^0x') { $v = [Convert]::ToInt64($matches[1].Substring(2), 16) }

# ✓ 先把捕获组取出来
$szTxt = $matches[1]
$v = if ($szTxt -match '^0x') { [Convert]::ToInt64($szTxt.Substring(2), 16) } else { [int64]$szTxt }
```

**症状**：`Cannot convert value "mov" to type "System.Int64"` 或
`You cannot call a method on a null-valued expression`。

**③ rizin 的注释污染了操作数**

```powershell
# rizin 输出： 0x1148a  cmp  eax, 0x54    ; 84
# $matches[3] = "eax, 0x54    ; 84"  ← 带注释！
# 于是 'cmp eax, imm$' 的正则永远匹配不到
$op = ([string]$matches[3]) -replace '\s*;.*$', ''   # ✓ 解析时就剥掉
```

**④ 关键字匹配套住了更长的词**

```powershell
$op -match 'word\s*\['      # ✗ qword 里含 word → qword 被当成 word（宽度算错 8→2）
$op -match '\bword\s*\['    # ✓
```

**统一纪律**：**在解析指令时就把操作数规范化**（剥注释），
**多条件匹配一律用 `[regex]::Match` 存变量**，**关键字匹配一律加 `\b`**。

### 6.6 反汇编的"分支边界"要自己划

`pD N @ addr` 是**按字节数**反汇编，**不会在函数/分支边界停**。
用 `Bytes=400` 会把后面几个分支的代码一起读进来，导致统计出不属于本分支的 reads/calls。

**实测**：kread 分支约 150 字节，传 400 会跨到下一个分支，`reads` 从 4 个变成 5 个、`calls` 冒出无关的。

**修法**：用 `dispatchmap` 的 handlers 列表算出相邻分支的间距，或者手工给一个小 `Bytes`。

### 6.7 自动生成 payload 的三道坎（都实测踩过）

**① 转发的分支没有 `cmp edx, imm`**

`0x1607` 是 `mov r8d, edx; mov rdx, r10; call 0x11120` —— 它自己不看 inSize，
真正的尺寸检查在 `0x11120` 里。用默认 48 发下去 → 二级分派器拒绝 → **一律 87**。

**修法**：`inSize` 取值优先级 = ① 本分支检测到的 → ② 递归分析 `call <内部函数>` 的目标 → ③ 默认 48（并标注 `guessed`）。

**② `[r10]` 无偏移的访问被漏掉**

```asm
mov dx, word [r10]     ; offset 0，但没有 "+0"
```

正则写 `\[r10 \+ (0x\w+)\]` 会漏掉它 —— 于是 payload 的 offset 0 填 0，
而它其实是**端口号**，0 是无效端口 → 87。

**修法**：正则 `\[r10\s*(?:\+\s*(0x..)\s*)?\]`，空组兜底成 `0`。

**③ ★ 语义缺口：知道"要一个 2 字节值"，不知道"该填什么"**

实测 `0x80002008` 的分支：

```asm
cmp  edx, 8
mov  dx, word [r10]     ; ← 需要一个端口号
in   al, dx             ; ★ 端口 I/O 读
movsx eax, al
mov  [r10+4], eax       ; 结果写回
```

**自动生成能算出"offset 0 是 2 字节"，但算不出"该填哪个端口"**。
填 0 → 无效端口 → 87。

**这是自动化的真实上限**：**形状可以自动推，语义必须要么靠规则、要么靠人**。

**实测最终结果（全 15 码）**：

| 结果 | 数量 | 说明 |
|---|---|---|
| `ok-data` | **1** | `0x80002048`（kread，payload 已知） |
| `error 1450` | 1 | `0x80002040` —— 码有效，但资源不足 |
| `error 87` | 13 | 形状对了，**参数语义没填对**（端口号/物理地址等） |

**但这不是失败** —— 它给出了每个码的**精确参数形状**（inSize + 偏移 + 宽度 + 必填约束），
以及**它到底在做什么**（`in al, dx` / `HalGetBusDataByOffset` / `ZwUnmapViewOfSection`）。

**下一步是"给每个分支配语义规则"**，不是继续盲试。

## §7 动态验证（matrix / payload）

### 7.1 ★ `presets` 为空 ⇒ 驱动全程空转

`presets={}` → 所有字段 0 → `readSize=0` → **驱动什么都不读，直接返回成功**。
于是矩阵里一堆 `ok-data` 看起来"无害"，其实根本没干活。**结论全是假的。**

**实测对照**：

| 用例 | readSize | 结果 |
|---|---|---|
| `addr=1` | **0** | `ok-data, ret=48, 非MZ` ← 空转 |
| `addr=1` | 4 | **挂起（timeout）** |
| `addr=1` | 1 | **挂起（timeout）** |

**判据**："这段代码真的在干活吗？" —— 没有明确的"非空输出/真实副作用"证据，
就不要把它当结论。`fromprobe` 会扫 `1/4/8/16` 找"能让返回数据非全 0"的值当 preset。

**根因**（本轮）：presets 是 `OrderedDictionary`，遍历方式错了 → 见 §2.6。

### 7.2 扰动幅度决定生死

- 用 `0xFF` 改 `offset` 字段 → 驱动按 4GB 偏移访问 → **直接 BSOD**（真发生过）
- 用 **`+1` 温和扰动** → 同样的字段能被识别，**且不崩**

默认温和；`-Aggressive` 才用极值（能探出"无边界检查"，但会崩）。

### 7.3 码表模式下 `addr=0` 会让每个码都返回 87

RTCore64 对地址做了 NULL 检查。而 profile 的 `presets` 通常只有 `readSize`/`offset`，
**没有 `addr`**（地址是运行时才知道的）。

**所以码表模式必须自动给"地址类字段"填 `@ntoskrnl`**：

```
字段名匹配 (?i)^(addr|address|base|ptr|pointer|target)$ 且 presets 里没有 → 填 '@ntoskrnl'
```

**实测**：填之前 3 个码全 87；填之后 `0x80002048`(kread) 立刻 `ok-data, ret=48`。

### 7.4 同一个 payload 不能用于所有码

`0x80002000` 是**有效码**（有独立分支），但用 kread 的 payload 发出去是 `error 87`。

**这不是 bug** —— 它说明不同分支需要不同参数。要做完整码表验证，
需要**每个分支自己的 payload**（下一步方向）。

### 7.5 `87` 的不可区分性只能缓解，不能消除

`ERROR_INVALID_PARAMETER` 可能是"不认这个码"，也可能是"认了但参数不对"。

**缓解**：发两个不同 payload（全 `0x00` / 全 `0x01`），如果响应不同 ⇒ 码在处理参数。
**根治**：静态跳转表（§6.4）—— 表就是答案，"不可区分"根本不存在。

---

## §8 测试与门禁

### 8.1 ★ 测试的"环境假设"要跟着功能走

`DriverAccuracyTest` 原本假设：**只要存在动态记录，triage 就必须升到 `confirmed`**。

但跑过码表模式后，动态记录的 `worst` 可能是 **`error`**（码有效、但 payload 不是它要的参数）——
**这是合法结论**，不构成高危证据。

**修法**：按 `worst` 分档 —— 只有 `crash`/`timeout` 才要求 `confirmed` + `finalRisk >= 0.99`。

**教训**：表现成"加个新功能后某个不相关的门突然红了"时，**先查测试里的环境假设**。

### 8.2 门禁的 flake 要区分

`CtlSimplifyTest` 曾在 10 分钟的整体跑里偶发失败（exit=9），但单跑和顺序跑都过。
**判据**：单跑 + 顺序跑 + 整体跑三种都复现才算真 bug。

### 8.3 测试会污染运行数据

`vm.matrix` 落盘的动态记录（`var\vm\driver-dynamic\<sha>.json`）会影响
`DriverAccuracyTest` 的判定。测试前后要意识到这个耦合。

---

## §9 方法论级教训

### 9.1 ★★ 别把自己的 bug 归因成系统行为

我最初读 `FILE_OBJECT + 0x08`（8 字节）得到全 0，**直接断定**
「19045 混淆了句柄表的 `Object` 字段」，还写进了本文档。**这个结论是错的。**

真相：`Object` 一直是有效地址，**是我用 8 字节读、而驱动只支持 1/2/4，导致空转**。

**验证顺序（照这个顺序查，别跳步）**：

```
1. 读一个【已知有内容】的地址（ntoskrnl 基址的 MZ）→ kread 本身通吗？
2. 打印接口返回的【其他字段】（ObjectTypeIndex / GrantedAccess / Pid）→ 记录本身对吗？
3. 用【多种读法】（不同 size）交叉验证 → 是"读不到"还是"读不对"？
4. 最后才怀疑系统做了手脚。
```

**这次如果先做第 2 步（打印全部字段），一眼就能看到 `Object` 非 0**，
根本不会产生那个错误结论。

### 9.2 数据对、判断错，最难查

`$内核地址 -gt 0`（§2.10）、`0xFFFFFFFF` 当上界（§2.3）都属于这一类：
**读出来的值完全正确，但判断条件写错了**，于是结论荒谬。

**判据**：当"底层数据看着对、但上层结论不对"时，**优先查判断条件而不是数据源**。

### 9.3 静默失败比崩溃难查一个数量级

本项目的坑大部分是**不报错**的：
- `runProgramInGuest -File` 静默不执行（§4.2）
- `sc delete` 卡住、错误被 `$null =` 吞掉（§3.3）
- `presets` 丢、驱动空转、看起来"成功"（§7.1）
- `pd` 遇跳转停、少反汇编了 90%（§6.1）

**纪律**：**不要用 `$null =` 吞掉可能是错误的输出**。要么打印，要么在异常时打印。

### 9.4 「先猜后验」不如「先锚定再精读」

这是四步闭环的来源（见 `docs/WORKFLOW.md`）。

旧路径每一层都在猜，误差层层累积；新路径第一步就拿到**确定的东西**，后面每一步都在缩减范围。

**推论**：**静态分析不是"扫描器"，是"单点精读器"** ——
一旦知道该读哪里，"覆盖率 5.6%"这个问题就不存在了。
