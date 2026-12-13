# =====================================================================
# rizin-jumptable-probe.ps1 —— 验证「跳转表分派」识别的命中率（不进分发包）
#
# 目的：在决定要不要把 rizin 集成进引擎之前，先量清楚一件事——
#       **有多少驱动是跳转表分派**。如果只是少数，集成价值就不大。
#
# 识别模式（MSVC 对 switch 的典型生成，实测自 rtcore64）：
#     add|sub  eax, <imm>        → 基址（add 的 imm 是补码，base = 0x100000000 - imm）
#     cmp      eax, <n>          → 表大小 n+1
#     ja|jbe   <default>         → 范围检查
#     lea      r8, [<字节索引表>]
#     movzx    rax, byte [r8+rax]
#     lea      r8, [<偏移表>]
#     movsxd   rax, dword [r8+rax*4]
#     lea      r8, [<基址>]
#     add      rax, r8
#     jmp      rax               ← 间接跳转（这是锚点）
#
# 用法：
#   powershell -File tests\rizin-jumptable-probe.ps1 [-MaxDrivers 10] [-MaxTextKB 512]
# =====================================================================
param(
    [int]$MaxDrivers = 10,
    [int]$MaxTextKB = 512,
    [int]$PerDriverTimeoutSec = 90,
    [string]$PathFile = ''
)
$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot

function Find-Rizin {
    foreach ($c in @('rizin', 'D:\Rizin\bin\rizin.exe', 'C:\Program Files\rizin\bin\rizin.exe')) {
        try {
            $p = Get-Command $c -ErrorAction Stop
            if ($p) { return $p.Source }
        } catch {
            if (Test-Path -LiteralPath $c) { return $c }
        }
    }
    return ''
}

function Invoke-Rz {
    param([string]$RzPath, [string[]]$CmdArgs, [int]$TimeoutSec = 90)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $RzPath
    $argList = @()
    foreach ($a in $CmdArgs) {
        if ([string]$a -match '[\s"]') { $argList += ('"' + ([string]$a -replace '"', '\"') + '"') } else { $argList += [string]$a }
    }
    $psi.Arguments = ($argList -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $out = ''
    $err = ''
    $code = -1
    $timedOut = $false
    try {
        $p = [System.Diagnostics.Process]::Start($psi)
        $ot = $p.StandardOutput.ReadToEndAsync()
        $et = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit([Math]::Max(1000, $TimeoutSec * 1000))) {
            $timedOut = $true
            try { $p.Kill() } catch { }
        }
        try { $out = [string]$ot.Result } catch { }
        try { $err = [string]$et.Result } catch { }
        try { $code = $p.ExitCode } catch { }
    } catch {
        $err = $_.Exception.Message
    }
    return [pscustomobject]@{ out = $out; err = $err; exit = $code; timedOut = $timedOut }
}

function Get-AnsiClean {
    param([string]$Text)
    return ($Text -replace '\x1b\[[0-9;]*[A-Za-z]', '')
}

