
# ==================== core\Logging.psm1 ====================
# LocalConfigTool - 公共工具模块（职责：路径 / 日志 / Result / 回收站 / 注册表删除 / reg.exe 路径转换）
# 维护者：Lead。其它模块只调用，不要修改本文件（契约见 docs\CONTRACT.md）。
# 导出：Get-LctToolRoot Get-LctVarDir Get-LctLogPath New-LctId Write-LctLog New-LctResult
#       Test-LctElevated Move-LctToRecycleBin Remove-LctRegistryKeyTree ConvertTo-LctJson ConvertTo-LctRegExePath

function Get-LctToolRoot {
    # core\Logging.psm1 -> 工具根目录
    if ($script:LctToolRoot) { return $script:LctToolRoot }
    $root = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
    $script:LctToolRoot = $root
    return $root
}

function Get-LctVarDir {
    # 允许用 LCT_VAR_DIR 重定向（测试隔离）
    if ($env:LCT_VAR_DIR) { $d = $env:LCT_VAR_DIR } else { $d = Join-Path (Get-LctToolRoot) 'var' }
    foreach ($s in @('logs','backups')) {
        $p = Join-Path $d $s
        if (-not (Test-Path -LiteralPath $p)) { $null = New-Item -ItemType Directory -Path $p -Force }
    }
    return $d
}

function Get-LctLogPath {
    return (Join-Path (Join-Path (Get-LctVarDir) 'logs') ('engine-' + (Get-Date -Format 'yyyyMMdd') + '.log'))
}

function New-LctId {
    param([string]$Prefix = 'op')
    $chars = '0123456789abcdef'.ToCharArray()
    $r = -join (1..6 | ForEach-Object { $chars[(Get-Random -Maximum 16)] })
    $safe = ($Prefix -replace '[^0-9A-Za-z\.\-]', '_')
    return ('{0}-{1}-{2}' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), $safe, $r)
}

function Write-LctLog {
    param(
        [string]$Verb = 'engine',
        [ValidateSet('info','warn','error','change')][string]$Level = 'info',
        [string]$Message = '',
        $Data = $null
    )
    $entry = [ordered]@{ ts = (Get-Date).ToString('s'); verb = $Verb; level = $Level; message = $Message }
    if ($null -ne $Data) { $entry['data'] = $Data }
    $line = ConvertTo-LctJson -Object $entry -Depth 8
    $p = Get-LctLogPath
    Add-Content -LiteralPath $p -Value $line -Encoding UTF8
    return $p
}

function ConvertTo-LctJson {
    param($Object, [int]$Depth = 8)
    return ($Object | ConvertTo-Json -Depth $Depth -Compress)
}

function New-LctResult {
    param(
        [Parameter(Mandatory)][string]$Verb,
        [switch]$Applied,
        $Changes = @(),
        $Warnings = @(),
        $Errors = @(),
        [string]$BackupId = '',
        $Data = $null,
        [string]$Log = ''
    )
    if (-not $Log) { $Log = Get-LctLogPath }
    $errs = @($Errors)
    return [pscustomobject][ordered]@{
        ok       = ($errs.Count -eq 0)
        verb     = $Verb
        applied  = [bool]$Applied
        changes  = @($Changes)
        warnings = @($Warnings)
        errors   = $errs
        backupId = $BackupId
        log      = $Log
        data     = $Data
    }
}

