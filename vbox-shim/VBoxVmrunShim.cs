// VBoxVmrunShim — 把 vmrun（VMware）语法翻译成 VBoxManage（VirtualBox）
//
// 用途：让 LocalConfigTool 的 driver.vm.* 系列 verb 无需改一行代码就能驱动 VirtualBox。
//
// 用法：
//   vmrun.exe -T ws list
//   vmrun.exe -T ws -gu ze -gp 123 runProgramInGuest <vmx> <prog> <args...>
//   ...
//
// 约定：
//   <vmx> 参数可以是
//     a) 一个 .vmx 文件路径（推荐）：C:\...\win-sbx.vmx   → VM 名 = win-sbx
//     b) 一个 .vbox 文件路径：      C:\...\win-sbx.vbox  → VM 名 = win-sbx
//     c) 直接是 VM 名：             win-sbx             → VM 名 = win-sbx
//   文件名存在性由调用方自行保证（Test-LctVmReady 会 Test-Path）。
//
// 退出码：0 = 成功；非 0 = 失败（stderr 带 Error: 前缀）

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;

internal static class VBoxVmrunShim
{
    private static string _vbox;

    private static int Main(string[] rawArgs)
    {
        try
        {
            _vbox = FindVBoxManage();
            if (_vbox == null)
            {
                Console.Error.WriteLine("Error: 找不到 VBoxManage.exe（请设环境变量 VBOX_MSI_INSTALL_PATH 或放到 PATH）");
                return 2;
            }

            // ---- 解析 vmrun 风格前置参数 ----
            var args = new List<string>(rawArgs);
            string user = null, pass = null;

            int i = 0;
            while (i < args.Count)
            {
                string a = args[i];
                if (a == "-T") { i += 2; continue; }                 // -T ws
                if (a == "-gu" && i + 1 < args.Count) { user = args[i + 1]; i += 2; continue; }
                if (a == "-gp" && i + 1 < args.Count) { pass = args[i + 1]; i += 2; continue; }
                if (a.StartsWith("-")) { i++; continue; }            // 其他未知开关跳过
                break;
            }

            if (i >= args.Count)
            {
                Console.Error.WriteLine("Error: 缺少子命令");
                return 2;
            }

            string cmd = args[i];
            var rest = args.GetRange(i + 1, args.Count - i - 1);

            switch (cmd.ToLowerInvariant())
            {
                case "list":                 return CmdList();
                case "listrunningvms":       return CmdList();
                case "checktoolsstate":      return CmdCheckTools(rest);
                case "listsnapshots":        return CmdListSnapshots(rest);
                case "createdirectoryinguest": return CmdMkdir(rest, user, pass);
                case "deletefileinguest":    return CmdDeleteFile(rest, user, pass);
                case "copyfilefromhosttoguest": return CmdCopyTo(rest, user, pass);
                case "copyfilefromguesttohost": return CmdCopyFrom(rest, user, pass);
                case "fileexistsinguest":    return CmdFileExists(rest, user, pass);
                case "directoryexistsinguest": return CmdDirExists(rest, user, pass);
                case "runprograminguest":    return CmdRun(rest, user, pass);
                case "snapshot":             return CmdSnapshotTake(rest);
                case "reverttosnapshot":     return CmdSnapshotRestore(rest);
                case "deletesnapshot":       return CmdSnapshotDelete(rest);
                case "start":                return CmdStart(rest);
                case "stop":                 return CmdStop(rest);
                case "reset":                return CmdReset(rest);
                case "suspend":              return CmdSuspend(rest);
                case "pause":                return CmdSuspend(rest);
                case "unpause":              return CmdResume(rest);
                case "getguestipaddress":    return CmdGetIp(rest);
                default:
                    Console.Error.WriteLine("Error: 垫片未实现该 vmrun 子命令: " + cmd);
                    return 3;
            }
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine("Error: " + ex.Message);
            return 1;
        }
    }

    // ---------------------------------------------------------------- 工具

    private static string FindVBoxManage()
    {
        var cands = new List<string>();
        string env = Environment.GetEnvironmentVariable("VBOX_MSI_INSTALL_PATH");
        if (!string.IsNullOrEmpty(env))
            cands.Add(Path.Combine(env.TrimEnd('\\'), "VBoxManage.exe"));
        string pf = Environment.GetEnvironmentVariable("ProgramFiles");
        if (!string.IsNullOrEmpty(pf))
            cands.Add(Path.Combine(pf, @"Oracle\VirtualBox\VBoxManage.exe"));
        string pf86 = Environment.GetEnvironmentVariable("ProgramFiles(x86)");
        if (!string.IsNullOrEmpty(pf86))
            cands.Add(Path.Combine(pf86, @"Oracle\VirtualBox\VBoxManage.exe"));
        cands.Add(@"C:\Program Files\Oracle\VirtualBox\VBoxManage.exe");

        foreach (var c in cands)
            if (File.Exists(c)) return c;

        // 兜底：PATH
        foreach (var p in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(';'))
        {
            if (string.IsNullOrWhiteSpace(p)) continue;
            try
            {
                var f = Path.Combine(p.Trim('"'), "VBoxManage.exe");
                if (File.Exists(f)) return f;
            }
            catch { }
        }
        return null;
    }

