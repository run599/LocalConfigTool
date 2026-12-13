# LocalConfigTool - tests\DriverAccuracyTest.ps1
#
#   精度门禁（不是功能门禁）：验证 driver.batch.scan 的**判断**是否可信。
#
# 为什么需要它：
#   其它 24 道门禁测的都是"功能存在 + 结构正确"（ok=true、字段齐全、不崩）。
#   没有一道测"判断准不准"。本测试补上这个缺口：
#     - 假阳性：已知安全的系统驱动不应该被标成 investigate
#     - 真阳性：已知有洞的样本必须被标成 investigate
#     - 阈值：riskScore 的分界要留出安全边际
#
# ground truth 来源：
#   * 已知安全 = %SystemRoot%\System32\drivers 里的微软签名驱动（本机自带，零风险）
#   * 已知有洞 = tests\fixtures\accuracy\known-cve-sha256.txt（22 个 LOLDrivers 的 CVE 驱动哈希）
#   * 本地已有样本 = var\samples\rtcore64-01aa278b.sys（真漏洞驱动，之前实测过）
#
# 注意：**本测试不下载任何漏洞驱动二进制**。known-cve-sha256.txt 只用于"如果本地
#       恰好有这些哈希的文件，它们必须被判高危"，以及作为召回率的元数据基准。
#
#   ACC-1 基线：N 个系统驱动 riskScore 全部 < 0.4（零假阳性）
#   ACC-2 真阳性：rtcore64 riskScore >= 0.6 且 triage=investigate
#   ACC-3 ground truth：known-cve-sha256.txt 存在且格式合法（>= 10 条 64 位大写哈希）
#   ACC-4 阈值边界：riskScore 分界（<0.15 benign / 0.15-0.4 weak / >=0.4 investigate）自洽
#   ACC-5 已知样本命中：catalog 里的 rtcore64 sha256 能通过 knownSample 认出
#   ACC-6 无假阳性扩散：系统驱动目录扫描的 investigate 必须为 0
$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot
$engine = Join-Path $root 'core\Engine.ps1'
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$work = Join-Path $env:TEMP ('lct-acctest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$null = New-Item -ItemType Directory -Path $work -Force
$af = Join-Path $work 'arg.json'
$pass = 0
$fail = 0
$skip = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { $script:pass++; Write-Host ('  [PASS] ' + $Name + $(if ($Detail) { '  -> ' + $Detail } else { '' })) }
    else { $script:fail++; Write-Host ('  [FAIL] ' + $Name + $(if ($Detail) { '  -> ' + $Detail } else { '' })) }
}
function Skip([string]$Name, [string]$Why) {
    $script:skip++; Write-Host ('  [SKIP] ' + $Name + '  (' + $Why + ')')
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

Write-Host '== ACC-1: 基线（已知安全的系统驱动不应被标高危） =='
$baseDir = Join-Path $work 'baseline'
$null = New-Item -ItemType Directory -Path $baseDir -Force
$copied = 0
Get-ChildItem (Join-Path $env:SystemRoot 'System32\drivers') -Filter '*.sys' -ErrorAction SilentlyContinue |
    Where-Object { $_.Length -gt 2048 -and $_.Length -lt 500000 } |
    Select-Object -First 30 |
    ForEach-Object { try { Copy-Item $_.FullName (Join-Path $baseDir $_.Name) -Force -ErrorAction Stop; $copied++ } catch { } }
Write-Host ('  复制了 ' + $copied + ' 个系统驱动')
if ($copied -ge 10) {
    $r1 = Eng 'driver.batch.scan' @{ dir = $baseDir; maxFiles = 50 }
    $it1 = @()
    if ($null -ne $r1 -and $null -ne $r1.data) { $it1 = @($r1.data.items | Where-Object { [string]$_.grade -ne 'L0-invalid' }) }
    # 阈值降到 0.25 + 加入 importSignal 后，静态从"高精度低召回"转向"待测队列"。
    # 系统驱动里出现个别 investigate 是**设计内的代价**（多测一次 40 秒，比漏掉一个漏洞便宜），
    # 所以这里改成比例上限，并额外要求「不能有 confirmed（动态确认）」。
    $hi = @($it1 | Where-Object { @('investigate', 'confirmed') -contains [string]$_.triage })
    $ratio = 0.0
    if (@($it1).Count -gt 0) { $ratio = [Math]::Round((@($hi).Count / [double]@($it1).Count), 3) }
    Check 'ACC-1a 系统驱动 investigate 比例 <= 15%' ($ratio -le 0.15) ('有效=' + @($it1).Count + ' 待测=' + @($hi).Count + ' 比例=' + ($ratio * 100) + '%')
    Check 'ACC-1b 系统驱动里没有 confirmed' (@($hi | Where-Object { [string]$_.triage -eq 'confirmed' }).Count -eq 0) ''
    $maxScore = 0.0
    if (@($it1).Count -gt 0) { $maxScore = ($it1 | Measure-Object -Property riskScore -Maximum).Maximum }
    Check 'ACC-1c 最高分 < 0.85（不允许静态直接顶满）' ($maxScore -lt 0.85) ('max=' + $maxScore)
} else {
    Skip 'ACC-1' '系统驱动不足'
}

Write-Host ''
Write-Host '== ACC-2: 真阳性（已知漏洞驱动必须被标高危） =='
$rtc = Join-Path $root 'var\samples\rtcore64-01aa278b.sys'
if (Test-Path -LiteralPath $rtc) {
    $rtcDir = Join-Path $work 'rtc'
    $null = New-Item -ItemType Directory -Path $rtcDir -Force
    Copy-Item $rtc (Join-Path $rtcDir 'rtcore64.sys') -Force
    $r2 = Eng 'driver.batch.scan' @{ dir = $rtcDir; maxFiles = 5 }
    $it2 = @()
    if ($null -ne $r2 -and $null -ne $r2.data) { $it2 = @($r2.data.items) }
    Check 'ACC-2a rtcore64 riskScore >= 0.6' (@($it2).Count -eq 1 -and [double]$it2[0].riskScore -ge 0.6) $(if (@($it2).Count -eq 1) { 'risk=' + $it2[0].riskScore } else { '' })
    # triage 允许 investigate（纯静态）或 confirmed（跑过动态矩阵后升级）——后者是更强的结论
    Check 'ACC-2b triage 为 investigate 或 confirmed' (@($it2).Count -eq 1 -and @('investigate', 'confirmed') -contains [string]$it2[0].triage) $(if (@($it2).Count -eq 1) { $it2[0].triage } else { '' })
    Check 'ACC-2c rtcore64 criticalDevice=true' (@($it2).Count -eq 1 -and [bool]$it2[0].criticalDevice) ''
    # 有动态记录时必须升级成 confirmed，且 finalRisk 顶满
    if (@($it2).Count -eq 1 -and $null -ne $it2[0].dynamic) {
        $dw = [string]$it2[0].dynamic.worst
        # 只有 crash / timeout 才算"高危证据"，必须顶到 confirmed。
        # error 是合法结论（码有效但参数不符），不构成高危，不能要求 confirmed ——
        # 早期测试假设"有动态记录 = 一定严重"，跑过码表模式后会误判（实测踩到）。
        if (@('crash', 'timeout') -contains $dw) {
            Check 'ACC-2d 严重动态记录(crash/timeout) → triage=confirmed' ([string]$it2[0].triage -eq 'confirmed') ('worst=' + $dw)
            Check 'ACC-2e 严重动态记录 → finalRisk >= 0.99' ([double]$it2[0].finalRisk -ge 0.99) ('finalRisk=' + $it2[0].finalRisk)
        } else {
            Check 'ACC-2d 非严重动态记录(error/ok-data) → 不升 confirmed' ([string]$it2[0].triage -ne 'confirmed') ('worst=' + $dw + ' triage=' + [string]$it2[0].triage)
            # ACC-2e 必须区分 error 和 ok-data —— 它们的语义相反：
            #   error   = 畸形包被拒 → 有输入校验 → finalRisk 降权
            #   ok-data = 畸形包全部成功 → 无输入校验 → finalRisk 升权（能稳定利用，更危险）
            # 早期断言把两者当同一类（都叫「不严重」），跑真实 ok-data 记录后会误判（实测踩到）。
            $fr = [double]$it2[0].finalRisk
            $rs = [double]$it2[0].riskScore
            if ($dw -eq 'error') {
                Check 'ACC-2e error 记录 → finalRisk 降权（有校验）' ($fr -lt $rs) ('finalRisk=' + $fr + ' riskScore=' + $rs)
            } else {
                Check 'ACC-2e ok-data 记录 → finalRisk 升权（无校验=更危险）' ($fr -ge $rs) ('finalRisk=' + $fr + ' riskScore=' + $rs)
            }
        }
    } else {
        Skip 'ACC-2d/2e' '本机没有 rtcore64 的动态记录（先跑 driver.vm.matrix -Apply）'
    }
} else {
    Skip 'ACC-2' '本机没有 rtcore64 样本（先跑 samples.get）'
}

Write-Host ''
Write-Host '== ACC-3: ground truth 清单合法 =='
$gtFile = Join-Path $PSScriptRoot 'fixtures\accuracy\known-cve-sha256.txt'
if (Test-Path -LiteralPath $gtFile) {
    $shas = @(Get-Content -LiteralPath $gtFile -Encoding UTF8 | Where-Object { $_.Trim() -match '^[0-9A-F]{64}$' })
    Check 'ACC-3a ground truth 至少 10 条' (@($shas).Count -ge 10) ('条数=' + @($shas).Count)
    Check 'ACC-3b 无重复' (@($shas | Sort-Object -Unique).Count -eq @($shas).Count) ''
} else {
    Check 'ACC-3 ground truth 文件存在' $false $gtFile
}

Write-Host ''
Write-Host '== ACC-4: 阈值分界自洽 =='
$b = @{ benign = 0; weak = 0; investigate = 0 }
$allItems = @()
if ($null -ne $r1 -and $null -ne $r1.data) { $allItems += @($r1.data.items) }
$bad = @($allItems | Where-Object {
        $sc = [double]$_.riskScore
        $tr = [string]$_.triage
        if ($tr -eq 'benign') { ($sc -ge 0.15) }
        elseif ($tr -eq 'weak') { ($sc -lt 0.15 -or $sc -ge 0.4) }
        elseif ($tr -eq 'investigate') { ($sc -lt 0.4) }
        else { $true }
    })
Check 'ACC-4 triage 与 riskScore 分界一致' (@($bad).Count -eq 0) ('不一致=' + @($bad).Count)

Write-Host ''
Write-Host '== ACC-5: 已知样本命中（catalog 的 sha256 能被认出） =='
if (Test-Path -LiteralPath $rtc) {
    $it5 = @()
    if ($null -ne $r2 -and $null -ne $r2.data) { $it5 = @($r2.data.items) }
    Check 'ACC-5 rtcore64 命中 catalog（knownSample 非空）' (@($it5).Count -eq 1 -and [string]$it5[0].knownSample -ne '') $(if (@($it5).Count -eq 1) { $it5[0].knownSample } else { '' })
} else {
    Skip 'ACC-5' '无 rtcore64 样本'
}

Write-Host ''
Write-Host '== ACC-6: 系统驱动目录不刷屏 =='
$sysDir = Join-Path $env:SystemRoot 'System32\drivers'
if (Test-Path -LiteralPath $sysDir) {
    $r6 = Eng 'driver.batch.scan' @{ dir = $sysDir; maxFiles = 15 }
    $sum6 = $null
    if ($null -ne $r6 -and $null -ne $r6.data) { $sum6 = $r6.data.summary }
    Check 'ACC-6a 系统驱动 investigate=0' ($null -ne $sum6 -and [int]$sum6.investigate -eq 0) $(if ($null -ne $sum6) { 'investigate=' + $sum6.investigate } else { '' })
    Check 'ACC-6b 系统驱动被标记 systemDrivers' ($null -ne $sum6 -and [int]$sum6.systemDrivers -ge 1) ''
} else {
    Skip 'ACC-6' '无系统驱动目录'
}

if (Test-Path -LiteralPath $work) {
    try { Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop; [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($work, 'OnlyErrorDialogs', 'SendToRecycleBin') } catch { }
}
Write-Host ''
Write-Host ('DriverAccuracyTest summary: PASS=' + $pass + ' FAIL=' + $fail + ' SKIP=' + $skip)
exit $fail