function Get-JumpTableDispatch {
    <#
      返回 @{ hasJumpTable; base; count; ioctlRange; pattern; addr; reason }
    #>
    param([string]$RzPath, [string]$SysPath, [int]$MaxTextBytes = 524288, [int]$TimeoutSec = 90)
    $result = [ordered]@{ hasJumpTable = $false; base = ''; count = 0; ioctlRange = ''; pattern = ''; addr = ''; reason = ''; textBytes = 0; asmLines = 0 }

    # 1) 区段
    $r1 = Invoke-Rz -RzPath $RzPath -CmdArgs @('-q', '-c', 'iS', $SysPath) -TimeoutSec 30
    if ($r1.timedOut -or $r1.out -eq '') { $result.reason = 'iS 失败'; return [pscustomobject]$result }
    $secs = @((Get-AnsiClean $r1.out) -split "`r?`n")
    $textLine = @($secs | Where-Object { $_ -match '\.text' }) | Select-Object -First 1
    if (-not $textLine) { $result.reason = '没有 .text 段'; return [pscustomobject]$result }
    $parts = @($textLine.Trim() -split '\s+')
    if ($parts.Count -lt 4) { $result.reason = '.text 行解析失败'; return [pscustomobject]$result }
    $sizeHex = $parts[1]
    $vaddrHex = $parts[2]
    $size = 0
    try { $size = [Convert]::ToInt32(($sizeHex -replace '^0x', ''), 16) } catch { $result.reason = 'size 解析失败'; return [pscustomobject]$result }
    if ($size -le 0) { $result.reason = '.text 为空'; return [pscustomobject]$result }
    $takeSize = [Math]::Min($size, $MaxTextBytes)
    $result.textBytes = $takeSize

    # 2) 反汇编
    $r2 = Invoke-Rz -RzPath $RzPath -CmdArgs @('-q', '-A', '-c', ('pD ' + $takeSize + ' @ ' + $vaddrHex), $SysPath) -TimeoutSec $TimeoutSec
    if ($r2.timedOut) { $result.reason = '反汇编超时'; return [pscustomobject]$result }
    $asm = @((Get-AnsiClean $r2.out) -split "`r?`n")
    $result.asmLines = @($asm).Count
    if (@($asm).Count -lt 10) { $result.reason = '反汇编结果过少'; return [pscustomobject]$result }

    # 3) 找 jmp reg（锚点），往回找完整模式链
    $jmpIdx = @()
    for ($i = 0; $i -lt $asm.Count; $i++) {
        if ($asm[$i] -match '\bjmp\s+(rax|rcx|rdx|rbx|rsi|rdi|r8|r9|r10|r11)\b') { $jmpIdx += $i }
    }
    if (@($jmpIdx).Count -eq 0) { $result.reason = '没有间接跳转'; return [pscustomobject]$result }

    foreach ($ji in $jmpIdx) {
        # 往回最多 20 行找 add/sub + cmp
        $from = [Math]::Max(0, $ji - 20)
        $baseVal = $null
        $countVal = $null
        $hasLea = $false
        $hasMov = $false
        for ($k = $ji - 1; $k -ge $from; $k--) {
            $ln = $asm[$k]
            if ($ln -match '\b(add|sub)\s+(eax|ecx|edx)\s*,\s*(0x[0-9a-fA-F]+)') {
                $op = $matches[1]
                $imm = [Convert]::ToUInt64(($matches[3] -replace '^0x', ''), 16)
                if ($op -eq 'sub') {
                    $baseVal = $imm
                } else {
                    # add 的立即数是 base 的补码（32 位）
                    $baseVal = ([uint64]0x100000000 - $imm) -band 0xFFFFFFFF
                }
            }
            elseif ($ln -match '\bcmp\s+(eax|ecx|edx)\s*,\s*(0x[0-9a-fA-F]+)') {
                if ($null -eq $countVal) {
                    $countVal = [Convert]::ToInt32(($matches[2] -replace '^0x', ''), 16) + 1
                }
            }
            elseif ($ln -match '\blea\s+r\d+,\s*\[') { $hasLea = $true }
            elseif ($ln -match '\bmovsxd\b|\bmovzx\b') { $hasMov = $true }
        }
        if ($null -ne $baseVal -and $null -ne $countVal -and $hasLea -and $hasMov) {
            $result.hasJumpTable = $true
            $result.base = ('0x{0:X}' -f $baseVal)
            $result.count = $countVal
            $result.ioctlRange = ('0x{0:X}..0x{1:X}' -f $baseVal, ($baseVal + $countVal - 1))
            $result.pattern = 'add/sub+cmp+ja+lea+movsxd/jmp'
            $result.addr = (($asm[$ji] -replace '\s+', ' ').Trim())
            return [pscustomobject]$result
        }
    }
    $result.reason = ('有 ' + @($jmpIdx).Count + ' 个间接跳转，但没一个配套完整模式链')
    return [pscustomobject]$result
}

# ---------------- 主流程 ----------------
$rzPath = Find-Rizin
if ($rzPath -eq '') {
    Write-Host '[SKIP] 本机没有 rizin，无法验证'
    exit 0
}
Write-Host ('rizin: ' + $rzPath)
$ver = (Invoke-Rz -RzPath $rzPath -CmdArgs @('-v') -TimeoutSec 15).out.Trim()
Write-Host ('版本 : ' + ($ver -split "`r?`n")[0])

