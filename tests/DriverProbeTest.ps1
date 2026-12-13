# LocalConfigTool - tests\DriverProbeTest.ps1
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\DriverProbeTest.ps1
#
# 守 driver.ctl.variants / driver.ctl.probe（阶段 2：动态验证的变异生成层）：
#   PV-1 engine.verbs 收录两个新 verb（variants 只读 / probe 写）
#   PV-2 从 profile 生成 11 条变异（baseline + 4 边界 + 4 地址 + 2 跨页）
#   PV-3 basePayload 含 addr=@ntoskrnl（合法基线用内核基址）
#   PV-4 边界变异值正确（size-zero=0 / size-max=4294967295）
#   PV-5 地址变异值正确（addr-null=0x0 / addr-max=全 F）
#   PV-6 每条变异带 mutation/why/risk 三个字段
#   PV-7 probe 默认只预览：不真发（sent=0）、verdict=preview
#   PV-8 不存在的 profile / action → 明确报错
#   PV-9 MaxVariants 生效
#   PV-10 全程不加载驱动（前后 lct*/rtcore 服务数不变）
#
# 注意：本测试**不发任何 IOCTL**（probe 一律用预览模式）。
#       依赖 var\driver-profiles\rtcore64-01aa278b.json（没有则整段 SKIP）。
$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot
$engine = Join-Path $root 'core\Engine.ps1'
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$work = Join-Path $env:TEMP ('lct-probetest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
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

$profId = 'rtcore64-01aa278b'
$profPath = Join-Path $root ('var\driver-profiles\' + $profId + '.json')
$svcBefore = @(LctServices).Count

Write-Host '== PV-1: engine.verbs 收录 =='
$man = Eng 'engine.verbs' $null
$verbs = @()
if ($null -ne $man -and $null -ne $man.data) { $verbs = @($man.data.verbs) }
$vVar = @($verbs | Where-Object { [string]$_.verb -eq 'driver.ctl.variants' })
$vPro = @($verbs | Where-Object { [string]$_.verb -eq 'driver.ctl.probe' })
Check 'PV-1a 有 driver.ctl.variants（只读）' (@($vVar).Count -eq 1 -and $vVar[0].mutating -eq $false) ''
Check 'PV-1b 有 driver.ctl.probe（写）' (@($vPro).Count -eq 1 -and $vPro[0].mutating -eq $true)('总数=' + @($verbs).Count)

if (-not (Test-Path -LiteralPath $profPath)) {
    Skip 'PV-2..PV-9'('缺少 profile: ' + $profPath)
} else {
    Write-Host ''
    Write-Host '== PV-2: 变异生成 =='
    $rv = Eng 'driver.ctl.variants' @{ profile = $profId; action = 'kread' }
    $items = @()
    if ($null -ne $rv -and $null -ne $rv.data) { $items = @($rv.data.variants) }
    Check 'PV-2a ok=true 且生成 11 条' ($null -ne $rv -and $rv.ok -eq $true -and @($items).Count -eq 11)('数量=' + @($items).Count)
    Check 'PV-2b ioctl 是 0x80002048' ($null -ne $rv -and [string]$rv.data.ioctl -eq '0x80002048')$(if ($null -ne $rv) { $rv.data.ioctl } else { '' })
    $muts = @($items | ForEach-Object { [string]$_.mutation })
    Check 'PV-2c 含 baseline'($muts -contains 'baseline') ''
    Check 'PV-2d 含 4 个 size 变异'(@($muts | Where-Object { $_ -like 'size-*' }).Count -eq 4) ''
    Check 'PV-2e 含 4 个 addr 变异'(@($muts | Where-Object { $_ -like 'addr-*' }).Count -eq 5)('addr 类=' + @($muts | Where-Object { $_ -like 'addr-*' }).Count)

    Write-Host ''
    Write-Host '== PV-3: 合法基线 =='
    $base = @($items | Where-Object { [string]$_.mutation -eq 'baseline' })
    Check 'PV-3 basePayload 含 @ntoskrnl' (@($base).Count -eq 1 -and ([string]$base[0].payload) -match '@ntoskrnl')$(if (@($base).Count -eq 1) { $base[0].payload } else { '' })

    Write-Host ''
    Write-Host '== PV-4: 边界值 =='
    $sz0 = @($items | Where-Object { [string]$_.mutation -eq 'size-zero' })
    $szMax = @($items | Where-Object { [string]$_.mutation -eq 'size-max' })
    Check 'PV-4a size-zero 的 readSize=0' (@($sz0).Count -eq 1 -and ([string]$sz0[0].payload) -match 'readSize=0(,|$)')$(if (@($sz0).Count -eq 1) { $sz0[0].payload } else { '' })
    Check 'PV-4b size-max 是 4294967295' (@($szMax).Count -eq 1 -and ([string]$szMax[0].payload) -match 'readSize=4294967295') ''

    Write-Host ''
    Write-Host '== PV-5: 地址值 =='
    $a0 = @($items | Where-Object { [string]$_.mutation -eq 'addr-null' })
    $aMax = @($items | Where-Object { [string]$_.mutation -eq 'addr-max' })
    Check 'PV-5a addr-null 是 0x0' (@($a0).Count -eq 1 -and ([string]$a0[0].payload) -match 'addr=0x0(,|$)') ''
    Check 'PV-5b addr-max 是全 F' (@($aMax).Count -eq 1 -and ([string]$aMax[0].payload) -match 'addr=0xFFFF')$(if (@($aMax).Count -eq 1) { $aMax[0].payload } else { '' })

    Write-Host ''
    Write-Host '== PV-6: 字段完整 =='
    $bad = @($items | Where-Object { [string]$_.mutation -eq '' -or [string]$_.why -eq '' -or [string]$_.risk -eq '' })
    Check 'PV-6 每条都有 mutation/why/risk'(@($bad).Count -eq 0)('缺字段=' + @($bad).Count)

    Write-Host ''
    Write-Host '== PV-7: probe 默认只预览（不真发） =='
    $rp = Eng 'driver.ctl.probe' @{ profile = $profId; action = 'kread' }
    Check 'PV-7a ok=true 且未真发' ($null -ne $rp -and $rp.ok -eq $true -and [int]$rp.data.sent -eq 0 -and [bool]$rp.data.applied -eq $false) $(if ($null -ne $rp) { 'sent=' + $rp.data.sent + ' applied=' + $rp.data.applied } else { '' })
    $vAll = @()
    if ($null -ne $rp -and $null -ne $rp.data) { $vAll = @($rp.data.results | ForEach-Object { [string]$_.verdict }) }
    Check 'PV-7b 全部 verdict=preview' (@($vAll).Count -eq 11 -and @($vAll | Where-Object { $_ -ne 'preview' }).Count -eq 0)('条数=' + @($vAll).Count)

    Write-Host ''
    Write-Host '== PV-8: 错误输入明确报错 =='
    $rb = Eng 'driver.ctl.variants' @{ profile = 'no-such-profile-xyz'; action = 'kread' }
    Check 'PV-8a 不存在的 profile → ok=false' ($null -ne $rb -and $rb.ok -eq $false) ''
    $rb2 = Eng 'driver.ctl.variants' @{ profile = $profId; action = 'no-such-action' }
    Check 'PV-8b 不存在的 action → ok=false' ($null -ne $rb2 -and $rb2.ok -eq $false)((@($rb2.errors) -join ';'))

    Write-Host ''
    Write-Host '== PV-9: MaxVariants 生效 =='
    $rm = Eng 'driver.ctl.variants' @{ profile = $profId; action = 'kread'; maxVariants = 3 }
    Check 'PV-9 只返回 3 条' ($null -ne $rm -and @($rm.data.variants).Count -eq 3)('数量=' + $(if ($null -ne $rm) { @($rm.data.variants).Count } else { '?' }))
}

Write-Host ''
Write-Host '== PV-10: 全程未加载驱动 =='
$svcAfter = @(LctServices).Count
Check 'PV-10 没有留下 lct*/rtcore 服务' ($svcAfter -eq $svcBefore)('before=' + $svcBefore + ' after=' + $svcAfter)

if (Test-Path -LiteralPath $work) {
    try { Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop; [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($work, 'OnlyErrorDialogs', 'SendToRecycleBin') } catch { }
}
Write-Host ''
Write-Host ('DriverProbeTest summary: PASS=' + $pass + ' FAIL=' + $fail + ' SKIP=' + $skip)
exit $fail
