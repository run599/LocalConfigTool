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

# 已知可被滥用的驱动（业界公开的 BYOVD 名单，按文件名主干小写匹配）。
# 用途只有一个：让 samples.hunt 能区分「研究用的已知漏洞驱动」和「还没被打过的未知驱动」。
# 命中 known 的 → 安全软件（火绒/Defender）大概率会直接隔离，只能当参考样本；
# 没命中的 → 才是真正值得深挖的目标。
# 这张表故意保持精简（只放业界最常被引用的），完整名单请用 -KnownFile 外挂。
$script:LctKnownVulnDrivers = @{
    'rtcore64'              = @{ cve = 'CVE-2019-16098'; vendor = 'Micro-Star MSI';       note = 'Afterburner 驱动，任意内核内存读写' }
    'winring0'              = @{ cve = 'CVE-2020-14979'; vendor = 'OpenLibSys';           note = 'MSR / IO 端口 / 物理内存 / PCI 配置' }
    'winring0x64'           = @{ cve = 'CVE-2020-14979'; vendor = 'OpenLibSys';           note = '同上（x64）' }
    'gdrv'                  = @{ cve = 'CVE-2018-19320'; vendor = 'GIGABYTE';             note = '任意内核内存读写' }
    'gdrv2'                 = @{ cve = 'CVE-2018-19320'; vendor = 'GIGABYTE';             note = '任意内核内存读写' }
    'gvcidrv'               = @{ cve = 'CVE-2018-19320'; vendor = 'GIGABYTE';             note = '同 gdrv 家族' }
    'gvcidrv64'             = @{ cve = 'CVE-2018-19320'; vendor = 'GIGABYTE';             note = '同 gdrv 家族（x64）' }
    'atillk64'              = @{ cve = 'CVE-2019-...';   vendor = 'ATI / AMD';            note = 'ATI 诊断驱动，任意端口/内存' }
    'atidgllk'              = @{ cve = 'CVE-2019-...';   vendor = 'ATI / AMD';            note = '同 atillk64 家族' }
    'atikia64'              = @{ cve = 'CVE-2019-...';   vendor = 'ATI / AMD';            note = '同 atillk64 家族（x64）' }
    'asmmap'                = @{ cve = 'CVE-2021-...';   vendor = 'ASUS';                 note = '物理内存映射' }
    'asio2'                 = @{ cve = 'CVE-2021-...';   vendor = 'ASUS';                 note = 'IO 端口读写' }
    'asio3'                 = @{ cve = 'CVE-2021-...';   vendor = 'ASUS';                 note = 'IO 端口读写' }
    'eneio64'               = @{ cve = 'CVE-2020-...';   vendor = 'ENE Technology';       note = 'IO 端口读写' }
    'enetechio64'           = @{ cve = 'CVE-2020-...';   vendor = 'ENE Technology';       note = 'IO 端口读写' }
    'corsairllaccess'       = @{ cve = 'CVE-2020-...';   vendor = 'Corsair';              note = '物理内存映射' }
    'corsairllaccess64'     = @{ cve = 'CVE-2020-...';   vendor = 'Corsair';              note = '物理内存映射（x64）' }
    'rzpnk'                 = @{ cve = 'CVE-2018-...';   vendor = 'Razer';                note = '物理内存映射' }
    'nvflash'               = @{ cve = 'CVE-2019-...';   vendor = 'NVIDIA';               note = '物理内存映射' }
    'nvoclock'              = @{ cve = 'CVE-2019-...';   vendor = 'NVIDIA';               note = 'IO / MSR' }
    'speedfan'              = @{ cve = 'CVE-2020-...';   vendor = 'Almico';               note = 'IO / MSR' }
    'psdrv'                 = @{ cve = 'CVE-2020-...';   vendor = 'AMD';                  note = 'IO / MSR' }
    'ntiolib'               = @{ cve = 'CVE-2019-...';   vendor = 'MSI';                  note = 'IO / MSR' }
    'aoddriver'             = @{ cve = 'CVE-2019-...';   vendor = 'AMD';                  note = 'IO / MSR' }
    'winio'                 = @{ cve = 'CVE-2020-...';   vendor = 'Yariv Kaplan';         note = 'IO / 物理内存' }
    'winio64'               = @{ cve = 'CVE-2020-...';   vendor = 'Yariv Kaplan';         note = 'IO / 物理内存（x64）' }
    'dbgv'                  = @{ cve = 'CVE-2019-...';   vendor = 'Dell';                 note = '物理内存映射' }
}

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

