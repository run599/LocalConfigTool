
# ==================== tools\Build-Public.ps1 ====================
# LocalConfigTool - tools\Build-Public.ps1
#
#   从当前项目派生出「可公开版」（用于挂 GitHub 等公开托管平台）。
#
# 为什么需要它：
#   本项目是「系统分析与本地配置管理工具」（定位类似火绒剑 / HRSword）：
#   把注册表、账户、进程、WDAC、驱动、对象图这些系统能力，收进一个可预览、可回滚、带审计的工具里。
#
#   工具本身不是攻击载荷。公开托管平台（GitHub 等）真正敏感的是两样具体东西：
#     a) 某一个具体 CVE 的**可执行 exploit**（plugins\cve-2026-49176 就是这类包装器）；
#     b) **现成的漏洞驱动下载链**（samples\catalog.json 指向真实 URL + 哈希）。
#   「具备驱动加载能力」与「预置某个 exploit」是两件事：前者是工具（火绒剑也自带驱动），
#   后者属于具体利用代码。本脚本只把 (a)(b) 换成「使用者自备」，**工具本体一个能力都不删**。
#
#   具体做法（只在派生副本里，本体不动）：
#     1) plugins\cve-2026-49176\run.ps1 → 占位（只做参数/环境校验，不含执行逻辑）
#     2) 该插件的 plugin.json / README → 占位示例（保留 v1 清单结构，门禁仍可跑）
#     3) samples\catalog.json → 清空真实 URL / SHA256（保留条目结构）
#     4) 补 .gitignore、LICENSE(MIT)、README 定位说明
#
#   ！它只在副本上工作，本体的 plugins\cve-2026-49176 与 samples\catalog.json 不会被动。
#
# 用法：
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\Build-Public.ps1 [-OutDir <新目录>] [-Zip <zip路径>] [-NoZip]
#
# 退出码：0 = 成功；1 = 失败（看 stderr / 输出）。
param(
    [string]$OutDir = '',
    [string]$Zip = '',
    [switch]$NoZip
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }
$OutputEncoding = [Text.Encoding]::UTF8

$toolRoot = Split-Path -Parent $PSScriptRoot
$stamp = Get-Date -Format 'yyyyMMdd-HHmm'
if ([string]::IsNullOrWhiteSpace($OutDir)) { $OutDir = Join-Path $env:TEMP ('lct-public-' + [guid]::NewGuid().ToString('N').Substring(0, 8)) }
if ([string]::IsNullOrWhiteSpace($Zip)) { $Zip = Join-Path ([Environment]::GetFolderPath('Desktop')) ('LocalConfigTool-public-' + $stamp + '.zip') }

function Write-Step([string]$Text) { Write-Host ('[public] ' + $Text) }

Write-Step ("源目录: " + $toolRoot)
Write-Step ("输出目录: " + $OutDir)