    /// 从 <vmx> 参数反推 VirtualBox 虚拟机名
    private static string VmName(string vmxArg)
    {
        if (string.IsNullOrWhiteSpace(vmxArg)) return null;
        string leaf = vmxArg;
        int s = leaf.LastIndexOfAny(new[] { '\\', '/' });
        if (s >= 0) leaf = leaf.Substring(s + 1);
        if (leaf.EndsWith(".vmx", StringComparison.OrdinalIgnoreCase))
            return leaf.Substring(0, leaf.Length - 4);
        if (leaf.EndsWith(".vbox", StringComparison.OrdinalIgnoreCase))
            return leaf.Substring(0, leaf.Length - 5);
        return leaf;
    }

    /// 跑一次 VBoxManage，返回 { exit, stdout, stderr }
    private static int Run(string[] argv, out string stdout, out string stderr, int timeoutMs = 0)
    {
        stdout = ""; stderr = "";
        var psi = new ProcessStartInfo
        {
            FileName = _vbox,
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            CreateNoWindow = true
        };
        foreach (var a in argv) psi.Arguments += (psi.Arguments.Length == 0 ? "" : " ") + Quote(a);

        using (var p = Process.Start(psi))
        {
            var o = p.StandardOutput.ReadToEndAsync();
            var e = p.StandardError.ReadToEndAsync();
            if (timeoutMs > 0)
            {
                if (!p.WaitForExit(timeoutMs))
                {
                    try { p.Kill(); } catch { }
                    stdout = ""; stderr = "Error: VBoxManage 超时";
                    return 124;
                }
            }
            p.WaitForExit();
            try { stdout = o.Result ?? ""; } catch { }
            try { stderr = e.Result ?? ""; } catch { }
            return p.ExitCode;
        }
    }

    private static string Quote(string s)
    {
        if (s == null) return "\"\"";
        if (s.Length > 0 && s.IndexOfAny(new[] { ' ', '\t', '"' }) < 0) return s;
        return "\"" + s.Replace("\"", "\\\"") + "\"";
    }

    private static void Emit(string s)
    {
        if (!string.IsNullOrEmpty(s)) Console.Out.Write(s.EndsWith("\n") ? s : s + Environment.NewLine);
    }

    private static int Fail(string msg)
    {
        Console.Error.WriteLine("Error: " + msg);
        return 1;
    }

    // ---------------------------------------------------------------- 子命令

    private static int CmdList()
    {
        string o, e;
        int rc = Run(new[] { "list", "runningvms" }, out o, out e);
        if (rc != 0) return Fail(e);

        var names = new List<string>();
        foreach (var line in o.Split('\n'))
        {
            var t = line.Trim();
            if (t.Length == 0) continue;
            // 形如  "win-sbx" {9d1dcf4b-...}
            var m = Regex.Match(t, "^\"([^\"]+)\"");
            if (m.Success) names.Add(m.Groups[1].Value);
        }

        Console.WriteLine("Total running VMs: " + names.Count);
        // 关键：输出成 <vmname>.vmx，好让调用方的 Split-Path -Leaf 能匹配上
        foreach (var n in names) Console.WriteLine(n + ".vmx");
        return 0;
    }

    private static int CmdCheckTools(List<string> rest)
    {
        if (rest.Count < 1) return Fail("checkToolsState 缺少 vmx");
        string vm = VmName(rest[0]);
        string o, e;
        int rc = Run(new[] { "guestproperty", "get", vm, "/VirtualBox/GuestAdd/Version" }, out o, out e);
        bool running = rc == 0 && o.IndexOf("Value:", StringComparison.OrdinalIgnoreCase) >= 0;

        if (running)
        {
            // 再确认一次 VM 真的在 running
            string o2, e2;
            Run(new[] { "showvminfo", vm, "--machinereadable" }, out o2, out e2);
            running = o2.IndexOf("VMState=\"running\"", StringComparison.OrdinalIgnoreCase) >= 0;
        }
        Console.WriteLine(running ? "running" : "notRunning");
        // vmrun 在 tools 没跑时返回非 0
        return running ? 0 : 1;
    }