# 样本：rtcore64 + 若干系统驱动（挑大小差异大的）
$samples = New-Object System.Collections.ArrayList
$rtc = Join-Path $root 'var\samples\rtcore64-01aa278b.sys'
if (Test-Path -LiteralPath $rtc) { $null = $samples.Add([pscustomobject]@{ path = $rtc; tag = 'rtcore64(漏洞)' }) }
if (-not [string]::IsNullOrWhiteSpace($PathFile) -and (Test-Path -LiteralPath $PathFile)) {
    # 从文件读路径（先筛「有设备名候选」的驱动，见 docs/DESIGN-RIZIN.md §7）
    $list = @(Get-Content -LiteralPath $PathFile -Encoding UTF8 | Where-Object { $_.Trim() -ne '' -and (Test-Path -LiteralPath $_.Trim()) })
    $take = [Math]::Max(0, $MaxDrivers - @($samples).Count)
    foreach ($p in @($list | Select-Object -First $take)) {
        $null = $samples.Add([pscustomobject]@{ path = $p.Trim(); tag = (Split-Path $p.Trim() -Leaf) })
    }
} else {
    $sysDir = Join-Path $env:SystemRoot 'System32\drivers'
    $pick = @(Get-ChildItem $sysDir -Filter '*.sys' -ErrorAction SilentlyContinue |
            Where-Object { $_.Length -gt 20480 -and $_.Length -lt 1500000 } |
            Sort-Object Length |
            Select-Object -First ($MaxDrivers - @($samples).Count))
    foreach ($f in $pick) { $null = $samples.Add([pscustomobject]@{ path = $f.FullName; tag = $f.Name }) }
}

Write-Host ''
Write-Host ('=== 验证 ' + @($samples).Count + ' 个驱动（每个最多反汇编 ' + $MaxTextKB + 'KB） ===')
$hit = 0
$miss = 0
$rows = New-Object System.Collections.ArrayList
foreach ($s in $samples) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = $null
    try {
        $r = Get-JumpTableDispatch -RzPath $rzPath -SysPath $s.path -MaxTextBytes ($MaxTextKB * 1024) -TimeoutSec $PerDriverTimeoutSec
    } catch {
        $r = [pscustomobject]@{ hasJumpTable = $false; reason = ('异常: ' + $_.Exception.Message); count = 0; base = ''; ioctlRange = ''; textBytes = 0; asmLines = 0 }
    }
    $sw.Stop()
    if ($r.hasJumpTable) { $hit++ } else { $miss++ }
    $null = $rows.Add([pscustomobject]@{
            file = (Split-Path $s.path -Leaf); tag = $s.tag
            hit = $r.hasJumpTable; base = $r.base; count = $r.count; range = $r.ioctlRange
            textKB = [Math]::Round($r.textBytes / 1KB, 1); lines = $r.asmLines
            ms = $sw.ElapsedMilliseconds; reason = $r.reason
        })
    $mark = if ($r.hasJumpTable) { '✓' } else { '·' }
    Write-Host ('  {0} {1,-26} text={2,7}KB lines={3,6} {4,6}ms  {5}' -f $mark, (Split-Path $s.path -Leaf), [Math]::Round($r.textBytes / 1KB, 1), $r.asmLines, $sw.ElapsedMilliseconds, $(if ($r.hasJumpTable) { $r.ioctlRange + ' (' + $r.count + ' 项)' } else { $r.reason }))
}

Write-Host ''
Write-Host ('=== 结果：命中 ' + $hit + ' / ' + @($samples).Count + '（' + [Math]::Round(100.0 * $hit / [Math]::Max(1, @($samples).Count), 1) + '%） ===')
$json = Join-Path $env:TEMP ('lct-jumptable-' + (Get-Date -Format 'HHmmss') + '.json')
[IO.File]::WriteAllText($json, (($rows | ConvertTo-Json -Depth 5)), (New-Object System.Text.UTF8Encoding($false)))
Write-Host ('明细已存: ' + $json)