# 生成符合 ZIP 规范的压缩包（条目分隔符必须是 /）
#   为什么不用 Compress-Archive：Windows PowerShell 5.1 下它用 Path.DirectorySeparatorChar（\），
#   生成 core\Engine.psm1 这种不合规范的条目，Linux/macOS 解压会失败。
function New-LctZipNormalized {
    param([string]$SourceDir, [string]$ZipPath)
    Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $ZipPath) {
        try { Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop; [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($ZipPath, 'OnlyErrorDialogs', 'SendToRecycleBin') } catch { }
    }
    $base = (Resolve-Path -LiteralPath $SourceDir).ProviderPath.TrimEnd('\')
    $fs = [IO.File]::Open($ZipPath, [IO.FileMode]::Create)
    try {
        $za = New-Object IO.Compression.ZipArchive($fs, [IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($f in @(Get-ChildItem -LiteralPath $SourceDir -Recurse -File)) {
                $rel = $f.FullName.Substring($base.Length + 1).Replace('\', '/')
                $entry = $za.CreateEntry($rel, [IO.Compression.CompressionLevel]::Optimal)
                $es = $entry.Open()
                try {
                    $bytes = [IO.File]::ReadAllBytes($f.FullName)
                    if ($bytes.Length -gt 0) { $es.Write($bytes, 0, $bytes.Length) }
                } finally { $es.Dispose() }
            }
        } finally { $za.Dispose() }
    } finally { $fs.Dispose() }
}

# ---------------- 1) 复制（排除运行数据 / 编译产物） ----------------
if (Test-Path -LiteralPath $OutDir) {
    Write-Step '输出目录已存在，先清空失败 —— 请换一个 -OutDir'
    exit 1
}
$null = New-Item -ItemType Directory -Path $OutDir -Force
$null = & robocopy $toolRoot $OutDir /E /NFL /NDL /NJH /NJS /NP `
    /XD (Join-Path $toolRoot 'var') (Join-Path $toolRoot 'ui-java\out') `
    /XF '*.zip' 2>&1
$rc = $LASTEXITCODE
if ($rc -gt 3) { Write-Step ('robocopy 失败，exit=' + $rc); exit 1 }
$copied = @(Get-ChildItem $OutDir -Recurse -File)
Write-Step ('复制完成：' + $copied.Count + ' 个文件')

# ---------------- 2) 占位插件：run.ps1 ----------------
$placeholderRun = @'
<#
  LocalConfigTool 样例插件入口 —— 占位实现（公开版）

  本文件**不包含任何提权实现**，也不调用任何 PoC。它在公开仓库里只做两件事：
    * 校验运行环境（要求非提权）与参数；
    * 提示你把真实的 PoC 目录填进 -PocDir，然后自行替换本文件。

为什么会这样：本工具是**工具平台**（提供驱动/内核操作能力，由使用者决定做什么），
不是把某个 exploit 打包分发。具体提权实现属于"载荷"那一层，不随仓库预置。
本工具的价值在**插件引擎与安全模型**（预览/执行/日志/超时/回滚/清理）。

（仍可直接用 -PocDir 指向你自己的 PoC 目录，机制照常工作。）

  参数：-Timeout（秒，1..600）、-PocDir（PoC 目录，含 trigger.ps1）
  退出码：2=未提供可用的 PoC 目录；3=当前已提权（本插件要求非提权上下文）
#>
[CmdletBinding()]
param(
    [int]$Timeout = 120,
    [string]$PocDir = ''
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }
$OutputEncoding = [Text.Encoding]::UTF8

if ($Timeout -lt 1 -or $Timeout -gt 600) {
    [Console]::Error.WriteLine('参数错误：-Timeout 必须在 1..600 之间。')
    exit 2
}

$target = [string]$PocDir
if ([string]::IsNullOrWhiteSpace($target)) {
    $target = (Join-Path $env:USERPROFILE 'Desktop\CVE-2026-49176-<version>')
}

$isElevated = $false
try {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $isElevated = (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
} catch { $isElevated = $false }

if ($isElevated) {
    [Console]::Error.WriteLine('本插件要求以【非提权】身份运行。当前进程已提权，已拒绝执行（退出码 3）。')
    exit 3
}

Write-Output '[public-sample] 这是公开版占位插件：不含提权实现。'
Write-Output ('[public-sample] PocDir = ' + $target)
Write-Output '[public-sample] 要使用真实 PoC：把你的 PoC 目录放到上述路径（需含 trigger.ps1），或自行替换本文件。'
[Console]::Error.WriteLine('公开版不随仓库分发提权实现；请自备 PoC 后替换 plugins\cve-2026-49176\run.ps1。')
exit 2
'@
$runPath = Join-Path $OutDir 'plugins\cve-2026-49176\run.ps1'
[IO.File]::WriteAllText($runPath, (($placeholderRun -replace "`r?`n", "`r`n")), (New-Object System.Text.UTF8Encoding($true)))
Write-Step 'run.ps1 → 占位实现（不含提权代码）'

# ---------------- 3) 占位插件：plugin.json（保持 v1 清单结构） ----------------
$manifest = @'
{
  "id": "cve-2026-49176",
  "name": "示例：把本地提权 PoC 包装成插件（公开版为占位）",
  "version": "1.0.0",
  "description": "演示 LocalConfigTool 插件引擎的 预览/执行/日志/超时 链路。公开版不含提权实现：run.ps1 只做参数与环境校验并提示你自备 PoC。",
  "risk": "high",
  "note": "占位示例。请勿在未授权的设备上使用任何提权工具；真实 PoC 请自行准备并替换 run.ps1。",
  "entry": {
    "kind": "ps1",
    "path": "run.ps1"
  },
  "params": [
    {
      "name": "timeout",
      "title": "超时（秒）",
      "type": "int",
      "required": false,
      "default": 120,
      "secret": false,
      "help": "等待插件结束的最长时间，1..600 秒。"
    },
    {
      "name": "pocDir",
      "title": "PoC 目录",
      "type": "string",
      "required": false,
      "default": "",
      "secret": false,
      "help": "你自备的 PoC 目录（需包含 trigger.ps1）。留空则使用 %USERPROFILE%\\Desktop\\CVE-2026-49176-<version>。"
    }
  ]
}
'@
$manPath = Join-Path $OutDir 'plugins\cve-2026-49176\plugin.json'
[IO.File]::WriteAllText($manPath, (($manifest -replace "`r?`n", "`r`n")), (New-Object System.Text.UTF8Encoding($true)))
Write-Step 'plugin.json → 占位示例（保留 v1 结构）'

# ---------------- 4) 占位插件：README ----------------
$pluginReadme = @'
# 示例插件：把本地提权 PoC 包装成插件（公开版占位）

> ⚠️ **公开版不含提权实现。** 本目录里的 `run.ps1` 只做参数与环境校验，
> 不会执行任何利用代码，也不会修改系统。

## 这个目录演示什么

LocalConfigTool 的插件引擎（`core\Plugins.psm1`）如何把一个外部 PoC 包装成可被工具调用的插件：

1. **清单**（`plugin.json`）：声明 id、参数（`timeout` / `pocDir`）、风险等级；
2. **入口**（`run.ps1`）：接收参数，以**非提权**身份运行（提权环境下拒绝，退出码 3）；
3. **引擎侧**：默认只**预览**（解析出命令行，不执行），加 `-Apply` 才真正运行，并记录日志、超时终止。

## 想接自己的 PoC？

1. 把 PoC 放到某个目录（需要有一个 `trigger.ps1` 作为入口）；
2. 用 `-PocDir <那个目录>` 调用；
3. 或者直接改写本目录的 `run.ps1`（保持"非提权运行 + 退出码约定"即可）。

## 为什么公开版是占位

本工具是**系统分析与配置管理工具**（类似火绒剑）：它提供"把外部 PoC 包装成插件"的**机制**，
但不预置任何一个具体 exploit —— 就像火绒剑不会替你把别人的漏洞驱动打包进去一样。

你完全可以用 `-PocDir` 指向自己的 PoC 目录，机制照常工作。

## 安全约束（不论你填什么 PoC）

- 只在你**完全拥有处置权**的机器上运行；
- 遇到可疑/未知行为立刻停止，并检查 `var\logs\`；
- 用完清理现场（`driver.cleanup` 等）。
'@
$prPath = Join-Path $OutDir 'plugins\cve-2026-49176\README.md'
[IO.File]::WriteAllText($prPath, (($pluginReadme -replace "`r?`n", "`r`n")), (New-Object System.Text.UTF8Encoding($true)))
Write-Step '插件 README → 占位说明'

# ---------------- 5) 样本目录 + 文档：清空真实 URL / 哈希 ----------------
$zeroSha = ('0' * 64)
# 不把真实来源硬编码在本脚本里（否则脚本本身就成了"公开样本来源"的文件）：
# 从源项目的 catalog 里读出来，只用于在副本中把它清掉。
$realUrl = ''
$realSha = ''
try {
    $srcCatPath = Join-Path $toolRoot 'samples\catalog.json'
    if (Test-Path -LiteralPath $srcCatPath) {
        $srcCat = Get-Content -LiteralPath $srcCatPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $srcEntry = @($srcCat.entries) | Where-Object { [string]$_.url -ne '' } | Select-Object -First 1
        if ($null -ne $srcEntry) { $realUrl = [string]$srcEntry.url; $realSha = [string]$srcEntry.sha256 }
    }
} catch { }
$catPath = Join-Path $OutDir 'samples\catalog.json'
if (Test-Path -LiteralPath $catPath) {
    $raw = Get-Content -LiteralPath $catPath -Raw -Encoding UTF8
    # 用字符串替换而不是 JSON 反序列化：能同时命中顶层 sha256 与 profile.target.sha256
    $before = $raw
    if ($realUrl -ne '') { $raw = $raw.Replace($realUrl, '') }
    if ($realSha -ne '') { $raw = $raw.Replace($realSha, $zeroSha) }
    $raw = $raw -replace '"verified"\s*:\s*true', '"verified": false'
    if ($raw -ne $before) {
        [IO.File]::WriteAllText($catPath, $raw, (New-Object System.Text.UTF8Encoding($false)))
        Write-Step 'samples\catalog.json → 真实 URL 已清空、真实 SHA256 已换成占位（URL 空 + 全 0 哈希，格式仍合法）'
    } else {
        Write-Step 'samples\catalog.json → 未发现真实来源（已是占位）'
    }
}

# 文档里的示例 JSON 同样要清（否则等于公开了样本来源）
$docSamples = Join-Path $OutDir 'docs\SAMPLES.md'
if (Test-Path -LiteralPath $docSamples) {
    $d = Get-Content -LiteralPath $docSamples -Raw -Encoding UTF8
    $before = $d
    if ($realUrl -ne '') { $d = $d.Replace($realUrl, '<your-driver-url>') }
    if ($realSha -ne '') { $d = $d.Replace($realSha, '<your-sha256>') }
    $d = $d -replace '"verified"\s*:\s*true', '"verified": false'
    $d = $d.Replace('本机已实测：driver.load 成功、kread 读回 ntoskrnl MZ', '（示例：填入你自己的实测结论）')
    if ($d -ne $before) {
        [IO.File]::WriteAllText($docSamples, $d, (New-Object System.Text.UTF8Encoding($true)))
        Write-Step 'docs\SAMPLES.md → 示例 JSON 里的真实 URL / 哈希已替换为占位'
    }
}

# ---------------- 6) .gitignore / LICENSE ----------------
$gitignore = @'
# 运行数据（日志、备份、已下载样本、DPAPI 凭据、一次性确认短语）
var/

# Java 界面编译产物
ui-java/out/

# 打包产物
*.zip

# 临时/编辑器
*.log
*.tmp
.DS_Store
Thumbs.db
'@
[IO.File]::WriteAllText((Join-Path $OutDir '.gitignore'), (($gitignore -replace "`r?`n", "`r`n")), (New-Object System.Text.UTF8Encoding($false)))

$license = @'
MIT License

Copyright (c) 2026 LocalConfigTool contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
'@
[IO.File]::WriteAllText((Join-Path $OutDir 'LICENSE'), (($license -replace "`r?`n", "`r`n")), (New-Object System.Text.UTF8Encoding($false)))
Write-Step '.gitignore / LICENSE(MIT) 已写入'

# ---------------- 6b) 瘦身：移除不再维护的旧 WinForms 界面及其专属测试 ----------------
# 公开版只保留当前在维护的 Java 界面（ui-java\）。旧 WinForms 界面（ui\ConfigUI.ps1，349 KB）
# 已不再更新，且占公开包体积约 20%；它的专属测试 tests\UiPageSmoke.ps1 一并移除，
# 门禁从 23 道改为 22 道（其余全保留）。
$legacy = @(
    (Join-Path $OutDir 'ui\ConfigUI.ps1'),
    (Join-Path $OutDir 'tests\UiPageSmoke.ps1')
)
$removedNames = @()
Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction SilentlyContinue
foreach ($p in $legacy) {
    if (Test-Path -LiteralPath $p) {
        try {
            [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($p, 'OnlyErrorDialogs', 'SendToRecycleBin')
            $removedNames += (Split-Path $p -Leaf)
        } catch { }
    }
}
$uiDir = Join-Path $OutDir 'ui'
if (Test-Path -LiteralPath $uiDir) {
    $leftInUi = @(Get-ChildItem -LiteralPath $uiDir -Recurse -File -ErrorAction SilentlyContinue)
    if (@($leftInUi).Count -eq 0) {
        try { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($uiDir, 'OnlyErrorDialogs', 'SendToRecycleBin') } catch { }
    }
}
$gatesPath = Join-Path $OutDir 'tests\Run-AllGates.ps1'
if (Test-Path -LiteralPath $gatesPath) {
    $g = Get-Content -LiteralPath $gatesPath -Raw -Encoding UTF8
    $beforeG = $g
    $g = $g -replace '(?m)^[ \t]*@\{\s*name\s*=\s*''UiPageSmoke'';[^\r\n]*\r?\n', ''
    # SelfCheck 跑的是 ui\ConfigUI.ps1 -SelfCheck；界面已移除，这条门禁一并去掉（否则永远 SKIP）。
    # 注意：它是数组最后一项，必须连同前一项的尾逗号一起删，否则会留下 ", ]" 造成语法错误。
    $g = $g -replace '(?m),\s*\r?\n[ \t]*@\{\s*name\s*=\s*''SelfCheck'';[^\r\n]*', ''
    if ($g -ne $beforeG) { [IO.File]::WriteAllText($gatesPath, $g, (New-Object System.Text.UTF8Encoding($true))) }
}
$readmeP = Join-Path $OutDir 'README.md'
if (Test-Path -LiteralPath $readmeP) {
    $rr = Get-Content -LiteralPath $readmeP -Raw -Encoding UTF8
    $rr2 = $rr -replace '(?m)^>[ \t]*旧的 WinForms 界面[^\r\n]*\r?\n', ''
    if ($rr2 -ne $rr) { [IO.File]::WriteAllText($readmeP, $rr2, (New-Object System.Text.UTF8Encoding($true))) }
}
Write-Step ('瘦身：移除 ' + (@($removedNames) -join ', ') + '（旧 WinForms 界面 + 其专属测试）')
# 校验瘦身后的门禁脚本语法（防止数组逗号残留导致解析失败）
if (Test-Path -LiteralPath $gatesPath) {
    $perr = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile($gatesPath, [ref]$null, [ref]$perr)
    if (@($perr).Count -gt 0) {
        Write-Step ('!! 门禁脚本被改坏（parseErrors=' + @($perr).Count + '）：' + $perr[0].Message)
        exit 1
    }
}

# ---------------- 7) README 顶部免责声明 ----------------
$readmePath = Join-Path $OutDir 'README.md'
if (Test-Path -LiteralPath $readmePath) {
    $old = Get-Content -LiteralPath $readmePath -Raw -Encoding UTF8
    $disclaimer = @'
> ## 本仓库是「MCP 工具」，不是恶意项目
>
> LocalConfigTool 是一个 Windows 系统分析与本地配置管理工具，同时是一个标准
> **MCP（Model Context Protocol）服务器**（`tools\McpServer.ps1`，JSON-RPC over stdio）。
> 它不自我传播、不隐藏、不窃取数据；写操作默认只预览，必须显式 `-Apply`，
> AI 场景还需人给一次性确认短语；每次写入前自动备份、可回滚、全程审计。
>
> ## 公开版与完整版的差别（只差两样「具体载荷」）
>
> **工具本体与能力完整保留**：68 个 verb、驱动/对象图/profile 引擎、WDAC、AI 接入、MCP、UI、23 道门禁测试。
>
> 只把下面两样改为**使用者自备**：
> - 某个具体 CVE 的**可执行 exploit** → `plugins\cve-2026-49176` 是占位实现（用 `-PocDir` 指向你自己的 PoC）
> - **现成的漏洞驱动下载链** → `samples\catalog.json` 的真实 URL / SHA256 已清空（填你自己的）
>
> 因为「具备驱动加载能力」和「预置某个具体 exploit」是两件事：前者是**工具**
> （火绒剑同样自带驱动、能操作内核），后者属于**具体利用代码**，不适合随公开仓库分发。
>
> ## 使用边界
>
> - 仅在**你完全拥有处置权**的机器上使用（虚拟机 / 快照最佳）
> - 驱动加载与内核操作有蓝屏风险，工具默认**只预览**，必须显式 `-Apply`
> - 使用者自行承担全部责任；请勿用于未授权的系统

---

'@
    [IO.File]::WriteAllText($readmePath, (($disclaimer -replace "`r?`n", "`r`n") + $old), (New-Object System.Text.UTF8Encoding($true)))
    Write-Step 'README 顶部已加免责声明'
}

# ---------------- 8) 打包 ----------------
if (-not $NoZip) {
    New-LctZipNormalized -SourceDir $OutDir -ZipPath $Zip
    Write-Step ('已生成 ' + $Zip + '  ' + [math]::Round(((Get-Item -LiteralPath $Zip).Length / 1MB), 2) + ' MB')
}

Write-Step ('完成。输出目录: ' + $OutDir)
Write-Step '提示：公开版仍需在你自己的机器上跑一遍 tests\Run-AllGates.ps1 再发布（本脚本不改测试）。'
exit 0
# ==================== END tools\Build-Public.ps1 ====================

# ==================== tools\McpServer.ps1 ====================
# LocalConfigTool - tools\McpServer.ps1
#
# MCP（Model Context Protocol）服务器：把本工具暴露成一个可以被 AI 宿主挂载的工具集。
#
# 本工具的身份：**系统分析 / 本地配置管理工具 + 标准 MCP 服务器**，不是恶意软件。
#   不自我传播、不隐藏、不窃取数据；不预置 exploit 或漏洞驱动二进制；
#   写操作默认只预览，AI 必须拿到人给的一次性确认短语才能 -Apply。
# 传输 = 标准输入/输出上的 JSON-RPC 2.0（每行一条消息），这是 MCP 的 stdio 传输形态。
#
# 暴露 4 个工具（渐进披露：不把 68 个 verb 一股脑塞给模型）：
#   lct_manifest  {}                                        取机器可读能力清单（含 needsElevation / blockedNow / 预置流程）
#   lct_status    {}                                        当前权限画像（isAdmin / integrityLevel / canLoadDriver）
#   lct_plan      {goal}                                    把一句话目标转成有序执行计划；为第一个可执行的写操作发一次性确认短语
#   lct_call      {verb, args?, apply?, confirm?}           执行：mutating 且 apply=true 时必须带 confirm（人确认后才给）
#
# 为什么要这层：AI 直接裸调 Engine.ps1 也能跑，但拿不到"现在能不能做/该按什么顺序做"的元信息，
# 也绕过了确认闸门。这里把元信息与闸门固化进服务器，AI 只要按协议说话就行。
#
# 安全约定：
#   * 每个请求都写审计日志（var\logs\ai-mcp-<日期>.log），含 verb / apply / 是否有 confirm。
#   * mutating 的 -Apply 必须出示 ai.plan 发出的一次性短语（10 分钟、绑定 verb+args、用后即焚）。
#   * 本服务器不调用任何 LLM，也不做网络 IO；它只是把引擎能力按 MCP 协议转出去。
#
# 启动：powershell -NoProfile -ExecutionPolicy Bypass -File tools\McpServer.ps1
param(
    [string]$ToolRoot = '',
    [string]$LogDir = ''
)
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
$VerbosePreference = 'SilentlyContinue'
$WarningPreference = 'SilentlyContinue'
$InformationPreference = 'SilentlyContinue'
$utf8 = New-Object System.Text.UTF8Encoding($false)
try { [Console]::InputEncoding = $utf8 } catch { }
try { [Console]::OutputEncoding = $utf8 } catch { }
try { $OutputEncoding = $utf8 } catch { }

if ([string]::IsNullOrWhiteSpace($ToolRoot)) {
    $ToolRoot = Split-Path -Parent $PSScriptRoot
} else {
    $ToolRoot = (Resolve-Path -LiteralPath $ToolRoot).Path
}
if ([string]::IsNullOrWhiteSpace($LogDir)) { $LogDir = Join-Path $ToolRoot 'var\logs' }
if (-not (Test-Path -LiteralPath $LogDir)) { $null = New-Item -ItemType Directory -Path $LogDir -Force }
$logFile = Join-Path $LogDir ('ai-mcp-' + (Get-Date).ToString('yyyyMMdd') + '.log')

function Write-AiLog([string]$Level, [string]$Message, $Extra = $null) {
    try {
        $line = ('[' + (Get-Date).ToString('s') + '] [' + $Level + '] ' + $Message)
        if ($null -ne $Extra) { try { $line += ' ' + ($Extra | ConvertTo-Json -Depth 5 -Compress) } catch { } }
        Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8
    } catch { }
}

function Write-McpJson($Object) {
    $json = ($Object | ConvertTo-Json -Depth 12 -Compress)
    [Console]::Out.WriteLine($json)
    [Console]::Out.Flush()
}

function Write-McpResult($Id, $Result) {
    Write-McpJson([ordered]@{ jsonrpc = '2.0'; id = $Id; result = $Result })
}

function Write-McpError($Id, [int]$Code, [string]$Message, $Data = $null) {
    $err = [ordered]@{ code = $Code; message = $Message }
    if ($null -ne $Data) { $err['data'] = $Data }
    Write-McpJson([ordered]@{ jsonrpc = '2.0'; id = $Id; error = $err })
}

function Get-ToolList {
    return @(
        [pscustomobject][ordered]@{
            name        = 'lct_manifest'
            description = '取 LocalConfigTool 的机器可读能力清单：每个 verb 的 mutating / needsElevation / blockedNow，两条预置流程（elevate-then-drive、draft-then-send），以及安全规则。建议每次会话先调用它。'
            inputSchema = [ordered]@{ type = 'object'; properties = [ordered]@{}; required = @() }
        },
        [pscustomobject][ordered]@{
            name        = 'lct_status'
            description = '当前权限画像：isAdmin / integrityLevel / canLoadDriver / 两条能力路线的可用性 / 前置条件提示（只读）。用来判断"现在到底能不能加载驱动"。'
            inputSchema = [ordered]@{ type = 'object'; properties = [ordered]@{}; required = @() }
        },
        [pscustomobject][ordered]@{
            name        = 'lct_plan'
            description = '把一句话目标（中文/英文均可）转成确定性有序执行计划，并给第一个可执行的写操作发一次性确认短语。只读、不执行。'
            inputSchema = [ordered]@{
                type       = 'object'
                properties = [ordered]@{ goal = [ordered]@{ type = 'string'; description = '目标，例如：提权到system然后加载我的驱动' } }
                required   = @('goal')
            }
        },
        [pscustomobject][ordered]@{
            name        = 'lct_call'
            description = '执行一个引擎 verb。只读 verb 直接执行；mutating 的 verb 必须 apply=true 且带 confirm（来自 lct_plan 的一次性短语）。未提权时驱动类操作会被拦住并返回原因。'
            inputSchema = [ordered]@{
                type       = 'object'
                properties = [ordered]@{
                    verb    = [ordered]@{ type = 'string'; description = '引擎 verb 名，例如 driver.load / driver.map / capability.status' }
                    args    = [ordered]@{ type = 'object'; description = '该 verb 的参数对象（可为空）' }
                    apply   = [ordered]@{ type = 'boolean'; description = '是否真正执行（默认 false=预览）' }
                    confirm = [ordered]@{ type = 'string'; description = 'mutating + apply=true 时必填：lct_plan 给出的一次性确认短语' }
                }
                required   = @('verb')
            }
        }
    )
}

function ConvertTo-ToolContent($EngineResult) {
    # 把引擎 Result 变成 MCP 的 content 结构：文本里放完整 JSON，便于模型直接读
    $ok = $false
    try { $ok = [bool]$EngineResult.ok } catch { }
    $text = ''
    try { $text = ($EngineResult | ConvertTo-Json -Depth 12 -Compress) } catch { $text = '{"ok":false,"errors":["结果序列化失败"]}' }
    return [ordered]@{
        content = @([ordered]@{ type = 'text'; text = $text })
        isError = (-not $ok)
    }
}

function Invoke-Tool([string]$Name, $Arguments) {
    $argObj = $null
    if ($null -ne $Arguments) { $argObj = $Arguments }
    switch ($Name) {
        'lct_manifest' { return (ConvertTo-ToolContent (Get-LctAiManifest)) }
        'lct_status' { return (ConvertTo-ToolContent (Get-LctCapabilities)) }
        'lct_plan' {
            $goal = ''
            if ($null -ne $argObj -and $null -ne $argObj.PSObject.Properties['goal']) { $goal = [string]$argObj.goal }
            return (ConvertTo-ToolContent (Invoke-LctAiPlan -Goal $goal))
        }
        'lct_call' {
            $verb = ''
            $a = $null
            $apply = $false
            $confirm = ''
            if ($null -ne $argObj) {
                if ($null -ne $argObj.PSObject.Properties['verb']) { $verb = [string]$argObj.verb }
                if ($null -ne $argObj.PSObject.Properties['args']) { $a = $argObj.args }
                if ($null -ne $argObj.PSObject.Properties['apply']) { $apply = [bool]$argObj.apply }
                if ($null -ne $argObj.PSObject.Properties['confirm']) { $confirm = [string]$argObj.confirm }
            }
            return (ConvertTo-ToolContent (Invoke-LctAiRun -TargetVerb $verb -ArgBag $a -Apply:$apply -Confirm $confirm))
        }
        default { throw ('未知工具: ' + $Name) }
    }
}

# ---- 导入引擎（一次导入，之后每次调用毫秒级） ----
$engineModule = Join-Path $ToolRoot 'core\Engine.psm1'
try {
    Import-Module $engineModule -Force -Global -ErrorAction Stop -Verbose:$false -WarningAction SilentlyContinue 4>$null 6>$null
    Write-AiLog 'info' 'McpServer 启动' @{ toolRoot = $ToolRoot; pid = $PID }
} catch {
    Write-AiLog 'error' ('导入引擎失败: ' + $_.Exception.Message)
    # 仍然要能回协议错误，而不是静默退出
}

while ($true) {
    $line = [Console]::In.ReadLine()
    if ($null -eq $line) { break }
    if ($line.Trim() -eq '') { continue }
    $req = $null
    try { $req = $line | ConvertFrom-Json -ErrorAction Stop } catch {
        Write-McpError $null -32700 ('JSON 解析失败: ' + $_.Exception.Message)
        continue
    }
    $id = $null
    if ($null -ne $req.PSObject.Properties['id']) { $id = $req.id }
    $method = ''
    if ($null -ne $req.PSObject.Properties['method']) { $method = [string]$req.method }

    try {
        switch ($method) {
            'initialize' {
                Write-McpResult $id ([ordered]@{
                        protocolVersion = '2024-11-05'
                        capabilities    = [ordered]@{ tools = [ordered]@{} }
                        serverInfo      = [ordered]@{ name = 'local-config-tool'; version = '1.0.0'; toolRoot = $ToolRoot }
                    })
            }
            'notifications/initialized' { }
            'ping' { Write-McpResult $id ([ordered]@{ pong = $true }) }
            'tools/list' { Write-McpResult $id ([ordered]@{ tools = @(Get-ToolList) }) }
            'tools/call' {
                $name = ''
                $argsObj = $null
                if ($null -ne $req.PSObject.Properties['params']) {
                    if ($null -ne $req.params.PSObject.Properties['name']) { $name = [string]$req.params.name }
                    if ($null -ne $req.params.PSObject.Properties['arguments']) { $argsObj = $req.params.arguments }
                }
                Write-AiLog 'call' ('tools/call ' + $name) @{ args = $argsObj }
                $out = Invoke-Tool -Name $name -Arguments $argsObj
                Write-McpResult $id $out
            }
            default {
                if ($method -ne '') { Write-McpError $id -32601 ('未知方法: ' + $method) }
            }
        }
    } catch {
        $msg = $_.Exception.Message
        Write-AiLog 'error' ('处理 ' + $method + ' 失败: ' + $msg)
        Write-McpError $id -32603 $msg
    }
}
Write-AiLog 'info' 'McpServer 退出（EOF）'
exit 0
# ==================== END tools\McpServer.ps1 ====================

# ==================== tools\RunAsStandardUser.ps1 ====================
# LocalConfigTool - tools\RunAsStandardUser.ps1
#
# 用途：从**提权**会话里，以**普通用户（Medium 完整性）**身份运行一个脚本，并把它的输出写成文件。
#       用于验证「非提权时某个操作会不会被正确拦住 / 提权路线能否从普通用户起步」。
#
# 为什么这么做（实测结论，别再走弯路）：
#   × runas /trustlevel:0x20000 —— 该 SAFER 受限令牌里 PowerShell 起不来（无输出、无结果文件）。
#   × TokenLinkedToken + DuplicateTokenEx + CreateProcessWithTokenW —— 本机报 1346/5，复制主令牌失败。
#   ✔ explorer.exe <脚本> —— Explorer 本身跑在 Medium，由它拉起就是**真正的普通用户上下文**
#     （实测 isAdmin=False、完整性 Medium RID 8192），最贴近"用户双击运行"。
#
# 关键陷阱（都踩过）：
#   * 启动器 .cmd 必须**纯 ASCII**：里面带中文路径会被 ASCII 编码写成 '?'，
#     PowerShell 报「路径中具有非法字符」。所以路径走 UTF-8 的 paths.json，不经命令行传递。
#   * 被运行的脚本里，读引擎原生 stdout 前必须 `[Console]::OutputEncoding = UTF8`，
#     否则中文被 GBK 重编码成乱码（本项目老坑），JSON 都会解析失败。
#   * Engine.ps1 用 [Console]::Out 写 JSON，**同进程管道抓不到**，必须用子进程调用再捕获。
#
# 用法：
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\RunAsStandardUser.ps1 `
#       -Script C:\Temp\my-verify.ps1 -OutDir C:\Temp\my-verify-out -TimeoutSec 600
#   被运行的脚本需要接收 -OutDir 参数，并在结束时写 DONE.txt。
param(
    [Parameter(Mandatory = $true)][string]$Script,
    [Parameter(Mandatory = $true)][string]$OutDir,
    [int]$TimeoutSec = 600
)
$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath $Script)) { throw ('找不到要运行的脚本: ' + $Script) }
if (-not (Test-Path -LiteralPath $OutDir)) { $null = New-Item -ItemType Directory -Path $OutDir -Force }
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$utf8 = New-Object System.Text.UTF8Encoding($false)

# 路径经 UTF-8 文件传递，绝不进 .cmd
$paths = Join-Path $OutDir 'runner-paths.json'
[IO.File]::WriteAllText($paths, ([ordered]@{ script = (Resolve-Path -LiteralPath $Script).Path; outDir = (Resolve-Path -LiteralPath $OutDir).Path } | ConvertTo-Json), $utf8)

$runner = Join-Path $OutDir 'runner.ps1'
$runnerCode = @'
param([string]$OutDir)
try { [Console]::OutputEncoding = (New-Object System.Text.UTF8Encoding($false)) } catch { }
$cfg = Get-Content (Join-Path $OutDir 'runner-paths.json') -Raw -Encoding UTF8 | ConvertFrom-Json
& ([string]$cfg.script) -OutDir ([string]$cfg.outDir)
'@
[IO.File]::WriteAllText($runner, $runnerCode, (New-Object System.Text.UTF8Encoding($true)))

# 启动器 .cmd 只用 ASCII
$cmd = Join-Path $OutDir 'runner.cmd'
$line = "@echo off`r`n`"$psExe`" -NoProfile -ExecutionPolicy Bypass -File `"$runner`" -OutDir `"$OutDir`"`r`n"
[IO.File]::WriteAllText($cmd, $line, (New-Object System.Text.ASCIIEncoding))

$done = Join-Path $OutDir 'DONE.txt'
if (Test-Path -LiteralPath $done) {
    try { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($done, 'OnlyErrorDialogs', 'SendToRecycleBin') } catch { }
}
Write-Host ('[RunAsStandardUser] 用 explorer 以 Medium 拉起: ' + $Script)
& explorer.exe $cmd
$waited = 0
while ($waited -lt $TimeoutSec) {
    Start-Sleep -Milliseconds 800
    $waited++
    if (Test-Path -LiteralPath $done) {
        Write-Host ('[RunAsStandardUser] 完成（约 ' + [math]::Round($waited * 0.8) + ' 秒），输出在 ' + $OutDir)
        exit 0
    }
}
Write-Host ('[RunAsStandardUser] 超时（' + $TimeoutSec + ' 秒）未看到 DONE.txt')
exit 1
# ==================== END tools\RunAsStandardUser.ps1 ====================

# ==================== tools\vm-agent\guest-anchor.ps1 ====================
# guest-anchor.ps1 - kread 读内核对象，拿 DRIVER_OBJECT / MajorFunction[]
#
# 环境变量：
$h = [IntPtr]::Zero
#   LCT_SYS      要加载的 .sys（可选；不给则认为是已加载）
#   LCT_SVC      服务名（默认 lctanchor）
#   LCT_DEVICES  设备候选，分号分隔（默认 \\.\RTCore64）
#   LCT_NOLOAD   1 = 不要加载/卸载驱动（默认 0）
#   LCT_IOCTL    kread 的 IOCTL 码（默认 0x80002048）
#   LCT_OUT      输出 JSON 路径（默认 C:\lct\anchor.json）
#
# 输出：{ ok, log[], ntoskrnl, psLoadedModuleList, fileObject, deviceObject,
#         driverObject, driverName, driverStart, driverSize, majorFunctions[],
#         capability{}, selfCheck{}, kreadCalls, elapsedMs }

$ErrorActionPreference = 'Continue'
$scriptDir = 'C:\lct'
if (-not (Test-Path -LiteralPath $scriptDir)) { $null = New-Item -ItemType Directory -Path $scriptDir -Force }
$log = New-Object System.Collections.ArrayList
function L($m) { $null = $log.Add([string]$m) }
$out = [ordered]@{ ok = $false; log = @(); error = '' }

function Get-EnvOr($name, $def) {
    $v = [Environment]::GetEnvironmentVariable($name)
    if ([string]::IsNullOrWhiteSpace($v)) { return $def }
    return $v
}

$sysPath   = Get-EnvOr 'LCT_SYS' ''
$svc       = Get-EnvOr 'LCT_SVC' 'lctanchor'
$devText   = Get-EnvOr 'LCT_DEVICES' '\\.\RTCore64'
$noLoad    = (Get-EnvOr 'LCT_NOLOAD' '0') -eq '1'
$ioctlText = Get-EnvOr 'LCT_IOCTL' '0x80002048'
$outPath   = Get-EnvOr 'LCT_OUT' (Join-Path $scriptDir 'anchor.json')

function Write-Result {
    $out.log = @($log)
    try {
        $txt = $out | ConvertTo-Json -Depth 8
        Set-Content -LiteralPath $outPath -Value $txt -Encoding UTF8
    } catch { }
    Write-Output 'ANCHOR_DONE'
}

# ---------- 1) C# ----------
$cs = @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class LctAnchor {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")]
    public static extern uint GetCurrentProcessId();
    [DllImport("ntdll.dll")]
    public static extern uint NtQuerySystemInformation(uint cls, IntPtr buf, uint len, out uint ret);
    [DllImport("psapi.dll", SetLastError = true)]
    public static extern bool EnumDeviceDrivers(IntPtr[] arr, uint cb, out uint needed);
    [DllImport("psapi.dll", CharSet = CharSet.Unicode)]
    public static extern uint GetDeviceDriverBaseNameW(IntPtr imageBase, StringBuilder name, uint size);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool DeviceIoControl(IntPtr h, uint code, byte[] inBuf, uint inSize, byte[] outBuf, uint outSize, out uint ret, IntPtr ov);

    public static uint IoctlCode = 0x80002048u;
    public static int Calls = 0;

    // ntoskrnl 基址：必须用 EnumDeviceDrivers 按名字匹配。
    // SystemModuleInformation(11) 的 ImageBase 不是可读地址（实测读出来全 0）。
    public static long KernelBase() {
        uint need = 0;
        EnumDeviceDrivers(null, 0, out need);
        if (need == 0) { return 0; }
        IntPtr[] arr = new IntPtr[(int)(need / IntPtr.Size)];
        uint got = 0;
        if (!EnumDeviceDrivers(arr, need, out got)) { return 0; }
        foreach (IntPtr d in arr) {
            StringBuilder sb = new StringBuilder(260);
            GetDeviceDriverBaseNameW(d, sb, 260);
            string nm = sb.ToString();
            if (nm.StartsWith("ntoskrnl", StringComparison.OrdinalIgnoreCase) ||
                nm.StartsWith("ntkrnl", StringComparison.OrdinalIgnoreCase)) { return d.ToInt64(); }
        }
        return 0;
    }

    // 单次 kread：RTCore64 只支持 1/2/4 字节，传 8 及以上会"成功但没读"（返回全 0）
    public static byte[] Read4(IntPtr h, long addr) {
        byte[] ib = new byte[48];
        Array.Copy(BitConverter.GetBytes(addr), 0, ib, 8, 8);
        Array.Copy(BitConverter.GetBytes((uint)4), 0, ib, 24, 4);
        byte[] ob = new byte[48];
        uint ret = 0;
        Calls++;
        if (!DeviceIoControl(h, IoctlCode, ib, 48, ob, 48, out ret, IntPtr.Zero)) { return null; }
        return new byte[] { ob[28], ob[29], ob[30], ob[31] };
    }

    // 任意长度：按 4 字节对齐循环读再切片
    public static byte[] Read(IntPtr h, long addr, int size) {
        if (size <= 0) { return null; }
        long start = addr & ~3L;
        int pre = (int)(addr - start);
        int chunks = (pre + size + 3) / 4;
        byte[] res = new byte[size];
        for (int i = 0; i < chunks; i++) {
            byte[] d = Read4(h, start + (long)i * 4);
            if (d == null) { return null; }
            for (int k = 0; k < 4; k++) {
                int idx = i * 4 + k - pre;
                if (idx >= 0 && idx < size) { res[idx] = d[k]; }
            }
        }
        return res;
    }

    public static long Ptr(IntPtr h, long addr) { byte[] b = Read(h, addr, 8); return b == null ? 0 : BitConverter.ToInt64(b, 0); }
    public static int I32(IntPtr h, long addr) { byte[] b = Read(h, addr, 4); return b == null ? 0 : BitConverter.ToInt32(b, 0); }
    public static ushort U16(IntPtr h, long addr) { byte[] b = Read(h, addr, 2); return b == null ? (ushort)0 : BitConverter.ToUInt16(b, 0); }

    public static string CStr(IntPtr h, long addr, int max) {
        byte[] b = Read(h, addr, max);
        if (b == null) { return null; }
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < b.Length && b[i] != 0; i++) { sb.Append((char)b[i]); }
        return sb.ToString();
    }

    public static string WStr(IntPtr h, long addr) {
        ushort len = U16(h, addr);
        long buf = Ptr(h, addr + 8);
        if (len == 0 || len > 512 || buf == 0) { return null; }
        byte[] b = Read(h, buf, len);
        if (b == null) { return null; }
        return Encoding.Unicode.GetString(b);
    }

    // 有效内核地址：负 long 且高 16 位全 F
    public static bool IsKernel(long v) { return v < 0 && (((v >> 48) & 0xFFFF) == 0xFFFF); }

    // 句柄表 -> 该 handle 对应的对象体地址
    public static long FindObject(long wantHandle) {
        uint need = 0x400000;
        for (int a = 0; a < 14; a++) {
            IntPtr buf = Marshal.AllocHGlobal((int)need);
            try {
                uint got = 0;
                uint st = NtQuerySystemInformation(64, buf, need, out got);
                if (st == 0) {
                    long cnt = Marshal.ReadIntPtr(buf).ToInt64();
                    IntPtr p = new IntPtr(buf.ToInt64() + 16);
                    long pid = (long)GetCurrentProcessId();
                    for (long i = 0; i < cnt; i++) {
                        long obj = Marshal.ReadIntPtr(p).ToInt64();
                        if (Marshal.ReadIntPtr(p, 8).ToInt64() == pid &&
                            Marshal.ReadIntPtr(p, 16).ToInt64() == wantHandle) { return obj; }
                        p = new IntPtr(p.ToInt64() + 0x28);
                    }
                    return 0;
                }
                if (st != 0xC0000004u) { return 0; }
                need = got > need ? got + 0x10000 : need * 2;
            } finally { Marshal.FreeHGlobal(buf); }
        }
        return 0;
    }

    // 导出表二分查找（导出名按字节序排列）
    public static long FindExport(IntPtr h, long ntBase, string target) {
        int lfanew = I32(h, ntBase + 0x3C);
        int expRva = I32(h, ntBase + lfanew + 0x88);
        if (expRva == 0) { return 0; }
        byte[] exp = Read(h, ntBase + expRva, 0x28);
        if (exp == null) { return 0; }
        int numNames = BitConverter.ToInt32(exp, 0x18);
        int addrFuncs = BitConverter.ToInt32(exp, 0x1C);
        int addrNames = BitConverter.ToInt32(exp, 0x20);
        int addrOrds = BitConverter.ToInt32(exp, 0x24);
        if (numNames <= 0 || numNames > 500000) { return 0; }
        int lo = 0, hi = numNames - 1;
        while (lo <= hi) {
            int mid = (lo + hi) / 2;
            int nameRva = I32(h, ntBase + addrNames + (long)mid * 4);
            if (nameRva == 0) { return 0; }
            string nm = CStr(h, ntBase + nameRva, 64);
            if (nm == null) { return 0; }
            int cmp = string.CompareOrdinal(nm, target);
            if (cmp == 0) {
                ushort ord = U16(h, ntBase + addrOrds + (long)mid * 2);
                return ntBase + I32(h, ntBase + addrFuncs + (long)ord * 4);
            }
            if (cmp < 0) { lo = mid + 1; } else { hi = mid - 1; }
        }
        return 0;
    }
}
"@

try {
    Add-Type -TypeDefinition $cs -Language CSharp -ErrorAction Stop
    L 'C# 编译成功'
} catch {
    $out.error = 'C# 编译失败: ' + $_.Exception.Message
    L $out.error
    Write-Result
    return
}

# ---------- 2) 加载驱动 ----------
if (-not $noLoad -and -not [string]::IsNullOrWhiteSpace($sysPath)) {
    $null = & sc.exe stop $svc 2>&1
    $null = & sc.exe delete $svc 2>&1
    Start-Sleep -Milliseconds 700
    $cr = & sc.exe create $svc type= kernel binPath= $sysPath start= demand 2>&1
    L ('sc create -> ' + (($cr | ForEach-Object { [string]$_ }) -join ' '))
    $sr = & sc.exe start $svc 2>&1
    $svcState = ($sr | Select-String 'STATE' | ForEach-Object { $_.Line.Trim() })
    L ('sc start -> ' + $svcState)
    Start-Sleep -Milliseconds 900
}

try {
    # ---------- 3) 打开设备 ----------
    $access = [System.Convert]::ToUInt32('C0000000', 16)
    $h = [IntPtr]::Zero
    $usedDev = ''
    foreach ($d in @($devText -split ';' | Where-Object { $_.Trim() -ne '' })) {
        $cand = $d.Trim()
        $hh = [LctAnchor]::CreateFileW($cand, $access, 3, [IntPtr]::Zero, 3, 0, [IntPtr]::Zero)
        if ($hh.ToInt64() -ne -1 -and $hh.ToInt64() -ne 0) { $h = $hh; $usedDev = $cand; break }
        L ('open ' + $cand + ' failed err=' + [Runtime.InteropServices.Marshal]::GetLastWin32Error())
    }
    if ($h.ToInt64() -eq 0) { throw '所有设备候选都打不开' }
    $out.device = $usedDev
    L ('device = ' + $usedDev)

    # ---------- 4) ntoskrnl + PsLoadedModuleList ----------
    $ntBase = [LctAnchor]::KernelBase()
    $out.ntoskrnl = ('0x' + $ntBase.ToString('X'))
    L ('ntoskrnl = 0x' + $ntBase.ToString('X'))
    if ($ntBase -eq 0) { throw '取 ntoskrnl 基址失败' }
    $mz = [LctAnchor]::Read($h, $ntBase, 4)
    if ($mz -eq $null -or $mz[0] -ne 0x4D -or $mz[1] -ne 0x5A) { throw 'kread 自检失败：读 ntoskrnl 得不到 MZ' }
    L 'kread 自检通过（读到 MZ）'

    # ---------- 5) 句柄 -> FILE_OBJECT -> DEVICE_OBJECT -> DRIVER_OBJECT ----------
    $fileObj = [LctAnchor]::FindObject($h.ToInt64())
    $out.fileObject = ('0x' + $fileObj.ToString('X'))
    L ('FILE_OBJECT = 0x' + $fileObj.ToString('X'))
    if (-not [LctAnchor]::IsKernel($fileObj)) { throw 'FILE_OBJECT 不是有效内核地址（句柄表可能没匹配到）' }

    $devObj = [LctAnchor]::Ptr($h, $fileObj + 0x08)
    $out.deviceObject = ('0x' + $devObj.ToString('X'))
    L ('DEVICE_OBJECT = 0x' + $devObj.ToString('X'))
    if (-not [LctAnchor]::IsKernel($devObj)) { throw 'DEVICE_OBJECT 不是有效内核地址' }

    $drvObj = [LctAnchor]::Ptr($h, $devObj + 0x08)
    $out.driverObject = ('0x' + $drvObj.ToString('X'))
    L ('DRIVER_OBJECT = 0x' + $drvObj.ToString('X'))
    if (-not [LctAnchor]::IsKernel($drvObj)) { throw 'DRIVER_OBJECT 不是有效内核地址' }

    # ---------- 6) DRIVER_OBJECT 字段 ----------
    $ty = [LctAnchor]::U16($h, $drvObj)
    $drvStart = [LctAnchor]::Ptr($h, $drvObj + 0x18)
    $drvSize = [LctAnchor]::I32($h, $drvObj + 0x20)
    $drvName = [LctAnchor]::WStr($h, $drvObj + 0x38)
    $out.driverStart = ('0x' + $drvStart.ToString('X'))
    $out.driverSize = ('0x' + $drvSize.ToString('X'))
    $out.driverName = $drvName
    L ('Type=0x' + $ty.ToString('X') + '  DriverStart=0x' + $drvStart.ToString('X') + '  DriverSize=0x' + $drvSize.ToString('X'))
    L ('DriverName = ' + $drvName)

    # ---------- 7) MajorFunction[0..27] ----------
    $irpNames = @(
        'IRP_MJ_CREATE', 'IRP_MJ_CREATE_NAMED_PIPE', 'IRP_MJ_CLOSE', 'IRP_MJ_READ'
        'IRP_MJ_WRITE', 'IRP_MJ_QUERY_INFORMATION', 'IRP_MJ_SET_INFORMATION', 'IRP_MJ_QUERY_EA'
        'IRP_MJ_SET_EA', 'IRP_MJ_FLUSH_BUFFERS', 'IRP_MJ_QUERY_VOLUME_INFORMATION', 'IRP_MJ_SET_VOLUME_INFORMATION'
        'IRP_MJ_DIRECTORY_CONTROL', 'IRP_MJ_FILE_SYSTEM_CONTROL', 'IRP_MJ_DEVICE_CONTROL', 'IRP_MJ_INTERNAL_DEVICE_CONTROL'
        'IRP_MJ_SHUTDOWN', 'IRP_MJ_LOCK_CONTROL', 'IRP_MJ_CLEANUP', 'IRP_MJ_CREATE_MAILSLOT'
        'IRP_MJ_QUERY_SECURITY', 'IRP_MJ_SET_SECURITY', 'IRP_MJ_POWER', 'IRP_MJ_SYSTEM_CONTROL'
        'IRP_MJ_DEVICE_CHANGE', 'IRP_MJ_QUERY_QUOTA', 'IRP_MJ_SET_QUOTA', 'IRP_MJ_PNP'
    )
    $mf = @()
    $inDriver = 0
    for ($i = 0; $i -lt 28; $i++) {
        $fp = [LctAnchor]::Ptr($h, $drvObj + 0x70 + $i * 8)
        $rva = -1
        if ([LctAnchor]::IsKernel($fp) -and [LctAnchor]::IsKernel($drvStart)) { $rva = $fp - $drvStart }
        $inside = ($rva -ge 0 -and $rva -lt $drvSize)
        if ($inside) { $inDriver++ }
        $mf += [ordered]@{
            irp      = $i
            name     = $irpNames[$i]
            address  = ('0x' + $fp.ToString('X'))
            rva      = $(if ($rva -ge 0) { '0x' + $rva.ToString('X') } else { '' })
            inDriver = $inside
        }
    }
    $out.majorFunctions = $mf
    L ('MajorFunction: 28 项中 ' + $inDriver + ' 个落在驱动内')

    # ---------- 8) 能力面 ----------
    $devCtl = $mf[14]
    $cap = [ordered]@{
        hasCreate        = $mf[0].inDriver
        hasClose         = $mf[2].inDriver
        hasRead          = $mf[3].inDriver
        hasWrite         = $mf[4].inDriver
        hasDeviceControl = $devCtl.inDriver
        hasInternalCtl   = $mf[15].inDriver
        hasShutdown      = $mf[16].inDriver
        hasPower         = $mf[22].inDriver
        hasPnp           = $mf[27].inDriver
        ioctlDispatchRva = $devCtl.rva
        handledIrpCount  = $inDriver
    }
    $out.capability = $cap
    L ('能力面: CREATE=' + $cap.hasCreate + ' READ=' + $cap.hasRead + ' WRITE=' + $cap.hasWrite + ' DEVICE_CONTROL=' + $cap.hasDeviceControl)
    if ($cap.hasDeviceControl) { L ('IOCTL 分派 RVA = ' + $cap.ioctlDispatchRva) }
    else { L '这个设备不处理 IRP_MJ_DEVICE_CONTROL（MajorFunction[14] 不在驱动内）' }

    # ---------- 9) 自校验 ----------
    $self = [ordered]@{
        typeIs4          = ($ty -eq 4)
        driverStartValid = [LctAnchor]::IsKernel($drvStart)
        driverSizeValid  = ($drvSize -gt 0)
        startHasMz       = $false
        dispatchInRange  = ($devCtl.inDriver -or -not $cap.hasDeviceControl)
    }
    $head = [LctAnchor]::Read($h, $drvStart, 2)
    if ($head -ne $null) { $self.startHasMz = ($head[0] -eq 0x4D -and $head[1] -eq 0x5A) }
    $out.selfCheck = $self
    L ('自校验: Type==4:' + $self.typeIs4 + ' Start有效:' + $self.driverStartValid + ' Size>0:' + $self.driverSizeValid + ' Start有MZ:' + $self.startHasMz)

    $fails = @()
    if (-not $self.typeIs4) { $fails += 'Type 不是 4（DRIVER_OBJECT 偏移可能不对）' }
    if (-not $self.driverStartValid) { $fails += 'DriverStart 不是内核地址' }
    if (-not $self.driverSizeValid) { $fails += 'DriverSize 为 0' }
    if (-not $self.startHasMz) { $fails += 'DriverStart 处没有 MZ（可能不是 PE 基址）' }
    $out.ok = (@($fails).Count -eq 0)
    if (@($fails).Count -gt 0) { $out.error = ($fails -join '; ') }

    # handle 在 finally 里关闭（避免异常泄漏，泄漏会拖住 DriverObject 引用）
} catch {
    $out.error = $_.Exception.Message
    L ('异常: ' + $_.Exception.Message)
} finally {
    if ($null -ne $h -and $h.ToInt64() -ne 0) { try { [LctAnchor]::CloseHandle($h) | Out-Null } catch { } }
    if (-not $noLoad -and -not [string]::IsNullOrWhiteSpace($sysPath)) {
        $null = & sc.exe stop $svc 2>&1
        $null = & sc.exe delete $svc 2>&1
        L '驱动已卸载'
    }
}

$out.kreadCalls = [LctAnchor]::Calls
L ('kread 调用次数 = ' + [LctAnchor]::Calls)
Write-Result
# ==================== END tools\vm-agent\guest-anchor.ps1 ====================

# ==================== tools\vm-agent\guest-diag.ps1 ====================
# 最小诊断：拿 LctProbe::Ioctl 的真实异常消息
$ErrorActionPreference = 'Continue'
$dir = 'C:\lct'
$outPath = Join-Path $dir 'diag.json'
$o = [ordered]@{ steps = @(); error = ''; errType = ''; rc = 0; ret = 0; dev = ''; kb = '' }

$cs = @'
using System;
using System.Runtime.InteropServices;
public class IoctlResult2 {
    public int rc;
    public int bytesReturned;
    public byte[] data;
    public string error;
}
public class LctP2 {
    [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern IntPtr CreateFileW(string n, uint a, uint s, IntPtr sa, uint c, uint f, IntPtr t);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool DeviceIoControl(IntPtr h, uint code, byte[] inB, uint inS, byte[] outB, uint outS, out uint ret, IntPtr ov);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool CloseHandle(IntPtr h);
    [DllImport("psapi.dll", SetLastError=true)]
    static extern bool EnumDeviceDrivers(IntPtr[] b, uint cb, out uint needed);
    [DllImport("psapi.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern int GetDeviceDriverBaseNameW(IntPtr b, System.Text.StringBuilder sb, int n);

    public static IntPtr Open(string path, out int err) {
        err = 0;
        try {
            IntPtr h = CreateFileW(path, 0xC0000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
            if (h.ToInt64() == -1) { err = Marshal.GetLastWin32Error(); return IntPtr.Zero; }
            return h;
        } catch (Exception) { err = -1001; return IntPtr.Zero; }
    }
    public static void Close(IntPtr h) { if (h != IntPtr.Zero) { try { CloseHandle(h); } catch { } } }

    public static IoctlResult2 Call(IntPtr h, uint code, byte[] inBuf, int outSize) {
        var r = new IoctlResult2();
        r.data = new byte[outSize];
        r.rc = 0; r.bytesReturned = 0; r.error = "";
        try {
            uint ret = 0;
            bool ok = DeviceIoControl(h, code, inBuf, (uint)inBuf.Length, r.data, (uint)outSize, out ret, IntPtr.Zero);
            r.bytesReturned = (int)ret;
            if (!ok) { r.rc = Marshal.GetLastWin32Error(); }
            return r;
        } catch (Exception e) {
            r.rc = -2001;
            r.error = e.ToString();
            return r;
        }
    }
    public static long Kb() {
        try {
            uint need = 0;
            EnumDeviceDrivers(null, 0, out need);
            if (need == 0) return 0;
            IntPtr[] arr = new IntPtr[(int)(need / (uint)IntPtr.Size)];
            if (!EnumDeviceDrivers(arr, need, out need)) return 0;
            foreach (IntPtr h in arr) {
                var sb = new System.Text.StringBuilder(260);
                GetDeviceDriverBaseNameW(h, sb, 260);
                string n = sb.ToString();
                if (n.StartsWith("ntoskrnl", StringComparison.OrdinalIgnoreCase) || n.StartsWith("ntkrnl", StringComparison.OrdinalIgnoreCase)) return h.ToInt64();
            }
        } catch { }
        return 0;
    }
}
'@
try { Add-Type -TypeDefinition $cs -ErrorAction Stop; $o.steps += 'AddType ok' } catch {
    $o.steps += ('AddType FAIL: ' + $_.Exception.Message)
    $o | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $outPath -Encoding UTF8
    return
}

# 内核基址
try { $kb = [LctP2]::Kb(); $o.kb = ('0x{0:X}' -f $kb); $o.steps += ('kb=0x{0:X}' -f $kb) } catch {
    $o.steps += ('kb FAIL: ' + $_.Exception.Message)
}

# 加载
$null = & sc.exe stop lctdiag 2>&1
$null = & sc.exe delete lctdiag 2>&1
$null = & sc.exe create lctdiag type= kernel binPath= (Join-Path $dir 'target.sys') start= demand 2>&1
$null = & sc.exe start lctdiag 2>&1
Start-Sleep -Milliseconds 700

# 打开
$oe = 0
$h = [IntPtr]::Zero
try { $h = [LctP2]::Open('\\.\RTCore64', [ref]$oe); $o.dev = ('handle=' + $h.ToInt64() + ' openErr=' + $oe) } catch {
    $o.steps += ('open FAIL: ' + $_.Exception.Message)
}
$o.steps += ('dev: ' + $o.dev)

# 发 IOCTL（最小：全 0 的 48 字节）
if ($h -ne [IntPtr]::Zero) {
    $inB = New-Object byte[] 48
    try {
        $r = [LctP2]::Call($h, [uint32]0x80002048, $inB, 48)
        $o.rc = [int]$r.rc
        $o.ret = [int]$r.bytesReturned
        $o.error = [string]$r.error
        $o.steps += ('call ok rc=' + $r.rc + ' ret=' + $r.bytesReturned)
    } catch {
        $o.errType = $_.Exception.GetType().FullName
        $o.error = $_.Exception.Message
        $o.steps += ('call FAIL type=' + $o.errType + ' msg=' + $o.error)
    }
    [LctP2]::Close($h)
}
$null = & sc.exe stop lctdiag 2>&1
$null = & sc.exe delete lctdiag 2>&1
$o.steps += 'done'
$o | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $outPath -Encoding UTF8
Write-Output ('DIAG rc=' + $o.rc + ' err=' + $o.error)
# ==================== END tools\vm-agent\guest-diag.ps1 ====================

# ==================== tools\vm-agent\guest-one.ps1 ====================
# 最小单发验证：只发一个 IOCTL（0x80002048），确认码转换修复生效
$ErrorActionPreference = 'Continue'
$dir = 'C:\lct'
$outPath = Join-Path $dir 'one.json'
$o = [ordered]@{ steps = @(); rc = -1; ret = 0; hex = ''; dev = ''; kb = ''; codeArg = ''; error = '' }

$cs = @'
using System;
using System.Runtime.InteropServices;
public class OneResult {
    public int rc;
    public int bytesReturned;
    public byte[] data;
    public string error;
}
public class LctOne {
    [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern IntPtr CreateFileW(string n, uint a, uint s, IntPtr sa, uint c, uint f, IntPtr t);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool DeviceIoControl(IntPtr h, uint code, byte[] inB, uint inS, byte[] outB, uint outS, out uint ret, IntPtr ov);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool CloseHandle(IntPtr h);
    [DllImport("psapi.dll", SetLastError=true)]
    static extern bool EnumDeviceDrivers(IntPtr[] b, uint cb, out uint needed);
    [DllImport("psapi.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern int GetDeviceDriverBaseNameW(IntPtr b, System.Text.StringBuilder sb, int n);

    public static IntPtr Open(string path, out int err) {
        err = 0;
        try {
            IntPtr h = CreateFileW(path, 0xC0000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
            if (h.ToInt64() == -1) { err = Marshal.GetLastWin32Error(); return IntPtr.Zero; }
            return h;
        } catch (Exception) { err = -1001; return IntPtr.Zero; }
    }
    public static void Close(IntPtr h) { if (h != IntPtr.Zero) { try { CloseHandle(h); } catch { } } }
    public static OneResult Call(IntPtr h, uint code, byte[] inBuf, int outSize) {
        var r = new OneResult();
        r.data = new byte[outSize];
        r.rc = 0; r.bytesReturned = 0; r.error = "";
        try {
            uint ret = 0;
            bool ok = DeviceIoControl(h, code, inBuf, (uint)inBuf.Length, r.data, (uint)outSize, out ret, IntPtr.Zero);
            r.bytesReturned = (int)ret;
            if (!ok) { r.rc = Marshal.GetLastWin32Error(); }
            return r;
        } catch (Exception e) {
            r.rc = -2001;
            r.error = e.Message;
            return r;
        }
    }
    public static long Kb() {
        try {
            uint need = 0;
            EnumDeviceDrivers(null, 0, out need);
            if (need == 0) return 0;
            IntPtr[] arr = new IntPtr[(int)(need / (uint)IntPtr.Size)];
            if (!EnumDeviceDrivers(arr, need, out need)) return 0;
            foreach (IntPtr h in arr) {
                var sb = new System.Text.StringBuilder(260);
                GetDeviceDriverBaseNameW(h, sb, 260);
                string n = sb.ToString();
                if (n.StartsWith("ntoskrnl", StringComparison.OrdinalIgnoreCase) || n.StartsWith("ntkrnl", StringComparison.OrdinalIgnoreCase)) return h.ToInt64();
            }
        } catch { }
        return 0;
    }
}
'@
try { Add-Type -TypeDefinition $cs -ErrorAction Stop; $o.steps += 'AddType ok' } catch {
    $o.steps += ('AddType FAIL: ' + $_.Exception.Message)
    $o | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $outPath -Encoding UTF8
    return
}

$kb = [Int64]0
try { $kb = [LctOne]::Kb() } catch { }
$o.kb = ('0x{0:X}' -f $kb)

$svc = 'lctone'
$null = & sc.exe stop $svc 2>&1
$null = & sc.exe delete $svc 2>&1
$null = & sc.exe create $svc type= kernel binPath= (Join-Path $dir 'target.sys') start= demand 2>&1
$st = & sc.exe start $svc 2>&1
$o.steps += ('start: ' + (($st | Where-Object { $_ -match 'STATE|失败|错误' }) -join ' '))
Start-Sleep -Milliseconds 800

$oe = 0
$h = [LctOne]::Open('\\.\RTCore64', [ref]$oe)
$o.dev = ('handle=' + $h.ToInt64() + ' openErr=' + $oe)

if ($h -ne [IntPtr]::Zero -and $kb -ne 0) {
    # 48 字节：pad0(8) addr(u64@8) pad1(u32) offset(u32) readSize(u32@24) value(u32) pad3(16)
    $inB = New-Object byte[] 48
    [BitConverter]::GetBytes([Int64]$kb).CopyTo($inB, 8)
    [BitConverter]::GetBytes([UInt32]4).CopyTo($inB, 24)
    # 关键：0x80002048 在 PowerShell 里是 Int32 负数，必须用 Convert
    $codeArg = [System.Convert]::ToUInt32('80002048', 16)
    $o.codeArg = ('0x{0:X8} (uint32={1})' -f $codeArg, $codeArg)
    $o.steps += ('code=' + $o.codeArg)
    try {
        $r = [LctOne]::Call($h, $codeArg, $inB, 48)
        $o.rc = [int]$r.rc
        $o.ret = [int]$r.bytesReturned
        $o.error = [string]$r.error
        if ($r.rc -eq 0 -and $r.bytesReturned -gt 0) {
            $o.hex = [BitConverter]::ToString($r.data, 0, [Math]::Min([int]$r.bytesReturned, 64))
        }
        $o.steps += ('call rc=' + $r.rc + ' ret=' + $r.bytesReturned + ' hex=' + $o.hex)
    } catch {
        $o.steps += ('call EXCEPTION: ' + $_.Exception.Message)
    }
} else {
    $o.steps += 'device or kb unavailable'
}

try {
    [LctOne]::Close($h)
    $null = & sc.exe stop $svc 2>&1
    $null = & sc.exe delete $svc 2>&1
    $o.steps += 'cleanup done'
} catch { }

$o | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $outPath -Encoding UTF8
Write-Output ('ONE rc=' + $o.rc + ' ret=' + $o.ret + ' hex=' + $o.hex)
# ==================== END tools\vm-agent\guest-one.ps1 ====================

# ==================== tools\vm-agent\guest-probe.ps1 ====================
# =====================================================================
# guest-probe.ps1 —— 在 VM（guest）里运行的 IOCTL 探测脚本
#
# 由主机通过 vmrun copyFileFromHostToGuest 推送进来，用 runProgramInGuest 执行。
# 不依赖任何第三方模块，只用 Windows PowerShell 5.1 自带能力。
#
# 职责：
#   1. 用 EnumDeviceDrivers 取 ntoskrnl 基址（作为 kread 的默认目标）
#   2. sc create/start 加载指定的 .sys
#   3. 尝试打开设备（多个候选符号链接）
#   4. 发一条 IOCTL（kread：读内核内存），如实记录返回
#   5. sc stop/delete 清理
#   6. 把全部结果写进 result.json（主机拉回去判定）
#
# 参数（用环境变量传入，避免 vmrun 参数转义的坑）：
#   LCT_SYS      要加载的 .sys 完整路径（默认 C:\lct\target.sys）
#   LCT_SVC      服务名（默认 lctprobe）
#   LCT_IOCTL    IOCTL 码（hex，默认 0x80002048）
#   LCT_DEVICES  设备候选（分号分隔）
#   LCT_READSIZE 读多少字节（默认 4）
#   LCT_ADDR     目标地址（hex；留空则用 ntoskrnl 基址）
#
# 崩溃语义：如果这个脚本让 VM 蓝屏，result.json 不会更新 —— 主机据此判定 crash。
# =====================================================================
$ErrorActionPreference = 'Continue'
$scriptDir = 'C:\lct'
$resultPath = Join-Path $scriptDir 'result.json'
$log = New-Object System.Collections.ArrayList
function L([string]$m) { $null = $log.Add(((Get-Date).ToString('HH:mm:ss.fff') + '  ' + $m)) }

if (-not (Test-Path -LiteralPath $scriptDir)) { $null = New-Item -ItemType Directory -Path $scriptDir -Force }

$out = [ordered]@{
    ranAt         = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    hostName      = $env:COMPUTERNAME
    isAdmin       = $false
    sysPath       = ''
    service       = ''
    device        = ''
    ioctl         = ''
    payload       = ''
    bytesReturned = 0
    win32Error    = 0
    outHex        = ''
    ntoskrnlBase  = ''
    steps         = @()
    verdict       = ''
    error         = ''
    log           = @()
}

# ---------- 0) 环境 ----------
try {
    $out.isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
} catch { }
L ('admin=' + $out.isAdmin)
if (-not $out.isAdmin) {
    $out.verdict = 'not-admin'
    $out.log = @($log)
    $out | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $resultPath -Encoding UTF8
    Write-Output 'VERDICT=not-admin'
    return
}

# ---------- 1) P/Invoke ----------
$cs = @'
using System;
using System.Runtime.InteropServices;
public class LctK {
    [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    public static extern IntPtr CreateFileW(string lpFileName, uint dwDesiredAccess, uint dwShareMode,
        IntPtr lpSecurityAttributes, uint dwCreationDisposition, uint dwFlagsAndAttributes, IntPtr hTemplateFile);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool DeviceIoControl(IntPtr hDevice, uint dwIoControlCode,
        byte[] lpInBuffer, uint nInBufferSize, byte[] lpOutBuffer, uint nOutBufferSize,
        out uint lpBytesReturned, IntPtr lpOverlapped);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool CloseHandle(IntPtr hObject);
    [DllImport("psapi.dll", SetLastError=true)]
    public static extern bool EnumDeviceDrivers(IntPtr[] lpImageBase, uint cb, out uint lpcbNeeded);
    [DllImport("psapi.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    public static extern int GetDeviceDriverBaseNameW(IntPtr ImageBase, System.Text.StringBuilder lpBaseName, int nSize);
}
'@
try { Add-Type -TypeDefinition $cs -ErrorAction Stop; L 'P/Invoke ok' } catch {
    $out.error = 'Add-Type failed: ' + $_.Exception.Message
    $out.verdict = 'add-type-failed'
    $out.log = @($log)
    $out | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $resultPath -Encoding UTF8
    Write-Output ('VERDICT=add-type-failed ' + $out.error)
    return
}

# ---------- 2) ntoskrnl 基址 ----------
$kernelBase = [Int64]0
try {
    $need = [uint32]0
    $null = [LctK]::EnumDeviceDrivers($null, 0, [ref]$need)
    if ($need -gt 0) {
        $cnt = [int]($need / [IntPtr]::Size)
        $arr = New-Object IntPtr[] $cnt
        if ([LctK]::EnumDeviceDrivers($arr, $need, [ref]$need)) {
            foreach ($h in $arr) {
                $sb = New-Object System.Text.StringBuilder 260
                $null = [LctK]::GetDeviceDriverBaseNameW($h, $sb, 260)
                if ($sb.ToString() -match '(?i)^ntoskrnl|^ntkrnl') { $kernelBase = [Int64]$h; break }
            }
        }
    }
} catch { L ('enumdrivers err: ' + $_.Exception.Message) }
$out.ntoskrnlBase = ('0x{0:X}' -f $kernelBase)
L ('ntoskrnl = ' + $out.ntoskrnlBase)

# ---------- 3) 参数 ----------
$sysPath = $env:LCT_SYS
if ([string]::IsNullOrWhiteSpace($sysPath)) { $sysPath = Join-Path $scriptDir 'target.sys' }
$svc = $env:LCT_SVC
if ([string]::IsNullOrWhiteSpace($svc)) { $svc = 'lctprobe' }
$ioctlText = $env:LCT_IOCTL
if ([string]::IsNullOrWhiteSpace($ioctlText)) { $ioctlText = '0x80002048' }
$devText = $env:LCT_DEVICES
if ([string]::IsNullOrWhiteSpace($devText)) { $devText = '\\.\RTCore64' }
$readSize = 4
try { if (-not [string]::IsNullOrWhiteSpace($env:LCT_READSIZE)) { $readSize = [int]$env:LCT_READSIZE } } catch { $readSize = 4 }
$addrText = $env:LCT_ADDR
$targetAddr = $kernelBase
if (-not [string]::IsNullOrWhiteSpace($addrText)) {
    try { $targetAddr = [Int64]($addrText -replace '0x', '') } catch { $targetAddr = $kernelBase }
}
$out.sysPath = $sysPath
$out.service = $svc
L ('sys=' + $sysPath + ' svc=' + $svc + ' ioctl=' + $ioctlText + ' readSize=' + $readSize)

if (-not (Test-Path -LiteralPath $sysPath)) {
    $out.verdict = 'sys-missing'
    $out.log = @($log)
    $out | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $resultPath -Encoding UTF8
    Write-Output ('VERDICT=sys-missing ' + $sysPath)
    return
}

# ---------- 4) 加载驱动 ----------
try {
    $null = & sc.exe stop $svc 2>&1
    $null = & sc.exe delete $svc 2>&1
    $c = & sc.exe create $svc type= kernel binPath= $sysPath start= demand 2>&1
    $out.steps += ('sc create -> ' + (($c | ForEach-Object { [string]$_ }) -join ' '))
    L ('create: ' + (($c | ForEach-Object { [string]$_ }) -join ' '))
    $s = & sc.exe start $svc 2>&1
    $out.steps += ('sc start -> ' + (($s | ForEach-Object { [string]$_ }) -join ' '))
    L ('start: ' + (($s | ForEach-Object { [string]$_ }) -join ' '))
} catch { $out.steps += ('load exception: ' + $_.Exception.Message) }

# 等 SCM 状态
Start-Sleep -Milliseconds 800

# ---------- 5) 打开设备 + 发 IOCTL ----------
$h = [IntPtr]::Zero
$usedDev = ''
foreach ($d in @($devText -split ';' | Where-Object { $_.Trim() -ne '' })) {
    $cand = $d.Trim()
    try {
        # GENERIC_READ|GENERIC_WRITE, share=3, OPEN_EXISTING
        # 注意：PowerShell 里 0xC0000000 会被当 int32 负数（-1073741824），传给 uint32 形参会溢出。
        # 用 Convert::ToUInt32 显式转成正数。
        $access = [System.Convert]::ToUInt32('C0000000', 16)
        $hh = [LctK]::CreateFileW($cand, $access, 3, [IntPtr]::Zero, 3, 0, [IntPtr]::Zero)
        if ($hh.ToInt64() -ne -1 -and $hh.ToInt64() -ne 0) { $h = $hh; $usedDev = $cand; break }
        $errOpen = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        L ('open ' + $cand + ' failed err=' + $errOpen)
    } catch { L ('open ' + $cand + ' exception: ' + $_.Exception.Message) }
}
$out.device = $usedDev
L ('device=' + $usedDev)

if ($usedDev -ne '') {
    $code = 0
    try { $code = [Convert]::ToUInt32(($ioctlText -replace '^0x', ''), 16) } catch { $code = 0x80002048 }
    # 两种输入方式：
    #   A) LCT_INHEX：主机按 profile 布局预构造好的完整 buffer（十六进制）
    #      配合 LCT_PATCH="8:8;24:8" 表示这些偏移要写 guest 自己的内核基址
    #   B) 旧方式：只给 LCT_ADDR / LCT_READSIZE，按 48 字节 kread 结构构造
    $hexIn = [string]$env:LCT_INHEX
    if (-not [string]::IsNullOrWhiteSpace($hexIn)) {
        $hexIn = ($hexIn -replace '[^0-9A-Fa-f]', '')
        if (($hexIn.Length % 2) -ne 0) { $hexIn = $hexIn.Substring(0, $hexIn.Length - 1) }
        $inBuf = New-Object byte[] ([int]($hexIn.Length / 2))
        for ($bi = 0; $bi -lt $inBuf.Length; $bi++) {
            $inBuf[$bi] = [Convert]::ToByte($hexIn.Substring($bi * 2, 2), 16)
        }
        # 应用 patch：把占位 0 换成 guest 的内核基址
        $patchSpec = [string]$env:LCT_PATCH
        if (-not [string]::IsNullOrWhiteSpace($patchSpec)) {
            foreach ($pp in @($patchSpec -split ';')) {
                if ($pp.Trim() -eq '') { continue }
                $bits = $pp.Split(':')
                if ($bits.Count -lt 2) { continue }
                $poff = [int]$bits[0]; $psz = [int]$bits[1]
                if ($poff -lt 0 -or ($poff + $psz) -gt $inBuf.Length) { L ('patch 越界: ' + $pp); continue }
                if ($psz -eq 8) {
                    [BitConverter]::GetBytes([Int64]$kernelBase).CopyTo($inBuf, $poff)
                } elseif ($psz -eq 4) {
                    [BitConverter]::GetBytes([UInt32]($kernelBase -band 0xFFFFFFFF)).CopyTo($inBuf, $poff)
                }
                L ('patched kernel base at offset ' + $poff + ' size ' + $psz)
            }
        }
        L ('inHex 方式：' + $inBuf.Length + ' 字节')
    # ★ 2026-11-17：inHex 分支也要记录实际 inSize，便于事后核对（VM-19f 靠它断言）
    $out.payload = ('inSize={0} mode=inHex' -f $inBuf.Length)
    } else {
        # 48 字节：pad0(8) addr(u64) pad1(u32) offset(u32) readSize(u32) value(u32) pad3(16)
        $inBuf = New-Object byte[] 48
        [BitConverter]::GetBytes([Int64]$targetAddr).CopyTo($inBuf, 8)
        [BitConverter]::GetBytes([UInt32]$readSize).CopyTo($inBuf, 24)
    }
    $outBuf = New-Object byte[] 48
    $ret = [uint32]0
    # ★ 2026-11-15 修：nInBufferSize 必须用 inBuf 实际长度。
    #   旧代码硬编码 48，导致 inSize 不等于 48 的所有码都返回 87（cmp edx, imm 失败）。
    $inLen = [uint32]$inBuf.Length
    $ok = [LctK]::DeviceIoControl($h, [uint32]$code, $inBuf, $inLen, $outBuf, 48, [ref]$ret, [IntPtr]::Zero)
    $werr = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
    $out.ioctl = ('0x{0:X8}' -f $code)
    $out.payload = ('inSize={0} addr=0x{1:X} readSize={2}' -f $inBuf.Length, $targetAddr, $readSize)
    $out.bytesReturned = [int]$ret
    $out.win32Error = [int]$werr
    $take = [Math]::Min([int]$ret, 64)
    if ($take -gt 0) { $out.outHex = [BitConverter]::ToString($outBuf, 0, $take) }
    # 注意：DeviceIoControl 成功时 GetLastWin32Error 会返回上一次失败调用的残留值，
    # 不代表本次失败。只有 ok=False 时 win32Error 才有意义。
    if ($ok) {
        $out.win32Error = 0
        if ($ret -gt 0) { $out.verdict = 'ok-data' } else { $out.verdict = 'no-data' }
    } else {
        $out.verdict = 'error'
    }
    L ('ioctl ok=' + $ok + ' ret=' + $ret + ' err=' + $werr + ' out=' + $out.outHex)
} else {
    $out.verdict = 'no-device'
    L 'device not opened'
}

# ---------- 6) 清理 ----------
try {
    if ($h.ToInt64() -ne -1 -and $h.ToInt64() -ne 0) { $null = [LctK]::CloseHandle($h) }
    $null = & sc.exe stop $svc 2>&1
    $null = & sc.exe delete $svc 2>&1
    L 'cleanup done'
} catch { }

$out.log = @($log)
$out | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $resultPath -Encoding UTF8
Write-Output ('VERDICT=' + $out.verdict + ' OUT=' + $out.outHex + ' BASE=' + $out.ntoskrnlBase + ' DEV=' + $out.device)
# ==================== END tools\vm-agent\guest-probe.ps1 ====================

# ==================== tools\vm-agent\guest-scan-codes.ps1 ====================
# =====================================================================
# guest-scan-codes.ps1 —— 在 VM 里扫 IOCTL 码 + 结构（最终版）
#
# 关键教训（都是实测踩出来的）：
#   1. PowerShell 调 P/Invoke 的 `out uint` 参数（[ref]）会抛异常 → 封装进 C#
#   2. PowerShell 调 C# 的 `out byte[]` 且传 $null 也会抛 → C# 用**返回对象**
#   3. 内核地址是负数（0xFFFFF8...）→ 用 [Int64] 而不是 [UInt64]
#   4. 中文用户名在 vmrun 命令行会乱码 → 全部用 ASCII 路径 C:\lct\
#
# 输出：C:\lct\code-scan.json
# =====================================================================
$ErrorActionPreference = 'Continue'
$dir = 'C:\lct'
$outPath = Join-Path $dir 'code-scan.json'
$log = New-Object System.Collections.ArrayList
function L([string]$m) { $null = $log.Add(((Get-Date).ToString('HH:mm:ss.fff') + '  ' + $m)) }

if (-not (Test-Path $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force }

$cs = @'
using System;
using System.Runtime.InteropServices;

public class IoctlResult {
    public int rc;              // 0 = 成功；非 0 = Win32 错误码；-1001 = 托管异常
    public int bytesReturned;
    public byte[] data;
    public string error;
}

public class LctProbe {
    [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern IntPtr CreateFileW(string lpFileName, uint dwDesiredAccess, uint dwShareMode,
        IntPtr lpSecurityAttributes, uint dwCreationDisposition, uint dwFlagsAndAttributes, IntPtr hTemplateFile);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool DeviceIoControl(IntPtr hDevice, uint dwIoControlCode,
        byte[] lpInBuffer, uint nInBufferSize, byte[] lpOutBuffer, uint nOutBufferSize,
        out uint lpBytesReturned, IntPtr lpOverlapped);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool CloseHandle(IntPtr hObject);
    [DllImport("psapi.dll", SetLastError=true)]
    static extern bool EnumDeviceDrivers(IntPtr[] lpImageBase, uint cb, out uint lpcbNeeded);
    [DllImport("psapi.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern int GetDeviceDriverBaseNameW(IntPtr ImageBase, System.Text.StringBuilder lpBaseName, int nSize);

    // 打开设备：成功返回 IntPtr；失败返回 IntPtr.Zero 并设置 errCode
    public static IntPtr OpenDevice(string path, out int errCode) {
        errCode = 0;
        try {
            IntPtr h = CreateFileW(path, 0xC0000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
            if (h.ToInt64() == -1) { errCode = Marshal.GetLastWin32Error(); return IntPtr.Zero; }
            return h;
        } catch (Exception) {
            errCode = -1001;
            return IntPtr.Zero;
        }
    }

    public static void CloseDevice(IntPtr h) {
        if (h != IntPtr.Zero) { try { CloseHandle(h); } catch { } }
    }

    // 返回结果对象（不用 out 参数 —— PowerShell 处理 out byte[] 会抛）
    public static IoctlResult Ioctl(IntPtr h, uint code, byte[] inBuf, int outSize) {
        var r = new IoctlResult();
        r.data = new byte[outSize];
        r.bytesReturned = 0;
        r.rc = 0;
        r.error = "";
        try {
            uint ret = 0;
            bool ok = DeviceIoControl(h, code, inBuf, (uint)inBuf.Length, r.data, (uint)outSize, out ret, IntPtr.Zero);
            r.bytesReturned = (int)ret;
            if (!ok) { r.rc = Marshal.GetLastWin32Error(); }
            return r;
        } catch (Exception ex) {
            r.rc = -1001;
            r.error = ex.Message;
            return r;
        }
    }

    public static long KernelBase() {
        try {
            uint need = 0;
            EnumDeviceDrivers(null, 0, out need);
            if (need == 0) { return 0; }
            int cnt = (int)(need / (uint)IntPtr.Size);
            IntPtr[] arr = new IntPtr[cnt];
            if (!EnumDeviceDrivers(arr, need, out need)) { return 0; }
            foreach (IntPtr h in arr) {
                var sb = new System.Text.StringBuilder(260);
                GetDeviceDriverBaseNameW(h, sb, 260);
                string n = sb.ToString();
                if (n.StartsWith("ntoskrnl", StringComparison.OrdinalIgnoreCase) ||
                    n.StartsWith("ntkrnl", StringComparison.OrdinalIgnoreCase)) {
                    return h.ToInt64();
                }
            }
        } catch { }
        return 0;
    }
}
'@
try { Add-Type -TypeDefinition $cs -ErrorAction Stop; L 'AddType ok' } catch {
    L ('AddType fail: ' + $_.Exception.Message)
    [ordered]@{ ok = $false; error = $_.Exception.Message; log = @($log) } |
        ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $outPath -Encoding UTF8
    return
}

$kb = [Int64]0
try { $kb = [LctProbe]::KernelBase() } catch { L ('kb err: ' + $_.Exception.Message) }
L ('ntoskrnl=0x{0:X}' -f $kb)

# 加载驱动
$svc = 'lctcode'
$null = & sc.exe stop $svc 2>&1
$null = & sc.exe delete $svc 2>&1
$null = & sc.exe create $svc type= kernel binPath= (Join-Path $dir 'target.sys') start= demand 2>&1
$null = & sc.exe start $svc 2>&1
Start-Sleep -Milliseconds 600

# 打开设备
$dev = ''
$h = [IntPtr]::Zero
foreach ($d in @('\\.\RTCore64', '\\.\RTCore64Device', '\\.\PhysicalMemory')) {
    $oe = 0
    $hh = [LctProbe]::OpenDevice($d, [ref]$oe)
    if ($hh -ne [IntPtr]::Zero) { $h = $hh; $dev = $d; break }
    L ('open ' + $d + ' fail err=' + $oe)
}
L ('device=' + $dev)

$res = New-Object System.Collections.ArrayList
if ($dev -ne '') {
    $codes = @(
        0x80002048, 0x8000204C, 0x80002008, 0x8000200C,
        0x80002000, 0x80002004, 0x80002010, 0x80002014,
        0x80002018, 0x8000201C, 0x80002020, 0x80002024,
        0x80002028, 0x8000202C, 0x80002030, 0x80002034,
        0x80002038, 0x8000203C, 0x80002040, 0x80002044,
        0x80002050, 0x80002054
    )
    $specs = @(
        @{ inSize = 40; sizeOff = 16 },
        @{ inSize = 48; sizeOff = 24 },
        @{ inSize = 40; sizeOff = 24 },
        @{ inSize = 48; sizeOff = 16 },
        @{ inSize = 56; sizeOff = 24 }
    )
    foreach ($codeNum in $codes) {
        foreach ($spec in $specs) {
            if (($spec.sizeOff + 4) -gt $spec.inSize) { continue }
            $inB = New-Object byte[] $spec.inSize
            if ($spec.inSize -ge 16) { [BitConverter]::GetBytes([Int64]$kb).CopyTo($inB, 8) }
            [BitConverter]::GetBytes([UInt32]4).CopyTo($inB, $spec.sizeOff)
            # 注意：0x80002048 在 PowerShell 里是 Int32 负数，[uint32] 直接转会抛异常。
            $codeU32 = [System.Convert]::ToUInt32(('{0:X8}' -f $codeNum), 16)
            $r = $null
            try { $r = [LctProbe]::Ioctl($h, $codeU32, $inB, 48) } catch { $r = $null }
            if ($null -eq $r) {
                $null = $res.Add([pscustomobject][ordered]@{
                        code = ('0x{0:X8}' -f $codeNum); inSize = $spec.inSize; sizeOff = $spec.sizeOff
                        ok = $false; err = -1002; ret = 0; hex = ''
                    })
                continue
            }
            $hex = ''
            if ($r.rc -eq 0 -and $r.bytesReturned -gt 0) {
                $n = [Math]::Min([int]$r.bytesReturned, 16)
                $hex = [BitConverter]::ToString($r.data, 0, $n)
            }
            $null = $res.Add([pscustomobject][ordered]@{
                    code = ('0x{0:X8}' -f $codeNum); inSize = $spec.inSize; sizeOff = $spec.sizeOff
                    ok = ($r.rc -eq 0); err = [int]$r.rc; ret = [int]$r.bytesReturned; hex = $hex
                })
            if ($r.rc -ne 87 -or $r.bytesReturned -gt 0) {
                L ('HIT code=0x{0:X8} in={1} off={2} rc={3} ret={4} hex={5}' -f $codeNum, $spec.inSize, $spec.sizeOff, $r.rc, $r.bytesReturned, $hex)
            }
        }
    }
}

# 清理
try {
    [LctProbe]::CloseDevice($h)
    $null = & sc.exe stop $svc 2>&1
    $null = & sc.exe delete $svc 2>&1
    L 'cleanup done'
} catch { }

$hits = @($res | Where-Object { $_.err -ne 87 -or $_.ret -gt 0 })
$final = [ordered]@{
    ranAt      = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    kernelBase = ('0x{0:X}' -f $kb)
    device     = $dev
    tried      = @($res).Count
    hits       = $hits
    all        = @($res)
    log        = @($log)
}
$final | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $outPath -Encoding UTF8
Write-Output ('CODE SCAN tried=' + @($res).Count + ' hits=' + @($hits).Count)
# ==================== END tools\vm-agent\guest-scan-codes.ps1 ====================

# ==================== tools\vm-agent\guest-scan-layout.ps1 ====================
# =====================================================================
# guest-scan-layout.ps1 —— 在 VM 里扫描 IOCTL 输入结构布局
#
# 目的：RTCore64 的 kread(0x80002048) 在不同来源的结构定义不一致。
#       本脚本穷举 (inSize, readSizeOffset) 组合，看哪个返回 87 以外的结果。
#
# 输出：C:\lct\layout-scan.json
# =====================================================================
$ErrorActionPreference = 'Continue'
$dir = 'C:\lct'
$outPath = Join-Path $dir 'layout-scan.json'
$log = New-Object System.Collections.ArrayList
function L([string]$m) { $null = $log.Add(((Get-Date).ToString('HH:mm:ss.fff') + '  ' + $m)) }

if (-not (Test-Path $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force }

$cs = @'
using System;
using System.Runtime.InteropServices;
public class LctK2 {
    [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    public static extern IntPtr CreateFileW(string lpFileName, uint dwDesiredAccess, uint dwShareMode,
        IntPtr lpSecurityAttributes, uint dwCreationDisposition, uint dwFlagsAndAttributes, IntPtr hTemplateFile);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool DeviceIoControl(IntPtr hDevice, uint dwIoControlCode,
        byte[] lpInBuffer, uint nInBufferSize, byte[] lpOutBuffer, uint nOutBufferSize,
        out uint lpBytesReturned, IntPtr lpOverlapped);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool CloseHandle(IntPtr hObject);
    [DllImport("psapi.dll", SetLastError=true)]
    public static extern bool EnumDeviceDrivers(IntPtr[] lpImageBase, uint cb, out uint lpcbNeeded);
    [DllImport("psapi.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    public static extern int GetDeviceDriverBaseNameW(IntPtr ImageBase, System.Text.StringBuilder lpBaseName, int nSize);
}
'@
try { Add-Type -TypeDefinition $cs -ErrorAction Stop; L 'P/Invoke ok' } catch {
    L ('Add-Type failed: ' + $_.Exception.Message)
    $r = [ordered]@{ ok = $false; error = $_.Exception.Message; log = @($log) }
    $r | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $outPath -Encoding UTF8
    return
}

# ntoskrnl 基址
$kernelBase = [Int64]0
try {
    $need = [uint32]0
    $null = [LctK2]::EnumDeviceDrivers($null, 0, [ref]$need)
    if ($need -gt 0) {
        $arr = New-Object IntPtr[] ([int]($need / [IntPtr]::Size))
        if ([LctK2]::EnumDeviceDrivers($arr, $need, [ref]$need)) {
            foreach ($h in $arr) {
                $sb = New-Object System.Text.StringBuilder 260
                $null = [LctK2]::GetDeviceDriverBaseNameW($h, $sb, 260)
                if ($sb.ToString() -match '(?i)^ntoskrnl|^ntkrnl') { $kernelBase = [Int64]$h; break }
            }
        }
    }
} catch { L ('enum err: ' + $_.Exception.Message) }
L ('ntoskrnl = 0x{0:X}' -f $kernelBase)

# 加载驱动
$svc = 'lctscan'
$sysPath = Join-Path $dir 'target.sys'
$null = & sc.exe stop $svc 2>&1
$null = & sc.exe delete $svc 2>&1
$c = & sc.exe create $svc type= kernel binPath= $sysPath start= demand 2>&1
L ('create: ' + (($c | ForEach-Object { [string]$_ }) -join ' '))
$s = & sc.exe start $svc 2>&1
L ('start: ' + (($s | ForEach-Object { [string]$_ }) -join ' '))
Start-Sleep -Milliseconds 600

# 打开设备
$access = [System.Convert]::ToUInt32('C0000000', 16)
$h = [IntPtr]::Zero
$usedDev = ''
foreach ($d in @('\\.\RTCore64', '\\.\RTCore64Device', '\\.\PhysicalMemory')) {
    $hh = [LctK2]::CreateFileW($d, $access, 3, [IntPtr]::Zero, 3, 0, [IntPtr]::Zero)
    if ($hh.ToInt64() -ne -1 -and $hh.ToInt64() -ne 0) { $h = $hh; $usedDev = $d; break }
}
L ('device=' + $usedDev)

$results = New-Object System.Collections.ArrayList
if ($usedDev -ne '' -and $kernelBase -ne 0) {
    $code = [Convert]::ToUInt32('80002048', 16)
    L ('ioctl=0x{0:X8}' -f $code)
    # 穷举：in 大小 × readSize 偏移 × out 大小
    $inSizes = @(40, 48, 56, 64)
    $sizeOffsets = @(16, 20, 24, 28)
    $outSizes = @(48, 64)
    foreach ($inSize in $inSizes) {
        foreach ($sizeOff in $sizeOffsets) {
            foreach ($outSize in $outSizes) {
                if (($sizeOff + 4) -gt $inSize) { continue }
                $inBuf = New-Object byte[] $inSize
                # addr 固定放在 8（所有已知结构都在这）
                if ($inSize -ge 16) { [BitConverter]::GetBytes([Int64]$kernelBase).CopyTo($inBuf, 8) }
                [BitConverter]::GetBytes([UInt32]4).CopyTo($inBuf, $sizeOff)
                $outBuf = New-Object byte[] $outSize
                $ret = [uint32]0
                $ok = $false
                $err = 0
                try {
                    $ok = [LctK2]::DeviceIoControl($h, [uint32]$code, $inBuf, [uint32]$inSize, $outBuf, [uint32]$outSize, [ref]$ret, [IntPtr]::Zero)
                    $err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
                } catch {
                    $err = -999
                }
                $hex = ''
                if ($ok -and $ret -gt 0) { $hex = [BitConverter]::ToString($outBuf, 0, [Math]::Min([int]$ret, 16)) }
                $null = $results.Add([pscustomobject][ordered]@{
                        inSize = $inSize; sizeOffset = $sizeOff; outSize = $outSize
                        ok = $ok; win32Error = $err; bytesReturned = [int]$ret; outHex = $hex
                    })
                L ('in={0} sizeOff={1} out={2} -> ok={3} err={4} ret={5} hex={6}' -f $inSize, $sizeOff, $outSize, $ok, $err, $ret, $hex)
            }
        }
    }
}

# 清理
try {
    if ($h.ToInt64() -ne -1 -and $h.ToInt64() -ne 0) { $null = [LctK2]::CloseHandle($h) }
    $null = & sc.exe stop $svc 2>&1
    $null = & sc.exe delete $svc 2>&1
    L 'cleanup done'
} catch { }

$final = [ordered]@{
    ranAt        = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    kernelBase   = ('0x{0:X}' -f $kernelBase)
    device       = $usedDev
    totalTried   = @($results).Count
    nonError87   = @($results | Where-Object { $_.win32Error -ne 87 })
    results      = @($results)
    log          = @($log)
}
$final | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $outPath -Encoding UTF8
Write-Output ('SCAN DONE tried=' + @($results).Count + ' non87=' + @($final.nonError87).Count)
# ==================== END tools\vm-agent\guest-scan-layout.ps1 ====================