    private static int CmdListSnapshots(List<string> rest)
    {
        if (rest.Count < 1) return Fail("listSnapshots 缺少 vmx");
        string vm = VmName(rest[0]);
        string o, e;
        int rc = Run(new[] { "snapshot", vm, "list" }, out o, out e);
        if (rc != 0) return Fail(e);

        var snaps = new List<string>();
        foreach (var line in o.Split('\n'))
        {
            var t = line.TrimEnd();
            var m = Regex.Match(t, @"Name:\s*(.+?)\s*(\(UUID:|$)");
            if (m.Success) snaps.Add(m.Groups[1].Value.Trim());
        }
        Console.WriteLine("Total snapshots: " + snaps.Count);
        foreach (var s in snaps) Console.WriteLine("   Snapshot: " + s);
        return 0;
    }

    private static int CmdMkdir(List<string> rest, string user, string pass)
    {
        if (rest.Count < 2) return Fail("createDirectoryInGuest 需要 vmx 和目录");
        string vm = VmName(rest[0]), dir = rest[1];
        string o, e;
        int rc = Run(new[] { "guestcontrol", vm, "mkdir", "--username", user ?? "", "--password", pass ?? "", "--parents", dir }, out o, out e);
        // 已存在算成功
        if (rc != 0 && (e + o).IndexOf("already exists", StringComparison.OrdinalIgnoreCase) >= 0) { Console.WriteLine("The directory already exists."); return 0; }
        if (rc != 0) return Fail(e + o);
        Emit(o);
        return 0;
    }

    private static int CmdDeleteFile(List<string> rest, string user, string pass)
    {
        if (rest.Count < 2) return Fail("deleteFileInGuest 需要 vmx 和文件");
        string vm = VmName(rest[0]), f = rest[1];
        string o, e;
        int rc = Run(new[] { "guestcontrol", vm, "rm", "--username", user ?? "", "--password", pass ?? "", "--force", f }, out o, out e);
        if (rc != 0) return Fail(e + o);
        Emit(o);
        return 0;
    }

    private static int CmdCopyTo(List<string> rest, string user, string pass)
    {
        if (rest.Count < 3) return Fail("copyFileFromHostToGuest 需要 vmx、host 源、guest 目标");
        string vm = VmName(rest[0]), src = rest[1], dst = rest[2];
        string o, e;
        int rc = Run(new[] { "guestcontrol", vm, "copyto", "--username", user ?? "", "--password", pass ?? "", "--target-directory", dst, src }, out o, out e);
        if (rc != 0) return Fail(e + o);
        Emit(o);
        return 0;
    }

    private static int CmdCopyFrom(List<string> rest, string user, string pass)
    {
        if (rest.Count < 3) return Fail("copyFileFromGuestToHost 需要 vmx、guest 源、host 目标");
        string vm = VmName(rest[0]), src = rest[1], dst = rest[2];
        string o, e;
        int rc = Run(new[] { "guestcontrol", vm, "copyfrom", "--username", user ?? "", "--password", pass ?? "", "--target-directory", dst, src }, out o, out e);
        if (rc != 0) return Fail(e + o);
        Emit(o);
        return 0;
    }

    private static int CmdFileExists(List<string> rest, string user, string pass)
    {
        if (rest.Count < 2) return Fail("fileExistsInGuest 需要 vmx 和路径");
        string vm = VmName(rest[0]), f = rest[1];
        string o, e;
        int rc = Run(new[] { "guestcontrol", vm, "stat", "--username", user ?? "", "--password", pass ?? "", f }, out o, out e);
        Console.WriteLine(rc == 0 ? "TRUE" : "FALSE");
        return 0;   // vmrun 的 fileExistsInGuest 靠输出判断，不靠退出码
    }

    private static int CmdDirExists(List<string> rest, string user, string pass)
    {
        if (rest.Count < 2) return Fail("directoryExistsInGuest 需要 vmx 和路径");
        string vm = VmName(rest[0]), f = rest[1];
        string o, e;
        int rc = Run(new[] { "guestcontrol", vm, "stat", "--username", user ?? "", "--password", pass ?? "", f }, out o, out e);
        Console.WriteLine(rc == 0 ? "TRUE" : "FALSE");
        return 0;
    }

