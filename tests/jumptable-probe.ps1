# =====================================================================
# jumptable-probe.ps1 —— 纯字节扫描识别「IOCTL 跳转表分派」（零依赖，毫秒级）
#
# 背景：rtcore64 用 switch 分派，MSVC 编译成跳转表，文件里没有 0x80002048 常量，
#       所以正则找 CMP imm32 完全失效（详见 docs/DESIGN-RIZIN.md）。
#
# 关键发现：跳转表的**字节模式是固定的**，不需要反汇编器：
#
#   8B 40 18              mov  eax, [rax+0x18]        ← 读 IOCTL 码（变体多，不强制）
#   05 XX XX XX XX        add  eax, imm32             ← 基址（补码）  或 2D sub
#   83 F8 NN              cmp  eax, imm8              ← 表大小 = NN+1
#   0F 87/86 ...          ja/jbe default              ← 范围检查
#   4C 8D 05 XX XX XX XX  lea  r8, [rip+disp]         ← 索引/偏移表
#   49 0F B6 04 00        movzx rax, byte [r8+rax]
#   49 63 04 8X           movsxd rax, dword [r8+rax*4]  ← ★ 锚点（唯一性强）
#   FF E0..E7             jmp  reg                   ← 间接跳转
#
# 用法：
#   powershell -File tests\jumptable-probe.ps1 [-PathFile <列表>] [-MaxDrivers N]
# =====================================================================
param(
    [int]$MaxDrivers = 20,
    [string]$PathFile = ''
)
$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot

function Find-MovsxdHits {
    # 找 movsxd reg, dword [r8+reg*4] 类编码：48/49 63 04/0C/14/1C 8X
    # 简化：63 后面跟 (04|0C|14|1C|24|2C|34|3C) 再跟 8X
    param([byte[]]$Bytes)
    $hits = New-Object System.Collections.ArrayList
    $max = $Bytes.Length - 4
    for ($i = 0; $i -le $max; $i++) {
        if ($Bytes[$i] -eq 0x63) {
            $m = $Bytes[$i + 1]
            if ($m -in @(0x04, 0x0C, 0x14, 0x1C, 0x24, 0x2C, 0x34, 0x3C)) {
                $sib = $Bytes[$i + 2]
                # SIB: scale=2 (×4) 且 index 不是 rsp(4)
                $scale = ($sib -shr 6) -band 3
                $index = ($sib -shr 3) -band 7
                if ($scale -eq 2 -and $index -ne 4) {
                    $null = $hits.Add($i)   # $i 指向 63
                }
            }
        }
    }
    return @($hits)
}

function Find-JmpRegNear {
    param([byte[]]$Bytes, [int]$From, [int]$To)
    $hits = New-Object System.Collections.ArrayList
    $end = [Math]::Min($To, $Bytes.Length - 2)
    for ($i = [Math]::Max(0, $From); $i -le $end; $i++) {
        if ($Bytes[$i] -eq 0xFF -and $Bytes[$i + 1] -ge 0xE0 -and $Bytes[$i + 1] -le 0xE7) {
            $null = $hits.Add($i)
        }
    }
    return @($hits)
}

