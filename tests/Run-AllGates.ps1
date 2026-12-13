# LocalConfigTool - run EVERY acceptance gate, capturing stderr so failures are never hidden.
# (Lesson: an earlier gate run used `2>$null` and silently swallowed a real parse error.)
#
# 2026-12-02 改动：区分「跳过」与「通过」。
#   事故：DriverDisasmTest 因临时目录被提前删除，20+ 条断言从未执行，全部落到 [SKIP]，
#         而门禁只看 exit code -> 显示 PASS。断言没跑过 = 没有验证，不能算绿。
#   现在：有 [SKIP] 的门禁标 YELLOW（不直接算失败，但必须显式列出跳过的断言）。
#         加 -Strict 时 YELLOW 计入失败，用于「断言必须真跑」的场合。
#
# ASCII only on purpose. Exit code = fail count (+ yellow count when -Strict).
param([switch]$Strict)

$root = Split-Path -Parent $PSScriptRoot
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

# ---- temp bootstrap (2026-12-13): some hosts set TMP=C:\Temp, where csc/Add-Type
# cannot create DLLs (CS0016 access denied) and every Add-Type gate goes red for no reason.
try {
    $__lctTmp = Join-Path (Split-Path -Parent $PSScriptRoot) 'var\tmp'
    if (-not (Test-Path -LiteralPath $__lctTmp)) { $null = New-Item -ItemType Directory -Path $__lctTmp -Force }
    $env:TMP = $__lctTmp
    $env:TEMP = $__lctTmp
} catch { }
# -------------------------------------------------------------------------------
$gates = @(
    @{ name = 'Fix-Encoding'; file = 'tests\Fix-Encoding.ps1'; extra = @() },
    @{ name = 'Lint'; file = 'tests\Lint-PowerShell.ps1'; extra = @() },
    @{ name = 'SelfTest'; file = 'tests\SelfTest.ps1'; extra = @() },
    @{ name = 'ProcessTest'; file = 'tests\ProcessTest.ps1'; extra = @() },
    @{ name = 'WdacTest'; file = 'tests\WdacTest.ps1'; extra = @() },
    @{ name = 'DriverTest'; file = 'tests\DriverTest.ps1'; extra = @() },
    @{ name = 'DriverProfileTest'; file = 'tests\DriverProfileTest.ps1'; extra = @() },
    @{ name = 'DriverFixTest'; file = 'tests\DriverFixTest.ps1'; extra = @() },
    @{ name = 'DriverMapTest'; file = 'tests\DriverMapTest.ps1'; extra = @() },
    @{ name = 'CapabilityTest'; file = 'tests\CapabilityTest.ps1'; extra = @() },
    @{ name = 'AiTest'; file = 'tests\AiTest.ps1'; extra = @() },
    @{ name = 'AiFlowTest'; file = 'tests\AiFlowTest.ps1'; extra = @() },
    @{ name = 'AiTranslateTest'; file = 'tests\AiTranslateTest.ps1'; extra = @() },
    @{ name = 'AiCloudTest'; file = 'tests\AiCloudTest.ps1'; extra = @() },
    @{ name = 'SamplesTest'; file = 'tests\SamplesTest.ps1'; extra = @() },
    @{ name = 'DriverOpsTest'; file = 'tests\DriverOpsTest.ps1'; extra = @() },
    @{ name = 'DriverBatchTest'; file = 'tests\DriverBatchTest.ps1'; extra = @() },
    @{ name = 'DriverAccuracyTest'; file = 'tests\DriverAccuracyTest.ps1'; extra = @() },
    @{ name = 'DriverProbeTest'; file = 'tests\DriverProbeTest.ps1'; extra = @() },
    @{ name = 'DriverVmTest'; file = 'tests\DriverVmTest.ps1'; extra = @() },
    @{ name = 'DriverDisasmTest'; file = 'tests\DriverDisasmTest.ps1'; extra = @() },
    @{ name = 'CtlSimplifyTest'; file = 'tests\CtlSimplifyTest.ps1'; extra = @() },
    @{ name = 'Lint-Plugin'; file = 'tests\Lint-Plugin.ps1'; extra = @() },
    @{ name = 'PluginSdkTest'; file = 'tests\PluginSdkTest.ps1'; extra = @() },
    @{ name = 'Fix-Encoding (final)'; file = 'tests\Fix-Encoding.ps1'; extra = @() }
)
$fails = 0
$pass = 0
$yellow = 0
$yellowNotes = @()

