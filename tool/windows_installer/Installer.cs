using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Threading;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using Microsoft.Win32;
using System.Threading.Tasks;

internal static class InstallerProgram
{
    private const string PayloadResource = "ZelunaPayload";
    private const string MetadataResource = "ZelunaInstallerMetadata";
    private const string ProductName = "Zeluna";
    private const string PayloadMetadataName = "Zeluna-release-metadata.json";
    private const string InstallationMarkerName = "Zeluna-installation.json";
    private const long MaximumPayloadBytes = 1024L * 1024L * 1024L;
    private static readonly JavaScriptSerializer Json = new JavaScriptSerializer();

    private static InstallerMetadata _metadata;
    private static bool _testMode;

    [STAThread]
    private static int Main(string[] args)
    {
        var testMode = args.Length > 0 && args[0].StartsWith("/test-", StringComparison.OrdinalIgnoreCase);
        try
        {
            var mutexName = @"Local\Zeluna.Setup.v1";
#if INSTALLER_TEST
            // Isolated fixture installs never contend with an open setup UI.
            if (testMode) mutexName = @"Local\Zeluna.Setup.Tests.v1";
#endif
            using (var mutex = new Mutex(false, mutexName))
            {
                try { if (!mutex.WaitOne(0)) throw new InstallerException("另一个安装器正在运行。"); }
                catch (AbandonedMutexException) { }
                try { return Run(args); }
                finally { mutex.ReleaseMutex(); }
            }
        }
        catch (Exception error)
        {
            if (!testMode) MessageBox.Show(error.Message, "Zeluna 安装失败", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
    }

    private static int Run(string[] args)
    {
        _testMode = args.Length > 0 && args[0].StartsWith("/test-", StringComparison.OrdinalIgnoreCase);
        _metadata = ReadEmbeddedMetadata();
        VerifyEmbeddedPayload();

        if (args.Length == 0)
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.Run(new InstallerForm(_metadata, null, null));
            return 0;
        }
        if (args.Length >= 2 && args[0].Equals("/target", StringComparison.OrdinalIgnoreCase))
        {
            var waitPid = ParseInstallWaitPid(args);
            var target = NormalizeTarget(args[1]);
            if (waitPid.HasValue) ValidateWaitPid(waitPid.Value, target);
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.Run(new InstallerForm(_metadata, target, waitPid));
            return 0;
        }

        if (args.Length == 2 && args[0].Equals("/uninstall", StringComparison.OrdinalIgnoreCase))
        {
            Uninstall(NormalizeTarget(args[1]));
            return 0;
        }

#if INSTALLER_TEST
        if (args.Length == 2 && args[0] == "/test-failure")
        {
            Install(NormalizeTarget(args[1]), true, null, false);
            return 0;
        }
        if (args.Length >= 2 && args[0].Equals("/test-install", StringComparison.OrdinalIgnoreCase))
        {
            Install(NormalizeTarget(args[1]), false, ParseInstallWaitPid(args), false);
            return 0;
        }
        if (args.Length == 2 && args[0].Equals("/test-rollback", StringComparison.OrdinalIgnoreCase))
        {
            Rollback(NormalizeTarget(args[1]));
            return 0;
        }
#endif
        if (args.Length == 1 && args[0].Equals("/test-verify", StringComparison.OrdinalIgnoreCase))
        {
            return 0;
        }
        throw new InstallerException("不支持的安装器参数。");
    }

    private static int? ParseInstallWaitPid(string[] args)
    {
        if (args.Length == 2) return null;
        if (args.Length != 4 || !args[2].Equals("/wait-pid", StringComparison.OrdinalIgnoreCase))
            throw new InstallerException("安装器参数不正确。");
        int pid;
        if (!Int32.TryParse(args[3], out pid) || pid <= 0)
            throw new InstallerException("等待的进程号无效。");
        return pid;
    }

    private static void ValidateWaitPid(int pid, string target)
    {
        try
        {
            using (var process = Process.GetProcessById(pid))
            {
                var path = process.MainModule == null ? null : process.MainModule.FileName;
                var executable = Path.Combine(target, "Zeluna.exe");
                if (path == null || !path.Equals(executable, StringComparison.OrdinalIgnoreCase))
                    throw new InstallerException("等待的进程不属于当前 Zeluna 安装目录。");
            }
        }
        catch (ArgumentException)
        {
            // The process may exit between the app launching the installer and
            // this validation. That is safe because no process remains to wait.
        }
        catch (System.ComponentModel.Win32Exception)
        {
            throw new InstallerException("无法验证等待的 Zeluna 进程。");
        }
    }

    private static InstallerMetadata ReadEmbeddedMetadata()
    {
        using (var stream = Assembly.GetExecutingAssembly().GetManifestResourceStream(MetadataResource))
        {
            if (stream == null)
            {
                throw new InstallerException("安装器缺少版本元数据。");
            }
            using (var reader = new StreamReader(stream, new UTF8Encoding(false, true)))
            {
                var raw = Json.DeserializeObject(reader.ReadToEnd()) as Dictionary<string, object>;
                if (raw == null)
                {
                    throw new InstallerException("安装器版本元数据格式错误。");
                }
                return InstallerMetadata.FromJson(raw);
            }
        }
    }

    private static void VerifyEmbeddedPayload()
    {
        string actualHash;
        using (var stream = OpenPayload())
        using (var sha = SHA256.Create())
        {
            actualHash = ToLowerHex(sha.ComputeHash(stream));
        }
        if (!actualHash.Equals(_metadata.PayloadSha256, StringComparison.OrdinalIgnoreCase))
        {
            throw new InstallerException("安装器内置程序包校验失败，请重新下载。");
        }

        var payloadMetadata = ReadPayloadMetadata();
        if (!payloadMetadata.Version.Equals(_metadata.Version, StringComparison.Ordinal) ||
            !payloadMetadata.Commit.Equals(_metadata.Commit, StringComparison.OrdinalIgnoreCase))
        {
            throw new InstallerException("安装器版本来源不一致，已停止安装。");
        }
    }

    private static PayloadMetadata ReadPayloadMetadata()
    {
        using (var archive = OpenPayloadArchive())
        {
            var entry = archive.Entries.SingleOrDefault(item =>
                item.FullName.Replace('/', '\\').Equals(PayloadMetadataName, StringComparison.Ordinal));
            if (entry == null)
            {
                throw new InstallerException("安装器内置程序包缺少发布元数据。");
            }
            using (var reader = new StreamReader(entry.Open(), new UTF8Encoding(false, true)))
            {
                var raw = Json.DeserializeObject(reader.ReadToEnd()) as Dictionary<string, object>;
                if (raw == null)
                {
                    throw new InstallerException("发布元数据格式错误。");
                }
                return PayloadMetadata.FromJson(raw);
            }
        }
    }

    private static Stream OpenPayload()
    {
        var stream = Assembly.GetExecutingAssembly().GetManifestResourceStream(PayloadResource);
        if (stream == null)
        {
            throw new InstallerException("安装器缺少内置程序包。");
        }
        return stream;
    }

    private static ZipArchive OpenPayloadArchive()
    {
        return new ZipArchive(OpenPayload(), ZipArchiveMode.Read, false);
    }

    private static string NormalizeTarget(string path)
    {
        if (String.IsNullOrWhiteSpace(path))
        {
            throw new InstallerException("安装目录不能为空。");
        }
        var full = Path.GetFullPath(path.Trim());
        var root = Path.GetPathRoot(full);
        if (String.IsNullOrEmpty(root) || full.TrimEnd('\\', '/').Equals(root.TrimEnd('\\', '/'), StringComparison.OrdinalIgnoreCase))
        {
            throw new InstallerException("请选择一个具体的安装目录。");
        }
        if (full.StartsWith(@"\\") || full.Substring(root.Length).Contains(":"))
            throw new InstallerException("请选择本地安装目录。");
        for (var current = new DirectoryInfo(full); current != null; current = current.Parent)
            if (current.Exists && (current.Attributes & FileAttributes.ReparsePoint) != 0)
                throw new InstallerException("安装路径不能包含目录链接。");
        return full.TrimEnd('\\', '/');
    }

    private static readonly string[] UserFolders = { "Zeluna.exe.WebView2", "Zeluna.user-data", "userdata" };

    private static void Install(string target, bool simulateFailure = false, int? waitPid = null, bool createDesktopShortcut = true, Action<string> report = null)
    {
        if (waitPid.HasValue)
        {
            if (report != null) report("正在等待旧版本退出…");
            WaitForProcessExit(waitPid.Value, target);
        }
        EnsureApplicationClosed(target);
        bool upgrade = Directory.Exists(target) && Directory.EnumerateFileSystemEntries(target).Any();
        if (upgrade)
        {
            var previous = CheckProgram(target);
            if (new Version(previous.Version.Replace('+', '.')) > new Version(_metadata.Version.Replace('+', '.')))
                throw new InstallerException("已安装较新版本。请使用回滚按钮恢复上一版。");
        }
        var stage = target + ".staging-" + Guid.NewGuid().ToString("N");
        var backup = target + ".rollback-" + Guid.NewGuid().ToString("N");
        Directory.CreateDirectory(stage);
        try
        {
            if (report != null) report("正在解压与切换文件…");
            ExtractPayload(stage);
            CheckProgram(stage);
            var marker = new {
                schema = "zeluna-windows-installation-v1", product = ProductName,
                version = _metadata.Version, commit = _metadata.Commit,
                rollback = upgrade ? Path.GetFileName(backup) : ""
            };
            using (var output = new FileStream(Path.Combine(stage, InstallationMarkerName), FileMode.CreateNew))
            using (var writer = new StreamWriter(output, new UTF8Encoding(false)))
                writer.WriteLine(Json.Serialize(marker));
            Swap(target, stage, backup, simulateFailure);
            if (upgrade) CleanupSiblingArtifacts(target, backup);
            if (!_testMode)
            {
                InstallUninstaller(target);
                RegisterUninstall(target);
                CreateShortcut(target, false);
                if (createDesktopShortcut) CreateShortcut(target, true);
            }
        }
        finally
        {
            // Only a newly extracted stage, never a live or previous installation.
            if (Directory.Exists(stage) && !UserFolders.Any(n => Directory.Exists(Path.Combine(stage, n))))
                Directory.Delete(stage, true);
        }
    }

    private static void WaitForProcessExit(int pid, string target)
    {
        ValidateWaitPid(pid, target);
        try
        {
            using (var process = Process.GetProcessById(pid))
            {
                if (!process.WaitForExit(15000))
                    throw new InstallerException("Zeluna 仍在运行，请关闭后重试安装。");
            }
        }
        catch (ArgumentException) { }
    }

    private static void CreateShortcut(string target, bool desktop)
    {
        var root = desktop
            ? Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory)
            : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "Microsoft\\Windows\\Start Menu\\Programs");
        Directory.CreateDirectory(root);
        var shortcut = Path.Combine(root, ProductName + ".lnk");
        object shell = null;
        object link = null;
        try
        {
            shell = Activator.CreateInstance(Type.GetTypeFromProgID("WScript.Shell"));
            link = shell.GetType().InvokeMember("CreateShortcut", System.Reflection.BindingFlags.InvokeMethod, null, shell, new object[] { shortcut });
            link.GetType().InvokeMember("TargetPath", System.Reflection.BindingFlags.SetProperty, null, link, new object[] { Path.Combine(target, "Zeluna.exe") });
            link.GetType().InvokeMember("WorkingDirectory", System.Reflection.BindingFlags.SetProperty, null, link, new object[] { target });
            link.GetType().InvokeMember("IconLocation", System.Reflection.BindingFlags.SetProperty, null, link, new object[] { Path.Combine(target, "Zeluna.exe") + ",0" });
            link.GetType().InvokeMember("Save", System.Reflection.BindingFlags.InvokeMethod, null, link, null);
        }
        finally
        {
            if (link != null && System.Runtime.InteropServices.Marshal.IsComObject(link))
                System.Runtime.InteropServices.Marshal.ReleaseComObject(link);
            if (shell != null && System.Runtime.InteropServices.Marshal.IsComObject(shell))
                System.Runtime.InteropServices.Marshal.ReleaseComObject(shell);
        }
    }

    private static void RegisterUninstall(string target)
    {
        using (var key = Registry.CurrentUser.CreateSubKey(@"Software\Microsoft\Windows\CurrentVersion\Uninstall\Zeluna"))
        {
            key.SetValue("DisplayName", ProductName);
            key.SetValue("DisplayVersion", "v" + _metadata.Version.Split('+')[0]);
            key.SetValue("Publisher", ProductName);
            key.SetValue("InstallLocation", target);
            key.SetValue("DisplayIcon", Path.Combine(target, "Zeluna.exe"));
            var command = Path.Combine(target, "Zeluna-uninstall.cmd");
            key.SetValue("UninstallString", "cmd.exe /c \"\"" + command + "\" /uninstall \"" + target + "\"\"");
            key.SetValue("NoModify", 1, RegistryValueKind.DWord);
            key.SetValue("NoRepair", 1, RegistryValueKind.DWord);
        }
    }

    private static void InstallUninstaller(string target)
    {
        var destination = Path.Combine(target, "Zeluna-uninstall.cmd");
        var script = "@echo off\r\n" +
            "if /I not \"%~1\"==\"/uninstall\" exit /b 2\r\n" +
            "set \"ZELUNA_ROOT=%~dp0\"\r\n" +
            "powershell.exe -NoProfile -ExecutionPolicy Bypass -Command \"$root=[IO.Path]::GetFullPath($args[0]).TrimEnd('\\','/'); $exe=Join-Path $root 'Zeluna.exe'; if (Get-Process -Name 'Zeluna' -ErrorAction SilentlyContinue | Where-Object { try { $_.MainModule.FileName -ieq $exe } catch { $true } }) { Write-Error 'Zeluna is running.'; exit 1 }; Remove-Item -LiteralPath (Join-Path ([Environment]::GetFolderPath('Desktop')) 'Zeluna.lnk') -Force -ErrorAction SilentlyContinue; Remove-Item -LiteralPath (Join-Path ([Environment]::GetFolderPath('ApplicationData')) 'Microsoft\\Windows\\Start Menu\\Programs\\Zeluna.lnk') -Force -ErrorAction SilentlyContinue; Get-ChildItem -LiteralPath $root -Force | Where-Object { $_.Name -notin @('Zeluna.exe.WebView2','Zeluna.user-data','userdata') } | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue; Remove-Item -LiteralPath 'HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\Zeluna' -Recurse -Force -ErrorAction SilentlyContinue; if (-not (Get-ChildItem -LiteralPath $root -Force -ErrorAction SilentlyContinue)) { Remove-Item -LiteralPath $root -Force -ErrorAction SilentlyContinue }\" \"%ZELUNA_ROOT%\"\r\n";
        File.WriteAllText(destination, script, Encoding.ASCII);
    }

    private static void Uninstall(string target)
    {
        EnsureApplicationClosed(target);
        foreach (var path in new[] {
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory), ProductName + ".lnk"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "Microsoft\\Windows\\Start Menu\\Programs", ProductName + ".lnk")
        }) if (File.Exists(path)) File.Delete(path);
        Registry.CurrentUser.DeleteSubKeyTree(@"Software\Microsoft\Windows\CurrentVersion\Uninstall\Zeluna", false);
        if (Directory.Exists(target))
        {
            foreach (var entry in Directory.EnumerateFileSystemEntries(target))
            {
                var name = Path.GetFileName(entry);
                if (UserFolders.Contains(name, StringComparer.OrdinalIgnoreCase)) continue;
                if (Directory.Exists(entry)) Directory.Delete(entry, true);
                else if (File.Exists(entry)) File.Delete(entry);
            }
            if (!Directory.EnumerateFileSystemEntries(target).Any())
            {
                Directory.Delete(target, false);
            }
        }
    }

    private static void Rollback(string target)
    {
        var backup = FindLatestRollback(target);
        if (backup == null) throw new InstallerException("没有可用的 Zeluna 回滚版本。");
        Swap(target, backup, target + ".replaced-" + Guid.NewGuid().ToString("N"), false);
        CleanupSiblingArtifacts(target, null);
    }

    private static void CleanupSiblingArtifacts(string target, string preserve)
    {
        var parent = Directory.GetParent(target);
        if (parent == null || !parent.Exists) return;
        var prefix = Path.GetFileName(target) + ".";
        foreach (var path in Directory.GetDirectories(parent.FullName))
        {
            var name = Path.GetFileName(path);
            if ((!name.StartsWith(prefix + "rollback-", StringComparison.OrdinalIgnoreCase) &&
                 !name.StartsWith(prefix + "replaced-", StringComparison.OrdinalIgnoreCase)) ||
                (preserve != null && path.Equals(preserve, StringComparison.OrdinalIgnoreCase)))
                continue;
            var info = new DirectoryInfo(path);
            if ((info.Attributes & FileAttributes.ReparsePoint) != 0) continue;
            Directory.Delete(path, true);
        }
    }

    // All moves are between siblings on the same volume. The marker travels
    // with its original program, so rollback preserves the old version and SHA.
    private static void Swap(string target, string next, string backup, bool simulateFailure)
    {
        // Older clients may pass down the install directory as the working
        // directory. Windows keeps it locked even after that client exits.
        // All swap paths are absolute by now, including for manual rollback.
        Directory.SetCurrentDirectory(Environment.SystemDirectory);
        EnsureApplicationClosed(target);
        if (!Directory.Exists(target)) { Directory.Move(next, target); return; }
        // A user may choose a directory that was created in advance. Treat an
        // empty directory as a first install so it never becomes an orphaned
        // rollback directory with no marker pointing to it.
        if (!Directory.EnumerateFileSystemEntries(target).Any())
        {
            Directory.Delete(target);
            Directory.Move(next, target);
            return;
        }
        var moved = new Stack<string>();
        Directory.Move(target, backup);
        try
        {
            foreach (var name in UserFolders)
            {
                var from = Path.Combine(backup, name);
                if (!Directory.Exists(from)) continue;
                NormalizeTarget(from);
                Directory.Move(from, Path.Combine(next, name));
                moved.Push(name);
            }
#if INSTALLER_TEST
            if (simulateFailure) throw new IOException("Simulated activation failure");
#endif
            Directory.Move(next, target);
        }
        catch
        {
            try
            {
                foreach (var name in moved)
                    Directory.Move(Path.Combine(next, name), Path.Combine(backup, name));
            }
            finally { Directory.Move(backup, target); }
            throw;
        }
    }

    private static void EnsureApplicationClosed(string target)
    {
        var executable = Path.Combine(target, "Zeluna.exe");
        foreach (var process in Process.GetProcessesByName("Zeluna"))
        {
            try
            {
                var path = process.MainModule == null ? null : process.MainModule.FileName;
                if (path != null && path.Equals(executable, StringComparison.OrdinalIgnoreCase))
                {
                    throw new InstallerException("请先关闭正在运行的 Zeluna，再继续安装或回滚。");
                }
            }
            catch (System.ComponentModel.Win32Exception)
            {
                throw new InstallerException("无法确认 Zeluna 是否正在运行，请先关闭应用后重试。");
            }
            finally
            {
                process.Dispose();
            }
        }
    }

    private static Dictionary<string, object> ReadFile(string path)
    {
        if (!File.Exists(path) || new FileInfo(path).Length > 65536 ||
            (File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0)
            throw new InstallerException("目录缺少有效的 Zeluna 版本信息，请选择空目录或已有安装目录。");
        return Json.Deserialize<Dictionary<string, object>>(File.ReadAllText(path));
    }

    private static PayloadMetadata CheckProgram(string path)
    {
        NormalizeTarget(path);
        foreach (var file in new[] { "Zeluna.exe", "flutter_windows.dll", @"data\app.so" })
            if (!File.Exists(Path.Combine(path, file)))
                throw new InstallerException("请选择空目录或完整的 Zeluna 安装目录。");
        var meta = PayloadMetadata.FromJson(ReadFile(Path.Combine(path, PayloadMetadataName)));
        var marker = Path.Combine(path, InstallationMarkerName);
        if (File.Exists(marker))
        {
            var info = ReadFile(marker);
            if (Required(info, "schema") != "zeluna-windows-installation-v1" ||
                Required(info, "product") != ProductName || Required(info, "version") != meta.Version ||
                Required(info, "commit") != meta.Commit)
                throw new InstallerException("安装记录与程序版本不匹配。");
        }
        return meta;
    }

    private static string FindLatestRollback(string target)
    {
        var marker = Path.Combine(target, InstallationMarkerName);
        if (!File.Exists(marker)) return null;
        CheckProgram(target);
        var name = ReadFile(marker)["rollback"] as string;
        var prefix = Path.GetFileName(target) + ".rollback-";
        Guid id;
        if (name == null || !name.StartsWith(prefix, StringComparison.OrdinalIgnoreCase) ||
            !Guid.TryParseExact(name.Substring(prefix.Length), "N", out id)) return null;
        var path = target + ".rollback-" + id.ToString("N");
        CheckProgram(path);
        return path;
    }

    private static void ExtractPayload(string stage)
    {
        var stagePrefix = Path.GetFullPath(stage).TrimEnd('\\', '/') + Path.DirectorySeparatorChar;
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        long extracted = 0;
        using (var archive = OpenPayloadArchive())
        {
            foreach (var entry in archive.Entries)
            {
                var relative = entry.FullName.Replace('/', '\\');
                if (String.IsNullOrEmpty(relative)) continue;
                if (relative.EndsWith("\\", StringComparison.Ordinal))
                {
                    relative = relative.TrimEnd('\\');
                    if (relative.Length == 0) continue;
                }
                if (Path.IsPathRooted(relative) || relative.Contains(":") || relative.StartsWith("\\", StringComparison.Ordinal))
                {
                    throw new InstallerException("安装器内置程序包包含无效路径。");
                }
                var parts = relative.Split('\\');
                if (parts.Any(p => p.Length == 0 || p.EndsWith(".") || p.EndsWith(" ") ||
                    p.EndsWith(".WebView2", StringComparison.OrdinalIgnoreCase)) ||
                    UserFolders.Contains(parts[0], StringComparer.OrdinalIgnoreCase))
                    throw new InstallerException("程序包路径无效或包含用户数据。");
                var destination = Path.GetFullPath(Path.Combine(stage, relative));
                if (!destination.StartsWith(stagePrefix, StringComparison.OrdinalIgnoreCase) || !seen.Add(relative))
                {
                    throw new InstallerException("安装器内置程序包包含路径穿越或重复文件。");
                }
                if (entry.FullName.EndsWith("/", StringComparison.Ordinal))
                {
                    Directory.CreateDirectory(destination);
                    continue;
                }

                var directory = Path.GetDirectoryName(destination);
                if (String.IsNullOrEmpty(directory)) throw new InstallerException("安装器内置程序包目录无效。");
                Directory.CreateDirectory(directory);
                using (var input = entry.Open())
                using (var output = new FileStream(destination, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                {
                    var buffer = new byte[81920];
                    int read;
                    while ((read = input.Read(buffer, 0, buffer.Length)) > 0)
                    {
                        extracted += read;
                        if (extracted > MaximumPayloadBytes)
                        {
                            throw new InstallerException("安装器内置程序包过大。");
                        }
                        output.Write(buffer, 0, read);
                    }
                }

            }
        }
    }

    private static string ToLowerHex(byte[] bytes)
    {
        return BitConverter.ToString(bytes).Replace("-", String.Empty).ToLowerInvariant();
    }

    private sealed class InstallerMetadata
    {
        public string Version;
        public string Commit;
        public string PayloadSha256;

        public static InstallerMetadata FromJson(Dictionary<string, object> raw)
        {
            var value = new InstallerMetadata
            {
                Version = Required(raw, "version"),
                Commit = Required(raw, "commit"),
                PayloadSha256 = Required(raw, "payload_sha256"),
            };
            if (!System.Text.RegularExpressions.Regex.IsMatch(value.Version, "^[0-9]+\\.[0-9]+\\.[0-9]+\\+[0-9]+$"))
                throw new InstallerException("安装器版本元数据无效。");
            if (!System.Text.RegularExpressions.Regex.IsMatch(value.Commit, "^[0-9a-fA-F]{40}$"))
                throw new InstallerException("安装器 Git 来源元数据无效。");
            if (!System.Text.RegularExpressions.Regex.IsMatch(value.PayloadSha256, "^[0-9a-fA-F]{64}$"))
                throw new InstallerException("安装器程序包校验元数据无效。");
            return value;
        }
    }

    private sealed class PayloadMetadata
    {
        public string Version;
        public string Commit;

        public static PayloadMetadata FromJson(Dictionary<string, object> raw)
        {
            if (Required(raw, "schema") != "zeluna-windows-package-v1" || Required(raw, "product") != ProductName)
                throw new InstallerException("程序包来源无效。");
            var value = new PayloadMetadata
            {
                Version = Required(raw, "version"),
                Commit = Required(raw, "commit"),
            };
            return value;
        }
    }

    private static string Required(Dictionary<string, object> raw, string name)
    {
        object value;
        if (!raw.TryGetValue(name, out value) || !(value is string) || String.IsNullOrWhiteSpace((string)value))
            throw new InstallerException("安装器元数据缺少 " + name + "。");
        return (string)value;
    }

    private sealed class InstallerException : Exception
    {
        public InstallerException(string message) : base(message) { }
    }

    private static void LaunchInstalledAndVerify(string target)
    {
        var process = Process.Start(new ProcessStartInfo(Path.Combine(target, "Zeluna.exe"))
        {
            WorkingDirectory = target,
            UseShellExecute = true,
        });
        if (process == null) throw new InstallerException("无法启动新版本 Zeluna。");
        using (process)
        {
            if (!process.WaitForExit(15000)) return;
            // A clean user close during the first-run window is a successful
            // launch. Only a non-zero exit is evidence of a startup crash.
            if (process.ExitCode == 0) return;
            var rollback = FindLatestRollback(target);
            if (rollback != null)
            {
                Rollback(target);
                throw new InstallerException("新版本启动失败，已自动恢复上一版本。");
            }
            throw new InstallerException("新版本启动失败，请重新安装。");
        }
    }

    private sealed class InstallerForm : Form
    {

        private readonly TextBox _target;
        private readonly Button _browse;
        private readonly CheckBox _launch;
        private readonly Button _install;
        private readonly Button _cancel;
        private readonly Button _rollback;
        private readonly CheckBox _desktopShortcut;
        private readonly ProgressBar _progress;
        private readonly Label _status;
        private readonly int? _waitPid;

        public InstallerForm(InstallerMetadata version, string initialTarget, int? waitPid)
        {
            _waitPid = waitPid;
            Font = new Font("Microsoft YaHei UI", 9);
            Text = ProductName + " 安装器";
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = false;
            StartPosition = FormStartPosition.CenterScreen;
            ClientSize = new Size(540, 300);

            var title = new Label
            {
                AutoSize = true,
                Font = new Font(Font, FontStyle.Bold),
                Location = new Point(24, 20),
                Text = ProductName + " " + "v" + version.Version.Split('+')[0],
            };
            Controls.Add(title);

            var description = new Label
            {
                AutoSize = false,
                Location = new Point(24, 52),
                Size = new Size(490, 42),
                Text = "选择安装目录。更新只替换程序文件，账号、收藏、历史、下载和设置保存在用户数据目录，不会被删除。",
            };
            Controls.Add(description);

            var targetLabel = new Label
            {
                AutoSize = true,
                Location = new Point(24, 112),
                Text = "安装目录",
            };
            Controls.Add(targetLabel);

            _target = new TextBox
            {
                Location = new Point(24, 134),
                Size = new Size(390, 23),
                Text = initialTarget ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programs", ProductName),
            };
            Controls.Add(_target);

            _browse = new Button
            {
                Location = new Point(424, 133),
                Size = new Size(90, 25),
                Text = "浏览...",
            };
            _browse.Click += Browse;
            Controls.Add(_browse);

            _launch = new CheckBox
            {
                AutoSize = true,
                Location = new Point(24, 174),
                Text = "安装完成后启动 Zeluna",
                Checked = true,
            };
            Controls.Add(_launch);

            _desktopShortcut = new CheckBox
            {
                AutoSize = true,
                Location = new Point(250, 174),
                Text = "创建桌面快捷方式",
                Checked = true,
            };
            Controls.Add(_desktopShortcut);

            _status = new Label
            {
                AutoSize = false,
                Location = new Point(24, 205),
                Size = new Size(490, 20),
                Visible = false,
            };
            Controls.Add(_status);
            _progress = new ProgressBar
            {
                Location = new Point(24, 228),
                Size = new Size(490, 14),
                Style = ProgressBarStyle.Marquee,
                Visible = false,
            };
            Controls.Add(_progress);

            _rollback = new Button
            {
                Location = new Point(24, 263),
                Size = new Size(105, 28),
                Text = "回滚上一版本",
                Visible = false,
            };
            _rollback.Click += RollbackClicked;
            Controls.Add(_rollback);

            _install = new Button
            {
                Location = new Point(334, 263),
                Size = new Size(85, 28),
                Text = "安装",
                DialogResult = DialogResult.None,
            };
            _install.Click += InstallClicked;
            Controls.Add(_install);

            _cancel = new Button
            {
                Location = new Point(429, 263),
                Size = new Size(85, 28),
                Text = "取消",
                DialogResult = DialogResult.Cancel,
            };
            Controls.Add(_cancel);
            AcceptButton = _install;
            CancelButton = _cancel;
            _target.TextChanged += delegate { RefreshRollbackState(); };
            Shown += delegate { RefreshRollbackState(); };
        }

        private void Browse(object sender, EventArgs args)
        {
            using (var dialog = new FolderBrowserDialog())
            {
                dialog.Description = "选择 Zeluna 安装目录";
                dialog.SelectedPath = _target.Text;
                if (dialog.ShowDialog(this) == DialogResult.OK) _target.Text = dialog.SelectedPath;
            }
        }

        private void InstallClicked(object sender, EventArgs args)
        {
            try
            {
                var target = NormalizeTarget(_target.Text);
                // Keep a relative selection stable on retry after Swap changes directory.
                _target.Text = target;
                var createDesktop = _desktopShortcut.Checked;
                var launch = _launch.Checked;
                BeginOperation("正在校验安装包…", () =>
                {
                    Install(target, false, _waitPid, createDesktop, SetStatus);
                    if (launch)
                    {
                        SetStatus("正在启动新版本检查…");
                        LaunchInstalledAndVerify(target);
                    }
                }, "Zeluna 已安装完成。", "安装失败");
            }
            catch (Exception error)
            {
                _install.Enabled = true;
                RefreshRollbackState();
                MessageBox.Show(this, error.Message, ProductName + " 安装失败", MessageBoxButtons.OK, MessageBoxIcon.Error);
            }
        }

        private void RollbackClicked(object sender, EventArgs args)
        {
            try
            {
                var target = NormalizeTarget(_target.Text);
                _target.Text = target;
                if (MessageBox.Show(this, "将恢复上一版本程序文件，用户数据不会删除。继续吗？", ProductName, MessageBoxButtons.YesNo, MessageBoxIcon.Question) != DialogResult.Yes) return;
                BeginOperation("正在回滚程序文件…", () => Rollback(target), "已回滚到上一版本。", "回滚失败");
            }
            catch (Exception error)
            {
                _install.Enabled = true;
                RefreshRollbackState();
                MessageBox.Show(this, error.Message, ProductName + " 回滚失败", MessageBoxButtons.OK, MessageBoxIcon.Error);
            }
        }

        private void BeginOperation(string status, Action action, string success, string failure)
        {
            _install.Enabled = false;
            _cancel.Enabled = false;
            _browse.Enabled = false;
            _rollback.Enabled = false;
            _target.Enabled = false;
            _desktopShortcut.Enabled = false;
            _launch.Enabled = false;
            _progress.Visible = true;
            _status.Visible = true;
            _status.Text = status;
            Task.Run(action).ContinueWith(task =>
            {
                if (IsDisposed) return;
                BeginInvoke((Action)(() =>
                {
                    _progress.Visible = false;
                    _status.Visible = false;
                    if (task.IsFaulted)
                    {
                        _install.Enabled = true;
                        _cancel.Enabled = true;
                        _browse.Enabled = true;
                        _target.Enabled = true;
                        _desktopShortcut.Enabled = true;
                        _launch.Enabled = true;
                        RefreshRollbackState();
                        var error = task.Exception == null ? null : task.Exception.GetBaseException();
                        var message = error == null ? "发生未知错误。" : error.Message;
                        // ERROR_SHARING_VIOLATION / ERROR_LOCK_VIOLATION from another process.
                        if (error is IOException && (error.HResult == unchecked((int)0x80070020) ||
                                                     error.HResult == unchecked((int)0x80070021)))
                            message = "安装目录或其中的文件仍被占用。请退出 Zeluna，关闭正在使用该目录的程序或终端，然后重试。";
                        MessageBox.Show(this, message, ProductName + " " + failure, MessageBoxButtons.OK, MessageBoxIcon.Error);
                    }
                    else
                    {
                        MessageBox.Show(this, success, ProductName, MessageBoxButtons.OK, MessageBoxIcon.Information);
                        Close();
                    }
                }));
            }, TaskScheduler.Default);
        }

        private void SetStatus(string status)
        {
            if (IsDisposed) return;
            BeginInvoke((Action)(() => { if (!IsDisposed) _status.Text = status; }));
        }

        private void RefreshRollbackState()
        {
            try
            {
                var target = NormalizeTarget(_target.Text);
                _rollback.Enabled = true;
                _rollback.Visible = Directory.Exists(target) && FindLatestRollback(target) != null;
            }
            catch
            {
                _rollback.Visible = false;
            }
        }
    }
}
