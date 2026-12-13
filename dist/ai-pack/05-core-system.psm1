
# ==================== core\Registry.psm1 ====================
# =====================================================================
# LocalConfigTool - Registry.psm1
# 职责：通用注册表 读 / 写 / 删 / 快照（前端只经 Engine CLI 调用，本模块不弹窗、不交互）
# 作者：task-1 (backend-accounts)
# 契约：docs\CONTRACT.md §3 Result / §4 公共函数 / §5 verb / §7 铁律 / §8 编码
# 导出：Get-LctRegistryValue / Set-LctRegistryValue / Remove-LctRegistryValue / Get-LctRegistrySnapshot
# 铁律：
#   1) 写操作默认只预览（返回 changes 但不落盘），只有传 -Apply 才真正写；
#   2) 真实写入前必须先 New-LctBackup，并把 backupId 填进 Result；
#   3) 写入失败必须用 before 值回滚，ok=false 并在 errors 说明；
#   4) 禁止 Remove-Item：值删除用 .NET DeleteValue，键树删除用 Remove-LctRegistryKeyTree。
# 兼容：Windows PowerShell 5.1；不使用 Set-StrictMode；不依赖第三方模块。
# =====================================================================

#region 依赖守卫（契约 §10.3 / §10.4）
# 规则：跨模块导入一律带 -Global；可用性以「模块是否装载成功」为准，**不用 Get-Command 探测**（§10.4 实测会误报）。
# 原因：模块作用域里不带 -Global 的 `Import-Module -Force` 会把已全局加载的同名模块「抢」进本模块作用域，
#       导致全局注册被撤掉（New-LctResult / Remove-LctRegistryKeyTree 等集体消失）。
$script:LctLoggingModule = Join-Path $PSScriptRoot 'Logging.psm1'
$script:LctBackupModule = Join-Path $PSScriptRoot 'Backup.psm1'
$script:LctLoaded = @{ Logging = $false; Backup = $false }
if (-not (Get-Module -Name Logging)) {
    Import-Module $script:LctLoggingModule -Force -Global -ErrorAction Stop
}
$script:LctLoaded.Logging = [bool](Get-Module -Name Logging)
if (-not (Get-Module -Name Backup)) {
    Import-Module $script:LctBackupModule -Force -Global -ErrorAction Stop
    # Backup 装载时可能重导 Logging：再确认一次全局可用（只补一次，不递归）
    if (-not (Get-Module -Name Logging)) {
        Import-Module $script:LctLoggingModule -Force -Global -ErrorAction Stop
    }
}
$script:LctLoaded.Backup = [bool](Get-Module -Name Backup)
#endregion

#region 私有辅助
function New-LctChangeEntry {
    param(
        [string]$Kind = 'registry',
        [string]$Target = '',
        [string]$Name = '',
        [string]$Before = '',
        [string]$After = '',
        [string]$Note = ''
    )
    return [pscustomobject][ordered]@{
        kind = $Kind; target = $Target; name = $Name; before = $Before; after = $After; note = $Note
    }
}

function Write-LctQuiet {
    # 日志失败不应影响能力模块主流程；返回值是日志文件路径（可能为空串）
    param([string]$Verb = 'engine', [string]$Level = 'info', [string]$Message = '', $Data = $null)
    try { return [string](Write-LctLog -Verb $Verb -Level $Level -Message $Message -Data $Data) } catch { return '' }
}

function Get-LctArgFrom {
    # 兼容引擎把 Args 作为对象/hashtable 整体传入
    param([Alias('Args')][object]$ArgBag = $null, [string]$Key, $Default = $null)
    if ($null -eq $ArgBag) { return $Default }
    if ($ArgBag -is [System.Collections.IDictionary]) {
        foreach ($k in @($ArgBag.Keys)) { if ([string]$k -ieq $Key) { return $ArgBag[$k] } }
        return $Default
    }
    try {
        foreach ($p in @($ArgBag.PSObject.Properties)) { if ([string]$p.Name -ieq $Key) { return $p.Value } }
    } catch { }
    return $Default
}

function ConvertTo-LctBool {
    param($Value, [bool]$Default = $false)
    if ($null -eq $Value) { return $Default }
    if ($Value -is [bool]) { return [bool]$Value }
    if ($Value -is [ValueType] -and ($Value -isnot [bool]) -and ($Value -isnot [datetime])) {
        try { return ([double]$Value -ne 0) } catch { return $Default }
    }
    $s = ([string]$Value).Trim().ToLowerInvariant()
    if (@('1', 'true', 'yes', 'on', 'y', '是', '开', '启用') -contains $s) { return $true }
    if (@('0', 'false', 'no', 'off', 'n', '否', '关', '禁用', '') -contains $s) { return $false }
    return $Default
}

function ConvertTo-LctRegLocation {
    # 只支持 HKCU / HKLM（与 Logging.psm1 的 Remove-LctRegistryKeyTree 保持一致）
    param([string]$Path)
    $m = [regex]::Match([string]$Path, '^\s*(HKCU|HKEY_CURRENT_USER|HKLM|HKEY_LOCAL_MACHINE)\s*[\\:]\s*(.*)$')
    if (-not $m.Success) { throw "不支持的注册表路径（只支持 HKCU:/HKLM:）: $Path" }
    $h = $m.Groups[1].Value.ToUpperInvariant()
    $sub = $m.Groups[2].Value -replace '/', '\'
    $sub = $sub -replace '^\\+', ''
    $sub = $sub -replace '\\+$', ''
    if ([string]::IsNullOrEmpty($sub)) { throw "拒绝操作配置单元根: $Path" }
    if ($h -eq 'HKCU' -or $h -eq 'HKEY_CURRENT_USER') {
        $hive = [Microsoft.Win32.Registry]::CurrentUser; $hn = 'HKCU'
    } else {
        $hive = [Microsoft.Win32.Registry]::LocalMachine; $hn = 'HKLM'
    }
    return [pscustomobject][ordered]@{
        hive = $hive; hiveName = $hn; subKey = $sub; normalized = ($hn + ':\' + $sub)
    }
}

function ConvertTo-LctRegKind {
    param([string]$Type)
    $t = [string]$Type
    if ([string]::IsNullOrWhiteSpace($t)) { $t = 'String' }
    switch ($t.Trim().ToLowerInvariant()) {
        'string'       { return [Microsoft.Win32.RegistryValueKind]::String }
        'sz'           { return [Microsoft.Win32.RegistryValueKind]::String }
        'expandstring' { return [Microsoft.Win32.RegistryValueKind]::ExpandString }
        'expand'       { return [Microsoft.Win32.RegistryValueKind]::ExpandString }
        'dword'        { return [Microsoft.Win32.RegistryValueKind]::DWord }
        'int'          { return [Microsoft.Win32.RegistryValueKind]::DWord }
        'int32'        { return [Microsoft.Win32.RegistryValueKind]::DWord }
        'qword'        { return [Microsoft.Win32.RegistryValueKind]::QWord }
        'int64'        { return [Microsoft.Win32.RegistryValueKind]::QWord }
        'long'         { return [Microsoft.Win32.RegistryValueKind]::QWord }
        'multistring'  { return [Microsoft.Win32.RegistryValueKind]::MultiString }
        'binary'       { return [Microsoft.Win32.RegistryValueKind]::Binary }
        'byte[]'       { return [Microsoft.Win32.RegistryValueKind]::Binary }
        default        { throw "不支持的注册表值类型: $Type（可选 String|ExpandString|DWord|QWord|MultiString|Binary）" }
    }
}

function ConvertFrom-LctRegInput {
    # 把 JSON 传进来的标量/数组/十六进制串 归一化成注册表能写的 .NET 值
    param($Value, [Microsoft.Win32.RegistryValueKind]$Kind, [string]$TypeLabel = '')
    $k = [string]$Kind
    switch ($k) {
        'DWord' {
            $l = 0
            try { $l = ConvertTo-LctInt64 -Value $Value } catch { throw "DWord 的值必须是整数: $Value" }
            if ($l -lt -2147483648 -or $l -gt 4294967295) { throw "DWord 超出 32 位范围: $Value" }
            if ($l -gt 2147483647) { $l = $l - 4294967296 }
            return [int]$l
        }
        'QWord' {
            $l = 0
            try { $l = ConvertTo-LctInt64 -Value $Value } catch { throw "QWord 的值必须是整数: $Value" }
            return [int64]$l
        }
        'MultiString' {
            # 关键：函数返回数组会被 PowerShell 拆包成 object[]{...}，SetValue 就不认了；
            # 一元逗号包一层可保住 string[] 类型（调用侧还会再压一次，双保险）。
            if ($null -eq $Value) { return , ([string[]]@()) }
            if ($Value -is [array]) { return , ([string[]]@($Value | ForEach-Object { [string]$_ })) }
            return , ([string[]]@([string]$Value))
        }
        'Binary' {
            if ($null -eq $Value) { return , (New-Object byte[] 0) }
            if ($Value -is [byte[]]) { return , $Value }
            if ($Value -is [array]) {
                $arr = @($Value)
                $b = New-Object byte[] $arr.Count
                for ($i = 0; $i -lt $arr.Count; $i++) {
                    try { $b[$i] = [byte](ConvertTo-LctInt64 -Value $arr[$i]) } catch { throw "Binary 第 $i 个字节非法: $($arr[$i])" }
                }
                return , $b
            }
            $s = ([string]$Value) -replace '[^0-9A-Fa-f]', ''
            if ([string]::IsNullOrEmpty($s)) { return , (New-Object byte[] 0) }
            if ($s.Length % 2 -ne 0) { throw "Binary 十六进制串长度必须是偶数: $Value" }
            $b = New-Object byte[] ($s.Length / 2)
            for ($i = 0; $i -lt $b.Length; $i++) { $b[$i] = [Convert]::ToByte($s.Substring($i * 2, 2), 16) }
            return , $b
        }
        default {
            if ($null -eq $Value) { return '' }
            return [string]$Value
        }
    }
}

function ConvertTo-LctInt64 {
    param($Value)
    if ($Value -is [ValueType] -and ($Value -isnot [bool])) { return [int64]$Value }
    $s = ([string]$Value).Trim()
    if ($s -match '^[+-]?0[xX]') { return [Convert]::ToInt64($s, 16) }
    return [int64]$s
}

function ConvertTo-LctRegDisplay {
    # changes 里的 before/after 用可读字符串（二进制转十六进制，多字符串用 ';' 连接）
    param($Value, [string]$TypeLabel = '')
    if ($null -eq $Value) { return '' }
    if ($Value -is [byte[]]) { return (($Value | ForEach-Object { $_.ToString('x2') }) -join ' ') }
    if ($Value -is [array]) { return (@($Value | ForEach-Object { [string]$_ }) -join ';') }
    return [string]$Value
}

function Compare-LctRegValue {
    param($A, $B)
    if ($null -eq $A -and $null -eq $B) { return $true }
    if ($null -eq $A -or $null -eq $B) { return $false }
    if ($A -is [byte[]] -and $B -is [byte[]]) {
        if ($A.Length -ne $B.Length) { return $false }
        for ($i = 0; $i -lt $A.Length; $i++) { if ($A[$i] -ne $B[$i]) { return $false } }
        return $true
    }
    if ($A -is [array] -or $B -is [array]) {
        $aa = @($A); $bb = @($B)
        if ($aa.Count -ne $bb.Count) { return $false }
        for ($i = 0; $i -lt $aa.Count; $i++) { if ([string]$aa[$i] -cne [string]$bb[$i]) { return $false } }
        return $true
    }
    return ($A -eq $B)
}

function New-LctRegMissing {
    param([string]$Name = '')
    return [pscustomobject][ordered]@{
        exists = $false; name = $Name
        kind = [Microsoft.Win32.RegistryValueKind]::Unknown; type = ''; value = $null
    }
}

function Test-LctRegKeyExists {
    param($Loc)
    $k = $null
    try { $k = $Loc.hive.OpenSubKey($Loc.subKey, $false) } catch { $k = $null }
    if ($null -eq $k) { return $false }
    $k.Close()
    return $true
}

function Get-LctRegRawValue {
    param($Loc, [string]$Name = '')
    $k = $null
    try { $k = $Loc.hive.OpenSubKey($Loc.subKey, $false) } catch { $k = $null }
    if ($null -eq $k) { return (New-LctRegMissing -Name $Name) }
    try {
        $shownName = $Name
        $exists = $false
        if ([string]::IsNullOrEmpty($Name)) {
            $v0 = $null
            try { $v0 = $k.GetValue('', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) } catch { $v0 = $null }
            if ($null -ne $v0) { $exists = $true }
        } else {
            foreach ($n in @($k.GetValueNames())) {
                if ([string]$n -ieq $Name) { $exists = $true; $shownName = [string]$n; break }
            }
        }
        if (-not $exists) { return (New-LctRegMissing -Name $shownName) }
        $kind = [Microsoft.Win32.RegistryValueKind]::Unknown
        try { $kind = $k.GetValueKind($shownName) } catch { }
        $val = $k.GetValue($shownName, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        return [pscustomobject][ordered]@{
            exists = $true; name = $shownName; kind = $kind; type = [string]$kind; value = $val
        }
    } finally {
        if ($null -ne $k) { $k.Close() }
    }
}

function Set-LctRegRawValue {
    param($Loc, [string]$Name, $Value, [Microsoft.Win32.RegistryValueKind]$Kind)
    $k = $null
    try { $k = $Loc.hive.CreateSubKey($Loc.subKey) }
    catch { throw "无法创建/打开注册表键 $($Loc.normalized)：$($_.Exception.Message)" }
    if ($null -eq $k) { throw "无法创建/打开注册表键 $($Loc.normalized)" }
    try { $k.SetValue($Name, $Value, $Kind) } finally { $k.Close() }
}

function Remove-LctRegRawValue {
    param($Loc, [string]$Name = '')
    $k = $null
    try { $k = $Loc.hive.OpenSubKey($Loc.subKey, $true) } catch { $k = $null }
    if ($null -eq $k) { return $false }
    try {
        $k.DeleteValue($Name, $false)
        return $true
    } finally { $k.Close() }
}
#endregion

#region 导出函数

function Get-LctRegistryValue {
    <#
    .SYNOPSIS registry.get：读单个注册表值。
    .DESCRIPTION Name 省略时读该键的默认值；键或值不存在时 ok=false。
    #>
    param(
        [string]$Path = '',
        [string]$Name = '',
        [Alias('Args')][object]$ArgBag = $null,
        [switch]$Apply   # 读操作忽略（引擎可能统一传 -Apply）
    )
    $verb = 'registry.get'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList

    if ($null -ne $ArgBag) {
        if ([string]::IsNullOrWhiteSpace($Path)) { $Path = [string](Get-LctArgFrom -Args $ArgBag -Key 'path' -Default '') }
        if ([string]::IsNullOrEmpty($Name)) { $Name = [string](Get-LctArgFrom -Args $ArgBag -Key 'name' -Default '') }
    }

    if ([string]::IsNullOrWhiteSpace($Path)) {
        $null = $errors.Add('缺少 path 参数')
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'registry.get 缺少 path 参数'
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $null -Log $log
    }

    $loc = $null
    try { $loc = ConvertTo-LctRegLocation -Path $Path }
    catch {
        $null = $errors.Add($_.Exception.Message)
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'registry.get 路径非法' -Data @{ path = $Path }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $null -Log $log
    }

    $keyExists = Test-LctRegKeyExists -Loc $loc
    $v = Get-LctRegRawValue -Loc $loc -Name $Name
    $data = [pscustomobject][ordered]@{
        path = $loc.normalized; name = $Name; type = $v.type; value = $v.value; exists = $v.exists
    }
    if (-not $v.exists) {
        if (-not $keyExists) { $null = $errors.Add("注册表键不存在: $($loc.normalized)") }
        else { $null = $errors.Add("注册表值不存在: $($loc.normalized)::$Name") }
    }
    $log = Write-LctQuiet -Verb $verb -Level info -Message "读取 $($loc.normalized)::$Name" -Data @{ exists = $v.exists; type = $v.type }
    return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
}

function Set-LctRegistryValue {
    <#
    .SYNOPSIS registry.set：写单个注册表值（默认预览，-Apply 才落盘）。
    .DESCRIPTION 落盘前必先 New-LctBackup；写入后校验，失败用 before 回滚。
    #>
    param(
        [string]$Path = '',
        [string]$Name = '',
        $Value = $null,
        [string]$Type = 'String',
        [Alias('Args')][object]$ArgBag = $null,
        [switch]$Apply
    )
    $verb = 'registry.set'
    $changes = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $backupId = ''
    $data = $null

    if ($null -ne $ArgBag) {
        if ([string]::IsNullOrWhiteSpace($Path)) { $Path = [string](Get-LctArgFrom -Args $ArgBag -Key 'path' -Default '') }
        if ([string]::IsNullOrEmpty($Name)) { $Name = [string](Get-LctArgFrom -Args $ArgBag -Key 'name' -Default '') }
        if ($null -eq $Value) { $Value = Get-LctArgFrom -Args $ArgBag -Key 'value' }
        $t = Get-LctArgFrom -Args $ArgBag -Key 'type' -Default ''
        if (-not [string]::IsNullOrWhiteSpace([string]$t)) { $Type = [string]$t }
        if (-not $Apply) { $Apply = (ConvertTo-LctBool -Value (Get-LctArgFrom -Args $ArgBag -Key 'apply') -Default $false) }
    }

    if ([string]::IsNullOrWhiteSpace($Path)) {
        $null = $errors.Add('缺少 path 参数：registry.set 需要 path / name / value / type')
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'registry.set 缺少 path 参数'
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
    }

    $loc = $null
    try { $loc = ConvertTo-LctRegLocation -Path $Path }
    catch {
        $null = $errors.Add($_.Exception.Message)
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'registry.set 路径非法' -Data @{ path = $Path }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
    }

    $kind = $null
    try { $kind = ConvertTo-LctRegKind -Type $Type }
    catch {
        $null = $errors.Add($_.Exception.Message)
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'registry.set 值类型非法' -Data @{ type = $Type }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
    }
    $kindName = [string]$kind

    $v = $null
    try {
        $v = ConvertFrom-LctRegInput -Value $Value -Kind $kind -TypeLabel $kindName
        # 双保险：即使返回值被拆包，这里也按类型压回注册表 API 需要的 .NET 类型
        if ($kindName -eq 'MultiString') { $v = [string[]]@($v) }
        elseif ($kindName -eq 'Binary') { $v = [byte[]]@($v) }
    }
    catch {
        $null = $errors.Add($_.Exception.Message)
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'registry.set 值非法' -Data @{ type = $kindName }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
    }

    $keyExisted = Test-LctRegKeyExists -Loc $loc
    $before = Get-LctRegRawValue -Loc $loc -Name $Name
    $beforeText = '(不存在)'
    if ($before.exists) { $beforeText = ConvertTo-LctRegDisplay -Value $before.value -TypeLabel $before.type }
    $afterText = ConvertTo-LctRegDisplay -Value $v -TypeLabel $kindName

    $isSame = ($before.exists -and $before.kind -eq $kind -and (Compare-LctRegValue -A $before.value -B $v))
    $note = ''
    if ($isSame) { $note = '无变化（值已一致，重复应用安全）' }
    elseif (-not $keyExisted) { $note = '将新建键' }

    $null = $changes.Add((New-LctChangeEntry -Kind 'registry' -Target $loc.normalized -Name $Name `
        -Before $beforeText -After $afterText -Note $note))

    $data = [pscustomobject][ordered]@{ path = $loc.normalized; name = $Name; type = $kindName; value = $v }

    if (-not $Apply) {
        if ($loc.hiveName -eq 'HKLM' -and -not (Test-LctElevated)) {
            $null = $warnings.Add('当前进程未以管理员身份运行：应用该 HKLM 变更会因权限不足失败。')
        }
        $log = Write-LctQuiet -Verb $verb -Level change -Message "预览 registry.set $($loc.normalized)::$Name" `
            -Data @{ path = $loc.normalized; name = $Name; type = $kindName; before = $beforeText; after = $afterText }
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
    }

    # ---- 先备份（契约 §7.2）----
    $bk = $null
    try {
        $bk = New-LctBackup -Verb $verb -Args ([pscustomobject][ordered]@{ path = $loc.normalized; name = $Name; type = $kindName }) `
            -RegistryPaths @($loc.normalized)
        $backupId = [string]$bk.id
    } catch {
        $null = $errors.Add("创建备份失败，已取消写入: $($_.Exception.Message)")
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'registry.set 备份失败，未写入' -Data @{ path = $loc.normalized; name = $Name }
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
    }

    # ---- 写入 + 校验 + 回滚 ----
    try {
        Set-LctRegRawValue -Loc $loc -Name $Name -Value $v -Kind $kind
        $chk = Get-LctRegRawValue -Loc $loc -Name $Name
        if (-not ($chk.exists -and $chk.kind -eq $kind -and (Compare-LctRegValue -A $chk.value -B $v))) {
            throw "写入后校验不一致（期望 $kindName = $afterText）"
        }
    } catch {
        $werr = $_.Exception.Message
        $null = $errors.Add("写入失败: $werr")
        try {
            if ($before.exists) {
                Set-LctRegRawValue -Loc $loc -Name $Name -Value $before.value -Kind $before.kind
                $null = $warnings.Add("已用 before 值回滚 $($loc.normalized)::$Name")
            } else {
                if ($keyExisted) { $null = Remove-LctRegRawValue -Loc $loc -Name $Name }
                else {
                    $null = Remove-LctRegistryKeyTree -Path $loc.normalized
                    if (Test-LctRegKeyExists -Loc $loc) {
                        $null = $errors.Add("回滚未完成：本次新建的键仍存在 $($loc.normalized)")
                    }
                }
                $null = $warnings.Add('已回滚（移除本次新增的值 / 键）')
            }
        } catch {
            $null = $errors.Add("回滚失败: $($_.Exception.Message)")
        }
    }

    $appliedFlag = ($Apply -and ($errors.Count -eq 0))
    $log = Write-LctQuiet -Verb $verb -Level change -Message "已应用 registry.set $($loc.normalized)::$Name" `
        -Data @{ path = $loc.normalized; name = $Name; type = $kindName; before = $beforeText; after = $afterText; backupId = $backupId }
    return New-LctResult -Verb $verb -Applied:$appliedFlag -Changes @($changes) -Warnings @($warnings) -Errors @($errors) `
        -BackupId $backupId -Data $data -Log $log
}

function Remove-LctRegistryValue {
    <#
    .SYNOPSIS registry.delete：删除注册表值；Name 为空时删除整个子键树。
    .DESCRIPTION 禁止 Remove-Item：值走 .NET DeleteValue，键树走 Remove-LctRegistryKeyTree。
    #>
    param(
        [string]$Path = '',
        [string]$Name = '',
        [Alias('Args')][object]$ArgBag = $null,
        [switch]$Apply
    )
    $verb = 'registry.delete'
    $changes = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $backupId = ''
    $data = $null

    if ($null -ne $ArgBag) {
        if ([string]::IsNullOrWhiteSpace($Path)) { $Path = [string](Get-LctArgFrom -Args $ArgBag -Key 'path' -Default '') }
        if ([string]::IsNullOrEmpty($Name)) { $Name = [string](Get-LctArgFrom -Args $ArgBag -Key 'name' -Default '') }
        if (-not $Apply) { $Apply = (ConvertTo-LctBool -Value (Get-LctArgFrom -Args $ArgBag -Key 'apply') -Default $false) }
    }

    if ([string]::IsNullOrWhiteSpace($Path)) {
        $null = $errors.Add('缺少 path 参数：registry.delete 需要 path / name')
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'registry.delete 缺少 path 参数'
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
    }

    $loc = $null
    try { $loc = ConvertTo-LctRegLocation -Path $Path }
    catch {
        $null = $errors.Add($_.Exception.Message)
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'registry.delete 路径非法' -Data @{ path = $Path }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
    }

    $keyExists = Test-LctRegKeyExists -Loc $loc
    $removeWholeKey = [string]::IsNullOrEmpty($Name)
    $before = Get-LctRegRawValue -Loc $loc -Name $Name
    $removed = $false

    if ($removeWholeKey) {
        $data = [pscustomobject][ordered]@{ path = $loc.normalized; name = ''; removed = $false }
        if (-not $keyExists) {
            $null = $changes.Add((New-LctChangeEntry -Kind 'registry' -Target $loc.normalized -Name '<key>' `
                -Before '(不存在)' -After '(不变)' -Note '无变化'))
        } else {
            $null = $changes.Add((New-LctChangeEntry -Kind 'registry' -Target $loc.normalized -Name '<key>' `
                -Before '(存在)' -After '(删除整棵子键)' -Note 'Remove-LctRegistryKeyTree'))
        }
    } else {
        $data = [pscustomobject][ordered]@{ path = $loc.normalized; name = $Name; removed = $false }
        $beforeText = '(不存在)'
        if ($before.exists) { $beforeText = ConvertTo-LctRegDisplay -Value $before.value -TypeLabel $before.type }
        $null = $changes.Add((New-LctChangeEntry -Kind 'registry' -Target $loc.normalized -Name $Name `
            -Before $beforeText -After '(已删除)' -Note $(if ($before.exists) { '' } else { '无变化（值本不存在）' })))
    }

    if (-not $Apply) {
        if ($loc.hiveName -eq 'HKLM' -and -not (Test-LctElevated)) {
            $null = $warnings.Add('当前进程未以管理员身份运行：应用该 HKLM 变更会因权限不足失败。')
        }
        $log = Write-LctQuiet -Verb $verb -Level change -Message "预览 registry.delete $($loc.normalized)::$Name"
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
    }

    if ($removeWholeKey) {
        if (-not $keyExists) {
            $log = Write-LctQuiet -Verb $verb -Level change -Message "registry.delete 无变化 $($loc.normalized)"
            return New-LctResult -Verb $verb -Applied -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
        }
        $bk = $null
        try {
            $bk = New-LctBackup -Verb $verb -Args ([pscustomobject][ordered]@{ path = $loc.normalized; name = '<key>' }) -RegistryPaths @($loc.normalized)
            $backupId = [string]$bk.id
        } catch {
            $null = $errors.Add("创建备份失败，已取消删除: $($_.Exception.Message)")
            $data.removed = $false
            $log = Write-LctQuiet -Verb $verb -Level error -Message 'registry.delete 备份失败，未删除' -Data @{ path = $loc.normalized }
            return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
        }
        try {
            $null = Remove-LctRegistryKeyTree -Path $loc.normalized
            # 复核：契约要求「注册表键删除只用 Remove-LctRegistryKeyTree」，故这里只验证不替代删除；
            # 删除没生效时如实报错，不做「假成功」（曾出现前导反斜杠导致的静默失败）。
            if (Test-LctRegKeyExists -Loc $loc) {
                throw "Remove-LctRegistryKeyTree 执行后该键仍存在（删除未生效）: $($loc.normalized)"
            }
            $removed = $true
        } catch {
            $null = $errors.Add("删除子键失败: $($_.Exception.Message)")
            # 回滚：把导出内容重新导入
            $regFile = @($bk.files | Where-Object { $_ -like '*.reg' } | Select-Object -First 1)
            if ($regFile.Count -gt 0) {
                # 注意：$ErrorActionPreference='Stop' 时 native 的 stderr+2>&1 会变成 NativeCommandError 终止错误，
                # 这里临时降级为 Continue 并在 finally 恢复（同 Lead 在 Backup.psm1 里的 Invoke-LctRegExe 写法）。
                $prevEap = $ErrorActionPreference
                $rc = -1
                try {
                    $ErrorActionPreference = 'Continue'
                    $null = & reg.exe import $regFile[0] 2>&1
                    $rc = $LASTEXITCODE
                } catch {
                    $rc = -1
                } finally {
                    $ErrorActionPreference = $prevEap
                }
                if ($rc -eq 0) { $null = $warnings.Add('已用备份 .reg 回滚该键') }
                else { $null = $errors.Add("回滚导入失败(rc=$rc): $($regFile[0])") }
            }
        }
    } else {
        if (-not $before.exists) {
            $log = Write-LctQuiet -Verb $verb -Level change -Message "registry.delete 无变化 $($loc.normalized)::$Name"
            return New-LctResult -Verb $verb -Applied -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
        }
        $bk = $null
        try {
            $bk = New-LctBackup -Verb $verb -Args ([pscustomobject][ordered]@{ path = $loc.normalized; name = $Name }) -RegistryPaths @($loc.normalized)
            $backupId = [string]$bk.id
        } catch {
            $null = $errors.Add("创建备份失败，已取消删除: $($_.Exception.Message)")
            $log = Write-LctQuiet -Verb $verb -Level error -Message 'registry.delete 备份失败，未删除' -Data @{ path = $loc.normalized; name = $Name }
            return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
        }
        try {
            $removed = [bool](Remove-LctRegRawValue -Loc $loc -Name $before.name)
            if ($removed) {
                $chk = Get-LctRegRawValue -Loc $loc -Name $Name
                if ($chk.exists) { throw '删除后校验仍然存在' }
            }
        } catch {
            $werr = $_.Exception.Message
            $null = $errors.Add("删除失败: $werr")
            try {
                Set-LctRegRawValue -Loc $loc -Name $before.name -Value $before.value -Kind $before.kind
                $null = $warnings.Add("已用 before 值回滚 $($loc.normalized)::$($before.name)")
            } catch { $null = $errors.Add("回滚失败: $($_.Exception.Message)") }
        }
    }

    $data.removed = $removed
    $appliedFlag = ($Apply -and ($errors.Count -eq 0))
    $log = Write-LctQuiet -Verb $verb -Level change -Message "已应用 registry.delete $($loc.normalized)::$Name" `
        -Data @{ path = $loc.normalized; name = $Name; removed = $removed; backupId = $backupId }
    return New-LctResult -Verb $verb -Applied:$appliedFlag -Changes @($changes) -Warnings @($warnings) -Errors @($errors) `
        -BackupId $backupId -Data $data -Log $log
}

function Get-LctRegistrySnapshot {
    <#
    .SYNOPSIS 采集若干注册表键的全部值，返回普通快照对象（供备份 / 原子回滚 / 差异比对使用）。
    .DESCRIPTION 注意：本函数不是 verb，返回的是快照对象本身（不是 Result）：
                 @{ capturedAt; keys = @(@{ path; exists; values = @(@{ name; type; value }) }) ; errors }
                 路径只支持 HKCU: / HKLM:。
    #>
    param(
        [string[]]$Paths = @(),
        [string]$Path = '',
        [Alias('Args')][object]$ArgBag = $null,
        [switch]$Apply   # 读操作忽略
    )
    $keys = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList

    $all = New-Object System.Collections.ArrayList
    foreach ($p in @($Paths)) { if (-not [string]::IsNullOrWhiteSpace($p)) { $null = $all.Add([string]$p) } }
    if (-not [string]::IsNullOrWhiteSpace($Path)) { $null = $all.Add([string]$Path) }
    if ($null -ne $ArgBag) {
        foreach ($p in @(Get-LctArgFrom -Args $ArgBag -Key 'paths' -Default @())) {
            if (-not [string]::IsNullOrWhiteSpace($p)) { $null = $all.Add([string]$p) }
        }
        $p1 = [string](Get-LctArgFrom -Args $ArgBag -Key 'path' -Default '')
        if (-not [string]::IsNullOrWhiteSpace($p1)) { $null = $all.Add($p1) }
    }

    foreach ($p in @($all)) {
        try {
            $loc = ConvertTo-LctRegLocation -Path $p
            $k = $loc.hive.OpenSubKey($loc.subKey, $false)
            if ($null -eq $k) {
                $null = $keys.Add([pscustomobject][ordered]@{ path = $loc.normalized; exists = $false; values = @() })
                continue
            }
            $vals = New-Object System.Collections.ArrayList
            try {
                $hasDefault = $false
                $dv = $null
                try { $dv = $k.GetValue('', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) } catch { $dv = $null }
                if ($null -ne $dv) {
                    $hasDefault = $true
                    $dk = [Microsoft.Win32.RegistryValueKind]::Unknown
                    try { $dk = $k.GetValueKind('') } catch { }
                    $null = $vals.Add([pscustomobject][ordered]@{ name = ''; type = [string]$dk; value = $dv })
                }
                foreach ($n in @($k.GetValueNames())) {
                    $nk = [Microsoft.Win32.RegistryValueKind]::Unknown
                    try { $nk = $k.GetValueKind($n) } catch { }
                    $nv = $null
                    try { $nv = $k.GetValue($n, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) } catch { $nv = $null }
                    $null = $vals.Add([pscustomobject][ordered]@{ name = [string]$n; type = [string]$nk; value = $nv })
                }
            } finally { $k.Close() }
            $null = $keys.Add([pscustomobject][ordered]@{ path = $loc.normalized; exists = $true; values = @($vals) })
        } catch {
            $null = $errors.Add("快照失败 $p : $($_.Exception.Message)")
        }
    }

    return [pscustomobject][ordered]@{
        capturedAt = (Get-Date).ToString('s')
        keys       = @($keys)
        errors     = @($errors)
    }
}

#endregion

Export-ModuleMember -Function Get-LctRegistryValue, Set-LctRegistryValue, Remove-LctRegistryValue, Get-LctRegistrySnapshot
# ==================== END core\Registry.psm1 ====================

# ==================== core\Accounts.psm1 ====================
# =====================================================================
# LocalConfigTool - Accounts.psm1
# 职责：账户 / UAC / 自动登录 的读取、预览与（-Apply 后）写入
# 作者：task-1 (backend-accounts)
# 契约：docs\CONTRACT.md §3 Result / §4 公共函数 / §5 verb / §6 account.status 形状 / §7 铁律
# 导出：Get-LctAccountStatus / Set-LctAdminAccount / Set-LctUac / Set-LctAutologon / Restore-LctAccountState
# 铁律：
#   1) 写操作默认只预览（返回 changes 不落盘），只有 -Apply 才写；
#   2) 真实写入前必须先 New-LctBackup，并把 backupId 填进 Result；
#   3) 一次写多值的用 Invoke-LctRegBatch：任一失败按 before 逆序回滚，ok=false 且 errors 说明；
#   4) 自动登录口令只从 passwordFile 读，绝不接受命令行明文，绝不写入 日志 / 备份 meta / Result（备份只记 hasPassword）；
#   5) 只动：内置 Administrator 的 Enabled、UAC 四项、Winlogon 自动登录四项；不碰其它类别；
#   6) 禁止 Remove-Item；注册表键树删除只用 Remove-LctRegistryKeyTree。
# 说明：本模块自带一份「.NET 注册表原语」（Get/Set/Remove-LctRegRawValue 等），刻意不依赖
#       Registry.psm1 的私有函数，避免 import 顺序耦合与额外导出面。
# 兼容：Windows PowerShell 5.1；不使用 Set-StrictMode；不依赖第三方模块。
# =====================================================================

#region 依赖守卫（契约 §10.3 / §10.4）
# 规则：跨模块导入一律带 -Global；可用性以「模块是否装载成功」为准，**不用 Get-Command 探测**（§10.4 实测会误报）。
# 原因：模块作用域里不带 -Global 的 `Import-Module -Force` 会把已全局加载的同名模块「抢」进本模块作用域，
#       导致全局注册被撤掉（New-LctResult / Remove-LctRegistryKeyTree 等集体消失）。
$script:LctLoggingModule = Join-Path $PSScriptRoot 'Logging.psm1'
$script:LctBackupModule = Join-Path $PSScriptRoot 'Backup.psm1'
$script:LctLoaded = @{ Logging = $false; Backup = $false }
if (-not (Get-Module -Name Logging)) {
    Import-Module $script:LctLoggingModule -Force -Global -ErrorAction Stop
}
$script:LctLoaded.Logging = [bool](Get-Module -Name Logging)
if (-not (Get-Module -Name Backup)) {
    Import-Module $script:LctBackupModule -Force -Global -ErrorAction Stop
    # Backup 装载时可能重导 Logging：再确认一次全局可用（只补一次，不递归）
    if (-not (Get-Module -Name Logging)) {
        Import-Module $script:LctLoggingModule -Force -Global -ErrorAction Stop
    }
}
$script:LctLoaded.Backup = [bool](Get-Module -Name Backup)
#endregion

#region 常量（契约 §6 指定的两个键）
$script:LctUacPath = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
$script:LctWinlogonPath = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
$script:LctUacNames = @('EnableLUA', 'ConsentPromptBehaviorAdmin', 'PromptOnSecureDesktop', 'EnableInstallerDetection')
#endregion

#region 私有辅助：通用
function New-LctChangeEntry {
    param([string]$Kind = 'account', [string]$Target = '', [string]$Name = '', [string]$Before = '', [string]$After = '', [string]$Note = '')
    return [pscustomobject][ordered]@{ kind = $Kind; target = $Target; name = $Name; before = $Before; after = $After; note = $Note }
}

function Write-LctQuiet {
    param([string]$Verb = 'engine', [string]$Level = 'info', [string]$Message = '', $Data = $null)
    try { return [string](Write-LctLog -Verb $Verb -Level $Level -Message $Message -Data $Data) } catch { return '' }
}

function Get-LctArgFrom {
    param([Alias('Args')][object]$ArgBag = $null, [string]$Key, $Default = $null)
    if ($null -eq $ArgBag) { return $Default }
    if ($ArgBag -is [System.Collections.IDictionary]) {
        foreach ($k in @($ArgBag.Keys)) { if ([string]$k -ieq $Key) { return $ArgBag[$k] } }
        return $Default
    }
    try { foreach ($p in @($ArgBag.PSObject.Properties)) { if ([string]$p.Name -ieq $Key) { return $p.Value } } } catch { }
    return $Default
}

function ConvertTo-LctBool {
    param($Value, [bool]$Default = $false)
    if ($null -eq $Value) { return $Default }
    if ($Value -is [bool]) { return [bool]$Value }
    if ($Value -is [ValueType] -and ($Value -isnot [bool]) -and ($Value -isnot [datetime])) {
        try { return ([double]$Value -ne 0) } catch { return $Default }
    }
    $s = ([string]$Value).Trim().ToLowerInvariant()
    if (@('1', 'true', 'yes', 'on', 'y', '是', '开', '启用') -contains $s) { return $true }
    if (@('0', 'false', 'no', 'off', 'n', '否', '关', '禁用', '') -contains $s) { return $false }
    return $Default
}

function ConvertTo-LctInt64 {
    param($Value)
    if ($Value -is [ValueType] -and ($Value -isnot [bool])) { return [int64]$Value }
    $s = ([string]$Value).Trim()
    if ($s -match '^[+-]?0[xX]') { return [Convert]::ToInt64($s, 16) }
    return [int64]$s
}

function Get-LctToolIsElevated {
    try { return [bool](Test-LctElevated) } catch { return $false }
}
#endregion

#region 私有辅助：.NET 注册表原语（只支持 HKCU: / HKLM:）
function ConvertTo-LctRegLocation {
    param([string]$Path)
    $m = [regex]::Match([string]$Path, '^\s*(HKCU|HKEY_CURRENT_USER|HKLM|HKEY_LOCAL_MACHINE)\s*[\\:]\s*(.*)$')
    if (-not $m.Success) { throw "不支持的注册表路径（只支持 HKCU:/HKLM:）: $Path" }
    $h = $m.Groups[1].Value.ToUpperInvariant()
    $sub = $m.Groups[2].Value -replace '/', '\'
    $sub = $sub -replace '^\\+', ''
    $sub = $sub -replace '\\+$', ''
    if ([string]::IsNullOrEmpty($sub)) { throw "拒绝操作配置单元根: $Path" }
    if ($h -eq 'HKCU' -or $h -eq 'HKEY_CURRENT_USER') {
        $hive = [Microsoft.Win32.Registry]::CurrentUser; $hn = 'HKCU'
    } else {
        $hive = [Microsoft.Win32.Registry]::LocalMachine; $hn = 'HKLM'
    }
    return [pscustomobject][ordered]@{ hive = $hive; hiveName = $hn; subKey = $sub; normalized = ($hn + ':\' + $sub) }
}

function New-LctRegMissing {
    param([string]$Name = '')
    return [pscustomobject][ordered]@{
        exists = $false; name = $Name; type = ''; value = $null; kind = [Microsoft.Win32.RegistryValueKind]::Unknown
    }
}

function Test-LctRegKeyExists {
    param($Loc)
    $k = $null
    try { $k = $Loc.hive.OpenSubKey($Loc.subKey, $false) } catch { $k = $null }
    if ($null -eq $k) { return $false }
    $k.Close()
    return $true
}

function Get-LctRegRawValue {
    param($Loc, [string]$Name = '')
    $k = $null
    try { $k = $Loc.hive.OpenSubKey($Loc.subKey, $false) } catch { $k = $null }
    if ($null -eq $k) { return (New-LctRegMissing -Name $Name) }
    try {
        $shown = $Name
        $exists = $false
        if ([string]::IsNullOrEmpty($Name)) {
            $v0 = $null
            try { $v0 = $k.GetValue('', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) } catch { $v0 = $null }
            if ($null -ne $v0) { $exists = $true }
        } else {
            foreach ($n in @($k.GetValueNames())) { if ([string]$n -ieq $Name) { $exists = $true; $shown = [string]$n; break } }
        }
        if (-not $exists) { return (New-LctRegMissing -Name $shown) }
        $kind = [Microsoft.Win32.RegistryValueKind]::Unknown
        try { $kind = $k.GetValueKind($shown) } catch { }
        $val = $k.GetValue($shown, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        return [pscustomobject][ordered]@{ exists = $true; name = $shown; kind = $kind; type = [string]$kind; value = $val }
    } finally {
        if ($null -ne $k) { $k.Close() }
    }
}

function Set-LctRegRawValue {
    param($Loc, [string]$Name, $Value, [Microsoft.Win32.RegistryValueKind]$Kind)
    $k = $null
    try { $k = $Loc.hive.CreateSubKey($Loc.subKey) } catch { throw "无法创建/打开注册表键 $($Loc.normalized)：$($_.Exception.Message)" }
    if ($null -eq $k) { throw "无法创建/打开注册表键 $($Loc.normalized)" }
    try { $k.SetValue($Name, $Value, $Kind) } finally { $k.Close() }
}

function Remove-LctRegRawValue {
    param($Loc, [string]$Name = '')
    $k = $null
    try { $k = $Loc.hive.OpenSubKey($Loc.subKey, $true) } catch { $k = $null }
    if ($null -eq $k) { return $false }
    try { $k.DeleteValue($Name, $false); return $true } finally { $k.Close() }
}

function ConvertTo-LctRegDisplay {
    param($Value, [string]$TypeLabel = '')
    if ($null -eq $Value) { return '' }
    if ($Value -is [byte[]]) { return (($Value | ForEach-Object { $_.ToString('x2') }) -join ' ') }
    if ($Value -is [array]) { return (@($Value | ForEach-Object { [string]$_ }) -join ';') }
    return [string]$Value
}

function Compare-LctRegValue {
    param($A, $B)
    if ($null -eq $A -and $null -eq $B) { return $true }
    if ($null -eq $A -or $null -eq $B) { return $false }
    if ($A -is [byte[]] -and $B -is [byte[]]) {
        if ($A.Length -ne $B.Length) { return $false }
        for ($i = 0; $i -lt $A.Length; $i++) { if ($A[$i] -ne $B[$i]) { return $false } }
        return $true
    }
    if ($A -is [array] -or $B -is [array]) {
        $aa = @($A); $bb = @($B)
        if ($aa.Count -ne $bb.Count) { return $false }
        for ($i = 0; $i -lt $aa.Count; $i++) { if ([string]$aa[$i] -cne [string]$bb[$i]) { return $false } }
        return $true
    }
    return ($A -eq $B)
}

function Undo-LctRegBatch {
    # 逆序用 before 回滚已写入的项；返回失败说明数组
    param($Loc, $DoneItems)
    $errs = New-Object System.Collections.ArrayList
    for ($i = $DoneItems.Count - 1; $i -ge 0; $i--) {
        $it = $DoneItems[$i]
        try {
            $bf = $it.before
            if ($null -ne $bf -and $bf.exists) {
                Set-LctRegRawValue -Loc $Loc -Name $bf.name -Value $bf.value -Kind $bf.kind
            } elseif ($it.op -eq 'set') {
                $null = Remove-LctRegRawValue -Loc $Loc -Name $it.name
            }
        } catch {
            $null = $errs.Add("回滚 $($it.name) 失败: $($_.Exception.Message)")
        }
    }
    return @($errs)
}

function Invoke-LctRegBatch {
    # 原子写入一批注册表项。Items 每项：@{ op='set'|'remove'; name; kind; value; before=<Get-LctRegRawValue 结果> }
    # 返回 @{ ok; error; rollbackErrors; applied }
    param([string]$Path, $Items)
    $res = @{ ok = $true; error = ''; rollbackErrors = @(); applied = $false }
    $loc = ConvertTo-LctRegLocation -Path $Path
    $list = @($Items)
    if ($list.Count -eq 0) { return $res }
    $done = New-Object System.Collections.ArrayList

    foreach ($it in $list) {
        try {
            if ($it.op -eq 'remove') { $null = Remove-LctRegRawValue -Loc $loc -Name $it.name }
            else { Set-LctRegRawValue -Loc $loc -Name $it.name -Value $it.value -Kind $it.kind }
            $null = $done.Add($it)
        } catch {
            $res.ok = $false
            $res.error = "写入 $($it.name) 失败: $($_.Exception.Message)"
            $res.rollbackErrors = @(Undo-LctRegBatch -Loc $loc -DoneItems $done)
            return $res
        }
    }

    # 写入后复核（防止「以为写了其实没写」）
    foreach ($it in $list) {
        $cur = Get-LctRegRawValue -Loc $loc -Name $it.name
        if ($it.op -eq 'remove') {
            if ($cur.exists) { $res.ok = $false; $res.error = "删除后校验仍存在: $($it.name)"; break }
        } else {
            if (-not ($cur.exists -and $cur.kind -eq $it.kind -and (Compare-LctRegValue -A $cur.value -B $it.value))) {
                $res.ok = $false; $res.error = "写入后校验不一致: $($it.name)"; break
            }
        }
    }
    if (-not $res.ok) {
        $res.rollbackErrors = @(Undo-LctRegBatch -Loc $loc -DoneItems $done)
        return $res
    }
    $res.applied = $true
    return $res
}

function New-LctSetPlan {
    param($Loc, [string]$Name, $Value, [Microsoft.Win32.RegistryValueKind]$Kind, [switch]$Mask)
    $before = Get-LctRegRawValue -Loc $Loc -Name $Name
    $bt = '(不存在)'
    if ($before.exists) { $bt = ConvertTo-LctRegDisplay -Value $before.value -TypeLabel $before.type }
    $at = ConvertTo-LctRegDisplay -Value $Value -TypeLabel ([string]$Kind)
    $note = ''
    if ($before.exists -and $before.kind -eq $Kind -and (Compare-LctRegValue -A $before.value -B $Value)) { $note = '无变化（值已一致）' }
    if ($Mask) {
        if ($before.exists) { $bt = '(已存在，内容隐藏)' } else { $bt = '(不存在)' }
        if (([string]$Value).Length -gt 0) { $at = '(已设置，内容隐藏)' } else { $at = '(空值)' }
        $note = ''
    }
    return [pscustomobject][ordered]@{
        name = $Name; op = 'set'; kind = $Kind; value = $Value; before = $before
        beforeText = $bt; afterText = $at; note = $note
    }
}

function New-LctRemovePlan {
    param($Loc, [string]$Name, [switch]$Mask)
    $before = Get-LctRegRawValue -Loc $Loc -Name $Name
    $bt = '(不存在)'
    if ($before.exists) { $bt = ConvertTo-LctRegDisplay -Value $before.value -TypeLabel $before.type }
    $note = ''
    if (-not $before.exists) { $note = '无变化（值本不存在）' }
    if ($Mask -and $before.exists) { $bt = '(已存在，内容隐藏)' }
    return [pscustomobject][ordered]@{
        name = $Name; op = 'remove'; kind = $null; value = $null; before = $before
        beforeText = $bt; afterText = '(已删除)'; note = $note
    }
}

function ConvertTo-LctPlanChanges {
    param($Plans, [string]$Path, [string]$Kind = 'registry')
    $out = New-Object System.Collections.ArrayList
    foreach ($p in @($Plans)) {
        $null = $out.Add((New-LctChangeEntry -Kind $Kind -Target $Path -Name $p.name -Before $p.beforeText -After $p.afterText -Note $p.note))
    }
    return @($out)
}

function ConvertTo-LctBatchItems {
    param($Plans)
    $out = New-Object System.Collections.ArrayList
    foreach ($p in @($Plans)) {
        $null = $out.Add(@{ op = $p.op; name = $p.name; kind = $p.kind; value = $p.value; before = $p.before })
    }
    return @($out)
}
#endregion

#region 私有辅助：账户
function Get-LctAdminGroupMemberNames {
    # 返回 'DOMAIN\name' 形式；首选 Win10 自带 Get-LocalGroupMember，回退 ADSI
    $out = New-Object System.Collections.ArrayList
    if ([string]::IsNullOrWhiteSpace($env:COMPUTERNAME)) { return @() }
    try {
        foreach ($m in @(Get-LocalGroupMember -Group 'Administrators' -ErrorAction Stop)) {
            $n = [string]$m.Name
            if (-not [string]::IsNullOrWhiteSpace($n)) {
                if ($n -notlike '*\*') { $n = $env:COMPUTERNAME + '\' + $n }
                if (-not (@($out) -icontains $n)) { $null = $out.Add($n) }
            }
        }
        if ($out.Count -gt 0) { return @($out) }
    } catch { }
    try {
        $g = [ADSI]("WinNT://" + $env:COMPUTERNAME + "/Administrators,group")
        foreach ($m in @($g.Invoke('Members'))) {
            $n = [string]$m.GetType().InvokeMember('Name', 'GetProperty', $null, $m, $null)
            if (-not [string]::IsNullOrWhiteSpace($n)) {
                if ($n -notlike '*\*') { $n = $env:COMPUTERNAME + '\' + $n }
                if (-not (@($out) -icontains $n)) { $null = $out.Add($n) }
            }
        }
    } catch { }
    return @($out)
}

function Get-LctLocalAccountInfos {
    param([string[]]$AdminNames = @())
    $out = New-Object System.Collections.ArrayList
    try {
        foreach ($u in @(Get-LocalUser -ErrorAction Stop)) {
            $n = [string]$u.Name
            $null = $out.Add([pscustomobject][ordered]@{
                name = $n; enabled = [bool]$u.Enabled; isAdmin = (@($AdminNames) -icontains $n); description = [string]$u.Description
            })
        }
        if ($out.Count -gt 0) { return @($out | Sort-Object name) }
    } catch { }
    try {
        $dir = [ADSI]("WinNT://" + $env:COMPUTERNAME)
        foreach ($child in @($dir.Children)) {
            if ([string]$child.SchemaClassName -ne 'User') { continue }
            $n = ''; $dis = 1; $desc = ''
            try { $n = [string]$child.Properties['Name'].Value } catch { }
            try { $dis = [int]$child.Properties['Disabled'].Value } catch { }
            try { $desc = [string]$child.Properties['Description'].Value } catch { }
            $null = $out.Add([pscustomobject][ordered]@{
                name = $n; enabled = ($dis -eq 0); isAdmin = (@($AdminNames) -icontains $n); description = $desc
            })
        }
    } catch { }
    return @($out | Sort-Object name)
}

function Get-LctUacSnapshot {
    param($Warnings = $null)
    $path = $script:LctUacPath
    $loc = ConvertTo-LctRegLocation -Path $path
    $vals = @{}
    foreach ($n in @($script:LctUacNames)) {
        $r = Get-LctRegRawValue -Loc $loc -Name $n
        if ($r.exists) {
            $i = $null
            try { $i = [int](ConvertTo-LctInt64 -Value $r.value) } catch { $i = $null }
            $vals[$n] = $i
        } else {
            $vals[$n] = $null
            if ($null -ne $Warnings) { $null = $Warnings.Add("UAC 值缺失（按 null 返回）: $path::$n") }
        }
    }
    return [pscustomobject][ordered]@{
        enableLUA = $vals['EnableLUA']
        consentPromptBehaviorAdmin = $vals['ConsentPromptBehaviorAdmin']
        promptOnSecureDesktop = $vals['PromptOnSecureDesktop']
        enableInstallerDetection = $vals['EnableInstallerDetection']
        path = $path
    }
}

function Get-LctAutologonSnapshot {
    param($Warnings = $null)
    $path = $script:LctWinlogonPath
    $loc = ConvertTo-LctRegLocation -Path $path
    $flag = Get-LctRegRawValue -Loc $loc -Name 'AutoAdminLogon'
    $userV = Get-LctRegRawValue -Loc $loc -Name 'DefaultUserName'
    # 口令值只用于判断「是否已设置」，绝不离开本函数作用域（契约 §7.3）
    $pwV = Get-LctRegRawValue -Loc $loc -Name 'DefaultPassword'
    $enabled = $false
    if ($flag.exists) { $enabled = ConvertTo-LctBool -Value $flag.value -Default $false }
    $user = ''
    if ($userV.exists -and $null -ne $userV.value) { $user = [string]$userV.value }
    $hasPassword = ($pwV.exists -and $null -ne $pwV.value -and ([string]$pwV.value).Length -gt 0)
    return [pscustomobject][ordered]@{ enabled = $enabled; user = $user; hasPassword = $hasPassword; path = $path }
}

function Get-LctAccountRawData {
    # account.status 的 data（契约 §6）
    param($Warnings = $null)
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $full = [string]$id.Name
    $uname = $full
    $domain = [string]$env:USERDOMAIN
    if ($full -like '*\*') {
        $ix = $full.IndexOf('\')
        $domain = $full.Substring(0, $ix)
        $uname = $full.Substring($ix + 1)
    }
    $isAdminToken = Get-LctToolIsElevated
    $inAdminGroup = $false
    try {
        foreach ($g in @($id.Groups)) {
            $val = ''
            try { $val = [string]$g.Value } catch { $val = '' }
            if ($val -eq 'S-1-5-32-544') { $inAdminGroup = $true; break }
        }
    } catch { }
    if (-not $inAdminGroup) {
        try { $inAdminGroup = ([Security.Principal.WindowsPrincipal]::new($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) } catch { }
    }
    $user = [pscustomobject][ordered]@{ name = $uname; domain = $domain; isAdminToken = $isAdminToken; inAdminGroup = $inAdminGroup }
    $admins = @(Get-LctAdminGroupMemberNames)
    if ($admins.Count -eq 0 -and $null -ne $Warnings) { $null = $Warnings.Add('无法枚举 Administrators 组成员（Get-LocalGroupMember 与 ADSI 都失败）。') }
    $users = @(Get-LctLocalAccountInfos -AdminNames $admins)
    $groups = [pscustomobject][ordered]@{ Administrators = @($admins) }
    $uac = Get-LctUacSnapshot -Warnings $Warnings
    $auto = Get-LctAutologonSnapshot -Warnings $Warnings
    return [pscustomobject][ordered]@{ user = $user; users = $users; groups = $groups; uac = $uac; autologon = $auto }
}

function Get-LctLocalAccountEnabled {
    param([string]$Name = 'Administrator')
    try {
        $u = Get-LocalUser -Name $Name -ErrorAction Stop
        return [pscustomobject][ordered]@{ exists = $true; enabled = [bool]$u.Enabled; source = 'Get-LocalUser' }
    } catch { }
    try {
        $u = [ADSI]("WinNT://" + $env:COMPUTERNAME + "/" + $Name + ",user")
        $d = [int]$u.Properties['Disabled'].Value
        return [pscustomobject][ordered]@{ exists = $true; enabled = ($d -eq 0); source = 'ADSI' }
    } catch {
        return [pscustomobject][ordered]@{ exists = $false; enabled = $false; source = 'missing' }
    }
}

function Set-LctLocalAccountEnabled {
    param([string]$Name = 'Administrator', [bool]$Enabled = $true)
    $firstErr = ''
    try {
        $u = Get-LocalUser -Name $Name -ErrorAction Stop
        Set-LocalUser -Name $Name -Enabled $Enabled -ErrorAction Stop
        return
    } catch {
        $firstErr = $_.Exception.Message
    }
    try {
        $u = [ADSI]("WinNT://" + $env:COMPUTERNAME + "/" + $Name + ",user")
        $u.PSBase.InvokeSet('Disabled', [bool](-not $Enabled))
        $u.SetInfo()
        return
    } catch {
        throw "无法修改账户 $Name 的启用状态：$firstErr / $($_.Exception.Message)"
    }
}
#endregion

#region 导出函数

function Get-LctAccountStatus {
    <#
    .SYNOPSIS account.status：只读快照（user / users / groups / uac / autologon）。
    #>
    param([Alias('Args')][object]$ArgBag = $null, [switch]$Apply)
    $verb = 'account.status'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $data = $null
    try {
        $data = Get-LctAccountRawData -Warnings $warnings
    } catch {
        $null = $errors.Add("读取账户状态失败: $($_.Exception.Message)")
    }
    $log = Write-LctQuiet -Verb $verb -Level info -Message '读取账户状态'
    return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
}

function Set-LctAdminAccount {
    <#
    .SYNOPSIS account.admin：启用/禁用内置 Administrator（默认预览，-Apply 才写）。
    #>
    param([object]$Enable = $null, [Alias('Args')][object]$ArgBag = $null, [switch]$Apply)
    $verb = 'account.admin'
    $changes = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $backupId = ''
    $data = $null
    $targetName = 'Administrator'

    if ($null -ne $ArgBag) {
        if ($null -eq $Enable) { $Enable = Get-LctArgFrom -Args $ArgBag -Key 'enable' }
        if (-not $Apply) { $Apply = (ConvertTo-LctBool -Value (Get-LctArgFrom -Args $ArgBag -Key 'apply') -Default $false) }
    }
    if ($null -eq $Enable) {
        $null = $errors.Add('缺少 enable 参数：account.admin 需要 enable(true|false)')
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'account.admin 缺少 enable 参数'
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
    }
    $target = ConvertTo-LctBool -Value $Enable
    $cur = Get-LctLocalAccountEnabled -Name $targetName
    if (-not $cur.exists) {
        $null = $errors.Add("本机不存在内置账户 $targetName（无法用 Set-LocalUser / ADSI 定位）")
        $log = Write-LctQuiet -Verb $verb -Level error -Message "account.admin 找不到 $targetName"
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
    }
    $before = [bool]$cur.enabled
    $note = ''
    if ($before -eq $target) { $note = '无变化（账户已是该状态）' }
    $null = $changes.Add((New-LctChangeEntry -Kind 'account' -Target $targetName -Name 'Enabled' -Before ([string]$before) -After ([string]$target) -Note $note))
    $data = [pscustomobject][ordered]@{ name = $targetName; enabledBefore = $before; enabledAfter = $target }

    if ($target -and -not $before) {
        $null = $warnings.Add('启用内置 Administrator 会多出一个高权限账户；请立即用 net user Administrator <强口令> 或「本地用户和组」设置口令。')
    }
    if ($target -and -not (Get-LctToolIsElevated)) {
        $null = $warnings.Add('当前进程未以管理员身份运行：修改账户启用状态会因权限不足失败。')
    }

    if (-not $Apply) {
        $log = Write-LctQuiet -Verb $verb -Level change -Message "预览 account.admin enable=$target" -Data @{ name = $targetName; before = $before; after = $target }
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
    }

    $bk = $null
    try {
        $bk = New-LctBackup -Verb $verb -Args ([pscustomobject][ordered]@{ name = $targetName; enable = $target }) -AccountSnapshot (Get-LctAccountRawData -Warnings $warnings)
        $backupId = [string]$bk.id
    } catch {
        $null = $errors.Add("创建备份失败，已取消写入: $($_.Exception.Message)")
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'account.admin 备份失败，未写入'
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
    }

    $done = $false
    try {
        Set-LctLocalAccountEnabled -Name $targetName -Enabled $target
        $chk = Get-LctLocalAccountEnabled -Name $targetName
        if (-not ($chk.exists -and ([bool]$chk.enabled -eq $target))) { throw "写入后校验不一致（期望 Enabled=$target）" }
        $done = $true
    } catch {
        $null = $errors.Add("写入失败: $($_.Exception.Message)")
        try {
            Set-LctLocalAccountEnabled -Name $targetName -Enabled $before
            $null = $warnings.Add("已用 before 值回滚 $targetName Enabled=$before")
        } catch {
            $null = $errors.Add("回滚失败: $($_.Exception.Message)")
        }
    }

    $appliedFlag = ($Apply -and ($errors.Count -eq 0))
    $log = Write-LctQuiet -Verb $verb -Level change -Message "已应用 account.admin enable=$target" -Data @{ name = $targetName; before = $before; after = $target; backupId = $backupId; done = $done }
    return New-LctResult -Verb $verb -Applied:$appliedFlag -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -BackupId $backupId -Data $data -Log $log
}

function Set-LctUac {
    <#
    .SYNOPSIS account.uac：开关 UAC 四项（默认预览，-Apply 才写）；需重启生效。
    .DESCRIPTION enable=true → EnableLUA=1 / ConsentPromptBehaviorAdmin=5 / PromptOnSecureDesktop=1 / EnableInstallerDetection=1
                 enable=false → 四项全 0；可用可选参数逐项覆盖。
    #>
    param(
        [object]$Enable = $null,
        [object]$ConsentPromptBehaviorAdmin = $null,
        [object]$PromptOnSecureDesktop = $null,
        [object]$EnableInstallerDetection = $null,
        [Alias('Args')][object]$ArgBag = $null,
        [switch]$Apply
    )
    $verb = 'account.uac'
    $changes = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $backupId = ''
    $data = $null

    if ($null -ne $ArgBag) {
        if ($null -eq $Enable) { $Enable = Get-LctArgFrom -Args $ArgBag -Key 'enable' }
        if ($null -eq $ConsentPromptBehaviorAdmin) { $ConsentPromptBehaviorAdmin = Get-LctArgFrom -Args $ArgBag -Key 'consentPromptBehaviorAdmin' }
        if ($null -eq $PromptOnSecureDesktop) { $PromptOnSecureDesktop = Get-LctArgFrom -Args $ArgBag -Key 'promptOnSecureDesktop' }
        if ($null -eq $EnableInstallerDetection) { $EnableInstallerDetection = Get-LctArgFrom -Args $ArgBag -Key 'enableInstallerDetection' }
        if (-not $Apply) { $Apply = (ConvertTo-LctBool -Value (Get-LctArgFrom -Args $ArgBag -Key 'apply') -Default $false) }
    }
    if ($null -eq $Enable) {
        $null = $errors.Add('缺少 enable 参数：account.uac 需要 enable(true|false)')
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'account.uac 缺少 enable 参数'
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
    }
    $on = ConvertTo-LctBool -Value $Enable
    $tEnableLUA = 0; $tConsent = 0; $tSecure = 0; $tInstaller = 0
    if ($on) { $tEnableLUA = 1; $tConsent = 5; $tSecure = 1; $tInstaller = 1 }
    if ($null -ne $ConsentPromptBehaviorAdmin) { try { $tConsent = [int](ConvertTo-LctInt64 -Value $ConsentPromptBehaviorAdmin) } catch { $null = $errors.Add("ConsentPromptBehaviorAdmin 非法: $ConsentPromptBehaviorAdmin") } }
    if ($null -ne $PromptOnSecureDesktop) { try { $tSecure = [int](ConvertTo-LctInt64 -Value $PromptOnSecureDesktop) } catch { $null = $errors.Add("PromptOnSecureDesktop 非法: $PromptOnSecureDesktop") } }
    if ($null -ne $EnableInstallerDetection) { try { $tInstaller = [int](ConvertTo-LctInt64 -Value $EnableInstallerDetection) } catch { $null = $errors.Add("EnableInstallerDetection 非法: $EnableInstallerDetection") } }

    $path = $script:LctUacPath
    $loc = $null
    try { $loc = ConvertTo-LctRegLocation -Path $path } catch { $null = $errors.Add($_.Exception.Message) }
    if ($null -eq $loc) {
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'account.uac 路径非法'
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
    }

    $plans = New-Object System.Collections.ArrayList
    $null = $plans.Add((New-LctSetPlan -Loc $loc -Name 'EnableLUA' -Value $tEnableLUA -Kind ([Microsoft.Win32.RegistryValueKind]::DWord)))
    $null = $plans.Add((New-LctSetPlan -Loc $loc -Name 'ConsentPromptBehaviorAdmin' -Value $tConsent -Kind ([Microsoft.Win32.RegistryValueKind]::DWord)))
    $null = $plans.Add((New-LctSetPlan -Loc $loc -Name 'PromptOnSecureDesktop' -Value $tSecure -Kind ([Microsoft.Win32.RegistryValueKind]::DWord)))
    $null = $plans.Add((New-LctSetPlan -Loc $loc -Name 'EnableInstallerDetection' -Value $tInstaller -Kind ([Microsoft.Win32.RegistryValueKind]::DWord)))
    foreach ($c in @(ConvertTo-LctPlanChanges -Plans $plans -Path $path)) { $null = $changes.Add($c) }

    $data = [pscustomobject][ordered]@{
        values = [pscustomobject][ordered]@{
            enableLUA = $tEnableLUA; consentPromptBehaviorAdmin = $tConsent; promptOnSecureDesktop = $tSecure; enableInstallerDetection = $tInstaller
        }
    }
    $null = $warnings.Add('UAC 注册表值修改后需要重启（或注销）才会完全生效。')
    if (-not $on) { $null = $warnings.Add('禁用 UAC 会显著降低系统防护（提权不再弹窗确认），部分依赖 UAC 的应用/商店组件可能异常。') }
    if (-not (Get-LctToolIsElevated)) { $null = $warnings.Add('当前进程未以管理员身份运行：写入 HKLM 会因权限不足失败。') }

    if (-not $Apply) {
        $log = Write-LctQuiet -Verb $verb -Level change -Message "预览 account.uac enable=$on"
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
    }
    if ($errors.Count -gt 0) {
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'account.uac 参数非法，未写入'
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
    }

    $bk = $null
    try {
        $bk = New-LctBackup -Verb $verb -Args ([pscustomobject][ordered]@{ enable = $on }) -RegistryPaths @($path) -AccountSnapshot (Get-LctAccountRawData -Warnings $warnings)
        $backupId = [string]$bk.id
    } catch {
        $null = $errors.Add("创建备份失败，已取消写入: $($_.Exception.Message)")
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'account.uac 备份失败，未写入'
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
    }

    $b = Invoke-LctRegBatch -Path $path -Items (ConvertTo-LctBatchItems -Plans $plans)
    if (-not $b.ok) {
        $null = $errors.Add("写入失败: $($b.error)")
        foreach ($e in @($b.rollbackErrors)) { $null = $errors.Add($e) }
        if (@($b.rollbackErrors).Count -eq 0) { $null = $warnings.Add('已用 before 值回滚本次全部改动。') }
    }

    $appliedFlag = ($Apply -and ($errors.Count -eq 0))
    $log = Write-LctQuiet -Verb $verb -Level change -Message "已应用 account.uac enable=$on" -Data @{ enable = $on; backupId = $backupId }
    return New-LctResult -Verb $verb -Applied:$appliedFlag -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -BackupId $backupId -Data $data -Log $log
}

function Set-LctAutologon {
    <#
    .SYNOPSIS account.autologon：开/关自动登录（默认预览，-Apply 才写）。
    .DESCRIPTION 口令只从 -PasswordFile 读；绝不接受命令行明文，绝不写入 日志/备份 meta/Result。
                 备份 meta 只记 hasPassword；Result 只返回 {enabled,user,hasPassword}。
    #>
    param(
        [object]$Enable = $null,
        [string]$User = '',
        [string]$PasswordFile = '',
        [string]$Domain = '',
        [Alias('Args')][object]$ArgBag = $null,
        [switch]$Apply
    )
    $verb = 'account.autologon'
    $changes = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $backupId = ''
    $data = $null
    $path = $script:LctWinlogonPath

    if ($null -ne $ArgBag) {
        if ($null -eq $Enable) { $Enable = Get-LctArgFrom -Args $ArgBag -Key 'enable' }
        if ([string]::IsNullOrEmpty($User)) { $User = [string](Get-LctArgFrom -Args $ArgBag -Key 'user' -Default '') }
        if ([string]::IsNullOrEmpty($PasswordFile)) { $PasswordFile = [string](Get-LctArgFrom -Args $ArgBag -Key 'passwordFile' -Default '') }
        if ([string]::IsNullOrEmpty($Domain)) { $Domain = [string](Get-LctArgFrom -Args $ArgBag -Key 'domain' -Default '') }
        if (-not $Apply) { $Apply = (ConvertTo-LctBool -Value (Get-LctArgFrom -Args $ArgBag -Key 'apply') -Default $false) }
    }
    if ($null -eq $Enable) {
        $null = $errors.Add('缺少 enable 参数：account.autologon 需要 enable(true|false)')
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'account.autologon 缺少 enable 参数'
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
    }
    $on = ConvertTo-LctBool -Value $Enable
    $loc = $null
    try { $loc = ConvertTo-LctRegLocation -Path $path } catch { $null = $errors.Add($_.Exception.Message) }
    if ($null -eq $loc) {
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'account.autologon 路径非法'
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
    }

    $uName = ''
    $dName = ''
    $pw = ''
    $hasPw = $false

    if ($on) {
        if ([string]::IsNullOrWhiteSpace($User)) { $null = $errors.Add('启用自动登录必须提供 user（账号名）。') }
        if ([string]::IsNullOrWhiteSpace($PasswordFile)) {
            $null = $errors.Add('启用自动登录必须提供 passwordFile：口令只从文件读取，不接受命令行明文（也可给一个空文件表示空口令）。')
        } elseif ($errors.Count -eq 0) {
            $pf = [string]$PasswordFile
            if (-not (Test-Path -LiteralPath $pf)) {
                $null = $errors.Add("口令文件不存在: $pf")
            } else {
                try {
                    $pw = [string](Get-Content -LiteralPath $pf -Raw -ErrorAction Stop)
                } catch {
                    $null = $errors.Add("读口令文件失败: $($_.Exception.Message)")
                }
                if ($errors.Count -eq 0) {
                    # 只去掉文件尾部的 CR/LF，其它字符（含空格）原样保留
                    $pw = $pw.TrimEnd([char[]]@([char]13, [char]10))
                    $hasPw = ($pw.Length -gt 0)
                    if (-not $hasPw) { $null = $warnings.Add('口令文件是空的：将写入空白口令，自动登录等同「无口令登入」，风险极高。') }
                }
            }
        }
        if ($errors.Count -eq 0) {
            $uName = $User.Trim()
            $dName = $Domain
            if ($uName -like '*\*') {
                $ix = $uName.IndexOf('\')
                if ([string]::IsNullOrEmpty($dName)) { $dName = $uName.Substring(0, $ix) }
                $uName = $uName.Substring($ix + 1)
            }
            if ([string]::IsNullOrWhiteSpace($dName)) { $dName = [string]$env:COMPUTERNAME }
        }
    }

    if ($errors.Count -gt 0) {
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'account.autologon 参数非法，未写入'
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
    }

    $plans = New-Object System.Collections.ArrayList
    if ($on) {
        $plans.Add((New-LctSetPlan -Loc $loc -Name 'AutoAdminLogon' -Value '1' -Kind ([Microsoft.Win32.RegistryValueKind]::String))) | Out-Null
        $plans.Add((New-LctSetPlan -Loc $loc -Name 'DefaultUserName' -Value $uName -Kind ([Microsoft.Win32.RegistryValueKind]::String))) | Out-Null
        $plans.Add((New-LctSetPlan -Loc $loc -Name 'DefaultDomainName' -Value $dName -Kind ([Microsoft.Win32.RegistryValueKind]::String))) | Out-Null
        # 口令项：before/after 一律遮罩，绝不把口令写进 Result
        $plans.Add((New-LctSetPlan -Loc $loc -Name 'DefaultPassword' -Value $pw -Kind ([Microsoft.Win32.RegistryValueKind]::String) -Mask)) | Out-Null
    } else {
        if (-not [string]::IsNullOrWhiteSpace($User) -or -not [string]::IsNullOrWhiteSpace($PasswordFile)) {
            $null = $warnings.Add('禁用自动登录时忽略 user / passwordFile 参数。')
        }
        $plans.Add((New-LctSetPlan -Loc $loc -Name 'AutoAdminLogon' -Value '0' -Kind ([Microsoft.Win32.RegistryValueKind]::String))) | Out-Null
        $plans.Add((New-LctRemovePlan -Loc $loc -Name 'DefaultPassword' -Mask)) | Out-Null
        $plans.Add((New-LctSetPlan -Loc $loc -Name 'DefaultUserName' -Value '' -Kind ([Microsoft.Win32.RegistryValueKind]::String))) | Out-Null
        $plans.Add((New-LctSetPlan -Loc $loc -Name 'DefaultDomainName' -Value '' -Kind ([Microsoft.Win32.RegistryValueKind]::String))) | Out-Null
    }
    foreach ($c in @(ConvertTo-LctPlanChanges -Plans $plans -Path $path)) { $null = $changes.Add($c) }

    $data = [pscustomobject][ordered]@{ enabled = $on; user = $uName; hasPassword = $hasPw }

    # 契约 §7.3 必须说明的风险
    $null = $warnings.Add('AutoAdminLogon 会把口令以明文写入 HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\DefaultPassword；任何本地管理员或离线挂载系统盘都能读到。更安全的替代是 Sysinternals Autologon（把口令存进 LSA secret，注册表不留明文）。')
    if ($on) { $null = $warnings.Add('本次备份会导出 Winlogon 键，备份 .reg 里可能含「旧」口令明文（与原注册表同等级暴露），请保护 var\backups 目录。') }
    if (-not (Get-LctToolIsElevated)) { $null = $warnings.Add('当前进程未以管理员身份运行：写入 HKLM 会因权限不足失败。') }

    if (-not $Apply) {
        $log = Write-LctQuiet -Verb $verb -Level change -Message "预览 account.autologon enable=$on user=$uName hasPassword=$hasPw"
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
    }

    $bk = $null
    try {
        # 备份 meta 只记 hasPassword，绝不含口令
        $bk = New-LctBackup -Verb $verb -Args ([pscustomobject][ordered]@{ enable = $on; user = $uName; hasPassword = $hasPw }) -RegistryPaths @($path) -AccountSnapshot (Get-LctAccountRawData -Warnings $warnings)
        $backupId = [string]$bk.id
    } catch {
        $null = $errors.Add("创建备份失败，已取消写入: $($_.Exception.Message)")
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'account.autologon 备份失败，未写入'
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
    }

    $b = Invoke-LctRegBatch -Path $path -Items (ConvertTo-LctBatchItems -Plans $plans)
    if (-not $b.ok) {
        $null = $errors.Add("写入失败: $($b.error)")
        foreach ($e in @($b.rollbackErrors)) { $null = $errors.Add($e) }
        if (@($b.rollbackErrors).Count -eq 0) { $null = $warnings.Add('已用 before 值回滚本次全部改动。') }
    }
    $pw = ''  # 用完即清（降低内存驻留）

    # 如实回报落盘后的状态（hasPassword 由注册表反推，口令值不外露）
    try {
        $after = Get-LctAutologonSnapshot -Warnings $null
        $data = [pscustomobject][ordered]@{ enabled = [bool]$after.enabled; user = [string]$after.user; hasPassword = [bool]$after.hasPassword }
    } catch { }

    $appliedFlag = ($Apply -and ($errors.Count -eq 0))
    $log = Write-LctQuiet -Verb $verb -Level change -Message "已应用 account.autologon enable=$on user=$uName hasPassword=$hasPw" -Data @{ enable = $on; user = $uName; hasPassword = $hasPw; backupId = $backupId }
    return New-LctResult -Verb $verb -Applied:$appliedFlag -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -BackupId $backupId -Data $data -Log $log
}

function Restore-LctAccountState {
    <#
    .SYNOPSIS 从备份的 account-before.json 快照还原 Administrator 启用状态 / UAC 四项 / 自动登录开关。
    .DESCRIPTION 快照形状 = account.status 的 data（契约 §6）。口令无法还原（快照只记 hasPassword）：
                 若快照是「自动登录启用且存有口令」，为避免用空口令尝试登录，本函数把 AutoAdminLogon 置 0 并在 warnings 里说明。
                 -Apply 时才写入；写入前会再建一个备份（可反向回滚）。
    #>
    param([Parameter(Position = 0)]$Snapshot = $null, [Alias('Args')][object]$ArgBag = $null, [switch]$Apply, [string]$Verb = 'account.restore')
    $verb = $Verb
    $changes = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $backupId = ''

    if ($null -eq $Snapshot -and $null -ne $ArgBag) {
        $Snapshot = Get-LctArgFrom -Args $ArgBag -Key 'snapshot'
        if ($null -eq $Snapshot) { $Snapshot = Get-LctArgFrom -Args $ArgBag -Key 'accountSnapshot' }
        if (-not $Apply) { $Apply = (ConvertTo-LctBool -Value (Get-LctArgFrom -Args $ArgBag -Key 'apply') -Default $false) }
    }
    # 兼容：直接传 account-before.json 的路径
    if ($Snapshot -is [string]) {
        $sp = [string]$Snapshot
        if (Test-Path -LiteralPath $sp) {
            try { $Snapshot = (Get-Content -LiteralPath $sp -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { $null = $errors.Add("读取快照文件失败: $($_.Exception.Message)") }
        } else {
            $null = $errors.Add("快照文件不存在: $sp")
        }
    }
    if ($null -eq $Snapshot) {
        if ($errors.Count -eq 0) { $null = $errors.Add('缺少账户快照（account-before.json 的 data 对象）：无法还原。') }
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'account.restore 缺少快照'
        return New-LctResult -Verb $verb -Errors @($errors) -Warnings @($warnings) -Log $log
    }

    # ---- 从快照取目标值 ----
    $hasAdmin = $false; $adminTarget = $false
    foreach ($u in @(Get-LctArgFrom -Args $Snapshot -Key 'users' -Default @())) {
        if ([string](Get-LctArgFrom -Args $u -Key 'name') -ieq 'Administrator') {
            $hasAdmin = $true
            $adminTarget = ConvertTo-LctBool -Value (Get-LctArgFrom -Args $u -Key 'enabled') -Default $false
        }
    }
    if (-not $hasAdmin) { $null = $warnings.Add('快照里没有 Administrator 账户记录：跳过 Administrator 启用状态还原。') }

    $uacVals = @{}
    $uacSnap = Get-LctArgFrom -Args $Snapshot -Key 'uac'
    if ($null -ne $uacSnap) {
        $pairs = @(@('EnableLUA', 'enableLUA'), @('ConsentPromptBehaviorAdmin', 'consentPromptBehaviorAdmin'), @('PromptOnSecureDesktop', 'promptOnSecureDesktop'), @('EnableInstallerDetection', 'enableInstallerDetection'))
        foreach ($pair in $pairs) {
            $v = Get-LctArgFrom -Args $uacSnap -Key $pair[1]
            if ($null -ne $v -and -not [string]::IsNullOrWhiteSpace([string]$v)) {
                try { $uacVals[$pair[0]] = [int](ConvertTo-LctInt64 -Value $v) } catch { $null = $warnings.Add("快照里的 $($pair[1]) 无法解析，跳过。") }
            }
        }
        foreach ($n in @($script:LctUacNames)) {
            if (-not $uacVals.ContainsKey($n)) { $null = $warnings.Add("快照缺少 UAC 值 $n：该值保持当前状态不还原。") }
        }
    } else {
        $null = $warnings.Add('快照里没有 uac 段：跳过 UAC 还原。')
    }

    $hasAuto = $false; $autoEnabled = $false; $autoUser = ''; $autoHasPw = $false; $autoDomainGiven = ''
    $autoSnap = Get-LctArgFrom -Args $Snapshot -Key 'autologon'
    if ($null -ne $autoSnap) {
        $hasAuto = $true
        $autoEnabled = ConvertTo-LctBool -Value (Get-LctArgFrom -Args $autoSnap -Key 'enabled') -Default $false
        $autoUser = [string](Get-LctArgFrom -Args $autoSnap -Key 'user' -Default '')
        $autoHasPw = ConvertTo-LctBool -Value (Get-LctArgFrom -Args $autoSnap -Key 'hasPassword') -Default $false
        $autoDomainGiven = [string](Get-LctArgFrom -Args $autoSnap -Key 'domain' -Default '')
    } else {
        $null = $warnings.Add('快照里没有 autologon 段：跳过自动登录还原。')
    }

    $wlLoc = ConvertTo-LctRegLocation -Path $script:LctWinlogonPath
    $uacLoc = ConvertTo-LctRegLocation -Path $script:LctUacPath

    # ---- 计划：Administrator ----
    $adminCur = Get-LctLocalAccountEnabled -Name 'Administrator'
    if ($hasAdmin -and $adminCur.exists) {
        $an = ''
        if ([bool]$adminCur.enabled -eq $adminTarget) { $an = '无变化（账户已是该状态）' }
        $null = $changes.Add((New-LctChangeEntry -Kind 'account' -Target 'Administrator' -Name 'Enabled' -Before ([string][bool]$adminCur.enabled) -After ([string]$adminTarget) -Note $an))
    } elseif ($hasAdmin -and -not $adminCur.exists) {
        $null = $errors.Add('快照要求还原 Administrator，但本机找不到该内置账户。')
    }

    # ---- 计划：UAC ----
    $uacPlans = New-Object System.Collections.ArrayList
    foreach ($n in @($script:LctUacNames)) {
        if ($uacVals.ContainsKey($n)) {
            $null = $uacPlans.Add((New-LctSetPlan -Loc $uacLoc -Name $n -Value $uacVals[$n] -Kind ([Microsoft.Win32.RegistryValueKind]::DWord)))
        }
    }
    foreach ($c in @(ConvertTo-LctPlanChanges -Plans $uacPlans -Path $script:LctUacPath)) { $null = $changes.Add($c) }

    # ---- 计划：自动登录 ----
    $wlPlans = New-Object System.Collections.ArrayList
    $autoActions = [ordered]@{}
    if ($hasAuto) {
        $dName = $autoDomainGiven
        $uOnly = $autoUser
        if ($uOnly -like '*\*') {
            $ix = $uOnly.IndexOf('\')
            if ([string]::IsNullOrEmpty($dName)) { $dName = $uOnly.Substring(0, $ix) }
            $uOnly = $uOnly.Substring($ix + 1)
        }
        if ([string]::IsNullOrWhiteSpace($dName)) { $dName = [string]$env:COMPUTERNAME }
        if ($autoEnabled -and -not $autoHasPw) {
            # 启用且快照无口令：可以完整还原（本来就没有存口令）
            $null = $wlPlans.Add((New-LctSetPlan -Loc $wlLoc -Name 'AutoAdminLogon' -Value '1' -Kind ([Microsoft.Win32.RegistryValueKind]::String)))
            $null = $wlPlans.Add((New-LctSetPlan -Loc $wlLoc -Name 'DefaultUserName' -Value $uOnly -Kind ([Microsoft.Win32.RegistryValueKind]::String)))
            $null = $wlPlans.Add((New-LctSetPlan -Loc $wlLoc -Name 'DefaultDomainName' -Value $dName -Kind ([Microsoft.Win32.RegistryValueKind]::String)))
            $null = $wlPlans.Add((New-LctRemovePlan -Loc $wlLoc -Name 'DefaultPassword' -Mask))
            $autoActions['autologon'] = $false
        } elseif ($autoEnabled -and $autoHasPw) {
            # 口令无法还原 → 不能恢复成「启用」，否则会用空口令尝试登录
            $null = $wlPlans.Add((New-LctSetPlan -Loc $wlLoc -Name 'AutoAdminLogon' -Value '0' -Kind ([Microsoft.Win32.RegistryValueKind]::String)))
            $null = $wlPlans.Add((New-LctSetPlan -Loc $wlLoc -Name 'DefaultUserName' -Value $uOnly -Kind ([Microsoft.Win32.RegistryValueKind]::String)))
            $null = $wlPlans.Add((New-LctSetPlan -Loc $wlLoc -Name 'DefaultDomainName' -Value $dName -Kind ([Microsoft.Win32.RegistryValueKind]::String)))
            $null = $warnings.Add('快照显示「自动登录已启用且存有口令」，但口令无法从快照还原（备份只记 hasPassword）。为避免用空口令尝试登录，已把 AutoAdminLogon 置为 0；请手动写回口令，或用 Sysinternals Autologon 重新设置。')
            $autoActions['autologon'] = $false
        } else {
            $null = $wlPlans.Add((New-LctSetPlan -Loc $wlLoc -Name 'AutoAdminLogon' -Value '0' -Kind ([Microsoft.Win32.RegistryValueKind]::String)))
            $null = $wlPlans.Add((New-LctSetPlan -Loc $wlLoc -Name 'DefaultUserName' -Value '' -Kind ([Microsoft.Win32.RegistryValueKind]::String)))
            $null = $wlPlans.Add((New-LctSetPlan -Loc $wlLoc -Name 'DefaultDomainName' -Value '' -Kind ([Microsoft.Win32.RegistryValueKind]::String)))
            $null = $wlPlans.Add((New-LctRemovePlan -Loc $wlLoc -Name 'DefaultPassword' -Mask))
            $autoActions['autologon'] = $false
        }
        if ([string]::IsNullOrWhiteSpace($autoDomainGiven)) {
            $null = $warnings.Add("快照未记录 DefaultDomainName（契约 §6 形状限制），还原时按本机名 '$env:COMPUTERNAME' 写；若原来是域账户自动登录，请手动修正该值。")
        }
    }
    foreach ($c in @(ConvertTo-LctPlanChanges -Plans $wlPlans -Path $script:LctWinlogonPath)) { $null = $changes.Add($c) }

    # ---- 预览 ----
    if (-not $Apply) {
        $log = Write-LctQuiet -Verb $verb -Level change -Message '预览 account.restore（账户快照还原）'
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject][ordered]@{
            source = 'snapshot'; target = [pscustomobject][ordered]@{ administratorEnabled = $adminTarget; uac = $uacVals; autologon = [pscustomobject][ordered]@{ enabled = $autoEnabled; user = $autoUser; hasPassword = $autoHasPw } }
        }) -Log $log
    }

    # ---- 落盘（先备份当前状态，便于反向回滚）----
    try {
        $bk = New-LctBackup -Verb $verb -Args ([pscustomobject][ordered]@{ source = 'account-snapshot'; restoreAdmin = $hasAdmin; restoreUac = ($uacPlans.Count -gt 0); restoreAutologon = $hasAuto }) -RegistryPaths @($script:LctUacPath, $script:LctWinlogonPath) -AccountSnapshot (Get-LctAccountRawData -Warnings $null)
        $backupId = [string]$bk.id
    } catch {
        $null = $errors.Add("创建备份失败，已取消还原: $($_.Exception.Message)")
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'account.restore 备份失败，未还原'
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Log $log
    }

    $appliedAdmin = $false
    $appliedUac = $false
    $appliedAutologon = $false

    if ($hasAdmin -and $adminCur.exists) {
        try {
            Set-LctLocalAccountEnabled -Name 'Administrator' -Enabled $adminTarget
            $chk = Get-LctLocalAccountEnabled -Name 'Administrator'
            if (-not ($chk.exists -and ([bool]$chk.enabled -eq $adminTarget))) { throw "写入后校验不一致（期望 Enabled=$adminTarget）" }
            $appliedAdmin = $true
        } catch {
            $null = $errors.Add("还原 Administrator 启用状态失败: $($_.Exception.Message)")
            try {
                Set-LctLocalAccountEnabled -Name 'Administrator' -Enabled ([bool]$adminCur.enabled)
                $null = $warnings.Add('已把 Administrator 回滚到还原前的状态。')
            } catch { $null = $errors.Add("Administrator 回滚失败: $($_.Exception.Message)") }
        }
    }

    if ($uacPlans.Count -gt 0) {
        $b = Invoke-LctRegBatch -Path $script:LctUacPath -Items (ConvertTo-LctBatchItems -Plans $uacPlans)
        if ($b.ok) { $appliedUac = $true }
        else {
            $null = $errors.Add("还原 UAC 失败: $($b.error)")
            foreach ($e in @($b.rollbackErrors)) { $null = $errors.Add($e) }
        }
    }

    if ($wlPlans.Count -gt 0) {
        $b2 = Invoke-LctRegBatch -Path $script:LctWinlogonPath -Items (ConvertTo-LctBatchItems -Plans $wlPlans)
        if ($b2.ok) { $appliedAutologon = $true }
        else {
            $null = $errors.Add("还原自动登录失败: $($b2.error)")
            foreach ($e in @($b2.rollbackErrors)) { $null = $errors.Add($e) }
        }
    }

    if ($errors.Count -gt 0 -and ($appliedAdmin -or $appliedUac -or $appliedAutologon)) {
        $null = $warnings.Add('本次还原是「部分成功」：出错的分区已回滚，成功的分区保持已还原状态。')
    }

    $appliedFlag = ($Apply -and ($errors.Count -eq 0))
    $log = Write-LctQuiet -Verb $verb -Level change -Message '已应用 account.restore（账户快照还原）' -Data @{ backupId = $backupId; admin = $appliedAdmin; uac = $appliedUac; autologon = $appliedAutologon }
    return New-LctResult -Verb $verb -Applied:$appliedFlag -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -BackupId $backupId -Data ([pscustomobject][ordered]@{
        source = 'snapshot'
        applied = [pscustomobject][ordered]@{ administrator = $appliedAdmin; uac = $appliedUac; autologon = $appliedAutologon }
        target = [pscustomobject][ordered]@{ administratorEnabled = $adminTarget; uac = $uacVals; autologon = [pscustomobject][ordered]@{ enabled = $autoEnabled; user = $autoUser; hasPassword = $autoHasPw } }
    }) -Log $log
}

#endregion

Export-ModuleMember -Function Get-LctAccountStatus, Set-LctAdminAccount, Set-LctUac, Set-LctAutologon, Restore-LctAccountState
# ==================== END core\Accounts.psm1 ====================

# ==================== core\Processes.psm1 ====================
# =====================================================================
# LocalConfigTool - Processes.psm1
# 职责：进程快照 / 详情 / 终止 / 会话内看门狗 / IFEO 加载阻断
# 作者：backend-processes (task-4)
# 契约：docs\CONTRACT.md §3 Result / §5 verb / §10 编码与自动变量陷阱 / §11.1 §11.2 §11.4
# 导出：Get-LctProcessList / Get-LctProcessDetail / Stop-LctProcess
#       Start-LctProcessWatch / Get-LctProcessWatchStatus / Stop-LctProcessWatch / Get-LctProcessWatchLog
#       Set-LctProcessBlock / Remove-LctProcessBlock / Get-LctProcessBlockList
#
# 铁律：
#   1) 返回值一律用 New-LctResult 构造；动作类默认只预览，只有 -Apply 才真杀/真写；
#   2) **不自行创建 SYSTEM 身份**：以调用者当前权限运行，只如实上报当前身份，并把
#      OpenProcess(PROCESS_TERMINATE) 的真实 Win32 失败原因返回（5=拒绝访问/受保护，
#      87=pid 已不存在，31=无法取得映像路径）——「access denied」绝不冒充「进程不存在」；
#   3) 目标必须显式指定（pid 或唯一的 name），禁止通配与批量；关键/安全软件名单必须 -Override
#      才允许终止/监控，且写 warnings + 审计日志；
#   4) 看门狗只在当前进程内的 runspace 里循环：不装服务、不注册任务、不写自启动、不隐藏，
#      当前进程退出看门狗即停（引擎退出即停）；重杀前按 name + path 复核身份，防 pid 复用误杀；
#   5) Set-LctProcessBlock 写前 New-LctBackup（记录原值或「原本不存在」）；Remove 完整回滚；
#      删除注册表键只用 Remove-LctRegistryKeyTree，值删除用 .NET DeleteValue，全文件禁止 Remove-Item；
#   6) 兼容 Windows PowerShell 5.1；不使用 Set-StrictMode；
#      进程 id 一律用 $procId（$pid 是只读自动变量，本文件绝不赋值给它）。
#
# Engine 侧 verb 接线（Lead 负责，本模块不碰 Engine）：
#   process.list  -> Get-LctProcessList          process.detail -> Get-LctProcessDetail
#   process.kill  -> Stop-LctProcess             process.watch.start|status|stop|log
#   process.block.set -> Set-LctProcessBlock     process.block.remove -> Remove-LctProcessBlock
#   process.block.list -> Get-LctProcessBlockList
#
# data 形状（前端渲染依据；详见各函数注释）：
#   list   = @{ identity; items; count; total; truncated; limit; includeSystem; filters }
#   detail = @{ pid; name; path; commandLine; user; integrity; session; wsMB; cpu; startTime;
#               isCritical; suspectedProtected; terminate = @{ canTerminate; win32Error; win32Message; conclusion } }
#   kill   = @{ target; killed; applied; terminate = @{...}; backupId }
#   watch.*= @{ running; intervalSec; durationSec; startedAt; endsAt; endedAt; targets;
#               killCount; failureCount; skipCount; events; logPath; ... }
#   block  = @{ exeName; views = @(@{ hive; view; keyPath; debugger; ... }); ... } / list = @{ items; count; ... }
# =====================================================================

#region 依赖守卫（契约 §10.3：跨模块导入必须带 -Global；可用性以「模块是否装载成功」为准）
$script:LctCoreDir = $PSScriptRoot
$script:LctLoggingModule = Join-Path $script:LctCoreDir 'Logging.psm1'
$script:LctBackupModule = Join-Path $script:LctCoreDir 'Backup.psm1'
$script:LctLoaded = @{ Logging = $false; Backup = $false }
if (-not (Get-Module -Name Logging)) {
    if (Test-Path -LiteralPath $script:LctLoggingModule) {
        Import-Module $script:LctLoggingModule -Force -Global -ErrorAction Stop
    }
}
$script:LctLoaded.Logging = [bool](Get-Module -Name Logging)
if (-not (Get-Module -Name Backup)) {
    if (Test-Path -LiteralPath $script:LctBackupModule) {
        Import-Module $script:LctBackupModule -Force -Global -ErrorAction Stop
        # Backup 装载时可能重导 Logging：再确认一次全局可用（不递归）
        if (-not (Get-Module -Name Logging)) {
            Import-Module $script:LctLoggingModule -Force -Global -ErrorAction Stop
        }
    }
}
$script:LctLoaded.Backup = [bool](Get-Module -Name Backup)
#endregion

#region 原生互操作（错误码必须如实上报，不笼统说「失败」）
$script:LctProcSource = @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class LctProcNative
{
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(uint access, bool inheritHandle, int processId);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool TerminateProcess(IntPtr handle, uint exitCode);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool QueryFullProcessImageName(IntPtr handle, uint flags, StringBuilder buffer, ref uint size);
    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool OpenProcessToken(IntPtr handle, uint access, out IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool GetTokenInformation(IntPtr token, int cls, IntPtr info, uint len, out uint ret);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool LookupAccountSid(string system, IntPtr sid, StringBuilder name, ref uint nameLen, StringBuilder domain, ref uint domainLen, out int use);
    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern IntPtr GetSidSubAuthority(IntPtr sid, uint index);
    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern IntPtr GetSidSubAuthorityCount(IntPtr sid);

    public static string ImagePath(int processId, out int error)
    {
        error = 0;
        IntPtr h = OpenProcess(0x1000, false, processId);
        if (h == IntPtr.Zero) { error = Marshal.GetLastWin32Error(); return null; }
        try {
            StringBuilder sb = new StringBuilder(1024);
            uint size = (uint)sb.Capacity;
            if (!QueryFullProcessImageName(h, 0, sb, ref size)) { error = Marshal.GetLastWin32Error(); return null; }
            return sb.ToString();
        } finally { CloseHandle(h); }
    }

    public static bool CanTerminate(int processId, out int error)
    {
        error = 0;
        IntPtr h = OpenProcess(0x0001, false, processId);
        if (h == IntPtr.Zero) { error = Marshal.GetLastWin32Error(); return false; }
        CloseHandle(h);
        return true;
    }

    public static bool Kill(int processId, uint exitCode, out int error)
    {
        error = 0;
        IntPtr h = OpenProcess(0x0001, false, processId);
        if (h == IntPtr.Zero) { error = Marshal.GetLastWin32Error(); return false; }
        try {
            if (!TerminateProcess(h, exitCode)) { error = Marshal.GetLastWin32Error(); return false; }
            return true;
        } finally { CloseHandle(h); }
    }

    public static bool Identity(int processId, out string owner, out string integrity, out int error)
    {
        owner = null; integrity = null; error = 0;
        IntPtr h = OpenProcess(0x1000, false, processId);
        if (h == IntPtr.Zero) { error = Marshal.GetLastWin32Error(); return false; }
        IntPtr token = IntPtr.Zero;
        try {
            if (!OpenProcessToken(h, 0x0008, out token)) { error = Marshal.GetLastWin32Error(); return false; }
            owner = SidToName(token, 1, out error);
            integrity = IntegrityName(token);
            return (owner != null);
        } finally {
            if (token != IntPtr.Zero) CloseHandle(token);
            CloseHandle(h);
        }
    }

    private static string SidToName(IntPtr token, int infoClass, out int error)
    {
        error = 0;
        uint needed = 0;
        GetTokenInformation(token, infoClass, IntPtr.Zero, 0, out needed);
        if (needed == 0) { error = Marshal.GetLastWin32Error(); return null; }
        IntPtr buf = Marshal.AllocHGlobal((int)needed);
        try {
            uint got = 0;
            if (!GetTokenInformation(token, infoClass, buf, needed, out got)) { error = Marshal.GetLastWin32Error(); return null; }
            IntPtr sid = Marshal.ReadIntPtr(buf, 0);
            if (sid == IntPtr.Zero) return null;
            StringBuilder name = new StringBuilder(256); uint nl = (uint)name.Capacity;
            StringBuilder dom = new StringBuilder(256); uint dl = (uint)dom.Capacity;
            int use;
            if (!LookupAccountSid(null, sid, name, ref nl, dom, ref dl, out use)) { error = Marshal.GetLastWin32Error(); return null; }
            string d = dom.ToString(), n = name.ToString();
            return (d.Length == 0) ? n : (d + "\\" + n);
        } finally { Marshal.FreeHGlobal(buf); }
    }

    private static string IntegrityName(IntPtr token)
    {
        uint needed = 0;
        GetTokenInformation(token, 25, IntPtr.Zero, 0, out needed);
        if (needed == 0) return null;
        IntPtr buf = Marshal.AllocHGlobal((int)needed);
        try {
            uint got = 0;
            if (!GetTokenInformation(token, 25, buf, needed, out got)) return null;
            IntPtr sid = Marshal.ReadIntPtr(buf, 0);
            if (sid == IntPtr.Zero) return null;
            IntPtr pc = GetSidSubAuthorityCount(sid);
            byte count = Marshal.ReadByte(pc, 0);
            IntPtr pl = GetSidSubAuthority(sid, (uint)(count - 1));
            uint rid = (uint)Marshal.ReadInt32(pl, 0);
            switch (rid) {
                case 0x0000: return "Untrusted";
                case 0x1000: return "Low";
                case 0x2000: return "Medium";
                case 0x2100: return "MediumPlus";
                case 0x3000: return "High";
                case 0x4000: return "System";
                case 0x5000: return "Protected";
                default: return "0x" + rid.ToString("X");
            }
        } finally { Marshal.FreeHGlobal(buf); }
    }
}
'@

# 看门狗 runspace 专用的最小原生类（独立类名，避免与上面的类型冲突）
$script:LctWatchNativeSource = @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class LctWatchNative
{
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(uint access, bool inheritHandle, int processId);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool TerminateProcess(IntPtr handle, uint exitCode);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool QueryFullProcessImageName(IntPtr handle, uint flags, StringBuilder buffer, ref uint size);

    public static string ImagePath(int processId, out int error)
    {
        error = 0;
        IntPtr h = OpenProcess(0x1000, false, processId);
        if (h == IntPtr.Zero) { error = Marshal.GetLastWin32Error(); return null; }
        try {
            StringBuilder sb = new StringBuilder(1024);
            uint size = (uint)sb.Capacity;
            if (!QueryFullProcessImageName(h, 0, sb, ref size)) { error = Marshal.GetLastWin32Error(); return null; }
            return sb.ToString();
        } finally { CloseHandle(h); }
    }

    public static bool Kill(int processId, out int error)
    {
        error = 0;
        IntPtr h = OpenProcess(0x0001, false, processId);
        if (h == IntPtr.Zero) { error = Marshal.GetLastWin32Error(); return false; }
        try {
            if (!TerminateProcess(h, 1)) { error = Marshal.GetLastWin32Error(); return false; }
            return true;
        } finally { CloseHandle(h); }
    }
}
'@

$script:LctNativeReady = $false
$script:LctNativeError = ''

function Initialize-LctProcNative {
    # 只编译一次；失败后不重试（把编译错误如实留下）
    if ($script:LctNativeReady) { return $true }
    if ($script:LctNativeError) { return $false }
    try {
        if (-not ([System.Management.Automation.PSTypeName]'LctProcNative').Type) {
            Add-Type -TypeDefinition $script:LctProcSource -ErrorAction Stop
        }
        $script:LctNativeReady = $true
    } catch {
        $script:LctNativeError = [string]$_.Exception.Message
        $script:LctNativeReady = $false
    }
    return [bool]$script:LctNativeReady
}
#endregion

#region 私有辅助
function New-LctProcChangeEntry {
    param(
        [string]$Kind = 'note',
        [string]$Target = '',
        [string]$Name = '',
        [string]$Before = '',
        [string]$After = '',
        [string]$Note = ''
    )
    return [pscustomobject][ordered]@{
        kind = $Kind; target = $Target; name = $Name; before = $Before; after = $After; note = $Note
    }
}

function Write-LctQuiet {
    # 日志失败不得影响能力模块主流程；返回日志文件路径（可能为空串）
    param([string]$Verb = 'engine', [string]$Level = 'info', [string]$Message = '', $Data = $null)
    try { return [string](Write-LctLog -Verb $Verb -Level $Level -Message $Message -Data $Data) } catch { return '' }
}

function Get-LctArgFrom {
    # 兼容引擎把 Args 作为对象/hashtable 整体传入（简单函数禁止用 $Args 作参数名，契约 §10.8）
    param([Alias('Args')][object]$ArgBag = $null, [string]$Key, $Default = $null)
    if ($null -eq $ArgBag) { return $Default }
    if ($ArgBag -is [System.Collections.IDictionary]) {
        foreach ($k in @($ArgBag.Keys)) { if ([string]$k -ieq $Key) { return $ArgBag[$k] } }
        return $Default
    }
    try {
        foreach ($p in @($ArgBag.PSObject.Properties)) { if ([string]$p.Name -ieq $Key) { return $p.Value } }
    } catch { }
    return $Default
}

function ConvertTo-LctBool {
    param($Value, [bool]$Default = $false)
    if ($null -eq $Value) { return $Default }
    if ($Value -is [bool]) { return [bool]$Value }
    if ($Value -is [ValueType]) {
        try { return ([double]$Value -ne 0) } catch { return $Default }
    }
    $s = ([string]$Value).Trim().ToLowerInvariant()
    if (@('1', 'true', 'yes', 'on', 'y', '是', '开', '启用') -contains $s) { return $true }
    if (@('0', 'false', 'no', 'off', 'n', '否', '关', '禁用', '') -contains $s) { return $false }
    return $Default
}

function ConvertTo-LctIntSafe {
    # [object] 形参 + 安全转换：JSON 里的 null / 字符串都不会把参数绑定炸掉
    param($Value, [int]$Default = 0)
    if ($null -eq $Value) { return $Default }
    $s = ([string]$Value).Trim()
    if ($s -eq '') { return $Default }
    $n = 0
    if ([int]::TryParse($s, [ref]$n)) { return $n }
    return $Default
}

function Get-LctWin32Text {
    # 如实翻译 Win32 错误码（不笼统说「失败」）
    param([int]$Code)
    if ($Code -eq 0) { return '' }
    $msg = ''
    try { $msg = [string](New-Object System.ComponentModel.Win32Exception -ArgumentList $Code).Message } catch { $msg = '' }
    $hint = ''
    switch ($Code) {
        5 { $hint = '拒绝访问：权限不足，或该进程受保护（PPL/系统关键进程）' }
        87 { $hint = '参数无效：该 pid 已不存在（进程已退出）' }
        6 { $hint = '句柄无效：进程可能已退出' }
        31 { $hint = '设备未就绪：无法读取该进程的映像/令牌（多为 System/Registry 等内核态进程）' }
        3 { $hint = '系统找不到指定的路径' }
        2 { $hint = '系统找不到指定的文件' }
    }
    if ($hint) { return ('Win32 ' + $Code + ' (' + $msg + ') —— ' + $hint) }
    return ('Win32 ' + $Code + ' (' + $msg + ')')
}

function Get-LctCriticalProcessPatterns {
    # 关键进程 / 安全软件名单（契约 §11.2 铁律 3 的落地清单）
    return @(
        'MsMpEng', 'MsMpEngCP', 'NisSrv', 'MsSense', 'Sense', 'MsSecFw', 'MpCmdRun', 'smartscreen',
        'SecurityHealthService', 'SecurityHealthSystray', 'WinDefend', 'WdNisSvc',
        'csrss', 'lsass', 'lsaiso', 'services', 'smss', 'wininit', 'winlogon', 'dwm',
        'svchost', 'system', 'registry', 'idle', 'secure system', 'memory compression',
        'sgrmbroker', 'audiodg', 'fontdrvhost', 'trustedinstaller', 'wsl', 'wslservice',
        'avira*', 'avgnt*', 'avguard*', 'avshadow*', 'avscan*', 'avcenter*', 'avp*', 'kav*'
    )
}

function Test-LctProcCritical {
    param([string]$ProcName)
    if ([string]::IsNullOrWhiteSpace($ProcName)) { return $false }
    $n = ([string]$ProcName -replace '(?i)\.exe$', '').Trim().ToLowerInvariant()
    foreach ($pat in @(Get-LctCriticalProcessPatterns)) {
        $p = ([string]$pat).Trim().ToLowerInvariant()
        if ($p.EndsWith('*')) {
            if ($n.StartsWith($p.TrimEnd('*'))) { return $true }
        } elseif ($n -eq $p) {
            return $true
        }
    }
    return $false
}

function Get-LctProcStartText {
    param($Proc)
    if ($null -eq $Proc) { return '' }
    try { return ([datetime]$Proc.StartTime).ToString('s') } catch { return '' }
}

function Get-LctProcLive {
    param([int]$ProcId)
    if ($ProcId -le 0) { return $null }
    try { return (Get-Process -Id $ProcId -ErrorAction Stop) } catch { return $null }
}

function Test-LctProcIsSelf {
    param([int]$ProcId)
    try { return ($ProcId -eq [System.Diagnostics.Process]::GetCurrentProcess().Id) } catch { return $false }
}

function Get-LctProcNativeFacts {
    # 实测：能否 OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION)/PROCESS_TERMINATE，属主与完整性级别
    param([int]$ProcId)
    $path = ''; $pathErr = 0
    $owner = ''; $integrity = ''; $idErr = 0
    $canTerm = $false; $termErr = 0
    $nativeOk = [bool](Initialize-LctProcNative)
    if ($nativeOk) {
        try { $path = [string][LctProcNative]::ImagePath($ProcId, [ref]$pathErr) } catch { $path = ''; $pathErr = -1 }
        try { $null = [LctProcNative]::Identity($ProcId, [ref]$owner, [ref]$integrity, [ref]$idErr) } catch { $idErr = -1 }
        try { $canTerm = [bool][LctProcNative]::CanTerminate($ProcId, [ref]$termErr) } catch { $termErr = -1 }
    } else {
        # 退化路径（Add-Type 不可用时仍要能给出结论）
        $p = Get-LctProcLive -ProcId $ProcId
        if ($null -ne $p) { try { $path = [string]$p.Path } catch { $path = '' } }
        try {
            $wp = Get-CimInstance -ClassName Win32_Process -Filter ('ProcessId=' + $ProcId) -ErrorAction Stop
            if ($wp) {
                $o = Invoke-CimMethod -InputObject $wp -MethodName GetOwner -ErrorAction Stop
                if ($o.ReturnValue -eq 0) { $owner = ('{0}\{1}' -f $o.Domain, $o.User) }
            }
        } catch { }
        $termErr = -2
    }
    return [pscustomobject][ordered]@{
        nativeOk          = $nativeOk
        path              = $path
        pathError         = $pathErr
        pathErrorText     = (Get-LctWin32Text -Code $pathErr)
        owner             = $owner
        integrity         = $integrity
        identityError     = $idErr
        identityErrorText = (Get-LctWin32Text -Code $idErr)
        canTerminate      = $canTerm
        terminateError    = $termErr
        terminateErrorText = (Get-LctWin32Text -Code $termErr)
    }
}

function Get-LctIdentityReport {
    # 如实上报当前身份：不自行创建 SYSTEM；需要 SYSTEM 时由用户走已有的提权插件
    $me = [System.Diagnostics.Process]::GetCurrentProcess()
    $userName = ''; $sid = ''; $isSystem = $false
    try {
        $wi = [Security.Principal.WindowsIdentity]::GetCurrent()
        if ($null -ne $wi) {
            $userName = [string]$wi.Name
            $isSystem = [bool]$wi.IsSystem
            try { $sid = [string]$wi.User.Value } catch { $sid = '' }
        }
    } catch { }
    $elevated = $false
    try { $elevated = [bool](Test-LctElevated) } catch { $elevated = $false }
    $integrity = ''; $ownErr = 0; $ownerFromToken = ''
    if (Initialize-LctProcNative) {
        try { $null = [LctProcNative]::Identity($me.Id, [ref]$ownerFromToken, [ref]$integrity, [ref]$ownErr) } catch { }
    }
    $mode = '以调用者当前权限运行（本工具不自行创建 SYSTEM 身份）'
    if ($elevated) { $mode = $mode + '；当前为提权会话' } else { $mode = $mode + '；当前未提权' }
    $sess = -1
    try { $sess = [int]$me.SessionId } catch { }
    return [pscustomobject][ordered]@{
        user = $userName; sid = $sid; isSystem = $isSystem; elevated = $elevated
        integrity = $integrity; pid = $me.Id; sessionId = $sess; mode = $mode
    }
}

function Resolve-LctProcessTarget {
    # 目标解析：pid 或「唯一的」进程名；禁止通配；-Path 作为额外身份校验（读不到路径就拒绝）
    param([int]$ProcId = 0, [string]$Name = '', [string]$Path = '')
    $errors = New-Object System.Collections.ArrayList
    $matches = New-Object System.Collections.ArrayList
    $wanted = ''
    if ($ProcId -gt 0) {
        $live = Get-LctProcLive -ProcId $ProcId
        if ($null -eq $live) {
            $err = 0
            $probe = $false
            if (Initialize-LctProcNative) { try { $probe = [bool][LctProcNative]::CanTerminate($ProcId, [ref]$err) } catch { $err = -1 } }
            $null = $errors.Add('进程不存在或已退出: pid=' + $ProcId + '（Get-Process 找不到该 pid）')
        } else {
            $null = $matches.Add($live)
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($Name)) {
        if ([string]$Name -match '[\*\?]') {
            $null = $errors.Add('禁止通配符目标: ' + $Name + '（本工具只处理显式指定的目标，不做批量）')
        } else {
            $wanted = ([string]$Name -replace '(?i)\.exe$', '').Trim()
            if ($wanted -eq '') {
                $null = $errors.Add('name 参数为空')
            } else {
                $cands = @()
                try { $cands = @(Get-Process -Name $wanted -ErrorAction Stop) } catch { $cands = @() }
                if (@($cands).Count -eq 0) {
                    $null = $errors.Add('未找到名为 ' + $Name + ' 的进程')
                } elseif (@($cands).Count -gt 1 -and $ProcId -le 0) {
                    $ids = @($cands | ForEach-Object { [string]$_.Id }) -join ','
                    $null = $errors.Add('名称 ' + $Name + ' 匹配到 ' + @($cands).Count + ' 个进程（pid=' + $ids + '）：请用 -Id 显式指定单个目标，本工具不做批量终止')
                } elseif (@($cands).Count -eq 1) {
                    $null = $matches.Add($cands[0])
                }
            }
        }
    }
    if ($ProcId -le 0 -and [string]::IsNullOrWhiteSpace($Name)) {
        $null = $errors.Add('缺少目标：必须显式指定 -Id 或 -Name（禁止「全部」/通配）')
    }

    # 身份复核：给了 -Path 就必须一致
    $single = $null
    if (@($matches).Count -eq 1) { $single = $matches[0] }
    if (@($matches).Count -gt 1) {
        $null = $errors.Add('目标解析到 ' + @($matches).Count + ' 个进程：拒绝继续（需要唯一目标）')
        $single = $null
    }

    $facts = $null
    $pathOk = $false
    $actualPath = ''
    if ($null -ne $single) {
        $facts = Get-LctProcNativeFacts -ProcId ([int]$single.Id)
        $actualPath = [string]$facts.path
        if (-not [string]::IsNullOrWhiteSpace([string]$Path)) {
            if ([string]::IsNullOrEmpty($actualPath)) {
                $null = $errors.Add('无法读取 pid=' + $single.Id + ' 的映像路径（' + $facts.pathErrorText + '）：无法用 -Path 校验身份，拒绝继续')
            } elseif (-not ($actualPath -ieq [string]$Path)) {
                $null = $errors.Add('身份不符：pid=' + $single.Id + ' 的映像路径是 ' + $actualPath + '，而 -Path 指定 ' + $Path)
            } elseif (Test-LctProcIsSelf -ProcId ([int]$single.Id)) {
                $null = $errors.Add('拒绝对当前进程自身（pid=' + $single.Id + '）执行终止')
            } else {
                $pathOk = $true
            }
        } else {
            if (Test-LctProcIsSelf -ProcId ([int]$single.Id)) {
                $null = $errors.Add('拒绝对当前进程自身（pid=' + $single.Id + '）执行终止')
            } else {
                $pathOk = $true
            }
        }
    }

    return [pscustomobject][ordered]@{
        ok          = ((@($errors).Count -eq 0) -and ($null -ne $single) -and $pathOk)
        errors      = @($errors)
        proc        = $single
        count       = @($matches).Count
        wantedName  = $wanted
        actualPath  = $actualPath
        facts       = $facts
    }
}

function Invoke-LctProcessTerminate {
    # 真正终止；如实返回失败原因（OpenProcess 错误码 / WMI 返回码），绝不假成功
    param([int]$ProcId, [string]$ExpectedName = '', [string]$ExpectedPath = '')
    $r = [ordered]@{
        ok = $false; method = ''; win32Error = 0; win32Message = ''
        wmiReturn = $null; nameVerified = $false; pathVerified = $false
        stillRunning = $true; note = ''
    }
    $live = Get-LctProcLive -ProcId $ProcId
    if ($null -eq $live) {
        $r.stillRunning = $false
        $r.note = '进程已不存在（无需终止）'
        return [pscustomobject]$r
    }
    if (Test-LctProcIsSelf -ProcId $ProcId) {
        $r.note = '拒绝终止当前进程自身'
        return [pscustomobject]$r
    }
    if (-not [string]::IsNullOrWhiteSpace($ExpectedName)) {
        $want = ([string]$ExpectedName -replace '(?i)\.exe$', '').Trim()
        $r.nameVerified = ([string]$live.ProcessName -ieq $want)
    } else {
        $r.nameVerified = $true
    }
    $actualPath = ''
    if (-not [string]::IsNullOrWhiteSpace($ExpectedPath)) {
        $actualPath = [string](Get-LctProcPathOnly -ProcId $ProcId)
        $r.pathVerified = ($actualPath -ne '' -and ($actualPath -ieq [string]$ExpectedPath))
    } else {
        $r.pathVerified = $true
    }
    # 防 pid 复用：调用方给了期望身份，就必须先复核通过
    if (-not $r.nameVerified) {
        $r.note = 'pid 复用：当前进程名「' + [string]$live.ProcessName + '」与期望「' + $ExpectedName + '」不符，已拒绝终止'
        return [pscustomobject]$r
    }
    if (-not $r.pathVerified) {
        $r.note = 'pid 复用：当前映像路径与期望不符（当前=' + $(if ($actualPath) { $actualPath } else { '(读取失败)' }) + '），已拒绝终止'
        return [pscustomobject]$r
    }

    $killed = $false
    $err = 0
    if (Initialize-LctProcNative) {
        try { $killed = [bool][LctProcNative]::Kill($ProcId, 1, [ref]$err) } catch { $err = -1 }
    } else {
        $err = -2
    }
    if ($killed) {
        $r.method = 'OpenProcess(PROCESS_TERMINATE)+TerminateProcess'
    } else {
        $r.win32Error = $err
        $r.win32Message = Get-LctWin32Text -Code $err
        # 第二通道：WMI Terminate（给出独立证据；同样不会假成功）
        try {
            $wp = Get-CimInstance -ClassName Win32_Process -Filter ('ProcessId=' + $ProcId) -ErrorAction Stop
            if ($wp) {
                $o = Invoke-CimMethod -InputObject $wp -MethodName Terminate -ErrorAction Stop
                $r.wmiReturn = [int]$o.ReturnValue
                if ([int]$o.ReturnValue -eq 0) {
                    $killed = $true
                    $r.method = 'WMI Win32_Process.Terminate'
                }
            }
        } catch { $r.wmiReturn = -1 }
    }

    for ($i = 0; $i -lt 20; $i++) {
        if ($null -eq (Get-LctProcLive -ProcId $ProcId)) { $r.stillRunning = $false; break }
        Start-Sleep -Milliseconds 150
    }
    $r.ok = (-not $r.stillRunning)
    if ($r.ok -and $r.method -eq '') { $r.method = '(进程在终止调用期间自行退出)' }
    if (-not $r.ok -and $r.note -eq '') { $r.note = '终止调用已返回但进程仍存在' }
    return [pscustomobject]$r
}

function Get-LctProcPathOnly {
    param([int]$ProcId)
    if (-not (Initialize-LctProcNative)) { return '' }
    $err = 0
    $p = ''
    try { $p = [string][LctProcNative]::ImagePath($ProcId, [ref]$err) } catch { $p = '' }
    return $p
}
#endregion

#region 看门狗日志与 runspace 循环源码
function Get-LctWatchLogDir {
    $logsDir = ''
    try { $logsDir = Join-Path (Get-LctVarDir) 'logs' } catch { $logsDir = '' }
    if ([string]::IsNullOrWhiteSpace($logsDir)) {
        $logsDir = Join-Path (Join-Path (Split-Path -Parent $script:LctCoreDir) 'var') 'logs'
    }
    if (-not (Test-Path -LiteralPath $logsDir)) { $null = New-Item -ItemType Directory -Path $logsDir -Force }
    return $logsDir
}

function Get-LctWatchLogPath {
    param([string]$Date = '')
    if ([string]::IsNullOrWhiteSpace($Date)) { $Date = (Get-Date -Format 'yyyyMMdd') }
    return (Join-Path (Get-LctWatchLogDir) ('process-watch-' + $Date + '.log'))
}

$script:LctWatchLoopSource = @'
param($state)
$ErrorActionPreference = 'Continue'
$enc = New-Object System.Text.UTF8Encoding($false)
if (-not ([System.Management.Automation.PSTypeName]'LctWatchNative').Type) {
    Add-Type -TypeDefinition $state.nativeSource -ErrorAction SilentlyContinue
}
function ConvertTo-WatchJsonString {
    param([string]$Text)
    if ($null -eq $Text) { return '""' }
    $s = [string]$Text
    $s = $s.Replace('\', '\\').Replace('"', '\"').Replace("`r", '\r').Replace("`n", '\n').Replace("`t", '\t')
    return ('"' + $s + '"')
}
function Write-WatchEvent {
    param([string]$Kind, [string]$Detail, [string]$TargetName = '', [int]$TargetPid = 0)
    $line = '{"ts":' + (ConvertTo-WatchJsonString ([DateTime]::Now.ToString('s'))) +
        ',"event":' + (ConvertTo-WatchJsonString $Kind) +
        ',"target":' + (ConvertTo-WatchJsonString $TargetName) +
        ',"pid":' + $TargetPid +
        ',"detail":' + (ConvertTo-WatchJsonString $Detail) + '}'
    try { [IO.File]::AppendAllText($state.logPath, $line + [Environment]::NewLine, $enc) } catch { }
    $state.events = [int]$state.events + 1
    $state.lastEvent = $Kind
    $state.lastDetail = $Detail
}
try {
    Write-WatchEvent -Kind 'watch.started' -Detail ('看门狗启动：interval=' + $state.intervalSec + 's duration=' + $state.durationSec + 's targets=' + @($state.targets).Count + ' override=' + $state.allowCritical)
    $ownPid = [System.Diagnostics.Process]::GetCurrentProcess().Id
    $deadline = [DateTime]::Now.AddSeconds([int]$state.durationSec)
    $first = $true
    while (-not $state.stop) {
        if (-not $first) {
            $waited = 0.0
            while ($waited -lt ([int]$state.intervalSec) -and (-not $state.stop)) {
                [System.Threading.Thread]::Sleep(200)
                $waited = $waited + 0.2
            }
        }
        $first = $false
        if ($state.stop) { break }
        foreach ($t in @($state.targets)) {
            if ($state.stop) { break }
            if ((-not $state.allowCritical) -and ($t.isCritical -eq $true)) {
                Write-WatchEvent -Kind 'guard.critical' -Detail '目标在关键/安全软件名单内且未授权（-Override），看门狗跳过' -TargetName ([string]$t.name)
                continue
            }
            $procs = @()
            try { $procs = @([System.Diagnostics.Process]::GetProcessesByName([string]$t.name)) } catch { $procs = @() }
            foreach ($p in $procs) {
                try {
                    $curId = [int]$p.Id
                    if ($curId -eq $ownPid) { continue }
                    if ($t.path) {
                        $perr = 0
                        $actual = ''
                        try { $actual = [string][LctWatchNative]::ImagePath($curId, [ref]$perr) } catch { $actual = '' }
                        if (($actual -eq '') -or (-not ($actual -ieq [string]$t.path))) {
                            $state.skipped = [int]$state.skipped + 1
                            if ($actual -eq '') { $why = '路径读取失败（Win32 ' + $perr + '）' } else { $why = '路径不符：' + $actual }
                            Write-WatchEvent -Kind 'identity.skip' -Detail ('身份复核未通过，跳过（防 pid 复用误杀）：' + $why) -TargetName ([string]$t.name) -TargetPid $curId
                            continue
                        }
                    }
                    $kerr = 0
                    $ok = $false
                    try { $ok = [bool][LctWatchNative]::Kill($curId, [ref]$kerr) } catch { $kerr = -1 }
                    if ($ok) {
                        $state.kills = [int]$state.kills + 1
                        Write-WatchEvent -Kind 'kill.ok' -Detail ('已终止 pid=' + $curId) -TargetName ([string]$t.name) -TargetPid $curId
                    } else {
                        $state.failures = [int]$state.failures + 1
                        $state.lastError = 'Win32 ' + $kerr
                        $extra = ''
                        if ($kerr -eq 5) { $extra = '（拒绝访问：受保护/权限不足）' }
                        if ($kerr -eq 87) { $extra = '（进程已退出）' }
                        Write-WatchEvent -Kind 'kill.fail' -Detail ('终止失败：Win32 ' + $kerr + $extra) -TargetName ([string]$t.name) -TargetPid $curId
                    }
                } finally {
                    try { $p.Dispose() } catch { }
                }
            }
        }
        if ([DateTime]::Now -ge $deadline) { break }
    }
    if ($state.stop) { Write-WatchEvent -Kind 'watch.stopped' -Detail '收到停止请求，看门狗退出' }
    else { Write-WatchEvent -Kind 'watch.timeout' -Detail ('到达时长上限 ' + $state.durationSec + 's，看门狗自行结束') }
} catch {
    $state.lastError = [string]$_.Exception.Message
    try { Write-WatchEvent -Kind 'watch.error' -Detail ('看门狗异常：' + $_.Exception.Message) } catch { }
} finally {
    $state.running = $false
    $state.endedAt = [DateTime]::Now.ToString('s')
}
'@
#endregion

#region 注册表辅助（IFEO 用；键删除只用 Remove-LctRegistryKeyTree）
function ConvertTo-LctRegLoc {
    param([string]$Path)
    $m = [regex]::Match([string]$Path, '^\s*(HKCU|HKEY_CURRENT_USER|HKLM|HKEY_LOCAL_MACHINE)\s*[\\:]\s*(.*)$')
    if (-not $m.Success) { throw ('不支持的注册表路径（只支持 HKCU:/HKLM:）: ' + $Path) }
    $h = $m.Groups[1].Value.ToUpperInvariant()
    $sub = ($m.Groups[2].Value -replace '/', '\').Trim('\')
    if ([string]::IsNullOrEmpty($sub)) { throw ('拒绝操作配置单元根: ' + $Path) }
    if (($h -eq 'HKCU') -or ($h -eq 'HKEY_CURRENT_USER')) {
        $hive = [Microsoft.Win32.Registry]::CurrentUser; $hn = 'HKCU'
    } else {
        $hive = [Microsoft.Win32.Registry]::LocalMachine; $hn = 'HKLM'
    }
    return [pscustomobject][ordered]@{
        hive = $hive; hiveName = $hn; subKey = $sub; normalized = ($hn + ':\' + $sub)
    }
}

function Get-LctRegStringValue {
    param($Loc, [string]$Name)
    $k = $null
    try { $k = $Loc.hive.OpenSubKey($Loc.subKey, $false) } catch { $k = $null }
    if ($null -eq $k) { return [pscustomobject][ordered]@{ keyExists = $false; exists = $false; value = $null } }
    try {
        $found = $false; $shown = $Name
        foreach ($n in @($k.GetValueNames())) { if ([string]$n -ieq $Name) { $found = $true; $shown = [string]$n; break } }
        if (-not $found) { return [pscustomobject][ordered]@{ keyExists = $true; exists = $false; value = $null } }
        $v = $null
        try { $v = $k.GetValue($shown, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) } catch { $v = $null }
        return [pscustomobject][ordered]@{ keyExists = $true; exists = $true; value = $v }
    } finally { $k.Close() }
}

function Set-LctRegStringValue {
    param($Loc, [string]$Name, [string]$Value)
    $k = $null
    try { $k = $Loc.hive.CreateSubKey($Loc.subKey) } catch { throw ('无法创建/打开注册表键 ' + $Loc.normalized + '：' + $_.Exception.Message) }
    if ($null -eq $k) { throw ('无法创建/打开注册表键: ' + $Loc.normalized) }
    try { $k.SetValue($Name, [string]$Value, [Microsoft.Win32.RegistryValueKind]::String) } finally { $k.Close() }
}

function Remove-LctRegValueOnly {
    # 只删值，不删键（键删除必须走 Remove-LctRegistryKeyTree）
    param($Loc, [string]$Name)
    $k = $null
    try { $k = $Loc.hive.OpenSubKey($Loc.subKey, $true) } catch { $k = $null }
    if ($null -eq $k) { return $false }
    try {
        $k.DeleteValue($Name, $false)
        return $true
    } finally { $k.Close() }
}

function Test-LctRegKeyEmpty {
    param($Loc)
    $k = $null
    try { $k = $Loc.hive.OpenSubKey($Loc.subKey, $false) } catch { $k = $null }
    if ($null -eq $k) { return $true }
    try {
        if (@($k.GetValueNames()).Count -gt 0) { return $false }
        if (@($k.GetSubKeyNames()).Count -gt 0) { return $false }
        return $true
    } finally { $k.Close() }
}

$script:LctIfeoSub = 'SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options'
$script:LctIfeoSub32 = 'SOFTWARE\Wow6432Node\Microsoft\Windows NT\CurrentVersion\Image File Execution Options'
$script:LctBlockMarkers = @('LctBlockReason', 'LctBlockSetAt', 'LctBlockBy', 'LctBlockTargetPath')
$script:LctDefaultBlocker = 'C:\Windows\System32\LctBlocked.exe'
if ($env:SystemRoot) { $script:LctDefaultBlocker = Join-Path $env:SystemRoot 'System32\LctBlocked.exe' }

function Get-LctIfeoViews {
    # HKLM 必须同时覆盖原生视图与 Wow6432Node 视图；HKCU 只用于测试/演示（Windows 只认 HKLM 的 IFEO）
    param([string]$ExeName, [string]$Hive = 'HKLM')
    $views = New-Object System.Collections.ArrayList
    if ($Hive -eq 'HKCU') {
        $sub = $script:LctIfeoSub + '\' + $ExeName
        $null = $views.Add([pscustomobject][ordered]@{
            hive = 'HKCU'; view = 'native'; keyPath = ('HKCU:\' + $sub); honored = $false
        })
    } else {
        $sub = $script:LctIfeoSub + '\' + $ExeName
        $null = $views.Add([pscustomobject][ordered]@{
            hive = 'HKLM'; view = 'native'; keyPath = ('HKLM:\' + $sub); honored = $true
        })
        $sub32 = $script:LctIfeoSub32 + '\' + $ExeName
        $null = $views.Add([pscustomobject][ordered]@{
            hive = 'HKLM'; view = 'wow6432'; keyPath = ('HKLM:\' + $sub32); honored = $true
        })
    }
    return @($views)
}

function Get-LctIfeoViewState {
    param($View)
    $loc = ConvertTo-LctRegLoc -Path $View.keyPath
    $keyExists = (Test-Path -LiteralPath $View.keyPath)
    $d = Get-LctRegStringValue -Loc $loc -Name 'Debugger'
    $marker = Get-LctRegStringValue -Loc $loc -Name 'LctBlockReason'
    $setAt = Get-LctRegStringValue -Loc $loc -Name 'LctBlockSetAt'
    $setBy = Get-LctRegStringValue -Loc $loc -Name 'LctBlockBy'
    $tPath = Get-LctRegStringValue -Loc $loc -Name 'LctBlockTargetPath'
    return [pscustomobject][ordered]@{
        loc             = $loc
        keyPath         = $View.keyPath
        hive            = $View.hive
        view            = $View.view
        honored         = $View.honored
        keyExists       = $keyExists
        debuggerExists  = [bool]$d.exists
        debuggerValue   = [string]$d.value
        byUs            = [bool]$marker.exists
        markerReason    = [string]$marker.value
        markerSetAt     = [string]$setAt.value
        markerSetBy     = [string]$setBy.value
        markerTarget    = [string]$tPath.value
    }
}

function Restore-LctIfeoView {
    # 把某个 IFEO 视图回滚到写前状态
    param($Loc, [bool]$KeyExistedBefore, [bool]$DebuggerExistedBefore, [string]$DebuggerBeforeValue)
    try {
        if (-not $KeyExistedBefore) {
            $null = Remove-LctRegistryKeyTree -Path $Loc.normalized
            return $true
        }
        foreach ($mn in @($script:LctBlockMarkers)) { $null = Remove-LctRegValueOnly -Loc $Loc -Name $mn }
        if ($DebuggerExistedBefore) {
            Set-LctRegStringValue -Loc $Loc -Name 'Debugger' -Value $DebuggerBeforeValue
        } else {
            $null = Remove-LctRegValueOnly -Loc $Loc -Name 'Debugger'
        }
        return $true
    } catch { return $false }
}
#endregion

#region 导出：进程快照 / 详情 / 终止

function Get-LctProcessList {
    <#
    .SYNOPSIS process.list：进程快照（pid/name/user/session/path/wsMB/cpu/startTime/是否关键进程）。
    .DESCRIPTION -IncludeSystem 才包含会话 0（服务/系统）进程（默认隐藏）；-Name 支持 -like 通配（只读过滤）；
                 -User 按属主子串过滤；每行都带 terminateAccess 实测结论（能否 OpenProcess(PROCESS_TERMINATE)）。
                 该写操作会同时上报调用者身份（identity），不自行创建 SYSTEM。
    #>
    param(
        [string]$Name = '',
        [string]$User = '',
        [switch]$IncludeSystem,
        $Limit = 200,
        [Alias('Args')][object]$ArgBag = $null,
        [switch]$Apply
    )
    $verb = 'process.list'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $limitN = ConvertTo-LctIntSafe -Value $Limit -Default 200

    if ($null -ne $ArgBag) {
        if ([string]::IsNullOrWhiteSpace($Name)) { $Name = [string](Get-LctArgFrom -Args $ArgBag -Key 'name' -Default '') }
        if ([string]::IsNullOrWhiteSpace($User)) { $User = [string](Get-LctArgFrom -Args $ArgBag -Key 'user' -Default '') }
        if (-not $IncludeSystem) { $IncludeSystem = ConvertTo-LctBool -Value (Get-LctArgFrom -Args $ArgBag -Key 'includeSystem') }
        $lim = Get-LctArgFrom -Args $ArgBag -Key 'limit'
        if ($null -ne $lim) { $limitN = ConvertTo-LctIntSafe -Value $lim -Default $limitN }
    }
    if ($limitN -le 0) { $limitN = 200 }
    if ($limitN -gt 2000) { $limitN = 2000; $null = $warnings.Add('Limit 上限 2000，已按 2000 处理。') }

    $all = @(Get-Process -ErrorAction SilentlyContinue)
    $rows = New-Object System.Collections.ArrayList
    $skippedSession0 = 0
    foreach ($pr in $all) {
        $pName = [string]$pr.ProcessName
        if (-not [string]::IsNullOrWhiteSpace($Name)) {
            if (-not (($pName -like $Name) -or (($pName + '.exe') -like $Name))) { continue }
        }
        $sess = -1
        try { $sess = [int]$pr.SessionId } catch { $sess = -1 }
        if ((-not $IncludeSystem) -and ($sess -eq 0)) { $skippedSession0++; continue }
        $facts = Get-LctProcNativeFacts -ProcId ([int]$pr.Id)
        $owner = [string]$facts.owner
        if (-not [string]::IsNullOrWhiteSpace($User)) {
            if (-not ($owner -like ('*' + $User + '*'))) { continue }
        }
        $ws = 0.0
        try { $ws = [double]$pr.WorkingSet64 } catch { $ws = 0.0 }
        $cpu = $null
        try { $cpu = [double]$pr.CPU } catch { $cpu = $null }
        $null = $rows.Add([pscustomobject][ordered]@{
            pid              = [int]$pr.Id
            name             = $pName
            user             = $owner
            session          = $sess
            path             = [string]$facts.path
            wsMB             = [math]::Round(($ws / 1MB), 1)
            cpu              = $cpu
            startTime        = (Get-LctProcStartText -Proc $pr)
            isCritical       = (Test-LctProcCritical -ProcName $pName)
            integrity        = [string]$facts.integrity
            canTerminate     = [bool]$facts.canTerminate
            terminateError   = [int]$facts.terminateError
            pathError        = [int]$facts.pathError
        })
    }
    $sorted = @($rows | Sort-Object -Property @{ Expression = { $_.wsMB }; Descending = $true })
    $truncated = (@($sorted).Count -gt $limitN)
    $items = @($sorted | Select-Object -First $limitN)

    $identity = Get-LctIdentityReport
    if (-not $IncludeSystem) { $null = $warnings.Add('默认隐藏会话 0（服务/系统）进程 ' + $skippedSession0 + ' 个；需要时加 -IncludeSystem。') }
    if (-not $identity.elevated) { $null = $warnings.Add('当前进程未提权：属主/映像路径/终止能力可能读取失败是预期现象。') }
    if (-not (Initialize-LctProcNative)) { $null = $warnings.Add('原生 API 不可用，已退化为托管读取：' + $script:LctNativeError) }
    if ($truncated) { $null = $warnings.Add('结果被 Limit=' + $limitN + ' 截断（匹配 ' + @($sorted).Count + ' 个）。') }

    $data = [pscustomobject][ordered]@{
        identity       = $identity
        items          = $items
        count          = @($items).Count
        matched        = @($sorted).Count
        truncated      = $truncated
        limit          = $limitN
        includeSystem  = [bool]$IncludeSystem
        filters        = [pscustomobject][ordered]@{ name = $Name; user = $User }
        processTotal   = @($all).Count
        session0Hidden = $skippedSession0
    }
    $log = Write-LctQuiet -Verb $verb -Level info -Message ('进程快照：返回 ' + @($items).Count + ' 个（匹配 ' + @($sorted).Count + '）') `
        -Data @{ user = $identity.user; elevated = $identity.elevated; name = $Name; includeSystem = [bool]$IncludeSystem }
    return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
}

function Get-LctProcessDetail {
    <#
    .SYNOPSIS process.detail：单进程详情 + 能否取得 PROCESS_TERMINATE 的**实测**结论。
    .DESCRIPTION 结论字段 terminate.canTerminate / win32Error / win32Message / conclusion；
                 access denied(5) 与 pid 不存在(87) 严格区分；受保护进程会给出 suspectedProtected。
    #>
    param(
        $Id = $null,
        [string]$Name = '',
        [Alias('Args')][object]$ArgBag = $null,
        [switch]$Apply
    )
    $verb = 'process.detail'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $procId = ConvertTo-LctIntSafe -Value $Id -Default 0
    if ($null -ne $ArgBag) {
        if ($procId -le 0) { $procId = ConvertTo-LctIntSafe -Value (Get-LctArgFrom -Args $ArgBag -Key 'id' -Default 0) -Default 0 }
        if ([string]::IsNullOrWhiteSpace($Name)) { $Name = [string](Get-LctArgFrom -Args $ArgBag -Key 'name' -Default '') }
    }
    if (($procId -le 0) -and [string]::IsNullOrWhiteSpace($Name)) {
        $null = $errors.Add('缺少目标：process.detail 需要 id（或唯一的 name）')
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'process.detail 缺少目标'
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $null -Log $log
    }
    $res = Resolve-LctProcessTarget -ProcId $procId -Name $Name -Path ''
    if (-not $res.ok) {
        foreach ($e in @($res.errors)) { $null = $errors.Add($e) }
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'process.detail 目标解析失败' -Data @{ id = $procId; name = $Name }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $null -Log $log
    }
    $pr = $res.proc
    $facts = $res.facts
    $pName = [string]$pr.ProcessName
    $isCritical = Test-LctProcCritical -ProcName $pName
    $suspectedProtected = $false
    if ($isCritical) { $suspectedProtected = $true }
    if (($facts.terminateError -eq 5) -or ($facts.pathError -eq 5) -or ($facts.identityError -eq 5)) { $suspectedProtected = $true }
    if ([string]$facts.integrity -match '^(System|Protected)$') { $suspectedProtected = $true }

    $conclusion = ''
    if ($facts.canTerminate) {
        $conclusion = 'PROCESS_TERMINATE 可用：OpenProcess 成功（实际 TerminateProcess 仍可能被执行体里的保护逻辑拒绝）'
    } else {
        $conclusion = 'PROCESS_TERMINATE 不可用：' + $facts.terminateErrorText
        if ($facts.terminateError -eq 5) { $conclusion = $conclusion + '；这是权限/保护问题，不是「进程不存在」' }
        if ($facts.terminateError -eq 87) { $conclusion = 'PROCESS_TERMINATE 不可用：该 pid 已不存在（进程已退出）' }
    }

    $cmdLine = ''
    try {
        $wp = Get-CimInstance -ClassName Win32_Process -Filter ('ProcessId=' + [int]$pr.Id) -ErrorAction Stop
        if ($wp) { $cmdLine = [string]$wp.CommandLine }
    } catch { $null = $warnings.Add('无法读取命令行（CIM 查询失败）：' + $_.Exception.Message) }

    $sess = -1
    try { $sess = [int]$pr.SessionId } catch { $sess = -1 }
    $ws = 0.0
    try { $ws = [double]$pr.WorkingSet64 } catch { $ws = 0.0 }
    $cpu = $null
    try { $cpu = [double]$pr.CPU } catch { $cpu = $null }

    $data = [pscustomobject][ordered]@{
        pid                = [int]$pr.Id
        name               = $pName
        path               = [string]$facts.path
        pathError          = [int]$facts.pathError
        pathErrorText      = [string]$facts.pathErrorText
        commandLine        = $cmdLine
        user               = [string]$facts.owner
        integrity          = [string]$facts.integrity
        session            = $sess
        wsMB               = [math]::Round(($ws / 1MB), 1)
        cpu                = $cpu
        startTime          = (Get-LctProcStartText -Proc $pr)
        isCritical         = $isCritical
        criticalList       = @(Get-LctCriticalProcessPatterns)
        suspectedProtected = $suspectedProtected
        identityError      = [int]$facts.identityError
        identityErrorText  = [string]$facts.identityErrorText
        terminate          = [pscustomobject][ordered]@{
            canTerminate = [bool]$facts.canTerminate
            win32Error   = [int]$facts.terminateError
            win32Message = [string]$facts.terminateErrorText
            conclusion   = $conclusion
        }
    }
    if ($isCritical) { $null = $warnings.Add('目标是关键/安全软件名单成员（' + $pName + '）：终止需要 -Override，且用户态可能永远无法终止（PPL/受保护进程）。') }
    if ((Initialize-LctProcNative) -eq $false) { $null = $warnings.Add('原生 API 不可用，终止结论为退化推断：' + $script:LctNativeError) }
    $log = Write-LctQuiet -Verb $verb -Level info -Message ('进程详情 pid=' + $pr.Id + ' ' + $pName) `
        -Data @{ canTerminate = [bool]$facts.canTerminate; win32Error = [int]$facts.terminateError; integrity = [string]$facts.integrity }
    return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
}

function Stop-LctProcess {
    <#
    .SYNOPSIS process.kill：终止显式指定的单个进程（默认预览，-Apply 才真杀）。
    .DESCRIPTION 关键/安全软件名单必须 -Override；失败时如实返回 OpenProcess 的 Win32 原因。
                 一次只处理一个目标：-Name 必须唯一匹配，禁止通配与批量。
    #>
    param(
        $Id = $null,
        [string]$Name = '',
        [string]$Path = '',
        [switch]$Override,
        [switch]$Apply,
        [Alias('Args')][object]$ArgBag = $null
    )
    $verb = 'process.kill'
    $changes = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $backupId = ''
    $procId = ConvertTo-LctIntSafe -Value $Id -Default 0

    if ($null -ne $ArgBag) {
        if ($procId -le 0) { $procId = ConvertTo-LctIntSafe -Value (Get-LctArgFrom -Args $ArgBag -Key 'id' -Default 0) -Default 0 }
        if ([string]::IsNullOrWhiteSpace($Name)) { $Name = [string](Get-LctArgFrom -Args $ArgBag -Key 'name' -Default '') }
        if ([string]::IsNullOrWhiteSpace($Path)) { $Path = [string](Get-LctArgFrom -Args $ArgBag -Key 'path' -Default '') }
        if (-not $Override) { $Override = ConvertTo-LctBool -Value (Get-LctArgFrom -Args $ArgBag -Key 'override') }
        if (-not $Apply) { $Apply = ConvertTo-LctBool -Value (Get-LctArgFrom -Args $ArgBag -Key 'apply') }
    }

    $res = Resolve-LctProcessTarget -ProcId $procId -Name $Name -Path $Path
    if (-not $res.ok) {
        foreach ($e in @($res.errors)) { $null = $errors.Add($e) }
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'process.kill 目标解析失败' -Data @{ id = $procId; name = $Name; path = $Path }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject][ordered]@{
                target = [pscustomobject][ordered]@{ pid = $procId; name = $Name; path = $Path }; killed = $false; applied = $false
            }) -Log $log
    }
    $pr = $res.proc
    $facts = $res.facts
    $pName = [string]$pr.ProcessName
    $targetPath = [string]$facts.path
    $isCritical = Test-LctProcCritical -ProcName $pName

    # 注意：参数值里的字符串拼接必须整体加括号，否则简单函数会把多余实参吞进自动变量（契约 §10.8 同源陷阱）
    $change = New-LctProcChangeEntry -Kind 'note' -Target ('pid=' + [int]$pr.Id + ' ' + $pName) -Name '<process>' `
        -Before ('(运行中 pid=' + [int]$pr.Id + ')') -After '(预览：将终止)' -Note $(if ($Apply) { '' } else { '未加 -Apply，仅预览' })
    $null = $changes.Add($change)

    $criticalWarn = '目标是关键/安全软件名单成员（' + $pName + '）：默认拒绝终止，必须显式 -Override；用户态可能永远无法终止（PPL/受保护进程）。'
    if ($isCritical) {
        if (-not $Override) {
            $null = $errors.Add($criticalWarn)
            $null = $warnings.Add($criticalWarn)
            $log = Write-LctQuiet -Verb $verb -Level warn -Message ('process.kill 拒绝关键进程（未加 -Override）：' + $pName) `
                -Data @{ pid = [int]$pr.Id; name = $pName; user = (Get-LctIdentityReport).user }
            return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject][ordered]@{
                    target = [pscustomobject][ordered]@{ pid = [int]$pr.Id; name = $pName; path = $targetPath; user = [string]$facts.owner; isCritical = $true }
                    killed = $false; refused = $true; reason = $criticalWarn
                }) -Log $log
        }
        $null = $warnings.Add($criticalWarn)
        $null = $warnings.Add('已使用 -Override 授权终止关键/安全软件目标；该决定已写入审计日志。')
        Write-LctQuiet -Verb $verb -Level warn -Message ('process.kill 使用 -Override 终止关键目标：' + $pName + ' pid=' + [int]$pr.Id) `
            -Data @{ user = (Get-LctIdentityReport).user; elevated = (Get-LctIdentityReport).elevated } | Out-Null
    }
    if (-not (Get-LctIdentityReport).elevated) {
        $null = $warnings.Add('当前进程未提权：对其它用户/服务进程的终止很可能失败（错误码 5）。')
    }

    $targetInfo = [pscustomobject][ordered]@{
        pid = [int]$pr.Id; name = $pName; path = $targetPath; user = [string]$facts.owner
        integrity = [string]$facts.integrity; startTime = (Get-LctProcStartText -Proc $pr); isCritical = $isCritical
    }
    $termTest = [pscustomobject][ordered]@{
        canTerminate = [bool]$facts.canTerminate
        win32Error   = [int]$facts.terminateError
        win32Message = [string]$facts.terminateErrorText
    }

    if (-not $Apply) {
        $log = Write-LctQuiet -Verb $verb -Level change -Message ('预览 process.kill ' + $pName + ' pid=' + [int]$pr.Id) `
            -Data @{ pid = [int]$pr.Id; name = $pName; canTerminate = [bool]$facts.canTerminate; win32Error = [int]$facts.terminateError }
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject][ordered]@{
                target = $targetInfo; killed = $false; applied = $false; terminate = $termTest
            }) -Log $log
    }

    # ---- 先备份（契约 §7.2）----
    $bk = $null
    try {
        $bk = New-LctBackup -Verb $verb -Args ([pscustomobject][ordered]@{
                pid = [int]$pr.Id; name = $pName; path = $targetPath; override = [bool]$Override
            })
        $backupId = [string]$bk.id
    } catch {
        $null = $errors.Add('创建备份失败，已取消终止: ' + $_.Exception.Message)
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'process.kill 备份失败，未终止' -Data @{ pid = [int]$pr.Id; name = $pName }
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) `
            -Data ([pscustomobject][ordered]@{ target = $targetInfo; killed = $false; terminate = $termTest }) -Log $log
    }

    $kill = Invoke-LctProcessTerminate -ProcId ([int]$pr.Id) -ExpectedName $pName -ExpectedPath $targetPath
    if ($kill.ok) {
        $change.after = '(已终止)'
        $change.note = '方式: ' + $kill.method
    } else {
        $change.after = '(仍运行：终止失败)'
        $change.note = '方式: ' + $kill.method + '；' + $kill.note
        $null = $errors.Add(('终止失败 pid=' + [int]$pr.Id + ' ' + $pName + '：' + $kill.win32Message +
                $(if ($null -ne $kill.wmiReturn) { '；WMI Terminate 返回码=' + $kill.wmiReturn } else { '' }) + '。' + $kill.note))
    }

    $appliedFlag = ($Apply -and $kill.ok -and ($errors.Count -eq 0))
    $log = Write-LctQuiet -Verb $verb -Level change -Message ('process.kill ' + $pName + ' pid=' + [int]$pr.Id + ' 结果=' + $kill.ok) `
        -Data @{ pid = [int]$pr.Id; name = $pName; ok = [bool]$kill.ok; method = $kill.method; win32Error = [int]$kill.win32Error; backupId = $backupId }
    return New-LctResult -Verb $verb -Applied:$appliedFlag -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -BackupId $backupId `
        -Data ([pscustomobject][ordered]@{
            target = $targetInfo; killed = [bool]$kill.ok; applied = $appliedFlag
            terminate = [pscustomobject][ordered]@{
                canTerminate = [bool]$facts.canTerminate; win32Error = [int]$kill.win32Error; win32Message = [string]$kill.win32Message
                wmiReturn = $kill.wmiReturn; method = $kill.method; stillRunning = [bool]$kill.stillRunning; note = $kill.note
            }
        }) -Log $log
}
#endregion

#region 导出：会话内看门狗（只在当前进程 runspace 内循环，不落地任何持久化）
function ConvertTo-LctWatchPlan {
    param($Targets = @(), [switch]$Override)
    $errors = New-Object System.Collections.ArrayList
    $plan = New-Object System.Collections.ArrayList
    $seen = @{}
    $list = @($Targets)
    if (@($list).Count -eq 0) { $null = $errors.Add('缺少 targets：必须显式指定目标（pid 或 name），禁止通配/全部') }
    foreach ($t in $list) {
        if ($null -eq $t) { continue }
        $wantId = 0; $wantName = ''; $wantPath = ''
        if (($t -is [int]) -or ($t -is [long])) { $wantId = [int]$t }
        elseif ($t -is [string]) {
            $s = [string]$t
            if ($s -match '^\d+$') { $wantId = [int]$s } else { $wantName = $s }
        } else {
            $wantId = ConvertTo-LctIntSafe -Value (Get-LctArgFrom -Args $t -Key 'pid' -Default 0) -Default 0
            $wantName = [string](Get-LctArgFrom -Args $t -Key 'name' -Default '')
            $wantPath = [string](Get-LctArgFrom -Args $t -Key 'path' -Default '')
        }
        if (($wantId -le 0) -and [string]::IsNullOrWhiteSpace($wantName)) {
            $null = $errors.Add('目标必须显式给出 pid 或 name')
            continue
        }
        $res = Resolve-LctProcessTarget -ProcId $wantId -Name $wantName -Path $wantPath
        if (-not $res.ok) {
            foreach ($e in @($res.errors)) { $null = $errors.Add($e) }
            continue
        }
        $pr = $res.proc
        $pName = [string]$pr.ProcessName
        $pPath = [string]$res.facts.path
        $key = $pName.ToLowerInvariant() + '|' + $pPath.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $isCritical = Test-LctProcCritical -ProcName $pName
        if ($isCritical -and (-not $Override)) {
            $null = $errors.Add('目标 ' + $pName + '（pid=' + [int]$pr.Id + '）在关键/安全软件名单内：看门狗默认拒绝监控，如确需请加 -Override')
            continue
        }
        $null = $plan.Add([pscustomobject][ordered]@{
            name       = $pName
            pid        = [int]$pr.Id
            path       = $pPath
            user       = [string]$res.facts.owner
            isCritical = $isCritical
            startTime  = (Get-LctProcStartText -Proc $pr)
        })
    }
    return [pscustomobject][ordered]@{ errors = @($errors); targets = @($plan) }
}

function Start-LctProcessWatch {
    <#
    .SYNOPSIS process.watch.start：会话内看门狗（被杀后复活再杀）。
    .DESCRIPTION 默认只预览；-Apply 才真正启动。目标必须显式（pid 或唯一 name）。
                 只在当前进程的 runspace 内循环：不装服务/不注册任务/不写自启/不隐藏，当前进程退出即停。
                 重杀前按 name+path 复核身份（防 pid 复用误杀）。事件写 var\logs\process-watch-<日期>.log。
    #>
    param(
        [object[]]$Targets = @(),
        $IntervalSec = 2,
        $DurationSec = 300,
        [switch]$Override,
        [switch]$Apply,
        [Alias('Args')][object]$ArgBag = $null
    )
    $verb = 'process.watch.start'
    $changes = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $interval = ConvertTo-LctIntSafe -Value $IntervalSec -Default 2
    $duration = ConvertTo-LctIntSafe -Value $DurationSec -Default 300

    if ($null -ne $ArgBag) {
        if (@($Targets).Count -eq 0) { $Targets = @(Get-LctArgFrom -Args $ArgBag -Key 'targets' -Default @()) }
        $iv = Get-LctArgFrom -Args $ArgBag -Key 'intervalSec'
        if ($null -ne $iv) { $interval = ConvertTo-LctIntSafe -Value $iv -Default $interval }
        $dv = Get-LctArgFrom -Args $ArgBag -Key 'durationSec'
        if ($null -ne $dv) { $duration = ConvertTo-LctIntSafe -Value $dv -Default $duration }
        if (-not $Override) { $Override = ConvertTo-LctBool -Value (Get-LctArgFrom -Args $ArgBag -Key 'override') }
        if (-not $Apply) { $Apply = ConvertTo-LctBool -Value (Get-LctArgFrom -Args $ArgBag -Key 'apply') }
    }
    $Targets = @($Targets | Where-Object { $null -ne $_ })

    if ($interval -lt 1) {
        $null = $errors.Add('IntervalSec 必须 >= 1 秒（收到 ' + $interval + '）')
    }
    if ($duration -lt 1) { $duration = 300 }
    if ($duration -gt 3600) {
        $duration = 3600
        $null = $warnings.Add('DurationSec 上限 3600 秒，已按 3600 处理。')
    }

    # 单实例
    $existing = $script:LctWatch
    $alreadyRunning = $false
    if ($null -ne $existing) {
        $st = $existing.State
        $inv = ''
        try { $inv = [string]$existing.PowerShell.InvocationStateInfo.State } catch { $inv = '' }
        if ((-not [bool]$st.stop) -and ([string]$st.endedAt -eq '') -and (@('Completed', 'Stopped', 'Failed') -notcontains $inv)) {
            $alreadyRunning = $true
        } else {
            $script:LctWatch = $null
        }
    }
    if ($alreadyRunning) { $null = $errors.Add('已有看门狗在运行：本模块只允许单实例，请先 Stop-LctProcessWatch。') }

    $wplan = ConvertTo-LctWatchPlan -Targets $Targets -Override:$Override
    foreach ($e in @($wplan.errors)) { $null = $errors.Add($e) }

    $logPath = Get-LctWatchLogPath
    $endsAt = ''
    if (@($wplan.targets).Count -gt 0) { $endsAt = (Get-Date).AddSeconds($duration).ToString('s') }

    foreach ($t in @($wplan.targets)) {
        $null = $changes.Add((New-LctProcChangeEntry -Kind 'note' -Target ('pid=' + $t.pid + ' ' + $t.name) -Name '<process-watch>' `
                    -Before '(当前运行中)' -After '(看门狗将反复终止其复活实例)' `
                    -Note $(if ($Apply) { '' } else { '未加 -Apply，仅预览' })))
    }
    if ($Override -and (@($wplan.targets | Where-Object { $_.isCritical }).Count -gt 0)) {
        $null = $warnings.Add('看门狗目标包含关键/安全软件（已 -Override 授权）；该决定已写入审计日志。')
        Write-LctQuiet -Verb $verb -Level warn -Message 'process.watch.start 使用 -Override 监控关键目标' `
            -Data @{ targets = @($wplan.targets | Where-Object { $_.isCritical }) } | Out-Null
    }
    foreach ($t in @($wplan.targets)) {
        if ([string]::IsNullOrEmpty([string]$t.path)) { $null = $warnings.Add('目标 ' + $t.name + ' 的映像路径读取失败：身份复核只能靠进程名，存在同名误杀风险。') }
    }

    $planData = [pscustomobject][ordered]@{
        running      = $false
        applied      = $false
        intervalSec  = $interval
        durationSec  = $duration
        endsAt       = $endsAt
        targets      = @($wplan.targets)
        override     = [bool]$Override
        logPath      = $logPath
        persistence  = '仅当前进程内 runspace 循环：不装服务/不注册任务/不写自启动/不隐藏，进程退出即停'
    }

    if ($errors.Count -gt 0) {
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'process.watch.start 被拒绝' -Data @{ errors = @($errors) }
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data $planData -Log $log
    }
    if (-not $Apply) {
        $log = Write-LctQuiet -Verb $verb -Level change -Message ('预览 process.watch.start targets=' + @($wplan.targets).Count)
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data $planData -Log $log
    }

    # ---- 真正启动（当前进程内 runspace）----
    $state = [hashtable]::Synchronized(@{})
    $state.stop = $false
    $state.running = $true
    $state.kills = 0
    $state.failures = 0
    $state.skipped = 0
    $state.events = 0
    $state.startedAt = (Get-Date).ToString('s')
    $state.endedAt = ''
    $state.lastEvent = ''
    $state.lastDetail = ''
    $state.lastError = ''
    $state.intervalSec = $interval
    $state.durationSec = $duration
    $state.until = $endsAt
    $state.logPath = $logPath
    $state.allowCritical = [bool]$Override
    $state.nativeSource = $script:LctWatchNativeSource
    $state.targets = @($wplan.targets | ForEach-Object {
            @{ name = [string]$_.name; path = [string]$_.path; pid = [int]$_.pid; isCritical = [bool]$_.isCritical }
        })
    $state.owner = (Get-LctIdentityReport).user

    $rs = $null
    $ps = $null
    try {
        $rs = [runspacefactory]::CreateRunspace()
        $rs.Open()
        $ps = [powershell]::Create()
        $ps.Runspace = $rs
        $null = $ps.AddScript($script:LctWatchLoopSource).AddArgument($state)
        $handle = $ps.BeginInvoke()
    } catch {
        $null = $errors.Add('启动看门狗 runspace 失败: ' + $_.Exception.Message)
        try { if ($ps) { $ps.Dispose() } } catch { }
        try { if ($rs) { $rs.Dispose() } } catch { }
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'process.watch.start runspace 启动失败'
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data $planData -Log $log
    }

    $script:LctWatch = [pscustomobject][ordered]@{
        PowerShell = $ps; Runspace = $rs; Handle = $handle; State = $state
    }
    $planData.running = $true
    $planData.applied = $true
    $log = Write-LctQuiet -Verb $verb -Level change -Message ('已启动 process.watch.start targets=' + @($wplan.targets).Count + ' interval=' + $interval + 's duration=' + $duration + 's') `
        -Data @{ targets = @($wplan.targets); interval = $interval; duration = $duration; logPath = $logPath; override = [bool]$Override }
    return New-LctResult -Verb $verb -Applied -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data $planData -Log $log
}

function Get-LctProcessWatchStatus {
    <#
    .SYNOPSIS process.watch.status：看门狗状态（是否在跑、计数、目标、日志路径）。
    #>
    param([Alias('Args')][object]$ArgBag = $null, [switch]$Apply)
    $verb = 'process.watch.status'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $w = $script:LctWatch
    $running = $false
    $st = $null
    $inv = ''
    if ($null -ne $w) {
        $st = $w.State
        try { $inv = [string]$w.PowerShell.InvocationStateInfo.State } catch { $inv = '' }
        $running = ((-not [bool]$st.stop) -and ([string]$st.endedAt -eq '') -and (@('Completed', 'Stopped', 'Failed') -notcontains $inv))
    }
    $data = [pscustomobject][ordered]@{
        running        = $running
        hasInstance    = ($null -ne $w)
        invocationState = $inv
        startedAt      = $(if ($null -ne $st) { [string]$st.startedAt } else { '' })
        endsAt         = $(if ($null -ne $st) { [string]$st.until } else { '' })
        endedAt        = $(if ($null -ne $st) { [string]$st.endedAt } else { '' })
        intervalSec    = $(if ($null -ne $st) { [int]$st.intervalSec } else { 0 })
        durationSec    = $(if ($null -ne $st) { [int]$st.durationSec } else { 0 })
        killCount      = $(if ($null -ne $st) { [int]$st.kills } else { 0 })
        failureCount   = $(if ($null -ne $st) { [int]$st.failures } else { 0 })
        skipCount      = $(if ($null -ne $st) { [int]$st.skipped } else { 0 })
        eventCount     = $(if ($null -ne $st) { [int]$st.events } else { 0 })
        lastEvent      = $(if ($null -ne $st) { [string]$st.lastEvent } else { '' })
        lastDetail     = $(if ($null -ne $st) { [string]$st.lastDetail } else { '' })
        lastError      = $(if ($null -ne $st) { [string]$st.lastError } else { '' })
        targets        = $(if ($null -ne $st) { @($st.targets) } else { @() })
        override       = $(if ($null -ne $st) { [bool]$st.allowCritical } else { $false })
        logPath        = $(if ($null -ne $st) { [string]$st.logPath } else { (Get-LctWatchLogPath) })
        identity       = (Get-LctIdentityReport)
        persistence    = '仅当前进程内 runspace 循环；本进程退出即停（不装服务/不注册任务/不写自启动/不隐藏）'
    }
    if (-not $running) { $null = $warnings.Add('当前没有运行中的看门狗。') }
    $log = Write-LctQuiet -Verb $verb -Level info -Message ('process.watch.status running=' + $running)
    return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
}

function Stop-LctProcessWatch {
    <#
    .SYNOPSIS process.watch.stop：停止会话内看门狗（默认预览，-Apply 才停）。
    #>
    param(
        $WaitSec = 5,
        [switch]$Apply,
        [Alias('Args')][object]$ArgBag = $null
    )
    $verb = 'process.watch.stop'
    $changes = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $wait = ConvertTo-LctIntSafe -Value $WaitSec -Default 5
    if ($wait -lt 1) { $wait = 1 }
    if ($wait -gt 30) { $wait = 30 }
    if ($null -ne $ArgBag) {
        $wv = Get-LctArgFrom -Args $ArgBag -Key 'waitSec'
        if ($null -ne $wv) { $wait = ConvertTo-LctIntSafe -Value $wv -Default $wait }
        if (-not $Apply) { $Apply = ConvertTo-LctBool -Value (Get-LctArgFrom -Args $ArgBag -Key 'apply') }
    }
    $w = $script:LctWatch
    if ($null -eq $w) {
        $null = $warnings.Add('当前没有运行中的看门狗（幂等：无操作）。')
        $log = Write-LctQuiet -Verb $verb -Level info -Message 'process.watch.stop 无实例'
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject][ordered]@{
                wasRunning = $false; stopped = $false; killCount = 0
            }) -Log $log
    }
    $st = $w.State
    $invNow = ''
    try { $invNow = [string]$w.PowerShell.InvocationStateInfo.State } catch { $invNow = '' }
    $runningNow = ((-not [bool]$st.stop) -and ([string]$st.endedAt -eq '') -and (@('Completed', 'Stopped', 'Failed') -notcontains $invNow))
    if (-not $runningNow) {
        # 已结束：幂等无操作；**保留**最后一次运行的计数，让 status 仍能如实上报（下一次 Start 会清掉它）
        $null = $warnings.Add('看门狗已不在运行（幂等：无操作）；上次运行的最终计数仍可从 process.watch.status 读到。')
        $log = Write-LctQuiet -Verb $verb -Level info -Message 'process.watch.stop 实例已结束（幂等）'
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject][ordered]@{
                wasRunning = $false; stopped = $false; running = $false; killCount = [int]$st.kills; failureCount = [int]$st.failures
                endedAt = [string]$st.endedAt; targets = @($st.targets); logPath = [string]$st.logPath
            }) -Log $log
    }
    $watchIds = ((@($st.targets | ForEach-Object { $_.pid })) -join ',')
    $null = $changes.Add((New-LctProcChangeEntry -Kind 'note' -Target ('watch pid=' + $watchIds) `
                -Name '<process-watch>' -Before '(运行中)' -After '(将停止，不再重杀)' -Note $(if ($Apply) { '' } else { '未加 -Apply，仅预览' })))

    if (-not $Apply) {
        $log = Write-LctQuiet -Verb $verb -Level change -Message '预览 process.watch.stop'
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject][ordered]@{
                wasRunning = $true; stopped = $false; killCount = [int]$st.kills; failureCount = [int]$st.failures; targets = @($st.targets); logPath = [string]$st.logPath
            }) -Log $log
    }

    $st.stop = $true
    $ended = $false
    for ($i = 0; $i -lt ($wait * 10); $i++) {
        if ([string]$st.endedAt -ne '') { $ended = $true; break }
        Start-Sleep -Milliseconds 100
    }
    $inv = ''
    try { $inv = [string]$w.PowerShell.InvocationStateInfo.State } catch { $inv = '' }
    if ((-not $ended) -or ($inv -eq 'Running')) {
        try { $w.PowerShell.Stop() } catch { }
        for ($i = 0; $i -lt 30; $i++) {
            try { $inv = [string]$w.PowerShell.InvocationStateInfo.State } catch { $inv = '' }
            if ($inv -ne 'Running') { break }
            Start-Sleep -Milliseconds 100
        }
    }
    try { $w.Runspace.Dispose() } catch { }
    try { $w.PowerShell.Dispose() } catch { }
    if (-not $ended) { $null = $warnings.Add('看门狗未在等待时间内自行退出，已强制 Stop()（runspace 已释放）。') }
    # 刻意不置空 $script:LctWatch：让 status 仍能读到本次运行的最终计数（Start 会自动清掉已结束的实例）
    $null = $warnings.Add('看门狗已停止；最终计数保留在 process.watch.status 中，下次 start 会重置。')

    $log = Write-LctQuiet -Verb $verb -Level change -Message ('已停止 process.watch.stop，累计终止 ' + [int]$st.kills + ' 次') `
        -Data @{ kills = [int]$st.kills; failures = [int]$st.failures; ended = $ended; invocationState = $inv }
    return New-LctResult -Verb $verb -Applied -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject][ordered]@{
            wasRunning = $true; stopped = $true; running = $false; graceful = $ended; killCount = [int]$st.kills; failureCount = [int]$st.failures
            eventCount = [int]$st.events; targets = @($st.targets); logPath = [string]$st.logPath; endedAt = [string]$st.endedAt
        }) -Log $log
}

function Get-LctProcessWatchLog {
    <#
    .SYNOPSIS process.watch.log：读回看门狗事件日志（var\logs\process-watch-<日期>.log，JSON 行）。
    .DESCRIPTION 默认返回最近 100 行；-All（或 Limit<=0）返回全部；-Date yyyyMMdd 指定其它日期。
    #>
    param(
        [string]$Date = '',
        $Limit = 100,
        [switch]$All,
        [Alias('Args')][object]$ArgBag = $null,
        [switch]$Apply
    )
    $verb = 'process.watch.log'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $limitN = ConvertTo-LctIntSafe -Value $Limit -Default 100
    if ($null -ne $ArgBag) {
        if ([string]::IsNullOrWhiteSpace($Date)) { $Date = [string](Get-LctArgFrom -Args $ArgBag -Key 'date' -Default '') }
        $lv = Get-LctArgFrom -Args $ArgBag -Key 'limit'
        if ($null -ne $lv) { $limitN = ConvertTo-LctIntSafe -Value $lv -Default $limitN }
        if (-not $All) { $All = ConvertTo-LctBool -Value (Get-LctArgFrom -Args $ArgBag -Key 'all') }
    }
    $path = Get-LctWatchLogPath -Date $Date
    $lines = New-Object System.Collections.ArrayList
    $badLines = 0
    $exists = Test-Path -LiteralPath $path
    if ($exists) {
        $raw = @()
        try { $raw = @(Get-Content -LiteralPath $path -Encoding UTF8 -ErrorAction Stop) } catch {
            $null = $errors.Add('读取监控日志失败: ' + $_.Exception.Message)
        }
        foreach ($ln in $raw) {
            if ([string]::IsNullOrWhiteSpace($ln)) { continue }
            try {
                $null = $lines.Add(($ln | ConvertFrom-Json))
            } catch { $badLines++ }
        }
    } else {
        $null = $warnings.Add('尚未生成监控日志（该日期没有看门狗事件）: ' + $path)
    }
    $kills = 0; $fails = 0; $skips = 0; $others = 0
    foreach ($o in @($lines)) {
        $ev = [string]$o.event
        if ($ev -eq 'kill.ok') { $kills++ }
        elseif ($ev -eq 'kill.fail') { $fails++ }
        elseif ($ev -eq 'identity.skip') { $skips++ }
        else { $others++ }
    }
    $total = @($lines).Count
    $out = @($lines)
    if ((-not $All) -and ($limitN -gt 0) -and ($total -gt $limitN)) {
        $out = @($lines[($total - $limitN) .. ($total - 1)])
    }
    if ($badLines -gt 0) { $null = $warnings.Add('有 ' + $badLines + ' 行无法解析为 JSON（已跳过，未丢弃文件）。') }
    $log = Write-LctQuiet -Verb $verb -Level info -Message ('读取监控日志 ' + $path + ' 共 ' + $total + ' 行')
    return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject][ordered]@{
            path = $path; exists = [bool]$exists; total = $total; count = @($out).Count; returned = @($out)
            counts = [pscustomobject][ordered]@{ killOk = $kills; killFail = $fails; identitySkip = $skips; other = $others }
            badLines = $badLines
        }) -Log $log
}
#endregion

#region 导出：IFEO 加载阻断
function Set-LctProcessBlock {
    <#
    .SYNOPSIS process.block.set：用 IFEO Debugger 重定向让目标程序无法启动（默认预览）。
    .DESCRIPTION 写 HKLM 时同时处理原生视图与 Wow6432Node 视图；写前 New-LctBackup（记录原值或「原本不存在」）。
                 Debugger 默认指向一个刻意不存在的占位路径（<System32>\LctBlocked.exe）：目标创建即失败、不会有任何程序被运行。
                 已存在「第三方」Debugger（无本工具标记）时必须 -Override 才允许覆盖。-Hive HKCU 仅用于测试（Windows 只认 HKLM 的 IFEO）。
    #>
    param(
        [string]$Path = '',
        [string]$Reason = '',
        [Alias('Debugger')][string]$Blocker = '',
        [ValidateSet('HKLM', 'HKCU')][string]$Hive = 'HKLM',
        [switch]$Override,
        [switch]$Apply,
        [Alias('Args')][object]$ArgBag = $null
    )
    $verb = 'process.block.set'
    $changes = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $backupId = ''
    if ($null -ne $ArgBag) {
        if ([string]::IsNullOrWhiteSpace($Path)) { $Path = [string](Get-LctArgFrom -Args $ArgBag -Key 'path' -Default '') }
        if ([string]::IsNullOrWhiteSpace($Reason)) { $Reason = [string](Get-LctArgFrom -Args $ArgBag -Key 'reason' -Default '') }
        if ([string]::IsNullOrWhiteSpace($Blocker)) {
            $Blocker = [string](Get-LctArgFrom -Args $ArgBag -Key 'blocker' -Default '')
            if ([string]::IsNullOrWhiteSpace($Blocker)) { $Blocker = [string](Get-LctArgFrom -Args $ArgBag -Key 'debugger' -Default '') }
        }
        $hv = [string](Get-LctArgFrom -Args $ArgBag -Key 'hive' -Default '')
        if (-not [string]::IsNullOrWhiteSpace($hv)) { if (@('HKLM', 'HKCU') -contains $hv.ToUpperInvariant()) { $Hive = $hv.ToUpperInvariant() } }
        if (-not $Override) { $Override = ConvertTo-LctBool -Value (Get-LctArgFrom -Args $ArgBag -Key 'override') }
        if (-not $Apply) { $Apply = ConvertTo-LctBool -Value (Get-LctArgFrom -Args $ArgBag -Key 'apply') }
    }
    if ([string]::IsNullOrWhiteSpace($Path)) {
        $null = $errors.Add('缺少 path 参数：process.block.set 需要要阻断的可执行文件路径')
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'process.block.set 缺少 path'
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $null -Log $log
    }
    $exeName = ''
    try { $exeName = [string][IO.Path]::GetFileName($Path) } catch { $exeName = '' }
    if ([string]::IsNullOrWhiteSpace($exeName)) {
        $null = $errors.Add('无法从 path 解析出可执行文件名: ' + $Path)
    } elseif ($exeName -match '[\\/:*?"<>|]') {
        $null = $errors.Add('可执行文件名含非法字符: ' + $exeName)
    }
    if (-not [string]::IsNullOrWhiteSpace($Blocker) -and ($Blocker -match '[<>|]')) {
        $null = $errors.Add('Blocker 路径含非法字符: ' + $Blocker)
    }
    if ($errors.Count -gt 0) {
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'process.block.set 参数非法' -Data @{ path = $Path }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $null -Log $log
    }
    $blockerPath = $Blocker
    if ([string]::IsNullOrWhiteSpace($blockerPath)) { $blockerPath = $script:LctDefaultBlocker }
    if ([string]::IsNullOrWhiteSpace($Reason)) { $Reason = '未说明原因'; $null = $warnings.Add('未提供 -Reason：已记为「未说明原因」（后审计/回滚需要它）。') }
    $by = ''
    try { $by = [string](Get-LctIdentityReport).user } catch { $by = '' }
    if (-not ($exeName -match '(?i)\.exe$')) { $null = $warnings.Add('目标文件名不是 .exe（' + $exeName + '）：IFEO 只作用于可执行映像，请确认这是你要阻断的映像名。') }
    if ($Hive -eq 'HKCU') { $null = $warnings.Add('HKCU 视图不被 Windows 的 IFEO 机制读取，仅用于测试/演示；真正阻断必须用 HKLM。') }
    if (-not (Test-Path -LiteralPath $Path)) { $null = $warnings.Add('指定的可执行文件当前不存在（' + $Path + '）：仍按映像名 ' + $exeName + ' 写入 IFEO 项。') }
    $null = $warnings.Add('IFEO 会把 Debugger 指向刻意不存在的占位路径 ' + $blockerPath + '：目标程序将无法启动（启动方会看到错误），不会有任何程序被运行；已运行的实例不受影响，仅影响之后的新启动。')
    if (($Hive -eq 'HKLM') -and (-not (Get-LctIdentityReport).elevated)) {
        $null = $warnings.Add('写 HKLM 需要管理员权限：当前未提权，-Apply 时很可能失败（错误码 5）。')
    }

    $views = @(Get-LctIfeoViews -ExeName $exeName -Hive $Hive)
    $states = New-Object System.Collections.ArrayList
    $conflict = $false
    foreach ($v in $views) {
        $s = Get-LctIfeoViewState -View $v
        $null = $states.Add($s)
        if ($s.debuggerExists -and (-not ($s.debuggerValue -ieq $blockerPath)) -and (-not $s.byUs)) {
            $conflict = $true
            $null = $changes.Add((New-LctProcChangeEntry -Kind 'registry' -Target $s.keyPath -Name 'Debugger' `
                        -Before $s.debuggerValue -After '(拒绝：存在第三方 Debugger 值)' `
                        -Note '该 IFEO 项不是本工具设置的（无 LctBlockReason 标记）；覆盖会破坏原有的调试器配置，必须 -Override'))
        } else {
            $beforeText = '(不存在)'
            if ($s.debuggerExists) { $beforeText = $s.debuggerValue }
            $note = 'IFEO 重定向（' + $s.view + ' 视图）：目标将无法启动'
            if (-not $s.honored) { $note = $note + '；注意 HKCU 视图不被 Windows 读取' }
            $null = $changes.Add((New-LctProcChangeEntry -Kind 'registry' -Target $s.keyPath -Name 'Debugger' `
                        -Before $beforeText -After $blockerPath -Note $note))
        }
    }
    if ($conflict -and (-not $Override)) {
        $null = $errors.Add('目标映像的 IFEO 项已存在第三方 Debugger 值：默认拒绝覆盖（如确认要覆盖请加 -Override）。')
        $log = Write-LctQuiet -Verb $verb -Level warn -Message 'process.block.set 拒绝覆盖第三方 Debugger' -Data @{ exeName = $exeName }
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject][ordered]@{
                exeName = $exeName; targetPath = $Path; blocker = $blockerPath; reason = $Reason; hive = $Hive; refused = $true
                views = @($states | ForEach-Object { [pscustomobject][ordered]@{ hive = $_.hive; view = $_.view; keyPath = $_.keyPath; debuggerBefore = $_.debuggerValue; byUs = $_.byUs } })
            }) -Log $log
    }
    if ($conflict -and $Override) { $null = $warnings.Add('已 -Override：正在覆盖第三方 Debugger 值（原值已写入备份，可用 backup.restore 还原）。') }

    $planData = [pscustomobject][ordered]@{
        exeName = $exeName; targetPath = $Path; blocker = $blockerPath; reason = $Reason; hive = $Hive
        setBy = $by; views = @($states | ForEach-Object {
                [pscustomobject][ordered]@{
                    hive = $_.hive; view = $_.view; keyPath = $_.keyPath; honored = $_.honored
                    debuggerBefore = $(if ($_.debuggerExists) { $_.debuggerValue } else { '(不存在)' }); byUs = $_.byUs
                }
            })
        markers = @($script:LctBlockMarkers)
        note = 'IFEO 只影响目标程序之后的新启动；已运行的实例不受影响。秒级回滚：process.block.remove'
    }

    if (-not $Apply) {
        $log = Write-LctQuiet -Verb $verb -Level change -Message ('预览 process.block.set ' + $exeName) -Data @{ exeName = $exeName; blocker = $blockerPath; view = @($views | ForEach-Object { $_.view }) }
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data $planData -Log $log
    }

    # ---- 先备份（契约 §7.2 / §11.2 铁律 5）----
    $bk = $null
    try {
        $bk = New-LctBackup -Verb $verb -Args ([pscustomobject][ordered]@{ exeName = $exeName; path = $Path; blocker = $blockerPath; reason = $Reason; hive = $Hive }) `
            -RegistryPaths @($states | ForEach-Object { $_.keyPath })
        $backupId = [string]$bk.id
    } catch {
        $null = $errors.Add('创建备份失败，已取消写入: ' + $_.Exception.Message)
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'process.block.set 备份失败，未写入' -Data @{ exeName = $exeName }
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data $planData -Log $log
    }

    # ---- 写入（任一视图失败则整体回滚到 before）----
    $written = New-Object System.Collections.ArrayList
    $failMsg = ''
    foreach ($s in @($states)) {
        try {
            Set-LctRegStringValue -Loc $s.loc -Name 'Debugger' -Value $blockerPath
            Set-LctRegStringValue -Loc $s.loc -Name 'LctBlockReason' -Value $Reason
            Set-LctRegStringValue -Loc $s.loc -Name 'LctBlockSetAt' -Value ((Get-Date).ToString('s'))
            Set-LctRegStringValue -Loc $s.loc -Name 'LctBlockBy' -Value $by
            Set-LctRegStringValue -Loc $s.loc -Name 'LctBlockTargetPath' -Value $Path
            $null = $written.Add($s)
        } catch {
            $failMsg = ('写入 ' + $s.keyPath + ' 失败: ' + $_.Exception.Message)
            break
        }
    }
    if ([string]::IsNullOrEmpty($failMsg)) {
        foreach ($s in @($states)) {
            $chk = Get-LctRegStringValue -Loc $s.loc -Name 'Debugger'
            if ((-not $chk.exists) -or (-not ([string]$chk.value -ieq $blockerPath))) {
                $failMsg = ('写入后校验失败: ' + $s.keyPath + ' 的 Debugger 不是期望值')
                break
            }
        }
    }
    if (-not [string]::IsNullOrEmpty($failMsg)) {
        $null = $errors.Add($failMsg)
        foreach ($s in @($written)) {
            $okBack = Restore-LctIfeoView -Loc $s.loc -KeyExistedBefore ([bool]$s.keyExists) -DebuggerExistedBefore ([bool]$s.debuggerExists) -DebuggerBeforeValue ([string]$s.debuggerValue)
            if (-not $okBack) { $null = $errors.Add('回滚失败（视图 ' + $s.view + '）: ' + $s.keyPath) }
        }
        if (@($written).Count -gt 0) { $null = $warnings.Add('已把 ' + @($written).Count + ' 个视图回滚到写前状态。') }
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'process.block.set 写入失败并回滚' -Data @{ exeName = $exeName; error = $failMsg; backupId = $backupId }
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -BackupId $backupId -Data $planData -Log $log
    }

    foreach ($s in @($states)) {
        $chk = Get-LctRegStringValue -Loc $s.loc -Name 'Debugger'
        $null = $warnings.Add('已复核 ' + $s.view + ' 视图：Debugger=' + [string]$chk.value + '（' + $s.keyPath + '）')
    }
    $log = Write-LctQuiet -Verb $verb -Level change -Message ('已应用 process.block.set ' + $exeName + ' -> ' + $blockerPath) `
        -Data @{ exeName = $exeName; blocker = $blockerPath; backupId = $backupId; by = $by }
    return New-LctResult -Verb $verb -Applied -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -BackupId $backupId -Data $planData -Log $log
}

function Remove-LctProcessBlock {
    <#
    .SYNOPSIS process.block.remove：撤销 IFEO 重定向并完整回滚（默认预览，-Apply 才真删）。
    .DESCRIPTION 只删除本工具设置的重定向（有 LctBlockReason 标记）；要删第三方 Debugger 必须 -Override。
                 删完若该 IFEO 子键已空，则用 Remove-LctRegistryKeyTree 删除该键（恢复到「原本不存在」）。
    #>
    param(
        [string]$Path = '',
        [ValidateSet('Auto', 'HKLM', 'HKCU')][string]$Hive = 'Auto',
        [switch]$Override,
        [switch]$Apply,
        [Alias('Args')][object]$ArgBag = $null
    )
    $verb = 'process.block.remove'
    $changes = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $backupId = ''
    if ($null -ne $ArgBag) {
        if ([string]::IsNullOrWhiteSpace($Path)) { $Path = [string](Get-LctArgFrom -Args $ArgBag -Key 'path' -Default '') }
        $hv = [string](Get-LctArgFrom -Args $ArgBag -Key 'hive' -Default '')
        if (-not [string]::IsNullOrWhiteSpace($hv)) { if (@('AUTO', 'HKLM', 'HKCU') -contains $hv.ToUpperInvariant()) { $Hive = $hv.ToUpperInvariant() } }
        if (-not $Override) { $Override = ConvertTo-LctBool -Value (Get-LctArgFrom -Args $ArgBag -Key 'override') }
        if (-not $Apply) { $Apply = ConvertTo-LctBool -Value (Get-LctArgFrom -Args $ArgBag -Key 'apply') }
    }
    if ([string]::IsNullOrWhiteSpace($Path)) {
        $null = $errors.Add('缺少 path 参数：process.block.remove 需要要解除阻断的可执行文件路径')
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'process.block.remove 缺少 path'
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $null -Log $log
    }
    $exeName = ''
    try { $exeName = [string][IO.Path]::GetFileName($Path) } catch { $exeName = '' }
    if ([string]::IsNullOrWhiteSpace($exeName)) {
        $null = $errors.Add('无法从 path 解析出可执行文件名: ' + $Path)
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'process.block.remove 路径非法' -Data @{ path = $Path }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $null -Log $log
    }

    $views = New-Object System.Collections.ArrayList
    if (($Hive -eq 'Auto') -or ($Hive -eq 'HKLM')) { foreach ($v in @(Get-LctIfeoViews -ExeName $exeName -Hive 'HKLM')) { $null = $views.Add($v) } }
    if (($Hive -eq 'Auto') -or ($Hive -eq 'HKCU')) { foreach ($v in @(Get-LctIfeoViews -ExeName $exeName -Hive 'HKCU')) { $null = $views.Add($v) } }

    $states = New-Object System.Collections.ArrayList
    $foreign = $false
    foreach ($v in $views) {
        $s = Get-LctIfeoViewState -View $v
        $null = $states.Add($s)
        if (-not $s.debuggerExists -and -not $s.byUs) { continue }
        if ($s.debuggerExists -and (-not $s.byUs)) { $foreign = $true }
        $null = $changes.Add((New-LctProcChangeEntry -Kind 'registry' -Target $s.keyPath -Name 'Debugger' `
                    -Before $(if ($s.debuggerExists) { $s.debuggerValue } else { '(不存在)' }) -After '(删除并回滚为原本状态)' `
                    -Note $(if ($s.byUs) { '本工具设置（LctBlockReason=' + $s.markerReason + '）' } else { '第三方 Debugger 值（需 -Override）' })))
    }
    if (@($changes).Count -eq 0) { $null = $warnings.Add('这两个视图都没有 IFEO 重定向：无需操作（幂等）。') }
    $planData = [pscustomobject][ordered]@{
        exeName = $exeName; targetPath = $Path; hive = $Hive; removed = $false
        views = @($states | ForEach-Object {
                [pscustomobject][ordered]@{
                    hive = $_.hive; view = $_.view; keyPath = $_.keyPath
                    debuggerBefore = $(if ($_.debuggerExists) { $_.debuggerValue } else { '(不存在)' }); byUs = $_.byUs
                }
            })
        foreign = $foreign
    }
    if ($foreign -and (-not $Override)) {
        $null = $errors.Add('存在不是本工具设置的 IFEO Debugger 值：默认拒绝删除（如确认要删除请加 -Override）。')
        $log = Write-LctQuiet -Verb $verb -Level warn -Message 'process.block.remove 拒绝删除第三方 Debugger' -Data @{ exeName = $exeName }
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data $planData -Log $log
    }
    if (-not $Apply) {
        $log = Write-LctQuiet -Verb $verb -Level change -Message ('预览 process.block.remove ' + $exeName)
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data $planData -Log $log
    }

    # ---- 先备份（回滚留痕）----
    $bk = $null
    try {
        $bk = New-LctBackup -Verb $verb -Args ([pscustomobject][ordered]@{ exeName = $exeName; path = $Path; hive = $Hive }) `
            -RegistryPaths @($states | ForEach-Object { $_.keyPath })
        $backupId = [string]$bk.id
    } catch {
        $null = $errors.Add('创建备份失败，已取消删除: ' + $_.Exception.Message)
        $log = Write-LctQuiet -Verb $verb -Level error -Message 'process.block.remove 备份失败，未删除'
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data $planData -Log $log
    }

    $removedAny = $false
    foreach ($s in @($states)) {
        if ((-not $s.debuggerExists) -and (-not $s.byUs)) { continue }
        try {
            if ($s.debuggerExists) {
                if ($s.byUs -or $Override) {
                    $null = Remove-LctRegValueOnly -Loc $s.loc -Name 'Debugger'
                } else {
                    throw '第三方 Debugger 值未授权删除'
                }
            }
            foreach ($mn in @($script:LctBlockMarkers)) { $null = Remove-LctRegValueOnly -Loc $s.loc -Name $mn }
            $removedAny = $true
            if (Test-LctRegKeyEmpty -Loc $s.loc) {
                $null = Remove-LctRegistryKeyTree -Path $s.loc.normalized
            }
        } catch {
            $null = $errors.Add('撤销 ' + $s.keyPath + ' 失败: ' + $_.Exception.Message)
        }
    }
    # 复核：Debugger 与标记都必须消失；空键必须已删
    foreach ($s in @($states)) {
        $d2 = Get-LctRegStringValue -Loc $s.loc -Name 'Debugger'
        $m2 = Get-LctRegStringValue -Loc $s.loc -Name 'LctBlockReason'
        if ($d2.exists -and ($s.byUs -or $Override)) { $null = $errors.Add('撤销后校验失败：Debugger 仍然存在 ' + $s.keyPath) }
        if ($m2.exists) { $null = $errors.Add('撤销后校验失败：标记值 LctBlockReason 仍然存在 ' + $s.keyPath) }
    }
    $planData.removed = $removedAny
    $appliedFlag = ($Apply -and ($errors.Count -eq 0))
    $log = Write-LctQuiet -Verb $verb -Level change -Message ('已应用 process.block.remove ' + $exeName) `
        -Data @{ exeName = $exeName; removed = $removedAny; backupId = $backupId }
    return New-LctResult -Verb $verb -Applied:$appliedFlag -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -BackupId $backupId -Data $planData -Log $log
}

function Get-LctProcessBlockList {
    <#
    .SYNOPSIS process.block.list：当前 IFEO 重定向清单（本工具设置的置顶，并标出第三方项）。
    #>
    param([Alias('Args')][object]$ArgBag = $null, [switch]$Apply)
    $verb = 'process.block.list'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $roots = @(
        ('HKLM:\' + $script:LctIfeoSub),
        ('HKLM:\' + $script:LctIfeoSub32),
        ('HKCU:\' + $script:LctIfeoSub)
    )
    $items = New-Object System.Collections.ArrayList
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        $children = @()
        try { $children = @(Get-ChildItem -LiteralPath $root -ErrorAction Stop) } catch { $null = $warnings.Add('枚举失败: ' + $root + '（' + $_.Exception.Message + '）') }
        foreach ($c in $children) {
            $keyPath = [string]$c.Name
            $loc = $null
            try { $loc = ConvertTo-LctRegLoc -Path $keyPath } catch { continue }
            $d = Get-LctRegStringValue -Loc $loc -Name 'Debugger'
            $mk = Get-LctRegStringValue -Loc $loc -Name 'LctBlockReason'
            if ((-not $d.exists) -and (-not $mk.exists)) { continue }
            $setAt = Get-LctRegStringValue -Loc $loc -Name 'LctBlockSetAt'
            $setBy = Get-LctRegStringValue -Loc $loc -Name 'LctBlockBy'
            $tPath = Get-LctRegStringValue -Loc $loc -Name 'LctBlockTargetPath'
            $null = $items.Add([pscustomobject][ordered]@{
                exeName         = [string]$c.PSChildName
                keyPath         = $loc.normalized
                debugger        = [string]$d.value
                byUs            = [bool]$mk.exists
                reason          = $(if ($mk.exists) { [string]$mk.value } else { '' })
                setAt           = $(if ($setAt.exists) { [string]$setAt.value } else { '' })
                setBy           = $(if ($setBy.exists) { [string]$setBy.value } else { '' })
                targetPath      = $(if ($tPath.exists) { [string]$tPath.value } else { '' })
                view            = $(if ($loc.normalized -like '*Wow6432Node*') { 'wow6432' } else { 'native' })
                hive            = $loc.hiveName
                honored         = ($loc.hiveName -eq 'HKLM')
            })
        }
    }
    $sorted = @($items | Sort-Object -Property @{ Expression = { -not $_.byUs } }, @{ Expression = { $_.exeName } })
    $mine = @($sorted | Where-Object { $_.byUs })
    if (@($sorted).Count -gt @($mine).Count) { $null = $warnings.Add('清单含 ' + (@($sorted).Count - @($mine).Count) + ' 个**非本工具**设置的 IFEO Debugger 项（已标 byUs=false，删除需要 -Override）。') }
    $log = Write-LctQuiet -Verb $verb -Level info -Message ('IFEO 清单：本工具 ' + @($mine).Count + ' 项，合计 ' + @($sorted).Count + ' 项')
    return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject][ordered]@{
            items = $sorted; count = @($sorted).Count; byUsCount = @($mine).Count
            foreignCount = (@($sorted).Count - @($mine).Count)
            ifeoPaths = $roots
            identity = (Get-LctIdentityReport)
        }) -Log $log
}
#endregion

Export-ModuleMember -Function Get-LctProcessList, Get-LctProcessDetail, Stop-LctProcess,
    Start-LctProcessWatch, Get-LctProcessWatchStatus, Stop-LctProcessWatch, Get-LctProcessWatchLog,
    Set-LctProcessBlock, Remove-LctProcessBlock, Get-LctProcessBlockList
# ==================== END core\Processes.psm1 ====================

# ==================== core\Wdac.psm1 ====================
# =====================================================================
# LocalConfigTool - Wdac.psm1
# 职责：WDAC（Windows Defender Application Control）自管黑名单：
#       规则维护 / 策略生成 / 安全门校验 / legacy 部署 / 回滚 / 重启后验证
# 作者：task-5 (backend-wdac)
# 契约：docs\CONTRACT.md §3 Result / §7 铁律 / §10 集成约定 / §11.3 §11.5
# 导出：Get-LctWdacStatus Get-LctWdacRules Add-LctWdacRule Remove-LctWdacRule
#       New-LctWdacPolicy Test-LctWdacPolicy Deploy-LctWdacPolicy Restore-LctWdacPolicy Get-LctWdacVerify
#
# ---- 本机实测结论（2026-10-25/26，Win10 19045.6466，Windows PowerShell 5.1）----
#  1) Secure Boot=False ⇒ 未签名策略可加载；CiTool.exe 不存在 ⇒ 只能走 legacy：
#     System32\CodeIntegrity\SiPolicy.p7b，**重启才生效**（无法在线更新）。
#  2) New-CIPolicy 缺 -ScanPath 会做全盘 + 卷影扫描（实测耗时长、巨量警告、产出巨大 XML）
#     ⇒ 本模块缺 -ScanPath 直接拒绝执行。
#  3) New-CIPolicy -Level None -Deny -ScanPath <dir> 产出的 <FileRules/>、<Signers/> 都是空的
#     ⇒ 这种策略没有任何 allow 机制，本模块的安全门判为「禁止强制部署」（只允许审计）。
#  4) 官方 standalone deny 配方（MS Learn「Create App Control Deny Policy」Best Practices）：
#     以 %windir%\schemas\CodeIntegrity\ExamplePolicies\AllowAll.xml 为基底合并 deny 规则。
#     该基底含 Enabled:UMCI + <Allow FileName="*"> 且被两个签名场景引用（真 allow 机制）
#     ⇒ 本模块默认采用它；只有 AllowAll.xml 缺失时才退化成「无 allow 机制，仅可审计」的兜底基底。
#  5) Set-RuleOption 编号实测：3=Enabled:Audit Mode，6=Enabled:Unsigned System Integrity Policy，
#     9=Enabled:Advanced Boot Options Menu，10=Enabled:Boot Audit On Failure，
#     12=Required:Enforce Store Applications。
#  6) Merge-CIPolicy -Rules <New-CIPolicyRule 的对象> 在本机报类型转换错误 ⇒ 改为先用
#     New-CIPolicy -Rules 产 deny.xml，再 Merge-CIPolicy -PolicyPaths base,deny。
#  7) New-CIPolicyRule -FilePathRule <不存在的文件> 会抛异常 ⇒ 这类规则改走 XML 直写 <Deny> 元素
#     （元素形状与 ConfigCI 自己的输出一致，并统一用 ConvertFrom-CIPolicy 做 schema 校验）。
#  8) WDAC 默认对「用户可写目录里的 FilePath 规则」不生效（Runtime FilePath Rule Protection）
#     ⇒ 只告警，并在 README/结果里提示改用 hash 或 fileName。
#  9) 事件 ID（用于重启后验证）：3078/3080/3112=审计放行（would have been blocked），
#     3076/3077/3079/3081/3083/3104=实际拦截，3095-3116=策略刷新/激活。
#
# ---- 铁律 ----
#  * 默认只预览：写/部署动作没有 -Apply 时绝不落盘、绝不复制任何文件。
#  * 系统写入前必须先全量备份（var\backups\wdac-<stamp>\），并生成 revert.cmd（含 F8/WinRE 恢复步骤）。
#  * 任何删除只用 Move-LctToRecycleBin；本文件禁止出现 Remove-Item 之类的永久删除命令。
#  * 失败即拒绝（fail-closed）：无法证明安全就不允许强制部署。
#  * 不使用 Set-StrictMode；不弹窗、不交互；不使用 Write-Host（引擎 stdout 只能是最终 JSON）。
#  * 落盘文件一律 UTF-8 带 BOM；.cmd 一律纯 ASCII。
# =====================================================================

#region 依赖守卫（契约 §10.3 / §10.4）
# 规则：跨模块导入一律带 -Global；可用性以「模块是否装载成功」为准，不用 Get-Command 探测。
$script:LctLoggingModule = Join-Path $PSScriptRoot 'Logging.psm1'
if ((Test-Path -LiteralPath $script:LctLoggingModule) -and (-not (Get-Module -Name Logging))) {
    Import-Module $script:LctLoggingModule -Force -Global -ErrorAction Stop
}
$script:LctLoaded = [bool](Get-Module -Name Logging)
#endregion

#region 常量
$script:LctWdacNs = 'urn:schemas-microsoft-com:sipolicy'
$script:LctWdacOptNum = @{
    AuditMode          = 3
    UnsignedSIP        = 6
    AdvancedBootMenu   = 9
    BootAuditOnFailure = 10
}
$script:LctWdacOptName = @{
    AuditMode              = 'Enabled:Audit Mode'
    UnsignedSIP            = 'Enabled:Unsigned System Integrity Policy'
    AdvancedBootMenu       = 'Enabled:Advanced Boot Options Menu'
    BootAuditOnFailure     = 'Enabled:Boot Audit On Failure'
    UMCI                   = 'Enabled:UMCI'
    RuntimePathProtection  = 'Disabled:Runtime FilePath Rule Protection'
}
$script:LctWdacEventIds = @{
    Policy = @(3095, 3096, 3097, 3099, 3100, 3101, 3102, 3103, 3105, 3108, 3109, 3110, 3116)
    Audit  = @(3078, 3080, 3082, 3112)
    Block  = @(3076, 3077, 3079, 3081, 3083, 3104)
}
$script:LctWdacConfirm = @{
    audit   = 'I-UNDERSTAND-AUDIT'
    enforce = 'I-UNDERSTAND-ENFORCE'
}
#endregion

#region 私有：路径
function Get-LctWdacBaseDir {
    # 不用 Get-LctVarDir（那会顺带建 logs/backups 目录）：只读 getter 也要保持「不落盘」的语义
    if (-not [string]::IsNullOrWhiteSpace($env:LCT_VAR_DIR)) { $base = $env:LCT_VAR_DIR }
    else { $base = Join-Path (Get-LctToolRoot) 'var' }
    return $base
}
function Get-LctWdacRootPath { return (Join-Path (Get-LctWdacBaseDir) 'wdac') }
function Get-LctWdacStagingPath { return (Join-Path (Get-LctWdacRootPath) 'staging') }
function Get-LctWdacRulesPath { return (Join-Path (Get-LctWdacRootPath) 'rules.json') }
function Get-LctWdacHistoryPath { return (Join-Path (Get-LctWdacRootPath) 'rules-history') }
function Get-LctWdacBackupRoot { return (Join-Path (Get-LctWdacBaseDir) 'backups') }
function Get-LctWdacSystemDir { return (Join-Path $env:SystemRoot 'System32\CodeIntegrity') }
function Get-LctWdacSystemPolicyPath { return (Join-Path (Get-LctWdacSystemDir) 'SiPolicy.p7b') }
function Get-LctWdacActivePolicyDir { return (Join-Path (Get-LctWdacSystemDir) 'CiPolicies\Active') }
function Get-LctWdacAllowAllPath { return (Join-Path $env:windir 'schemas\CodeIntegrity\ExamplePolicies\AllowAll.xml') }
function Ensure-LctDir {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { $null = New-Item -ItemType Directory -Path $Path -Force }
    return $Path
}
#endregion

#region 私有：日志 / 结果 / 变更条目
function Write-LctWdacLog {
    param([string]$Verb = 'wdac', [string]$Level = 'info', [string]$Message = '', $Data = $null)
    try { return [string](Write-LctLog -Verb $Verb -Level $Level -Message $Message -Data $Data) } catch { return '' }
}
function New-LctWdacChange {
    param([string]$Target = '', [string]$Name = '', [string]$Before = '', [string]$After = '', [string]$Note = '', [string]$Kind = 'note')
    return [pscustomobject][ordered]@{ kind = $Kind; target = $Target; name = $Name; before = $Before; after = $After; note = $Note }
}
function New-LctWdacStamp {
    $chars = '0123456789abcdef'.ToCharArray()
    $r = -join (1..6 | ForEach-Object { $chars[(Get-Random -Maximum 16)] })
    return ('{0}-{1}' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), $r)
}
#endregion

#region 私有：文件 / 哈希 / 文本落盘
function Get-LctWdacFileHash {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    try { return [string](Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash } catch { return '' }
}
function Get-LctWdacFileInfo {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) {
        return [pscustomobject][ordered]@{ path = $Path; exists = $false; length = 0; sha256 = ''; lastWrite = '' }
    }
    $i = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    $len = 0; $lw = ''
    if ($null -ne $i) { if ($i -isnot [array]) { $len = [long]$i.Length; $lw = $i.LastWriteTime.ToString('s') } }
    return [pscustomobject][ordered]@{ path = $Path; exists = $true; length = $len; sha256 = (Get-LctWdacFileHash -Path $Path); lastWrite = $lw }
}
function Write-LctWdacTextBom {
    # UTF-8 带 BOM（PS 5.1 才不会把中文按 GBK 解析）
    param([Parameter(Mandatory)][string]$Path, [AllowEmptyString()][string]$Text = '')
    $enc = New-Object System.Text.UTF8Encoding($true)
    [IO.File]::WriteAllText($Path, $Text, $enc)
    return $Path
}
function Write-LctWdacTextAsciiCrlf {
    # .cmd 必须纯 ASCII + CRLF
    param([Parameter(Mandatory)][string]$Path, [AllowEmptyString()][string]$Text = '')
    $t = $Text -replace "`r?`n", "`r`n"
    $enc = New-Object System.Text.ASCIIEncoding
    [IO.File]::WriteAllText($Path, $t, $enc)
    return $Path
}
function Get-LctWdacSha256Text {
    param([AllowEmptyString()][string]$Text = '')
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $h = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)) } finally { $sha.Dispose() }
    return (($h | ForEach-Object { $_.ToString('x2') }) -join '')
}
function ConvertTo-LctWdacJson {
    param($Object, [int]$Depth = 10)
    return [string]($Object | ConvertTo-Json -Depth $Depth)
}
#endregion

#region 私有：自管规则库（var\wdac\rules.json）
function Get-LctWdacRuleStore {
    $p = Get-LctWdacRulesPath
    $rules = New-Object System.Collections.ArrayList
    $err = ''
    $exists = Test-Path -LiteralPath $p
    if ($exists) {
        try {
            $raw = Get-Content -LiteralPath $p -Raw -Encoding UTF8
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $obj = $raw | ConvertFrom-Json
                foreach ($r in @($obj.rules)) {
                    if ($null -eq $r) { continue }
                    $null = $rules.Add([pscustomobject][ordered]@{
                            id     = [string]$r.id
                            kind   = [string]$r.kind
                            value  = [string]$r.value
                            reason = [string]$r.reason
                            added  = [string]$r.added
                        })
                }
            }
        } catch { $err = $_.Exception.Message }
    }
    return [pscustomobject][ordered]@{ path = $p; exists = $exists; rules = @($rules); error = $err }
}
function Save-LctWdacRuleStore {
    # 写前把旧版本快照到 rules-history\（本工具自管状态的回滚点）
    param($Rules, [string]$Verb = 'wdac.rules', [string]$Message = '')
    $p = Get-LctWdacRulesPath
    $null = Ensure-LctDir -Path (Get-LctWdacRootPath)
    if (Test-Path -LiteralPath $p) {
        $hist = Ensure-LctDir -Path (Get-LctWdacHistoryPath)
        $snap = Join-Path $hist ('rules-' + (New-LctId -Prefix 'before') + '.json')
        Copy-Item -LiteralPath $p -Destination $snap -Force
    }
    $payload = [ordered]@{
        version = 1
        updated = (Get-Date).ToString('s')
        count   = @($Rules).Count
        rules   = @($Rules)
    }
    Write-LctWdacTextBom -Path $p -Text (ConvertTo-LctWdacJson -Object $payload -Depth 10) | Out-Null
    if ([string]::IsNullOrWhiteSpace($Message)) { $Message = "自管黑名单已更新（$(@($Rules).Count) 条）" }
    Write-LctWdacLog -Verb $Verb -Level 'change' -Message $Message -Data @{ path = $p; count = @($Rules).Count } | Out-Null
    return $p
}
function Get-LctWdacRuleId {
    param([string]$Kind, [string]$Value)
    # WDAC schema 的 RuleID 只允许 [A-Za-z0-9_] 且必须以 ID_ 开头。
    # 实测：形如 'r-path-abc123' 的 ID 会被 ConvertFrom-CIPolicy 以
    # "The 'RuleID' attribute is invalid ... according to its datatype" 拒绝。
    $h = Get-LctWdacSha256Text -Text ($Kind.ToLower() + '|' + $Value.ToLower())
    return ('ID_DENY_LCT_' + $Kind.ToUpper() + '_' + $h.Substring(0, 12).ToUpper())
}
function ConvertTo-LctWdacRuleValue {
    param([string]$Kind, [string]$Value)
    $v = ([string]$Value).Trim().Trim([char]34).Trim()
    switch ($Kind.ToLower()) {
        'path' { return ([Environment]::ExpandEnvironmentVariables($v)).Trim() }
        'filename' { return $v }
        'hash' {
            $parts = @(($v -replace '\s', '') -split ',' | Where-Object { $_ -ne '' } | ForEach-Object { $_.ToUpper() })
            return ($parts -join ',')
        }
        default { return $v }
    }
}
function Test-LctWdacCriticalPath {
    # 返回命中的原因（空串=未命中）。系统目录 / 驱动 / 启动关键组件。
    param([string]$Path)
    $raw = ([string]$Path).Trim()
    if ([string]::IsNullOrWhiteSpace($raw)) { return '' }
    $v = ([Environment]::ExpandEnvironmentVariables($raw)).Trim()
    $vl = $v.ToLower()
    if ($vl.StartsWith('\\?\')) { $vl = $vl.Substring(4) }
    $win = ([Environment]::ExpandEnvironmentVariables('%SystemRoot%')).Trim().TrimEnd('\').ToLower()
    if ($win -and ($vl -eq $win -or $vl.StartsWith($win + '\'))) { return "Windows 系统目录（$raw）" }
    foreach ($pfEnv in @('ProgramFiles', 'ProgramFiles(x86)')) {
        $pf = [Environment]::GetEnvironmentVariable($pfEnv)
        if ([string]::IsNullOrWhiteSpace($pf)) { continue }
        $wa = ((Join-Path $pf 'WindowsApps')).ToLower().TrimEnd('\')
        if ($vl -eq $wa -or $vl.StartsWith($wa + '\')) { return "WindowsApps（$raw）" }
    }
    if ($vl -match '\.sys$') { return "驱动文件 .sys（$raw）" }
    if ($vl -match '\\(ntoskrnl|hal|ci|winload|winresume|bootmgfw)\.(exe|dll)$') { return "启动关键组件（$raw）" }
    return ''
}
function Test-LctWdacCriticalName {
    # 只按文件名判断（供 fileName 类规则 / path 类规则的末段名）
    param([string]$Name)
    $n = ([string]$Name).Trim().ToLower()
    if ([string]::IsNullOrWhiteSpace($n)) { return '' }
    $rxCritical = '^(ntoskrnl|hal|ci|winload|winresume|bootmgr|winlogon|csrss|smss|services|lsass|svchost|explorer|dwm|fontdrvhost|wininit|userinit|sihost|msmpeng|nissrv|mssense|sensecncproxy|securityhealthservice|avguard|avgnt|avgwdsvc|avira[a-z0-9]*)\.(exe|dll)$'
    if ($n -match $rxCritical) { return "系统/安全关键组件（$Name）" }
    return ''
}
function Test-LctWdacRiskyName {
    param([string]$Name)
    $n = ([string]$Name).Trim().ToLower()
    if ([string]::IsNullOrWhiteSpace($n)) { return '' }
    $rx = '^(cmd|powershell|pwsh|conhost|taskmgr|mmc|regedit|msconfig|notepad|control|rundll32|regsvr32|wscript|cscript|mshta|bitsadmin|certutil)\.exe$'
    if ($n -match $rx) { return "常用管理/脚本工具（$Name）" }
    return ''
}
function Test-LctWdacUserWritablePath {
    # WDAC 默认（Runtime FilePath Rule Protection 生效时）忽略用户可写目录里的 FilePath 规则
    param([string]$Path)
    $v = ([string]$Path).Trim().ToLower()
    if ([string]::IsNullOrWhiteSpace($v)) { return '' }
    if ($v.StartsWith('\\')) { return 'UNC/网络路径' }
    foreach ($e in @('%TEMP%', '%TMP%', '%USERPROFILE%', '%LOCALAPPDATA%', '%APPDATA%', '%ProgramData%', '%PUBLIC%')) {
        $x = ([Environment]::ExpandEnvironmentVariables($e)).Trim().TrimEnd('\').ToLower()
        if ([string]::IsNullOrWhiteSpace($x) -or $x.Contains('%')) { continue }
        if ($v -eq $x -or $v.StartsWith($x + '\')) { return $e }
    }
    if ($v -match '\\users\\') { return 'Users' }
    if ($v -match '\\programdata\\') { return 'ProgramData' }
    if ($v -match '\\\$recycle\.bin\\') { return 'RecycleBin' }
    return ''
}
function Test-LctWdacRuleInput {
    # 规则输入校验：返回 @{ ok; kind; value; errors; warnings }
    param([string]$Kind, [string]$Value)
    $errors = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $k = ([string]$Kind).Trim().ToLower()
    if (@('path', 'filename', 'hash') -notcontains $k) {
        $null = $errors.Add("不支持的 -Kind：'$Kind'（只允许 path / fileName / hash）")
        return [pscustomobject][ordered]@{ ok = $false; kind = $k; value = ([string]$Value).Trim(); errors = @($errors); warnings = @($warnings) }
    }
    $raw = ([string]$Value).Trim().Trim([char]34).Trim()
    if ([string]::IsNullOrWhiteSpace($raw)) {
        $null = $errors.Add('-Value 不能为空')
        return [pscustomobject][ordered]@{ ok = $false; kind = $k; value = ''; errors = @($errors); warnings = @($warnings) }
    }
    $v = ConvertTo-LctWdacRuleValue -Kind $k -Value $raw
    if ($k -eq 'path') {
        if ($v -notmatch '^([A-Za-z]:\\|\\\\)') { $null = $errors.Add("path 类必须是完整路径（如 C:\Tools\evil.exe）或 UNC 路径，收到：'$v'") }
        if ($v -match '^[A-Za-z]:\\$') { $null = $errors.Add("拒绝把盘根目录作为 deny 目标：'$v'（FilePath 规则只接受文件）") }
        elseif (Test-Path -LiteralPath $v -PathType Container) { $null = $errors.Add("目标是目录而不是文件：'$v'（FilePath deny 规则只接受文件）") }
        elseif (-not (Test-Path -LiteralPath $v)) { $null = $warnings.Add("目标文件当前不存在：'$v'（策略仍会写入该路径规则，但对不存在的文件无实际拦截效果）") }
        $loc = Test-LctWdacCriticalPath -Path $v
        if ($loc) {
            $null = $errors.Add("拒绝：deny 规则命中系统关键位置（$loc）。拦截系统组件/驱动会导致无法启动；如确需拦截此处的恶意文件，请改用 hash 规则（不受路径门禁限制）。")
        }
        $nm = Test-LctWdacCriticalName -Name ([IO.Path]::GetFileName($v))
        if ($nm) { $null = $warnings.Add("注意：规则目标是关键组件名（$nm）。若该文件确实是系统组件，拦截它会造成系统不稳定。") }
        $rk = Test-LctWdacRiskyName -Name ([IO.Path]::GetFileName($v))
        if ($rk) { $null = $warnings.Add("注意：目标是$rk，拦截后这些工具可能无法启动。") }
    }
    elseif ($k -eq 'filename') {
        if ($v -match '[\\/:]') { $null = $errors.Add("fileName 类只接受纯文件名，不能含路径分隔符：'$v'（按完整路径拦截请用 path 类）") }
        if ($v -match '^\*$' -or $v -match '^\*\.\*$') { $null = $errors.Add("拒绝：fileName 为全通配（$v）会拦截所有程序。") }
        elseif ($v -match '^\*\.[A-Za-z0-9]+$') { $null = $errors.Add("拒绝：'$v' 会拦截该扩展名的全部程序（含系统与安全软件），风险过高；请写明具体文件名或改用 hash。") }
        elseif ($v -match '[*?]') { $null = $warnings.Add("含通配符的 fileName 规则面较宽：'$v'（建议改用具体文件名或 hash）") }
        if ($v -match '\.sys$') { $null = $errors.Add("拒绝：deny 规则命中驱动（.sys）：'$v'") }
        $nm = Test-LctWdacCriticalName -Name $v
        if ($nm) { $null = $errors.Add("拒绝：fileName 命中系统/安全关键组件（$nm）——按名字拦截会波及全系统。如确需拦截，请改用 hash 规则或具体 path。") }
        $rk = Test-LctWdacRiskyName -Name $v
        if ($rk) { $null = $warnings.Add("注意：目标是$rk，按名字拦截会让这些工具全局无法启动。") }
    }
    else {
        foreach ($h in @($v -split ',')) {
            if ([string]::IsNullOrWhiteSpace($h)) { continue }
            if ($h -notmatch '^[0-9A-F]+$') { $null = $errors.Add("hash 必须是十六进制字符串：'$h'") }
            elseif (@(32, 40, 64) -notcontains $h.Length) { $null = $errors.Add("hash 长度必须是 32/40/64 位十六进制（MD5/SHA1/SHA256），收到长度 $($h.Length)：'$h'") }
            elseif ($h.Length -eq 32) { $null = $warnings.Add("MD5（32 位）哈希强度低且 WDAC 较少使用，建议改用 SHA256（64 位）：'$h'") }
        }
        if ($v -match ',') { $null = $warnings.Add("同一规则含多个哈希：WDAC 按「任一命中即拒绝」处理。") }
    }
    return [pscustomobject][ordered]@{ ok = ($errors.Count -eq 0); kind = $k; value = $v; errors = @($errors); warnings = @($warnings) }
}
#endregion

#region 私有：策略 XML 分析（安全门的数据来源）
function Get-LctWdacPolicyAnalysis {
    param([Parameter(Mandatory)][string]$XmlPath)
    $a = [ordered]@{
        xmlPath                    = $XmlPath
        exists                     = $false
        length                     = 0
        sha256                     = ''
        parseError                 = ''
        mode                       = 'unknown'
        options                    = @()
        counts                     = [pscustomobject][ordered]@{ fileRules = 0; denyRules = 0; allowRules = 0; signers = 0; allowRefs = 0; denyRefs = 0 }
        denyRules                  = @()
        hasAllowMechanism          = $false
        allowMechanismText         = ''
        hasAuditMode               = $false
        hasAdvancedBootOptionsMenu = $false
        hasBootAuditOnFailure      = $false
        hasUnsignedSIP             = $false
        hasUMCI                    = $false
        runtimePathProtectionOn    = $true
        criticalHits               = @()
        criticalNameHits           = @()
        userWritableHits           = @()
        auditBlockers              = @()
        enforceBlockers            = @()
        canDeployAudit             = $false
        canDeployEnforce           = $false
    }
    if ([string]::IsNullOrWhiteSpace($XmlPath) -or -not (Test-Path -LiteralPath $XmlPath -PathType Leaf)) {
        $a.auditBlockers = @("策略 XML 不存在：$XmlPath")
        $a.enforceBlockers = @("策略 XML 不存在：$XmlPath")
        return [pscustomobject]$a
    }
    $a.exists = $true
    $fi = Get-LctWdacFileInfo -Path $XmlPath
    $a.length = $fi.length
    $a.sha256 = $fi.sha256
    $doc = New-Object System.Xml.XmlDocument
    try { $doc.Load($XmlPath) } catch {
        $a.parseError = $_.Exception.Message
        $a.auditBlockers = @("策略 XML 解析失败：$($a.parseError)")
        $a.enforceBlockers = @($a.auditBlockers)
        return [pscustomobject]$a
    }

    $opts = New-Object System.Collections.ArrayList
    foreach ($n in @($doc.SelectNodes("//*[local-name()='Rules']/*[local-name()='Rule']/*[local-name()='Option']"))) {
        $null = $opts.Add(([string]$n.InnerText).Trim())
    }
    $a.options = @($opts)
    $a.hasAuditMode = ($a.options -contains $script:LctWdacOptName.AuditMode)
    $a.hasAdvancedBootOptionsMenu = ($a.options -contains $script:LctWdacOptName.AdvancedBootMenu)
    $a.hasBootAuditOnFailure = ($a.options -contains $script:LctWdacOptName.BootAuditOnFailure)
    $a.hasUnsignedSIP = ($a.options -contains $script:LctWdacOptName.UnsignedSIP)
    $a.hasUMCI = ($a.options -contains $script:LctWdacOptName.UMCI)
    $a.runtimePathProtectionOn = -not ($a.options -contains $script:LctWdacOptName.RuntimePathProtection)
    $a.mode = if ($a.hasAuditMode) { 'audit' } else { 'enforce' }

    $denyNodes = @($doc.SelectNodes("//*[local-name()='FileRules']/*[local-name()='Deny']"))
    $allowNodes = @($doc.SelectNodes("//*[local-name()='FileRules']/*[local-name()='Allow' or local-name()='FileAttrib' or local-name()='FileName' or local-name()='FilePath']"))
    $signerNodes = @($doc.SelectNodes("//*[local-name()='Signers']/*"))
    $refNodes = @($doc.SelectNodes("//*[local-name()='FileRulesRef']/*[local-name()='FileRuleRef']"))

    $allowIds = @{}
    foreach ($n in $allowNodes) { $id = [string]$n.GetAttribute('ID'); if ($id) { $allowIds[$id] = $true } }
    $denyIds = @{}
    foreach ($n in $denyNodes) { $id = [string]$n.GetAttribute('ID'); if ($id) { $denyIds[$id] = $true } }
    $allowRefs = 0; $denyRefs = 0
    foreach ($r in $refNodes) {
        $rid = [string]$r.GetAttribute('RuleID')
        if ($allowIds.ContainsKey($rid)) { $allowRefs++ }
        elseif ($denyIds.ContainsKey($rid)) { $denyRefs++ }
    }
    $a.counts = [pscustomobject][ordered]@{
        fileRules  = @($doc.SelectNodes("//*[local-name()='FileRules']/*")).Count
        denyRules  = $denyNodes.Count
        allowRules = $allowNodes.Count
        signers    = $signerNodes.Count
        allowRefs  = $allowRefs
        denyRefs   = $denyRefs
    }

    $recs = New-Object System.Collections.ArrayList
    $crit = New-Object System.Collections.ArrayList
    $critWarn = New-Object System.Collections.ArrayList
    $uw = New-Object System.Collections.ArrayList
    foreach ($d in $denyNodes) {
        $attr = ''; $val = ''
        foreach ($cand in @('FilePath', 'FileName', 'Hash', 'PackageFamilyName', 'InternalName', 'FileDescription', 'ProductName')) {
            if ($d.HasAttribute($cand)) { $attr = $cand; $val = [string]$d.GetAttribute($cand); break }
        }
        $rid = [string]$d.GetAttribute('ID')
        $null = $recs.Add([pscustomobject][ordered]@{ id = $rid; attribute = $attr; value = $val })
        if ($attr -eq 'FilePath') {
            $loc = Test-LctWdacCriticalPath -Path $val
            if ($loc) { $null = $crit.Add([pscustomobject][ordered]@{ ruleId = $rid; attribute = $attr; value = $val; reason = $loc; severity = 'error' }) }
            $nm = Test-LctWdacCriticalName -Name ([IO.Path]::GetFileName($val))
            if ($nm) { $null = $critWarn.Add([pscustomobject][ordered]@{ ruleId = $rid; attribute = $attr; value = $val; reason = $nm; severity = 'warn' }) }
            if ($a.runtimePathProtectionOn) {
                $why = Test-LctWdacUserWritablePath -Path $val
                if ($why) { $null = $uw.Add([pscustomobject][ordered]@{ ruleId = $rid; value = $val; reason = "位于用户可写位置（$why）" }) }
            }
        }
        elseif ($attr -eq 'FileName') {
            $nm = Test-LctWdacCriticalName -Name $val
            if ($nm) { $null = $crit.Add([pscustomobject][ordered]@{ ruleId = $rid; attribute = $attr; value = $val; reason = $nm; severity = 'error' }) }
            if ($val -match '\.sys$') { $null = $crit.Add([pscustomobject][ordered]@{ ruleId = $rid; attribute = $attr; value = $val; reason = '驱动文件 .sys'; severity = 'error' }) }
            elseif ($val -match '[*?]') { $null = $critWarn.Add([pscustomobject][ordered]@{ ruleId = $rid; attribute = $attr; value = $val; reason = '含通配符的 fileName 规则面较宽'; severity = 'warn' }) }
        }
    }
    $a.denyRules = @($recs)
    $a.criticalHits = @($crit)
    $a.criticalNameHits = @($critWarn)
    $a.userWritableHits = @($uw)

    if ($allowRefs -gt 0) { $a.hasAllowMechanism = $true; $a.allowMechanismText = "有：$allowRefs 条 allow 文件规则被签名场景引用（Allow/FileAttrib 规则共 $($allowNodes.Count) 条）" }
    elseif ($signerNodes.Count -gt 0) { $a.hasAllowMechanism = $true; $a.allowMechanismText = "有：<Signers> 含 $($signerNodes.Count) 个签名者" }
    else { $a.hasAllowMechanism = $false; $a.allowMechanismText = '无：<Signers> 为空，且没有任何 allow 文件规则被签名场景引用' }

    $defects = New-Object System.Collections.ArrayList
    if ($denyNodes.Count -eq 0) { $null = $defects.Add('规则条数为 0：<FileRules> 里没有任何 deny 规则，部署无意义且徒增风险') }
    foreach ($h in @($crit)) { $null = $defects.Add("deny 规则命中系统关键位置：$($h.reason)") }

    $auditB = New-Object System.Collections.ArrayList
    foreach ($d in @($defects)) { $null = $auditB.Add($d) }
    if ($a.mode -ne 'audit') { $null = $auditB.Add('该策略不含 Enabled:Audit Mode（是强制模式），不能用 audit 模式部署') }

    $enfB = New-Object System.Collections.ArrayList
    foreach ($d in @($defects)) { $null = $enfB.Add($d) }
    if ($a.mode -ne 'enforce') { $null = $enfB.Add('该策略含 Enabled:Audit Mode（审计模式）：要用 enforce 部署，请先以 -Mode enforce 重新构建策略') }
    if (-not $a.hasAllowMechanism) { $null = $enfB.Add('策略没有任何 allow 机制（Signers 与 allow 文件规则引用都为空）：无法证明其余程序会被放行 ⇒ 禁止强制部署（只允许 audit）') }
    if (-not $a.hasAdvancedBootOptionsMenu) { $null = $enfB.Add('缺少 Enabled:Advanced Boot Options Menu（坏策略救命绳）⇒ 拒绝强制部署') }
    if (-not $a.hasBootAuditOnFailure) { $null = $enfB.Add('缺少 Enabled:Boot Audit On Failure（坏策略救命绳）⇒ 拒绝强制部署') }

    $a.auditBlockers = @($auditB)
    $a.enforceBlockers = @($enfB)
    $a.canDeployAudit = ($auditB.Count -eq 0)
    $a.canDeployEnforce = ($enfB.Count -eq 0)
    return [pscustomobject]$a
}
#endregion

#region 私有：ConfigCI 调用封装 / XML 直写 deny 规则
function Invoke-LctWdacTool {
    # 捕获所有输出流（含 Write-Host 走的信息流 6），保证引擎 stdout 只出现最终 JSON
    param([Parameter(Mandatory)][scriptblock]$Action)
    $lines = New-Object System.Collections.ArrayList
    $err = ''
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $Action *>&1 | ForEach-Object { $null = $lines.Add([string]$_) }
    } catch {
        $err = $_.Exception.Message
    } finally {
        $ErrorActionPreference = $prevEap
    }
    return [pscustomobject][ordered]@{ ok = [string]::IsNullOrEmpty($err); error = $err; output = @($lines) }
}
function Add-LctWdacDenyRuleToXml {
    # 把 deny 规则直写进策略 XML（<Deny> + 用户态签名场景的 <FileRuleRef>），与 ConfigCI 自己的输出同形状。
    # 完成后统一由 ConvertFrom-CIPolicy 做 schema 校验。
    param([Parameter(Mandatory)][string]$XmlPath, [Parameter(Mandatory)]$Rules)
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($XmlPath)
    $ns = $script:LctWdacNs
    $added = 0
    $fr = $doc.DocumentElement.SelectSingleNode("//*[local-name()='FileRules']")
    if ($null -eq $fr) {
        $fr = $doc.CreateElement('FileRules', $ns)
        $signers = $doc.DocumentElement.SelectSingleNode("//*[local-name()='Signers']")
        if ($null -ne $signers) { $null = $doc.DocumentElement.InsertBefore($fr, $signers) }
        else { $null = $doc.DocumentElement.AppendChild($fr) }
    }
    $scen = $doc.DocumentElement.SelectSingleNode("//*[local-name()='SigningScenario' and @Value='12']")
    if ($null -eq $scen) {
        $scens = $doc.DocumentElement.SelectSingleNode("//*[local-name()='SigningScenarios']")
        if ($null -eq $scens) { $scens = $doc.DocumentElement.AppendChild($doc.CreateElement('SigningScenarios', $ns)) }
        $scen = $doc.CreateElement('SigningScenario', $ns)
        $scen.SetAttribute('Value', '12')
        $scen.SetAttribute('ID', 'ID_SIGNINGSCENARIO_WINDOWS')
        $null = $scens.AppendChild($scen)
    }
    $ps = $scen.SelectSingleNode("*[local-name()='ProductSigners']")
    if ($null -eq $ps) { $ps = $scen.AppendChild($doc.CreateElement('ProductSigners', $ns)) }
    $refs = $ps.SelectSingleNode("*[local-name()='FileRulesRef']")
    if ($null -eq $refs) { $refs = $ps.AppendChild($doc.CreateElement('FileRulesRef', $ns)) }
    # 已存在的 deny（同属性 + 同值）不重复写
    $existing = @{}
    foreach ($d in @($doc.SelectNodes("//*[local-name()='FileRules']/*[local-name()='Deny']"))) {
        foreach ($cand in @('FilePath', 'FileName', 'Hash')) {
            if ($d.HasAttribute($cand)) { $existing[($cand + '|' + ([string]$d.GetAttribute($cand)).ToLower())] = $true; break }
        }
    }
    foreach ($r in @($Rules)) {
        if ($null -eq $r) { continue }
        $kind = ([string]$r.kind).ToLower()
        $attr = switch ($kind) { 'path' { 'FilePath' } 'filename' { 'FileName' } 'hash' { 'Hash' } default { '' } }
        if ([string]::IsNullOrEmpty($attr)) { continue }
        $val = [string]$r.value
        if ($existing.ContainsKey(($attr + '|' + $val.ToLower()))) { continue }
        $id = [string]$r.id
        if ([string]::IsNullOrWhiteSpace($id) -or ($id -notmatch '^ID_[A-Za-z0-9_]+$')) { $id = Get-LctWdacRuleId -Kind $kind -Value $val }
        $node = $doc.CreateElement('Deny', $ns)
        $node.SetAttribute('ID', $id)
        $friendly = 'LCT deny ' + $kind + ': ' + $val
        if (-not [string]::IsNullOrWhiteSpace([string]$r.reason)) { $friendly = $friendly + ' - ' + ([string]$r.reason) }
        if ($friendly.Length -gt 200) { $friendly = $friendly.Substring(0, 200) }
        $node.SetAttribute('FriendlyName', $friendly)
        $node.SetAttribute($attr, $val)
        $null = $fr.AppendChild($node)
        $ref = $doc.CreateElement('FileRuleRef', $ns)
        $ref.SetAttribute('RuleID', $id)
        $null = $refs.AppendChild($ref)
        $existing[($attr + '|' + $val.ToLower())] = $true
        $added++
    }
    $doc.Save($XmlPath)
    return $added
}
#endregion

#region 私有：文档模板
function Get-LctWdacStagingReadme {
    param($Data)
    $tpl = @'
LocalConfigTool - WDAC 黑名单策略（staging 产物说明）
================================================================
生成时间：{{TIME}}
模式：{{MODE}}   （audit = 只记录不拦截；enforce = 强制拦截）
扫描目录（-ScanPath）：{{SCAN}}
策略基底：{{BASE}}
deny 规则条数：{{RULECOUNT}}（官方工具链序列化 {{OFFICIAL}} 条 / XML 直写注入 {{DOM}} 条）
allow 机制：{{ALLOWMECH}}
策略 XML：{{XML}}
  SHA256 {{XMLSHA}}
二进制策略：{{CIP}}
  SHA256 {{CIPSHA}}
规则快照：{{RULES}}
策略 ID：{{POLICYID}}
规则选项：{{OPTIONS}}

【部署顺序（审计先落地 → 重启验证 → 再转强制）】
1) 审计部署（需管理员；UI 会要求手输 I-UNDERSTAND-AUDIT）
     Engine.ps1 -Verb wdac.deploy -Apply -ArgsFile <json>
       json: { "xmlPath": "{{XML}}", "mode": "audit", "confirmText": "I-UNDERSTAND-AUDIT" }
     等价直接调用：
       Deploy-LctWdacPolicy -XmlPath "{{XML}}" -Mode audit -ConfirmText 'I-UNDERSTAND-AUDIT' -Apply
2) 重启。本机 CiTool.exe 不存在，legacy SiPolicy.p7b 只有重启才加载。
3) 重启后验证：Engine.ps1 -Verb wdac.verify -Out json
     判定为「可安全转强制」再进第 4 步；「尚不明确 / 危险」都不要转强制。
4) 强制部署：先重新构建 enforce 策略
     New-LctWdacPolicy -Mode enforce -ScanPath "{{SCAN}}" -Apply
   再以 -Mode enforce -ConfirmText 'I-UNDERSTAND-ENFORCE' 部署（安全门会再次校验）。

【回滚】
  · 部署时会在 var\backups\wdac-<stamp>\ 下生成 revert.cmd（管理员运行，内含逐步说明）
  · 或调用：Restore-LctWdacPolicy -Stamp <stamp> -Apply（然后重启）
  · 开机失败时：连按 F8 → 高级启动选项（禁用驱动程序强制签名 / 最近一次的正确配置）；
    或用 WinRE 离线把 %SystemRoot%\System32\CodeIntegrity\SiPolicy.p7b 改名后重启。

【已知限制（务必先读）】
  1) 「用户态黑名单」的语义无法在重启前证明：策略只有重启加载后才生效。本工具只能保证产物与配置正确，
     不能保证拦截行为——必须重启后用 wdac.verify 读审计日志（3078/3080/3112=审计放行，3076/3077=实际拦截）。
  2) 没有任何 allow 机制的策略（例如只用 New-CIPolicy -Level None -Deny 生成的空策略）会被安全门
     禁止强制部署，只允许审计。
  3) WDAC 默认忽略「用户可写目录里的 FilePath 规则」（Runtime FilePath Rule Protection）
     ⇒ Desktop / Temp / Users 等位置的拦截建议改用 hash 或 fileName 规则。
  4) 未签名策略（Enabled:Unsigned System Integrity Policy）只在 Secure Boot 关闭（本机 False）时可加载。
  5) 在线更新策略（CiTool --update-policy）在本机不可用；任何变更都需要重启。
'@
    $t = $tpl
    $t = $t.Replace('{{TIME}}', [string]$Data.time)
    $t = $t.Replace('{{MODE}}', [string]$Data.mode)
    $t = $t.Replace('{{SCAN}}', [string]$Data.scanPath)
    $t = $t.Replace('{{BASE}}', [string]$Data.baseSource)
    $t = $t.Replace('{{RULECOUNT}}', [string]$Data.ruleCount)
    $t = $t.Replace('{{OFFICIAL}}', [string]$Data.officialCount)
    $t = $t.Replace('{{DOM}}', [string]$Data.domCount)
    $t = $t.Replace('{{ALLOWMECH}}', [string]$Data.allowMechanismText)
    $t = $t.Replace('{{XML}}', [string]$Data.xmlPath)
    $t = $t.Replace('{{XMLSHA}}', [string]$Data.xmlSha)
    $t = $t.Replace('{{CIP}}', [string]$Data.cipPath)
    $t = $t.Replace('{{CIPSHA}}', [string]$Data.cipSha)
    $t = $t.Replace('{{RULES}}', [string]$Data.rulesSnapshot)
    $t = $t.Replace('{{POLICYID}}', [string]$Data.policyId)
    $t = $t.Replace('{{OPTIONS}}', [string]$Data.options)
    return $t
}
function Get-LctWdacBackupReadme {
    param($Data)
    $tpl = @'
LocalConfigTool - WDAC 部署备份 / 回滚说明
================================================================
备份戳（stamp）：{{STAMP}}
备份时间：{{TIME}}
部署模式：{{MODE}}
策略来源：{{XML}}
  SHA256 {{XMLSHA}}
实际部署文件：{{TARGET}}
  SHA256 {{TARGETSHA}}
部署前的系统策略：{{PREVSIP}}
CiPolicies\Active 备份：{{ACTIVE}}
本机 CI 强制状态（部署时）：{{CI}}

【回滚步骤（任选其一）】
A. 图形方式：右键本目录下的 revert.cmd → 以管理员身份运行 → 按提示输入 YES → 重启。
B. 命令行（管理员 PowerShell）：
     Restore-LctWdacPolicy -Stamp "{{STAMP}}" -Apply
   然后重启。
C. 手动：把本目录 backup\SiPolicy.p7b 复制回
     %SystemRoot%\System32\CodeIntegrity\SiPolicy.p7b
   （若部署前本机没有该文件，则把部署后的那个文件改名或删除，使其不再被加载），然后重启。

【改完必须重启】本机 CiTool.exe 不存在，legacy SiPolicy.p7b 只有重启后才加载/卸载。

【开机失败时的离线恢复】
1) 开机过程中连按 F8，进入「高级启动选项」：
     - 选择「禁用驱动程序强制签名」或「最近一次的正确配置」进入系统，再执行上面的回滚。
2) 若进不去系统，用 Windows 安装介质或恢复分区启动到 WinRE → 疑难解答 → 命令提示符：
     注意 WinRE 下盘符可能不同（例如 D: 才是系统盘）：
       ren D:\Windows\System32\CodeIntegrity\SiPolicy.p7b SiPolicy.p7b.disabled
     然后重启。
3) 也可以先打开 F8 启动菜单以便下次更容易进入恢复界面（管理员命令行执行一次即可）：
     bcdedit /set {bootmgr} displaybootmenu yes
     bcdedit /set {current} bootmenupolicy legacy

【策略选项（救命绳）】
{{OPTIONS}}

【已知限制】
1) 「用户态黑名单」语义无法在重启前证明：只能重启后用 wdac.verify 读 CodeIntegrity 审计日志确认。
2) 未签名策略只在 Secure Boot 关闭时可加载（本机 Secure Boot={{SECUREBOOT}}）。
'@
    $t = $tpl
    $t = $t.Replace('{{STAMP}}', [string]$Data.stamp)
    $t = $t.Replace('{{TIME}}', [string]$Data.time)
    $t = $t.Replace('{{MODE}}', [string]$Data.mode)
    $t = $t.Replace('{{XML}}', [string]$Data.xmlPath)
    $t = $t.Replace('{{XMLSHA}}', [string]$Data.xmlSha)
    $t = $t.Replace('{{TARGET}}', [string]$Data.target)
    $t = $t.Replace('{{TARGETSHA}}', [string]$Data.targetSha)
    $t = $t.Replace('{{PREVSIP}}', [string]$Data.previousSiPolicy)
    $t = $t.Replace('{{ACTIVE}}', [string]$Data.activeBackup)
    $t = $t.Replace('{{CI}}', [string]$Data.ciText)
    $t = $t.Replace('{{OPTIONS}}', [string]$Data.options)
    $t = $t.Replace('{{SECUREBOOT}}', [string]$Data.secureBoot)
    return $t
}
function Get-LctWdacRevertCmd {
    # 纯 ASCII（cmd.exe 按 OEM 代码页读取；中文一律放 README.txt）
    param($Data)
    $tpl = @'
@echo off
rem ==================================================================
rem  WDAC revert helper  -  generated by LocalConfigTool (wdac.deploy)
rem  deploy time : {{TIME}}
rem  mode        : {{MODE}}
rem  This file lives inside the backup folder, so %~dp0 is that folder.
rem  Usage: right-click -> Run as administrator, then REBOOT.
rem ==================================================================
setlocal EnableExtensions
set "CI=%SystemRoot%\System32\CodeIntegrity"
set "HERE=%~dp0"
set "PREV=%HERE%backup\SiPolicy.p7b"
set "ABSENT=%HERE%backup\SiPolicy.p7b.absent"
echo This will revert the WDAC policy deployed by LocalConfigTool.
echo   mode          : {{MODE}}
echo   policy target : %CI%\SiPolicy.p7b
echo   backup folder : %HERE%
echo.
set /p CONFIRM=Type YES and press Enter to continue:
if /I not "%CONFIRM%"=="YES" goto :cancel

if exist "%PREV%" (
  echo [revert] restoring the previous SiPolicy.p7b from the backup ...
  if exist "%CI%\SiPolicy.p7b" attrib -r -s -h "%CI%\SiPolicy.p7b" 2>nul
  copy /y "%PREV%" "%CI%\SiPolicy.p7b"
  goto :done
)
if exist "%ABSENT%" (
  echo [revert] no policy file existed before deployment - disabling the deployed file ...
  if exist "%CI%\SiPolicy.p7b" attrib -r -s -h "%CI%\SiPolicy.p7b" 2>nul
  if exist "%CI%\SiPolicy.p7b" move /y "%CI%\SiPolicy.p7b" "%CI%\SiPolicy.p7b.disabled-{{STAMP}}"
  goto :done
)
echo [revert] WARNING: no backup marker found - nothing to do.
goto :done

:done
echo.
echo [revert] done. A REBOOT is required for the change to take effect.
echo.
echo Recovery steps if Windows does not boot (offline):
echo   1) Press F8 repeatedly while booting to open Advanced Boot Options,
echo      then pick "Disable Driver Signature Enforcement" or "Last Known Good".
echo   2) Or boot Windows RE (install media / recovery partition) -> Troubleshoot
echo      -> Command Prompt. Drive letters may differ there (system drive may be D:):
echo        ren D:\Windows\System32\CodeIntegrity\SiPolicy.p7b SiPolicy.p7b.disabled
echo   3) Optional boot menu aids (run once in an elevated shell):
echo        bcdedit /set {bootmgr} displaybootmenu yes
echo        bcdedit /set {current} bootmenupolicy legacy
echo.
pause
exit /b 0

:cancel
echo [revert] cancelled - nothing changed.
exit /b 1
'@
    $t = $tpl
    $t = $t.Replace('{{TIME}}', [string]$Data.time)
    $t = $t.Replace('{{MODE}}', [string]$Data.mode)
    $t = $t.Replace('{{STAMP}}', [string]$Data.stamp)
    return $t
}
#endregion

#region 公开：只读状态 / 规则清单
function Get-LctWdacStatus {
    $notes = New-Object System.Collections.ArrayList
    $elevated = $false
    try { $elevated = [bool](Test-LctElevated) } catch { $elevated = $false }

    $sb = 'Unknown'
    try { $sb = [string](Confirm-SecureBootUEFI -ErrorAction Stop) } catch { $null = $notes.Add('Secure Boot 状态无法读取（非 UEFI 或权限不足）：' + $_.Exception.Message) }

    $ciRaw = -1; $ciText = 'Unknown'; $vbsRaw = -1
    try {
        $dg = Get-CimInstance -ClassName Win32_DeviceGuard -Namespace root\Microsoft\Windows\DeviceGuard -ErrorAction Stop
        $ciRaw = [int]$dg.CodeIntegrityPolicyEnforcementStatus
        $vbsRaw = [int]$dg.VirtualizationBasedSecurityStatus
        $ciText = switch ($ciRaw) { 0 { 'Off' } 1 { 'Audit' } 2 { 'Enforced' } default { 'Unknown' } }
    } catch { $null = $notes.Add('Win32_DeviceGuard 不可用：' + $_.Exception.Message) }
    $vbsText = 'Unknown'
    switch ($vbsRaw) { 0 { $vbsText = 'Off' } 1 { $vbsText = 'EnabledNotRunning' } 2 { $vbsText = 'Running' } }

    $sysDir = Get-LctWdacSystemDir
    $si = Get-LctWdacFileInfo -Path (Get-LctWdacSystemPolicyPath)
    $active = New-Object System.Collections.ArrayList
    foreach ($f in @(Get-ChildItem -LiteralPath (Get-LctWdacActivePolicyDir) -File -Force -ErrorAction SilentlyContinue | Sort-Object Name)) {
        $null = $active.Add([pscustomobject][ordered]@{
                name   = $f.Name
                path   = $f.FullName
                length = [long]$f.Length
                sha256 = (Get-LctWdacFileHash -Path $f.FullName)
            })
    }
    $drv = Get-LctWdacFileInfo -Path (Join-Path $sysDir 'driversipolicy.p7b')
    $vbs = Get-LctWdacFileInfo -Path (Join-Path $sysDir 'VbsSiPolicy.p7b')

    $stagingXml = Join-Path (Get-LctWdacStagingPath) 'policy.xml'
    $stagingCip = Join-Path (Get-LctWdacStagingPath) 'policy.cip'
    $staging = Get-LctWdacFileInfo -Path $stagingXml
    $store = Get-LctWdacRuleStore
    if ($store.error) { $null = $notes.Add('rules.json 解析失败：' + $store.error) }

    $restart = $false; $restartReason = ''
    if ($si.exists -and $ciRaw -eq 0) {
        $restart = $true
        $restartReason = 'System32\CodeIntegrity\SiPolicy.p7b 已存在，但 CI 强制状态仍为 Off ⇒ 策略尚未生效，需重启'
    } elseif ($si.exists -and $staging.exists -and ($si.sha256 -ne (Get-LctWdacFileHash -Path $stagingCip))) {
        $restartReason = '已部署策略与 staging 产物的二进制哈希不一致（可能是部署后重新构建过；请用 wdac.verify 复核）'
    }
    if (-not (Test-Path -LiteralPath $sysDir)) { $null = $notes.Add('未找到 CodeIntegrity 目录：' + $sysDir) }

    return [pscustomobject][ordered]@{
        elevated                = $elevated
        secureBoot              = $sb
        ciEnforcement           = $ciRaw
        ciEnforcementText       = $ciText
        ciEnforced              = ($ciRaw -eq 2)
        ciToolPresent           = (Test-Path -LiteralPath (Join-Path $env:SystemRoot 'System32\CiTool.exe'))
        configCiPresent         = (Test-Path -LiteralPath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\Modules\ConfigCI\ConfigCI.psd1'))
        systemDir               = $sysDir
        systemPolicyPath        = $si.path
        systemPolicyExists      = $si.exists
        systemPolicyLength      = $si.length
        systemPolicySha256      = $si.sha256
        systemPolicyLastWrite   = $si.lastWrite
        activePolicies          = @($active)
        driverPolicy            = $drv
        vbsPolicy               = $vbs
        vbsStatus               = $vbsRaw
        vbsStatusText           = $vbsText
        stagingDir              = (Get-LctWdacStagingPath)
        stagingPolicyPath       = $staging.path
        stagingPolicyExists     = $staging.exists
        stagingPolicySha256     = $staging.sha256
        stagingCipPath          = $stagingCip
        rulesPath               = $store.path
        rulesCount              = @($store.rules).Count
        restartRequired         = $restart
        restartRequiredReason   = $restartReason
        notes                   = @($notes)
    }
}

function Get-LctWdacRules {
    # getter：返回裸数据（引擎侧用 @(...) 包成数组 → data 即规则数组）
    $store = Get-LctWdacRuleStore
    if ($store.error) { Write-LctWdacLog -Verb 'wdac.rules.list' -Level 'warn' -Message 'rules.json 解析失败' -Data @{ error = $store.error } | Out-Null }
    return @($store.rules)
}
#endregion

#region 公开：规则增删
function Add-LctWdacRule {
    param(
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][string]$Value,
        [string]$Reason = '',
        [switch]$Apply
    )
    $verb = 'wdac.rules.add'
    $changes = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList

    $chk = Test-LctWdacRuleInput -Kind $Kind -Value $Value
    foreach ($e in @($chk.errors)) { $null = $errors.Add($e) }
    foreach ($w in @($chk.warnings)) { $null = $warnings.Add($w) }
    $store = Get-LctWdacRuleStore
    if ($store.error) { $null = $errors.Add('rules.json 解析失败（请先修复或删除该文件）：' + $store.error) }
    if ($errors.Count -gt 0) {
        return New-LctResult -Verb $verb -Errors @($errors) -Warnings @($warnings) -Data ([pscustomobject][ordered]@{
                kind = $chk.kind; value = $chk.value; reason = $Reason; rulesPath = $store.path; totalCount = @($store.rules).Count
            })
    }
    $existing = $null
    foreach ($r in @($store.rules)) {
        if (([string]$r.kind).ToLower() -eq $chk.kind -and ([string]$r.value).ToLower() -eq $chk.value.ToLower()) { $existing = $r; break }
    }
    if ($null -ne $existing) {
        $null = $warnings.Add('该规则已存在，未做改动（幂等）。')
        $null = $changes.Add((New-LctWdacChange -Target $store.path -Name $chk.value -Before $chk.value -After $chk.value -Note '无变化（规则已存在）'))
        Write-LctWdacLog -Verb $verb -Level 'info' -Message '规则已存在，跳过' -Data @{ kind = $chk.kind; value = $chk.value } | Out-Null
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Data ([pscustomobject][ordered]@{
                kind = $chk.kind; value = $chk.value; reason = [string]$existing.reason; rule = $existing
                existedAlready = $true; rulesPath = $store.path; totalCount = @($store.rules).Count; applied = $false
            })
    }
    $rule = [pscustomobject][ordered]@{
        id     = (Get-LctWdacRuleId -Kind $chk.kind -Value $chk.value)
        kind   = $chk.kind
        value  = $chk.value
        reason = $Reason
        added  = (Get-Date).ToString('s')
    }
    if (-not $Apply) {
        $null = $warnings.Add('预览：未写入 rules.json。确认后请加 -Apply。')
        $null = $changes.Add((New-LctWdacChange -Target $store.path -Name $chk.value -Before '(不存在)' -After ('新增 ' + $chk.kind + ' 规则') -Note '预览'))
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Data ([pscustomobject][ordered]@{
                kind = $chk.kind; value = $chk.value; reason = $Reason; rule = $rule; existedAlready = $false
                rulesPath = $store.path; totalCount = (@($store.rules).Count + 1); applied = $false
            })
    }
    $rules = @($store.rules) + @($rule)
    $p = Save-LctWdacRuleStore -Rules $rules -Verb $verb -Message ("新增黑名单规则：" + $chk.kind + ' ' + $chk.value)
    $null = $changes.Add((New-LctWdacChange -Target $p -Name $chk.value -Before '(不存在)' -After ('新增 ' + $chk.kind + ' 规则') -Note ([string]$Reason)))
    return New-LctResult -Verb $verb -Applied -Changes @($changes) -Warnings @($warnings) -Data ([pscustomobject][ordered]@{
            kind = $chk.kind; value = $chk.value; reason = $Reason; rule = $rule; existedAlready = $false
            rulesPath = $p; totalCount = @($rules).Count; applied = $true
        })
}

function Remove-LctWdacRule {
    param(
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][string]$Value,
        [switch]$Apply
    )
    $verb = 'wdac.rules.remove'
    $changes = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $chk = Test-LctWdacRuleInput -Kind $Kind -Value $Value
    foreach ($e in @($chk.errors)) { $null = $errors.Add($e) }
    $store = Get-LctWdacRuleStore
    if ($store.error) { $null = $errors.Add('rules.json 解析失败（请先修复该文件）：' + $store.error) }
    if ($errors.Count -gt 0) {
        return New-LctResult -Verb $verb -Errors @($errors) -Data ([pscustomobject][ordered]@{
                kind = $chk.kind; value = $chk.value; removed = $null; rulesPath = $store.path; totalCount = @($store.rules).Count
            })
    }
    $hit = $null
    foreach ($r in @($store.rules)) {
        if (([string]$r.kind).ToLower() -eq $chk.kind -and ([string]$r.value).ToLower() -eq $chk.value.ToLower()) { $hit = $r; break }
    }
    if ($null -eq $hit) {
        $null = $warnings.Add('规则不存在，无需删除（幂等）。')
        $null = $changes.Add((New-LctWdacChange -Target $store.path -Name $chk.value -Before '(不存在)' -After '(不存在)' -Note '无变化'))
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Data ([pscustomobject][ordered]@{
                kind = $chk.kind; value = $chk.value; removed = $null; existed = $false; rulesPath = $store.path; totalCount = @($store.rules).Count; applied = $false
            })
    }
    if (-not $Apply) {
        $null = $warnings.Add('预览：未修改 rules.json。确认后请加 -Apply。')
        $null = $changes.Add((New-LctWdacChange -Target $store.path -Name $chk.value -Before ($chk.kind + ' 规则') -After '(移除)' -Note '预览'))
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Data ([pscustomobject][ordered]@{
                kind = $chk.kind; value = $chk.value; removed = $hit; existed = $true; rulesPath = $store.path
                totalCount = (@($store.rules).Count - 1); applied = $false
            })
    }
    $keep = New-Object System.Collections.ArrayList
    foreach ($r in @($store.rules)) {
        if (([string]$r.kind).ToLower() -eq $chk.kind -and ([string]$r.value).ToLower() -eq $chk.value.ToLower()) { continue }
        $null = $keep.Add($r)
    }
    $p = Save-LctWdacRuleStore -Rules @($keep) -Verb $verb -Message ("删除黑名单规则：" + $chk.kind + ' ' + $chk.value)
    $null = $changes.Add((New-LctWdacChange -Target $p -Name $chk.value -Before ($chk.kind + ' 规则') -After '(移除)' -Note ([string]$hit.reason)))
    return New-LctResult -Verb $verb -Applied -Changes @($changes) -Warnings @($warnings) -Data ([pscustomobject][ordered]@{
            kind = $chk.kind; value = $chk.value; removed = $hit; existed = $true; rulesPath = $p; totalCount = @($keep).Count; applied = $true
        })
}
#endregion

#region 公开：构建策略（默认 audit；-ScanPath 必填）
function New-LctWdacPolicy {
    param(
        [ValidateSet('audit', 'enforce')][string]$Mode = 'audit',
        [string]$ScanPath = '',
        [switch]$Apply
    )
    $verb = 'wdac.policy.build'
    $mode = ([string]$Mode).ToLower()
    $changes = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $staging = Get-LctWdacStagingPath
    $xmlPath = Join-Path $staging 'policy.xml'
    $cipPath = Join-Path $staging 'policy.cip'
    $readmePath = Join-Path $staging 'README.txt'
    $rulesSnap = Join-Path $staging 'rules.json'

    # ---- 1) -ScanPath 必填（缺省会全盘 + 卷影扫描）----
    $scanFull = ''
    if ([string]::IsNullOrWhiteSpace($ScanPath)) {
        $null = $errors.Add('缺少 -ScanPath：New-CIPolicy 在不指定 -ScanPath 时会做全盘 + 卷影扫描（实测耗时极长、刷出巨量警告并产出巨大 XML），本函数拒绝执行。请指定一个具体目录。')
    } elseif (-not (Test-Path -LiteralPath $ScanPath -PathType Container)) {
        $null = $errors.Add('-ScanPath 不是已存在的目录：' + $ScanPath)
    } else {
        try { $scanFull = (Resolve-Path -LiteralPath $ScanPath -ErrorAction Stop).ProviderPath } catch { $scanFull = $ScanPath }
        if ($scanFull -match '^[A-Za-z]:\\?$') { $null = $errors.Add('-ScanPath 不能是盘根目录（' + $scanFull + '）：那等于全盘扫描。请指定具体子目录。') }
    }
    if ($errors.Count -gt 0) {
        Write-LctWdacLog -Verb $verb -Level 'warn' -Message '策略构建被拒绝（参数不合规）' -Data @{ mode = $mode; scanPath = $ScanPath; errors = @($errors) } | Out-Null
        return New-LctResult -Verb $verb -Errors @($errors) -Warnings @($warnings) -Data ([pscustomobject][ordered]@{
                mode = $mode; scanPath = $ScanPath; stagingDir = $staging; xmlPath = $xmlPath; cipPath = $cipPath; applied = $false; refused = $true
            })
    }

    # ---- 2) 自管规则 ----
    $store = Get-LctWdacRuleStore
    if ($store.error) { $null = $errors.Add('rules.json 解析失败（请先修复该文件）：' + $store.error) }
    $rules = New-Object System.Collections.ArrayList
    foreach ($r in @($store.rules)) {
        $chk = Test-LctWdacRuleInput -Kind ([string]$r.kind) -Value ([string]$r.value)
        if (-not $chk.ok) {
            $null = $errors.Add('规则库含非法规则（' + [string]$r.kind + ' ' + [string]$r.value + '）：' + (@($chk.errors) -join ' / '))
            continue
        }
        $null = $rules.Add([pscustomobject][ordered]@{ id = [string]$r.id; kind = $chk.kind; value = $chk.value; reason = [string]$r.reason })
    }
    if ($errors.Count -eq 0 -and $rules.Count -eq 0) {
        $null = $errors.Add('自管黑名单当前没有规则（' + $store.path + '）：只靠 deny 规则的策略若 <FileRules> 为空就没有任何拦截语义，拒绝构建。请先 Add-LctWdacRule。')
    }
    if ($errors.Count -gt 0) {
        Write-LctWdacLog -Verb $verb -Level 'warn' -Message '策略构建被拒绝（规则库不合规）' -Data @{ errors = @($errors) } | Out-Null
        return New-LctResult -Verb $verb -Errors @($errors) -Data ([pscustomobject][ordered]@{
                mode = $mode; scanPath = $scanFull; stagingDir = $staging; xmlPath = $xmlPath; cipPath = $cipPath
                rulesPath = $store.path; rulesCount = $rules.Count; applied = $false; refused = $true
            })
    }

    # ---- 3) 预览 ----
    if (-not $Apply) {
        $null = $warnings.Add('预览：未运行 ConfigCI 工具链，staging 目录未写入任何文件。确认后请加 -Apply。')
        $null = $warnings.Add('产物将落在：' + $staging)
        $null = $changes.Add((New-LctWdacChange -Target $xmlPath -Name 'policy.xml' -Before '(旧产物/无)' -After ($mode + ' 策略（' + $rules.Count + ' 条 deny 规则）') -Note '预览'))
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Data ([pscustomobject][ordered]@{
                mode = $mode; scanPath = $scanFull; stagingDir = $staging; xmlPath = $xmlPath; cipPath = $cipPath
                rulesSnapshotPath = $rulesSnap; readmePath = $readmePath; rulesPath = $store.path
                rulesCount = $rules.Count; allowAllPath = (Get-LctWdacAllowAllPath); needRestart = $true
                restartText = '策略构建完成后需 Deploy + 重启才生效。'; applied = $false; dryRun = $true
            })
    }

    # ---- 4) 落盘构建 ----
    $null = Ensure-LctDir -Path $staging
    $build = Ensure-LctDir -Path (Join-Path $staging '_build')
    $time = (Get-Date).ToString('s')
    $baseSource = ''
    $policyPaths = @()
    $officialCount = 0
    $domCount = 0

    $allowAll = Get-LctWdacAllowAllPath
    if (Test-Path -LiteralPath $allowAll -PathType Leaf) {
        $baseXml = Join-Path $build 'base-allowall.xml'
        Copy-Item -LiteralPath $allowAll -Destination $baseXml -Force
        $policyPaths += $baseXml
        $baseSource = 'MS 官方 ' + $allowAll + '（含 Enabled:UMCI + Allow FileName="*" 且被两个签名场景引用，即官方 standalone deny 配方）'
    } else {
        $gen = Join-Path $build 'base-generated.xml'
        $r = Invoke-LctWdacTool -Action { New-CIPolicy -FilePath $gen -Level None -Deny -ScanPath $scanFull -ErrorAction Stop }
        if ((-not $r.ok) -or (-not (Test-Path -LiteralPath $gen))) {
            $null = $errors.Add('生成策略基底失败：' + $r.error + ' ' + (@($r.output) -join ' | '))
            return New-LctResult -Verb $verb -Errors @($errors) -Warnings @($warnings) -Data ([pscustomobject][ordered]@{
                    mode = $mode; scanPath = $scanFull; stagingDir = $staging; xmlPath = $xmlPath; applied = $false
                })
        }
        $policyPaths += $gen
        $baseSource = '兜底：New-CIPolicy -Level None -Deny -ScanPath（无 AllowAll.xml；该基底 <FileRules/> 与 <Signers/> 为空 ⇒ 无 allow 机制，只能审计部署）'
        $null = $warnings.Add('未找到 ' + $allowAll + '（AllowAll 官方基底）⇒ 已改用 New-CIPolicy 兜底基底；该基底没有任何 allow 机制，安全门会禁止 enforce 部署。')
    }

    # path 类规则且目标文件存在 ⇒ 走官方 New-CIPolicyRule 序列化；其余（fileName / hash / 目标不存在）⇒ XML 直写
    $official = New-Object System.Collections.ArrayList
    $dom = New-Object System.Collections.ArrayList
    foreach ($rule in @($rules)) {
        $usedOfficial = $false
        if (([string]$rule.kind -eq 'path') -and (Test-Path -LiteralPath ([string]$rule.value) -PathType Leaf)) {
            $obj = $null
            try { $obj = New-CIPolicyRule -Deny -FilePathRule ([string]$rule.value) -ErrorAction Stop } catch { $obj = $null }
            if ($null -ne $obj) {
                $null = $official.Add([pscustomobject][ordered]@{ rule = $rule; obj = $obj })
                $usedOfficial = $true
            }
        }
        if (-not $usedOfficial) { $null = $dom.Add($rule) }
    }
    if ($official.Count -gt 0) {
        $denyXml = Join-Path $build 'deny-official.xml'
        $objs = @($official | ForEach-Object { $_.obj })
        $r = Invoke-LctWdacTool -Action { New-CIPolicy -FilePath $denyXml -Rules $objs -ScanPath $scanFull -ErrorAction Stop }
        if ($r.ok -and (Test-Path -LiteralPath $denyXml)) {
            $policyPaths += $denyXml
            $officialCount = $official.Count
        } else {
            $null = $warnings.Add('官方 New-CIPolicyRule 序列化失败，已全部改为 XML 直写：' + $r.error + ' ' + (@($r.output) -join ' | '))
            foreach ($o in @($official)) { $null = $dom.Add($o.rule) }
            $officialCount = 0
        }
    }

    $merged = Join-Path $build 'merged.xml'
    $r = Invoke-LctWdacTool -Action { Merge-CIPolicy -PolicyPaths $policyPaths -OutputFilePath $merged -ErrorAction Stop }
    if ((-not $r.ok) -or (-not (Test-Path -LiteralPath $merged))) {
        $null = $errors.Add('Merge-CIPolicy 失败：' + $r.error + ' ' + (@($r.output) -join ' | '))
        return New-LctResult -Verb $verb -Errors @($errors) -Warnings @($warnings) -Data ([pscustomobject][ordered]@{
                mode = $mode; scanPath = $scanFull; stagingDir = $staging; xmlPath = $xmlPath; applied = $false
            })
    }
    Copy-Item -LiteralPath $merged -Destination $xmlPath -Force

    if ($dom.Count -gt 0) { $domCount = Add-LctWdacDenyRuleToXml -XmlPath $xmlPath -Rules @($dom) }

    # ---- 规则选项手术（救命绳 / audit 模式）----
    # 选项号来自实测：3=Audit Mode，6=Unsigned SIP，9=Advanced Boot Options Menu，10=Boot Audit On Failure
    $needAdd = New-Object System.Collections.ArrayList
    $null = $needAdd.Add([pscustomobject]@{ name = $script:LctWdacOptName.UnsignedSIP; num = $script:LctWdacOptNum.UnsignedSIP })
    $null = $needAdd.Add([pscustomobject]@{ name = $script:LctWdacOptName.AdvancedBootMenu; num = $script:LctWdacOptNum.AdvancedBootMenu })
    $null = $needAdd.Add([pscustomobject]@{ name = $script:LctWdacOptName.BootAuditOnFailure; num = $script:LctWdacOptNum.BootAuditOnFailure })
    if ($mode -eq 'audit') { $null = $needAdd.Add([pscustomobject]@{ name = $script:LctWdacOptName.AuditMode; num = $script:LctWdacOptNum.AuditMode }) }
    $optPlan = @($needAdd)
    $auditModeNum = $script:LctWdacOptNum.AuditMode
    $enforceMode = ($mode -eq 'enforce')
    $opsResult = Invoke-LctWdacTool -Action {
        $doc = New-Object System.Xml.XmlDocument
        $doc.Load($xmlPath)
        $have = @{}
        foreach ($n in @($doc.SelectNodes("//*[local-name()='Rules']/*[local-name()='Rule']/*[local-name()='Option']"))) { $have[([string]$n.InnerText).Trim()] = $true }
        foreach ($it in @($optPlan)) {
            if (-not $have.ContainsKey([string]$it.name)) { Set-RuleOption -FilePath $xmlPath -Option ([int]$it.num) -ErrorAction Stop }
        }
        if ($enforceMode) { Set-RuleOption -FilePath $xmlPath -Option $auditModeNum -Delete -ErrorAction Stop }
    }
    if (-not $opsResult.ok) { $null = $warnings.Add('Set-RuleOption 阶段报告异常：' + $opsResult.error) }

    $name = 'LCT WDAC Blacklist (' + $mode + ')'
    $idResult = Invoke-LctWdacTool -Action { Set-CIPolicyIdInfo -FilePath $xmlPath -ResetPolicyID -PolicyName $name -ErrorAction Stop }
    if (-not $idResult.ok) { $null = $warnings.Add('Set-CIPolicyIdInfo 失败（PolicyID 未重置）：' + $idResult.error) }

    $conv = Invoke-LctWdacTool -Action { ConvertFrom-CIPolicy -XmlFilePath $xmlPath -BinaryFilePath $cipPath -ErrorAction Stop }
    if ((-not $conv.ok) -or (-not (Test-Path -LiteralPath $cipPath))) {
        $null = $errors.Add('ConvertFrom-CIPolicy 失败（策略 XML 可能不符合 schema）：' + $conv.error + ' ' + (@($conv.output) -join ' | '))
    }

    # 规则快照 + README
    $snapPayload = [ordered]@{ version = 1; snapshotTime = $time; mode = $mode; scanPath = $scanFull; count = $rules.Count; rules = @($rules) }
    Write-LctWdacTextBom -Path $rulesSnap -Text (ConvertTo-LctWdacJson -Object $snapPayload -Depth 10) | Out-Null

    $analysis = Get-LctWdacPolicyAnalysis -XmlPath $xmlPath
    # 只按「本次构建的目标模式」取安全门结论：enforce 构建不该被 audit 的
    # 「策略不含 Audit Mode，不能用 audit 部署」这类模式提示判为失败（Deploy 用同一套判定）。
    $selfBlockers = @($analysis.auditBlockers)
    if ($mode -eq 'enforce') { $selfBlockers = @($analysis.enforceBlockers) }
    foreach ($b in $selfBlockers) { $null = $errors.Add('构建结果未通过安全门（' + $mode + '）：' + $b) }
    if (-not $analysis.hasAllowMechanism) {
        $null = $warnings.Add('该策略没有 allow 机制（' + $analysis.allowMechanismText + '）⇒ 禁止强制部署，只允许审计部署。')
    }
    if (@($analysis.userWritableHits).Count -gt 0) {
        $null = $warnings.Add("有 $(@($analysis.userWritableHits).Count) 条 deny FilePath 规则位于用户可写目录：WDAC 默认（Runtime FilePath Rule Protection）不会生效 ⇒ 建议改用 hash 或 fileName 规则。")
    }
    if (-not $analysis.hasUnsignedSIP) { $null = $warnings.Add('策略缺少 Enabled:Unsigned System Integrity Policy：本机 Secure Boot=False，未签名策略将无法加载。') }
    if (-not $analysis.hasUMCI) { $null = $warnings.Add('策略未启用 Enabled:UMCI：deny 规则对用户态程序的拦截可能不生效。') }

    $policyId = ''
    try {
        $d = New-Object System.Xml.XmlDocument
        $d.Load($xmlPath)
        $n = $d.SelectSingleNode("//*[local-name()='PolicyID']")
        if ($null -ne $n) { $policyId = [string]$n.InnerText }
    } catch { }

    Write-LctWdacTextBom -Path $readmePath -Text (Get-LctWdacStagingReadme -Data ([pscustomobject][ordered]@{
                time = $time; mode = $mode; scanPath = $scanFull; baseSource = $baseSource
                ruleCount = $rules.Count; officialCount = $officialCount; domCount = $domCount
                allowMechanismText = $analysis.allowMechanismText; xmlPath = $xmlPath
                xmlSha = (Get-LctWdacFileHash -Path $xmlPath); cipPath = $cipPath
                cipSha = (Get-LctWdacFileHash -Path $cipPath); rulesSnapshot = $rulesSnap
                policyId = $policyId; options = (@($analysis.options) -join ' ; ')
            })) | Out-Null

    $null = $changes.Add((New-LctWdacChange -Target $xmlPath -Name 'policy.xml' -Before '(旧产物/无)' -After ($mode + ' 策略（' + $rules.Count + ' 条 deny 规则）') -Note 'ConfigCI 构建'))
    $null = $changes.Add((New-LctWdacChange -Target $cipPath -Name 'policy.cip' -Before '(旧产物/无)' -After '二进制策略（ConvertFrom-CIPolicy）' -Note ''))
    $null = $changes.Add((New-LctWdacChange -Target $readmePath -Name 'README.txt' -Before '(旧产物/无)' -After '部署/回滚说明' -Note ''))

    Write-LctWdacLog -Verb $verb -Level 'change' -Message ('已构建 ' + $mode + ' 策略，' + $rules.Count + ' 条 deny 规则') -Data @{
        xmlPath = $xmlPath; cipPath = $cipPath; sha256 = (Get-LctWdacFileHash -Path $xmlPath); hasAllowMechanism = $analysis.hasAllowMechanism
    } | Out-Null

    return New-LctResult -Verb $verb -Applied -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject][ordered]@{
            mode = $mode; scanPath = $scanFull; baseSource = $baseSource; stagingDir = $staging; buildDir = $build
            xmlPath = $xmlPath; cipPath = $cipPath; rulesSnapshotPath = $rulesSnap; readmePath = $readmePath
            policyId = $policyId; rulesCount = $rules.Count; officialRuleCount = $officialCount; domRuleCount = $domCount
            policySha256 = (Get-LctWdacFileHash -Path $xmlPath); cipSha256 = (Get-LctWdacFileHash -Path $cipPath)
            options = @($analysis.options); hasAllowMechanism = $analysis.hasAllowMechanism; allowMechanismText = $analysis.allowMechanismText
            canDeployAudit = $analysis.canDeployAudit; canDeployEnforce = $analysis.canDeployEnforce
            enforceBlockers = @($analysis.enforceBlockers); userWritableHits = @($analysis.userWritableHits)
            needRestart = $true
            restartText = 'legacy SiPolicy.p7b 需重启才生效（本机 CiTool.exe 不存在）：部署后必须重启才能验证。'
            applied = $true
        })
}
#endregion

#region 公开：安全门
function Test-LctWdacPolicy {
    param([Parameter(Mandatory)][string]$XmlPath)
    $verb = 'wdac.policy.validate'
    $errors = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $a = Get-LctWdacPolicyAnalysis -XmlPath $XmlPath

    if (-not $a.exists) {
        $null = $errors.Add('策略 XML 不存在：' + $XmlPath)
    } elseif (-not [string]::IsNullOrEmpty($a.parseError)) {
        $null = $errors.Add('策略 XML 解析失败：' + $a.parseError)
    } else {
        # 硬门禁（任何模式都不许部署）：无规则 / 命中系统关键位置
        if ($a.counts.denyRules -eq 0) { $null = $errors.Add('规则条数为 0：<FileRules> 里没有任何 deny 规则，部署无意义且徒增风险 ⇒ 拒绝') }
        foreach ($h in @($a.criticalHits)) { $null = $errors.Add('deny 规则命中系统关键位置：' + $h.reason) }
        foreach ($h in @($a.criticalNameHits)) { $null = $warnings.Add('注意：deny 规则目标是关键组件名（' + $h.reason + '），拦截它可能造成系统不稳定。') }
        foreach ($h in @($a.userWritableHits)) {
            $null = $warnings.Add('deny FilePath 规则位于用户可写位置（' + $h.reason + '）：' + $h.value + ' —— WDAC 默认（Runtime FilePath Rule Protection）不会生效，建议改用 hash 或 fileName。')
        }
        if (-not $a.hasUnsignedSIP) { $null = $warnings.Add('缺少 Enabled:Unsigned System Integrity Policy：本机 Secure Boot=False，未签名策略将无法加载（会被静默忽略）。') }
        if ($a.hasAllowMechanism -and ($a.allowMechanismText -like '*Allow*')) { $null = $warnings.Add('策略的 allow 机制：' + $a.allowMechanismText + ' ⇒ 放行一切、仅靠 deny 规则拦截，拦截范围完全取决于 deny 规则是否命中。') }

        $lifeSavers = @()
        if (-not $a.hasAdvancedBootOptionsMenu) { $lifeSavers += '缺少 Enabled:Advanced Boot Options Menu（坏策略救命绳）' }
        if (-not $a.hasBootAuditOnFailure) { $lifeSavers += '缺少 Enabled:Boot Audit On Failure（坏策略救命绳）' }

        if ($a.mode -eq 'enforce') {
            # 强制意图：allow 机制 + 两条救命绳一律进 errors（硬拒绝）
            if (-not $a.hasAllowMechanism) {
                $null = $errors.Add('策略没有任何 allow 机制（' + $a.allowMechanismText + '）：无法证明其余程序会被放行 ⇒ 禁止强制部署（只允许 audit）')
            }
            foreach ($ls in $lifeSavers) { $null = $errors.Add($ls + ' ⇒ 拒绝强制部署') }
        } else {
            # 审计模式：不拦审计部署，但把「不可转强制」的原因显式说出来
            if (-not $a.hasAllowMechanism) {
                $null = $warnings.Add('策略没有任何 allow 机制（' + $a.allowMechanismText + '）：仅允许审计部署，禁止转强制。')
            }
            foreach ($ls in $lifeSavers) { $null = $warnings.Add($ls + '：转强制前必须补上。') }
        }
    }

    $data = [pscustomobject][ordered]@{
        xmlPath                    = $a.xmlPath
        exists                     = $a.exists
        sha256                     = $a.sha256
        parseError                 = $a.parseError
        mode                       = $a.mode
        counts                     = $a.counts
        options                    = @($a.options)
        denyRules                  = @($a.denyRules)
        hasAllowMechanism          = $a.hasAllowMechanism
        allowMechanismText         = $a.allowMechanismText
        hasAuditMode               = $a.hasAuditMode
        hasAdvancedBootOptionsMenu = $a.hasAdvancedBootOptionsMenu
        hasBootAuditOnFailure      = $a.hasBootAuditOnFailure
        hasUnsignedSIP             = $a.hasUnsignedSIP
        hasUMCI                    = $a.hasUMCI
        runtimePathProtectionOn    = $a.runtimePathProtectionOn
        criticalHits               = @($a.criticalHits)
        userWritableHits           = @($a.userWritableHits)
        auditBlockers              = @($a.auditBlockers)
        enforceBlockers            = @($a.enforceBlockers)
        canDeployAudit             = $a.canDeployAudit
        canDeployEnforce           = $a.canDeployEnforce
    }
    Write-LctWdacLog -Verb $verb -Level 'info' -Message ('安全门校验 ' + $XmlPath) -Data @{
        mode = $a.mode; denyRules = $a.counts.denyRules; hasAllowMechanism = $a.hasAllowMechanism
        canDeployAudit = $a.canDeployAudit; canDeployEnforce = $a.canDeployEnforce; errors = @($errors)
    } | Out-Null
    return New-LctResult -Verb $verb -Errors @($errors) -Warnings @($warnings) -Data $data
}
#endregion

#region 公开：部署（legacy SiPolicy.p7b）
function Deploy-LctWdacPolicy {
    param(
        [Parameter(Mandatory)][string]$XmlPath,
        [ValidateSet('audit', 'enforce')][string]$Mode = 'audit',
        [string]$ConfirmText = '',
        [switch]$Apply
    )
    $verb = 'wdac.deploy'
    $mode = ([string]$Mode).ToLower()
    $changes = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $staging = Get-LctWdacStagingPath
    $target = Get-LctWdacSystemPolicyPath
    $expect = [string]$script:LctWdacConfirm[$mode]
    $stamp = ''
    $backupDir = ''
    $revertCmd = ''

    # ---- 1) 安全门（先于任何文件操作）----
    $a = Get-LctWdacPolicyAnalysis -XmlPath $XmlPath
    $blockers = @()
    if ($mode -eq 'enforce') { $blockers = @($a.enforceBlockers) } else { $blockers = @($a.auditBlockers) }
    foreach ($b in $blockers) { $null = $errors.Add('安全门拒绝（' + $mode + '）：' + $b) }

    # ---- 2) confirm 文本（必须精确匹配；此前不得复制任何文件）----
    if ($ConfirmText -ne $expect) {
        $got = if ([string]::IsNullOrEmpty($ConfirmText)) { '(空)' } else { "'$ConfirmText'" }
        $null = $errors.Add("确认文本不正确：$mode 部署必须精确输入 -ConfirmText '$expect'（区分大小写），收到 $got。本次未备份、未复制、未改动任何文件。")
    }

    if ($errors.Count -gt 0) {
        Write-LctWdacLog -Verb $verb -Level 'warn' -Message '部署被拒绝（安全门或确认文本）' -Data @{ mode = $mode; xmlPath = $XmlPath; errors = @($errors) } | Out-Null
        return New-LctResult -Verb $verb -Errors @($errors) -Warnings @($warnings) -Data ([pscustomobject][ordered]@{
                mode = $mode; xmlPath = $XmlPath; applied = $false; requireRestart = $true; needRestart = $true
                requiredConfirmText = $expect; backupDir = ''; backupStamp = ''; backupId = ''; revertCmdPath = ''
                targetPolicyPath = $target; canDeployAudit = $a.canDeployAudit; canDeployEnforce = $a.canDeployEnforce
                auditBlockers = @($a.auditBlockers); enforceBlockers = @($a.enforceBlockers)
                restartText = '本次未部署，无重启要求。'
            })
    }

    # ---- 3) 预览（不备份、不复制）----
    if (-not $Apply) {
        $null = $warnings.Add('预览：未创建备份、未复制任何文件。确认后请加 -Apply。')
        $null = $changes.Add((New-LctWdacChange -Target $target -Name 'SiPolicy.p7b' -Before '(现有策略)' -After ($mode + ' 策略：' + $XmlPath) -Note '预览'))
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Data ([pscustomobject][ordered]@{
                mode = $mode; xmlPath = $XmlPath; applied = $false; requireRestart = $true; needRestart = $true
                requiredConfirmText = $expect; backupDir = ''; backupStamp = ''; backupId = ''; revertCmdPath = ''
                targetPolicyPath = $target; xmlSha256 = $a.sha256
                canDeployAudit = $a.canDeployAudit; canDeployEnforce = $a.canDeployEnforce
                restartText = 'legacy SiPolicy.p7b 需重启才生效（本机 CiTool.exe 不存在）。'
                recoverySteps = @('F8 → 高级启动选项 → 禁用驱动程序强制签名 / 最近一次的正确配置', 'WinRE 离线：重命名 %SystemRoot%\System32\CodeIntegrity\SiPolicy.p7b 后重启')
                dryRun = $true
            })
    }

    # ---- 4) 提权检查 ----
    $elevated = $false
    try { $elevated = [bool](Test-LctElevated) } catch { $elevated = $false }
    if (-not $elevated) {
        $null = $errors.Add('部署需要管理员权限（当前进程未提权）。未创建备份、未改动任何文件。')
        return New-LctResult -Verb $verb -Errors @($errors) -Warnings @($warnings) -Data ([pscustomobject][ordered]@{
                mode = $mode; xmlPath = $XmlPath; applied = $false; elevated = $false; requireRestart = $true; needRestart = $true
                requiredConfirmText = $expect; backupDir = ''; backupStamp = ''; backupId = ''; revertCmdPath = ''; targetPolicyPath = $target
            })
    }

    # ---- 5) 全量备份 + revert.cmd ----
    $stamp = New-LctWdacStamp
    $backupDir = Ensure-LctDir -Path (Join-Path (Get-LctWdacBackupRoot) ('wdac-' + $stamp))
    $bkFiles = Ensure-LctDir -Path (Join-Path $backupDir 'backup')
    $prevSi = Get-LctWdacFileInfo -Path $target
    $prevText = ''
    if ($prevSi.exists) {
        Copy-Item -LiteralPath $target -Destination (Join-Path $bkFiles 'SiPolicy.p7b') -Force
        $prevText = $prevSi.path + "（$($prevSi.length) 字节，SHA256 $($prevSi.sha256)）"
    } else {
        Write-LctWdacTextAsciiCrlf -Path (Join-Path $bkFiles 'SiPolicy.p7b.absent') -Text $target | Out-Null
        $prevText = '部署前本机没有 ' + $target
    }
    $activeBackupText = '(无文件)'
    $activeDir = Get-LctWdacActivePolicyDir
    $activeFiles = @(Get-ChildItem -LiteralPath $activeDir -File -Force -ErrorAction SilentlyContinue)
    if ($activeFiles.Count -gt 0) {
        $destActive = Ensure-LctDir -Path (Join-Path $bkFiles 'CiPolicies-Active')
        foreach ($f in $activeFiles) { Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $destActive $f.Name) -Force }
        $activeBackupText = "$($activeFiles.Count) 个文件 → " + $destActive
    }
    # 目录清单（审计用；只读，不复制）
    $manifest = New-Object System.Collections.ArrayList
    foreach ($f in @(Get-ChildItem -LiteralPath (Get-LctWdacSystemDir) -Recurse -File -Force -ErrorAction SilentlyContinue | Sort-Object FullName)) {
        $null = $manifest.Add([pscustomobject][ordered]@{
                rel = $f.FullName.Substring((Get-LctWdacSystemDir).Length)
                length = [long]$f.Length
                sha256 = (Get-LctWdacFileHash -Path $f.FullName)
                lastWrite = $f.LastWriteTime.ToString('s')
            })
    }

    # revert.cmd（纯 ASCII）+ README.txt（UTF-8 BOM）
    $revertCmd = Write-LctWdacTextAsciiCrlf -Path (Join-Path $backupDir 'revert.cmd') -Text (Get-LctWdacRevertCmd -Data ([pscustomobject][ordered]@{ time = (Get-Date).ToString('s'); mode = $mode; stamp = $stamp }))
    $readmePath = Join-Path $backupDir 'README.txt'

    # 目标二进制：由已校验的 XML 现场转换，保证「部署的二进制 = 校验过的 XML」
    $deployCip = Join-Path $staging ('deploy-' + $stamp + '.cip')
    $conv = Invoke-LctWdacTool -Action { ConvertFrom-CIPolicy -XmlFilePath $XmlPath -BinaryFilePath $deployCip -ErrorAction Stop }
    $deploySha = Get-LctWdacFileHash -Path $deployCip
    if ((-not $conv.ok) -or [string]::IsNullOrEmpty($deploySha)) {
        $null = $errors.Add('把已校验的 XML 转成二进制策略失败：' + $conv.error + ' ' + (@($conv.output) -join ' | '))
    }

    $secureBoot = 'Unknown'
    try { $secureBoot = [string](Confirm-SecureBootUEFI -ErrorAction Stop) } catch { }
    $ciText = 'Unknown'
    try {
        $dg = Get-CimInstance -ClassName Win32_DeviceGuard -Namespace root\Microsoft\Windows\DeviceGuard -ErrorAction Stop
        $ciText = switch ([int]$dg.CodeIntegrityPolicyEnforcementStatus) { 0 { 'Off' } 1 { 'Audit' } 2 { 'Enforced' } default { 'Unknown' } }
    } catch { }

    Write-LctWdacTextBom -Path $readmePath -Text (Get-LctWdacBackupReadme -Data ([pscustomobject][ordered]@{
                stamp = $stamp; time = (Get-Date).ToString('s'); mode = $mode; xmlPath = $XmlPath; xmlSha = $a.sha256
                target = $target; targetSha = $deploySha; previousSiPolicy = $prevText; activeBackup = $activeBackupText
                ciText = $ciText; options = (@($a.options) -join ' ; '); secureBoot = $secureBoot
            })) | Out-Null

    if ($errors.Count -gt 0) {
        Write-LctWdacLog -Verb $verb -Level 'error' -Message '部署准备阶段失败（未复制策略文件）' -Data @{ errors = @($errors); backupDir = $backupDir } | Out-Null
        return New-LctResult -Verb $verb -Errors @($errors) -Warnings @($warnings) -BackupId ('wdac-' + $stamp) -Data ([pscustomobject][ordered]@{
                mode = $mode; xmlPath = $XmlPath; applied = $false; backupDir = $backupDir; backupStamp = $stamp
                backupId = 'wdac-' + $stamp; revertCmdPath = $revertCmd; readmePath = $readmePath; targetPolicyPath = $target
                needRestart = $true; requireRestart = $true; requiredConfirmText = $expect
            })
    }

    # 写权限探测（创建 + 回收站，不留残余）
    $writable = $false
    try {
        $probe = Join-Path (Get-LctWdacSystemDir) ('.lct-write-probe-' + $stamp + '.tmp')
        Write-LctWdacTextAsciiCrlf -Path $probe -Text 'probe'
        $writable = (Test-Path -LiteralPath $probe)
        $null = Move-LctToRecycleBin -Path $probe
    } catch {
        $writable = $false
        $null = $warnings.Add('写入探测异常：' + $_.Exception.Message)
    }
    if (-not $writable) {
        $null = $errors.Add('无法写入 ' + (Get-LctWdacSystemDir) + '：请确认以管理员（或 SYSTEM）身份运行，且该目录无额外 ACL/占用保护。本次未部署策略（备份与 revert.cmd 已保留）。')
        return New-LctResult -Verb $verb -Errors @($errors) -Warnings @($warnings) -BackupId ('wdac-' + $stamp) -Data ([pscustomobject][ordered]@{
                mode = $mode; xmlPath = $XmlPath; applied = $false; backupDir = $backupDir; backupStamp = $stamp
                backupId = 'wdac-' + $stamp; revertCmdPath = $revertCmd; readmePath = $readmePath; targetPolicyPath = $target
                needRestart = $true; requireRestart = $true; requiredConfirmText = $expect
            })
    }

    # ---- 6) 部署 ----
    $copied = $false
    try {
        Copy-Item -LiteralPath $deployCip -Destination $target -Force
        if (Test-Path -LiteralPath $target) { attrib.exe -r -s -h $target 2>$null | Out-Null }
        $copied = $true
    } catch {
        $null = $errors.Add('复制策略到 ' + $target + ' 失败：' + $_.Exception.Message)
    }
    if ($copied) {
        $newSha = Get-LctWdacFileHash -Path $target
        if ($newSha -ne $deploySha) {
            $null = $errors.Add('部署后哈希校验不一致（期望 ' + $deploySha + '，实际 ' + $newSha + '）⇒ 已尝试回滚。')
            try {
                if ($prevSi.exists) { Copy-Item -LiteralPath (Join-Path $bkFiles 'SiPolicy.p7b') -Destination $target -Force }
                else { $null = Move-LctToRecycleBin -Path $target }
            } catch { $null = $warnings.Add('回滚失败，请手工用 revert.cmd 处理：' + $_.Exception.Message) }
        }
    }

    # meta.json（与 Backup 模块同形的可读元数据 + wdac 段）
    $meta = [ordered]@{
        id = 'wdac-' + $stamp; verb = $verb; created = (Get-Date).ToString('s')
        user = "$env:USERDOMAIN\$env:USERNAME"; elevated = $elevated
        args = [ordered]@{ mode = $mode; xmlPath = $XmlPath; confirmText = '(provided)' }
        registryPaths = @(); hasAccountState = $false
        files = @((Join-Path $bkFiles 'SiPolicy.p7b'), (Join-Path $bkFiles 'SiPolicy.p7b.absent'), $revertCmd, $readmePath, $deployCip)
        notes = @('备份目录：backup\（部署前的 SiPolicy.p7b 或 .absent 标记、CiPolicies\Active 全量副本）')
        wdac = [ordered]@{
            stamp = $stamp; mode = $mode; targetPolicyPath = $target; xmlPath = $XmlPath
            xmlSha256 = $a.sha256; deployedCip = $deployCip; deployedSha256 = $deploySha
            previousSystemPolicy = [ordered]@{ exists = $prevSi.exists; path = $prevSi.path; length = $prevSi.length; sha256 = $prevSi.sha256 }
            activePolicies = @($activeFiles | ForEach-Object { $_.Name })
            secureBoot = $secureBoot; ciEnforcement = $ciText
        }
    }
    Write-LctWdacTextBom -Path (Join-Path $backupDir 'meta.json') -Text (ConvertTo-LctWdacJson -Object $meta -Depth 10) | Out-Null
    Write-LctWdacTextBom -Path (Join-Path $backupDir 'manifest-before.json') -Text (ConvertTo-LctWdacJson -Object ([ordered]@{ dir = (Get-LctWdacSystemDir); takenAt = (Get-Date).ToString('s'); files = @($manifest) }) -Depth 10) | Out-Null

    $null = $changes.Add((New-LctWdacChange -Target $backupDir -Name 'backup' -Before '(部署前状态)' -After ('wdac-' + $stamp) -Note '全量备份 + revert.cmd'))
    if ($errors.Count -eq 0) { $null = $changes.Add((New-LctWdacChange -Target $target -Name 'SiPolicy.p7b' -Before $prevText -After ($mode + ' 策略（SHA256 ' + $deploySha + '）') -Note 'legacy 单策略路径')) }

    $null = $warnings.Add('需重启生效：本机 CiTool.exe 不存在，legacy SiPolicy.p7b 只有重启后才加载。')
    $null = $warnings.Add('恢复：运行 ' + $revertCmd + '（管理员，含逐步说明），或 Restore-LctWdacPolicy -Stamp ' + $stamp + ' -Apply，然后重启。')
    $recoverySteps = @(
        '重启后先跑 wdac.verify：判定「可安全转强制」才继续转强制。',
        '开机失败时连按 F8 → 高级启动选项 → 禁用驱动程序强制签名 或 最近一次的正确配置。',
        '进不去系统时用 WinRE → 命令提示符：ren <系统盘>:\Windows\System32\CodeIntegrity\SiPolicy.p7b SiPolicy.p7b.disabled（WinRE 下盘符可能不同）。'
    )
    foreach ($s in $recoverySteps) { $null = $warnings.Add($s) }

    Write-LctWdacLog -Verb $verb -Level 'change' -Message ('已部署 ' + $mode + ' 策略到 ' + $target + '（需重启生效）') -Data @{
        stamp = $stamp; backupDir = $backupDir; deployedSha256 = $deploySha; errors = @($errors)
    } | Out-Null

    return New-LctResult -Verb $verb -Applied:($errors.Count -eq 0) -Changes @($changes) -Warnings @($warnings) -Errors @($errors) `
        -BackupId ('wdac-' + $stamp) -Data ([pscustomobject][ordered]@{
            mode = $mode; xmlPath = $XmlPath; xmlSha256 = $a.sha256
            applied = ($errors.Count -eq 0); elevated = $elevated
            backupDir = $backupDir; backupStamp = $stamp; backupId = 'wdac-' + $stamp
            revertCmdPath = $revertCmd; readmePath = $readmePath; manifestPath = (Join-Path $backupDir 'manifest-before.json')
            targetPolicyPath = $target; deployedCipPath = $deployCip; deployedSha256 = $deploySha
            previousSystemPolicy = [pscustomobject][ordered]@{ exists = $prevSi.exists; path = $prevSi.path; length = $prevSi.length; sha256 = $prevSi.sha256 }
            needRestart = $true; requireRestart = $true; restartText = '需重启生效：legacy SiPolicy.p7b 只在重启时加载（CiTool.exe 不存在，无法在线更新）。'
            recoverySteps = $recoverySteps; restoreCommandHint = 'Restore-LctWdacPolicy -Stamp ' + $stamp + ' -Apply'
            requiredConfirmText = $expect; canDeployAudit = $a.canDeployAudit; canDeployEnforce = $a.canDeployEnforce
            options = @($a.options)
        })
}
#endregion

#region 公开：回滚
function Restore-LctWdacPolicy {
    param([Parameter(Mandatory)][string]$Stamp, [switch]$Apply)
    $verb = 'wdac.revert'
    $changes = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $target = Get-LctWdacSystemPolicyPath
    $root = Get-LctWdacBackupRoot

    $dir = ''
    if (-not [string]::IsNullOrWhiteSpace($Stamp) -and (Test-Path -LiteralPath $Stamp -PathType Container)) {
        $dir = (Resolve-Path -LiteralPath $Stamp -ErrorAction Stop).ProviderPath
    } else {
        foreach ($cand in @((Join-Path $root $Stamp), (Join-Path $root ('wdac-' + $Stamp)))) {
            if (Test-Path -LiteralPath $cand -PathType Container) { $dir = $cand; break }
        }
    }
    if ([string]::IsNullOrEmpty($dir)) {
        $avail = @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'wdac-*' } | Sort-Object Name -Descending | ForEach-Object { $_.Name })
        $listText = if (@($avail).Count -gt 0) { @($avail) -join ', ' } else { '(无)' }
        $null = $errors.Add("备份不存在：'$Stamp'（在 $root 下找不到该备份目录）。现有 wdac 备份：$listText")
        Write-LctWdacLog -Verb $verb -Level 'warn' -Message '回滚被拒绝：备份不存在' -Data @{ stamp = $Stamp; backupRoot = $root } | Out-Null
        return New-LctResult -Verb $verb -Errors @($errors) -Data ([pscustomobject][ordered]@{
                stamp = $Stamp; backupDir = ''; exists = $false; applied = $false; availableStamps = @($avail)
            })
    }

    $bkFiles = Join-Path $dir 'backup'
    $prev = Join-Path $bkFiles 'SiPolicy.p7b'
    $absent = Join-Path $bkFiles 'SiPolicy.p7b.absent'
    $hasPrev = Test-Path -LiteralPath $prev -PathType Leaf
    $hasAbsent = Test-Path -LiteralPath $absent -PathType Leaf
    $si = Get-LctWdacFileInfo -Path $target
    $mode = '未知'
    $metaPath = Join-Path $dir 'meta.json'
    if (Test-Path -LiteralPath $metaPath) {
        try {
            $meta = (Get-Content -LiteralPath $metaPath -Raw -Encoding UTF8 | ConvertFrom-Json)
            if ($meta.wdac -and $meta.wdac.mode) { $mode = [string]$meta.wdac.mode }
        } catch { $null = $warnings.Add('meta.json 读取失败（按目录内容推断）：' + $_.Exception.Message) }
    }
    $plan = New-Object System.Collections.ArrayList
    if ($hasPrev) { $null = $plan.Add('把备份的 SiPolicy.p7b 复制回 ' + $target) }
    elseif ($hasAbsent) { $null = $plan.Add('部署前本机没有策略文件 ⇒ 把当前部署的 ' + $target + ' 送回收站') }
    else { $null = $plan.Add('备份里既没有 SiPolicy.p7b 也没有 .absent 标记 ⇒ 无法判定原状态') }
    $activeBk = Join-Path $bkFiles 'CiPolicies-Active'
    if (Test-Path -LiteralPath $activeBk) { $null = $plan.Add('把 CiPolicies\Active 的备份副本复制回去') }

    if (-not $Apply) {
        foreach ($p in @($plan)) { $null = $changes.Add((New-LctWdacChange -Target $target -Name 'SiPolicy.p7b' -Before '(当前部署的策略)' -After $p -Note '预览')) }
        $null = $warnings.Add('预览：未改动任何文件。确认后请加 -Apply（然后重启）。')
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Data ([pscustomobject][ordered]@{
                stamp = $Stamp; backupDir = $dir; mode = $mode; exists = $true; applied = $false
                plan = @($plan); systemPolicyExists = $si.exists; systemPolicySha256 = $si.sha256
                needRestart = $true; restartText = '回滚同样需要重启才生效。'; dryRun = $true
            })
    }

    $elevated = $false
    try { $elevated = [bool](Test-LctElevated) } catch { $elevated = $false }
    if (-not $elevated) {
        $null = $errors.Add('回滚需要管理员权限（当前进程未提权）。未改动任何文件。')
        return New-LctResult -Verb $verb -Errors @($errors) -Data ([pscustomobject][ordered]@{ stamp = $Stamp; backupDir = $dir; applied = $false; elevated = $false })
    }

    $didChange = $false
    if ($hasPrev) {
        try {
            Copy-Item -LiteralPath $prev -Destination $target -Force
            $didChange = $true
            $null = $changes.Add((New-LctWdacChange -Target $target -Name 'SiPolicy.p7b' -Before ('SHA256 ' + $si.sha256) -After ('还原为备份 SHA256 ' + (Get-LctWdacFileHash -Path $prev)) -Note '还原部署前策略'))
        } catch { $null = $errors.Add('还原 SiPolicy.p7b 失败：' + $_.Exception.Message) }
    } elseif ($hasAbsent) {
        if ($si.exists) {
            try {
                $ok = Move-LctToRecycleBin -Path $target
                if ($ok) {
                    $didChange = $true
                    $null = $changes.Add((New-LctWdacChange -Target $target -Name 'SiPolicy.p7b' -Before ('部署的策略 SHA256 ' + $si.sha256) -After '(已送回收站：部署前本机无此文件)' -Note '移除部署策略'))
                } else { $null = $errors.Add('把 ' + $target + ' 送回收站失败（返回 false）。') }
            } catch { $null = $errors.Add('移除部署策略失败：' + $_.Exception.Message) }
        } else {
            $null = $changes.Add((New-LctWdacChange -Target $target -Name 'SiPolicy.p7b' -Before '(不存在)' -After '(不存在)' -Note '无变化：系统上本来就没有策略文件'))
            $null = $warnings.Add('系统上本来就没有 ' + $target + '，无需移除。')
        }
    } else {
        $null = $errors.Add('备份内容不完整：既没有 SiPolicy.p7b 也没有 SiPolicy.p7b.absent 标记，无法判定原状态，拒绝改动系统。备份目录：' + $dir)
    }
    if (Test-Path -LiteralPath $activeBk) {
        try {
            foreach ($f in @(Get-ChildItem -LiteralPath $activeBk -File -Force)) {
                Copy-Item -LiteralPath $f.FullName -Destination (Join-Path (Get-LctWdacActivePolicyDir) $f.Name) -Force
                $null = $changes.Add((New-LctWdacChange -Target (Join-Path (Get-LctWdacActivePolicyDir) $f.Name) -Name $f.Name -Before '(现状态)' -After '(备份副本)' -Note 'CiPolicies\Active 还原'))
            }
            $didChange = $true
        } catch { $null = $errors.Add('还原 CiPolicies\Active 失败：' + $_.Exception.Message) }
    }

    $recoverySteps = @(
        '重启后跑 wdac.verify 确认 CI 强制状态与策略文件已回到预期。',
        '开机失败时连按 F8 → 高级启动选项 → 禁用驱动程序强制签名 或 最近一次的正确配置。',
        'WinRE 离线：ren <系统盘>:\Windows\System32\CodeIntegrity\SiPolicy.p7b SiPolicy.p7b.disabled'
    )
    $null = $warnings.Add('回滚需要重启才生效（legacy SiPolicy.p7b 只在重启时加载/卸载）。')
    foreach ($s in $recoverySteps) { $null = $warnings.Add($s) }

    Write-LctWdacLog -Verb $verb -Level 'change' -Message ('已回滚备份 ' + (Split-Path -Leaf $dir)) -Data @{ backupDir = $dir; didChange = $didChange; errors = @($errors) } | Out-Null

    return New-LctResult -Verb $verb -Applied:($didChange -and $errors.Count -eq 0) -Changes @($changes) -Warnings @($warnings) -Errors @($errors) `
        -BackupId (Split-Path -Leaf $dir) -Data ([pscustomobject][ordered]@{
            stamp = $Stamp; backupDir = $dir; mode = $mode; exists = $true; applied = ($didChange -and $errors.Count -eq 0)
            restoredPreviousPolicy = $hasPrev; removedDeployedPolicy = ($hasAbsent -and $didChange -and (-not $hasPrev))
            systemPolicyPath = $target; systemPolicyExists = (Test-Path -LiteralPath $target)
            needRestart = $true; restartText = '需重启生效。'; recoverySteps = $recoverySteps
        })
}
#endregion

#region 公开：重启后验证
function Get-LctWdacCiEvents {
    param([int]$MaxEvents = 300)
    $res = [ordered]@{
        logName = 'Microsoft-Windows-CodeIntegrity/Operational'; available = $false; scanned = 0; error = ''
        lastEventTime = ''; policyEvents = @(); auditEvents = @(); blockEvents = @()
    }
    try {
        $ev = @(Get-WinEvent -LogName $res.logName -MaxEvents $MaxEvents -ErrorAction Stop)
        $res.available = $true
        $res.scanned = @($ev).Count
        $pol = New-Object System.Collections.ArrayList
        $aud = New-Object System.Collections.ArrayList
        $blk = New-Object System.Collections.ArrayList
        foreach ($e in $ev) {
            $id = [int]$e.Id
            if ($pol.Count -eq 0 -and $aud.Count -eq 0 -and $blk.Count -eq 0) { }
            $msg = ''
            try { $msg = ([string]$e.Message -replace '\s+', ' ') } catch { }
            if ($msg.Length -gt 220) { $msg = $msg.Substring(0, 220) + '...' }
            $rec = [pscustomobject][ordered]@{ time = $e.TimeCreated.ToString('s'); id = $id; message = $msg }
            if ($script:LctWdacEventIds.Block -contains $id) { $null = $blk.Add($rec) }
            elseif ($script:LctWdacEventIds.Audit -contains $id) { $null = $aud.Add($rec) }
            elseif ($script:LctWdacEventIds.Policy -contains $id) { $null = $pol.Add($rec) }
        }
        foreach ($c in @($pol, $aud, $blk)) { $c.Reverse() }
        $res.policyEvents = @($pol)
        $res.auditEvents = @($aud)
        $res.blockEvents = @($blk)
        if (@($ev).Count -gt 0) { $res.lastEventTime = $ev[0].TimeCreated.ToString('s') }
    } catch {
        $res.error = $_.Exception.Message
        try {
            $li = Get-WinEvent -ListLog $res.logName -ErrorAction Stop
            $res.available = $true
            $res.error = '读取事件失败（日志存在，记录数 ' + [string]$li.RecordCount + '）：' + $res.error
        } catch { $res.available = $false }
    }
    return [pscustomobject]$res
}

function Get-LctWdacVerify {
    $sys = Get-LctWdacFileInfo -Path (Get-LctWdacSystemPolicyPath)
    $stagingCip = Join-Path (Get-LctWdacStagingPath) 'policy.cip'
    $stCip = Get-LctWdacFileInfo -Path $stagingCip
    $stagingXml = Join-Path (Get-LctWdacStagingPath) 'policy.xml'
    $stXml = Get-LctWdacFileInfo -Path $stagingXml
    $active = @(Get-ChildItem -LiteralPath (Get-LctWdacActivePolicyDir) -File -Force -ErrorAction SilentlyContinue)

    $ciRaw = -1; $ciText = 'Unknown'
    try {
        $dg = Get-CimInstance -ClassName Win32_DeviceGuard -Namespace root\Microsoft\Windows\DeviceGuard -ErrorAction Stop
        $ciRaw = [int]$dg.CodeIntegrityPolicyEnforcementStatus
        $ciText = switch ($ciRaw) { 0 { 'Off' } 1 { 'Audit' } 2 { 'Enforced' } default { 'Unknown' } }
    } catch { }

    $ev = Get-LctWdacCiEvents -MaxEvents 300
    $hashMatch = $null
    if ($sys.exists -and $stCip.exists) { $hashMatch = ($sys.sha256 -eq $stCip.sha256) }
    $needsRestart = ($sys.exists -and $ciRaw -eq 0)

    $verdict = 'unclear'; $text = '尚不明确'; $reason = ''
    $recs = New-Object System.Collections.ArrayList
    if (@($ev.blockEvents).Count -gt 0) {
        $verdict = 'dangerous'; $text = '危险'
        $reason = '审计阶段已经出现实际拦截事件（' + @($ev.blockEvents).Count + ' 条，如 3076/3077）：转强制前必须先确认这些拦截没有打掉正常程序/系统组件。'
        $null = $recs.Add('先看 data.events.blockEvents 里的文件列表，确认被拦的都是你确实想拦的目标。')
    } elseif (-not $sys.exists) {
        $verdict = 'unclear'; $text = '尚不明确'
        $reason = '未发现系统策略文件（' + $sys.path + '）：还没部署，或已被回滚。'
        $null = $recs.Add('先执行 audit 部署（Deploy-LctWdacPolicy -Mode audit -ConfirmText I-UNDERSTAND-AUDIT -Apply）并重启。')
    } elseif ($needsRestart) {
        $verdict = 'unclear'; $text = '尚不明确'
        $reason = '策略文件已就位，但 CI 强制状态仍为 Off ⇒ 尚未重启生效，当前机器上没有策略在跑。'
        $null = $recs.Add('重启后再跑 wdac.verify。')
    } elseif ($hashMatch -eq $false) {
        $verdict = 'dangerous'; $text = '危险'
        $reason = '系统上的策略文件哈希（' + $sys.sha256 + '）与 staging 产物 policy.cip（' + $stCip.sha256 + '）不一致 ⇒ 将要强制的策略并非当前已加载/已审过的那一个。'
        $null = $recs.Add('重新构建并重新部署，确保部署的二进制来自刚校验过的 XML。')
    } elseif ($ciRaw -eq 1 -and $hashMatch -eq $true -and @($ev.auditEvents).Count -gt 0) {
        $verdict = 'safe-to-enforce'; $text = '可安全转强制'
        $reason = '策略已在审计模式运行，哈希与 staging 一致，且审计日志已记录策略评估事件（' + @($ev.auditEvents).Count + ' 条）⇒ 可以转强制。'
        $null = $recs.Add('转强制：先 New-LctWdacPolicy -Mode enforce -Apply 重新构建，再用 -ConfirmText I-UNDERSTAND-ENFORCE 部署。')
    } elseif ($ciRaw -eq 1 -and $hashMatch -eq $true) {
        $verdict = 'unclear'; $text = '尚不明确'
        $reason = '策略已加载且哈希与 staging 一致，但审计日志里还没有策略评估事件（3078/3080/3112）⇒ 还没有证据表明它真的在评估/放行程序。'
        $null = $recs.Add('先运行你打算拦截的目标程序，再看 wdac.verify；若始终没有审计事件，检查策略是否真的加载。')
    } elseif ($ciRaw -eq 2) {
        $verdict = if ($hashMatch -eq $true) { 'safe-to-enforce' } else { 'unclear' }
        $text = switch ($verdict) { 'safe-to-enforce' { '可安全转强制' } default { '尚不明确' } }
        $reason = '策略已处于强制模式，且审计/拦截事件中没有出现非预期拦截。'
        $null = $recs.Add('如出现程序被拦，立刻用 Restore-LctWdacPolicy 回滚并重启。')
    } else {
        $verdict = 'unclear'; $text = '尚不明确'
        $reason = '策略文件与 CI 状态组合无法判定（CI=' + $ciText + '，matchesStaging=' + [string]$hashMatch + '）。'
    }

    return [pscustomobject][ordered]@{
        verdict              = $verdict
        verdictText          = $text
        verdictReason        = $reason
        ciEnforcement        = $ciRaw
        ciEnforcementText    = $ciText
        ciToolPresent        = (Test-Path -LiteralPath (Join-Path $env:SystemRoot 'System32\CiTool.exe'))
        systemPolicy         = $sys
        stagingPolicy        = $stXml
        stagingPolicyCip     = $stCip
        matchesStaging       = $hashMatch
        needsRestart         = $needsRestart
        activePolicyCount    = @($active).Count
        events               = $ev
        recommendations      = @($recs)
        rulesCount           = @((Get-LctWdacRuleStore).rules).Count
        checkedAt            = (Get-Date).ToString('s')
        limitations          = @(
            '「用户态黑名单」语义无法在重启前证明：策略只有重启加载后才生效。',
            '审计放行事件（3078/3080/3112）只能证明策略在评估文件，不能证明你想要的拦截一定会发生；必须实测目标程序。',
            '本机 CiTool.exe 不存在，策略变更只能靠重启生效（无法在线更新）。'
        )
    }
}
#endregion

Export-ModuleMember -Function Get-LctWdacStatus, Get-LctWdacRules, Add-LctWdacRule, Remove-LctWdacRule,
    New-LctWdacPolicy, Test-LctWdacPolicy, Deploy-LctWdacPolicy, Restore-LctWdacPolicy, Get-LctWdacVerify
# ==================== END core\Wdac.psm1 ====================

# ==================== core\WatchHost.psm1 ====================
# LocalConfigTool - 看门狗宿主（维护者：Lead）
#
# 背景（backend-processes 实测发现的致命限制）：他们的看门狗是在**调用进程内的 runspace** 里跑的，
# 而引擎 CLI 每调用一次都是新的 powershell 进程 ⇒ 进程一退出看门狗就消失了，
# 于是 watch.status 在新进程里永远 running=false，这个能力等于用不了。
#
# 本模块给看门狗一个有界的「寿命容器」：
#   · start 时起一个**独立的宿主进程**（powershell.exe，最小化窗口、任务管理器可见），
#     由它 Import Processes.psm1 并调用 Start-LctProcessWatch -Apply，宿主负责活到监控结束；
#   · 宿主寿命 = DurationSec（5..3600 秒，**到点自行结束**，不会无限期驻留）；
#   · state 文件记录 hostPid/targets/起止时间，status/log/stop 跨进程可读；
#   · stop = 写停止文件 → 等宿主自行收尾 → 超时再兜底结束该宿主进程。
# 明确不做（与用户约定一致）：不装服务、不注册计划任务、不写任何 Run/自启动项、不做任何隐藏。
# 杀进程的全部逻辑仍在 backend-processes 的模块里，本模块只管寿命与状态。

function Get-LctWatchStateDir {
    $d = Join-Path (Get-LctVarDir) 'watch'
    if (-not (Test-Path -LiteralPath $d)) { $null = New-Item -ItemType Directory -Path $d -Force }
    return $d
}

function Write-LctWatchState {
    param([Parameter(Mandatory)][string]$StateFile, $State)
    (ConvertTo-LctJson -Object $State -Depth 8) | Set-Content -LiteralPath $StateFile -Encoding UTF8
}

function Read-LctWatchState {
    param([Parameter(Mandatory)][string]$StateFile)
    if (-not (Test-Path -LiteralPath $StateFile)) { return $null }
    try { return (Get-Content -LiteralPath $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Get-LctWatchStateNewest {
    $dir = Get-LctWatchStateDir
    $f = @(Get-ChildItem -LiteralPath $dir -File -Filter 'watch-*.json' -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -notlike '*.stop' } | Sort-Object LastWriteTime -Descending)
    if (@($f).Count -eq 0) { return $null }
    return $f[0]
}

function Get-LctWatchLogFile {
    # backend-processes 的看门狗事件日志：var\logs\process-watch-<日期>.log（按约定 glob 最新）
    $dir = Join-Path (Get-LctVarDir) 'logs'
    $f = @(Get-ChildItem -LiteralPath $dir -File -Filter 'process-watch-*.log' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
    if (@($f).Count -eq 0) { return $null }
    return $f[0].FullName
}

# ---------------------------------------------------------------------------
# 子进程入口：在本进程内启用看门狗，并活到监控结束（或收到停止文件）
# ---------------------------------------------------------------------------
function Invoke-LctWatchHostLoop {
    param(
        [Parameter(Mandatory)][string]$StateFile,
        [Parameter(Mandatory)][string[]]$Targets,
        [int]$IntervalSec = 2,
        [int]$DurationSec = 300
    )
    $ErrorActionPreference = 'Continue'
    $core = $PSScriptRoot
    if (-not $core) { $core = Split-Path -Parent $MyInvocation.MyCommand.Path }
    $procModule = Join-Path $core 'Processes.psm1'
    $stopFile = $StateFile + '.stop'
    $base = [ordered]@{
        hostPid    = $PID
        startedAt  = (Get-Date).ToString('s')
        targets    = @($Targets)
        intervalSec = $IntervalSec
        durationSec = $DurationSec
        status     = 'starting'
        note       = '宿主进程承载进程内看门狗；到点自行结束，不装服务/任务/自启动'
    }
    $watchResult = $null
    try {
        Import-Module $procModule -Force -Global
        $watchResult = Start-LctProcessWatch -Targets $Targets -IntervalSec $IntervalSec -DurationSec $DurationSec -Apply
        $base.status = 'running'
        if ($watchResult -and $watchResult.data) { $base.watch = $watchResult.data }
        if ($watchResult -and $watchResult.errors) { $base.watchErrors = @($watchResult.errors) }
    } catch {
        $base.status = 'failed'
        $base.error = $_.Exception.Message
    }
    Write-LctWatchState -StateFile $StateFile -State ([pscustomobject]$base)

    if ($base.status -eq 'running') {
        $deadline = (Get-Date).AddSeconds($DurationSec + 30)
        while ((Get-Date) -lt $deadline) {
            if (Test-Path -LiteralPath $stopFile) { break }
            Start-Sleep -Seconds 1
        }
        try { $null = Stop-LctProcessWatch -Apply } catch { }
    }
    $base.status = 'stopped'
    $base.endedAt = (Get-Date).ToString('s')
    Write-LctWatchState -StateFile $StateFile -State ([pscustomobject]$base)
    return 0
}

# ---------------------------------------------------------------------------
# 父进程侧：起宿主 / 查状态 / 读日志 / 停宿主（都返回契约 Result）
# ---------------------------------------------------------------------------
function Start-LctWatchHost {
    param([Parameter(Mandatory)][string[]]$Targets, [int]$IntervalSec = 2, [int]$DurationSec = 300)
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList

    $clean = @(@($Targets) | Where-Object { $_ -and ([string]$_).Trim() } | ForEach-Object { ([string]$_).Trim() })
    if (@($clean).Count -eq 0) { $null = $errors.Add('必须显式指定至少一个目标（name 或 path），不支持通配与"全部"') }
    if ($IntervalSec -lt 1) { $IntervalSec = 1 }
    if ($DurationSec -lt 5) { $DurationSec = 5 }
    if ($DurationSec -gt 3600) { $DurationSec = 3600; $null = $warnings.Add('DurationSec 超过上限，已收敛为 3600 秒（1 小时）') }
    foreach ($t in $clean) { if ($t -match '[\*\?]') { $null = $errors.Add("目标不允许通配: $t") } }
    if (@($errors).Count -gt 0) { return New-LctResult -Verb 'process.watch.start' -Errors @($errors) -Warnings @($warnings) }

    # 单实例：已有存活宿主则拒绝
    $existing = Get-LctWatchHostStatus
    if ($existing.ok -and $existing.data -and $existing.data.hostAlive -eq $true) {
        return New-LctResult -Verb 'process.watch.start' -Errors @("已有存活的看门狗宿主（hostPid=$($existing.data.hostPid)），请先 process.watch.stop") -Warnings @($warnings)
    }

    $stamp = (Get-Date -Format 'yyyyMMdd-HHmmss')
    $stateFile = Join-Path (Get-LctWatchStateDir) ("watch-$stamp.json")
    $stopFile = $stateFile + '.stop'
    if (Test-Path -LiteralPath $stopFile) { $null = Move-LctToRecycleBin -Path $stopFile }

    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $psExe)) { $psExe = 'powershell.exe' }
    $modulePath = Join-Path $PSScriptRoot 'WatchHost.psm1'
    $q = @($clean | ForEach-Object { "'" + ($_ -replace "'", "''") + "'" }) -join ','
    $inner = "Import-Module '" + ($modulePath -replace "'", "''") + "' -Force; " +
    "Invoke-LctWatchHostLoop -StateFile '" + ($stateFile -replace "'", "''") + "' -Targets @(" + $q + ") -IntervalSec $IntervalSec -DurationSec $DurationSec"
    $b64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($inner))
    $host_proc = Start-Process -FilePath $psExe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $b64) -WindowStyle Minimized -PassThru
    Start-Sleep -Seconds 2
    $state = Read-LctWatchState -StateFile $stateFile
    $alive = $false
    if ($state -and $state.hostPid) { $alive = [bool](Get-Process -Id $state.hostPid -ErrorAction SilentlyContinue) }
    if (-not $alive -and $host_proc) { $alive = [bool](Get-Process -Id $host_proc.Id -ErrorAction SilentlyContinue) }
    if ($state -and $state.status -eq 'failed') { $null = $errors.Add('宿主内看门狗启动失败: ' + [string]$state.error) }

    $null = $warnings.Add('看门狗运行在独立宿主进程内（任务管理器可见、最小化窗口）：寿命上限 ' + $DurationSec + ' 秒，到点自行结束；本工具不装服务、不注册任务、不写任何自启动。')
    if (-not $alive) { $null = $warnings.Add('宿主进程未确认存活，请用 process.watch.status 复核') }

    return New-LctResult -Verb 'process.watch.start' -Applied -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]@{
            hostPid     = $(if ($state) { $state.hostPid } else { $(if ($host_proc) { $host_proc.Id } else { 0 }) })
            stateFile   = $stateFile
            stopFile    = $stopFile
            targets     = @($clean)
            intervalSec = $IntervalSec
            durationSec = $DurationSec
            hostAlive   = $alive
            status      = $(if ($state) { $state.status } else { 'unknown' })
            logFile     = (Get-LctWatchLogFile)
        })
}

function Get-LctWatchHostStatus {
    $f = Get-LctWatchStateNewest
    if ($null -eq $f) {
        return New-LctResult -Verb 'process.watch.status' -Data ([pscustomobject]@{ running = $false; hostAlive = $false; note = '没有看门狗会话记录' })
    }
    $state = Read-LctWatchState -StateFile $f.FullName
    $alive = $false
    if ($state -and $state.hostPid) { $alive = [bool](Get-Process -Id $state.hostPid -ErrorAction SilentlyContinue) }
    return New-LctResult -Verb 'process.watch.status' -Data ([pscustomobject]@{
            running       = ($alive -and $state.status -eq 'running')
            hostAlive     = $alive
            hostPid       = $(if ($state) { $state.hostPid } else { 0 })
            status        = $(if ($state) { $state.status } else { 'unknown' })
            targets       = $(if ($state) { @($state.targets) } else { @() })
            intervalSec   = $(if ($state) { $state.intervalSec } else { 0 })
            durationSec   = $(if ($state) { $state.durationSec } else { 0 })
            startedAt     = $(if ($state) { $state.startedAt } else { '' })
            endedAt       = $(if ($state) { $state.endedAt } else { '' })
            stateFile     = $f.FullName
            logFile       = (Get-LctWatchLogFile)
            watchSummary  = $(if ($state -and $state.watch) { $state.watch } else { $null })
        })
}

function Stop-LctWatchHost {
    $warnings = New-Object System.Collections.ArrayList
    $f = Get-LctWatchStateNewest
    if ($null -eq $f) { return New-LctResult -Verb 'process.watch.stop' -Data ([pscustomobject]@{ stopped = $false; note = '没有看门狗会话可停' }) }
    $state = Read-LctWatchState -StateFile $f.FullName
    $hostPid = 0
    if ($state -and $state.hostPid) { $hostPid = [int]$state.hostPid }
    $alive = ($hostPid -gt 0) -and [bool](Get-Process -Id $hostPid -ErrorAction SilentlyContinue)
    if (-not $alive) {
        return New-LctResult -Verb 'process.watch.stop' -Data ([pscustomobject]@{ stopped = $true; hostPid = $hostPid; note = '宿主已不在运行（可能已到点自行结束）' })
    }
    $stopFile = $f.FullName + '.stop'
    Set-Content -LiteralPath $stopFile -Value (Get-Date).ToString('s') -Encoding UTF8
    for ($i = 0; $i -lt 10; $i++) {
        Start-Sleep -Milliseconds 500
        if (-not (Get-Process -Id $hostPid -ErrorAction SilentlyContinue)) { break }
    }
    if (Get-Process -Id $hostPid -ErrorAction SilentlyContinue) {
        $null = $warnings.Add('宿主未在 5 秒内自行收尾，已兜底结束该宿主进程（仅结束本工具自己起的那个 pid）')
        Stop-Process -Id $hostPid -Force -ErrorAction SilentlyContinue
    }
    $final = Read-LctWatchState -StateFile $f.FullName
    return New-LctResult -Verb 'process.watch.stop' -Applied -Warnings @($warnings) -Data ([pscustomobject]@{
            stopped  = (-not [bool](Get-Process -Id $hostPid -ErrorAction SilentlyContinue))
            hostPid  = $hostPid
            status   = $(if ($final) { $final.status } else { 'unknown' })
            endedAt  = $(if ($final) { $final.endedAt } else { '' })
        })
}

function Get-LctWatchHostLog {
    param([int]$Tail = 30)
    $logFile = Get-LctWatchLogFile
    $lines = @()
    if ($logFile) { $lines = @(Get-Content -LiteralPath $logFile -Encoding UTF8 -ErrorAction SilentlyContinue | Select-Object -Last $Tail) }
    return New-LctResult -Verb 'process.watch.log' -Data ([pscustomobject]@{
            logFile = $logFile
            count   = @($lines).Count
            lines   = $lines
        })
}

Export-ModuleMember -Function Start-LctWatchHost, Get-LctWatchHostStatus, Stop-LctWatchHost, Get-LctWatchHostLog, Invoke-LctWatchHostLoop
# ==================== END core\WatchHost.psm1 ====================

# ==================== core\Capabilities.psm1 ====================
# LocalConfigTool - core\Capabilities.psm1
#
# 能力路线与前置条件（只读判定）。
#
# 背景（这是本模块存在的理由）：
#   本工具承载两条互相依赖的「能力路线」，它们的前置条件不同，容易撞车：
#     路线 B「提权」：把漏洞组件当插件用，从**普通用户**起步，终点是管理员/SYSTEM。
#     路线 A「加载驱动」：注册并启动内核驱动，**起点就要求管理员**（sc create / sc start 需要）。
#   而工具默认以普通权限运行 ⇒ 直接点「加载驱动」必然失败，且旧的报错只说「需要管理员权限」，
#   不告诉用户「先去提权」，用户会以为是工具坏了。
#   所以：任何驱动写操作在未提权时都必须被拦住，并明确给出**先后顺序**的指引。
#
# 本模块只做三件事（全部只读，不加载驱动、不改系统）：
#   1) capability.status —— 当前权限画像 + 两条路线的可用性 + 前置条件提示
#   2) Test-LctCapabilityDriverLoad —— 纯函数判定（供引擎各驱动 verb 与测试共用）
#   3) 不改任何状态：连 sc.exe 都不调；权限只能"报告"，不能"伪造"

$script:LctCapNativeReady = $false
$script:LctCapNativeError = ''
$script:LctCapNativeSource = @'
using System;
using System.Runtime.InteropServices;

public class LctCapNative
{
    [StructLayout(LayoutKind.Sequential)]
    public struct SID_AND_ATTRIBUTES { public IntPtr Sid; public uint Attributes; }

    [StructLayout(LayoutKind.Sequential)]
    public struct TOKEN_MANDATORY_LABEL { public SID_AND_ATTRIBUTES Label; }

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern IntPtr GetCurrentProcess();

    [DllImport("advapi32.dll", SetLastError = true)]
    public static extern bool OpenProcessToken(IntPtr ProcessHandle, uint DesiredAccess, out IntPtr TokenHandle);

    [DllImport("advapi32.dll", SetLastError = true)]
    public static extern bool GetTokenInformation(IntPtr TokenHandle, int TokenInformationClass, IntPtr TokenInformation, int TokenInformationLength, out int ReturnLength);

    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern bool ConvertSidToStringSidW(IntPtr Sid, out IntPtr StringSid);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr hObject);

    [DllImport("kernel32.dll")]
    public static extern IntPtr LocalFree(IntPtr hMem);

    const int TokenIntegrityLevel = 25;
    const uint TOKEN_QUERY = 0x0008;

    // 返回完整性级别的 SID 字符串（形如 S-1-16-12288）；失败返回 ""。
    // 用 ConvertSidToStringSid 而不是手算 GetSidSubAuthority：后者实测读出垃圾值（指针读错）。
    public static string GetIntegritySid(out string error)
    {
        error = "";
        IntPtr hToken = IntPtr.Zero;
        IntPtr buf = IntPtr.Zero;
        try
        {
            IntPtr proc = GetCurrentProcess();
            if (!OpenProcessToken(proc, TOKEN_QUERY, out hToken))
            {
                error = "OpenProcessToken 失败: " + Marshal.GetLastWin32Error();
                return "";
            }
            int len = 0;
            GetTokenInformation(hToken, TokenIntegrityLevel, IntPtr.Zero, 0, out len);
            if (len <= 0) { error = "GetTokenInformation 取长度失败"; return ""; }
            buf = Marshal.AllocHGlobal(len);
            if (!GetTokenInformation(hToken, TokenIntegrityLevel, buf, len, out len))
            {
                error = "GetTokenInformation 失败: " + Marshal.GetLastWin32Error();
                return "";
            }
            TOKEN_MANDATORY_LABEL tml = (TOKEN_MANDATORY_LABEL)Marshal.PtrToStructure(buf, typeof(TOKEN_MANDATORY_LABEL));
            IntPtr sid = tml.Label.Sid;
            if (sid == IntPtr.Zero) { error = "SID 为空"; return ""; }
            IntPtr strSid = IntPtr.Zero;
            if (!ConvertSidToStringSidW(sid, out strSid))
            {
                error = "ConvertSidToStringSid 失败: " + Marshal.GetLastWin32Error();
                return "";
            }
            try { return Marshal.PtrToStringUni(strSid); }
            finally { LocalFree(strSid); }
        }
        catch (Exception ex) { error = "异常: " + ex.Message; return ""; }
        finally
        {
            if (buf != IntPtr.Zero) { Marshal.FreeHGlobal(buf); }
            if (hToken != IntPtr.Zero) { CloseHandle(hToken); }
        }
    }
}
'@

function Ensure-LctCapNative {
    param()
    if ($script:LctCapNativeReady) { return $true }
    if ('' -ne $script:LctCapNativeError) { return $false }
    try {
        if (-not ('LctCapNative' -as [type])) {
            Add-Type -TypeDefinition $script:LctCapNativeSource -ErrorAction Stop
        }
        $script:LctCapNativeReady = $true
        return $true
    } catch {
        $script:LctCapNativeError = $_.Exception.Message
        return $false
    }
}

function Get-LctCapIntegrityLevel {
    # 返回 @{ sid='S-1-16-12288'; rid=12288; name='High|Medium|Low|System|Protected|Unknown' }，纯报告。
    # 注意：SID 字符串里的最后一节是**十进制**——4096=Low 8192=Medium 12288=High 16384=System 20480=Protected。
    param()
    if (-not (Ensure-LctCapNative)) {
        return [pscustomobject]@{ sid = ''; rid = -1; name = 'Unknown'; error = $script:LctCapNativeError }
    }
    $err = ''
    $sidText = ''
    try { $sidText = [string]([LctCapNative]::GetIntegritySid([ref]$err)) } catch { $sidText = ''; $err = $_.Exception.Message }
    $rid = -1
    if ($sidText -match '^S-1-16-(\d+)$') { $rid = [int]$Matches[1] }
    $name = 'Unknown'
    switch ($rid) {
        4096 { $name = 'Low' }
        8192 { $name = 'Medium' }
        12288 { $name = 'High' }
        16384 { $name = 'System' }
        20480 { $name = 'Protected' }
        -1 { $name = 'Unknown' }
        default { $name = ('RID:' + $rid) }
    }
    return [pscustomobject]@{ sid = $sidText; rid = $rid; name = $name; error = $err }
}
function Get-LctCapAbilityHint {
    # 未提权时给用户看的**动作顺序**提示（这是本模块的核心产出）
    param([AllowEmptyString()][string]$Action = '加载驱动', [string]$IntegrityName = 'Unknown')
    return ('需要管理员/SYSTEM 权限才能' + $Action + '：当前进程是' + $IntegrityName + '（未提权）。' +
        '本工具默认以普通权限运行，无法注册/启动内核驱动 —— ' +
        '请**先**用「提权」路线（把漏洞组件当插件加载，例如 plugins\cve-2026-49176）把自己提升到管理员/SYSTEM，' +
        '**再**回到本工具执行该操作。顺序不能反：没有高权限，前面这一步做不了。')
}

function Test-LctCapabilityDriverLoad {
    <#
    .SYNOPSIS
        纯函数：判断「能不能做驱动写操作」。供引擎各驱动 verb 与测试共用；不调用任何系统 API。
    .PARAMETER IsAdmin
        调用方传入的真实提权状态（引擎用 Test-LctElevated 的结果传进来，便于测试注入）。
    .PARAMETER Action
        动作名，用于提示文案（如「加载驱动」「卸载驱动服务」）。
    .PARAMETER IntegrityName
        完整性级别名，仅用于文案。
    #>
    param(
        [bool]$IsAdmin = $false,
        [AllowEmptyString()][string]$Action = '加载驱动',
        [AllowEmptyString()][string]$IntegrityName = 'Unknown'
    )
    $o = [ordered]@{
        allowed        = $false
        code           = 'need-elevation'
        needElevation  = $true
        action         = $Action
        isAdmin        = $IsAdmin
        integrityLevel = $IntegrityName
        message        = ''
        hint           = ''
        order          = @('elevate', 'driver')
    }
    if ($IsAdmin) {
        $o.allowed = $true
        $o.code = 'ok'
        $o.needElevation = $false
        $o.message = ('当前进程已提权（' + $IntegrityName + '），可以' + $Action)
        return [pscustomobject]$o
    }
    $o.message = ('未提权：当前进程是' + $IntegrityName + '，不能' + $Action)
    $o.hint = (Get-LctCapAbilityHint -Action $Action -IntegrityName $IntegrityName)
    return [pscustomobject]$o
}

function Get-LctCapabilities {
    # 只读：当前权限画像 + 两条能力路线的可用性 + 前置条件
    param()
    $verb = 'capability.status'
    $warnings = New-Object System.Collections.ArrayList
    $isAdmin = $false
    $user = ''
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $user = [string]$id.Name
        $isAdmin = [bool]([Security.Principal.WindowsPrincipal]::new($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { $null = $warnings.Add('读取当前身份失败：' + $_.Exception.Message) }
    $integ = Get-LctCapIntegrityLevel
    if ($integ.error -ne '') { $null = $warnings.Add('读取完整性级别失败（按 Unknown 处理）：' + $integ.error) }

    # 驱动写操作判定（纯函数）
    $gate = Test-LctCapabilityDriverLoad -IsAdmin $isAdmin -Action '加载/卸载驱动' -IntegrityName $integ.name

    # 签名/测试签名状态（只读；调用 Drivers 模块的公开 verb，失败不致命）
    $testsigning = ''
    $secureBoot = $null
    try {
        $ds = Get-LctDriverStatus
        if ($null -ne $ds -and $ds.ok) {
            $testsigning = [string]$ds.data.testsigning
            $secureBoot = $ds.data.secureBoot
        }
    } catch { $null = $warnings.Add('读取驱动签名状态失败：' + $_.Exception.Message) }
    if ($testsigning -eq '') {
        try {
            $raw = (& bcdedit /enum '{current}' 2>$null | Out-String)
            $m = [regex]::Match($raw, '(?m)^\s*testsigning\s+(\S+)')
            if ($m.Success) { $testsigning = [string]$m.Groups[1].Value }
        } catch { }
    }

    $routes = @(
        [pscustomobject][ordered]@{
            id                = 'elevate'
            name              = '提权（漏洞组件当插件）'
            from              = '普通用户'
            to                = '管理员 / SYSTEM'
            requiresElevation = $false
            available         = $true
            blockedBy         = ''
            pluginHint        = 'plugins\cve-2026-49176'
            note              = '从普通权限起步，本身就是「先提权」这一步；提权成功后再执行驱动写操作'
        },
        [pscustomobject][ordered]@{
            id                = 'driver'
            name              = '加载驱动 / 内核原语'
            from              = '管理员 / SYSTEM'
            to                = '内核能力（任意读写 / 执行）'
            requiresElevation = $true
            available         = $isAdmin
            blockedBy         = $(if ($isAdmin) { '' } else { '未提权：sc create / sc start 需要管理员权限' })
            pluginHint        = ''
            note              = '本工具默认普通权限运行 ⇒ 必须先完成 elevate 路线'
        }
    )

    $data = [pscustomobject][ordered]@{
        user            = $user
        isAdmin         = $isAdmin
        integrityLevel  = $integ.name
        integrityRid    = $integ.rid
        elevated        = $isAdmin
        canLoadDriver   = [bool]$gate.allowed
        testsigning     = $testsigning
        secureBoot      = $secureBoot
        routes          = @($routes)
        prerequisite    = [pscustomobject][ordered]@{
            order  = @('elevate', 'driver')
            ok     = [bool]$gate.allowed
            hint   = [string]$gate.hint
            message = [string]$gate.message
        }
        capabilityMatrix = @(
            [pscustomobject][ordered]@{ capability = '加载/卸载驱动服务（driver.load/start/stop/unload）'; needsElevation = $true; available = $isAdmin; reason = $(if ($isAdmin) { '已提权' } else { '需要管理员权限' }) },
            [pscustomobject][ordered]@{ capability = '发 IOCTL 到驱动（driver.ctl.send -Apply）'; needsElevation = $true; available = $isAdmin; reason = $(if ($isAdmin) { '已提权（部分设备仍需 SE_LOAD_DRIVER/设备 ACL）' } else { '需要管理员权限' }) },
            [pscustomobject][ordered]@{ capability = '驱动 profile 起草/校验（只读）'; needsElevation = $false; available = $true; reason = '只读，不需要提权' },
            [pscustomobject][ordered]@{ capability = '设备/对象图枚举（driver.devices / driver.map）'; needsElevation = $false; available = $true; reason = '只读，不需要提权' },
            [pscustomobject][ordered]@{ capability = '测试签名开关（driver.testsigning）'; needsElevation = $true; available = $isAdmin; reason = $(if ($isAdmin) { '已提权' } else { '需要管理员权限' }) }
        )
        notes = @(
            '本模块只报告权限，不伪造权限、不做提权动作；提权由「提权」路线的插件负责（invoke 时明确 -Apply）。',
            '判断依据是有效令牌（IsInRole(Administrator)）；runas /trustlevel 这类受限令牌里 Administrators 是 deny-only，会被正确判为未提权。',
            '完整性级别（Medium/High/System）只是辅助信息：命令行工具被 UAC 提权后是 High，SYSTEM 服务里是 System。'
        )
    }
    return New-LctResult -Verb $verb -Warnings @($warnings) -Data $data
}

Export-ModuleMember -Function Get-LctCapabilities, Test-LctCapabilityDriverLoad, Get-LctCapIntegrityLevel, Get-LctCapAbilityHint
# ==================== END core\Capabilities.psm1 ====================

# ==================== core\Samples.psm1 ====================
# LocalConfigTool - core\Samples.psm1
#
# 样本库（预置规则）：让不会自己找驱动的人，也能拿到"能用的漏洞驱动"。
#
# 边界（这条线要一直守住）：
#   * 仓库里放**规则**（名字 / 对应 CVE / 来源 URL / SHA256 / 适用系统 / 能干什么 / 风险），
#     不放**可执行载荷**——厂商文件的再分发风险不该落在使用者身上。
#   * 载荷由 samples.get **按需获取**，并且**强制哈希校验**：不符直接丢弃，绝不落盘使用。
#   * 只允许写 var\samples\，id 严格校验（防路径穿越）。
#
# 对小白来说体验就是：打开界面 → 第 8 页「样本库」→ 点「获取并校验」→ 拿到文件 → 点「生成 profile」。
#
# 两个能力：
#   samples.list  列出目录（含"是否已获取/哈希是否对得上"）
#   samples.get   获取：预览不落盘；-Apply 才下载，且必须过哈希门

$script:LctSampleIdPattern = '^[a-z0-9][a-z0-9._-]{0,63}$'
$script:LctSampleMaxBytes = 64MB

function Get-LctSampleRoot {
    param()
    $d = Join-Path (Split-Path -Parent $PSScriptRoot) 'samples'
    if (-not (Test-Path -LiteralPath $d)) { $null = New-Item -ItemType Directory -Path $d -Force }
    return $d
}

function Get-LctSampleStoreDir {
    # 载荷只允许落在这里
    param()
    $d = Join-Path (Get-LctVarDir) 'samples'
    if (-not (Test-Path -LiteralPath $d)) { $null = New-Item -ItemType Directory -Path $d -Force }
    return $d
}

function Test-LctSampleId {
    # 严格 id：小写字母数字开头，只允许 . _ -，最长 64；任何路径分隔符/盘符/点点都拒
    param([AllowEmptyString()][string]$Id = '')
    $v = [string]$Id
    if ([string]::IsNullOrWhiteSpace($v)) { return $false }
    if ($v -match '[\\/:]') { return $false }
    if ($v -match '\.\.') { return $false }
    return ($v -match $script:LctSampleIdPattern)
}

function Test-LctSampleSha256 {
    param([AllowEmptyString()][string]$Sha256 = '')
    return ([string]$Sha256 -match '^[0-9a-fA-F]{64}$')
}

function Get-LctSampleCatalogFile {
    param([string]$Name = 'catalog.json')
    return (Join-Path (Get-LctSampleRoot) $Name)
}

function Read-LctSampleCatalogRaw {
    # 仓库目录 + 用户本地目录（var\samples\catalog.local.json）合并；后者可覆盖/新增条目
    param()
    $warnings = New-Object System.Collections.ArrayList
    $entries = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($p in @((Get-LctSampleCatalogFile -Name 'catalog.json'), (Join-Path (Get-LctSampleStoreDir) 'catalog.local.json'))) {
        if (-not (Test-Path -LiteralPath $p)) { continue }
        $doc = $null
        try { $doc = (Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json) } catch {
            $null = $warnings.Add('目录文件解析失败（已跳过）：' + $p + ' :: ' + $_.Exception.Message)
            continue
        }
        $list = @()
        if ($null -ne $doc -and $null -ne $doc.PSObject.Properties['entries']) { $list = @($doc.entries) }
        foreach ($e in $list) {
            $id = ''
            if ($null -ne $e.PSObject.Properties['id']) { $id = [string]$e.id }
            if (-not (Test-LctSampleId -Id $id)) { $null = $warnings.Add('跳过非法条目 id：' + $id); continue }
            if ($seen.ContainsKey($id)) { continue }
            $seen[$id] = $true
            $null = $entries.Add($e)
        }
    }
    return [pscustomobject]@{ entries = @($entries); warnings = @($warnings) }
}

function Get-LctSampleEntryState {
    # 某一项在本机的状态：是否已获取、哈希是否对得上
    param($Entry)
    $id = [string]$Entry.id
    $path = Join-Path (Get-LctSampleStoreDir) ($id + '.sys')
    $o = [ordered]@{ fetched = $false; path = $path; sizeBytes = 0; actualSha256 = ''; hashMatch = $false; error = '' }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return [pscustomobject]$o }
    $o.fetched = $true
    try { $o.sizeBytes = [int64](Get-Item -LiteralPath $path).Length } catch { }
    try { $o.actualSha256 = [string](Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash } catch { $o.error = $_.Exception.Message }
    $want = ''
    if ($null -ne $Entry.PSObject.Properties['sha256']) { $want = [string]$Entry.sha256 }
    if ($want -ne '' -and $o.actualSha256 -ne '') { $o.hashMatch = ($o.actualSha256 -ieq $want) }
    return [pscustomobject]$o
}

function Get-LctSampleCatalog {
    param()
    $verb = 'samples.list'
    $raw = Read-LctSampleCatalogRaw
    $items = New-Object System.Collections.ArrayList
    foreach ($e in @($raw.entries)) {
        $id = [string]$e.id
        $st = Get-LctSampleEntryState -Entry $e
        $want = ''
        if ($null -ne $e.PSObject.Properties['sha256']) { $want = [string]$e.sha256 }
        $usable = (Test-LctSampleSha256 -Sha256 $want)
        $name = ''
        if ($null -ne $e.PSObject.Properties['name']) { $name = [string]$e.name }
        $url = ''
        if ($null -ne $e.PSObject.Properties['url']) { $url = [string]$e.url }
        $risk = ''
        if ($null -ne $e.PSObject.Properties['risk']) { $risk = [string]$e.risk }
        $capability = @()
        if ($null -ne $e.PSObject.Properties['capability']) { $capability = @($e.capability) }
        $tags = @()
        if ($null -ne $e.PSObject.Properties['tags']) { $tags = @($e.tags) }
        $notes = ''
        if ($null -ne $e.PSObject.Properties['notes']) { $notes = [string]$e.notes }
        $null = $items.Add([pscustomobject][ordered]@{
                id          = $id
                name        = $name
                risk        = $risk
                tags        = $tags
                capability  = $capability
                url         = $url
                sha256      = $want
                usable      = $usable
                blockedBy   = $(if ($usable) { '' } else { '目录里没有可用的 sha256（占位条目）：填入哈希后才允许获取' })
                fetched     = $st.fetched
                hashMatch   = $st.hashMatch
                path        = $st.path
                sizeBytes   = $st.sizeBytes
                notes       = $notes
            })
    }
    return New-LctResult -Verb $verb -Warnings @($raw.warnings) -Data ([pscustomobject][ordered]@{
            root       = (Get-LctSampleRoot)
            storeDir   = (Get-LctSampleStoreDir)
            count      = @($items).Count
            fetched    = @($items | Where-Object { $_.fetched }).Count
            usable     = @($items | Where-Object { $_.usable }).Count
            items      = @($items)
            notes      = @(
                '仓库里只放规则（URL/哈希/风险），不放可执行载荷；载荷由 samples.get 按需获取并强制校验哈希。',
                '获取后文件在 var\samples\<id>.sys，配套 var\samples\<id>.json 记录来源与哈希（审计用）。',
                '哈希不符的文件会被直接丢弃（回收站），绝不落盘使用。'
            )
        })
}

function Remove-LctSampleFileSafe {
    # 只走回收站（项目铁律）
    param([string]$Path = '')
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    if (-not (Test-Path -LiteralPath $Path)) { return $true }
    try { Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop } catch { }
    try {
        [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($Path, 'OnlyErrorDialogs', 'SendToRecycleBin')
        return (-not (Test-Path -LiteralPath $Path))
    } catch { return $false }
}

function Invoke-LctSampleGet {
    <#
    .SYNOPSIS
        获取一个样本（或按 ad-hoc 参数获取）：预览默认不落盘，-Apply 才下载，且必须过 SHA256 门。
    .PARAMETER Id
        目录里的条目 id（严格校验，防路径穿越）。
    .PARAMETER Url
        ad-hoc 来源：http(s):// / file:// / 本地绝对路径。
    .PARAMETER Sha256
        ad-hoc 模式必填：期望哈希（64 位十六进制）。
    .PARAMETER Apply
        真正下载并校验。不加 = 只预览（不产生任何文件）。
    #>
    param(
        [AllowEmptyString()][string]$Id = '',
        [AllowEmptyString()][string]$Url = '',
        [AllowEmptyString()][string]$Sha256 = '',
        [AllowEmptyString()][string]$Name = '',
        [switch]$Apply
    )
    $verb = 'samples.get'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $changes = New-Object System.Collections.ArrayList

    # ---- 1) 解析条目 ----
    $entry = $null
    $sid = ''
    if (-not [string]::IsNullOrWhiteSpace($Id)) {
        if (-not (Test-LctSampleId -Id $Id)) {
            $null = $errors.Add('id 非法（只允许小写字母数字开头，含 . _ -，最长 64，且不得含路径分隔符或 ..）：' + $Id)
            return New-LctResult -Verb $verb -Errors @($errors) -Data ([pscustomobject]@{ id = $Id; applied = $false })
        }
        $cat = Read-LctSampleCatalogRaw
        $entry = @($cat.entries) | Where-Object { [string]$_.id -eq $Id } | Select-Object -First 1
        if ($null -eq $entry) {
            $null = $errors.Add('目录里没有这个 id：' + $Id + '（可先用 samples.list 看有哪些）')
            return New-LctResult -Verb $verb -Errors @($errors) -Data ([pscustomobject]@{ id = $Id; applied = $false })
        }
        $sid = $Id
        if ([string]::IsNullOrWhiteSpace($Url) -and $null -ne $entry.PSObject.Properties['url']) { $Url = [string]$entry.url }
        if ([string]::IsNullOrWhiteSpace($Sha256) -and $null -ne $entry.PSObject.Properties['sha256']) { $Sha256 = [string]$entry.sha256 }
        if ([string]::IsNullOrWhiteSpace($Name) -and $null -ne $entry.PSObject.Properties['name']) { $Name = [string]$entry.name }
    } else {
        # ad-hoc：必须给 url + sha256；id 由哈希前 12 位派生
        if (-not (Test-LctSampleSha256 -Sha256 $Sha256)) {
            $null = $errors.Add('ad-hoc 获取必须给 -Sha256（64 位十六进制）；没有哈希就没法校验，不允许下载')
            return New-LctResult -Verb $verb -Errors @($errors) -Data ([pscustomobject]@{ applied = $false })
        }
        if ([string]::IsNullOrWhiteSpace($Url)) {
            $null = $errors.Add('ad-hoc 获取必须给 -Url（http(s):// / file:// / 本地绝对路径）')
            return New-LctResult -Verb $verb -Errors @($errors) -Data ([pscustomobject]@{ applied = $false })
        }
        $sid = 'adhoc-' + ([string]$Sha256).Substring(0, 12).ToLowerInvariant()
        if (-not (Test-LctSampleId -Id $sid)) { $sid = 'adhoc-' + [guid]::NewGuid().ToString('N').Substring(0, 12) }
    }

    if (-not (Test-LctSampleSha256 -Sha256 $Sha256)) {
        $msg = '目录条目缺少可用的 sha256：没有哈希就无法校验，拒绝获取（请在 samples\catalog.json 里补上 64 位哈希）'
        if ($null -ne $entry -and $null -ne $entry.PSObject.Properties['notes'] -and [string]$entry.notes -ne '') { $msg += '；条目备注：' + [string]$entry.notes }
        $null = $errors.Add($msg)
        return New-LctResult -Verb $verb -Errors @($errors) -Data ([pscustomobject]@{ id = $sid; applied = $false; needHash = $true })
    }

    $sha256ForProfile = ([string]$Sha256).ToLowerInvariant()
    $storeDir = Get-LctSampleStoreDir
    $destPath = Join-Path $storeDir ($sid + '.sys')
    $provPath = Join-Path $storeDir ($sid + '.json')
    $tmpDir = Join-Path $storeDir '.tmp'
    if (-not (Test-Path -LiteralPath $tmpDir)) { $null = New-Item -ItemType Directory -Path $tmpDir -Force }
    $tmpPath = Join-Path $tmpDir ($sid + '.part')
    $plan = @(
        ('下载 ' + $Url + ' -> ' + $tmpPath),
        ('校验 SHA256 == ' + $Sha256 + '（不符则丢弃）'),
        ('通过后放到 ' + $destPath),
        ('写来源记录 ' + $provPath)
    )

    # ---- 2) 预览 ----
    if (-not $Apply) {
        $st = Get-LctSampleEntryState -Entry ([pscustomobject]@{ id = $sid; sha256 = $Sha256 })
        $null = $changes.Add((New-LctSampleChangeNote -Target $sid -Before $(if ($st.fetched) { '已存在（size=' + $st.sizeBytes + '，hashMatch=' + $st.hashMatch + '）' } else { '(未获取)' }) -After ('下载并校验后写入 ' + $destPath)))
        return New-LctResult -Verb $verb -Warnings @($warnings) -Changes @($changes) -Data ([pscustomobject][ordered]@{
                id = $sid; name = $Name; url = $Url; sha256 = $Sha256; applied = $false
                plan = @($plan); targetPath = $destPath; provenancePath = $provPath
                alreadyFetched = $st.fetched; existingHashMatch = $st.hashMatch
                note = '预览：没有下载任何东西、没有写任何文件'
            })
    }

    # ---- 3) 执行：下载 -> 校验 -> 落盘 -> 记录 ----
    $downloaded = $false
    try {
        if ($Url -match '^https?://') {
            try {
                Invoke-WebRequest -Uri $Url -OutFile $tmpPath -UseBasicParsing -TimeoutSec 180 -ErrorAction Stop
                $downloaded = $true
            } catch {
                $null = $errors.Add('下载失败：' + $_.Exception.Message)
            }
        } elseif ($Url -match '^file://') {
            $lp = ''
            try { $lp = ([uri]$Url).LocalPath } catch { $lp = '' }
            if ($lp -eq '' -or -not (Test-Path -LiteralPath $lp -PathType Leaf)) { $null = $errors.Add('file:// 指向的本地文件不存在：' + $Url) }
            else { Copy-Item -LiteralPath $lp -Destination $tmpPath -Force -ErrorAction Stop; $downloaded = $true }
        } else {
            if (-not (Test-Path -LiteralPath $Url -PathType Leaf)) { $null = $errors.Add('本地来源不存在：' + $Url) }
            else { Copy-Item -LiteralPath $Url -Destination $tmpPath -Force -ErrorAction Stop; $downloaded = $true }
        }
    } catch { $null = $errors.Add('获取异常：' + $_.Exception.Message) }

    if (-not $downloaded) {
        $null = Remove-LctSampleFileSafe -Path $tmpPath
        return New-LctResult -Verb $verb -Errors @($errors) -Warnings @($warnings) -Data ([pscustomobject][ordered]@{ id = $sid; applied = $false; targetPath = $destPath })
    }

    $actual = ''
    try { $actual = [string](Get-FileHash -LiteralPath $tmpPath -Algorithm SHA256 -ErrorAction Stop).Hash } catch { $null = $errors.Add('计算哈希失败：' + $_.Exception.Message) }
    $size = 0
    try { $size = [int64](Get-Item -LiteralPath $tmpPath).Length } catch { }

    if ($size -le 0 -or $size -gt $script:LctSampleMaxBytes) {
        $null = Remove-LctSampleFileSafe -Path $tmpPath
        $null = $errors.Add('下载内容大小异常（' + $size + ' 字节），已丢弃')
        return New-LctResult -Verb $verb -Errors @($errors) -Warnings @($warnings) -Data ([pscustomobject][ordered]@{ id = $sid; applied = $false; bytes = $size })
    }
    if ($actual -eq '' -or ($actual -ine $Sha256)) {
        $null = Remove-LctSampleFileSafe -Path $tmpPath
        $null = $errors.Add('SHA256 不符，已丢弃（期望 ' + $Sha256 + '，实际 ' + $actual + '）。这不是你的操作问题：来源可能换了文件，或目录里的哈希是错的。')
        try { Write-LctLog -Verb $verb -Level 'warn' -Message ('样本哈希不符已丢弃 ' + $sid) -Data @{ expected = $Sha256; actual = $actual; url = $Url } | Out-Null } catch { }
        return New-LctResult -Verb $verb -Errors @($errors) -Warnings @($warnings) -Data ([pscustomobject][ordered]@{ id = $sid; applied = $false; expectedSha256 = $Sha256; actualSha256 = $actual })
    }

    # 通过校验：替换目标文件（旧文件先走回收站）
    $hadOld = Test-Path -LiteralPath $destPath -PathType Leaf
    if ($hadOld) { $null = Remove-LctSampleFileSafe -Path $destPath }
    try {
        Move-Item -LiteralPath $tmpPath -Destination $destPath -Force -ErrorAction Stop
    } catch {
        $null = Remove-LctSampleFileSafe -Path $tmpPath
        $null = $errors.Add('写入目标失败：' + $_.Exception.Message)
        return New-LctResult -Verb $verb -Errors @($errors) -Warnings @($warnings) -Data ([pscustomobject][ordered]@{ id = $sid; applied = $false })
    }

    $prov = [ordered]@{
        id = $sid; name = $Name; sha256 = $Sha256.ToLowerInvariant(); source = $Url
        sizeBytes = $size; fetchedAt = (Get-Date).ToString('s'); file = $destPath
        note = '本文件只是来源记录（审计用）；载荷本体是同目录的 <id>.sys。'
    }
    try { [IO.File]::WriteAllText($provPath, ($prov | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false))) } catch { $null = $warnings.Add('来源记录写入失败：' + $_.Exception.Message) }

    # 若目录条目自带**已验证 profile**（纯数据），自动落盘：拿到样本就有可用的 action，不用自己写结构体
    $profileInfo = $null
    try {
        $profRaw = $null
        if ($null -ne $entry -and $null -ne $entry.PSObject.Properties['profile']) { $profRaw = $entry.profile }
        if ($null -ne $profRaw) {
            $profJson = ($profRaw | ConvertTo-Json -Depth 12)
            # 指纹以实际文件为准（目录里的哈希只是声明）
            $profJson = [regex]::Replace($profJson, '"sha256"\s*:\s*"[0-9a-fA-F]*"', ('"sha256": "' + $sha256ForProfile + '"'), 1)
            $profDir = Join-Path (Get-LctVarDir) 'driver-profiles'
            $profPath = Join-Path $profDir ($sid + '.json')
            if (Test-Path -LiteralPath $profPath) {
                $profileInfo = [pscustomobject][ordered]@{ saved = $false; skipped = $true; id = $sid; path = $profPath; note = '该 profile 已存在：保留现有（不覆盖人工审定过的版本）' }
            } else {
                # Save 内部会先过 schema 校验再落盘；不必先单独 validate（那个函数只接受 -Id/-Path 去磁盘找 profile）
                $saveRes = Save-LctDriverProfile -Id $sid -Json $profJson -Apply
                $profileInfo = [pscustomobject][ordered]@{
                    saved = ($null -ne $saveRes -and $saveRes.ok); skipped = $false; id = $sid; path = $profPath
                    errors = @($saveRes.errors)
                    note = $(if ($null -ne $saveRes -and $saveRes.ok) { '已落盘，可直接 driver.ctl.send -Profile ' + $sid } else { '落盘失败（schema 不合法或写入错误）' })
                }
            }
        }
    } catch { $null = $warnings.Add('自动落盘 profile 失败（不影响已获取的文件）：' + $_.Exception.Message) }

    # 自动起草 profile（只读分析，产物不落盘、不可执行）
    $draftSummary = $null
    try {
        $draftRes = New-LctDriverProfileDraft -Path $destPath
        if ($null -ne $draftRes -and $draftRes.ok) {
            $dd = $draftRes.data
            $draftSummary = [pscustomobject][ordered]@{
                confidence = $dd.confidence; needsReview = $dd.needsReview
                ioctlCandidateCount = $dd.ioctlCandidateCount; devNameXrefCount = $dd.devNameXrefCount
                draftId = $(if ($null -ne $dd.draft) { [string]$dd.draft.id } else { '' })
                note = '草案只读产物，actions 为空、不可直接执行；要发送 IOCTL 必须人工审定后 driver.profile.save'
            }
        }
    } catch { $null = $warnings.Add('自动起草失败（不影响已获取的文件）：' + $_.Exception.Message) }

    $null = $changes.Add((New-LctSampleChangeNote -Target $sid -Before $(if ($hadOld) { '已存在同名文件（已换成校验通过的新文件）' } else { '(未获取)' }) -After ('已写入 ' + $destPath + '（size=' + $size + '，SHA256 校验通过）')))
    try { Write-LctLog -Verb $verb -Level 'change' -Message ('样本获取成功 ' + $sid) -Data @{ sha256 = $Sha256; size = $size; source = $Url; file = $destPath } | Out-Null } catch { }

    return New-LctResult -Verb $verb -Applied -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject][ordered]@{
            id = $sid; name = $Name; url = $Url; sha256 = $Sha256; actualSha256 = $actual
            sizeBytes = $size; applied = $true; targetPath = $destPath; provenancePath = $provPath
            hashVerified = $true; draft = $draftSummary; profile = $profileInfo
            nextStep = ('把 ' + $destPath + ' 交给 driver.load（需要管理员）；或用 driver.profile.draft / driver.profile.save 继续适配')
        })
}

function New-LctSampleChangeNote {
    param([string]$Target = '', [string]$Before = '', [string]$After = '')
    return [pscustomobject][ordered]@{ kind = 'note'; target = $Target; name = 'sample'; before = $Before; after = $After; note = 'samples.get' }
}

Export-ModuleMember -Function Get-LctSampleCatalog, Invoke-LctSampleGet, Test-LctSampleId, Test-LctSampleSha256, Get-LctSampleStoreDir
# ==================== END core\Samples.psm1 ====================
