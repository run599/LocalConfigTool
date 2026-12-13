# LocalConfigTool - tests\DriverBatchTest.ps1
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\DriverBatchTest.ps1
#
# 守 driver.batch.scan（L1 静态批量鉴定）：
#   TB-1 engine.verbs 收录 driver.batch.scan（自描述）
#   TB-2 真实驱动 → L3-ioctl-candidate（设备/IOCTL 候选 + 已知样本命中）
#   TB-3 非 PE 文件 → L0-invalid
#   TB-4 混合目录 → summary 计数正确（invalid/ioctlCandidate/knownSamples）
#   TB-5 空目录 → total=0 且不报错
#   TB-6 不存在的目录 → 明确报错
#   TB-7 MaxFiles 生效（截断标记 + 只处理前 N 个）
#   TB-8 -SkipDraft → 不做 draft（结果里没有 L3）
#   TB-9 扫描全程不加载驱动（前后 lct/rtcore 服务数不变）
#   TB-10 结果按危险度降序（L3 在前，L0 在后）
#
# 测试数据自给自足：从 %SystemRoot%\System32\drivers 复制一个小驱动 + 自造假文件。
# 不加载任何驱动、不发 IOCTL（driver.batch.scan 本身保证只读）。
$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot
$engine = Join-Path $root 'core\Engine.ps1'
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$work = Join-Path $env:TEMP ('lct-batchtest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$null = New-Item -ItemType Directory -Path $work -Force
$af = Join-Path $work 'arg.json'
$pass = 0
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { $script:pass++; Write-Host ('  [PASS] ' + $Name + $(if ($Detail) { '  -> ' + $Detail } else { '' })) }
    else { $script:fail++; Write-Host ('  [FAIL] ' + $Name + $(if ($Detail) { '  -> ' + $Detail } else { '' })) }
}
function Eng([string]$Verb, $Payload) {
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $engine, '-Verb', $Verb)
    if ($null -ne $Payload) {
        [IO.File]::WriteAllText($af, ($Payload | ConvertTo-Json -Depth 8 -Compress), (New-Object System.Text.UTF8Encoding($false)))
        $a += @('-ArgsFile', $af)
    }
    $raw = & $psExe @a 2>$null
    if (-not $raw) { return $null }
    try { return (($raw | Out-String).Trim() | ConvertFrom-Json) } catch { return $null }
}
function LctServices { return @(Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Services' -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match '^lct|rtcore' } | ForEach-Object { [string]$_.PSChildName }) }

# ---- 准备测试数据（自给自足，不依赖 var\）----
$realSys = ''
$cands = @(Get-ChildItem (Join-Path $env:SystemRoot 'System32\drivers') -Filter '*.sys' -ErrorAction SilentlyContinue |
    Where-Object { $_.Length -gt 1024 -and $_.Length -lt 200000 } | Sort-Object Length)
if (@($cands).Count -gt 0) { $realSys = $cands[0].FullName }
$svcBefore = @(LctServices).Count

$dirMix = Join-Path $work 'mix'
$dirEmpty = Join-Path $work 'empty'
$dirMany = Join-Path $work 'many'
$null = New-Item -ItemType Directory -Path $dirMix -Force
$null = New-Item -ItemType Directory -Path $dirEmpty -Force
$null = New-Item -ItemType Directory -Path $dirMany -Force
if ($realSys -ne '') { Copy-Item -LiteralPath $realSys -Destination (Join-Path $dirMix 'real-sample.sys') -Force }
[IO.File]::WriteAllText((Join-Path $dirMix 'fake.sys'), 'this is not a PE image', (New-Object System.Text.UTF8Encoding($false)))
for ($i = 0; $i -lt 5; $i++) {
    [IO.File]::WriteAllText((Join-Path $dirMany ('f' + $i + '.sys')), 'x', (New-Object System.Text.UTF8Encoding($false)))
}

Write-Host '== TB-1: engine.verbs 收录 driver.batch.scan =='
$man = Eng 'engine.verbs' $null
$verbs = @()
if ($null -ne $man -and $null -ne $man.data) { $verbs = @($man.data.verbs | ForEach-Object { [string]$_.verb }) }
Check 'TB-1a 清单里有 driver.batch.scan' ($verbs -contains 'driver.batch.scan') ('count=' + @($verbs).Count)
$entry = @()
if ($null -ne $man -and $null -ne $man.data) { $entry = @($man.data.verbs | Where-Object { $_.verb -eq 'driver.batch.scan' }) }
Check 'TB-1b 是只读（mutating=false）' ($null -ne $entry -and @($entry).Count -eq 1 -and $entry[0].mutating -eq $false) ''

Write-Host ''
Write-Host '== TB-2: 真实驱动 → L3（设备/IOCTL 候选） =='
$r2 = Eng 'driver.batch.scan' @{ dir = $dirMix; maxFiles = 20 }
$items2 = @()
if ($null -ne $r2 -and $null -ne $r2.data) { $items2 = @($r2.data.items) }
$realItem = @($items2 | Where-Object { $_.file -eq 'real-sample.sys' })
Check 'TB-2a 真实驱动不是 L0' ($null -ne $r2 -and $r2.ok -eq $true -and @($realItem).Count -eq 1 -and [string]$realItem[0].grade -ne 'L0-invalid') $(if (@($realItem).Count -eq 1) { $realItem[0].grade } else { 'no item' })
Check 'TB-2b 真实驱动签名可读' ($null -ne $realItem -and @($realItem).Count -eq 1 -and [string]$realItem[0].signatureStatus -ne '') $(if (@($realItem).Count -eq 1) { $realItem[0].signatureStatus } else { '' })
Check 'TB-2c sha256 是 64 位' ($null -ne $realItem -and @($realItem).Count -eq 1 -and ([string]$realItem[0].sha256).Length -eq 64) ''

Write-Host ''
Write-Host '== TB-3: 非 PE → L0 =='
$fakeItem = @($items2 | Where-Object { $_.file -eq 'fake.sys' })
Check 'TB-3 假文件判 L0-invalid' (@($fakeItem).Count -eq 1 -and [string]$fakeItem[0].grade -eq 'L0-invalid') $(if (@($fakeItem).Count -eq 1) { $fakeItem[0].verdict } else { 'no item' })

Write-Host ''
Write-Host '== TB-4: summary 计数 =='
$sum = $null
if ($null -ne $r2 -and $null -ne $r2.data) { $sum = $r2.data.summary }
Check 'TB-4a total=2' ($null -ne $sum -and [int]$sum.invalid -eq 1 -and ([int]$sum.invalid + [int]$sum.noSignal + [int]$sum.deviceOnly + [int]$sum.ioctlCandidate) -eq 2) ($(if ($null -ne $sum) { $sum | ConvertTo-Json -Compress } else { '' }))
Check 'TB-4b 各分级计数之和 = total' ($null -ne $sum -and ([int]$sum.invalid + [int]$sum.noSignal + [int]$sum.deviceOnly + [int]$sum.ioctlCandidate) -eq 2) ''
Check 'TB-4c 签名计数之和 = total' ($null -ne $sum -and ([int]$sum.signedValid + [int]$sum.unsigned) -eq 2) ''

Write-Host ''
Write-Host '== TB-4d: 真实漏洞驱动样本（若本机有）→ L3 + 已知样本命中 =='
$rtc = Join-Path $root 'var\samples\rtcore64-01aa278b.sys'
if (Test-Path -LiteralPath $rtc) {
    $dirRtc = Join-Path $work 'rtc'
    $null = New-Item -ItemType Directory -Path $dirRtc -Force
    Copy-Item -LiteralPath $rtc -Destination (Join-Path $dirRtc 'rtcore64-01aa278b.sys') -Force
    $r4d = Eng 'driver.batch.scan' @{ dir = $dirRtc; maxFiles = 10 }
    $i4d = @()
    if ($null -ne $r4d -and $null -ne $r4d.data) { $i4d = @($r4d.data.items) }
    Check 'TB-4d1 rtcore64 判 L4-critical-device' (@($i4d).Count -eq 1 -and [string]$i4d[0].grade -eq 'L4-critical-device') $(if (@($i4d).Count -eq 1) { $i4d[0].grade } else { '' })
    Check 'TB-4d2 设备/IOCTL 候选 > 0' (@($i4d).Count -eq 1 -and [int]$i4d[0].deviceCandidates -gt 0 -and [int]$i4d[0].ioctlCandidates -gt 0) $(if (@($i4d).Count -eq 1) { 'dev=' + $i4d[0].deviceCandidates + ' ioctl=' + $i4d[0].ioctlCandidates } else { '' })
    Check 'TB-4d4 criticalDevice=true（物理内存设备）' (@($i4d).Count -eq 1 -and [bool]$i4d[0].criticalDevice -eq $true) ''
    Check 'TB-4d5 设备列表含 PhysicalMemory' (@($i4d).Count -eq 1 -and ((@($i4d[0].deviceList) -join '|') -match 'PhysicalMemory')) $(if (@($i4d).Count -eq 1) { (@($i4d[0].deviceList) -join ',') } else { '' })
    Check 'TB-4d3 已知样本命中 catalog' (@($i4d).Count -eq 1 -and [string]$i4d[0].knownSample -ne '') $(if (@($i4d).Count -eq 1) { $i4d[0].knownSample } else { '' })
} else {
    Write-Host '  [SKIP] 本机没有 var\samples\rtcore64-01aa278b.sys（先跑一次 samples.get 才能测这条）'
}
Write-Host ''
Write-Host '== TB-5: 空目录 =='
$r5 = Eng 'driver.batch.scan' @{ dir = $dirEmpty }
Check 'TB-5 空目录 total=0 且 ok' ($null -ne $r5 -and $r5.ok -eq $true -and [int]$r5.data.total -eq 0) ''

Write-Host ''
Write-Host '== TB-6: 不存在的目录 =='
$r6 = Eng 'driver.batch.scan' @{ dir = (Join-Path $work 'no-such-dir') }
Check 'TB-6 明确报错' ($null -ne $r6 -and $r6.ok -eq $false -and ((@($r6.errors) -join ' ') -match '目录不存在')) (($r6.errors) -join ' ')

Write-Host ''
Write-Host '== TB-7: MaxFiles 截断 =='
$r7 = Eng 'driver.batch.scan' @{ dir = $dirMany; maxFiles = 3 }
Check 'TB-7a 只处理 3 个' ($null -ne $r7 -and [int]$r7.data.total -eq 3) ('total=' + $(if ($null -ne $r7) { $r7.data.total } else { '?' }))
Check 'TB-7b 标记 truncated' ($null -ne $r7 -and $r7.data.truncated -eq $true) ''

Write-Host ''
Write-Host '== TB-8: -SkipDraft（不做 draft，不该出现 L3） =='
$r8 = Eng 'driver.batch.scan' @{ dir = $dirMix; maxFiles = 20; skipDraft = $true }
$g8 = @()
if ($null -ne $r8 -and $null -ne $r8.data) { $g8 = @($r8.data.items | ForEach-Object { [string]$_.grade }) }
Check 'TB-8 SkipDraft 后无 L3' (@($g8 | Where-Object { $_ -like 'L3*' }).Count -eq 0) (($g8 | Sort-Object -Unique) -join ',')
Check 'TB-8b SkipDraft 全部有 sha256' ($null -ne $r8 -and (@($r8.data.items | Where-Object { ([string]$_.sha256).Length -ne 64 }).Count -eq 0)) ''

Write-Host ''
Write-Host '== TB-9: 全程未加载驱动 =='
$svcAfter = @(LctServices).Count
Check 'TB-9 没有留下 lct*/rtcore 服务' ($svcAfter -eq $svcBefore) ('before=' + $svcBefore + ' after=' + $svcAfter)

Write-Host ''
Write-Host '== TB-11: 分诊（triage）=='
$tri = @{}
if ($null -ne $r2 -and $null -ne $r2.data) {
    foreach ($it in @($r2.data.items)) { $tri[[string]$it.file] = [string]$it.triage }
}
Check 'TB-11a 假文件 triage=benign' ($tri['fake.sys'] -eq 'benign') $(if ($tri.ContainsKey('fake.sys')) { $tri['fake.sys'] } else { '' })
Check 'TB-11b summary 含 investigate 计数' ($null -ne $r2 -and $null -ne $r2.data -and $null -ne $r2.data.summary.PSObject.Properties['investigate']) ''
Check 'TB-11c 每条都有 triage 字段' ($null -ne $r2 -and (@($r2.data.items | Where-Object { [string]$_.triage -eq '' }).Count -eq 0)) ''
$triOrder = @()
if ($null -ne $r2 -and $null -ne $r2.data) { $triOrder = @($r2.data.items | ForEach-Object { [string]$_.triage }) }
$triRank = @{ 'investigate' = 0; 'weak' = 1; 'benign' = 2 }
$mono = $true
for ($ti = 1; $ti -lt @($triOrder).Count; $ti++) {
    if ([int]$triRank[$triOrder[$ti - 1]] -gt [int]$triRank[$triOrder[$ti]]) { $mono = $false }
}
Check 'TB-11d triage 排序单调（investigate→weak→benign）' ($mono -and @($triOrder).Count -ge 2) (($triOrder) -join ' → ')

Write-Host ''
Write-Host '== TB-12: 证据理由（confidenceReason）=='
$withReason = @()
if ($null -ne $r2 -and $null -ne $r2.data) { $withReason = @($r2.data.items | Where-Object { [string]$_.grade -ne 'L0-invalid' -and [string]$_.confidenceReason -ne '' }) }
Check 'TB-12 有效驱动带出加分明细' (@($withReason).Count -ge 1) ('带理由=' + @($withReason).Count)

Write-Host ''
Write-Host '== TB-11e: riskScore 与 confidence 分离 =='
$rts = @()
if ($null -ne $r2 -and $null -ne $r2.data) { $rts = @($r2.data.items) }
$realItem2 = @($rts | Where-Object { $_.file -eq 'real-sample.sys' })
Check 'TB-11e1 每条都有 riskScore' (@($rts | Where-Object { $null -eq $_.PSObject.Properties["riskScore"] }).Count -eq 0) ''
if (Test-Path -LiteralPath (Join-Path $root 'var\samples\rtcore64-01aa278b.sys')) {
    $dirRk = Join-Path $work 'risk'
    $null = New-Item -ItemType Directory -Path $dirRk -Force
    Copy-Item (Join-Path $root 'var\samples\rtcore64-01aa278b.sys') (Join-Path $dirRk 'rtc.sys') -Force
    $rRk = Eng 'driver.batch.scan' @{ dir = $dirRk; maxFiles = 5 }
    $itRk = @()
    if ($null -ne $rRk -and $null -ne $rRk.data) { $itRk = @($rRk.data.items) }
    Check 'TB-11e2 rtcore64 riskScore >= 0.6（强信号）' (@($itRk).Count -eq 1 -and [double]$itRk[0].riskScore -ge 0.6) $(if (@($itRk).Count -eq 1) { 'risk=' + $itRk[0].riskScore + ' conf=' + $itRk[0].confidence } else { '' })
    Check 'TB-11e3 rtcore64 有 likely IOCTL 候选' (@($itRk).Count -eq 1 -and [int]$itRk[0].likelyIoctl -ge 1) $(if (@($itRk).Count -eq 1) { 'likely=' + $itRk[0].likelyIoctl } else { '' })
} else {
    Write-Host '  [SKIP] 无 rtcore64 样本'
}
Write-Host ''
Write-Host '== TB-14: IOCTL 候选不参与打分（诚实性回归） =='
# 实测：rtcore64 用跳转表分派，正则扫出的候选 100% 是噪音；而跳转表是编译器对 switch
# 的默认行为。所以 likelyIoctl 不许出现在 riskScore 里——否则正常驱动（acpi 14 个候选、
# ntfs 38 个）会靠噪音拿分。
$acpiPath = Join-Path $env:SystemRoot 'System32\drivers\acpi.sys'
if (Test-Path -LiteralPath $acpiPath) {
    $dirNoise = Join-Path $work 'noise'
    $null = New-Item -ItemType Directory -Path $dirNoise -Force
    Copy-Item -LiteralPath $acpiPath -Destination (Join-Path $dirNoise 'acpi.sys') -Force
    $rNoise = Eng 'driver.batch.scan' @{ dir = $dirNoise; maxFiles = 3 }
    $itNoise = $null
    if ($null -ne $rNoise -and $null -ne $rNoise.data) { $itNoise = @($rNoise.data.items)[0] }
    Check 'TB-14a acpi 有大量候选（>5）' ($null -ne $itNoise -and [int]$itNoise.likelyIoctl -gt 5) $(if ($null -ne $itNoise) { 'likely=' + $itNoise.likelyIoctl } else { '' })
    Check 'TB-14b 候选多但 riskScore 仍为 0（不靠噪音拿分）' ($null -ne $itNoise -and [double]$itNoise.riskScore -eq 0) $(if ($null -ne $itNoise) { 'risk=' + $itNoise.riskScore } else { '' })
    Check 'TB-14c 有 ioctlReliability 标注' ($null -ne $itNoise -and $null -ne $itNoise.PSObject.Properties['ioctlReliability']) ''
    Check 'TB-14d ioctlReliability 标为 low' ($null -ne $itNoise -and [string]$itNoise.ioctlReliability -eq 'low') $(if ($null -ne $itNoise) { [string]$itNoise.ioctlReliability } else { '' })
} else {
    Skip 'TB-14' '本机没有 acpi.sys'
}
Write-Host ''
Write-Host '== TB-13: 系统驱动目录不刷屏（investigate 应为 0）=='
$sysDir = Join-Path $env:SystemRoot 'System32\drivers'
if (Test-Path -LiteralPath $sysDir) {
    $r13 = Eng 'driver.batch.scan' @{ dir = $sysDir; maxFiles = 15 }
    $sum13 = $null
    if ($null -ne $r13 -and $null -ne $r13.data) { $sum13 = $r13.data.summary }
    Check 'TB-13a 15 个系统驱动 investigate=0' ($null -ne $sum13 -and [int]$sum13.investigate -eq 0) $(if ($null -ne $sum13) { 'investigate=' + $sum13.investigate + ' systemDrivers=' + $sum13.systemDrivers } else { '' })
    Check 'TB-13b 系统驱动被标记 systemDrivers' ($null -ne $sum13 -and [int]$sum13.systemDrivers -ge 1) ''
} else {
    Write-Host '  [SKIP] 没有系统驱动目录'
}

Write-Host ''
Write-Host '== TB-10: 排序（危险度降序） =='
$order = @()
if ($null -ne $r2 -and $null -ne $r2.data) { $order = @($r2.data.items | ForEach-Object { [string]$_.grade }) }
$rank = @{ 'L4-critical-device' = 0; 'L3-ioctl-candidate' = 1; 'L2-device-only' = 2; 'L1-no-signal' = 3; 'L0-invalid' = 4 }
$sorted = $true
for ($i = 1; $i -lt @($order).Count; $i++) {
    if ([int]$rank[$order[$i - 1]] -gt [int]$rank[$order[$i]]) { $sorted = $false }
}
Check 'TB-10 L3 排在 L0 前面' ($sorted -and @($order).Count -ge 2) (($order) -join ' → ')

if (Test-Path -LiteralPath $work) { try { Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop; [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($work, 'OnlyErrorDialogs', 'SendToRecycleBin') } catch { } }
Write-Host ''
Write-Host ('DriverBatchTest summary: PASS=' + $pass + ' FAIL=' + $fail)
exit $fail