    private static int CmdRun(List<string> rest, string user, string pass)
    {
        if (rest.Count < 2) return Fail("runProgramInGuest 需要 vmx 和程序路径");
        string vm = VmName(rest[0]), prog = rest[1];

        var argv = new List<string>
        {
            "guestcontrol", vm, "run",
            "--username", user ?? "", "--password", pass ?? "",
            "--wait-stdout", "--wait-stderr", "--exe", prog, "--"
        };
        for (int k = 2; k < rest.Count; k++) argv.Add(rest[k]);

        string o, e;
        int rc = Run(argv.ToArray(), out o, out e);
        Emit(o);
        if (!string.IsNullOrEmpty(e)) Console.Error.Write(e);
        return rc;
    }

    private static int CmdSnapshotTake(List<string> rest)
    {
        if (rest.Count < 2) return Fail("snapshot 需要 vmx 和快照名");
        string vm = VmName(rest[0]), name = rest[1];
        string o, e;
        int rc = Run(new[] { "snapshot", vm, "take", name }, out o, out e);
        if (rc != 0) return Fail(e + o);
        Emit(o);
        return 0;
    }

    private static int CmdSnapshotRestore(List<string> rest)
    {
        if (rest.Count < 2) return Fail("revertToSnapshot 需要 vmx 和快照名");
        string vm = VmName(rest[0]), name = rest[1];
        string o, e;
        int rc = Run(new[] { "snapshot", vm, "restore", name }, out o, out e, 600000);
        if (rc != 0) return Fail(e + o);
        Emit(o);
        return 0;
    }

    private static int CmdSnapshotDelete(List<string> rest)
    {
        if (rest.Count < 2) return Fail("deleteSnapshot 需要 vmx 和快照名");
        string vm = VmName(rest[0]), name = rest[1];
        string o, e;
        int rc = Run(new[] { "snapshot", vm, "delete", name }, out o, out e);
        if (rc != 0) return Fail(e + o);
        Emit(o);
        return 0;
    }

    private static int CmdStart(List<string> rest)
    {
        if (rest.Count < 1) return Fail("start 需要 vmx");
        string vm = VmName(rest[0]);
        string o, e;
        // nogui → headless
        int rc = Run(new[] { "startvm", vm, "--type", "headless" }, out o, out e, 180000);
        if (rc != 0)
        {
            // 已经在跑算成功
            if ((e + o).IndexOf("already locked", StringComparison.OrdinalIgnoreCase) >= 0 ||
                (e + o).IndexOf("running", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                Console.WriteLine("VM is already running.");
                return 0;
            }
            return Fail(e + o);
        }
        Emit(o);
        return 0;
    }

    private static int CmdStop(List<string> rest)
    {
        if (rest.Count < 1) return Fail("stop 需要 vmx");
        string vm = VmName(rest[0]);
        bool hard = rest.Count > 1 && rest[1].Equals("hard", StringComparison.OrdinalIgnoreCase);
        string o, e;
        int rc = Run(new[] { "controlvm", vm, hard ? "poweroff" : "acpipowerbutton" }, out o, out e, 180000);
        if (rc != 0) return Fail(e + o);
        Emit(o);
        return 0;
    }

    private static int CmdReset(List<string> rest)
    {
        if (rest.Count < 1) return Fail("reset 需要 vmx");
        string vm = VmName(rest[0]);
        string o, e;
        int rc = Run(new[] { "controlvm", vm, "reset" }, out o, out e);
        if (rc != 0) return Fail(e + o);
        Emit(o);
        return 0;
    }

    private static int CmdSuspend(List<string> rest)
    {
        if (rest.Count < 1) return Fail("suspend 需要 vmx");
        string vm = VmName(rest[0]);
        string o, e;
        int rc = Run(new[] { "controlvm", vm, "savestate" }, out o, out e, 300000);
        if (rc != 0) return Fail(e + o);
        Emit(o);
        return 0;
    }

    private static int CmdResume(List<string> rest)
    {
        if (rest.Count < 1) return Fail("unpause 需要 vmx");
        string vm = VmName(rest[0]);
        string o, e;
        int rc = Run(new[] { "controlvm", vm, "resume" }, out o, out e);
        if (rc != 0) return Fail(e + o);
        Emit(o);
        return 0;
    }

    private static int CmdGetIp(List<string> rest)
    {
        if (rest.Count < 1) return Fail("getGuestIPAddress 需要 vmx");
        string vm = VmName(rest[0]);
        string o, e;
        int rc = Run(new[] { "guestproperty", "get", vm, "/VirtualBox/GuestInfo/Net/0/V4/IP" }, out o, out e);
        var m = Regex.Match(o ?? "", @"Value:\s*([0-9\.]+)");
        if (!m.Success) return Fail("取不到 IP: " + o);
        Console.WriteLine(m.Groups[1].Value);
        return 0;
    }
}