function Find-AddSubEax {
    # 正向链条匹配的核心：从候选 05/2D 起，按顺序验证后续特征。
    # 关键陷阱：`lea r8, [rip+X]` 的编码是 `4C 8D 05 XX XX XX XX`，
    #          其中的 05 是 ModRM 字节，**不是** add eax, imm32。
    #          反向扫描会被它骗到（实测把 base 算成 0x9CB70000）。
    # 解法：要求 05/2D **前面不是 8D**（排除 lea/其它 ModRM 上下文），
    #       并且必须能按顺序接上 cmp → ja → lea → movsxd → jmp 的完整链条。
    param([byte[]]$Bytes, [int]$From, [int]$To, [int]$MovsxdOff, [int]$JmpOff)
    $best = $null
    for ($i = $From; $i -le $To; $i++) {
        if ($i + 4 -ge $Bytes.Length) { continue }
        if ($Bytes[$i] -ne 0x05 -and $Bytes[$i] -ne 0x2D) { continue }
        if ($i -ge 1 -and $Bytes[$i - 1] -eq 0x8D) { continue }   # 排除 lea 的 ModRM
        if ($i -ge 1 -and $Bytes[$i - 1] -ge 0x40 -and $Bytes[$i - 1] -le 0x4F) { continue }  # 排除 REX 前缀
        $imm = [BitConverter]::ToUInt32($Bytes, $i + 1)
        # ---- 正向验证链条 ----
        $cursor = $i + 5
        # 1) cmp eax, imm8 (83 F8 NN) 或 imm32 (3D ...)
        $foundCmp = $false
        for ($k = $cursor; $k -le [Math]::Min($cursor + 16, $MovsxdOff); $k++) {
            if ($Bytes[$k] -eq 0x83 -and $Bytes[$k + 1] -in @(0xF8, 0xF9, 0xFA, 0xFB)) { $foundCmp = $true; $cursor = $k + 3; break }
            if ($Bytes[$k] -eq 0x3D) { $foundCmp = $true; $cursor = $k + 5; break }
        }
        if (-not $foundCmp) { continue }
        # 2) 条件跳转 ja(0F 87) / jbe(0F 86) / jae(0F 83) / jb(0F 82)
        $foundJcc = $false
        for ($k = $cursor; $k -le [Math]::Min($cursor + 16, $MovsxdOff); $k++) {
            if ($Bytes[$k] -eq 0x0F -and $Bytes[$k + 1] -in @(0x82, 0x83, 0x86, 0x87)) { $foundJcc = $true; $cursor = $k + 6; break }
        }
        if (-not $foundJcc) { continue }
        # 3) lea reg, [rip+disp] : 4C 8D 05 / 48 8D 05
        $foundLea = $false
        for ($k = $cursor; $k -le [Math]::Min($cursor + 24, $MovsxdOff); $k++) {
            if ($Bytes[$k] -eq 0x8D -and $Bytes[$k + 1] -eq 0x05) { $foundLea = $true; break }
        }
        if (-not $foundLea) { continue }
        # 4) movsxd / jmp 之间距离合理（已由调用方保证）
        if (($MovsxdOff - $i) -gt 96) { continue }
        $best = [pscustomobject]@{
            off  = $i
            kind = $(if ($Bytes[$i] -eq 0x05) { 'add' } else { 'sub' })
            imm  = $imm
        }
        break
    }
    return $best
}

function Find-CmpEax {
    # 往回找 cmp eax, imm8 (83 F8 NN) / cmp eax, imm32 (3D imm32)
    param([byte[]]$Bytes, [int]$From, [int]$To)
    $best = $null
    for ($i = $To; $i -ge $From; $i--) {
        if ($i + 2 -ge $Bytes.Length) { continue }
        if ($Bytes[$i] -eq 0x83 -and $Bytes[$i + 1] -in @(0xF8, 0xF9, 0xFA, 0xFB)) {
            $best = [pscustomobject]@{ off = $i; imm = [int]$Bytes[$i + 2]; width = 8 }
            break
        }
        if ($Bytes[$i] -eq 0x3D) {
            $best = [pscustomobject]@{ off = $i; imm = [int][BitConverter]::ToUInt32($Bytes, $i + 1); width = 32 }
            break
        }
    }
    return $best
}

function Get-SectionMap {
    # 从 rizin iS 拿段表：vaddr, paddr, size
    param([string]$RzPath, [string]$SysPath)
    $ansi = '\x1b\[[0-9;]*[A-Za-z]'
    $out = & $RzPath -q -c 'iS' $SysPath 2>&1 | ForEach-Object { ($_ -replace $ansi, '') }
    $map = New-Object System.Collections.ArrayList
    foreach ($ln in @($out)) {
        if ($ln -match '^\s*0x([0-9a-fA-F]+)\s+0x([0-9a-fA-F]+)\s+0x([0-9a-fA-F]+)') {
            $null = $map.Add([pscustomobject]@{
                    paddr = [Convert]::ToInt64($matches[1], 16)
                    size  = [Convert]::ToInt64($matches[2], 16)
                    vaddr = [Convert]::ToInt64($matches[3], 16)
                })
        }
    }
    return @($map)
}

