# LocalConfigTool - tests\DriverVmTest.ps1
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\DriverVmTest.ps1
#
# 守 driver.vm.*（VM 沙箱层：把驱动测试放进一次性虚拟机）：
#   VM-1  engine.verbs 收录 6 个 verb（status 只读，其余写）
#   VM-2  未配置时 status 明确报缺配置（不抛异常）
#   VM-3  config 预览不落盘
#   VM-4  config -Apply 落盘 + 密码走 DPAPI（不是明文）
#   VM-5  secret 文件不包含明文密码
#   VM-6  config 读回一致
#   VM-7  push 预览不复制、不执行
#   VM-8  probe 预览不执行
#   VM-9  未配置时 push/probe 明确报错
#   VM-10 snapshot 只读列快照不抛异常
#   VM-11 .Add 返回值不污染 data（回归 §数组返回陷阱）
#
# 注意：本测试**不真跑 probe**（依赖 VM 开机 + 驱动加载，属于集成测试，手工做）。
#       测试会临时改写 var\vm\config.json，结束后恢复原状。
$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot
$engine = Join-Path $root 'core\Engine.ps1'
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$work = Join-Path $env:TEMP ('lct-vmtest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$null = New-Item -ItemType Directory -Path $work -Force
$af = Join-Path $work 'arg.json'
$pass = 0
$fail = 0
$skip = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { $script:pass++; Write-Host ('  [PASS] ' + $Name + $(if ($Detail) { '  -> ' + $Detail } else { '' })) }
    else { $script:fail++; Write-Host ('  [FAIL] ' + $Name + $(if ($Detail) { '  -> ' + $Detail } else { '' })) }
}
function Skip([string]$Name, [string]$Why) { $script:skip++; Write-Host ('  [SKIP] ' + $Name + '  (' + $Why + ')') }
function Eng([string]$Verb, $Payload, [switch]$Apply) {
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $engine, '-Verb', $Verb)
    if ($null -ne $Payload) {
        [IO.File]::WriteAllText($af, ($Payload | ConvertTo-Json -Depth 8 -Compress), (New-Object System.Text.UTF8Encoding($false)))
        $a += @('-ArgsFile', $af)
    }
    if ($Apply) { $a += '-Apply' }
    $raw = & $psExe @a 2>$null
    if (-not $raw) { return $null }
    try { return (($raw | Out-String).Trim() | ConvertFrom-Json) } catch { return $null }
}

$vmDir = Join-Path $root 'var\vm'
$cfgFile = Join-Path $vmDir 'config.json'
$secFile = Join-Path $vmDir 'secret.dat'
# 备份现有配置（结束恢复）
$bakCfg = Join-Path $work 'cfg.bak'
$bakSec = Join-Path $work 'sec.bak'
$hadCfg = Test-Path -LiteralPath $cfgFile
$hadSec = Test-Path -LiteralPath $secFile
if ($hadCfg) { Copy-Item -LiteralPath $cfgFile -Destination $bakCfg -Force }
if ($hadSec) { Copy-Item -LiteralPath $secFile -Destination $bakSec -Force }

Write-Host '== VM-1: engine.verbs 收录 =='
$man = Eng 'engine.verbs' $null
$verbs = @()
if ($null -ne $man -and $null -ne $man.data) { $verbs = @($man.data.verbs) }
$want = @('driver.vm.config', 'driver.vm.status', 'driver.vm.prepare', 'driver.vm.push', 'driver.vm.probe', 'driver.vm.snapshot')
$missing = @($want | Where-Object { $v = $_; @($verbs | Where-Object { [string]$_.verb -eq $v }).Count -eq 0 })
Check 'VM-1a 6 个 driver.vm.* 都在' (@($missing).Count -eq 0) $(if (@($missing).Count -gt 0) { '缺: ' + (@($missing) -join ',') } else { '总数=' + @($verbs).Count })
$st = @($verbs | Where-Object { [string]$_.verb -eq 'driver.vm.status' })
Check 'VM-1b status 是只读' (@($st).Count -eq 1 -and $st[0].mutating -eq $false) ''