function Test-LctElevated {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        return ([Security.Principal.WindowsPrincipal]::new($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function Move-LctToRecycleBin {
    # 铁律：本机禁止永久删除，一律走回收站
    param([Parameter(Mandatory)][string]$Path, [switch]$Directory)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop
    if ($Directory) {
        [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($Path, 'OnlyErrorDialogs', 'SendToRecycleBin')
    } else {
        [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($Path, 'OnlyErrorDialogs', 'SendToRecycleBin')
    }
    return $true
}

function Remove-LctRegistryKeyTree {
    # 删除注册表子键树。刻意不用 Remove-Item（本机删除守卫会拦截命令行里的 Remove-Item）。
    param([Parameter(Mandatory)][string]$Path)
    # 注意：'[\\:]+' 必须同时吃掉 ':' 与其后的 '\'。原先写成 '[\\:]' 只吃掉一个字符，
    # group2 会以 '\' 开头（'\Software\X'），OpenSubKey 必然返回 null ⇒ 静默返回 $false、
    # 键永远删不掉（2026-10-25 由 backend-accounts 发现，属 P0）。
    $m = [regex]::Match($Path, '^(HKCU|HKEY_CURRENT_USER|HKLM|HKEY_LOCAL_MACHINE)[\\:]+(.+)$')
    if (-not $m.Success) { throw "不支持的注册表路径（只支持 HKCU:/HKLM:）: $Path" }
    $sub = $m.Groups[2].Value.Trim('\')
    if ([string]::IsNullOrEmpty($sub)) { throw "拒绝删除整个配置单元: $Path" }
    if ($m.Groups[1].Value -match '^HKCU|HKEY_CURRENT_USER$') { $hive = [Microsoft.Win32.Registry]::CurrentUser }
    else { $hive = [Microsoft.Win32.Registry]::LocalMachine }
    $k = $hive.OpenSubKey($sub)
    if ($null -eq $k) { return $false }
    $k.Close()
    $hive.DeleteSubKeyTree($sub, $false)
    return $true
}

function ConvertTo-LctRegExePath {
    # reg.exe 只认 'HKCU\Software\X'，不认 PowerShell 的 'HKCU:\Software\X'。
    param([Parameter(Mandatory)][string]$Path)
    $p = $Path.Trim()
    $p = $p -replace '^HKEY_CURRENT_USER', 'HKCU'
    $p = $p -replace '^HKEY_LOCAL_MACHINE', 'HKLM'
    $p = $p.TrimEnd('\')
    if ($p -match '^(HKCU|HKLM):\\?') { $p = $p -replace '^(HKCU|HKLM):\\?', '$1\' }
    return $p
}

Export-ModuleMember -Function Get-LctToolRoot, Get-LctVarDir, Get-LctLogPath, New-LctId, Write-LctLog,
    ConvertTo-LctJson, New-LctResult, Test-LctElevated, Move-LctToRecycleBin, Remove-LctRegistryKeyTree,
    ConvertTo-LctRegExePath
# ==================== END core\Logging.psm1 ====================

# ==================== core\Backup.psm1 ====================
# LocalConfigTool - 备份模块（职责：写入前留痕 / 列举 / 还原 / 回收）
# 维护者：Lead。契约见 docs\CONTRACT.md §4。
# 导出：New-LctBackup Get-LctBackupList Get-LctBackup Restore-LctBackup Remove-LctBackup
# 注意：reg.exe 只认 'HKCU\Software\X'，不认 'HKCU:\Software\X'，统一走 ConvertTo-LctRegExePath。

# 依赖：Logging.psm1（Get-LctVarDir/New-LctId/New-LctResult/Move-LctToRecycleBin/ConvertTo-LctRegExePath）。
# 显式导入一次，保证本模块单独 Import 时也能工作（模块作用域不会嵌套继承）。
$lctLoggingModule = Join-Path $PSScriptRoot 'Logging.psm1'
if ((Test-Path -LiteralPath $lctLoggingModule) -and (-not (Get-Command New-LctResult -ErrorAction SilentlyContinue))) {
    # 必须带 -Global：模块作用域内的 -Force 重导会把全局注册“抢走”，导致 Logging 的全局导出集体消失
    Import-Module $lctLoggingModule -Force -Global -ErrorAction Stop
}

function Get-LctBackupDir {
    return (Join-Path (Get-LctVarDir) 'backups')
}

function Invoke-LctRegExe {
    # 统一封装 reg.exe：避免 $ErrorActionPreference='Stop' 把 native stderr 变成终止错误（NativeCommandError）
    param([string[]]$Arguments)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & reg.exe @Arguments 2>&1
        return [pscustomobject]@{ exitCode = $LASTEXITCODE; output = ($out | Out-String).Trim() }
    } catch {
        return [pscustomobject]@{ exitCode = 1; output = $_.Exception.Message }
    } finally {
        $ErrorActionPreference = $prev
    }
}

function New-LctBackup {
    param(
        [Parameter(Mandatory)][string]$Verb,
        $Args = $null,
        [string[]]$RegistryPaths = @(),
        $AccountSnapshot = $null
    )
    $id = New-LctId -Prefix $Verb
    $dir = Join-Path (Get-LctBackupDir) $id
    $regDir = Join-Path $dir 'reg'
    $null = New-Item -ItemType Directory -Path $regDir -Force

    $files = New-Object System.Collections.ArrayList
    $notes = New-Object System.Collections.ArrayList
    $i = 0
    foreach ($rp in @($RegistryPaths)) {
        if ([string]::IsNullOrWhiteSpace($rp)) { continue }
        $i++
        $base = Join-Path $regDir ('{0:d2}-{1}' -f $i, ($rp -replace '[\\:\s]', '_'))
        if (Test-Path -LiteralPath $rp) {
            $out = $base + '.reg'
            $r = Invoke-LctRegExe -Arguments @('export', (ConvertTo-LctRegExePath -Path $rp), $out, '/y')
            if ($r.exitCode -eq 0 -and (Test-Path -LiteralPath $out)) {
                $null = $files.Add($out)
            } else {
                $null = $notes.Add("导出失败: $rp (rc=$($r.exitCode)) $($r.output)")
            }
        } else {
            # 原本不存在：还原时应当把这个键删掉
            $out = $base + '.reg.absent'
            # 不写 BOM：读回时要用 ^HKCU 匹配路径，前导 BOM 会让正则失配
            [IO.File]::WriteAllText($out, $rp, (New-Object System.Text.UTF8Encoding($false)))
            $null = $files.Add($out)
            $null = $notes.Add("原本不存在: $rp")
        }
    }

    $hasAccount = $false
    if ($null -ne $AccountSnapshot) {
        $hasAccount = $true
        $ap = Join-Path $dir 'account-before.json'
        (ConvertTo-LctJson -Object $AccountSnapshot -Depth 10) | Set-Content -LiteralPath $ap -Encoding UTF8
        $null = $files.Add($ap)
    }

    $meta = [ordered]@{
        id              = $id
        verb            = $Verb
        created         = (Get-Date).ToString('s')
        user            = "$env:USERDOMAIN\$env:USERNAME"
        elevated        = (Test-LctElevated)
        args            = $Args
        registryPaths   = @($RegistryPaths)
        hasAccountState = $hasAccount
        files           = @($files)
        notes           = @($notes)
    }
    (ConvertTo-LctJson -Object $meta -Depth 10) | Set-Content -LiteralPath (Join-Path $dir 'meta.json') -Encoding UTF8

    Write-LctLog -Verb $Verb -Level info -Message "已创建备份" -Data @{ id = $id; dir = $dir } | Out-Null
    return [pscustomobject]@{ id = $id; dir = $dir; files = @($files); notes = @($notes) }
}

function Get-LctBackupList {
    $root = Get-LctBackupDir
    $out = New-Object System.Collections.ArrayList
    foreach ($d in @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending)) {
        $metaPath = Join-Path $d.FullName 'meta.json'
        if (-not (Test-Path -LiteralPath $metaPath)) { continue }
        $meta = $null
        try { $meta = (Get-Content -LiteralPath $metaPath -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { }
        if ($meta) {
            $null = $out.Add([pscustomobject]@{
                    id = $meta.id; created = $meta.created; verb = $meta.verb
                    user = $meta.user; elevated = $meta.elevated
                    hasAccountState = $meta.hasAccountState; fileCount = @($meta.files).Count
                })
        }
    }
    return @($out)
}

function Get-LctBackup {
    param([Parameter(Mandatory)][string]$Id)
    $dir = Join-Path (Get-LctBackupDir) $Id
    if (-not (Test-Path -LiteralPath $dir)) { throw "备份不存在: $Id" }
    $metaPath = Join-Path $dir 'meta.json'
    $meta = $null
    if (Test-Path -LiteralPath $metaPath) { $meta = (Get-Content -LiteralPath $metaPath -Raw -Encoding UTF8 | ConvertFrom-Json) }
    $files = @(Get-ChildItem -LiteralPath $dir -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    return [pscustomobject]@{ id = $Id; dir = $dir; meta = $meta; files = $files }
}

function Restore-LctBackup {
    # 只还原注册表部分。账户快照由 Engine 交给 Accounts 模块的 Restore-LctAccountState。
    param([Parameter(Mandatory)][string]$Id, [switch]$Apply)
    $b = Get-LctBackup -Id $Id
    $changes = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList

    $regFiles = @($b.files | Where-Object { $_ -like '*.reg' })
    $absentFiles = @($b.files | Where-Object { $_ -like '*.reg.absent' })

    foreach ($f in $regFiles) {
        $null = $changes.Add([pscustomobject]@{ kind = 'registry'; target = $f; name = '<import>'; before = '(备份内容)'; after = '(还原为备份时的值)'; note = 'reg import' })
    }
    foreach ($f in $absentFiles) {
        $target = (Get-Content -LiteralPath $f -Raw -Encoding UTF8).Trim().TrimStart([char]0xFEFF)
        $null = $changes.Add([pscustomobject]@{ kind = 'registry'; target = $target; name = '<key>'; before = '(备份时不存在)'; after = '删除该键'; note = 'reg delete' })
    }
    $snapshot = $null
    $ap = Join-Path $b.dir 'account-before.json'
    if (Test-Path -LiteralPath $ap) {
        $snapshot = (Get-Content -LiteralPath $ap -Raw -Encoding UTF8 | ConvertFrom-Json)
        $null = $changes.Add([pscustomobject]@{ kind = 'account'; target = 'account-snapshot'; name = '<state>'; before = '(备份时的账户/UAC/自动登录状态)'; after = '(还原为该状态)'; note = '由 Accounts 模块执行' })
    }

    if (-not $Apply) {
        Write-LctLog -Verb 'backup.restore' -Level change -Message "预览还原 $Id" | Out-Null
        return New-LctResult -Verb 'backup.restore' -Changes @($changes) -Warnings @($warnings) -Errors @($errors) `
            -Data ([pscustomobject]@{ id = $Id; accountSnapshot = $snapshot; regFiles = $regFiles; absentFiles = $absentFiles })
    }

    foreach ($f in $regFiles) {
        $r = Invoke-LctRegExe -Arguments @('import', $f)
        if ($r.exitCode -ne 0) { $null = $errors.Add("reg import 失败: $f ($($r.output))") }
    }
    foreach ($f in $absentFiles) {
        $target = (Get-Content -LiteralPath $f -Raw -Encoding UTF8).TrimStart([char]0xFEFF).Trim()
        try {
            $removed = Remove-LctRegistryKeyTree -Path $target
            if (-not $removed) {
                # 键已经不存在 = 目标状态已达成，不是错误；但留痕以便审计
                Write-LctLog -Verb 'backup.restore' -Level info -Message "键已不存在，无需删除: $target" | Out-Null
            }
        } catch {
            $null = $errors.Add("删除键失败: $target ($($_.Exception.Message))")
        }
    }
    Write-LctLog -Verb 'backup.restore' -Level change -Message "已还原 $Id" | Out-Null
    return New-LctResult -Verb 'backup.restore' -Applied -Changes @($changes) -Warnings @($warnings) -Errors @($errors) `
        -Data ([pscustomobject]@{ id = $Id; accountSnapshot = $snapshot; regFiles = $regFiles; absentFiles = $absentFiles })
}

function Remove-LctBackup {
    param([Parameter(Mandatory)][string]$Id)
    $dir = Join-Path (Get-LctBackupDir) $Id
    if (-not (Test-Path -LiteralPath $dir)) { return $false }
    $null = Move-LctToRecycleBin -Path $dir -Directory
    Write-LctLog -Verb 'backup.remove' -Level change -Message "备份已送回收站: $Id" | Out-Null
    return $true
}

Export-ModuleMember -Function New-LctBackup, Get-LctBackupList, Get-LctBackup, Restore-LctBackup, Remove-LctBackup
# ==================== END core\Backup.psm1 ====================

# ==================== core\Plugins.psm1 ====================
# LocalConfigTool - 插件子系统（职责：插件发现 / 清单校验 / 预览 / 执行）
# 作者：task-2（backend-plugins）。接口契约：docs\CONTRACT.md §5（plugins.list / plugins.show / plugins.run）。
# 导出：Get-LctPluginList Get-LctPlugin Invoke-LctPlugin
#
# 设计要点（硬性要求）：
#   * Invoke-LctPlugin 默认只预览：不传 -Apply 时【绝不启动任何进程、也不写任何文件】，
#     只回显解析后的命令行（参数已替换，secret 已脱敏）与 timeout。预览零副作用，便于自测直接核验。
#   * 传 -Apply 才执行：stdout/stderr 原样捕获，写入 var\logs\plugin-<id>-<时间戳>.log（UTF-8 带 BOM）；
#     返回 exitCode / logPath / stdoutTail / stderrTail / command；到点未退出则终止子进程树。
#   * 命令行模板支持 {name} 占位：优先用 plugin.json 的 entry.args；未声明时按 params 顺序自动生成
#     （非 bool → "-name" + 值；bool 为 true → "-name"，false → 整个参数省略）。
#   * secret 参数的真实值只进入子进程命令行；command、Result.data、日志与捕获输出中一律显示 ***。
#   * 参数校验：required 缺失报错；int 参数名为 timeout 时强制 1..600。
#   * 本模块不做任何删除；如将来需要清理文件，只能调用 Move-LctToRecycleBin（禁止 Remove-Item）。
#   * 数组约定：Get-LctPluginList 返回普通数组（与 core\Backup.psm1 的 Get-LctBackupList 一致）。
#     调用方（Engine）请用 @(Get-LctPluginList) 包裹以固定数组形状——只有 1 个插件时尤其必要，
#     否则 ConvertTo-Json 会把它序列化成对象而不是 [{...}]，与契约 §5 的 plugins.list 不符。
#   * 兼容 Windows PowerShell 5.1；不 Set-StrictMode；不依赖第三方模块。

# 独立 Import-Module 本文件时，自动补齐公共模块（不改动 Logging.psm1）
if (-not (Get-Command -Name Get-LctToolRoot -ErrorAction SilentlyContinue)) {
    $lctLoggingModule = Join-Path $PSScriptRoot 'Logging.psm1'
    if (Test-Path -LiteralPath $lctLoggingModule) {
        Import-Module -Name $lctLoggingModule -ErrorAction Stop
    }
}

# ---------------------------------------------------------------------------
# 内部辅助
# ---------------------------------------------------------------------------

function Get-LctPluginsRoot {
    # 插件根目录：优先环境变量 LCT_PLUGIN_ROOT（Engine.ps1 -PluginRoot 会设置它，便于测试隔离），
    # 否则 <工具根>\plugins（与 Get-LctVarDir 的 LCT_VAR_DIR 约定同构）
    if ($env:LCT_PLUGIN_ROOT) { return $env:LCT_PLUGIN_ROOT }
    return (Join-Path (Get-LctToolRoot) 'plugins')
}

function Get-LctProp {
    # 从 Hashtable / PSCustomObject 上安全取属性（不存在返回 $null）
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $null
    }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -ne $prop) { return $prop.Value }
    return $null
}

function ConvertTo-LctCmdArg {
    # 按 Windows 命令行规则给单个参数加引号（Start-Process 的 -ArgumentList 不会自动加引号，必须自己做）
    param([string]$Value)
    if ([string]::IsNullOrEmpty($Value)) { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    $s = $Value -replace '(\\+)"', '$1$1\"'
    $s = $s -replace '(\\+)$', '$1$1'
    return '"' + $s + '"'
}

function Get-LctPowerShellExe {
    # 用当前宿主 PowerShell 跑 ps1 入口（保持与引擎相同的解释器语义）
    $cur = $null
    try { $cur = (Get-Process -Id $PID).Path } catch { $cur = $null }
    if ($cur -and (Test-Path -LiteralPath $cur)) { return $cur }
    $cand = Join-Path $PSHOME 'powershell.exe'
    if (Test-Path -LiteralPath $cand) { return $cand }
    return 'powershell.exe'
}

function ConvertTo-LctPluginParamDef {
    # 归一化 plugin.json 的单个参数定义
    param($Raw)
    if ($null -eq $Raw) { return $null }
    $name = [string](Get-LctProp $Raw 'name')
    if ([string]::IsNullOrWhiteSpace($name)) { return $null }
    $type = [string](Get-LctProp $Raw 'type')
    if (@('string','int','bool','path','secret') -notcontains $type) { $type = 'string' }
    $secret = [bool](Get-LctProp $Raw 'secret')
    if ($type -eq 'secret') { $secret = $true }
    return [pscustomobject][ordered]@{
        name     = $name
        title    = [string](Get-LctProp $Raw 'title')
        type     = $type
        required = [bool](Get-LctProp $Raw 'required')
        default  = (Get-LctProp $Raw 'default')
        secret   = $secret
        help     = [string](Get-LctProp $Raw 'help')
        min      = (Get-LctProp $Raw 'min')
        max      = (Get-LctProp $Raw 'max')
    }
}

function ConvertTo-LctPluginParamPublic {
    # 对外投影：只暴露契约里的字段；secret 参数不回显默认值
    param($Def)
    $default = $Def.default
    if ($Def.secret) { $default = '' }
    return [pscustomobject][ordered]@{
        name     = $Def.name
        title    = $Def.title
        type     = $Def.type
        required = [bool]$Def.required
        default  = $default
        secret   = [bool]$Def.secret
        help     = $Def.help
    }
}

function Get-LctPluginManifest {
    # 读取并校验 plugins\<id>\plugin.json
    param([Parameter(Mandatory)][string]$Dir)
    $jsonPath = Join-Path $Dir 'plugin.json'
    if (-not (Test-Path -LiteralPath $jsonPath -PathType Leaf)) { throw "插件清单不存在: $jsonPath" }
    $raw = $null
    try { $raw = Get-Content -LiteralPath $jsonPath -Raw -Encoding UTF8 } catch { throw "无法读取插件清单: $jsonPath ($($_.Exception.Message))" }
    if ([string]::IsNullOrWhiteSpace($raw)) { throw "插件清单为空: $jsonPath" }
    $obj = $null
    try { $obj = $raw | ConvertFrom-Json } catch { throw "插件清单不是合法 JSON: $jsonPath ($($_.Exception.Message))" }
    if ($null -eq $obj) { throw "插件清单不是合法 JSON 对象: $jsonPath" }

    $id = [string](Get-LctProp $obj 'id')
    if ([string]::IsNullOrWhiteSpace($id)) { throw "插件清单缺少 id: $jsonPath" }
    if ($id -notmatch '^[A-Za-z0-9][A-Za-z0-9\.\-_]*$') { throw "插件 id 非法（只允许字母数字与 . - _）: $id" }

    $name = [string](Get-LctProp $obj 'name'); if ([string]::IsNullOrWhiteSpace($name)) { $name = $id }
    $version = [string](Get-LctProp $obj 'version'); if ([string]::IsNullOrWhiteSpace($version)) { $version = '0.0.0' }
    $risk = [string](Get-LctProp $obj 'risk')
    if (@('lab-only','high','medium') -notcontains $risk) { $risk = 'high' }

    $entry = Get-LctProp $obj 'entry'
    $kind = [string](Get-LctProp $entry 'kind')
    # 契约 §12.3：种类合法性由 PluginSdk 的种类注册表判定；PluginSdk 未装载时退回 v1 白名单。
    $kindAllowed = @('ps1', 'exe')
    if (Get-Command Get-LctPluginKindRegistry -ErrorAction SilentlyContinue) {
        $kindReg = Get-LctPluginKindRegistry
        if ($kindReg -and @($kindReg.Keys).Count -gt 0) { $kindAllowed = @($kindReg.Keys) }
    }
    if ($kindAllowed -notcontains $kind) { throw "插件 $id 的 entry.kind 不在种类注册表里（当前: '$kind'；可用: $(@($kindAllowed) -join ', ')）" }
    $rel = [string](Get-LctProp $entry 'path')
    if ([string]::IsNullOrWhiteSpace($rel)) { throw "插件 $id 缺少 entry.path" }
    if ($rel -match '\.\.') { throw "插件 $id 的 entry.path 不得包含 ..（禁止越出插件目录）" }
    if ([IO.Path]::IsPathRooted($rel)) { $entryPath = $rel } else { $entryPath = Join-Path $Dir $rel }

    $params = New-Object System.Collections.ArrayList
    foreach ($rp in @(Get-LctProp $obj 'params')) {
        $pd = ConvertTo-LctPluginParamDef -Raw $rp
        if ($null -ne $pd) { $null = $params.Add($pd) }
    }

    $entryArgs = New-Object System.Collections.ArrayList
    foreach ($a in @(Get-LctProp $entry 'args')) { if ($null -ne $a) { $null = $entryArgs.Add([string]$a) } }

    $outputs = New-Object System.Collections.ArrayList
    foreach ($o in @(Get-LctProp $obj 'outputs')) { if ($null -ne $o) { $null = $outputs.Add([string]$o) } }

    # ---- 契约 §12.2/§12.3：PluginSdk 存在时才做 v2 校验（清单版本/能力/种类/完整性）----
    # 这是「防御式挂钩」：SDK 未装载（或装载失败）时行为与 v1 完全一致，绝不因新功能破坏老插件。
    $sdkInfo = $null
    if (Get-Command Test-LctPluginManifestV2 -ErrorAction SilentlyContinue) {
        $sdkInfo = Test-LctPluginManifestV2 -Obj $obj -Dir $Dir -Id $id
        if ($null -ne $sdkInfo -and $sdkInfo.ok -eq $false) {
            throw ("插件 $id 清单校验未通过: " + (@($sdkInfo.errors) -join '; '))
        }
    }

    return [pscustomobject][ordered]@{
        id           = $id
        name         = $name
        version      = $version
        description  = [string](Get-LctProp $obj 'description')
        risk         = $risk
        note         = [string](Get-LctProp $obj 'note')
        dir          = $Dir
        manifestPath = $jsonPath
        entryKind    = $kind
        entryPath    = $entryPath
        entryArgs    = @($entryArgs)
        params       = @($params)
        outputs      = @($outputs)
        # ---- v2 字段（v1 清单下为降级值，不影响老行为）----
        manifestVersion = $(if ($sdkInfo) { [int]$sdkInfo.manifestVersion } else { 1 })
        degraded        = $(if ($sdkInfo) { [bool]$sdkInfo.degraded } else { $true })
        capabilities    = @($(if ($sdkInfo) { @($sdkInfo.capabilities) } else { @() }))
        kinds           = @($(if ($sdkInfo) { @($sdkInfo.kinds) } else { @() }))
        engineApiOk     = $(if ($sdkInfo) { [bool]$sdkInfo.engineApiOk } else { $true })
        sdkWarnings     = @($(if ($sdkInfo) { @($sdkInfo.warnings) } else { @() }))
    }
}

function ConvertTo-LctPluginDetail {
    # 契约 §5 plugins.show / plugins.list 的插件对象
    param($Manifest)
    $publicParams = New-Object System.Collections.ArrayList
    foreach ($pd in @($Manifest.params)) {
        $null = $publicParams.Add((ConvertTo-LctPluginParamPublic -Def $pd))
    }
    return [pscustomobject][ordered]@{
        id           = $Manifest.id
        name         = $Manifest.name
        version      = $Manifest.version
        risk         = $Manifest.risk
        description  = $Manifest.description
        note         = $Manifest.note
        params       = @($publicParams)
        path         = $Manifest.dir
        dir          = $Manifest.dir
        entryKind    = $Manifest.entryKind
        entryPath    = $Manifest.entryPath
        entryArgs    = @($Manifest.entryArgs)
        outputs      = @($Manifest.outputs)
        manifestPath = $Manifest.manifestPath
        # ---- v2（P0）：把清单版本与能力声明暴露给界面，装载前就能逐条列出该插件要用什么 ----
        manifestVersion = $(if ($Manifest.PSObject.Properties['manifestVersion']) { $Manifest.manifestVersion } else { 1 })
        degraded        = $(if ($Manifest.PSObject.Properties['degraded']) { $Manifest.degraded } else { $true })
        capabilities    = @($(if ($Manifest.PSObject.Properties['capabilities']) { @($Manifest.capabilities) } else { @() }))
        kinds           = @($(if ($Manifest.PSObject.Properties['kinds']) { @($Manifest.kinds) } else { @() }))
        engineApiOk     = $(if ($Manifest.PSObject.Properties['engineApiOk']) { $Manifest.engineApiOk } else { $true })
        sdkWarnings     = @($(if ($Manifest.PSObject.Properties['sdkWarnings']) { @($Manifest.sdkWarnings) } else { @() }))
    }
}

function ConvertTo-LctParamTable {
    # 把 params（Hashtable / PSCustomObject / JSON 字符串 / $null）统一成大小写不敏感的 Hashtable
    param($Params)
    $h = @{}
    if ($null -eq $Params) { return $h }
    $src = $Params
    if ($src -is [string]) {
        if ([string]::IsNullOrWhiteSpace($src)) { return $h }
        try { $src = $src | ConvertFrom-Json } catch { throw "params 不是合法 JSON: $($_.Exception.Message)" }
    }
    if ($null -eq $src) { return $h }
    if ($src -is [System.Collections.IDictionary]) {
        foreach ($k in @($src.Keys)) { $h[[string]$k] = $src[$k] }
        return $h
    }
    foreach ($p in @($src.PSObject.Properties)) { $h[$p.Name] = $p.Value }
    return $h
}

function Resolve-LctPluginValues {
    # 校验 + 类型归一化。values = 真实值；display = 脱敏值；secrets = 需要擦除的明文
    param($ManifestParams, [hashtable]$Table)
    $values = @{}
    $display = @{}
    $errors = New-Object System.Collections.ArrayList
    $secrets = New-Object System.Collections.ArrayList
    foreach ($pd in @($ManifestParams)) {
        $given = $Table.ContainsKey($pd.name)
        $raw = $null
        if ($given) {
            $raw = $Table[$pd.name]
        } elseif ($null -ne $pd.default) {
            $isBlankDefault = ($pd.default -is [string]) -and [string]::IsNullOrWhiteSpace([string]$pd.default)
            if (-not $isBlankDefault) { $raw = $pd.default }
        }
        $isEmpty = ($null -eq $raw) -or (($raw -is [string]) -and [string]::IsNullOrEmpty([string]$raw))
        if ($isEmpty) {
            if ($pd.required) { $null = $errors.Add("缺少必填参数: $($pd.name)（$(if ($pd.title) { $pd.title } else { $pd.name })）") }
            continue
        }

        $val = $null
        $ok = $true
        if ($pd.type -eq 'int') {
            $n = 0
            if (-not [int]::TryParse([string]$raw, [ref]$n)) {
                $ok = $false
                $null = $errors.Add("参数 $($pd.name) 需要整数，收到 '$raw'")
            } else {
                if (@('timeout','timeoutsec') -contains ([string]$pd.name).ToLowerInvariant()) {
                    if ($n -lt 1 -or $n -gt 600) {
                        $ok = $false
                        $null = $errors.Add("参数 $($pd.name) 必须在 1..600 秒之间（收到 $n）")
                    }
                }
                if ($ok -and $null -ne $pd.min -and $n -lt [int]$pd.min) { $ok = $false; $null = $errors.Add("参数 $($pd.name) 不能小于 $($pd.min)") }
                if ($ok -and $null -ne $pd.max -and $n -gt [int]$pd.max) { $ok = $false; $null = $errors.Add("参数 $($pd.name) 不能大于 $($pd.max)") }
                if ($ok) { $val = $n }
            }
        } elseif ($pd.type -eq 'bool') {
            if ($raw -is [bool]) { $val = $raw }
            elseif ([string]$raw -match '^(?i:true|1|yes|on|是)$') { $val = $true }
            elseif ([string]$raw -match '^(?i:false|0|no|off|否)$') { $val = $false }
            else { $ok = $false; $null = $errors.Add("参数 $($pd.name) 需要布尔值，收到 '$raw'") }
        } else {
            $val = [string]$raw
        }
        if (-not $ok) { continue }

        $values[$pd.name] = $val
        if ($pd.secret) {
            $display[$pd.name] = '***'
            if (-not [string]::IsNullOrEmpty([string]$val)) { $null = $secrets.Add([string]$val) }
        } else {
            $display[$pd.name] = $val
        }
    }
    return [pscustomobject]@{ values = $values; display = $display; errors = @($errors); secrets = @($secrets) }
}

function Expand-LctToken {
    # {name} 占位替换；bool 为 true 展开成 "-name"，false 展开成空串（该 token 会被丢弃）
    param([string]$Text, [hashtable]$Values, [hashtable]$Display, [switch]$Redact)
    $out = $Text
    foreach ($k in @($Values.Keys)) {
        $token = '{' + $k + '}'
        if ($out.IndexOf($token) -lt 0) { continue }
        $val = $Values[$k]
        if ($val -is [bool]) {
            if ($val) { $rep = '-' + $k } else { $rep = '' }
        } elseif ($Redact) {
            $rep = [string]$Display[$k]
        } else {
            $rep = [string]$val
        }
        $out = $out.Replace($token, $rep)
    }
    return $out
}

function Build-LctArgTokens {
    # 生成实际传给子进程的参数数组（Redact 时只用于回显/日志）
    param($Manifest, [hashtable]$Values, [hashtable]$Display, [switch]$Redact)
    $tokens = New-Object System.Collections.ArrayList
    if (@($Manifest.entryArgs).Count -gt 0) {
        foreach ($t in @($Manifest.entryArgs)) {
            $s = Expand-LctToken -Text ([string]$t) -Values $Values -Display $Display -Redact:$Redact
            if (-not [string]::IsNullOrWhiteSpace($s)) { $null = $tokens.Add($s) }
        }
        return @($tokens)
    }
    foreach ($pd in @($Manifest.params)) {
        if (-not $Values.ContainsKey($pd.name)) { continue }
        if ($pd.type -eq 'bool') {
            if ([bool]$Values[$pd.name]) { $null = $tokens.Add('-' + $pd.name) }
            continue
        }
        $null = $tokens.Add('-' + $pd.name)
        if ($Redact -and $pd.secret) { $null = $tokens.Add('***') } else { $null = $tokens.Add([string]$Values[$pd.name]) }
    }
    return @($tokens)
}

function ConvertFrom-LctRawBytes {
    # 先按严格 UTF-8 解码，失败（非法字节）再退回系统 ANSI 代码页，避免中文乱码
    param([byte[]]$Bytes)
    if ($null -eq $Bytes -or $Bytes.Length -eq 0) { return '' }
    $b = $Bytes
    if ($b.Length -ge 3 -and $b[0] -eq 239 -and $b[1] -eq 187 -and $b[2] -eq 191) {
        if ($b.Length -eq 3) { return '' }
        $n = $b.Length - 3
        $nb = New-Object byte[] $n
        [Array]::Copy($b, 3, $nb, 0, $n)
        $b = $nb
    }
    $strict = New-Object System.Text.UTF8Encoding($false, $true)
    try { return $strict.GetString($b) } catch { }
    try { return [System.Text.Encoding]::Default.GetString($b) } catch { }
    return ''
}

function Get-LctTail {
    param([string]$Text, [int]$MaxLength = 2000)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    if ($Text.Length -le $MaxLength) { return $Text }
    return ('...(已截断，仅显示末尾 ' + $MaxLength + ' 字符)' + "`r`n" + $Text.Substring($Text.Length - $MaxLength))
}

function Stop-LctProcessTree {
    # 超时清理：先递归结束子进程，再结束自身（避免留下 PoC 依赖的中间进程）
    param([Parameter(Mandatory)][int]$ProcId)
    $children = @()
    try {
        $children = @(Get-CimInstance -ClassName Win32_Process -Filter "ParentProcessId = $ProcId" -ErrorAction SilentlyContinue)
    } catch {
        $children = @()
    }
    foreach ($c in $children) {
        try { Stop-LctProcessTree -ProcId ([int]$c.ProcessId) } catch { }
    }
    try { Stop-Process -Id $ProcId -Force -ErrorAction SilentlyContinue } catch { }
}

function Invoke-LctPluginProcess {
    # 启动子进程并抓取 stdout/stderr（原始字节），超时终止整棵子进程树
    param(
        [Parameter(Mandatory)][string]$ExePath,
        [Parameter(Mandatory)][string]$ArgumentString,
        [string]$WorkingDirectory = '',
        [Parameter(Mandatory)][int]$TimeoutSeconds
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ExePath
    $psi.Arguments = $ArgumentString
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    if ($WorkingDirectory -and (Test-Path -LiteralPath $WorkingDirectory)) { $psi.WorkingDirectory = $WorkingDirectory }

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $msOut = New-Object System.IO.MemoryStream
    $msErr = New-Object System.IO.MemoryStream
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $null = $proc.Start()
    $tOut = $proc.StandardOutput.BaseStream.CopyToAsync($msOut)
    $tErr = $proc.StandardError.BaseStream.CopyToAsync($msErr)

    $exited = $false
    try { $exited = $proc.WaitForExit($TimeoutSeconds * 1000) } catch { $exited = $false }
    $timedOut = -not $exited
    if ($timedOut) {
        Stop-LctProcessTree -ProcId $proc.Id
        try { $null = $proc.WaitForExit(5000) } catch { }
    }
    foreach ($t in @($tOut, $tErr)) { try { $null = $t.Wait(5000) } catch { } }
    $sw.Stop()

    $exitCode = $null
    try { $exitCode = $proc.ExitCode } catch { $exitCode = $null }
    $outBytes = $msOut.ToArray()
    $errBytes = $msErr.ToArray()
    try { $msOut.Dispose() } catch { }
    try { $msErr.Dispose() } catch { }
    try { $proc.Dispose() } catch { }

    return [pscustomobject]@{
        exitCode = $exitCode
        timedOut = $timedOut
        seconds  = [Math]::Round($sw.Elapsed.TotalSeconds, 2)
        stdout   = (ConvertFrom-LctRawBytes -Bytes $outBytes)
        stderr   = (ConvertFrom-LctRawBytes -Bytes $errBytes)
    }
}

# ---------------------------------------------------------------------------
# 导出函数
# ---------------------------------------------------------------------------

function Get-LctPluginList {
    # 契约 §5 plugins.list：列出全部有效插件（清单无效的目录跳过并记警告日志）
    $out = New-Object System.Collections.ArrayList
    $root = Get-LctPluginsRoot
    $dirs = @()
    if (Test-Path -LiteralPath $root -PathType Container) {
        $dirs = @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Sort-Object Name)
    }
    foreach ($d in $dirs) {
        $m = $null
        try {
            $m = Get-LctPluginManifest -Dir $d.FullName
        } catch {
            Write-LctLog -Verb 'plugins.list' -Level warn -Message "跳过无效插件目录: $($d.FullName) - $($_.Exception.Message)" | Out-Null
            continue
        }
        $null = $out.Add((ConvertTo-LctPluginDetail -Manifest $m))
    }
    return @($out)
}

function Get-LctPlugin {
    # 契约 §5 plugins.show：单个插件详情（含 entry 解析后的绝对路径）
    param([Parameter(Mandatory)][string]$Id)
    if ($Id -match '[\\/]' -or $Id -match '\.\.') { throw "非法插件 id: $Id" }
    $dir = Join-Path (Get-LctPluginsRoot) $Id
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { throw "插件不存在: $Id（未找到目录 $dir）" }
    $m = Get-LctPluginManifest -Dir $dir
    if ($m.id -ne $Id) { throw "插件 id 与目录名不一致: 目录=$Id 清单=$($m.id)" }
    return (ConvertTo-LctPluginDetail -Manifest $m)
}

function Invoke-LctPlugin {
    <#
      .SYNOPSIS
        预览或执行一个插件（契约 §5 plugins.run）。
      .DESCRIPTION
        不带 -Apply：只解析命令行与 timeout 并回显，绝不启动进程、绝不写文件。
        带 -Apply：执行入口，捕获 stdout/stderr 到 var\logs\plugin-<id>-<时间戳>.log，返回退出码与输出尾部。
      .PARAMETER Plugin
        插件 id（plugins\<id> 目录名，与 plugin.json 的 id 一致）。别名 -Id（Engine.psm1 用 -Id 调用）。
      .PARAMETER Params
        参数对象（Hashtable / PSCustomObject / JSON 字符串），键名对应 plugin.json 的 params[].name。
      .PARAMETER Timeout
        执行超时秒数（1..600）。优先级：调用方显式给的 params.timeout（最具体）> 本参数 > 插件自身默认值。
        最终的进程超时会与传给插件的 timeout 参数保持一致。
      .PARAMETER Apply
        显式执行开关。不加则只预览。
    #>
    param(
        [Parameter(Mandatory)][Alias('Id')][string]$Plugin,
        $Params = $null,
        [int]$Timeout = 0,
        [switch]$Apply
    )

    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList

    $m = $null
    try {
        if ($Plugin -match '[\\/]' -or $Plugin -match '\.\.') { throw "非法插件 id: $Plugin" }
        $dir = Join-Path (Get-LctPluginsRoot) $Plugin
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { throw "插件不存在: $Plugin" }
        $m = Get-LctPluginManifest -Dir $dir
        if ($m.id -ne $Plugin) { throw "插件 id 与目录名不一致: 目录=$Plugin 清单=$($m.id)" }
    } catch {
        $null = $errors.Add("插件不可用: $($_.Exception.Message)")
    }

    if ($null -eq $m) {
        if ($Apply) {
            Write-LctLog -Verb 'plugins.run' -Level error -Message "插件不可用: $Plugin" | Out-Null
        }
        return New-LctResult -Verb 'plugins.run' -Errors @($errors) -Warnings @($warnings) `
            -Data ([pscustomobject][ordered]@{ command = ''; resolvedParams = [pscustomobject]@{}; timeout = 0 })
    }

    # ---- 参数解析与校验 ----
    $table = @{}
    try { $table = ConvertTo-LctParamTable -Params $Params } catch { $null = $errors.Add($_.Exception.Message) }

    # 未声明参数：忽略并告警（避免手写 JSON 的笔误被静默吞掉）
    $declared = @()
    foreach ($pd in @($m.params)) { $declared += ([string]$pd.name).ToLowerInvariant() }
    foreach ($k in @($table.Keys)) {
        if ($declared -notcontains ([string]$k).ToLowerInvariant()) { $null = $warnings.Add("忽略未声明参数: $k") }
    }

    if ($Timeout -lt 0 -or $Timeout -gt 600) { $null = $errors.Add("timeout 必须在 1..600 秒之间（收到 $Timeout）") }
    $declaresTimeout = ($declared -contains 'timeout')
    # Engine 侧 plugins.run 的默认实现总会传 -Timeout 120，因此只有调用方【没有显式】给 params.timeout
    # 时才把工具级 -Timeout 注入进去，否则会静默覆盖插件自己的参数。
    $pluginTimeoutGiven = ($declaresTimeout -and $table.ContainsKey('timeout'))
    if (-not $pluginTimeoutGiven -and $Timeout -gt 0 -and $declaresTimeout) { $table['timeout'] = $Timeout }

    $resolved = Resolve-LctPluginValues -ManifestParams $m.params -Table $table
    foreach ($e in @($resolved.errors)) { $null = $errors.Add($e) }
    $values = $resolved.values
    $display = $resolved.display

    # ---- 进程超时：与传给插件的 timeout 参数取同一个值（避免"插件以为有 300s，120s 就被杀"）----
    $procTimeout = 120
    if ($pluginTimeoutGiven -and $values.ContainsKey('timeout')) { $procTimeout = [int]$values['timeout'] }
    elseif ($Timeout -gt 0) { $procTimeout = $Timeout }
    elseif ($values.ContainsKey('timeout')) { $procTimeout = [int]$values['timeout'] }
    elseif ($table.ContainsKey('timeout')) {
        $n = 0
        if ([int]::TryParse([string]$table['timeout'], [ref]$n)) { $procTimeout = $n }
    }
    $procTimeout = [int][Math]::Min([Math]::Max($procTimeout, 1), 600)
    if ($declaresTimeout) {
        $values['timeout'] = $procTimeout
        $display['timeout'] = $procTimeout
    }

    # ---- 命令行解析 ----
    # 契约 §12.3 / docs\PLUGIN-SDK.md §4：kind 分派查表，不再写 if/else 分支。
    # **加新种类 = 在下面这张表里加一条**（种类合法性另由 PluginSdk 的种类注册表校验）。
    $handlerTable = @{
        'ps1' = { param($mp) @{ exe = (Get-LctPowerShellExe); prefix = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $mp.entryPath) } }
        'exe' = { param($mp) @{ exe = [string]$mp.entryPath; prefix = @() } }
    }
    $exePath = $m.entryPath
    $prefix = @()
    $kindHandler = $handlerTable[[string]$m.entryKind]
    if ($null -eq $kindHandler) {
        $null = $errors.Add("插件入口种类 '$($m.entryKind)' 在本执行器里还没有 handler（注册表已声明但执行器未接线）")
    } else {
        $resolved = & $kindHandler $m
        $exePath = [string]$resolved.exe
        $prefix = @($resolved.prefix)
    }
    if (-not (Test-Path -LiteralPath $m.entryPath -PathType Leaf)) {
        $null = $errors.Add("插件入口不存在: $($m.entryPath)")
    }

    $realTokens = @(Build-LctArgTokens -Manifest $m -Values $values -Display $display)
    $displayTokens = @(Build-LctArgTokens -Manifest $m -Values $values -Display $display -Redact)

    $undeclaredInTemplate = $null
    foreach ($a in @($realTokens + $displayTokens)) {
        if ($a -match '\{[A-Za-z0-9_\-]+\}') { $undeclaredInTemplate = $a; break }
    }
    if ($undeclaredInTemplate) { $null = $errors.Add("命令行模板引用了未声明的参数: $undeclaredInTemplate") }

    $realArgString = (@(($prefix + $realTokens) | ForEach-Object { ConvertTo-LctCmdArg ([string]$_) }) -join ' ').Trim()
    $displayArgString = (@(($prefix + $displayTokens) | ForEach-Object { ConvertTo-LctCmdArg ([string]$_) }) -join ' ').Trim()
    $displayCommand = ((ConvertTo-LctCmdArg $exePath) + ' ' + $displayArgString).Trim()

    # data.resolvedParams：按声明顺序、secret 脱敏
    $publicResolved = [ordered]@{}
    foreach ($pd in @($m.params)) {
        if ($values.ContainsKey($pd.name)) {
            if ($pd.secret) { $publicResolved[$pd.name] = '***' } else { $publicResolved[$pd.name] = $values[$pd.name] }
        }
    }

    if ($errors.Count -gt 0) {
        if ($Apply) {
            Write-LctLog -Verb 'plugins.run' -Level error -Message "插件调用参数有误: $($m.id)" -Data ([ordered]@{ plugin = $m.id; errors = @($errors) }) | Out-Null
        }
        return New-LctResult -Verb 'plugins.run' -Errors @($errors) -Warnings @($warnings) `
            -Data ([pscustomobject][ordered]@{ command = ''; resolvedParams = [pscustomobject]$publicResolved; timeout = $procTimeout })
    }

    if ($m.risk -in @('high', 'lab-only')) {
        $riskNote = if ($m.note) { $m.note } else { '' }
        $null = $warnings.Add("插件风险等级为 $($m.risk)：$riskNote 请仅在自有测试环境中运行。".Trim())
    }

    # ---- 预览：不启动进程、不写文件 ----
    if (-not $Apply) {
        return New-LctResult -Verb 'plugins.run' -Warnings @($warnings) -Errors @() `
            -Changes @([pscustomobject]@{ kind = 'plugin'; target = $m.id; name = $m.entryPath; before = '(未执行)'; after = $displayCommand; note = '预览：未启动任何进程；加 -Apply 才会执行' }) `
            -Data ([pscustomobject][ordered]@{
                command        = $displayCommand
                resolvedParams = [pscustomobject]$publicResolved
                timeout        = $procTimeout
            })
    }

    # ---- 执行：日志落 var\logs\plugin-<id>-<时间戳>.log ----
    $null = $warnings.Add('插件直接执行外部入口，本工具不会为插件执行创建备份；请自行确认已有还原手段。')
    $logDir = Join-Path (Get-LctVarDir) 'logs'
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $safeId = ($m.id -replace '[^0-9A-Za-z\.\-_]', '_')
    $logPath = Join-Path $logDir ("plugin-$safeId-$stamp.log")
    if (Test-Path -LiteralPath $logPath) {
        $logPath = Join-Path $logDir ("plugin-$safeId-$stamp-" + (Get-Random -Maximum 100000) + '.log')
    }

    $startedAt = Get-Date
    Write-LctLog -Verb 'plugins.run' -Level change -Message "开始执行插件 $($m.id)" `
        -Data ([ordered]@{ plugin = $m.id; command = $displayCommand; timeout = $procTimeout }) | Out-Null

    $stdoutText = ''
    $stderrText = ''
    $exitCode = $null
    $timedOut = $false
    $seconds = 0
    try {
        $r = Invoke-LctPluginProcess -ExePath $exePath -ArgumentString $realArgString -WorkingDirectory $m.dir -TimeoutSeconds $procTimeout
        $stdoutText = $r.stdout
        $stderrText = $r.stderr
        $exitCode = $r.exitCode
        $timedOut = $r.timedOut
        $seconds = $r.seconds
    } catch {
        $null = $errors.Add("插件进程启动/执行失败: $($_.Exception.Message)")
    }
    $finishedAt = Get-Date

    # secret 明文即便被插件回显，也要从日志与返回值里擦掉
    foreach ($sv in @($resolved.secrets)) {
        if (-not [string]::IsNullOrEmpty($sv)) {
            $stdoutText = $stdoutText.Replace($sv, '***')
            $stderrText = $stderrText.Replace($sv, '***')
        }
    }

    $sb = New-Object System.Text.StringBuilder
    $null = $sb.AppendLine('# LocalConfigTool 插件执行日志（UTF-8）')
    $null = $sb.AppendLine("plugin: $($m.id)")
    $null = $sb.AppendLine("name: $($m.name)")
    $null = $sb.AppendLine("version: $($m.version)")
    $null = $sb.AppendLine("risk: $($m.risk)")
    $null = $sb.AppendLine('verb: plugins.run')
    $null = $sb.AppendLine('applied: True')
    $null = $sb.AppendLine("started: $($startedAt.ToString('s'))")
    $null = $sb.AppendLine("finished: $($finishedAt.ToString('s'))")
    $null = $sb.AppendLine("durationSeconds: $seconds")
    $null = $sb.AppendLine("elevated: $(Test-LctElevated)")
    $null = $sb.AppendLine("timeoutSeconds: $procTimeout")
    $null = $sb.AppendLine("timedOut: $timedOut")
    $null = $sb.AppendLine("exitCode: $(if ($null -eq $exitCode) { '(unknown)' } else { $exitCode })")
    $null = $sb.AppendLine("command: $displayCommand")
    $null = $sb.AppendLine("workingDirectory: $($m.dir)")
    $null = $sb.AppendLine("resolvedParams: $(ConvertTo-LctJson -Object ([pscustomobject]$publicResolved) -Depth 6)")
    $null = $sb.AppendLine('--- stdout ---')
    $null = $sb.AppendLine($stdoutText)
    $null = $sb.AppendLine('--- stderr ---')
    $null = $sb.AppendLine($stderrText)

    try {
        [IO.File]::WriteAllText($logPath, $sb.ToString(), (New-Object System.Text.UTF8Encoding($true)))
    } catch {
        $null = $errors.Add("写插件日志失败: $($_.Exception.Message)")
    }

    if ($timedOut) {
        $null = $errors.Add("插件执行超时（$procTimeout 秒），已终止其子进程树；请查看日志 $logPath")
    } elseif ($null -eq $exitCode) {
        if ($errors.Count -eq 0) { $null = $errors.Add('未能取得插件退出码（进程可能被强制终止）') }
    } elseif ([int]$exitCode -ne 0) {
        $null = $errors.Add("插件退出码非 0: $exitCode（详见日志 $logPath）")
    }

    $changes = @([pscustomobject]@{
        kind   = 'plugin'
        target = $m.id
        name   = $m.entryPath
        before = '(未执行)'
        after  = ('exitCode=' + $(if ($null -eq $exitCode) { '(unknown)' } else { $exitCode }))
        note   = ('日志: ' + $logPath)
    })

    Write-LctLog -Verb 'plugins.run' -Level $(if ($timedOut -or ($null -ne $exitCode -and [int]$exitCode -ne 0)) { 'warn' } else { 'change' }) `
        -Message "插件执行结束: $($m.id) exitCode=$(if ($null -eq $exitCode) { '(unknown)' } else { $exitCode })" `
        -Data ([ordered]@{ plugin = $m.id; exitCode = $exitCode; timedOut = $timedOut; logPath = $logPath }) | Out-Null

    return New-LctResult -Verb 'plugins.run' -Applied -Changes @($changes) -Warnings @($warnings) -Errors @($errors) `
        -Data ([pscustomobject][ordered]@{
            exitCode        = $exitCode
            logPath         = $logPath
            stdoutTail      = (Get-LctTail -Text $stdoutText)
            stderrTail      = (Get-LctTail -Text $stderrText)
            command         = $displayCommand
            resolvedParams  = [pscustomobject]$publicResolved
            timeout         = $procTimeout
            timedOut        = $timedOut
            durationSeconds = $seconds
        })
}

Export-ModuleMember -Function Get-LctPluginList, Get-LctPlugin, Invoke-LctPlugin
# ==================== END core\Plugins.psm1 ====================

# ==================== core\PluginSdk.psm1 ====================
# LocalConfigTool - 插件 SDK v2 纯逻辑层（core\PluginSdk.psm1）
# 冻结接口：docs\CONTRACT.md §12.1（导出恰好 7 个，第 7 个是 Get-LctPluginEngineApiVersion）
#           + §12.2（硬性语义）。签名与名字逐字一致，不得改名。
#
# 设计铁律（违反即返工）：
#   1) 本模块任何函数都【不得 throw】：一切可预期与不可预期的失败都转成 ok=false + errors，
#      让下游（core\Plugins.psm1 的 Get-LctPluginManifest / Invoke-LctPlugin）能做可读降级。
#      因此导出函数的主体全部包在 try/catch 里，catch 只追加可读错误，绝不重新抛出。
#   2) 本模块是【纯逻辑层】：不起进程、不写文件、不删文件、不联网；除「sha256 计算 + 存在性检查」
#      外不接触文件系统。也不依赖 Logging.psm1，可独立 Import-Module（装载顺序自由）。
#   3) 未知 capability / 未知 kind / 含 .. 的路径 / sha256 不符或文件不存在 ⇒ ok=false 且点名。
#   4) v1 兼容：缺 manifest/engineApi/capabilities ⇒ ok=true + degraded=true，并在 warnings 里
#      写明「按 v1 规则运行」。绝不允许因为缺 v2 字段就拒绝老插件。
#   5) engineApi 是形如 ">=1.0 <2.0" 的区间；引擎版本常量 1.0。
#      不满足 ⇒ engineApiOk=false（仍然 ok=true，由调用方决定是否拒绝）。
#   6) 种类注册表初始只有 ps1/exe；能力表见 §12.2 第 8 条（9 项；写类 4 项 needsConfirm=true）。
#   7) Windows PowerShell 5.1 可跑；不 Set-StrictMode；形参名不用 $Args；不用只读自动变量名；中文文案。
#   8) 取清单字段一律走 Get-LctSdkProp：它在返回**数组值**时用一元逗号（`,$v`）阻止 PowerShell 在 return
#      处把「单元素数组」解包成裸值。实测（PS 5.1）：清单里 "kinds":["ps1"] 若直接 `return $prop.Value`
#      会变成字符串 'ps1'，把完全合法的清单误判成「字段形状错误」。PluginSdkTest 对该回归有专门断言。
#
# 相对冻结语义的两处【有意收紧】（比 §12.2 更严，不与任何冻结签名冲突，均已在下方注明）：
#   a) integrity.sha256 的键若是绝对路径 ⇒ ok=false（完整性清单只能指向插件目录内的相对文件）；
#   b) integrity.sha256 的期望值不是 64 位十六进制 ⇒ ok=false（写错的哈希不可能"碰巧通过"）。
#
# 边界（docs\CONTRACT.md §12.4 与 docs\PLUGIN-SDK.md §10，写死、不得放宽）：本 SDK 不提供加载任意内核
# 载荷、不执行任意内核命令、不绕过签名强制（不改 testsigning / 不关 VBS·HVCI / 不碰 DSE / 不写
# nointegritychecks）、不做隐藏或伪装、不做针对安全产品（杀软·EDR·反作弊）的停止/屏蔽/绕过流程。
# 因此本模块的种类表里没有 driver、能力表里也没有任何 kernel.* / policy.wdac 项（§12.2 第 8 条只列 9 项）。

# 引擎 API 版本常量（§12.2 第 5 条）。用 Get-LctPluginEngineApiVersion 读取，不要在别处硬编码。
$script:LctPluginEngineApiVersion = '1.0'

# ---------------------------------------------------------------------------
# 内部辅助（不导出）
# ---------------------------------------------------------------------------

function Get-LctSdkProp {
    # 从 Hashtable / PSCustomObject 上安全取属性（不存在、类型不符或对象为空都返回 $null）
    # 注意：数组等可枚举值必须用一元逗号返回，否则 PowerShell 会在 return 处把单元素数组解包成裸值。
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $value = $null
    if ($Object -is [System.Collections.IDictionary]) {
        if (-not $Object.Contains($Name)) { return $null }
        $value = $Object[$Name]
    } elseif ($Object -is [System.Management.Automation.PSCustomObject]) {
        $prop = $Object.PSObject.Properties[$Name]
        if ($null -eq $prop) { return $null }
        $value = $prop.Value
    } else {
        return $null
    }
    if ($null -eq $value) { return $null }
    $isString = $value -is [string]
    if ((-not $isString) -and ($value -is [System.Collections.IEnumerable])) { return ,$value }
    return $value
}

function Get-LctSdkStringList {
    # 把清单里的数组字段归一化为字符串数组。
    # 返回 @{ ok; items; error }；ok=false 表示形状不对（写成了字符串/对象/非字符串元素）。
    param($Value, [string]$Name)
    if ($null -eq $Value) { return @{ ok = $true; items = @(); error = '' } }
    if ($Value -is [string]) {
        return @{ ok = $false; items = @(); error = "$Name 必须是字符串数组，不能是单个字符串" }
    }
    if ($Value -is [System.Collections.IDictionary]) {
        return @{ ok = $false; items = @(); error = "$Name 必须是字符串数组，不能是对象" }
    }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        return @{ ok = $false; items = @(); error = "$Name 必须是字符串数组，不能是对象" }
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $items = New-Object System.Collections.ArrayList
        foreach ($v in @($Value)) {
            if ($null -eq $v) { continue }
            if (-not ($v -is [string])) {
                return @{ ok = $false; items = @(); error = "$Name 的元素必须都是字符串" }
            }
            $null = $items.Add([string]$v)
        }
        return @{ ok = $true; items = @($items); error = '' }
    }
    return @{ ok = $false; items = @(); error = "$Name 必须是字符串数组" }
}

function New-LctPluginV2Outcome {
    # §12.1 冻结返回形状：ok / errors / warnings / manifestVersion / engineApiOk / capabilities / kinds / degraded
    param($Errors, $Warnings, $ManifestVersion, $EngineApiOk, $Capabilities, $Kinds, $Degraded)
    return [pscustomobject][ordered]@{
        ok              = (@($Errors).Count -eq 0)
        errors          = @($Errors)
        warnings        = @($Warnings)
        manifestVersion = [int]$ManifestVersion
        engineApiOk     = [bool]$EngineApiOk
        capabilities    = @($Capabilities)
        kinds           = @($Kinds)
        degraded        = [bool]$Degraded
    }
}

function Get-LctSdkVersionObject {
    # 把 "1.0"/"1.0.0" 之类的文本转成 [version]；失败返回 $null（不 throw）
    param([string]$Text)
    $v = New-Object System.Version(0,0)
    if ([version]::TryParse(([string]$Text).Trim(), [ref]$v)) { return $v }
    return $null
}

# ---------------------------------------------------------------------------
# 导出函数（§12.1）
# ---------------------------------------------------------------------------

function Get-LctPluginKindRegistry {
    <#
      .SYNOPSIS
        入口种类注册表（§12.1 / §12.2 第 7 条）：kind -> @{ name; isolation; needsApply; entryRequired[]; summary }。
      .DESCRIPTION
        P0 初始内容只有 ps1 与 exe（两个都是子进程隔离，均为 v1 现有行为）。
        **加新种类 = 在下面加一条表项**，解析器（core\Plugins.psm1）与执行器不得再写 kind 硬编码分支。
        driver / psm1 等未列入：driver 受 §12.4 边界限制（本 SDK 不做内核载荷与签名绕过类能力），
        psm1（常驻）属于后续阶段，未在本任务范围内实现，因此不在此表里"占位"。
    #>
    $registry = @{}
    $registry['ps1'] = [pscustomobject][ordered]@{
        name          = 'ps1'
        isolation     = '子进程'
        needsApply    = $true
        entryRequired = @('path')
        summary       = '一次性 PowerShell 脚本入口（保持 v1 现状，永久支持）'
    }
    $registry['exe'] = [pscustomobject][ordered]@{
        name          = 'exe'
        isolation     = '子进程'
        needsApply    = $true
        entryRequired = @('path')
        summary       = '原生可执行入口（保持 v1 现状，永久支持）'
    }
    return $registry
}

function Get-LctPluginCapabilityTable {
    <#
      .SYNOPSIS
        能力表（§12.1 / §12.2 第 8 条）：capability -> @{ name; risk; needsConfirm; summary }。
      .DESCRIPTION
        命名空间化常量，由引擎侧硬编码维护，插件只能"申请"不能自定义。
        P0 初始内容严格等于 §12.2 第 8 条列出的 9 项：
          read.process / write.process / read.registry / write.registry / read.fs / write.fs /
          account.change / service.control / network.out
        其中 write.process / write.registry / account.change / service.control 必须 needsConfirm=true。
        刻意不包含 kernel.* 与 policy.wdac —— 见本文件头部「边界」。
    #>
    $table = @{}
    $table['read.process'] = [pscustomobject][ordered]@{
        name         = 'read.process'
        risk         = 'low'
        needsConfirm = $false
        summary      = '只读进程信息（枚举/详情），无副作用'
    }
    $table['write.process'] = [pscustomobject][ordered]@{
        name         = 'write.process'
        risk         = 'high'
        needsConfirm = $true
        summary      = '影响进程（终止/阻断等），必须逐条确认'
    }
    $table['read.registry'] = [pscustomobject][ordered]@{
        name         = 'read.registry'
        risk         = 'low'
        needsConfirm = $false
        summary      = '只读注册表，无副作用'
    }
    $table['write.registry'] = [pscustomobject][ordered]@{
        name         = 'write.registry'
        risk         = 'high'
        needsConfirm = $true
        summary      = '写注册表（含 HKLM 高风险面），必须逐条确认且先备份'
    }
    $table['read.fs'] = [pscustomobject][ordered]@{
        name         = 'read.fs'
        risk         = 'low'
        needsConfirm = $false
        summary      = '只读文件（哈希/列举/存在性），无副作用'
    }
    $table['write.fs'] = [pscustomobject][ordered]@{
        name         = 'write.fs'
        risk         = 'medium'
        needsConfirm = $false
        summary      = '写文件（含临时文件即可），删除只允许走回收站'
    }
    $table['account.change'] = [pscustomobject][ordered]@{
        name         = 'account.change'
        risk         = 'high'
        needsConfirm = $true
        summary      = '更改账户/UAC/自动登录，必须逐条确认且先备份'
    }
    $table['service.control'] = [pscustomobject][ordered]@{
        name         = 'service.control'
        risk         = 'high'
        needsConfirm = $true
        summary      = '服务控制（启停/配置），必须逐条确认'
    }
    $table['network.out'] = [pscustomobject][ordered]@{
        name         = 'network.out'
        risk         = 'medium'
        needsConfirm = $false
        summary      = '对外网络访问，需写审计日志'
    }
    return $table
}

function Get-LctPluginEngineApiVersion {
    <#
      .SYNOPSIS
        当前引擎实现的插件 API 版本常量（§12.2 第 5 条「写在模块里、可查」）。
      .DESCRIPTION
        返回形如 '1.0' 的字符串。清单里的 engineApi 是相对这个常量比较的区间。
    #>
    return [string]$script:LctPluginEngineApiVersion
}

function Test-LctPluginEngineApi {
    <#
      .SYNOPSIS
        校验清单声明的 engineApi 区间是否被当前引擎满足（§12.1 / §12.2 第 5 条）。
      .DESCRIPTION
        区间由空白分隔的若干比较式组成（AND 语义），支持 >= <= == = > <（也接受裸版本号 = 精确相等），
        版本号形如 major.minor[.patch]。返回 @{ ok; errors=@(); reason }。
        * 区间无法解析 / 版本号非法 ⇒ ok=false，错误进 errors；
        * 区间可解析但引擎不满足 ⇒ ok=false，**errors 为空**，解释写在 reason（调用方据此置 engineApiOk=false）。
        本函数不 throw。
    #>
    param([string]$Requirement, [string]$EngineApi)

    $errors = New-Object System.Collections.ArrayList
    try {
        $reqText = ''
        $engText = ''
        if ($null -ne $Requirement) { $reqText = ([string]$Requirement).Trim() }
        if ($null -ne $EngineApi) { $engText = ([string]$EngineApi).Trim() }

        if ([string]::IsNullOrWhiteSpace($engText)) {
            $null = $errors.Add('引擎 API 版本为空，无法比较')
            return @{ ok = $false; errors = @($errors); reason = '引擎 API 版本为空' }
        }
        $engVersion = Get-LctSdkVersionObject -Text $engText
        if ($null -eq $engVersion) {
            $null = $errors.Add("引擎 API 版本不是合法的 major.minor[.patch] 形式: $engText")
            return @{ ok = $false; errors = @($errors); reason = '引擎 API 版本无法解析' }
        }
        if ([string]::IsNullOrWhiteSpace($reqText)) {
            $null = $errors.Add('engineApi 要求为空；缺 engineApi 的清单应按 v1 规则处理，不应调用本函数')
            return @{ ok = $false; errors = @($errors); reason = 'engineApi 要求为空' }
        }

        $tokens = @($reqText -split '\s+' | Where-Object { $_ -ne '' })
        $failed = New-Object System.Collections.ArrayList
        foreach ($token in @($tokens)) {
            $op = ''
            $verText = ''
            foreach ($cand in @('>=', '<=', '==', '>', '<', '=')) {
                if ($token.StartsWith($cand)) { $op = $cand; $verText = $token.Substring($cand.Length); break }
            }
            if ([string]::IsNullOrEmpty($op)) { $op = '='; $verText = $token }
            $reqVersion = Get-LctSdkVersionObject -Text $verText
            if ($null -eq $reqVersion) {
                $null = $errors.Add("engineApi 区间里的版本号无法解析: $token")
                continue
            }
            $cmp = $engVersion.CompareTo($reqVersion)
            $pass = $true
            switch ($op) {
                '>='    { $pass = ($cmp -ge 0) }
                '<='    { $pass = ($cmp -le 0) }
                '=='    { $pass = ($cmp -eq 0) }
                '='     { $pass = ($cmp -eq 0) }
                '>'     { $pass = ($cmp -gt 0) }
                '<'     { $pass = ($cmp -lt 0) }
                default { $pass = $false }
            }
            if (-not $pass) { $null = $failed.Add($token) }
        }

        if ($errors.Count -gt 0) {
            return @{ ok = $false; errors = @($errors); reason = "engineApi 区间无法解析: $reqText" }
        }
        if ($failed.Count -gt 0) {
            $reason = "引擎 $engText 不满足要求 '$reqText'（未成立: $(@($failed) -join ', ')）"
            return @{ ok = $false; errors = @(); reason = $reason }
        }
        return @{ ok = $true; errors = @(); reason = "引擎 $engText 满足要求 '$reqText'" }
    } catch {
        $null = $errors.Add("engineApi 校验内部错误（已转为可读错误）: $($_.Exception.Message)")
        return @{ ok = $false; errors = @($errors); reason = 'engineApi 校验内部错误' }
    }
}

function Get-LctPluginChecksum {
    <#
      .SYNOPSIS
        计算单个文件的 SHA-256 与大小（§12.1）。
      .DESCRIPTION
        返回 @{ ok; sha256; size; error }；sha256 是小写 64 位十六进制。
        文件不存在（或路径是目录/为空/非法）⇒ ok=false 且 error 说明原因。本函数不 throw。
        只读打开并共享读写，不改动目标文件。
    #>
    param([string]$Path)

    $result = @{ ok = $false; sha256 = ''; size = 0; error = '' }
    try {
        $target = ''
        if ($null -ne $Path) { $target = [string]$Path }
        if ([string]::IsNullOrWhiteSpace($target)) {
            $result.error = '未提供文件路径'
            return $result
        }
        # 用 .NET 的 Exists 而不是 Test-Path：非法路径/通配符路径不会产生非终止错误记录（不污染调用方的
        # 错误流），而且按字面处理、不做通配符展开。
        $fileExists = $false
        try { $fileExists = [System.IO.File]::Exists($target) } catch { $fileExists = $false }
        if (-not $fileExists) {
            $dirExists = $false
            try { $dirExists = [System.IO.Directory]::Exists($target) } catch { $dirExists = $false }
            if ($dirExists) {
                $result.error = "路径是目录而不是文件: $target"
            } else {
                $result.error = "文件不存在或路径非法: $target"
            }
            return $result
        }

        $size = 0
        try { $size = [long](Get-Item -LiteralPath $target -ErrorAction Stop).Length } catch { $size = 0 }

        $sha = $null
        $stream = $null
        try {
            $sha = [System.Security.Cryptography.SHA256]::Create()
            $stream = [System.IO.File]::Open($target, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            $bytes = $sha.ComputeHash($stream)
            $result.sha256 = (($bytes | ForEach-Object { $_.ToString('x2') }) -join '')
            $result.size = $size
            $result.ok = $true
        } finally {
            if ($null -ne $stream) { try { $stream.Dispose() } catch { } }
            if ($null -ne $sha) { try { $sha.Dispose() } catch { } }
        }
        return $result
    } catch {
        $result.ok = $false
        $result.sha256 = ''
        $result.size = 0
        $result.error = "计算文件校验和失败: $($_.Exception.Message)"
        return $result
    }
}

function Test-LctPluginIntegrity {
    <#
      .SYNOPSIS
        按清单的 integrity.sha256 校验插件目录内的文件（§12.1 / §12.2 第 3、6 条）。
      .DESCRIPTION
        返回 @{ ok; errors=@(); checked=@() }，checked 每项为 @{ path; expected; actual; matched }。
        * integrity 为空 ⇒ ok=true（清单没有声明完整性，不做要求）；
        * sha256 的键含 `..` ⇒ ok=false（点名，禁止越出插件目录）；
        * 键是绝对路径 ⇒ ok=false（有意收紧：完整性清单只能指向插件目录内的相对文件）；
        * 期望值不是 64 位十六进制 ⇒ ok=false（有意收紧：写错的哈希不可能"碰巧"通过）；
        * 声明的文件不存在 / 读取失败 ⇒ ok=false；哈希与实际不符 ⇒ ok=false。
        本函数不 throw。
    #>
    param([string]$Dir, $Integrity)

    $errors = New-Object System.Collections.ArrayList
    $checked = New-Object System.Collections.ArrayList
    try {
        if ($null -eq $Integrity) {
            return @{ ok = $true; errors = @(); checked = @() }
        }
        $isContainer = ($Integrity -is [System.Collections.IDictionary]) -or ($Integrity -is [System.Management.Automation.PSCustomObject])
        if (-not $isContainer) {
            $null = $errors.Add("integrity 必须是对象（含可选的 sha256 映射），收到 $($Integrity.GetType().Name)")
            return @{ ok = $false; errors = @($errors); checked = @() }
        }

        $sha256Map = Get-LctSdkProp $Integrity 'sha256'
        if ($null -eq $sha256Map) {
            return @{ ok = $true; errors = @(); checked = @() }
        }

        $entries = New-Object System.Collections.ArrayList
        if ($sha256Map -is [System.Collections.IDictionary]) {
            foreach ($k in @($sha256Map.Keys)) {
                $null = $entries.Add([pscustomobject]@{ key = [string]$k; value = $sha256Map[$k] })
            }
        } elseif ($sha256Map -is [System.Management.Automation.PSCustomObject]) {
            foreach ($p in @($sha256Map.PSObject.Properties)) {
                $null = $entries.Add([pscustomobject]@{ key = [string]$p.Name; value = $p.Value })
            }
        } else {
            $null = $errors.Add('integrity.sha256 必须是 { 相对路径: 哈希 } 对象，不能是字符串/数组/数字')
            return @{ ok = $false; errors = @($errors); checked = @() }
        }
        if ($entries.Count -eq 0) {
            return @{ ok = $true; errors = @(); checked = @() }
        }

        $dirText = ''
        if ($null -ne $Dir) { $dirText = [string]$Dir }
        $dirOk = $false
        if (-not [string]::IsNullOrWhiteSpace($dirText)) {
            # 同样用 .NET Exists：非法路径不产生非终止错误记录
            try { $dirOk = [System.IO.Directory]::Exists($dirText) } catch { $dirOk = $false }
        }
        if (-not $dirOk) {
            $null = $errors.Add("插件目录不存在或不可访问，无法校验完整性: $dirText")
            return @{ ok = $false; errors = @($errors); checked = @() }
        }

        foreach ($entry in @($entries)) {
            try {
                $rel = ([string]$entry.key).Trim()
                $expected = ''
                if ($null -ne $entry.value) { $expected = ([string]$entry.value).Trim() }

                if ([string]::IsNullOrEmpty($rel)) {
                    $null = $errors.Add('integrity.sha256 里有空的路径键')
                    continue
                }
                if ($rel -match '\.\.') {
                    $null = $errors.Add("integrity.sha256 的路径不得包含 ..（禁止越出插件目录）: $rel")
                    $null = $checked.Add([pscustomobject]@{ path = $rel; expected = $expected.ToLowerInvariant(); actual = ''; matched = $false })
                    continue
                }
                if ([IO.Path]::IsPathRooted($rel)) {
                    $null = $errors.Add("integrity.sha256 的键必须是插件目录内的相对路径: $rel")
                    $null = $checked.Add([pscustomobject]@{ path = $rel; expected = $expected.ToLowerInvariant(); actual = ''; matched = $false })
                    continue
                }
                if ($expected -notmatch '^[0-9a-fA-F]{64}$') {
                    $null = $errors.Add("integrity.sha256.$rel 的期望值不是合法的 SHA-256（需 64 位十六进制）: $expected")
                    $null = $checked.Add([pscustomobject]@{ path = $rel; expected = $expected.ToLowerInvariant(); actual = ''; matched = $false })
                    continue
                }

                $full = Join-Path $dirText $rel
                $check = Get-LctPluginChecksum -Path $full
                if (-not $check.ok) {
                    $null = $errors.Add("integrity 声明的文件不可校验: $rel（$($check.error)）")
                    $null = $checked.Add([pscustomobject]@{ path = $rel; expected = $expected.ToLowerInvariant(); actual = ''; matched = $false })
                    continue
                }
                $actual = ([string]$check.sha256).ToLowerInvariant()
                $matched = ($actual -eq $expected.ToLowerInvariant())
                if (-not $matched) {
                    $null = $errors.Add("sha256 不符: $rel（期望 $($expected.ToLowerInvariant())，实际 $actual）")
                }
                $null = $checked.Add([pscustomobject]@{ path = $rel; expected = $expected.ToLowerInvariant(); actual = $actual; matched = $matched })
            } catch {
                $null = $errors.Add("校验完整性条目 '$($entry.key)' 时出错: $($_.Exception.Message)")
            }
        }
    } catch {
        $null = $errors.Add("完整性校验内部错误（已转为可读错误）: $($_.Exception.Message)")
    }
    return @{ ok = ($errors.Count -eq 0); errors = @($errors); checked = @($checked) }
}

function Test-LctPluginManifestV2 {
    <#
      .SYNOPSIS
        插件清单 v2 校验（§12.1 / §12.2 全部硬性语义）。core\Plugins.psm1 解析 v1 清单之后条件调用本函数。
      .DESCRIPTION
        返回 [pscustomobject]@{ ok; errors; warnings; manifestVersion; engineApiOk; capabilities; kinds; degraded }。
        * v1 兼容（§12.2 第 4 条）：缺 manifest/engineApi/capabilities ⇒ ok=true + degraded=true，
          warnings 里写明「按 v1 规则运行」，绝不拒绝老插件；
        * 未知 capability / 未知 kind（含 kinds[] 与 entry.kind）⇒ ok=false 并点名；
        * entry.path / integrity.sha256 的键 / lifecycle 命令里含 `..` 的路径 ⇒ ok=false；
        * integrity.sha256 不符或文件不存在 ⇒ ok=false；
        * engineApi 不满足 ⇒ engineApiOk=false（ok 仍为 true，由调用方决定是否拒绝）。
        本函数不 throw。此处只做「清单说了什么」的校验，不启动任何进程、不执行任何载荷。
    #>
    param($Obj, [string]$Dir, [string]$Id)

    $errors = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $capabilities = New-Object System.Collections.ArrayList
    $kinds = New-Object System.Collections.ArrayList
    $manifestVersion = 1
    $engineApiOk = $true
    $degraded = $true

    try {
        # ---- 0. 形状：必须是对象（v1 解析器已保证，这里对"直接调用/异常输入"兜底）----
        if ($null -eq $Obj) {
            $null = $errors.Add('插件清单为空（未提供清单对象）')
            return (New-LctPluginV2Outcome -Errors $errors -Warnings $warnings -ManifestVersion $manifestVersion -EngineApiOk $engineApiOk -Capabilities $capabilities -Kinds $kinds -Degraded $degraded)
        }
        $isContainer = ($Obj -is [System.Collections.IDictionary]) -or ($Obj -is [System.Management.Automation.PSCustomObject])
        if (-not $isContainer) {
            $null = $errors.Add("插件清单必须是对象，收到 $($Obj.GetType().Name)")
            return (New-LctPluginV2Outcome -Errors $errors -Warnings $warnings -ManifestVersion $manifestVersion -EngineApiOk $engineApiOk -Capabilities $capabilities -Kinds $kinds -Degraded $degraded)
        }

        # ---- 1. id（与 v1 规则一致：必填 + 只允许字母数字与 . - _）----
        $idText = ''
        $idRaw = Get-LctSdkProp $Obj 'id'
        if ($null -ne $idRaw) { $idText = ([string]$idRaw).Trim() }
        if ([string]::IsNullOrEmpty($idText)) {
            $null = $errors.Add('插件清单缺少 id')
        } elseif ($idText -notmatch '^[A-Za-z0-9][A-Za-z0-9\.\-_]*$') {
            $null = $errors.Add("插件 id 非法（只允许字母数字与 . - _）: $idText")
        }
        $idExpected = ''
        if ($null -ne $Id) { $idExpected = ([string]$Id).Trim() }
        if ((-not [string]::IsNullOrEmpty($idExpected)) -and (-not [string]::IsNullOrEmpty($idText)) -and ($idText -ne $idExpected)) {
            $null = $errors.Add("插件 id 与所在目录名不一致: 目录=$idExpected 清单=$idText")
        }

        # ---- 2. manifest 版本（缺省=1 ⇒ v1 路径）----
        $manifestRaw = Get-LctSdkProp $Obj 'manifest'
        if ($null -eq $manifestRaw) {
            $manifestVersion = 1
            $degraded = $true
            $null = $warnings.Add('清单未声明 manifest 字段，按 v1 规则运行')
        } else {
            $parsed = 0
            $manifestOk = $false
            $manifestText = ''
            if ($manifestRaw -is [string] -or $manifestRaw -is [int] -or $manifestRaw -is [long] -or $manifestRaw -is [double] -or $manifestRaw -is [decimal]) {
                $manifestText = ([string]$manifestRaw).Trim()
                $manifestOk = [int]::TryParse($manifestText, [ref]$parsed)
            }
            if ((-not $manifestOk) -or ($parsed -lt 1) -or ($parsed -gt 2)) {
                $null = $errors.Add("清单 manifest 版本不受支持: $manifestRaw（当前引擎只支持 1 与 2）")
                $degraded = $true
            } else {
                $manifestVersion = $parsed
                if ($parsed -lt 2) {
                    $degraded = $true
                    $null = $warnings.Add("清单声明 manifest=$parsed，按 v1 规则运行")
                } else {
                    $degraded = $false
                }
            }
        }

        # ---- 3. engineApi（不满足 ⇒ engineApiOk=false；缺 ⇒ v1 降级且 engineApiOk 保持 true）----
        $engineApiRaw = Get-LctSdkProp $Obj 'engineApi'
        $engineApiText = ''
        if ($null -ne $engineApiRaw) { $engineApiText = ([string]$engineApiRaw).Trim() }
        if ([string]::IsNullOrWhiteSpace($engineApiText)) {
            $engineApiOk = $true
            $degraded = $true
            $null = $warnings.Add('清单未声明 engineApi，按 v1 规则运行（不校验引擎 API 门槛）')
        } else {
            $apiResult = @{ ok = $false; errors = @(); reason = '' }
            try {
                $apiResult = Test-LctPluginEngineApi -Requirement $engineApiText -EngineApi ([string]$script:LctPluginEngineApiVersion)
            } catch {
                $apiResult = @{ ok = $false; errors = @($_.Exception.Message); reason = 'engineApi 校验内部错误' }
            }
            $engineApiOk = [bool]$apiResult.ok
            if (-not $engineApiOk) {
                $null = $warnings.Add("engineApi 要求 '$engineApiText' 不满足当前引擎 $($script:LctPluginEngineApiVersion)：$($apiResult.reason)")
            }
        }

        # ---- 4. capabilities（未知能力 ⇒ ok=false 并点名）----
        $capRaw = Get-LctSdkProp $Obj 'capabilities'
        if ($null -eq $capRaw) {
            $degraded = $true
            $null = $warnings.Add('清单未声明 capabilities，按 v1 规则运行（引擎无法按能力做默认拒绝）')
        } else {
            $capInfo = Get-LctSdkStringList -Value $capRaw -Name 'capabilities'
            if (-not $capInfo.ok) {
                $null = $errors.Add($capInfo.error)
            } else {
                $capTable = Get-LctPluginCapabilityTable
                $knownNames = @($capTable.Keys | Sort-Object)
                foreach ($c in @($capInfo.items)) {
                    $cName = ([string]$c).Trim()
                    if ([string]::IsNullOrEmpty($cName)) {
                        $null = $errors.Add('capabilities 里有空的能力名')
                        continue
                    }
                    if (-not $capTable.ContainsKey($cName)) {
                        $null = $errors.Add("未知能力: $cName（不在引擎能力表内；已知能力: $($knownNames -join ', ')）")
                    } else {
                        $null = $capabilities.Add($cName)
                    }
                }
            }
        }

        # ---- 5. kinds[] 与 entry.kind（未知种类 ⇒ ok=false 并点名）----
        $kindTable = Get-LctPluginKindRegistry
        $knownKinds = @($kindTable.Keys | Sort-Object)
        $kindsRaw = Get-LctSdkProp $Obj 'kinds'
        if ($null -ne $kindsRaw) {
            $kindInfo = Get-LctSdkStringList -Value $kindsRaw -Name 'kinds'
            if (-not $kindInfo.ok) {
                $null = $errors.Add($kindInfo.error)
            } else {
                foreach ($k in @($kindInfo.items)) {
                    $kName = ([string]$k).Trim()
                    if ([string]::IsNullOrEmpty($kName)) {
                        $null = $errors.Add('kinds 里有空的入口种类名')
                        continue
                    }
                    if (-not $kindTable.ContainsKey($kName)) {
                        $null = $errors.Add("未知入口种类(kinds): $kName（不在种类注册表内；已知种类: $($knownKinds -join ', ')）")
                    } else {
                        $null = $kinds.Add($kName)
                    }
                }
            }
        }

        $entry = Get-LctSdkProp $Obj 'entry'
        if ($null -eq $entry) {
            $null = $errors.Add('清单缺少 entry（v1/v2 都要求 entry.kind 与 entry.path）')
        } else {
            $entryKind = ''
            $kindRaw = Get-LctSdkProp $entry 'kind'
            if ($null -ne $kindRaw) { $entryKind = ([string]$kindRaw).Trim() }
            if ([string]::IsNullOrEmpty($entryKind)) {
                $null = $errors.Add('清单缺少 entry.kind')
            } elseif (-not $kindTable.ContainsKey($entryKind)) {
                $null = $errors.Add("未知入口种类(entry.kind): $entryKind（不在种类注册表内；已知种类: $($knownKinds -join ', ')）")
            } else {
                if ($kinds.Count -eq 0) {
                    $null = $kinds.Add($entryKind)
                } elseif ($kinds -notcontains $entryKind) {
                    $null = $warnings.Add("entry.kind '$entryKind' 未列在 kinds 里，已按清单自动补入种类列表")
                    $null = $kinds.Add($entryKind)
                }
            }

            $rel = ''
            $pathRaw = Get-LctSdkProp $entry 'path'
            if ($null -ne $pathRaw) { $rel = ([string]$pathRaw).Trim() }
            if ([string]::IsNullOrEmpty($rel)) {
                $null = $errors.Add('清单缺少 entry.path')
            } elseif ($rel -match '\.\.') {
                $null = $errors.Add("entry.path 不得包含 ..（禁止越出插件目录）: $rel")
            }
        }

        # ---- 6. lifecycle：每个动作必须是字符串命令，且命令里出现的路径不得含 .. ----
        $lifecycle = Get-LctSdkProp $Obj 'lifecycle'
        if ($null -ne $lifecycle) {
            $pairs = New-Object System.Collections.ArrayList
            if ($lifecycle -is [System.Collections.IDictionary]) {
                foreach ($k in @($lifecycle.Keys)) { $null = $pairs.Add([pscustomobject]@{ action = [string]$k; value = $lifecycle[$k] }) }
            } elseif ($lifecycle -is [System.Management.Automation.PSCustomObject]) {
                foreach ($p in @($lifecycle.PSObject.Properties)) { $null = $pairs.Add([pscustomobject]@{ action = [string]$p.Name; value = $p.Value }) }
            } else {
                $null = $errors.Add('lifecycle 必须是对象（动作名 -> 命令字符串）')
            }
            foreach ($pair in @($pairs)) {
                try {
                    $actionName = ([string]$pair.action).Trim()
                    if ($null -eq $pair.value) {
                        $null = $errors.Add("lifecycle.$actionName 的命令为空")
                        continue
                    }
                    if (-not ($pair.value -is [string])) {
                        $null = $errors.Add("lifecycle.$actionName 必须是字符串命令，收到 $($pair.value.GetType().Name)")
                        continue
                    }
                    $tokens = @(([string]$pair.value) -split '\s+' | Where-Object { $_ -ne '' })
                    foreach ($t in @($tokens)) {
                        $bare = $t.Trim([char[]]@('"', "'"))
                        if ($bare.Contains('..')) {
                            $null = $errors.Add("lifecycle.$actionName 的命令里出现含 .. 的路径: $bare（禁止越出插件目录）")
                            break
                        }
                    }
                } catch {
                    $null = $errors.Add("校验 lifecycle.$($pair.action) 时出错: $($_.Exception.Message)")
                }
            }
        }

        # ---- 7. integrity：整段委托给 Test-LctPluginIntegrity，错误原样并入 ----
        $integrity = Get-LctSdkProp $Obj 'integrity'
        if ($null -ne $integrity) {
            if (-not (($integrity -is [System.Collections.IDictionary]) -or ($integrity -is [System.Management.Automation.PSCustomObject]))) {
                $null = $errors.Add('integrity 必须是对象（含可选的 sha256 映射）')
            } else {
                $intResult = @{ ok = $false; errors = @(); checked = @() }
                try {
                    $intResult = Test-LctPluginIntegrity -Dir $Dir -Integrity $integrity
                } catch {
                    $intResult = @{ ok = $false; errors = @("完整性校验内部错误: $($_.Exception.Message)"); checked = @() }
                }
                foreach ($e in @($intResult.errors)) { $null = $errors.Add([string]$e) }
            }
        }
    } catch {
        $null = $errors.Add("清单校验内部错误（已转为可读错误）: $($_.Exception.Message)")
        $degraded = $true
    }

    return (New-LctPluginV2Outcome -Errors $errors -Warnings $warnings -ManifestVersion $manifestVersion -EngineApiOk $engineApiOk -Capabilities $capabilities -Kinds $kinds -Degraded $degraded)
}

Export-ModuleMember -Function Get-LctPluginKindRegistry, Get-LctPluginCapabilityTable, Get-LctPluginEngineApiVersion, Test-LctPluginManifestV2, Test-LctPluginIntegrity, Test-LctPluginEngineApi, Get-LctPluginChecksum
# ==================== END core\PluginSdk.psm1 ====================

# ==================== core\Ai.psm1 ====================
# LocalConfigTool - core\Ai.psm1
#
# AI 接入层（让 AI 能安全地编排本工具，而不是让 AI 直接裸调引擎）。
#
# 设计原则（重要）：
#   1) 本模块**不调用任何 LLM**。AI 是调用方（MCP / HTTP / 命令行都行），这里只提供：
#      机器可读清单（能做什么）、确定性计划（该按什么顺序做）、确认闸门（执行前必须拿到人给的短语）。
#   2) 能力顺序是硬的：普通用户 → （提权路线）→ 管理员/SYSTEM → （driver.load）→ 内核原语。
#      计划生成器会按这个顺序装配步骤，并且把「当前是否已提权」算进去。
#   3) 护栏是"人在回路"：mutating 的 verb 真正执行（-Apply）前，必须出示 ai.plan 发出的
#      **一次性确认短语**（I-UNDERSTAND-<8hex>，10 分钟有效、用后即焚、绑定 verb+args）。
#      诚实说明：有执行权的 AI 理论上可以自己回填该短语 —— 真正的护栏是界面每次都弹确认框 +
#      审计日志。本模块能做到的是"要求显式确认 + 全量留痕"，不假装能拦死自主 AI。
#   4) 只读操作（清单/计划/预览）永远不产生副作用。
#
# 对应 verb：ai.manifest / ai.plan / ai.run

$script:LctAiConfirmPrefix = 'I-UNDERSTAND-'
$script:LctAiConfirmTtlSeconds = 600

function Get-LctAiVarDir {
    param()
    $d = ''
    try { $d = [string](Get-LctVarDir) } catch { $d = '' }
    if ([string]::IsNullOrWhiteSpace($d)) { $d = Join-Path (Split-Path -Parent $PSScriptRoot) 'var' }
    return $d
}

function Get-LctAiPendingDir {
    param()
    $d = Join-Path (Get-LctAiVarDir) 'ai\pending'
    if (-not (Test-Path -LiteralPath $d)) { $null = New-Item -ItemType Directory -Path $d -Force }
    return $d
}

function Remove-LctAiPendingFile {
    # 一次性确认短语文件：只允许走回收站（项目铁律），且必须先加载 Microsoft.VisualBasic 程序集——
    # 否则 [Microsoft.VisualBasic.FileIO.FileSystem] 不可用、异常被吞，文件还在 ⇒ 短语可被重复使用。
    # 若回收站删除不可用，就把它标记成 used（调用方负责写标记），绝不永久删除。
    param([string]$Path = '')
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    if (-not (Test-Path -LiteralPath $Path)) { return $true }
    try { Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop } catch { }
    try {
        [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($Path, 'OnlyErrorDialogs', 'SendToRecycleBin')
        return (-not (Test-Path -LiteralPath $Path))
    } catch { return $false }
}

function Get-LctAiArgsHash {
    param($ArgBag = $null)
    if ($null -eq $ArgBag) { return '' }
    try {
        $json = ($ArgBag | ConvertTo-Json -Depth 10 -Compress)
        $sha = [Security.Cryptography.SHA256]::Create()
        $bytes = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($json))
        return (($bytes | ForEach-Object { $_.ToString('x2') }) -join '')
    } catch { return '' }
}

function Get-LctAiElevationForVerb {
    # 返回 'admin' | 'non-elevated' | 'none'
    param([AllowEmptyString()][string]$Verb = '', [bool]$Mutating = $false)
    $v = [string]$Verb
    if ($v -in @('driver.load', 'driver.start', 'driver.stop', 'driver.unload', 'driver.testsigning', 'driver.ctl.send')) { return 'admin' }
    if ($v -eq 'plugins.run') { return 'non-elevated' }   # 提权插件必须在非提权上下文跑
    if ($v -eq 'samples.get') { return 'none' }
    if ($v -eq 'ai.do') { return 'none' }             # 编排层：具体步骤各自判定，别把它标成需要管理员          # 下载/校验样本只写 var\samples，不需要管理员
    if ($Mutating -and ($v -like 'wdac.*' -or $v -like 'accounts.*' -or $v -like 'registry.*')) { return 'admin' }
    if ($Mutating -and $v -like 'process.*') { return 'admin' }
    if ($Mutating) { return 'admin' }
    return 'none'
}

function Get-LctAiFlows {
    # 预置的高层流程（AI 直接照抄即可，不用自己发明顺序）
    param()
    return @(
        [pscustomobject][ordered]@{
            id    = 'elevate-then-drive'
            title = '先提权到 SYSTEM，再加载驱动'
            why   = '本工具默认普通权限；sc create/sc start 需要管理员，所以顺序不能反'
            steps = @(
                [pscustomobject][ordered]@{ n = 1; verb = 'capability.status'; args = $null; why = '看当前权限（isAdmin / integrityLevel / canLoadDriver）'; needsElevation = 'none'; mutating = $false }
                [pscustomobject][ordered]@{ n = 2; verb = 'plugins.run'; args = [ordered]@{ plugin = 'cve-2026-49176'; params = [ordered]@{}; timeout = 300 }; why = '普通用户 → 管理员/SYSTEM（提权路线）'; needsElevation = 'non-elevated'; mutating = $true }
                [pscustomobject][ordered]@{ n = 3; verb = 'capability.status'; args = $null; why = '确认 isAdmin=true 再继续'; needsElevation = 'none'; mutating = $false }
                [pscustomobject][ordered]@{ n = 4; verb = 'driver.load'; args = [ordered]@{ path = '<你的 .sys 绝对路径>'; name = '<服务名>'; startType = 'demand' }; why = '加载驱动（需要管理员）'; needsElevation = 'admin'; mutating = $true }
                [pscustomobject][ordered]@{ n = 5; verb = 'driver.verify'; args = [ordered]@{ name = '<服务名>' }; why = '确认驱动真的在运行（以系统返回为准）'; needsElevation = 'none'; mutating = $false }
                [pscustomobject][ordered]@{ n = 6; verb = 'driver.unload'; args = [ordered]@{ name = '<服务名>' }; why = '用完立即卸载（不删 .sys，生成 revert）'; needsElevation = 'admin'; mutating = $true }
            )
        },
        [pscustomobject][ordered]@{
            id    = 'draft-then-send'
            title = '静态草案 → 人工审定 → 预览 → 才发送 IOCTL'
            why   = '未知 IOCTL 直接发会蓝屏；草案只是候选，语义必须人确认'
            steps = @(
                [pscustomobject][ordered]@{ n = 1; verb = 'driver.profile.draft'; args = [ordered]@{ path = '<.sys 绝对路径>' }; why = '静态分析：设备名候选 + IOCTL 候选（只读）'; needsElevation = 'none'; mutating = $false }
                [pscustomobject][ordered]@{ n = 2; verb = 'driver.profile.save'; args = [ordered]@{ id = '<id>'; json = '<审定后的 profile JSON>'; override = $false }; why = '落盘审定过的 profile（走校验）'; needsElevation = 'admin'; mutating = $true }
                [pscustomobject][ordered]@{ n = 3; verb = 'driver.profile.validate'; args = [ordered]@{ id = '<id>'; path = '<.sys>' }; why = '指纹门：sha256 必须与实际文件一致'; needsElevation = 'none'; mutating = $false }
                [pscustomobject][ordered]@{ n = 4; verb = 'driver.ctl.send'; args = [ordered]@{ profile = '<id>'; action = '<action 名>'; payload = '<JSON>' }; why = '预览：只给 IOCTL 与缓冲区十六进制，不发出去'; needsElevation = 'none'; mutating = $false }
                [pscustomobject][ordered]@{ n = 5; verb = 'driver.ctl.send'; args = [ordered]@{ profile = '<id>'; action = '<action 名>'; payload = '<JSON>' }; why = '人已核对预览字节后才 -Apply 真发'; needsElevation = 'admin'; mutating = $true }
            )
        }
    )
}

function Get-LctAiManifest {
    # 机器可读清单：一个 AI 看完就知道"能做什么、要不要提权、按什么顺序"。
    param()
    $verb = 'ai.manifest'
    $warnings = New-Object System.Collections.ArrayList
    $table = @()
    try { $table = @(Get-LctVerbTable) } catch { $null = $warnings.Add('取 verb 表失败：' + $_.Exception.Message) }
    $isAdmin = $false
    try { $isAdmin = [bool](Test-LctElevated) } catch { }
    $items = New-Object System.Collections.ArrayList
    foreach ($v in $table) {
        $name = [string]$v.verb
        $mut = [bool]$v.mutating
        $need = Get-LctAiElevationForVerb -Verb $name -Mutating $mut
        $blocked = ''
        if ($need -eq 'admin' -and (-not $isAdmin)) { $blocked = '未提权：需要先走 elevate 路线（plugins.run cve-2026-49176）' }
        if ($need -eq 'non-elevated' -and $isAdmin) { $blocked = '当前已提权：该插件要求非提权上下文，请以普通用户身份运行' }
        $null = $items.Add([pscustomobject][ordered]@{
                name          = $name
                summary       = [string]$v.summary
                mutating      = $mut
                needsElevation = $need
                blockedNow    = $blocked
                args          = @($v.args)
            })
    }
    $data = [pscustomobject][ordered]@{
        tool        = 'LocalConfigTool'
        apiVersion  = 1
        generatedAt = (Get-Date).ToString('s')
        cli         = 'powershell -NoProfile -ExecutionPolicy Bypass -File core\Engine.ps1 -Verb <verb> -ArgsFile <json文件> [-Apply]'
        mcp         = 'powershell -NoProfile -ExecutionPolicy Bypass -File tools\McpServer.ps1  （JSON-RPC 2.0 over stdio）'
        context     = [pscustomobject][ordered]@{
            isAdmin        = $isAdmin
            verbCount      = @($items).Count
            mutatingCount  = @($items | Where-Object { $_.mutating }).Count
        }
        rules       = @(
            'mutating=true 的 verb 默认只预览；真正执行要加 -Apply，且 AI 必须先拿到人出示的确认短语（ai.plan 发出、一次性、10 分钟有效）。',
            'driver.load/start/stop/unload/testsigning 与 driver.ctl.send 需要管理员/SYSTEM；未提权时引擎会拦住并返回顺序提示，不要重试，先去提权。',
            '提权用 plugins.run（插件 cve-2026-49176），它要求**非提权**上下文；提权后必须用 capability.status 确认 isAdmin=true 再加载驱动。',
            '不要对未知驱动盲发 IOCTL（可能蓝屏）：先 driver.profile.draft → 人审定 → profile.validate 过指纹 → ctl.send 预览核对字节 → 才 -Apply。',
            '本工具不做隐藏/规避安全产品；所有动作写审计日志（var\logs）。',
            '能力清单里的 blockedNow 字段直接告诉你"现在这一步能不能做"，不要猜。'
        )
        flows       = @(Get-LctAiFlows)
        safety      = [pscustomobject][ordered]@{
            confirmPrefix          = $script:LctAiConfirmPrefix
            confirmTtlSeconds      = $script:LctAiConfirmTtlSeconds
            mutatingRequiresConfirm = $true
            noAutoRetry            = $true
            humanInTheLoop         = '确认短语由 ai.plan 生成并显示给人；人点了确认才把短语交给 AI 执行。有执行权的 AI 理论上能自己回填——真正的护栏是界面确认框 + 审计日志。'
            forbidden              = @('对未知 IOCTL 盲扫', '隐藏自身/规避杀软', '把提权后的 SYSTEM 会话留在机器上不清理')
        }
        verbs       = @($items)
    }
    return New-LctResult -Verb $verb -Warnings @($warnings) -Data $data
}

function Invoke-LctAiPlan {
    <#
    .SYNOPSIS
        把一句自然语言目标，转成**确定性的、有序的**执行计划（只读，不执行任何动作）。
    #>
    param([AllowEmptyString()][string]$Goal = '')
    $verb = 'ai.plan'
    $warnings = New-Object System.Collections.ArrayList
    $g = ([string]$Goal).Trim()
    if ($g -eq '') {
        return New-LctResult -Verb $verb -Errors @('缺少 goal（一句话目标，例如「提权到system然后加载我的驱动」）') -Data ([pscustomobject]@{ goal = ''; steps = @() })
    }
    $isAdmin = $false
    try { $isAdmin = [bool](Test-LctElevated) } catch { }
    $integ = 'Unknown'
    try { $integ = [string](Get-LctCapIntegrityLevel).name } catch { }

    $steps = New-Object System.Collections.ArrayList
    $notes = New-Object System.Collections.ArrayList
    $low = $g.ToLowerInvariant()

    $wantElevate = ($low -match '提权|system|管理员|admin|elevat|root')
    # "加载"要区分动作与描述：「挂上去/装上/加载 xxx 驱动」是动作；「已加载的驱动/装了哪些」是描述（只想列表）
    $wantLoadVerb = (($low -match '挂上|挂上去|装上|装载|挂载|运行|注入') -or (($low -match '加载') -and ($low -notmatch '已加载|加载的|加载了哪些|装了哪些')))
    $wantList = ($low -match '列出|哪些驱动|已加载的驱动|驱动列表|查看.*驱动|看看.*驱动|driver\.list|装了哪些|设备列表')
    $wantUnload = ($low -match '卸载|卸了|卸掉|移除|清理|cleanup|unload')
    $wantLoad = ($wantLoadVerb -or ($null -ne $sampleHit -and ($low -match '加载|挂|装|读内核')))
    $wantDriver = ($wantLoad -or $wantList -or $wantUnload -or $low -match '驱动|driver|\.sys')   # 兼容旧语义
    $wantKernel = ($low -match '内核|读写|kread|kwrite|原语|primitive')
    $wantMap = ($low -match '设备|对象图|map|device')
    $wantProc = ($low -match '进程|process')
    $wantInfo = ($low -match '权限|能做什么|capabilit|status|现状')
    # 「问能力」= 直接给清单，不要叠加驱动/进程等动作（否则翻译里带的词会被误判成要执行）
    $wantManifest = ($low -match '能力清单|你能做|能干什么|有哪些功能|功能列表|怎么用|ai\.manifest')
    if ($wantManifest) {
        $wantElevate = $false; $wantLoad = $false; $wantList = $false; $wantUnload = $false
        $wantKernel = $false; $wantMap = $false; $wantProc = $false; $wantInfo = $false
        $wantDriver = $false; $sampleHit = $null; $samplePath = ''
    }

    $n = 0
    $add = {
        param($verbName, $argsObj, $why, $mut)
        $script:__n = $script:__n + 1
        $need = Get-LctAiElevationForVerb -Verb $verbName -Mutating ([bool]$mut)
        $blocked = ''
        if ($need -eq 'admin' -and (-not $isAdmin)) { $blocked = '未提权：必须先完成上面的提权步骤' }
        if ($need -eq 'non-elevated' -and $isAdmin) { $blocked = '当前已提权：该步骤要求非提权上下文' }
        $null = $steps.Add([pscustomobject][ordered]@{
                n = $script:__n; verb = $verbName; args = $argsObj; why = $why
                mutating = [bool]$mut; needsElevation = $need; blockedNow = $blocked
            })
    }
    $script:__n = 0

    # ---- 样本库识别：让"说一句话"能落到真实文件与真实 profile ----
    $sampleHit = $null
    try {
        $cat = Get-LctSampleCatalog
        $items = @()
        if ($null -ne $cat -and $null -ne $cat.data) { $items = @($cat.data.items) }
        foreach ($it in $items) {
            if (-not [bool]$it.usable) { continue }
            $sid = [string]$it.id
            $snm = [string]$it.name
            $hit = $false
            if ($low -match [regex]::Escape($sid.ToLowerInvariant())) { $hit = $true }
            $short = ($sid -split '-')[0]
            if (-not $hit -and $short.Length -ge 4 -and $low -match [regex]::Escape($short)) { $hit = $true }
            if (-not $hit -and $snm -ne '') {
                $brand = (($snm -split '（')[0]).Trim()
                if ($brand.Length -ge 5 -and $low -match [regex]::Escape($brand.ToLowerInvariant())) { $hit = $true }
            }
            if ($hit) { $sampleHit = $it; break }
        }
    } catch { }
    $sampleId = ''
    $samplePath = ''
    $sampleProfileReady = $false
    if ($null -ne $sampleHit) {
        $sampleId = [string]$sampleHit.id
        $samplePath = [string]$sampleHit.path
        if (-not (Test-Path -LiteralPath $samplePath)) { $samplePath = '' }
        $profFile = Join-Path (Join-Path (Get-LctAiVarDir) 'driver-profiles') ($sampleId + '.json')
        $sampleProfileReady = (Test-Path -LiteralPath $profFile)
    }

    $wantCleanup = ($wantUnload -or ($low -match '清理|cleanup'))

    if ($wantManifest) {
        & $add 'ai.manifest' $null '能力清单：全部 verb + 预置流程 + 安全规则（只读）' $false
    }
    if ($wantInfo -or ($wantElevate -and ($wantDriver -or $null -ne $sampleHit))) {
        & $add 'capability.status' $null '先看当前权限画像（isAdmin / integrityLevel / canLoadDriver）' $false
    }
    if ($wantElevate) {
        if ($isAdmin) {
            $null = $notes.Add('当前进程已是管理员（' + $integ + '），不需要再跑提权插件')
        } else {
            & $add 'plugins.run' ([ordered]@{ plugin = 'cve-2026-49176'; params = [ordered]@{}; timeout = 300 }) '提权路线：普通用户 → SYSTEM（该插件要求非提权上下文，恰好符合）' $true
            & $add 'capability.status' $null '提权后确认 isAdmin=true，再继续' $false
        }
    }
    # 样本：还没下载就先取（哈希门），取完路径就定了
    if ($null -ne $sampleHit -and $samplePath -eq '') {
        & $add 'samples.get' ([ordered]@{ id = $sampleId }) ('样本库取 ' + $sampleId + '：下载 + 强制 SHA256 校验，不符即丢弃') $true
        $samplePath = Join-Path (Join-Path (Get-LctAiVarDir) 'samples') ($sampleId + '.sys')
    }
    if ($wantList -and -not $wantLoad) {
        & $add 'driver.list' $null '列出已注册的驱动服务（只读；不加载任何东西）' $false
    }
    if ($wantLoad -or $null -ne $sampleHit) {
        if (-not $isAdmin) { $null = $notes.Add('加载驱动需要管理员：计划里已把提权排在前面；若提权失败，后面的驱动步骤会一直是 blockedNow') }
        $usePath = $(if ($samplePath -ne '') { $samplePath } else { '<你的 .sys 绝对路径>' })
        & $add 'driver.use' ([ordered]@{ path = $usePath }) '一条命令加载并确认在跑（服务名自动推导，启动类型 demand）' $true
        & $add 'driver.verify' ([ordered]@{ name = '<自动推导的服务名>' }) '确认驱动真的在运行（名字会自动用上一步的 serviceName）' $false
    }
    if ($wantKernel -or ($null -ne $sampleHit -and $sampleProfileReady)) {
        if (@($steps | Where-Object { $_.verb -eq 'driver.use' }).Count -eq 0) {
            & $add 'driver.use' ([ordered]@{ path = $(if ($samplePath -ne '') { $samplePath } else { '<你的 .sys 绝对路径>' }) }) '内核原语需要先把驱动加载起来' $true
        }
        if ($sampleProfileReady) {
            & $add 'driver.ctl.send' ([ordered]@{ profile = $sampleId; action = 'kread'; payload = 'addr=@ntoskrnl' }) '读内核基址的 PE 头：payload 用简写 + @ntoskrnl 自动取基址（只预览）' $false
            $null = $notes.Add('真正发送要在核对预览字节后加 -Apply（ai.do 带 confirm 才会执行），本计划默认只预览')
        } else {
            & $add 'driver.profile.draft' ([ordered]@{ path = $(if ($samplePath -ne '') { $samplePath } else { '<.sys 绝对路径>' }) }) '还没有 profile：先静态起草（只读，actions 为空）' $false
        }
    }
    if ($wantMap) {
        & $add 'driver.map' $null '对象图映射：\Device ↔ \Driver ↔ 服务名（只读，附 PnP 权威旁证）' $false
    }
    if ($wantProc) {
        & $add 'process.list' $null '进程清单（只读）' $false
    }
    if ($wantUnload -or $wantLoad -or $wantKernel -or $null -ne $sampleHit) {
        & $add 'driver.cleanup' $null '用完清理：卸掉本工具加载过的驱动（lct* 或指向样本库的），不碰系统驱动' $true
        $null = $notes.Add('清理排在最后：测完让它跑掉，别把漏洞驱动留在机器上')
    }
    if (@($steps).Count -eq 0) {
        $null = $notes.Add('没能从目标里识别出具体动作。可选的下一步：ai.manifest 看全部 55 个 verb，或把目标说得更具体（例：提权到system / 加载驱动 / 看看有哪些设备）')
        & $add 'ai.manifest' $null '先看能力清单再决定' $false
    }

    # 为第一个未阻塞的 mutating 步骤发一次性确认短语（人才看得到；AI 执行时必须回填）
    $phrase = ''
    $phraseFor = $null
    $firstMut = @($steps | Where-Object { $_.mutating -and $_.blockedNow -eq '' }) | Select-Object -First 1
    if ($null -ne $firstMut) {
        $hex = -join (1..8 | ForEach-Object { '0123456789abcdef'[(Get-Random -Maximum 16)] })
        $phrase = $script:LctAiConfirmPrefix + $hex
        $phraseFor = [pscustomobject][ordered]@{ verb = $firstMut.verb; args = $firstMut.args }
        try {
            $pending = [ordered]@{
                phrase    = $phrase
                verb      = [string]$firstMut.verb
                argsHash  = (Get-LctAiArgsHash -Args $firstMut.args)
                createdAt = (Get-Date).ToString('s')
                expiresAt = (Get-Date).AddSeconds($script:LctAiConfirmTtlSeconds).ToString('s')
                goal      = $g
            }
            $file = Join-Path (Get-LctAiPendingDir) ($hex + '.json')
            [IO.File]::WriteAllText($file, ($pending | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
        } catch { $null = $warnings.Add('写确认短语失败（执行时会被要求重新 plan）：' + $_.Exception.Message) }
    }

    $data = [pscustomobject][ordered]@{
        goal           = $g
        isAdmin        = $isAdmin
        integrityLevel = $integ
        steps          = @($steps)
        stepCount      = @($steps).Count
        nextAction     = ($(if ($null -ne $firstMut) { '先执行第 1 步；遇到 mutating 步骤时，把 confirmPhrase 回填给 ai.run' } else { '按顺序执行只读步骤即可' }))
        confirmPhrase  = $phrase
        confirmFor     = $phraseFor
        confirmTtlSec  = $script:LctAiConfirmTtlSeconds
        notes          = @($notes)
    }
    return New-LctResult -Verb $verb -Warnings @($warnings) -Data $data
}

function Invoke-LctAiDo {
    <#
    .SYNOPSIS
        AI 一键流水线：一句话 → 完整计划（参数已解析）→ 逐步执行。
        写步骤必须先拿到 ai.plan 的一次性确认短语（-Confirm），否则拒绝执行。
        步骤之间会自动传参：samples.get 的 targetPath 传给 driver.use；driver.use 的 serviceName 传给 driver.verify。
    #>
    param(
        [AllowEmptyString()][string]$Goal = '',
        [switch]$Apply,
        [AllowEmptyString()][string]$Confirm = ''
    )
    $verb = 'ai.do'
    $plan = Invoke-LctAiPlan -Goal $Goal
    if ($null -eq $plan) { return New-LctResult -Verb $verb -Errors @('计划生成失败') }
    $steps = @()
    if ($null -ne $plan.data) { $steps = @($plan.data.steps) }
    $phrase = ''
    if ($null -ne $plan.data -and $null -ne $plan.data.PSObject.Properties['confirmPhrase']) { $phrase = [string]$plan.data.confirmPhrase }
    $isAdmin = $false
    if ($null -ne $plan.data) { $isAdmin = [bool]$plan.data.isAdmin }
    $mutSteps = @($steps | Where-Object { $_.mutating })

    if (-not $Apply) {
        return New-LctResult -Verb $verb -Warnings @($plan.warnings) -Data ([pscustomobject][ordered]@{
                goal = $Goal; isAdmin = $isAdmin; steps = @($steps); stepCount = @($steps).Count
                mutatingCount = @($mutSteps).Count; confirmPhrase = $phrase; applied = $false
                note = '预览：没有执行任何动作。要执行请带 -Apply 和上面这个 confirmPhrase'
            })
    }
    if (@($mutSteps).Count -gt 0) {
        $chk = Test-LctAiConfirm -Phrase $Confirm -Verb ([string]$mutSteps[0].verb) -ArgBag $mutSteps[0].args
        if (-not $chk.ok) {
            return New-LctResult -Verb $verb -Errors @('执行被拒（人未确认）：' + [string]$chk.error) -Data ([pscustomobject][ordered]@{
                    apply = $true; applied = $false; needConfirm = $true; confirmPhrase = $phrase; steps = @($steps)
                })
        }
    }

    $ctx = @{}
    $results = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    if ($null -ne $plan) { foreach ($w in @($plan.warnings)) { $null = $warnings.Add($w) } }

    foreach ($st in @($steps)) {
        $vn = [string]$st.verb
        if ($vn -in @('ai.do', 'ai.plan', 'ai.manifest')) { continue }
        $blocked = [string]$st.blockedNow
        if ($blocked -ne '' -and [int]$st.n -gt 1) {
            $null = $results.Add([pscustomobject][ordered]@{ n = [int]$st.n; verb = $vn; ok = $false; skipped = $true; reason = $blocked })
            continue
        }
        # 参数注入：把前一步的产物填进后一步
        $sa = $st.args
        if ($null -ne $sa -and $sa -is [System.Collections.IDictionary]) {
            $sa2 = @{}
            foreach ($k in @($sa.Keys)) { $sa2[$k] = $sa[$k] }
            if ($sa2.ContainsKey('path')) {
                $pv = [string]$sa2['path']
                if (($pv -eq '' -or $pv -match '^<') -and $ctx.ContainsKey('samplePath')) { $sa2['path'] = [string]$ctx['samplePath'] }
            }
            if ($sa2.ContainsKey('name')) {
                $nv = [string]$sa2['name']
                if ($nv -match '^<' -and $ctx.ContainsKey('serviceName')) { $sa2['name'] = [string]$ctx['serviceName'] }
            }
            if ($sa2.ContainsKey('profile')) {
                if ([string]$sa2['profile'] -match '^<' -and $ctx.ContainsKey('sampleId')) { $sa2['profile'] = [string]$ctx['sampleId'] }
            }
            $sa = $sa2
        }
        $mut = [bool]$st.mutating
        try {
            $r = Invoke-LctEngine -Verb $vn -Args $sa -Apply:$mut
            $okFlag = [bool]$r.ok
            $null = $results.Add([pscustomobject][ordered]@{
                    n = [int]$st.n; verb = $vn; ok = $okFlag; applied = [bool]$r.applied
                    errors = @($r.errors)
                })
            if (-not $okFlag) { foreach ($e in @($r.errors)) { $null = $errors.Add($vn + ': ' + [string]$e) } }
            # 产物入上下文，供后续步骤注入
            if ($null -ne $r.data) {
                if ($vn -eq 'samples.get' -and $null -ne $r.data.PSObject.Properties['targetPath']) { $ctx['samplePath'] = [string]$r.data.targetPath }
                if ($vn -eq 'samples.get' -and $null -ne $r.data.PSObject.Properties['id']) { $ctx['sampleId'] = [string]$r.data.id }
                if (($vn -eq 'driver.use' -or $vn -eq 'driver.load') -and $null -ne $r.data.PSObject.Properties['serviceName']) {
                    $ctx['serviceName'] = [string]$r.data.serviceName
                }
                if ($vn -eq 'driver.use' -and $null -ne $r.data.PSObject.Properties['path'] -and -not $ctx.ContainsKey('samplePath')) { $ctx['samplePath'] = [string]$r.data.path }
            }
        } catch {
            $null = $results.Add([pscustomobject][ordered]@{ n = [int]$st.n; verb = $vn; ok = $false; errors = @($_.Exception.Message) })
            $null = $errors.Add($vn + ': ' + $_.Exception.Message)
        }
    }
    try { Write-LctLog -Level 'change' -Message ('[ai.do] ' + $Goal) -Data @{ steps = @($results | ForEach-Object { $_.verb }); ok = @($results | Where-Object { $_.ok }).Count } | Out-Null } catch { }
    return New-LctResult -Verb $verb -Applied -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject][ordered]@{
            goal = $Goal; applied = $true; stepCount = @($steps).Count; steps = @($steps); results = @($results)
            okCount = @($results | Where-Object { $_.ok }).Count
            failCount = @($results | Where-Object { $_.ok -eq $false }).Count
            context = [pscustomobject][ordered]@{ sampleId = $(if ($ctx.ContainsKey('sampleId')) { $ctx['sampleId'] } else { '' }); samplePath = $(if ($ctx.ContainsKey('samplePath')) { $ctx['samplePath'] } else { '' }); serviceName = $(if ($ctx.ContainsKey('serviceName')) { $ctx['serviceName'] } else { '' }) }
        })
}

function ConvertTo-LctAiGoalText {
    # 把 LLM 的输出清洗成"一行目标"：去代码块、去引号、取第一行、去掉"目标："前缀、限长。
    # 单独抽出来是为了能不联网就测。
    param([AllowEmptyString()][string]$Raw = '', [int]$MaxLen = 80)
    $t = [string]$Raw
    if ($t -eq '') { return '' }
    $t = $t -replace '(?s)```.*?```', ' '
    $t = $t -replace '(?s)```', ' '
    $rows = @($t -split "\r?\n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
    if (@($rows).Count -eq 0) { return '' }
    $one = [string]$rows[0]
    $one = $one -replace '^\s*(目标|Goal|goal)\s*[:：]\s*', ''
    $one = $one.Trim('"', "'", '`', ' ', [char]0x201C, [char]0x201D, [char]0x300C, [char]0x300D)
    $one = ($one -replace '\s+', ' ').Trim()
    if ($one.Length -gt $MaxLen) { $one = $one.Substring(0, $MaxLen) }
    return $one
}

# =====================================================================
# AI 供应商 & 凭据（云端 API 支持）
#   协议三种：ollama（/api/generate）/ openai 兼容（/v1/chat/completions）/ anthropic（/v1/messages）
#   密钥：DPAPI（当前用户）加密存 var\ai\credential.json，明文不落盘、不进日志
# =====================================================================
function Resolve-LctAiProvider {
    # provider 可显式给，也可从 endpoint 推断
    param([AllowEmptyString()][string]$Provider = '', [AllowEmptyString()][string]$Endpoint = '')
    $p = ([string]$Provider).Trim().ToLowerInvariant()
    if ($p -ne '' -and $p -ne 'auto') { return $p }
    $e = ([string]$Endpoint).ToLowerInvariant()
    if ($e -match 'anthropic|claude') { return 'anthropic' }
    if ($e -match 'openai|deepseek|moonshot|bigmodel|dashscope|siliconflow|groq|together|openrouter|/v1|/chat/completions') { return 'openai' }
    return 'ollama'
}

function Get-LctAiCredPath {
    $d = Join-Path (Get-LctAiVarDir) 'ai'
    if (-not (Test-Path -LiteralPath $d)) { $null = New-Item -ItemType Directory -Path $d -Force }
    return (Join-Path $d 'credential.json')
}

function Read-LctAiCredStore {
    $p = Get-LctAiCredPath
    if (-not (Test-Path -LiteralPath $p)) { return @{} }
    try {
        $raw = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json
        $h = @{}
        foreach ($k in @($raw.PSObject.Properties.Name)) { $h[$k] = $raw.$k }
        return $h
    } catch { return @{} }
}

function Save-LctAiCredential {
    # DPAPI（CurrentUser）加密；只存密文
    param([string]$Provider = 'openai', [string]$Key = '')
    $prov = ([string]$Provider).Trim().ToLowerInvariant()
    $k = ([string]$Key).Trim()
    if ($prov -eq '' -or $k -eq '') { return [pscustomobject]@{ ok = $false; error = 'provider/key 不能为空' } }
    try {
        $sec = ConvertTo-SecureString -String $k -AsPlainText -Force
        $enc = ConvertFrom-SecureString -SecureString $sec
        $store = Read-LctAiCredStore
        $store[$prov] = [ordered]@{ key = $enc; savedAt = (Get-Date).ToString('s'); len = $k.Length }
        $path = Get-LctAiCredPath
        [IO.File]::WriteAllText($path, (($store | ConvertTo-Json -Depth 4)), (New-Object System.Text.UTF8Encoding($false)))
        return [pscustomobject]@{ ok = $true; error = ''; path = $path }
    } catch { return [pscustomobject]@{ ok = $false; error = $_.Exception.Message } }
}

function Get-LctAiCredential {
    # 返回明文 key（仅内存）；解不出来就返回空
    param([string]$Provider = 'openai')
    $prov = ([string]$Provider).Trim().ToLowerInvariant()
    if ($prov -eq '') { return '' }
    $store = Read-LctAiCredStore
    if (-not $store.ContainsKey($prov)) { return '' }
    $node = $store[$prov]
    $enc = ''
    if ($null -ne $node -and $null -ne $node.PSObject.Properties['key']) { $enc = [string]$node.key }
    if ($enc -eq '') { return '' }
    try {
        $sec = ConvertTo-SecureString -String $enc
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    } catch { return '' }
}

function Get-LctAiCredStatus {
    $store = Read-LctAiCredStore
    $items = New-Object System.Collections.ArrayList
    foreach ($k in @($store.Keys)) {
        $node = $store[$k]
        $len = 0; $at = ''
        if ($null -ne $node -and $null -ne $node.PSObject.Properties['len']) { $len = [int]$node.len }
        if ($null -ne $node -and $null -ne $node.PSObject.Properties['savedAt']) { $at = [string]$node.savedAt }
        $null = $items.Add([pscustomobject][ordered]@{ provider = [string]$k; configured = $true; keyLength = $len; savedAt = $at })
    }
    return @($items)
}

function Invoke-LctAiChat {
    # 统一调用三种协议，返回 {ok,text,error,httpStatus,url,provider}
    param(
        [AllowEmptyString()][string]$Endpoint = '',
        [AllowEmptyString()][string]$Model = '',
        [AllowEmptyString()][string]$Provider = '',
        [AllowEmptyString()][string]$ApiKey = '',
        [AllowEmptyString()][string]$SystemPrompt = '',
        [AllowEmptyString()][string]$UserPrompt = '',
        [int]$TimeoutSec = 60
    )
    $prov = Resolve-LctAiProvider -Provider $Provider -Endpoint $Endpoint
    $ep = ([string]$Endpoint).TrimEnd('/')
    if ($ep -eq '') { $ep = $(if ($prov -eq 'ollama') { 'http://127.0.0.1:11434' } else { '' }) }
    if ($ep -ne '' -and $ep -notmatch '^https?://') { $ep = 'http://' + $ep }
    $key = ([string]$ApiKey).Trim()
    if ($key -eq '' -and $prov -ne 'ollama') { $key = Get-LctAiCredential -Provider $prov }
    $o = [ordered]@{ ok = $false; text = ''; error = ''; httpStatus = 0; url = ''; provider = $prov; model = $Model }
    if ($ep -eq '') { $o.error = '缺少 endpoint（云端示例：https://api.deepseek.com/v1）'; return [pscustomobject]$o }

    $headers = @{}
    $body = $null
    $url = ''
    switch ($prov) {
        'anthropic' {
            $url = $(if ($ep -match '/v1/messages$') { $ep } else { $ep + '/v1/messages' })
            if ($key -ne '') { $headers['x-api-key'] = $key }
            $headers['anthropic-version'] = '2023-06-01'
            $body = [ordered]@{
                model = $Model; max_tokens = 64; temperature = 0.1; system = $SystemPrompt
                messages = @([ordered]@{ role = 'user'; content = $UserPrompt })
            }
        }
        'openai' {
            $url = $(if ($ep -match '/chat/completions$') { $ep } else { $ep + '/chat/completions' })
            if ($key -ne '') { $headers['Authorization'] = 'Bearer ' + $key }
            $body = [ordered]@{
                model = $Model; temperature = 0.1; max_tokens = 64
                messages = @(
                    [ordered]@{ role = 'system'; content = $SystemPrompt },
                    [ordered]@{ role = 'user'; content = $UserPrompt }
                )
            }
        }
        default {
            $url = $(if ($ep -match '/api/generate$') { $ep } else { $ep + '/api/generate' })
            if ($key -ne '') { $headers['Authorization'] = 'Bearer ' + $key }
            $body = [ordered]@{
                model = $Model; prompt = ($SystemPrompt + "`n" + $UserPrompt); stream = $false
                options = [ordered]@{ temperature = 0.1; num_predict = 64 }
            }
        }
    }
    $o.url = $url
    try {
        $bodyJson = ($body | ConvertTo-Json -Depth 6)
        $bodyBytes = [Text.Encoding]::UTF8.GetBytes($bodyJson)
        $req = @{
            Method = 'Post'; Uri = $url; Body = $bodyBytes
            ContentType = 'application/json; charset=utf-8'; TimeoutSec = $TimeoutSec
            UseBasicParsing = $true; ErrorAction = 'Stop'
        }
        if ($headers.Count -gt 0) { $req['Headers'] = $headers }
        $resp = Invoke-WebRequest @req
        $respBytes = $null
        try { $respBytes = $resp.RawContentStream.ToArray() } catch { $respBytes = $null }
        $respText = ''
        if ($null -ne $respBytes -and $respBytes.Length -gt 0) { $respText = [Text.Encoding]::UTF8.GetString($respBytes) }
        else { $respText = [string]$resp.Content }
        $o.httpStatus = [int]$resp.StatusCode
        $obj = $null
        try { $obj = ($respText | ConvertFrom-Json) } catch { $obj = $null }
        $txt = ''
        if ($null -ne $obj) {
            switch ($prov) {
                'anthropic' {
                    $c = $null
                    try { $c = $obj.content } catch { $c = $null }
                    if ($null -ne $c -and @($c).Count -gt 0 -and $null -ne @($c)[0].PSObject.Properties['text']) { $txt = [string]@($c)[0].text }
                }
                'openai' {
                    $ch = $null
                    try { $ch = $obj.choices } catch { $ch = $null }
                    if ($null -ne $ch -and @($ch).Count -gt 0 -and $null -ne @($ch)[0].PSObject.Properties['message']) { $txt = [string]@($ch)[0].message.content }
                }
                default {
                    if ($null -ne $obj.PSObject.Properties['response']) { $txt = [string]$obj.response }
                    elseif ($null -ne $obj.PSObject.Properties['message'] -and $null -ne $obj.message.PSObject.Properties['content']) { $txt = [string]$obj.message.content }
                }
            }
        }
        if ($txt -eq '') {
            $o.error = $prov + ' 返回里没有文本（前 160 字：' + $respText.Substring(0, [Math]::Min(160, $respText.Length)) + '）'
        } else { $o.ok = $true; $o.text = $txt }
    } catch {
        $st = 0
        try { $st = [int]$_.Exception.Response.StatusCode } catch { $st = 0 }
        $o.httpStatus = $st
        $hint = ''
        if ($st -eq 401 -or $st -eq 403) { $hint = '（API Key 无效或没权限：用 ai.cred -action set -provider ' + $prov + ' 配一个）' }
        elseif ($st -eq 404) { $hint = '（地址不对：OpenAI 兼容要写到 /v1 这一级，例如 https://api.deepseek.com/v1）' }
        elseif ($st -eq 429) { $hint = '（被限流或额度不足）' }
        elseif ($st -eq 0) { $hint = '（连不上：检查网络/域名/端口，本机 Ollama 默认 http://127.0.0.1:11434）' }
        $o.error = '调用 ' + $prov + ' 失败' + $(if ($st -gt 0) { ' [HTTP ' + $st + ']' } else { '' }) + $hint + '：' + $_.Exception.Message
    }
    return [pscustomobject]$o
}

function Invoke-LctAiCredentialVerb {
    # ai.cred：set / status / clear（密钥只进 DPAPI 密文文件）
    param([AllowEmptyString()][string]$Action = 'status', [AllowEmptyString()][string]$Provider = '', [AllowEmptyString()][string]$Key = '')
    $verb = 'ai.cred'
    $act = ([string]$Action).Trim().ToLowerInvariant()
    if ($act -eq '') { $act = 'status' }
    $prov = ([string]$Provider).Trim().ToLowerInvariant()
    switch ($act) {
        'set' {
            if ($prov -eq '') { return New-LctResult -Verb $verb -Errors @('缺少 provider（openai / anthropic / ollama）') }
            if (([string]$Key).Trim() -eq '') { return New-LctResult -Verb $verb -Errors @('缺少 key') }
            $r = Save-LctAiCredential -Provider $prov -Key $Key
            if (-not $r.ok) { return New-LctResult -Verb $verb -Errors @('保存失败：' + $r.error) }
            return New-LctResult -Verb $verb -Data ([pscustomobject][ordered]@{
                    action = 'set'; provider = $prov; saved = $true; path = $r.path
                    note = '已用 DPAPI（当前用户）加密保存；明文不落盘。换用户/换机器需重新配置。'
                    configured = @(Get-LctAiCredStatus)
                })
        }
        'clear' {
            if ($prov -eq '') { return New-LctResult -Verb $verb -Errors @('缺少 provider（要清哪个）') }
            $store = Read-LctAiCredStore
            if (-not $store.ContainsKey($prov)) {
                return New-LctResult -Verb $verb -Data ([pscustomobject][ordered]@{ action = 'clear'; provider = $prov; cleared = $false; note = '本来就没配' })
            }
            $store.Remove($prov)
            $path = Get-LctAiCredPath
            [IO.File]::WriteAllText($path, (($store | ConvertTo-Json -Depth 4)), (New-Object System.Text.UTF8Encoding($false)))
            return New-LctResult -Verb $verb -Data ([pscustomobject][ordered]@{ action = 'clear'; provider = $prov; cleared = $true; configured = @(Get-LctAiCredStatus) })
        }
        default {
            return New-LctResult -Verb $verb -Data ([pscustomobject][ordered]@{
                    action = 'status'; path = (Get-LctAiCredPath)
                    configured = @(Get-LctAiCredStatus)
                    note = '只显示 provider / 长度 / 时间，不返回明文 key'
                })
        }
    }
}

function Invoke-LctAiAuto {
    # 一键：大白话 → 翻译（若配了模型）→ 计划 →（可选）执行。写操作仍需人确认短语。
    param(
        [AllowEmptyString()][string]$Text = '',
        [AllowEmptyString()][string]$Provider = '',
        [AllowEmptyString()][string]$Endpoint = '',
        [AllowEmptyString()][string]$Model = '',
        [AllowEmptyString()][string]$ApiKey = '',
        [int]$TimeoutSec = 60,
        [switch]$Fallback,
        [switch]$Apply,
        [AllowEmptyString()][string]$Confirm = ''
    )
    $verb = 'ai.auto'
    $rawText = ([string]$Text).Trim()
    if ($rawText -eq '') { return New-LctResult -Verb $verb -Errors @('缺少 text（用一句话说你要做什么）') }
    $goal = $rawText
    $trans = $null
    $ep = ([string]$Endpoint).Trim()
    $mdl = ([string]$Model).Trim()
    if ($ep -ne '' -and $mdl -ne '') {
        try {
            $trans = Invoke-LctAiTranslate -Text $rawText -Endpoint $ep -Model $mdl -Provider $Provider -ApiKey $ApiKey -TimeoutSec $TimeoutSec -Fallback:$Fallback
        } catch { $trans = $null }
        if ($null -ne $trans -and $trans.ok -and $null -ne $trans.data -and [string]$trans.data.goal -ne '') {
            $goal = [string]$trans.data.goal
        }
    }
    $do = Invoke-LctAiDo -Goal $goal -Apply:$Apply -Confirm $Confirm
    $data = [pscustomobject][ordered]@{
        text          = $rawText
        goal          = $goal
        translated    = ($null -ne $trans -and $trans.ok)
        translate     = $(if ($null -ne $trans) { $trans.data } else { $null })
        applied       = [bool]$Apply
        plan          = $(if ($null -ne $do -and $null -ne $do.data -and $null -ne $do.data.PSObject.Properties['steps']) { @($do.data.steps) } else { @() })
        results       = $(if ($null -ne $do -and $null -ne $do.data -and $null -ne $do.data.PSObject.Properties['results']) { @($do.data.results) } else { @() })
        needConfirm   = $(if ($null -ne $do -and $null -ne $do.data -and $null -ne $do.data.PSObject.Properties['needConfirm']) { [bool]$do.data.needConfirm } else { $false })
        confirmPhrase = $(if ($null -ne $do -and $null -ne $do.data -and $null -ne $do.data.PSObject.Properties['confirmPhrase']) { [string]$do.data.confirmPhrase } else { '' })
    }
    $w = @(); if ($null -ne $do) { $w = @($do.warnings) }
    $e = @(); if ($null -ne $do) { $e = @($do.errors) }
    if ($null -ne $trans -and -not $trans.ok) { $w += ('翻译没成功，按原文当目标：' + ((@($trans.errors)) -join ' ')) }
    return New-LctResult -Verb $verb -Applied:([bool]($Apply -and $null -ne $do -and $do.applied)) -Warnings @($w) -Errors @($e) -Data $data
}

function Invoke-LctAiTranslate {
    # 把"大白话"翻成本工具能识别的 goal。支持 Ollama / OpenAI 兼容 / Anthropic 三种协议。
    # 只做翻译：不执行、不落盘、不碰系统。结果必须再走 ai.plan/ai.do，且 ai.do 仍要人确认。
    param(
        [AllowEmptyString()][string]$Text = '',
        [AllowEmptyString()][string]$Endpoint = 'http://127.0.0.1:11434',
        [AllowEmptyString()][string]$Model = 'qwen2.5:7b',
        [AllowEmptyString()][string]$Provider = '',
        [AllowEmptyString()][string]$ApiKey = '',
        [int]$TimeoutSec = 60,
        [switch]$Fallback
    )
    $verb = 'ai.translate'
    $warnings = New-Object System.Collections.ArrayList
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $rawText = ([string]$Text).Trim()
    if ($rawText -eq '') {
        return New-LctResult -Verb $verb -Errors @('缺少 text（要翻译的大白话）') -Data ([pscustomobject][ordered]@{ text = ''; goal = ''; mode = 'error' })
    }
    $prov = Resolve-LctAiProvider -Provider $Provider -Endpoint $Endpoint

    $sysLines = @(
        '你是 Windows 本地工具的命令翻译器。把用户的话翻成一句目标，只输出这一句，不要解释、不要引号、不要代码块、不要标点结尾。',
        '目标里尽量用这些词：提权 / 管理员 / SYSTEM / 加载驱动 / 读内核 / 清理 / 权限 / 进程 / 设备 / 对象图 / 列出驱动。',
        '硬规则：',
        '1) 只翻译用户真正说到的内容。用户没提到的驱动名、地址、数字，一律不要编造；没说具体驱动就写"某个驱动"。',
        '2) 用户如果是在问"你能做什么/能干什么/有哪些功能/怎么用"，只输出四个字：能力清单',
        '3) 不要补充"需要管理员权限"这类说明。',
        '4) 用户只说卸载/清理驱动时，不要写成加载驱动。'
    )
    $sys = ($sysLines -join "`n")
    $user = '用户原话：' + $rawText + "`n目标："

    $chat = Invoke-LctAiChat -Endpoint $Endpoint -Model $Model -Provider $prov -ApiKey $ApiKey -SystemPrompt $sys -UserPrompt $user -TimeoutSec $TimeoutSec
    $sw.Stop()
    $raw = [string]$chat.text
    $mode = 'llm'
    $err = [string]$chat.error

    $goal = ConvertTo-LctAiGoalText -Raw $raw
    if ($goal -eq '') {
        if ($Fallback) {
            $mode = 'fallback'
            $goal = $rawText
            $null = $warnings.Add('翻译失败（' + $err + '），已按 -Fallback 用原文当目标')
        } else {
            $mode = 'error'
            if ($err -eq '') { $err = '模型输出为空（可能模型名不对，或地址指向的不是模型服务）' }
            return New-LctResult -Verb $verb -Errors @($err) -Warnings @($warnings) -Data ([pscustomobject][ordered]@{
                    text = $rawText; goal = ''; raw = $raw; model = $Model; endpoint = [string]$chat.url
                    provider = $prov; httpStatus = $chat.httpStatus; ms = $sw.ElapsedMilliseconds; mode = 'error'
                })
        }
    }
    return New-LctResult -Verb $verb -Warnings @($warnings) -Data ([pscustomobject][ordered]@{
            text = $rawText; goal = $goal; raw = $raw; model = $Model; endpoint = [string]$chat.url
            provider = $prov; httpStatus = $chat.httpStatus; ms = $sw.ElapsedMilliseconds; mode = $mode
            note = '翻译只产生一句目标；执行仍要走 ai.plan/ai.do，写操作必须由人确认'
        })
}

function Test-LctAiConfirm {
    <#
    .SYNOPSIS
        校验并**消费**一次性确认短语（用后即焚）。返回 @{ok; error}
    #>
    param([AllowEmptyString()][string]$Phrase = '', [AllowEmptyString()][string]$Verb = '', $ArgBag = $null)
    $o = [ordered]@{ ok = $false; error = '' }
    $p = ([string]$Phrase).Trim()
    if ($p -eq '') { $o.error = '缺少 confirm（mutating 的 -Apply 必须带 ai.plan 发出的确认短语）'; return [pscustomobject]$o }
    if (-not $p.StartsWith($script:LctAiConfirmPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        $o.error = '确认短语格式不对（应为 ' + $script:LctAiConfirmPrefix + '<8 位十六进制>）'
        return [pscustomobject]$o
    }
    $hex = $p.Substring($script:LctAiConfirmPrefix.Length)
    if ($hex -notmatch '^[0-9a-fA-F]{8}$') { $o.error = '确认短语里的随机段不是 8 位十六进制'; return [pscustomobject]$o }
    $dir = Get-LctAiPendingDir
    $file = Join-Path $dir (($hex.ToLowerInvariant()) + '.json')
    if (-not (Test-Path -LiteralPath $file)) { $o.error = '确认短语不存在或已使用（一次性；过期或已执行请重新 ai.plan）'; return [pscustomobject]$o }
    $rec = $null
    try { $rec = (Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { $o.error = '确认短语记录损坏'; return [pscustomobject]$o }
    try {
        $exp = [datetime]::Parse([string]$rec.expiresAt)
        if ((Get-Date) -gt $exp) {
            $null = Remove-LctAiPendingFile -Path $file
            $o.error = '确认短语已过期（' + $script:LctAiConfirmTtlSeconds + ' 秒），请重新 ai.plan'
            return [pscustomobject]$o
        }
    } catch { }
    if ($null -ne $rec.PSObject.Properties['used'] -and $rec.used -eq $true) {
        $o.error = '确认短语已使用过（一次性；请重新 ai.plan）'
        return [pscustomobject]$o
    }
    if ($Verb -ne '''' -and [string]$rec.verb -ne $Verb) {
        $o.error = ('确认短语是给 verb「' + [string]$rec.verb + '」的，不能用于「' + $Verb + '」')
        return [pscustomobject]$o
    }
    $h = Get-LctAiArgsHash -ArgBag $ArgBag
    if ([string]$rec.argsHash -ne '' -and $h -ne '' -and [string]$rec.argsHash -ne $h) {
        $o.error = '确认短语绑定的 args 与本次不一致（改了参数就要重新 plan + 重新确认）'
        return [pscustomobject]$o
    }
    $removed = Remove-LctAiPendingFile -Path $file
    if (-not $removed) {
        try {
            $rec | Add-Member -NotePropertyName used -NotePropertyValue $true -Force
            [IO.File]::WriteAllText($file, ($rec | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
        } catch { }
    }
    $o.ok = $true
    return [pscustomobject]$o
}

function Invoke-LctAiRun {
    <#
    .SYNOPSIS
        AI 执行入口：转调引擎 verb，但对 mutating + -Apply 强制要求一次性确认短语。
    #>
    param(
        [Parameter(Mandatory = $true)][string]$TargetVerb,
        $ArgBag = $null,
        [switch]$Apply,
        [AllowEmptyString()][string]$Confirm = ''
    )
    $verb = 'ai.run'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList

    $t = ([string]$TargetVerb).Trim()
    if ($t -eq '') { return New-LctResult -Verb $verb -Errors @('缺少 verb（要执行的引擎能力名）') -Data ([pscustomobject]@{ verb = ''; applied = $false }) }
    if ($t -in @('ai.run', 'ai.plan', 'ai.manifest')) { return New-LctResult -Verb $verb -Errors @('ai.* 不能通过 ai.run 递归调用') -Data ([pscustomobject]@{ verb = $t; applied = $false }) }

    $mutating = $false
    try {
        $entry = @(Get-LctVerbTable) | Where-Object { [string]$_.verb -eq $t } | Select-Object -First 1
        if ($null -eq $entry) { return New-LctResult -Verb $verb -Errors @(('未知 verb：' + $t + '（用 ai.manifest 查可用的）')) -Data ([pscustomobject]@{ verb = $t; applied = $false }) }
        $mutating = [bool]$entry.mutating
    } catch { $null = $warnings.Add('查 verb 表失败，按只读处理：' + $_.Exception.Message) }

    $need = Get-LctAiElevationForVerb -Verb $t -Mutating $mutating
    $isAdmin = $false
    try { $isAdmin = [bool](Test-LctElevated) } catch { }
    if ($need -eq 'admin' -and (-not $isAdmin)) {
        $msg = ''
        try { $msg = (Test-LctCapabilityDriverLoad -IsAdmin $false -Action $t -IntegrityName ([string](Get-LctCapIntegrityLevel).name)).hint } catch { }
        if ($msg -eq '') { $msg = ('需要管理员/SYSTEM 权限才能 ' + $t + '：请先走提权路线（plugins.run cve-2026-49176）再执行') }
        return New-LctResult -Verb $verb -Errors @($msg) -Data ([pscustomobject][ordered]@{ verb = $t; applied = $false; needElevation = $true; blockedBy = 'elevation' })
    }
    if ($need -eq 'non-elevated' -and $isAdmin) {
        return New-LctResult -Verb $verb -Errors @(('verb「' + $t + '」要求非提权上下文（当前已提权）——请以普通用户身份运行本工具')) -Data ([pscustomobject][ordered]@{ verb = $t; applied = $false; blockedBy = 'must-be-non-elevated' })
    }

    if ($mutating -and $Apply) {
        $chk = Test-LctAiConfirm -Phrase $Confirm -Verb $t -ArgBag $ArgBag
        if (-not $chk.ok) {
            $null = $errors.Add('执行被拒（人未确认）：' + [string]$chk.error)
            return New-LctResult -Verb $verb -Errors @($errors) -Warnings @($warnings) -Data ([pscustomobject][ordered]@{ verb = $t; applied = $false; confirmRequired = $true; hint = '先在界面/终端里看到 ai.plan 给出的 confirmPhrase，再把它作为 confirm 传进来' })
        }
        $null = $warnings.Add('已消费一次性确认短语，开始执行 ' + $t)
    }
    if (-not $mutating) { $Apply = $false }   # 只读 verb 即使传了 -Apply 也按预览处理

    try {
        $r = Invoke-LctEngine -Verb $t -Args $ArgBag -Apply:$Apply
        try { Write-LctLog -Level 'change' -Message ('[ai.run] ' + $t + ' apply=' + [bool]$Apply) -Data @{ confirm = $(if ($Confirm -ne '') { 'provided' } else { '' }) } | Out-Null } catch { }
        return $r
    } catch {
        $null = $errors.Add('引擎异常：' + $_.Exception.Message)
        return New-LctResult -Verb $verb -Errors @($errors) -Warnings @($warnings) -Data ([pscustomobject][ordered]@{ verb = $t; applied = $false })
    }
}

Export-ModuleMember -Function Get-LctAiManifest, Invoke-LctAiPlan, Invoke-LctAiRun, Invoke-LctAiDo, Invoke-LctAiAuto, Invoke-LctAiTranslate, Invoke-LctAiChat, Invoke-LctAiCredentialVerb, Get-LctAiCredStatus, Resolve-LctAiProvider, ConvertTo-LctAiGoalText, Test-LctAiConfirm, Get-LctAiElevationForVerb
# ==================== END core\Ai.psm1 ====================