foreach ($g in $gates) {
    $script = Join-Path $root $g.file
    if (-not (Test-Path -LiteralPath $script)) { Write-Host ('  [SKIP] ' + $g.name + '  (not present yet)'); continue }
    $errFile = Join-Path $env:TEMP ('lct-gate-' + $g.name + '.err')
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script) + @($g.extra)
    $out = & $psExe @a 2> $errFile
    $code = $LASTEXITCODE
    $last = ''
    $hit = @($out | Where-Object { $_ -match 'Fix-Encoding:|Lint-PowerShell:|SelfTest:|ProcessTest|WdacTest|Lint-Plugin|PluginSdkTest|^OK' })
    if (@($hit).Count -gt 0) { $last = $hit[-1] }

    # 统计「断言从未执行」的数量：SKIP 行。
    $skipLines = @($out | Where-Object { $_ -match '\[SKIP\]' })
    $skipCount = $skipLines.Count

    $tag = 'FAIL'
    if ($code -eq 0) {
        if ($skipCount -gt 0) { $tag = 'YELLOW'; $yellow++ ; $yellowNotes += ($g.name + '=' + $skipCount) }
        else { $tag = 'PASS'; $pass++ }
    } else {
        $fails++
    }
    Write-Host ('  [{0}] {1,-14} exit={2,-4} skip={3,-3} {4}' -f $tag, $g.name, $code, $skipCount, $last)

    if ($skipCount -gt 0) {
        @($skipLines | Select-Object -First 4) | ForEach-Object { Write-Host ('        skip| ' + ($_ -replace '^\s+', '')) }
        if ($skipCount -gt 4) { Write-Host ('        skip| ... 共 ' + $skipCount + ' 条') }
    }

    # 失败时把测试自己打印的 [FAIL] 行也带出来（否则只看 stderr，断言级信息全丢）
    if ($code -ne 0) {
        $failLines = @($out | Where-Object { $_ -match '\[FAIL\]' })
        if ($failLines.Count -gt 0) {
            @($failLines | Select-Object -First 6) | ForEach-Object { Write-Host ('        fail| ' + ($_ -replace '^\s+', '')) }
            if ($failLines.Count -gt 6) { Write-Host ('        fail| ... 共 ' + $failLines.Count + ' 条') }
        }
    }

    if ($code -ne 0) {
        $txt = ''
        if (Test-Path -LiteralPath $errFile) { $txt = (Get-Content -LiteralPath $errFile -Raw -ErrorAction SilentlyContinue) }
        if ($txt) {
            $errs = @([regex]::Matches($txt, '<S S="Error">(.*?)</S>') | ForEach-Object { ($_.Groups[1].Value -replace '_x000D__x000A_', '') })
            if (@($errs).Count -eq 0) { $errs = @(($txt -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -First 8) }
            @($errs) | Select-Object -First 6 | ForEach-Object { Write-Host ('        err| ' + $_) }
        }
    }
}

Write-Host ('Run-AllGates: PASS=' + $pass + ' YELLOW=' + $yellow + ' FAIL=' + $fails)
if ($yellow -gt 0) {
    Write-Host ('  YELLOW = 有断言被跳过（从未执行），不算通过：' + ($yellowNotes -join ', '))
    if (-not $Strict) { Write-Host '  （加 -Strict 可让 YELLOW 也计入失败）' }
}
$exitCode = $fails
if ($Strict) { $exitCode = $fails + $yellow }
exit $exitCode
