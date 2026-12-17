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

    [STAThread]
    private static int Main(string[] args)
    {
        var testMode = args.Length > 0 && args[0].StartsWith("/test-", StringComparison.OrdinalIgnoreCase);
        try
        {
            using (var mutex = new Mutex(false, @"Local\Zeluna.Setup.v1"))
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
        _metadata = ReadEmbeddedMetadata();
        VerifyEmbeddedPayload();

        if (args.Length == 0)
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.Run(new InstallerForm(_metadata, null));
            return 0;
        }
        if (args.Length == 2 && args[0].Equals("/target", StringComparison.OrdinalIgnoreCase))
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.Run(new InstallerForm(_metadata, NormalizeTarget(args[1])));
            return 0;
        }

#if INSTALLER_TEST
        if (args.Length == 2 && args[0] == "/test-failure")
        {
            Install(NormalizeTarget(args[1]), true);
            return 0;
        }
        if (args.Length == 2 && args[0].Equals("/test-install", StringComparison.OrdinalIgnoreCase))
        {
            Install(NormalizeTarget(args[1]));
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

    private static void Install(string target, bool simulateFailure = false)
    {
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
        }
        finally
        {
            // Only a newly extracted stage, never a live or previous installation.
            if (Directory.Exists(stage) && !UserFolders.Any(n => Directory.Exists(Path.Combine(stage, n))))
                Directory.Delete(stage, true);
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
        private readonly CheckBox _launch;
        private readonly Button _install;
        private readonly Button _rollback;

        public InstallerForm(InstallerMetadata version, string initialTarget)
        {
            Font = new Font("Microsoft YaHei UI", 9);
            Text = ProductName + " 安装器";
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = false;
            StartPosition = FormStartPosition.CenterScreen;
            ClientSize = new Size(540, 250);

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

            var browse = new Button
            {
                Location = new Point(424, 133),
                Size = new Size(90, 25),
                Text = "浏览...",
            };
            browse.Click += Browse;
            Controls.Add(browse);

            _launch = new CheckBox
            {
                AutoSize = true,
                Location = new Point(24, 174),
                Text = "安装完成后启动 Zeluna",
                Checked = true,
            };
            Controls.Add(_launch);

            _rollback = new Button
            {
                Location = new Point(24, 210),
                Size = new Size(105, 28),
                Text = "回滚上一版本",
                Visible = false,
            };
            _rollback.Click += RollbackClicked;
            Controls.Add(_rollback);

            _install = new Button
            {
                Location = new Point(334, 210),
                Size = new Size(85, 28),
                Text = "安装",
                DialogResult = DialogResult.None,
            };
            _install.Click += InstallClicked;
            Controls.Add(_install);

            var cancel = new Button
            {
                Location = new Point(429, 210),
                Size = new Size(85, 28),
                Text = "取消",
                DialogResult = DialogResult.Cancel,
            };
            Controls.Add(cancel);
            AcceptButton = _install;
            CancelButton = cancel;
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
                _install.Enabled = false;
                _rollback.Enabled = false;
                Install(target);
                if (_launch.Checked)
                {
                    LaunchInstalledAndVerify(target);
                }
                MessageBox.Show(this, "Zeluna 已安装完成。", ProductName, MessageBoxButtons.OK, MessageBoxIcon.Information);
                Close();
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
                if (MessageBox.Show(this, "将恢复上一版本程序文件，用户数据不会删除。继续吗？", ProductName, MessageBoxButtons.YesNo, MessageBoxIcon.Question) != DialogResult.Yes) return;
                _install.Enabled = false;
                _rollback.Enabled = false;
                Rollback(target);
                MessageBox.Show(this, "已回滚到上一版本。", ProductName, MessageBoxButtons.OK, MessageBoxIcon.Information);
                Close();
            }
            catch (Exception error)
            {
                _install.Enabled = true;
                RefreshRollbackState();
                MessageBox.Show(this, error.Message, ProductName + " 回滚失败", MessageBoxButtons.OK, MessageBoxIcon.Error);
            }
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