# ---------------- verb: samples.hunt（多源抓取 + 接口判据筛） ----------------

function Invoke-LctSampleHunt {
    <#
    .SYNOPSIS samples.hunt：多源收集 .sys，按「接口类型」筛出真正可分析的传统 IOCTL 驱动
    .DESCRIPTION
      为什么需要它：
        「最新驱动」不在任何一个聚合站 —— MS Update Catalog 里最新的是 2017 年的（已实测），
        LOLDrivers 全是已知漏洞，厂商官网各自分散。所以正确做法是「多源抓 + 本地按接口筛」。

      关键判据是「接口类型」，不是「有没有漏洞」：
        传统 IOCTL 驱动才有 MajorFunction[IRP_MJ_DEVICE_CONTROL] 赋值，即 DriverObject+0xE0 的写
        （`mov qword [rXX+0xE0], rYY`）。显卡（WDDM）、网卡（NDIS）、文件过滤（minifilter）都不走这条路。
        实测 amdkmdag.sys（AMD 显卡，86MB）：[reg+0xE0] 有 50 处，[reg+0x68]（DriverUnload）0 处
        —— 说明那些 0xE0 是别的结构体字段，不是 MajorFunction。

      判定规则：
        写 +0xE0 且写 +0x68  -> ioctl      （强，值得 dispatchmap/payloadmap）
        只写 +0xE0           -> ioctl-weak （弱，可能）
        只写 +0x68           -> wdm        （WDM/NDIS，跳过）
        都没有               -> unknown    （WDDM/minifilter，跳过）

      数据来源（可组合）：
        -Dir <path>   扫指定目录
        -Recurse      递归
        -FromExe      对 .exe/.msi 扫嵌入的 NATIVE 子系统 PE 并提取成 .sys
        -DriverStore  扫本机 DriverStore\FileRepository

    .NOTES 纯静态：只读文件、只算哈希、只搜字节。不加载任何驱动、不发 IOCTL。
    #>
    param(
        [string]$Dir = '',
        [switch]$Recurse,
        [switch]$FromExe,
        [switch]$DriverStore,
        [int]$Months = 0,
        [switch]$RequireIoctl,
        [switch]$ExcludeMicrosoft,
        [switch]$NovelOnly,
        [int]$MaxFiles = 300,
        [string]$OutDir = ''
    )
    $verb = 'samples.hunt'
    $warnings = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList

    # ---- 0) 注册 C# 扫描器（90MB 约 25ms，比 PowerShell 循环快两个数量级）----
    if (-not ('LctPeScan' -as [type])) {
        $csSrc = @'
using System;
using System.Collections.Generic;
public class LctPeScan {
    // 找「写 [reg+disp32]」：mov qword [rXX+disp], rYY  =>  48 89 /r disp32
    // 找「写 [reg+disp]」：mov qword/dword [rXX+disp], rYY
    //   x64: 48 89 /r + disp（REX.W 前缀必须有）
    //   x86:    89 /r + disp（无 REX 前缀）
    // 按 mod 选 disp 长度（disp<0x80 用 disp8，否则 disp32）。
    public static List<long> FindMovToDisp(byte[] b, int disp, bool is64, int maxHits) {
        var hits = new List<long>();
        int n = b.Length;
        byte d0 = (byte)(disp & 0xFF);
        byte d1 = (byte)((disp >> 8) & 0xFF);
        byte d2 = (byte)((disp >> 16) & 0xFF);
        byte d3 = (byte)((disp >> 24) & 0xFF);
        int skip = is64 ? 2 : 1;      // x64: 48 89 /r => ModRM 在 i+2；x86: 89 /r => ModRM 在 i+1
        for (int i = 0; i <= n - 7; i++) {
            if (is64) {
                if (b[i] != 0x48 || b[i+1] != 0x89) continue;
            } else {
                if (b[i] != 0x89) continue;
            }
            int mpos = i + skip;
            byte modrm = b[mpos];
            int mod = (modrm & 0xC0) >> 6;
            if (mod == 2) {            // disp32
                if (mpos + 5 > n) continue;
                if (b[mpos+1] == d0 && b[mpos+2] == d1 && b[mpos+3] == d2 && b[mpos+4] == d3) { hits.Add(i); if (hits.Count >= maxHits) break; }
            } else if (mod == 1) {     // disp8
                if (mpos + 2 > n) continue;
                if (disp <= 0x7F && b[mpos+1] == d0) { hits.Add(i); if (hits.Count >= maxHits) break; }
            } else if (mod == 0) {     // disp = 0
                if (disp == 0) { hits.Add(i); if (hits.Count >= maxHits) break; }
            }
        }
        return hits;
    }
    public static List<long[]> FindKernelPe(byte[] b, int maxHits) {
        var hits = new List<long[]>();
        int n = b.Length;
        for (int i = 0; i < n - 0x200; i++) {
            if (b[i] != 0x4D || b[i+1] != 0x5A) continue;
            int eLf = BitConverter.ToInt32(b, i + 0x3C);
            if (eLf <= 0 || eLf > 0x1000) continue;
            int pe = i + eLf;
            if (pe + 0x100 > n) continue;
            if (b[pe] != 0x50 || b[pe+1] != 0x45 || b[pe+2] != 0 || b[pe+3] != 0) continue;
            int optoff = pe + 24;
            if (optoff + 70 > n) continue;
            int subsys = BitConverter.ToUInt16(b, optoff + 68);
            if (subsys != 1) continue;
            int mach = BitConverter.ToUInt16(b, pe + 4);
            int ts = BitConverter.ToInt32(b, pe + 8);
            hits.Add(new long[] { i, mach, ts });
            if (hits.Count >= maxHits) break;
        }
        return hits;
    }
    // 按节表算 PE 完整字节长度
    public static long PeSize(byte[] b, int off) {
        int eLf = BitConverter.ToInt32(b, off + 0x3C);
        int nsec = BitConverter.ToUInt16(b, off + eLf + 6);
        int optsz = BitConverter.ToUInt16(b, off + eLf + 20);
        int secOff = off + eLf + 24 + optsz;
        long maxEnd = 0;
        for (int k = 0; k < nsec; k++) {
            int s = secOff + k * 40;
            if (s + 40 > b.Length) break;
            long rs = BitConverter.ToUInt32(b, s + 16);
            long rp = BitConverter.ToUInt32(b, s + 20);
            if (rp + rs > maxEnd) maxEnd = rp + rs;
        }
        return maxEnd;
    }
}
'@
        Add-Type -TypeDefinition $csSrc -ErrorAction Stop
    }

    # ---- 1) 收集候选 ----
    $roots = New-Object System.Collections.ArrayList
    if (-not [string]::IsNullOrWhiteSpace($Dir)) { $null = $roots.Add($Dir) }
    if ($DriverStore) { $null = $roots.Add('C:\Windows\System32\DriverStore\FileRepository') }
    if (@($roots).Count -eq 0) {
        $null = $errors.Add('至少给一个来源：-Dir <path> 或 -DriverStore')
        throw (@($errors) -join '; ')
    }
    $cands = New-Object System.Collections.ArrayList
    foreach ($r in @($roots)) {
        if (-not (Test-Path -LiteralPath $r)) { $null = $warnings.Add('来源不存在: ' + $r); continue }
        if ($Recurse) { $items = @(Get-ChildItem -LiteralPath $r -Recurse -File -ErrorAction SilentlyContinue) }
        else { $items = @(Get-ChildItem -LiteralPath $r -File -ErrorAction SilentlyContinue) }
        foreach ($f in $items) {
            if (@($cands).Count -ge $MaxFiles) { break }
            $ext = $f.Extension.ToLowerInvariant()
            if ($ext -eq '.sys') {
                $null = $cands.Add([pscustomobject]@{ Kind = 'sys'; Path = $f.FullName; Name = $f.Name; Size = $f.Length })
            } elseif ($FromExe -and ($ext -eq '.exe' -or $ext -eq '.msi') -and $f.Length -ge 100KB) {
                $null = $cands.Add([pscustomobject]@{ Kind = 'exe'; Path = $f.FullName; Name = $f.Name; Size = $f.Length })
            }
        }
        if (@($cands).Count -ge $MaxFiles) { break }
    }
    if (@($cands).Count -eq 0) {
        $null = $errors.Add('没找到候选文件（.sys' + $(if ($FromExe) { ' / .exe' } else { '' }) + '）')
        throw (@($errors) -join '; ')
    }

    # ---- 2) 逐项分析 ----
    $results = New-Object System.Collections.ArrayList
    $extracted = New-Object System.Collections.ArrayList
    $outRoot = if (-not [string]::IsNullOrWhiteSpace($OutDir)) { $OutDir } else { Join-Path $env:TEMP ('lct-hunt-' + [guid]::NewGuid().ToString('N').Substring(0, 8)) }
    if (-not (Test-Path -LiteralPath $outRoot)) { $null = New-Item -ItemType Directory -Path $outRoot -Force | Out-Null }
    $analyzed = 0
    foreach ($c in @($cands)) {
        try {
            $bytes = [IO.File]::ReadAllBytes($c.Path)
            if ($c.Kind -eq 'sys') {
                $analyzed++
                $null = $results.Add((Get-LctHuntOneSys -Bytes $bytes -Path $c.Path -Name $c.Name -FromExe ''))
            } else {
                $peHits = @([LctPeScan]::FindKernelPe($bytes, 20))
                if (@($peHits).Count -eq 0) { continue }
                $analyzed++
                $seq = 0
                foreach ($h in $peHits) {
                    $off = [int]$h[0]
                    $sz = [LctPeScan]::PeSize($bytes, $off)
                    if ($sz -le 0 -or ($off + $sz) -gt $bytes.Length) { continue }
                    $sub = New-Object byte[] $sz
                    [Array]::Copy($bytes, $off, $sub, 0, $sz)
                    $mach = 'unk'
                    if ($h[1] -eq 0x8664) { $mach = 'x64' }
                    elseif ($h[1] -eq 0x14c) { $mach = 'x86' }
                    elseif ($h[1] -eq 0xAA64) { $mach = 'arm64' }
                    else { $mach = 'm' + ([int]$h[1]).ToString('X') }
                    $base = [IO.Path]::GetFileNameWithoutExtension($c.Name)
                    $nm = $base + '_' + $mach + '_' + $seq + '.sys'
                    $dst = Join-Path $outRoot $nm
                    [IO.File]::WriteAllBytes($dst, $sub)
                    $null = $extracted.Add([pscustomobject][ordered]@{ from = $c.Name; offset = ('0x' + $off.ToString('X')); machine = $mach; size = $sz; saved = $dst })
                    $null = $results.Add((Get-LctHuntOneSys -Bytes $sub -Path $dst -Name $nm -FromExe $c.Name))
                    $seq++
                }
            }
        } catch { $null = $warnings.Add($c.Name + ': ' + $_.Exception.Message) }
    }

    # ---- 3) 筛选与排序 ----
    $all = @($results)
    $ifGroups = @()
    foreach ($g in ($all | Group-Object interface)) {
        $ifGroups += [pscustomobject][ordered]@{ interface = $g.Name; count = $g.Count }
    }
    $picked = @($all | Where-Object { $_.interface -eq 'ioctl' -or $_.interface -eq 'ioctl-weak' -or $_.interface -eq 'ioctl-mid' })
    if ($RequireIoctl) { $picked = @($picked | Where-Object { $_.interface -eq 'ioctl' }) }
    if ($Months -gt 0) {
        $cut = (Get-Date).AddMonths(-1 * $Months)
        $picked = @($picked | Where-Object { $_.peTime -ne '' -and ([datetime]$_.peTime) -ge $cut })
    }
    # 排除微软 inbox 驱动（usbehci / vmbus / portcls 这些系统自带的，不是厂商驱动）
    if ($ExcludeMicrosoft) {
        $picked = @($picked | Where-Object { ([string]$_.company) -notmatch '^Microsoft' })
    }
    # 只看「不在已知漏洞库」的 —— 这才是真正值得深挖的目标
    if ($NovelOnly) {
        $picked = @($picked | Where-Object { $_.novel -eq $true })
    }
    $picked = @($picked | Sort-Object -Property @{ Expression = 'score'; Descending = $true })

    $data = [pscustomobject][ordered]@{
        scanned = $analyzed
        found = @($all).Count
        extractedFromExe = @($extracted).Count
        interfaces = $ifGroups
        picked = @($picked).Count
        candidates = @($picked | Select-Object -First 100)
        extracted = @($extracted | Select-Object -First 50)
        outDir = $outRoot
        criteria = '接口判定：写 DriverObject+0xE0（MajorFunction[IRP_MJ_DEVICE_CONTROL]）与写 +0x68（DriverUnload）。两者都有=ioctl（强）；只 +0xE0=弱；只 +0x68=WDM；都没有=unknown（WDDM/NDIS/minifilter）。'
        guardrail = '纯静态：不加载驱动、不发 IOCTL、不执行任何样本代码。'
    }
    $data | Add-Member -NotePropertyName warnings -NotePropertyValue @($warnings) -Force
    return $data
}