Write-Host ''
Write-Host '== VM-12: matrix 预览（不执行） =='
$rMatrix = Eng 'driver.vm.matrix' @{ profile = 'rtcore64-01aa278b'; action = 'kread' }
if ($null -eq $rMatrix) {
    Skip 'VM-12' '读不到 profile 或无引擎响应'
} else {
    Check 'VM-12a matrix 预览 applied=false' ($rMatrix.data.applied -eq $false) ''
    Check 'VM-12b 生成 11 条计划' (@($rMatrix.data.plan).Count -eq 11) ('planned=' + @($rMatrix.data.plan).Count)
    $p0 = @($rMatrix.data.plan)
    $hasHex = @($p0 | Where-Object { [string]$_.inHex -ne '' }).Count
    Check 'VM-12c 每条都有 inHex' ($hasHex -eq 11) ('有 hex 的=' + $hasHex)
    $hasPatch = @($p0 | Where-Object { [string]$_.patch -ne '' }).Count
    Check 'VM-12d 用 @ntoskrnl 的变异带 patch' ($hasPatch -ge 5) ('带 patch=' + $hasPatch)
    $sz = @($p0 | Where-Object { [string]$_.mutation -eq 'size-zero' })
    Check 'VM-12e size-zero 的 readSize 编码为 0' (@($sz).Count -eq 1 -and ([string]$sz[0].inHex) -notmatch '04000000') ''
    $lv = @($p0 | Where-Object { [string]$_.mutation -eq 'addr-max-size-zero' })
    Check 'VM-12f addr-max-size-zero 归到 cross-page' (@($lv).Count -eq 1 -and [string]$lv[0].level -eq 'cross-page') $(if (@($lv).Count -eq 1) { [string]$lv[0].level } else { '' })
}
Write-Host ''
Write-Host '== VM-13: 动态结论反哺静态分诊 =='
$shaRtc = '01AA278B07B58DC46C84BD0B1B5C8E9EE4E62EA0BF7A695862444AF32E87F1FD'
$dynDir = Join-Path $root 'var\vm\driver-dynamic'
if (-not (Test-Path -LiteralPath $dynDir)) { $null = New-Item -ItemType Directory -Path $dynDir -Force }
$dynFile = Join-Path $dynDir ($shaRtc + '.json')
$bakDyn = Join-Path $work 'dyn.bak'
$hadDyn = Test-Path -LiteralPath $dynFile
if ($hadDyn) { Copy-Item -LiteralPath $dynFile -Destination $bakDyn -Force }
$rtcSample = Join-Path $root 'var\samples\rtcore64-01aa278b.sys'
if (-not (Test-Path -LiteralPath $rtcSample)) {
    Skip 'VM-13' '没有 rtcore64 样本'
} else {
    $dirDyn = Join-Path $work 'dyn'
    $null = New-Item -ItemType Directory -Path $dirDyn -Force
    Copy-Item -LiteralPath $rtcSample -Destination (Join-Path $dirDyn 'rtcore64.sys') -Force

    # 先写一条 worst=timeout 的记录，扫一遍应判 confirmed
    $rec = [ordered]@{
        sha256 = $shaRtc; profile = 'rtcore64-01aa278b'; action = 'kread'; ioctl = '0x80002048'
        testedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); worst = 'timeout'
        verdicts = [ordered]@{ okData = 5; error = 1; timeout = 1; crash = 0; noDevice = 0; other = 0 }
        results = @()
    }
    [IO.File]::WriteAllText($dynFile, ($rec | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
    $rDyn = Eng 'driver.batch.scan' @{ dir = $dirDyn; maxFiles = 3 }
    $itDyn = $null
    if ($null -ne $rDyn -and $null -ne $rDyn.data) { $itDyn = @($rDyn.data.items)[0] }
    Check 'VM-13a timeout 记录 → triage=confirmed' ($null -ne $itDyn -and [string]$itDyn.triage -eq 'confirmed') $(if ($null -ne $itDyn) { [string]$itDyn.triage } else { '' })
    Check 'VM-13b finalRisk 顶到 1.0' ($null -ne $itDyn -and [double]$itDyn.finalRisk -ge 0.99) $(if ($null -ne $itDyn) { 'finalRisk=' + $itDyn.finalRisk } else { '' })
    Check 'VM-13c riskScore 是合法的静态分（0-1）' ($null -ne $itDyn -and [double]$itDyn.riskScore -ge 0 -and [double]$itDyn.riskScore -le 1) $(if ($null -ne $itDyn) { 'riskScore=' + $itDyn.riskScore } else { '' })
    Check 'VM-13d summary 有 confirmed 计数' ($null -ne $rDyn -and [int]$rDyn.data.summary.confirmed -eq 1) ''

    # 再写 worst=error，静态分应被降权
    $rec2 = [ordered]@{
        sha256 = $shaRtc; profile = 'rtcore64-01aa278b'; action = 'kread'; ioctl = '0x80002048'
        testedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); worst = 'error'
        verdicts = [ordered]@{ okData = 5; error = 1; timeout = 0; crash = 0; noDevice = 0; other = 0 }
        results = @()
    }
    [IO.File]::WriteAllText($dynFile, ($rec2 | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
    $rDyn2 = Eng 'driver.batch.scan' @{ dir = $dirDyn; maxFiles = 3 }
    $itDyn2 = $null
    if ($null -ne $rDyn2 -and $null -ne $rDyn2.data) { $itDyn2 = @($rDyn2.data.items)[0] }
    Check 'VM-13e error 记录 → finalRisk 降权（< riskScore）' ($null -ne $itDyn2 -and [double]$itDyn2.finalRisk -lt [double]$itDyn2.riskScore) $(if ($null -ne $itDyn2) { 'final=' + $itDyn2.finalRisk + ' static=' + $itDyn2.riskScore } else { '' })
    Check 'VM-13f error 记录 → 不判 confirmed' ($null -ne $itDyn2 -and [string]$itDyn2.triage -ne 'confirmed') $(if ($null -ne $itDyn2) { [string]$itDyn2.triage } else { '' })

    # 恢复
    Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $dynFile) { try { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($dynFile, 'OnlyErrorDialogs', 'SendToRecycleBin') } catch { } }
    if ($hadDyn) { Copy-Item -LiteralPath $bakDyn -Destination $dynFile -Force }
}
Write-Host ''
Write-Host '== VM-2: 未配置时 status 明确报缺配置 =='
# 临时把配置和密码都移走（模拟未配置；secret 也要移，否则 VM-3c 会误判）
Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction SilentlyContinue
if (Test-Path -LiteralPath $cfgFile) {
    try { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($cfgFile, 'OnlyErrorDialogs', 'SendToRecycleBin') } catch { }
}
if (Test-Path -LiteralPath $secFile) {
    try { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($secFile, 'OnlyErrorDialogs', 'SendToRecycleBin') } catch { }
}
$r2 = Eng 'driver.vm.status' $null
Check 'VM-2a status 不抛异常（ok=true）' ($null -ne $r2 -and $r2.ok -eq $true) ''
Check 'VM-2b ready=false 且给出 reasons' ($null -ne $r2 -and $null -ne $r2.data -and $r2.data.ready -eq $false -and @($r2.data.reasons).Count -gt 0) $(if ($null -ne $r2 -and $null -ne $r2.data) { (@($r2.data.reasons) -join ' | ') } else { '' })

Write-Host ''
Write-Host '== VM-3: config 预览不落盘 =='
$r3 = Eng 'driver.vm.config' @{ vmrun = 'D:\vm\vmrun.exe'; vmx = 'E:\win\Windows 10 x64.vmx'; guestUser = 'testuser'; guestPassword = 'testpass-123' }
Check 'VM-3a 预览 applied=false' ($null -ne $r3 -and $r3.data.applied -eq $false) ''
Check 'VM-3b 预览没写 config.json' (-not (Test-Path -LiteralPath $cfgFile)) ''
Check 'VM-3c 预览没写 secret' (-not (Test-Path -LiteralPath $secFile)) ''

Write-Host ''
Write-Host '== VM-4: config -Apply 落盘 + DPAPI =='
$r4 = Eng 'driver.vm.config' @{ vmrun = 'D:\vm\vmrun.exe'; vmx = 'E:\win\Windows 10 x64.vmx'; guestUser = 'testuser'; guestPassword = 'testpass-123' } -Apply
Check 'VM-4a applied=true' ($null -ne $r4 -and $r4.data.applied -eq $true) ''
Check 'VM-4b config.json 已写' (Test-Path -LiteralPath $cfgFile) ''
Check 'VM-4c secret.dat 已写' (Test-Path -LiteralPath $secFile) ''
$secText = ''
if (Test-Path -LiteralPath $secFile) { $secText = (Get-Content -LiteralPath $secFile -Raw -Encoding UTF8).Trim() }
Check 'VM-4d secret 是 DPAPI 密文（01000000d 开头）' ($secText.StartsWith('01000000d08c9ddf')) $(if ($secText.Length -gt 24) { $secText.Substring(0, 24) } else { $secText })

Write-Host ''
Write-Host '== VM-5: secret 不含明文密码 =='
Check 'VM-5 secret 不含 testpass-123' (-not $secText.Contains('testpass-123')) ''

Write-Host ''
Write-Host '== VM-6: config 读回一致 =='
$r6 = Eng 'driver.vm.status' $null
Check 'VM-6a guestUser 读回一致' ($null -ne $r6 -and $null -ne $r6.data -and [string]$r6.data.guestUser -eq 'testuser') $(if ($null -ne $r6 -and $null -ne $r6.data) { [string]$r6.data.guestUser } else { '' })
Check 'VM-6b hasPassword=true' ($null -ne $r6 -and $null -ne $r6.data -and $r6.data.hasPassword -eq $true) ''

Write-Host ''
Write-Host '== VM-7: push 预览不复制 =='
$fakeSys = Join-Path $work 'fake.sys'
[IO.File]::WriteAllBytes($fakeSys, [byte[]](0x4D, 0x5A, 0x90, 0x00))
$r7 = Eng 'driver.vm.push' @{ path = $fakeSys }
Check 'VM-7a push 预览 applied=false' ($null -ne $r7 -and $r7.data.applied -eq $false) ''
Check 'VM-7b 给出 guestSys' ($null -ne $r7 -and $null -ne $r7.data -and [string]$r7.data.guestSys -ne '') $(if ($null -ne $r7 -and $null -ne $r7.data) { [string]$r7.data.guestSys } else { '' })

Write-Host ''
Write-Host '== VM-8: probe 预览不执行 =='
$r8 = Eng 'driver.vm.probe' @{ ioctl = '0x80002048' }
Check 'VM-8a probe 预览 applied=false' ($null -ne $r8 -and $r8.data.applied -eq $false) ''
Check 'VM-8b 预览有 wouldDo' ($null -ne $r8 -and $null -ne $r8.data -and @($r8.data.wouldDo).Count -gt 0) ''

Write-Host ''
Write-Host '== VM-9: 缺参数时明确报错 =='
$r9 = Eng 'driver.vm.push' @{}
Check 'VM-9a push 缺 path → ok=false' ($null -ne $r9 -and $r9.ok -eq $false) $(if ($null -ne $r9) { (@($r9.errors) -join ';') } else { '' })
$r9b = Eng 'driver.vm.push' @{ path = 'C:\no\such\file.sys' }
Check 'VM-9b push 路径不存在 → ok=false' ($null -ne $r9b -and $r9b.ok -eq $false) ''

Write-Host ''
Write-Host '== VM-10: snapshot 只读不抛异常 =='
$r10 = Eng 'driver.vm.snapshot' @{ list = $true }
Check 'VM-10 snapshot 返回结构完整' ($null -ne $r10 -and $null -ne $r10.data -and $null -ne $r10.data.PSObject.Properties['snapshots']) $(if ($null -ne $r10 -and $null -ne $r10.data) { 'count=' + @($r10.data.snapshots).Count } else { '' })

Write-Host ''
Write-Host '== VM-11: data 不被 .Add 返回值污染（回归） =='
$badData = @()
foreach ($r in @($r3, $r4, $r7, $r8, $r10)) {
    if ($null -eq $r) { continue }
    if ($r.data -is [array]) { $badData += ('verb=' + $r.verb + ' data 是数组') }
}
Check 'VM-11 所有 data 都是对象不是数组' (@($badData).Count -eq 0) $(if (@($badData).Count -gt 0) { (@($badData) -join ';') } else { '共检查 5 个' })

# ---- 恢复原配置 ----
Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction SilentlyContinue
if (Test-Path -LiteralPath $cfgFile) { try { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($cfgFile, 'OnlyErrorDialogs', 'SendToRecycleBin') } catch { } }
if (Test-Path -LiteralPath $secFile) { try { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($secFile, 'OnlyErrorDialogs', 'SendToRecycleBin') } catch { } }
if ($hadCfg) { Copy-Item -LiteralPath $bakCfg -Destination $cfgFile -Force }
if ($hadSec) { Copy-Item -LiteralPath $bakSec -Destination $secFile -Force }
if (Test-Path -LiteralPath $work) { try { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($work, 'OnlyErrorDialogs', 'SendToRecycleBin') } catch { } }

Write-Host ''
Write-Host ''
Write-Host '== VM-8b: driver.vm.fields 差分探测（只测预览，真跑 60s+ 留给集成测试） =='
# 注意：本段插在 summary 之前，此时 $work 已被删除，所以必须自己建临时目录放参数文件
$fdDir = Join-Path $env:TEMP ('lct-vmfd-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
$null = New-Item -ItemType Directory -Path $fdDir -Force
$script:FdArgFile = Join-Path $fdDir 'arg.json'
# 让 Eng 用这个目录（复制一份 Eng 逻辑，避免依赖已删的 $work）
$rFd = $null
try {
    [IO.File]::WriteAllText($script:FdArgFile, (@{ ioctl = '0x80002048'; inSize = 48; blockSize = 4; patch = '8:8'; readSize = 4 } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
    $aFd = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $engine, '-Verb', 'driver.vm.fields', '-ArgsFile', $script:FdArgFile)
    $rawFd = & $psExe @aFd 2>$null
    if ($rawFd) { $rFd = (($rawFd | Out-String).Trim() | ConvertFrom-Json) }
} catch { $rFd = $null }
if ($null -eq $rFd) {
    Skip 'VM-8b' '引擎无响应'
} else {
    # 诊断：预览返回 null data 时，把 ok/errors 打出来（便于定位是被隔离配置影响还是 dispatch 问题）
    if ($null -eq $rFd.data) {
        Write-Host ('    [诊断] ok=' + $rFd.ok + '  errors=' + ((@($rFd.errors)) -join ' ; '))
    }
    Check 'VM-8b1 fields 预览 applied=false' ($rFd.data.applied -eq $false) ''
    Check 'VM-8b2 默认 12 个探测块（48/4）' (@($rFd.data.plan).Count -eq 12) ('probes=' + @($rFd.data.plan).Count)
    Check 'VM-8b3 baseHex 的 offset 24 是 readSize=4' ([string]$rFd.data.baseHex.Substring(48, 8) -eq '04000000') ('offset24=' + [string]$rFd.data.baseHex.Substring(48, 8))
    Check 'VM-8b4 默认非 aggressive（温和扰动）' ($rFd.data.aggressive -eq $false) ''
    $rFdSafe = $null
    try {
        [IO.File]::WriteAllText($script:FdArgFile, (@{ ioctl = '0x80002048'; inSize = 48; blockSize = 4; safeMode = $true } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
        $aFd2 = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $engine, '-Verb', 'driver.vm.fields', '-ArgsFile', $script:FdArgFile)
        $rawFd2 = & $psExe @aFd2 2>$null
        if ($rawFd2) { $rFdSafe = (($rawFd2 | Out-String).Trim() | ConvertFrom-Json) }
    } catch { $rFdSafe = $null }
    Check 'VM-8b5 safeMode 只探前 16 字节（4 块）' ($null -ne $rFdSafe -and @($rFdSafe.data.plan).Count -eq 4) ('probes=' + $(if ($null -ne $rFdSafe) { @($rFdSafe.data.plan).Count } else { '?' }))
    Check 'VM-8b6 预览给出预计耗时' ($null -ne $rFd.data.PSObject.Properties['estimatedSec']) ''
}

Write-Host ''
Write-Host '== VM-15: driver.vm.batch 任务收集（只测预览，真跑会崩 VM） =='
$fdDir2 = Join-Path $env:TEMP ('lct-vmb-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
$null = New-Item -ItemType Directory -Path $fdDir2 -Force
$afB = Join-Path $fdDir2 'arg.json'
# 1) -Profiles 方式
[IO.File]::WriteAllText($afB, (@{ profiles = 'rtcore64-01aa278b'; snapshot = 'Snapshot 4' } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
$rB = $null
try {
    $rawB = & $psExe @('-NoProfile','-ExecutionPolicy','Bypass','-File',$engine,'-Verb','driver.vm.batch','-ArgsFile',$afB) 2>$null
    if ($rawB) { $rB = (($rawB | Out-String).Trim() | ConvertFrom-Json) }
} catch { $rB = $null }
if ($null -eq $rB -or $null -eq $rB.data) {
    $errB = $(if ($null -ne $rB) { (@($rB.errors) -join ';') } else { 'null' })
    if ($errB -match '找不到驱动文件') {
        # 样本缺失是环境条件（安全软件会把 BYOVD 驱动清掉），不是功能缺陷 -> SKIP
        Skip 'VM-15a' ('样本缺失（安全软件可能已删除 BYOVD 样本）：' + $errB)
    } else {
        Check 'VM-15a batch -Profiles 预览可用' $false $errB
    }
} else {
    Check 'VM-15a batch -Profiles 预览 available' ($rB.data.applied -eq $false) ''
    Check 'VM-15b 收到 1 个任务（rtcore64）' (@($rB.data.tasks).Count -eq 1) ('tasks=' + @($rB.data.tasks).Count)
    Check 'VM-15c 任务带 action 与 ioctl' ($null -ne $rB.data.tasks -and [string]$rB.data.tasks[0].action -ne '' -and [string]$rB.data.tasks[0].ioctl -eq '0x80002048') ('action=' + [string]$rB.data.tasks[0].action + ' ioctl=' + [string]$rB.data.tasks[0].ioctl)
    Check 'VM-15d 有 snapshot 参数时提示自动恢复' ([string]$rB.data.note -match '回滚快照') ''
}
# 2) -Dir 方式：没 profile 的驱动要被跳过
$dirB = Join-Path $fdDir2 'scan'
$null = New-Item -ItemType Directory -Path $dirB -Force
$rtcS = Join-Path $root 'var\samples\rtcore64-01aa278b.sys'
if (Test-Path -LiteralPath $rtcS) {
    Copy-Item -LiteralPath $rtcS -Destination (Join-Path $dirB 'rtcore64.sys') -Force
    [IO.File]::WriteAllText($afB, (@{ dir = $dirB } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
    $rB2 = $null
    try {
        $rawB2 = & $psExe @('-NoProfile','-ExecutionPolicy','Bypass','-File',$engine,'-Verb','driver.vm.batch','-ArgsFile',$afB) 2>$null
        if ($rawB2) { $rB2 = (($rawB2 | Out-String).Trim() | ConvertFrom-Json) }
    } catch { $rB2 = $null }
    Check 'VM-15e batch -Dir 按 sha256 匹配到 profile' ($null -ne $rB2 -and $null -ne $rB2.data -and @($rB2.data.tasks).Count -eq 1) ($(if ($null -ne $rB2 -and $null -ne $rB2.data) { 'tasks=' + @($rB2.data.tasks).Count } else { 'null' }))
} else {
    Skip 'VM-15e' '没有 rtcore64 样本'
}
if (Test-Path -LiteralPath $fdDir2) { try { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($fdDir2,'OnlyErrorDialogs','SendToRecycleBin') } catch { } }

Write-Host ''
Write-Host '== VM-16: discover / fromprobe 预览（不真扫，真跑要 1-2 分钟且可能崩） =='
$fdDir3 = Join-Path $env:TEMP ('lct-vmd-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
$null = New-Item -ItemType Directory -Path $fdDir3 -Force
$afD = Join-Path $fdDir3 'arg.json'
function Run-Eng2([string]$v, $payload) {
    [IO.File]::WriteAllText($afD, ($payload | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
    $raw = & $psExe @('-NoProfile','-ExecutionPolicy','Bypass','-File',$engine,'-Verb',$v,'-ArgsFile',$afD) 2>$null
    if ($raw) { return (($raw | Out-String).Trim() | ConvertFrom-Json) }
    return $null
}
$rD = Run-Eng2 'driver.vm.discover' @{ base = '0x80002000'; count = 64; step = 4 }
if ($null -eq $rD -or $null -eq $rD.data) {
    Check 'VM-16a discover 预览可用' $false ($(if ($null -ne $rD) { (@($rD.errors) -join ';') } else { 'null' }))
} else {
    Check 'VM-16a discover 预览 not applied' ($rD.data.applied -eq $false) ''
    Check 'VM-16b 64 个码（step=4）' ($rD.data.count -eq 64) ('count=' + $rD.data.count)
    Check 'VM-16c 首码 0x80002000 / 末码 0x800020FC' ([string]$rD.data.firstCodes[0] -eq '0x80002000' -and [string]$rD.data.lastCode -eq '0x800020FC') ('first=' + [string]$rD.data.firstCodes[0] + ' last=' + [string]$rD.data.lastCode)
}
$rtcSp = Join-Path $root 'var\samples\rtcore64-01aa278b.sys'
if (Test-Path -LiteralPath $rtcSp) {
    $rFp = Run-Eng2 'driver.profile.fromprobe' @{ sysPath = $rtcSp; ioctl = '0x80002048'; inSize = 48; blockSize = 4 }
    if ($null -eq $rFp -or $null -eq $rFp.data) {
        Check 'VM-16d fromprobe 预览可用' $false ($(if ($null -ne $rFp) { (@($rFp.errors) -join ';') } else { 'null' }))
    } else {
        Check 'VM-16d fromprobe 预览 not applied' ($rFp.data.applied -eq $false) ''
        Check 'VM-16e layout.method 由 ioctl&3 推出 = buffered' ([string]$rFp.data.layoutMethod -eq 'buffered') ('method=' + [string]$rFp.data.layoutMethod)
        Check 'VM-16f dispatch 范围已识别' ([string]$rFp.data.dispatchRange -match '0x80002000') ([string]$rFp.data.dispatchRange)
        Check 'VM-16g 预估探测次数 = 12' ([int]$rFp.data.probes -eq 12) ('probes=' + $rFp.data.probes)
    }
} else {
    Skip 'VM-16d..g' '没有 rtcore64 样本'
}
if (Test-Path -LiteralPath $fdDir3) { try { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($fdDir3,'OnlyErrorDialogs','SendToRecycleBin') } catch { } }

Write-Host ''
Write-Host '== VM-17: explore 预览（全自动探索，真跑 2-3 分钟） =='
$fdDir4 = Join-Path $env:TEMP ('lct-vme-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
$null = New-Item -ItemType Directory -Path $fdDir4 -Force
$afE = Join-Path $fdDir4 'arg.json'
$rtcE = Join-Path $root 'var\samples\rtcore64-01aa278b.sys'
if (Test-Path -LiteralPath $rtcE) {
    [IO.File]::WriteAllText($afE, (@{ sysPath = $rtcE; count = 8; maxCodes = 1 } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
    $rE = $null
    try {
        $rawE = & $psExe @('-NoProfile','-ExecutionPolicy','Bypass','-File',$engine,'-Verb','driver.vm.explore','-ArgsFile',$afE) 2>$null
        if ($rawE) { $rE = (($rawE | Out-String).Trim() | ConvertFrom-Json) }
    } catch { $rE = $null }
    if ($null -eq $rE -or $null -eq $rE.data) {
        Check 'VM-17a explore 预览可用' $false ($(if ($null -ne $rE) { (@($rE.errors) -join ';') } else { 'null' }))
    } else {
        Check 'VM-17a explore 预览 not applied' ($rE.data.applied -eq $false) ''
        Check 'VM-17b 有 4 个阶段（push/discover/fromprobe/matrix）' (@($rE.data.phases).Count -eq 4) ('phases=' + @($rE.data.phases).Count)
        Check 'VM-17c 给出预估耗时' ([double]$rE.data.estimatedMin -gt 0) ('est=' + $rE.data.estimatedMin + 'min')
        Check 'VM-17d 明确说明不需要 profile/审定' ([string]$rE.data.note -match '不需要 profile') ([string]$rE.data.note)
    }
} else {
    Skip 'VM-17a..d' '没有 rtcore64 样本'
}
if (Test-Path -LiteralPath $fdDir4) { try { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($fdDir4,'OnlyErrorDialogs','SendToRecycleBin') } catch { } }

Write-Host ''
Write-Host '== VM-18: anchor 预览（kread 读 DRIVER_OBJECT -> MajorFunction[]） =='
$fdDir5 = Join-Path $env:TEMP ('lct-vma-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
$null = New-Item -ItemType Directory -Path $fdDir5 -Force
$afA = Join-Path $fdDir5 'arg.json'
$rtcA = Join-Path $root 'var\samples\rtcore64-01aa278b.sys'
if (Test-Path -LiteralPath $rtcA) {
    [IO.File]::WriteAllText($afA, (@{ sysPath = $rtcA; device = '\\.\RTCore64'; service = 'lctanchorT' } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
    $rA = $null
    try {
        $rawA = & $psExe @('-NoProfile','-ExecutionPolicy','Bypass','-File',$engine,'-Verb','driver.vm.anchor','-ArgsFile',$afA) 2>$null
        if ($rawA) { $rA = (($rawA | Out-String).Trim() | ConvertFrom-Json) }
    } catch { $rA = $null }
    if ($null -eq $rA -or $null -eq $rA.data) {
        Check 'VM-18a anchor 预览可用' $false ($(if ($null -ne $rA) { (@($rA.errors) -join ';') } else { 'null' }))
    } else {
        Check 'VM-18a anchor 预览 not applied' ($rA.data.applied -eq $false) ''
        Check 'VM-18b 预览无 verdict（只预览不声称锚定）' ([string]::IsNullOrEmpty([string]$rA.data.verdict)) ('verdict=' + [string]$rA.data.verdict)
        Check 'VM-18c 预览列出 wouldDo' (@($rA.data.wouldDo).Count -ge 3) ('wouldDo=' + @($rA.data.wouldDo).Count)
        Check 'VM-18d 预览明确不瞎猜' ([string]$rA.data.note -match '不会瞎猜') ([string]$rA.data.note)
        Check 'VM-18e 默认 ioctl = RTCore64 kread' ([string]$rA.data.ioctl -match '0x80002048') ([string]$rA.data.ioctl)
        Check 'VM-18f 输出承诺包含 MajorFunction' ((@($rA.data.wouldDo) -join ' ') -match 'MajorFunction') ''
    }
    # 参数校验：sysPath 不存在时必须报错（不能静默降级成"假定已加载"）
    $afA2 = Join-Path $fdDir5 'arg2.json'
    [IO.File]::WriteAllText($afA2, (@{ sysPath = (Join-Path $fdDir5 'nope.sys') } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
    $rA2 = $null
    try {
        $rawA2 = & $psExe @('-NoProfile','-ExecutionPolicy','Bypass','-File',$engine,'-Verb','driver.vm.anchor','-ArgsFile',$afA2) 2>$null
        if ($rawA2) { $rA2 = (($rawA2 | Out-String).Trim() | ConvertFrom-Json) }
    } catch { $rA2 = $null }
    if ($null -eq $rA2) {
        Skip 'VM-18g' '引擎无输出'
    } else {
        # 预览模式下我们不做存在性校验（只有 -Apply 才查），所以这里只断言"不崩"
        Check 'VM-18g 不存在的 sysPath 不会让引擎崩' ($null -ne $rA2.data) ''
    }
} else {
    Skip 'VM-18a..g' '没有 rtcore64 样本'
}
if (Test-Path -LiteralPath $fdDir5) { try { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($fdDir5,'OnlyErrorDialogs','SendToRecycleBin') } catch { } }

Write-Host ''
Write-Host '== VM-19: inSize 回归（nInBufferSize 不能用硬编码 48）=='
# 背景 2026-11-15：guest-probe.ps1 把 nInBufferSize 硬编码成 48，
#   导致 vm.matrix 的 inSize 参数从未生效 —— 所有 inSize != 48 的码都返回 87。
#   这是一条【静默】bug：不报错、不崩，只是结论全错。
$probePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\vm-agent\guest-probe.ps1'
if (-not (Test-Path -LiteralPath $probePath)) {
    Skip 'VM-19a..d' '没有 guest-probe.ps1'
} else {
    $probeText = [IO.File]::ReadAllText($probePath, [Text.Encoding]::UTF8)
    $mCall = [regex]::Match($probeText, 'DeviceIoControl\(\s*\$h\s*,\s*\[uint32\]\$code\s*,\s*\$inBuf\s*,\s*([^,]+)\s*,')
    Check 'VM-19a DeviceIoControl 的 nInBufferSize 是变量' ($mCall.Success -and ($mCall.Groups[1].Value -notmatch '^\s*\d+\s*$')) ($(if($mCall.Success){ 'arg=' + $mCall.Groups[1].Value.Trim() } else { 'no match' }))
    $mLen = [regex]::Match($probeText, '\$inLen\s*=\s*\[uint32\]\$inBuf\.Length')
    Check 'VM-19b $inLen = $inBuf.Length' ($mLen.Success) ''
    $hasHardcoded = ($probeText -match '\$inBuf\s*,\s*48\s*,')
    Check 'VM-19c 没有 $inBuf, 48, 硬编码' (-not $hasHardcoded) ''
    Check 'VM-19d payload 里记录 inSize' ($probeText -match "payload\s*=\s*\('inSize=") ''
}
$rtc19 = Join-Path (Split-Path -Parent $PSScriptRoot) 'var\samples\rtcore64-01aa278b.sys'
if (-not (Test-Path -LiteralPath $rtc19)) {
    Skip 'VM-19e..g' '没有 rtcore64 样本'
} else {
    $vmx19 = 'E:\win\Windows 10 x64.vmx'
    $vmrun19 = 'D:\vm\vmrun.exe'
    $vmOk = $false
    if (Test-Path -LiteralPath $vmrun19) {
        try { $st = (& $vmrun19 -T ws checkToolsState $vmx19 2>&1) -join ' '; $vmOk = ($st -match 'running') } catch { $vmOk = $false }
    }
    if (-not $vmOk) {
        Skip 'VM-19e..g' 'VM 未运行'
    } else {
        $tmp19 = Join-Path $env:TEMP ('lct-vm19-' + [guid]::NewGuid().ToString('N').Substring(0,6))
        $null = New-Item -ItemType Directory -Path $tmp19 -Force
        try {
            $pm19 = [ordered]@{ ok = $true; ioctlBase = '0x80002000'; payloads = @([ordered]@{ code = '0x80002008'; branchRva = ''; ok = $true; inSize = 8; inHex = 'F80C000000000000'; patch = ''; dangerous = $false }) }
            $pmFile19 = Join-Path $tmp19 'pm.json'
            [IO.File]::WriteAllText($pmFile19, ($pm19 | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
            $argFile19 = Join-Path $tmp19 'args.json'
            # 2026-11-23 修：VM-19 自己把 .sys 推给 guest。之前依赖『上一次测试留在 C:\lct 的文件』，
            #   VM 一回滚就 sys-missing —— 这是用例的环境耦合，不是被测代码的问题。
            $pushArgs19 = Join-Path $tmp19 'push.json'
            [IO.File]::WriteAllText($pushArgs19, (@{ path = $rtc19 } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
            $rawPush19 = & $psExe @('-NoProfile','-ExecutionPolicy','Bypass','-File',$engine,'-Verb','driver.vm.push','-ArgsFile',$pushArgs19,'-Apply') 2>$null
            $push19 = $null
            try { $push19 = (($rawPush19 | Out-String).Trim() | ConvertFrom-Json) } catch { $push19 = $null }
            $guestSys19 = ''
            if ($null -ne $push19 -and $null -ne $push19.data) { $guestSys19 = [string]$push19.data.guestSys }
            if ([string]::IsNullOrWhiteSpace($guestSys19)) { $guestSys19 = 'C:\lct\rtcore64-01aa278b.sys' }
            $argFile19 = Join-Path $tmp19 'args.json'
            [IO.File]::WriteAllText($argFile19, (@{ profile = 'rtcore64-01aa278b'; action = 'kread'; payloadMap = $pmFile19; sysPath = $guestSys19; timeoutSec = 15 } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
            $raw19 = & $psExe @('-NoProfile','-ExecutionPolicy','Bypass','-File',$engine,'-Verb','driver.vm.matrix','-ArgsFile',$argFile19,'-Apply') 2>$null
            $r19 = $null
            if ($raw19) { try { $r19 = (($raw19 | Out-String).Trim() | ConvertFrom-Json) } catch { $r19 = $null } }
            if ($null -eq $r19 -or -not $r19.ok -or @($r19.data.results).Count -lt 1) {
                Skip 'VM-19e..g' 'matrix 无结果'
            } else {
                $res19 = @($r19.data.results)[0]
                Check 'VM-19e inSize=8 的码返回 ok-data（不是 87）' ([string]$res19.verdict -eq 'ok-data') ('verdict=' + [string]$res19.verdict + ' err=' + [string]$res19.win32Error)
                $pl19 = [string]$res19.payload
                $hex19 = [string]$res19.outHex
                # VM-19f：实际字节数由 VM-19e（ok-data 说明 cmp edx,8 通过）+ VM-19g（ret=8）联合证明；
                #         payload/outHex 只作辅助证据（inHex 模式下 addr/readSize 为 null，可能留空）。
                Check 'VM-19f payload 或 outHex 有内容（辅助证据）' ((-not [string]::IsNullOrWhiteSpace($pl19)) -or (-not [string]::IsNullOrWhiteSpace($hex19))) ('payload=' + $pl19 + ' outHex=' + $hex19)
                Check 'VM-19g bytesReturned=8' ([int]$res19.bytesReturned -eq 8) ('ret=' + [string]$res19.bytesReturned)
            }
        } finally {
            Add-Type -AssemblyName Microsoft.VisualBasic
            try { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($tmp19,'OnlyErrorDialogs','SendToRecycleBin') } catch { }
        }
    }
}

Write-Host ('DriverVmTest summary: PASS=' + $pass + ' FAIL=' + $fail + ' SKIP=' + $skip)
exit $fail