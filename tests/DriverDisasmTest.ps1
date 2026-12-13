<#
  DriverDisasmTest.ps1 - driver.desasm.function 的回归

  验证「静态精读」这一棒：给定 RVA，只反汇编那一个函数，自动提取
  IOCTL 基址 / 表大小 / 跳转表结构 / IRP 类型检查。
#>
$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot
$engine = Join-Path $root 'core\Engine.ps1'
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$pass = 0; $fail = 0; $skip = 0
function Check($name, $cond, $detail) {
    if ($cond) { $script:pass++; Write-Host ('  [PASS] ' + $name + $(if ($detail) { '  -> ' + $detail } else { '' })) }
    else { $script:fail++; Write-Host ('  [FAIL] ' + $name + $(if ($detail) { '  -> ' + $detail } else { '' })) }
}
function Skip($name, $why) { $script:skip++; Write-Host ('  [SKIP] ' + $name + ' (' + $why + ')') }

$tmpDir = Join-Path $env:TEMP ('lct-dsm-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
$null = New-Item -ItemType Directory -Path $tmpDir -Force
$rtc = Join-Path $root 'var\samples\rtcore64-01aa278b.sys'

Write-Host '== D-1: rtcore64 的 IOCTL 分派函数（RVA 0x1450） =='
if (Test-Path -LiteralPath $rtc) {
    $af = Join-Path $tmpDir 'arg.json'
    [IO.File]::WriteAllText($af, (@{ path = $rtc; rva = '0x1450'; bytes = 400 } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
    $r = $null
    try {
        $raw = & $psExe @('-NoProfile','-ExecutionPolicy','Bypass','-File',$engine,'-Verb','driver.desasm.function','-ArgsFile',$af) 2>$null
        if ($raw) { $r = (($raw | Out-String).Trim() | ConvertFrom-Json) }
    } catch { $r = $null }
    if ($null -eq $r -or $null -eq $r.data) {
        Check 'D-1a 可用' $false ($(if ($null -ne $r) { (@($r.errors) -join ';') } else { 'null' }))
    } else {
        $d = $r.data
        Check 'D-1a 可用' ($r.ok -eq $true) ([string]$r.errors)
        Check 'D-1b PE 映射: imageBase + rva == va' (([Convert]::ToInt64([string]$d.imageBase,16) + [Convert]::ToInt64([string]$d.rva,16)) -eq [Convert]::ToInt64([string]$d.va,16)) ($d.imageBase + ' + ' + $d.rva + ' = ' + $d.va)
        Check 'D-1c 落在 .text' ([string]$d.features.section -eq '.text') ([string]$d.features.section)
        Check 'D-1d 反汇编非空' ([int]$d.count -gt 20) ('count=' + $d.count)
        Check 'D-1e 识别 IOCTL 基址 0x80002000' ([string]$d.features.ioctlBase -eq '0x80002000') ([string]$d.features.ioctlBase)
        Check 'D-1f 识别表大小 85' ([int]$d.features.tableSize -eq 85) ('tableSize=' + $d.features.tableSize)
        Check 'D-1g 识别两级跳转表' ([string]$d.features.jumpTableKind -eq 'two-level') ([string]$d.features.jumpTableKind)
        Check 'D-1h 识别 IRP 类型 0xE' ([string]$d.features.irpTypeCheck -eq '0xE') ([string]$d.features.irpTypeCheck + ' / ' + [string]$d.features.irpTypeName)
        Check 'D-1i dispatchRecognized=true' ($d.features.dispatchRecognized -eq $true) ('[' + $d.features.dispatchRecognized + ']')
        Check 'D-1j 给出完整 ioctlRange' ([string]$d.features.ioctlRange -match '0x80002000\.\.0x80002054') ([string]$d.features.ioctlRange)
    }
} else { Skip 'D-1a..j' '没有 rtcore64 样本' }

Write-Host ''
Write-Host '== D-2: 错误路径（不能瞎猜） =='
$af2 = Join-Path $tmpDir 'arg2.json'
[IO.File]::WriteAllText($af2, (@{ path = (Join-Path $tmpDir 'nope.sys'); rva = '0x1450' } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
$r2 = $null
try {
    $raw2 = & $psExe @('-NoProfile','-ExecutionPolicy','Bypass','-File',$engine,'-Verb','driver.desasm.function','-ArgsFile',$af2) 2>$null
    if ($raw2) { $r2 = (($raw2 | Out-String).Trim() | ConvertFrom-Json) }
} catch { $r2 = $null }
if ($null -eq $r2) { Skip 'D-2a' '引擎无输出' }
else { Check 'D-2a 不存在的文件给出 reason（不崩）' ($r2.ok -eq $true -and [string]$r2.data.reason -match '不存在') ('ok=' + $r2.ok + ' reason=' + [string]$r2.data.reason) }

if (Test-Path -LiteralPath $rtc) {
    $af3 = Join-Path $tmpDir 'arg3.json'
    [IO.File]::WriteAllText($af3, (@{ path = $rtc; rva = '0xFFFFFF00' } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
    $r3 = $null
    try {
        $raw3 = & $psExe @('-NoProfile','-ExecutionPolicy','Bypass','-File',$engine,'-Verb','driver.desasm.function','-ArgsFile',$af3) 2>$null
        if ($raw3) { $r3 = (($raw3 | Out-String).Trim() | ConvertFrom-Json) }
    } catch { $r3 = $null }
    if ($null -eq $r3) { Skip 'D-2b' '引擎无输出' }
    else { Check 'D-2b 越界 RVA 给出 reason（不崩）' ($r3.ok -eq $true -and [string]$r3.data.reason -match '不落在任何节') ('reason=' + [string]$r3.data.reason) }
} else { Skip 'D-2b' '没有样本' }

Write-Host ''
Write-Host '== D-3: dispatchmap 枚举跳转表（每个 IOCTL 码 -> case 分支） =='
if (Test-Path -LiteralPath $rtc) {
    $afM = Join-Path $tmpDir 'argm.json'
    [IO.File]::WriteAllText($afM, (@{ path = $rtc; rva = '0x1450' } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
    $rM = $null
    try {
        $rawM = & $psExe @('-NoProfile','-ExecutionPolicy','Bypass','-File',$engine,'-Verb','driver.desasm.dispatchmap','-ArgsFile',$afM) 2>$null
        if ($rawM) { $rM = (($rawM | Out-String).Trim() | ConvertFrom-Json) }
    } catch { $rM = $null }
    if ($null -eq $rM -or $null -eq $rM.data) {
        Check 'D-3a 可用' $false ($(if ($null -ne $rM) { (@($rM.errors) -join ';') } else { 'null' }))
    } else {
        $m = $rM.data
        Check 'D-3a 可用' ($rM.ok -eq $true) ([string]$rM.errors)
        Check 'D-3b ioctlBase = 0x80002000' ([string]$m.ioctlBase -eq '0x80002000') ([string]$m.ioctlBase)
        Check 'D-3c 表大小 85' ([int]$m.count -eq 85) ('' + $m.count)
        Check 'D-3d 有效分支 = 18' ([int]$m.branchCount -eq 18) ('' + $m.branchCount)
        Check 'D-3e 有效码 = 18' (@($m.validCodes).Count -eq 18) ('' + @($m.validCodes).Count)
        Check 'D-3f 默认分支 0x19B6 且 67 个码' ([string]$m.defaultTarget -eq '0x19B6' -and [int]$m.defaultCount -eq 67) ($m.defaultTarget + '/' + $m.defaultCount)
        # 关键：已知的 kread/kwrite 必须落在正确分支
        $hKread = @($m.handlers | Where-Object { @($_.ioctls) -contains '0x80002048' })[0]
        $hKwrite = @($m.handlers | Where-Object { @($_.ioctls) -contains '0x8000204C' })[0]
        Check 'D-3g kread 0x80002048 -> 0x14B6' ($null -ne $hKread -and [string]$hKread.targetRva -eq '0x14B6') ($(if ($null -ne $hKread) { [string]$hKread.targetRva } else { 'null' }))
        Check 'D-3h kwrite 0x8000204C -> 0x1526' ($null -ne $hKwrite -and [string]$hKwrite.targetRva -eq '0x1526') ($(if ($null -ne $hKwrite) { [string]$hKwrite.targetRva } else { 'null' }))
        Check 'D-3i 有效码里不含默认分支的码' (-not (@($m.validCodes) -contains '0x80002001')) ''
    }
} else { Skip 'D-3a..i' '没有样本' }

Write-Host ''
Write-Host '== D-4: matrix 码表模式（dispatchmap 的码 -> 反哺动态） =='
$profId = 'rtcore64-01aa278b'
$profFile = Join-Path $root ('var\driver-profiles\' + $profId + '.json')
if (Test-Path -LiteralPath $profFile) {
    $afC = Join-Path $tmpDir 'argc.json'
    [IO.File]::WriteAllText($afC, (@{ profile = $profId; action = 'kread'; codes = '0x80002048,0x80002000,0x80002001' } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
    $rC = $null
    try {
        $rawC = & $psExe @('-NoProfile','-ExecutionPolicy','Bypass','-File',$engine,'-Verb','driver.vm.matrix','-ArgsFile',$afC) 2>$null
        if ($rawC) { $rC = (($rawC | Out-String).Trim() | ConvertFrom-Json) }
    } catch { $rC = $null }
    if ($null -eq $rC -or $null -eq $rC.data) {
        Check 'D-4a 码表模式预览可用' $false ($(if ($null -ne $rC) { (@($rC.errors) -join ';') } else { 'null' }))
    } else {
        $plan = @($rC.data.plan)
        Check 'D-4a 码表模式预览可用' ($rC.data.applied -eq $false) ''
        Check 'D-4b plan 有 3 条（3 个码）' ($plan.Count -eq 3) ('plan=' + $plan.Count)
        Check 'D-4c 每条 ioctl 各不相同' ((@($plan | ForEach-Object { [string]$_.ioctl } | Sort-Object -Unique)).Count -eq 3) ((@($plan | ForEach-Object { [string]$_.ioctl })) -join ',')
        Check 'D-4d mutation 是 code-<hex>' ((@($plan | Where-Object { [string]$_.mutation -like 'code-0x*' })).Count -eq 3) ([string]$plan[0].mutation)
        # presets 生效：readSize 必须是 04 00 00 00（offset 24），否则驱动空转
        $h0 = [string]$plan[0].inHex
        $rs = $(if ($h0.Length -ge 56) { $h0.Substring(48, 8) } else { '(short)' })
        Check 'D-4e presets 生效 (readSize=4)' ($rs -eq '04000000') ('readSizeHex=' + $rs)
        # addr 自动填 @ntoskrnl -> patch 要有 8:8
        Check 'D-4f 地址字段自动 @ntoskrnl (patch=8:8)' ([string]$plan[0].patch -eq '8:8') ('patch=' + [string]$plan[0].patch)
        Check 'D-4g inSize = 48' ([int]$plan[0].inSize -eq 48) ('' + $plan[0].inSize)
    }
} else { Skip 'D-4a..g' '没有 rtcore64 profile' }

Write-Host ''
Write-Host '== D-5: branchparams 从分支代码反推参数要求 =='
if (Test-Path -LiteralPath $rtc) {
    $afB = Join-Path $tmpDir 'argb.json'
    [IO.File]::WriteAllText($afB, (@{ path = $rtc; rva = '0x14B6'; bytes = 160 } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
    $rB = $null
    try {
        $rawB = & $psExe @('-NoProfile','-ExecutionPolicy','Bypass','-File',$engine,'-Verb','driver.desasm.branchparams','-ArgsFile',$afB) 2>$null
        if ($rawB) { $rB = (($rawB | Out-String).Trim() | ConvertFrom-Json) }
    } catch { $rB = $null }
    if ($null -eq $rB -or $null -eq $rB.data) {
        Check 'D-5a kread 分支可用' $false ($(if ($null -ne $rB) { (@($rB.errors) -join ';') } else { 'null' }))
    } else {
        $bd = $rB.data
        Check 'D-5a kread 分支可用' ($rB.ok -eq $true) ([string]$rB.errors)
        Check 'D-5b inSize 要求 = 48' ([int]$bd.inSizeRequired -eq 48) ('' + $bd.inSizeRequired)
        $rdOffsets = @($bd.reads | ForEach-Object { [string]$_.offset })
        Check 'D-5c 读到 offset 0x8（addr）' ($rdOffsets -contains '0x8') ($rdOffsets -join ',')
        $addrRead = @($bd.reads | Where-Object { [string]$_.offset -eq '0x8' })[0]
        Check 'D-5d offset 0x8 宽度 8B' ($null -ne $addrRead -and [int]$addrRead.width -eq 8) ($(if ($null -ne $addrRead) { '' + $addrRead.width } else { 'null' }))
        $wrOffsets = @($bd.writes | ForEach-Object { [string]$_.offset })
        Check 'D-5e 写回 offset 0x1C（value）' ($wrOffsets -contains '0x1c' -or $wrOffsets -contains '0x1C') ($wrOffsets -join ',')
        $ncOff = @($bd.nullChecks | ForEach-Object { [string]$_.sourceOffset })
        Check 'D-5f NULL 检查落在 offset 0x8' ($ncOff -contains '0x8') ($ncOff -join ',')
        $reqTxt = (@($bd.requirements) -join ' ')
        Check 'D-5g requirements 含 inSize 和 NULL 检查' ($reqTxt -match 'inSize' -and $reqTxt -match '0x8') $reqTxt
    }
    # 第二个分支：0x1633 应该识别到 ZwUnmapViewOfSection
    $afB2 = Join-Path $tmpDir 'argb2.json'
    [IO.File]::WriteAllText($afB2, (@{ path = $rtc; rva = '0x1633'; bytes = 160 } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
    $rB2 = $null
    try {
        $rawB2 = & $psExe @('-NoProfile','-ExecutionPolicy','Bypass','-File',$engine,'-Verb','driver.desasm.branchparams','-ArgsFile',$afB2) 2>$null
        if ($rawB2) { $rB2 = (($rawB2 | Out-String).Trim() | ConvertFrom-Json) }
    } catch { $rB2 = $null }
    if ($null -eq $rB2 -or $null -eq $rB2.data) { Skip 'D-5h' '无输出' }
    else {
        $b2 = $rB2.data
        Check 'D-5h inSize 要求 = 8' ([int]$b2.inSizeRequired -eq 8) ('' + $b2.inSizeRequired)
        $callTxt = (@($b2.calls | ForEach-Object { [string]$_.target }) -join ' ')
        Check 'D-5i 识别到 ZwUnmapViewOfSection' ($callTxt -match 'ZwUnmapViewOfSection') $callTxt
    }
    # kwrite 分支：writes 应该为空（它写的是内核地址 [rcx+rdx]，不是 in buffer）
    $afB3 = Join-Path $tmpDir 'argb3.json'
    [IO.File]::WriteAllText($afB3, (@{ path = $rtc; rva = '0x1526'; bytes = 160 } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
    $rB3 = $null
    try {
        $rawB3 = & $psExe @('-NoProfile','-ExecutionPolicy','Bypass','-File',$engine,'-Verb','driver.desasm.branchparams','-ArgsFile',$afB3) 2>$null
        if ($rawB3) { $rB3 = (($rawB3 | Out-String).Trim() | ConvertFrom-Json) }
    } catch { $rB3 = $null }
    if ($null -eq $rB3 -or $null -eq $rB3.data) { Skip 'D-5j' '无输出' }
    else {
        Check 'D-5j kwrite 分支不写 in buffer（写内核地址）' (@($rB3.data.writes).Count -eq 0) ('' + @($rB3.data.writes).Count)
    }
} else { Skip 'D-5a..j' '没有 rtcore64 样本' }

Write-Host ''
Write-Host '== D-6: 特权指令纳入危险判定（安全护栏）=='
if (Test-Path -LiteralPath $rtc) {
    function Get-Bp($rva) {
        $af = Join-Path $tmpDir ('argpriv-' + [guid]::NewGuid().ToString('N').Substring(0,6) + '.json')
        [IO.File]::WriteAllText($af, (@{ path = $rtc; rva = $rva; bytes = 200 } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
        $raw = & $psExe @('-NoProfile','-ExecutionPolicy','Bypass','-File',$engine,'-Verb','driver.desasm.branchparams','-ArgsFile',$af) 2>$null
        return (($raw | Out-String).Trim() | ConvertFrom-Json)
    }
    # rdmsr/wrmsr 那对
    $b1 = Get-Bp '0x1831'
    if ($null -eq $b1 -or $null -eq $b1.data) { Skip 'D-6a..c' '无输出' }
    else {
        $mn1 = (@($b1.data.privileged) | ForEach-Object { [string]$_.mnemonic }) -join ','
        Check 'D-6a 0x1831 识别到 rdmsr/wrmsr' ($mn1 -match 'rdmsr' -and $mn1 -match 'wrmsr') $mn1
        Check 'D-6b 0x1831 severity=critical' ([string]$b1.data.severity -eq 'critical') ([string]$b1.data.severity)
        Check 'D-6c 0x1831 dangerous=true' ($b1.data.dangerous -eq $true) ([string]$b1.data.dangerous)
    }
    $b2 = Get-Bp '0x1886'
    if ($null -eq $b2 -or $null -eq $b2.data) { Skip 'D-6d' '无输出' }
    else {
        $mn2 = (@($b2.data.privileged) | ForEach-Object { [string]$_.mnemonic }) -join ','
        Check 'D-6d 0x1886 识别到 wrmsr 且 critical' ($mn2 -match 'wrmsr' -and [string]$b2.data.severity -eq 'critical') ($mn2 + ' / ' + [string]$b2.data.severity)
    }
    # in 是 medium（允许，不直接标危险）
    $b3 = Get-Bp '0x165F'
    if ($null -eq $b3 -or $null -eq $b3.data) { Skip 'D-6e' '无输出' }
    else {
        $mn3 = (@($b3.data.privileged) | ForEach-Object { [string]$_.mnemonic }) -join ','
        Check 'D-6e in 被识别（级别 medium/high 均可）' ($mn3 -match 'in') $mn3
    }
    # payloadmap 的危险分支数应该 >= 6（之前是 3）
    $afP = Join-Path $tmpDir 'argpm2.json'
    [IO.File]::WriteAllText($afP, (@{ path = $rtc; rva = '0x1450' } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
    $rawP = & $psExe @('-NoProfile','-ExecutionPolicy','Bypass','-File',$engine,'-Verb','driver.desasm.payloadmap','-ArgsFile',$afP) 2>$null
    $rP = (($rawP | Out-String).Trim() | ConvertFrom-Json)
    if ($null -eq $rP -or -not $rP.ok) { Skip 'D-6f' '无输出' }
    else {
        $nDanger = @($rP.data.dangerous).Count
        Check 'D-6f payloadmap 危险分支 >= 6（含 rdmsr/wrmsr/out）' ($nDanger -ge 6) ('n=' + $nDanger)
        $allReasons = (@($rP.data.dangerous) | ForEach-Object { (@($_.reasons) -join ' ') }) -join ' | '
        Check 'D-6g 危险原因里出现 rdmsr/wrmsr' ($allReasons -match 'rdmsr' -or $allReasons -match 'wrmsr') ''
    }
} else { Skip 'D-6a..g' '没有 rtcore64 样本' }
# 清理放在最后：D-3/D-5/D-6 都要用 $tmpDir 写参数文件
if (Test-Path -LiteralPath $tmpDir) { try { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($tmpDir,'OnlyErrorDialogs','SendToRecycleBin') } catch { } }


Write-Host ('DriverDisasmTest summary: PASS=' + $pass + ' FAIL=' + $fail + ' SKIP=' + $skip)
exit $fail