function ConvertTo-Va {
    param($Map, [int64]$FileOffset)
    foreach ($s in @($Map)) {
        if ($FileOffset -ge $s.paddr -and $FileOffset -lt ($s.paddr + $s.size)) {
            return ($s.vaddr + ($FileOffset - $s.paddr))
        }
    }
    return [int64]0
}

function Test-JumpTableDispatch {
    param([string]$Path, [string]$RzPath = '')
    $r = [ordered]@{
        file = (Split-Path $Path -Leaf); hit = $false; base = ''; count = 0
        range = ''; movsxdOff = ''; movsxdVa = ''; jmpOff = ''; cmpImm = -1; addText = ''; reason = ''; ms = 0
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try { $bytes = [IO.File]::ReadAllBytes($Path) } catch {
        $r.reason = '读文件失败'; $sw.Stop(); $r.ms = $sw.ElapsedMilliseconds; return [pscustomobject]$r
    }
    $movs = @(Find-MovsxdHits -Bytes $bytes)
    if (@($movs).Count -eq 0) {
        $sw.Stop(); $r.ms = $sw.ElapsedMilliseconds; $r.reason = '没有 movsxd'; return [pscustomobject]$r
    }

    # 字节扫描只用来**找锚点**（快）；真正的参数靠 rizin 反汇编小窗口读（准，有指令边界）
    $map = $null
    if (-not [string]::IsNullOrWhiteSpace($RzPath) -and (Test-Path -LiteralPath $RzPath)) {
        try { $map = Get-SectionMap -RzPath $RzPath -SysPath $Path } catch { $map = $null }
    }
    $ansi = '\x1b\[[0-9;]*[A-Za-z]'
    foreach ($mo in $movs) {
        $jmps = @(Find-JmpRegNear -Bytes $bytes -From ($mo + 3) -To ($mo + 24))
        if (@($jmps).Count -eq 0) { continue }
        $r.movsxdOff = ('0x{0:X}' -f $mo)
        $r.jmpOff = ('0x{0:X}' -f $jmps[0])

        if ($null -ne $map) {
              # ---- 精确路径：反汇编 movsxd 前 80 字节 ~ 后 24 字节 ----
            $va = ConvertTo-Va -Map $map -FileOffset $mo
            if ($va -gt 0) {
                $r.movsxdVa = ('0x{0:X}' -f $va)
                $startVa = $va - 80
                $out = & $RzPath -q -A -c ('pD 104 @ ' + $startVa) $Path 2>&1 | ForEach-Object { ($_ -replace $ansi, '') }
                $lines = @($out)
                $baseVal = $null; $countVal = $null
                # 只解析 movsxd **之前** 40 字节内的行：
                #   movsxd 之后的 cmp 是别的检查（实测 rtcore64 后面有 cmp edx,0x30 是长度检查），
                #   混进来会把表大小算成 49 而不是 85。
                foreach ($ln in $lines) {
                    if ($ln -notmatch '0x([0-9a-fA-F]{6,})') { continue }
                    $lineVa = [Convert]::ToInt64($matches[1], 16)
                    if ($lineVa -lt ($va - 40) -or $lineVa -ge $va) { continue }
                    if ($ln -match '\b(add|sub)\s+(eax|ecx|edx)\s*,\s*(0x[0-9a-fA-F]+)') {
                        $op = $matches[1]
                        $imm = [Convert]::ToUInt64(($matches[3] -replace '^0x', ''), 16)
                        if ($op -eq 'sub') { $baseVal = $imm }
                        else { $baseVal = ([uint64]0x100000000 - $imm) -band 0xFFFFFFFF }
                        $r.addText = ($op + ' 0x' + ('{0:X}' -f $imm))
                    }
                    if ($null -eq $countVal -and $ln -match '\bcmp\s+(eax|ecx|edx)\s*,\s*(0x[0-9a-fA-F]+)') {
                        $countVal = [Convert]::ToInt32(($matches[2] -replace '^0x', ''), 16) + 1
                    }
                }
                if ($null -ne $countVal -and $countVal -ge 1 -and $countVal -le 4096) {
                    $r.hit = $true
                    $r.count = $countVal
                    $r.cmpImm = $countVal - 1
                    if ($null -ne $baseVal -and $baseVal -gt 0) {
                        $r.base = ('0x{0:X}' -f $baseVal)
                        $r.range = ('0x{0:X}..0x{1:X}' -f $baseVal, ($baseVal + $countVal - 1))
                    } else { $r.base = '?' }
                    break
                }
            }
        } else {
            # ---- 无 rizin 的降级路径：只报"发现了跳转表结构"，不给基址（避免误报）----
            $r.hit = $true
            $r.base = '?'
            $r.reason = '无 rizin：只能确认有跳转表结构，无法精确读基址/范围'
            break
        }
    }
    if (-not $r.hit -and $r.reason -eq '') { $r.reason = ('有 ' + @($movs).Count + ' 个 movsxd，但没配套完整链条') }
    $sw.Stop()
    $r.ms = $sw.ElapsedMilliseconds
    return [pscustomobject]$r
}
# ---------------- 主流程 ----------------
$samples = New-Object System.Collections.ArrayList
$rtc = Join-Path $root 'var\samples\rtcore64-01aa278b.sys'
if (Test-Path -LiteralPath $rtc) { $null = $samples.Add($rtc) }
if (-not [string]::IsNullOrWhiteSpace($PathFile) -and (Test-Path -LiteralPath $PathFile)) {
    $list = @(Get-Content -LiteralPath $PathFile -Encoding UTF8 | Where-Object { $_.Trim() -ne '' -and (Test-Path -LiteralPath $_.Trim()) })
    $take = [Math]::Max(0, $MaxDrivers - @($samples).Count)
    foreach ($p in @($list | Select-Object -First $take)) { $null = $samples.Add($p.Trim()) }
} else {
    $pick = @(Get-ChildItem (Join-Path $env:SystemRoot 'System32\drivers') -Filter '*.sys' -ErrorAction SilentlyContinue |
            Where-Object { $_.Length -gt 8192 -and $_.Length -lt 1500000 } |
            Select-Object -First ($MaxDrivers - @($samples).Count))
    foreach ($f in $pick) { $null = $samples.Add($f.FullName) }
}

function Find-Rizin {
    foreach ($c in @('rizin', 'D:\Rizin\bin\rizin.exe')) {
        try { $p = Get-Command $c -ErrorAction Stop; if ($p) { return $p.Source } } catch { if (Test-Path -LiteralPath $c) { return $c } }
    }
    return ''
}
$rzPath = Find-Rizin
Write-Host ('rizin: ' + $(if ($rzPath -ne '') { $rzPath } else { '（未找到，走降级路径：只报结构不给基址）' }))
Write-Host ('=== 扫描 ' + @($samples).Count + ' 个驱动 ===')
$hit = 0
$rows = New-Object System.Collections.ArrayList
$totalMs = 0
foreach ($s in $samples) {
    $res = Test-JumpTableDispatch -Path $s -RzPath $rzPath
    $totalMs += $res.ms
    if ($res.hit) { $hit++ }
    $mark = if ($res.hit) { '✓' } else { '·' }
    Write-Host ('  {0} {1,-28} {2,6}ms  {3}' -f $mark, $res.file, $res.ms, $(if ($res.hit) { $res.range + '  (' + $res.count + ' 项, cmp=0x' + ('{0:X}' -f ($res.count - 1)) + ')' } else { $res.reason }))
    $null = $rows.Add($res)
}
Write-Host ''
Write-Host ('=== 命中 ' + $hit + ' / ' + @($samples).Count + '（' + [Math]::Round(100.0 * $hit / [Math]::Max(1, @($samples).Count), 1) + '%）  总耗时 ' + $totalMs + 'ms  平均 ' + [Math]::Round($totalMs / [Math]::Max(1, @($samples).Count), 1) + 'ms/驱动 ===')
$json = Join-Path $env:TEMP ('lct-jt-' + (Get-Date -Format 'HHmmss') + '.json')
[IO.File]::WriteAllText($json, (($rows | ConvertTo-Json -Depth 5)), (New-Object System.Text.UTF8Encoding($false)))
Write-Host ('明细: ' + $json)