# LocalConfigTool - 生成"AI 特供阅读包"
# 目的：把 47 个文件按"阅读主题"合并成 <= 20 个，便于一次上传给 AI。
# 用法：pwsh -File tools\Build-AiPack.ps1
# 产物：dist\ai-pack\  +  dist\LocalConfigTool-ai-pack-<时间>.zip
# 删除旧产物一律走回收站（本机铁律）。
[CmdletBinding()]
param(
    [string]$OutDir = ''
)
$ErrorActionPreference = 'Stop'
$toolRoot = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($OutDir)) { $OutDir = Join-Path $toolRoot 'dist\ai-pack' }

Add-Type -AssemblyName Microsoft.VisualBasic
if (Test-Path -LiteralPath $OutDir) {
    try { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($OutDir, 'OnlyErrorDialogs', 'SendToRecycleBin') }
    catch { Write-Warning ('旧产物目录删除失败（忽略）: ' + $_.Exception.Message) }
}
$null = New-Item -ItemType Directory -Path $OutDir -Force

function Get-Rel($relPath) { return (Join-Path $toolRoot $relPath) }
function Add-Section {
    param([System.Text.StringBuilder]$Sb, [string]$RelPath, [string]$Marker = '')
    if ($Marker -eq '') { $Marker = $RelPath }
    $p = Get-Rel $RelPath
    if (-not (Test-Path -LiteralPath $p)) { $null = $Sb.AppendLine('# [缺失] ' + $Marker); return }
    $null = $Sb.AppendLine('')
    $null = $Sb.AppendLine('# ==================== ' + $Marker + ' ====================')
    $txt = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8)
    $null = $Sb.Append($txt.TrimEnd())
    $null = $Sb.AppendLine()
    $null = $Sb.AppendLine('# ==================== END ' + $Marker + ' ====================')
}
function Write-Section {
    param([string]$OutName, [string]$RelPath, [string]$Marker = '')
    $sb = New-Object System.Text.StringBuilder
    Add-Section -Sb $sb -RelPath $RelPath -Marker $Marker
    [IO.File]::WriteAllText((Join-Path $OutDir $OutName), $sb.ToString(), (New-Object System.Text.UTF8Encoding($true)))
    Write-Host ('  + ' + $OutName)
}
function Write-Merged {
    param([string]$OutName, [string[]]$RelPaths)
    $sb = New-Object System.Text.StringBuilder
    foreach ($r in $RelPaths) { Add-Section -Sb $sb -RelPath $r }
    [IO.File]::WriteAllText((Join-Path $OutDir $OutName), $sb.ToString(), (New-Object System.Text.UTF8Encoding($true)))
    Write-Host ('  + ' + $OutName + '  (' + @($RelPaths).Count + ' 个源文件)')
}

Write-Host '=== 生成 AI 特供阅读包 ==='

# 00 入口
Write-Section -OutName '00-READ-FIRST.md' -RelPath 'tools\ai-pack-readme.md' -Marker 'AI-PACK-README'

# 01 项目总览
Write-Section -OutName '01-README.md' -RelPath 'README.md'

# 02 方法论（为什么这么设计）
Write-Merged -OutName '02-methodology.md' -RelPaths @(
    'docs\DESIGN.md'
    'docs\WORKFLOW.md'
)

# 03 引擎入口
Write-Merged -OutName '03-core-engine.ps1' -RelPaths @(
    'core\Engine.ps1'
    'core\Engine.psm1'
)

# 04 驱动分析（第二代核心）
Write-Merged -OutName '04-core-driver.psm1' -RelPaths @(
    'core\Drivers.psm1'
    'core\DriverProfiles.psm1'
    'core\DriverVm.psm1'
    'core\DriverMap.psm1'
    'core\DriverProbe.psm1'
    'core\DriverAudit.psm1'
)

# 05 系统配置（第一代）
Write-Merged -OutName '05-core-system.psm1' -RelPaths @(
    'core\Registry.psm1'
    'core\Accounts.psm1'
    'core\Processes.psm1'
    'core\Wdac.psm1'
    'core\WatchHost.psm1'
    'core\Capabilities.psm1'
    'core\Samples.psm1'
)

# 06 支撑模块
Write-Merged -OutName '06-core-support.psm1' -RelPaths @(
    'core\Logging.psm1'
    'core\Backup.psm1'
    'core\Plugins.psm1'
    'core\PluginSdk.psm1'
    'core\Ai.psm1'
)

