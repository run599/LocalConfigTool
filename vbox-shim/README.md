# VirtualBox 适配垫片（vmrun.exe）

让 LocalConfigTool 的 `driver.vm.*` 系列 verb 无需改一行代码就能驱动 **VirtualBox**。

## 原理

工具里所有 VMware 依赖都收在 `DriverVm.psm1` 的 **`Invoke-LctVmRun` 一个函数**里：

```powershell
$psi.FileName = $cfg.vmrun        # 必须是真 .exe
$all = @('-T','ws') + [-gu 用户 -gp 密码] + <vmrun 子命令>
```

所以只要提供一个 **接受 vmrun 语法、内部翻译成 VBoxManage** 的 `vmrun.exe`，上层 30+ 个 verb 全部自动可用。

## 已实现子命令（11 个，覆盖工具用到的全部）

| vmrun 子命令 | 翻译成 |
|---|---|
| `list` | `VBoxManage list runningvms`（输出改写成 `<vm名>.vmx`） |
| `checkToolsState` | `guestproperty get "/VirtualBox/GuestAdd/Version"` + 复核 `VMState=running` |
| `listSnapshots` | `snapshot <vm> list`（输出改写成 `Snapshot: <名>`） |
| `createDirectoryInGuest` | `guestcontrol mkdir --parents` |
| `copyFileFromHostToGuest` | `guestcontrol copyto` |
| `copyFileFromGuestToHost` | `guestcontrol copyfrom` |
| `fileExistsInGuest` / `directoryExistsInGuest` | `guestcontrol stat`（输出 `TRUE`/`FALSE`） |
| `runProgramInGuest` | `guestcontrol run --wait-stdout --wait-stderr --exe <prog> -- <args>` |
| `snapshot` | `snapshot take` |
| `revertToSnapshot` | `snapshot restore` |
| `start` / `stop` | `startvm --type headless` / `controlvm acpipowerbutton`（`hard` → `poweroff`） |
| 额外：`deleteFileInGuest` / `deleteSnapshot` / `reset` / `suspend` / `unpause` / `getGuestIPAddress` | 对应 VBoxManage |

## 关键设计：假 .vmx 文件

工具做了两件假设：

1. `Test-LctVmReady` 会 `Test-Path $cfg.vmx` —— 所以 vmx 必须是个**真实存在的路径**
2. 代码里多次用 `Split-Path $vmx -Leaf` 去匹配 `list` 的输出

**解决办法：造一个占位文件，文件名就是虚拟机名。**

```
E:\c\LocalConfigTool-20261201-2044\vbox-shim\win-sbx.vmx      ← 占位文件（内容随便）
```

垫片从文件名反推 VM 名（`win-sbx.vmx` → `win-sbx`），`list` 输出也写成 `win-sbx.vmx` 让匹配成立。

也支持传真实路径：
- `.vbox` 文件：`C:\...\win-sbx.vbox` → VM 名 `win-sbx`
- 直接传 VM 名：`win-sbx`

## 安装步骤

### 1. 编译

```powershell
$csc = "C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
$dir = "E:\c\LocalConfigTool-20261201-2044\vbox-shim"
& $csc /nologo /optimize /target:exe /out:"$dir\vmrun.exe" "$dir\VBoxVmrunShim.cs"
```

### 2. 造占位 vmx

```powershell
"占位" | Set-Content "$dir\win-sbx.vmx"
```

### 3. 配置工具

⚠️ **注意有两个安装，MCP 用的是 Desktop 版：**

```
<项目根>              ← MCP 服务实际使用的（1768 文件，完整）
E:\c\LocalConfigTool-20261201-2044               ← 副本（143 文件）
```

**必须配置 Desktop 版**，否则 `lct_call` 读不到：

```powershell
$root = "<项目根>"
$af = Join-Path $env:TEMP "lct-vmcfg.json"
@{
  vmrun        = "E:\c\LocalConfigTool-20261201-2044\vbox-shim\vmrun.exe"
  vmx          = "E:\c\LocalConfigTool-20261201-2044\vbox-shim\win-sbx.vmx"
  guestUser    = "ze"
  guestPassword= "<你的guest密码>"
  timeoutSec   = 180
} | ConvertTo-Json | Set-Content $af -Encoding UTF8

& pwsh -NoProfile -ExecutionPolicy Bypass -File "$root\core\Engine.ps1" `
  -Verb "driver.vm.config" -ArgsFile $af -Apply
```

返回 `"ready": true` 即成功。密码经 DPAPI 加密存 `var\secret.dat`。

### 4. 建 guest 工作目录

```powershell
& $dir\vmrun.exe -T ws -gu ze -gp 123 createDirectoryInGuest $dir\win-sbx.vmx "C:\lct"
```

## 验证

```
lct_call driver.vm.status
```

期望：

```json
{
  "ready": true,
  "warnings": [],
  "runningVmx": ["win-sbx.vmx"],
  "toolsState": "running",
  "snapshots": ["Snapshot: base-clean", ...],
  "guest": { "admin": false, "os": "Windows NT 10.0.19045.0", "driverCount": 425 }
}
```

## 已知限制

1. **guest 代理非提权**（`guest.admin=false`）
   - `driver.vm.anchor`（要 kread 内核）和 `driver.vm.probe`（要加载驱动）会失败
   - 但 `driver.vm.fields` / `driver.vm.matrix` / `driver.vm.discover` 只发 IOCTL，**非提权也能跑**
   - 提权路线：工具的 `plugins.run`（cve-2026-49176）要求**主机侧非提权**上下文；当前引擎是 admin，被 `blockedNow` 拦住
   - 替代：在 guest 里用 GUI 点 UAC（见 `VirtualBox虚拟机操作手册.md`）

2. **`driver.vm.debug.*`（WinDbg 双机）未适配**
   - 这套靠 `.vmx` 里加串口管道。VirtualBox 的等价物是 `VBoxManage modifyvm --uart1 ... --uartmode1 server,<pipe>`，需要另写

3. **`VBoxManage` 必须能被找到**
   - 垫片按顺序找：`%VBOX_MSI_INSTALL_PATH%` → `Program Files\Oracle\VirtualBox` → `Program Files (x86)\...` → `PATH`

## 踩过的坑

| 现象 | 原因 | 修复 |
|---|---|---|
| `Unknown option: -p` | VBoxManage 的 mkdir 用 `--parents` 不是 `-p` | 已改 |
| 配置改了但 `driver.vm.status` 不生效 | 改的是 `E:\c` 副本，MCP 用的是 Desktop 版 | 在 Desktop 版跑 config |
| `guest 环境脚本推送失败: Path to guest file "C:\lct\env.ps1" not found` | `C:\lct` 没建 | 先 `createDirectoryInGuest` |
| 编译报 `CmdCheckTools(string)` 不匹配 | 形参写成 `string` 实际传 `List<string>` | 改成 `List<string>` |
