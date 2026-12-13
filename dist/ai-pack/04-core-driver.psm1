
# ==================== core\Drivers.psm1 ====================
# =====================================================================
# LocalConfigTool - Drivers.psm1
# 职责：自定义驱动加载（口径：指定一个 .sys，把它加载起来）
# 作者：task-1 (backend-drivers)
# 契约：docs\CONTRACT.md §3 Result / §7 铁律 / §10 集成约定 / §11.6 形状 / §12 驱动加载
# 导出（9 个，与 §12.3 逐字一致）：
#   Get-LctDriverStatus            （无参）
#   Get-LctDriverList              -Name
#   Get-LctDriverFileInfo          -Path
#   Load-LctDriver                 -Path -Name -StartType -Stage -Override -Apply
#   Start-LctDriver                -Name -Apply
#   Stop-LctDriver                 -Name -Apply
#   Remove-LctDriverService        -Name -Apply
#   Set-LctDriverTestSigning       -Enable -Disable -Apply
#   Get-LctDriverVerification      -Name
#
# ---- 口径（§12.1，操作者明确要求）----
#  * 功能就是「指定一个 .sys，把它加载起来」。**不对驱动做任何前瞻门槛**：
#    不要求已签名、不检查任何状态。签名与否交给操作系统判定，工具只把系统的
#    返回原文（退出码 + stdout/stderr 全文）照抄回传（577 / 578 / 193 / 1053 …）。
#  * 唯一门槛是「启动类型 / 服务名冲突」这类稳定性与可回滚性保护，与签名无关。
#  * applied=true 只代表我们执行了动作；**是否真的加载成功以系统返回为准**。
#
# ---- 本机实测（2026-10-26，Win10 19045.6466，Windows PowerShell 5.1）----
#  1) sc.exe 必须用「分离 token」形式：create <n> type= kernel binPath= <abs> start= demand。
#     写成单个 token 'binPath= "C:\x y\x.sys"' 时 sc.exe 会把引号**原样存进 ImagePath**
#     （实测存成 ' "C:\...\x.sys"'），驱动加载立刻报 123 文件名语法错误。分离 token 形式下
#     sc.exe 会规范化成 '\??\C:\...\x.sys'，这才是可加载的内核镜像路径（含空格路径也正确）。
#  2) 实测**不要**事后把 ImagePath 改写成不带 '\??\' 的裸路径：裸路径 sc start 直接报 123。
#  3) 无效镜像（把文本存成 .sys）：sc create 成功（Type=1/Start=3），sc start 报
#     '[SC] StartService FAILED with error 193.'；随后 Service Control Manager 记 7000/7026/219。
#     测试全程只用这种无效镜像，**绝不加载任何真实内核代码**。
#  4) sc.exe 的失败文本走 **stdout**（实测 query/start 失败文本都在 stdout，PS 5.1 下经 2>&1
#     会变成 ErrorRecord，本模块两种流都收，判定以退出码 + 合并原文为准）。
#  5) 未成功启动过的驱动服务**不会**出现在 Win32_SystemDriver 里（实测新注册的无效驱动查不到），
#     所以「驱动服务清单」以注册表 HKLM\SYSTEM\CurrentControlSet\Services 为权威来源，CIM 只补 State。
#
# ---- 铁律 ----
#  * 默认只预览，-Apply 才真做；每个动作写审计日志（Write-LctLog）。
#  * system / boot 启动类型必须 -Override（开机即载 = 蓝屏/无法启动高危路径）。
#  * 同名服务已存在 ⇒ 默认拒绝覆盖；-Override 时先 New-LctBackup 导出该服务注册表键。
#  * 卸载只删服务项，**绝不删 .sys 文件**。
#  * 禁止永久删除（Remove-Item 等一律禁止）；文件 UTF-8 带 BOM；.cmd 纯 ASCII。
#  * 不使用 Set-StrictMode；不弹窗；不使用 Write-Host（引擎 stdout 只能是最终 JSON）。
#  * 不用只读自动变量作变量名（$pid/$host/…）；不用 $Args 作形参名（本项目已因此出过事故）。
# =====================================================================

#region 依赖守卫（契约 §10.3 / §10.4）
# 规则：跨模块导入一律带 -Global；可用性以「模块是否装载成功」为准，不用 Get-Command 探测。
$script:LctDrvLoggingModule = Join-Path $PSScriptRoot 'Logging.psm1'
$script:LctDrvBackupModule = Join-Path $PSScriptRoot 'Backup.psm1'
if ((Test-Path -LiteralPath $script:LctDrvLoggingModule) -and (-not (Get-Module -Name Logging))) {
    Import-Module $script:LctDrvLoggingModule -Force -Global -ErrorAction Stop
}
if ((Test-Path -LiteralPath $script:LctDrvBackupModule) -and (-not (Get-Module -Name Backup))) {
    Import-Module $script:LctDrvBackupModule -Force -Global -ErrorAction Stop
}
$script:LctDrvLoaded = [bool](Get-Module -Name Logging)
#endregion

#region 常量
$script:LctDrvStartAllowed = @('demand', 'system', 'boot', 'auto')
$script:LctDrvSelfPrefix = 'lctdrv'

# sc.exe / 内核返回码 → 参考解释。**这只是给读者的参考，系统原文永远照抄在 verdict.message 里。**
$script:LctDrvCodeHint = @{
    '1'    = '请求的服务不存在'
    '2'    = '系统找不到指定的文件（binPath 指向的 .sys 不存在）'
    '5'    = '拒绝访问（需要管理员 / SYSTEM 权限）'
    '19'   = '介质写保护'
    '87'   = '参数不正确'
    '123'  = '文件名、目录名或卷标语法不正确（ImagePath 不是可加载的内核镜像路径）'
    '127'  = '找不到指定的程序（导出/入口缺失）'
    '193'  = '不是有效的 Win32 应用程序（.sys 不是有效的 PE/驱动镜像格式）'
    '219'  = '驱动加载失败（原文见系统日志 Service Control Manager 219）'
    '577'  = '系统无法验证该文件的数字签名（DSE 拦截未签名 / 签名无效的驱动）'
    '578'  = '该文件的数字签名无效或已被篡改'
    '1053' = '服务没有及时响应启动或控制请求（SCM 超时：驱动入口未按期返回）'
    '1058' = '服务已被禁用，无法启动'
    '1060' = '指定的服务未安装'
    '1062' = '服务尚未启动'
    '1073' = '指定的服务已存在'
    '1290' = '代码完整性策略阻止加载未签名 / 不受信任的驱动（WDAC / CI 强制）'
}
#endregion

#region 私有：日志 / 结果条目 / 目录 / 文本落盘
function Write-LctDrvLog {
    param([string]$Verb = 'driver', [string]$Level = 'info', [string]$Message = '', $Data = $null)
    try { return [string](Write-LctLog -Verb $Verb -Level $Level -Message $Message -Data $Data) } catch { return '' }
}

function New-LctDrvChange {
    param([string]$Target = '', [string]$Name = '', [string]$Before = '', [string]$After = '', [string]$Note = '', [string]$Kind = 'note')
    return [pscustomobject][ordered]@{ kind = $Kind; target = $Target; name = $Name; before = $Before; after = $After; note = $Note }
}

function Ensure-LctDrvDir {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    if (-not (Test-Path -LiteralPath $Path)) { $null = New-Item -ItemType Directory -Path $Path -Force }
    return $Path
}

function Write-LctDrvTextBom {
    # UTF-8 带 BOM（PS 5.1 才不会把中文按 GBK 解析）
    param([string]$Path, [AllowEmptyString()][string]$Text = '')
    $enc = New-Object System.Text.UTF8Encoding($true)
    [IO.File]::WriteAllText($Path, $Text, $enc)
    return $Path
}

function Write-LctDrvTextAsciiCrlf {
    # .cmd 必须纯 ASCII + CRLF（cmd.exe 按 OEM 代码页读它）
    param([string]$Path, [AllowEmptyString()][string]$Text = '')
    $t = $Text -replace "`r?`n", "`r`n"
    $enc = New-Object System.Text.ASCIIEncoding
    [IO.File]::WriteAllText($Path, $t, $enc)
    return $Path
}

function ConvertTo-LctDrvJson {
    param($Object, [int]$Depth = 10)
    return [string]($Object | ConvertTo-Json -Depth $Depth)
}

function First-LctDrvLine {
    # 把多行原文压成一行，便于塞进 changes / warnings；不改字，只合并空白。
    param([AllowEmptyString()][string]$Text = '', [int]$Max = 200)
    $t = ([string]$Text -replace '\s+', ' ').Trim()
    if ($t.Length -gt $Max) { return ($t.Substring(0, $Max) + '...') }
    return $t
}

function Format-LctDrvToken {
    param([AllowEmptyString()][string]$Token = '')
    if ($Token -match '\s') { return ('"' + $Token + '"') }
    return $Token
}
#endregion

#region 私有：路径 / 服务名 / 注册表画像
function Get-LctDrvBaseDir {
    # 不用 Get-LctVarDir（那会顺带建 logs/backups 目录）：只读 getter 也要保持「不落盘」的语义
    if (-not [string]::IsNullOrWhiteSpace($env:LCT_VAR_DIR)) { return $env:LCT_VAR_DIR }
    return (Join-Path (Get-LctToolRoot) 'var')
}

function Get-LctDrvSystemDir { return (Join-Path $env:SystemRoot 'System32') }
function Get-LctDrvSystemDriversDir { return (Join-Path $env:SystemRoot 'System32\drivers') }
function Get-LctDrvScExe { return (Join-Path (Get-LctDrvSystemDir) 'sc.exe') }
function Get-LctDrvBcdeditExe { return (Join-Path (Get-LctDrvSystemDir) 'bcdedit.exe') }

function Test-LctDrvServiceName {
    # 服务名白名单：字母数字 + _ . -（避免把不可信字符串拼进注册表路径 / sc 参数）
    param([AllowEmptyString()][string]$Name = '')
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    if ($Name.Length -gt 128) { return $false }
    return [bool]($Name -match '^[A-Za-z0-9_.\-]+$')
}

function Get-LctDrvServiceKeyPath {
    param([string]$Name)
    return ('HKLM:\SYSTEM\CurrentControlSet\Services\' + $Name)
}

function Get-LctDrvStartText {
    param([int]$Start = -1)
    if ($Start -eq 0) { return 'boot' }
    if ($Start -eq 1) { return 'system' }
    if ($Start -eq 2) { return 'auto' }
    if ($Start -eq 3) { return 'demand' }
    if ($Start -eq 4) { return 'disabled' }
    return 'unknown'
}

function Get-LctDrvTypeText {
    param([int]$Type = -1)
    if ($Type -lt 0) { return 'unknown' }
    $parts = New-Object System.Collections.ArrayList
    if (($Type -band 1) -eq 1) { $null = $parts.Add('kernel') }
    if (($Type -band 2) -eq 2) { $null = $parts.Add('filesystem') }
    if (($Type -band 16) -eq 16) { $null = $parts.Add('own-process') }
    if (($Type -band 32) -eq 32) { $null = $parts.Add('share-process') }
    if (($Type -band 256) -eq 256) { $null = $parts.Add('interactive') }
    if ($parts.Count -eq 0) { return ('0x' + ('{0:X}' -f $Type)) }
    return ($parts -join '+')
}

function ConvertTo-LctDrvLocalPath {
    # 注册表 ImagePath 常见三种形态：'\??\C:\...'、'\SystemRoot\System32\...'、'System32\...'
    # 返回「本地文件系统路径」（去掉 \??\ 与包裹引号；\SystemRoot 展开为 %SystemRoot%）。
    param([AllowEmptyString()][string]$ImagePath = '')
    $p = ([string]$ImagePath).Trim()
    if ($p.Length -gt 2 -and $p.StartsWith('"') -and $p.EndsWith('"')) { $p = $p.Substring(1, $p.Length - 2) }
    $p = $p -replace '^\\\?\?\\', ''
    if ($p -match '(?i)^\\SystemRoot\\') { $p = (Join-Path $env:SystemRoot $p.Substring(12)) }
    elseif ($p -match '(?i)^System32\\') { $p = (Join-Path $env:SystemRoot $p) }
    return $p.Trim()
}

function Get-LctDrvServiceRegistration {
    # 服务项的权威画像（注册表为准；本工具创建的服务也一定能读到）
    param([Parameter(Mandatory)][string]$Name)
    $keyPath = Get-LctDrvServiceKeyPath -Name $Name
    $exists = $false
    try { $exists = [bool](Test-Path -LiteralPath $keyPath) } catch { $exists = $false }
    $rawType = -1
    $rawStart = -1
    $imageRaw = ''
    $display = ''
    $objectName = ''
    $group = ''
    $readError = ''
    if ($exists) {
        try {
            $k = Get-ItemProperty -LiteralPath $keyPath -ErrorAction Stop
            if ($null -ne $k) {
                if ($null -ne $k.PSObject.Properties['Type']) { try { $rawType = [int]$k.Type } catch { $rawType = -1 } }
                if ($null -ne $k.PSObject.Properties['Start']) { try { $rawStart = [int]$k.Start } catch { $rawStart = -1 } }
                if ($null -ne $k.PSObject.Properties['ImagePath']) { $imageRaw = [string]$k.ImagePath }
                if ($null -ne $k.PSObject.Properties['DisplayName']) { $display = [string]$k.DisplayName }
                if ($null -ne $k.PSObject.Properties['ObjectName']) { $objectName = [string]$k.ObjectName }
                if ($null -ne $k.PSObject.Properties['Group']) { $group = [string]$k.Group }
            }
        } catch { $readError = $_.Exception.Message }
    }
    return [pscustomobject][ordered]@{
        name        = $Name
        keyPath     = $keyPath
        exists      = $exists
        type        = $rawType
        typeText    = (Get-LctDrvTypeText -Type $rawType)
        start       = $rawStart
        startMode   = (Get-LctDrvStartText -Start $rawStart)
        imagePath   = $imageRaw
        localPath   = (ConvertTo-LctDrvLocalPath -ImagePath $imageRaw)
        displayName = $display
        objectName  = $objectName
        group       = $group
        readError   = $readError
    }
}

function Get-LctDrvCimDriver {
    param([string]$Name = '')
    if (-not (Test-LctDrvServiceName -Name $Name)) { return $null }
    try {
        $d = Get-CimInstance -ClassName Win32_SystemDriver -Filter ("Name='" + $Name + "'") -ErrorAction Stop
        if ($null -eq $d) { return $null }
        return $d
    } catch { return $null }
}

function Get-LctDrvCimStateMap {
    # 一次拉全（446 项 ~0.5s），避免逐条 CIM 查询
    $map = @{}
    $total = 0
    $err = ''
    try {
        foreach ($d in @(Get-CimInstance -ClassName Win32_SystemDriver -ErrorAction Stop)) {
            $total++
            if ($null -ne $d.Name) { $map[[string]$d.Name] = [string]$d.State }
        }
    } catch { $err = $_.Exception.Message }
    return [pscustomobject][ordered]@{ map = $map; total = $total; error = $err }
}
#endregion

#region 私有：原生工具（sc.exe / bcdedit.exe）调用与判定
function Invoke-LctDrvTool {
    # 捕获：退出码 + stdout + stderr + 合并原文。
    # 注意：sc.exe 的失败文本常在 stdout；PS 5.1 下 2>&1 会把原生 stderr 变成 ErrorRecord，
    # 所以两种流都收，message 用合并后的原文（不改写、不美化）。
    param([Parameter(Mandatory)][string]$FilePath, [string[]]$Arguments = @())
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $outList = New-Object System.Collections.ArrayList
    $errList = New-Object System.Collections.ArrayList
    $exit = -1
    try {
        $raw = @(& $FilePath @Arguments 2>&1)
        $exit = [int]$LASTEXITCODE
        foreach ($item in $raw) {
            if ($null -eq $item) { continue }
            if ($item -is [System.Management.Automation.ErrorRecord]) {
                $t = ''
                try { $t = [string]$item.Exception.Message } catch { $t = '' }
                if ([string]::IsNullOrWhiteSpace($t)) { try { $t = [string]$item.ToString() } catch { $t = '' } }
                $null = $errList.Add($t)
            } else {
                $null = $outList.Add([string]$item)
            }
        }
    } catch {
        $exit = -1
        $null = $errList.Add([string]$_.Exception.Message)
    } finally {
        $ErrorActionPreference = $prev
    }
    $stdoutText = ((@($outList) | ForEach-Object { [string]$_ }) -join "`n").Trim()
    $stderrText = ((@($errList) | ForEach-Object { [string]$_ }) -join "`n").Trim()
    $merged = $stdoutText
    if (-not [string]::IsNullOrEmpty($stderrText)) {
        if ([string]::IsNullOrWhiteSpace($merged)) { $merged = $stderrText } else { $merged = $merged + "`n" + $stderrText }
    }
    return [pscustomobject][ordered]@{
        file      = $FilePath
        arguments = @($Arguments)
        exitCode  = $exit
        stdout    = $stdoutText
        stderr    = $stderrText
        message   = $merged
    }
}

function ConvertTo-LctDrvExitHint {
    param([int]$Code = 0)
    $key = [string]$Code
    if ($script:LctDrvCodeHint.ContainsKey($key)) { return [string]$script:LctDrvCodeHint[$key] }
    return ''
}

function New-LctDrvVerdict {
    # 统一判定对象：exitCode / message（系统原文）/ osBlocked。
    # applied=true 只代表我们执行了动作；系统是否接受，看这里。
    param(
        [string]$Action = '',
        $Tool = $null,
        [switch]$OsBlocked,
        [string]$GoalMet = '',
        [string]$Extra = ''
    )
    $code = -1
    $msg = ''
    $stdoutText = ''
    $stderrText = ''
    if ($null -ne $Tool) {
        try { $code = [int]$Tool.exitCode } catch { $code = -1 }
        $msg = [string]$Tool.message
        $stdoutText = [string]$Tool.stdout
        $stderrText = [string]$Tool.stderr
    }
    $hex = ''
    if ($code -lt 0) { $hex = '0x' + ('{0:X8}' -f ([int64]$code + 4294967296)) }
    return [pscustomobject][ordered]@{
        action         = $Action
        exitCode       = $code
        exitCodeHex    = $hex
        message        = $msg
        stdout         = $stdoutText
        stderr         = $stderrText
        osBlocked      = [bool]$OsBlocked
        systemAccepted = ($code -eq 0)
        hint           = (ConvertTo-LctDrvExitHint -Code $code)
        goalMet        = $GoalMet
        note           = $Extra
    }
}

function Get-LctDrvCreateArguments {
    # 实测：必须是分离 token；sc.exe 会自行规范成 '\??\<abs>'。
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$BinPath, [string]$StartType = 'demand')
    return @('create', $Name, 'type=', 'kernel', 'binPath=', $BinPath, 'start=', $StartType)
}
#endregion

#region 私有：文件哈希 / 签名摘要（**仅信息，不作为门槛**）
function Get-LctDrvSignatureSummary {
    param([AllowEmptyString()][string]$Path = '')
    $o = [ordered]@{
        status = ''
        statusMessage = ''
        signerSubject = ''
        signerThumbprint = ''
        signerNotBefore = ''
        signerNotAfter = ''
        signatureClass = 'unknown'
        isMicrosoftSigner = $false
        likelyTestSigned = $false
        isSelfSigned = $false
        error = ''
    }
    if ([string]::IsNullOrWhiteSpace($Path)) { $o.error = '空路径'; return [pscustomobject]$o }
    try {
        $sig = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
        if ($null -ne $sig) {
            $o.status = [string]$sig.Status
            $o.statusMessage = [string]$sig.StatusMessage
            $cert = $sig.SignerCertificate
            if ($null -ne $cert) {
                $o.signerSubject = [string]$cert.Subject
                $o.signerThumbprint = [string]$cert.Thumbprint
                try { $o.signerNotBefore = $cert.NotBefore.ToString('s') } catch { }
                try { $o.signerNotAfter = $cert.NotAfter.ToString('s') } catch { }
            }
        }
    } catch {
        $o.error = $_.Exception.Message
    }
    $subj = [string]$o.signerSubject
    if ($subj -match '(?i)Microsoft') { $o.isMicrosoftSigner = $true }
    $st = [string]$o.status
    if ([string]::IsNullOrWhiteSpace($subj)) {
        if ($st -eq 'NotSigned') { $o.signatureClass = 'unsigned' }
        elseif ($st -eq 'UnknownError' -or $st -eq '') { $o.signatureClass = 'not-a-valid-image-or-unsigned' }
        else { $o.signatureClass = 'untrusted-no-cert' }
    } else {
        # 自签判定：Subject == Issuer，或链状态为 UntrustedRoot / NotTrusted。
        # 只有「自签」才算 test-signing；正规厂商证书（如 MICRO-STAR 走 GlobalSign 链、时间戳有效）
        # 必须归为 valid-vendor —— 不能因为「非微软」就误标成 test-signed（实测踩过：RTCore64 被误报）。
        $isSelfSigned = $false
        if ($null -ne $cert) {
            try { if ([string]$cert.Subject -eq [string]$cert.Issuer) { $isSelfSigned = $true } } catch { }
            if (-not $isSelfSigned -and $null -ne $sig) {
                try {
                    foreach ($csItem in @($sig.ChainStatus)) {
                        if ([string]$csItem.Status -match '(?i)^(UntrustedRoot|NotTrusted|PartialChain)$') { $isSelfSigned = $true; break }
                        if ([string]$csItem.StatusInformation -match '(?i)untrusted root|not trusted root') { $isSelfSigned = $true; break }
                    }
                } catch { }
            }
        }
        $o.isSelfSigned = $isSelfSigned
        if ($st -eq 'Valid') {
            if ($o.isMicrosoftSigner) { $o.signatureClass = 'microsoft-signed' }
            elseif ($isSelfSigned) { $o.signatureClass = 'valid-self-signed（test-signing 自签证书）'; $o.likelyTestSigned = $true }
            else { $o.signatureClass = 'valid-vendor（正规厂商签名，证书链受信）' }
        } else {
            $o.signatureClass = 'signed-but-not-trusted（自签 / 测试签名 / 链不受信）'
            $o.likelyTestSigned = $true
        }
    }
    return [pscustomobject]$o
}

function Get-LctDrvFileInfoInternal {
    param([AllowEmptyString()][string]$Path = '')
    $o = [ordered]@{
        path = $Path
        fullPath = ''
        exists = $false
        isFile = $false
        extension = ''
        lengthBytes = 0
        lastWrite = ''
        sha256 = ''
        isSysExtension = $false
        signatureClass = 'unknown'
        signatureStatus = ''
        signatureStatusMessage = ''
        signerSubject = ''
        signerThumbprint = ''
        signerNotBefore = ''
        signerNotAfter = ''
        isMicrosoftSigner = $false
        likelyTestSigned = $false
        note = '签名摘要仅作信息展示，**不作为加载门槛**（未签名镜像照样交给系统判定）'
        error = ''
    }
    if ([string]::IsNullOrWhiteSpace($Path)) { $o.error = '缺少路径'; return [pscustomobject]$o }
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        $o.exists = $true
        $o.fullPath = [string]$item.FullName
        $o.isFile = (-not $item.PSIsContainer)
        $o.extension = [string]$item.Extension
        $o.isSysExtension = ($o.extension -ieq '.sys')
        if ($o.isFile) {
            $o.lengthBytes = [long]$item.Length
            $o.lastWrite = $item.LastWriteTime.ToString('s')
        }
    } catch {
        $o.error = $_.Exception.Message
        return [pscustomobject]$o
    }
    if ($o.isFile) {
        try { $o.sha256 = [string](Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash } catch { $o.sha256 = '' }
        $sig = Get-LctDrvSignatureSummary -Path $Path
        $o.signatureClass = $sig.signatureClass
        $o.signatureStatus = $sig.status
        $o.signatureStatusMessage = $sig.statusMessage
        $o.signerSubject = $sig.signerSubject
        $o.signerThumbprint = $sig.signerThumbprint
        $o.signerNotBefore = $sig.signerNotBefore
        $o.signerNotAfter = $sig.signerNotAfter
        $o.isMicrosoftSigner = $sig.isMicrosoftSigner
        $o.likelyTestSigned = $sig.likelyTestSigned
    $o.isSelfSigned = $sig.isSelfSigned
        if (-not [string]::IsNullOrEmpty([string]$sig.error)) { $o.error = $sig.error }
    }
    return [pscustomobject]$o
}
#endregion

#region 私有：系统前提探测（Secure Boot / bcdedit / DeviceGuard）
function Get-LctDrvSecureBoot {
    $val = $null
    $src = 'unknown'
    $note = ''
    try {
        $val = [bool](Confirm-SecureBootUEFI -ErrorAction Stop)
        $src = 'Confirm-SecureBootUEFI'
    } catch { $note = $_.Exception.Message }
    if ($null -eq $val) {
        try {
            $k = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' -Name UEFISecureBootEnabled -ErrorAction Stop
            if ($null -ne $k) {
                $val = ([int]$k.UEFISecureBootEnabled -eq 1)
                $src = 'registry UEFISecureBootEnabled'
            }
        } catch { if ([string]::IsNullOrEmpty($note)) { $note = $_.Exception.Message } }
    }
    if ($null -eq $val) { $src = 'unavailable' }
    return [pscustomobject][ordered]@{ value = $val; source = $src; error = $note }
}

function Get-LctDrvBcdSetting {
    # 优先 bcdedit /enum {current}（按行解析），失败则退到 SystemStartOptions。
    param([Parameter(Mandatory)][string]$Key)
    $vals = New-Object System.Collections.ArrayList
    $sources = New-Object System.Collections.ArrayList
    $raw = New-Object System.Collections.ArrayList
    $toolMsg = ''
    $exit = -1
    try {
        $t = Invoke-LctDrvTool -FilePath (Get-LctDrvBcdeditExe) -Arguments @('/enum', '{current}')
        $exit = [int]$t.exitCode
        $toolMsg = [string]$t.message
        if ($exit -eq 0) {
            foreach ($line in @([string]$t.stdout -split "`n")) {
                $ln = ([string]$line).Trim()
                if ($ln -match ('(?i)^' + [regex]::Escape($Key) + '\s+(\S+)')) {
                    $null = $vals.Add([string]$Matches[1])
                    $null = $sources.Add('bcdedit')
                    $null = $raw.Add($ln)
                }
            }
        }
    } catch { $toolMsg = $_.Exception.Message }
    if ($vals.Count -eq 0) {
        try {
            $v = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control' -Name SystemStartOptions -ErrorAction Stop
            if ($null -ne $v) {
                $sso = ([string]$v.SystemStartOptions).Trim()
                $null = $raw.Add('SystemStartOptions = ' + $sso)
                if ($Key -ieq 'testsigning' -and $sso -match '(?i)\bTESTSIGNING\b') {
                    $null = $vals.Add('Yes'); $null = $sources.Add('SystemStartOptions')
                } elseif ($Key -ieq 'nointegritychecks' -and $sso -match '(?i)\bNOINTEGRITYCHECKS\b') {
                    $null = $vals.Add('Yes'); $null = $sources.Add('SystemStartOptions')
                }
            }
        } catch { }
    }
    $value = ''
    $source = 'unknown'
    if ($vals.Count -gt 0) {
        $value = [string]$vals[$vals.Count - 1]
        $source = [string]$sources[$sources.Count - 1]
    } elseif ($exit -eq 0) {
        $value = 'No'
        $source = 'bcdedit(未列出=缺省 No)'
    }
    return [pscustomobject][ordered]@{
        key = $Key
        value = $value
        source = $source
        rawLines = @($raw)
        bcdeditExitCode = $exit
        bcdeditMessage = $toolMsg
    }
}

function Get-LctDrvDeviceGuard {
    $o = [ordered]@{
        available = $false
        vbsStatus = -1
        vbsStatusText = 'unknown'
        securityServicesRunning = @()
        securityServicesConfigured = @()
        hvciRunning = $false
        hvciConfigured = $false
        error = ''
    }
    try {
        $dg = Get-CimInstance -Namespace 'root\Microsoft\Windows\DeviceGuard' -ClassName Win32_DeviceGuard -ErrorAction Stop
        if ($null -ne $dg) {
            $o.available = $true
            try { $o.vbsStatus = [int]$dg.VirtualizationBasedSecurityStatus } catch { $o.vbsStatus = -1 }
            $o.securityServicesRunning = @($dg.SecurityServicesRunning)
            $o.securityServicesConfigured = @($dg.SecurityServicesConfigured)
            $o.hvciRunning = (@($dg.SecurityServicesRunning) -contains 2)
            $o.hvciConfigured = (@($dg.SecurityServicesConfigured) -contains 2)
        }
    } catch { $o.error = $_.Exception.Message }
    if ($o.vbsStatus -eq 0) { $o.vbsStatusText = '0 = 未启用' }
    elseif ($o.vbsStatus -eq 1) { $o.vbsStatusText = '1 = 已启用但未运行' }
    elseif ($o.vbsStatus -eq 2) { $o.vbsStatusText = '2 = 已启用并运行' }
    if (-not $o.available) {
        try {
            $hi = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity' -Name Enabled -ErrorAction Stop
            if ($null -ne $hi) { $o.hvciConfigured = ([int]$hi.Enabled -eq 1) }
        } catch { }
    }
    return [pscustomobject]$o
}

function Test-LctDrvTestSigningGate {
    # 纯判定函数（可被测试直接调用）：Secure Boot=True 时**拒绝开启** test-signing。
    param([string]$Action = 'enable', $SecureBoot = $null)
    $blocked = (($Action -eq 'enable') -and ($SecureBoot -eq $true))
    $reason = '允许（未命中协议禁止项）'
    if ($blocked) { $reason = 'Secure Boot=True：UEFI 会校验启动路径上的镜像签名，开启 test-signing 不被允许（协议拒绝）' }
    return [pscustomobject][ordered]@{
        action     = $Action
        secureBoot = $SecureBoot
        allowed    = (-not $blocked)
        reason     = $reason
    }
}

function Get-LctDrvSelfManagedServices {
    # 自管服务 = 名称以 lctdrv 开头的服务项（本工具创建；契约 §12.2 实测该前缀无占用）
    $items = New-Object System.Collections.ArrayList
    try {
        foreach ($k in @(Get-ChildItem -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services' -ErrorAction SilentlyContinue | Sort-Object PSChildName)) {
            $nm = [string]$k.PSChildName
            if ($nm -notlike ($script:LctDrvSelfPrefix + '*')) { continue }
            $reg = Get-LctDrvServiceRegistration -Name $nm
            $cim = Get-LctDrvCimDriver -Name $nm
            $state = 'unknown'
            if ($null -ne $cim) { $state = [string]$cim.State }
            $null = $items.Add([pscustomobject][ordered]@{
                    name      = $nm
                    state     = $state
                    startMode = $reg.startMode
                    typeText  = $reg.typeText
                    imagePath = $reg.imagePath
                    keyPath   = $reg.keyPath
                })
        }
    } catch { }
    return @($items)
}
#endregion

#region 导出：只读 getter
function Get-LctDrvElevationMessage {
    # 未提权时的统一提示：不只要说"需要管理员权限"，还要给出**动作顺序**（先提权、再加载驱动）。
    # 依赖 Capabilities 模块时给出精确的完整性级别与完整指引；模块缺失时退化但仍保留顺序说明。
    param([AllowEmptyString()][string]$Action = '加载驱动')
    $integ = 'Unknown'
    try { $integ = [string](Get-LctCapIntegrityLevel).name } catch { }
    try {
        $gate = Test-LctCapabilityDriverLoad -IsAdmin $false -Action $Action -IntegrityName $integ
        if ($null -ne $gate -and [string]$gate.hint -ne '') {
            return ([string]$gate.message + '；本次未做任何改动。' + [string]$gate.hint)
        }
    } catch { }
    return ('需要管理员/SYSTEM 权限才能' + $Action + '：当前进程是' + $integ + '（未提权）；本次未做任何改动。' +
        '本工具默认以普通权限运行，无法注册/启动内核驱动 —— 请**先**用「提权」路线（把漏洞组件当插件加载，例如 plugins\cve-2026-49176）' +
        '把自己提升到管理员/SYSTEM，**再**回到本工具执行该操作；顺序不能反。')
}

function Get-LctDriverStatus {
    # 只读：Secure Boot / testsigning / nointegritychecks / VBS·HVCI / 驱动总数与运行数 / 自管服务
    $verb = 'driver.status'
    $secureBoot = Get-LctDrvSecureBoot
    $ts = Get-LctDrvBcdSetting -Key 'testsigning'
    $nic = Get-LctDrvBcdSetting -Key 'nointegritychecks'
    $dg = Get-LctDrvDeviceGuard
    $cim = Get-LctDrvCimStateMap
    $running = 0
    foreach ($stateVal in @($cim.map.Values)) { if ([string]$stateVal -ieq 'Running') { $running++ } }
    $self = @(Get-LctDrvSelfManagedServices)
    $driversDir = Get-LctDrvSystemDriversDir
    $dirExists = $false
    try { $dirExists = [bool](Test-Path -LiteralPath $driversDir -PathType Container) } catch { $dirExists = $false }
    $elevated = $false
    try { $elevated = [bool](Test-LctElevated) } catch { $elevated = $false }
    $bcdLines = @()
    $bcdLines += @($ts.rawLines)
    foreach ($l in @($nic.rawLines)) { if ($bcdLines -notcontains $l) { $bcdLines += $l } }
    try { Write-LctDrvLog -Verb $verb -Level info -Message '读取驱动加载前提状态' -Data @{ testSigning = $ts.value; secureBoot = $secureBoot.value; driverTotal = $cim.total; driverRunning = $running } | Out-Null } catch { }

    return [pscustomobject][ordered]@{
        checkedAt              = (Get-Date).ToString('s')
        elevated               = $elevated
        secureBoot             = $secureBoot.value
        secureBootSource       = $secureBoot.source
        secureBootProbeError   = $secureBoot.error
        testSigning            = $ts.value
        testSigningSource      = $ts.source
        testSigningBcdLines    = @($ts.rawLines)
        testSigningNote        = 'bcdedit /enum {current} 的原文见 testSigningBcdLines；本机实测 2026-10-26 testsigning=Yes（无需重启即生效）'
        noIntegrityChecks      = $nic.value
        noIntegrityChecksSource = $nic.source
        bcdeditRawLines        = @($bcdLines)
        bcdeditExitCode        = $ts.bcdeditExitCode
        bcdeditMessage         = $ts.bcdeditMessage
        vbs                    = [pscustomobject][ordered]@{
            available                 = $dg.available
            status                    = $dg.vbsStatus
            statusText                = $dg.vbsStatusText
            securityServicesRunning   = @($dg.securityServicesRunning)
            securityServicesConfigured = @($dg.securityServicesConfigured)
            hvciRunning               = $dg.hvciRunning
            hvciConfigured            = $dg.hvciConfigured
            error                     = $dg.error
        }
        driverTotal            = $cim.total
        driverRunning          = $running
        cimError               = $cim.error
        driversDirectory       = $driversDir
        driversDirectoryExists = $dirExists
        driversDirectoryWritable = $null
        driversDirectoryWritableNote = '未探测（只读 getter 不写盘）；契约 §12.2 实测可写=True（本机前提，不重复探测）'
        selfManagedPrefix      = $script:LctDrvSelfPrefix
        selfManagedServices    = @($self)
        selfManagedCount       = @($self).Count
        limitations            = @(
            '本工具不做签名 / 状态前瞻校验：未签名或无效镜像照样交给系统判定，原文照抄回传',
            '驱动服务清单以注册表 Services 键为权威：从未成功启动过的驱动不会出现在 Win32_SystemDriver 里'
        )
    }
}

function Get-LctDriverList {
    # 驱动服务清单（仅信息：state / startMode / sha256 / 签名摘要）
    # 注意：形参必须写成 param()（简单函数里漏了 param 的话，-Name 会被自动变量 $args 顶掉而静默为空）
    param([AllowEmptyString()][string]$Name = '')
    $verb = 'driver.list'
    $filterRaw = ([string]$Name).Trim()
    $filterOk = $true
    $err = ''
    if ($filterRaw -ne '' -and -not ($filterRaw -match '^[A-Za-z0-9_.\-*?]+$')) {
        $filterOk = $false
        $err = '服务名过滤串含非法字符（只允许字母数字与 _ . - * ?）：' + $filterRaw
    }
    $cim = Get-LctDrvCimStateMap
    if (-not [string]::IsNullOrEmpty([string]$cim.error) -and [string]::IsNullOrEmpty($err)) { $err = 'Win32_SystemDriver 枚举失败：' + $cim.error }
    $all = New-Object System.Collections.ArrayList
    $total = 0
    if ($filterOk) {
        try {
            foreach ($k in @(Get-ChildItem -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services' -ErrorAction SilentlyContinue | Sort-Object PSChildName)) {
                $nm = [string]$k.PSChildName
                $reg = Get-LctDrvServiceRegistration -Name $nm
                if ($reg.type -lt 0) { continue }
                $isDriver = ((($reg.type -band 1) -eq 1) -or (($reg.type -band 2) -eq 2))
                if (-not $isDriver) { continue }
                $total++
                if ($filterRaw -ne '') {
                    if ($filterRaw -match '[\*\?]') { if ($nm -notlike $filterRaw) { continue } }
                    elseif ($nm -ine $filterRaw) { continue }
                }
                $state = 'stopped'
                if ($cim.map.ContainsKey($nm)) { $state = [string]$cim.map[$nm] }
                $null = $all.Add([pscustomobject][ordered]@{
                        name             = $nm
                        state            = $state
                        startMode        = $reg.startMode
                        type             = $reg.type
                        typeText         = $reg.typeText
                        path             = $reg.localPath
                        imagePathRaw     = $reg.imagePath
                        keyPath          = $reg.keyPath
                        sha256           = ''
                        signatureClass   = ''
                        signatureStatus  = ''
                        signerSubject    = ''
                        likelyTestSigned = $false
                        infoChecked      = $false
                    })
            }
        } catch {
            if (-not $err) { $err = '枚举服务注册表失败：' + $_.Exception.Message }
        }
    }
    # 全量签名核验实测 ~9s/446 项（只读信息，不值得每次页面刷新都付这个代价）：
    # 仅在「有过滤」或「条目数 <= 60」时核验 sha256 + 签名摘要。
    $infoChecked = 0
    if (@($all).Count -le 60) {
        for ($i = 0; $i -lt @($all).Count; $i++) {
            $p = [string]$all[$i].path
            if ([string]::IsNullOrWhiteSpace($p)) { continue }
            try {
                if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { continue }
                $all[$i].sha256 = [string](Get-FileHash -LiteralPath $p -Algorithm SHA256 -ErrorAction Stop).Hash
                $sig = Get-LctDrvSignatureSummary -Path $p
                $all[$i].signatureClass = [string]$sig.signatureClass
                $all[$i].signatureStatus = [string]$sig.status
                $all[$i].signerSubject = [string]$sig.signerSubject
                $all[$i].likelyTestSigned = [bool]$sig.likelyTestSigned
                $all[$i].infoChecked = $true
                $infoChecked++
            } catch { }
        }
    }
    try { Write-LctDrvLog -Verb $verb -Level info -Message ('列出驱动服务 filter=' + $filterRaw) -Data @{ count = @($all).Count; total = $total; infoChecked = $infoChecked } | Out-Null } catch { }

    $elevated = $false
    try { $elevated = [bool](Test-LctElevated) } catch { $elevated = $false }
    return [pscustomobject][ordered]@{
        items          = @($all)
        count          = @($all).Count
        total          = $total
        filtered       = ($filterRaw -ne '')
        filter         = $filterRaw
        infoChecked    = $infoChecked
        infoSkipped    = (@($all).Count - $infoChecked)
        infoPolicy     = 'sha256/签名摘要仅在「有过滤」或「条目数 <= 60」时核验（全量签名核验实测 ~9s/446 项）；签名只是信息，不作为加载门槛'
        cimDriverTotal = $cim.total
        driversDirectory = (Get-LctDrvSystemDriversDir)
        elevated       = $elevated
        error          = $err
        note           = '清单以注册表 Services 键为权威（Win32_SystemDriver 不列出从未成功启动过的驱动服务）'
    }
}

function Get-LctDriverFileInfo {
    # 单个 .sys 的 hash + 签名摘要（仅信息，不作为门槛；无效文件也不崩）
    # 注意：形参必须写成 param()（简单函数里漏了 param 的话，-Path 会被自动变量 $args 顶掉而静默为空）
    param([AllowEmptyString()][string]$Path = '')
    $info = Get-LctDrvFileInfoInternal -Path $Path
    try { Write-LctDrvLog -Verb 'driver.info' -Level info -Message '读取驱动文件信息' -Data @{ path = [string]$Path; exists = $info.exists; sha256 = $info.sha256; signatureStatus = $info.signatureStatus } | Out-Null } catch { }
    return $info
}
#endregion

#region 导出：动作（默认预览，-Apply 才真做）
function Load-LctDriver {
    # 主功能：注册（若不存在）+ 启动。返回 SCM 真实结果与错误原文。
    param(
        [AllowEmptyString()][string]$Path = '',
        [AllowEmptyString()][string]$Name = '',
        [AllowEmptyString()][string]$StartType = '',
        [switch]$Stage,
        [switch]$Override,
        [switch]$Apply
    )
    $verb = 'driver.load'
    $changes = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $plan = New-Object System.Collections.ArrayList
    $backupId = ''
    $createVerdict = $null
    $startVerdict = $null
    $stopVerdict = $null
    $deleteVerdict = $null
    $didAnything = $false
    $elevated = $false
    try { $elevated = [bool](Test-LctElevated) } catch { $elevated = $false }

    # ---- 1) 路径（唯一的前置检查是「文件在不在」，不做签名/状态前瞻）----
    $fullPath = ''
    if ([string]::IsNullOrWhiteSpace($Path)) {
        $null = $errors.Add('缺少 -Path：请给出 .sys 的路径')
    } else {
        try {
            if (Test-Path -LiteralPath $Path -PathType Leaf) {
                $fullPath = [string](Resolve-Path -LiteralPath $Path).ProviderPath
            } elseif (Test-Path -LiteralPath $Path) {
                $null = $errors.Add('给定路径是目录而不是文件：' + $Path)
            } else {
                $null = $errors.Add('驱动文件不存在：' + $Path)
            }
        } catch { $null = $errors.Add('解析路径失败：' + $_.Exception.Message) }
    }
    $ext = ''
    if ($fullPath -ne '') { try { $ext = [string][IO.Path]::GetExtension($fullPath) } catch { $ext = '' } }
    if ($fullPath -ne '' -and $ext -ine '.sys') {
        $null = $warnings.Add('扩展名不是 .sys（实际 ' + $ext + '）：内核驱动通常是 .sys；本工具不代替系统判定，仍按给定文件加载')
    }

    # ---- 2) 服务名 ----
    $nm = ([string]$Name).Trim()
    if ([string]::IsNullOrWhiteSpace($nm) -and $fullPath -ne '') {
        try { $nm = [string][IO.Path]::GetFileNameWithoutExtension($fullPath) } catch { $nm = '' }
        if ($nm -ne '') { $null = $warnings.Add('未指定 -Name：按文件名推导服务名 = ' + $nm) }
    }
    $nameOk = (Test-LctDrvServiceName -Name $nm)
    if ($fullPath -ne '' -and -not $nameOk) {
        $null = $errors.Add('服务名非法或为空：' + $nm + '（只允许字母数字与 _ . -，长度 1..128）')
    }

    # ---- 3) 启动类型（system/boot = 开机即载高危路径，必须 -Override）----
    $st = ([string]$StartType).Trim().ToLower()
    if ($st -eq '') { $st = 'demand' }
    if ($script:LctDrvStartAllowed -notcontains $st) {
        $null = $errors.Add('非法 -StartType "' + $StartType + '"：只允许 demand / system / boot / auto')
    }
    if (($st -eq 'boot' -or $st -eq 'system') -and (-not $Override)) {
        $null = $errors.Add('启动类型 ' + $st + ' 会让驱动在开机早期即被加载（蓝屏 / 无法启动的高危路径），必须显式 -Override 才允许')
    }
    if (($st -eq 'boot' -or $st -eq 'system') -and $Override) {
        $null = $warnings.Add('[高危] 启动类型=' + $st + '：开机即载；若加载失败或与内核不兼容，可能直接蓝屏 / 系统无法启动。回滚需高级启动选项（F8）或 WinRE 离线删除服务项。')
    }

    # ---- 4) 同名服务冲突（默认拒绝；-Override 才覆盖，且先备份）----
    $reg = $null
    if ($nameOk) {
        $reg = Get-LctDrvServiceRegistration -Name $nm
        if ($reg.exists -and (-not $Override)) {
            $null = $errors.Add('同名服务已存在：' + $nm + '（Type=' + $reg.typeText + ' / Start=' + $reg.startMode + ' / ImagePath=' + $reg.imagePath + '）⇒ 默认拒绝覆盖；确需覆盖请显式 -Override（覆盖前会先把该服务注册表键导出为备份）')
        } elseif ($reg.exists -and $Override) {
            $null = $warnings.Add('-Override：将覆盖既有服务 ' + $nm + '（先 sc stop / sc delete，再重建；原注册表键会先写入备份，重建失败会自动尝试回滚）')
        }
    }

    # ---- 5) 目标镜像路径（-Stage = 先复制到 System32\drivers）----
    $stagedName = ''
    $stagedPath = ''
    $binPath = $fullPath
    $stagedExists = $false
    if ($fullPath -ne '' -and $Stage) {
        try {
            $stagedName = [string][IO.Path]::GetFileName($fullPath)
            $stagedPath = Join-Path (Get-LctDrvSystemDriversDir) $stagedName
            $binPath = $stagedPath
            $stagedExists = [bool](Test-Path -LiteralPath $stagedPath -PathType Leaf)
        } catch { $null = $errors.Add('计算暂存路径失败：' + $_.Exception.Message) }
        if ($stagedPath -ine $fullPath) {
            if ($stagedExists -and (-not $Override)) {
                $null = $errors.Add('-Stage 目标已存在同名文件：' + $stagedPath + '（覆盖它需要 -Override；原文件会先复制进备份目录）')
            } elseif ($stagedExists -and $Override) {
                $null = $warnings.Add('-Stage 将覆盖 System32\drivers 下已存在的同名 .sys（原文件先复制进备份目录）：' + $stagedPath)
            }
        } elseif ($stagedPath -ne '') {
            $null = $warnings.Add('-Stage：源文件已在 System32\drivers 内，无需复制，就地注册')
        }
    }
    if ($Apply -and (-not $elevated)) {
        $null = $errors.Add((Get-LctDrvElevationMessage -Action '注册 / 启动内核驱动服务'))
    }

    # ---- 6) 计划与预览 ----
    if ($errors.Count -eq 0) {
        if ($Stage -and $stagedPath -ne '' -and ($stagedPath -ine $fullPath)) { $null = $plan.Add('copy "' + $fullPath + '" -> "' + $stagedPath + '"') }
        if ($reg.exists) { $null = $plan.Add('sc.exe stop ' + $nm + '   ; sc.exe delete ' + $nm + '   (覆盖既有服务)') }
        $createArgs = Get-LctDrvCreateArguments -Name $nm -BinPath $binPath -StartType $st
        $null = $plan.Add('sc.exe ' + ((@($createArgs) | ForEach-Object { Format-LctDrvToken -Token ([string]$_) }) -join ' '))
        $null = $plan.Add('sc.exe start ' + $nm)
    }
    $beforeText = '(无此服务)'
    if ($null -ne $reg -and $reg.exists) { $beforeText = '已存在：Type=' + $reg.typeText + ' Start=' + $reg.startMode + ' ImagePath=' + $reg.imagePath }
    $null = $changes.Add((New-LctDrvChange -Target $nm -Name 'service' -Before $beforeText -After ('type= kernel, start= ' + $st + ', binPath= ' + $binPath) -Note 'sc.exe create'))
    $null = $changes.Add((New-LctDrvChange -Target $nm -Name 'start' -Before '(未启动)' -After 'sc.exe start（是否成功以系统返回为准）' -Note 'sc.exe start'))

    $dataBase = [ordered]@{
        name        = $nm
        path        = $fullPath
        binPath     = $binPath
        staged      = [bool]$Stage
        stagedPath  = $stagedPath
        startType   = $st
        override    = [bool]$Override
        elevated    = $elevated
        serviceKeyPath = ''
        serviceBefore = $reg
        plan        = @($plan)
        applied     = $false
        backupId    = ''
        limitations = @(
            '本工具不校验签名、不校验镜像有效性：未签名 / 无效镜像由系统在启动阶段拒绝，原文照抄回传',
            'applied=true 只表示本工具执行了动作；驱动是否真的被系统接受并运行以 data.verdict 与 driver.verify 为准'
        )
    }
    if ($reg -and $reg.exists -and ($st -eq 'boot' -or $st -eq 'system')) { $dataBase['riskNote'] = '开机即载高危路径（-Override 已确认）' }
    if ($nameOk) { $dataBase['serviceKeyPath'] = Get-LctDrvServiceKeyPath -Name $nm }

    if (-not $Apply) {
        $previewData = [ordered]@{}
        foreach ($k in $dataBase.Keys) { $previewData[$k] = $dataBase[$k] }
        $previewData['verdict'] = $null
        $previewData['verdictNote'] = '预览：未执行任何 sc.exe 动作'
        $previewData['serviceAfter'] = $null
        try { Write-LctDrvLog -Verb $verb -Level info -Message ('预览加载驱动 ' + $nm) -Data @{ name = $nm; path = $fullPath; binPath = $binPath; startType = $st; stage = [bool]$Stage; override = [bool]$Override; errors = @($errors) } | Out-Null } catch { }
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$previewData)
    }

    # ---- 7) 真的做 ----
    # 7.1 备份（覆盖既有服务 / 覆盖既有暂存文件时）
    if ($errors.Count -eq 0 -and ($reg.exists -or ($stagedExists -and $Override -and ($stagedPath -ine $fullPath)))) {
        try {
            $regPaths = @()
            if ($reg.exists) { $regPaths = @($reg.keyPath) }
            $bk = New-LctBackup -Verb $verb -Args @{ name = $nm; path = $fullPath; binPath = $binPath; startType = $st } -RegistryPaths $regPaths
            $backupId = [string]$bk.id
            $null = $warnings.Add('覆盖前已备份：backupId=' + $backupId + '（目录 ' + [string]$bk.dir + '）')
            if ($stagedExists -and $Override -and ($stagedPath -ine $fullPath)) {
                $filesDir = Ensure-LctDrvDir -Path (Join-Path ([string]$bk.dir) 'files')
                Copy-Item -LiteralPath $stagedPath -Destination (Join-Path $filesDir $stagedName) -Force
                $null = $warnings.Add('已存在同名 .sys 已复制进备份目录：' + (Join-Path $filesDir $stagedName) + '（本工具不会自动删文件）')
            }
        } catch {
            $null = $errors.Add('备份失败，已中止（没有备份就不做不可回滚的覆盖）：' + $_.Exception.Message)
        }
    }

    # 7.2 暂存复制
    if ($errors.Count -eq 0 -and $Stage -and $stagedPath -ne '' -and ($stagedPath -ine $fullPath)) {
        try {
            $null = Ensure-LctDrvDir -Path (Get-LctDrvSystemDriversDir)
            Copy-Item -LiteralPath $fullPath -Destination $stagedPath -Force
            $didAnything = $true
            $srcHash = ''
            $dstHash = ''
            try { $srcHash = [string](Get-FileHash -LiteralPath $fullPath -Algorithm SHA256 -ErrorAction Stop).Hash } catch { }
            try { $dstHash = [string](Get-FileHash -LiteralPath $stagedPath -Algorithm SHA256 -ErrorAction Stop).Hash } catch { }
            if ([string]::IsNullOrEmpty($srcHash) -or $srcHash -ne $dstHash) {
                $null = $errors.Add('暂存复制校验失败（源 / 目标 SHA256 不一致）：' + $stagedPath)
            } else {
                $null = $changes.Add((New-LctDrvChange -Target $stagedPath -Name 'file' -Before ($(if ($stagedExists) { '已存在（已备份）' } else { '(无)' })) -After ('SHA256=' + $dstHash) -Note '复制到 System32\drivers'))
            }
        } catch { $null = $errors.Add('暂存复制失败：' + $_.Exception.Message) }
    }

    # 7.3 覆盖既有服务：先停后删
    if ($errors.Count -eq 0 -and $reg.exists) {
        $stopTool = Invoke-LctDrvTool -FilePath (Get-LctDrvScExe) -Arguments @('stop', $nm)
        $didAnything = $true
        $stopGoal = '未达成'
        if ($stopTool.exitCode -eq 0) { $stopGoal = '已请求停止' }
        elseif ($stopTool.exitCode -eq 1062) { $stopGoal = '服务本来就未运行' }
        $stopVerdict = New-LctDrvVerdict -Action 'stop-existing' -Tool $stopTool -OsBlocked:($stopTool.exitCode -ne 0) -GoalMet $stopGoal
        if ($stopTool.exitCode -ne 0 -and $stopTool.exitCode -ne 1062) {
            $null = $warnings.Add('覆盖前 sc stop 未成功（exit=' + $stopTool.exitCode + '），继续尝试覆盖：' + (First-LctDrvLine -Text $stopTool.message))
        }
        $deleteTool = Invoke-LctDrvTool -FilePath (Get-LctDrvScExe) -Arguments @('delete', $nm)
        $deleteVerdict = New-LctDrvVerdict -Action 'delete-existing' -Tool $deleteTool -OsBlocked:($deleteTool.exitCode -ne 0)
        if ($deleteTool.exitCode -ne 0) {
            $null = $errors.Add('覆盖前 sc delete 失败（exit=' + $deleteTool.exitCode + '）：' + (First-LctDrvLine -Text $deleteTool.message))
        } else {
            $null = $changes.Add((New-LctDrvChange -Target $nm -Name 'service' -Before ('Start=' + $reg.startMode + ' ImagePath=' + $reg.imagePath) -After '(已删除，准备重建)' -Note 'sc.exe delete（原键已备份 backupId=' + $backupId + '）'))
        }
    }

    # 7.4 注册
    if ($errors.Count -eq 0) {
        $createArgs = Get-LctDrvCreateArguments -Name $nm -BinPath $binPath -StartType $st
        $createTool = Invoke-LctDrvTool -FilePath (Get-LctDrvScExe) -Arguments $createArgs
        $didAnything = $true
        $createVerdict = New-LctDrvVerdict -Action 'create' -Tool $createTool -OsBlocked:($createTool.exitCode -ne 0) -GoalMet ($(if ($createTool.exitCode -eq 0) { '服务项已创建' } else { '未创建' }))
        if ($createTool.exitCode -ne 0) {
            $null = $errors.Add('sc.exe create 失败（exit=' + $createTool.exitCode + '）：' + (First-LctDrvLine -Text $createTool.message))
            if ($backupId -ne '') {
                try {
                    $rb = Restore-LctBackup -Id $backupId -Apply
                    $null = $warnings.Add('已尝试用 backupId=' + $backupId + ' 回滚既有服务注册项（ok=' + [string]$rb.ok + '）：' + (First-LctDrvLine -Text (@($rb.errors) -join ' ') 120))
                } catch { $null = $warnings.Add('回滚既有服务注册项失败，请手工用备份目录里的 .reg 还原：' + $_.Exception.Message) }
            }
        } else {
            $null = $changes.Add((New-LctDrvChange -Target $nm -Name 'service' -Before '(不存在)' -After ('type= kernel, start= ' + $st + ', binPath= ' + $binPath) -Note 'sc.exe create 成功（系统原文照抄见 createVerdict.message）'))
        }
    }

    # 7.5 启动
    if ($errors.Count -eq 0) {
        $startTool = Invoke-LctDrvTool -FilePath (Get-LctDrvScExe) -Arguments @('start', $nm)
        $didAnything = $true
        $startGoal = '动作已执行，系统在启动阶段拒绝（原文见 verdict.message）'
        if ($startTool.exitCode -eq 0) { $startGoal = '驱动已由系统接受并启动' }
        $startVerdict = New-LctDrvVerdict -Action 'start' -Tool $startTool -OsBlocked:($startTool.exitCode -ne 0) -GoalMet $startGoal
        $afterText = '启动成功'
        if ($startTool.exitCode -ne 0) { $afterText = '系统返回 exit=' + $startTool.exitCode + '：' + (First-LctDrvLine -Text $startTool.message) }
        $null = $changes.Add((New-LctDrvChange -Target $nm -Name 'start' -Before '(未启动)' -After $afterText -Note 'sc.exe start（原文照抄）'))
        if ($startTool.exitCode -ne 0) {
            $hint = ConvertTo-LctDrvExitHint -Code ([int]$startTool.exitCode)
            $warnText = '系统拒绝了驱动启动：exitCode=' + $startTool.exitCode + '；系统原文=' + (First-LctDrvLine -Text $startTool.message)
            if (-not [string]::IsNullOrEmpty($hint)) { $warnText += '；判定参考（非系统原文）=' + $hint }
            $null = $warnings.Add($warnText)
        }
    }

    # 7.6 收尾：复核服务项与最终判定
    $after = $null
    if ($nameOk) { $after = Get-LctDrvServiceRegistration -Name $nm }
    $verdict = $startVerdict
    if ($null -eq $verdict) { $verdict = $createVerdict }
    try {
        Write-LctDrvLog -Verb $verb -Level change -Message ('加载驱动动作已执行：' + $nm) -Data @{
            name = $nm; path = $fullPath; binPath = $binPath; startType = $st; stage = [bool]$Stage; override = [bool]$Override
            exitCode = $(if ($null -ne $verdict) { $verdict.exitCode } else { -1 }); osBlocked = $(if ($null -ne $verdict) { $verdict.osBlocked } else { $false })
            serviceExistsAfter = $(if ($null -ne $after) { $after.exists } else { $false }); backupId = $backupId; errors = @($errors)
        } | Out-Null
    } catch { }
    $applyData = [ordered]@{}
    foreach ($k in $dataBase.Keys) { $applyData[$k] = $dataBase[$k] }
    $applyData['applied'] = $didAnything
    $applyData['backupId'] = $backupId
    $applyData['verdict'] = $verdict
    $applyData['createVerdict'] = $createVerdict
    $applyData['startVerdict'] = $startVerdict
    $applyData['stopExistingVerdict'] = $stopVerdict
    $applyData['deleteExistingVerdict'] = $deleteVerdict
    $applyData['serviceAfter'] = $after
    $applyData['systemAccepted'] = $(if ($null -ne $verdict) { $verdict.systemAccepted } else { $false })
    return New-LctResult -Verb $verb -Applied:$didAnything -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -BackupId $backupId -Data ([pscustomobject]$applyData)
}

function Start-LctDriver {
    # 只启动已有服务；回传 OS 判定原文
    param([AllowEmptyString()][string]$Name = '', [switch]$Apply)
    $verb = 'driver.start'
    $changes = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $st = ([string]$Name).Trim()
    if (-not (Test-LctDrvServiceName -Name $st)) {
        $null = $errors.Add('服务名非法或为空：' + $st)
        return New-LctResult -Verb $verb -Errors @($errors) -Data ([pscustomobject][ordered]@{ name = $st; verdict = $null; applied = $false })
    }
    $reg = Get-LctDrvServiceRegistration -Name $st
    if (-not $reg.exists) {
        $null = $errors.Add('服务不存在：' + $st + '（sc start 直接跑会是 1060 ' + (ConvertTo-LctDrvExitHint -Code 1060) + '；请先用 driver.load 注册）')
    }
    $elevated = $false
    try { $elevated = [bool](Test-LctElevated) } catch { $elevated = $false }
    if ($Apply -and $reg.exists -and (-not $elevated)) { $null = $errors.Add((Get-LctDrvElevationMessage -Action '启动驱动服务')) }
    $null = $changes.Add((New-LctDrvChange -Target $st -Name 'start' -Before ($(if ($reg.exists) { $reg.startMode + ' / ImagePath=' + $reg.imagePath } else { '(无此服务)' })) -After 'sc.exe start ' + $st -Note '原文照抄回传'))
    if (-not $Apply) {
        try { Write-LctDrvLog -Verb $verb -Level info -Message ('预览启动驱动 ' + $st) -Data @{ name = $st; exists = $reg.exists; errors = @($errors) } | Out-Null } catch { }
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject][ordered]@{
                name = $st; serviceBefore = $reg; serviceAfter = $null; applied = $false; verdict = $null
                plan = @('sc.exe start ' + $st); elevated = $elevated
                limitations = @('是否真的启动成功以系统返回为准（data.verdict）')
            })
    }
    $verdict = $null
    $applied = $false
    if ($errors.Count -eq 0) {
        $tool = Invoke-LctDrvTool -FilePath (Get-LctDrvScExe) -Arguments @('start', $st)
        $applied = $true
        $goal = '动作已执行，系统在启动阶段拒绝（原文见 verdict.message）'
        if ($tool.exitCode -eq 0) { $goal = '驱动已由系统接受并启动' }
        $verdict = New-LctDrvVerdict -Action 'start' -Tool $tool -OsBlocked:($tool.exitCode -ne 0) -GoalMet $goal
        if ($tool.exitCode -ne 0) {
            $hint = ConvertTo-LctDrvExitHint -Code ([int]$tool.exitCode)
            $w = '系统拒绝了驱动启动：exitCode=' + $tool.exitCode + '；系统原文=' + (First-LctDrvLine -Text $tool.message)
            if (-not [string]::IsNullOrEmpty($hint)) { $w += '；判定参考（非系统原文）=' + $hint }
            $null = $warnings.Add($w)
        } else {
            $null = $warnings.Add('已启动（系统已接受）：' + (First-LctDrvLine -Text $tool.message))
        }
        try { Write-LctDrvLog -Verb $verb -Level change -Message ('启动驱动 ' + $st) -Data @{ name = $st; exitCode = $tool.exitCode; osBlocked = $verdict.osBlocked } | Out-Null } catch { }
    }
    $after = Get-LctDrvServiceRegistration -Name $st
    return New-LctResult -Verb $verb -Applied:$applied -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject][ordered]@{
            name = $st; serviceBefore = $reg; serviceAfter = $after; applied = $applied; verdict = $verdict
            cimAfter = (Get-LctDrvCimDriver -Name $st); elevated = $elevated
            limitations = @('applied=true 只表示我们执行了 sc.exe start；是否真的运行以系统返回与 Service Control Manager 事件为准')
        })
}

function Stop-LctDriver {
    # 停止（不删服务项）
    param([AllowEmptyString()][string]$Name = '', [switch]$Apply)
    $verb = 'driver.stop'
    $changes = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $st = ([string]$Name).Trim()
    if (-not (Test-LctDrvServiceName -Name $st)) {
        $null = $errors.Add('服务名非法或为空：' + $st)
        return New-LctResult -Verb $verb -Errors @($errors) -Data ([pscustomobject][ordered]@{ name = $st; verdict = $null; applied = $false })
    }
    $reg = Get-LctDrvServiceRegistration -Name $st
    if (-not $reg.exists) { $null = $errors.Add('服务不存在：' + $st + '（sc stop 直接跑会是 1060 ' + (ConvertTo-LctDrvExitHint -Code 1060) + '）') }
    if (-not $Apply) {
        $null = $changes.Add((New-LctDrvChange -Target $st -Name 'stop' -Before ($reg.startMode + ' / ImagePath=' + $reg.imagePath) -After 'sc.exe stop ' + $st -Note '不删除服务项'))
        try { Write-LctDrvLog -Verb $verb -Level info -Message ('预览停止驱动 ' + $st) -Data @{ name = $st; errors = @($errors) } | Out-Null } catch { }
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject][ordered]@{
                name = $st; serviceBefore = $reg; serviceAfter = $null; applied = $false; verdict = $null
                plan = @('sc.exe stop ' + $st); note = '停止不删除服务项，也不碰 .sys 文件'
            })
    }
    $verdict = $null
    $applied = $false
    if ($errors.Count -eq 0) {
        $tool = Invoke-LctDrvTool -FilePath (Get-LctDrvScExe) -Arguments @('stop', $st)
        $applied = $true
        $goal = '未达成'
        if ($tool.exitCode -eq 0) { $goal = '已请求停止' }
        elseif ($tool.exitCode -eq 1062) { $goal = '服务本来就未运行（目标状态已达成）' }
        $verdict = New-LctDrvVerdict -Action 'stop' -Tool $tool -OsBlocked:($tool.exitCode -ne 0) -GoalMet $goal
        if ($tool.exitCode -eq 0) {
            $null = $warnings.Add('已请求停止：' + (First-LctDrvLine -Text $tool.message))
        } else {
            $warnText = 'sc.exe stop 返回 exit=' + $tool.exitCode + '；系统原文=' + (First-LctDrvLine -Text $tool.message)
            if ($tool.exitCode -eq 1062) { $warnText += '；判定参考=服务未启动，目标状态已达成（不算失败）' }
            $null = $warnings.Add($warnText)
        }
        $null = $changes.Add((New-LctDrvChange -Target $st -Name 'stop' -Before ($reg.startMode + ' / ImagePath=' + $reg.imagePath) -After ('exit=' + $tool.exitCode + ' ' + (First-LctDrvLine -Text $tool.message 120)) -Note '不删除服务项'))
        try { Write-LctDrvLog -Verb $verb -Level change -Message ('停止驱动 ' + $st) -Data @{ name = $st; exitCode = $tool.exitCode; osBlocked = $verdict.osBlocked } | Out-Null } catch { }
    }
    $after = Get-LctDrvServiceRegistration -Name $st
    return New-LctResult -Verb $verb -Applied:$applied -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject][ordered]@{
            name = $st; serviceBefore = $reg; serviceAfter = $after; applied = $applied; verdict = $verdict
            cimAfter = (Get-LctDrvCimDriver -Name $st)
        })
}

function Remove-LctDriverService {
    # 停止 + 删除服务项 + 生成 revert 产物；**绝不删 .sys 文件**
    param([AllowEmptyString()][string]$Name = '', [switch]$Apply)
    $verb = 'driver.unload'
    $changes = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $backupId = ''
    $stopVerdict = $null
    $deleteVerdict = $null
    $st = ([string]$Name).Trim()
    if (-not (Test-LctDrvServiceName -Name $st)) {
        $null = $errors.Add('服务名非法或为空：' + $st)
        return New-LctResult -Verb $verb -Errors @($errors) -Data ([pscustomobject][ordered]@{ name = $st; applied = $false; deleted = $false })
    }
    $reg = Get-LctDrvServiceRegistration -Name $st
    if (-not $reg.exists) { $null = $errors.Add('服务项不存在：' + $st + '（没有可卸载的服务项；sc delete 直接跑会是 1060 ' + (ConvertTo-LctDrvExitHint -Code 1060) + '）') }
    $elevated = $false
    try { $elevated = [bool](Test-LctElevated) } catch { $elevated = $false }
    if ($Apply -and $reg.exists -and (-not $elevated)) { $null = $errors.Add((Get-LctDrvElevationMessage -Action '停止 / 删除驱动服务项')) }
    $fileExists = $false
    if ($reg.exists -and -not [string]::IsNullOrWhiteSpace($reg.localPath)) {
        try { $fileExists = [bool](Test-Path -LiteralPath $reg.localPath -PathType Leaf) } catch { $fileExists = $false }
    }
    if ($reg.exists) {
        $null = $changes.Add((New-LctDrvChange -Target $st -Name 'stop' -Before ($reg.startMode + ' / ImagePath=' + $reg.imagePath) -After 'sc.exe stop ' + $st + '（失败不阻塞，如实记录）' -Note '卸载第 1 步'))
        $null = $changes.Add((New-LctDrvChange -Target $st -Name 'service' -Before ($reg.startMode + ' / ImagePath=' + $reg.imagePath) -After '(删除服务项，写入 revert 产物)' -Note '卸载第 2 步：sc.exe delete'))
        $null = $changes.Add((New-LctDrvChange -Target $reg.localPath -Name 'file' -Before ($(if ($fileExists) { '存在（' + $reg.imagePath + '）' } else { '文件不存在' })) -After '保留不动（本工具绝不删 .sys）' -Note '卸载第 3 步：不删文件'))
    }
    if (-not $Apply) {
        try { Write-LctDrvLog -Verb $verb -Level info -Message ('预览卸载驱动服务 ' + $st) -Data @{ name = $st; exists = $reg.exists; errors = @($errors) } | Out-Null } catch { }
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject][ordered]@{
                name = $st; serviceKeyPath = $reg.keyPath; serviceBefore = $reg; applied = $false; deleted = $false
                filePath = $reg.localPath; fileExists = $fileExists; fileKept = $true
                plan = @('sc.exe stop ' + $st, 'sc.exe delete ' + $st, 'New-LctBackup + 生成 revert.cmd / revert.ps1 / revert.json', '不删除 .sys 文件')
                note = '预览：未执行任何 sc.exe 动作、未创建备份、未生成 revert 产物'
            })
    }
    $applied = $false
    $deleted = $false
    $revertCmdPath = ''
    $revertPs1Path = ''
    $revertJsonPath = ''
    if ($errors.Count -eq 0) {
        # 1) stop（失败不阻塞）
        $stopTool = Invoke-LctDrvTool -FilePath (Get-LctDrvScExe) -Arguments @('stop', $st)
        $applied = $true
        $goal = '未达成'
        if ($stopTool.exitCode -eq 0) { $goal = '已请求停止' }
        elseif ($stopTool.exitCode -eq 1062) { $goal = '服务本来就未运行' }
        $stopVerdict = New-LctDrvVerdict -Action 'stop-before-delete' -Tool $stopTool -OsBlocked:($stopTool.exitCode -ne 0) -GoalMet $goal
        if ($stopTool.exitCode -eq 1062) { $null = $warnings.Add('sc stop：服务本来就未运行（1062），继续删除服务项') }
        elseif ($stopTool.exitCode -ne 0) { $null = $warnings.Add('sc stop 未成功（exit=' + $stopTool.exitCode + '），仍继续删除服务项：' + (First-LctDrvLine -Text $stopTool.message)) }
        # 2) 备份（删除前必须有可回滚的材料）
        $bk = $null
        try {
            $bk = New-LctBackup -Verb $verb -Args @{ name = $st; imagePath = $reg.imagePath; localPath = $reg.localPath; start = $reg.start; startMode = $reg.startMode; type = $reg.type } -RegistryPaths @($reg.keyPath)
            $backupId = [string]$bk.id
        } catch {
            $null = $errors.Add('备份失败，已中止（没有备份就不做删除）：' + $_.Exception.Message)
        }
        if ($errors.Count -eq 0 -and $null -ne $bk) {
            # 3) revert 产物（写进备份目录，便于和注册表备份放一起审计）
            $info = [pscustomobject][ordered]@{
                serviceName = $st
                imagePathRaw = $reg.imagePath
                binPathClean = $reg.localPath
                startType = $reg.startMode
                startValue = $reg.start
                typeText = $reg.typeText
                typeValue = $reg.type
                removedAt = (Get-Date).ToString('s')
                removedBy = ($env:USERDOMAIN + '\' + $env:USERNAME)
                elevated = $elevated
                restoredFromBackupId = $backupId
                note = '只重建服务项：不加载驱动、不触碰任何 .sys 文件'
            }
            $nonAscii = $false
            foreach ($v in @([string]$st, [string]$reg.imagePath, [string]$reg.localPath, [string]$reg.startMode)) {
                foreach ($ch in ([string]$v).ToCharArray()) { if ([int][char]$ch -gt 126) { $nonAscii = $true } }
            }
            try {
                $revertCmdPath = Write-LctDrvTextAsciiCrlf -Path (Join-Path ([string]$bk.dir) 'revert.cmd') -Text (Get-LctDrvRevertCmdText -Info $info)
                $revertPs1Path = Write-LctDrvTextBom -Path (Join-Path ([string]$bk.dir) 'revert.ps1') -Text (Get-LctDrvRevertPs1Text -Info $info)
                $revertJsonPath = Write-LctDrvTextBom -Path (Join-Path ([string]$bk.dir) 'revert.json') -Text (ConvertTo-LctDrvJson -Object $info -Depth 6)
            } catch { $null = $errors.Add('生成 revert 产物失败：' + $_.Exception.Message) }
            if ($nonAscii) {
                $null = $warnings.Add('服务名 / 原始路径含非 ASCII 字符：revert.cmd 已做 ASCII 化（非 ASCII 字符显示为 ?）以保证 .cmd 可读；精确重建请运行同目录下的 revert.ps1')
            }
            $null = $warnings.Add('revert 产物：' + $revertCmdPath + '（同目录 revert.ps1 / revert.json 为精确值）')
            # 4) delete
            $deleteTool = Invoke-LctDrvTool -FilePath (Get-LctDrvScExe) -Arguments @('delete', $st)
            $deleteVerdict = New-LctDrvVerdict -Action 'delete' -Tool $deleteTool -OsBlocked:($deleteTool.exitCode -ne 0) -GoalMet ($(if ($deleteTool.exitCode -eq 0) { '服务项已删除' } else { '未删除' }))
            if ($deleteTool.exitCode -ne 0) {
                $null = $errors.Add('sc.exe delete 失败（exit=' + $deleteTool.exitCode + '）：' + (First-LctDrvLine -Text $deleteTool.message))
            } else {
                $afterDelete = Get-LctDrvServiceRegistration -Name $st
                $deleted = (-not $afterDelete.exists)
                if (-not $deleted) { $null = $warnings.Add('sc delete 返回成功，但服务注册表键仍存在（可能被标记为「删除待完成」，重启后消失）：' + $reg.keyPath) }
            }
        }
    }
    try {
        Write-LctDrvLog -Verb $verb -Level change -Message ('卸载驱动服务 ' + $st + '（不删 .sys 文件）') -Data @{
            name = $st; deleted = $deleted; backupId = $backupId; filePath = $reg.localPath; fileKept = $true
            stopExitCode = $(if ($null -ne $stopVerdict) { $stopVerdict.exitCode } else { -1 }); deleteExitCode = $(if ($null -ne $deleteVerdict) { $deleteVerdict.exitCode } else { -1 }); errors = @($errors)
        } | Out-Null
    } catch { }
    $fileExistsAfter = $false
    if (-not [string]::IsNullOrWhiteSpace($reg.localPath)) {
        try { $fileExistsAfter = [bool](Test-Path -LiteralPath $reg.localPath -PathType Leaf) } catch { $fileExistsAfter = $false }
    }
    return New-LctResult -Verb $verb -Applied:$applied -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -BackupId $backupId -Data ([pscustomobject][ordered]@{
            name = $st
            serviceKeyPath = $reg.keyPath
            serviceBefore = $reg
            serviceAfter = (Get-LctDrvServiceRegistration -Name $st)
            applied = $applied
            deleted = $deleted
            stopVerdict = $stopVerdict
            deleteVerdict = $deleteVerdict
            backupId = $backupId
            revertCmdPath = $revertCmdPath
            revertPs1Path = $revertPs1Path
            revertJsonPath = $revertJsonPath
            filePath = $reg.localPath
            fileExistsBefore = $fileExists
            fileExistsAfter = $fileExistsAfter
            fileKept = $true
            note = '只删服务项；.sys 文件保留不动（本工具不提供删除驱动文件的入口）'
        })
}

function Set-LctDriverTestSigning {
    # bcdedit /set testsigning on|off；记录原值；Secure Boot=True 时拒绝开启；标注需重启。
    param([switch]$Enable, [switch]$Disable, [switch]$Apply)
    $verb = 'driver.testsigning'
    $changes = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $bcd = Get-LctDrvBcdSetting -Key 'testsigning'
    $before = [string]$bcd.value
    $secureBoot = Get-LctDrvSecureBoot
    $action = ''
    if ($Enable.IsPresent -eq $Disable.IsPresent) {
        $null = $errors.Add('-Enable / -Disable 必须且只能指定一个（当前 Enable=' + $Enable.IsPresent + ' Disable=' + $Disable.IsPresent + '）')
    } elseif ($Enable) { $action = 'enable' } else { $action = 'disable' }
    $want = ''
    if ($action -eq 'enable') { $want = 'Yes' } elseif ($action -eq 'disable') { $want = 'No' }
    $gate = Test-LctDrvTestSigningGate -Action $action -SecureBoot $secureBoot.value
    if (-not $gate.allowed) { $null = $errors.Add($gate.reason) }
    $changed = ($before -ne $want)
    if ($action -ne '' -and -not $changed) { $null = $warnings.Add('当前 testsigning 已是 ' + $before + '：再写一次是同值操作（bcdedit 仍会执行，结果标注「无变化」）') }
    $bcdFlag = 'off'
    if ($action -eq 'enable') { $bcdFlag = 'on' }
    $needsRestartText = 'bcdedit 的写入需重启后才对启动路径生效；本机实测（2026-10-26）testsigning=Yes 已处于开启状态（§12.2：开启状态无需重启即已生效）。关闭则必须重启。'
    $null = $changes.Add((New-LctDrvChange -Target 'bcdedit testsigning' -Name 'testsigning' -Before $before -After $want -Note ('bcdedit.exe /set testsigning ' + $bcdFlag + '（需重启生效）')))
    $null = $warnings.Add('需重启生效：' + $needsRestartText)
    $dataBase = [ordered]@{
        action = $action
        enable = [bool]$Enable
        disable = [bool]$Disable
        before = $before
        after = $want
        changed = $changed
        needsRestart = $true
        needsRestartText = $needsRestartText
        secureBoot = $secureBoot.value
        secureBootSource = $secureBoot.source
        gate = $gate
        bcdSetting = $bcd
        bcdeditCommand = ('bcdedit.exe /set testsigning ' + $bcdFlag)
        applied = $false
        plan = @('bcdedit.exe /set testsigning ' + $bcdFlag)
        note = '本工具只如实回传 bcdedit 的退出码与原文；是否真正生效以重启后的 driver.status 为准'
    }
    if (-not $Apply) {
        $previewData = [ordered]@{}
        foreach ($k in $dataBase.Keys) { $previewData[$k] = $dataBase[$k] }
        $previewData['verdict'] = $null
        try { Write-LctDrvLog -Verb $verb -Level info -Message ('预览 testsigning ' + $action + '（原值 ' + $before + '）') -Data @{ action = $action; before = $before; want = $want; secureBoot = $secureBoot.value; allowed = $gate.allowed; errors = @($errors) } | Out-Null } catch { }
        return New-LctResult -Verb $verb -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$previewData)
    }
    $verdict = $null
    $applied = $false
    if ($errors.Count -eq 0 -and $action -ne '') {
        $tool = Invoke-LctDrvTool -FilePath (Get-LctDrvBcdeditExe) -Arguments @('/set', 'testsigning', $bcdFlag)
        $applied = $true
        $verdict = New-LctDrvVerdict -Action ('set-testsigning-' + $bcdFlag) -Tool $tool -OsBlocked:($tool.exitCode -ne 0)
        if ($tool.exitCode -ne 0) { $null = $errors.Add('bcdedit 失败（exit=' + $tool.exitCode + '）：' + (First-LctDrvLine -Text $tool.message)) }
        else { $null = $warnings.Add('bcdedit 已执行成功（原文：' + (First-LctDrvLine -Text $tool.message 120) + '）；需重启生效') }
        try { Write-LctDrvLog -Verb $verb -Level change -Message ('testsigning 写入 ' + $bcdFlag + '（原值 ' + $before + '）') -Data @{ before = $before; want = $want; exitCode = $tool.exitCode; secureBoot = $secureBoot.value } | Out-Null } catch { }
    }
    $afterSetting = Get-LctDrvBcdSetting -Key 'testsigning'
    $applyData = [ordered]@{}
    foreach ($k in $dataBase.Keys) { $applyData[$k] = $dataBase[$k] }
    $applyData['applied'] = $applied
    $applyData['verdict'] = $verdict
    $applyData['afterReadBack'] = [string]$afterSetting.value
    $applyData['afterReadBackSource'] = [string]$afterSetting.source
    return New-LctResult -Verb $verb -Applied:$applied -Changes @($changes) -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$applyData)
}
#endregion

#region 导出：加载后复核
function Get-LctDriverVerification {
    # 服务实际状态 + 是否真的运行 + 系统事件（7000/7026/219）原文
    param([AllowEmptyString()][string]$Name = '')
    $verb = 'driver.verify'
    $st = ([string]$Name).Trim()
    $o = [ordered]@{
        name = $st
        checkedAt = (Get-Date).ToString('s')
        nameValid = $false
        registered = $false
        keyPath = ''
        state = ''
        stateText = ''
        startMode = ''
        startValue = -1
        typeText = ''
        imagePath = ''
        localPath = ''
        fileExists = $false
        running = $false
        conclusion = 'unknown'
        conclusionText = '状态不明'
        verdictReason = ''
        events = @()
        eventCount = 0
        eventsRead = 0
        eventsError = ''
        scmDriverEventsRecent = @()
        evidence = @()
        limitations = @(
            '「真的在运行」以 Win32_SystemDriver 的 State=Running 为准（服务项存在 ≠ 驱动已加载）',
            '系统拒绝的原文来自 Service Control Manager 事件 7000/7026/219；若事件已被覆盖则无从判定，结论会是「状态不明」'
        )
        error = ''
    }
    if (-not (Test-LctDrvServiceName -Name $st)) {
        $o.error = '服务名非法或为空：' + $st
        $o.conclusionText = '状态不明（服务名为空或非法）'
        return [pscustomobject]$o
    }
    $o.nameValid = $true
    $reg = Get-LctDrvServiceRegistration -Name $st
    $o.registered = $reg.exists
    $o.keyPath = $reg.keyPath
    $o.startMode = $reg.startMode
    $o.startValue = $reg.start
    $o.typeText = $reg.typeText
    $o.imagePath = $reg.imagePath
    $o.localPath = $reg.localPath
    if (-not [string]::IsNullOrWhiteSpace($reg.localPath)) {
        try { $o.fileExists = [bool](Test-Path -LiteralPath $reg.localPath -PathType Leaf) } catch { $o.fileExists = $false }
    }
    $cim = Get-LctDrvCimDriver -Name $st
    if ($null -ne $cim) {
        $o.state = [string]$cim.State
        $o.stateText = [string]$cim.State
        $o.startMode = [string]$cim.StartMode
    } elseif ($reg.exists) {
        $o.state = 'NotListed'
        $o.stateText = '未出现在 Win32_SystemDriver（从未成功启动过 / 已被 SCM 移除）'
    } else {
        $o.state = 'NotInstalled'
        $o.stateText = '服务项不存在'
    }
    $o.running = ($o.state -ieq 'Running')
    # 系统事件原文（7000=服务启动失败 / 7026=引导期驱动加载失败 / 219=驱动加载失败）
    try {
        $raw = @(Get-WinEvent -LogName System -MaxEvents 400 -ErrorAction Stop)
        $o.eventsRead = @($raw).Count
        $evs = @($raw | Where-Object { $_.ProviderName -eq 'Service Control Manager' -and (@(7000, 7026, 219) -contains [int]$_.Id) })
        $matched = New-Object System.Collections.ArrayList
        $allScm = New-Object System.Collections.ArrayList
        foreach ($e in $evs) {
            $msg = ''
            try { $msg = [string]$e.Message } catch { $msg = '' }
            $entry = [pscustomobject][ordered]@{
                id       = [int]$e.Id
                time     = $e.TimeCreated.ToString('s')
                provider = [string]$e.ProviderName
                message  = $msg
                matchedBy = 'serviceName'
            }
            $null = $allScm.Add($entry)
            if ($msg -imatch [regex]::Escape($st)) { $null = $matched.Add($entry) }
        }
        $o.events = @($matched)
        $o.eventCount = @($matched).Count
        $o.scmDriverEventsRecent = @($allScm)
    } catch { $o.eventsError = $_.Exception.Message }
    # 三档结论
    if ($o.running) {
        $o.conclusion = 'running'
        $o.conclusionText = '真的在运行'
        $o.verdictReason = 'Win32_SystemDriver 的 State=Running（服务已加载在内核中）'
    } elseif ($reg.exists -and @($o.events).Count -gt 0) {
        $o.conclusion = 'os-rejected'
        $o.conclusionText = '被系统拒绝（有 Service Control Manager 失败事件原文）'
        $o.verdictReason = '服务项存在但未运行，且系统日志里有 ' + ((@($o.events) | ForEach-Object { '事件 ' + $_.id }) -join ' / ') + ' 指向该服务：' + (First-LctDrvLine -Text ([string]@($o.events)[0].message) 200)
    } elseif (-not $reg.exists) {
        $o.conclusion = 'unknown'
        $o.conclusionText = '状态不明（服务项不存在，可能已卸载或从未注册成功）'
        $o.verdictReason = '注册表里没有 ' + $reg.keyPath
    } else {
        $o.conclusion = 'unknown'
        $o.conclusionText = '状态不明（服务项存在但既未运行，也没有读到指向它的失败事件）'
        $o.verdictReason = '服务项存在、State=' + $o.state + '；近 ' + $o.eventsRead + ' 条系统日志里没有 7000/7026/219 指向它' + $(if ($o.eventsError) { '（事件读取失败：' + $o.eventsError + '）' } else { '' })
    }
    $o.evidence = @(
        'registry=' + $reg.keyPath + ' exists=' + $reg.exists + ' type=' + $reg.typeText + ' start=' + $reg.startMode + ' imagePath=' + $reg.imagePath,
        'cimState=' + $o.state,
        'eventsMatched=' + $o.eventCount + ' scanned=' + $o.eventsRead
    )
    try { Write-LctDrvLog -Verb $verb -Level info -Message ('复核驱动 ' + $st + ' → ' + $o.conclusionText) -Data @{ name = $st; state = $o.state; conclusion = $o.conclusion; events = $o.eventCount } | Out-Null } catch { }
    return [pscustomobject]$o
}
#endregion

#region 私有：revert 产物内容（ASCII .cmd + 精确 .ps1/.json）
function ConvertTo-LctDrvAsciiText {
    param([AllowEmptyString()][string]$Text = '')
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in ([string]$Text).ToCharArray()) {
        $code = [int][char]$ch
        if ($code -lt 32) { $null = $sb.Append(' ') }
        elseif ($code -gt 126) { $null = $sb.Append('?') }
        else { $null = $sb.Append($ch) }
    }
    return [string]$sb.ToString()
}

function ConvertTo-LctDrvCmdValue {
    # .cmd 里安全的值：纯 ASCII、% 双写、含空格或 cmd 元字符时加双引号（引号内的 & | < > ^ 是字面量）
    param([AllowEmptyString()][string]$Value = '')
    $v = ConvertTo-LctDrvAsciiText -Text $Value
    $v = $v -replace '%', '%%'
    if ($v -match '[\s&|<>^]') { return ('"' + $v + '"') }
    return $v
}

function ConvertTo-LctDrvPsLiteral {
    param([AllowEmptyString()][string]$Text = '')
    return ("'" + (([string]$Text) -replace "'", "''") + "'")
}

function Get-LctDrvRevertCmdText {
    # 纯 ASCII + CRLF；只重建服务项，不加载驱动、不删文件
    param($Info)
    $lines = New-Object System.Collections.ArrayList
    $null = $lines.Add('@echo off')
    $null = $lines.Add('setlocal')
    $null = $lines.Add('REM ============================================================')
    $null = $lines.Add('REM LocalConfigTool driver-service revert (generated ' + (ConvertTo-LctDrvAsciiText -Text ([string]$Info.removedAt)) + ')')
    $null = $lines.Add('REM Service       : ' + (ConvertTo-LctDrvAsciiText -Text ([string]$Info.serviceName)))
    $null = $lines.Add('REM Original start: ' + (ConvertTo-LctDrvAsciiText -Text ([string]$Info.startType)) + ' (registry Start=' + [string]$Info.startValue + ')')
    $null = $lines.Add('REM Original type : ' + (ConvertTo-LctDrvAsciiText -Text ([string]$Info.typeText)) + ' (registry Type=' + [string]$Info.typeValue + ')')
    $null = $lines.Add('REM Original image: ' + (ConvertTo-LctDrvAsciiText -Text ([string]$Info.imagePathRaw)))
    $null = $lines.Add('REM Removal backup: ' + (ConvertTo-LctDrvAsciiText -Text ([string]$Info.restoredFromBackupId)))
    $null = $lines.Add('REM NOTE: this rebuilds the SERVICE ENTRY only. It does not load')
    $null = $lines.Add('REM       the driver and it does not touch/delete any .sys file.')
    $null = $lines.Add('REM If the image path above shows ? instead of real characters,')
    $null = $lines.Add('REM run revert.ps1 in this folder for the exact values.')
    $null = $lines.Add('REM ============================================================')
    $null = $lines.Add('sc.exe stop ' + (ConvertTo-LctDrvCmdValue -Value ([string]$Info.serviceName)))
    $null = $lines.Add('sc.exe delete ' + (ConvertTo-LctDrvCmdValue -Value ([string]$Info.serviceName)))
    $null = $lines.Add('sc.exe create ' + (ConvertTo-LctDrvCmdValue -Value ([string]$Info.serviceName)) + ' type= kernel binPath= ' + (ConvertTo-LctDrvCmdValue -Value ([string]$Info.binPathClean)) + ' start= ' + (ConvertTo-LctDrvCmdValue -Value ([string]$Info.startType)))
    $null = $lines.Add('echo revert finished, last exit code = %ERRORLEVEL%')
    $null = $lines.Add('endlocal')
    return (($lines) -join "`r`n")
}

function Get-LctDrvRevertPs1Text {
    # UTF-8 带 BOM 的精确重建脚本（非 ASCII 路径也能正确重建）
    param($Info)
    $lines = New-Object System.Collections.ArrayList
    $null = $lines.Add('# LocalConfigTool driver-service revert (exact values)')
    $null = $lines.Add('# 只重建服务项：不加载驱动、不删除任何文件（见 docs\CONTRACT.md §12.4 第 4 条）')
    $null = $lines.Add('# generated: ' + [string]$Info.removedAt + '  by ' + [string]$Info.removedBy)
    $null = $lines.Add('# removal backup id: ' + [string]$Info.restoredFromBackupId)
    $null = $lines.Add('$ErrorActionPreference = ''Continue''')
    $null = $lines.Add('$svcName = ' + (ConvertTo-LctDrvPsLiteral -Text ([string]$Info.serviceName)))
    $null = $lines.Add('$binPath = ' + (ConvertTo-LctDrvPsLiteral -Text ([string]$Info.binPathClean)))
    $null = $lines.Add('$startType = ' + (ConvertTo-LctDrvPsLiteral -Text ([string]$Info.startType)))
    $null = $lines.Add('$scExe = Join-Path $env:SystemRoot ''System32\sc.exe''')
    $null = $lines.Add('& $scExe stop $svcName 2>&1 | Out-Null')
    $null = $lines.Add('& $scExe delete $svcName 2>&1 | Out-Null')
    $null = $lines.Add('# 分离 token 形式：sc.exe 会自行规范成 \??\<abs>（见模块顶部实测 1）')
    $null = $lines.Add('& $scExe create $svcName ''type='' ''kernel'' ''binPath='' $binPath ''start='' $startType 2>&1 | ForEach-Object { [Console]::Out.WriteLine($_) }')
    $null = $lines.Add('[Console]::Out.WriteLine(''revert exit code = '' + $LASTEXITCODE)')
    $null = $lines.Add('$keyPath = ''HKLM:\SYSTEM\CurrentControlSet\Services\'' + $svcName')
    $null = $lines.Add('$k = Get-ItemProperty -LiteralPath $keyPath -ErrorAction SilentlyContinue')
    $null = $lines.Add('if ($null -ne $k) { [Console]::Out.WriteLine(''ImagePath now = '' + $k.ImagePath + '' / Start = '' + $k.Start) }')
    return (($lines) -join "`r`n")
}
#endregion

# =====================================================================
# 操作级简化（2026-10-31）：把"发明服务名 / 记住它 / 自己串三步"从用户手里拿掉
#   driver.use     = 加载 + 确认在跑（服务名自动推导，启动类型默认 demand）
#   driver.release = 卸载（给 名字 或 路径，路径会反查服务名）
#   driver.cleanup = 把本工具加载过的（服务名 lct*）全部卸掉
# =====================================================================
function Get-LctDrvServiceNameFromPath {
    # 给定 .sys 路径，按 ImagePath 的文件名反查已注册服务名（让用户不必记住服务名）
    param([AllowEmptyString()][string]$Path = '')
    $results = New-Object System.Collections.ArrayList
    if ([string]::IsNullOrWhiteSpace($Path)) { return @() }
    $leaf = ''
    try { $leaf = [IO.Path]::GetFileName($Path) } catch { $leaf = '' }
    if ($leaf -eq '') { return @() }
    foreach ($k in @(Get-ChildItem -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services' -ErrorAction SilentlyContinue)) {
        try {
            $ip = [string](Get-ItemProperty -LiteralPath $k.PSPath -Name ImagePath -ErrorAction Stop).ImagePath
        } catch { continue }
        if ($ip -eq '') { continue }
        $norm = ($ip -replace '^\\\?\?\\', '').Trim().Trim('"')
        try {
            if ([IO.Path]::GetFileName($norm) -ieq $leaf) { $null = $results.Add([string]$k.PSChildName) }
        } catch { }
    }
    return @($results)
}

function Invoke-LctDriverUse {
    <#
    .SYNOPSIS
        一条命令完成"加载并确认在跑"：服务名可省（从文件名推导），启动类型可省（默认 demand）。
    #>
    param(
        [AllowEmptyString()][string]$Path = '',
        [AllowEmptyString()][string]$Name = '',
        [AllowEmptyString()][string]$StartType = '',
        [switch]$Apply
    )
    $verb = 'driver.use'
    if ([string]::IsNullOrWhiteSpace($Path)) {
        return New-LctResult -Verb $verb -Errors @('缺少 -Path：只要给出 .sys 路径即可（服务名与启动类型都会自动决定）') -Data ([pscustomobject][ordered]@{ path = ''; applied = $false })
    }
    $before = @(Get-LctDrvServiceNameFromPath -Path $Path)
    $load = Load-LctDriver -Path $Path -Name $Name -StartType $StartType -Apply:$Apply
    $svc = ''
    if ($null -ne $load -and $null -ne $load.data -and $null -ne $load.data.PSObject.Properties['name']) { $svc = [string]$load.data.name }
    if ($svc -eq '' -and @($before).Count -gt 0) { $svc = [string]@($before)[0] }

    $verify = $null
    $already = (@($before).Count -gt 0)
    if ($Apply -and $svc -ne '') {
        try { $verify = Get-LctDriverVerification -Name $svc } catch { $verify = $null }
    }

    $conclusion = ''
    $conclusionText = ''
    $loaded = $false
    if ($null -ne $verify -and $null -ne $verify.data) {
        if ($null -ne $verify.data.PSObject.Properties['conclusion']) { $conclusion = [string]$verify.data.conclusion }
        if ($null -ne $verify.data.PSObject.Properties['conclusionText']) { $conclusionText = [string]$verify.data.conclusionText }
        if ($null -ne $verify.data.PSObject.Properties['running']) { $loaded = [bool]$verify.data.running }
        elseif ($conclusion -ne '') { $loaded = ($conclusion -eq 'running') }
    }
    # 兜底：verify 取不到（事件日志读失败等）时直接问 SCM，避免"其实起来了却报没运行"
    if ($Apply -and $svc -ne '' -and -not $loaded) {
        try {
            $st = Get-LctDriverStatus -Name $svc
            if ($null -ne $st -and $null -ne $st.data) {
                $stateTxt = [string]$st.data.stateText
                if ($stateTxt -eq 'Running' -or [string]$st.data.state -eq 'Running') { $loaded = $true }
            }
        } catch { }
    }
    $steps = New-Object System.Collections.ArrayList
    if ($Apply) {
        if ($loaded) {
            $null = $steps.Add('驱动已在运行。想真正使用它（发 IOCTL）需要 profile：driver.profile.draft -Path "' + $Path + '" 出草案，人工审定后 driver.profile.save')
        } else {
            $null = $steps.Add('驱动没有跑起来：先看 data.verdict 与 data.verify 里的系统原文（常见：签名被拒 577 / 镜像无效 193 / 未提权）')
        }
        $null = $steps.Add('用完清理：driver.release -Path "' + $Path + '"（或 driver.cleanup 一次清掉本工具加载过的驱动（lct* 或指向样本库的））')
    } else {
        $null = $steps.Add('这是预览。加 -Apply 才会真的注册并启动；服务名推导结果见 data.serviceName')
    }

    return New-LctResult -Verb $verb -Applied:($Apply -and $load.ok) -Changes @($load.changes) -Warnings @($load.warnings) -Errors @($load.errors) -Data ([pscustomobject][ordered]@{
            path           = $Path
            serviceName    = $svc
            alreadyExisted = $already
            applied        = [bool]$Apply
            loaded         = $loaded
            verdict        = $(if ($null -ne $load.data -and $null -ne $load.data.PSObject.Properties['verdict']) { $load.data.verdict } else { $null })
            verify         = $verify
            nextSteps      = @($steps)
        })
}

function Invoke-LctDriverRelease {
    <#
    .SYNOPSIS
        一条命令卸载：给 -Name 或给 -Path（路径会按 ImagePath 文件名反查服务名），不用记名字。
    #>
    param([AllowEmptyString()][string]$Name = '', [AllowEmptyString()][string]$Path = '', [switch]$Apply)
    $verb = 'driver.release'
    $names = New-Object System.Collections.ArrayList
    if (-not [string]::IsNullOrWhiteSpace($Name)) { $null = $names.Add(([string]$Name).Trim()) }
    if ([string]::IsNullOrWhiteSpace($Name) -and -not [string]::IsNullOrWhiteSpace($Path)) {
        foreach ($n in @(Get-LctDrvServiceNameFromPath -Path $Path)) { $null = $names.Add($n) }
    }
    if (@($names).Count -eq 0) {
        return New-LctResult -Verb $verb -Errors @('没找到对应服务：给 -Name，或给 -Path 让我按 ImagePath 的文件名反查') -Data ([pscustomobject][ordered]@{ applied = $false; released = @() })
    }
    $released = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    foreach ($n in @($names)) {
        $r = Remove-LctDriverService -Name $n -Apply:$Apply
        $ok = $false
        if ($null -ne $r) { $ok = [bool]$r.ok }
        if ($null -ne $r) {
            foreach ($e in @($r.errors)) { $null = $errors.Add([string]$e) }
            foreach ($w in @($r.warnings)) { $null = $warnings.Add([string]$w) }
        }
        $null = $released.Add([pscustomobject][ordered]@{ name = $n; ok = $ok })
    }
    return New-LctResult -Verb $verb -Applied:($Apply -and (@($released | Where-Object { $_.ok }).Count -gt 0)) -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject][ordered]@{
            path     = $Path
            applied  = [bool]$Apply
            released = @($released)
        })
}

function Invoke-LctDriverCleanup {
    <#
    .SYNOPSIS
        一条命令清理：卸掉所有服务名以 lct 开头的驱动服务（本工具默认前缀），不碰系统驱动。
    #>
    param([switch]$Apply)
    $verb = 'driver.cleanup'
    # 候选 = ① 服务名 lct*（本工具默认前缀）  ② ImagePath 指向本工具样本库 var\samples 的（名字可能来自文件名推导）
    # 只动这两类，绝不碰系统驱动。
    $sampleDir = ''
    try { $sampleDir = Join-Path (Get-LctVarDir) 'samples' } catch { $sampleDir = '' }
    $all = New-Object System.Collections.ArrayList
    try {
        foreach ($k in @(Get-ChildItem -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services' -ErrorAction SilentlyContinue)) {
            $n = [string]$k.PSChildName
            $take = ($n -like 'lct*')
            if (-not $take -and $sampleDir -ne '') {
                try {
                    $ip = [string](Get-ItemProperty -LiteralPath $k.PSPath -Name ImagePath -ErrorAction Stop).ImagePath
                    if ($ip -ne '') {
                        $norm = ($ip -replace '^\\\?\?\\', '').Trim().Trim('"')
                        if ($norm -like ($sampleDir + '\*')) { $take = $true }
                    }
                } catch { }
            }
            if ($take) { $null = $all.Add($n) }
        }
    } catch { }
    if (@($all).Count -eq 0) {
        return New-LctResult -Verb $verb -Data ([pscustomobject][ordered]@{
                applied = $false; candidates = @(); released = @()
                message = '没有本工具加载的驱动（既没有 lct* 服务，也没有指向样本库的服务）。如果桌面上还有 SYSTEM 命令行窗口，请手动关掉。'
            })
    }
    $released = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    foreach ($n in @($all)) {
        $r = Remove-LctDriverService -Name $n -Apply:$Apply
        $ok = $false
        if ($null -ne $r) { $ok = [bool]$r.ok }
        if ($null -ne $r) { foreach ($e in @($r.errors)) { $null = $errors.Add([string]$e) } }
        $null = $released.Add([pscustomobject][ordered]@{ name = $n; ok = $ok })
    }
    return New-LctResult -Verb $verb -Applied:($Apply -and (@($released | Where-Object { $_.ok }).Count -gt 0)) -Errors @($errors) -Data ([pscustomobject][ordered]@{
            applied    = [bool]$Apply
            candidates = @($all)
            released   = @($released)
            message    = $(if ($Apply) { '已尝试卸载上面这些服务；卸载只删服务项、不删 .sys，并生成还原脚本' } else { '预览：加 -Apply 才会真的卸载' })
        })
}

Export-ModuleMember -Function Get-LctDriverStatus, Get-LctDriverList, Get-LctDriverFileInfo,
    Load-LctDriver, Start-LctDriver, Stop-LctDriver, Remove-LctDriverService, Set-LctDriverTestSigning,
    Get-LctDriverVerification, Invoke-LctDriverUse, Invoke-LctDriverRelease, Invoke-LctDriverCleanup
# ==================== END core\Drivers.psm1 ====================

# ==================== core\DriverProfiles.psm1 ====================
# =====================================================================
# LocalConfigTool - DriverProfiles.psm1
# 职责：驱动通用化的「数据层 + 用户态原语执行引擎」（契约 §13）。
#   * 驱动控制接口不自描述 ⇒ 只有两条路：自研驱动遵守我们发布的 ABI，或每个驱动一份
#     profile（纯数据）描述「怎么调用它」。通用的是「格式 + 引擎」，不是驱动。
#   * 本模块只做 L2（profile 数据/校验）+ L3 的用户态执行器（按 profile 发 DeviceIoControl）。
#     **不做内核操作、不做 stager、不逆向成品**（能力层的 exec.cmd 由用户态 stager 负责）。
# 作者：task-3 (backend-driverprofiles)
# 契约：docs\CONTRACT.md §3 Result / §10.3-10.4 集成铁律 / §11.6 形状陷阱 / §13 驱动通用化
# 导出（8 个 = §13.5 的 7 个 + Lead 裁定的 driver.profile.save）：
#   Get-LctDriverProfileList  -Source <builtin|user|plugin|''>     -> 包装对象 {items,count,...}
#   Get-LctDriverProfileShow  -Id <string>                          -> 包装对象 {items,count,profile,...}
#   Test-LctDriverProfile     -Id <string> -Path <string>           -> Result（schema + 指纹 + 内存沙盒；不碰内核）
#   New-LctDriverProfileDraft -Path <.sys>                          -> Result（静态草案；needsReview=true，不可执行）
#   Get-LctDriverDevices      -Name <service>                       -> 包装对象 {items,count,...}（不发任何 IOCTL）
#   Invoke-LctDriverCtl       -Profile -Action -Payload -OverrideBsod -Apply -> Result（默认只预览，-Apply 才 CreateFile+DeviceIoControl）
#   Get-LctDriverCtlVerify    -Profile <string>                     -> 包装对象（指纹 + 可打开性 + canary 计划；默认不发 IOCTL）
#   Save-LctDriverProfile     -Id -Json -Override -Apply            -> Result（草案→审定→另存；只写 var\driver-profiles，JSON 无 BOM）
#
# ---- 铁律（违反即返工，见 §13.6）----
#  1. 默认预览：ctl.send 不带 -Apply 时**绝不发任何 IOCTL、绝不 CreateFile 设备**，只打印将发送的
#     IOCTL 与缓冲区十六进制（按 profile 布局打包）。每个动作写审计日志（Write-LctLog）。
#  2. profile 必须过校验才允许执行；target.sha256 与实际 .sys 不符 ⇒ 拒绝（布局错版本必蓝屏）。
#  3. 写类原语必须记原值并可还原：kwrite 强制返回 before 并生成还原脚本；拿不到原值 ⇒ 拒绝执行写。
#  4. risk.level=bsod 的动作默认禁用，需显式 -OverrideBsod（命中时 warnings 标 [高危]）；盲扫类
#     动作（kind=blindscan）另需 -IUnderstand。both 命中都写审计日志。
#  5. profile 是**纯数据**：不含任何可执行代码（schema 会拒绝 $(、反引号、Invoke-* 等代码片段）。
#  6. draft 只是草案：必须带 confidence(0..1) 与 needsReview=true，产出的 actions 为空 ⇒ 不可直接执行。
#  7. 测试不得对真实设备发未知 IOCTL：测试只允许 (a) 不存在的设备断言错误分类；(b) 预览路径断言打包；
#     (c) 假设备名断言定位失败。
#  8. 不用只读自动变量作变量名（$pid/$host/...）；不用 $Args 作形参名；不 Set-StrictMode（PS 5.1 目标）。
#     文件 UTF-8 带 BOM；禁止直接永久删除（走 Move-LctToRecycleBin）。
#
# ---- 本机实测（2026-10-27，Win10 19045.6466，Windows PowerShell 5.1.19041.6456）----
#  1) CreateFileW 的三种设备入口写法都可用（实测 \\.\Nsi / \??\Nsi / \\?\GLOBALROOT\Device\Nsi
#     全部成功）；不存在的设备返回 Win32 错误 2。**必须用 P/Invoke 拿原始错误码**：
#     [IO.File]::Open('\\.\LctNoSuchDevice') 抛的是 IOException，Win32 码被吞成 0x80131501。
#  2) [IO.Directory]::GetFileSystemEntries('\\.\GLOBALROOT\Device') 报「文件名语法不正确」⇒ 用户态
#     文件系统 API 枚举不了 \Device，必须走 NT API。实测 NtOpenDirectoryObject + NtQueryDirectoryObject
#     可枚举 \GLOBAL??（本机 313 个符号链接，第二圈返回 STATUS_NO_MORE_ENTRIES 0x8000001A/DOS 259）。
#  3) 符号链接目标要用 NtOpenSymbolicLinkObject(access=1) + NtQuerySymbolicLinkObject；用目录句柄打
#     符号链接会返回 0xC0000024（STATUS_OBJECT_TYPE_MISMATCH）。实测 \GLOBAL??\Nsi -> \Device\Nsi。
#  4) 设备接口枚举走 cfgmgr32 CM_Get_Device_Interface_ListW（GUID_DEVINTERFACE_DISK 实测 9 条）。
#  5) 驱动 → 服务名的**权威映射在用户态不存在**：本模块不假装能映射，只按「名字匹配 + 设备可打开性」
#     如实报告，匹配不到就明确写 matched=0 / supported=false，绝不虚构。
#  6) [guid].ToByteArray() 给出的是 Windows 内存布局（Data1/2/3 小端、Data4 原序），profile 的 guid
#     类型按此打包；bytes 字段接受十六进制字符串。
# =====================================================================

#region 依赖守卫（契约 §10.3 / §10.4：跨模块导入必须 -Global；可用性以模块装载为准，不用 Get-Command 探测）
$script:LctPrfLoggingModule = Join-Path $PSScriptRoot 'Logging.psm1'
if ((Test-Path -LiteralPath $script:LctPrfLoggingModule) -and (-not (Get-Module -Name Logging))) {
    Import-Module $script:LctPrfLoggingModule -Force -Global -ErrorAction Stop
}
$script:LctPrfLoaded = [bool](Get-Module -Name Logging)
#endregion

#region 常量
$script:LctPrfKinds = @('u8', 'u16', 'u32', 'u64', 'i32', 'i64', 'bytes', 'cstr', 'guid', 'handle')
$script:LctPrfFixedSize = @{ 'u8' = 1; 'u16' = 2; 'u32' = 4; 'u64' = 8; 'i32' = 4; 'i64' = 8; 'guid' = 16; 'handle' = 8 }
$script:LctPrfRisks = @('low', 'medium', 'bsod')
$script:LctPrfMethods = @('buffered', 'neither', 'inout')
$script:LctPrfStrategies = @('symlink', 'interfaceGuid', 'serviceImagePath')
$script:LctPrfActionKinds = @('read', 'write', 'control', 'blindscan', 'handshake')
$script:LctPrfSources = @('builtin', 'user', 'plugin')
$script:LctPrfMaxBytes = 1048576          # 单字段上限 1MB
$script:LctPrfMaxHexDump = 256            # rawOutHex / hexdump 截断长度
$script:LctPrfMaxStrings = 400            # 字符串扫描上限（静态草案）
$script:LctPrfMaxIoctl = 64               # IOCTL 候选上限
$script:LctPrfDevPrefixes = @('\Device\', '\??\', '\DosDevices\', '\GLOBALROOT\', 'Device\')
# 设备控制接口 GUID 常量（只读枚举用）
$script:LctPrfGuidDevInterfaceDisk = '{53f56307-b6bf-11d0-94f2-00a0c91efb8b}'
# Win32 错误码 → 参考解释。**这只是给读者的参考，系统原文永远照抄在 message 里。**
$script:LctPrfWin32Hint = @{
    '1'   = '功能不受支持（ERROR_INVALID_FUNCTION）：驱动不认这个 IOCTL'
    '2'   = '系统找不到指定的文件/设备（ERROR_FILE_NOT_FOUND）：设备对象不存在'
    '3'   = '系统找不到指定的路径（ERROR_PATH_NOT_FOUND）：设备名写法不对或路径不存在'
    '5'   = '拒绝访问（ERROR_ACCESS_DENIED）：权限不足，或设备被独占/未授予该访问权'
    '6'   = '句柄无效（ERROR_INVALID_HANDLE）'
    '31'  = '连到系统上的设备没有发挥作用（ERROR_GEN_FAILURE）：驱动返回一般性失败'
    '32'  = '设备已被占用（ERROR_SHARING_VIOLATION）：通常说明**设备存在**但已独占打开'
    '87'  = '参数错误（ERROR_INVALID_PARAMETER）：IOCTL 代码或缓冲区不被支持'
    '122' = '输出缓冲区不足（ERROR_INSUFFICIENT_BUFFER）'
    '234' = '还有更多数据（ERROR_MORE_DATA）：输出缓冲区不足，需要更大缓冲'
    '1058' = '服务已被禁用（ERROR_SERVICE_DISABLED）：驱动没在跑'
    '1168' = '找不到元素（ERROR_NOT_FOUND）'
    '433' = '指定的设备不存在（ERROR_NO_SUCH_DEVICE）'
}
# NTSTATUS → 说明（只列本模块真正会用到的）
$script:LctPrfNtHint = @{
    '0xC0000008' = '句柄无效（STATUS_INVALID_HANDLE）'
    '0xC0000022' = '拒绝访问（STATUS_ACCESS_DENIED）'
    '0xC0000023' = '缓冲区太小（STATUS_BUFFER_TOO_SMALL）'
    '0xC0000024' = '对象类型不匹配（STATUS_OBJECT_TYPE_MISMATCH，例如用目录句柄打开符号链接）'
    '0xC0000034' = '对象名不存在（STATUS_OBJECT_NAME_NOT_FOUND）'
    '0xC0000033' = '对象名无效（STATUS_OBJECT_NAME_INVALID）'
    '0x8000001A' = '没有更多条目（STATUS_NO_MORE_ENTRIES）'
}
# 纯数据守卫：出现这些片段即认为 profile 里塞了「可执行代码」，schema 直接拒绝
$script:LctPrfCodeSmell = @('\$\(', '`')
$script:LctPrfCodeSmellRegex = '(?i)\b(iex|Invoke-Expression|Invoke-Command|Add-Type|Invoke-WebRequest|Start-Process|New-Object|Set-Item|Remove-Item|Out-File|Export-ModuleMember)\b'
#endregion

#region 私有：小工具（路径 / 日志 / JSON / 十六进制 / 文本）
function Get-LctPrfToolRoot {
    param()
    if ($script:LctPrfRoot) { return $script:LctPrfRoot }
    $r = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
    $script:LctPrfRoot = $r
    return $r
}

function Get-LctPrfVarBase {
    # 刻意不用 Get-LctVarDir（那会顺带建 logs/backups）：只读 getter 也要保持「不落盘」的语义
    param()
    if (-not [string]::IsNullOrWhiteSpace($env:LCT_VAR_DIR)) { return $env:LCT_VAR_DIR }
    return (Join-Path (Get-LctPrfToolRoot) 'var')
}

function Get-LctPrfPluginRoot {
    param()
    if (-not [string]::IsNullOrWhiteSpace($env:LCT_PLUGIN_ROOT)) { return $env:LCT_PLUGIN_ROOT }
    return (Join-Path (Get-LctPrfToolRoot) 'plugins')
}

function Write-LctPrfLog {
    param([string]$Verb = 'driver.profile', [string]$Level = 'info', [string]$Message = '', $Data = $null)
    try { return [string](Write-LctLog -Verb $Verb -Level $Level -Message $Message -Data $Data) } catch { return '' }
}

function New-LctPrfChange {
    param([string]$Target = '', [string]$Name = '', [string]$Before = '', [string]$After = '', [string]$Note = '', [string]$Kind = 'note')
    return [pscustomobject][ordered]@{ kind = $Kind; target = $Target; name = $Name; before = $Before; after = $After; note = $Note }
}

function ConvertTo-LctPrfJson {
    param($Object, [int]$Depth = 10)
    return [string]($Object | ConvertTo-Json -Depth $Depth)
}

function ConvertTo-LctPrfJsonCompress {
    param($Object, [int]$Depth = 10)
    return [string]($Object | ConvertTo-Json -Depth $Depth -Compress)
}

function Get-LctPrfOneLine {
    param([AllowEmptyString()][string]$Text = '', [int]$Max = 200)
    $t = ([string]$Text -replace '\s+', ' ').Trim()
    if ($t.Length -gt $Max) { return ($t.Substring(0, $Max) + '...') }
    return $t
}

function Get-LctPrfProp {
    param($Bag, [string]$Name, $Default = $null)
    if ($null -eq $Bag) { return $Default }
    if ($Bag -is [System.Collections.IDictionary]) {
        if ($Bag.Contains($Name)) { return $Bag[$Name] }
        return $Default
    }
    if ($Bag -is [string]) { return $Default }
    $p = $Bag.PSObject.Properties[$Name]
    if ($null -eq $p) { return $Default }
    return $p.Value
}

function Test-LctPrfProp {
    param($Bag, [string]$Name)
    if ($null -eq $Bag) { return $false }
    if ($Bag -is [System.Collections.IDictionary]) { return [bool]($Bag.Contains($Name)) }
    if ($Bag -is [string]) { return $false }
    return [bool]($null -ne $Bag.PSObject.Properties[$Name])
}

function ConvertTo-LctPrfPlain {
    # JSON 对象 → 纯 hashtable/array（内部一律用它，避免 PSObject 属性访问的意外行为）
    param($Value, [int]$Depth = 0)
    if ($null -eq $Value) { return $null }
    if ($Depth -gt 16) { return $Value }
    if ($Value -is [string]) { return [string]$Value }
    if ($Value -is [System.Collections.IDictionary]) {
        $h = [ordered]@{}
        foreach ($k in @($Value.Keys)) { $h[[string]$k] = ConvertTo-LctPrfPlain -Value $Value[$k] -Depth ($Depth + 1) }
        return $h
    }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $h = [ordered]@{}
        foreach ($p in @($Value.PSObject.Properties)) { $h[[string]$p.Name] = ConvertTo-LctPrfPlain -Value $p.Value -Depth ($Depth + 1) }
        return $h
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $arr = New-Object System.Collections.ArrayList
        foreach ($item in $Value) { $null = $arr.Add((ConvertTo-LctPrfPlain -Value $item -Depth ($Depth + 1))) }
        return , @($arr)
    }
    return $Value
}

function Align-LctPrfOffset {
    param([int]$Offset = 0, [int]$Step = 1)
    if ($Step -le 1) { return $Offset }
    $r = $Offset % $Step
    if ($r -eq 0) { return $Offset }
    return ($Offset + ($Step - $r))
}

function ConvertTo-LctPrfHex {
    param([byte[]]$Bytes, [int]$Max = 0)
    if ($null -eq $Bytes) { return '' }
    $take = $Bytes.Length
    $cut = $false
    if ($Max -gt 0 -and $take -gt $Max) { $take = $Max; $cut = $true }
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $take; $i++) { $null = $sb.Append(('{0:x2}' -f [int]$Bytes[$i])) }
    if ($cut) { $null = $sb.Append('..(truncated,total=' + $Bytes.Length + ')') }
    return [string]$sb.ToString()
}

function Format-LctPrfHexDump {
    # 十六进制 + ASCII 双栏；不可打印字符用 '.'（预览必须让人肉眼看得出缓冲区内容）
    param([byte[]]$Bytes, [int]$Max = 256)
    $lines = New-Object System.Collections.ArrayList
    if ($null -eq $Bytes -or $Bytes.Length -eq 0) { return @($lines) }
    $take = $Bytes.Length
    if ($Max -gt 0 -and $take -gt $Max) { $take = $Max }
    $off = 0
    while ($off -lt $take) {
        $n = [Math]::Min(16, ($take - $off))
        $hex = New-Object System.Text.StringBuilder
        $asc = New-Object System.Text.StringBuilder
        for ($i = 0; $i -lt 16; $i++) {
            if ($i -lt $n) {
                $b = [int]$Bytes[$off + $i]
                $null = $hex.Append(('{0:x2} ' -f $b))
                if ($b -ge 32 -and $b -le 126) { $null = $asc.Append([char]$b) } else { $null = $asc.Append('.') }
            } else { $null = $hex.Append('   ') }
            if ($i -eq 7) { $null = $hex.Append(' ') }
        }
        $null = $lines.Add(('{0:x8}  {1} |{2}|' -f $off, ([string]$hex.ToString()), ([string]$asc.ToString())))
        $off += 16
    }
    if ($Bytes.Length -gt $take) { $null = $lines.Add(('... 只显示前 ' + $take + ' 字节，共 ' + $Bytes.Length + ' 字节')) }
    return @($lines)
}

function ConvertFrom-LctPrfHexBytes {
    # 十六进制文本 → byte[]。接受 'DEADBEEF' / 'aa bb cc' / '0xAA,0xBB' / '{guid}' / 数字数组
    param($Value = $null)
    if ($null -eq $Value) { return [pscustomobject][ordered]@{ ok = $true; bytes = $null; error = '' } }
    if ($Value -isnot [string] -and $Value -is [System.Collections.IEnumerable]) {
        $arr = New-Object System.Collections.Generic.List[byte]
        foreach ($item in $Value) {
            $n = ConvertTo-LctPrfUInt64 -Value $item
            if ($null -eq $n -or $n -gt 255) { return [pscustomobject][ordered]@{ ok = $false; bytes = $null; error = '字节数组里出现非法的字节值' } }
            $arr.Add([byte]$n)
        }
        return [pscustomobject][ordered]@{ ok = $true; bytes = $arr.ToArray(); error = '' }
    }
    $t = [string]$Value
    $t = $t.Trim()
    if ($t -eq '') { return [pscustomobject][ordered]@{ ok = $true; bytes = (New-Object byte[] 0); error = '' } }
    $t = $t -replace '(?i)0x', ''
    $t = $t -replace '[^0-9a-fA-F]', ''
    if (($t.Length % 2) -ne 0) { return [pscustomobject][ordered]@{ ok = $false; bytes = $null; error = '十六进制字符个数是奇数，无法按字节解析' } }
    if ($t.Length -eq 0) { return [pscustomobject][ordered]@{ ok = $false; bytes = $null; error = '没有可解析的十六进制字符' } }
    $bytes = New-Object byte[] ($t.Length / 2)
    for ($i = 0; $i -lt $bytes.Length; $i++) {
        try { $bytes[$i] = [byte][Convert]::ToInt32($t.Substring($i * 2, 2), 16) } catch { return [pscustomobject][ordered]@{ ok = $false; bytes = $null; error = '十六进制解析失败: ' + $_.Exception.Message } }
    }
    return [pscustomobject][ordered]@{ ok = $true; bytes = $bytes; error = '' }
}

function ConvertTo-LctPrfUInt64 {
    param($Value = $null)
    if ($null -eq $Value) { return $null }
    if ($Value -is [bool]) { return $null }
    if ($Value -is [uint64]) { return [uint64]$Value }
    if ($Value -is [uint32] -or $Value -is [uint16] -or $Value -is [byte]) { return [uint64]$Value }
    if ($Value -is [int64]) { if ([int64]$Value -lt 0) { return $null }; return [uint64]([int64]$Value) }
    if ($Value -is [int32]) { if ([int32]$Value -lt 0) { return $null }; return [uint64]([int32]$Value) }
    if ($Value -is [int16]) { if ([int16]$Value -lt 0) { return $null }; return [uint64]([int16]$Value) }
    if ($Value -is [string]) {
        $t = ([string]$Value).Trim()
        if ($t -eq '') { return $null }
        try { return [uint64]$t } catch { return $null }
    }
    try { return [uint64]$Value } catch { return $null }
}

function ConvertTo-LctPrfInt64 {
    param($Value = $null)
    if ($null -eq $Value) { return $null }
    if ($Value -is [bool]) { return $null }
    if ($Value -is [int64]) { return [int64]$Value }
    if ($Value -is [int32] -or $Value -is [int16] -or $Value -is [byte]) { return [int64]$Value }
    if ($Value -is [uint64]) { if ([uint64]$Value -gt 9223372036854775807) { return $null }; return [int64]$Value }
    if ($Value -is [uint32] -or $Value -is [uint16]) { return [int64]$Value }
    if ($Value -is [string]) {
        $t = ([string]$Value).Trim()
        if ($t -eq '') { return $null }
        try { return [int64]$t } catch { return $null }
    }
    try { return [int64]$Value } catch { return $null }
}

function ConvertTo-LctPrfSafeName {
    param([AllowEmptyString()][string]$Text = '')
    $t = ([string]$Text) -replace '[^0-9A-Za-z\.\-_]', '_'
    if ($t.Length -gt 96) { $t = $t.Substring(0, 96) }
    if ($t -eq '') { $t = 'x' }
    return $t
}

function ConvertTo-LctPrfAsciiText {
    param([AllowEmptyString()][string]$Text = '')
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in ([string]$Text).ToCharArray()) {
        $code = [int][char]$ch
        if ($code -lt 32) { $null = $sb.Append(' ') }
        elseif ($code -gt 126) { $null = $sb.Append('?') }
        else { $null = $sb.Append($ch) }
    }
    return [string]$sb.ToString()
}

function Write-LctPrfTextBom {
    param([string]$Path, [AllowEmptyString()][string]$Text = '')
    $enc = New-Object System.Text.UTF8Encoding($true)
    [IO.File]::WriteAllText($Path, $Text, $enc)
    return $Path
}

function Write-LctPrfTextAsciiCrlf {
    param([string]$Path, [AllowEmptyString()][string]$Text = '')
    $t = ([string]$Text) -replace "`r?`n", "`r`n"
    $enc = New-Object System.Text.ASCIIEncoding
    [IO.File]::WriteAllText($Path, $t, $enc)
    return $Path
}

function Ensure-LctPrfDir {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    if (-not (Test-Path -LiteralPath $Path)) { $null = New-Item -ItemType Directory -Path $Path -Force }
    return $Path
}

function Get-LctPrfSha256 {
    param([string]$Path)
    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
        return [string](Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash
    } catch { return '' }
}
#endregion

#region 私有：类型系统 + 打包/解包/内存沙盒（纯内存，不碰设备）
function ConvertTo-LctPrfFieldSpec {
    # profile 里的字段描述 → 归一化规范
    #   numeric / guid / handle：定长；bytes：len 定长、lenFrom(取该字段的**值**当长度)、lenOf(取该字段的**字节大小**当长度)
    #   cstr：可选 len 作为容量（不足补 0）；无 len 时按内容 UTF-8 长度 + NUL 动态定长
    param($Field, [string]$Where = '')
    $o = [ordered]@{
        name = ''; kind = ''; size = -1; fixed = $false; len = -1; lenRef = ''; lenOf = ''
        optional = $false; ok = $false; error = ''
    }
    if ($null -eq $Field -or $Field -isnot [System.Collections.IDictionary]) { $o.error = ($Where + '字段描述必须是对象 {name,type}'); return [pscustomobject]$o }
    $nm = [string](Get-LctPrfProp -Bag $Field -Name 'name' -Default '')
    $ty = [string](Get-LctPrfProp -Bag $Field -Name 'type' -Default '')
    $o.name = $nm
    $o.kind = $ty.ToLower()
    if ($nm -eq '') { $o.error = ($Where + '字段缺少 name'); return [pscustomobject]$o }
    if ($nm -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { $o.error = ($Where + "字段名 '$nm' 非法（只允许字母/数字/下划线且不以数字开头）"); return [pscustomobject]$o }
    if ($ty -eq '') { $o.error = ($Where + "字段 '$nm' 缺少 type"); return [pscustomobject]$o }
    if ($script:LctPrfKinds -notcontains $o.kind) { $o.error = ($Where + "字段 '$nm' 类型未知: '$ty'（首版支持 " + ($script:LctPrfKinds -join '/') + '）'); return [pscustomobject]$o }
    if (Test-LctPrfProp -Bag $Field -Name 'optional') { $o.optional = [bool](Get-LctPrfProp -Bag $Field -Name 'optional') }
    $hasLen = Test-LctPrfProp -Bag $Field -Name 'len'
    $hasLenRef = Test-LctPrfProp -Bag $Field -Name 'lenFrom'
    $hasLenOf = Test-LctPrfProp -Bag $Field -Name 'lenOf'
    if ($script:LctPrfFixedSize.ContainsKey($o.kind)) {
        if ($hasLen -or $hasLenRef -or $hasLenOf) { $o.error = ($Where + "类型 $($o.kind) 不接受 len/lenFrom/lenOf"); return [pscustomobject]$o }
        $o.size = [int]$script:LctPrfFixedSize[$o.kind]
        $o.fixed = $true
        $o.ok = $true
        return [pscustomobject]$o
    }
    if ($o.kind -eq 'bytes') {
        $n = 0
        if ($hasLen) { $n++ }
        if ($hasLenRef) { $n++ }
        if ($hasLenOf) { $n++ }
        if ($n -ne 1) { $o.error = ($Where + "bytes 字段 '$nm' 必须且只能给 len / lenFrom / lenOf 中的一个"); return [pscustomobject]$o }
        if ($hasLen) {
            $v = ConvertTo-LctPrfUInt64 -Value (Get-LctPrfProp -Bag $Field -Name 'len')
            if ($null -eq $v) { $o.error = ($Where + "bytes 字段 '$nm' 的 len 不是非负整数"); return [pscustomobject]$o }
            if ($v -gt $script:LctPrfMaxBytes) { $o.error = ($Where + "bytes 字段 '$nm' 的 len 超过上限 $($script:LctPrfMaxBytes)"); return [pscustomobject]$o }
            $o.len = [int]$v
            $o.size = [int]$v
            $o.fixed = $true
        } elseif ($hasLenRef) {
            $o.lenRef = [string](Get-LctPrfProp -Bag $Field -Name 'lenFrom')
            if ($o.lenRef -eq '') { $o.error = ($Where + "bytes 字段 '$nm' 的 lenFrom 为空"); return [pscustomobject]$o }
        } else {
            $o.lenOf = [string](Get-LctPrfProp -Bag $Field -Name 'lenOf')
            if ($o.lenOf -eq '') { $o.error = ($Where + "bytes 字段 '$nm' 的 lenOf 为空"); return [pscustomobject]$o }
        }
        $o.ok = $true
        return [pscustomobject]$o
    }
    # cstr
    if ($hasLenRef -or $hasLenOf) { $o.error = ($Where + "cstr 字段 '$nm' 不接受 lenFrom/lenOf（需要变长缓冲请用 bytes）"); return [pscustomobject]$o }
    if ($hasLen) {
        $v = ConvertTo-LctPrfUInt64 -Value (Get-LctPrfProp -Bag $Field -Name 'len')
        if ($null -eq $v -or $v -lt 1) { $o.error = ($Where + "cstr 字段 '$nm' 的 len（容量）必须 >= 1"); return [pscustomobject]$o }
        if ($v -gt $script:LctPrfMaxBytes) { $o.error = ($Where + "cstr 字段 '$nm' 的 len 超过上限 $($script:LctPrfMaxBytes)"); return [pscustomobject]$o }
        $o.len = [int]$v
        $o.size = [int]$v
        $o.fixed = $true
    }
    $o.ok = $true
    return [pscustomobject]$o
}

function ConvertTo-LctPrfFieldBytes {
    # 单个字段 → 字节。$Size 已由调用方算好（定长或动态长度）
    param($Spec, $Value = $null, [int]$Size = 0)
    $r = [ordered]@{ ok = $false; bytes = $null; display = ''; error = '' }
    if ($Size -lt 0) { $r.error = '字段大小未确定'; return [pscustomobject]$r }
    $kind = [string]$Spec.kind
    if ($kind -eq 'guid') {
        $b = $null
        if ($null -eq $Value -and $Spec.optional) { $b = New-Object byte[] 16 }
        elseif ($Value -is [string]) {
            $t = ([string]$Value).Trim().Trim('{', '}')
            if ($t -match '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') {
                try { $b = ([guid]$t).ToByteArray() } catch { $r.error = 'guid 解析失败: ' + $_.Exception.Message; return [pscustomobject]$r }
            } else {
                $h = ConvertFrom-LctPrfHexBytes -Value $t
                if (-not $h.ok) { $r.error = $h.error; return [pscustomobject]$r }
                $b = $h.bytes
            }
        } else {
            $h = ConvertFrom-LctPrfHexBytes -Value $Value
            if (-not $h.ok) { $r.error = $h.error; return [pscustomobject]$r }
            $b = $h.bytes
        }
        if ($null -eq $b -or $b.Length -ne 16) { $r.error = "guid 字段需要 16 字节，实际 $($b.Length) 字节"; return [pscustomobject]$r }
        try { $r.display = ([guid]$b).ToString('D') } catch { $r.display = ConvertTo-LctPrfHex -Bytes $b }
        $r.bytes = $b
        $r.ok = $true
        return [pscustomobject]$r
    }
    if ($kind -eq 'bytes') {
        if ($null -eq $Value -and $Spec.optional) { $Value = '' }
        $h = ConvertFrom-LctPrfHexBytes -Value $Value
        if (-not $h.ok) { $r.error = $h.error; return [pscustomobject]$r }
        $b = $h.bytes
        if ($null -eq $b) { $b = New-Object byte[] 0 }
        if ($b.Length -ne $Size) { $r.error = ("需要 $Size 字节，实际 $($b.Length) 字节（payload 里的十六进制长度必须正好等于字段长度）"); return [pscustomobject]$r }
        $r.bytes = $b
        $r.display = ConvertTo-LctPrfHex -Bytes $b
        $r.ok = $true
        return [pscustomobject]$r
    }
    if ($kind -eq 'cstr') {
        if ($null -eq $Value -and $Spec.optional) { $Value = '' }
        if ($null -eq $Value) { $r.error = 'cstr 字段需要字符串值'; return [pscustomobject]$r }
        $txt = [string]$Value
        $enc = [Text.Encoding]::UTF8.GetBytes($txt)
        $need = $enc.Length + 1
        if ($Spec.fixed -and $Spec.len -gt 0) { $need = $Spec.len }
        if (($enc.Length + 1) -gt $need) { $r.error = ("字符串的 UTF-8 长度($($enc.Length))+NUL 超过字段容量 $need"); return [pscustomobject]$r }
        $b = New-Object byte[] $need
        for ($i = 0; $i -lt $enc.Length; $i++) { $b[$i] = $enc[$i] }
        $r.bytes = $b
        $r.display = $txt
        $r.ok = $true
        return [pscustomobject]$r
    }
    # 数值 / handle
    if ($kind -eq 'handle') {
        $u = ConvertTo-LctPrfUInt64 -Value $Value
        if ($null -eq $u) { if ($null -eq $Value -and $Spec.optional) { $u = [uint64]0 } else { $r.error = 'handle 字段需要非负整数或 0x 十六进制'; return [pscustomobject]$r } }
        $r.bytes = [BitConverter]::GetBytes([uint64]$u)
        $r.display = [string]$u
        $r.ok = $true
        return [pscustomobject]$r
    }
    if ($kind -eq 'i32' -or $kind -eq 'i64') {
        $i = ConvertTo-LctPrfInt64 -Value $Value
        if ($null -eq $i) { if ($null -eq $Value -and $Spec.optional) { $i = [int64]0 } else { $r.error = ($kind + ' 字段需要整数（可负）'); return [pscustomobject]$r } }
        if ($kind -eq 'i32') {
            if ($i -lt -2147483648 -or $i -gt 2147483647) { $r.error = 'i32 超出范围'; return [pscustomobject]$r }
            $r.bytes = [BitConverter]::GetBytes([int32]$i)
        } else { $r.bytes = [BitConverter]::GetBytes([int64]$i) }
        $r.display = [string]$i
        $r.ok = $true
        return [pscustomobject]$r
    }
    $u = ConvertTo-LctPrfUInt64 -Value $Value
    if ($null -eq $u) { if ($null -eq $Value -and $Spec.optional) { $u = [uint64]0 } else { $r.error = ($kind + ' 字段需要非负整数（十六进制可用 0x 前缀）'); return [pscustomobject]$r } }
    switch ($kind) {
        'u8' {
            if ($u -gt 255) { $r.error = 'u8 超出范围 0..255'; return [pscustomobject]$r }
            $r.bytes = [BitConverter]::GetBytes([byte]$u)
        }
        'u16' {
            if ($u -gt 65535) { $r.error = 'u16 超出范围 0..65535'; return [pscustomobject]$r }
            $r.bytes = [BitConverter]::GetBytes([uint16]$u)
        }
        'u32' {
            if ($u -gt 4294967295) { $r.error = 'u32 超出范围'; return [pscustomobject]$r }
            $r.bytes = [BitConverter]::GetBytes([uint32]$u)
        }
        default { $r.bytes = [BitConverter]::GetBytes([uint64]$u) }
    }
    $r.display = [string]$u
    $r.ok = $true
    return [pscustomobject]$r
}

function ConvertTo-LctPrfBuffer {
    # 按 profile 的字段表 + layout 打包（小端；每个字段按 min(字段大小, layout.align) 对齐）
    param($Fields, $Layout, $Values = $null)
    $align = 8
    if ($null -ne $Layout) { $align = [int](Get-LctPrfProp -Bag $Layout -Name 'align' -Default 8) }
    if ($align -lt 1) { $align = 1 }
    if ($align -gt 64) { $align = 64 }
    $specs = New-Object System.Collections.ArrayList
    $i = 0
    foreach ($f in @($Fields)) {
        $i++
        $null = $specs.Add((ConvertTo-LctPrfFieldSpec -Field $f -Where ("第 $i 个 ")))
    }
    foreach ($s in @($specs)) {
        if (-not $s.ok) { return [pscustomobject][ordered]@{ ok = $false; error = $s.error; bytes = $null; size = 0; plan = @() } }
    }
    $out = New-Object System.Collections.Generic.List[byte]
    $plan = New-Object System.Collections.ArrayList
    $sizes = @{}
    $vals = @{}
    $defaulted = New-Object System.Collections.ArrayList
    foreach ($s in @($specs)) {
        $raw = $null
        $wasDefaulted = $false
        $has = Test-LctPrfProp -Bag $Values -Name $s.name
        if ($has) { $raw = Get-LctPrfProp -Bag $Values -Name $s.name }
        elseif (-not $s.optional) {
            # 宽松默认：payload 没给的字段按 0 填充（padding 类字段不必重复写）。
            # 但名字会记进 defaulted 交给上层做 warning —— 免得「字段名写错」被静默忽略。
            $wasDefaulted = $true
            $null = $defaulted.Add($s.name)
        }
        $sz = [int]$s.size
        if ($sz -lt 0) {
            if ($s.kind -eq 'bytes') {
                if ($s.lenRef -ne '') {
                    if (-not $sizes.ContainsKey($s.lenRef)) { return [pscustomobject][ordered]@{ ok = $false; error = ("字段 '" + $s.name + "' 的 lenFrom='" + $s.lenRef + "' 必须是排在它前面的字段"); bytes = $null; size = 0; plan = @() } }
                    $refNum = ConvertTo-LctPrfUInt64 -Value $vals[$s.lenRef]
                    if ($null -eq $refNum) { return [pscustomobject][ordered]@{ ok = $false; error = ("字段 '" + $s.name + "' 的 lenFrom='" + $s.lenRef + "' 的值不是非负整数"); bytes = $null; size = 0; plan = @() } }
                    $sz = [int]$refNum
                } elseif ($s.lenOf -ne '') {
                    if (-not $sizes.ContainsKey($s.lenOf)) { return [pscustomobject][ordered]@{ ok = $false; error = ("字段 '" + $s.name + "' 的 lenOf='" + $s.lenOf + "' 必须是排在它前面的字段"); bytes = $null; size = 0; plan = @() } }
                    $sz = [int]$sizes[$s.lenOf]
                } else {
                    return [pscustomobject][ordered]@{ ok = $false; error = ("字段 '" + $s.name + "' 的长度无法确定"); bytes = $null; size = 0; plan = @() }
                }
            } elseif ($s.kind -eq 'cstr') {
                $txt = ''
                if ($null -ne $raw) { $txt = [string]$raw }
                $sz = ([Text.Encoding]::UTF8.GetByteCount($txt)) + 1
            }
        }
        if ($sz -lt 0 -or $sz -gt $script:LctPrfMaxBytes) { return [pscustomobject][ordered]@{ ok = $false; error = ("字段 '" + $s.name + "' 的长度非法/超限: $sz"); bytes = $null; size = 0; plan = @() } }
        if ($wasDefaulted) {
            if ($s.kind -eq 'bytes') { $raw = ('00' * [Math]::Max(0, $sz)) }
            elseif ($s.kind -eq 'cstr') { $raw = '' }
            elseif ($s.kind -eq 'guid') { $raw = '00000000-0000-0000-0000-000000000000' }
            else { $raw = 0 }
        }
        $step = [Math]::Min($sz, $align)
        if ($step -lt 1) { $step = 1 }
        while (($out.Count % $step) -ne 0) { $out.Add(0) }
        $off = $out.Count
        $enc = ConvertTo-LctPrfFieldBytes -Spec $s -Value $raw -Size $sz
        if (-not $enc.ok) { return [pscustomobject][ordered]@{ ok = $false; error = ("字段 '" + $s.name + "': " + $enc.error); bytes = $null; size = 0; plan = @() } }
        foreach ($b in @($enc.bytes)) { $out.Add($b) }
        $sizes[$s.name] = $sz
        $vals[$s.name] = $enc.display
        $null = $plan.Add([pscustomobject][ordered]@{ name = $s.name; kind = $s.kind; offset = $off; size = $sz; value = $enc.display })
    }
    return [pscustomobject][ordered]@{ ok = $true; error = ''; bytes = $out.ToArray(); size = $out.Count; plan = @($plan); defaulted = @($defaulted) }
}

function ConvertFrom-LctPrfBuffer {
    # 按 profile 的 out 字段表解包（小端），与 ConvertTo-LctPrfBuffer 用同一套对齐规则
    param($Fields, $Layout, [byte[]]$Buffer, [int]$Length = -1)
    $align = 8
    if ($null -ne $Layout) { $align = [int](Get-LctPrfProp -Bag $Layout -Name 'align' -Default 8) }
    if ($align -lt 1) { $align = 1 }
    if ($align -gt 64) { $align = 64 }
    $total = 0
    if ($null -ne $Buffer) { $total = $Buffer.Length }
    if ($Length -ge 0 -and $Length -lt $total) { $total = $Length }
    $specs = New-Object System.Collections.ArrayList
    $i = 0
    foreach ($f in @($Fields)) {
        $i++
        $null = $specs.Add((ConvertTo-LctPrfFieldSpec -Field $f -Where ("第 $i 个 ")))
    }
    foreach ($s in @($specs)) {
        if (-not $s.ok) { return [pscustomobject][ordered]@{ ok = $false; error = $s.error; truncated = $false; values = [ordered]@{}; plan = @(); consumed = 0 } }
    }
    $values = [ordered]@{}
    $plan = New-Object System.Collections.ArrayList
    $sizes = @{}
    $nums = @{}
    $consumed = 0
    foreach ($s in @($specs)) {
        $sz = [int]$s.size
        if ($sz -lt 0) {
            if ($s.kind -eq 'bytes') {
                if ($s.lenRef -ne '') {
                    if (-not $nums.ContainsKey($s.lenRef)) { return [pscustomobject][ordered]@{ ok = $false; error = ("解包：字段 '" + $s.name + "' 的 lenFrom='" + $s.lenRef + "' 必须先解出"); truncated = $false; values = [ordered]@{}; plan = @(); consumed = 0 } }
                    $sz = [int]$nums[$s.lenRef]
                } elseif ($s.lenOf -ne '') {
                    if (-not $sizes.ContainsKey($s.lenOf)) { return [pscustomobject][ordered]@{ ok = $false; error = ("解包：字段 '" + $s.name + "' 的 lenOf='" + $s.lenOf + "' 必须先解出"); truncated = $false; values = [ordered]@{}; plan = @(); consumed = 0 } }
                    $sz = [int]$sizes[$s.lenOf]
                }
            } elseif ($s.kind -eq 'cstr') {
                $sz = $total - $consumed
                if ($sz -lt 1) { $sz = 1 }
            }
        }
        if ($sz -lt 0) { return [pscustomobject][ordered]@{ ok = $false; error = ("解包：字段 '" + $s.name + "' 长度无法确定"); truncated = $false; values = [ordered]@{}; plan = @(); consumed = 0 } }
        $step = [Math]::Min($sz, $align)
        if ($step -lt 1) { $step = 1 }
        $off = (Align-LctPrfOffset -Offset $consumed -Step $step)
        if (($off + $sz) -gt $total) {
            return [pscustomobject][ordered]@{ ok = $false; error = ("输出缓冲不足：字段 '" + $s.name + "' 需要读到第 " + ($off + $sz) + " 字节，实际只有 $total 字节"); truncated = $true; values = $values; plan = @($plan); consumed = $consumed }
        }
        $chunk = New-Object byte[] $sz
        [Array]::Copy($Buffer, $off, $chunk, 0, $sz)
        $kind = [string]$s.kind
        $v = $null
        $isNum = $false
        switch ($kind) {
            'u8' { $v = [uint64]$chunk[0]; $isNum = $true }
            'u16' { $v = [uint64][BitConverter]::ToUInt16($chunk, 0); $isNum = $true }
            'u32' { $v = [uint64][BitConverter]::ToUInt32($chunk, 0); $isNum = $true }
            'u64' { $v = [uint64][BitConverter]::ToUInt64($chunk, 0); $isNum = $true }
            'i32' { $v = [int64][BitConverter]::ToInt32($chunk, 0); $isNum = $true }
            'i64' { $v = [int64][BitConverter]::ToInt64($chunk, 0); $isNum = $true }
            'handle' { $v = [uint64][BitConverter]::ToUInt64($chunk, 0); $isNum = $true }
            'guid' {
                try { $v = ([guid]$chunk).ToString('D') } catch { $v = ConvertTo-LctPrfHex -Bytes $chunk }
            }
            'bytes' { $v = ConvertTo-LctPrfHex -Bytes $chunk }
            'cstr' {
                $end = $sz
                for ($k = 0; $k -lt $sz; $k++) { if ($chunk[$k] -eq 0) { $end = $k; break } }
                if ($end -eq 0) { $v = '' } else {
                    $sub = New-Object byte[] $end
                    [Array]::Copy($chunk, 0, $sub, 0, $end)
                    $v = [Text.Encoding]::UTF8.GetString($sub)
                }
            }
        }
        $values[$s.name] = $v
        if ($isNum) { $nums[$s.name] = $v }
        $sizes[$s.name] = $sz
        $null = $plan.Add([pscustomobject][ordered]@{ name = $s.name; kind = $kind; offset = $off; size = $sz; value = $v })
        $consumed = $off + $sz
    }
    return [pscustomobject][ordered]@{ ok = $true; error = ''; truncated = $false; values = $values; plan = @($plan); consumed = $consumed }
}

function Get-LctPrfSyntheticValue {
    # 沙盒自检用的合成值（确定性；只用于内存里跑一遍，不碰设备）
    param($Spec, $RefLengths = $null)
    $kind = [string]$Spec.kind
    if ($kind -eq 'u8') { return 17 }
    if ($kind -eq 'u16') { return 4370 }
    if ($kind -eq 'u32') { return 287454020 }
    if ($kind -eq 'u64') { return [uint64]'0x1122334455667788' }
    if ($kind -eq 'i32') { return -2000000000 }
    if ($kind -eq 'i64') { return -2000000000000000 }
    if ($kind -eq 'handle') { return [uint64]'0x1122334455667788' }
    if ($kind -eq 'guid') { return '11223344-5566-7788-99aa-bbccddeeff00' }
    if ($kind -eq 'cstr') { return 'lct' }
    if ($kind -eq 'bytes') {
        $n = 0
        if ($Spec.fixed) { $n = [int]$Spec.len }
        else { $n = 4 }
        if ($n -lt 1) { $n = 1 }
        $parts = New-Object System.Collections.ArrayList
        for ($i = 0; $i -lt $n; $i++) { $null = $parts.Add(('{0:x2}' -f ($i + 1))) }
        return ($parts -join '')
    }
    return 0
}

function Get-LctPrfSyntheticSet {
    # 为字段表生成一套可打包的合成值；被 lenFrom 引用的字段给一个「像长度」的值
    param($Fields)
    $specs = New-Object System.Collections.ArrayList
    foreach ($f in @($Fields)) { $null = $specs.Add((ConvertTo-LctPrfFieldSpec -Field $f)) }
    $lenFromRefs = @{}
    foreach ($s in @($specs)) { if ($s.ok -and $s.lenRef -ne '') { $lenFromRefs[$s.lenRef] = $true } }
    $set = @{}
    foreach ($s in @($specs)) {
        if (-not $s.ok) { continue }
        if ($lenFromRefs.ContainsKey($s.name)) { $set[$s.name] = 4 }
        else { $set[$s.name] = Get-LctPrfSyntheticValue -Spec $s }
    }
    # 第二遍：bytes(lenFrom/lenOf) 的字节长度必须与字段实际大小一致，否则沙盒会把自己误报成失败
    foreach ($s in @($specs)) {
        if (-not $s.ok -or $s.kind -ne 'bytes' -or $s.fixed) { continue }
        $need = 4
        if ($s.lenOf -ne '') {
            foreach ($r in @($specs)) { if ($r.ok -and $r.name -eq $s.lenOf -and [int]$r.size -gt 0) { $need = [int]$r.size } }
        } elseif ($s.lenRef -ne '' -and $set.ContainsKey($s.lenRef)) {
            $nv = ConvertTo-LctPrfUInt64 -Value $set[$s.lenRef]
            if ($null -ne $nv -and $nv -ge 1 -and $nv -le 64) { $need = [int]$nv }
        }
        if ($need -lt 1) { $need = 1 }
        $parts2 = New-Object System.Collections.ArrayList
        for ($i = 0; $i -lt $need; $i++) { $null = $parts2.Add(('{0:x2}' -f ($i + 1))) }
        $set[$s.name] = ($parts2 -join '')
    }
    return $set
}

function Invoke-LctPrfSandbox {
    # 内存沙盒：把 in/out 各打包解包一遍（不碰设备）。out 用「打包→解包→比对」验证解包器。
    param($Profile, [int]$MaxActions = 32)
    $checks = New-Object System.Collections.ArrayList
    $actions = Get-LctPrfProp -Bag $Profile -Name 'actions'
    if ($null -eq $actions -or $actions -isnot [System.Collections.IDictionary]) {
        $null = $checks.Add([pscustomobject][ordered]@{ name = 'sandbox.actions'; passed = $false; detail = 'actions 不是对象，无法沙盒自检' })
        return [pscustomobject][ordered]@{ passed = $false; checks = @($checks); actionCount = 0 }
    }
    $layout = Get-LctPrfProp -Bag $Profile -Name 'layout'
    $names = @($actions.Keys | Sort-Object)
    $n = 0
    foreach ($an in $names) {
        if ($n -ge $MaxActions) { break }
        $n++
        $act = $actions[$an]
        $inFields = @(Get-LctPrfProp -Bag $act -Name 'in' -Default @())
        $outFields = @(Get-LctPrfProp -Bag $act -Name 'out' -Default @())
        $inSet = Get-LctPrfSyntheticSet -Fields $inFields
        $p = ConvertTo-LctPrfBuffer -Fields $inFields -Layout $layout -Values $inSet
        if ($inFields.Count -eq 0) { $p = [pscustomobject][ordered]@{ ok = $true; error = ''; bytes = (New-Object byte[] 0); size = 0; plan = @() } }
        $null = $checks.Add([pscustomobject][ordered]@{
                name   = ('sandbox.pack.in[' + $an + ']')
                passed = [bool]$p.ok
                detail = $(if ($p.ok) { ('size=' + $p.size + ' hex=' + (ConvertTo-LctPrfHex -Bytes $p.bytes)) } else { [string]$p.error })
            })
        if ($outFields.Count -gt 0) {
            $outSet = Get-LctPrfSyntheticSet -Fields $outFields
            $po = ConvertTo-LctPrfBuffer -Fields $outFields -Layout $layout -Values $outSet
            if (-not $po.ok) {
                $null = $checks.Add([pscustomobject][ordered]@{ name = ('sandbox.roundtrip.out[' + $an + ']'); passed = $false; detail = ('out 打包失败: ' + $po.error) })
            } else {
                $un = ConvertFrom-LctPrfBuffer -Fields $outFields -Layout $layout -Buffer $po.bytes -Length $po.size
                $bad = New-Object System.Collections.ArrayList
                if (-not $un.ok) { $null = $bad.Add('解包失败: ' + $un.error) }
                else {
                    foreach ($k in @($outSet.Keys)) {
                        $want = $outSet[$k]
                        $got = $null
                        if ($un.values.Contains($k)) { $got = $un.values[$k] }
                        $same = $false
                        if ($null -ne $got) {
                            if ($got -is [string] -and $want -is [string]) { $same = ($got -ieq $want) }
                            else {
                                $a = ConvertTo-LctPrfUInt64 -Value $got
                                $b = ConvertTo-LctPrfUInt64 -Value $want
                                if ($null -ne $a -and $null -ne $b) { $same = ($a -eq $b) }
                                else { $same = ([string]$got -eq [string]$want) }
                            }
                        }
                        if (-not $same) { $null = $bad.Add(($k + ': 期望 ' + [string]$want + ' 实际 ' + [string]$got)) }
                    }
                }
                $null = $checks.Add([pscustomobject][ordered]@{
                        name   = ('sandbox.roundtrip.out[' + $an + ']')
                        passed = (@($bad).Count -eq 0)
                        detail = $(if (@($bad).Count -eq 0) { ('size=' + $po.size + ' hex=' + (ConvertTo-LctPrfHex -Bytes $po.bytes) + ' 解包回读一致') } else { (@($bad) -join ' / ') })
                    })
            }
        }
    }
    $failed = 0
    foreach ($c in @($checks)) { if (-not $c.passed) { $failed++ } }
    return [pscustomobject][ordered]@{ passed = ($failed -eq 0); checks = @($checks); actionCount = $n }
}

function Get-LctPrfFieldSpecLoop {
    # 供 schema 校验/沙盒按同一套规则遍历字段表（避免重复实现）
    param($Fields)
    $list = New-Object System.Collections.ArrayList
    foreach ($f in @($Fields)) { $null = $list.Add((ConvertTo-LctPrfFieldSpec -Field $f)) }
    return @($list)
}
#endregion

#region 私有：schema 校验（纯数据检查：字段/类型/ioctl/risk/layout + 可执行代码守卫）
function Get-LctPrfAllStrings {
    # 递归收集 profile 里所有字符串（键与值）——用于「纯数据」守卫
    param($Value, [string]$Path = '$', [int]$Depth = 0)
    $out = New-Object System.Collections.ArrayList
    if ($null -eq $Value -or $Depth -gt 12) { return @($out) }
    if ($Value -is [string]) {
        if (([string]$Value).Trim() -ne '') { $null = $out.Add([pscustomobject][ordered]@{ path = $Path; text = [string]$Value }) }
        return @($out)
    }
    if ($Value -is [System.Collections.IDictionary]) {
        foreach ($k in @($Value.Keys)) {
            $sub = (Get-LctPrfAllStrings -Value $Value[$k] -Path ($Path + '.' + [string]$k) -Depth ($Depth + 1))
            foreach ($x in @($sub)) { $null = $out.Add($x) }
        }
        return @($out)
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $i = 0
        foreach ($item in $Value) {
            $sub = (Get-LctPrfAllStrings -Value $item -Path ($Path + '[' + $i + ']') -Depth ($Depth + 1))
            foreach ($x in @($sub)) { $null = $out.Add($x) }
            $i++
        }
        return @($out)
    }
    return @($out)
}

function Test-LctPrfProfileSchema {
    # profile 纯数据 schema 校验（**不做文件指纹比对**：那部分在 Test-LctDriverProfile 里）
    param($Profile, [string]$ProfilePath = '', [string]$ExpectedId = '')
    $errors = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $info = [ordered]@{
        id = ''; kind = ''; engineApi = 0; fileName = ''; sha256 = ''; sha256AnyOf = @()
        strategy = ''; riskLevel = ''; method = 'buffered'; align = 0; endian = ''; actionCount = 0
        actions = @(); serviceNameHint = ''; interfaceGuid = ''; candidates = @()
    }
    if ($null -eq $Profile -or $Profile -isnot [System.Collections.IDictionary]) {
        $null = $errors.Add('profile 必须是 JSON 对象（顶层是 {…}）')
        return [pscustomobject][ordered]@{ ok = $false; errors = @($errors); warnings = @($warnings); info = [pscustomobject]$info }
    }
    # ---- id / kind / engineApi ----
    $id = [string](Get-LctPrfProp -Bag $Profile -Name 'id' -Default '')
    $info.id = $id
    if ($id -eq '') { $null = $errors.Add('缺 profile.id（必填，用于 -Profile <id> 引用）') }
    elseif ($id -notmatch '^[A-Za-z0-9._\-]{1,128}$') { $null = $errors.Add("profile.id '$id' 非法（只允许字母/数字/点/下划线/连字符，长度 1..128）") }
    elseif ($ExpectedId -ne '' -and $id -ne $ExpectedId) { $null = $errors.Add("profile.id '$id' 与请求的 id '$ExpectedId' 不一致") }
    $kind = [string](Get-LctPrfProp -Bag $Profile -Name 'kind' -Default '')
    $info.kind = $kind
    if ($kind -eq '') { $null = $errors.Add('缺 profile.kind（必须为 ''driver-profile''）') }
    elseif ($kind -ne 'driver-profile') { $null = $errors.Add("profile.kind='$kind' 不是 'driver-profile'（本引擎只接受驱动适配描述）") }
    $api = ConvertTo-LctPrfUInt64 -Value (Get-LctPrfProp -Bag $Profile -Name 'engineApi')
    if ($null -eq $api) { $null = $errors.Add('缺 profile.engineApi（整数，本版支持 1..2）') }
    elseif ($api -lt 1 -or $api -gt 2) { $null = $errors.Add("profile.engineApi=$api 不受支持（本版只支持 1..2）") }
    else { $info.engineApi = [int]$api }
    # ---- target ----
    $target = Get-LctPrfProp -Bag $Profile -Name 'target'
    if ($null -eq $target -or $target -isnot [System.Collections.IDictionary]) {
        $null = $errors.Add('缺 target 对象（至少要 { "sha256": "<.sys 指纹>" }）')
    } else {
        $sha = [string](Get-LctPrfProp -Bag $target -Name 'sha256' -Default '')
        $info.fileName = [string](Get-LctPrfProp -Bag $target -Name 'fileName' -Default '')
        $anyOf = @(Get-LctPrfProp -Bag $target -Name 'sha256AnyOf' -Default @())
        if ($sha -eq '' -and $anyOf.Count -eq 0) {
            $null = $errors.Add('缺 target.sha256（必填：.sys 的 SHA-256 指纹；可用 sha256AnyOf[] 给多个版本）')
        }
        if ($sha -ne '') {
            if ($sha -notmatch '^[0-9a-fA-F]{64}$') { $null = $errors.Add("target.sha256 不是 64 位十六进制: '$sha'") }
            else { $info.sha256 = $sha.ToLower() }
        }
        $i2 = 0
        foreach ($a in $anyOf) {
            $i2++
            $t = [string]$a
            if ($t -notmatch '^[0-9a-fA-F]{64}$') { $null = $errors.Add("target.sha256AnyOf[$i2] 不是 64 位十六进制: '$t'") }
            else { $info.sha256AnyOf += $t.ToLower() }
        }
        if ($info.fileName -eq '') { $null = $warnings.Add('target.fileName 为空：指纹校验/路径解析只能靠 locate.serviceNameHint 或显式 -Path') }
        elseif ($info.fileName -notmatch '(?i)\.sys$') { $null = $warnings.Add("target.fileName '$($info.fileName)' 不是 .sys 结尾（非驱动文件？）") }
        foreach ($k in @($target.Keys)) {
            if (@('sha256', 'sha256AnyOf', 'fileName') -notcontains [string]$k) { $null = $warnings.Add("target 里有引擎不认识的键 '$k'（会被忽略）") }
        }
    }
    # ---- locate ----
    $locate = Get-LctPrfProp -Bag $Profile -Name 'locate'
    if ($null -eq $locate -or $locate -isnot [System.Collections.IDictionary]) {
        $null = $errors.Add('缺 locate 对象（如 { "strategy": "symlink", "candidates": ["\??\RTCore64"] }）')
    } else {
        $strategy = [string](Get-LctPrfProp -Bag $locate -Name 'strategy' -Default '')
        $info.strategy = $strategy
        if ($strategy -eq '') { $null = $errors.Add('缺 locate.strategy（symlink | interfaceGuid | serviceImagePath）') }
        elseif ($script:LctPrfStrategies -notcontains $strategy) { $null = $errors.Add("locate.strategy='$strategy' 非法（可选 " + ($script:LctPrfStrategies -join ' | ') + '）') }
        $cands = @(Get-LctPrfProp -Bag $locate -Name 'candidates' -Default @())
        $info.candidates = $cands
        foreach ($c in $cands) { if ([string]::IsNullOrWhiteSpace([string]$c)) { $null = $errors.Add('locate.candidates 里有空字符串') } }
        $ig = [string](Get-LctPrfProp -Bag $locate -Name 'interfaceGuid' -Default '')
        $info.interfaceGuid = $ig
        $info.serviceNameHint = [string](Get-LctPrfProp -Bag $locate -Name 'serviceNameHint' -Default '')
        if ($strategy -eq 'symlink' -and $cands.Count -eq 0) { $null = $errors.Add('locate.strategy=symlink 时 candidates 不能为空（至少给一个符号链接候选，如 \\??\\X）') }
        if ($strategy -eq 'interfaceGuid') {
            if ($ig -eq '') { $null = $errors.Add('locate.strategy=interfaceGuid 时必须给 locate.interfaceGuid') }
            elseif ($ig -notmatch '^\{?[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\}?$') { $null = $errors.Add("locate.interfaceGuid 不是合法 GUID: '$ig'") }
        }
        if ($strategy -eq 'serviceImagePath' -and $info.serviceNameHint -eq '') { $null = $errors.Add('locate.strategy=serviceImagePath 时必须给 locate.serviceNameHint（服务名）') }
        foreach ($k in @($locate.Keys)) {
            if (@('strategy', 'candidates', 'interfaceGuid', 'serviceNameHint', 'openAccess', 'notes') -notcontains [string]$k) { $null = $warnings.Add("locate 里有引擎不认识的键 '$k'（会被忽略）") }
        }
    }
    # ---- actions ----
    $actions = Get-LctPrfProp -Bag $Profile -Name 'actions'
    if ($null -eq $actions -or $actions -isnot [System.Collections.IDictionary]) {
        $null = $errors.Add('缺 actions 对象（至少要一个动作，如 "kread": { "ioctl": "0x80002048", "in": [...], "out": [...] }）')
    } elseif (@($actions.Keys).Count -eq 0) {
        $null = $errors.Add('actions 为空：空 actions 的 profile 不能执行，也不能当作可用 profile（静态草案请走 driver.profile.draft）')
    } else {
        $names = New-Object System.Collections.ArrayList
        foreach ($an in @($actions.Keys)) {
            $aname = [string]$an
            $act = $actions[$an]
            $where = ("actions['" + $aname + "'].")
            if ($aname -notmatch '^[A-Za-z_][A-Za-z0-9_.\-]{0,63}$') { $null = $errors.Add("动作名 '$aname' 非法（字母/数字/下划线/点/连字符，且不以数字开头）") }
            if ($null -eq $act -or $act -isnot [System.Collections.IDictionary]) { $null = $errors.Add($where + '必须是对象'); continue }
            $null = $names.Add($aname)
            $kindA = [string](Get-LctPrfProp -Bag $act -Name 'kind' -Default '')
            if ($kindA -ne '' -and ($script:LctPrfActionKinds -notcontains $kindA)) { $null = $errors.Add($where + "kind='$kindA' 非法（可选 " + ($script:LctPrfActionKinds -join ' | ') + '）') }
            $rc = [string](Get-LctPrfProp -Bag $act -Name 'riskCode' -Default '')
            $ioctl = [string](Get-LctPrfProp -Bag $act -Name 'ioctl' -Default '')
            if ($ioctl -eq '') {
                if ($kindA -ne 'blindscan') { $null = $errors.Add($where + '缺 ioctl（0x 开头的十六进制；只有 kind=blindscan 才允许缺省）') }
            } elseif ($ioctl -notmatch '^0x[0-9a-fA-F]{1,8}$') {
                $null = $errors.Add($where + "ioctl='$ioctl' 非法：必须是 0x 开头的十六进制（1..8 位）")
            } else {
                $iv = ConvertTo-LctPrfUInt64 -Value $ioctl
                if ($null -eq $iv -or $iv -gt 4294967295) { $null = $errors.Add($where + "ioctl='$ioctl' 超出 32 位") }
            }
            foreach ($side in @('in', 'out')) {
                $raw = Get-LctPrfProp -Bag $act -Name $side
                if ($null -eq $raw) { continue }
                if ($raw -isnot [System.Collections.IEnumerable] -or $raw -is [string]) { $null = $errors.Add($where + $side + ' 必须是数组'); continue }
                $i = 0
                foreach ($f in @($raw)) {
                    $i++
                    $spec = ConvertTo-LctPrfFieldSpec -Field $f -Where ($where + $side + '[' + $i + '] ')
                    if (-not $spec.ok) { $null = $errors.Add($spec.error) }
                }
            }
            # lenFrom/lenOf 必须引用同一个动作里、且排在它前面的字段
            foreach ($side in @('in', 'out')) {
                $fl = @(Get-LctPrfProp -Bag $act -Name $side -Default @())
                $specs = @(Get-LctPrfFieldSpecLoop -Fields $fl)
                $before = New-Object System.Collections.ArrayList
                foreach ($s in $specs) {
                    if ($s.ok -and $s.lenRef -ne '') { if (-not ($before -contains $s.lenRef)) { $null = $errors.Add($where + $side + " 字段 '$($s.name)' 的 lenFrom='$($s.lenRef)' 必须先于它出现") } }
                    if ($s.ok -and $s.lenOf -ne '') { if (-not ($before -contains $s.lenOf)) { $null = $errors.Add($where + $side + " 字段 '$($s.name)' 的 lenOf='$($s.lenOf)' 必须先于它出现") } }
                    if ($s.ok) { $null = $before.Add($s.name) }
                }
            }
            foreach ($k in @($act.Keys)) {
                if (@('ioctl', 'in', 'out', 'kind', 'risk', 'readBack', 'notes', 'openAccess', 'blindScanFrom', 'blindScanTo', 'riskCode') -notcontains [string]$k) {
                    $null = $warnings.Add($where + "有引擎不认识的键 '$k'（会被忽略）")
                }
            }
            if (Test-LctPrfProp -Bag $act -Name 'risk') {
                $ra = Get-LctPrfProp -Bag $act -Name 'risk'
                $lv = ''
                if ($ra -is [System.Collections.IDictionary]) { $lv = [string](Get-LctPrfProp -Bag $ra -Name 'level' -Default '') }
                elseif ($ra -is [string]) { $lv = [string]$ra }
                if ($lv -ne '' -and ($script:LctPrfRisks -notcontains $lv)) { $null = $errors.Add($where + "risk.level='$lv' 非法（" + ($script:LctPrfRisks -join ' | ') + '）') }
            }
        }
        $info.actionCount = $names.Count
        $info.actions = @($names)
        if ($names.Count -eq 0) { $null = $errors.Add('actions 里没有任何动作') }
    }
    # ---- layout ----
    $layout = Get-LctPrfProp -Bag $Profile -Name 'layout'
    if ($null -eq $layout) {
        $warnings.Add('未声明 layout：默认 { method: buffered, align: 8, endian: little }') | Out-Null
        $info.method = 'buffered'; $info.align = 8; $info.endian = 'little'
    } elseif ($layout -isnot [System.Collections.IDictionary]) {
        $null = $errors.Add('layout 必须是对象')
    } else {
        $m = [string](Get-LctPrfProp -Bag $layout -Name 'method' -Default 'buffered')
        $info.method = $m
        if ($script:LctPrfMethods -notcontains $m) { $null = $errors.Add("layout.method='$m' 非法（" + ($script:LctPrfMethods -join ' | ') + '）') }
        $al = ConvertTo-LctPrfUInt64 -Value (Get-LctPrfProp -Bag $layout -Name 'align' -Default 8)
        if ($null -eq $al -or $al -lt 1 -or $al -gt 64) { $null = $errors.Add('layout.align 必须是 1..64 的整数') }
        elseif (($al -band ($al - 1)) -ne 0) { $null = $errors.Add("layout.align=$al 不是 2 的幂") }
        else { $info.align = [int]$al }
        $en = [string](Get-LctPrfProp -Bag $layout -Name 'endian' -Default 'little')
        $info.endian = $en
        if ($en -ne 'little') { $null = $errors.Add("layout.endian='$en' 不被支持：首版只支持小端（little）") }
    }
    # ---- risk ----
    $risk = Get-LctPrfProp -Bag $Profile -Name 'risk'
    if ($null -eq $risk) { $info.riskLevel = 'medium' }
    elseif ($risk -is [System.Collections.IDictionary]) {
        $lv = [string](Get-LctPrfProp -Bag $risk -Name 'level' -Default 'medium')
        $info.riskLevel = $lv
        if ($script:LctPrfRisks -notcontains $lv) { $null = $errors.Add("risk.level='$lv' 非法（" + ($script:LctPrfRisks -join ' | ') + '）') }
        if ($lv -eq 'bsod') {
            $notes = [string](Get-LctPrfProp -Bag $risk -Name 'notes' -Default '')
            if ($notes.Trim() -eq '') { $null = $warnings.Add('risk.level=bsod 却没有 risk.notes：请写清「写坏哪个参数会蓝屏」') }
        }
    } elseif ($risk -is [string]) { $info.riskLevel = [string]$risk; $null = $warnings.Add('risk 写成了字符串（建议用对象 { level, notes }）') }
    else { $null = $errors.Add('risk 必须是对象或字符串') }
    # ---- requires / handshake ----
    foreach ($k in @($Profile.Keys)) {
        if (@('id', 'kind', 'engineApi', 'target', 'locate', 'handshake', 'actions', 'layout', 'risk', 'requires', 'readBackAction', 'description', 'author', 'source', 'draft') -notcontains [string]$k) {
            $null = $warnings.Add("profile 顶层有引擎不认识的键 '$k'（会被忽略）")
        }
    }
    $hs = Get-LctPrfProp -Bag $Profile -Name 'handshake'
    if ($null -ne $hs) {
        if ($hs -isnot [System.Collections.IDictionary]) { $null = $errors.Add('handshake 必须是对象') }
        else {
            $ha = [string](Get-LctPrfProp -Bag $hs -Name 'action' -Default '')
            if ($ha -ne '' -and $null -ne $actions -and $actions -is [System.Collections.IDictionary]) {
                if (-not $actions.Contains($ha)) { $null = $errors.Add("handshake.action='$ha' 不在 actions 里（握手动作必须已声明）") }
            }
            $ex = Get-LctPrfProp -Bag $hs -Name 'expect'
            if ($null -ne $ex -and $ex -is [System.Collections.IDictionary]) {
                $ei = [string](Get-LctPrfProp -Bag $ex -Name 'ioctl' -Default '')
                if ($ei -ne '' -and $ei -notmatch '^0x[0-9a-fA-F]{1,8}$') { $null = $errors.Add("handshake.expect.ioctl 非法: '$ei'") }
                if ($ei -ne '' -and $ha -ne '' -and $null -ne $actions -and $actions.Contains($ha)) {
                    $ai = [string](Get-LctPrfProp -Bag $actions[$ha] -Name 'ioctl' -Default '')
                    if ($ai -ne '' -and ($ai.ToLower() -ne $ei.ToLower())) { $null = $errors.Add("handshake.expect.ioctl=$ei 与 actions['$ha'].ioctl=$ai 不一致") }
                }
                $mo = ConvertTo-LctPrfUInt64 -Value (Get-LctPrfProp -Bag $ex -Name 'minOutBytes' -Default 0)
                if ($null -eq $mo) { $null = $errors.Add('handshake.expect.minOutBytes 必须是非负整数') }
            }
        }
    }
    $req = Get-LctPrfProp -Bag $Profile -Name 'requires'
    if ($null -ne $req -and $req -is [System.Collections.IDictionary]) {
        $el = [string](Get-LctPrfProp -Bag $req -Name 'elevation' -Default '')
        if ($el -ne '' -and @('admin', 'system') -notcontains $el) { $null = $errors.Add("requires.elevation='$el' 非法（admin | system）") }
    }
    # ---- 静态草案守卫：needsReview=true 的草案不得当可用 profile ----
    $draftBlock = Get-LctPrfProp -Bag $Profile -Name 'draft'
    if ($null -ne $draftBlock) {
        $nr = Get-LctPrfProp -Bag $draftBlock -Name 'needsReview'
        if ($null -ne $nr -and [bool]$nr) {
            $null = $errors.Add('这是静态草案（draft.needsReview=true）：草案不是可用 profile，必须先人工确认设备名/IOCTL/输入结构并补全 actions 后另存（契约 §13.6 第 6 条）')
        }
    }
    # ---- 纯数据守卫：profile 不得含可执行代码 ----
    foreach ($s in @(Get-LctPrfAllStrings -Value $Profile)) {
        $t = [string]$s.text
        $hit = ''
        foreach ($smell in $script:LctPrfCodeSmell) { if ($t.Contains($smell)) { $hit = $smell; break } }
        if ($hit -eq '' -and $t -match $script:LctPrfCodeSmellRegex) { $hit = $Matches[0] }
        if ($hit -ne '') {
            $null = $errors.Add('profile 是纯数据，检测到疑似可执行代码片段（' + $s.path + ' 含 "' + $hit + '"）；引擎永不 eval profile 内容，此类 profile 一律拒绝')
        }
    }
    return [pscustomobject][ordered]@{
        ok = (@($errors).Count -eq 0); errors = @($errors); warnings = @($warnings); info = [pscustomobject]$info
    }
}

function Write-LctPrfValidationLog {
    param([string]$Verb, [string]$Id, [string]$Path, [bool]$Ok, $Errors, $Warnings)
    $data = [ordered]@{ id = $Id; path = $Path; ok = $Ok; errorCount = @($Errors).Count; warningCount = @($Warnings).Count; errors = @($Errors); warnings = @($Warnings) }
    $lvl = 'info'
    if (-not $Ok) { $lvl = 'warn' }
    $null = Write-LctPrfLog -Verb $Verb -Level $lvl -Message ('profile 校验 id=' + $Id + ' ok=' + $Ok) -Data $data
    return ''
}
#endregion

#region 私有：profile 来源与查找（builtin=core\driver-profiles、user=var\driver-profiles、plugin=plugins\<id>\driver-profiles）
function Get-LctPrfSourceDirs {
    param([AllowEmptyString()][string]$Source = '')
    $s = ([string]$Source).Trim().ToLower()
    $want = @()
    if ($s -eq '') { $want = @('builtin', 'user', 'plugin') } else { $want = @($s) }
    $list = New-Object System.Collections.ArrayList
    foreach ($w in $want) {
        if ($w -eq 'builtin') {
            $null = $list.Add([pscustomobject][ordered]@{ source = 'builtin'; dir = (Join-Path (Get-LctPrfToolRoot) 'core\driver-profiles') })
        } elseif ($w -eq 'user') {
            $null = $list.Add([pscustomobject][ordered]@{ source = 'user'; dir = (Join-Path (Get-LctPrfVarBase) 'driver-profiles') })
        } elseif ($w -eq 'plugin') {
            $proot = Get-LctPrfPluginRoot
            if (Test-Path -LiteralPath $proot) {
                foreach ($d in @(Get-ChildItem -LiteralPath $proot -Directory -ErrorAction SilentlyContinue | Sort-Object Name)) {
                    $null = $list.Add([pscustomobject][ordered]@{ source = ('plugin:' + $d.Name); dir = (Join-Path $d.FullName 'driver-profiles') })
                }
            }
        }
    }
    return @($list)
}

function Get-LctPrfProfileFiles {
    # 只读扫描三个来源；坏 JSON 不丢，带 parseError 报出来（禁止静默跳过）
    param([AllowEmptyString()][string]$Source = '')
    $files = New-Object System.Collections.ArrayList
    foreach ($sd in @(Get-LctPrfSourceDirs -Source $Source)) {
        if (-not (Test-Path -LiteralPath $sd.dir)) { continue }
        foreach ($f in @(Get-ChildItem -LiteralPath $sd.dir -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
            $raw = ''
            $parseError = ''
            $prof = $null
            try { $raw = [IO.File]::ReadAllText($f.FullName, [Text.Encoding]::UTF8) } catch { $parseError = $_.Exception.Message }
            if ($parseError -eq '') {
                # BOM 容错：profile 是 JSON 数据，允许带/不带 BOM（本项目的 .reg.absent / 编码事故都是 BOM 读回不一致）
                $rawBody = $raw.TrimStart([char]0xFEFF)
                if ($rawBody.Trim() -eq '') { $parseError = '文件为空' }
                else { try { $prof = ConvertTo-LctPrfPlain -Value ($rawBody | ConvertFrom-Json) } catch { $parseError = $_.Exception.Message } }
            }
            $itemId = ''
            if ($null -ne $prof) { $itemId = [string](Get-LctPrfProp -Bag $prof -Name 'id' -Default '') }
            if ($itemId -eq '') { $itemId = [IO.Path]::GetFileNameWithoutExtension($f.Name) }
            $null = $files.Add([pscustomobject][ordered]@{
                    id = $itemId; source = $sd.source; path = $f.FullName; fileName = $f.Name
                    raw = $raw; profile = $prof; parseError = $parseError
                })
        }
    }
    return @($files)
}

function Find-LctPrfProfile {
    param([string]$Id)
    $want = ([string]$Id).Trim()
    if ($want -eq '') { return [pscustomobject][ordered]@{ ok = $false; error = '缺少 profile id'; profile = $null; source = ''; path = ''; parseError = ''; id = '' } }
    $notFoundResult = [pscustomobject][ordered]@{ ok = $false; error = ''; profile = $null; source = ''; path = ''; parseError = ''; id = $want }
    $files = Get-LctPrfProfileFiles -Source ''
    $broken = $null
    foreach ($f in @($files)) {
        if ([IO.Path]::GetFileNameWithoutExtension($f.fileName) -ieq $want -and $f.parseError -ne '') { $broken = $f; continue }
        if ($f.parseError -ne '' -or $null -eq $f.profile) { continue }
        if ([string]$f.profile['id'] -ieq $want -or [IO.Path]::GetFileNameWithoutExtension($f.fileName) -ieq $want) {
            return [pscustomobject][ordered]@{ ok = $true; error = ''; profile = $f.profile; source = $f.source; path = $f.path; parseError = ''; id = [string]$f.profile['id'] }
        }
    }
    if ($null -ne $broken) {
        $notFoundResult.error = ('profile 文件存在但 JSON 解析失败: ' + $broken.path + ' -> ' + $broken.parseError)
        return $notFoundResult
    }
    $where = @()
    foreach ($sd in @(Get-LctPrfSourceDirs -Source '')) { $where += ($sd.source + '=' + $sd.dir) }
    $notFoundResult.error = ('profile 不存在: ' + $want + '（搜索范围: ' + ($where -join ' ; ') + '）')
    return $notFoundResult
}

function Get-LctPrfProfileSearchInfo {
    param()
    $rows = New-Object System.Collections.ArrayList
    foreach ($sd in @(Get-LctPrfSourceDirs -Source '')) {
        $n = -1
        if (Test-Path -LiteralPath $sd.dir) { $n = @(Get-ChildItem -LiteralPath $sd.dir -Filter '*.json' -File -ErrorAction SilentlyContinue).Count }
        $null = $rows.Add([pscustomobject][ordered]@{ source = $sd.source; dir = $sd.dir; exists = [bool](Test-Path -LiteralPath $sd.dir); jsonCount = $n })
    }
    return @($rows)
}
#endregion

#region 私有：.sys 路径解析（注册表权威 → 回退 → DriverStore 反查；全部只读）
function ConvertTo-LctPrfLocalImagePath {
    # 注册表 ImagePath 的常见形态：'\??\C:\...'、'\SystemRoot\System32\...'、'System32\...'、'"C:\... x\y.sys"'
    param([AllowEmptyString()][string]$ImagePath = '')
    $p = ([string]$ImagePath).Trim()
    if ($p.Length -gt 2 -and $p.StartsWith('"') -and $p.EndsWith('"')) { $p = $p.Substring(1, $p.Length - 2) }
    $p = $p -replace '^\\\?\?\\', ''
    if ($p -match '(?i)^\\SystemRoot\\') { $p = (Join-Path $env:SystemRoot $p.Substring(12)) }
    elseif ($p -match '(?i)^System32\\') { $p = (Join-Path $env:SystemRoot $p) }
    return $p.Trim()
}

function Get-LctPrfServiceImagePath {
    param([string]$Name)
    $keyPath = 'HKLM:\SYSTEM\CurrentControlSet\Services\' + $Name
    $o = [ordered]@{ keyPath = $keyPath; exists = $false; imagePath = ''; start = -1; type = -1; error = '' }
    try {
        if (-not (Test-Path -LiteralPath $keyPath)) { return [pscustomobject]$o }
        $o.exists = $true
        $k = Get-ItemProperty -LiteralPath $keyPath -ErrorAction Stop
        if ($null -ne $k) {
            if ($null -ne $k.PSObject.Properties['ImagePath']) { $o.imagePath = [string]$k.ImagePath }
            if ($null -ne $k.PSObject.Properties['Start']) { try { $o.start = [int]$k.Start } catch { $o.start = -1 } }
            if ($null -ne $k.PSObject.Properties['Type']) { try { $o.type = [int]$k.Type } catch { $o.type = -1 } }
        }
    } catch { $o.error = $_.Exception.Message }
    return [pscustomobject]$o
}

function Get-LctPrfDriverStoreBySha256 {
    # 只读反查：DriverStore\FileRepository 里按 SHA256 找 .sys。开销大 ⇒ 默认按文件名预过滤、有上限、可截断。
    param([string]$Sha256, [string]$FileName = '', [int]$Limit = 1500, [int]$MaxSeconds = 25)
    $o = [ordered]@{ ok = $false; found = $false; path = ''; scanned = 0; truncated = $false; note = ''; error = ''; elapsedSec = 0; candidates = @() }
    $want = ([string]$Sha256).Trim().ToLower()
    if ($want -notmatch '^[0-9a-f]{64}$') { $o.error = '按 SHA256 反查需要 64 位十六进制指纹'; return [pscustomobject]$o }
    $dsRoot = Join-Path $env:SystemRoot 'System32\DriverStore\FileRepository'
    if (-not (Test-Path -LiteralPath $dsRoot)) { $o.error = '本机没有 DriverStore\FileRepository 目录'; return [pscustomobject]$o }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $filter = '*.sys'
    if (-not [string]::IsNullOrWhiteSpace($FileName)) { $filter = '*' + [IO.Path]::GetFileNameWithoutExtension($FileName) + '*.sys'; $o.note = '已按文件名预过滤：' + $filter }
    $files = @()
    try { $files = @(Get-ChildItem -LiteralPath $dsRoot -Filter $filter -File -Recurse -ErrorAction SilentlyContinue) } catch { $o.error = $_.Exception.Message; return [pscustomobject]$o }
    if ($files.Count -gt $Limit) { $o.truncated = $true; $files = @($files[0..($Limit - 1)]) }
    foreach ($f in $files) {
        if ($sw.Elapsed.TotalSeconds -gt $MaxSeconds) { $o.truncated = $true; $o.note = ($o.note + ' 达到时间上限 ' + $MaxSeconds + 's，已停止枚举').Trim(); break }
        $o.scanned++
        $h = Get-LctPrfSha256 -Path $f.FullName
        if ($h -ne '' -and $h.ToLower() -eq $want) {
            $o.ok = $true; $o.found = $true; $o.path = $f.FullName
            $o.candidates = @($f.FullName)
            break
        }
    }
    $sw.Stop()
    $o.elapsedSec = [Math]::Round($sw.Elapsed.TotalSeconds, 2)
    if (-not $o.found -and $o.error -eq '') { $o.note = ($o.note + ' 已扫描 ' + $o.scanned + ' 个 .sys，未命中指纹').Trim() }
    return [pscustomobject]$o
}

function Resolve-LctPrfSysPath {
    # 定位 .sys：显式 -Path → profile 的 fileName（绝对/相对 profile 目录）→ 注册表 ImagePath →
    # System32\drivers\<name>.sys → 按 SHA256 去 DriverStore 反查（只读）。找不到就如实报「找不到」，不猜。
    param(
        [string]$ServiceName = '', [string]$FileName = '', [string]$ExplicitPath = '',
        [string]$ProfileDir = '', [string]$Sha256 = '', [switch]$AllowDriveStoreScan, [int]$DriveStoreLimit = 1500
    )
    $attempts = New-Object System.Collections.ArrayList
    $notes = New-Object System.Collections.ArrayList
    $sysDrivers = Join-Path $env:SystemRoot 'System32\drivers'
    $cands = New-Object System.Collections.ArrayList
    if (-not [string]::IsNullOrWhiteSpace($ExplicitPath)) { $null = $cands.Add([pscustomobject]@{ source = 'explicit'; path = $ExplicitPath }) }
    if (-not [string]::IsNullOrWhiteSpace($FileName)) {
        if ([IO.Path]::IsPathRooted($FileName)) { $null = $cands.Add([pscustomobject]@{ source = 'targetFileName(absolute)'; path = $FileName }) }
        if (-not [string]::IsNullOrWhiteSpace($ProfileDir)) { $null = $cands.Add([pscustomobject]@{ source = 'targetFileName(next to profile)'; path = (Join-Path $ProfileDir $FileName) }) }
    }
    $reg = $null
    if (-not [string]::IsNullOrWhiteSpace($ServiceName)) {
        $reg = Get-LctPrfServiceImagePath -Name $ServiceName
        if ($reg.exists) {
            if (-not [string]::IsNullOrWhiteSpace($reg.imagePath)) {
                $null = $cands.Add([pscustomobject]@{ source = 'registryImagePath'; path = (ConvertTo-LctPrfLocalImagePath -ImagePath $reg.imagePath) })
            } else { $null = $notes.Add(('服务 ' + $ServiceName + ' 的 ImagePath 为空 ⇒ 按约定回退到 System32\drivers\<name>.sys')) }
        } else { $null = $notes.Add(('注册表里没有服务 ' + $ServiceName + '（HKLM\SYSTEM\CurrentControlSet\Services\' + $ServiceName + '）')) }
        $null = $cands.Add([pscustomobject]@{ source = 'driversDirByServiceName'; path = (Join-Path $sysDrivers ($ServiceName + '.sys')) })
    }
    if (-not [string]::IsNullOrWhiteSpace($FileName)) { $null = $cands.Add([pscustomobject]@{ source = 'driversDirByFileName'; path = (Join-Path $sysDrivers ([IO.Path]::GetFileName($FileName))) }) }
    # 样本库候选：var\samples\<FileName> 与 var\samples\*.sys（按 SHA256 精确匹配）
    # 这样「samples.get 拿到文件」之后，ctl.send 不用再让人手动指路。
    $sampleDir = ''
    try { $sampleDir = Join-Path (Get-LctVarDir) 'samples' } catch { $sampleDir = '' }
    if ($sampleDir -ne '' -and (Test-Path -LiteralPath $sampleDir)) {
        if (-not [string]::IsNullOrWhiteSpace($FileName)) {
            $null = $cands.Add([pscustomobject]@{ source = 'sampleStoreByFileName'; path = (Join-Path $sampleDir ([IO.Path]::GetFileName($FileName))) })
        }
        if ($Sha256 -match '^[0-9a-fA-F]{64}$') {
            foreach ($sf in @(Get-ChildItem -LiteralPath $sampleDir -Filter '*.sys' -File -ErrorAction SilentlyContinue)) {
                $sh = ''
                try { $sh = Get-LctPrfSha256 -Path $sf.FullName } catch { $sh = '' }
                if ($sh -ieq $Sha256) {
                    $null = $cands.Add([pscustomobject]@{ source = 'sampleStoreBySha256'; path = $sf.FullName })
                    break
                }
            }
        }
    }
    foreach ($c in @($cands)) {
        $p = [string]$c.path
        $exists = $false
        if (-not [string]::IsNullOrWhiteSpace($p)) { try { $exists = [bool](Test-Path -LiteralPath $p -PathType Leaf) } catch { $exists = $false } }
        $null = $attempts.Add([pscustomobject][ordered]@{ source = $c.source; path = $p; exists = $exists })
        if ($exists) {
            return [pscustomobject][ordered]@{
                ok = $true; path = $p; exists = $true; resolution = $c.source; attempts = @($attempts); notes = @($notes); sha256 = (Get-LctPrfSha256 -Path $p)
                service = $reg; error = ''
            }
        }
    }
    $ds = $null
    if ($AllowDriveStoreScan -and $Sha256 -match '^[0-9a-fA-F]{64}$') {
        $ds = Get-LctPrfDriverStoreBySha256 -Sha256 $Sha256 -FileName $FileName -Limit $DriveStoreLimit
        $null = $attempts.Add([pscustomobject][ordered]@{ source = 'driverStoreBySha256'; path = $ds.path; exists = [bool]$ds.found })
        if ($ds.found) {
            return [pscustomobject][ordered]@{
                ok = $true; path = $ds.path; exists = $true; resolution = 'driverStoreBySha256'; attempts = @($attempts); notes = @($notes); sha256 = (Get-LctPrfSha256 -Path $ds.path)
                service = $reg; error = ''; driverStore = $ds
            }
        }
        if ($ds.note -ne '') { $null = $notes.Add('DriverStore 反查: ' + $ds.note) }
        if ($ds.error -ne '') { $null = $notes.Add('DriverStore 反查失败: ' + $ds.error) }
    }
    return [pscustomobject][ordered]@{
        ok = $false; path = ''; exists = $false; resolution = 'none'; attempts = @($attempts); notes = @($notes); sha256 = ''
        service = $reg; driverStore = $ds
        error = ('无法定位 .sys：' + [string]$ServiceName + [string]$FileName + ' 的所有候选路径都不存在（注册表 ImagePath 与回退路径都试过）。可用 -Path 显式指定，或先用 driver.devices -Name <service> 确认服务名')
    }
}
#endregion

#region 私有：PE 静态解析（自己读 DOS/NT/节表/导入表，不依赖外部工具；全部只读）
function Get-LctPrfLatin1Encoding {
    param()
    if ($null -eq $script:LctPrfLatin1) { $script:LctPrfLatin1 = [Text.Encoding]::GetEncoding(28591) }
    return $script:LctPrfLatin1
}

function Get-LctPrfLatin1 {
    param([byte[]]$Bytes)
    if ($null -eq $Bytes -or $Bytes.Length -eq 0) { return '' }
    return (Get-LctPrfLatin1Encoding).GetString($Bytes)
}

function Read-LctPrfU16 {
    param([byte[]]$Image, [int]$Offset)
    if ($null -eq $Image -or $Offset -lt 0 -or ($Offset + 2) -gt $Image.Length) { return $null }
    return [uint16][BitConverter]::ToUInt16($Image, $Offset)
}

function Read-LctPrfU32 {
    param([byte[]]$Image, [int]$Offset)
    if ($null -eq $Image -or $Offset -lt 0 -or ($Offset + 4) -gt $Image.Length) { return $null }
    return [uint32][BitConverter]::ToUInt32($Image, $Offset)
}

function Read-LctPrfU64 {
    param([byte[]]$Image, [int]$Offset)
    if ($null -eq $Image -or $Offset -lt 0 -or ($Offset + 8) -gt $Image.Length) { return $null }
    return [uint64][BitConverter]::ToUInt64($Image, $Offset)
}

function Read-LctPrfAsciiZ {
    param([byte[]]$Image, [int]$Offset, [int]$Max = 512)
    if ($null -eq $Image -or $Offset -lt 0 -or $Offset -ge $Image.Length) { return '' }
    $sb = New-Object System.Text.StringBuilder
    $i = $Offset
    $n = 0
    while ($i -lt $Image.Length -and $n -lt $Max) {
        $b = [int]$Image[$i]
        if ($b -eq 0) { break }
        if ($b -ge 32 -and $b -le 126) { $null = $sb.Append([char]$b) } else { $null = $sb.Append('.') }
        $i++
        $n++
    }
    return [string]$sb.ToString()
}

function ConvertFrom-LctPrfRvaToOffset {
    param($Sections, [uint32]$Rva)
    if ($null -eq $Sections) { return -1 }
    foreach ($s in @($Sections)) {
        if ($Rva -ge [uint32]$s.va -and $Rva -lt ([uint32]$s.va + [uint32]$s.vsize)) { return ([int]$s.raw + ([int]$Rva - [int]$s.va)) }
    }
    return -1
}

function ConvertFrom-LctPrfOffsetToRva {
    param($Sections, [int]$Offset)
    if ($null -eq $Sections -or $Offset -lt 0) { return -1 }
    foreach ($s in @($Sections)) {
        if ([int]$s.rawsize -le 0) { continue }
        if ($Offset -ge [int]$s.raw -and $Offset -lt ([int]$s.raw + [int]$s.rawsize)) { return ([int]$s.va + ($Offset - [int]$s.raw)) }
    }
    return -1
}

function Get-LctPrfMachineName {
    param([uint16]$Machine)
    if ($Machine -eq 0x014C) { return 'x86' }
    if ($Machine -eq 0x8664) { return 'x64' }
    if ($Machine -eq 0xAA64) { return 'arm64' }
    if ($Machine -eq 0x01C0) { return 'arm' }
    return ('unknown(0x' + ('{0:X}' -f $Machine) + ')')
}

function Get-LctPrfImportWatchList {
    param()
    return @('IoCreateDevice', 'IoCreateDeviceSecure', 'IoCreateSymbolicLink', 'IoCreateSymbolicLink2', 'IoDeleteSymbolicLink',
        'IoDeleteDevice', 'IofCompleteRequest', 'RtlInitUnicodeString', 'ExAllocatePoolWithTag', 'ExFreePoolWithTag',
        'MmCopyVirtualMemory', 'MmCopyMemory', 'MmMapIoSpace', 'MmUnmapIoSpace', 'MmMapLockedPagesSpecifyCache',
        'MmProbeAndLockPages', 'ZwOpenProcess', 'ZwOpenProcessTokenEx', 'ZwQuerySystemInformation', 'ZwProtectVirtualMemory',
        'ZwReadVirtualMemory', 'ZwWriteVirtualMemory', 'PsLookupProcessByProcessId', 'PsGetCurrentProcess',
        'ObReferenceObjectByHandle', 'KeStackAttachProcess', 'KeUnstackDetachProcess', 'KeBugCheckEx', 'DbgPrint',
        '__C_specific_handler', 'KiAttachProcess')
}

function Get-LctPrfPeImage {
    # 静态 PE 解析 + 证据抽取（设备名候选 / IOCTL 候选 / 输入大小提示）。全部只读，不执行任何代码。
    param([string]$Path, [int]$MaxBytes = 67108864)
    $o = [ordered]@{
        ok = $false; error = ''; path = $Path; sizeBytes = 0; sha256 = ''
        machine = 0; machineName = ''; peKind = ''; numberOfSections = 0; timestamp = 0; subsystem = 0
        imageBase = [uint64]0; entryPoint = 0; sections = @(); imports = @(); importedNames = @(); importsOfInterest = @()
        asciiStringCount = 0; wideStringCount = 0; deviceNameCandidates = @(); candidatesFound = 0
        ioctlCandidates = @(); ioctlCandidateCount = 0; ioctlCandidatesMethod = 'heuristic-cmp'; ioctlCandidatesReliability = 'n/a'; ioctlScanTruncated = $false; inputSizeHints = @()
        scanMethods = @(); notes = (New-Object System.Collections.ArrayList)
    }
    if ([string]::IsNullOrWhiteSpace($Path)) { $o.error = '缺少路径'; return [pscustomobject]$o }
    $img = $null
    try {
        $fi = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if ($fi.PSIsContainer) { $o.error = '这是一个目录，不是文件'; return [pscustomobject]$o }
        if ($fi.Length -le 0) { $o.error = '文件长度为 0'; return [pscustomobject]$o }
        if ($fi.Length -gt $MaxBytes) { $o.error = ('文件太大（' + $fi.Length + ' 字节 > 上限 ' + $MaxBytes + '），拒绝静态解析'); return [pscustomobject]$o }
        $o.sizeBytes = [long]$fi.Length
        $o.sha256 = Get-LctPrfSha256 -Path $Path
        $img = [IO.File]::ReadAllBytes($fi.FullName)
    } catch { $o.error = '读文件失败: ' + $_.Exception.Message; return [pscustomobject]$o }
    if ($img.Length -lt 64) { $o.error = '文件太小，不是 PE 映像'; return [pscustomobject]$o }
    if ([int]$img[0] -ne 0x4D -or [int]$img[1] -ne 0x5A) { $o.error = '不是 PE 映像：DOS 头缺 MZ'; return [pscustomobject]$o }
    $eLfanew = Read-LctPrfU32 -Image $img -Offset 0x3C
    if ($null -eq $eLfanew -or $eLfanew -le 0 -or ($eLfanew + 24) -gt $img.Length) { $o.error = 'PE 头偏移非法（e_lfanew 越界）'; return [pscustomobject]$o }
    $peOff = [int]$eLfanew
    if ([int]$img[$peOff] -ne 0x50 -or [int]$img[$peOff + 1] -ne 0x45 -or [int]$img[$peOff + 2] -ne 0 -or [int]$img[$peOff + 3] -ne 0) { $o.error = '不是 PE 映像：PE\0\0 签名不匹配'; return [pscustomobject]$o }
    # COFF 头
    $machine = Read-LctPrfU16 -Image $img -Offset ($peOff + 4)
    $nsec = Read-LctPrfU16 -Image $img -Offset ($peOff + 6)
    $tstamp = Read-LctPrfU32 -Image $img -Offset ($peOff + 8)
    $optSize = Read-LctPrfU16 -Image $img -Offset ($peOff + 20)
    $o.machine = [int]$machine
    $o.machineName = Get-LctPrfMachineName -Machine $machine
    $o.numberOfSections = [int]$nsec
    $o.timestamp = [uint32]$tstamp
    $optOff = $peOff + 24
    if ($optSize -lt 2 -or ($optOff + $optSize) -gt $img.Length) { $o.error = '可选头越界'; return [pscustomobject]$o }
    $magic = Read-LctPrfU16 -Image $img -Offset $optOff
    $is64 = ($magic -eq 0x20B)
    if ($magic -eq 0x10B) { $o.peKind = 'PE32' } elseif ($is64) { $o.peKind = 'PE32+' } else { $o.error = ('可选头 magic 未知: 0x' + ('{0:X}' -f $magic)); return [pscustomobject]$o }
    $o.entryPoint = [uint32](Read-LctPrfU32 -Image $img -Offset ($optOff + 16))
    $o.imageBase = [uint64](Read-LctPrfU32 -Image $img -Offset ($optOff + 28))
    if ($is64) { $o.imageBase = [uint64](Read-LctPrfU64 -Image $img -Offset ($optOff + 24)) }
    $o.subsystem = [int](Read-LctPrfU16 -Image $img -Offset ($optOff + 68))
    # 数据目录
    $ddCount = 0
    $ddOff = 0
    if ($is64) { $ddCount = [int](Read-LctPrfU32 -Image $img -Offset ($optOff + 108)); $ddOff = $optOff + 112 }
    else { $ddCount = [int](Read-LctPrfU32 -Image $img -Offset ($optOff + 92)); $ddOff = $optOff + 96 }
    $importRva = [uint32]0
    if ($ddCount -ge 2) { $importRva = [uint32](Read-LctPrfU32 -Image $img -Offset ($ddOff + 8)) }
    # 节表
    $secOff = $optOff + $optSize
    $sections = New-Object System.Collections.ArrayList
    for ($si = 0; $si -lt [int]$nsec; $si++) {
        $so = $secOff + ($si * 40)
        if (($so + 40) -gt $img.Length) { break }
        $nm = Read-LctPrfAsciiZ -Image $img -Offset $so -Max 8
        $vsize = [uint32](Read-LctPrfU32 -Image $img -Offset ($so + 8))
        $va = [uint32](Read-LctPrfU32 -Image $img -Offset ($so + 12))
        $rsize = [uint32](Read-LctPrfU32 -Image $img -Offset ($so + 16))
        $raw = [uint32](Read-LctPrfU32 -Image $img -Offset ($so + 20))
        $chars = [uint32](Read-LctPrfU32 -Image $img -Offset ($so + 36))
        $null = $sections.Add([pscustomobject][ordered]@{ name = $nm; va = $va; vsize = $vsize; raw = $raw; rawsize = $rsize; chars = $chars })
    }
    $o.sections = @($sections)
    # 导入表
    $imports = New-Object System.Collections.ArrayList
    $impNames = New-Object System.Collections.ArrayList
    if ($importRva -gt 0) {
        $descOff = ConvertFrom-LctPrfRvaToOffset -Sections $sections -Rva $importRva
        if ($descOff -ge 0) {
            for ($di = 0; $di -lt 256; $di++) {
                $do = $descOff + ($di * 20)
                if (($do + 20) -gt $img.Length) { break }
                $oft = [uint32](Read-LctPrfU32 -Image $img -Offset $do)
                $nameRva = [uint32](Read-LctPrfU32 -Image $img -Offset ($do + 12))
                $ft = [uint32](Read-LctPrfU32 -Image $img -Offset ($do + 16))
                if ($oft -eq 0 -and $nameRva -eq 0 -and $ft -eq 0) { break }
                $dll = ''
                if ($nameRva -gt 0) {
                    $no = ConvertFrom-LctPrfRvaToOffset -Sections $sections -Rva $nameRva
                    if ($no -ge 0) { $dll = Read-LctPrfAsciiZ -Image $img -Offset $no -Max 260 }
                }
                if ($dll -eq '') { $dll = '(name?)' }
                $thunkRva = $oft
                if ($thunkRva -eq 0) { $thunkRva = $ft }
                $fnNames = New-Object System.Collections.ArrayList
                $to = ConvertFrom-LctPrfRvaToOffset -Sections $sections -Rva $thunkRva
                if ($to -ge 0) {
                    $step = 4
                    if ($is64) { $step = 8 }
                    for ($ti = 0; $ti -lt 4096; $ti++) {
                        $tv = [uint64]0
                        if ($is64) { $tv = [uint64](Read-LctPrfU64 -Image $img -Offset ($to + $ti * 8)) }
                        else { $tv = [uint64](Read-LctPrfU32 -Image $img -Offset ($to + $ti * 4)) }
                        if ($tv -eq 0) { break }
                        $isOrd = $false
                        if ($is64) { if (($tv -band [uint64]'0x8000000000000000') -ne 0) { $isOrd = $true } }
                        else { if (($tv -band 0x80000000) -ne 0) { $isOrd = $true } }
                        if ($isOrd) {
                            $null = $fnNames.Add('#ord' + [string]($tv -band 0xFFFF))
                            continue
                        }
                        $nn = ConvertFrom-LctPrfRvaToOffset -Sections $sections -Rva ([uint32]$tv)
                        if ($nn -ge 0) {
                            $fname = Read-LctPrfAsciiZ -Image $img -Offset ($nn + 2) -Max 260
                            $null = $fnNames.Add($fname)
                            $null = $impNames.Add($fname)
                        }
                    }
                }
                $null = $imports.Add([pscustomobject][ordered]@{ dll = $dll; functionCount = $fnNames.Count; functions = @($fnNames) })
            }
        }
    }
    $o.imports = @($imports)
    $o.importedNames = @($impNames)
    $watch = Get-LctPrfImportWatchList
    $interest = New-Object System.Collections.ArrayList
    foreach ($n in @($impNames)) {
        if ($watch -contains $n) { $null = $interest.Add($n) }
        elseif ($n -match '^(MmCopy|MmMap|Zw(Read|Write)VirtualMemory|KiAttach|KeStackAttach)' ) { $null = $interest.Add($n) }
    }
    $o.importsOfInterest = @($interest | Sort-Object -Unique)
    # ---- 字符串扫描（ASCII + UTF-16LE），只留与设备名相关的 ----
    $hay = Get-LctPrfLatin1 -Bytes $img
    $devs = New-Object System.Collections.ArrayList
    $asciiSeen = 0
    $rxAscii = [regex]'[ -~]{4,}'
    foreach ($m in $rxAscii.Matches($hay)) {
        $asciiSeen++
        if ($asciiSeen -gt 20000) { break }
        $t = [string]$m.Value
        if ($t.Length -gt 512) { continue }
        $hit = $false
        foreach ($pfx in $script:LctPrfDevPrefixes) { if ($t.Contains($pfx)) { $hit = $true; break } }
        if (-not $hit) { continue }
        $rva = ConvertFrom-LctPrfOffsetToRva -Sections $sections -Offset $m.Index
        $null = $devs.Add([pscustomobject][ordered]@{ text = $t; width = 'ascii'; fileOffset = $m.Index; rva = $rva; xrefs = 0 })
        if (@($devs).Count -ge $script:LctPrfMaxStrings) { break }
    }
    $wideSeen = 0
    $rxWide = [regex]'(?:[\x20-\x7E]\x00){4,}'
    foreach ($m in $rxWide.Matches($hay)) {
        $wideSeen++
        if ($wideSeen -gt 20000) { break }
        $rawText = $m.Value
        $chars = New-Object System.Text.StringBuilder
        for ($k = 0; $k -lt $rawText.Length; $k += 2) { $null = $chars.Append($rawText[$k]) }
        $t = [string]$chars.ToString()
        if ($t.Length -gt 512) { continue }
        $hit = $false
        foreach ($pfx in $script:LctPrfDevPrefixes) { if ($t.Contains($pfx)) { $hit = $true; break } }
        if (-not $hit) { continue }
        $rva = ConvertFrom-LctPrfOffsetToRva -Sections $sections -Offset $m.Index
        $null = $devs.Add([pscustomobject][ordered]@{ text = $t; width = 'utf16le'; fileOffset = $m.Index; rva = $rva; xrefs = 0 })
        if (@($devs).Count -ge $script:LctPrfMaxStrings) { break }
    }
    $o.asciiStringCount = $asciiSeen
    $o.wideStringCount = $wideSeen
    # ---- xref 证据：rip-relative lea/mov + 文件内 4/8 字节指针值 ----
    $ripTargets = @{}
    $rxRip = [regex]'[\x48\x4C][\x8D\x8B][\x05\x0D\x15\x1D\x25\x2D\x35\x3D][\s\S]{4}'
    $ripCount = 0
    foreach ($m in $rxRip.Matches($hay)) {
        if ($ripCount -gt 200000) { break }
        $ripCount++
        $disp = [BitConverter]::ToInt32($img, $m.Index + 3)
        $rvaHere = ConvertFrom-LctPrfOffsetToRva -Sections $sections -Offset $m.Index
        if ($rvaHere -lt 0) { continue }
        $target = [int64]$rvaHere + 7 + [int64]$disp
        if ($target -gt 0 -and $target -lt 2147483647) {
            $k2 = [int]$target
            if ($ripTargets.ContainsKey($k2)) { continue }
            $ripTargets[$k2] = $true
        }
    }
    $o.scanMethods = @('regex-latin1-window(u32 cmp imm32)', 'regex-rip-relative-lea+mov', 'regex-printable-strings(ascii+utf16le)')
    foreach ($d in @($devs)) {
        $c = 0
        if ([int]$d.rva -gt 0) {
            if ($ripTargets.ContainsKey([int]$d.rva)) { $c++ }
            $pat = [BitConverter]::GetBytes([uint32]$d.rva)
            $needle = Get-LctPrfLatin1 -Bytes $pat
            $idx = 0
            $hits = 0
            while ($hits -lt 16) {
                $idx = $hay.IndexOf($needle, $idx, [StringComparison]::Ordinal)
                if ($idx -lt 0) { break }
                $hits++
                $idx++
            }
            $c += $hits
            try {
                $vaBytes = [BitConverter]::GetBytes([uint64]([uint64]$o.imageBase + [uint64]$d.rva))
                $needleVa = Get-LctPrfLatin1 -Bytes $vaBytes
                $idx2 = 0
                $hits2 = 0
                while ($hits2 -lt 16) {
                    $idx2 = $hay.IndexOf($needleVa, $idx2, [StringComparison]::Ordinal)
                    if ($idx2 -lt 0) { break }
                    $hits2++
                    $idx2++
                }
                $c += $hits2
            } catch { }
        }
        $d.xrefs = $c
    }
    $o.deviceNameCandidates = @($devs)
    $o.candidatesFound = @($devs).Count
    if ($o.candidatesFound -eq 0) {
        $null = $o.notes.Add('candidatesFound=0：静态字符串扫描没找到任何 \Device\ / \??\ / \DosDevices\ / \GLOBALROOT\ 形态的设备名——这很常见（设备名可能是运行时拼接或加密的）。**不编造候选**，请人工逆向或直接问驱动作者。')
    }
    # ---- IOCTL 候选：CMP reg, imm32（Method 位与 DeviceType 位做可信度分层）----
    $rxCmp = [regex]'\x3D[\s\S]{4}|\x81[\xF8-\xFF][\s\S]{4}|\x41\x3D[\s\S]{4}|\x41\x81[\xF8-\xFF][\s\S]{4}'
    $byVal = @{}
    $totalCmp = 0
    $kept = 0
    foreach ($m in $rxCmp.Matches($hay)) {
        $totalCmp++
        $immOff = $m.Index + $m.Length - 4
        if (($immOff + 4) -gt $img.Length) { continue }
        $imm = [uint32][BitConverter]::ToUInt32($img, $immOff)
        # 注意：$imm 是 uint32（正数）。旧写法 `$high = $imm64 -band 0xF0000000` 与字面量
        # `0x80000000`（PowerShell 里是 Int32 = -2147483648）比较时符号不一致 → 永不相等，
        # 导致所有候选都掉到 possible（实测 acpi 64 个、rtcore64 6 个全是 possible，分层形同虚设）。
        # 改用高 4 位（0..15）判断，彻底绕开符号问题。
        $dtype = ($imm -shr 16) -band 0xFFFF
        $func = ($imm -shr 2) -band 0xFFF
        $meth = $imm -band 3
        $highNibble = ($imm -shr 28) -band 0xF
        $dtypeOk = (($dtype -ge 0x8000 -and $dtype -le 0xFFFF) -or ($dtype -ge 1 -and $dtype -le 0x27))
        $tier = ''
        # likely：比 IOCTL 码的标准形态（高 4 位 8/9/A/C + DeviceType 合理 + Function 非 0）
        if (($highNibble -eq 8 -or $highNibble -eq 9 -or $highNibble -eq 0xA -or $highNibble -eq 0xC) -and $dtypeOk -and $func -ne 0) { $tier = 'likely' }
        elseif ($dtypeOk -and $func -ne 0 -and $meth -ne 3) { $tier = 'possible' }
        if ($tier -eq '') { continue }
        $key = [string]$imm
        if ($byVal.ContainsKey($key)) {
            $byVal[$key].count = $byVal[$key].count + 1
            if (@($byVal[$key].fileOffsets).Count -lt 6) { $byVal[$key].fileOffsets = @($byVal[$key].fileOffsets) + $immOff }
        } else {
            if ($kept -ge $script:LctPrfMaxIoctl) { $o.ioctlScanTruncated = $true; continue }
            $kept++
            $byVal[$key] = [pscustomobject][ordered]@{
                value = $imm; hex = ('0x' + ('{0:X8}' -f $imm)); tier = $tier; count = 1; method = $meth
                methodName = @('buffered', 'in-direct', 'out-direct', 'neither')[([int]$meth)]
                methodRisky = ($meth -eq 3); deviceType = ('0x' + ('{0:X4}' -f $dtype)); function = ('0x' + ('{0:X3}' -f $func))
                fileOffsets = @($immOff); xrefHint = 'heuristic-cmp'
            }
        }
    }
    $cands = New-Object System.Collections.ArrayList
    foreach ($k in @($byVal.Keys | Sort-Object)) { $null = $cands.Add($byVal[$k]) }
    $o.ioctlCandidates = @($cands)
    $o.ioctlCandidateCount = @($cands).Count
    $o.ioctlCandidatesMethod = 'heuristic-cmp'
    if (@($cands).Count -gt 0) { $o.ioctlCandidatesReliability = 'low' } else { $o.ioctlCandidatesReliability = 'n/a' }
    if (@($cands).Count -eq 0) { $null = $o.notes.Add('ioctlCandidates=0：没有扫到像 IOCTL 的 CMP 立即数。不编造。') }
    else {
        $null = $o.notes.Add('IOCTL 候选来自 CMP reg,imm32 的启发式筛选（DeviceType/Method 位分层）。**必须人工确认后才可写入 actions**。')
        $null = $o.notes.Add('[局限] 本方法只在「逐条 CMP 分派」的驱动上有效。对「switch 编译成跳转表」的驱动（lea + movsxd + jmp reg）**完全失效**——而跳转表是编译器对 switch 的默认生成方式。实测 rtcore64 用跳转表分派：文件里根本没有 0x80002048 常量，扫出的候选全是噪音。看到本字段不为空时，请假定它可能是噪音，用动态验证确认。')
    }
    # ---- 输入大小提示：IOCTL 判断点附近的小立即数比较 ----
    $hints = New-Object System.Collections.ArrayList
    foreach ($c in @($cands)) {
        $list = New-Object System.Collections.ArrayList
        foreach ($fo in @($c.fileOffsets)) {
            $lo = [Math]::Max(0, [int]$fo - 96)
            $hi = [Math]::Min($hay.Length, [int]$fo + 96)
            if ($hi -le $lo) { continue }
            $win = $hay.Substring($lo, $hi - $lo)
            foreach ($mm in $rxCmp.Matches($win)) {
                $io = $lo + $mm.Index + $mm.Length - 4
                if (($io + 4) -gt $img.Length) { continue }
                $iv = [int64][BitConverter]::ToUInt32($img, $io)
                if ($iv -lt 1 -or $iv -gt 65536) { continue }
                if ($iv -eq [int64]$c.value) { continue }
                $add = $true
                foreach ($x in @($list)) { if ([int64]$x -eq $iv) { $add = $false; break } }
                if ($add -and @($list).Count -lt 6) { $null = $list.Add($iv) }
            }
        }
        $null = $hints.Add([pscustomobject][ordered]@{ ioctl = $c.hex; inputSizeHints = @($list); note = '启发式：IOCTL 判断点 ±96 字节内的小立即数比较，可能是 InputBufferLength 门槛；需人工确认' })
    }
    $o.inputSizeHints = @($hints)
    $o.ok = $true
    return [pscustomobject]$o
}
#endregion

#region 私有：原生互操作（Add-Type 有类型存在守卫；不可用就如实退化，绝不假装成功）
function Ensure-LctPrfNative {
    param()
    if ('LctPrfNative' -as [type]) { $script:LctPrfNativeReady = $true; return $true }
    if ($script:LctPrfNativeTried) { return [bool]$script:LctPrfNativeReady }
    $script:LctPrfNativeTried = $true
    $src = @'
using System;
using System.Runtime.InteropServices;

public static class LctPrfNative {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern IntPtr CreateFileW(string lpFileName, uint dwDesiredAccess, uint dwShareMode,
        IntPtr lpSecurityAttributes, uint dwCreationDisposition, uint dwFlagsAndAttributes, IntPtr hTemplateFile);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr hObject);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool DeviceIoControl(IntPtr hDevice, uint dwIoControlCode, IntPtr lpInBuffer, uint nInBufferSize,
        IntPtr lpOutBuffer, uint nOutBufferSize, out uint lpBytesReturned, IntPtr lpOverlapped);

    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    public static extern int CM_Get_Device_Interface_List_SizeW(out uint pulLen, ref Guid pInterfaceClassGuid, string pDeviceID, uint ulFlags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    public static extern int CM_Get_Device_Interface_ListW(ref Guid pInterfaceClassGuid, string pDeviceID, char[] Buffer, uint BufferLen, uint ulFlags);

    [StructLayout(LayoutKind.Sequential)]
    public struct UNICODE_STRING { public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }
    [StructLayout(LayoutKind.Sequential, Pack = 8)]
    public struct OBJECT_ATTRIBUTES { public int Length; public IntPtr RootDirectory; public IntPtr ObjectName; public uint Attributes; public IntPtr SecurityDescriptor; public IntPtr SecurityQualityOfService; }
    [StructLayout(LayoutKind.Sequential)]
    public struct OBJECT_DIRECTORY_INFORMATION { public UNICODE_STRING Name; public UNICODE_STRING TypeName; }

    [DllImport("ntdll.dll")]
    public static extern int NtOpenDirectoryObject(out IntPtr h, uint access, ref OBJECT_ATTRIBUTES oa);
    [DllImport("ntdll.dll")]
    public static extern int NtQueryDirectoryObject(IntPtr h, IntPtr buffer, uint len, bool single, bool restart, out uint ctx, out uint retLen);
    [DllImport("ntdll.dll")]
    public static extern int NtOpenSymbolicLinkObject(out IntPtr h, uint access, ref OBJECT_ATTRIBUTES oa);
    [DllImport("ntdll.dll")]
    public static extern int NtQuerySymbolicLinkObject(IntPtr h, ref UNICODE_STRING target, out uint retLen);
    [DllImport("ntdll.dll")]
    public static extern uint RtlNtStatusToDosError(int status);
}
'@
    try {
        Add-Type -TypeDefinition $src -ErrorAction Stop
        $script:LctPrfNativeReady = $true
        $script:LctPrfNativeError = ''
    } catch {
        $script:LctPrfNativeReady = $false
        $script:LctPrfNativeError = $_.Exception.Message
    }
    return [bool]$script:LctPrfNativeReady
}

function Get-LctPrfWin32Class {
    param([int]$Code = 0)
    if ($Code -eq 0) { return 'ok' }
    if ($Code -eq 2 -or $Code -eq 3) { return 'not-found' }
    if ($Code -eq 5) { return 'access-denied' }
    if ($Code -eq 32) { return 'in-use' }
    if ($Code -eq 1) { return 'unsupported' }
    if ($Code -eq 87) { return 'invalid-parameter' }
    if ($Code -eq 122 -or $Code -eq 234) { return 'buffer-too-small' }
    if ($Code -eq 1058) { return 'service-disabled' }
    if ($Code -eq 433) { return 'no-such-device' }
    return 'error'
}

function Get-LctPrfWin32Text {
    param([int]$Code = 0)
    $hint = ''
    if ($script:LctPrfWin32Hint.ContainsKey([string]$Code)) { $hint = [string]$script:LctPrfWin32Hint[[string]$Code] }
    if ($hint -eq '') { $hint = '未收录的 Win32 错误（参考 GetLastError=' + $Code + '）' }
    return $hint
}

function Get-LctPrfNtText {
    param([int]$Status = 0)
    $hex = '0x' + ('{0:X8}' -f [uint32]$Status)
    $hint = ''
    if ($script:LctPrfNtHint.ContainsKey($hex)) { $hint = [string]$script:LctPrfNtHint[$hex] }
    return ($hex + ' ' + $hint).Trim()
}

function New-LctPrfUniStr {
    # 在非托管内存里造 UNICODE_STRING（返回结构体；调用方负责 FreeHGlobal Buffer）
    param([string]$Text = '')
    $bytes = [Text.Encoding]::Unicode.GetBytes($Text)
    $ptr = [Runtime.InteropServices.Marshal]::AllocHGlobal($bytes.Length + 2)
    if ($bytes.Length -gt 0) { [Runtime.InteropServices.Marshal]::Copy($bytes, 0, $ptr, $bytes.Length) }
    $us = New-Object LctPrfNative+UNICODE_STRING
    $us.Length = [uint16]$bytes.Length
    $us.MaximumLength = [uint16]($bytes.Length + 2)
    $us.Buffer = $ptr
    return $us
}

function New-LctPrfObjAttr {
    # 造 OBJECT_ATTRIBUTES（ObjectName 指向非托管 UNICODE_STRING；调用方负责 FreeHGlobal）
    param($UniStr)
    $oa = New-Object LctPrfNative+OBJECT_ATTRIBUTES
    $oa.Length = [Runtime.InteropServices.Marshal]::SizeOf([type]([LctPrfNative+OBJECT_ATTRIBUTES]))
    $so = [Runtime.InteropServices.Marshal]::SizeOf([type]([LctPrfNative+UNICODE_STRING]))
    $oa.ObjectName = [Runtime.InteropServices.Marshal]::AllocHGlobal($so)
    [Runtime.InteropServices.Marshal]::StructureToPtr($UniStr, $oa.ObjectName, $false)
    $oa.Attributes = 0x40   # OBJ_CASE_INSENSITIVE
    return $oa
}

function Invoke-LctPrfCreateFile {
    # 唯一的设备可用性实测入口（**只 CreateFile，绝不发 IOCTL**）
    param([string]$Path, [uint32]$Access = 0, [uint32]$Share = 3, [uint32]$Disposition = 3)
    $r = [ordered]@{
        path = $Path; access = $Access; share = $Share; attempted = $false; ok = $false; handle = [IntPtr]::Zero
        win32Error = 0; classification = 'unknown'; message = ''
    }
    if (-not (Ensure-LctPrfNative)) { $r.classification = 'native-unavailable'; $r.message = ('原生互操作不可用（Add-Type 失败）：' + [string]$script:LctPrfNativeError); return [pscustomobject]$r }
    $r.attempted = $true
    $h = [LctPrfNative]::CreateFileW($Path, $Access, $Share, [IntPtr]::Zero, $Disposition, 0, [IntPtr]::Zero)
    if ($h -eq [IntPtr]::Zero -or $h -eq [IntPtr](-1)) {
        $r.win32Error = [int][Runtime.InteropServices.Marshal]::GetLastWin32Error()
        $r.classification = Get-LctPrfWin32Class -Code $r.win32Error
        $r.message = ('CreateFileW(' + $Path + ') 失败 Win32=' + $r.win32Error + '：' + (Get-LctPrfWin32Text -Code $r.win32Error))
    } else {
        $r.ok = $true
        $r.handle = $h
        $r.classification = 'openable'
        $r.message = ('CreateFileW(' + $Path + ') 成功（句柄已取得；本步骤未发送任何 IOCTL）')
    }
    return [pscustomobject]$r
}

function Get-LctPrfInterfaceList {
    # 设备接口 GUID → CM_Get_Device_Interface_ListW（最通用的定位法：客户端不需要知道设备名）
    param([string]$InterfaceGuid = '', [uint32]$Flags = 1)
    $o = [ordered]@{ attempted = $false; supported = $false; ok = $false; error = ''; count = 0; items = @(); guid = $InterfaceGuid; flags = $Flags }
    if ([string]::IsNullOrWhiteSpace($InterfaceGuid)) { $o.error = '未提供 interfaceGuid'; return [pscustomobject]$o }
    $g = $null
    try { $g = [guid]::Parse($InterfaceGuid.Trim('{', '}')) } catch { $o.error = ('interfaceGuid 无法解析: ' + $InterfaceGuid); return [pscustomobject]$o }
    if (-not (Ensure-LctPrfNative)) { $o.attempted = $true; $o.error = ('原生互操作不可用：' + [string]$script:LctPrfNativeError); return [pscustomobject]$o }
    $o.attempted = $true
    $o.supported = $true
    try {
        $len = [uint32]0
        $rc = [LctPrfNative]::CM_Get_Device_Interface_List_SizeW([ref]$len, [ref]$g, $null, $Flags)
        if ($rc -ne 0) { $o.error = ('CM_Get_Device_Interface_List_SizeW 返回 CR=' + $rc); return [pscustomobject]$o }
        if ($len -le 1) { $o.ok = $true; $o.error = ''; return [pscustomobject]$o }
        $buf = New-Object char[] $len
        $rc2 = [LctPrfNative]::CM_Get_Device_Interface_ListW([ref]$g, $null, $buf, $len, $Flags)
        if ($rc2 -ne 0) { $o.error = ('CM_Get_Device_Interface_ListW 返回 CR=' + $rc2); return [pscustomobject]$o }
        $s = [string]::new($buf)
        $items = New-Object System.Collections.ArrayList
        foreach ($part in @($s -split [char]0)) { if ($part -ne '') { $null = $items.Add([string]$part) } }
        $o.items = @($items)
        $o.count = @($items).Count
        $o.ok = $true
    } catch { $o.error = ('设备接口枚举异常: ' + $_.Exception.Message) }
    return [pscustomobject]$o
}

function Invoke-LctPrfNtQuerySymlinkTarget {
    param([string]$LinkPath)
    $o = [ordered]@{ ok = $false; link = $LinkPath; target = ''; status = 0; statusText = ''; win32Error = 0; message = '' }
    if (-not (Ensure-LctPrfNative)) { $o.message = '原生互操作不可用'; return [pscustomobject]$o }
    $usPtr = [IntPtr]::Zero
    $oaPtr = [IntPtr]::Zero
    $h = [IntPtr]::Zero
    try {
        $us = New-LctPrfUniStr -Text $LinkPath
        $usPtr = $us.Buffer
        $oa = New-LctPrfObjAttr -UniStr $us
        $oaPtr = $oa.ObjectName
        # SYMBOLIC_LINK_QUERY = 0x0001
        $st = [LctPrfNative]::NtOpenSymbolicLinkObject([ref]$h, 1, [ref]$oa)
        $o.status = $st
        $o.statusText = Get-LctPrfNtText -Status $st
        if ($st -ne 0) {
            $o.win32Error = [int][LctPrfNative]::RtlNtStatusToDosError($st)
            $o.message = ('打开符号链接失败：' + $o.statusText + '（DOS=' + $o.win32Error + '）')
            return [pscustomobject]$o
        }
        $tbuf = [Runtime.InteropServices.Marshal]::AllocHGlobal(16)
        try {
            $target = New-Object LctPrfNative+UNICODE_STRING
            $target.Length = 0
            $target.MaximumLength = 16
            $target.Buffer = $tbuf
            $need = [uint32]0
            $st2 = [LctPrfNative]::NtQuerySymbolicLinkObject($h, [ref]$target, [ref]$need)
            $sz = [int]$need
            if ($st2 -eq 0) { $sz = [int]$target.Length }
            if ($sz -le 0) { $sz = 1024 }
            $tbuf2 = [Runtime.InteropServices.Marshal]::AllocHGlobal($sz + 2)
            try {
                $target2 = New-Object LctPrfNative+UNICODE_STRING
                $target2.Length = 0
                $target2.MaximumLength = [uint16]($sz + 2)
                $target2.Buffer = $tbuf2
                $need2 = [uint32]0
                $st3 = [LctPrfNative]::NtQuerySymbolicLinkObject($h, [ref]$target2, [ref]$need2)
                $o.status = $st3
                $o.statusText = Get-LctPrfNtText -Status $st3
                if ($st3 -ne 0 -and $st2 -ne 0) {
                    $o.win32Error = [int][LctPrfNative]::RtlNtStatusToDosError($st3)
                    $o.message = ('查询符号链接目标失败：' + $o.statusText + '（DOS=' + $o.win32Error + '）')
                    return [pscustomobject]$o
                }
                $take = [int]$need2
                if ($take -le 0) { $take = [int]$target2.Length }
                if ($take -gt 0) {
                    $bb = New-Object byte[] $take
                    [Runtime.InteropServices.Marshal]::Copy($tbuf2, $bb, 0, $take)
                    $o.target = [Text.Encoding]::Unicode.GetString($bb).TrimEnd([char]0)
                }
                $o.ok = ($o.target -ne '')
                $o.message = ('符号链接 ' + $LinkPath + ' -> ' + $o.target)
            } finally { [Runtime.InteropServices.Marshal]::FreeHGlobal($tbuf2) | Out-Null }
        } finally { [Runtime.InteropServices.Marshal]::FreeHGlobal($tbuf) | Out-Null }
    } catch { $o.message = '符号链接查询异常: ' + $_.Exception.Message }
    finally {
        if ($h -ne [IntPtr]::Zero) { [LctPrfNative]::CloseHandle($h) | Out-Null }
        if ($usPtr -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::FreeHGlobal($usPtr) | Out-Null }
        if ($oaPtr -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::FreeHGlobal($oaPtr) | Out-Null }
    }
    return [pscustomobject]$o
}

function Test-LctPrfNameMatch {
    param([string]$Name, [string[]]$Patterns)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    foreach ($p in @($Patterns)) {
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        $pp = ([string]$p).Trim()
        if ($pp.Contains('*')) { if ($Name -like $pp) { return $true } }
        elseif ($Name -ieq $pp) { return $true }
        elseif ($Name -ieq ($pp.TrimStart('\'))) { return $true }
    }
    return $false
}

function Invoke-LctPrfNtEnumerate {
    # 用 NT API 枚举对象目录（\GLOBAL?? / \Device）。**失败就如实报 supported=false**，不假装成功。
    param([string]$Root = '\GLOBAL??', [string[]]$MatchNames = @(), [int]$MaxEntries = 4096, [switch]$ResolveMatchedTargets)
    $o = [ordered]@{
        attempted = $false; supported = $false; ok = $false; root = $Root; error = ''
        count = 0; total = 0; typeCounts = [ordered]@{}; items = @(); matched = @(); matchCount = 0
        targetResolved = 0; notes = (New-Object System.Collections.ArrayList); nativeAvailable = $false
    }
    if (-not (Ensure-LctPrfNative)) {
        $o.attempted = $true
        $o.error = ('原生互操作不可用（Add-Type 失败）：' + [string]$script:LctPrfNativeError)
        $null = $o.notes.Add('NT 枚举退化：只用 profile / 派生候选集，不假装枚举成功')
        return [pscustomobject]$o
    }
    $o.nativeAvailable = $true
    $o.attempted = $true
    $usPtr = [IntPtr]::Zero
    $oaPtr = [IntPtr]::Zero
    $h = [IntPtr]::Zero
    $nbuf = [IntPtr]::Zero
    try {
        $us = New-LctPrfUniStr -Text $Root
        $usPtr = $us.Buffer
        $oa = New-LctPrfObjAttr -UniStr $us
        $oaPtr = $oa.ObjectName
        # DIRECTORY_QUERY = 0x0001
        $st = [LctPrfNative]::NtOpenDirectoryObject([ref]$h, 1, [ref]$oa)
        if ($st -ne 0) {
            $dos = [int][LctPrfNative]::RtlNtStatusToDosError($st)
            $o.error = ('NtOpenDirectoryObject(' + $Root + ') 失败: ' + (Get-LctPrfNtText -Status $st) + '（DOS=' + $dos + '）')
            $null = $o.notes.Add('NT 枚举退化：只用 profile / 派生候选集，不假装枚举成功')
            return [pscustomobject]$o
        }
        $o.supported = $true
        $bufSize = 65536
        $nbuf = [Runtime.InteropServices.Marshal]::AllocHGlobal($bufSize)
        $structSize = [Runtime.InteropServices.Marshal]::SizeOf([type]([LctPrfNative+OBJECT_DIRECTORY_INFORMATION]))
        $ctx = [uint32]0
        $ret = [uint32]0
        $restart = $true
        $items = New-Object System.Collections.ArrayList
        $typeCounts = @{}
        $loops = 0
        while ($loops -lt 200) {
            $loops++
            $st2 = [LctPrfNative]::NtQueryDirectoryObject($h, $nbuf, [uint32]$bufSize, $false, $restart, [ref]$ctx, [ref]$ret)
            $restart = $false
            if ($st2 -ne 0) {
                if ($st2 -eq 0x8000001A) { break }   # STATUS_NO_MORE_ENTRIES = 正常结束
                $dos2 = [int][LctPrfNative]::RtlNtStatusToDosError($st2)
                $o.error = ('NtQueryDirectoryObject 在循环 ' + $loops + ' 结束: ' + (Get-LctPrfNtText -Status $st2) + '（DOS=' + $dos2 + '）；已取到 ' + @($items).Count + ' 条')
                break
            }
            $off = 0
            while (($off + $structSize) -le $ret) {
                $info = [Runtime.InteropServices.Marshal]::PtrToStructure([IntPtr]($nbuf.ToInt64() + $off), [type]([LctPrfNative+OBJECT_DIRECTORY_INFORMATION]))
                $name = ''
                $type = ''
                if ([int]$info.Name.Length -gt 0 -and $info.Name.Buffer -ne [IntPtr]::Zero) {
                    $bb = New-Object byte[] ([int]$info.Name.Length)
                    [Runtime.InteropServices.Marshal]::Copy($info.Name.Buffer, $bb, 0, $bb.Length)
                    $name = [Text.Encoding]::Unicode.GetString($bb)
                }
                if ([int]$info.TypeName.Length -gt 0 -and $info.TypeName.Buffer -ne [IntPtr]::Zero) {
                    $bb2 = New-Object byte[] ([int]$info.TypeName.Length)
                    [Runtime.InteropServices.Marshal]::Copy($info.TypeName.Buffer, $bb2, 0, $bb2.Length)
                    $type = [Text.Encoding]::Unicode.GetString($bb2)
                }
                if ($name -eq '' -and $type -eq '') { break }
                if ($type -ne '') { if ($typeCounts.ContainsKey($type)) { $typeCounts[$type] = $typeCounts[$type] + 1 } else { $typeCounts[$type] = 1 } }
                if (@($items).Count -lt $MaxEntries) { $null = $items.Add([pscustomobject][ordered]@{ name = $name; type = $type; target = '' }) }
                $off += $structSize
            }
        }
        $o.total = @($items).Count
        $o.typeCounts = [pscustomobject]$typeCounts
        # 只对匹配项解析符号链接目标（313 个链接全解析太慢，且没必要）
        $matched = New-Object System.Collections.ArrayList
        foreach ($it in @($items)) {
            if (@($MatchNames).Count -gt 0) {
                if (-not (Test-LctPrfNameMatch -Name ([string]$it.name) -Patterns $MatchNames)) { continue }
            }
            $row = [pscustomobject][ordered]@{ name = $it.name; type = $it.type; ntPath = ($Root.TrimEnd('\') + '\' + [string]$it.name); target = '' }
            if ($ResolveMatchedTargets -and [string]$it.type -eq 'SymbolicLink') {
                $r = Invoke-LctPrfNtQuerySymlinkTarget -LinkPath ([string]$row.ntPath)
                if ($r.ok) { $row.target = [string]$r.target; $o.targetResolved = $o.targetResolved + 1 }
            }
            $null = $matched.Add($row)
        }
        $o.matched = @($matched)
        $o.matchCount = @($matched).Count
        $o.count = @($items).Count
        $o.items = @($items)
        $o.ok = $true
        if (@($MatchNames).Count -gt 0 -and @($matched).Count -eq 0) {
            $null = $o.notes.Add('NT 枚举成功，但没有名字匹配到候选（设备名与驱动服务名没有权威映射；本模块不猜测对应关系）')
        }
    } catch {
        $o.error = 'NT 枚举异常: ' + $_.Exception.Message
        $null = $o.notes.Add('NT 枚举退化：只用 profile / 派生候选集')
    } finally {
        if ($h -ne [IntPtr]::Zero) { [LctPrfNative]::CloseHandle($h) | Out-Null }
        if ($nbuf -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::FreeHGlobal($nbuf) | Out-Null }
        if ($usPtr -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::FreeHGlobal($usPtr) | Out-Null }
        if ($oaPtr -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::FreeHGlobal($oaPtr) | Out-Null }
    }
    return [pscustomobject]$o
}

function ConvertTo-LctPrfOpenPath {
    # 候选写法 → CreateFileW 能吃的 Win32 路径（实测三种写法都能开：\\.\X / \??\X / \\?\GLOBALROOT\Device\X）
    param([string]$Candidate = '')
    $c = ([string]$Candidate).Trim()
    $o = [ordered]@{ input = $c; ok = $false; wildcard = $false; path = ''; note = '' }
    if ($c -eq '') { $o.note = '空候选'; return [pscustomobject]$o }
    if ($c.Contains('*')) { $o.wildcard = $true; $o.note = '通配候选：无法直接 CreateFile，需要先用 NT 枚举展开成真实名字'; return [pscustomobject]$o }
    if ($c.StartsWith('\\.\') -or $c.StartsWith('\\?\')) { $o.path = $c }
    elseif ($c.StartsWith('\??\')) { $o.path = $c }
    elseif ($c.StartsWith('\GLOBALROOT\') -or $c.StartsWith('\Device\') -or $c.StartsWith('Device\')) {
        $rest = $c
        if ($rest.StartsWith('\GLOBALROOT\')) { $rest = $rest.Substring(12) }
        elseif ($rest.StartsWith('\')) { $rest = $rest.Substring(1) }
        $o.path = ('\\?\GLOBALROOT\' + $rest)
    } else {
        $o.path = ('\\.\' + $c)
        $o.note = '未加前缀的裸名字按 \\.\<name> 处理'
    }
    $o.ok = $true
    return [pscustomobject]$o
}

function Get-LctPrfDerivedCandidates {
    # 从服务名 / .sys 文件名派生的符号链接候选（**明确标 source=derived**，能不能打开由 CreateFile 实测决定）
    param([string]$ServiceName = '', [string]$FileName = '')
    $names = New-Object System.Collections.ArrayList
    foreach ($n in @($ServiceName, ([IO.Path]::GetFileNameWithoutExtension($FileName)))) {
        $t = ([string]$n).Trim()
        if ($t -eq '' -or $t -eq $FileName) { continue }
        if (-not ($names -contains $t)) { $null = $names.Add($t) }
    }
    $tmp = @($names)
    foreach ($n in $tmp) {
        foreach ($suf in @('64', 'Device', 'Drv')) {
            $x = $n + $suf
            if (-not ($names -contains $x)) { $null = $names.Add($x) }
        }
    }
    $out = New-Object System.Collections.ArrayList
    foreach ($n in @($names)) {
        $null = $out.Add([pscustomobject][ordered]@{ kind = 'symlink'; name = $n; candidate = ('\\.\' + $n); source = 'derived'; wildcard = $false })
        $null = $out.Add([pscustomobject][ordered]@{ kind = 'symlink'; name = $n; candidate = ('\??\' + $n); source = 'derived'; wildcard = $false })
    }
    return @($out)
}

function Invoke-LctPrfProbeCandidates {
    # 候选入口 → CreateFile 可用性实测（只做错误分类，**绝不发未知 IOCTL**）
    param($Candidates, [uint32]$Access = 0, [switch]$NoOpen)
    $tries = New-Object System.Collections.ArrayList
    $o = [ordered]@{ attempted = $false; tryCount = 0; okCount = 0; openPath = ''; handle = [IntPtr]::Zero; wildcardCount = 0; verdict = 'no-candidate'; classifications = [ordered]@{}; tries = @(); notes = (New-Object System.Collections.ArrayList) }
    $classCounts = @{}
    foreach ($c in @($Candidates)) {
        $cand = ''
        $src = ''
        if ($c -is [string]) { $cand = [string]$c } else { $cand = [string](Get-LctPrfProp -Bag $c -Name 'candidate' -Default ''); $src = [string](Get-LctPrfProp -Bag $c -Name 'source' -Default '') }
        $op = ConvertTo-LctPrfOpenPath -Candidate $cand
        if (-not $op.ok -or $op.wildcard) {
            if ($op.wildcard) { $o.wildcardCount = $o.wildcardCount + 1 }
            $null = $tries.Add([pscustomobject][ordered]@{ candidate = $cand; source = $src; openPath = ''; wildcard = [bool]$op.wildcard; attempted = $false; ok = $false; win32Error = 0; classification = 'skipped'; message = $op.note })
            continue
        }
        if ($NoOpen) {
            $null = $tries.Add([pscustomobject][ordered]@{ candidate = $cand; source = $src; openPath = $op.path; wildcard = $false; attempted = $false; ok = $false; win32Error = 0; classification = 'not-attempted'; message = '按调用方要求跳过 CreateFile 实测（-NoCreateFileTest）' })
            continue
        }
        $r = Invoke-LctPrfCreateFile -Path $op.path -Access $Access
        $o.attempted = $true
        $o.tryCount = $o.tryCount + 1
        $cf = $r.classification
        if ($classCounts.ContainsKey($cf)) { $classCounts[$cf] = $classCounts[$cf] + 1 } else { $classCounts[$cf] = 1 }
        $null = $tries.Add([pscustomobject][ordered]@{ candidate = $cand; source = $src; openPath = $op.path; wildcard = $false; attempted = $true; ok = [bool]$r.ok; win32Error = [int]$r.win32Error; classification = $cf; message = [string]$r.message })
        if ($r.ok -and $o.openPath -eq '') {
            $o.openPath = $op.path
            $o.handle = $r.handle
            $o.okCount = $o.okCount + 1
        } elseif ($r.ok) {
            [LctPrfNative]::CloseHandle($r.handle) | Out-Null
            $o.okCount = $o.okCount + 1
        }
    }
    $o.classifications = [pscustomobject]$classCounts
    if (@($tries).Count -eq 0) { $o.verdict = 'no-candidate' }
    elseif (-not $o.attempted) { $o.verdict = 'not-attempted' }
    elseif ($o.okCount -gt 0) { $o.verdict = 'openable' }
    elseif ($classCounts.ContainsKey('in-use') -or $classCounts.ContainsKey('access-denied')) { $o.verdict = 'exists-but-restricted' }
    elseif ($classCounts.ContainsKey('not-found') -and @($tries).Count -eq $classCounts['not-found']) { $o.verdict = 'not-found' }
    elseif ($classCounts.ContainsKey('native-unavailable')) { $o.verdict = 'native-unavailable' }
    else { $o.verdict = 'unknown' }
    $o.tries = @($tries)
    if ($o.verdict -eq 'not-found') { $null = $o.notes.Add('所有候选都返回「设备不存在」：驱动可能没加载，或设备名与候选不符（本模块不猜名字）') }
    if ($o.verdict -eq 'exists-but-restricted') { $null = $o.notes.Add('候选返回「拒绝访问/被占用」⇒ 通常说明**设备确实存在**，只是当前权限或打开方式不合适') }
    return [pscustomobject]$o
}

function Invoke-LctPrfSendIoctl {
    # 真正发 IOCTL 的唯一入口（只在 -Apply 路径下被调用）
    param([IntPtr]$Handle, [uint32]$Ioctl = 0, [byte[]]$InBytes = $null, [int]$OutSize = 0, [string]$Method = 'buffered')
    $o = [ordered]@{ sent = $false; ok = $false; win32Error = 0; bytesReturned = 0; outBuffer = $null; classification = 'unknown'; message = '' }
    if (-not (Ensure-LctPrfNative)) { $o.classification = 'native-unavailable'; $o.message = '原生互操作不可用'; return [pscustomobject]$o }
    $inSize = 0
    if ($null -ne $InBytes) { $inSize = $InBytes.Length }
    $needOut = [Math]::Max($OutSize, 0)
    $allocIn = [IntPtr]::Zero
    $allocOut = [IntPtr]::Zero
    try {
        if ($Method -eq 'inout') {
            $total = [Math]::Max([Math]::Max($inSize, $needOut), 1)
            $allocIn = [Runtime.InteropServices.Marshal]::AllocHGlobal($total)
            if ($inSize -gt 0) { [Runtime.InteropServices.Marshal]::Copy($InBytes, 0, $allocIn, $inSize) }
            $allocOut = $allocIn
        } else {
            $allocIn = [Runtime.InteropServices.Marshal]::AllocHGlobal([Math]::Max($inSize, 1))
            if ($inSize -gt 0) { [Runtime.InteropServices.Marshal]::Copy($InBytes, 0, $allocIn, $inSize) }
            $allocOut = [Runtime.InteropServices.Marshal]::AllocHGlobal([Math]::Max($needOut, 1))
        }
        $returned = [uint32]0
        $outPtr = $allocOut
        if ($Method -eq 'inout' -or $needOut -eq 0) { $outPtr = $allocOut }
        $okCall = [LctPrfNative]::DeviceIoControl($Handle, $Ioctl, $allocIn, [uint32]$inSize, $outPtr, [uint32]$needOut, [ref]$returned, [IntPtr]::Zero)
        $o.sent = $true
        $o.bytesReturned = [int]$returned
        if ($okCall) {
            $o.ok = $true
            $o.classification = 'ok'
            $o.message = ('DeviceIoControl 成功，返回 ' + $returned + ' 字节')
            if ($needOut -gt 0) {
                $buf = New-Object byte[] $needOut
                [Runtime.InteropServices.Marshal]::Copy($allocOut, $buf, 0, $needOut)
                $o.outBuffer = $buf
            }
        } else {
            $o.win32Error = [int][Runtime.InteropServices.Marshal]::GetLastWin32Error()
            $o.classification = Get-LctPrfWin32Class -Code $o.win32Error
            $o.message = ('DeviceIoControl 失败 Win32=' + $o.win32Error + '：' + (Get-LctPrfWin32Text -Code $o.win32Error))
            if ($o.win32Error -eq 234 -and $needOut -gt 0) { $o.outBuffer = $null }
        }
    } catch {
        $o.message = 'DeviceIoControl 调用异常: ' + $_.Exception.Message
    } finally {
        if ($allocIn -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::FreeHGlobal($allocIn) | Out-Null }
        if ($allocOut -ne [IntPtr]::Zero -and $allocOut -ne $allocIn) { [Runtime.InteropServices.Marshal]::FreeHGlobal($allocOut) | Out-Null }
    }
    return [pscustomobject]$o
}
#endregion

#region 导出 1：Get-LctDriverProfileList（只读；返回包装对象 {items,count,...}）
function Get-LctDriverProfileList {
    param([AllowEmptyString()][string]$Source = '')
    $verb = 'driver.profile.list'
    $sv = ([string]$Source).Trim().ToLower()
    if ($sv -ne '' -and ($script:LctPrfSources -notcontains $sv)) {
        return New-LctResult -Verb $verb -Errors @("不支持的 -Source 取值 '$Source'；可用: builtin | user | plugin | ''（全部）")
    }
    $files = Get-LctPrfProfileFiles -Source $sv
    $items = New-Object System.Collections.ArrayList
    foreach ($f in @($files)) {
        $it = [ordered]@{
            id = $f.id; source = $f.source; path = $f.path; fileName = $f.fileName
            kind = ''; engineApi = 0; targetFileName = ''; sha256 = ''; riskLevel = ''; method = ''; align = 0
            strategy = ''; actionCount = 0; actions = @(); valid = $false; isDraft = $false; problem = ''; parseError = $f.parseError
        }
        if ($f.parseError -ne '') { $it.problem = ('JSON 解析失败: ' + $f.parseError) }
        elseif ($null -eq $f.profile) { $it.problem = 'profile 为空' }
        else {
            $sch = Test-LctPrfProfileSchema -Profile $f.profile -ProfilePath $f.path
            $it.kind = [string](Get-LctPrfProp -Bag $f.profile -Name 'kind' -Default '')
            $it.engineApi = $sch.info.engineApi
            $it.targetFileName = $sch.info.fileName
            $it.sha256 = $sch.info.sha256
            $it.riskLevel = $sch.info.riskLevel
            $it.method = $sch.info.method
            $it.align = $sch.info.align
            $it.strategy = $sch.info.strategy
            $it.actionCount = $sch.info.actionCount
            $it.actions = @($sch.info.actions)
            $it.valid = [bool]$sch.ok
            if (-not $sch.ok) { $it.problem = (@($sch.errors) -join ' | ') }
            $dr = Get-LctPrfProp -Bag $f.profile -Name 'draft'
            if ($null -ne $dr) {
                $it.isDraft = $true
                if ($it.problem -eq '') { $it.problem = '这是静态草案（needsReview=true），不能直接执行' }
            }
        }
        $null = $items.Add([pscustomobject]$it)
    }
    $data = [ordered]@{
        source = $(if ($sv -eq '') { 'all' } else { $sv })
        items = @($items)
        count = @($items).Count
        validCount = @($items | Where-Object { $_.valid }).Count
        dirs = @(Get-LctPrfProfileSearchInfo)
        notes = @(
            'profile 是纯数据：只描述「怎么调用这个驱动」，不含任何可执行代码（引擎永不 eval profile 内容）。'
            'valid 只代表通过 schema，**不含** .sys 指纹比对；指纹/沙盒校验请用 driver.profile.validate。'
            '内置目录 core\driver-profiles 允许为空（本版不预置任何未经人工确认的真实驱动 profile）。'
        )
    }
    $null = Write-LctPrfLog -Verb $verb -Level 'info' -Message ('列出 profile: ' + $data.count) -Data ([ordered]@{ source = $data.source; count = $data.count; valid = $data.validCount })
    return [pscustomobject]$data
}
#endregion

#region 导出 2：Get-LctDriverProfileShow（只读；返回包装对象）
function Get-LctDriverProfileShow {
    param([Parameter(Mandatory)][string]$Id)
    $verb = 'driver.profile.show'
    $found = Find-LctPrfProfile -Id $Id
    if (-not $found.ok) {
        $null = Write-LctPrfLog -Verb $verb -Level 'warn' -Message $found.error -Data ([ordered]@{ id = $Id })
        return New-LctResult -Verb $verb -Errors @($found.error)
    }
    $sch = Test-LctPrfProfileSchema -Profile $found.profile -ProfilePath $found.path -ExpectedId $found.id
    $data = [ordered]@{
        id = $found.id; source = $found.source; path = $found.path
        count = 1; items = @($found.profile); profile = $found.profile
        schemaOk = [bool]$sch.ok; schemaErrors = @($sch.errors); schemaWarnings = @($sch.warnings); info = $sch.info
        notes = @('profile 为纯数据；schemaOk 只代表字段/类型/ioctl/risk/layout 合法，不含 .sys 指纹比对。')
    }
    $null = Write-LctPrfLog -Verb $verb -Level 'info' -Message ('查看 profile: ' + $found.id) -Data ([ordered]@{ id = $found.id; source = $found.source; schemaOk = $sch.ok })
    return [pscustomobject]$data
}
#endregion

#region 导出 3：Test-LctDriverProfile（schema + .sys 指纹 + 内存沙盒；不碰内核、不发 IOCTL）
function Test-LctDriverProfile {
    param([string]$Id = '', [string]$Path = '')
    $verb = 'driver.profile.validate'
    $errors = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $checks = New-Object System.Collections.ArrayList
    $prof = $null
    $profPath = ''
    $profDir = ''
    $source = ''
    $sysFromPath = ''
    $haveId = (-not [string]::IsNullOrWhiteSpace($Id))
    $havePath = (-not [string]::IsNullOrWhiteSpace($Path))
    if (-not $haveId -and -not $havePath) {
        return New-LctResult -Verb $verb -Errors @('必须给 -Id <profile id> 或 -Path <profile.json | .sys>；两者可同时给（-Id 选 profile，-Path 指定用来比对指纹的 .sys）')
    }
    if ($havePath) {
        $ext = [IO.Path]::GetExtension($Path).ToLower()
        if ($ext -eq '.sys') { $sysFromPath = $Path }
        else {
            if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return New-LctResult -Verb $verb -Errors @('profile 文件不存在: ' + $Path) }
            $raw = ''
            try { $raw = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8) } catch { return New-LctResult -Verb $verb -Errors @('读取 profile 失败: ' + $_.Exception.Message) }
            $raw = $raw.TrimStart([char]0xFEFF)
            try { $prof = ConvertTo-LctPrfPlain -Value ($raw | ConvertFrom-Json) } catch { return New-LctResult -Verb $verb -Errors @('profile JSON 解析失败: ' + $_.Exception.Message) }
            $profPath = $Path
            $profDir = Split-Path -Parent $Path
            $source = 'path'
        }
    }
    if ($null -eq $prof -and $haveId) {
        $found = Find-LctPrfProfile -Id $Id
        if (-not $found.ok) { return New-LctResult -Verb $verb -Errors @($found.error) }
        $prof = $found.profile
        $profPath = $found.path
        $profDir = Split-Path -Parent $found.path
        $source = $found.source
    }
    if ($null -eq $prof) { return New-LctResult -Verb $verb -Errors @('没能取到 profile：-Path 指向 .sys 时必须同时给 -Id 选定 profile') }
    # 1) schema
    $sch = Test-LctPrfProfileSchema -Profile $prof -ProfilePath $profPath -ExpectedId $(if ($haveId) { $Id } else { '' })
    foreach ($e in @($sch.errors)) { $null = $errors.Add([string]$e) }
    foreach ($w in @($sch.warnings)) { $null = $warnings.Add([string]$w) }
    $null = $checks.Add([pscustomobject][ordered]@{ name = 'schema'; passed = [bool]$sch.ok; detail = $(if ($sch.ok) { '字段/类型/ioctl/risk/layout 全部合法' } else { (@($sch.errors) -join ' | ') }) })
    # 2) 指纹门
    $declared = New-Object System.Collections.ArrayList
    if ($sch.info.sha256 -ne '') { $null = $declared.Add($sch.info.sha256) }
    foreach ($x in @($sch.info.sha256AnyOf)) { $null = $declared.Add($x) }
    $fpSys = $null
    $actual = ''
    $fpMatch = $false
    if (@($declared).Count -eq 0) {
        $null = $checks.Add([pscustomobject][ordered]@{ name = 'fingerprint'; passed = $false; detail = '没有可用的 target.sha256 / sha256AnyOf，无法比对指纹' })
    } else {
        $svcForFile = ''
        # .sys 的定位与「设备入口策略」无关：只要 profile 给了 serviceNameHint 就用它查注册表 ImagePath
        # （strategy 只决定「设备怎么找」，不决定「.sys 在哪」）。实测：strategy=symlink 时旧逻辑漏掉注册表
        # 候选，导致指纹门误报「无法定位 .sys」，只能把样本手工放进 System32\drivers 才过。
        if ([string]$sch.info.serviceNameHint -ne '') { $svcForFile = [string]$sch.info.serviceNameHint }
        $fpSys = Resolve-LctPrfSysPath -ServiceName $svcForFile -FileName ([string]$sch.info.fileName) -ExplicitPath $sysFromPath -ProfileDir $profDir -Sha256 ([string]$declared[0])
        if (-not $fpSys.ok) {
            $null = $errors.Add('指纹校验失败：' + $fpSys.error)
            $null = $checks.Add([pscustomobject][ordered]@{ name = 'fingerprint'; passed = $false; detail = $fpSys.error })
        } else {
            $actual = (Get-LctPrfSha256 -Path $fpSys.path).ToLower()
            $fpMatch = ($declared -contains $actual)
            if (-not $fpMatch) {
                $null = $errors.Add('指纹不符：文件 ' + $fpSys.path + ' 的实际 SHA256=' + $actual + '，profile 声明 ' + (@($declared) -join ' / ') + '（布局错版本必蓝屏）⇒ 拒绝（契约 §13.6 第 2 条）')
            }
            $null = $checks.Add([pscustomobject][ordered]@{ name = 'fingerprint'; passed = [bool]$fpMatch; detail = ('file=' + $fpSys.path + ' actual=' + $actual + ' declared=' + (@($declared) -join ',') + ' resolution=' + $fpSys.resolution) })
        }
    }
    # 3) 内存沙盒自检（打包/解包往返，不碰设备）
    $sandbox = $null
    try { $sandbox = Invoke-LctPrfSandbox -Profile $prof } catch { $sandbox = [pscustomobject][ordered]@{ passed = $false; checks = @([pscustomobject][ordered]@{ name = 'sandbox'; passed = $false; detail = ('沙盒自检异常: ' + $_.Exception.Message) }); actionCount = 0 } }
    foreach ($c in @($sandbox.checks)) {
        $null = $checks.Add($c)
        if (-not $c.passed) { $null = $errors.Add('内存沙盒自检失败: ' + $c.name + ' -> ' + [string]$c.detail) }
    }
    $data = [ordered]@{
        id = $sch.info.id; source = $source; profilePath = $profPath
        sysFile = $fpSys; declaredSha256 = @($declared); actualSha256 = $actual; fingerprintMatch = [bool]$fpMatch
        schemaOk = [bool]$sch.ok; checks = @($checks); info = $sch.info
        sandbox = [ordered]@{ passed = [bool]$sandbox.passed; actionCount = [int]$sandbox.actionCount }
        limits = @('validate 不碰内核：只做 schema + .sys 指纹比对 + 内存沙盒（打包/解包往返），不发任何 IOCTL、不 CreateFile 设备')
    }
    $ok = (@($errors).Count -eq 0)
    $null = Write-LctPrfValidationLog -Verb $verb -Id ([string]$sch.info.id) -Path $profPath -Ok $ok -Errors @($errors) -Warnings @($warnings)
    return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$data)
}
#endregion

#region 导出 4：New-LctDriverProfileDraft（静态草案，只读；产出必须带 confidence + needsReview=true）
function New-LctDriverProfileDraft {
    param([Parameter(Mandatory)][string]$Path)
    $verb = 'driver.profile.draft'
    $notes = New-Object System.Collections.ArrayList
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return New-LctResult -Verb $verb -Errors @('找不到 .sys 文件: ' + $Path)
    }
    $pe = $null
    try { $pe = Get-LctPrfPeImage -Path $Path } catch { return New-LctResult -Verb $verb -Errors @('静态解析异常: ' + $_.Exception.Message) }
    if (-not $pe.ok) {
        return New-LctResult -Verb $verb -Errors @('不是可解析的 PE 映像: ' + $pe.error) -Data ([ordered]@{ path = $Path; peError = $pe.error })
    }
    $stem = [IO.Path]::GetFileNameWithoutExtension($Path)
    $sha = [string]$pe.sha256
    $sha8 = '????????'
    if ($sha.Length -ge 8) { $sha8 = $sha.Substring(0, 8).ToLower() }
    $cands = New-Object System.Collections.ArrayList
    foreach ($d in @($pe.deviceNameCandidates)) { $null = $cands.Add([string]$d.text) }
    $ioctlCand = New-Object System.Collections.ArrayList
    foreach ($c in @($pe.ioctlCandidates)) {
        $null = $ioctlCand.Add([pscustomobject][ordered]@{
                hex = $c.hex; tier = $c.tier; method = $c.methodName; methodRisky = [bool]$c.methodRisky
                deviceType = $c.deviceType; function = $c.function; hits = [int]$c.count; fileOffsets = @($c.fileOffsets)
            })
    }
    $tierA = @($pe.ioctlCandidates | Where-Object { $_.tier -eq 'likely' }).Count
    $devWithXref = @($pe.deviceNameCandidates | Where-Object { [int]$_.xrefs -gt 0 }).Count
    $hintCount = 0
    foreach ($h in @($pe.inputSizeHints)) { $hintCount += @($h.inputSizeHints).Count }
    # 跳转表分派识别（解决「正则找 CMP 在 switch 驱动上失效」）。可能耗时 ~300ms；
    # 没 rizin 时走降级路径（只报结构，不猜基址）。
    $dispatchInfo = $null
    try { $dispatchInfo = Get-LctPrfJumpTable -Path $Path } catch { $dispatchInfo = $null }

    $conf = 0.10
    $why = New-Object System.Collections.ArrayList
    $null = $why.Add('0.10 基础分：文件存在且已算 SHA256')
    $conf += 0.15
    $null = $why.Add('+0.15 PE 头/节表解析成功')
    if (@($pe.imports).Count -gt 0) { $conf += 0.10; $null = $why.Add('+0.10 解析到导入表（' + @($pe.imports).Count + ' 个 DLL）') }
    if (@($pe.importsOfInterest).Count -gt 0) { $conf += 0.05; $null = $why.Add('+0.05 导入了驱动常用内核 API（' + @($pe.importsOfInterest).Count + ' 个）') }
    if (@($pe.deviceNameCandidates).Count -gt 0) { $conf += 0.08; $null = $why.Add('+0.08 找到设备名字符串（' + @($pe.deviceNameCandidates).Count + ' 条）') }
    if ($devWithXref -gt 0) { $conf += 0.15; $null = $why.Add('+0.15 其中 ' + $devWithXref + ' 条设备名有 xref 证据（rip-relative 或指针值）') }
    # IOCTL 候选只给 +0.05：它证明"扫到了东西"，但对跳转表分派的驱动是噪音
    # （实测 rtcore64 的候选 100% 是噪音）。不因为它涨"分析完整度"。
    if ($tierA -gt 0) { $conf += 0.05; $null = $why.Add('+0.05 扫到 ' + $tierA + ' 个 IOCTL 候选（可靠性低：对跳转表分派无效，见 notes）') }
    if ($hintCount -gt 0) { $conf += 0.05; $null = $why.Add('+0.05 有 ' + $hintCount + ' 个输入大小提示') }
    $conf = [Math]::Round($conf, 2)
    if ($conf -gt 0.95) { $conf = 0.95 }
    $null = $why.Add('上限 0.95：静态草案永不等于可用 profile（actions 为空，必须人工确认）')
    foreach ($n in @($pe.notes)) { $null = $notes.Add([string]$n) }
    $null = $notes.Add('草案的 actions 故意为空：没有人工确认过 IOCTL 语义与输入结构之前，任何自动生成的 actions 都可能直接蓝屏（契约 §13.6 第 6 条）。')
    $draft = [ordered]@{
        id = ($stem + '-draft-' + $sha8)
        kind = 'driver-profile'
        engineApi = 2
        target = [ordered]@{ sha256 = $sha; fileName = [IO.Path]::GetFileName($Path) }
        locate = [ordered]@{
            strategy = 'symlink'
            candidates = @($cands)
            serviceNameHint = ''
            notes = '候选为静态字符串扫描的原文（未加工）；符号链接是否存在必须用 driver.devices 实测。'
        }
        handshake = $null
        actions = [ordered]@{}
        layout = [ordered]@{ method = 'buffered'; align = 8; endian = 'little' }
        risk = [ordered]@{
            level = $(if (@($pe.ioctlCandidates).Count -gt 0 -or @($pe.deviceNameCandidates).Count -gt 0) { 'bsod' } else { 'medium' })
            notes = '静态草案：未确认语义的 IOCTL 一旦发出可能立刻蓝屏；补全 actions 时必须人工设定 risk.level 与还原方式。'
        }
        requires = [ordered]@{ restart = $false; admin = $true; elevation = 'admin' }
        source = [ordered]@{ generatedBy = 'LocalConfigTool driver.profile.draft（静态只读）'; draftFrom = [IO.Path]::GetFullPath($Path) }
        draft = [ordered]@{
            needsReview = $true
            confidence = $conf
            confidenceReason = @($why)
        evidence = [ordered]@{
                machine = $pe.machineName; peKind = $pe.peKind; numberOfSections = $pe.numberOfSections
                entryPoint = ('0x' + ('{0:X}' -f [uint32]$pe.entryPoint)); imageBase = ('0x' + ('{0:X}' -f [uint64]$pe.imageBase))
                subsystem = $pe.subsystem; timestamp = ('0x' + ('{0:X}' -f [uint32]$pe.timestamp))
                sections = @($pe.sections); imports = @($pe.imports); importsOfInterest = @($pe.importsOfInterest)
                asciiStringCount = $pe.asciiStringCount; wideStringCount = $pe.wideStringCount
                candidatesFound = $pe.candidatesFound
                deviceNameCandidates = @($pe.deviceNameCandidates)
                ioctlCandidates = @($ioctlCand)
                ioctlScanTruncated = [bool]$pe.ioctlScanTruncated
                inputSizeHints = @($pe.inputSizeHints)
                # 跳转表分派识别：解决"正则找 CMP 在 switch 驱动上失效"的问题。
                # 有 rizin 时能精确给出 IOCTL 码范围；没有时只报"发现结构"（不猜基址）。
                dispatch = $dispatchInfo
                scanMethods = @($pe.scanMethods)
                limits = @(
                    'IOCTL 候选是 CMP reg,imm32 的启发式筛选，不是反汇编器；跳转表分派、位运算判定的驱动会扫不到。'
                    '设备名候选只收 Device 前缀形态的可打印字符串（ASCII+UTF-16LE）；运行时拼接的名字扫不到，此时 candidatesFound=0 并如实标注。'
                    '本模块不做内核操作、不加载驱动、不执行被解析文件里的任何代码。'
                )
            }
            notes = @($notes)
        }
    }
    $json = ConvertTo-LctPrfJson -Object $draft -Depth 14
    $null = Write-LctPrfLog -Verb $verb -Level 'info' -Message ('静态起草: ' + $Path) -Data ([ordered]@{ path = $Path; confidence = $conf; candidatesFound = $pe.candidatesFound; ioctlCandidates = @($pe.ioctlCandidates).Count; needsReview = $true })
    $data = [ordered]@{
        path = [IO.Path]::GetFullPath($Path); needsReview = $true; confidence = $conf
        candidatesFound = $pe.candidatesFound; ioctlCandidateCount = @($pe.ioctlCandidates).Count
        devNameXrefCount = $devWithXref
        draft = $draft
        draftJson = $json
        hint = '把 data.draft 人工补全（确认设备名 → 填 actions → 设 risk.level）后另存到 var\driver-profiles\<id>.json，再用 driver.profile.validate 过指纹门才可执行。'
    }
    return New-LctResult -Verb $verb -Warnings @('静态草案（needsReview=true）只供人工确认用；不得直接当 profile 执行。') -Data ([pscustomobject]$data)
}
#endregion

#region 导出 5：Get-LctDriverDevices（注册表解 .sys 路径 + 候选入口 + CreateFile 可用性；绝不发 IOCTL）
function Get-LctDriverDevices {
    param(
        [Parameter(Mandatory)][string]$Name,
        [string]$Profile = '',
        [string]$Sha256 = '',
        [string]$FileName = '',
        [switch]$DeepScan,
        [switch]$NoCreateFileTest
    )
    $verb = 'driver.devices'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $svcName = ([string]$Name).Trim()
    if ($svcName -notmatch '^[A-Za-z0-9_.\-]{1,128}$') {
        return New-LctResult -Verb $verb -Errors @("服务名非法: '$Name'（只允许字母/数字/下划线/点/连字符，长度 1..128；避免把不可信字符串拼进注册表路径）")
    }
    $profInfo = $null
    if (-not [string]::IsNullOrWhiteSpace($Profile)) {
        $found = Find-LctPrfProfile -Id $Profile
        if (-not $found.ok) { return New-LctResult -Verb $verb -Errors @($found.error) }
        $profInfo = Test-LctPrfProfileSchema -Profile $found.profile -ProfilePath $found.path
        if (-not [string]::IsNullOrWhiteSpace($Sha256) -and $profInfo.info.sha256 -ne '' -and $Sha256.ToLower() -ne $profInfo.info.sha256) {
            $null = $warnings.Add('传入的 -Sha256 与 profile 声明的 target.sha256 不同：文件路径以注册表/显式路径为准，指纹反查用传入值')
        }
    }
    $fn = [string]$FileName
    if ($fn -eq '' -and $null -ne $profInfo) { $fn = [string]$profInfo.info.fileName }
    $svcHint = $svcName
    if ($null -ne $profInfo -and [string]$profInfo.info.strategy -eq 'serviceImagePath' -and [string]$profInfo.info.serviceNameHint -ne '') { $svcHint = [string]$profInfo.info.serviceNameHint }
    $sys = Resolve-LctPrfSysPath -ServiceName $svcHint -FileName $fn -Sha256 $Sha256 -AllowDriveStoreScan:$DeepScan
    $fileBlock = [pscustomobject][ordered]@{
        path = $sys.path; exists = [bool]$sys.exists; resolution = $sys.resolution; sha256 = $sys.sha256
        attempts = @($sys.attempts); notes = @($sys.notes); driverStore = $sys.driverStore; error = $sys.error
        service = [pscustomobject][ordered]@{
            name = $svcHint; keyPath = $sys.service.keyPath; exists = [bool]$sys.service.exists
            imagePath = [string]$sys.service.imagePath; start = [int]$sys.service.start; type = [int]$sys.service.type
        }
    }
    $cands = New-Object System.Collections.ArrayList
    $ig = ''
    if ($null -ne $profInfo) {
        foreach ($c in @($profInfo.info.candidates)) { $null = $cands.Add([pscustomobject][ordered]@{ kind = 'symlink'; name = ''; candidate = [string]$c; source = ('profile:' + $Profile); wildcard = ([string]$c).Contains('*') }) }
        $ig = [string]$profInfo.info.interfaceGuid
        if ($ig -ne '') { $null = $cands.Add([pscustomobject][ordered]@{ kind = 'interfaceGuid'; name = ''; candidate = $ig; source = ('profile:' + $Profile); wildcard = $false }) }
    }
    foreach ($d in @(Get-LctPrfDerivedCandidates -ServiceName $svcName -FileName $fn)) { $null = $cands.Add($d) }
    $iface = $null
    $ifacePaths = New-Object System.Collections.ArrayList
    if ($ig -ne '') {
        $iface = Get-LctPrfInterfaceList -InterfaceGuid $ig
        if ($iface.ok) { foreach ($p in @($iface.items)) { $null = $ifacePaths.Add([pscustomobject][ordered]@{ kind = 'interface'; name = ''; candidate = [string]$p; source = 'interfaceGuid'; wildcard = $false }) } }
        elseif ($iface.error -ne '') { $null = $warnings.Add('设备接口枚举失败: ' + $iface.error) }
    }
    $matchPatterns = New-Object System.Collections.ArrayList
    foreach ($c in @($cands)) {
        $t = ([string]$c.candidate).Trim()
        if ($t -eq '') { continue }
        $leaf = $t
        if ($leaf -match '^\\\?\?\\') { $leaf = $leaf.Substring(4) }
        elseif ($leaf -match '^\\\.\\') { $leaf = $leaf.Substring(4) }
        elseif ($leaf -match '^\\Device\\') { $leaf = $leaf.Substring(8) }
        if ($leaf -ne '' -and -not ($matchPatterns -contains $leaf)) { $null = $matchPatterns.Add($leaf) }
    }
    if (-not [string]::IsNullOrWhiteSpace($svcHint)) { if (-not ($matchPatterns -contains $svcHint)) { $null = $matchPatterns.Add($svcHint) } }
    $nt = Invoke-LctPrfNtEnumerate -Root '\GLOBAL??' -MatchNames @($matchPatterns) -ResolveMatchedTargets
    if ($nt.attempted -and -not $nt.supported) { $null = $warnings.Add('NT 枚举不可用（' + $nt.error + '）⇒ 只用 profile/派生候选集，**不假装枚举成功**；如需枚举 \Device/\GLOBAL?? 请确认 ntdll P/Invoke 可用') }
    $ntPaths = New-Object System.Collections.ArrayList
    foreach ($m in @($nt.matched)) {
        $null = $ntPaths.Add([pscustomobject][ordered]@{ kind = 'symlink'; name = [string]$m.name; candidate = ('\??\' + [string]$m.name); source = 'ntEnum'; wildcard = $false; ntTarget = [string]$m.target })
    }
    $merged = New-Object System.Collections.ArrayList
    $seen = New-Object System.Collections.ArrayList
    foreach ($group in @($ntPaths, $ifacePaths, $cands)) {
        foreach ($c in @($group)) {
            $key = ([string]$c.candidate).ToLower()
            if ($key -eq '' -or ($seen -contains $key)) { continue }
            $null = $seen.Add($key)
            $null = $merged.Add($c)
        }
    }
    $probe = Invoke-LctPrfProbeCandidates -Candidates $merged -Access 0 -NoOpen:$NoCreateFileTest
    if ($probe.handle -ne [IntPtr]::Zero) {
        try { [LctPrfNative]::CloseHandle($probe.handle) | Out-Null } catch { }
    }
    $items = New-Object System.Collections.ArrayList
    foreach ($t in @($probe.tries)) {
        $srcRow = $null
        foreach ($c in @($merged)) { if (([string]$c.candidate).ToLower() -eq ([string]$t.candidate).ToLower()) { $srcRow = $c; break } }
        $ntTarget = ''
        if ($null -ne $srcRow -and $srcRow.PSObject.Properties['ntTarget']) { $ntTarget = [string]$srcRow.ntTarget }
        $null = $items.Add([pscustomobject][ordered]@{
                candidate = $t.candidate; kind = $(if ($null -ne $srcRow) { [string]$srcRow.kind } else { 'unknown' })
                name = $(if ($null -ne $srcRow) { [string]$srcRow.name } else { '' })
                source = $t.source; ntTarget = $ntTarget
                openPath = $t.openPath; wildcard = [bool]$t.wildcard; attempted = [bool]$t.attempted; openable = [bool]$t.ok
                win32Error = [int]$t.win32Error; classification = $t.classification; message = $t.message
            })
    }
    $isFatal = $false
    if (-not $sys.service.exists -and -not $sys.exists) {
        $null = $errors.Add('服务不存在且 .sys 也定位不到：注册表里没有 HKLM\SYSTEM\CurrentControlSet\Services\' + $svcHint + '，回退路径 System32\drivers\' + $svcHint + '.sys 也不存在。可用 driver.list 查看本机驱动服务名（例如 disk / tcpip）。')
        $isFatal = $true
    } elseif (-not $sys.exists) {
        $null = $warnings.Add('服务存在但 .sys 文件定位失败：' + $sys.error)
    }
    if ($probe.verdict -eq 'not-found') { $null = $warnings.Add('所有候选 CreateFile 都返回「设备不存在」：驱动可能未加载，或设备名与候选不符（本模块不猜设备名）') }
    $data = [ordered]@{
        name = $svcName
        file = $fileBlock
        items = @($items)
        count = @($items).Count
        entryCandidates = [pscustomobject][ordered]@{ count = @($items).Count; candidates = @($items) }
        interfaceEnumeration = $iface
        ntEnumeration = [pscustomobject][ordered]@{
            attempted = [bool]$nt.attempted; supported = [bool]$nt.supported; ok = [bool]$nt.ok; root = $nt.root
            error = $nt.error; total = [int]$nt.total; typeCounts = $nt.typeCounts
            matchCount = [int]$nt.matchCount; matched = @($nt.matched); targetResolved = [int]$nt.targetResolved; notes = @($nt.notes)
        }
        openability = [pscustomobject][ordered]@{
            tryCount = [int]$probe.tryCount; okCount = [int]$probe.okCount; wildcardCount = [int]$probe.wildcardCount
            verdict = $probe.verdict; classifications = $probe.classifications; skipped = [bool]$NoCreateFileTest
        }
        notes = @(
            '本次只做 CreateFile 可用性实测（access=0 查询式打开）与错误分类，**没有发送任何 IOCTL**（未知 IOCTL 会蓝屏）。'
            '文件路径解析只用注册表 ImagePath → System32\drivers 回退 → DriverStore 按 SHA256 反查（全部只读）；不写注册表、不改文件。'
            '设备对象名 ↔ 驱动服务名在用户态没有权威映射：NT 枚举只按名字匹配，匹配不上就是 matchCount=0，不做猜测。'
        )
        warnings = @($warnings)
    }
    $null = Write-LctPrfLog -Verb $verb -Level $(if ($isFatal) { 'warn' } else { 'info' }) -Message ('解析 driver.devices: ' + $svcHint + ' file=' + $sys.path + ' verdict=' + $probe.verdict) -Data ([ordered]@{ name = $svcName; file = $sys.path; resolution = $sys.resolution; verdict = $probe.verdict; tryCount = $probe.tryCount })
    if ($isFatal) { return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$data) }
    return [pscustomobject]$data
}
#endregion

#region 导出 6：Invoke-LctDriverCtl（通用原语执行器：默认只预览，-Apply 才 CreateFile + DeviceIoControl）
function Get-LctPrfReadBackPlan {
    # 为写类动作找「读回原值」的动作与写入值字段（拿不到原值 ⇒ 拒绝写，契约 §13.6 第 3 条）
    param($Profile, [string]$ActionName, $WriteAct)
    $o = [ordered]@{ ok = $false; actionName = ''; error = ''; valueFieldName = ''; inFields = @(); outFields = @(); source = '' }
    $actions = Get-LctPrfProp -Bag $Profile -Name 'actions'
    if ($null -eq $actions -or $actions -isnot [System.Collections.IDictionary]) { $o.error = 'profile 没有 actions'; return [pscustomobject]$o }
    $wIn = @(Get-LctPrfProp -Bag $WriteAct -Name 'in' -Default @())
    $writeNames = New-Object System.Collections.ArrayList
    foreach ($f in $wIn) { $null = $writeNames.Add([string](Get-LctPrfProp -Bag $f -Name 'name' -Default '')) }
    $rbName = [string](Get-LctPrfProp -Bag $WriteAct -Name 'readBack' -Default '')
    $o.source = 'action.readBack'
    if ($rbName -eq '') {
        $rbName = [string](Get-LctPrfProp -Bag $Profile -Name 'readBackAction' -Default '')
        $o.source = 'profile.readBackAction'
    }
    if ($rbName -eq '') {
        foreach ($an in @($actions.Keys | Sort-Object)) {
            if ([string]$an -ieq $ActionName) { continue }
            $a = $actions[$an]
            $k = [string](Get-LctPrfProp -Bag $a -Name 'kind' -Default '')
            if ($k -ne 'read' -and ([string]$an) -notmatch '^(?i)k?read') { continue }
            $inNames = New-Object System.Collections.ArrayList
            foreach ($f in @(Get-LctPrfProp -Bag $a -Name 'in' -Default @())) { $null = $inNames.Add([string](Get-LctPrfProp -Bag $f -Name 'name' -Default '')) }
            $shared = 0
            foreach ($n in @($inNames)) { if ($writeNames -contains $n) { $shared++ } }
            if ($shared -gt 0) { $rbName = [string]$an; $o.source = 'auto(kind=read + 共享输入字段)'; break }
        }
    }
    if ($rbName -eq '' -or -not $actions.Contains($rbName)) {
        $o.error = 'profile 没有可用的读回动作（readBack / readBackAction / kind=read 都没有）⇒ 写类原语拒绝执行'
        return [pscustomobject]$o
    }
    $rb = $actions[$rbName]
    $o.actionName = $rbName
    $o.inFields = @(Get-LctPrfProp -Bag $rb -Name 'in' -Default @())
    $o.outFields = @(Get-LctPrfProp -Bag $rb -Name 'out' -Default @())
    if (@($o.outFields).Count -eq 0) { $o.error = ('读回动作 ' + $rbName + ' 没有 out 字段，读不到原值'); return [pscustomobject]$o }
    $outValName = ''
    foreach ($f in @($o.outFields)) {
        if ([string](Get-LctPrfProp -Bag $f -Name 'type' -Default '') -eq 'bytes') { $outValName = [string](Get-LctPrfProp -Bag $f -Name 'name' -Default ''); break }
    }
    if ($outValName -eq '') { $outValName = [string](Get-LctPrfProp -Bag $o.outFields[0] -Name 'name' -Default '') }
    $valName = ''
    foreach ($f in $wIn) {
        if ([string](Get-LctPrfProp -Bag $f -Name 'type' -Default '') -eq 'bytes' -and [string](Get-LctPrfProp -Bag $f -Name 'name' -Default '') -ieq $outValName) { $valName = $outValName; break }
    }
    if ($valName -eq '') {
        foreach ($f in $wIn) {
            if ([string](Get-LctPrfProp -Bag $f -Name 'type' -Default '') -eq 'bytes') { $valName = [string](Get-LctPrfProp -Bag $f -Name 'name' -Default '') }
        }
    }
    if ($valName -eq '') { $o.error = '写动作里找不到 bytes 字段，无法把原值写回去 ⇒ 拒绝执行写'; return [pscustomobject]$o }
    $o.valueFieldName = $valName
    $o.ok = $true
    return [pscustomobject]$o
}

function Write-LctPrfRestoreScript {
    # 生成还原脚本（.ps1 带 BOM + .cmd 纯 ASCII + .json 精确参数）：复刻「把原值写回去」这一步
    param(
        [string]$ProfileId = '', [string]$ActionName = '', [string]$DevicePath = '', [string]$ValueField = '',
        [string]$BeforeHex = '', [string]$AfterHex = '', [string]$Sha256 = '', [bool]$Bsod = $false, $PayloadValues = $null
    )
    $o = [ordered]@{ ok = $false; dir = ''; ps1 = ''; cmd = ''; argsJson = ''; note = ''; error = '' }
    $base = Join-Path (Get-LctPrfVarBase) 'driver-profiles\restore'
    try { $null = Ensure-LctPrfDir -Path $base } catch { $o.error = '创建还原目录失败: ' + $_.Exception.Message; return [pscustomobject]$o }
    $o.dir = $base
    $stamp = (Get-Date -Format 'yyyyMMdd-HHmmss')
    $tag = (ConvertTo-LctPrfSafeName -Text ($ProfileId + '-' + $ActionName)) + '-' + $stamp
    $payload = [ordered]@{}
    if ($null -ne $PayloadValues -and $PayloadValues -is [System.Collections.IDictionary]) {
        foreach ($k in @($PayloadValues.Keys)) { $payload[[string]$k] = $PayloadValues[$k] }
    }
    $payload[$ValueField] = $BeforeHex
    $argsObj = [ordered]@{ profile = $ProfileId; action = $ActionName; payload = $payload; overrideBsod = $true }
    $argsFile = Join-Path $base ($tag + '.json')
    $ps1File = Join-Path $base ($tag + '.ps1')
    $cmdFile = Join-Path $base ($tag + '.cmd')
    try {
        Write-LctPrfTextBom -Path $argsFile -Text (ConvertTo-LctPrfJson -Object $argsObj -Depth 10) | Out-Null
        $engine = Join-Path (Get-LctPrfToolRoot) 'core\Engine.ps1'
        $q = [char]39
        $ls = New-Object System.Collections.ArrayList
        $null = $ls.Add('# LocalConfigTool kwrite 还原脚本（自动生成，只做「把原值写回去」这一步）')
        $null = $ls.Add('#   profile   : ' + (ConvertTo-LctPrfAsciiText -Text $ProfileId))
        $null = $ls.Add('#   action    : ' + (ConvertTo-LctPrfAsciiText -Text $ActionName))
        $null = $ls.Add('#   设备      : ' + (ConvertTo-LctPrfAsciiText -Text $DevicePath))
        $null = $ls.Add('#   原值      : ' + (ConvertTo-LctPrfAsciiText -Text $BeforeHex))
        $null = $ls.Add('#   写入值    : ' + (ConvertTo-LctPrfAsciiText -Text $AfterHex))
        $null = $ls.Add('#   .sys 指纹 : ' + (ConvertTo-LctPrfAsciiText -Text $Sha256))
        $null = $ls.Add('#   bsod 动作 : ' + [string]$Bsod)
        $null = $ls.Add('# 适用条件与写入时一致（同一驱动版本、同一设备）；驱动已换版本先跑 driver.profile.validate。')
        $null = $ls.Add('$ErrorActionPreference = ''Continue''')
        $null = $ls.Add('$engine = ' + $q + ($engine -replace "'", "''") + $q)
        $null = $ls.Add('$argsFile = Join-Path $PSScriptRoot ' + $q + ($tag + '.json') + $q)
        $null = $ls.Add('$pwshExe = Join-Path $env:SystemRoot ' + $q + 'System32\WindowsPowerShell\v1.0\powershell.exe' + $q)
        $null = $ls.Add('$out = & $pwshExe -NoProfile -ExecutionPolicy Bypass -File $engine -Verb ''driver.ctl.send'' -ArgsFile $argsFile -Apply 2>&1')
        $null = $ls.Add('[Console]::Out.WriteLine($out)')
        $null = $ls.Add('[Console]::Out.WriteLine(''还原脚本结束，退出码 = '' + $LASTEXITCODE)')
        Write-LctPrfTextBom -Path $ps1File -Text (($ls) -join "`r`n") | Out-Null
        $cs = New-Object System.Collections.ArrayList
        $null = $cs.Add('@echo off')
        $null = $cs.Add('setlocal')
        $null = $cs.Add('REM LocalConfigTool kwrite restore (generated, ASCII-safe wrapper)')
        $null = $cs.Add('REM profile=' + (ConvertTo-LctPrfAsciiText -Text $ProfileId) + ' action=' + (ConvertTo-LctPrfAsciiText -Text $ActionName))
        $null = $cs.Add('REM If any character shows as ?, run the .ps1 in this folder for the exact values.')
        $null = $cs.Add('powershell -NoProfile -ExecutionPolicy Bypass -File "core\Engine.ps1" -Verb driver.ctl.send -ArgsFile "' + $tag + '.json" -Apply')
        $null = $cs.Add('echo restore finished, last exit code = %ERRORLEVEL%')
        $null = $cs.Add('endlocal')
        Write-LctPrfTextAsciiCrlf -Path $cmdFile -Text (($cs) -join "`r`n") | Out-Null
        $o.ok = $true
        $o.ps1 = $ps1File
        $o.cmd = $cmdFile
        $o.argsJson = $argsFile
        $o.note = ('还原脚本已写在 ' + $base + '（.ps1 精确版 / .cmd 备用）；原值 ' + $BeforeHex)
    } catch { $o.error = '写还原脚本失败: ' + $_.Exception.Message }
    return [pscustomobject]$o
}

function Invoke-LctDriverCtl {
    param(
        [Parameter(Mandatory)][string]$Profile,
        [Parameter(Mandatory)][string]$Action,
        [AllowEmptyString()][string]$Payload = '',
        [switch]$OverrideBsod,
        [switch]$IUnderstand,
        [switch]$SkipFingerprint,
        [switch]$Apply
    )
    $verb = 'driver.ctl.send'
    $errors = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $changes = New-Object System.Collections.ArrayList
    $refused = ''
    $model = [ordered]@{
        mode = $(if ($Apply) { 'apply' } else { 'preview' })
        profile = [ordered]@{ id = [string]$Profile; source = ''; path = ''; schemaOk = $false; engineApi = 0; riskLevel = '' }
        sysFile = $null
        action = [ordered]@{ name = [string]$Action; kind = ''; ioctl = 0; ioctlHex = ''; riskLevel = ''; riskSource = ''; method = 'buffered'; requiresOverrideBsod = $false; requiresUnderstand = $false; openAccess = 'readwrite' }
        request = [ordered]@{ size = 0; hex = ''; hexDump = @(); fields = @(); outFields = @(); outSize = 0; outNote = ''; payloadKeys = @(); method = 'buffered' }
        device = [ordered]@{ strategy = ''; interfaceGuid = ''; candidates = @(); openAttempts = @(); opened = $false; openPath = ''; verdict = 'preview' }
        gate = [ordered]@{ bsodOverride = [bool]$OverrideBsod; understand = [bool]$IUnderstand; skipFingerprint = [bool]$SkipFingerprint; refused = '' }
        result = $null; rawOutHex = ''; bytesReturned = 0; before = $null; after = $null; restore = $null; ioctlSent = $false
        notes = (New-Object System.Collections.ArrayList)
    }
    $found = Find-LctPrfProfile -Id $Profile
    if (-not $found.ok) {
        $null = Write-LctPrfLog -Verb $verb -Level 'warn' -Message $found.error -Data ([ordered]@{ profile = $Profile; action = $Action })
        $model.gate.refused = 'profile-not-found'
        return New-LctResult -Verb $verb -Errors @($found.error) -Data ([pscustomobject]$model)
    }
    $model.profile.id = $found.id
    $model.profile.source = $found.source
    $model.profile.path = $found.path
    $prof = $found.profile
    $profDir = Split-Path -Parent $found.path
    $sch = Test-LctPrfProfileSchema -Profile $prof -ProfilePath $found.path -ExpectedId $found.id
    $model.profile.schemaOk = [bool]$sch.ok
    $model.profile.engineApi = [int]$sch.info.engineApi
    $model.profile.riskLevel = [string]$sch.info.riskLevel
    if (-not $sch.ok) {
        foreach ($e in @($sch.errors)) { $null = $errors.Add('schema: ' + [string]$e) }
        $refused = 'schema'
        $null = $errors.Add('profile 未通过 schema 校验 ⇒ 拒绝执行（契约 §13.6 第 2 条：profile 必须过 validate 才允许执行）')
        $model.gate.refused = $refused
        $null = Write-LctPrfLog -Verb $verb -Level 'warn' -Message ('拒绝执行(schema): ' + $found.id + ' / ' + $Action) -Data ([ordered]@{ errors = @($errors) })
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
    }
    # 指纹门
    $declared = New-Object System.Collections.ArrayList
    if ($sch.info.sha256 -ne '') { $null = $declared.Add($sch.info.sha256) }
    foreach ($x in @($sch.info.sha256AnyOf)) { $null = $declared.Add($x) }
    $svcForFile = ''
    # .sys 定位与设备入口策略无关：有 serviceNameHint 就用它查注册表 ImagePath（strategy 只管设备怎么找）。
    if ([string]$sch.info.serviceNameHint -ne '') { $svcForFile = [string]$sch.info.serviceNameHint }
    $sys = Resolve-LctPrfSysPath -ServiceName $svcForFile -FileName ([string]$sch.info.fileName) -ProfileDir $profDir -Sha256 ([string]$declared[0])
    $fpBlock = [ordered]@{
        path = $sys.path; exists = [bool]$sys.exists; resolution = $sys.resolution; declared = @($declared)
        actual = ''; match = $false; skipped = $false; attempts = @($sys.attempts); service = $sys.service; error = $sys.error
    }
    $fpBlocked = ''
    if (@($declared).Count -eq 0) {
        $fpBlocked = 'profile 没有 target.sha256 ⇒ 无法确认布局版本，拒绝执行'
    } elseif (-not $sys.ok) {
        if ($SkipFingerprint) {
            $fpBlock.skipped = $true
            $null = $warnings.Add('[高危] 无法定位 .sys 比对指纹，已按 -SkipFingerprint 跳过：' + $sys.error)
        } else {
            $fpBlocked = '无法定位 .sys 比对指纹（' + $sys.error + '）⇒ 拒绝执行；确认要跳过请显式加 -SkipFingerprint（会写审计日志）'
        }
    } else {
        $fpBlock.actual = (Get-LctPrfSha256 -Path $sys.path).ToLower()
        $fpBlock.match = ($declared -contains $fpBlock.actual)
        if (-not $fpBlock.match) {
            $fpBlocked = '指纹不符：实际 ' + $fpBlock.actual + ' 不在 ' + (@($declared) -join ' / ') + ' 里（布局错版本必蓝屏）⇒ 拒绝执行；即使加 -SkipFingerprint 也不放行'
        }
    }
    $model.sysFile = [pscustomobject]$fpBlock
    if ($fpBlocked -ne '') {
        $refused = 'fingerprint'
        $null = $errors.Add($fpBlocked)
        $model.gate.refused = $refused
        $null = Write-LctPrfLog -Verb $verb -Level 'warn' -Message ('拒绝执行(fingerprint): ' + $found.id + ' / ' + $Action) -Data ([ordered]@{ reason = $fpBlocked })
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
    }
    # 动作与布局
    $actions = $prof['actions']
    if (-not $actions.Contains($Action)) {
        $refused = 'action-not-found'
        $null = $errors.Add('动作不存在: ' + $Action + '（该 profile 可用动作: ' + ((@($actions.Keys | Sort-Object)) -join ', ') + '）')
        $model.gate.refused = $refused
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
    }
    $act = $actions[$Action]
    $layoutRaw = Get-LctPrfProp -Bag $prof -Name 'layout'
    $layout = [ordered]@{ method = 'buffered'; align = 8; endian = 'little' }
    if ($null -ne $layoutRaw -and $layoutRaw -is [System.Collections.IDictionary]) {
        $layout.method = [string](Get-LctPrfProp -Bag $layoutRaw -Name 'method' -Default 'buffered')
        $layout.align = [int](Get-LctPrfProp -Bag $layoutRaw -Name 'align' -Default 8)
        $layout.endian = [string](Get-LctPrfProp -Bag $layoutRaw -Name 'endian' -Default 'little')
    }
    $kind = [string](Get-LctPrfProp -Bag $act -Name 'kind' -Default '')
    if ($kind -eq '') {
        if ($Action -match '(?i)write') { $kind = 'write' }
        elseif ($Action -match '(?i)read') { $kind = 'read' }
        else { $kind = 'control' }
        $null = $model.notes.Add("动作 '" + $Action + "' 未声明 kind，按名字推断为 '" + $kind + "'（建议在 profile 里显式声明）")
    }
    $ioctlHex = [string](Get-LctPrfProp -Bag $act -Name 'ioctl' -Default '')
    $ioctl = [uint32]0
    if ($ioctlHex -ne '') { $ioctl = [uint32](ConvertTo-LctPrfUInt64 -Value $ioctlHex) }
    $actRisk = ''
    $actRiskSrc = ''
    $ra = Get-LctPrfProp -Bag $act -Name 'risk'
    if ($null -ne $ra) {
        if ($ra -is [System.Collections.IDictionary]) { $actRisk = [string](Get-LctPrfProp -Bag $ra -Name 'level' -Default '') }
        else { $actRisk = [string]$ra }
        $actRiskSrc = 'action.risk'
    }
    if ($actRisk -eq '') { $actRisk = [string]$sch.info.riskLevel; $actRiskSrc = 'profile.risk' }
    $bsodByMethod = ($layout.method -eq 'neither')
    $needsBsod = (($actRisk -eq 'bsod') -or $bsodByMethod)
    $needUnderstand = ($kind -eq 'blindscan')
    $openAccess = [string](Get-LctPrfProp -Bag $act -Name 'openAccess' -Default '')
    if ($openAccess -eq '') {
        $loc0 = Get-LctPrfProp -Bag $prof -Name 'locate'
        if ($null -ne $loc0) { $openAccess = [string](Get-LctPrfProp -Bag $loc0 -Name 'openAccess' -Default '') }
    }
    if ($openAccess -eq '') { $openAccess = 'readwrite' }
    $model.action = [pscustomobject][ordered]@{
        name = $Action; kind = $kind; ioctl = $ioctl; ioctlHex = $ioctlHex; riskLevel = $actRisk; riskSource = $actRiskSrc
        method = $layout.method; requiresOverrideBsod = [bool]$needsBsod; requiresUnderstand = [bool]$needUnderstand; openAccess = $openAccess
    }
    if ($needsBsod -and -not $OverrideBsod) {
        $refused = 'bsod-gate'
        $null = $errors.Add('该动作被标为疑似蓝屏风险（risk.level=' + $actRisk + $(if ($bsodByMethod) { '；layout.method=neither：驱动会直接解引用用户指针，稍有不慎立刻蓝屏' } else { '' }) + '）⇒ 默认禁用。确认已建还原点、清楚后果后加 -OverrideBsod 才放行（契约 §13.6 第 4 条）')
        $null = $warnings.Add('[高危][BSOD] 动作 ' + $Action + ' 是蓝屏风险动作（' + $actRiskSrc + '=' + $actRisk + '），本次已按默认策略拒绝执行')
        $model.gate.refused = $refused
        $null = Write-LctPrfLog -Verb $verb -Level 'warn' -Message ('拒绝执行(bsod-gate): ' + $found.id + ' / ' + $Action) -Data ([ordered]@{ risk = $actRisk; riskSource = $actRiskSrc; method = $layout.method })
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
    }
    if ($needsBsod) { $null = $warnings.Add('[高危][BSOD] 已按 -OverrideBsod 放行蓝屏风险动作 ' + $Action + '（' + $actRiskSrc + '=' + $actRisk + '）：写坏地址/结构会直接蓝屏；本工具已记录原值并生成还原脚本。') }
    if ($needUnderstand -and -not $IUnderstand) {
        $refused = 'blindscan-gate'
        $null = $errors.Add("动作 '" + $Action + "' 是盲扫类（kind=blindscan），可能命中 METHOD_NEITHER 驱动并立刻蓝屏 ⇒ 默认禁用；确认要盲扫必须显式加 -IUnderstand（契约 §13.6 第 4 条）")
        $model.gate.refused = $refused
        $null = Write-LctPrfLog -Verb $verb -Level 'warn' -Message ('拒绝执行(blindscan-gate): ' + $found.id + ' / ' + $Action)
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
    }
    if ($needUnderstand) { $null = $warnings.Add('[高危] 盲扫类动作 ' + $Action + ' 已按 -IUnderstand 放行；METHOD_NEITHER 驱动一碰可能立刻蓝屏。') }
      # payload：三种写法都收
      #   ① JSON 对象：{"addr":"0xFFFFF80142A00000","readSize":4}
      #   ② 简写：addr=0xFFFFF80142A00000,readSize=4
      #   ③ 省略：用 action.presets（profile 里预置的默认值）
      # 值里支持 @ntoskrnl：自动取内核基址（省掉"自己去查地址"）
      $values = @{}
      $payloadText = ([string]$Payload).Trim()
      $presetsBag = $null
      try { $presetsBag = Get-LctPrfProp -Bag $act -Name 'presets' } catch { $presetsBag = $null }
      $presetCount = 0
      if ($null -ne $presetsBag) {
          try {
              $pv = ConvertTo-LctPrfPlain -Value $presetsBag
              if ($pv -is [System.Collections.IDictionary]) { foreach ($k in $pv.Keys) { $values[$k] = $pv[$k]; $presetCount++ } }
          } catch { $null = $warnings.Add('action.presets 解析失败（已忽略）：' + $_.Exception.Message) }
      }
      if ($payloadText -ne '') {
          $parsed = $null
          if ($payloadText -match '^\{') {
              $parsedOk = $false
              try { $parsed = ConvertTo-LctPrfPlain -Value ($payloadText | ConvertFrom-Json); $parsedOk = $true } catch { $parsedOk = $false }
              if ((-not $parsedOk) -or ($parsed -isnot [System.Collections.IDictionary])) {
                  $refused = 'payload'
                  $null = $errors.Add('Payload 看起来是 JSON，但解析失败或不是对象：' + $payloadText)
                  $model.gate.refused = $refused
                  $null = Write-LctPrfLog -Verb $verb -Level 'warn' -Message ('拒绝执行(payload): ' + $found.id + ' / ' + $Action) -Data ([ordered]@{ payload = $payloadText })
                  return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
              }
          } else {
              # 简写：addr=0x...,readSize=4（也接受分号/换行分隔）
              $parsed = @{}
              foreach ($pair in @($payloadText -split '[,;\r\n]+')) {
                  $one = ([string]$pair).Trim()
                  if ($one -eq '') { continue }
                  $eq = $one.IndexOf('=')
                  if ($eq -lt 1) {
                      $refused = 'payload'
                      $null = $errors.Add('简写 payload 每一项必须是 key=value（例如 addr=0xFFFFF80142A00000,readSize=4）；这一项不合格：' + $one)
                      $model.gate.refused = $refused
                      return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
                  }
                  $k = $one.Substring(0, $eq).Trim()
                  $v = $one.Substring($eq + 1).Trim()
                  if ($k -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
                      $refused = 'payload'
                      $null = $errors.Add('简写 payload 的字段名不合法：' + $k)
                      $model.gate.refused = $refused
                      return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
                  }
                  $parsed[$k] = $v
              }
              $null = $warnings.Add('payload 用了简写形式（key=value）：等价于 JSON 对象 ' + (($parsed | ConvertTo-Json -Compress -Depth 4)))
          }
          foreach ($k in $parsed.Keys) { $values[$k] = $parsed[$k] }
      }
      # @ntoskrnl 之类的占位：自动解析成内核基址（只读）
      foreach ($k in @($values.Keys)) {
          $vv = [string]$values[$k]
          if ($vv -match '^@?(ntoskrnl|ntkrnlmp|kernel)$') {
              $kb = $null
              try { $kb = Get-LctKernelBaseAddress } catch { $kb = $null }
              if ($null -ne $kb -and [int64]$kb.address -ne 0) {
                  $values[$k] = ('0x' + ([int64]$kb.address).ToString('X'))
                  $null = $warnings.Add('payload 字段 ' + $k + ' 用了 @' + $vv.TrimStart('@') + '，已自动解析为内核基址 ' + $values[$k] + '（模块 ' + [string]$kb.name + '）')
              } else {
                  $refused = 'payload'
                  $null = $errors.Add('payload 字段 ' + $k + ' 用了 @' + $vv + '，但取内核基址失败（可能未提权或 psapi 不可用）；请显式给地址')
                  $model.gate.refused = $refused
                  return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
              }
          }
      }
      # 安全闸：既没有 presets 也没给 payload，而动作确实需要输入 ⇒ 拒绝
      # （否则字段会按 0 填充，等于向 0 地址发 IOCTL，极可能立刻蓝屏）
      if ($values.Count -eq 0) {
          $insGuard = @(Get-LctPrfProp -Bag $act -Name 'in' -Default @())
          if (@($insGuard).Count -gt 0) {
              $refused = 'no-payload'
              $null = $errors.Add('这个动作没有预置参数（profile 里可加 "presets"），你也没给 payload ⇒ 拒绝执行：否则会向 0 地址发 IOCTL，极可能立刻蓝屏。请至少给关键字段，支持简写，例如：addr=0xFFFFF80142A00000,readSize=4（也可写 addr=@ntoskrnl 自动取内核基址）')
              $model.gate.refused = $refused
              $null = Write-LctPrfLog -Verb $verb -Level 'warn' -Message ('拒绝执行(no-payload): ' + $found.id + ' / ' + $Action)
              return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
          }
      }
      # 动作可声明 require：这些字段必须由人显式给（防止预设默认值掩盖危险输入）
      $reqList = @()
      try { $reqList = @(Get-LctPrfProp -Bag $act -Name 'require' -Default @()) } catch { $reqList = @() }
      if (@($reqList).Count -gt 0) {
          $missingReq = @($reqList | Where-Object { -not $values.ContainsKey([string]$_) })
          if (@($missingReq).Count -gt 0) {
              $refused = 'require'
              $null = $errors.Add('该动作必须显式提供这些字段（不能靠预设/默认值）：' + (@($missingReq) -join ', ') + '。简写示例：addr=@ntoskrnl,readSize=4')
              $model.gate.refused = $refused
              return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
          }
      }
      if ($presetCount -gt 0) { $null = $warnings.Add('已使用 action.presets 预置了 ' + $presetCount + ' 个字段（payload 里的同名值会覆盖它们）') }
    $inFields = @(Get-LctPrfProp -Bag $act -Name 'in' -Default @())
    $outFields = @(Get-LctPrfProp -Bag $act -Name 'out' -Default @())
    $pack = ConvertTo-LctPrfBuffer -Fields $inFields -Layout $layout -Values $values
    if (@($inFields).Count -eq 0) { $pack = [pscustomobject][ordered]@{ ok = $true; error = ''; bytes = (New-Object byte[] 0); size = 0; plan = @() } }
    if (-not $pack.ok) {
        $refused = 'pack'
        $null = $errors.Add('payload 打包失败（' + $Action + '）: ' + [string]$pack.error)
        $model.request.fields = @($pack.plan)
        $model.gate.refused = $refused
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
    }
    if (@($pack.defaulted).Count -gt 0) { $null = $warnings.Add('payload 未提供以下字段，已按 0 填充（padding 类字段可省略；若字段名写错也会落在这里）：' + (@($pack.defaulted) -join ', ')) }
    $outSize = 0
    $outPlan = @()
    $outNote = ''
    if (@($outFields).Count -gt 0) {
        $outSet = Get-LctPrfSyntheticSet -Fields $outFields
        $outPack = ConvertTo-LctPrfBuffer -Fields $outFields -Layout $layout -Values $outSet
        if ($outPack.ok) { $outSize = [int]$outPack.size; $outPlan = @($outPack.plan) }
        else { $outNote = '输出布局含无法静态预判长度的字段（如无 len 的 cstr）: ' + [string]$outPack.error }
    }
    $model.request = [pscustomobject][ordered]@{
        size = [int]$pack.size; hex = (ConvertTo-LctPrfHex -Bytes $pack.bytes); hexDump = @(Format-LctPrfHexDump -Bytes $pack.bytes -Max 256)
        fields = @($pack.plan); outFields = @($outPlan); outSize = $outSize; outNote = $outNote; payloadKeys = @($values.Keys); method = $layout.method
    }
    # 设备候选（执行路径只用 profile 声明的候选）
    $candList = New-Object System.Collections.ArrayList
    $ig = ''
    $locate = Get-LctPrfProp -Bag $prof -Name 'locate'
    if ($null -ne $locate -and $locate -is [System.Collections.IDictionary]) {
        foreach ($c in @(Get-LctPrfProp -Bag $locate -Name 'candidates' -Default @())) { $null = $candList.Add([string]$c) }
        $ig = [string](Get-LctPrfProp -Bag $locate -Name 'interfaceGuid' -Default '')
    }
    $model.device.strategy = [string]$sch.info.strategy
    $model.device.interfaceGuid = $ig
    if ($ig -ne '') {
        $ifc = Get-LctPrfInterfaceList -InterfaceGuid $ig
        if ($ifc.ok) { foreach ($p in @($ifc.items)) { $null = $candList.Add([string]$p) } }
        else { $null = $warnings.Add('设备接口枚举失败（' + $ifc.error + '）：退回 profile 声明的符号链接候选') }
    }
    $model.device.candidates = @($candList)
    if (-not $Apply) {
        $model.gate.refused = ''
        if ($kind -eq 'write') {
            $rbPlan0 = Get-LctPrfReadBackPlan -Profile $prof -ActionName $Action -WriteAct $act
            $null = $changes.Add((New-LctPrfChange -Target ('driver-ctl://' + $found.id + '/' + $Action) -Name ([string]$pack.size + ' 字节输入') -Before '(未读取：预览不发任何 IOCTL)' -After (ConvertTo-LctPrfHex -Bytes $pack.bytes) -Note $(if ($rbPlan0.ok) { '写类动作：-Apply 时会先用 ' + $rbPlan0.actionName + ' 读回原值，再写，并生成还原脚本' } else { '写类动作：profile 没有可用读回动作 ⇒ -Apply 会被拒绝（无原值不写）' })))
        } else {
            $null = $changes.Add((New-LctPrfChange -Target ('driver-ctl://' + $found.id + '/' + $Action) -Name ([string]$pack.size + ' 字节输入') -Before '' -After '(由驱动返回，见 data.result)' -Note '只读/控制类动作：预览不发 IOCTL'))
        }
        $null = $model.notes.Add('预览模式：没有 CreateFile 任何设备、没有发送任何 IOCTL（契约 §13.6 第 1 条）。加 -Apply 才真发。')
        $null = Write-LctPrfLog -Verb $verb -Level 'info' -Message ('预览: ' + $found.id + '/' + $Action + ' ioctl=' + $ioctlHex) -Data ([ordered]@{ profile = $found.id; action = $Action; ioctl = $ioctlHex; inSize = $pack.size; inHex = (ConvertTo-LctPrfHex -Bytes $pack.bytes -Max 64); deviceCandidates = @($candList); applied = $false })
        return New-LctResult -Verb $verb -Warnings @($warnings) -Changes @($changes) -Data ([pscustomobject]$model)
    }
    # -Apply
    if ($kind -eq 'blindscan') {
        $refused = 'blindscan-unsupported'
        $null = $errors.Add('kind=blindscan 的盲扫动作在首版不实现自动扫描（盲扫 METHOD_NEITHER 驱动会立刻蓝屏）；请先在 profile 里写明确切 ioctl 与 risk.level。')
        $model.gate.refused = $refused
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
    }
    if ($ioctlHex -eq '') {
        $refused = 'no-ioctl'
        $null = $errors.Add('动作 ' + $Action + ' 没有声明 ioctl，无法执行（盲扫请显式写出 ioctl 并用 -IUnderstand）')
        $model.gate.refused = $refused
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
    }
    $rbPlan = $null
    if ($kind -eq 'write') {
        $rbPlan = Get-LctPrfReadBackPlan -Profile $prof -ActionName $Action -WriteAct $act
        if (-not $rbPlan.ok) {
            $refused = 'no-before'
            $null = $errors.Add('无原值不写：' + $rbPlan.error + '（契约 §13.6 第 3 条：原语层不得提供「不带还原的写」）')
            $model.gate.refused = $refused
            $null = Write-LctPrfLog -Verb $verb -Level 'warn' -Message ('拒绝执行(no-before): ' + $found.id + ' / ' + $Action) -Data ([ordered]@{ reason = $rbPlan.error })
            return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
        }
    }
    $accessMap = @{ 'none' = 0; 'query' = 0; 'read' = 2147483648; 'write' = 1073741824; 'readwrite' = 3221225472 }
    $accessVal = [uint32]3221225472
    if ($accessMap.ContainsKey($openAccess.ToLower())) { $accessVal = [uint32]$accessMap[$openAccess.ToLower()] }
    $openCands = New-Object System.Collections.ArrayList
    foreach ($c in @($candList)) {
        $op = ConvertTo-LctPrfOpenPath -Candidate ([string]$c)
        if ($op.ok -and -not $op.wildcard) { $null = $openCands.Add([pscustomobject][ordered]@{ candidate = $op.path; source = 'profile' }) }
    }
    $probe = Invoke-LctPrfProbeCandidates -Candidates @($openCands) -Access $accessVal
    $model.device.openAttempts = @($probe.tries)
    $model.device.opened = [bool]($probe.openPath -ne '')
    $model.device.openPath = [string]$probe.openPath
    $model.device.verdict = [string]$probe.verdict
    if (-not $model.device.opened) {
        $refused = 'device-unavailable'
        $null = $errors.Add('无法打开设备（分类=' + $probe.verdict + '）：候选 ' + ((@($candList)) -join ' , ') + ' 全部失败。请先用 driver.devices -Name <service> -Profile ' + $found.id + ' 核对候选入口；本模块不会拿猜的设备名去写。')
        foreach ($t in @($probe.tries)) { if (-not $t.ok -and $t.attempted) { $null = $warnings.Add('CreateFile ' + $t.openPath + ' -> Win32=' + $t.win32Error + ' (' + $t.classification + ')') } }
        $model.gate.refused = $refused
        $null = Write-LctPrfLog -Verb $verb -Level 'warn' -Message ('拒绝执行(device-unavailable): ' + $found.id + ' / ' + $Action) -Data ([ordered]@{ verdict = $probe.verdict; tries = @($probe.tries) })
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
    }
    $handle = $probe.handle
    try {
        $beforeHex = ''
        if ($kind -eq 'write') {
            $rbValues = @{}
            foreach ($f in @($rbPlan.inFields)) {
                $fn2 = [string](Get-LctPrfProp -Bag $f -Name 'name' -Default '')
                if ($values.ContainsKey($fn2)) { $rbValues[$fn2] = $values[$fn2] }
            }
            $rbPack = ConvertTo-LctPrfBuffer -Fields @($rbPlan.inFields) -Layout $layout -Values $rbValues
            if (-not $rbPack.ok) {
                $refused = 'no-before'
                $null = $errors.Add('无原值不写：读回动作 ' + $rbPlan.actionName + ' 的输入无法用当前 payload 构造（' + $rbPack.error + '）⇒ 拒绝执行写')
                $model.gate.refused = $refused
                return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
            }
            $rbIoctlHex = [string](Get-LctPrfProp -Bag $prof['actions'][$rbPlan.actionName] -Name 'ioctl' -Default '')
            $rbIoctl = [uint32](ConvertTo-LctPrfUInt64 -Value $rbIoctlHex)
            $rbOutSize = 0
            $rbOutPack = ConvertTo-LctPrfBuffer -Fields @($rbPlan.outFields) -Layout $layout -Values (Get-LctPrfSyntheticSet -Fields @($rbPlan.outFields))
            if ($rbOutPack.ok) { $rbOutSize = [int]$rbOutPack.size }
            $rbSend = Invoke-LctPrfSendIoctl -Handle $handle -Ioctl $rbIoctl -InBytes $rbPack.bytes -OutSize $rbOutSize -Method $layout.method
            $model.ioctlSent = $true
            $null = $model.notes.Add('读回原值: ioctl=' + $rbIoctlHex + ' -> ' + [string]$rbSend.message)
            if (-not $rbSend.ok) {
                $refused = 'no-before'
                $null = $errors.Add('无原值不写：读回动作 ' + $rbPlan.actionName + ' 发送失败（' + [string]$rbSend.message + '）⇒ 拒绝执行写（契约 §13.6 第 3 条）')
                $model.gate.refused = $refused
                return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
            }
            $beforeHex = ConvertTo-LctPrfHex -Bytes ([byte[]]$rbSend.outBuffer)
            $un = ConvertFrom-LctPrfBuffer -Fields @($rbPlan.outFields) -Layout $layout -Buffer ([byte[]]$rbSend.outBuffer) -Length ([byte[]]$rbSend.outBuffer).Length
            $model.before = [pscustomobject][ordered]@{ action = $rbPlan.actionName; rawHex = $beforeHex; fields = $un.values; ioctl = $rbIoctlHex; bytesReturned = [int]$rbSend.bytesReturned; unpackOk = [bool]$un.ok; unpackError = $un.error; valueField = $rbPlan.valueFieldName; source = $rbPlan.source }
        }
        if ($kind -eq 'write') {
            $rst = Write-LctPrfRestoreScript -ProfileId $found.id -ActionName $Action -DevicePath $model.device.openPath -ValueField $rbPlan.valueFieldName -BeforeHex $beforeHex -AfterHex (ConvertTo-LctPrfHex -Bytes $pack.bytes) -Sha256 ([string]$fpBlock.actual) -Bsod $needsBsod -PayloadValues $values
            $model.restore = $rst
            if (-not $rst.ok) {
                $refused = 'restore-script-failed'
                $null = $errors.Add('还原脚本生成失败 ⇒ 拒绝执行写（不允许「不带还原的写」）：' + $rst.error)
                $model.gate.refused = $refused
                return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
            }
        }
        $send = Invoke-LctPrfSendIoctl -Handle $handle -Ioctl $ioctl -InBytes $pack.bytes -OutSize $outSize -Method $layout.method
        $model.ioctlSent = $true
        $model.bytesReturned = [int]$send.bytesReturned
        if (-not $send.ok) {
            $null = $errors.Add('DeviceIoControl 失败（ioctl=' + $ioctlHex + '）：' + [string]$send.message)
            $null = $model.notes.Add('动作失败，但**没有**写入内核内存（设备未接受该请求）' + $(if ($kind -eq 'write') { '；还原脚本仍已生成，可直接执行' } else { '' }))
            $model.gate.refused = 'ioctl-failed'
            $null = Write-LctPrfLog -Verb $verb -Level 'warn' -Message ('执行失败(ioctl): ' + $found.id + ' / ' + $Action + ' -> ' + [string]$send.message) -Data ([ordered]@{ ioctl = $ioctlHex; win32 = [int]$send.win32Error })
            return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
        }
        if ($null -ne $send.outBuffer -and ([byte[]]$send.outBuffer).Length -gt 0) {
            $model.rawOutHex = ConvertTo-LctPrfHex -Bytes ([byte[]]$send.outBuffer) -Max $script:LctPrfMaxHexDump
        }
        if (@($outFields).Count -gt 0 -and $null -ne $send.outBuffer) {
            $un2 = ConvertFrom-LctPrfBuffer -Fields $outFields -Layout $layout -Buffer ([byte[]]$send.outBuffer) -Length ([byte[]]$send.outBuffer).Length
            if ($un2.ok) { $model.result = [pscustomobject]$un2.values }
            else {
                $model.result = [pscustomobject][ordered]@{ truncated = [bool]$un2.truncated; error = [string]$un2.error; partial = [pscustomobject]$un2.values }
                $null = $warnings.Add('输出解包不完整: ' + [string]$un2.error)
            }
        }
        if ($kind -eq 'write') {
            $rbValues2 = @{}
            foreach ($f in @($rbPlan.inFields)) {
                $fn3 = [string](Get-LctPrfProp -Bag $f -Name 'name' -Default '')
                if ($values.ContainsKey($fn3)) { $rbValues2[$fn3] = $values[$fn3] }
            }
            $rbPack2 = ConvertTo-LctPrfBuffer -Fields @($rbPlan.inFields) -Layout $layout -Values $rbValues2
            if ($rbPack2.ok) {
                $rbIoctl2 = [uint32](ConvertTo-LctPrfUInt64 -Value ([string](Get-LctPrfProp -Bag $prof['actions'][$rbPlan.actionName] -Name 'ioctl' -Default '')))
                $rbOutSize2 = 0
                $op2 = ConvertTo-LctPrfBuffer -Fields @($rbPlan.outFields) -Layout $layout -Values (Get-LctPrfSyntheticSet -Fields @($rbPlan.outFields))
                if ($op2.ok) { $rbOutSize2 = [int]$op2.size }
                $rbSend2 = Invoke-LctPrfSendIoctl -Handle $handle -Ioctl $rbIoctl2 -InBytes $rbPack2.bytes -OutSize $rbOutSize2 -Method $layout.method
                if ($rbSend2.ok) {
                    $afterHex = ConvertTo-LctPrfHex -Bytes ([byte[]]$rbSend2.outBuffer)
                    $un3 = ConvertFrom-LctPrfBuffer -Fields @($rbPlan.outFields) -Layout $layout -Buffer ([byte[]]$rbSend2.outBuffer) -Length ([byte[]]$rbSend2.outBuffer).Length
                    $model.after = [pscustomobject][ordered]@{ rawHex = $afterHex; fields = $un3.values; bytesReturned = [int]$rbSend2.bytesReturned }
                } else { $null = $warnings.Add('写入后复核读回失败（不影响已完成的写入）: ' + [string]$rbSend2.message) }
            }
            $null = $changes.Add((New-LctPrfChange -Target ('driver-ctl://' + $found.id + '/' + $Action) -Name ([string]$pack.size + ' 字节输入') -Before $beforeHex -After (ConvertTo-LctPrfHex -Bytes $pack.bytes) -Note ('写类原语已执行；还原脚本: ' + [string]$model.restore.ps1)))
        } else {
            $null = $changes.Add((New-LctPrfChange -Target ('driver-ctl://' + $found.id + '/' + $Action) -Name ('ioctl=' + $ioctlHex) -Before '' -After $(if ($model.rawOutHex -ne '') { $model.rawOutHex } else { '(无输出缓冲)' }) -Note '只读/控制类动作已执行'))
        }
        $null = $model.notes.Add('已真实执行：CreateFile ' + $model.device.openPath + ' + DeviceIoControl(ioctl=' + $ioctlHex + ')。applied=true 只代表我们执行了这次调用，设备/驱动的判定见 data.result 与 bytesReturned。')
        $null = Write-LctPrfLog -Verb $verb -Level 'change' -Message ('执行完成: ' + $found.id + '/' + $Action + ' ioctl=' + $ioctlHex) -Data ([ordered]@{
                profile = $found.id; action = $Action; ioctl = $ioctlHex; device = $model.device.openPath; inSize = $pack.size
                inHex = (ConvertTo-LctPrfHex -Bytes $pack.bytes -Max 128); bytesReturned = [int]$send.bytesReturned
                outHex = $model.rawOutHex; before = $beforeHex; risk = $actRisk; overrideBsod = [bool]$OverrideBsod
                understand = [bool]$IUnderstand; skipFingerprint = [bool]$SkipFingerprint; restore = $(if ($null -ne $model.restore) { [string]$model.restore.ps1 } else { '' })
            })
        $model.gate.refused = ''
        return New-LctResult -Verb $verb -Applied -Warnings @($warnings) -Changes @($changes) -Data ([pscustomobject]$model)
    } finally {
        if ($handle -ne [IntPtr]::Zero) {
            try { [LctPrfNative]::CloseHandle($handle) | Out-Null } catch { }
        }
    }
}
#endregion

#region 导出 7：Get-LctDriverCtlVerify（canary 握手；默认只做指纹 + 可打开性 + 计划，不发 IOCTL）
function Get-LctDriverCtlVerify {
    param(
        [Parameter(Mandatory)][string]$Profile,
        [switch]$OverrideBsod,
        [switch]$IUnderstand,
        [switch]$SkipFingerprint,
        [switch]$Apply
    )
    $verb = 'driver.ctl.verify'
    $errors = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $found = Find-LctPrfProfile -Id $Profile
    if (-not $found.ok) { return New-LctResult -Verb $verb -Errors @($found.error) }
    $sch = Test-LctPrfProfileSchema -Profile $found.profile -ProfilePath $found.path -ExpectedId $found.id
    if (-not $sch.ok) {
        foreach ($e in @($sch.errors)) { $null = $errors.Add('schema: ' + [string]$e) }
        return New-LctResult -Verb $verb -Errors @($errors)
    }
    $prof = $found.profile
    $profDir = Split-Path -Parent $found.path
    $declared = New-Object System.Collections.ArrayList
    if ($sch.info.sha256 -ne '') { $null = $declared.Add($sch.info.sha256) }
    foreach ($x in @($sch.info.sha256AnyOf)) { $null = $declared.Add($x) }
    $svcForFile = ''
    # .sys 定位与设备入口策略无关：有 serviceNameHint 就用它查注册表 ImagePath（strategy 只管设备怎么找）。
    if ([string]$sch.info.serviceNameHint -ne '') { $svcForFile = [string]$sch.info.serviceNameHint }
    $sys = Resolve-LctPrfSysPath -ServiceName $svcForFile -FileName ([string]$sch.info.fileName) -ProfileDir $profDir -Sha256 ([string]$declared[0])
    $fpMatch = $false
    $actual = ''
    if ($sys.ok) {
        $actual = (Get-LctPrfSha256 -Path $sys.path).ToLower()
        if (@($declared).Count -gt 0) {
            $fpMatch = ($declared -contains $actual)
            if (-not $fpMatch) { $null = $errors.Add('指纹不符：实际 ' + $actual + ' 不在声明里 ⇒ 这个设备就算能打开，也不能证明它就是本 profile 描述的那个驱动版本') }
        } else { $null = $warnings.Add('profile 没有 target.sha256：无法做文件身份证明') }
    } elseif (-not $SkipFingerprint) {
        $null = $errors.Add('无法定位 .sys 比对指纹：' + $sys.error)
    } else { $null = $warnings.Add('按 -SkipFingerprint 跳过指纹（结果不足以证明设备身份）') }
    $locate = Get-LctPrfProp -Bag $prof -Name 'locate'
    $candList = New-Object System.Collections.ArrayList
    $ig = ''
    if ($null -ne $locate -and $locate -is [System.Collections.IDictionary]) {
        foreach ($c in @(Get-LctPrfProp -Bag $locate -Name 'candidates' -Default @())) { $null = $candList.Add([string]$c) }
        $ig = [string](Get-LctPrfProp -Bag $locate -Name 'interfaceGuid' -Default '')
    }
    if ($ig -ne '') {
        $ifc = Get-LctPrfInterfaceList -InterfaceGuid $ig
        if ($ifc.ok) { foreach ($p in @($ifc.items)) { $null = $candList.Add([string]$p) } }
        else { $null = $warnings.Add('设备接口枚举失败: ' + $ifc.error) }
    }
    $probe = Invoke-LctPrfProbeCandidates -Candidates @($candList) -Access 0
    if ($probe.handle -ne [IntPtr]::Zero) { try { [LctPrfNative]::CloseHandle($probe.handle) | Out-Null } catch { } }
    $hs = Get-LctPrfProp -Bag $prof -Name 'handshake'
    $canary = [ordered]@{ declared = [bool]($null -ne $hs); action = ''; ioctl = ''; minOutBytes = 0; sent = $false; ok = $false; message = '' }
    if ($null -ne $hs -and $hs -is [System.Collections.IDictionary]) {
        $canary.action = [string](Get-LctPrfProp -Bag $hs -Name 'action' -Default '')
        $ex = Get-LctPrfProp -Bag $hs -Name 'expect'
        if ($null -ne $ex -and $ex -is [System.Collections.IDictionary]) {
            $canary.ioctl = [string](Get-LctPrfProp -Bag $ex -Name 'ioctl' -Default '')
            $canary.minOutBytes = [int](ConvertTo-LctPrfUInt64 -Value (Get-LctPrfProp -Bag $ex -Name 'minOutBytes' -Default 0))
        }
    }
    $proofLevel = 'none'
    if ($fpMatch) { $proofLevel = 'file-fingerprint' }
    if ($probe.okCount -gt 0) { $proofLevel = 'openable' }
    if ($null -eq $hs) {
        $null = $warnings.Add('profile 未声明 handshake ⇒ 无法证明「这个设备确实是这个驱动」；只能给文件指纹与可打开性（proofLevel=' + $proofLevel + '）')
    } elseif ($Apply) {
        if ($probe.openPath -eq '') {
            $null = $errors.Add('canary 未发送：没有可打开的设备入口（分类=' + $probe.verdict + '）')
        } elseif ($canary.action -eq '' -or -not $prof['actions'].Contains($canary.action)) {
            $null = $errors.Add('canary 未发送：handshake.action 为空或不在 actions 里')
        } else {
            $act = $prof['actions'][$canary.action]
            $layout = [ordered]@{ method = 'buffered'; align = 8; endian = 'little' }
            $lr = Get-LctPrfProp -Bag $prof -Name 'layout'
            if ($null -ne $lr -and $lr -is [System.Collections.IDictionary]) {
                $layout.method = [string](Get-LctPrfProp -Bag $lr -Name 'method' -Default 'buffered')
                $layout.align = [int](Get-LctPrfProp -Bag $lr -Name 'align' -Default 8)
            }
            $actRisk = [string]$sch.info.riskLevel
            $ra = Get-LctPrfProp -Bag $act -Name 'risk'
            if ($null -ne $ra) { $actRisk = [string](Get-LctPrfProp -Bag $ra -Name 'level' -Default $actRisk) }
            if (($actRisk -eq 'bsod' -or $layout.method -eq 'neither') -and -not $OverrideBsod) {
                $null = $errors.Add('canary 动作被标为 bsod 风险 ⇒ 需要 -OverrideBsod 才发送')
            } else {
                $h2 = Invoke-LctPrfCreateFile -Path $probe.openPath -Access 0
                if (-not $h2.ok) {
                    $null = $errors.Add('canary 打开设备失败: ' + [string]$h2.message)
                } else {
                    try {
                        $io2 = [uint32](ConvertTo-LctPrfUInt64 -Value ([string](Get-LctPrfProp -Bag $act -Name 'ioctl' -Default '')))
                        $in2 = @(Get-LctPrfProp -Bag $act -Name 'in' -Default @())
                        $out2 = @(Get-LctPrfProp -Bag $act -Name 'out' -Default @())
                        $p2 = ConvertTo-LctPrfBuffer -Fields $in2 -Layout $layout -Values (Get-LctPrfSyntheticSet -Fields $in2)
                        if (@($in2).Count -eq 0) { $p2 = [pscustomobject][ordered]@{ ok = $true; bytes = (New-Object byte[] 0); size = 0; error = '' } }
                        $osz = 0
                        $o2p = ConvertTo-LctPrfBuffer -Fields $out2 -Layout $layout -Values (Get-LctPrfSyntheticSet -Fields $out2)
                        if ($o2p.ok) { $osz = [int]$o2p.size }
                        if ($osz -lt $canary.minOutBytes) { $osz = $canary.minOutBytes }
                        if ($p2.ok) {
                            $s2 = Invoke-LctPrfSendIoctl -Handle $h2.handle -Ioctl $io2 -InBytes $p2.bytes -OutSize $osz -Method $layout.method
                            $canary.sent = [bool]$s2.sent
                            $canary.ok = [bool]$s2.ok
                            $canary.message = [string]$s2.message
                            if ($s2.ok) {
                                $proofLevel = 'handshake'
                                if ($canary.minOutBytes -gt 0 -and [int]$s2.bytesReturned -lt $canary.minOutBytes) {
                                    $canary.ok = $false
                                    $proofLevel = 'openable'
                                    $null = $warnings.Add('握手返回字节数 ' + [int]$s2.bytesReturned + ' 少于 expect.minOutBytes=' + $canary.minOutBytes)
                                }
                            } else { $null = $errors.Add('canary 握手失败：' + [string]$s2.message) }
                        } else { $null = $errors.Add('canary 输入打包失败: ' + [string]$p2.error) }
                    } finally { [LctPrfNative]::CloseHandle($h2.handle) | Out-Null }
                }
            }
        }
    } else {
        $null = $warnings.Add('未加 -Apply ⇒ 只报告指纹与可打开性，不发送 canary IOCTL（证明强度只到 ' + $proofLevel + '）')
    }
    $data = [ordered]@{
        id = $found.id; source = $found.source; path = $found.path
        proofLevel = $proofLevel
        fileFingerprint = [pscustomobject][ordered]@{ path = $sys.path; exists = [bool]$sys.exists; resolution = $sys.resolution; declared = @($declared); actual = $actual; match = [bool]$fpMatch; skipped = [bool]$SkipFingerprint }
        device = [pscustomobject][ordered]@{ candidates = @($candList); openAttempts = @($probe.tries); opened = [bool]($probe.openPath -ne ''); openPath = $probe.openPath; verdict = $probe.verdict; interfaceGuid = $ig }
        canary = [pscustomobject]$canary
        applied = [bool]$Apply
        limits = @(
            '默认（不加 -Apply）不发任何 IOCTL：只做文件指纹 + CreateFile 可打开性 + canary 计划。'
            'Engine 里 driver.ctl.verify 是 mutating=$false 的 verb，不会带 -Apply 进来；要真发 canary 需直接调用本函数并显式 -Apply。'
        )
    }
    $null = Write-LctPrfLog -Verb $verb -Level $(if ($proofLevel -eq 'handshake') { 'info' } else { 'warn' }) -Message ('canary 校验: ' + $found.id + ' proofLevel=' + $proofLevel) -Data ([ordered]@{ id = $found.id; proofLevel = $proofLevel; fpMatch = $fpMatch; verdict = $probe.verdict; canarySent = $canary.sent })
    return [pscustomobject]$data
}
#endregion

#region 导出 8：Save-LctDriverProfile（草案 → 审定 → 另存为 profile；默认只预览；只写 var\driver-profiles）
function Save-LctDriverProfile {
    param(
        [Parameter(Mandatory)][string]$Id,
        $Json = $null,
        [switch]$Override,
        [switch]$Apply
    )
    $verb = 'driver.profile.save'
    $errors = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $changes = New-Object System.Collections.ArrayList
    $model = [ordered]@{
        id = ([string]$Id).Trim(); path = ''; source = 'user'; exists = $false; wouldOverwrite = $false; overwritten = $false
        validated = $null; bytes = 0; sha256 = ''; backup = ''; readBack = $null; preview = (-not $Apply); mode = $(if ($Apply) { 'apply' } else { 'preview' })
        notes = (New-Object System.Collections.ArrayList)
    }
    # ---- 1) Id 合法性（防路径穿越：'.' 在允许字符集里，所以必须显式拒绝 '..' 与分隔符）----
    $id = $model.id
    if ($id -eq '') {
        $null = $errors.Add('缺少 -Id（保存后的文件名与 profile.id 都取它）')
    } elseif ($id -notmatch '^[A-Za-z0-9._\-]{1,128}$') {
        $null = $errors.Add("Id '$id' 非法（只允许字母/数字/点/下划线/连字符，长度 1..128）")
    } elseif ($id -match '\.\.' -or $id.Contains('/') -or $id.Contains('\')) {
        $null = $errors.Add("Id '$id' 含路径穿越片段（.. / / / \）⇒ 拒绝：只能写 var\driver-profiles\<id>.json")
    }
    if (@($errors).Count -gt 0) {
        return New-LctResult -Verb $verb -Errors @($errors) -Data ([pscustomobject]$model)
    }
    # ---- 2) 解析 profile（字符串或对象都接受；字符串走 BOM 容错）----
    $parsed = $null
    $jsonText = ''
    if ($Json -is [string]) {
        $rawIn = ([string]$Json).TrimStart([char]0xFEFF)
        if ($rawIn.Trim() -eq '') {
            $null = $errors.Add('缺少 profile JSON（-Json 为空）')
        } else {
            try { $parsed = ConvertTo-LctPrfPlain -Value ($rawIn | ConvertFrom-Json) } catch { $null = $errors.Add('JSON 解析失败: ' + $_.Exception.Message) }
        }
    } elseif ($null -eq $Json) {
        $null = $errors.Add('缺少 profile JSON（-Json 必须给字符串或对象）')
    } else {
        $parsed = ConvertTo-LctPrfPlain -Value $Json
    }
    if (@($errors).Count -eq 0 -and $null -eq $parsed) { $null = $errors.Add('profile JSON 解析后为空') }
    if (@($errors).Count -gt 0) {
        return New-LctResult -Verb $verb -Errors @($errors) -Data ([pscustomobject]$model)
    }
    # ---- 3) schema 校验（不合法直接拒，且**不写盘**）----
    $sch = Test-LctPrfProfileSchema -Profile $parsed -ExpectedId $id
    $model.validated = [pscustomobject][ordered]@{ ok = [bool]$sch.ok; errors = @($sch.errors); warnings = @($sch.warnings); kind = [string]$sch.info.kind; engineApi = [int]$sch.info.engineApi; actionCount = [int]$sch.info.actionCount; riskLevel = [string]$sch.info.riskLevel }
    if (-not $sch.ok) {
        foreach ($e in @($sch.errors)) { $null = $errors.Add([string]$e) }
        $null = $errors.Add('schema 校验不通过 ⇒ 拒绝保存（落盘的 profile 必须能被 driver.profile.validate 直接校验）')
        $null = Write-LctPrfLog -Verb $verb -Level 'warn' -Message ('保存被拒(schema): ' + $id) -Data ([ordered]@{ id = $id; errors = @($sch.errors) })
        return New-LctResult -Verb $verb -Errors @($errors) -Data ([pscustomobject]$model)
    }
    foreach ($w in @($sch.warnings)) { $null = $warnings.Add([string]$w) }
    $jsonText = ConvertTo-LctPrfJson -Object $parsed -Depth 14
    $enc = New-Object System.Text.UTF8Encoding($false)
    $wantBytes = $enc.GetByteCount($jsonText)
    # ---- 4) 目标路径（只允许写用户来源目录）----
    $dir = Join-Path (Get-LctPrfVarBase) 'driver-profiles'
    $target = Join-Path $dir ($id + '.json')
    $model.path = $target
    $model.bytes = [int]$wantBytes
    $exists = $false
    try { $exists = [bool](Test-Path -LiteralPath $target -PathType Leaf) } catch { $exists = $false }
    $model.exists = $exists
    $model.wouldOverwrite = $exists
    # .sys 指纹提示（这里不做指纹门：执行时才拦；但要如实告诉操作者本机此刻比不了）
    $declared = New-Object System.Collections.ArrayList
    if ([string]$sch.info.sha256 -ne '') { $null = $declared.Add([string]$sch.info.sha256) }
    foreach ($x in @($sch.info.sha256AnyOf)) { $null = $declared.Add([string]$x) }
    if (@($declared).Count -gt 0) {
        $probe = Resolve-LctPrfSysPath -FileName ([string]$sch.info.fileName) -Sha256 ([string]$declared[0]) -ProfileDir $dir
        if (-not $probe.ok) {
            $null = $warnings.Add('已保存，但本机此刻定位不到 target.fileName 的 .sys ⇒ 指纹无法当场比对；执行前 driver.profile.validate / driver.ctl.send 会再拦一次。')
        }
    }
    # ---- 5) 预览：不落盘 ----
    if (-not $Apply) {
        $null = $changes.Add((New-LctPrfChange -Target $target -Name $id -Before $(if ($exists) { '(将被覆盖：预览未落盘)' } else { '(不存在)' }) -After ('将写入 ' + $wantBytes + ' 字节（UTF-8 无 BOM）') -Note '预览：未写盘；-Apply 才保存'))
        $null = $model.notes.Add('预览模式：只给出目标路径 / 校验结果 / 是否覆盖 / 将写入的字节数，**没有写盘**（契约：写类 verb 默认只预览）。')
        $null = Write-LctPrfLog -Verb $verb -Level 'info' -Message ('预览保存 profile: ' + $id) -Data ([ordered]@{ id = $id; path = $target; exists = $exists; bytes = $wantBytes; applied = $false })
        return New-LctResult -Verb $verb -Warnings @($warnings) -Changes @($changes) -Data ([pscustomobject]$model)
    }
    # ---- 6) 覆盖保护 ----
    if ($exists -and -not $Override) {
        $null = $errors.Add('同名 profile 已存在: ' + $target + ' ⇒ 需显式 -Override 才覆盖（覆盖前会把原文件复制进 var\backups\）')
        $null = Write-LctPrfLog -Verb $verb -Level 'warn' -Message ('保存被拒(已存在): ' + $id) -Data ([ordered]@{ id = $id; path = $target })
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
    }
    # ---- 7) 备份原文件（只复制，不删原文件）----
    $oldSha = ''
    if ($exists) {
        try {
            $oldSha = (Get-LctPrfSha256 -Path $target).ToLower()
            $bdir = Ensure-LctPrfDir -Path (Join-Path (Get-LctPrfVarBase) 'backups\driver-profiles')
            $bname = ($id + '-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.json')
            $bpath = Join-Path $bdir $bname
            [IO.File]::Copy($target, $bpath, $false)
            $newSha = (Get-LctPrfSha256 -Path $bpath).ToLower()
            if ($newSha -ne $oldSha) {
                $null = $errors.Add('备份校验失败：备份文件 ' + $bpath + ' 的 SHA256=' + $newSha + ' 与原文件 ' + $oldSha + ' 不一致 ⇒ 拒绝覆盖写入')
                $model.backup = $bpath
                return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
            }
            $model.backup = $bpath
            $null = $model.notes.Add('覆盖前已把原文件复制到备份: ' + $bpath + '（原文件未删、内容未改）')
        } catch {
            $null = $errors.Add('备份原文件失败 ⇒ 拒绝覆盖写入: ' + $_.Exception.Message)
            return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
        }
    }
    # ---- 8) 写盘（UTF-8 **不带 BOM**：JSON 是数据不是脚本）----
    try {
        $null = Ensure-LctPrfDir -Path $dir
        [IO.File]::WriteAllText($target, $jsonText, $enc)
    } catch {
        $null = $errors.Add('写盘失败: ' + $_.Exception.Message)
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
    }
    # ---- 9) 回读比对（逐字符 + 字节数 + 重新解析 + 重新跑 schema）----
    $rb = [ordered]@{ match = $false; textMatch = $false; bytes = 0; id = ''; schemaOk = $false; sha256 = ''; bomPresent = $false; error = '' }
    try {
        $b = [IO.File]::ReadAllBytes($target)
        $rb.bytes = $b.Length
        $rb.sha256 = (Get-LctPrfSha256 -Path $target).ToLower()
        if ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) { $rb.bomPresent = $true }
        $readBack = [IO.File]::ReadAllText($target, [Text.Encoding]::UTF8)
        $rbBody = $readBack.TrimStart([char]0xFEFF)
        $rb.textMatch = ($rbBody -ceq $jsonText)
        $rbParsed = ConvertTo-LctPrfPlain -Value ($rbBody | ConvertFrom-Json)
        $rb.id = [string](Get-LctPrfProp -Bag $rbParsed -Name 'id' -Default '')
        $rbSch = Test-LctPrfProfileSchema -Profile $rbParsed -ExpectedId $id
        $rb.schemaOk = [bool]$rbSch.ok
        $rb.match = ([bool]$rb.textMatch -and $rb.bytes -eq [int]$wantBytes -and $rb.id -eq $id -and [bool]$rb.schemaOk -and -not $rb.bomPresent)
    } catch { $rb.error = '回读失败: ' + $_.Exception.Message }
    $model.sha256 = [string]$rb.sha256
    $model.readBack = [pscustomobject]$rb
    if (-not $rb.match) {
        $null = $errors.Add('回读比对不一致 ⇒ 不报成功（textMatch=' + $rb.textMatch + ' bytes=' + $rb.bytes + '/' + $wantBytes + ' id=' + $rb.id + ' schemaOk=' + $rb.schemaOk + ' bom=' + $rb.bomPresent + ' ' + $rb.error + '）')
        $null = Write-LctPrfLog -Verb $verb -Level 'error' -Message ('保存回读不一致: ' + $id) -Data ([pscustomobject]$rb)
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data ([pscustomobject]$model)
    }
    $model.overwritten = $exists
    $null = $changes.Add((New-LctPrfChange -Target $target -Name $id -Before $(if ($exists) { $oldSha } else { '(不存在)' }) -After ([string]$rb.sha256) -Note $(if ($exists) { '覆盖保存（原文件已备份，未删除）' } else { '新建保存（UTF-8 无 BOM）' })))
    $null = $model.notes.Add('已保存到用户来源目录 var\driver-profiles（内置来源 core\driver-profiles 不会被本 verb 写入）。')
    $null = Write-LctPrfLog -Verb $verb -Level 'change' -Message ('保存 profile: ' + $id) -Data ([ordered]@{ id = $id; path = $target; bytes = [int]$rb.bytes; sha256 = $rb.sha256; overwritten = $exists; backup = $model.backup; validated = $sch.ok })
    return New-LctResult -Verb $verb -Applied -Warnings @($warnings) -Changes @($changes) -Data ([pscustomobject]$model)
}
#endregion

# ---------------------------------------------------------------------
# 内核基址（给 payload 里的 @ntoskrnl 用；也让"我自己查地址"这一步消失）
# ---------------------------------------------------------------------
$script:LctKbNativeLoaded = $false

function Ensure-LctKbNative {
    if ($script:LctKbNativeLoaded) { return }
    $code = @"
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class LctKbNative {
    [DllImport("psapi.dll", SetLastError = true)]
    public static extern bool EnumDeviceDrivers(IntPtr[] lpImageBase, uint cb, out uint lpcbNeeded);
    [DllImport("psapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern int GetDeviceDriverFileName(IntPtr lpImageBase, StringBuilder lpFilename, int nSize);
    [DllImport("psapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern int GetDeviceDriverBaseName(IntPtr lpImageBase, StringBuilder lpBaseName, int nSize);
}
"@
    Add-Type -TypeDefinition $code -Language CSharp -ErrorAction Stop
    $script:LctKbNativeLoaded = $true
}

function Get-LctKernelBaseAddress {
    # 取内核镜像（ntoskrnl/ntkrnlmp）加载基址；只读。非管理员时系统不会给出基址，这里如实报错。
    param([int]$Max = 1024)
    $out = [ordered]@{ ok = $false; address = 0; name = ''; path = ''; error = ''; count = 0 }
    try { Ensure-LctKbNative } catch { $out.error = '加载 psapi 失败：' + $_.Exception.Message; return [pscustomobject]$out }
    try {
        $arr = New-Object IntPtr[] $Max
        $needed = [uint32]0
        $okCall = [LctKbNative]::EnumDeviceDrivers($arr, [uint32]($Max * [IntPtr]::Size), [ref]$needed)
        if (-not $okCall) {
            $out.error = 'EnumDeviceDrivers 失败（非管理员时常见）：' + (New-Object ComponentModel.Win32Exception([Runtime.InteropServices.Marshal]::GetLastWin32Error())).Message
            return [pscustomobject]$out
        }
        $n = [int]($needed / [IntPtr]::Size)
        if ($n -gt $Max) { $n = $Max }
        $out.count = $n
        $pick = $null
        for ($i = 0; $i -lt $n; $i++) {
            $base = $arr[$i]
            if ($base -eq [IntPtr]::Zero) { continue }
            $sbName = New-Object Text.StringBuilder 512
            $lenName = [LctKbNative]::GetDeviceDriverBaseName($base, $sbName, 512)
            $nm = ''
            if ($lenName -gt 0) { $nm = $sbName.ToString() }
            $addr = [int64]$base.ToInt64()
            if ($null -eq $pick -and $nm -match '^(ntoskrnl|ntkrnlmp|ntkrnlpa|ntoskrnl\.exe)$') {
                $sbPath = New-Object Text.StringBuilder 1024
                $lenPath = [LctKbNative]::GetDeviceDriverFileName($base, $sbPath, 1024)
                $pth = ''
                if ($lenPath -gt 0) { $pth = $sbPath.ToString() }
                $pick = [pscustomobject][ordered]@{ name = $nm; address = $addr; path = $pth }
            }
        }
        if ($null -ne $pick -and [int64]$pick.address -ne 0) {
            $out.ok = $true
            $out.address = [int64]$pick.address
            $out.name = [string]$pick.name
            $out.path = [string]$pick.path
        } else {
            $out.error = '没有枚举到内核镜像的基址（未提权时系统会隐藏基址）：请以管理员运行，或显式给出地址'
        }
    } catch { $out.error = '异常：' + $_.Exception.Message }
    return [pscustomobject]$out
}

# =====================================================================
# 跳转表分派识别（Get-LctDriverDispatch）
#
# 背景：MSVC 把 switch(IoControlCode) 编译成跳转表时，文件里**没有** IOCTL 常量，
#       所以正则找 CMP imm32 完全失效（实测 rtcore64：0x80002048 在文件里 0 处）。
#       本函数用「字节扫描找锚点 + rizin 反汇编小窗口读参数」把它修回来。
#
# 为什么不用 rizin 全量反汇编：实测 20KB .text 要 16 秒、100KB 要 90+ 秒（超时）。
# 而只反汇编锚点前后 104 字节 → 336ms，快 50-300 倍。
#
# 为什么不能纯字节扫描算基址：`3B 05 00 00 8B 40` 里的 05 是 ModRM 字节，
#       会被误当成 `add eax, imm32`（实测把基址算成 0xBF750000）。必须有指令边界。
#
# 返回：
#   @{ ok; hit; base; count; ioctlRange; movsxdVa; cmpImm; addText; reason; ms; method }
# =====================================================================

function Get-LctPrfRizinPath {
    foreach ($c in @('rizin', 'D:\Rizin\bin\rizin.exe', 'C:\Program Files\rizin\bin\rizin.exe', 'C:\Program Files\rizin\rizin.exe')) {
        try {
            $p = Get-Command $c -ErrorAction Stop
            if ($null -ne $p) { return $p.Source }
        } catch {
            if (Test-Path -LiteralPath $c) { return $c }
        }
    }
    return ''
}

function Invoke-LctPrfRizin {
    param([string]$RzPath, [string[]]$CmdArgs, [int]$TimeoutSec = 30)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $RzPath
    $argList = @()
    foreach ($a in $CmdArgs) {
        $s = [string]$a
        if ($s -match '[\s"]') { $argList += ('"' + ($s -replace '"', '\"') + '"') } else { $argList += $s }
    }
    $psi.Arguments = ($argList -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $out = ''
    try {
        $p = [System.Diagnostics.Process]::Start($psi)
        $ot = $p.StandardOutput.ReadToEndAsync()
        $et = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit([Math]::Max(1000, $TimeoutSec * 1000))) { try { $p.Kill() } catch { } }
        try { $out = [string]$ot.Result } catch { }
    } catch { }
    return ($out -replace '\x1b\[[0-9;]*[A-Za-z]', '')
}

function Get-LctPrfJumpTable {
    <#
    .SYNOPSIS 识别驱动的 IOCTL 跳转表分派，提取基址与表大小
    .DESCRIPTION
      字节扫描找锚点（movsxd rax, dword [reg+reg*4] 的编码），
      再用 rizin 只反汇编锚点前 104 字节（有指令边界），精确读 add/sub + cmp。
      没有 rizin 时降级：只报"发现跳转表结构"，不给基址（避免误报）。
    #>
    param([Parameter(Mandatory)][string]$Path)
    $res = [ordered]@{
        ok = $false; hit = $false; base = ''; count = 0; ioctlRange = ''
        movsxdVa = ''; cmpImm = -1; addText = ''; reason = ''; ms = 0
        method = 'bytes-anchor+rizin-window'; degraded = $false
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    if (-not (Test-Path -LiteralPath $Path)) { $res.reason = '文件不存在'; return [pscustomobject]$res }
    $bytes = $null
    try { $bytes = [IO.File]::ReadAllBytes($Path) } catch { $res.reason = '读取失败'; return [pscustomobject]$res }

    # 1) 字节扫描找锚点：movsxd reg, dword [base+reg*4]
    $movs = New-Object System.Collections.ArrayList
    for ($i = 0; $i -le ($bytes.Length - 4); $i++) {
        if ($bytes[$i] -ne 0x63) { continue }
        $modrm = $bytes[$i + 1]
        if ($modrm -notin @(0x04, 0x0C, 0x14, 0x1C, 0x24, 0x2C, 0x34, 0x3C)) { continue }
        $sib = $bytes[$i + 2]
        $scale = ($sib -shr 6) -band 3
        $index = ($sib -shr 3) -band 7
        if ($scale -eq 2 -and $index -ne 4) { $null = $movs.Add($i) }
    }
    if (@($movs).Count -eq 0) {
        $sw.Stop(); $res.ms = $sw.ElapsedMilliseconds; $res.ok = $true
        $res.reason = '没有跳转表锚点（不是 jmp-table 分派，可能是 cmp 链或没有 IOCTL 分派）'
        return [pscustomobject]$res
    }

    $rz = Get-LctPrfRizinPath
    if ($rz -eq '') {
        $sw.Stop(); $res.ms = $sw.ElapsedMilliseconds; $res.ok = $true
        $res.degraded = $true; $res.hit = $true
        $res.reason = '无 rizin：只能确认存在跳转表结构，无法精确读基址/范围'
        return [pscustomobject]$res
    }

    # 2) 段表（文件偏移 → VA）
    $secOut = Invoke-LctPrfRizin -RzPath $rz -CmdArgs @('-q', '-c', 'iS', $Path) -TimeoutSec 20
    $secMap = New-Object System.Collections.ArrayList
    foreach ($ln in @($secOut -split "`r?`n")) {
        if ($ln -match '^\s*0x([0-9a-fA-F]+)\s+0x([0-9a-fA-F]+)\s+0x([0-9a-fA-F]+)') {
            $null = $secMap.Add([pscustomobject]@{
                    paddr = [Convert]::ToInt64($matches[1], 16)
                    size  = [Convert]::ToInt64($matches[2], 16)
                    vaddr = [Convert]::ToInt64($matches[3], 16)
                })
        }
    }

    # 3) 对每个锚点：看后面 24 字节内有没有 jmp reg，有则反汇编前 104 字节读参数
    foreach ($mo in $movs) {
        $hasJmp = $false
        for ($k = $mo + 3; $k -le [Math]::Min($mo + 24, $bytes.Length - 2); $k++) {
            if ($bytes[$k] -eq 0xFF -and $bytes[$k + 1] -ge 0xE0 -and $bytes[$k + 1] -le 0xE7) { $hasJmp = $true; break }
        }
        if (-not $hasJmp) { continue }

        $va = [int64]0
        foreach ($s in @($secMap)) {
            if ($mo -ge $s.paddr -and $mo -lt ($s.paddr + $s.size)) { $va = $s.vaddr + ($mo - $s.paddr); break }
        }
        if ($va -le 0) { continue }

        $asmOut = Invoke-LctPrfRizin -RzPath $rz -CmdArgs @('-q', '-A', '-c', ('pD 104 @ ' + ($va - 80)), $Path) -TimeoutSec 30
        $baseVal = $null
        $countVal = $null
        foreach ($ln in @($asmOut -split "`r?`n")) {
            if ($ln -notmatch '0x([0-9a-fA-F]{6,})') { continue }
            $lineVa = [Convert]::ToInt64($matches[1], 16)
            # 只解析锚点**之前** 40 字节：之后的 cmp 是别的检查（实测有 cmp edx,0x30 是长度检查）
            if ($lineVa -lt ($va - 40) -or $lineVa -ge $va) { continue }
            if ($ln -match '\b(add|sub)\s+(eax|ecx|edx)\s*,\s*(0x[0-9a-fA-F]+)') {
                $op = $matches[1]
                $imm = [Convert]::ToUInt64(($matches[3] -replace '^0x', ''), 16)
                if ($op -eq 'sub') { $baseVal = $imm }
                else { $baseVal = ([uint64]0x100000000 - $imm) -band 0xFFFFFFFF }
                $res.addText = ($op + ' 0x' + ('{0:X}' -f $imm))
            }
            if ($null -eq $countVal -and $ln -match '\bcmp\s+(eax|ecx|edx)\s*,\s*(0x[0-9a-fA-F]+)') {
                $countVal = [Convert]::ToInt32(($matches[2] -replace '^0x', ''), 16) + 1
            }
        }
        if ($null -ne $countVal -and $countVal -ge 1 -and $countVal -le 4096) {
            $res.ok = $true
            $res.hit = $true
            $res.count = $countVal
            $res.cmpImm = $countVal - 1
            $res.movsxdVa = ('0x{0:X}' -f $va)
            if ($null -ne $baseVal -and $baseVal -gt 0) {
                $res.base = ('0x{0:X}' -f $baseVal)
                $res.ioctlRange = ('0x{0:X}..0x{1:X}' -f $baseVal, ($baseVal + $countVal - 1))
            } else { $res.base = '?'; $res.reason = '识别到跳转表但基址未知（add/sub 未命中）' }
            $sw.Stop(); $res.ms = $sw.ElapsedMilliseconds
            return [pscustomobject]$res
        }
    }

    $sw.Stop(); $res.ms = $sw.ElapsedMilliseconds; $res.ok = $true
    $res.reason = ('有 ' + @($movs).Count + ' 个锚点，但没配套 add+cmp 链条')
    return [pscustomobject]$res
}

function Get-LctPrfFunctionDisasm {
    <#
    .SYNOPSIS driver.desasm.function：只反汇编驱动里的一个函数（给锚点用）
    .DESCRIPTION
      「动态定位 → 静态精读」流水线的第二棒。
      输入是 driver.vm.anchor 给出的 RVA（如 IOCTL 分派的 0x1450），
      只反汇编那一段，不再全扫 .text —— 所以不存在"覆盖率"问题。

      自动提取：
        · add eax, imm32   → IOCTL 基址 = 0x100000000 - imm32
        · cmp eax, imm     → 分派表大小 = imm + 1
        · lea r8, [addr]   → 跳转表地址（字节表 / 偏移表）
        · movsxd + jmp reg → 两级间接跳转
        · cmp byte [reg], imm → IRP 类型检查（0x0E = IRP_MJ_DEVICE_CONTROL）
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Rva,
        [int]$Bytes = 512
    )
    $res = [ordered]@{
        ok = $false; path = ''; imageBase = ''; rva = ''; va = ''; fileOffset = ''
        count = 0; disassembly = @(); features = [ordered]@{}; reason = ''; ms = 0
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    if (-not (Test-Path -LiteralPath $Path)) { $res.reason = '文件不存在'; return [pscustomobject]$res }
    if ($Bytes -le 0) { $Bytes = 512 }
    if ($Bytes -gt 8192) { $Bytes = 8192 }
    $res.path = (Resolve-Path -LiteralPath $Path).ProviderPath

    # ---- 1) 手工 PE 解析（不依赖 rizin，先把 RVA 映射搞对）----
    $b = $null
    try { $b = [IO.File]::ReadAllBytes($Path) } catch { $res.reason = '读取失败'; return [pscustomobject]$res }
    if ($b.Length -lt 0x40 -or $b[0] -ne 0x4D -or $b[1] -ne 0x5A) { $res.reason = '不是 PE 文件'; return [pscustomobject]$res }
    $lfanew = [BitConverter]::ToInt32($b, 0x3C)
    if ($lfanew -le 0 -or ($lfanew + 24) -ge $b.Length) { $res.reason = 'e_lfanew 非法'; return [pscustomobject]$res }
    if ([BitConverter]::ToUInt32($b, $lfanew) -ne 0x4550) { $res.reason = 'PE 签名不对'; return [pscustomobject]$res }
    $numSec = [BitConverter]::ToUInt16($b, $lfanew + 6)
    $optSize = [BitConverter]::ToUInt16($b, $lfanew + 20)
    $optOff = $lfanew + 24
    $magic = [BitConverter]::ToUInt16($b, $optOff)
    $imageBase = if ($magic -eq 0x20B) { [BitConverter]::ToInt64($b, $optOff + 0x18) } else { [int64][BitConverter]::ToInt32($b, $optOff + 0x1C) }
    $secOff = $optOff + $optSize
    $res.imageBase = ('0x' + $imageBase.ToString('X'))

    # ---- 2) RVA 解析 ----
    $rvaVal = 0L
    $rvaText = ([string]$Rva).Trim()
    try {
        if ($rvaText -match '^0[xX]') { $rvaVal = [Convert]::ToInt64($rvaText.Substring(2), 16) }
        else { $rvaVal = [Convert]::ToInt64($rvaText, 16) }
    } catch { $res.reason = 'RVA 解析失败: ' + $Rva; return [pscustomobject]$res }
    $res.rva = ('0x' + $rvaVal.ToString('X'))
    $res.va = ('0x' + ($imageBase + $rvaVal).ToString('X'))

    # RVA -> 文件偏移
    $fo = -1L
    $secName = ''
    for ($i = 0; $i -lt $numSec; $i++) {
        $o = $secOff + $i * 40
        if (($o + 40) -gt $b.Length) { break }
        $nm = [Text.Encoding]::ASCII.GetString($b, $o, 8).TrimEnd([char]0)
        $vs = [BitConverter]::ToInt32($b, $o + 8)
        $va = [BitConverter]::ToInt32($b, $o + 12)
        $ra = [BitConverter]::ToInt32($b, $o + 20)
        if ($vs -le 0) { $vs = [BitConverter]::ToInt32($b, $o + 16) }
        if ($rvaVal -ge $va -and $rvaVal -lt ($va + $vs)) { $fo = $ra + ($rvaVal - $va); $secName = $nm; break }
    }
    if ($fo -lt 0) { $res.reason = 'RVA 0x' + $rvaVal.ToString('X') + ' 不落在任何节里'; $sw.Stop(); $res.ms = $sw.ElapsedMilliseconds; $res.ok = $true; return [pscustomobject]$res }
    $res.fileOffset = ('0x' + $fo.ToString('X'))
    $features = [ordered]@{ section = $secName }

    # ---- 3) rizin 只反汇编这一段 ----
    $rz = Get-LctPrfRizinPath
    if ([string]::IsNullOrWhiteSpace($rz)) {
        $features.rizin = 'not-found'
        $res.features = $features
        $res.reason = '没有 rizin，只能给出 RVA/文件偏移映射'
        $sw.Stop(); $res.ms = $sw.ElapsedMilliseconds; $res.ok = $true
        return [pscustomobject]$res
    }
    $features.rizin = $rz
    $addr = $imageBase + $rvaVal
    # 注意：'pd N' 是【N 条指令】且遇跳转就停（线性流断）；'pD N' 是【N 字节】会继续往下。
    # 分派函数开头就有一个 jne，所以必须用 pD。另外 rizin 默认带 ANSI 颜色码，必须关（Invoke-LctPrfRizin 还会再剥一次）。
    $txt = Invoke-LctPrfRizin -RzPath $rz -CmdArgs @('-q', '-e', 'asm.lines=false', '-e', 'scr.color=0', '-c', ('pD ' + $Bytes + ' @ 0x' + $addr.ToString('X')), $res.path) -TimeoutSec 60

    # ---- 4) 解析反汇编 ----
    $insns = New-Object System.Collections.ArrayList
    foreach ($line in ($txt -split "`r?`n")) {
        $t = $line.Trim()
        if ($t -eq '') { continue }
        # 形如: 0x00011450      mov   qword [rsp + 0x10], rdx
        if ($t -match '^(0x[0-9a-fA-F]+)\s+(\S+)(?:\s+(.*))?$') {
            $null = $insns.Add([pscustomobject][ordered]@{
                address = $matches[1]
                mnemonic = $matches[2]
                operands = [string]$matches[3]
                text = $t
            })
        }
    }
    $res.disassembly = @($insns)
    $res.count = @($insns).Count

    # ---- 5) 特征提取 ----
    $allText = (@($insns) | ForEach-Object { $_.text }) -join "`n"
    # add eax, imm32  (RTCore64 的 ioctl 基址)
    $mAdd = [regex]::Match($allText, '(?im)^\s*0x[0-9a-f]+\s+add\s+(?:eax|rax),\s*0x([0-9a-f]+)')
    if ($mAdd.Success) {
        $imm = [Convert]::ToInt64($mAdd.Groups[1].Value, 16)
        $features.addImm = ('0x' + $imm.ToString('X'))
        if ($imm -gt 0 -and $imm -lt 0x100000000L) {
            # 典型: +0x7FFFE000 => 基址 0x80002000（32 位回绕）
            $baseVal = (0x100000000L - $imm) -band 0xFFFFFFFFL
            $features.ioctlBase = ('0x' + $baseVal.ToString('X'))
        }
    }
    # cmp eax, imm8/imm32
    $mCmp = [regex]::Match($allText, '(?im)^\s*0x[0-9a-f]+\s+cmp\s+(?:eax|rax),\s*0x([0-9a-f]+)')
    if ($mCmp.Success) {
        $imm = [Convert]::ToInt64($mCmp.Groups[1].Value, 16)
        $features.cmpImm = ('0x' + $imm.ToString('X'))
        $features.tableSize = [int]($imm + 1)
        if ($null -ne $features.ioctlBase) {
            $bVal = [Convert]::ToInt64([string]$features.ioctlBase, 16)
            $features.ioctlRange = ('0x' + $bVal.ToString('X') + '..0x' + ($bVal + $imm).ToString('X'))
        }
    }
    # lea reg, [addr]  (跳转表地址)
    $leas = New-Object System.Collections.ArrayList
    foreach ($m in [regex]::Matches($allText, '(?im)^\s*0x[0-9a-f]+\s+lea\s+(\w+),\s*\[(0x[0-9a-f]+)\]')) {
        $null = $leas.Add([pscustomobject]@{ reg = $m.Groups[1].Value; address = $m.Groups[2].Value })
    }
    if (@($leas).Count -gt 0) { $features.leaTargets = @($leas) }
    # movzx（字节表）/ movsxd（偏移表）
    if ($allText -match '(?im)^\s*0x[0-9a-f]+\s+movzx\s+\w+,\s*byte\s*\[') { $features.hasByteTable = $true }
    if ($allText -match '(?im)^\s*0x[0-9a-f]+\s+movsxd\s+\w+,\s*dword\s*\[') { $features.hasOffsetTable = $true }
    if ($allText -match '(?im)^\s*0x[0-9a-f]+\s+jmp\s+(?:rax|eax|r\d+)') { $features.hasIndirectJump = $true }
    $features.jumpTableKind = $(if ($features.hasByteTable -and $features.hasOffsetTable) { 'two-level' } elseif ($features.hasOffsetTable) { 'offset-only' } else { 'none' })
    # cmp byte [reg], imm  (IRP 类型检查)
    $mIrp = [regex]::Match($allText, '(?im)^\s*0x[0-9a-f]+\s+cmp\s+byte\s*\[[^\]]+\],\s*0x([0-9a-f]+)')
    if ($mIrp.Success) {
        $v = [Convert]::ToInt64($mIrp.Groups[1].Value, 16)
        $features.irpTypeCheck = ('0x' + $v.ToString('X'))
        $features.irpTypeName = $(switch ($v) {
            0 { 'IRP_MJ_CREATE' } 2 { 'IRP_MJ_CLOSE' } 3 { 'IRP_MJ_READ' } 4 { 'IRP_MJ_WRITE' }
            14 { 'IRP_MJ_DEVICE_CONTROL' } 15 { 'IRP_MJ_INTERNAL_DEVICE_CONTROL' } default { 'IRP#0x' + $v.ToString('X') }
        })
    }
    # 直接调用 / 校验
    if ($allText -match '(?im)^\s*0x[0-9a-f]+\s+call\s+') { $features.hasCall = $true }
    $features.dispatchRecognized = ($null -ne $features.ioctlBase -and $null -ne $features.tableSize)
    $res.features = $features
    $res.ok = $true
    if ($features.dispatchRecognized) {
        $res.reason = '识别到 IOCTL 分派：基址 ' + [string]$features.ioctlBase + '，表大小 ' + [string]$features.tableSize
    } else {
        $res.reason = '反汇编完成，但没有识别到 add/cmp 形式的 IOCTL 分派（可能不是 IOCTL 处理函数，或用了别的比较方式）'
    }
    $sw.Stop()
    $res.ms = $sw.ElapsedMilliseconds
    return [pscustomobject]$res
}

function Get-LctPrfDispatchMap {
    <#
    .SYNOPSIS driver.desasm.dispatchmap：枚举跳转表，把每个 IOCTL 码映射到它的 case 分支
    .DESCRIPTION
      「分析」这一棒的第二步：driver.desasm.function 给出两张表的地址，
      这里把表内容读出来，直接算出「哪个码进哪个分支」。

        字节表[85]     每个码 -> case 组号
        偏移表[group]  组号   -> 相对 case 基址的偏移
        target = caseBase + offset[group]

      输出：每个有效码 -> 处理分支 RVA；以及"默认分支"（通常是 default:，落进来的都是无效码）。

      这一步不需要再反汇编 —— 表就是结论。
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Rva,
        [string]$IoBase = '',
        [int]$Count = 0,
        [int]$Bytes = 600
    )
    $res = [ordered]@{
        ok = $false; path = ''; imageBase = ''; ioctlBase = ''; count = 0
        byteTableRva = ''; offsetTableRva = ''; caseBaseRva = ''
        uniqueTargets = 0; handlers = @(); defaultTarget = ''; defaultCount = 0
        validCodes = @(); branchCount = 0; reason = ''; ms = 0
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    if (-not (Test-Path -LiteralPath $Path)) { $res.reason = '文件不存在'; return [pscustomobject]$res }
    $res.path = (Resolve-Path -LiteralPath $Path).ProviderPath

    # ---- 1) 先做函数反汇编，拿表地址 ----
    $fd = Get-LctPrfFunctionDisasm -Path $Path -Rva $Rva -Bytes $Bytes
    if (-not $fd.ok) { $res.reason = '反汇编失败: ' + [string]$fd.reason; return [pscustomobject]$res }
    $f = $fd.features
    if (-not $f.dispatchRecognized) {
        $res.ok = $true
        $res.reason = '这个函数里没识别到 add/cmp 形式的跳转表分派，无法枚举：' + [string]$fd.reason
        $sw.Stop(); $res.ms = $sw.ElapsedMilliseconds
        return [pscustomobject]$res
    }
    $res.imageBase = [string]$fd.imageBase
    $res.ioctlBase = [string]$f.ioctlBase
    $cnt = $Count
    if ($cnt -le 0) { $cnt = [int]$f.tableSize }
    if ($cnt -le 0) { $cnt = 1 }
    $res.count = $cnt
    if ([string]::IsNullOrWhiteSpace($IoBase)) { $IoBase = [string]$f.ioctlBase }

    # ---- 2) 从 leaTargets 里认三张地址（按 lea 出现顺序：字节表 / 偏移表 / case 基址）----
    $leas = @($f.leaTargets)
    if (@($leas).Count -lt 3) {
        $res.ok = $true
        $res.reason = ('识别到分派，但只发现 ' + @($leas).Count + ' 个 lea 目标，不足以枚举表（需要字节表/偏移表/case基址三个）')
        $sw.Stop(); $res.ms = $sw.ElapsedMilliseconds
        return [pscustomobject]$res
    }
    $imageBase = [Convert]::ToInt64([string]$fd.imageBase, 16)
    $bRva = [Convert]::ToInt64([string]$leas[0].address, 16) - $imageBase
    $oRva = [Convert]::ToInt64([string]$leas[1].address, 16) - $imageBase
    $cRva = [Convert]::ToInt64([string]$leas[2].address, 16) - $imageBase
    $res.byteTableRva = ('0x' + $bRva.ToString('X'))
    $res.offsetTableRva = ('0x' + $oRva.ToString('X'))
    $res.caseBaseRva = ('0x' + $cRva.ToString('X'))

    # ---- 3) 手工 PE 解析 + 读表 ----
    $b = $null
    try { $b = [IO.File]::ReadAllBytes($Path) } catch { $res.reason = '读取失败'; return [pscustomobject]$res }
    $lfanew = [BitConverter]::ToInt32($b, 0x3C)
    $numSec = [BitConverter]::ToUInt16($b, $lfanew + 6)
    $optSize = [BitConverter]::ToUInt16($b, $lfanew + 20)
    $secOff = $lfanew + 24 + $optSize
    $rva2fo = {
        param([int64]$rva)
        for ($k = 0; $k -lt $numSec; $k++) {
            $o = $secOff + $k * 40
            if (($o + 40) -gt $b.Length) { break }
            $vs = [BitConverter]::ToInt32($b, $o + 8)
            $va = [BitConverter]::ToInt32($b, $o + 12)
            $ra = [BitConverter]::ToInt32($b, $o + 20)
            if ($vs -le 0) { $vs = [BitConverter]::ToInt32($b, $o + 16) }
            if ($rva -ge $va -and $rva -lt ($va + $vs)) { return ($ra + ($rva - $va)) }
        }
        return -1
    }
    $foB = & $rva2fo $bRva
    $foO = & $rva2fo $oRva
    if ($foB -lt 0 -or $foO -lt 0) {
        $res.ok = $true; $res.reason = '表地址不在任何节里（可能不是文件里的静态表）'
        $sw.Stop(); $res.ms = $sw.ElapsedMilliseconds
        return [pscustomobject]$res
    }

    # 读字节表（count 项）
    if (($foB + $cnt) -gt $b.Length) {
        $res.ok = $true; $res.reason = '字节表越界（count=' + $cnt + ' 超出文件）'
        $sw.Stop(); $res.ms = $sw.ElapsedMilliseconds
        return [pscustomobject]$res
    }
    $byteTable = New-Object 'byte[]' $cnt
    [Array]::Copy($b, [int]$foB, $byteTable, 0, $cnt)
    $maxGroup = 0
    foreach ($g in $byteTable) { if ($g -gt $maxGroup) { $maxGroup = [int]$g } }
    # 读偏移表（maxGroup+1 个 dword）
    $needBytes = ($maxGroup + 1) * 4
    if (($foO + $needBytes) -gt $b.Length) {
        $res.ok = $true; $res.reason = '偏移表越界（组号最大 ' + $maxGroup + '）'
        $sw.Stop(); $res.ms = $sw.ElapsedMilliseconds
        return [pscustomobject]$res
    }

    # ---- 4) 建映射 ----
    $ioBaseVal = 0L
    $tmpBase = ([string]$IoBase) -replace '^0[xX]', ''
    try { $ioBaseVal = [Convert]::ToInt64($tmpBase, 16) } catch { $ioBaseVal = 0 }
    $map = @{}
    $order = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $cnt; $i++) {
        $g = [int]$byteTable[$i]
        $off = [BitConverter]::ToInt32($b, [int]$foO + $g * 4)
        $tgt = $cRva + $off
        $code = $ioBaseVal + $i
        if (-not $map.ContainsKey($tgt)) {
            $map[$tgt] = New-Object System.Collections.ArrayList
            $null = $order.Add($tgt)
        }
        $null = $map[$tgt].Add($code)
    }

    # ---- 5) 找默认分支（落进来的码最多）----
    $defTgt = -1; $defCnt = -1
    foreach ($k in $order) {
        $c = @($map[$k]).Count
        if ($c -gt $defCnt) { $defCnt = $c; $defTgt = $k }
    }
    $handlers = New-Object System.Collections.ArrayList
    $valid = New-Object System.Collections.ArrayList
    foreach ($k in ($order | Sort-Object)) {
        $codes = @($map[$k] | ForEach-Object { '0x' + $_.ToString('X').ToUpper() })
        $isDef = ($k -eq $defTgt)
        $null = $handlers.Add([pscustomobject][ordered]@{
            targetRva = ('0x' + ([int64]$k).ToString('X'))
            isDefault = $isDef
            count     = $codes.Count
            ioctls    = $codes
        })
        if (-not $isDef) { foreach ($c in $codes) { $null = $valid.Add($c) } }
    }
    $res.handlers = @($handlers)
    $res.uniqueTargets = @($order).Count
    $res.defaultTarget = ('0x' + ([int64]$defTgt).ToString('X'))
    $res.defaultCount = $defCnt
    $res.validCodes = @($valid)
    $res.branchCount = @($order).Count - 1
    $res.ok = $true
    $res.reason = ('枚举完成：' + $res.branchCount + ' 个有效分支，' + @($valid).Count + ' 个有效码，' + $defCnt + ' 个码落到默认分支 ' + $res.defaultTarget)
    $sw.Stop()
    $res.ms = $sw.ElapsedMilliseconds
    return [pscustomobject]$res
}

function Get-LctPrfBranchParams {
    <#
    .SYNOPSIS driver.desasm.branchparams：反汇编一个 case 分支，反推它要什么参数
    .DESCRIPTION
      「分析」这一棒的第三步：dispatchmap 给出"每个码进哪个分支"，
      这里读那个分支的代码，反推：

        · in buffer 大小要求       （cmp edx, imm）
        · 读了 in buffer 的哪些偏移（[r10 + imm]，含宽度和是否写回）
        · 哪些字段有 NULL 检查     （test reg,reg / je）
        · 调了哪些函数             （call）

      实测依据（rtcore64 的 kread 分支 0x14B6）：
        cmp edx, 0x30         → inSize 必须 48
        mov rcx, [r10+8]      → 读 offset 8（u64）
        test rcx,rcx / je     → 该字段必须非 0
        mov eax, [r10+0x18]   → 宽度选择器（1/2/4 → byte/word/dword）
        mov eax, [r10+0x14]   → 地址偏移
        mov [r10+0x1c], eax   → 写回 value

      **这个函数解开了"kread 只支持 1/2/4 字节"这个长期误解**：
      不是驱动限制长度，而是 +0x18 是个类型选择器，传 8 无匹配 → 跳过读 → 返回成功但 value=0。
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Rva,
        [string]$InBufferReg = 'r10',
        [int]$Bytes = 400
    )
    $res = [ordered]@{
        ok = $false; path = ''; imageBase = ''; branchRva = ''; branchVa = ''
        inSizeRequired = 0; inSizeCheck = ''; inBufferReg = $InBufferReg
        reads = @(); writes = @(); calls = @(); nullChecks = @(); calcWrites = @(); calcReads = @(); privileged = @(); severity = ''; dangerous = $false
        requirements = @(); reason = ''; ms = 0
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    if (-not (Test-Path -LiteralPath $Path)) { $res.reason = '文件不存在'; return [pscustomobject]$res }
    $res.path = (Resolve-Path -LiteralPath $Path).ProviderPath
    if ($Bytes -le 0) { $Bytes = 400 }
    if ($Bytes -gt 4096) { $Bytes = 4096 }
    if ([string]::IsNullOrWhiteSpace($InBufferReg)) { $InBufferReg = 'r10' }
    $res.inBufferReg = $InBufferReg

    # ---- PE 解析（拿 ImageBase + 节表，算 va + 文件偏移）----
    $b = $null
    try { $b = [IO.File]::ReadAllBytes($Path) } catch { $res.reason = '读取失败'; return [pscustomobject]$res }
    if ($b.Length -lt 0x40 -or $b[0] -ne 0x4D -or $b[1] -ne 0x5A) { $res.reason = '不是 PE 文件'; return [pscustomobject]$res }
    $lfanew = [BitConverter]::ToInt32($b, 0x3C)
    $numSec = [BitConverter]::ToUInt16($b, $lfanew + 6)
    $optSize = [BitConverter]::ToUInt16($b, $lfanew + 20)
    $optOff = $lfanew + 24
    $magic = [BitConverter]::ToUInt16($b, $optOff)
    $imageBase = if ($magic -eq 0x20B) { [BitConverter]::ToInt64($b, $optOff + 0x18) } else { [int64][BitConverter]::ToInt32($b, $optOff + 0x1C) }
    $res.imageBase = ('0x' + $imageBase.ToString('X'))

    $rvaVal = 0L
    $rvaText = ([string]$Rva).Trim()
    try {
        if ($rvaText -match '^0[xX]') { $rvaVal = [Convert]::ToInt64($rvaText.Substring(2), 16) }
        else { $rvaVal = [Convert]::ToInt64($rvaText, 16) }
    } catch { $res.reason = 'RVA 解析失败: ' + $Rva; return [pscustomobject]$res }
    $res.branchRva = ('0x' + $rvaVal.ToString('X'))
    $res.branchVa = ('0x' + ($imageBase + $rvaVal).ToString('X'))

    # ---- 用 rizin 反汇编这一段 ----
    $rz = Get-LctPrfRizinPath
    if ([string]::IsNullOrWhiteSpace($rz)) {
        $res.ok = $true; $res.reason = '没有 rizin，无法反汇编'
        $sw.Stop(); $res.ms = $sw.ElapsedMilliseconds
        return [pscustomobject]$res
    }
    $va = $imageBase + $rvaVal
    $txt = Invoke-LctPrfRizin -RzPath $rz -CmdArgs @('-q', '-e', 'asm.lines=false', '-e', 'scr.color=0', '-c', ('pD ' + $Bytes + ' @ 0x' + $va.ToString('X')), $res.path) -TimeoutSec 60

    $insns = New-Object System.Collections.ArrayList
    foreach ($line in ($txt -split "`r?`n")) {
        $t = $line.Trim()
        if ($t -eq '') { continue }
        if ($t -match '^(0x[0-9a-fA-F]+)\s+(\S+)(?:\s+(.*))?$') {
            $null = $insns.Add([pscustomobject][ordered]@{
                address = $matches[1]; mnemonic = $matches[2].ToLowerInvariant()
                operands = (([string]$matches[3]) -replace '\s*;.*$', '')
                text = $t
            })
        }
    }
    if (@($insns).Count -eq 0) {
        $res.ok = $true; $res.reason = '反汇编为空（RVA 可能不在代码节）'
        $sw.Stop(); $res.ms = $sw.ElapsedMilliseconds
        return [pscustomobject]$res
    }

    $regEsc = [regex]::Escape($InBufferReg)
    $reads = New-Object System.Collections.ArrayList
    $writes = New-Object System.Collections.ArrayList
    $calls = New-Object System.Collections.ArrayList
    $nullChecks = New-Object System.Collections.ArrayList
    $calcWrites = New-Object System.Collections.ArrayList
    $calcReads = New-Object System.Collections.ArrayList
    $privHits = New-Object System.Collections.ArrayList
    $privTable = @{
        wrmsr = 'critical'; rdmsr = 'high';   cli = 'critical'; sti = 'high'
        hlt = 'critical';   lgdt = 'critical'; lidt = 'critical'; lldt = 'high'
        ltr = 'high';       invlpg = 'medium'; out = 'high';       'in' = 'medium'
        wrpkru = 'high';    rdpkru = 'medium'; swapgs = 'medium'
        vmcall = 'critical'; vmlaunch = 'critical'; invept = 'high'; invvpid = 'high'
    }
    $requirements = New-Object System.Collections.ArrayList
    $inSize = 0
    $inSizeCheck = ''

    $prev = $null
    for ($i = 0; $i -lt @($insns).Count; $i++) {
        $ins = $insns[$i]
        $mn = $ins.mnemonic
        $op = $ins.operands

        # in buffer 大小检查：cmp edx, imm / cmp r8d, imm
        if ($mn -eq 'cmp' -and $op -match '^(?:edx|r8d)\s*,\s*(0x[0-9a-f]+|\d+)$') {
            $szTxt = $matches[1]
            $v = if ($szTxt -match '^0x') { [Convert]::ToInt64($szTxt.Substring(2), 16) } else { [int64]$szTxt }
            if ($v -gt 0 -and $v -le 4096) {
                $inSize = [int]$v
                # 看下一条是不是 jne/jb/ja/a jne
                if (($i + 1) -lt @($insns).Count) {
                    $nx = $insns[$i + 1]
                    if ($nx.mnemonic -eq 'jne' -or $nx.mnemonic -eq 'jnz') { $inSizeCheck = 'eq' }
                    elseif ($nx.mnemonic -eq 'jb' -or $nx.mnemonic -eq 'jl' -or $nx.mnemonic -eq 'jbe') { $inSizeCheck = 'ge' }
                }
                if ($inSizeCheck -eq '') { $inSizeCheck = 'eq' }
            }
        }

        # in buffer 读取：[r10 + imm]（右侧）
        $mRd = [regex]::Match($op, '\[\s*' + $regEsc + '\s*(?:\+\s*(0x[0-9a-f]+|\d+)\s*)?\]')
        if ($mRd.Success -and $mn -match '^(mov|movzx|movsx|movsxd|lea)$') {
            $offText = $mRd.Groups[1].Value; if ([string]::IsNullOrWhiteSpace($offText)) { $offText = '0' }
            $off = if ($offText -match '^0x') { [Convert]::ToInt64($offText.Substring(2), 16) } else { [int64]$offText }
            # 宽度：movzx/movsx 看 byte/word/dword；mov 看寄存器名
            $width = 0
            if ($op -match '\bqword\s*\[\s*' + $regEsc) { $width = 8 }
            elseif ($op -match '\bdword\s*\[\s*' + $regEsc) { $width = 4 }
            elseif ($op -match '\bword\s*\[\s*' + $regEsc) { $width = 2 }
            elseif ($op -match '\bbyte\s*\[\s*' + $regEsc) { $width = 1 }
            else {
                # mov rcx, [r10+8] 这种无尺寸前缀的：看目标寄存器
                if ($op -match '^r[a-z0-9]+\s*,') { $width = 8 }
                elseif ($op -match '^e[a-z]{2}\s*,') { $width = 4 }
                else { $width = 8 }
            }
            $null = $reads.Add([pscustomobject][ordered]@{ offset = ('0x' + $off.ToString('X')); offsetVal = $off; width = $width })
        }

        # in buffer 写入：[r10 + imm] 在左侧
        $mWr = [regex]::Match($op, '^(?:\w+\s+)?\[\s*' + $regEsc + '\s*(?:\+\s*(0x[0-9a-f]+|\d+)\s*)?\]\s*,')
        if ($mWr.Success) {
            $offText = $mWr.Groups[1].Value; if ([string]::IsNullOrWhiteSpace($offText)) { $offText = '0' }
            $off = if ($offText -match '^0x') { [Convert]::ToInt64($offText.Substring(2), 16) } else { [int64]$offText }
            $width = 0
            if ($op -match '^(byte|word|dword|qword)\s*\[') {
                $width = switch ($matches[1]) { 'byte' { 1 } 'word' { 2 } 'dword' { 4 } 'qword' { 8 } default { 4 } }
            } else { $width = 4 }
            $null = $writes.Add([pscustomobject][ordered]@{ offset = ('0x' + $off.ToString('X')); offsetVal = $off; width = $width })
        }

        # 计算地址访问： [regA + regB]  —— 两个寄存器相加 = 任意地址（不是结构体字段）
        # 这是安全判定的关键：
        #   mov [A + B], x  → 写任意地址（kwrite 就是这样）；自动生成 payload 时必须跳过
        #   mov x, [A + B]  → 读任意地址（kread）；只读，安全
        # 而 [reg + imm] 是结构体字段（[rdi+0x30] 是 IRP 的 status），不标危险。
        $mCalcL = [regex]::Match($op, '^(?:\w+\s+)?\[\s*([a-z][a-z0-9]*)\s*\+\s*([a-z][a-z0-9]*)\s*(?:\*\s*\d+)?\s*\]\s*,')
        $mCalcR = [regex]::Match($op, '\[\s*([a-z][a-z0-9]*)\s*\+\s*([a-z][a-z0-9]*)\s*(?:\*\s*\d+)?\s*\]')
        if ($mCalcL.Success -and $mn -match '^(mov|movzx|movsx|movsxd|and|or|xor)$') {
            $null = $calcWrites.Add([pscustomobject][ordered]@{ atAddress = $ins.address; base = $mCalcL.Groups[1].Value; index = $mCalcL.Groups[2].Value; text = $ins.text })
        }
        elseif ($mCalcR.Success -and $mn -match '^(mov|movzx|movsx|movsxd)$') {
            $null = $calcReads.Add([pscustomobject][ordered]@{ atAddress = $ins.address; base = $mCalcR.Groups[1].Value; index = $mCalcR.Groups[2].Value; text = $ins.text })
        }

        # 2026-11-17：特权指令检测（安全判定核心；之前只看 [reg+reg] 写和 call，漏了指令级能力）
        if ($privTable.ContainsKey($mn)) {
            $null = $privHits.Add([pscustomobject][ordered]@{ mnemonic = $mn; atAddress = $ins.address; level = [string]$privTable[$mn] })
        }

        # call
        if ($mn -eq 'call') {
            if ($op -match '^(0x[0-9a-f]+)$') { $null = $calls.Add([pscustomobject][ordered]@{ target = $matches[1]; kind = 'internal' }) }
            elseif ($op -match 'sym\.imp\.') {
                $nm = ($op -split '\s+')[-1]
                if ($op -match 'sym\.imp\.[^\s]*?([A-Za-z_][A-Za-z0-9_]*)\s*$') { $nm = $matches[1] }
                $null = $calls.Add([pscustomobject][ordered]@{ target = $nm; kind = 'import' })
            }
        }

        # NULL 检查：test reg, reg 紧跟 je/jz
        $mTest = [regex]::Match($op, '^(\w+)\s*,\s*\1$')
        if ($mn -eq 'test' -and $mTest.Success) {
            $rr = $mTest.Groups[1].Value
            if (($i + 1) -lt @($insns).Count) {
                $nx = $insns[$i + 1]
                if ($nx.mnemonic -eq 'je' -or $nx.mnemonic -eq 'jz') {
                    # 这个 reg 之前从哪个 offset 来？
                    $srcOff = -1
                    for ($k = $i - 1; $k -ge [Math]::Max(0, $i - 10); $k--) {
                        $pv = $insns[$k]
                        $mSrc = [regex]::Match($pv.operands, '^' + [regex]::Escape($rr) + '\s*,\s*(?:\w+\s+)?\[\s*' + $regEsc + '\s*(?:\+\s*(0x[0-9a-f]+|\d+)\s*)?\]')
                        if ($mSrc.Success) {
                            $ot = $mSrc.Groups[1].Value; if ([string]::IsNullOrWhiteSpace($ot)) { $ot = '0' }
                            $srcOff = if ($ot -match '^0x') { [Convert]::ToInt64($ot.Substring(2), 16) } else { [int64]$ot }
                            break
                        }
                    }
                    $null = $nullChecks.Add([pscustomobject][ordered]@{
                        reg = $rr; atAddress = $ins.address
                        sourceOffset = $(if ($srcOff -ge 0) { '0x' + $srcOff.ToString('X') } else { '' })
                        sourceOffsetVal = $srcOff
                    })
                }
            }
        }
    }

    # ---- 汇总 ----
    # 去重 reads/writes（同一 offset 多次出现合并）
    $rOrder = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($r in $reads) {
        if (-not $seen.ContainsKey($r.offset)) { $seen[$r.offset] = $r; $null = $rOrder.Add($r) }
    }
    $wOrder = New-Object System.Collections.ArrayList
    $seen2 = @{}
    foreach ($w in $writes) {
        if (-not $seen2.ContainsKey($w.offset)) { $seen2[$w.offset] = $w; $null = $wOrder.Add($w) }
    }
    $res.reads = @($rOrder)
    $res.writes = @($wOrder)
    $res.calls = @($calls)
    # 去重：同一个 sourceOffset 只保留一条（kread 会同时 test rcx 和 rdx，都是 0x8）
    $ncSeen = @{}
    $ncUniq = New-Object System.Collections.ArrayList
    foreach ($nc in @($nullChecks)) {
        $key = [string]$nc.sourceOffset + '|' + [string]$nc.sourceOffsetVal
        if (-not $ncSeen.ContainsKey($key)) { $ncSeen[$key] = $true; $null = $ncUniq.Add($nc) }
    }
    $nullChecks = $ncUniq
    $res.nullChecks = @($nullChecks)
    $res.calcWrites = @($calcWrites)
    $res.calcReads = @($calcReads)
    $res.privileged = @($privHits | Sort-Object mnemonic -Unique)
    $sevRank = @{ '' = 0; medium = 1; high = 2; critical = 3 }
    $severity = ''
    if (@($calcWrites).Count -gt 0) { $severity = 'critical' }
    foreach ($ph in @($privHits)) {
        if ($sevRank[[string]$ph.level] -gt $sevRank[$severity]) { $severity = [string]$ph.level }
    }
    $res.severity = $severity
    $res.dangerous = ($sevRank[$severity] -ge 2)
    if ($res.dangerous) { $null = $requirements.Add('★ 该分支会【写任意地址】（[reg+reg]），自动测试时必须跳过或只发安全值') }
    $res.inSizeRequired = $inSize
    $res.inSizeCheck = $inSizeCheck

    if ($inSize -gt 0) { $null = $requirements.Add('inSize ' + $(if ($inSizeCheck -eq 'ge') { '>=' } else { '==' }) + ' ' + $inSize) }
    foreach ($nc in $nullChecks) {
        if ($nc.sourceOffsetVal -ge 0) { $null = $requirements.Add(('offset ' + $nc.sourceOffset + ' 必须非 0（有 NULL 检查）')) }
    }
    $res.requirements = @($requirements | Select-Object -Unique)

    $res.ok = $true
    $res.reason = ('反汇编 ' + @($insns).Count + ' 条：inSize' + $(if ($inSize -gt 0) { '=' + $inSize } else { ' 未检查' }) + '；读 ' + @($rOrder).Count + ' 个偏移；写 ' + @($wOrder).Count + ' 个；call ' + @($calls).Count + ' 次')
    $sw.Stop()
    $res.ms = $sw.ElapsedMilliseconds
    return [pscustomobject]$res
}

function Get-LctPrfPayloadMap {
    <#
    .SYNOPSIS driver.desasm.payloadmap：把 dispatchmap + branchparams 拼成"每码一份 payload"的配对表
    .DESCRIPTION
      这是「反哺动态」的完整闭环：静态分析直接产出 driver.vm.matrix 能吃的输入。

      流程：
        1. dispatchmap  → 18 个码 + 各自的分支 RVA
        2. 分支排序、算相邻间距（★ 关键：pD 是字节级的，不会在分支边界停）
        3. 对每个分支跑 branchparams（Bytes = 间距）
        4. 按"读的偏移 + 宽度 + NULL 检查"直接拼出 inHex
        5. 标出危险分支（会写任意地址 / 调危险 API），默认不生成可执行 payload

      payload 用 inHex 而不是字段名 —— 因为 branchparams 只知道偏移，不知道语义。
      guest 侧 probe 支持 LCT_INHEX + LCT_PATCH，所以零值字段可以留 0 由 guest 填内核基址。
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Rva,
        [switch]$IncludeDangerous,
        [string]$InBufferReg = 'r10'
    )
    $res = [ordered]@{
        ok = $false; path = ''; ioctlBase = ''; count = 0
        payloads = @(); dangerous = @(); reason = ''; ms = 0
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    if (-not (Test-Path -LiteralPath $Path)) { $res.reason = '文件不存在'; return [pscustomobject]$res }
    $res.path = (Resolve-Path -LiteralPath $Path).ProviderPath

    # ---- 1) dispatchmap ----
    $dm = Get-LctPrfDispatchMap -Path $Path -Rva $Rva
    if (-not $dm.ok -or [int]$dm.branchCount -le 0) {
        $res.ok = $true; $res.reason = '没识别到跳转表分派，无法生成 payload 表：' + [string]$dm.reason
        $sw.Stop(); $res.ms = $sw.ElapsedMilliseconds
        return [pscustomobject]$res
    }
    $res.ioctlBase = [string]$dm.ioctlBase
    # 收集"码 -> 分支RVA"
    $pairs = New-Object System.Collections.ArrayList
    foreach ($h in @($dm.handlers)) {
        if ($h.isDefault) { continue }
        foreach ($c in @($h.ioctls)) {
            $null = $pairs.Add([pscustomobject]@{ code = [string]$c; branchRva = [string]$h.targetRva })
        }
    }
    if (@($pairs).Count -eq 0) {
        $res.ok = $true; $res.reason = '没有有效分支'
        $sw.Stop(); $res.ms = $sw.ElapsedMilliseconds
        return [pscustomobject]$res
    }
    $res.count = @($pairs).Count

    # ---- 2) 分支排序 + 算间距（★ 避免跨分支）----
    $branchVals = @($pairs | ForEach-Object { [Convert]::ToInt64($_.branchRva.Substring(2), 16) } | Sort-Object -Unique)
    $gapOf = @{}
    for ($i = 0; $i -lt @($branchVals).Count; $i++) {
        $cur = [int64]$branchVals[$i]
        $span = 0
        if ($i + 1 -lt @($branchVals).Count) { $span = [int64]$branchVals[$i + 1] - $cur }
        if ($span -le 0 -or $span -gt 1024) { $span = 256 }
        $gapOf[$cur] = [int]$span
    }

    # ---- 3) 逐分支分析 + 拼 payload ----
    $dangerApi = @('ZwUnmapViewOfSection', 'MmUnmapIoSpace', 'ZwWriteVirtualMemory', 'ZwTerminateProcess',
                   'ZwOpenProcess', 'ZwProtectVirtualMemory', 'ZwAllocateVirtualMemory', 'IoCreateDevice',
                   'ZwCreateFile', 'ZwSetInformationFile', 'MmMapIoSpace', 'ZwClose')
    $payloads = New-Object System.Collections.ArrayList
    $danger = New-Object System.Collections.ArrayList
    $cache = @{}

    foreach ($pr in $pairs) {
        $bRva = [string]$pr.branchRva
        if (-not $cache.ContainsKey($bRva)) {
            $span = 256
            $bv = [Convert]::ToInt64($bRva.Substring(2), 16)
            if ($gapOf.ContainsKey($bv)) { $span = [int]$gapOf[$bv] }
            $bp = Get-LctPrfBranchParams -Path $Path -Rva $bRva -InBufferReg $InBufferReg -Bytes $span
            $cache[$bRva] = $bp
        }
        $bp = $cache[$bRva]
        if (-not $bp.ok) {
            $null = $payloads.Add([pscustomobject][ordered]@{
                code = [string]$pr.code; branchRva = $bRva; ok = $false
                reason = ('分支分析失败: ' + [string]$bp.reason)
            })
            continue
        }

        # 危险判定：会写任意地址 / 调危险 API
        $dReasons = New-Object System.Collections.ArrayList
        if (@($bp.calcWrites).Count -gt 0) { $null = $dReasons.Add('会写任意地址（[reg+reg]）') }
        foreach ($ph in @($bp.privileged)) {
            $lv = [string]$ph.level
            if ($lv -eq 'critical' -or $lv -eq 'high') { $null = $dReasons.Add(('特权指令 ' + $ph.mnemonic + '（' + $lv + '）')) }
        }
        $apiHits = New-Object System.Collections.ArrayList
        foreach ($c in @($bp.calls)) {
            if ([string]$c.kind -eq 'import') {
                foreach ($api in $dangerApi) {
                    if ([string]$c.target -match [regex]::Escape($api)) { $null = $apiHits.Add($api); break }
                }
            }
        }
        if (@($apiHits).Count -gt 0) { $null = $dReasons.Add('调用敏感 API: ' + ((@($apiHits) | Select-Object -Unique) -join ', ')) }
        $isDanger = (@($dReasons).Count -gt 0)

        if ($isDanger) {
            $null = $danger.Add([pscustomobject][ordered]@{
                code = [string]$pr.code; branchRva = $bRva
                reasons = @($dReasons)
                inSize = [int]$bp.inSizeRequired
            })
            if (-not $IncludeDangerous) { continue }
        }

        # ---- 4) 按偏移拼 inHex ----
        # ★ inSize 的取法有优先级：
        #   ① 分支自己 cmp edx, imm 检测到的
        #   ② 分支是"转发"（call <内部函数>）→ 递归分析那个函数
        #   ③ 都没有 → 退回 48（并在 requirements 里标注"猜的"）
        # 实测教训：0x1607 是 call 0x11120 转发，本身没有 cmp，
        #   用默认 48 发下去 → 二级分派器要别的尺寸 → 一律 87。
        $inSize = [int]$bp.inSizeRequired
        $inSizeSource = 'detected'
        if ($inSize -le 0) {
            foreach ($cc in @($bp.calls)) {
                if ([string]$cc.kind -ne 'internal') { continue }
                $subRva = [string]$cc.target
                if ([string]::IsNullOrWhiteSpace($subRva)) { continue }
                $sub = Get-LctPrfBranchParams -Path $Path -Rva $subRva -InBufferReg $InBufferReg -Bytes 256
                if ($sub.ok -and [int]$sub.inSizeRequired -gt 0) {
                    $inSize = [int]$sub.inSizeRequired
                    $inSizeSource = ('forwarded:' + $subRva)
                    break
                }
            }
        }
        if ($inSize -le 0) { $inSize = 48; $inSizeSource = 'guessed' }
        if ($inSize -gt 4096) { $inSize = 4096 }
        $buf = New-Object 'byte[]' $inSize
        $patches = New-Object System.Collections.ArrayList

        # 收集"被读的偏移 -> 宽度"，并标出哪些有 NULL 检查
        $ncOffsets = @{}
        foreach ($nc in @($bp.nullChecks)) { if ([int]$nc.sourceOffsetVal -ge 0) { $ncOffsets[[int64]$nc.sourceOffsetVal] = $true } }

        foreach ($rd in @($bp.reads)) {
            $off = [int64]$rd.offsetVal
            $w = [int]$rd.width
            if ($off -lt 0 -or ($off + $w) -gt $inSize) { continue }
            if ($ncOffsets.ContainsKey($off)) {
                # 有 NULL 检查 -> 必须非 0。8 字节字段用 @ntoskrnl（guest 填真实基址），小的填 1
                if ($w -ge 8) { $null = $patches.Add(($off.ToString() + ':' + $w.ToString())) }
                else { for ($k = 0; $k -lt $w; $k++) { $buf[$off + $k] = 1 } }
            } else {
                # 没 NULL 检查：宽度选择器 (值域 1/2/4) 给 1，其余给 0
                if ($w -eq 4 -and $off -eq 0x18) { $buf[$off] = 1 }
            }
        }

        $hex = ($buf | ForEach-Object { '{0:X2}' -f $_ }) -join ''
        $null = $payloads.Add([pscustomobject][ordered]@{
            code = [string]$pr.code
            branchRva = $bRva
            ok = $true
            inSize = $inSize
            inSizeSource = $inSizeSource
            inHex = $hex
            patch = (@($patches) -join ';')
            dangerous = $isDanger
            reads = @($bp.reads | ForEach-Object { ([string]$_.offset + '/' + [string]$_.width + 'B') })
            calls = @($bp.calls | ForEach-Object { [string]$_.target } | Select-Object -Unique)
            requirements = @($bp.requirements)
        })
    }

    $res.payloads = @($payloads)
    $res.dangerous = @($danger)
    $res.ok = $true
    $res.reason = ('生成 ' + @($payloads).Count + ' 个码的 payload；' + @($danger).Count + ' 个分支被标为危险' + $(if ($IncludeDangerous) { '（已包含在 payloads 里）' } else { '（已跳过）' }))
    $sw.Stop()
    $res.ms = $sw.ElapsedMilliseconds
    return [pscustomobject]$res
}

Export-ModuleMember -Function Get-LctDriverProfileList, Get-LctDriverProfileShow, Test-LctDriverProfile,
    New-LctDriverProfileDraft, Get-LctDriverDevices, Invoke-LctDriverCtl, Get-LctDriverCtlVerify,
    Save-LctDriverProfile, Get-LctKernelBaseAddress, ConvertTo-LctPrfBuffer, Get-LctPrfJumpTable, Get-LctPrfRizinPath, Get-LctPrfFunctionDisasm, Get-LctPrfDispatchMap, Get-LctPrfBranchParams, Get-LctPrfPayloadMap
# ==================== END core\DriverProfiles.psm1 ====================

# ==================== core\DriverVm.psm1 ====================
# =====================================================================
# LocalConfigTool - DriverVm.psm1
#
# 职责：把「在 VMware 虚拟机里跑驱动」固化成引擎 verb。
#
# 为什么需要 VM 层：
#   静态分析只能猜"这个常量可能是 IOCTL"；真正的判定是把命令发过去看它执行不执行。
#   但内核驱动出问题的代价是整机蓝屏 —— 所以执行必须放在**一次性 VM** 里。
#
# 架构（主机编排 + guest 执行，全部经 vmrun，无需自研协议）：
#
#   主机 (本模块)                          VM (guest)
#   ┌────────────────────┐  vmrun 调用    ┌──────────────────────┐
#   │ driver.vm.status   │ ──────────────►│ guest-probe.ps1      │
#   │ driver.vm.push     │  copyFile      │  - sc create/start   │
#   │ driver.vm.probe    │  runProgram    │  - 取 ntoskrnl 基址  │
#   │ driver.vm.snapshot │ ◄────────────── │  - 发 IOCTL          │
#   └────────────────────┘  结果/超时     │  - 写 result.json    │
#                                          └──────────────────────┘
#
# 崩溃语义：
#   guest 蓝屏 → runProgramInGuest 超时 / tools 掉线 / result.json 不更新
#   → 主机判定 crash。**崩溃是结论，不是失败。**
#
# 安全边界：
#   * 密码只存 DPAPI 加密文件（var\vm\secret.dat），解出来只用于 -gp，**绝不写日志**
#   * push/probe 是写操作，默认只预览计划，-Apply 才真执行
#   * 不做自动回滚（回滚会丢弃 VM 当前状态，必须由人决定）
#
# 导出（6 个）：
#   driver.vm.config    查看/设置 vmrun 路径、vmx、guest 用户与密码（密码仅落 DPAPI）
#   driver.vm.status    VM 是否在跑 / Tools 状态 / 快照列表 / guest 环境
#   driver.vm.prepare   一次性准备 guest（建目录、Defender 排除）
#   driver.vm.push      把 .sys 与探测脚本送进 guest
#   driver.vm.probe     在 guest 里加载驱动并发 IOCTL，拉回结果
#   driver.vm.snapshot  打快照 / 回滚快照
# =====================================================================

$script:LctVmSelf = $MyInvocation.MyCommand.Path
$script:LctVmRoot = Split-Path -Parent (Split-Path -Parent $script:LctVmSelf)
$script:LctVmCore = Join-Path $script:LctVmRoot 'core'
$script:LctVmVar = Join-Path $script:LctVmRoot 'var\vm'

# 依赖：只需要 Logging（New-LctResult）。能解析就复用，不要 -Force（会重置模块状态）。
# 依赖：Logging（结果封装）、DriverProfiles（profile 读取 + buffer 编码）、DriverProbe（变异生成）。
# 能解析到就复用，不要 -Force（会重置已加载模块的状态）。
$script:LctVmDeps = New-Object System.Collections.ArrayList
$depProbeMap = @{
    'Logging' = 'New-LctResult'
    'DriverProfiles' = 'ConvertTo-LctPrfBuffer'
    'DriverProbe' = 'New-LctCtlPayloadVariants'
}
foreach ($dep in @('Logging', 'DriverProfiles', 'DriverProbe')) {
    $probeFn = $depProbeMap[$dep]
    if ($null -ne (Get-Command -Name $probeFn -ErrorAction SilentlyContinue)) {
        $null = $script:LctVmDeps.Add($dep + ':reuse')
        continue
    }
    $depPath = Join-Path $script:LctVmCore ($dep + '.psm1')
    if (-not (Test-Path -LiteralPath $depPath)) { $null = $script:LctVmDeps.Add($dep + ':missing'); continue }
    try { Import-Module $depPath -ErrorAction Stop; $null = $script:LctVmDeps.Add($dep + ':imported') }
    catch { $null = $script:LctVmDeps.Add($dep + ':FAIL ' + $_.Exception.Message) }
}
function Get-LctVmDeps { return @($script:LctVmDeps) }

# ---------------- 配置 ----------------

function Get-LctVmConfigPath { return (Join-Path $script:LctVmVar 'config.json') }
function Get-LctVmSecretPath { return (Join-Path $script:LctVmVar 'secret.dat') }

function Get-LctVmConfig {
    # 读配置；给合理默认（vmrun 路径会自动探测）
    $cfg = [ordered]@{ vmrun = ''; vmx = ''; guestUser = ''; guestDir = 'C:\lct'; timeoutSec = 120 }
    $p = Get-LctVmConfigPath
    if (Test-Path -LiteralPath $p) {
        try {
            $raw = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($k in @('vmrun', 'vmx', 'guestUser', 'guestDir', 'timeoutSec')) {
                $v = $null
                try { $v = $raw.PSObject.Properties[$k].Value } catch { $v = $null }
                if ($null -ne $v -and [string]$v -ne '') { $cfg[$k] = $v }
            }
        } catch { }
    }
    if ([string]::IsNullOrWhiteSpace([string]$cfg.vmrun)) {
        foreach ($c in @('D:\vm\vmrun.exe', 'C:\Program Files (x86)\VMware\VMware Workstation\vmrun.exe', 'C:\Program Files\VMware\VMware Workstation\vmrun.exe')) {
            if (Test-Path -LiteralPath $c) { $cfg.vmrun = $c; break }
        }
    }
    return [pscustomobject]$cfg
}

function Save-LctVmConfig {
    param($Config)
    if (-not (Test-Path -LiteralPath $script:LctVmVar)) { $null = New-Item -ItemType Directory -Path $script:LctVmVar -Force }
    $json = $Config | ConvertTo-Json -Depth 4
    [IO.File]::WriteAllText((Get-LctVmConfigPath), $json, (New-Object System.Text.UTF8Encoding($true)))
}

function Get-LctVmSecret {
    # 解出 guest 密码。DPAPI 绑定当前用户；解不出来返回空串。**调用方不得写日志**。
    $p = Get-LctVmSecretPath
    if (-not (Test-Path -LiteralPath $p)) { return '' }
    try {
        $enc = (Get-Content -LiteralPath $p -Raw -Encoding UTF8).Trim()
        if ($enc -eq '') { return '' }
        $sec = ConvertTo-SecureString -String $enc -ErrorAction Stop
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try { return [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    } catch { return '' }
}

function Set-LctVmSecret {
    param([string]$Plain)
    if (-not (Test-Path -LiteralPath $script:LctVmVar)) { $null = New-Item -ItemType Directory -Path $script:LctVmVar -Force }
    $sec = ConvertTo-SecureString -String $Plain -AsPlainText -Force
    $enc = ConvertFrom-SecureString -SecureString $sec
    [IO.File]::WriteAllText((Get-LctVmSecretPath), $enc, (New-Object System.Text.UTF8Encoding($false)))
}

# ---------------- vmrun 包装 ----------------

function Invoke-LctVmRun {
    # 执行一次 vmrun。返回 { exit, out, ok }。**不记录密码**。
    param([string[]]$Params, [string]$Pass, [string]$User, [int]$TimeoutSec = 60)
    $cfg = Get-LctVmConfig
    if (-not (Test-Path -LiteralPath $cfg.vmrun)) {
        return [pscustomobject][ordered]@{ ok = $false; exit = -1; out = ('vmrun 不存在: ' + $cfg.vmrun) }
    }
    $all = @('-T', 'ws')
    if (-not [string]::IsNullOrWhiteSpace($User) -and -not [string]::IsNullOrWhiteSpace($Pass)) {
        $all += @('-gu', $User, '-gp', $Pass)
    }
    $all += $Params

    # 必须用 Process + WaitForExit 做**真超时**：guest 里的 IOCTL 可能永久阻塞，
    # 同步调用 & vmrun 会一直挂着（实测 110 码扫描挂过 600 秒）。
    $argList = @()
    foreach ($a in $all) {
        $s = [string]$a
        if ($s -match '[\s"]') { $argList += ('"' + ($s -replace '"', '\"') + '"') } else { $argList += $s }
    }
    $outLines = @()
    $code = -1
    $timedOut = $false
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $cfg.vmrun
        $psi.Arguments = ($argList -join ' ')
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()
        $ms = [Math]::Max(1000, ($TimeoutSec * 1000))
        if (-not $p.WaitForExit($ms)) {
            $timedOut = $true
            try { $p.Kill() } catch { }
            try { $null = $p.WaitForExit(5000) } catch { }
        }
        $so = ''
        $se = ''
        try { $so = [string]$outTask.Result } catch { $so = '' }
        try { $se = [string]$errTask.Result } catch { $se = '' }
        $outLines = @((($so + "`n" + $se) -split "`r?`n") | Where-Object { $_ -ne '' })
        try { $code = $p.ExitCode } catch { $code = -3 }
    } catch {
        $outLines = @('vmrun 调用异常: ' + $_.Exception.Message)
        $code = -2
    }
    if ($timedOut) { $outLines += ('[超时] vmrun 超过 ' + $TimeoutSec + ' 秒未返回（可能 guest 里 IOCTL 阻塞或 VM 蓝屏）') }
    $txt = (@($outLines) -join ' ').Trim()
    # vmrun 成功时通常无输出或 "The file exists." 之类；失败会带 Error:/non-zero
    $failed = $timedOut -or ($code -ne 0) -or ($txt -match '(?i)^error|non-zero exit code')
    return [pscustomobject][ordered]@{ ok = (-not $failed); exit = $code; out = $txt; lines = @($outLines); timedOut = $timedOut }
}

function Get-LctVmGuestAuth {
    # 返回 @{ user; pass }；密码为空时明确报错
    $cfg = Get-LctVmConfig
    $pwd = Get-LctVmSecret
    return [pscustomobject][ordered]@{ user = [string]$cfg.guestUser; pass = $pwd; configured = (($cfg.guestUser -ne '') -and ($pwd -ne '')) }
}

function Test-LctVmReady {
    # 检查 vmrun/vmx/密码是否就绪；返回 { ok; reasons[] }
    $cfg = Get-LctVmConfig
    $auth = Get-LctVmGuestAuth
    $reasons = New-Object System.Collections.ArrayList
    if (-not (Test-Path -LiteralPath $cfg.vmrun)) { $null = $reasons.Add('vmrun 不存在（用 driver.vm.config 设置）: ' + $cfg.vmrun) }
    if ([string]::IsNullOrWhiteSpace([string]$cfg.vmx)) { $null = $reasons.Add('未配置 vmx（用 driver.vm.config -Vmx 设置）') }
    elseif (-not (Test-Path -LiteralPath $cfg.vmx)) { $null = $reasons.Add('vmx 文件不存在: ' + $cfg.vmx) }
    if (-not $auth.configured) { $null = $reasons.Add('未配置 guest 用户或密码（用 driver.vm.config -GuestUser -GuestPassword 设置）') }
    return [pscustomobject][ordered]@{ ok = (@($reasons).Count -eq 0); reasons = @($reasons); config = $cfg; auth = $auth }
}

# ---------------- verb: config ----------------

function Invoke-LctVmConfig {
    param([string]$Vmrun, [string]$Vmx, [string]$GuestUser, [string]$GuestPassword, [int]$TimeoutSec = 0, [switch]$ClearPassword, [switch]$Apply)
    $verb = 'driver.vm.config'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $cfg = Get-LctVmConfig
    $changed = @()

    if (-not [string]::IsNullOrWhiteSpace($Vmrun)) { $cfg.vmrun = $Vmrun; $changed += 'vmrun' }
    if (-not [string]::IsNullOrWhiteSpace($Vmx)) { $cfg.vmx = $Vmx; $changed += 'vmx' }
    if (-not [string]::IsNullOrWhiteSpace($GuestUser)) { $cfg.guestUser = $GuestUser; $changed += 'guestUser' }
    if ($TimeoutSec -gt 0) { $cfg.timeoutSec = $TimeoutSec; $changed += 'timeoutSec' }
    if ($ClearPassword) { $changed += 'clearPassword' }
    if (-not [string]::IsNullOrWhiteSpace($GuestPassword)) { $changed += 'guestPassword' }

    if (-not $Apply) {
        $data = [pscustomobject][ordered]@{
            applied = $false
            wouldChange = @($changed)
            vmrun = $cfg.vmrun; vmx = $cfg.vmx; guestUser = $cfg.guestUser; guestDir = $cfg.guestDir; timeoutSec = $cfg.timeoutSec
            hasPassword = ((Get-LctVmSecret) -ne '')
            configPath = (Get-LctVmConfigPath)
            secretPath = (Get-LctVmSecretPath)
            note = '当前是预览。加 -Apply 才写入配置；密码只会以 DPAPI 加密形式落到 secret 文件，不写日志。'
        }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
    }

    Save-LctVmConfig -Config $cfg
    if ($ClearPassword) {
        $sp = Get-LctVmSecretPath
        if (Test-Path -LiteralPath $sp) {
            Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction SilentlyContinue
            try { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($sp, 'OnlyErrorDialogs', 'SendToRecycleBin') } catch { }
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($GuestPassword)) { Set-LctVmSecret -Plain $GuestPassword }

    $ready = Test-LctVmReady
    $data = [pscustomobject][ordered]@{
        applied = $true
        changed = @($changed)
        vmrun = $cfg.vmrun; vmx = $cfg.vmx; guestUser = $cfg.guestUser; guestDir = $cfg.guestDir; timeoutSec = $cfg.timeoutSec
        hasPassword = ((Get-LctVmSecret) -ne '')
        ready = $ready.ok
        reasons = @($ready.reasons)
    }
    return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
}

# ---------------- verb: status ----------------

function Get-LctVmStatus {
    $verb = 'driver.vm.status'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $ready = Test-LctVmReady

    $live = @()
    $tools = ''
    $snaps = @()
    $guest = $null
    if ($ready.ok) {
        $r1 = Invoke-LctVmRun -Params @('list') -TimeoutSec 30
        if ($r1.ok) {
            # 输出形如 "Total running VMs: 1" 然后每行一个 vmx 路径 —— 按行取，不能按整串
            $live = @($r1.lines | Where-Object { $_ -match '\.vmx' } | ForEach-Object { $_.Trim() })
        }
        $r2 = Invoke-LctVmRun -Params @('checkToolsState', $ready.config.vmx) -TimeoutSec 30
        $tools = [string]$r2.out
        $r3 = Invoke-LctVmRun -Params @('listSnapshots', $ready.config.vmx) -TimeoutSec 30
        if ($r3.ok) {
            # 首行 "Total snapshots: N"，之后每行一个快照名
            $snaps = @($r3.lines | Where-Object { $_ -match '^\s*Snapshot' } | ForEach-Object { $_.Trim() })
        }
        # guest 环境（只在 tools running 时问）
        if ($tools -match '(?i)running') {
            $auth = $ready.auth
            $probePs = Join-Path $script:LctVmRoot 'tools\vm-agent\guest-probe.ps1'
            if (Test-Path -LiteralPath $probePs) {
                $gd = [string]$ready.config.guestDir
                $envScript = Join-Path $gd 'env.ps1'
                $tmp = Join-Path $env:TEMP ('lct-vm-env-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.ps1')
                $body = @'
$o = [ordered]@{
  admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  os = [System.Environment]::OSVersion.VersionString
  ps = $PSVersionTable.PSVersion.ToString()
  host = $env:COMPUTERNAME
  driverCount = 0
  testsigning = ''
}
try { $o.driverCount = @(Get-ChildItem 'C:\Windows\System32\drivers' -Filter '*.sys' -EA SilentlyContinue).Count } catch { }
try { $o.testsigning = ((bcdedit /enum '{current}' 2>$null) | Select-String 'testsigning') -join ';' } catch { }
$o | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath 'GUESTDIR\env.json' -Encoding UTF8
'@
                $body = $body.Replace('GUESTDIR', $gd)
                [IO.File]::WriteAllText($tmp, (($body -replace "`r?`n", "`r`n")), (New-Object System.Text.UTF8Encoding($true)))
                $rc1 = Invoke-LctVmRun -Params @('createDirectoryInGuest', $ready.config.vmx, $gd) -User $auth.user -Pass $auth.pass -TimeoutSec 30
                $rc2 = Invoke-LctVmRun -Params @('copyFileFromHostToGuest', $ready.config.vmx, $tmp, $envScript) -User $auth.user -Pass $auth.pass -TimeoutSec 60
                if ($rc2.ok) {
                    $psG = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
                    $rc3 = Invoke-LctVmRun -Params @('runProgramInGuest', $ready.config.vmx, $psG, '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', ('& ''' + $envScript + '''')) -User $auth.user -Pass $auth.pass -TimeoutSec 90
                    if ($rc3.ok) {
                        $outPath = Join-Path $env:TEMP ('lct-vm-env-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.json')
                        $rc4 = Invoke-LctVmRun -Params @('copyFileFromGuestToHost', $ready.config.vmx, (Join-Path $gd 'env.json'), $outPath) -User $auth.user -Pass $auth.pass -TimeoutSec 60
                        if ($rc4.ok -and (Test-Path -LiteralPath $outPath)) {
                            try { $guest = Get-Content -LiteralPath $outPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $guest = $null }
                        }
                    } else { $null = $warnings.Add('guest 环境查询失败：' + $rc3.out) }
                } else { $null = $warnings.Add('guest 环境脚本推送失败：' + $rc2.out) }
            }
        }
    }

    $data = [pscustomobject][ordered]@{
        ready = $ready.ok
        reasons = @($ready.reasons)
        vmrun = $ready.config.vmrun
        vmx = $ready.config.vmx
        guestUser = $ready.config.guestUser
        hasPassword = ((Get-LctVmSecret) -ne '')
        guestDir = $ready.config.guestDir
        runningVmx = @($live)
        toolsState = $tools
        snapshots = @($snaps)
        guest = $guest
        note = '只读检查。runningVmx 里出现目标 vmx 才说明虚拟机在跑；toolsState=running 才能做 guest 操作。'
    }
    return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
}

# ---------------- verb: prepare ----------------

function Initialize-LctVmGuest {
    <#
    .SYNOPSIS driver.vm.prepare：一次性准备 guest（建工作目录 + Defender 排除 + 报告 testsigning）
    #>
    param([switch]$Apply, [switch]$SkipDefender)
    $verb = 'driver.vm.prepare'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $ready = Test-LctVmReady
    if (-not $ready.ok) { return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($ready.reasons) }
    $auth = $ready.auth
    $vmx = $ready.config.vmx
    $gd = [string]$ready.config.guestDir

    if (-not $Apply) {
        $data = [pscustomobject][ordered]@{
            applied = $false
            guestDir = $gd
            wouldDo = @('createDirectoryInGuest ' + $gd, $(if (-not $SkipDefender) { 'Add-MpPreference -ExclusionPath ' + $gd } else { '（跳过 Defender 排除）' }), '读取 testsigning / SecureBoot 状态')
            note = '预览。加 -Apply 才真正在 guest 里执行。注意：Defender 排除是安全取舍，只应在一次性测试 VM 里做。'
        }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
    }

    $steps = New-Object System.Collections.ArrayList
    $rc1 = Invoke-LctVmRun -Params @('createDirectoryInGuest', $vmx, $gd) -User $auth.user -Pass $auth.pass -TimeoutSec 30
    $null = $steps.Add('createDirectory: ' + $(if ($rc1.ok) { 'ok' } else { $rc1.out }))

    $prep = Join-Path $env:TEMP ('lct-vm-prep-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.ps1')
    $lines = @(
        '$o = [ordered]@{ steps = @() }',
        'try {',
        $(if (-not $SkipDefender) { "  Add-MpPreference -ExclusionPath '$gd' -ErrorAction Stop; `$o.steps += 'defender-exclusion: ok'" } else { "  `$o.steps += 'defender-exclusion: skipped'" }),
        '} catch { $o.steps += (''defender-exclusion: FAIL '' + $_.Exception.Message) }',
        'try { $o.steps += (''exclusionPath: '' + ((Get-MpPreference).ExclusionPath -join '','')) } catch { }',
        "try { `$o.testsigning = ((bcdedit /enum '{current}' 2>`$null) | Select-String 'testsigning') -join ';' } catch { }",
        'try { $o.secureBoot = (Confirm-SecureBootUEFI -ErrorAction Stop) } catch { $o.secureBoot = ''n/a'' }',
        'try { $o.admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) } catch { }',
        "$o | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath '$gd\prepare.json' -Encoding UTF8",
        'Write-Output "PREPARE DONE"'
    )
    [IO.File]::WriteAllText($prep, (($lines -join "`r`n")), (New-Object System.Text.UTF8Encoding($true)))
    $rc2 = Invoke-LctVmRun -Params @('copyFileFromHostToGuest', $vmx, $prep, (Join-Path $gd 'prepare.ps1')) -User $auth.user -Pass $auth.pass -TimeoutSec 60
    $null = $steps.Add('push prepare.ps1: ' + $(if ($rc2.ok) { 'ok' } else { $rc2.out }))

    if ($rc2.ok) {
        $psG = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
        $rc3 = Invoke-LctVmRun -Params @('runProgramInGuest', $vmx, $psG, '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', ('& ''' + (Join-Path $gd 'prepare.ps1') + '''')) -User $auth.user -Pass $auth.pass -TimeoutSec 120
        $null = $steps.Add('run prepare: ' + $(if ($rc3.ok) { 'ok' } else { $rc3.out }))
        $outPath = Join-Path $env:TEMP ('lct-vm-prep-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.json')
        $rc4 = Invoke-LctVmRun -Params @('copyFileFromGuestToHost', $vmx, (Join-Path $gd 'prepare.json'), $outPath) -User $auth.user -Pass $auth.pass -TimeoutSec 60
        $null = $steps.Add('pull prepare.json: ' + $(if ($rc4.ok) { 'ok' } else { $rc4.out }))
        $info = $null
        if ($rc4.ok -and (Test-Path -LiteralPath $outPath)) {
            try { $info = Get-Content -LiteralPath $outPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
        }
        $data = [pscustomobject][ordered]@{
            applied = $true
            guestDir = $gd
            steps = @($steps)
            guest = $info
            note = 'guest 已准备。rtcore64 这类有正规厂商签名的驱动可直接加载；未签名驱动还需要 testsigning on + 重启。'
        }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
    }

    $data = [pscustomobject][ordered]@{ applied = $true; guestDir = $gd; steps = @($steps) }
    return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @('准备脚本推送失败') -Data $data
}

# ---------------- verb: push ----------------

function Push-LctVmDriver {
    <#
    .SYNOPSIS driver.vm.push：把 .sys 与探测脚本送进 guest
    #>
    param([string]$Path, [string]$Name = 'target.sys', [switch]$Apply)
    $verb = 'driver.vm.push'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    if ([string]::IsNullOrWhiteSpace($Path)) { return New-LctResult -Verb $verb -Errors @('缺少 -Path（要推送的 .sys）') }
    if (-not (Test-Path -LiteralPath $Path)) { return New-LctResult -Verb $verb -Errors @('文件不存在: ' + $Path) }
    $ready = Test-LctVmReady
    if (-not $ready.ok) { return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($ready.reasons) }
    $auth = $ready.auth
    $vmx = $ready.config.vmx
    $gd = [string]$ready.config.guestDir
    $probePs = Join-Path $script:LctVmRoot 'tools\vm-agent\guest-probe.ps1'
    $guestSys = Join-Path $gd $Name
    $guestProbe = Join-Path $gd 'probe.ps1'

    if (-not $Apply) {
        $data = [pscustomobject][ordered]@{
            applied = $false
            sys = (Resolve-Path -LiteralPath $Path).ProviderPath
            sysBytes = (Get-Item -LiteralPath $Path).Length
            guestSys = $guestSys
            guestProbe = $guestProbe
            wouldDo = @('createDirectoryInGuest ' + $gd, 'copyFileFromHostToGuest <sys> ' + $guestSys, 'copyFileFromHostToGuest <probe.ps1> ' + $guestProbe)
            note = '预览。加 -Apply 才真正复制。'
        }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
    }

    $steps = New-Object System.Collections.ArrayList
    $rc0 = Invoke-LctVmRun -Params @('createDirectoryInGuest', $vmx, $gd) -User $auth.user -Pass $auth.pass -TimeoutSec 30
    $null = $steps.Add('mkdir: ' + $(if ($rc0.ok) { 'ok' } else { 'exists/err' }))
    $rc1 = Invoke-LctVmRun -Params @('copyFileFromHostToGuest', $vmx, (Resolve-Path -LiteralPath $Path).ProviderPath, $guestSys) -User $auth.user -Pass $auth.pass -TimeoutSec 180
    $null = $steps.Add('push sys: ' + $(if ($rc1.ok) { 'ok' } else { $rc1.out }))
    if (-not $rc1.ok) { return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @('推送 .sys 失败: ' + $rc1.out) }
    $rc2 = Invoke-LctVmRun -Params @('fileExistsInGuest', $vmx, $guestSys) -User $auth.user -Pass $auth.pass -TimeoutSec 30
    $null = $steps.Add('verify sys: ' + $rc2.out)
    if (Test-Path -LiteralPath $probePs) {
        $rc3 = Invoke-LctVmRun -Params @('copyFileFromHostToGuest', $vmx, $probePs, $guestProbe) -User $auth.user -Pass $auth.pass -TimeoutSec 60
        $null = $steps.Add('push probe.ps1: ' + $(if ($rc3.ok) { 'ok' } else { $rc3.out }))
    } else { $null = $warnings.Add('找不到 tools\vm-agent\guest-probe.ps1，只推送了 .sys') }

    $data = [pscustomobject][ordered]@{
        applied = $true
        guestSys = $guestSys
        guestProbe = $guestProbe
        steps = @($steps)
        note = '已推送。下一步用 driver.vm.probe 在 guest 里执行。'
    }
    return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
}

# ---------------- verb: probe ----------------

function Invoke-LctVmProbe {
    <#
    .SYNOPSIS driver.vm.probe：在 guest 里加载驱动并发 IOCTL，拉回结果
    .DESCRIPTION
      crash 判定：runProgramInGuest 超时 / result.json 未更新 / tools 掉线。
      崩溃是结论，不是失败。
    #>
    param([string]$GuestSys = '', [string]$Ioctl = '', [int]$ReadSize = 0, [string]$Addr = '', [string]$Devices = '', [string]$Levels = '', [int]$TimeoutSec = 0, [switch]$Apply)
    $verb = 'driver.vm.probe'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $ready = Test-LctVmReady
    if (-not $ready.ok) { return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($ready.reasons) }
    $auth = $ready.auth
    $vmx = $ready.config.vmx
    $gd = [string]$ready.config.guestDir
    if ([string]::IsNullOrWhiteSpace($GuestSys)) { $GuestSys = Join-Path $gd 'target.sys' }
    if ($TimeoutSec -le 0) { $TimeoutSec = [int]$ready.config.timeoutSec }
    if ($TimeoutSec -le 0) { $TimeoutSec = 120 }
    $guestResult = Join-Path $gd 'result.json'
    $guestProbe = Join-Path $gd 'probe.ps1'
    $psG = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'

    if (-not $Apply) {
        $data = [pscustomobject][ordered]@{
            applied = $false
            guestSys = $GuestSys; guestProbe = $guestProbe; guestResult = $guestResult
            ioctl = $(if ($Ioctl -ne '') { $Ioctl } else { '0x80002048（默认）' })
            readSize = $(if ($ReadSize -gt 0) { $ReadSize } else { 4 })
            addr = $(if ($Addr -ne '') { $Addr } else { 'ntoskrnl 基址（guest 内自动取）' })
            timeoutSec = $TimeoutSec
            wouldDo = @(
                '在 guest 里跑: powershell -Command "& ''<guestProbe>''"'
                '传入环境变量: LCT_SYS / LCT_IOCTL / LCT_READSIZE / LCT_ADDR / LCT_DEVICES'
                '拉回 ' + $guestResult
                '判定: ok-data / error / no-device / crash（超时或 tools 掉线）'
            )
            note = '预览。加 -Apply 才真正在 guest 里加载驱动并发 IOCTL。畸形包可能蓝屏——确认 VM 有快照。'
        }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
    }

    # 构造 -Command：设置环境变量 + 执行 probe（vmrun 的 -File 不可靠，必须 -Command）
    $envParts = New-Object System.Collections.ArrayList
    # ArrayList.Add 返回索引（0/1/…），漏进管道会污染函数返回值（实测 data 变成 [0,1,{...}]）
    $null = $envParts.Add("`$env:LCT_SYS='$GuestSys'")
    if ($Ioctl -ne '') { $null = $envParts.Add("`$env:LCT_IOCTL='$Ioctl'") }
    if ($ReadSize -gt 0) { $null = $envParts.Add("`$env:LCT_READSIZE='$ReadSize'") }
    if ($Addr -ne '') { $null = $envParts.Add("`$env:LCT_ADDR='$Addr'") }
    if ($Devices -ne '') { $null = $envParts.Add("`$env:LCT_DEVICES='$Devices'") }
    $cmdText = ($envParts -join '; ') + ('; & ''' + $guestProbe + '''')

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $run = Invoke-LctVmRun -Params @('runProgramInGuest', $vmx, $psG, '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', $cmdText) -User $auth.user -Pass $auth.pass -TimeoutSec $TimeoutSec
    $sw.Stop()
    $elapsed = [int]$sw.ElapsedMilliseconds

    # 先看 tools 是否还活着（判断崩溃）
    $toolsAfter = Invoke-LctVmRun -Params @('checkToolsState', $vmx) -TimeoutSec 30
    $crashed = $false
    $crashReason = ''
    if (-not $run.ok -and ($elapsed -ge ($TimeoutSec * 900))) { $crashed = $true; $crashReason = 'runProgramInGuest 超时（' + $elapsed + 'ms）' }
    if ($toolsAfter.out -notmatch '(?i)running') { $crashed = $true; $crashReason = 'VMware Tools 不在 running: ' + $toolsAfter.out }

    # 拉结果
    $outPath = Join-Path $env:TEMP ('lct-vm-result-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.json')
    $pull = Invoke-LctVmRun -Params @('copyFileFromGuestToHost', $vmx, $guestResult, $outPath) -User $auth.user -Pass $auth.pass -TimeoutSec 60
    $result = $null
    if ($pull.ok -and (Test-Path -LiteralPath $outPath)) {
        try { $result = Get-Content -LiteralPath $outPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $result = $null }
    }

    $verdict = 'unknown'
    if ($null -ne $result) { $verdict = [string]$result.verdict }
    if ($crashed) { $verdict = 'crash' }
    elseif ($null -eq $result -and -not $run.ok) { $verdict = 'run-failed' }

    $data = [pscustomobject][ordered]@{
        applied = $true
        guestSys = $GuestSys
        crashed = $crashed
        crashReason = $crashReason
        toolsState = $toolsAfter.out
        vmrunOut = $run.out
        elapsedMs = $elapsed
        timeoutSec = $TimeoutSec
        verdict = $verdict
        guestResult = $result
        note = 'verdict: ok-data=功能执行成功（返回数据）；error=驱动返回错误码（看 win32Error）；no-device=设备没打开；crash=VM 崩了/超时（校验缺失的强证据）。'
    }
    return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
}

# ---------------- verb: snapshot ----------------

function Invoke-LctVmAnchor {
    <#
    .SYNOPSIS driver.vm.anchor：用 kread 读内核对象，拿 DRIVER_OBJECT / MajorFunction[]
    .DESCRIPTION
      「动态定位 → 静态精读 → 动态验证」流水线的第一棒。

      借已知漏洞驱动（RTCore64 之类）的 kread 原语：
        handle -> FILE_OBJECT -> DEVICE_OBJECT -> DRIVER_OBJECT
        -> DriverName / DriverStart / DriverSize / MajorFunction[0..27]
      直接给出 IRP_MJ_DEVICE_CONTROL 的精确 RVA（反汇编起点），
      不需要暴力扫 IOCTL 码（driver.vm.discover），也不需要猜从哪开始反汇编。

      崩溃是结论，不是失败：VM 里代价是 30 秒回滚。
      预览模式（不加 -Apply）不发任何 IOCTL。
    #>
    param(
        [string]$SysPath = '',
        [string]$Name = 'target.sys',
        [string]$Device = '',
        [string]$Service = '',
        [string]$Ioctl = '',
        [switch]$NoLoad,
        [int]$TimeoutSec = 0,
        [switch]$Apply
    )
    $verb = 'driver.vm.anchor'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $ready = Test-LctVmReady
    if (-not $ready.ok) { return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($ready.reasons) }
    $auth = $ready.auth
    $vmx = $ready.config.vmx
    $gd = [string]$ready.config.guestDir
    if ([string]::IsNullOrWhiteSpace($Name)) { $Name = 'target.sys' }
    if ([string]::IsNullOrWhiteSpace($Device)) { $Device = '\.\RTCore64' }
    if ([string]::IsNullOrWhiteSpace($Service)) { $Service = 'lctanchor' }
    if ($TimeoutSec -le 0) { $TimeoutSec = 180 }
    $guestAnchorPs = Join-Path $gd 'anchor.ps1'
    $guestAnchorJson = Join-Path $gd 'anchor.json'
    $guestSys = Join-Path $gd $Name
    $hostAnchorPs = Join-Path $script:LctVmRoot 'tools\vm-agent\guest-anchor.ps1'
    $psG = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'

    if (-not (Test-Path -LiteralPath $hostAnchorPs)) {
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @('找不到 tools\vm-agent\guest-anchor.ps1')
    }

    if (-not $Apply) {
        $data = [pscustomobject][ordered]@{
            applied    = $false
            guestSys   = $(if ([string]::IsNullOrWhiteSpace($SysPath)) { '（不加载，假定已加载）' } else { $guestSys })
            guestScript = $guestAnchorPs
            guestResult = $guestAnchorJson
            device     = $Device
            service    = $Service
            ioctl      = $(if ($Ioctl -ne '') { $Ioctl } else { '0x80002048（RTCore64 kread 默认）' })
            noLoad     = [bool]$NoLoad
            timeoutSec = $TimeoutSec
            wouldDo    = @(
                '推 guest-anchor.ps1 到 ' + $guestAnchorPs
                $(if (-not $NoLoad -and $SysPath -ne '') { '推 ' + $SysPath + ' 到 ' + $guestSys + '，并 sc create/start 加载' } else { '不加载驱动（-NoLoad 或未给 -SysPath）' })
                '在 guest 里跑: & ''' + $guestAnchorPs + '''（环境变量 LCT_SYS / LCT_DEVICES / LCT_SVC / LCT_IOCTL / LCT_NOLOAD）'
                '拉回 ' + $guestAnchorJson
                '输出: DriverName / DriverStart / DriverSize / MajorFunction[0..27] / 能力面 / IOCTL 分派 RVA'
            )
            note = '预览。加 -Apply 才真跑（会在 guest 里加载驱动并发 kread）。拿不到 DRIVER_OBJECT 时会如实报错，不会瞎猜。'
        }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
    }

    # 推送脚本
    $pushSteps = New-Object System.Collections.ArrayList
    $rcDir = Invoke-LctVmRun -Params @('createDirectoryInGuest', $vmx, $gd) -User $auth.user -Pass $auth.pass -TimeoutSec 30
    $null = $pushSteps.Add('mkdir: ' + $(if ($rcDir.ok) { 'ok' } else { 'exists/err' }))
    $rcPs = Invoke-LctVmRun -Params @('copyFileFromHostToGuest', $vmx, (Resolve-Path -LiteralPath $hostAnchorPs).ProviderPath, $guestAnchorPs) -User $auth.user -Pass $auth.pass -TimeoutSec 90
    $null = $pushSteps.Add('push anchor.ps1: ' + $(if ($rcPs.ok) { 'ok' } else { $rcPs.out }))
    if (-not $rcPs.ok) { return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @('推送 guest-anchor.ps1 失败: ' + $rcPs.out) }
    $loadDriver = (-not $NoLoad) -and (-not [string]::IsNullOrWhiteSpace($SysPath))
    if ($loadDriver) {
        if (-not (Test-Path -LiteralPath $SysPath)) {
            return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @('要加载的 .sys 不存在: ' + $SysPath)
        }
        $rcSys = Invoke-LctVmRun -Params @('copyFileFromHostToGuest', $vmx, (Resolve-Path -LiteralPath $SysPath).ProviderPath, $guestSys) -User $auth.user -Pass $auth.pass -TimeoutSec 180
        $null = $pushSteps.Add('push sys: ' + $(if ($rcSys.ok) { 'ok' } else { $rcSys.out }))
        if (-not $rcSys.ok) { return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @('推送 .sys 失败: ' + $rcSys.out) }
    }

    # 构造 -Command
    $envParts = New-Object System.Collections.ArrayList
    if ($loadDriver) { $null = $envParts.Add("`$env:LCT_SYS='" + $guestSys + "'") }
    $null = $envParts.Add("`$env:LCT_DEVICES='" + $Device + "'")
    $null = $envParts.Add("`$env:LCT_SVC='" + $Service + "'")
    if ($Ioctl -ne '') { $null = $envParts.Add("`$env:LCT_IOCTL='" + $Ioctl + "'") }
    if ($NoLoad) { $null = $envParts.Add("`$env:LCT_NOLOAD='1'") }
    $null = $envParts.Add("`$env:LCT_OUT='" + $guestAnchorJson + "'")
    $cmdText = ($envParts -join '; ') + ('; & ''' + $guestAnchorPs + '''')

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $run = Invoke-LctVmRun -Params @('runProgramInGuest', $vmx, $psG, '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', $cmdText) -User $auth.user -Pass $auth.pass -TimeoutSec $TimeoutSec
    $sw.Stop()
    $elapsed = [int]$sw.ElapsedMilliseconds

    # 崩溃判定：先看 tools
    $toolsAfter = Invoke-LctVmRun -Params @('checkToolsState', $vmx) -TimeoutSec 30
    $crashed = $false
    $crashReason = ''
    if ($toolsAfter.out -notmatch '(?i)running') { $crashed = $true; $crashReason = 'VMware Tools 不在 running: ' + $toolsAfter.out }
    elseif (-not $run.ok) { $crashReason = 'runProgramInGuest 失败: ' + $run.out }

    # 拉结果
    $outPath = Join-Path $env:TEMP ('lct-vm-anchor-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.json')
    $pull = Invoke-LctVmRun -Params @('copyFileFromGuestToHost', $vmx, $guestAnchorJson, $outPath) -User $auth.user -Pass $auth.pass -TimeoutSec 60
    $result = $null
    if ($pull.ok -and (Test-Path -LiteralPath $outPath)) {
        try { $result = Get-Content -LiteralPath $outPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $result = $null }
    }
    try { if (Test-Path -LiteralPath $outPath) { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($outPath, 'OnlyErrorDialogs', 'SendToRecycleBin') } } catch { }

    if ($crashed) {
        $data = [pscustomobject][ordered]@{
            applied = $true
            verdict = 'crash'
            crashReason = $crashReason
            guestSys = $(if ($loadDriver) { $guestSys } else { '' })
            elapsedMs = $elapsed
            note = 'VM 崩了。这是结论（说明读到了不该读的地址或驱动自身崩了）。回滚快照后可重试。'
        }
        $null = $warnings.Add('VM 崩溃: ' + $crashReason)
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
    }
    if ($null -eq $result) {
        $data = [pscustomobject][ordered]@{ applied = $true; verdict = 'no-result'; runOutput = $run.out; elapsedMs = $elapsed }
        $null = $errors.Add('guest 没有产出 anchor.json（脚本可能早退）')
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
    }

    $verdict = $(if ($result.ok) { 'anchored' } else { 'failed' })
    $cap = $result.capability
    $data = [pscustomobject][ordered]@{
        applied        = $true
        verdict        = $verdict
        driverName     = [string]$result.driverName
        driverObject   = [string]$result.driverObject
        deviceObject   = [string]$result.deviceObject
        fileObject     = [string]$result.fileObject
        driverStart    = [string]$result.driverStart
        driverSize     = [string]$result.driverSize
        device         = [string]$result.device
        ioctlDispatchRva = $(if ($null -ne $cap) { [string]$cap.ioctlDispatchRva } else { '' })
        hasDeviceControl = $(if ($null -ne $cap) { [bool]$cap.hasDeviceControl } else { $false })
        capability     = $cap
        majorFunctions = @($result.majorFunctions)
        selfCheck      = $result.selfCheck
        kreadCalls     = [int]$result.kreadCalls
        elapsedMs      = $elapsed
        pushSteps      = @($pushSteps)
    }
    if ($result.error) { $null = $errors.Add([string]$result.error) }
    if ($verdict -eq 'anchored' -and $null -ne $cap) {
        if (-not $cap.hasDeviceControl) {
            $null = $warnings.Add('这个设备的 MajorFunction[14] 不在驱动内（指向 ntoskrnl 的默认处理）⇒ 它不处理 IRP_MJ_DEVICE_CONTROL，发 IOCTL 没有意义。')
        } else {
            $null = $warnings.Add('IOCTL 分派函数 RVA = ' + [string]$cap.ioctlDispatchRva + '（下一步：只反汇编这一段，不要全扫 .text）')
        }
    }
    return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
}
function Set-LctVmSnapshot {
    <#
    .SYNOPSIS driver.vm.snapshot：打快照 / 回滚快照 / 列快照
    .NOTES 回滚会丢弃 VM 当前全部状态，必须 -Apply 且明确给 -RevertTo。
    #>
    param([string]$Create = '', [string]$RevertTo = '', [switch]$List, [switch]$Apply)
    $verb = 'driver.vm.snapshot'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $ready = Test-LctVmReady
    if (-not $ready.ok) { return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($ready.reasons) }
    $vmx = $ready.config.vmx

    if ($List -or ($Create -eq '' -and $RevertTo -eq '')) {
        $r = Invoke-LctVmRun -Params @('listSnapshots', $vmx) -TimeoutSec 30
        $snaps = @($r.lines | Where-Object { $_ -match '^\s*Snapshot' } | ForEach-Object { $_.Trim() })
        $data = [pscustomobject][ordered]@{ action = 'list'; snapshots = @($snaps); raw = $r.out }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
    }

    if ($Create -ne '') {
        if (-not $Apply) {
            $data = [pscustomobject][ordered]@{ applied = $false; action = 'create'; name = $Create; note = '预览。加 -Apply 才真的打快照。' }
            return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
        }
        $r = Invoke-LctVmRun -Params @('snapshot', $vmx, $Create) -TimeoutSec 300
        $data = [pscustomobject][ordered]@{ applied = $true; action = 'create'; name = $Create; ok = $r.ok; out = $r.out }
        if (-not $r.ok) { $null = $errors.Add('打快照失败: ' + $r.out) }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
    }

    if ($RevertTo -ne '') {
        if (-not $Apply) {
            $data = [pscustomobject][ordered]@{ applied = $false; action = 'revert'; name = $RevertTo; note = '⚠ 回滚会丢弃 VM 当前全部状态。加 -Apply 才执行。' }
            return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
        }
        $r = Invoke-LctVmRun -Params @('revertToSnapshot', $vmx, $RevertTo) -TimeoutSec 600
        $data = [pscustomobject][ordered]@{ applied = $true; action = 'revert'; name = $RevertTo; ok = $r.ok; out = $r.out }
        if (-not $r.ok) { $null = $errors.Add('回滚失败: ' + $r.out) }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
    }

    return New-LctResult -Verb $verb -Errors @('参数不足')
}

# ---------------- verb: matrix（完整变异矩阵） ----------------

function Invoke-LctVmMatrix {
    <#
    .SYNOPSIS driver.vm.matrix：把 ctl.variants 生成的变异逐个送进 VM，一条命令跑完整个矩阵
    .DESCRIPTION
      对每个变异：
        1. 按 profile 的 in 布局把变异值编码成字节（@ntoskrnl 留 0 占位并记 patch 位置）
        2. 在 guest 里用该 buffer 发 IOCTL（LCT_INHEX + LCT_PATCH）
        3. 如实记录 verdict / 返回码 / 返回字节 / 是否崩
      按 baseline → boundary → address → cross-page 顺序升级；一旦判定 crash 就停（后续没意义）。
      每条独立超时（默认 60 秒），防止某个畸形包把驱动卡死。
    #>
    param(
        [Parameter(Mandatory)][string]$Profile,
        [Parameter(Mandatory)][string]$Action,
        [string]$Levels = 'baseline,boundary,address,cross-page',
        [int]$MaxVariants = 40,
        [int]$PerVariantTimeoutSec = 60,
        [string]$GuestSys = '',
        [string]$Codes = '',
        [int]$MaxCodes = 64,
        [string]$PayloadMap = '',
        [switch]$Apply
    )
    $verb = 'driver.vm.matrix'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList

    $ready = Test-LctVmReady
    if (-not $ready.ok) { return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($ready.reasons) }
    $auth = $ready.auth
    $vmx = $ready.config.vmx
    $gd = [string]$ready.config.guestDir
    if ([string]::IsNullOrWhiteSpace($GuestSys)) { $GuestSys = Join-Path $gd 'target.sys' }
    $guestResult = Join-Path $gd 'result.json'
    $guestProbe = Join-Path $gd 'probe.ps1'
    $psG = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
    if ($PerVariantTimeoutSec -le 0) { $PerVariantTimeoutSec = 60 }

    # ---- 生成变异 ----
    $varRes = $null
    try { $varRes = New-LctCtlPayloadVariants -Profile $Profile -Action $Action -MaxVariants $MaxVariants } catch { $varRes = $null }
    if ($null -eq $varRes -or -not $varRes.ok) {
        $e = '生成变异失败'
        if ($null -ne $varRes) { $e = (@($varRes.errors) -join ';') }
        return New-LctResult -Verb $verb -Errors @($e)
    }
    $variants = @($varRes.data.variants)

    # ---- 读 profile（拿 inFields / layout / ioctl）----
    $show = $null
    try { $show = Get-LctDriverProfileShow -Id $Profile } catch { $show = $null }
    if ($null -eq $show) { return New-LctResult -Verb $verb -Errors @('读不到 profile: ' + $Profile) }
    $shell = $show
    $prof = Get-LctVmProp $shell 'profile' $null
    if ($null -eq $prof) { $prof = $shell }
    $actions = Get-LctVmProp $prof 'actions' $null
    $act = $null
    if ($null -ne $actions) { $act = Get-LctVmProp $actions $Action $null }
    if ($null -eq $act) { return New-LctResult -Verb $verb -Errors @('profile 里没有 action: ' + $Action) }
    $inFields = @(Get-LctVmProp $act 'in' @())
    $layout = Get-LctVmProp $prof 'layout' $null
    $ioctlText = [string](Get-LctVmProp $act 'ioctl' '')
    if ([string]::IsNullOrWhiteSpace($ioctlText)) { return New-LctResult -Verb $verb -Errors @('action 没有 ioctl 码') }


    # ---- 码表模式：dispatchmap 给出的精确码 -> 每个码一条任务 ----
    # 「反哺动态」：不再盲扫/猜码，只测静态表证明有效的那些。
    # 注意：New-LctVmPack 读的是 variant.values（不是 payload），所以这里填 profile 的 presets，
    # 否则字段全 0 -> readSize=0 -> 驱动空转 -> 每个码都"成功"，结论全假。
    $codesList = @()
    if (-not [string]::IsNullOrWhiteSpace($Codes)) {
        $codesList = @(([string]$Codes) -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
        if (@($codesList).Count -eq 0) { return New-LctResult -Verb $verb -Errors @('-Codes 解析后为空') }
        if (@($codesList).Count -gt $MaxCodes) {
            $null = $warnings.Add('码表 ' + @($codesList).Count + ' 个超过 -MaxCodes ' + $MaxCodes + '，只测前 ' + $MaxCodes + ' 个')
            $codesList = @($codesList | Select-Object -First $MaxCodes)
        }
        $presetsObj = $null
        try { $presetsObj = Get-LctVmProp $act 'presets' $null } catch { $presetsObj = $null }
        if ($null -eq $presetsObj) {
            $null = $warnings.Add('profile 的 action 没有 presets：每个码都会用全 0 payload 发送，驱动可能空转（readSize=0），结论不可信。建议先给 action 补 presets。')
        }
        # 把 presets 展开成字典，并自动给"地址类字段"填 @ntoskrnl。
        # 不填的话 addr=0 -> 驱动做 NULL 检查 -> 每个码都返回 87，看起来"全无效"，其实是空转。
        $baseVals = @{}
        if ($presetsObj -is [System.Collections.IDictionary]) {
            foreach ($pk in @($presetsObj.Keys)) { $baseVals[[string]$pk] = $presetsObj[$pk] }
        } elseif ($null -ne $presetsObj) {
            foreach ($pp in @($presetsObj.PSObject.Properties)) { $baseVals[[string]$pp.Name] = $pp.Value }
        }
        $addrFields = @()
        foreach ($fld in @($inFields)) {
            $fn = [string](Get-LctVmProp $fld 'name' '')
            if ($fn -match '(?i)^(addr|address|base|ptr|pointer|target)$' -and -not $baseVals.ContainsKey($fn)) {
                $baseVals[$fn] = '@ntoskrnl'
                $addrFields += $fn
            }
        }
        if (@($addrFields).Count -gt 0) { $null = $warnings.Add('码表模式：地址类字段 ' + (@($addrFields) -join ',') + ' 自动用 @ntoskrnl（guest 侧填真实内核基址）') }
        $variants = @($codesList | ForEach-Object {
                [pscustomobject][ordered]@{
                    mutation = ('code-' + $_)
                    values   = $baseVals
                    risk     = ''
                    ioctl    = [string]$_
                    level    = 'code'
                }
            })
        $null = $warnings.Add('码表模式：按 dispatchmap 给的 ' + @($codesList).Count + ' 个码逐个实测（不用 ctl.variants 的变异）')
    }
    # ---- payload-map 模式：每码一份 payload（来自 driver.desasm.payloadmap）----
    if (-not [string]::IsNullOrWhiteSpace($PayloadMap)) {
        if (-not (Test-Path -LiteralPath $PayloadMap)) { return New-LctResult -Verb $verb -Errors @('payload map 文件不存在: ' + $PayloadMap) }
        $pmData = $null
        try { $pmData = Get-Content -LiteralPath $PayloadMap -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return New-LctResult -Verb $verb -Errors @('payload map 解析失败: ' + $_.Exception.Message) }
        $pmList = @($pmData.payloads)
        if (@($pmList).Count -eq 0) { return New-LctResult -Verb $verb -Errors @('payload map 里没有 payloads') }
        if (@($pmList).Count -gt $MaxCodes) { $pmList = @($pmList | Select-Object -First $MaxCodes) }
        $variants = @($pmList | Where-Object { $_.ok } | ForEach-Object {
                [pscustomobject][ordered]@{
                    mutation = ('payload-' + [string]$_.code)
                    inHex    = [string]$_.inHex
                    patch    = [string]$_.patch
                    inSize   = [int]$_.inSize
                    ioctl    = [string]$_.code
                    level    = 'code'
                }
            })
        $codesList = @($variants | ForEach-Object { [string]$_.ioctl })
        $null = $warnings.Add('payload-map 模式：' + @($variants).Count + ' 个码，每个用自己那份 payload（来自 ' + [string]$pmData.ioctlBase + '）')
    }

    $wantLevels = @(([string]$Levels) -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
    if (@($codesList).Count -gt 0) { $wantLevels += 'code' }

    if (-not $Apply) {
        $plan = New-Object System.Collections.ArrayList
        foreach ($v in $variants) {
            $mut = [string]$v.mutation
            $lvl = Get-LctVmLevel -Mutation $mut
            if ($wantLevels -notcontains $lvl) { continue }
            $oneIoctl = $ioctlText
            if ($null -ne $v.PSObject.Properties['ioctl'] -and -not [string]::IsNullOrWhiteSpace([string]$v.ioctl)) { $oneIoctl = [string]$v.ioctl }
            $pack = $null
            if ($null -ne $v.PSObject.Properties['inHex'] -and -not [string]::IsNullOrWhiteSpace([string]$v.inHex)) {
                $pack = [pscustomobject][ordered]@{ ok = $true; hex = [string]$v.inHex; size = [int]$v.inSize; patch = [string]$v.patch; error = '' }
            } else {
                $pack = New-LctVmPack -InFields $inFields -Layout $layout -Variant $v
            }
            $null = $plan.Add([pscustomobject][ordered]@{
                    mutation = $mut; level = $lvl; payload = [string]$v.payload; ioctl = $oneIoctl
                    inSize = $(if ($null -ne $pack) { $pack.size } else { 0 })
                    inHex = $(if ($null -ne $pack) { $pack.hex } else { '' })
                    patch = $(if ($null -ne $pack) { $pack.patch } else { '' })
                    risk = [string]$v.risk
                })
        }
        $data = [pscustomobject][ordered]@{
            applied = $false
            profile = $Profile; action = $Action; ioctl = $ioctlText
            guestSys = $GuestSys; perVariantTimeoutSec = $PerVariantTimeoutSec
            planned = @($plan).Count
            plan = @($plan)
            note = '预览：把每个变异编码成 in-buffer 并显示 hex/patch。加 -Apply 才真的逐个在 guest 里执行。'
        }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
    }

    # ---- 真跑 ----
    # 先把 guest 侧的 probe.ps1 刷成最新：实测踩过坑——主机脚本改了但 guest 还是旧版，
    # 旧版会静默忽略新参数（LCT_INHEX），表现为所有变异结果一模一样。
    $probeLocal = Join-Path $script:LctVmRoot 'tools\vm-agent\guest-probe.ps1'
    if (Test-Path -LiteralPath $probeLocal) {
        $rcPush = Invoke-LctVmRun -Params @('copyFileFromHostToGuest', $vmx, $probeLocal, $guestProbe) -User $auth.user -Pass $auth.pass -TimeoutSec 60
        if (-not $rcPush.ok) { $null = $warnings.Add('推送最新 probe.ps1 失败（guest 里可能是旧版）：' + $rcPush.out) }
    } else { $null = $warnings.Add('找不到 tools\vm-agent\guest-probe.ps1，无法刷新 guest 脚本') }

    $results = New-Object System.Collections.ArrayList
    $stopped = ''
    $idx = 0
    foreach ($v in $variants) {
        $mut = [string]$v.mutation
        $lvl = Get-LctVmLevel -Mutation $mut
        if ($wantLevels -notcontains $lvl) { continue }
        $idx++
        # payload-map 模式下 variant 自带 inHex，跳过编码
        $pack = $null
        if ($null -ne $v.PSObject.Properties['inHex'] -and -not [string]::IsNullOrWhiteSpace([string]$v.inHex)) {
            $pack = [pscustomobject][ordered]@{ ok = $true; hex = [string]$v.inHex; size = [int]$v.inSize; patch = [string]$v.patch; error = '' }
        } else {
            $pack = New-LctVmPack -InFields $inFields -Layout $layout -Variant $v
        }
        if ($null -eq $pack -or -not $pack.ok) {
            $null = $results.Add([pscustomobject][ordered]@{
                    mutation = $mut; level = $lvl; verdict = 'encode-failed'
                    detail = $(if ($null -ne $pack) { $pack.error } else { '编码失败' })
                    win32Error = 0; bytesReturned = 0; outHex = ''; elapsedMs = 0
                })
            continue
        }

        # 组装 -Command（vmrun 的 -File 不可靠，必须 -Command）
        $parts = New-Object System.Collections.ArrayList
        $null = $parts.Add("`$env:LCT_SYS='$GuestSys'")
        # 码表模式下每个任务自带 ioctl；否则用 profile 的 action.ioctl
        $oneIoctl = $ioctlText
        if ($null -ne $v.PSObject.Properties['ioctl'] -and -not [string]::IsNullOrWhiteSpace([string]$v.ioctl)) { $oneIoctl = [string]$v.ioctl }
        $null = $parts.Add("`$env:LCT_IOCTL='" + $oneIoctl + "'")
        $null = $parts.Add("`$env:LCT_INHEX='$($pack.hex)'")
        if ($pack.patch -ne '') { $null = $parts.Add("`$env:LCT_PATCH='$($pack.patch)'") }
        $cmdText = ($parts -join '; ') + ('; & ''' + $guestProbe + '''')

        $sw = [Diagnostics.Stopwatch]::StartNew()
        $run = Invoke-LctVmRun -Params @('runProgramInGuest', $vmx, $psG, '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', $cmdText) -User $auth.user -Pass $auth.pass -TimeoutSec $PerVariantTimeoutSec
        $sw.Stop()
        $elapsed = [int]$sw.ElapsedMilliseconds

        $toolsAfter = Invoke-LctVmRun -Params @('checkToolsState', $vmx) -TimeoutSec 30
        # 关键是区分两种"没正常返回"：
        #   crash   = VM 真崩了（tools 掉线），驱动把系统打死了
        #   timeout = IOCTL 挂起但 VM 还活着（实测 addr-low 读地址 0x1 会卡 45 秒，之后 VM 正常）
        # 两者都是校验缺失的证据，但严重程度不同，不能混为一谈。
        $vmDead = ($toolsAfter.out -notmatch '(?i)running')
        $crashed = $vmDead
        $hung = ($run.timedOut -and -not $vmDead)

        $one = [ordered]@{
            mutation = $mut; level = $lvl; payload = [string]$v.payload; ioctl = $oneIoctl
            inSize = $pack.size; inHex = $pack.hex; patch = $pack.patch
            verdict = ''; detail = ''; win32Error = 0; bytesReturned = 0; outHex = ''; elapsedMs = $elapsed
            crashed = $crashed; timedOut = [bool]$run.timedOut
        }
        if ($crashed -or $hung) {
            $one.verdict = $(if ($crashed) { 'crash' } else { 'timeout' })
            $one.detail = $(if ($crashed) { 'VMware Tools 掉线（VM 崩了）: ' + $toolsAfter.out } else { 'IOCTL 挂起 ' + $PerVariantTimeoutSec + 's（VM 还活着）' })
            $null = $results.Add([pscustomobject]$one)
            $stopped = $one.verdict + ' at ' + $mut
            break
        }
        # 拉结果
        $outPath = Join-Path $env:TEMP ('lct-mx-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.json')
        $pull = Invoke-LctVmRun -Params @('copyFileFromGuestToHost', $vmx, $guestResult, $outPath) -User $auth.user -Pass $auth.pass -TimeoutSec 60
        if ($pull.ok -and (Test-Path -LiteralPath $outPath)) {
            try {
                $gr = Get-Content -LiteralPath $outPath -Raw -Encoding UTF8 | ConvertFrom-Json
                $one.verdict = [string]$gr.verdict
                $one.win32Error = [int]$gr.win32Error
                $one.bytesReturned = [int]$gr.bytesReturned
                $one.outHex = [string]$gr.outHex
                if ($one.outHex.Length -gt 128) { $one.outHex = $one.outHex.Substring(0, 128) }
                $one.detail = ('inSize={0} dev={1}' -f $gr.payload, $gr.device)
            } catch { $one.verdict = 'parse-failed'; $one.detail = $_.Exception.Message }
        } else {
            $one.verdict = 'pull-failed'
            $one.detail = $pull.out
        }
        $null = $results.Add([pscustomobject]$one)
    }

    # ---- 汇总 ----
    $all = @($results)
    $sum = [ordered]@{
        total = @($all).Count
        okData = @($all | Where-Object { $_.verdict -eq 'ok-data' }).Count
        error = @($all | Where-Object { $_.verdict -eq 'error' }).Count
        noDevice = @($all | Where-Object { $_.verdict -eq 'no-device' }).Count
        crash = @($all | Where-Object { $_.verdict -eq 'crash' }).Count
        timeout = @($all | Where-Object { $_.verdict -eq 'timeout' }).Count
        other = @($all | Where-Object { $_.verdict -notin @('ok-data', 'error', 'no-device', 'crash', 'timeout') }).Count
        stoppedEarly = $stopped
        totalMs = (@($all | Measure-Object -Property elapsedMs -Sum).Sum)
    }

    # ---- 动态结论落盘：供 driver.batch.scan 反哺 riskScore ----
    # 动态验证比静态猜测强一个数量级，所以结论必须能被静态分诊看到。
    $targetSha = ''
    try {
        $tobj = Get-LctVmProp $prof 'target' $null
        if ($null -ne $tobj) { $targetSha = [string](Get-LctVmProp $tobj 'sha256' '') }
    } catch { }
    $dynPath = ''
    if ($targetSha -match '^[0-9A-Fa-f]{64}$') {
        $dynDir = Join-Path $script:LctVmVar 'driver-dynamic'
        if (-not (Test-Path -LiteralPath $dynDir)) { $null = New-Item -ItemType Directory -Path $dynDir -Force }
        $dynPath = Join-Path $dynDir (($targetSha.ToUpperInvariant()) + '.json')
        # worst：取最严重的结论
        $rank = @{ 'crash' = 5; 'timeout' = 4; 'error' = 3; 'ok-data' = 2; 'no-device' = 1 }
        $worst = ''
        $worstRank = -1
        foreach ($r in @($all)) {
            $v = [string]$r.verdict
            $rk = 0
            if ($rank.ContainsKey($v)) { $rk = $rank[$v] }
            if ($rk -gt $worstRank) { $worstRank = $rk; $worst = $v }
        }
        $dyn = [ordered]@{
            sha256 = $targetSha.ToUpperInvariant()
            profile = $Profile
            action = $Action
            ioctl = $ioctlText
            testedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            worst = $worst
            verdicts = [pscustomobject][ordered]@{
                okData = $sum.okData; error = $sum.error; timeout = $sum.timeout; crash = $sum.crash; noDevice = $sum.noDevice; other = $sum.other
            }
            results = @($all | ForEach-Object {
                    [pscustomobject][ordered]@{
                        mutation = [string]$_.mutation; level = [string]$_.level; verdict = [string]$_.verdict
                        win32Error = [int]$_.win32Error; bytesReturned = [int]$_.bytesReturned; elapsedMs = [int]$_.elapsedMs
                    }
                })
        }
        try {
            [IO.File]::WriteAllText($dynPath, ($dyn | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
        } catch { $null = $warnings.Add('动态结论落盘失败: ' + $_.Exception.Message) }
    } else {
        $null = $warnings.Add('profile 没有合法的 target.sha256，动态结论不落盘 —— batch.scan 无法反哺（补上 profile.target.sha256 后重跑）')
    }

    $data = [pscustomobject][ordered]@{
        applied = $true
        profile = $Profile; action = $Action; ioctl = $ioctlText
        guestSys = $GuestSys; perVariantTimeoutSec = $PerVariantTimeoutSec
        summary = [pscustomobject]$sum
        results = $all
        dynamicRecord = $dynPath
        note = 'ok-data=功能执行成功；error=驱动返回错误码（看 win32Error）；no-device=设备没打开；crash=VM 崩了（tools 掉线）；timeout=单条超时但 VM 存活（IOCTL 挂起）。后两者都是校验缺失的强证据，已停止后续。'
    }
    return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
}

function Get-LctVmProp {
    param($Bag, [string]$Name, $Default = $null)
    if ($null -eq $Bag) { return $Default }
    try {
        if ($Bag -is [System.Collections.IDictionary]) {
            if ($Bag.Contains($Name)) { return $Bag[$Name] }
            return $Default
        }
        $p = $Bag.PSObject.Properties[$Name]
        if ($null -ne $p) { return $p.Value }
    } catch { }
    return $Default
}

function Get-LctVmLevel {
    param([string]$Mutation)
    # 码表模式（driver.vm.matrix -Codes）：每个码一条，级别是 code
    if ($Mutation -like 'code-*') { return 'code' }
    # 先判组合变异（addr-max-size-zero 同时含 addr 前缀，放后面会被误判成 address）
    if ($Mutation -eq 'addr-max-size-zero' -or $Mutation -like 'cross-page-*') { return 'cross-page' }
    if ($Mutation -like 'size-*') { return 'boundary' }
    if ($Mutation -like 'addr-*') { return 'address' }
    return 'baseline'
}

function New-LctVmPack {
    <#
      把变异的 values 编码成 in-buffer。
      @ntoskrnl 用 0 占位，并把该字段的字节偏移记进 patch（guest 侧填真实内核基址）。
    #>
    param($InFields, $Layout, $Variant)
    $vals = @{}
    try {
        $raw = Get-LctVmProp $Variant 'values' $null
        if ($null -ne $raw) {
            # 坑：presets 从 profile 读出来是 OrderedDictionary（不是 PSCustomObject）。
            # 直接遍历 PSObject.Properties 会拿到字典自己的 Count/Keys/Values，键值对全丢，
            # 结果是 payload 全 0 -> readSize=0 -> 驱动空转 -> 每个码都"成功"。
            if ($raw -is [System.Collections.IDictionary]) {
                foreach ($k in @($raw.Keys)) { $vals[[string]$k] = $raw[$k] }
            } else {
                foreach ($p in @($raw.PSObject.Properties)) {
                    $vals[[string]$p.Name] = $p.Value
                }
            }
        }
    } catch { }
    # 找出所有 @ntoskrnl 的字段，先换成 0
    $kernelFields = @()
    foreach ($k in @($vals.Keys)) {
        if ([string]$vals[$k] -match '(?i)^@ntoskrnl$') { $kernelFields += $k; $vals[$k] = '0' }
    }
    $pack = ConvertTo-LctPrfBuffer -Fields $InFields -Layout $Layout -Values $vals
    if ($null -eq $pack -or -not $pack.ok) {
        return [pscustomobject][ordered]@{ ok = $false; error = $(if ($null -ne $pack) { $pack.error } else { '编码失败' }); hex = ''; size = 0; patch = '' }
    }
    $bytes = @($pack.bytes)
    # 算每个内核字段的偏移：按 inFields 顺序累加字节数（与 ConvertTo-LctPrfBuffer 的对齐规则一致）
    $patch = @()
    if (@($kernelFields).Count -gt 0) {
        $offset = 0
        $plan = @()
        if ($null -ne $pack.PSObject.Properties['plan']) { $plan = @($pack.plan) }
        foreach ($p in $plan) {
            $nm = ''
            try { $nm = [string]$p.name } catch { $nm = '' }
            $sz = 0
            try { $sz = [int]$p.size } catch { $sz = 0 }
            if ($kernelFields -contains $nm -and $sz -gt 0) { $patch += ($offset.ToString() + ':' + $sz.ToString()) }
            $offset += $sz
        }
    }
    $hex = ''
    if (@($bytes).Count -gt 0) { $hex = (([BitConverter]::ToString([byte[]]$bytes)) -replace '-', '') }
    return [pscustomobject][ordered]@{ ok = $true; error = ''; hex = $hex; size = @($bytes).Count; patch = (@($patch) -join ';') }
}

# ---------------- verb: fields（差分探测推字段布局） ----------------

function Invoke-LctVmFields {
    <#
    .SYNOPSIS driver.vm.fields：差分探测——逐块改 payload，看哪块影响行为，从而推出 in 字段布局
    .DESCRIPTION
      原理（已在 rtcore64 上实测验证）：
        1. 先建立一个**能成功**的 baseline（例如 addr 用 guest 内核基址、readSize=4）
        2. 逐块把 payload 的某个 4 字节块改成 0xFF，重新发送
        3. 比较结果：
             verdict/返回值变了  → 强有效字段（影响控制流或返回长度）
             outHex 变了          → 可能有效（也可能是驱动把输入回填到输出）
             完全没变             → padding
      实测 rtcore64（48 字节 payload）：改 offset 0/40 无影响（padding），
      改 offset 20/24 输出变化（有效字段 offset/readSize），改 addr 会 87（有效字段）。

      这是**动态逆向**：不需要反汇编，只需要能重复发 IOCTL。
      推得出「哪些偏移是字段、多宽」，推不出「语义」（是 addr 还是 size）——那个还得人命名。
    .NOTES 需要 VM 在跑 + 驱动已 push（driver.vm.push）。默认只预览，-Apply 才真发。
    #>
    param(
        [string]$GuestSys = '',
        [Parameter(Mandatory)][string]$Ioctl,
        [int]$InSize = 48,
        [int]$BlockSize = 4,
        [string]$Patch = '',
        [int]$ReadSize = 0,
        [int]$TimeoutSec = 0,
        [switch]$SafeMode,
        [switch]$Aggressive,
        [switch]$Apply
    )
    $verb = 'driver.vm.fields'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $ready = Test-LctVmReady
    if (-not $ready.ok) { return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($ready.reasons) }
    $auth = $ready.auth
    $vmx = $ready.config.vmx
    $gd = [string]$ready.config.guestDir
    if ([string]::IsNullOrWhiteSpace($GuestSys)) { $GuestSys = Join-Path $gd 'target.sys' }
    $guestResult = Join-Path $gd 'result.json'
    $guestProbe = Join-Path $gd 'probe.ps1'
    $psG = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
    if ($TimeoutSec -le 0) { $TimeoutSec = 45 }
    if ($InSize -lt 4 -or $InSize -gt 4096) { return New-LctResult -Verb $verb -Errors @('InSize 超出范围 4..4096') }
    if ($BlockSize -lt 1 -or $BlockSize -gt 64) { return New-LctResult -Verb $verb -Errors @('BlockSize 超出范围 1..64') }

    # baseline：全 0 + readSize + patch
    # baseline：全 0；如果给了 ReadSize 就按 kread 的约定放在 offset 24（可被 Patch 之外的语义覆盖）
    $base = New-Object byte[] $InSize
    if ($ReadSize -gt 0) {
        if ($InSize -lt 28) { return New-LctResult -Verb $verb -Errors @('InSize < 28，无法按约定把 readSize 放在 offset 24；请改用 -Patch 或加大 InSize') }
        [BitConverter]::GetBytes([UInt32]$ReadSize).CopyTo($base, 24)
    }
    $baseHex = (($base | ForEach-Object { '{0:X2}' -f $_ }) -join '')

    # SafeMode 只探前 16 字节（通常是 padding / 设备无关区，相对不容易越界）。
    # 完整探测会改到 offset/size 这类字段 —— 它们没有边界检查，改成极值会直接 BSOD。
    $probeEnd = if ($SafeMode) { [Math]::Min(16, $InSize) } else { $InSize }
    $blocks = New-Object System.Collections.ArrayList
    for ($off = 0; $off -lt $probeEnd; $off += $BlockSize) { $null = $blocks.Add($off) }

    if (-not $Apply) {
        $plan = @($blocks | ForEach-Object { [pscustomobject][ordered]@{ offset = $_; size = [Math]::Min($BlockSize, $InSize - $_) } })
        $data = [pscustomobject][ordered]@{
            applied = $false
            guestSys = $GuestSys; ioctl = $Ioctl; inSize = $InSize; blockSize = $BlockSize; safeMode = [bool]$SafeMode; aggressive = [bool]$Aggressive
            patch = $Patch; baseHex = $baseHex
            probes = @($plan).Count
            plan = $plan
            estimatedSec = [Math]::Round((@($plan).Count * 2.5), 0)
            note = ('预览：每条探测 = 一次完整 IOCTL（约 2.5 秒）。扰动=' + $(if ($Aggressive) { '0xFF 极值（会 BSOD）' } else { '+1 温和（不崩）' }) + '。加 -Apply 才真发。需要 VM 在跑且驱动已 push。')
        }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
    }

    # 先确保 guest 脚本是最新的
    $probeLocal = Join-Path $script:LctVmRoot 'tools\vm-agent\guest-probe.ps1'
    if (Test-Path -LiteralPath $probeLocal) {
        $null = Invoke-LctVmRun -Params @('copyFileFromHostToGuest', $vmx, $probeLocal, $guestProbe) -User $auth.user -Pass $auth.pass -TimeoutSec 60
    }

    $sendProbe = {
        param([string]$Hex)
        $parts = New-Object System.Collections.ArrayList
        $null = $parts.Add("`$env:LCT_SYS='$GuestSys'")
        $null = $parts.Add("`$env:LCT_IOCTL='$Ioctl'")
        $null = $parts.Add("`$env:LCT_INHEX='$Hex'")
        if (-not [string]::IsNullOrWhiteSpace($Patch)) { $null = $parts.Add("`$env:LCT_PATCH='$Patch'") }
        $cmdText = ($parts -join '; ') + ('; & ''' + $guestProbe + '''')
        $sw2 = [Diagnostics.Stopwatch]::StartNew()
        $run = Invoke-LctVmRun -Params @('runProgramInGuest', $vmx, $psG, '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', $cmdText) -User $auth.user -Pass $auth.pass -TimeoutSec $TimeoutSec
        $sw2.Stop()
        # 崩溃判定必须可靠：BSOD 之后 Windows 会重启，checkToolsState 可能**短暂仍报 running**。
        # 实测教训：把 `offset` 字段改成 0xFF... 会让驱动越界 BSOD，但当时 tools 仍报 running，
        # 于是我们以为"只是挂起"并继续探测，结果连撞两次、VM 进了恢复界面。
        # 所以：超时或 tools 异常时，多等 6 秒复查 + 用 list 确认 VM 是否真的消失。
        $toolsAfter = Invoke-LctVmRun -Params @('checkToolsState', $vmx) -TimeoutSec 30
        $crashed = ($run.timedOut) -or ($toolsAfter.out -notmatch '(?i)running')
        if ($crashed) {
            Start-Sleep -Seconds 6
            $tools2 = Invoke-LctVmRun -Params @('checkToolsState', $vmx) -TimeoutSec 30
            $list2 = Invoke-LctVmRun -Params @('list') -TimeoutSec 30
            $vmGone = -not ([string]$list2.out -match [regex]::Escape((Split-Path $vmx -Leaf)))
            $stillDead = $vmGone -or ([string]$tools2.out -notmatch '(?i)running')
            if ($stillDead) { $crashed = $true } else { $crashed = $true }  # 复查后仍异常 → 判定崩溃
        }
        $res = [ordered]@{ verdict = ''; ret = 0; err = 0; outHex = ''; crashed = $crashed; ms = [int]$sw2.ElapsedMilliseconds }
        if ($crashed) { $res.verdict = 'crash'; return [pscustomobject]$res }
        $tmp = Join-Path $env:TEMP ('lct-fld-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.json')
        $pull = Invoke-LctVmRun -Params @('copyFileFromGuestToHost', $vmx, $guestResult, $tmp) -User $auth.user -Pass $auth.pass -TimeoutSec 60
        if ($pull.ok -and (Test-Path -LiteralPath $tmp)) {
            try {
                $gr = Get-Content -LiteralPath $tmp -Raw -Encoding UTF8 | ConvertFrom-Json
                $res.verdict = [string]$gr.verdict
                $res.ret = [int]$gr.bytesReturned
                $res.err = [int]$gr.win32Error
                $res.outHex = [string]$gr.outHex
            } catch { $res.verdict = 'parse-failed' }
        } else { $res.verdict = 'pull-failed' }
        return [pscustomobject]$res
    }

    # 1) baseline
    $bl = & $sendProbe $baseHex
    if ($bl.crashed) {
        return New-LctResult -Verb $verb -Errors @('baseline 就让 VM 崩了/超时——先确认 ioctl 码与 payload 是否合理，不要继续探测')
    }
    if ([string]$bl.verdict -ne 'ok-data') {
        $null = $warnings.Add('baseline 不是 ok-data（verdict=' + $bl.verdict + ', err=' + $bl.err + '）：差分结果可能不可靠。建议先手动找到一个能成功的 baseline（例如补 -Patch 或 -ReadSize）。')
    }

    # 2) 逐块探测
    $fields = New-Object System.Collections.ArrayList
    $stopReason = ''
    $vmMayBeDead = $false
    foreach ($off in $blocks) {
        $sz = [Math]::Min($BlockSize, $InSize - $off)
        $buf = New-Object byte[] $InSize
        [Array]::Copy($base, $buf, $InSize)
        # 扰动策略（关键）：
        #   默认「温和」= 该块 +1（逐字节进位）。为什么不用 0xFF？
        #     实测：把 offset 字段改成 0xFFFFFFFF → 驱动按 4GB 偏移访问 → **直接 BSOD**。
        #     而 +1 只是轻微偏移，通常能成功返回但结果不同 —— 足以识别"这块是有效字段"且不崩。
        #   -Aggressive 才用 0xFF（能探出"无边界检查"这类最严重的问题，但会 BSOD）。
        if ($Aggressive) {
            for ($i = 0; $i -lt $sz; $i++) { $buf[$off + $i] = 0xFF }
        } else {
            $carry = 1
            for ($i = 0; $i -lt $sz; $i++) {
                if ($carry -eq 0) { break }
                $v = [int]$buf[$off + $i] + 1
                if ($v -gt 255) { $buf[$off + $i] = 0; $carry = 1 } else { $buf[$off + $i] = [byte]$v; $carry = 0 }
            }
            if ($carry -eq 1) { $buf[$off] = 0x7F }   # 全 0xFF 再加 1 回绕 → 用个明显值
        }
        $hex = (($buf | ForEach-Object { '{0:X2}' -f $_ }) -join '')
        $r = & $sendProbe $hex
        if ($r.crashed) {
            # 崩溃就**停**。不尝试"恢复后继续"——实测这个假设是错的：
            # `offset` 字段(20) 改成 0xFF... 直接 BSOD，而当时 tools 还报 running。
            # 继续探下去只会连撞多次，把 VM 打进恢复界面（真发生过一次）。
            $null = $fields.Add([pscustomobject][ordered]@{
                    offset = $off; size = $sz; kind = 'crash'
                    evidence = '这一改直接让 VM 崩了/驱动越界（最强的信号：该字段没有边界检查）'
                    verdict = [string]$r.verdict; ret = [int]$r.ret; err = [int]$r.err
                })
            $stopReason = ('offset ' + $off + ' 导致崩溃，已停止探测。VM 可能需要重启/回滚快照。')
            $vmMayBeDead = $true
            break
        }
        $verdictChanged = ([string]$r.verdict -ne [string]$bl.verdict)
        $retChanged = ([int]$r.ret -ne [int]$bl.ret)

        # ---- 判断该块是否落在 patch 遮罩区（patch 会在 guest 侧覆盖它，探测不到真实值）----
        $masked = $false
        if (-not [string]::IsNullOrWhiteSpace($Patch)) {
            foreach ($pp in @($Patch -split ';')) {
                if ($pp.Trim() -eq '') { continue }
                $bits = $pp.Split(':')
                if ($bits.Count -lt 2) { continue }
                $po = [int]$bits[0]; $pz = [int]$bits[1]
                if ($off -lt ($po + $pz) -and ($off + $sz) -gt $po) { $masked = $true; break }
            }
        }

        # ---- 输出比较：排除「自身回填区」----
        # 很多 buffered IOCTL 会把整个输入结构回填到输出（rtcore64 的 out 和 in 布局完全一样）。
        # 那样改任何字节都会改 outHex —— 但不代表它影响行为。所以只比较该块**之外**的字节。
        $outDiffOutside = $false
        $outDiffInside = $false
        try {
            $hb = ([string]$bl.outHex -replace '[^0-9A-Fa-f]', '')
            $hp = ([string]$r.outHex -replace '[^0-9A-Fa-f]', '')
            if ($hb.Length -eq $hp.Length -and $hb.Length -gt 0) {
                for ($bi = 0; $bi -lt [int]($hb.Length / 2); $bi++) {
                    if ($hb.Substring($bi * 2, 2) -ne $hp.Substring($bi * 2, 2)) {
                        if ($bi -ge $off -and $bi -lt ($off + $sz)) { $outDiffInside = $true } else { $outDiffOutside = $true }
                    }
                }
            } elseif ([string]$r.outHex -ne [string]$bl.outHex) { $outDiffOutside = $true }
        } catch { }

        $kind = 'padding'
        $ev = '无变化（改这块不影响任何输出）'
        if ($masked) {
            $kind = 'masked'
            $ev = '被 patch 遮罩（guest 侧会覆盖这块，探测不到真实值；要测它请去掉 -Patch 或改区间）'
        } elseif ($verdictChanged -or $retChanged) {
            $kind = 'active-strong'
            $ev = 'verdict/返回值变了：' + $bl.verdict + '/' + $bl.ret + ' → ' + $r.verdict + '/' + $r.ret + '（影响控制流或返回长度）'
        } elseif ($outDiffOutside) {
            $kind = 'active-strong'
            $ev = '该块之外的输出变了（说明它影响实际读写的**内容**，不只是回填）'
        } elseif ($outDiffInside) {
            $kind = 'active-weak'
            $ev = '只有该块自身对应的输出变了（典型回填效应，未必影响行为）'
        }
        $null = $fields.Add([pscustomobject][ordered]@{
                offset = $off; size = $sz; kind = $kind; evidence = $ev
                verdict = [string]$r.verdict; ret = [int]$r.ret; err = [int]$r.err
            })
    }

    $all = @($fields)
    $sum = [ordered]@{
        total = @($all).Count
        padding = @($all | Where-Object { $_.kind -eq 'padding' }).Count
        activeStrong = @($all | Where-Object { $_.kind -eq 'active-strong' }).Count
        activeWeak = @($all | Where-Object { $_.kind -eq 'active-weak' }).Count
        masked = @($all | Where-Object { $_.kind -eq 'masked' }).Count
        crash = @($all | Where-Object { $_.kind -eq 'crash' }).Count
        stoppedEarly = $stopReason
        vmMayBeDead = $vmMayBeDead
        safeMode = [bool]$SafeMode
    }

    # 3) 给一个「建议的 in 字段布局」（人还要命名语义）
    # 只把 active-strong 当有效字段：active-weak 大概率是回填噪音（见上面注释）
    # active-strong（影响实际内容）+ crash（能崩溃/挂起）都算有效字段；active-weak 是回填噪音，不算。
    $active = @($all | Where-Object { $_.kind -in @('active-strong', 'crash') })
    $suggested = New-Object System.Collections.ArrayList
    $cursor = 0
    foreach ($b in @($active | Sort-Object offset)) {
        if ([int]$b.offset -gt $cursor) {
            $null = $suggested.Add([pscustomobject][ordered]@{ name = ('pad_' + $cursor); type = 'bytes'; len = ([int]$b.offset - $cursor); note = '推测为 padding' })
        }
        $null = $suggested.Add([pscustomobject][ordered]@{ name = ('field_' + $b.offset); type = $(if ([int]$b.size -ge 8) { 'u64?' } else { 'u32?' }); len = [int]$b.size; note = ('有效字段（' + $b.kind + '）—— 语义需人工命名') })
        $cursor = [int]$b.offset + [int]$b.size
    }
    if ($cursor -lt $InSize) {
        $null = $suggested.Add([pscustomobject][ordered]@{ name = ('pad_' + $cursor); type = 'bytes'; len = ($InSize - $cursor); note = '推测为 padding' })
    }

    $data = [pscustomobject][ordered]@{
        applied = $true
        guestSys = $GuestSys; ioctl = $Ioctl; inSize = $InSize; blockSize = $BlockSize; safeMode = [bool]$SafeMode
        patch = $Patch; baseHex = $baseHex
        baseline = [pscustomobject][ordered]@{ verdict = $bl.verdict; ret = $bl.ret; err = $bl.err; outHex = $(if ([string]$bl.outHex.Length -gt 200) { ([string]$bl.outHex).Substring(0, 200) } else { [string]$bl.outHex }) }
        summary = [pscustomobject]$sum
        fields = $all
        suggestedLayout = @($suggested)
        note = '这是动态逆向的产出：能确定「哪些偏移是字段、多宽」，但确定不了语义（addr/size/offset）。suggestedLayout 直接喂给 profile.actions[].in 之前必须人工命名 + 确认。'
    }
    return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
}

# ---------------- verb: batch（批量 matrix + 崩溃恢复） ----------------

function Get-LctVmBatchTasks {
    <#
      收集「能测」的任务：有 profile 的驱动才算（profile 是执行的必要条件）。
      输入可以是 -Dir（扫目录按 sha256 匹配 profile）或 -Profiles（直接给 id）。
    #>
    param([string]$Dir = '', [string]$Profiles = '')
    $tasks = New-Object System.Collections.ArrayList
    $notes = New-Object System.Collections.ArrayList
    $profDir = Join-Path $script:LctVmRoot 'var\driver-profiles'
    $allProf = @()
    if (Test-Path -LiteralPath $profDir) {
        $allProf = @(Get-ChildItem $profDir -Filter '*.json' -File -ErrorAction SilentlyContinue)
    }
    $wanted = @()
    if (-not [string]::IsNullOrWhiteSpace($Profiles)) {
        $wanted = @(([string]$Profiles) -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
    }

    if (-not [string]::IsNullOrWhiteSpace($Dir)) {
        if (-not (Test-Path -LiteralPath $Dir)) {
            $null = $notes.Add('目录不存在: ' + $Dir)
            return [pscustomobject]@{ tasks = @(); notes = @($notes) }
        }
        # 目录里的 .sys → sha256 → 匹配 profile
        $shaToProf = @{}
        foreach ($pf in $allProf) {
            try {
                $j = Get-Content -LiteralPath $pf.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
                $sha = ''
                if ($null -ne $j.target) { $sha = [string]$j.target.sha256 }
                if ($sha -match '^[0-9A-Fa-f]{64}$') { $shaToProf[$sha.ToUpperInvariant()] = $pf.FullName }
            } catch { }
        }
        $sysFiles = @(Get-ChildItem -LiteralPath $Dir -Filter '*.sys' -File -Recurse -ErrorAction SilentlyContinue)
        foreach ($f in $sysFiles) {
            $sha = ''
            try { $sha = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash.ToUpperInvariant() } catch { continue }
            if ($shaToProf.ContainsKey($sha)) {
                $null = $tasks.Add([pscustomobject][ordered]@{
                        profilePath = $shaToProf[$sha]
                        sysPath = $f.FullName
                        sha256 = $sha
                        file = $f.Name
                    })
            }
        }
        $null = $notes.Add('目录扫描：' + @($sysFiles).Count + ' 个 .sys，其中 ' + @($tasks).Count + ' 个有 profile（可测）')
        $noProf = @($sysFiles).Count - @($tasks).Count
        if ($noProf -gt 0) { $null = $notes.Add(($noProf).ToString() + ' 个驱动没有 profile，跳过（先用 driver.profile.draft 生成并审定）') }
    } else {
        # 直接按 profile id 收集
        foreach ($id in $wanted) {
            $pf = @($allProf | Where-Object { $_.BaseName -eq $id }) | Select-Object -First 1
            if ($null -eq $pf) { $null = $notes.Add('找不到 profile: ' + $id); continue }
            $j = $null
            try { $j = Get-Content -LiteralPath $pf.FullName -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
            $sha = ''
            $fname = ''
            if ($null -ne $j -and $null -ne $j.target) {
                $sha = [string]$j.target.sha256
                $fname = [string]$j.target.fileName
            }
            # 找实际 .sys：优先 samples 目录
            $sysPath = ''
            $cand1 = Join-Path $script:LctVmRoot ('var\samples\' + $id + '.sys')
            $cand2 = Join-Path $script:LctVmRoot ('var\samples\' + $fname)
            if (Test-Path -LiteralPath $cand1) { $sysPath = $cand1 }
            elseif (Test-Path -LiteralPath $cand2) { $sysPath = $cand2 }
            if ($sysPath -eq '') { $null = $notes.Add('找不到驱动文件（试过 var\samples\' + $id + '.sys 和 ' + $fname + '）: ' + $id); continue }
            $null = $tasks.Add([pscustomobject][ordered]@{
                    profilePath = $pf.FullName; sysPath = $sysPath; sha256 = $sha; file = (Split-Path $sysPath -Leaf)
                })
        }
    }
    return [pscustomobject]@{ tasks = @($tasks); notes = @($notes) }
}

function Get-LctVmProfileMeta {
    # 读 profile 的关键元信息：id / 第一个 action / 该 action 的 ioctl
    param([string]$ProfilePath)
    $meta = [ordered]@{ id = ''; action = ''; ioctl = ''; ok = $false; error = '' }
    if (-not (Test-Path -LiteralPath $ProfilePath)) { $meta.error = 'profile 不存在'; return [pscustomobject]$meta }
    $j = $null
    try { $j = Get-Content -LiteralPath $ProfilePath -Raw -Encoding UTF8 | ConvertFrom-Json } catch {
        $meta.error = '解析失败: ' + $_.Exception.Message; return [pscustomobject]$meta
    }
    $meta.id = [IO.Path]::GetFileNameWithoutExtension($ProfilePath)
    $acts = $null
    try { $acts = $j.actions } catch { $acts = $null }
    if ($null -eq $acts) { $meta.error = 'profile 没有 actions'; return [pscustomobject]$meta }
    $names = @()
    try { $names = @($acts.PSObject.Properties.Name) } catch { $names = @() }
    if ($names.Count -eq 0) { $meta.error = 'actions 为空（draft 不能直接执行）'; return [pscustomobject]$meta }
    $meta.action = [string]$names[0]
    try { $meta.ioctl = [string]$acts.($names[0]).ioctl } catch { $meta.ioctl = '' }
    $meta.ok = $true
    return [pscustomobject]$meta
}

function Invoke-LctVmBatch {
    <#
    .SYNOPSIS driver.vm.batch：批量跑多个驱动的变异矩阵，崩溃后自动回滚快照重建环境继续
    .DESCRIPTION
      为什么需要它：单个 vm.matrix 一次只能测一个驱动；要"扫一个目录 → 自动测完"，
      必须解决两件事：
        ① 批量调度（跳过没有 profile 的驱动）
        ② 崩溃恢复（崩溃后回滚快照 → 重建 guest 环境 → 继续下一个）
      崩溃是正常现象（畸形输入就是奔着让它崩去的），所以 -Snapshot 是本命令的关键参数：
      给了就能自动恢复；不给则崩溃即停（因为无法把 VM 恢复到干净状态）。
    .NOTES 默认只预览任务清单，-Apply 才真跑。真跑会往 VM 里 push 驱动并发送 IOCTL。
    #>
    param(
        [string]$Dir = '',
        [string]$Profiles = '',
        [string]$Snapshot = '',
        [string]$Levels = 'baseline,boundary,address,cross-page',
        [int]$MaxVariants = 40,
        [int]$TimeoutSec = 45,
        [int]$MaxDrivers = 10,
        [int]$MaxMinutes = 30,
        [switch]$Apply
    )
    $verb = 'driver.vm.batch'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $ready = Test-LctVmReady
    if (-not $ready.ok) { return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($ready.reasons) }

    $collected = Get-LctVmBatchTasks -Dir $Dir -Profiles $Profiles
    $tasks = @($collected.tasks)
    if (@($tasks).Count -eq 0) {
        $e = @($collected.notes)
        if (@($e).Count -eq 0) { $e = @('没有可测任务（需要 .sys + 对应的 profile）') }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors $e
    }
    if (@($tasks).Count -gt $MaxDrivers) {
        $null = $warnings.Add('任务数 ' + @($tasks).Count + ' 超过 MaxDrivers=' + $MaxDrivers + '，只跑前 ' + $MaxDrivers + ' 个')
        $tasks = @($tasks | Select-Object -First $MaxDrivers)
    }
    # 给每个任务补元信息（id / action / ioctl）
    $plan = New-Object System.Collections.ArrayList
    foreach ($tk in $tasks) {
        $meta = Get-LctVmProfileMeta -ProfilePath $tk.profilePath
        if (-not $meta.ok) { $null = $warnings.Add('跳过 ' + $tk.file + '：' + $meta.error); continue }
        $null = $plan.Add([pscustomobject][ordered]@{
                file = $tk.file; sysPath = $tk.sysPath; sha256 = $tk.sha256
                profileId = $meta.id; action = $meta.action; ioctl = $meta.ioctl
            })
    }
    if (@($plan).Count -eq 0) { return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @('所有任务的 profile 都不可执行（actions 为空或解析失败）') }

    if (-not $Apply) {
        $data = [pscustomobject][ordered]@{
            applied = $false
            tasks = @($plan)
            taskCount = @($plan).Count
            snapshot = $Snapshot
            levels = $Levels; maxVariants = $MaxVariants; perVariantTimeoutSec = $TimeoutSec
            estimatedMin = [Math]::Round((@($plan).Count * ($MaxVariants * 2.5 + 20) / 60), 1)
            notes = @($collected.notes)
            note = '预览：每个驱动会 push + 跑变异矩阵（每条 ~2.5 秒）。' + $(if ($Snapshot -ne '') { '崩溃后回滚快照 "' + $Snapshot + '" 重建环境继续。' } else { '未给 -Snapshot：崩溃后会直接停止（无法恢复 VM）。' }) + ' 加 -Apply 才真跑。'
        }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
    }

    # ---- 真跑 ----
    $vmrun = $ready.config.vmrun
    $vmx = $ready.config.vmx
    $gd = [string]$ready.config.guestDir
    $auth = $ready.auth
    $probeLocal = Join-Path $script:LctVmRoot 'tools\vm-agent\guest-probe.ps1'
    $swAll = [Diagnostics.Stopwatch]::StartNew()
    # 注意：[ordered]@{ probes = @() } 是**固定大小数组**，对它 .Add() 会抛
    # `Collection was of a fixed size`（项目老坑），所以用独立 ArrayList 收集。
    $probesList = New-Object System.Collections.ArrayList
    $results = New-Object System.Collections.ArrayList
    $stopReason = ''
    $recoverCount = 0

    $ensureEnv = {
        # 重建 guest 环境（回滚快照后会丢）：建目录 + Defender 排除 + push probe
        $null = Invoke-LctVmRun -Params @('createDirectoryInGuest', $vmx, $gd) -User $auth.user -Pass $auth.pass -TimeoutSec 30
        $prepCmd = "try { Add-MpPreference -ExclusionPath '$gd' -ErrorAction Stop } catch { }"
        $null = Invoke-LctVmRun -Params @('runProgramInGuest', $vmx, 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe', '-NoProfile', '-Command', $prepCmd) -User $auth.user -Pass $auth.pass -TimeoutSec 60
        if (Test-Path -LiteralPath $probeLocal) {
            $null = Invoke-LctVmRun -Params @('copyFileFromHostToGuest', $vmx, $probeLocal, (Join-Path $gd 'probe.ps1')) -User $auth.user -Pass $auth.pass -TimeoutSec 60
        }
    }

    $idx = 0
    foreach ($tk in @($plan)) {
        $idx++
        if ($swAll.Elapsed.TotalMinutes -ge $MaxMinutes) { $stopReason = '超过 MaxMinutes=' + $MaxMinutes + '，提前结束'; break }
        Write-LctVmBatchLine -Text ('[' + $idx + '/' + @($plan).Count + '] ' + $tk.file + '  (profile=' + $tk.profileId + ', action=' + $tk.action + ')')
        $one = [ordered]@{
            file = $tk.file; profileId = $tk.profileId; action = $tk.action; ioctl = $tk.ioctl
            pushed = $false; verdictSummary = ''; crashed = $false; recovered = $false; ms = 0; error = ''
        }
        $swOne = [Diagnostics.Stopwatch]::StartNew()
        try {
            # 1) push 驱动
            $pushRes = Push-LctVmDriver -Path $tk.sysPath -Name 'target.sys' -Apply
            if ($null -eq $pushRes -or -not $pushRes.ok) {
                $one.error = 'push 失败: ' + $(if ($null -ne $pushRes) { (@($pushRes.errors) -join ';') } else { 'null' })
                $null = $results.Add([pscustomobject]$one)
                continue
            }
            $one.pushed = $true
            # 2) 跑矩阵
            $mx = Invoke-LctVmMatrix -Profile $tk.profileId -Action $tk.action -Levels $Levels -MaxVariants $MaxVariants -PerVariantTimeoutSec $TimeoutSec -Apply
            if ($null -ne $mx -and $null -ne $mx.data) {
                $sum = $mx.data.summary
                $one.verdictSummary = ('okData=' + $sum.okData + ' error=' + $sum.error + ' timeout=' + $sum.timeout + ' crash=' + $sum.crash)
                $one.crashed = ([int]$sum.crash -gt 0) -or ([int]$sum.timeout -gt 0)
            } else {
                $one.error = 'matrix 返回空'
            }
        } catch {
            $one.error = '异常: ' + $_.Exception.Message
        }
        $swOne.Stop()
        $one.ms = [int]$swOne.ElapsedMilliseconds

        # 3) 崩溃恢复
        if ($one.crashed) {
            if ($Snapshot -ne '') {
                Write-LctVmBatchLine -Text ('    崩溃 → 回滚快照 "' + $Snapshot + '" 并重建环境')
                $rv = Invoke-LctVmRun -Params @('revertToSnapshot', $vmx, $Snapshot) -TimeoutSec 600
                if ($rv.ok) {
                    Start-Sleep -Seconds 5
                    # 关键：revertToSnapshot 会把 VM 关机再恢复，但**不会自动启动**（实测踩过：
                    # 回滚后 VM 状态变成 installed、list 里 0 台运行，后续全失败）。
                    $lst = Invoke-LctVmRun -Params @('list') -TimeoutSec 30
                    $vmRunning = [string]$lst.out -match [regex]::Escape((Split-Path $vmx -Leaf))
                    if (-not $vmRunning) {
                        Write-LctVmBatchLine -Text '    VM 未运行，启动中（nogui）'
                        $null = Invoke-LctVmRun -Params @('start', $vmx, 'nogui') -TimeoutSec 180
                        Start-Sleep -Seconds 5
                    }
                    # 等 tools 恢复（开机 + 登录需要时间，给足 3 分钟）
                    $ok = $false
                    for ($try = 1; $try -le 36; $try++) {
                        $ts = Invoke-LctVmRun -Params @('checkToolsState', $vmx) -TimeoutSec 20
                        if ($ts.out -match '(?i)^\s*running\s*$') { $ok = $true; break }
                        Start-Sleep -Seconds 5
                    }
                    if ($ok) { & $ensureEnv; $one.recovered = $true; $recoverCount++ }
                    else { $null = $warnings.Add('回滚后 VMware Tools 未恢复（' + $tk.file + ' 之后的任务可能失败）') }
                } else {
                    $null = $warnings.Add('回滚快照失败: ' + $rv.out)
                    $stopReason = '回滚失败，停止'
                    $null = $results.Add([pscustomobject]$one)
                    break
                }
            } else {
                $stopReason = '崩溃且未提供 -Snapshot，无法恢复 VM，停止（已测完的部分见 results）'
                $null = $results.Add([pscustomobject]$one)
                break
            }
        }
        $null = $results.Add([pscustomobject]$one)
    }
    $swAll.Stop()

    $all = @($results)
    $sum2 = [ordered]@{
        tasks = @($plan).Count
        done = @($all).Count
        crashedDrivers = @($all | Where-Object { $_.crashed }).Count
        recovered = $recoverCount
        failed = @($all | Where-Object { $_.error -ne '' }).Count
        stoppedEarly = $stopReason
        totalMin = [Math]::Round($swAll.Elapsed.TotalMinutes, 1)
    }
    $data = [pscustomobject][ordered]@{
        applied = $true
        summary = [pscustomobject]$sum2
        results = $all
        snapshot = $Snapshot
        notes = @($collected.notes)
        note = '每个驱动的 verdict 汇总在 verdictSummary；crashed=true 表示该驱动有变异导致崩溃/挂起。recovered=true 表示已回滚快照并重建环境。'
    }
    return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
}

function Write-LctVmBatchLine {
    # 模块里不能用 Write-Host（引擎 stdout 只允许最终 JSON），所以这里只写日志
    param([string]$Text)
    try { $null = Write-LctLog -Verb 'driver.vm.batch' -Level 'info' -Message $Text } catch { }
}

# ---------------- verb: discover（暴力扫 IOCTL 码） ----------------

function Invoke-LctVmDiscover {
    <#
    .SYNOPSIS driver.vm.discover：不知道 profile 时，靠暴力扫找到能用的 IOCTL 码
    .DESCRIPTION
      解决「没有 profile 就没法测」的死结：
        即使完全不知道驱动支持哪些 IOCTL，也能通过遍历码范围 + 观察响应来发现入口。

      判别依据（实测 rtcore64）：
        ok-data            → 功能执行成功，**确定是这个码**（最强）
        ERROR_INVALID_FUNCTION(1)  → 驱动不认这个码（确定无效）
        ERROR_INVALID_PARAMETER(87)→ 可能认了但参数不对，也可能不认（**不确定**）
        其他错误码（如 1450）    → 处理了但失败，说明**码是有效的**（强信号）
        崩溃/超时            → 该码会越界或死锁（危险但也是有效证据）

      为什么用 step=4：IOCTL 码低 2 位是 Method，同一功能通常只在一个 Method 上实现，
      所以步长 4 能覆盖所有"功能号"而不浪费。要全扫可以 -Step 1。
    .NOTES 默认只预览。真扫会连续发送几十个 IOCTL，**可能让驱动崩溃/挂起**（有 -Snapshot 时可配合 batch 恢复）。
    #>
    param(
        [string]$GuestSys = '',
        [string]$Devices = '',
        [string]$Base = '0x80002000',
        [int]$Count = 64,
        [int]$Step = 4,
        [int]$InSize = 48,
        [int]$TimeoutSec = 8,
        [switch]$Apply
    )
    $verb = 'driver.vm.discover'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $ready = Test-LctVmReady
    if (-not $ready.ok) { return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($ready.reasons) }
    $auth = $ready.auth
    $vmx = $ready.config.vmx
    $gd = [string]$ready.config.guestDir
    if ([string]::IsNullOrWhiteSpace($GuestSys)) { $GuestSys = Join-Path $gd 'target.sys' }
    $guestResult = Join-Path $gd 'result.json'
    $guestProbe = Join-Path $gd 'probe.ps1'
    $psG = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
    if ($Count -lt 1 -or $Count -gt 1024) { return New-LctResult -Verb $verb -Errors @('Count 超出范围 1..1024') }
    if ($Step -lt 1 -or $Step -gt 16) { return New-LctResult -Verb $verb -Errors @('Step 超出范围 1..16') }
    if ($InSize -lt 4 -or $InSize -gt 4096) { return New-LctResult -Verb $verb -Errors @('InSize 超出范围 4..4096') }

    $baseVal = [Convert]::ToUInt32(($Base -replace '^0x', ''), 16)
    $codes = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $Count; $i++) {
        $c = [uint64]$baseVal + [uint64]($i * $Step)
        # 注意：0xFFFFFFFF 在 PowerShell 里是 int32 = -1（转 uint64 还会抛异常），
        # 所以用 2^32 = 0x100000000（正整数）做上界判断。
        if ($c -ge 4294967296) { break }
        $null = $codes.Add([uint32]$c)
    }
    $inHex = (('00' * $InSize))

    if (-not $Apply) {
        $data = [pscustomobject][ordered]@{
            applied = $false
            guestSys = $GuestSys; devices = $Devices
            base = $Base; count = @($codes).Count; step = $Step; inSize = $InSize; perCodeTimeoutSec = $TimeoutSec
            firstCodes = @($codes | Select-Object -First 5 | ForEach-Object { '0x{0:X8}' -f $_ })
            lastCode = ('0x{0:X8}' -f $codes[@($codes).Count - 1])
            estimatedMin = [Math]::Round((@($codes).Count * ($TimeoutSec * 0.4 + 1) / 60), 1)
            note = '预览：逐个发送 IOCTL（每条超时 ' + $TimeoutSec + 's）。判别：ok-data=确定有效；err=1 确定无效；err=87 不确定；其他错误码/崩溃=有效但危险。加 -Apply 才真扫。'
        }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
    }

    # 确保 guest 脚本最新
    $probeLocal = Join-Path $script:LctVmRoot 'tools\vm-agent\guest-probe.ps1'
    if (Test-Path -LiteralPath $probeLocal) {
        $null = Invoke-LctVmRun -Params @('copyFileFromHostToGuest', $vmx, $probeLocal, $guestProbe) -User $auth.user -Pass $auth.pass -TimeoutSec 60
    }

    $results = New-Object System.Collections.ArrayList
    $stopReason = ''
    $vmMayBeDead = $false
    $swAll = [Diagnostics.Stopwatch]::StartNew()
    # 注意：[ordered]@{ probes = @() } 是**固定大小数组**，对它 .Add() 会抛
    # `Collection was of a fixed size`（项目老坑），所以用独立 ArrayList 收集。
    $probesList = New-Object System.Collections.ArrayList
    # 多 payload 对比（破解 87 的不可区分性）：
    #   实测 rtcore64：真码 0x80002048 在全 0 payload 下返回 87（被 NULL 检查拦），
    #   和「不认这个码」长得一模一样 → 单一 payload 根本分不出来。
    #   解法：再发一次「全 0x01」。如果两次响应不同（verdict/错误码发生变化），
    #   说明这个码**确实在处理参数**，只是参数值不对 → 判定 param-sensitive（强信号）。
    $payloadSet = @(
        @{ tag = 'zeros'; hex = ('00' * $InSize) }
        @{ tag = 'ones'; hex = ('01' * $InSize) }
    )
    foreach ($c in @($codes)) {
        $codeHex = ('0x{0:X8}' -f $c)
        $resps = New-Object System.Collections.ArrayList
        $codeCrashed = $false
        $codeTimeout = $false
        foreach ($pl in $payloadSet) {
            $parts = New-Object System.Collections.ArrayList
            $null = $parts.Add("`$env:LCT_SYS='$GuestSys'")
            $null = $parts.Add("`$env:LCT_IOCTL='$codeHex'")
            $null = $parts.Add("`$env:LCT_INHEX='$($pl.hex)'")
            if (-not [string]::IsNullOrWhiteSpace($Devices)) { $null = $parts.Add("`$env:LCT_DEVICES='$Devices'") }
            $cmdText = ($parts -join '; ') + ('; & ''' + $guestProbe + '''')
            $sw1 = [Diagnostics.Stopwatch]::StartNew()
            $run = Invoke-LctVmRun -Params @('runProgramInGuest', $vmx, $psG, '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', $cmdText) -User $auth.user -Pass $auth.pass -TimeoutSec $TimeoutSec
            $sw1.Stop()
            if ($run.timedOut) {
                Start-Sleep -Seconds 3
                $ts = Invoke-LctVmRun -Params @('checkToolsState', $vmx) -TimeoutSec 20
                if ([string]$ts.out -notmatch '(?i)^\s*running\s*$') {
                    $codeCrashed = $true
                    $null = $resps.Add([pscustomobject]@{ payload = $pl.tag; verdict = 'crash'; win32Error = 0; bytesReturned = 0; ms = [int]$sw1.ElapsedMilliseconds })
                    break
                }
                $codeTimeout = $true
                $null = $resps.Add([pscustomobject]@{ payload = $pl.tag; verdict = 'timeout'; win32Error = 0; bytesReturned = 0; ms = [int]$sw1.ElapsedMilliseconds })
                break   # 该码已证明危险，不再试其它 payload
            }
            $tmp = Join-Path $env:TEMP ('lct-dsc-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.json')
            $pull = Invoke-LctVmRun -Params @('copyFileFromGuestToHost', $vmx, $guestResult, $tmp) -User $auth.user -Pass $auth.pass -TimeoutSec 30
            $rr = [pscustomobject]@{ payload = $pl.tag; verdict = 'pull-failed'; win32Error = 0; bytesReturned = 0; ms = [int]$sw1.ElapsedMilliseconds }
            if ($pull.ok -and (Test-Path -LiteralPath $tmp)) {
                try {
                    $gr = Get-Content -LiteralPath $tmp -Raw -Encoding UTF8 | ConvertFrom-Json
                    $rr = [pscustomobject]@{ payload = $pl.tag; verdict = [string]$gr.verdict; win32Error = [int]$gr.win32Error; bytesReturned = [int]$gr.bytesReturned; ms = [int]$sw1.ElapsedMilliseconds }
                } catch { }
            }
            $null = $resps.Add($rr)
        }

        # ---- 判定 ----
        $one = [ordered]@{ code = $codeHex; kind = 'unknown'; verdict = ''; win32Error = 0; bytesReturned = 0; ms = 0; note = ''; payloads = @($resps | ForEach-Object { $_.payload + ':' + $_.verdict + '/' + $_.win32Error }) }
        $one.ms = [int](@($resps | Measure-Object -Property ms -Sum).Sum)
        if ($codeCrashed) {
            $one.kind = 'crash'; $one.verdict = 'crash'
            $one.note = 'IOCTL 让 VM 崩了（最强信号：这个码确实在处理，且不检查参数）'
            $null = $results.Add([pscustomobject]$one)
            $vmMayBeDead = $true
            $stopReason = ('码 ' + $codeHex + ' 导致 VM 崩溃，停止扫描')
            break
        }
        if ($codeTimeout) {
            $one.kind = 'timeout'; $one.verdict = 'timeout'
            $one.note = 'IOCTL 挂起但 VM 还活着（强信号：码有效且不检查地址/长度）'
            $null = $results.Add([pscustomobject]$one)
            continue
        }
        $vs = @($resps | ForEach-Object { [string]$_.verdict })
        $es = @($resps | ForEach-Object { [int]$_.win32Error })
        $hasOk = @($vs | Where-Object { $_ -eq 'ok-data' }).Count -gt 0
        $hasOther = @($es | Where-Object { $_ -ne 0 -and $_ -ne 87 -and $_ -ne 1 }).Count -gt 0
        $allInvalid = (@($es | Where-Object { $_ -eq 87 }).Count -eq @($es).Count)
        $differ = ((@($vs | Select-Object -Unique)).Count -gt 1) -or ((@($es | Select-Object -Unique)).Count -gt 1)
        $one.verdict = $vs[0]; $one.win32Error = $es[0]
        $one.bytesReturned = [int](@($resps | ForEach-Object { $_.bytesReturned }) | Measure-Object -Maximum).Maximum
        if ($hasOk) { $one.kind = 'accepted'; $one.note = '功能执行成功（返回 ' + $one.bytesReturned + ' 字节）' }
        elseif ($allInvalid) {
            if ($differ) {
                $one.kind = 'param-sensitive'
                $one.note = ('不同 payload 响应不同（' + ((@($vs | Select-Object -Unique)) -join '/') + ' / err ' + ((@($es | Select-Object -Unique)) -join '/') + '）→ 码有效，只是参数不对')
            } else { $one.kind = 'invalid-param'; $one.note = '所有 payload 都 87 → 无法区分"认了但参数不对"和"不认"' }
        }
        elseif ($hasOther) { $one.kind = 'other-error'; $one.note = ('错误码 ' + ((@($es | Where-Object { $_ -ne 0 -and $_ -ne 87 -and $_ -ne 1 })) -join '/') + '：码有效但调用失败') }
        elseif ($differ) { $one.kind = 'param-sensitive'; $one.note = '不同 payload 响应不同 → 码在处理参数' }
        else { $one.kind = 'no-data'; $one.note = '调用成功但没数据' }
        $null = $results.Add([pscustomobject]$one)
    }
    $swAll.Stop()

    $all = @($results)
    $sum = [ordered]@{
        scanned = @($all).Count
        accepted = @($all | Where-Object { $_.kind -eq 'accepted' }).Count
        otherError = @($all | Where-Object { $_.kind -eq 'other-error' }).Count
        paramSensitive = @($all | Where-Object { $_.kind -eq 'param-sensitive' }).Count
        invalidParam = @($all | Where-Object { $_.kind -eq 'invalid-param' }).Count
        notImplemented = @($all | Where-Object { $_.kind -eq 'not-implemented' }).Count
        timeout = @($all | Where-Object { $_.kind -eq 'timeout' }).Count
        crash = @($all | Where-Object { $_.kind -eq 'crash' }).Count
        other = @($all | Where-Object { $_.kind -notin @('accepted', 'other-error', 'invalid-param', 'not-implemented', 'timeout', 'crash') }).Count
        stoppedEarly = $stopReason
        vmMayBeDead = $vmMayBeDead
        totalMin = [Math]::Round($swAll.Elapsed.TotalMinutes, 1)
    }
    # 候选码分两档（实测教训：全 0 payload 会被 NULL 检查掩盖 —— rtcore64 的 kread(0x80002048)
    # 在 addr=0 时返回 87，看起来和"不认这个码"一样。而 patch 的偏移是驱动特定的，不能通用假设。）
    #   强候选：accepted（功能确认）/ other-error（真被处理了，如 1450）/ timeout（挂起）
    #   弱候选：invalid-param(87) —— **无法区分"认了但参数不对"和"根本不认"**，只能交给 vm.fields 进一步验证
    $rank = @{ 'accepted' = 0; 'param-sensitive' = 1; 'other-error' = 2; 'timeout' = 3; 'crash' = 4; 'invalid-param' = 5 }
    # param-sensitive 是多 payload 对比的新产物：不同 payload 响应不同 → 码在处理参数（强信号）
    $strong = @($all | Where-Object { $_.kind -in @('accepted', 'param-sensitive', 'other-error', 'timeout', 'crash') } | Sort-Object { $rank[$_.kind] }, code)
    $weak = @($all | Where-Object { $_.kind -eq 'invalid-param' } | Sort-Object code)
    $data = [pscustomobject][ordered]@{
        applied = $true
        guestSys = $GuestSys; base = $Base; count = @($codes).Count; step = $Step; inSize = $InSize
        summary = [pscustomobject]$sum
        strongCandidates = @($strong | ForEach-Object { $_.code })
        weakCandidates = @($weak | ForEach-Object { $_.code })
        candidates = @($strong | ForEach-Object { $_.code })
        results = $all
        note = ('强候选 ' + @($strong).Count + ' 个（accepted/other-error/timeout）；弱候选 ' + @($weak).Count + ' 个（invalid-param=87，无法区分"认了但参数不对"和"不认"）。先用 strongCandidates 喂 driver.vm.fields；weakCandidates 作为兜底（可能包含被 NULL 检查掩盖的真码，如 rtcore64 的 kread）。')
    }
    return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
}

# ---------------- verb: fromprobe（探测结果 → 可审定 profile） ----------------

function Invoke-LctVmFromProbe {
    <#
    .SYNOPSIS driver.profile.fromprobe：把 dispatch + 差分探测的结果合成一份 draft profile
    .DESCRIPTION
      解决「profile 要人手写 107 行」的问题。自动填的部分：
        target.sha256 / fileName        ← 算
        locate.candidates（设备名）      ← 静态扫
        actions.<name>.ioctl            ← 参数 / dispatch 范围 / 用户指定
        actions.<name>.in               ← 差分探测的有效字段偏移
        actions.<name>.out              ← **默认与 in 同构**（实测 rtcore64 完全一致，可省去手写）
        layout.method                   ← **ioctl & 3**（纯算术：0=buffered 1=in-direct 2=out-direct 3=neither）
        actions.<name>.presets          ← 探测用的 baseline
        risk.level                      ← method=3 或 探测到崩溃 → bsod

      字段语义名用 field_N 占位 —— **不影响执行**（执行器按位置/类型的字节布局读写，不认名字）。
      **产物可直接执行**：VM 里崩了回滚快照即可，不需要先人工审定。只有「把结论用到实体机」那一步才需要人复核。
    .NOTES 默认预览。真跑会 push 驱动并发送 IOCTL（约 1-2 分钟）。
    #>
    param(
        [Parameter(Mandatory)][string]$SysPath,
        [string]$Ioctl = '',
        [int]$InSize = 48,
        [int]$BlockSize = 4,
        [string]$ActionName = 'auto',
        [int]$TimeoutSec = 30,
        [string]$Patch = '',
        [string]$Snapshot = '',
        [switch]$Apply
    )
    $verb = 'driver.profile.fromprobe'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    if (-not (Test-Path -LiteralPath $SysPath)) { return New-LctResult -Verb $verb -Errors @('找不到驱动: ' + $SysPath) }
    if ($InSize -lt 4 -or $InSize -gt 4096) { return New-LctResult -Verb $verb -Errors @('InSize 超出范围 4..4096') }

    $sha = (Get-FileHash -LiteralPath $SysPath -Algorithm SHA256).Hash.ToUpperInvariant()
    $fname = Split-Path $SysPath -Leaf
    $profId = [IO.Path]::GetFileNameWithoutExtension($SysPath)

    # 1) 静态：设备名候选 + 跳转表范围
    $devNames = @()
    try {
        $draft = New-LctDriverProfileDraft -Path $SysPath
        if ($null -ne $draft -and $draft.ok) {
            $ev = $draft.data.draft.draft.evidence
            # deviceNameCandidates 是 PSCustomObject（{text,width,fileOffset,rva,xrefs}），
            # 直接 [string] 转换会得到空串 —— 必须取 .text
            $devNames = @($ev.deviceNameCandidates | ForEach-Object { [string]$_.text } | Where-Object { $_ -ne "" })
        }
    } catch { $null = $warnings.Add('静态草案失败: ' + $_.Exception.Message) }
    $jt = $null
    try { $jt = Get-LctPrfJumpTable -Path $SysPath } catch { }

    # 2) 定 ioctl
    $code = ''
    $codeSource = ''
    if (-not [string]::IsNullOrWhiteSpace($Ioctl)) { $code = $Ioctl; $codeSource = '参数指定' }
    elseif ($null -ne $jt -and $jt.hit -and $jt.base -ne '?' -and $jt.base -ne '') { $code = $jt.base; $codeSource = 'dispatch 范围起点（需验证！范围起点的码不一定是有效功能）' }
    if ($code -eq '') {
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @('没有 ioctl 码：dispatch 也没识别出跳转表。请用 -Ioctl 指定，或先跑 driver.vm.discover 找候选码。')
    }
    $codeVal = [Convert]::ToUInt32(($code -replace '^0x', ''), 16)
    $methodVal = $codeVal -band 3
    $methodNames = @('buffered', 'in-direct', 'out-direct', 'neither')

    if (-not $Apply) {
        $data = [pscustomobject][ordered]@{
            applied = $false
            sysPath = $SysPath; sha256 = $sha; profileId = $profId
            ioctl = $code; ioctlSource = $codeSource
            layoutMethod = $methodNames[$methodVal]
        patchUsed = $patchToUse
        patchSource = $patchSource
            deviceCandidates = $devNames
            dispatchRange = $(if ($null -ne $jt -and $jt.hit) { $jt.ioctlRange } else { '' })
            inSize = $InSize; blockSize = $BlockSize
            probes = [Math]::Ceiling($InSize / $BlockSize)
            estimatedMin = [Math]::Round(($InSize / $BlockSize * 2.5 / 60 + 0.5), 1)
            note = '预览：会 push 驱动 + 跑 ' + [Math]::Ceiling($InSize / $BlockSize) + ' 次差分探测（两轮），然后合成 profile。产物可直接在 VM 里执行（崩了回滚快照）。'
        }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
    }

    # 3) 真跑：push + 差分探测
    # 注意：后面 presets 扫描要用 $ready.config / $ready.auth，必须先取一次。
    $ready = Test-LctVmReady
    if (-not $ready.ok) { return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($ready.reasons) }
    $push = Push-LctVmDriver -Path $SysPath -Name 'target.sys' -Apply
    if ($null -eq $push -or -not $push.ok) {
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @('push 失败: ' + $(if ($null -ne $push) { (@($push.errors) -join ';') } else { 'null' }))
    }
    # 注意：不用 patch（patch 的偏移是驱动特定的，通用场景下不知道 addr 在哪）。
    # 代价：addr 字段可能被 NULL 检查拦成 87，探测会漏掉它 —— 这一点必须在 profile 里标注。
    # 两轮探测（实测必需）：
    #   轮 1 无 patch：payload 全 0 → 能探到「addr 这类被 NULL 检查掩盖的字段」
    #                （rtcore64 实测：addr=0 得 87，addr=1 行为变 → off 8/12 判 active-strong）
    #   轮 2 有 patch：把 addr 槽位换成 guest 内核基址 → baseline 能成功 → 能探到 offset/readSize
    #                （rtcore64 实测：off 20/24 判 active-strong，但 addr 区被 patch 遮罩）
    # 两轮结果取并集才能拼出完整布局。patch 偏移是驱动特定的，所以要么用户给 -Patch，要么只能跑一轮。
    $fd = Invoke-LctVmFields -Ioctl $code -InSize $InSize -BlockSize $BlockSize -TimeoutSec $TimeoutSec -Apply
    if ($null -eq $fd -or -not $fd.ok -or $null -eq $fd.data) {
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @('差分探测失败: ' + $(if ($null -ne $fd) { (@($fd.errors) -join ';') } else { 'null' }))
    }
    $rounds = @(@{ tag = 'no-patch'; data = $fd.data })

    # ---- 合并相邻确认块（先把轮 1 的块合并，才能正确推导 patch 宽度）----
    # 关键：探测粒度是 BlockSize(4)，一个 u64 字段会表现成两块相邻 active-strong。
    # 不合并 → addr(u64@8) 变 field_8+field_12，且自动推导的 patch 只有 4 字节 → baseline 必失败（实测踩过）。
    $mergeAdjacent = {
        param($items)
        $out = New-Object System.Collections.ArrayList
        $sorted = @($items | Sort-Object offset)
        $cur = $null
        foreach ($f in $sorted) {
            if ($null -eq $cur) {
                $cur = [pscustomobject]@{ offset = [int]$f.offset; size = [int]$f.size; kind = [string]$f.kind; rounds = @($f.round) }
                continue
            }
            if ([int]$f.offset -eq ([int]$cur.offset + [int]$cur.size)) {
                $cur.size = [int]$cur.size + [int]$f.size
                if ($f.kind -eq 'crash') { $cur.kind = 'crash' }
                $cur.rounds = @($cur.rounds) + @($f.round)
            } else {
                $null = $out.Add($cur)
                $cur = [pscustomobject]@{ offset = [int]$f.offset; size = [int]$f.size; kind = [string]$f.kind; rounds = @($f.round) }
            }
        }
        if ($null -ne $cur) { $null = $out.Add($cur) }
        return , $out
    }

    $r1raw = @($fd.data.fields | Where-Object { $_.kind -in @('active-strong', 'crash') } | ForEach-Object {
            [pscustomobject]@{ offset = [int]$_.offset; size = [int]$_.size; kind = [string]$_.kind; round = 'no-patch' }
        })
    $r1merged = & $mergeAdjacent $r1raw

    # ---- 自动推导第二轮 patch ----
    # 逻辑：轮 1 里第一个合并后的字段，很可能是「把 0 变成非 0 就改变行为」的那个
    # （rtcore64 实测 = addr(u64@8)：addr=0 被 NULL 检查拒成 87，addr=1 就走另一条路）。
    # 用它做 patch（换成 guest 内核基址），第二轮 baseline 才能成功，从而探到 offset/readSize。
    $patchToUse = $Patch
    $patchSource = 'user'
    if ([string]::IsNullOrWhiteSpace($patchToUse) -and @($r1merged).Count -gt 0) {
        $patchToUse = ('{0}:{1}' -f [int]$r1merged[0].offset, [int]$r1merged[0].size)
        $patchSource = 'auto(round-1 merged first field)'
    }
    if (-not [string]::IsNullOrWhiteSpace($patchToUse)) {
        $fd2 = Invoke-LctVmFields -Ioctl $code -InSize $InSize -BlockSize $BlockSize -Patch $patchToUse -TimeoutSec $TimeoutSec -Apply
        if ($null -ne $fd2 -and $fd2.ok -and $null -ne $fd2.data) {
            $bl2 = [string]$fd2.data.baseline.verdict
            $rounds += @{ tag = ('with-patch(' + $patchToUse + ')'); data = $fd2.data }
            if ($bl2 -ne 'ok-data') {
                $null = $warnings.Add(('第二轮 baseline 不是 ok-data（' + $bl2 + '），patch ' + $patchToUse + ' 可能猜错偏移。可用 -Patch 手动指定。'))
            }
        } else {
            $null = $warnings.Add('第二轮（带 patch ' + $patchToUse + '）探测失败，只用了第一轮结果')
        }
    } else {
        $null = $warnings.Add('第一轮没探到任何确认字段，无法推导 patch —— 结果可能不完整。')
    }

    # ---- 合并两轮 ----
    $allRaw = New-Object System.Collections.ArrayList
    foreach ($rd in $rounds) {
        foreach ($f in @($rd.data.fields)) {
            if ($f.kind -notin @('active-strong', 'crash')) { continue }
            $null = $allRaw.Add([pscustomobject]@{ offset = [int]$f.offset; size = [int]$f.size; kind = [string]$f.kind; round = [string]$rd.tag })
        }
    }
    # 去重（同 offset 同 size 只留一次）
    $dedup = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($f in @($allRaw | Sort-Object offset, size)) {
        $k = ([string]$f.offset + '/' + [string]$f.size)
        if (-not $seen.ContainsKey($k)) { $seen[$k] = $true; $null = $dedup.Add($f) }
    }
    $fdAllFields = & $mergeAdjacent $dedup
    $fdAllFields = @($fdAllFields)
    if ($null -ne $fd.data.summary -and [bool]$fd.data.summary.vmMayBeDead) {
        $null = $warnings.Add('探测过程中 VM 可能崩溃了（vmMayBeDead=true）。产物可能不完整。' + $(if ($Snapshot -ne '') { ' 可用 -Snapshot 配合 driver.vm.batch 恢复。' } else { '' }))
    }

    # 4) 从探测结果重建 in 布局
    #    active-strong / crash 算"确认字段"；active-weak 可能是回填噪音（不算）；padding 明确写出
    $fields = $fdAllFields
    # 确认字段列表（差分探测合并后的结果）
    $fields = $fdAllFields
    $confirmed = @($fields | Sort-Object offset)

    # 布局生成：每个确认字段要**落在它探测到的偏移上**，中间用 padding 填。
    # 关键陷阱（实测踩过）：padding 用「大块 bytes」会被对齐规则推走。
    #   ConvertTo-LctPrfBuffer 每字段按 min(size, align=8) 对齐，
    #   所以 20 字节的 tail padding 在偏移 28 上（28%8=4）会被推到 32 → 总长从 48 变 52。
    # 解法：padding 一律拆成「8 字节块 + 1 字节块」——8 字节块(step=8)只在 8 倍数处落位，
    #       1 字节块(step=1)任何位置都对，两种都不会触发额外填充。
    $layout = New-Object System.Collections.ArrayList
    $cursor = 0
    $alignWarn = New-Object System.Collections.ArrayList
    foreach ($f in $confirmed) {
        $off = [int]$f.offset; $sz = [int]$f.size
        # 补齐到目标偏移
        # 注意：8 字节块只在 cursor 是 8 的倍数时才用 —— 否则它自己会被编码器的
        # 对齐规则推走（实测：在偏移 28 放 8 字节块 → 28%8=4 → 填充到 32 → 总长失控）。
        while ($cursor -lt $off) {
            $gap = $off - $cursor
            if (($cursor % 8) -eq 0 -and $gap -ge 8) {
                $null = $layout.Add([ordered]@{ name = ('pad8_' + $cursor); type = 'bytes'; len = 8 })
                $cursor += 8
            } else {
                $null = $layout.Add([ordered]@{ name = ('padb_' + $cursor); type = 'bytes'; len = 1 })
                $cursor += 1
            }
        }
        # 字段自身的对齐要求（step = min(size,8)）；不满足就会被编码器填充 → 长度失控
        $t2 = if ($sz -ge 8) { 'u64' } else { 'u32' }
        $step = if ($sz -ge 8) { 8 } else { 4 }
        if (($cursor % $step) -ne 0) {
            $null = $alignWarn.Add(('field_' + $off + '(' + $t2 + ') 落在偏移 ' + $cursor + '，不是 ' + $step + ' 的倍数 → 编码器会插入填充'))
        }
        $null = $layout.Add([ordered]@{ name = ('field_' + $off); type = $t2 })
        $cursor += $sz
    }
    # 尾部补齐到 InSize（同样：8 字节块只在 8 的倍数处用）
    while ($cursor -lt $InSize) {
        $gap = $InSize - $cursor
        if (($cursor % 8) -eq 0 -and $gap -ge 8) {
            $null = $layout.Add([ordered]@{ name = ('pad8_' + $cursor); type = 'bytes'; len = 8 })
            $cursor += 8
        } else {
            $null = $layout.Add([ordered]@{ name = ('padb_' + $cursor); type = 'bytes'; len = 1 })
            $cursor += 1
        }
    }
    if (@($alignWarn).Count -gt 0) { foreach ($aw in @($alignWarn)) { $null = $warnings.Add($aw) } }
    # ---- 补齐到 InSize（对齐会改变总长度，实测踩过）----
    # ConvertTo-LctPrfBuffer 每个字段按 min(字段大小, align=8) 对齐。
    # 探测产物常漏掉 4 字节字段（如 offset/value），导致最后一个 padding 落在
    # 非 8 倍数偏移上 → 被填充 → 总长从 48 变 52（实测），驱动收到的尺寸不对。
    # 这里先算出"按对齐规则的真实总长"，再用 1 字节 padding 补到 InSize。
    # （用 1 字节是因为 step=min(1,8)=1，任何偏移都对齐，绝不会再触发填充。）
    $calcTotal = 0
    foreach ($e in @($layout)) {
        $esz = 0
        if ([string]$e.type -eq 'bytes') { $esz = [int]$e.len }
        elseif ([string]$e.type -eq 'u64') { $esz = 8 }
        elseif ([string]$e.type -eq 'u32') { $esz = 4 }
        elseif ([string]$e.type -eq 'u16') { $esz = 2 }
        elseif ([string]$e.type -eq 'u8') { $esz = 1 }
        else { $esz = 8 }
        $estep = [Math]::Min($esz, 8)
        if ($estep -lt 1) { $estep = 1 }
        while (($calcTotal % $estep) -ne 0) { $calcTotal++ }
        $calcTotal += $esz
    }
    $padGuard = 0
    while ($calcTotal -lt $InSize -and $padGuard -lt 64) {
        $null = $layout.Add([ordered]@{ name = ('padx' + $calcTotal); type = 'bytes'; len = 1 })
        $calcTotal += 1
        $padGuard++
    }
    if ($calcTotal -gt $InSize) {
        $null = $warnings.Add(('按布局编码后的总长 ' + $calcTotal + ' 超过 InSize=' + $InSize + '（说明探测漏了字段或粒度不对）。驱动会收到超长 buffer，结论需复核。'))
    } elseif ($calcTotal -eq $InSize -and $padGuard -gt 0) {
        $null = $warnings.Add(('已用 ' + $padGuard + ' 个 1 字节 padding 把编码总长补到 InSize=' + $InSize + '（原为 ' + ($InSize - $padGuard) + '）'))
    }

    # ---- presets 扫描（关键：不给有意义的 size，驱动会全程 no-op，结论全是假的）----
    # 实测踩过：探测产物的 presets 为空 → readSize=0 → 驱动什么都不读就直接成功返回，
    # 于是 matrix 里一堆变异显示 ok-data，看起来"无害"，其实根本没干活。
    # 做法：对每个确认字段试 1/4/8/16，找"能让返回数据非全 0"的值当 preset。
    # 跳过被 patch 覆盖的字段（它的值会被 guest 侧改写成内核基址，设了也没用）。
    $foundPresets = [ordered]@{}
    $presetNotes = New-Object System.Collections.ArrayList
    $patchOff = -1; $patchLen = 0
    if ($patchToUse -match '^(\d+):(\d+)$') { $patchOff = [int]$matches[1]; $patchLen = [int]$matches[2] }
    if (@($confirmed).Count -gt 0) {
        $vmxP = $ready.config.vmx
        $gdP = [string]$ready.config.guestDir
        $guestResultP = Join-Path $gdP 'result.json'
        $guestProbeP = Join-Path $gdP 'probe.ps1'
        $psGP = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
        $authP = $ready.auth
        $guestSysP = Join-Path $gdP 'target.sys'

        $sendPb = {
            param([byte[]]$Buf)
            $hexP = (($Buf | ForEach-Object { '{0:X2}' -f $_ }) -join '')
            $partsP = New-Object System.Collections.ArrayList
            $null = $partsP.Add("`$env:LCT_SYS='$guestSysP'")
            $null = $partsP.Add("`$env:LCT_IOCTL='$code'")
            $null = $partsP.Add("`$env:LCT_INHEX='$hexP'")
            if ($patchToUse -ne '') { $null = $partsP.Add("`$env:LCT_PATCH='$patchToUse'") }
            $cmdP = ($partsP -join '; ') + ('; & ''' + $guestProbeP + '''')
            $null = Invoke-LctVmRun -Params @('runProgramInGuest', $vmxP, $psGP, '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', $cmdP) -User $authP.user -Pass $authP.pass -TimeoutSec $TimeoutSec
            $tmpP = Join-Path $env:TEMP ('lct-ps-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.json')
            $pullP = Invoke-LctVmRun -Params @('copyFileFromGuestToHost', $vmxP, $guestResultP, $tmpP) -User $authP.user -Pass $authP.pass -TimeoutSec 30
            if ($pullP.ok -and (Test-Path -LiteralPath $tmpP)) {
                try {
                    $rp = Get-Content -LiteralPath $tmpP -Raw -Encoding UTF8 | ConvertFrom-Json
                    return [pscustomobject]@{ verdict = [string]$rp.verdict; ret = [int]$rp.bytesReturned; err = [int]$rp.win32Error; outHex = [string]$rp.outHex }
                } catch { }
            }
            return [pscustomobject]@{ verdict = 'pull-failed'; ret = 0; err = 0; outHex = '' }
        }

        foreach ($cf in @($confirmed)) {
            $cOff = [int]$cf.offset; $cSz = [int]$cf.size
            # 被 patch 覆盖的字段跳过（设了也会被 guest 改成内核基址）
            if ($patchOff -ge 0 -and $cOff -lt ($patchOff + $patchLen) -and ($cOff + $cSz) -gt $patchOff) {
                $null = $presetNotes.Add(('field_' + $cOff + ' 被 patch 覆盖，跳过'))
                continue
            }
            foreach ($val in @(1, 4, 8, 16)) {
                $bufP = New-Object byte[] $InSize
                try {
                    if ($cSz -ge 8) { [BitConverter]::GetBytes([UInt64]$val).CopyTo($bufP, $cOff) }
                    else { [BitConverter]::GetBytes([UInt32]$val).CopyTo($bufP, $cOff) }
                } catch { continue }
                $rp = & $sendPb $bufP
                if ([string]$rp.verdict -in @('timeout', 'crash')) {
                    $null = $presetNotes.Add(('field_' + $cOff + '=' + $val + ' → ' + $rp.verdict + '（危险值）'))
                    break
                }
                if ([string]$rp.verdict -eq 'ok-data' -and (([string]$rp.outHex -replace '[0][0]', '') -replace ' ', '') -ne '') {
                    $foundPresets['field_' + $cOff] = $val
                    $null = $presetNotes.Add(('field_' + $cOff + '=' + $val + ' 让返回数据非全 0 ✓'))
                    break
                }
            }
        }
    }

    # 5) 合成 profile（探测产物，可直接在 VM 里执行）
    $presets = [ordered]@{}
    foreach ($pk in $foundPresets.Keys) { $presets[$pk] = $foundPresets[$pk] }
    if ($foundPresets.Count -eq 0 -and @($confirmed).Count -gt 0) {
        $null = $warnings.Add('presets 扫描没找到"能让驱动真干活"的值 —— 所有变异都可能只是 no-op，结论不可信。')
    }

    $action = [ordered]@{
        ioctl = $code
        in = @($layout)
        # out 默认与 in 同构（实测 rtcore64 完全一致）—— 不写，由执行器按 in 推导
        presets = $presets
    }
    $riskLevel = 'bsod'
    $riskNotes = '探测生成：字段语义未确认，未经验证直接使用可能蓝屏。'
    if ($methodVal -eq 3) { $riskNotes = 'METHOD_NEITHER：驱动直接操作用户态指针，未验证前不要执行。' }
    if (@($fdAllFields | Where-Object { $_.kind -eq 'crash' }).Count -gt 0) {
        $riskNotes += ' 探测中已出现崩溃（某些偏移会越界），风险更高。'
    }
    $prof = [ordered]@{
        id = $profId
        kind = 'driver-profile'
        engineApi = 1
        target = [ordered]@{ sha256 = $sha; fileName = $fname }
        locate = [ordered]@{ candidates = @($devNames) }
        actions = [ordered]@{ ($ActionName) = $action }
        layout = [ordered]@{ method = $methodNames[$methodVal]; align = 8 }
        risk = [ordered]@{ level = $riskLevel; notes = $riskNotes }
        requires = [ordered]@{ restart = $false; admin = $true; elevation = 'admin' }
        source = [ordered]@{
            generatedBy = 'driver.profile.fromprobe'
            probeGenerated = $true
            verifiedInVm = $true
            ioctlSource = $codeSource
            dispatchRange = $(if ($null -ne $jt -and $jt.hit) { $jt.ioctlRange } else { '' })
        }
        note = '字段偏移来自差分探测（实测），语义名用 field_N 占位 —— 但**不影响执行**（执行器是按位置和类型的字节布局读写）。可直接 driver.vm.matrix 跑变异矩阵。要更好读可以自己改名。'
    }
    $json = ($prof | ConvertTo-Json -Depth 12)


    # 6) 落盘
    $profDir = Join-Path $script:LctVmRoot 'var\driver-profiles'
    if (-not (Test-Path -LiteralPath $profDir)) { $null = New-Item -ItemType Directory -Path $profDir -Force }
    $outPath = Join-Path $profDir ($profId + '.json')
    $existing = Test-Path -LiteralPath $outPath
    [IO.File]::WriteAllText($outPath, $json, (New-Object System.Text.UTF8Encoding($false)))
    if ($existing) { $null = $warnings.Add('覆盖了已存在的 profile: ' + $outPath) }

    $data = [pscustomobject][ordered]@{
        applied = $true
        profilePath = $outPath
        profileId = $profId
        ioctl = $code
        layoutMethod = $methodNames[$methodVal]
        confirmedFields = @($confirmed | ForEach-Object { [ordered]@{ offset = $_.offset; size = $_.size; kind = $_.kind } })
        layout = @($layout)
        readyForVm = $true
        presets = $presets
        presetNotes = @($presetNotes)
        probeRounds = @($rounds | ForEach-Object { [ordered]@{ round = $_.tag; summary = $_.data.summary } })
        nextSteps = @(
            '（可选）把 field_N 改成语义名，纯粹为了可读性，不影响执行',
            '（可选）driver.vm.matrix -Profile <id> -Action auto 直接跑变异矩阵',
            '（可选）如果漏了 addr 这类被 NULL 检查掩盖的字段，用 -Ioctl + 正确的 baseline 重跑 driver.vm.fields'
        )
        note = '产物已写入 var\driver-profiles\，**可直接执行**（Vm 里崩了回滚快照即可）。要应用到实体机时才需要人工复核。'
    }
    return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
}

# ---------------- verb: explore（全自动探索：一个 .sys 进去，能力报告出来） ----------------

function Invoke-LctVmExplore {
    <#
    .SYNOPSIS driver.vm.explore：给一个 .sys，全自动探出「它实际能做什么」
    .DESCRIPTION
      **不需要 profile，不需要人审定**。VM 里崩了回滚快照即可 —— 这正是用 VM 的意义。

      流水线（全部复用已有零件）：
        1. push 驱动
        2. discover 暴力扫 IOCTL 码（找候选）
        3. 对每个候选码跑 fromprobe（两轮差分探测 → 字段布局 + profile）
        4. 对生成的 profile 跑 matrix（字段边界变异 → 找崩溃/越界）
        5. 汇总成能力结论

      崩溃处理：任一步崩了就停，报告已得结论（可用 -Snapshot 配合 batch 恢复后重跑）。
    .NOTES
      默认只预览。真跑会 push 驱动 + 发几十个 IOCTL + 可能让 VM 崩，
      但**崩了不心疼**——回滚快照 30 秒就回来了。
    #>
    param(
        [Parameter(Mandatory)][string]$SysPath,
        [string]$Base = '0x80002000',
        [int]$Count = 32,
        [int]$Step = 4,
        [int]$InSize = 48,
        [int]$BlockSize = 4,
        [int]$MaxCodes = 3,
        [int]$TimeoutSec = 20,
        [switch]$SkipMatrix,
        [switch]$Apply
    )
    $verb = 'driver.vm.explore'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    if (-not (Test-Path -LiteralPath $SysPath)) { return New-LctResult -Verb $verb -Errors @('找不到驱动: ' + $SysPath) }
    $ready = Test-LctVmReady
    if (-not $ready.ok) { return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($ready.reasons) }

    $sha = (Get-FileHash -LiteralPath $SysPath -Algorithm SHA256).Hash.ToUpperInvariant()
    $fname = Split-Path $SysPath -Leaf
    $profId = [IO.Path]::GetFileNameWithoutExtension($SysPath)

    if (-not $Apply) {
        $data = [pscustomobject][ordered]@{
            applied = $false
            sysPath = $SysPath; sha256 = $sha; profileId = $profId
            phases = @(
                [ordered]@{ phase = 'push'; what = '把驱动推到 guest 并准备环境'; estSec = 10 }
                [ordered]@{ phase = 'discover'; what = ('暴力扫 ' + $Count + ' 个码（step=' + $Step + '）'); estSec = [Math]::Round($Count * 3) }
                [ordered]@{ phase = 'fromprobe'; what = ('对前 ' + $MaxCodes + ' 个候选码做两轮差分探测'); estSec = $MaxCodes * 120 }
                [ordered]@{ phase = 'matrix'; what = '对生成的 profile 跑字段边界变异'; estSec = $MaxCodes * 40 }
            )
            estimatedMin = [Math]::Round(((10 + $Count * 3 + $MaxCodes * 120 + $MaxCodes * 40) / 60), 1)
            note = '预览：不需要 profile，也不需要人审定。VM 里崩了回滚快照即可（-Snapshot 配合 driver.vm.batch 可自动恢复）。加 -Apply 才真跑。'
        }
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
    }

    $swAll = [Diagnostics.Stopwatch]::StartNew()
    # 注意：[ordered]@{ probes = @() } 是**固定大小数组**，对它 .Add() 会抛
    # `Collection was of a fixed size`（项目老坑），所以用独立 ArrayList 收集。
    $probesList = New-Object System.Collections.ArrayList
    $report = [ordered]@{
        sysPath = $SysPath; sha256 = $sha; profileId = $profId
        deviceCandidates = @()
        dispatchRange = ''
        discover = $null
        probes = @()   # 占位，真值在最后从 $probesList 赋值
        theCode = ''
        profilePath = ''
        matrix = $null
        capabilities = @()
        stoppedAt = ''
    }

    # ---- 阶段 1：静态 + push ----
    try {
        $draft = New-LctDriverProfileDraft -Path $SysPath
        if ($null -ne $draft -and $draft.ok) {
            $report.deviceCandidates = @($draft.data.draft.draft.evidence.deviceNameCandidates | ForEach-Object { [string]$_.text } | Where-Object { $_ -ne '' })
        }
    } catch { }
    try {
        $jt = Get-LctPrfJumpTable -Path $SysPath
        if ($null -ne $jt -and $jt.hit) { $report.dispatchRange = $jt.ioctlRange }
    } catch { }

    $push = Push-LctVmDriver -Path $SysPath -Name 'target.sys' -Apply
    if ($null -eq $push -or -not $push.ok) {
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @(('push 失败: ' + $(if ($null -ne $push) { (@($push.errors) -join ';') } else { 'null' })))
    }

    # ---- 阶段 2：discover ----
    $disc = Invoke-LctVmDiscover -Base $Base -Count $Count -Step $Step -InSize $InSize -TimeoutSec 8 -Apply
    if ($null -ne $disc -and $disc.ok -and $null -ne $disc.data) {
        $report.discover = $disc.data.summary
        if ([bool]$disc.data.summary.vmMayBeDead) {
            $report.stoppedAt = 'discover 阶段 VM 崩了'
            $null = $warnings.Add('discover 阶段崩溃，后续阶段跳过')
        }
    } else {
        $null = $warnings.Add('discover 失败: ' + $(if ($null -ne $disc) { (@($disc.errors) -join ';') } else { 'null' }))
    }

    if ($report.stoppedAt -eq '' -and $null -ne $disc -and $null -ne $disc.data) {
        # 候选：强候选优先，其次弱候选
        $cands = New-Object System.Collections.ArrayList
        foreach ($c in @($disc.data.strongCandidates)) { $null = $cands.Add([string]$c) }
        foreach ($c in @($disc.data.weakCandidates)) { if (-not $cands.Contains([string]$c)) { $null = $cands.Add([string]$c) } }
        # 如果 dispatch 有范围，把范围内的码也优先
        if ($report.dispatchRange -ne '') {
            $null = $warnings.Add('dispatch 已识别范围 ' + $report.dispatchRange + '，可优先试这个范围')
        }
        $tryCodes = @($cands | Select-Object -First $MaxCodes)

        foreach ($code in $tryCodes) {
            $one = [ordered]@{ ioctl = $code; fields = 0; confirmed = @(); layoutMethod = ''; crashed = $false; error = '' }
            $fp = $null
            try {
                $fp = Invoke-LctVmFromProbe -SysPath $SysPath -Ioctl $code -InSize $InSize -BlockSize $BlockSize -ActionName 'auto' -TimeoutSec $TimeoutSec -Apply
            } catch { $one.error = $_.Exception.Message }
            if ($null -ne $fp -and $fp.ok -and $null -ne $fp.data) {
                $one.confirmed = @($fp.data.confirmedFields)
                $one.fields = @($one.confirmed).Count
                $one.layoutMethod = [string]$fp.data.layoutMethod
                if (@($one.confirmed).Count -gt 0) {
                    # 探到字段就定案、**立刻停**：fromprobe 每次写同一个 profile 文件，
                    # 继续试后面的码会用「探不到字段的空产物」覆盖掉这个好的（实测踩过）。
                    $report.theCode = $code
                    $report.profilePath = [string]$fp.data.profilePath
                    $null = $warnings.Add(('码 ' + $code + ' 探出 ' + @($one.confirmed).Count + ' 个字段，已定案并停止后续探测'))
                    $null = $report.probes.Add([pscustomobject]$one)
                    break
                }
                $sm = $null
                try { $sm = $fp.data.probeRounds[0].summary } catch { }
                if ($null -ne $sm -and [bool]$sm.vmMayBeDead) {
                    $one.crashed = $true
                    $report.stoppedAt = ('fromprobe(' + $code + ') 让 VM 崩了')
                    $null = $probesList.Add([pscustomobject]$one)
                    break
                }
            } else {
                $one.error = $(if ($null -ne $fp) { (@($fp.errors) -join ';') } else { 'null' })
            }
            $null = $probesList.Add([pscustomobject]$one)
            if ($report.stoppedAt -ne '') { break }
        }

        # ---- 阶段 4：matrix ----
        if ($report.stoppedAt -eq '' -and -not $SkipMatrix -and $report.theCode -ne '') {
            $mx = Invoke-LctVmMatrix -Profile $report.profileId -Action 'auto' -Levels 'baseline,boundary' -MaxVariants 20 -PerVariantTimeoutSec $TimeoutSec -Apply
            if ($null -ne $mx -and $mx.ok -and $null -ne $mx.data) {
                $report.matrix = $mx.data.summary
                $crashV = @($mx.data.results | Where-Object { $_.verdict -in @('crash', 'timeout') })
                if (@($crashV).Count -gt 0) {
                    $null = $warnings.Add(('matrix 里有 ' + @($crashV).Count + ' 条变异导致崩溃/挂起：' + ((@($crashV) | ForEach-Object { $_.mutation }) -join ', ')))
                    $report.stoppedAt = 'matrix 阶段有崩溃/挂起'
                }
            }
        }
    }
    $swAll.Stop()

    # ---- 能力推断 ----
    $caps = New-Object System.Collections.ArrayList
    if ($null -ne $report.discover) {
        $n = [int]$report.discover.accepted
        if ($n -gt 0) { $null = $caps.Add([ordered]@{ what = ('发现 ' + $n + ' 个功能可用的 IOCTL 码'); evidence = 'discover accepted' }) }
        if ([int]$report.discover.otherError -gt 0) { $null = $caps.Add([ordered]@{ what = ('另有 ' + $report.discover.otherError + ' 个码被处理但调用失败（说明码有效）'); evidence = 'discover other-error' }) }
        if ([int]$report.discover.crash -gt 0 -or [int]$report.discover.timeout -gt 0) { $null = $caps.Add([ordered]@{ what = '存在会让驱动挂起/崩溃的 IOCTL 码'; evidence = 'discover crash/timeout' }) }
    }
    if ($report.theCode -ne '') {
        $null = $caps.Add([ordered]@{ what = ('确定可用码 ' + $report.theCode + '，布局已探出 ' + @($probesList | Where-Object { $_.ioctl -eq $report.theCode } | ForEach-Object { @($_.confirmed).Count }) + ' 个字段'); evidence = 'fromprobe' })
    }
    if ($null -ne $report.matrix) {
        if ([int]$report.matrix.crash -gt 0 -or [int]$report.matrix.timeout -gt 0) {
            $null = $caps.Add([ordered]@{ what = '字段边界变异导致崩溃/挂起 → 参数校验不完整'; evidence = 'matrix' })
        }
        if ([int]$report.matrix.okData -gt 0) {
            $null = $caps.Add([ordered]@{ what = ('有 ' + $report.matrix.okData + ' 条畸形输入仍被接受 → 可能是任意读写能力'); evidence = 'matrix' })
        }
    }
    $report.capabilities = @($caps)

    $data = [pscustomobject][ordered]@{
        applied = $true
        sysPath = $SysPath; sha256 = $sha; profileId = $profId
        deviceCandidates = @($report.deviceCandidates)
        dispatchRange = $report.dispatchRange
        discover = $report.discover
        probes = @($probesList)
        theCode = $report.theCode
        profilePath = $report.profilePath
        matrix = $report.matrix
        capabilities = @($report.capabilities)
        stoppedAt = $report.stoppedAt
        totalMin = [Math]::Round($swAll.Elapsed.TotalMinutes, 1)
        note = '这是「实测结论」不是草案：每一步都在 VM 里真跑过。崩了回滚快照即可。要应用到实体机时才需要人工复核。'
    }
    return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
}

Export-ModuleMember -Function Invoke-LctVmConfig, Get-LctVmStatus, Initialize-LctVmGuest, Push-LctVmDriver, Invoke-LctVmProbe, Invoke-LctVmAnchor, Set-LctVmSnapshot, Invoke-LctVmMatrix, Invoke-LctVmFields, Invoke-LctVmBatch, Invoke-LctVmDiscover, Invoke-LctVmFromProbe, Invoke-LctVmExplore, Get-LctVmBatchTasks, Get-LctVmDeps
# ==================== END core\DriverVm.psm1 ====================

# ==================== core\DriverMap.psm1 ====================
# LocalConfigTool - core\DriverMap.psm1
#
# 设备对象 ↔ 驱动对象 ↔ 服务名 的映射查询（只读；不打开设备、不发 IOCTL、不写注册表）。
#
# 为什么需要它：`driver.devices` 的候选是按「服务名」派生的（\\.\<service>），
# 当驱动自己创建的设备名与服务名不一致时，派生候选全部 not-found，用户态无计可施。
# 本模块改用对象管理器视角：
#   - 枚举 \Device（设备对象）与 \Driver（驱动对象）—— 文件系统 API 做不到，必须走 NT API；
#   - 枚举 \GLOBAL?? 的符号链接并用 NtQuerySymbolicLinkObject 解析出真实目标（\??\X → \Device\Y）；
#   - 用「名称一致 / 归一化一致」把设备对象对到驱动对象，再由驱动对象名推服务名，
#     并且**只在注册表里存在同名服务键时才标 serviceVerified=true**；
#   - 对不上的（例如 \Device\HarddiskVolume3 这种驱动自造名字）**明确列为 unresolved，不猜**。
#
# 已知边界（诚实声明，写在返回的 notes 里）：
#   1) 用户态没有「设备对象 → 驱动对象」的权威 API（那在 DEVICE_OBJECT->DriverObject 里，
#      属内核内存）。本模块只做名称层面的映射，命名不一致的一律 unresolved。
#   2) 若需要 100% 权威映射，唯一正路是用内核读原语读 DEVICE_OBJECT->DriverObject->DriverName，
#      那需要 profile + 已加载的漏洞驱动/自研驱动（属 driver.ctl.* 的职责，不在本模块）。

$script:LctDrvMapNativeReady = $false
$script:LctDrvMapNativeError = ''

$script:LctDrvMapNativeSource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public class LctDrvMapNative
{
    [StructLayout(LayoutKind.Sequential)]
    public struct UNICODE_STRING
    {
        public ushort Length;
        public ushort MaximumLength;
        public IntPtr Buffer;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct OBJECT_ATTRIBUTES
    {
        public int Length;
        public IntPtr RootDirectory;
        public IntPtr ObjectName;
        public uint Attributes;
        public IntPtr SecurityDescriptor;
        public IntPtr SecurityQualityOfService;
    }

    [DllImport("ntdll.dll")]
    public static extern uint NtOpenDirectoryObject(out IntPtr DirectoryHandle, uint DesiredAccess, ref OBJECT_ATTRIBUTES ObjectAttributes);

    [DllImport("ntdll.dll")]
    public static extern uint NtQueryDirectoryObject(IntPtr DirectoryHandle, IntPtr Buffer, uint Length, bool ReturnSingleEntry, bool RestartScan, out uint Context, out uint ReturnLength);

    [DllImport("ntdll.dll")]
    public static extern uint NtOpenSymbolicLinkObject(out IntPtr LinkHandle, uint DesiredAccess, ref OBJECT_ATTRIBUTES ObjectAttributes);

    [DllImport("ntdll.dll")]
    public static extern uint NtQuerySymbolicLinkObject(IntPtr LinkHandle, ref UNICODE_STRING LinkTarget, out uint ReturnedLength);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr hObject);

    const uint DIRECTORY_QUERY = 0x0001;
    const uint SYMBOLIC_LINK_QUERY = 0x0001;
    const uint OBJ_CASE_INSENSITIVE = 0x00000040;
    const uint STATUS_SUCCESS = 0x00000000;
    const uint STATUS_MORE_ENTRIES = 0x00000105;
    const uint STATUS_NO_MORE_ENTRIES = 0x8000001A;
    const uint STATUS_BUFFER_TOO_SMALL = 0xC0000023;

    static IntPtr BuildObjectAttributes(string name, out IntPtr nameBuffer, out IntPtr usBuffer)
    {
        nameBuffer = Marshal.StringToHGlobalUni(name);
        UNICODE_STRING us = new UNICODE_STRING();
        us.Length = (ushort)(name.Length * 2);
        us.MaximumLength = (ushort)(us.Length + 2);
        us.Buffer = nameBuffer;
        usBuffer = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(UNICODE_STRING)));
        Marshal.StructureToPtr(us, usBuffer, false);
        OBJECT_ATTRIBUTES oa = new OBJECT_ATTRIBUTES();
        oa.Length = Marshal.SizeOf(typeof(OBJECT_ATTRIBUTES));
        oa.RootDirectory = IntPtr.Zero;
        oa.ObjectName = usBuffer;
        oa.Attributes = OBJ_CASE_INSENSITIVE;
        oa.SecurityDescriptor = IntPtr.Zero;
        oa.SecurityQualityOfService = IntPtr.Zero;
        IntPtr oaBuffer = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(OBJECT_ATTRIBUTES)));
        Marshal.StructureToPtr(oa, oaBuffer, false);
        return oaBuffer;
    }

    static void FreeObjectAttributes(IntPtr oaBuffer, IntPtr nameBuffer, IntPtr usBuffer)
    {
        if (oaBuffer != IntPtr.Zero) { Marshal.FreeHGlobal(oaBuffer); }
        if (usBuffer != IntPtr.Zero) { Marshal.FreeHGlobal(usBuffer); }
        if (nameBuffer != IntPtr.Zero) { Marshal.FreeHGlobal(nameBuffer); }
    }

    // 枚举目录对象，返回 "名字\t类型名" 数组。不做假：打不开就抛异常带上状态码。
    public static string[] EnumDirectory(string root, out string error)
    {
        error = "";
        List<string> results = new List<string>();
        IntPtr nameBuffer = IntPtr.Zero;
        IntPtr usBuffer = IntPtr.Zero;
        IntPtr oaBuffer = BuildObjectAttributes(root, out nameBuffer, out usBuffer);
        IntPtr dirHandle = IntPtr.Zero;
        try
        {
            OBJECT_ATTRIBUTES oa = (OBJECT_ATTRIBUTES)Marshal.PtrToStructure(oaBuffer, typeof(OBJECT_ATTRIBUTES));
            uint st = NtOpenDirectoryObject(out dirHandle, DIRECTORY_QUERY, ref oa);
            if (st != STATUS_SUCCESS)
            {
                error = string.Format("NtOpenDirectoryObject({0}) 失败 status=0x{1:X8}", root, st);
                return results.ToArray();
            }
            int bufferSize = 1 << 16;
            IntPtr buffer = Marshal.AllocHGlobal(bufferSize);
            try
            {
                uint context = 0;
                bool restart = true;
                int guard = 0;
                while (guard++ < 20000)
                {
                    uint returned = 0;
                    uint st2 = NtQueryDirectoryObject(dirHandle, buffer, (uint)bufferSize, false, restart, out context, out returned);
                    restart = false;
                    if (st2 == STATUS_NO_MORE_ENTRIES) { break; }
                    if (st2 == STATUS_BUFFER_TOO_SMALL)
                    {
                        bufferSize *= 2;
                        Marshal.FreeHGlobal(buffer);
                        buffer = Marshal.AllocHGlobal(bufferSize);
                        continue;
                    }
                    if (st2 != STATUS_SUCCESS && st2 != STATUS_MORE_ENTRIES)
                    {
                        error = string.Format("NtQueryDirectoryObject({0}) 失败 status=0x{1:X8}", root, st2);
                        break;
                    }
                    int pos = 0;
                    while (true)
                    {
                        int nameLen = Marshal.ReadInt16(buffer, pos);
                        if (nameLen == 0) { break; }
                        IntPtr namePtr = Marshal.ReadIntPtr(buffer, pos + 8);
                        string entryName = namePtr == IntPtr.Zero ? "" : Marshal.PtrToStringUni(namePtr, nameLen / 2);
                        int typeLen = Marshal.ReadInt16(buffer, pos + 16);
                        IntPtr typePtr = Marshal.ReadIntPtr(buffer, pos + 24);
                        string entryType = typePtr == IntPtr.Zero ? "" : Marshal.PtrToStringUni(typePtr, typeLen / 2);
                        if (entryName.Length > 0) { results.Add(entryName + "\t" + entryType); }
                        pos += 32;
                        if ((pos + 32) > (int)returned) { break; }
                    }
                    if (st2 == STATUS_SUCCESS) { break; }
                }
            }
            finally { Marshal.FreeHGlobal(buffer); }
        }
        catch (Exception ex) { error = "枚举异常: " + ex.Message; }
        finally
        {
            if (dirHandle != IntPtr.Zero) { CloseHandle(dirHandle); }
            FreeObjectAttributes(oaBuffer, nameBuffer, usBuffer);
        }
        return results.ToArray();
    }

    // 解析符号链接对象的目标。失败返回 ""（不抛异常，调用方按空串处理）。
    public static string QuerySymlink(string linkPath, out string error)
    {
        error = "";
        IntPtr nameBuffer = IntPtr.Zero;
        IntPtr usBuffer = IntPtr.Zero;
        IntPtr oaBuffer = BuildObjectAttributes(linkPath, out nameBuffer, out usBuffer);
        IntPtr linkHandle = IntPtr.Zero;
        try
        {
            OBJECT_ATTRIBUTES oa = (OBJECT_ATTRIBUTES)Marshal.PtrToStructure(oaBuffer, typeof(OBJECT_ATTRIBUTES));
            uint st = NtOpenSymbolicLinkObject(out linkHandle, SYMBOLIC_LINK_QUERY, ref oa);
            if (st != STATUS_SUCCESS) { error = string.Format("NtOpenSymbolicLinkObject 失败 status=0x{0:X8}", st); return ""; }
            int cap = 2048;
            IntPtr buf = Marshal.AllocHGlobal(cap * 2);
            try
            {
                UNICODE_STRING target = new UNICODE_STRING();
                target.Length = 0;
                target.MaximumLength = (ushort)(cap * 2);
                target.Buffer = buf;
                uint returned = 0;
                uint st2 = NtQuerySymbolicLinkObject(linkHandle, ref target, out returned);
                if (st2 != STATUS_SUCCESS) { error = string.Format("NtQuerySymbolicLinkObject 失败 status=0x{0:X8}", st2); return ""; }
                int chars = (int)(target.Length / 2);
                if (chars <= 0) { return ""; }
                return Marshal.PtrToStringUni(target.Buffer, chars);
            }
            finally { Marshal.FreeHGlobal(buf); }
        }
        catch (Exception ex) { error = "解析异常: " + ex.Message; return ""; }
        finally
        {
            if (linkHandle != IntPtr.Zero) { CloseHandle(linkHandle); }
            FreeObjectAttributes(oaBuffer, nameBuffer, usBuffer);
        }
    }
}
'@

function Ensure-LctDrvMapNative {
    param()
    if ($script:LctDrvMapNativeReady) { return $true }
    if ('' -ne $script:LctDrvMapNativeError) { return $false }
    try {
        if (-not ('LctDrvMapNative' -as [type])) {
            Add-Type -TypeDefinition $script:LctDrvMapNativeSource -ErrorAction Stop
        }
        $script:LctDrvMapNativeReady = $true
        return $true
    } catch {
        $script:LctDrvMapNativeError = $_.Exception.Message
        return $false
    }
}

function Split-LctDrvMapEntry {
    param([string]$Line)
    $i = $Line.IndexOf("`t")
    if ($i -lt 0) { return [pscustomobject]@{ name = $Line; type = '' } }
    return [pscustomobject]@{ name = $Line.Substring(0, $i); type = $Line.Substring($i + 1) }
}

function Get-LctDrvMapBaseName {
    # \Device\RTCore64 -> RTCore64；\Driver\KSecDD -> KSecDD；\GLOBAL??\C: -> C:
    param([AllowEmptyString()][string]$Name = '')
    $n = [string]$Name
    if ($n.StartsWith('\??\', [StringComparison]::OrdinalIgnoreCase)) { $n = $n.Substring(4) }
    foreach ($p in @('\Device\', '\Driver\', '\GLOBAL??\', '\BaseNamedObjects\')) {
        if ($n.StartsWith($p, [StringComparison]::OrdinalIgnoreCase)) { return $n.Substring($p.Length) }
    }
    if ($n.StartsWith('\', [StringComparison]::Ordinal)) { return $n.TrimStart('\') }
    return $n
}

function Get-LctDrvMapAlnumKey {
    # 归一化键：去掉所有非字母数字、转小写（用于「命名略有差异」的兜底匹配）
    param([AllowEmptyString()][string]$Text = '')
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in ([string]$Text).ToCharArray()) {
        if ([char]::IsLetterOrDigit($ch)) { $null = $sb.Append([char]::ToLowerInvariant($ch)) }
    }
    return $sb.ToString()
}

function Get-LctDriverObjectMap {
    <#
    .SYNOPSIS
        枚举设备对象 / 驱动对象 / 全局符号链接，给出「设备 ↔ 驱动 ↔ 服务名」映射（只读）。
    .PARAMETER Service
        只看与该服务/驱动名相关的设备（按驱动对象名或注册表服务名匹配）。
    .PARAMETER MaxLinks
        最多解析多少个 \GLOBAL?? 符号链接（默认 3000；超出会如实标注截断）。
    .PARAMETER IncludeUnresolved
        结果里是否包含无法映射的设备对象（默认包含，方便看边界；想只看成功的加 -IncludeUnresolved:$false）。
    #>
    param(
        [AllowEmptyString()][string]$Service = '',
        [int]$MaxLinks = 3000,
        [bool]$IncludeUnresolved = $true
    )
    $verb = 'driver.map'
    $notes = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    if (-not (Ensure-LctDrvMapNative)) {
        return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @('原生互操作不可用（Add-Type 失败）：' + $script:LctDrvMapNativeError) -Data ([pscustomobject]@{ items = @(); count = 0 })
    }
    if ($MaxLinks -lt 1) { $MaxLinks = 1 }
    if ($MaxLinks -gt 20000) { $MaxLinks = 20000 }

    # ---- 1) 枚举三个目录 ----
    $devErr = ''
    $devLines = @([LctDrvMapNative]::EnumDirectory('\Device', [ref]$devErr))
    $drvErr = ''
    $drvLines = @([LctDrvMapNative]::EnumDirectory('\Driver', [ref]$drvErr))
    $lnkErr = ''
    $lnkLines = @([LctDrvMapNative]::EnumDirectory('\GLOBAL??', [ref]$lnkErr))
    if ($devErr -ne '') { $null = $warnings.Add('枚举 \Device 有问题：' + $devErr) }
    if ($drvErr -ne '') { $null = $warnings.Add('枚举 \Driver 有问题：' + $drvErr) }
    if ($lnkErr -ne '') { $null = $warnings.Add('枚举 \GLOBAL?? 有问题：' + $lnkErr) }

    $devices = New-Object System.Collections.ArrayList
    $dirQueue = New-Object System.Collections.ArrayList
    foreach ($l in $devLines) {
        $e = Split-LctDrvMapEntry $l
        if ($e.type -eq 'Directory') { $null = $dirQueue.Add($e.name); continue }
        $full = '\Device\' + $e.name
        $null = $devices.Add([pscustomobject]@{ name = $full; type = $e.type; base = (Get-LctDrvMapBaseName $full) })
    }
    # 递归一层：\Device\Harddisk0 这类目录下还有真正的设备对象（\Device\Harddisk0\DR0）
    $subDirs = 0
    foreach ($d in @($dirQueue)) {
        if ($subDirs -ge 400) { break }
        $subDirs++
        $subErr = ''
        foreach ($sl in @([LctDrvMapNative]::EnumDirectory(('\Device\' + $d), [ref]$subErr))) {
            $se = Split-LctDrvMapEntry $sl
            if ($se.type -eq 'Directory') { continue }
            $full = '\Device\' + $d + '\' + $se.name
            $null = $devices.Add([pscustomobject]@{ name = $full; type = $se.type; base = (Get-LctDrvMapBaseName $full) })
        }
    }
    $driverObjects = New-Object System.Collections.ArrayList
    foreach ($l in $drvLines) {
        $e = Split-LctDrvMapEntry $l
        if ($e.type -eq 'Directory') { continue }
        $null = $driverObjects.Add([pscustomobject]@{ name = ('\Driver\' + $e.name); type = $e.type; base = (Get-LctDrvMapBaseName $e.name) })
    }

    # ---- 2) 解析 \GLOBAL?? 链接（受 MaxLinks 限制） ----
    $linkEntries = @($lnkLines | ForEach-Object { Split-LctDrvMapEntry $_ } | Where-Object { $_.type -eq 'SymbolicLink' })
    $linkTotal = @($linkEntries).Count
    $linkTruncated = $false
    if ($linkTotal -gt $MaxLinks) { $linkEntries = @($linkEntries | Select-Object -First $MaxLinks); $linkTruncated = $true }
    $linksByDevice = @{}
    $linkResolved = 0
    $linkFailed = 0
    foreach ($le in @($linkEntries)) {
        $full = '\GLOBAL??\' + $le.name
        $err = ''
        $target = [string]([LctDrvMapNative]::QuerySymlink($full, [ref]$err))
        if ($target -eq '') { $linkFailed++; continue }
        $linkResolved++
        $tBase = Get-LctDrvMapBaseName $target
        $key = $tBase.ToLowerInvariant()
        if (-not $linksByDevice.ContainsKey($key)) { $linksByDevice[$key] = New-Object System.Collections.ArrayList }
        $null = $linksByDevice[$key].Add([pscustomobject][ordered]@{ link = ('\GLOBAL??\' + $le.name); target = $target })
    }
    if ($linkTruncated) { $null = $warnings.Add('符号链接共 ' + $linkTotal + ' 个，只解析了前 ' + $MaxLinks + ' 个（-MaxLinks 可调大）；截断意味着可能有链接未参与映射') }

    # ---- 2b) PnP 权威旁证：Win32_PnPEntity 的 Service 由 PnP 管理器维护，
    #          是「设备实例 → 驱动服务」的权威映射（与对象管理器那边的命名无关）。
    $pnpByService = @{}
    $pnpAll = @()
    $pnpErr = ''
    try {
        $pnpAll = @(Get-CimInstance Win32_PnPEntity -Property DeviceID, Name, Service, Status -ErrorAction Stop)
        foreach ($p in $pnpAll) {
            $s = [string]$p.Service
            if ($s -eq '') { continue }
            $k = $s.ToLowerInvariant()
            if (-not $pnpByService.ContainsKey($k)) { $pnpByService[$k] = New-Object System.Collections.ArrayList }
            $null = $pnpByService[$k].Add([pscustomobject][ordered]@{ deviceId = [string]$p.DeviceID; name = [string]$p.Name; service = $s; status = [string]$p.Status })
        }
    } catch { $pnpErr = $_.Exception.Message }
    if ($pnpErr -ne '') { $null = $warnings.Add('读取 Win32_PnPEntity 失败（PnP 旁证不可用）：' + $pnpErr) }

    # ---- 3) 建索引 ----
    $drvByExact = @{}
    $drvByAlnum = @{}
    foreach ($d in @($driverObjects)) {
        $k = ([string]$d.base).ToLowerInvariant()
        if (-not $drvByExact.ContainsKey($k)) { $drvByExact[$k] = $d }
        $a = Get-LctDrvMapAlnumKey $d.base
        if ($a -ne '' -and -not $drvByAlnum.ContainsKey($a)) { $drvByAlnum[$a] = $d }
    }

    # ---- 4) 映射 ----
    $items = New-Object System.Collections.ArrayList
    $mapped = 0
    $unresolved = 0
    $byConfidence = [ordered]@{ exact = 0; normalized = 0; unresolved = 0 }
    foreach ($dev in @($devices)) {
        $baseKey = ([string]$dev.base).ToLowerInvariant()
        $hit = $null
        $confidence = 'unresolved'
        $evidence = ''
        if ($drvByExact.ContainsKey($baseKey)) {
            $hit = $drvByExact[$baseKey]
            $confidence = 'exact'
            $evidence = '设备对象名与驱动对象名一致（忽略大小写）'
        } else {
            $a = Get-LctDrvMapAlnumKey $dev.base
            if ($a -ne '' -and $drvByAlnum.ContainsKey($a)) {
                $hit = $drvByAlnum[$a]
                $confidence = 'normalized'
                $evidence = '归一化后（去除非字母数字、转小写）与驱动对象名一致'
            }
        }
        $links = @()
        if ($linksByDevice.ContainsKey($baseKey)) { $links = @($linksByDevice[$baseKey]) }
        # 链接名也可能与服务名一致（例如 \GLOBAL??\RTCore64 -> \Device\RTCore64）
        if ($null -eq $hit -and @($links).Count -gt 0) {
            foreach ($lk in @($links)) {
                $lkBase = Get-LctDrvMapBaseName $lk.link
                $lkKey = ([string]$lkBase).ToLowerInvariant()
                if ($drvByExact.ContainsKey($lkKey)) {
                    $hit = $drvByExact[$lkKey]
                    $confidence = 'via-link-name'
                    $evidence = '通过符号链接名 ' + $lk.link + ' 与驱动对象名一致推导（非权威，仅命名层面）'
                    break
                }
            }
        }
        $serviceName = ''
        $serviceVerified = $false
        if ($null -ne $hit) {
            $serviceName = [string]$hit.base
            $svcKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\' + $serviceName
            if (Test-Path -LiteralPath $svcKey) { $serviceVerified = $true }
            $mapped++
            $byConfidence[$confidence] = [int]$byConfidence[$confidence] + 1
        } else {
            $unresolved++
            $byConfidence.unresolved = [int]$byConfidence.unresolved + 1
        }
        if ($Service -ne '') {
            $svcKeyLower = ([string]$Service).ToLowerInvariant()
            $match = ($serviceName -ne '' -and $serviceName.ToLowerInvariant() -eq $svcKeyLower) -or
                     ($null -ne $hit -and ([string]$hit.base).ToLowerInvariant() -eq $svcKeyLower)
            if (-not $match) { continue }
        }
        if ($null -eq $hit -and -not $IncludeUnresolved) { continue }
        $null = $items.Add([pscustomobject][ordered]@{
            device         = [string]$dev.name
            deviceType     = [string]$dev.type
            links          = @($links)
            driverObject   = $(if ($null -ne $hit) { [string]$hit.name } else { '' })
            driverName     = $(if ($null -ne $hit) { [string]$hit.base } else { '' })
            serviceName    = $serviceName
            serviceVerified = $serviceVerified
            confidence     = $confidence
            evidence       = $evidence
            pnpDevices     = $(if ($serviceName -ne '' -and $pnpByService.ContainsKey($serviceName.ToLowerInvariant())) { @($pnpByService[$serviceName.ToLowerInvariant()]) } else { @() })
        })
    }

    $null = $notes.Add('设备对象名 ↔ 驱动对象名只在「命名一致」时可映射；命名不一致的设备（如驱动自造的 \Device\HarddiskVolume3）一律标 unresolved，不猜。')
    $null = $notes.Add('serviceName 由驱动对象名推出（\Driver\X ⇒ 服务 X）；只有注册表存在同名服务键才标 serviceVerified=true。')
    $null = $notes.Add('\Device 下只递归一层子目录（例如 \Device\Harddisk0\DR0）；更深的层级不展开，避免枚举失控。链接名（\GLOBAL??\*）可能与设备名或服务名相同，这类只在 via-link-name 置信度下使用，不当作权威。')
    $null = $notes.Add('用户态没有「设备对象 → 驱动对象」的权威 API（在 DEVICE_OBJECT->DriverObject，属内核内存）；需要 100% 权威映射只能用内核读原语（driver.ctl.* + 已加载驱动）。')
    $null = $notes.Add('items 是基于对象管理器名字的映射（可能 unresolved）；pnpDevices 来自 Win32_PnPEntity.Service，是 PnP 管理器维护的权威「设备实例 → 服务」映射，两者互补：-Service <name> 时即使 items 为空，pnpDevices 仍会给出该服务下的设备实例。')

    return New-LctResult -Verb $verb -Warnings @($warnings) -Data ([pscustomobject][ordered]@{
        items      = @($items)
        count      = @($items).Count
        service    = $Service
        stats      = [pscustomobject][ordered]@{
            deviceObjects  = @($devices).Count
            driverObjects  = @($driverObjects).Count
            linksTotal     = $linkTotal
            linksResolved  = $linkResolved
            linksFailed    = $linkFailed
            linksTruncated = $linkTruncated
            mapped         = $mapped
            unresolved     = $unresolved
            byConfidence   = $byConfidence
        }
        pnpDevices = $(if ($Service -ne '') { $sk = ([string]$Service).ToLowerInvariant(); if ($pnpByService.ContainsKey($sk)) { @($pnpByService[$sk]) } else { @() } } else { @() })
        notes      = @($notes)
    })
}

Export-ModuleMember -Function Get-LctDriverObjectMap
# ==================== END core\DriverMap.psm1 ====================

# ==================== core\DriverProbe.psm1 ====================
# =====================================================================
# LocalConfigTool - DriverProbe.psm1
#
# 职责：**IOCTL 变异生成 + 单驱动探测编排**（阶段 2：动态验证的第一层）。
#
# 为什么需要它：
#   静态分析（profile.draft）只是"猜这个常量可能是 IOCTL"。真正的判定是：
#   把命令发过去，看它执行不执行、崩不崩、越不越界。
#   而"发什么"不能靠人手写——要从 profile 的 in 字段布局自动生成变异包。
#
# 变异层次（按危险度递增，探测时逐级升级）：
#   L1 baseline   合法输入（证明功能存在；失败说明 profile 参数不对）
#   L2 boundary   边界值（size=0 / 1 / expected±1 / 0xFFFFFFFF）→ 测边界检查缺失
#   L3 address    无效地址（0 / -1 / 低地址 / 用户态地址）→ 测参数校验缺失
#   L4 cross-page 跨页边界 → 测 ProbeForRead/Write 缺失
#
# 明确不做的事：
#   * 本模块**默认只生成 + 预览**，不发 IOCTL（`-Apply` 才真发）
#   * 不判断"这是不是漏洞"——它只如实记录"发了什么、系统回什么、有没有崩"
#   * 崩溃/超时是**结论**，不是失败（见 verdict）
#
# 导出（2 个）：
#   New-LctCtlPayloadVariants -Profile -Action
#   Invoke-LctCtlProbe         -Profile -Action -Apply -MaxVariants
# =====================================================================

$script:LctProbeSelf = $MyInvocation.MyCommand.Path
$script:LctProbeRoot = Split-Path -Parent (Split-Path -Parent $script:LctProbeSelf)
$script:LctProbeCore = Join-Path $script:LctProbeRoot 'core'

# 依赖：本模块要调 DriverProfiles / Logging 的函数。
# 不要 -Force 重载（会重置模块状态，破坏 Engine 会话）；能解析到就复用。
$script:LctProbeDeps = New-Object System.Collections.ArrayList
$probeMap = @{ 'Logging' = 'New-LctResult'; 'DriverProfiles' = 'Invoke-LctDriverCtl' }
foreach ($dep in @('Logging', 'DriverProfiles')) {
    $probeName = $probeMap[$dep]
    if ($null -ne (Get-Command -Name $probeName -ErrorAction SilentlyContinue)) {
        $null = $script:LctProbeDeps.Add($dep + ':reuse')
        continue
    }
    $depPath = Join-Path $script:LctProbeCore ($dep + '.psm1')
    if (-not (Test-Path -LiteralPath $depPath)) { $null = $script:LctProbeDeps.Add($dep + ':missing'); continue }
    try {
        Import-Module $depPath -ErrorAction Stop
        $null = $script:LctProbeDeps.Add($dep + ':imported')
    } catch {
        $null = $script:LctProbeDeps.Add($dep + ':FAIL ' + $_.Exception.Message)
    }
}
function Get-LctProbeDeps { return @($script:LctProbeDeps) }

function Get-LctProbeProp {
    # 注意：OrderedDictionary / Hashtable 的键**不在** PSObject.Properties 里
    #   （对它取 PSObject.Properties.Name 拿到的是 Count/Keys/Values 这些字典属性）
    #   所以必须先按 IDictionary 处理，否则 profile（OrderedDictionary）的字段全取不到。
    param($Bag, [string]$Name, $Default = $null)
    if ($null -eq $Bag) { return $Default }
    try {
        if ($Bag -is [System.Collections.IDictionary]) {
            if ($Bag.Contains($Name)) { return $Bag[$Name] }
            return $Default
        }
        $p = $Bag.PSObject.Properties[$Name]
        if ($null -ne $p) { return $p.Value }
    } catch { }
    return $Default
}

function Get-LctProbeFieldType {
    # 把 profile 的字段类型归一化：返回 u32/u64/bytes 三类 + 位宽
    param([string]$Type = '', [int]$Len = 0)
    $t = ([string]$Type).Trim().ToLowerInvariant()
    $bits = 0
    switch -regex ($t) {
        '^(u32|uint32|dword)$' { return @{ kind = 'u32'; bits = 32; len = 4 } }
        '^(u64|uint64|qword|u64ptr)$' { return @{ kind = 'u64'; bits = 64; len = 8 } }
        '^(u16|uint16|word)$' { return @{ kind = 'u16'; bits = 16; len = 2 } }
        '^(u8|uint8|byte)$' { return @{ kind = 'u8'; bits = 8; len = 1 } }
        '^(bytes|hex|blob)$' { $l = $(if ($Len -gt 0) { $Len } else { 8 }); return @{ kind = 'bytes'; bits = ($l * 8); len = $l } }
    }
    if ($Len -gt 0) { return @{ kind = 'bytes'; bits = ($Len * 8); len = $Len } }
    return @{ kind = 'unknown'; bits = 0; len = 0 }
}

function Format-LctProbeValue {
    # 按字段类型把整数格式化成 payload 能接受的字面量
    param([string]$Kind, [string]$Value)
    if ($Kind -eq 'u64') { return $Value }
    if ($Kind -eq 'u32') { return $Value }
    if ($Kind -eq 'u16') { return $Value }
    if ($Kind -eq 'u8') { return $Value }
    return $Value
}

function New-LctCtlPayloadVariants {
    <#
    .SYNOPSIS ctl.variants：从 profile 的 in 字段布局自动生成变异 payload 列表（**不发 IOCTL**）。
    .DESCRIPTION
      产出四种层次的变异：baseline / boundary / address / cross-page。
      每条带 mutation（变异类型）、payload（简写字符串）、why（为什么这么变）、risk（low/medium/high）。
      默认只生成，调用方拿去做预览或交给 ctl.probe 逐条发。
    #>
    param(
        [Parameter(Mandatory)][string]$Profile,
        [Parameter(Mandatory)][string]$Action,
        [int]$MaxVariants = 40
    )
    $verb = 'driver.ctl.variants'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList

    $show = $null
    try { $show = Get-LctDriverProfileShow -Id $Profile } catch { $show = $null }
    if ($null -eq $show) { return New-LctResult -Verb $verb -Errors @('读不到 profile: ' + $Profile) }

    # 兼容两种返回风格：
    #   Get-LctDriverProfileShow 返回**裸 data**（id/source/profile/schemaOk…）
    #   若将来改成 Result 包装，则有 .data
    $shell = $show
    if (($null -ne $show.PSObject.Properties['data']) -and ($null -ne $show.data)) { $shell = $show.data }
    if ($null -ne $shell.PSObject.Properties['ok'] -and $shell.ok -eq $false) {
        return New-LctResult -Verb $verb -Errors @((@($shell.errors) -join ';'))
    }
    # 真正的 profile 在 shell.profile；没有则 shell 本身就是
    $prof = $shell
    $innerProf = Get-LctProbeProp $shell 'profile' $null
    if ($null -ne $innerProf) { $prof = $innerProf }
    $actions = Get-LctProbeProp $prof 'actions' $null
    if ($null -eq $actions) {
        return New-LctResult -Verb $verb -Errors @('profile 里没有 actions（id 可能不对，或 profile 未审定）: ' + $Profile)
    }
    $act = $null
    if ($null -ne $actions) {
        $a = Get-LctProbeProp $actions $Action $null
        if ($null -ne $a) { $act = $a }
    }
    if ($null -eq $act) {
        return New-LctResult -Verb $verb -Errors @('profile 里没有 action: ' + $Action)
    }

    $inFields = @(Get-LctProbeProp $act 'in' @())
    $presets = Get-LctProbeProp $act 'presets' $null
    $presetBag = @{}
    if ($null -ne $presets) {
        try {
            # presets 也是 OrderedDictionary —— 必须按 IDictionary 遍历，否则键全丢
            if ($presets -is [System.Collections.IDictionary]) {
                foreach ($k in @($presets.Keys)) { $presetBag[[string]$k] = $presets[$k] }
            } else {
                foreach ($p in @($presets.PSObject.Properties)) { $presetBag[[string]$p.Name] = $p.Value }
            }
        } catch { }
    }

    # 基线值：优先 presets，其次按类型给安全默认
    $baseVals = @{}
    foreach ($kv in $presetBag.GetEnumerator()) { $baseVals[[string]$kv.Key] = [string]$kv.Value }
    $addrField = ''
    $sizeField = ''
    foreach ($f in $inFields) {
        $nm = [string](Get-LctProbeProp $f 'name' '')
        if ($nm -eq '') { continue }
        $ty = Get-LctProbeFieldType -Type ([string](Get-LctProbeProp $f 'type' '')) -Len ([int](Get-LctProbeProp $f 'len' 0))
        if ($ty.kind -eq 'bytes') { continue }
        if (-not $baseVals.ContainsKey($nm)) {
            if ($nm -match '(?i)addr|address|base') { $baseVals[$nm] = '@ntoskrnl'; $addrField = $nm }
            elseif ($nm -match '(?i)size|length|len|count|bytes') { $baseVals[$nm] = '4'; $sizeField = $nm }
            else { $baseVals[$nm] = '0' }
        } else {
            if ($nm -match '(?i)addr|address|base') { $addrField = $nm }
            if ($nm -match '(?i)size|length|len|count|bytes') { $sizeField = $nm }
        }
    }
    # 无语义字段名（如探测产物 field_8）时不硬拒 —— 改用「无语义通用变异」。
    # 语义名只影响变异精准度，不影响可行性；对每个数值字段挨个试边界值，覆盖面其实更广。
    $genericMode = $false
    if ($addrField -eq '' -and $sizeField -eq '') {
        $genericMode = $true
        $null = $warnings.Add('profile 字段没有语义名（如 field_8）—— 改用「无语义通用变异」：对每个数值字段挨个试 0 / 1 / 最大值。')
    }

    $variants = New-Object System.Collections.ArrayList
    $addVariant = {
        param([string]$Mutation, [hashtable]$Vals, [string]$Why, [string]$Risk)
        $parts = @()
        foreach ($k in @($Vals.Keys | Sort-Object)) { $parts += ([string]$k + '=' + [string]$Vals[$k]) }
        $payload = ($parts -join ',')
        $null = $variants.Add([pscustomobject][ordered]@{
                mutation = $Mutation
                payload = $payload
                why = $Why
                risk = $Risk
                values = [pscustomobject]$Vals
            })
    }

    # ---- L1 基线（合法输入） ----
    & $addVariant 'baseline' $baseVals '合法基线：证明功能存在、profile 参数可用' 'low'

    # ---- L2 边界（长度字段） ----
    if ($sizeField -ne '') {
        $expected = 4
        try { $expected = [int]$baseVals[$sizeField] } catch { $expected = 4 }
        foreach ($spec in @(
                @{ v = 0; m = 'size-zero'; w = '零长度：很多驱动不检查 0 长度就直接 memcpy'; r = 'medium' }
                @{ v = 1; m = 'size-one'; w = '最小长度：读 1 字节，检查是否只读了 1 字节'; r = 'medium' }
                @{ v = ($expected + 1); m = 'size-over'; w = '超出预期 1 字节：经典 off-by-one'; r = 'high' }
                @{ v = 4294967295; m = 'size-max'; w = '0xFFFFFFFF：整数溢出/无上限检查'; r = 'high' }
            )) {
            $vals = @{}
            foreach ($kv in $baseVals.GetEnumerator()) { $vals[[string]$kv.Key] = [string]$kv.Value }
            $vals[$sizeField] = [string]$spec.v
            & $addVariant $spec.m $vals $spec.w $spec.r
        }
    }

    # ---- L3 地址（地址字段） ----
    if ($addrField -ne '') {
        foreach ($spec in @(
                @{ v = '0x0'; m = 'addr-null'; w = '空指针：没做空检查就直接访问'; r = 'medium' }
                @{ v = '0x1'; m = 'addr-low'; w = '低地址（用户态/未映射）：测 ProbeForRead 是否存在'; r = 'medium' }
                @{ v = '0xFFFFFFFFFFFFFFFF'; m = 'addr-max'; w = '全 F：无效内核地址，测地址校验'; r = 'high' }
                @{ v = '0x7FFFFFFF0000'; m = 'addr-user'; w = '典型用户态地址：测是否限制调用者地址空间'; r = 'high' }
            )) {
            $vals = @{}
            foreach ($kv in $baseVals.GetEnumerator()) { $vals[[string]$kv.Key] = [string]$kv.Value }
            $vals[$addrField] = [string]$spec.v
            & $addVariant $spec.m $vals $spec.w $spec.r
        }
    }

    # ---- L4 跨页（地址 + 长度组合） ----
    if ($addrField -ne '' -and $sizeField -ne '') {
        $vals = @{}
        foreach ($kv in $baseVals.GetEnumerator()) { $vals[[string]$kv.Key] = [string]$kv.Value }
        $vals[$addrField] = '@ntoskrnl'
        $vals[$sizeField] = '4294967295'
        & $addVariant 'cross-page-maxsize' $vals '内核基址 + 0xFFFFFFFF 长度：必然跨页，测边界检查' 'high'

        $vals2 = @{}
        foreach ($kv in $baseVals.GetEnumerator()) { $vals2[[string]$kv.Key] = [string]$kv.Value }
        $vals2[$addrField] = '0xFFFFFFFFFFFFFFFF'
        $vals2[$sizeField] = '0'
        & $addVariant 'addr-max-size-zero' $vals2 '全 F 地址 + 0 长度：测最短路径是否仍然访问指针' 'high'
    }

    # ---- L0 通用变异（无语义字段时的降级路径）----
    if ($genericMode) {
        $numFields = New-Object System.Collections.ArrayList
        foreach ($f in $inFields) {
            $nm = [string](Get-LctProbeProp $f 'name' '')
            if ($nm -eq '') { continue }
            $ty = Get-LctProbeFieldType -Type ([string](Get-LctProbeProp $f 'type' '')) -Len ([int](Get-LctProbeProp $f 'len' 0))
            if ($ty.kind -eq 'bytes') { continue }   # padding 不变异
            $null = $numFields.Add([pscustomobject]@{ name = $nm; kind = $ty.kind })
        }
        if (@($numFields).Count -eq 0) {
            return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @('profile 里没有任何数值字段（全是 bytes padding），无法生成变异') -Data ([pscustomobject][ordered]@{ profile = $Profile; action = $Action; variants = @() })
        }
        foreach ($nf in @($numFields)) {
            $maxVal = if ($nf.kind -eq 'u64') { '0xFFFFFFFFFFFFFFFF' } else { '0xFFFFFFFF' }
            foreach ($spec in @(
                    @{ v = '0'; m = 'zero'; w = '该字段置 0（测 NULL/空值路径）'; r = 'medium' }
                    @{ v = '1'; m = 'one'; w = '该字段置 1（最小非零值）'; r = 'medium' }
                    @{ v = $maxVal; m = 'max'; w = '该字段置最大值（测无边界检查/整数溢出）'; r = 'high' }
                )) {
                $vals = @{}
                foreach ($kv in $baseVals.GetEnumerator()) { $vals[[string]$kv.Key] = [string]$kv.Value }
                $vals[$nf.name] = [string]$spec.v
                & $addVariant ($nf.name + '-' + $spec.m) $vals ($spec.w + ' [字段=' + $nf.name + '/' + $nf.kind + ']') $spec.r
            }
        }
    }

    $list = @($variants)
    if (@($list).Count -gt $MaxVariants) {
        $list = @($list | Select-Object -First $MaxVariants)
        $null = $warnings.Add('变异数超过 MaxVariants=' + $MaxVariants + '，已截断')
    }
    $data = [pscustomobject][ordered]@{
        profile     = $Profile
        action      = $Action
        ioctl       = [string](Get-LctProbeProp $act 'ioctl' '')
        inFields    = @($inFields | ForEach-Object { [pscustomobject][ordered]@{ name = [string](Get-LctProbeProp $_ 'name' ''); type = [string](Get-LctProbeProp $_ 'type' '') } })
        basePayload = (& { $p = @(); foreach ($k in @($baseVals.Keys | Sort-Object)) { $p += ([string]$k + '=' + [string]$baseVals[$k]) }; $p -join ',' })
        count       = @($list).Count
        variants    = $list
        note        = '本命令只生成变异，不发 IOCTL。要真发用 ctl.probe（默认也只预览，-Apply 才发送）。畸形包可能蓝屏——先确保有快照。'
    }
    return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
}

function Invoke-LctCtlProbe {
    <#
    .SYNOPSIS ctl.probe：对单个驱动按变异层次逐条发 IOCTL，如实记录每次结果（默认只预览）。
    .DESCRIPTION
      逐级升级：baseline → boundary → address → cross-page。
      每条的 verdict 由系统返回判定：
        ok-data        返回了数据（**任意读/写确认**）
        error-invalid  ERROR_INVALID_FUNCTION（不认这个码）
        error-param    ERROR_INVALID_PARAMETER（认了但参数不对）
        timeout        超时（可能死锁/无界循环）
        crash          宿主进程消失/无响应（BSOD 或致命崩溃）
    .NOTES
      真发需要 -Apply。发之前请确认：有快照、这是自有设备、知道畸形包会蓝屏。
    #>
    param(
        [Parameter(Mandatory)][string]$Profile,
        [Parameter(Mandatory)][string]$Action,
        [int]$MaxVariants = 40,
        [switch]$Apply,
        [string]$Levels = 'baseline,boundary,address,cross-page'
    )
    $verb = 'driver.ctl.probe'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $sw = [Diagnostics.Stopwatch]::StartNew()

    $var = New-LctCtlPayloadVariants -Profile $Profile -Action $Action -MaxVariants $MaxVariants
    if ($null -eq $var -or -not $var.ok) {
        $e = '生成变异失败'
        if ($null -ne $var) { $e = (@($var.errors) -join ';') }
        return New-LctResult -Verb $verb -Errors @($e)
    }
    $want = @(([string]$Levels) -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })

    $results = New-Object System.Collections.ArrayList
    $sent = 0
    $skipped = 0
    foreach ($v in @($var.data.variants)) {
        $mut = [string]$v.mutation
        $lvl = 'baseline'
        if ($mut -like 'size-*') { $lvl = 'boundary' }
        elseif ($mut -like 'addr-*') { $lvl = 'address' }
        elseif ($mut -like 'cross-page-*' -or $mut -like 'addr-max-size-zero') { $lvl = 'cross-page' }
        if ($want -notcontains $lvl) { $skipped++; continue }

        $one = [ordered]@{
            mutation = $mut; level = $lvl; payload = [string]$v.payload; why = [string]$v.why
            risk = [string]$v.risk; sent = $false; verdict = ''; detail = ''; bytesReturned = 0; win32Error = 0; ms = 0
        }
        if (-not $Apply) {
            $one.verdict = 'preview'
            $null = $results.Add([pscustomobject]$one)
            continue
        }

        $vsw = [Diagnostics.Stopwatch]::StartNew()
        $r = $null
        try {
            # 盲扫类动作要 -IUnderstand；这里如实透传，让 ctl.send 自己判断
            $r = Invoke-LctDriverCtl -Profile $Profile -Action $Action -Payload ([string]$v.payload) -Apply
        } catch {
            $one.verdict = 'crash'
            $one.detail = '调用异常（可能崩溃）：' + $_.Exception.Message
        }
        $vsw.Stop()
        $one.ms = [int]$vsw.ElapsedMilliseconds
        $sent++

        if ($null -ne $r) {
            $one.sent = $true
            $d = $r.data
            if ($null -ne $d) {
                try { $one.bytesReturned = [int](Get-LctProbeProp $d 'bytesReturned' 0) } catch { }
                try { $one.win32Error = [int](Get-LctProbeProp $d 'win32Error' 0) } catch { }
                $cls = [string](Get-LctProbeProp $d 'classification' '')
                if ($r.ok -and $one.bytesReturned -gt 0) { $one.verdict = 'ok-data'; $one.detail = '返回 ' + $one.bytesReturned + ' 字节（功能执行成功）' }
                elseif ($cls -ne '') { $one.verdict = $cls }
                elseif (-not $r.ok) { $one.verdict = 'error-invalid'; $one.detail = (@($r.errors) -join ';') }
                else { $one.verdict = 'no-data'; $one.detail = '调用成功但没返回数据' }
            } else {
                $one.verdict = $(if ($r.ok) { 'no-data' } else { 'error-invalid' })
                $one.detail = (@($r.errors) -join ';')
            }
        } elseif ($one.verdict -eq '') {
            $one.verdict = 'unknown'
            $one.detail = '没有拿到结果'
        }
        $null = $results.Add([pscustomobject]$one)
    }
    $sw.Stop()

    $data = [pscustomobject][ordered]@{
        profile   = $Profile
        action    = $Action
        applied   = [bool]$Apply
        levels    = @($want)
        total     = @($results).Count
        sent      = $sent
        skipped   = $skipped
        ms        = $sw.ElapsedMilliseconds
        results   = @($results)
        note      = $(if ($Apply) {
                '逐条如实记录系统返回。ok-data = 功能执行成功（任意读写确认）；crash = 崩溃/无响应（校验缺失的强证据）；error-param = 认了但参数不对；error-invalid = 不认这个码。'
            } else {
                '当前是预览（未发 IOCTL）。加 -Apply 才真发；畸形包可能蓝屏，先确认有快照。'
            })
    }
    return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data
}

Export-ModuleMember -Function New-LctCtlPayloadVariants, Invoke-LctCtlProbe, Get-LctProbeDeps
# ==================== END core\DriverProbe.psm1 ====================

# ==================== core\DriverAudit.psm1 ====================
# =====================================================================
# LocalConfigTool - DriverAudit.psm1
#
# 职责：**驱动的静态批量鉴定**（L1，零加载、零 IOCTL、零蓝屏风险）。
#
# 为什么需要它：
#   单点能力（driver.info / driver.profile.draft）只能一次看一个驱动。
#   真实场景是「我手上有一批 .sys，想知道哪些值得深挖」——几百个文件人工点太慢。
#   本模块把静态分析批量化，产出分级报告，把"值得动态验证的"从几百个筛到几个。
#
# 分级（**静态分析的极限**，不等于"有漏洞"）：
#   L0 invalid          不是可解析的 PE，或文件不存在
#   L1 no-signal        有效 PE，但没有设备名候选、也没有 IOCTL 候选
#   L2 device-only      有设备名候选，但无 IOCTL 候选
#   L3 ioctl-candidate  有 IOCTL 候选（**启发式**，来自 CMP reg,imm32 筛选，可能误报）
#
# 明确不做的事（诚实边界）：
#   * 不加载驱动、不发 IOCTL、不碰注册表 —— 所以它**不能**证明"能利用"
#   * L3 只是"候选"，真正确认必须走 driver.use + driver.ctl.send（L2/L3 动态验证）
#   * 不做反编译；draft 是启发式，不是分析器
#
# 导出（1 个）：
#   Invoke-LctDriverBatchScan -Dir -Pattern -MaxFiles -Recurse -SkipDraft
#
# 契约：docs\CONTRACT.md §3 Result / §7 铁律；模块间调用必须 -Global 导入
# =====================================================================

$script:LctAuditSelf = $MyInvocation.MyCommand.Path
$script:LctAuditRoot = Split-Path -Parent (Split-Path -Parent $script:LctAuditSelf)
$script:LctAuditCore = Join-Path $script:LctAuditRoot 'core'

# 关键：本模块要调用其它模块的函数，必须在**本模块作用域**导入它们。
# 依赖 Engine 的 -Global 导入是不够的 —— 模块有自己的 SessionState，
# 调用 -Global 导入的函数时命令解析会失败（实测：Get-LctDriverFileInfo 返回 $null、
# New-LctDriverProfileDraft 抛 CommandNotFound，表现为"文件不存在"/"不是可解析的 PE"）。
# 关键：本模块要调用其它模块的函数。**不要 -Force 重载**——那会把 Drivers/DriverProfiles/Logging
# 的模块状态整体重置，进而破坏 Engine 已建立的会话（实测导致 DriverOpsTest/CtlSimplifyTest 崩）。
# 正确做法：已能解析到就复用；解析不到才导入（且不带 -Force）。
$script:LctAuditDeps = New-Object System.Collections.ArrayList
$probeMap = @{ 'Logging' = 'New-LctResult'; 'Drivers' = 'Get-LctDriverFileInfo'; 'DriverProfiles' = 'New-LctDriverProfileDraft' }
foreach ($dep in @('Logging', 'Drivers', 'DriverProfiles')) {
    $probeName = $probeMap[$dep]
    if ($null -ne (Get-Command -Name $probeName -ErrorAction SilentlyContinue)) {
        $null = $script:LctAuditDeps.Add($dep + ':reuse')
        continue
    }
    $depPath = Join-Path $script:LctAuditCore ($dep + '.psm1')
    if (-not (Test-Path -LiteralPath $depPath)) { $null = $script:LctAuditDeps.Add($dep + ':missing'); continue }
    try {
        Import-Module $depPath -ErrorAction Stop
        $null = $script:LctAuditDeps.Add($dep + ':imported')
    } catch {
        $null = $script:LctAuditDeps.Add($dep + ':FAIL ' + $_.Exception.Message)
    }
}
function Get-LctAuditDeps { return @($script:LctAuditDeps) }

function Get-LctAuditProp {
    # 安全取属性（对象可能是 PSObject / Hashtable / $null）
    param($Bag, [string]$Name, $Default = $null)
    if ($null -eq $Bag) { return $Default }
    try {
        if ($Bag -is [hashtable]) { if ($Bag.ContainsKey($Name)) { return $Bag[$Name] } return $Default }
        $p = $Bag.PSObject.Properties[$Name]
        if ($null -ne $p) { return $p.Value }
    } catch { }
    return $Default
}

function Get-LctAuditKnownHashes {
    # 读样本库里的已知哈希（用于"这个驱动是不是已知样本"标记）
    $map = @{}
    try {
        $catalog = Join-Path $script:LctAuditRoot 'samples\catalog.json'
        if (Test-Path -LiteralPath $catalog) {
            $obj = Get-Content -LiteralPath $catalog -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($e in @($obj.entries)) {
                $sha = [string](Get-LctAuditProp $e 'sha256')
                if ($sha.Length -ge 32) { $map[$sha.ToUpperInvariant()] = [string](Get-LctAuditProp $e 'id') }
            }
        }
    } catch { }
    return $map
}

function Get-LctAuditItem {
    # 单个驱动的静态鉴定（不加载）
    param([Parameter(Mandatory)][string]$Path, [bool]$DoDraft = $true, [hashtable]$KnownHashes = @{})

    $item = [ordered]@{
        file             = [IO.Path]::GetFileName($Path)
        path             = $Path
        exists           = $false
        lengthBytes      = 0
        sha256           = ''
        signatureStatus  = ''
        signatureClass   = ''
        isMicrosoftSigner = $false
        likelyTestSigned = $false
        deviceCandidates = 0
        ioctlCandidates  = 0
        confidence       = 0.0
        deviceList       = @()
        criticalDevice   = $false
        isSystemDriver   = $false
        knownSample      = ''
        confidenceReason = ''
        likelyIoctl      = 0
        riskScore        = 0.0
        importCount      = 0
        ioctlReliability = 'low'
        importSignal     = ''
        finalRisk        = 0.0
        dynamic          = $null
        dynamicReason    = ''
        triage           = 'benign'
        grade            = 'L0-invalid'
        verdict          = ''
    }

    # 系统自带驱动（路径在 %SystemRoot%\System32\drivers）：不算外来风险，单独标记
    try {
        $sysDir = [IO.Path]::GetFullPath((Join-Path $env:SystemRoot 'System32\drivers'))
        $item.isSystemDriver = [IO.Path]::GetFullPath($Path).StartsWith($sysDir, [StringComparison]::OrdinalIgnoreCase)
    } catch { }

    $info = $null
    try { $info = Get-LctDriverFileInfo -Path $Path } catch { $info = $null }
    # 注意：Get-LctDriverFileInfo 返回的是**裸 info 对象**（不经 Result 包装）；
    # 其它模块函数可能返回 Result（有 .data）。这里兼容两种形态，否则 exists 永远读到 $null。
    $d = $null
    if ($null -ne $info) {
        if (($null -ne $info.PSObject.Properties['data']) -and ($null -ne $info.data)) { $d = $info.data } else { $d = $info }
    }
    if ($null -ne $d) {
        $item.exists = [bool](Get-LctAuditProp $d 'exists' $false)
        $item.lengthBytes = [int](Get-LctAuditProp $d 'lengthBytes' 0)
        $item.sha256 = [string](Get-LctAuditProp $d 'sha256' '')
        $item.signatureStatus = [string](Get-LctAuditProp $d 'signatureStatus' '')
        $item.signatureClass = [string](Get-LctAuditProp $d 'signatureClass' '')
        $item.isMicrosoftSigner = [bool](Get-LctAuditProp $d 'isMicrosoftSigner' $false)
        $item.likelyTestSigned = [bool](Get-LctAuditProp $d 'likelyTestSigned' $false)
    }
    if (-not $item.exists) {
        $item.verdict = '文件不存在'
        return [pscustomobject]$item
    }
    if ($item.sha256 -ne '' -and $KnownHashes.ContainsKey($item.sha256.ToUpperInvariant())) {
        $item.knownSample = [string]$KnownHashes[$item.sha256.ToUpperInvariant()]
    }

    if (-not $DoDraft) {
        $item.grade = 'L1-no-signal'
        $item.verdict = '有效文件（未做 draft 分析）'
        return [pscustomobject]$item
    }

    $draft = $null
    $draftException = ''
    try {
        # 显式取命令对象再调用：模块内 SessionState 对 -Global 导入函数的解析不稳定
        $draftCmd = Get-Command -Name 'New-LctDriverProfileDraft' -ErrorAction SilentlyContinue
        if ($null -eq $draftCmd) { throw 'New-LctDriverProfileDraft 不可用（DriverProfiles.psm1 未加载）' }
        $draft = & $draftCmd -Path $Path
    } catch {
        $draft = $null
        $draftException = $_.Exception.Message
    }
    if ($null -eq $draft -or -not $draft.ok) {
        $err = ''
        if ($null -ne $draft) { $err = (@($draft.errors) -join ';') }
        if ($draftException -ne '') { $err = '调用异常: ' + $draftException }
        $item.grade = 'L0-invalid'
        $item.verdict = '不是可解析的 PE 映像' + $(if ($err -ne '') { '（' + $err + '）' } else { '' })
        return [pscustomobject]$item
    }

    $dd = $draft.data
    $item.deviceCandidates = [int](Get-LctAuditProp $dd 'candidatesFound' 0)
    $item.ioctlCandidates = [int](Get-LctAuditProp $dd 'ioctlCandidateCount' 0)
    $item.confidence = [double](Get-LctAuditProp $dd 'confidence' 0)

    # 设备名危险度：暴露物理内存类设备是 BYOVD 的经典特征（比 IOCTL 数量更能区分）
    # 逐层显式取：data.draft（profile）.locate.candidates。用 PSObject.Properties 避免链式访问静默返回空。
    $devCands = @()
    try {
        $prof = $null
        if ($null -ne $dd) { $prof = $dd.draft }
        if ($null -eq $prof) { } else {
            $loc = $prof.locate
            if ($null -eq $loc) { } else {
                $cc = $loc.candidates
                if ($null -ne $cc) { $devCands = @($cc) }
            }
        }
    } catch { }
    $item.deviceList = @($devCands | ForEach-Object { [string]$_ })
    foreach ($c in $devCands) {
        if ([string]$c -match '(?i)PhysicalMemory|\\Device\\Mem\b|PhyMem|\\Device\\Physical') { $item.criticalDevice = $true; break }
    }

    # 把引擎已经算好的加分明细带出来（本来就有，只是之前没暴露）
    try {
        $innerDraft = $null
        $profObj = $dd.draft
        if ($null -ne $profObj) { $innerDraft = $profObj.draft }
        if ($null -ne $innerDraft) { $item.confidenceReason = [string]$innerDraft.confidenceReason }
    } catch { }

    # likely IOCTL 数量（分层修复后才有区分度）
    try {
        $evObj = $null
        $profObj2 = $dd.draft
        if ($null -ne $profObj2) {
            $in2 = $profObj2.draft
            if ($null -ne $in2) { $evObj = $in2.evidence }
        }
        if ($null -ne $evObj) {
            $allC = @($evObj.ioctlCandidates)
            $item.likelyIoctl = @($allC | Where-Object { [string]$_.tier -eq 'likely' }).Count

            # ---- 导入表组合特征 ----
            # 注意：不是"数危险 API 个数"。实测 tcpip.sys 有 3 个"危险"API（KeStackAttachProcess /
            # MmProbeAndLockPages / ZwOpenProcess）却完全正常；而 rtcore64 只有 1 个（MmMapIoSpace）。
            # 有区分度的是「直接映射物理内存的 API」+「导入表极简」这个组合：
            #   rtcore64 : MmMapIoSpace(非 Ex) + 导入 2 个   ← 漏洞驱动
            #   acpi     : 只有 MmMapIoSpaceEx   + 导入 5 个  ← 正常
            #   ntfs     : 没有映射 API          + 导入 8 个  ← 正常
            #   tcpip    : 没有映射 API          + 导入 9 个  ← 正常
            # 这是启发式，不是分析；有信号时会在 importSignal 里说明依据。
            $interest = @($evObj.importsOfInterest | ForEach-Object { [string]$_ })
            $item.importCount = @($evObj.imports).Count
            $item.importSignal = ''
            # 三个条件同时满足才算强信号（这是逻辑推理，不是过拟合）：
            #   ① 导入 MmMapIoSpace（非 Ex 变体）—— 有能力映射物理内存
            #   ② 有设备名候选                  —— 暴露设备给用户态（没有设备 = 用户态够不着 = 不可能 BYOVD）
            #   ③ 导入总数 < 4                  —— 实现极简（有大功能面的驱动不会这么少）
            # 实测验证：
            #   rtcore64 : ①✓ ②✓(RTCore64/PhysicalMemory) ③2个 → 命中
            #   amdgpio2 : ①✓ ②✗（无设备名）             ③2个 → 不命中
            #   amdsbs   : ①✓ ②✗（无设备名）             ③2个 → 不命中
            #   amdpsp   : ①✓ ②✓(\Device\amdpsp)         ③2个 → 命中（确实值得测）
            #   acpi/ntfs/tcpip : ①✗（只有 Ex 变体或没有）        → 不命中
            $hasMapIo = (@($interest | Where-Object { $_ -eq 'MmMapIoSpace' }).Count -gt 0)
            $hasDevice = (@($item.deviceList).Count -gt 0)
            if ($hasMapIo -and $hasDevice -and $item.importCount -gt 0 -and $item.importCount -lt 4) {
                $item.importSignal = ('MmMapIoSpace(非 Ex) + 暴露设备 + 导入仅 ' + $item.importCount + ' 个：可实现任意物理内存读写')
            }
        }
    } catch { }

    # riskScore：**危险度**，和 confidence（分析完整度）分开算
    #   confidence 度量"我把这个文件看懂了多少"，正常的功能驱动天然分高（结构完整）
    #   riskScore 只由危险信号构成，系统自带驱动降权
    $risk = 0.0
    if ($item.criticalDevice) { $risk += 0.60 }
    # IOCTL 候选**不参与打分**：实测 rtcore64 用跳转表分派，正则扫出的候选 100% 是噪音；
    # 而跳转表是编译器对 switch 的默认生成方式，所以这个信号在真实驱动上基本没有信息量。
    # 字段保留（供人参考 + 动态验证时挑码），但不再贡献危险度。
    if ($item.knownSample -ne '') { $risk += 0.10 }
    if ($item.importSignal -ne '') { $risk += 0.40 }
    if ($item.isSystemDriver) { $risk -= 0.20 }
    if ($risk -lt 0) { $risk = 0.0 }
    if ($risk -gt 1) { $risk = 1.0 }
    $item.riskScore = [Math]::Round($risk, 2)

    # ---- 动态结论反哺 ----
    # 动态验证比静态猜测强一个数量级：跑过 driver.vm.matrix 的驱动，用实测结论修正静态分。
    # finalRisk 才是"证据级别"的危险度；riskScore 保留为静态猜测，便于对比。
    $item.finalRisk = $item.riskScore
    $item.dynamic = $null
    $item.dynamicReason = ''
    try {
        $sha = [string]$item.sha256
        if ($sha -match '^[0-9A-Fa-f]{64}$') {
            $dynFile = Join-Path (Join-Path $script:LctAuditRoot 'var\vm\driver-dynamic') ($sha.ToUpperInvariant() + '.json')
            if (Test-Path -LiteralPath $dynFile) {
                $dyn = Get-Content -LiteralPath $dynFile -Raw -Encoding UTF8 | ConvertFrom-Json
                $w = [string]$dyn.worst
                $item.dynamic = [pscustomobject][ordered]@{
                    testedAt = [string]$dyn.testedAt
                    profile = [string]$dyn.profile
                    action = [string]$dyn.action
                    worst = $w
                    verdicts = $dyn.verdicts
                }
                if ($w -eq 'crash' -or $w -eq 'timeout') {
                    # 动态确认缺陷：静态分不再重要，直接顶到最高
                    $item.finalRisk = 1.0
                    $item.dynamicReason = '动态确认：' + $w + '（' + $dyn.profile + '/' + $dyn.action + '）'
                } elseif ($w -eq 'error') {
                    # 驱动对畸形输入返回错误码 = 有校验，静态猜测降权
                    $item.finalRisk = [Math]::Round([double]$item.riskScore * 0.5, 2)
                    $item.dynamicReason = '动态验证：畸形包被拒（有校验），静态分降权'
                } elseif ($w -eq 'ok-data') {
                    $v = $dyn.verdicts
                    $allOk = ([int]$v.error -eq 0 -and [int]$v.timeout -eq 0 -and [int]$v.crash -eq 0)
                    if ($allOk) {
                        $item.finalRisk = [Math]::Min(1.0, [Math]::Round([double]$item.riskScore + 0.35, 2))
                        $item.dynamicReason = '动态验证：畸形包也全部成功（无校验），静态分上调'
                    } else {
                        $item.finalRisk = $item.riskScore
                        $item.dynamicReason = '动态验证：部分变异被拒（有部分校验）'
                    }
                } else {
                    $item.dynamicReason = '动态验证：no-device，结论不适用（设备没打开）'
                }
            }
        }
    } catch { }

    if ($item.criticalDevice) {
        $item.grade = 'L4-critical-device'
        $item.verdict = '暴露物理内存类设备（强 BYOVD 特征）' + $(if ($item.isSystemDriver) { '；但属系统自带驱动' } else { '' })
    } elseif ($item.ioctlCandidates -gt 0) {
        $item.grade = 'L3-ioctl-candidate'
        $item.verdict = ('有 ' + $item.ioctlCandidates + ' 个 IOCTL 候选（启发式，需动态验证才算数）')
    } elseif ($item.deviceCandidates -gt 0) {
        $item.grade = 'L2-device-only'
        $item.verdict = ('有 ' + $item.deviceCandidates + ' 个设备名候选，无 IOCTL 候选')
    } else {
        $item.grade = 'L1-no-signal'
        $item.verdict = '有效 PE，无设备名/IOCTL 候选'
    }

    # 分诊：静态分析的价值在于"把值得深挖的挑出来"，而不是给所有东西打个分
    #   investigate = 值得做动态验证（外来驱动、或暴露物理内存、或命中已知样本）
    #   weak        = 有信号但大概率正常（系统自带驱动有 IOCTL 是正常的）
    #   benign      = 没有可利用信号
    # 分诊用 riskScore（危险度），不用 confidence（分析完整度）
    # 分诊优先级：confirmed（动态实测确认）> investigate（静态可疑）> weak > benign
    if ($item.grade -eq 'L0-invalid') { $item.triage = 'benign' }
    elseif ($null -ne $item.dynamic -and @('crash', 'timeout') -contains [string]$item.dynamic.worst) { $item.triage = 'confirmed' }
    elseif ([double]$item.finalRisk -ge 0.25) { $item.triage = 'investigate' }
    elseif ([double]$item.finalRisk -ge 0.15) { $item.triage = 'weak' }
    else { $item.triage = 'benign' }
    return [pscustomobject]$item
}

function Invoke-LctDriverBatchScan {
    <#
    .SYNOPSIS driver.batch.scan：对一个目录里的 .sys 做静态批量鉴定（不加载、不发 IOCTL）。
    .DESCRIPTION
      产出一份分级报告（L0 无效 / L1 无信号 / L2 有设备 / L3 有 IOCTL 候选）。
      L3 只是"候选"，**不等于漏洞**；确认必须走动态验证（driver.use + driver.ctl.send）。
    #>
    param(
        [Parameter(Mandatory)][string]$Dir,
        [string]$Pattern = '*.sys',
        [int]$MaxFiles = 200,
        [switch]$Recurse,
        [switch]$SkipDraft
    )
    $verb = 'driver.batch.scan'
    $errors = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $sw = [Diagnostics.Stopwatch]::StartNew()

    if ([string]::IsNullOrWhiteSpace($Dir)) {
        return New-LctResult -Verb $verb -Errors @('缺少 dir（要扫描的目录）')
    }
    if (-not (Test-Path -LiteralPath $Dir -PathType Container)) {
        return New-LctResult -Verb $verb -Errors @('目录不存在: ' + $Dir)
    }
    if ($MaxFiles -lt 1) { $MaxFiles = 1 }
    if ($MaxFiles -gt 2000) {
        $MaxFiles = 2000
        $null = $warnings.Add('MaxFiles 超过上限，已收敛为 2000')
    }

    $gciArgs = @{ LiteralPath = $Dir; File = $true; Filter = $Pattern; ErrorAction = 'SilentlyContinue' }
    if ($Recurse) { $gciArgs['Recurse'] = $true }
    $all = @(Get-ChildItem @gciArgs)
    $truncated = $false
    if (@($all).Count -gt $MaxFiles) {
        $all = @($all | Select-Object -First $MaxFiles)
        $truncated = $true
        $null = $warnings.Add(('目录里匹配的文件超过 MaxFiles=' + $MaxFiles + '，只处理前 ' + $MaxFiles + ' 个'))
    }
    if (@($all).Count -eq 0) {
        return New-LctResult -Verb $verb -Warnings @($warnings) -Data ([pscustomobject][ordered]@{
                dir = $Dir; pattern = $Pattern; total = 0; truncated = $false; items = @()
                summary = [pscustomobject][ordered]@{ invalid = 0; noSignal = 0; deviceOnly = 0; ioctlCandidate = 0; criticalDevice = 0; systemDrivers = 0; investigate = 0
                    signedValid = 0; unsigned = 0; knownSamples = 0; ms = 0 }
                note = '目录里没有匹配的文件'
            })
    }

    $known = Get-LctAuditKnownHashes
    $items = New-Object System.Collections.ArrayList
    $invalid = 0; $noSignal = 0; $deviceOnly = 0; $ioctlCand = 0; $criticalDev = 0; $sysDrv = 0; $investigate = 0
    $signedValid = 0; $unsigned = 0; $knownCount = 0; $confirmed = 0

    foreach ($f in $all) {
        $it = $null
        try { $it = Get-LctAuditItem -Path $f.FullName -DoDraft:(-not $SkipDraft) -KnownHashes $known } catch {
            # 兜底对象必须和正常路径同构，否则消费方（测试/UI）按字段取值会拿到 null
            $it = [pscustomobject][ordered]@{
                file = $f.Name; path = $f.FullName; exists = $true; lengthBytes = $f.Length
                sha256 = ''; signatureStatus = ''; signatureClass = ''; isMicrosoftSigner = $false
                likelyTestSigned = $false; deviceCandidates = 0; ioctlCandidates = 0; confidence = 0.0
                deviceList = @(); likelyIoctl = 0; riskScore = 0.0
                criticalDevice = $false; isSystemDriver = $false
                knownSample = ''; confidenceReason = ''; triage = 'benign'
                importCount = 0; importSignal = ''; ioctlReliability = 'low';
                finalRisk = 0.0; dynamic = $null; dynamicReason = ''
                grade = 'L0-invalid'; verdict = ('分析异常: ' + $_.Exception.Message)
            }
        }
        $null = $items.Add($it)
        switch ([string]$it.grade) {
            'L0-invalid' { $invalid++ }
            'L1-no-signal' { $noSignal++ }
            'L2-device-only' { $deviceOnly++ }
            'L3-ioctl-candidate' { $ioctlCand++ }
            'L4-critical-device' { $criticalDev++ }
        }
        if ([string]$it.signatureStatus -eq 'Valid') { $signedValid++ } else { $unsigned++ }
        if ([string]$it.knownSample -ne '') { $knownCount++ }
        if ([bool]$it.isSystemDriver) { $sysDrv++ }
        if ([string]$it.triage -eq 'investigate') { $investigate++ }
        if ([string]$it.triage -eq 'confirmed') { $confirmed++ }
    }

    $sw.Stop()
    $data = [pscustomobject][ordered]@{
        dir         = $Dir
        pattern     = $Pattern
        total       = @($items).Count
        truncated   = $truncated
        summary     = [pscustomobject][ordered]@{
            invalid         = $invalid
            noSignal        = $noSignal
            deviceOnly      = $deviceOnly
            ioctlCandidate  = $ioctlCand
            criticalDevice  = $criticalDev
            systemDrivers   = $sysDrv
            investigate     = $investigate
            confirmed       = $confirmed
            signedValid     = $signedValid
            unsigned        = $unsigned
            knownSamples    = $knownCount
            ms              = $sw.ElapsedMilliseconds
        }
        items       = @($items)
        note        = 'triage=investigate 的条目才值得做动态验证（driver.use + driver.ctl.send）；L3 只是有 IOCTL 候选（启发式），系统自带驱动命中 L3 是正常的（triage=weak）。本扫描全程不加载驱动、不发 IOCTL。'
    }
    $triageRank = @{ 'investigate' = 0; 'weak' = 1; 'benign' = 2 }
    $rank = [ordered]@{ 'L4-critical-device' = 0; 'L3-ioctl-candidate' = 1; 'L2-device-only' = 2; 'L1-no-signal' = 3; 'L0-invalid' = 4 }
    $sorted = @($items | Sort-Object @{ Expression = { $triageRank[[string]$_.triage] } }, @{ Expression = { $rank[[string]$_.grade] } }, @{ Expression = { $_.file } })
    $data.items = $sorted

    $log = $null
    if (Get-Command -Name 'Write-LctQuiet' -ErrorAction SilentlyContinue) {
        $log = Write-LctQuiet -Verb $verb -Level info -Message 'driver.batch.scan 完成' -Data @{
            dir = $Dir; total = @($items).Count; ioctlCandidate = $ioctlCand; ms = $sw.ElapsedMilliseconds
        }
    }
    return New-LctResult -Verb $verb -Warnings @($warnings) -Errors @($errors) -Data $data -Log $log
}

Export-ModuleMember -Function Invoke-LctDriverBatchScan, Get-LctAuditDeps
# ==================== END core\DriverAudit.psm1 ====================