function Get-LctHuntOneSys {
    # 分析单个 .sys：哈希、PE 元数据、签名、接口判据、设备名、评分
    param([byte[]]$Bytes, [string]$Path, [string]$Name, [string]$FromExe = '')
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $hash = ($sha.ComputeHash($Bytes) | ForEach-Object { $_.ToString('x2') }) -join '' } finally { $sha.Dispose() }

    $peTime = ''
    $machine = ''
    try {
        $eLf = [BitConverter]::ToInt32($Bytes, 0x3C)
        $ts = [BitConverter]::ToUInt32($Bytes, $eLf + 8)
        $peTime = [DateTimeOffset]::FromUnixTimeSeconds($ts).LocalDateTime.ToString('yyyy-MM-dd')
        $mv = [BitConverter]::ToUInt16($Bytes, $eLf + 4)
        if ($mv -eq 0x8664) { $machine = 'x64' }
        elseif ($mv -eq 0x14c) { $machine = 'x86' }
        elseif ($mv -eq 0xAA64) { $machine = 'arm64' }
        else { $machine = '0x' + $mv.ToString('X') }
    } catch { }

    $ver = ''
    $company = ''
    $sigStatus = ''
    $signer = ''
    try {
        $fi = Get-Item -LiteralPath $Path -ErrorAction Stop
        $ver = [string]$fi.VersionInfo.FileVersion
        $company = [string]$fi.VersionInfo.CompanyName
        $s = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction SilentlyContinue
        if ($null -ne $s) {
            $sigStatus = [string]$s.Status
            if ($null -ne $s.SignerCertificate) {
                $signer = ($s.SignerCertificate.Subject -split ',')[0] -replace '^CN=', ''
            }
        }
    } catch { }

    # x86 与 x64 的 DRIVER_OBJECT 布局不同（2026-11-28 实测：x86 驱动按 0xE0 扫命中 0）：
    #   x86:  MajorFunction[0]=0x38  MajorFunction[14]=0x70  DriverUnload=0x30
    #   x64:  MajorFunction[0]=0x70  MajorFunction[14]=0xE0  DriverUnload=0x68
    $offMaj = 0xE0
    $offUnl = 0x68
    $offCre = 0x70
    if ($machine -eq 'x86') { $offMaj = 0x70; $offUnl = 0x30; $offCre = 0x38 }
    $majCount = 0
    $unlCount = 0
    $creCount = 0
    $is64 = ($machine -ne 'x86')
    try { $majCount = @([LctPeScan]::FindMovToDisp($Bytes, $offMaj, $is64, 40)).Count } catch { }
    try { $unlCount = @([LctPeScan]::FindMovToDisp($Bytes, $offUnl, $is64, 40)).Count } catch { }
    try { $creCount = @([LctPeScan]::FindMovToDisp($Bytes, $offCre, $is64, 40)).Count } catch { }

    $iface = 'unknown'
    # 判据收紧（2026-11-28 实测 DriverStore 413 个后的教训）：
    #   DriverEntry 里 MajorFunction[IRP_MJ_DEVICE_CONTROL] 只被赋值「一次」，
    #   命中次数 > 3 基本可以断定是别的结构体同偏移字段（实测 xpci.sys 命中 21 次、
    #   vmbusr.sys 15 次，全是假阳性）。所以这里要求 1..3 次才算像 MajorFunction。
    $majPlausible = ($majCount -ge 1 -and $majCount -le 3)
    $crePlausible = ($creCount -ge 1 -and $creCount -le 3)
    if ($majPlausible -and $unlCount -gt 0 -and $crePlausible) { $iface = 'ioctl' }
    elseif ($majPlausible -and $unlCount -gt 0) { $iface = 'ioctl-mid' }
    elseif ($majPlausible) { $iface = 'ioctl-weak' }
    elseif ($unlCount -gt 0) { $iface = 'wdm' }
    if ($majCount -gt 0 -and $unlCount -gt 0) { $iface = 'ioctl' }
    elseif ($majCount -gt 0) { $iface = 'ioctl-weak' }
    elseif ($unlCount -gt 0) { $iface = 'wdm' }

    $devices = New-Object System.Collections.ArrayList
    try {
        $txt = [Text.Encoding]::Unicode.GetString($Bytes)
        foreach ($mm in [regex]::Matches($txt, '\\\\Device\\\\[A-Za-z0-9_]{2,40}|\\\\DosDevices\\\\[A-Za-z0-9_]{2,40}')) {
            if (-not ($devices -contains $mm.Value)) { $null = $devices.Add($mm.Value) }
            if ($devices.Count -ge 12) { break }
        }
    } catch { }

    $score = 0.0
    if ($iface -eq 'ioctl') { $score += 0.5 } elseif ($iface -eq 'ioctl-mid') { $score += 0.35 } elseif ($iface -eq 'ioctl-weak') { $score += 0.2 }
    if ($devices.Count -gt 0) { $score += 0.2 }
    if ($sigStatus -eq 'Valid') { $score += 0.15 }
    if ($Bytes.Length -ge 8192 -and $Bytes.Length -le 2097152) { $score += 0.1 }
    $score = [Math]::Round([Math]::Min(1.0, $score), 2)

    # 查「已知漏洞驱动」表：能区分「研究用的已知样本」和「还没被打过的未知驱动」。
    # 命中 known 的 → 安全软件（火绒 / Defender）大概率直接隔离，只能当参考样本；
    # 没命中 → 才是真正值得深挖的目标。
    $stem = ([IO.Path]::GetFileNameWithoutExtension($Name) + '').ToLowerInvariant()
    $stem = $stem -replace '\.(sys|exe|msi)$', ''
    $knownRec = $null
    # 模糊匹配：驱动文件名常带厂商前缀（gigabyte_winring0_x64 / msi_rtcore64），
    # 也可能带位宽后缀（_x64 / 64 / 32）。逐个已知条目做「包含」比对，取最长命中的那个。
    $bestLen = 0
    foreach ($k in $script:LctKnownVulnDrivers.Keys) {
        if ($stem.Contains($k) -and $k.Length -gt $bestLen) {
            $knownRec = $script:LctKnownVulnDrivers[$k]
            $bestLen = $k.Length
        }
    }
    $knownCve = ''
    $knownVendor = ''
    $knownNote = ''
    if ($null -ne $knownRec) {
        $knownCve = [string]$knownRec['cve']
        $knownVendor = [string]$knownRec['vendor']
        $knownNote = [string]$knownRec['note']
    }
    $novel = [bool]($knownCve -eq '')

    $verdict = '未知（通常是 WDDM / NDIS / minifilter）—— 跳过'
    if ($iface -eq 'ioctl') { $verdict = '传统 IOCTL 驱动（强）—— 值得 dispatchmap / payloadmap' }
    elseif ($iface -eq 'ioctl-mid') { $verdict = '有 +0xE0 + 0x68 但无 +0x70（可能假阳性，需人工确认）' }
    elseif ($iface -eq 'ioctl-weak') { $verdict = '有 MajorFunction[14] 但无 DriverUnload —— 可能' }
    elseif ($iface -eq 'wdm') { $verdict = 'WDM/NDIS 类（有 DriverUnload 无 IOCTL 分派）—— 跳过' }
    if ($knownCve -ne '') {
        $verdict = $verdict + '  ⚠ 已知漏洞 ' + $knownCve + '（' + $knownVendor + '）—— 安全软件必拦，只能当参考样本'
    } else {
        $verdict = $verdict + '  ★ 未命中已知漏洞库 —— 这才是值得深挖的目标'
    }

    return [pscustomobject][ordered]@{
        file = $Name
        path = $Path
        fromExe = $FromExe
        size = $Bytes.Length
        sha256 = $hash
        machine = $machine
        peTime = $peTime
        version = $ver
        company = $company
        signature = $sigStatus
        signer = $signer
        interface = $iface
        majorFunction14Hits = $majCount
        driverUnloadHits = $unlCount
        majorFunction0Hits = $creCount
        devices = @($devices)
        score = $score
        knownCve = $knownCve
        knownVendor = $knownVendor
        knownNote = $knownNote
        novel = $novel
        verdict = $verdict
    }
}

Export-ModuleMember -Function Get-LctSampleCatalog, Invoke-LctSampleGet, Test-LctSampleId, Test-LctSampleSha256, Get-LctSampleStoreDir, Invoke-LctSampleHunt