# 07 工具 / MCP
$toolsRoot = Get-Rel 'tools'
$toolFiles = @(
    Get-ChildItem $toolsRoot -Recurse -File -Filter '*.ps1' -EA SilentlyContinue |
        Where-Object { $_.Name -ne 'Build-AiPack.ps1' } |
        ForEach-Object { 'tools\' + $_.FullName.Substring($toolsRoot.Length + 1) }
)
Write-Merged -OutName '07-tools.ps1' -RelPaths @($toolFiles)

# 08 契约 + 架构
Write-Merged -OutName '08-docs-contract.md' -RelPaths @(
    'docs\CONTRACT.md'
    'docs\ARCHITECTURE.md'
)

# 09 踩坑
Write-Section -OutName '09-docs-pitfalls.md' -RelPath 'docs\PITFALLS.md'

# 10 接入 + 其他文档
Write-Merged -OutName '10-docs-integration.md' -RelPaths @(
    'docs\MCP-INTEGRATION.md'
    'docs\history\ANALYSIS-ROADMAP.md'
    'docs\reference\PLUGIN-SDK.md'
    'docs\reference\DESIGN-RIZIN.md'
    'docs\reference\DRIVER-ABI.md'
    'docs\reference\AI-INTERFACE.md'
    'docs\reference\UI-JAVA.md'
    'docs\reference\CAPABILITY-ROUTES.md'
    'docs\reference\SAMPLES.md'
    'docs\reference\CTL-SIMPLIFY.md'
    'core\driver-profiles\README.md'
)

# 11 预设
$presetSb = New-Object System.Text.StringBuilder
foreach ($f in @(Get-ChildItem (Get-Rel 'presets') -File -Filter '*.json' -EA SilentlyContinue)) {
    $null = $presetSb.AppendLine('// ==================== presets\' + $f.Name + ' ====================')
    $null = $presetSb.AppendLine([IO.File]::ReadAllText($f.FullName, [Text.Encoding]::UTF8).TrimEnd())
    $null = $presetSb.AppendLine()
}
[IO.File]::WriteAllText((Join-Path $OutDir '11-presets.json'), $presetSb.ToString(), (New-Object System.Text.UTF8Encoding($true)))
Write-Host '  + 11-presets.json'

# 12 样本
$samplesSb = New-Object System.Text.StringBuilder
foreach ($f in @(Get-ChildItem (Get-Rel 'samples') -File -EA SilentlyContinue)) {
    $null = $samplesSb.AppendLine('// ==================== samples\' + $f.Name + ' ====================')
    if ($f.Extension -eq '.json') {
        $null = $samplesSb.AppendLine([IO.File]::ReadAllText($f.FullName, [Text.Encoding]::UTF8).TrimEnd())
    } else {
        $null = $samplesSb.AppendLine('// (二进制 ' + $f.Length + ' 字节；sha256 见 PITFALLS / 项目记忆)')
    }
    $null = $samplesSb.AppendLine()
}
[IO.File]::WriteAllText((Join-Path $OutDir '12-samples.json'), $samplesSb.ToString(), (New-Object System.Text.UTF8Encoding($true)))
Write-Host '  + 12-samples.json'

# 13 插件
Write-Merged -OutName '13-plugins.md' -RelPaths @('plugins\cve-2026-49176\README.md')

# ---- 统计 ----
$files = @(Get-ChildItem $OutDir -File)
Write-Host ''
Write-Host ('=== 产物: ' + $files.Count + ' 个文件, ' + [math]::Round((($files | Measure-Object -Property Length -Sum).Sum / 1KB), 1) + ' KB ===')
foreach ($f in ($files | Sort-Object Name)) {
    Write-Host ('  {0,-24} {1,8} KB' -f $f.Name, [math]::Round($f.Length / 1KB, 1))
}
if ($files.Count -gt 20) {
    Write-Warning ('文件数 ' + $files.Count + ' 超过 20，某些平台单次上传会失败')
} else {
    Write-Host ''
    Write-Host ('OK 文件数 ' + $files.Count + ' <= 20，可一次上传')
}

# ---- 打包 ----
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$distRoot = Split-Path $OutDir -Parent
$zip = Join-Path $distRoot ('LocalConfigTool-ai-pack-' + (Get-Date -Format 'yyyyMMdd-HHmm') + '.zip')
Get-ChildItem $distRoot -Filter 'LocalConfigTool-ai-pack-*.zip' -EA SilentlyContinue | ForEach-Object {
    try { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($_.FullName, 'OnlyErrorDialogs', 'SendToRecycleBin') } catch { }
}
$fs = [IO.File]::Open($zip, [IO.FileMode]::Create)
try {
    $za = New-Object IO.Compression.ZipArchive($fs, [IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($fp in @(Get-ChildItem -LiteralPath $OutDir -File | Sort-Object Name)) {
            $en = $za.CreateEntry($fp.Name, [IO.Compression.CompressionLevel]::Optimal)
            $es = $en.Open()
            try { $b = [IO.File]::ReadAllBytes($fp.FullName); if ($b.Length -gt 0) { $es.Write($b, 0, $b.Length) } } finally { $es.Dispose() }
        }
    } finally { $za.Dispose() }
} finally { $fs.Dispose() }
Write-Host ''
Write-Host ('OK 打包: ' + $zip + '  (' + [math]::Round((Get-Item $zip).Length / 1KB, 1) + ' KB)')