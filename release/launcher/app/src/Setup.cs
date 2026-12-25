// First-run setup (TASK-197): a lone CoopModLauncher.exe, downloaded by itself, fetches
// and checks the rest of its release before anything else runs.
//
// When the exe's folder lacks what the window needs (ui\index.html and the two WebView2
// DLLs), Program starts this instead of the window. It does what install.ps1 does:
//   1. downloads SHA256SUMS.txt and its .sig for this exe's own version (tag vX.Y.Z) from
//      the pinned repo, and checks the signature with the release key built into the exe;
//   2. downloads the zip the signed list names for this version, checking its hash while
//      it streams to disk (Updater.DownloadOwn);
//   3. unpacks it with the self-update's bounded reader and checks every file against the
//      zip's manifest.json, version included (SelfUpdate.Unpack);
//   4. moves the files into %LOCALAPPDATA%\CoopModLauncher, never through a link, with the
//      exe last, so a launcher in place means the install is complete;
//   5. makes the Start menu and desktop shortcuts (never over a shortcut to another program)
//      and starts the installed launcher, after checking its hash once more against the
//      manifest hash it holds in memory, through a handle kept open until it has started.
// Nothing downloaded runs before all of that passes. Like install.ps1 (S197-3), it never
// starts a launcher that is already installed, nor makes shortcuts to one it didn't check:
// it says where to find it.
// Before the files move in, every path is checked for links, and files the release doesn't
// have are removed from it: code (.dll, .exe, ...) at the top of the folder, and anything in
// the release's own folders (ui\) (S197-8). The launcher's data there is left alone.
// It never touches WebView2: no type from that DLL is loaded on this path. Program.Main has
// already taken the exe's own folder off the DLL search path (S197-8).
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Reflection;
using System.Security.Cryptography;
using System.Threading;
using System.Windows.Forms;

namespace CoopLauncher
{
    internal static class Setup
    {
        public const string FolderName = AppInfo.DataFolderName;   // install.ps1's $FolderName

        [System.Runtime.InteropServices.DllImport("dwmapi.dll")]
        static extern int DwmSetWindowAttribute(IntPtr hWnd, int attr, ref int value, int size);

        // The setup window's bar (TASK-302): a dark track with a gold rim and a gold segment that
        // sweeps across while setup runs (it reports no percentage). Drawn by itself, so it
        // doesn't look like the grey default ProgressBar.
        sealed class GoldBar : Control
        {
            readonly System.Windows.Forms.Timer _timer = new System.Windows.Forms.Timer { Interval = 30 };
            int _pos;

            public GoldBar()
            {
                SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
                _timer.Tick += (s, e) => { _pos = (_pos + 6) % (Width + Width * 2 / 5); Invalidate(); };
                _timer.Start();
            }

            protected override void OnPaint(PaintEventArgs e)
            {
                var g = e.Graphics;
                g.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
                var r = new Rectangle(0, 0, Width - 1, Height - 1);
                using (var track = new SolidBrush(Color.FromArgb(10, 7, 5))) g.FillRectangle(track, r);
                int seg = Width * 2 / 5, x = _pos - seg;
                var fill = Rectangle.Intersect(new Rectangle(x, 1, seg, Height - 2), new Rectangle(1, 1, Width - 2, Height - 2));
                if (fill.Width > 0)
                    using (var gold = new System.Drawing.Drawing2D.LinearGradientBrush(new Rectangle(x, 0, seg, Height),
                        Color.FromArgb(233, 166, 60), Color.FromArgb(217, 98, 47), 0f))
                        g.FillRectangle(gold, fill);
                using (var rim = new Pen(Color.FromArgb(150, 233, 166, 60))) g.DrawRectangle(rim, r);
            }

            protected override void Dispose(bool disposing)
            {
                if (disposing) _timer.Dispose();
                base.Dispose(disposing);
            }
        }
        static readonly string[] Needs = { @"ui\index.html", "Microsoft.Web.WebView2.Core.dll", "WebView2Loader.dll" };

        public sealed class Result
        {
            public bool Installed;        // false: it was already installed; nothing was downloaded
            public string Exe;            // the installed launcher
            public string ExeSha;         // its hash from the checked manifest (null if already installed)
            public string Message;
            public bool RolledBack;       // the installed launcher's own repair rolled back an unfinished update first
            public bool Repaired;         // reinstalled over an install that failed its checks; started with --repaired
        }

        // ---------- what Main does (S257-4) ----------

        // A launcher started right after a repair. If its folder still fails the checks, it
        // stops with RepairFailedMessage instead of repairing (and downloading) again.
        public const string RepairedFlag = "--repaired";

        public enum Start { Window, Setup, RepairFailed }

        public static Start Decide(string dir, bool repaired, Func<string, bool> needed = null)
        {
            if (!(needed ?? Needed)(dir)) return Start.Window;
            return repaired ? Start.RepairFailed : Start.Setup;
        }

        public static string RepairFailedMessage(string dir)
        {
            string exe = Path.Combine(dir, SelfUpdate.ExeName);
            return AppInfo.DisplayName + " repaired its files, but they still don't match this version, so it stopped instead of downloading them again. " +
                "Something on this PC may be changing or blocking them, an antivirus for example. Details are in " + AppInfo.LogPath + ".\n\n" +
                "To reinstall: delete " + exe + " (your settings stay), then run the one-line install or a downloaded " + SelfUpdate.ExeName + " again.";
        }

        // S257-5: with update checks off the launcher makes no request to GitHub unasked, so
        // the installed launcher asks before a repair downloads its release again.
        public static bool AskBeforeRepair(string selfDir, string dataDir, LauncherConfig cfg)
        {
            bool self = string.Equals(Path.GetFullPath(selfDir).TrimEnd('\\'), Path.GetFullPath(dataDir).TrimEnd('\\'), StringComparison.OrdinalIgnoreCase);
            return self && !cfg.checkUpdates;
        }

        // True when dir lacks a file the launcher window needs, or when a WebView2 DLL there is
        // not the one this build shipped (S257-1): the window loads both from the exe's folder,
        // and a lone exe's folder is usually Downloads, where an unzipped archive can drop
        // look-alikes. Setup then runs instead, and never loads them.
        // The same holds for ui\ (S257-3): the page gets the full bridge, so the window opens
        // only when ui\ holds exactly the files this build shipped (BuildInfo.UiPins), byte
        // for byte, and nothing else.
        public static bool Needed(string dir)
        {
            return Needed(dir, BuildInfo.WebView2CoreSha256, BuildInfo.WebView2LoaderSha256, BuildInfo.UiPins);
        }

        public static bool Needed(string dir, string coreSha, string loaderSha, string[] uiPins)
        {
            foreach (var n in Needs)
                if (!File.Exists(Path.Combine(dir, n))) return true;
            return !HashIs(Path.Combine(dir, "Microsoft.Web.WebView2.Core.dll"), coreSha)
                || !HashIs(Path.Combine(dir, "WebView2Loader.dll"), loaderSha)
                || !UiMatches(Path.Combine(dir, "ui"), uiPins);
        }

        // uiPins: "ui/<path>" and SHA-256 pairs, as build.ps1 writes them.
        static bool UiMatches(string uiDir, string[] uiPins)
        {
            if (uiPins == null || uiPins.Length == 0 || uiPins.Length % 2 != 0) return false;
            var want = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            for (int i = 0; i < uiPins.Length; i += 2) want[uiPins[i]] = uiPins[i + 1];
            try
            {
                string full = Path.GetFullPath(uiDir).TrimEnd('\\');
                string[] have = Directory.GetFiles(full, "*", SearchOption.AllDirectories);
                if (have.Length != want.Count) return false;
                foreach (var f in have)
                {
                    string sha;
                    string rel = "ui/" + f.Substring(full.Length + 1).Replace('\\', '/');
                    if (!want.TryGetValue(rel, out sha) || !HashIs(f, sha)) return false;
                }
                return true;
            }
            catch (IOException) { return false; }
            catch (UnauthorizedAccessException) { return false; }
        }

        static bool HashIs(string path, string want)
        {
            if (want == null) return false;
            try { return string.Equals(ModInstaller.FileSha256(path), want, StringComparison.OrdinalIgnoreCase); }
            catch (IOException) { return false; }
            catch (UnauthorizedAccessException) { return false; }
        }

        // ---------- the work (no window; the tests call this) ----------

        // root: the install folder (must be named CoopModLauncher). selfDir: the folder this exe
        // runs from. shortcutDir: null for the real Start menu and desktop, else a test folder.
        // needed: the pin check for an installed folder (Needed; the tests pass their own pins).
        //
        // Repair (TASK-257): an install whose folder fails the pins is reinstalled over, through
        // the same signed download, manifest and link checks, keeping the launcher's data. The
        // installed launcher repairs itself when it starts and finds its own folder failing (it
        // runs setup from Main). The lone exe repairs an install of its own version that fails
        // its pins; another version is left for that launcher to repair itself. The installed
        // exe is kept when it is the release's own file, and is never replaced while it runs.
        public static Result Install(Updater u, string root, string selfDir, string shortcutDir, Action<string> say, Func<string, bool> needed = null)
        {
            root = Path.GetFullPath(root).TrimEnd('\\');
            if (!Path.IsPathRooted(root) || !string.Equals(Path.GetFileName(root), FolderName, StringComparison.Ordinal))
                throw new InvalidOperationException("The install folder must be named " + FolderName + ".");
            if (Directory.Exists(root) && SelfUpdate.IsReparse(root)) throw new InvalidOperationException(root + " is a link; not installing into it.");
            string exe = Path.Combine(root, SelfUpdate.ExeName);
            string ver = AppInfo.Version;
            bool self = string.Equals(Path.GetFullPath(selfDir).TrimEnd('\\'), root, StringComparison.OrdinalIgnoreCase);
            bool repair = false;
            if (self)
            {
                if (!File.Exists(exe))
                    throw new InvalidOperationException("This launcher's own folder (" + root + ") is missing files. Run the one-line install again, or download " + SelfUpdate.ExeName + " from the Releases page and run it.");
                if (SelfUpdate.HasJournal(root))
                {
                    // An update that didn't finish is rolled back first, as the window's start would.
                    string left = SelfUpdate.OnStart(root, root, DateTime.UtcNow, false);
                    if (left == "busy") throw new InvalidOperationException("The launcher is finishing an update. Start it again in a minute.");
                    if (left == "rolled back")
                        return new Result { Installed = false, RolledBack = true, Exe = exe, Message = "An unfinished update was rolled back." };
                }
                repair = true;
            }
            else if (File.Exists(exe))
            {
                string have = FileVersionInfo.GetVersionInfo(exe).FileVersion;
                if (have != ver + ".0" || SelfUpdate.HasJournal(root) || !(needed ?? Needed)(root))
                {
                    // Not checked here, so no shortcut is made for it.
                    return new Result { Installed = false, Exe = exe, Message = AppInfo.DisplayName + " is already installed (version " + (have ?? "unknown") +
                        "). Start it from the '" + AppInfo.DisplayName + "' shortcut in your Start menu or on your desktop, or run " + exe + ". It repairs itself if its files were changed." };
                }
                repair = true;
            }

            Directory.CreateDirectory(root);
            if (SelfUpdate.IsReparse(root)) throw new InvalidOperationException(root + " is a link; not installing into it.");
            string dl = Path.Combine(root, ".download-" + ver), stage = Path.Combine(root, ".install-" + ver);
            bool moved = false;
            try
            {
                string doing = repair ? "Repairing " + AppInfo.DisplayName + " " + ver + ": " : "";
                if (repair) Log.Info("setup: " + root + " fails its checks; repairing " + ver);
                say(doing + "Checking the release signature and downloading...");
                string zipSha;
                string zip = u.DownloadOwn(dl, out zipSha);
                say(doing + "Unpacking and checking every file...");
                ReleaseManifest man;
                try { man = SelfUpdate.Unpack(zip, zipSha, ver, stage, root); }
                catch (Exception ex) { throw new InvalidOperationException("The release didn't unpack cleanly (" + ex.Message + "). Nothing was " + (repair ? "changed." : "installed.")); }
                // A repair keeps the installed exe when it is the release's own file (it may be
                // the one running). The installed launcher that isn't can't repair itself.
                bool keepExe = false;
                if (repair)
                {
                    SelfUpdate.CheckNoLinks(root, SelfUpdate.ExeName);
                    keepExe = string.Equals(ModInstaller.FileSha256(exe), man.Files[SelfUpdate.ExeName], StringComparison.OrdinalIgnoreCase);
                    if (self && !keepExe)
                        throw new InvalidOperationException(exe + " isn't the release's own copy of version " + ver + ", so it can't repair itself. Nothing was changed. " +
                            "Close it, delete " + exe + " (your settings stay), then run the one-line install or a downloaded " + SelfUpdate.ExeName + " again.");
                }
                say(repair ? doing + "Putting the release's files back..." : "Installing...");
                var order = new List<string>();
                foreach (var rel in man.Files.Keys) if (!string.Equals(rel, SelfUpdate.ExeName, StringComparison.OrdinalIgnoreCase)) order.Add(rel);
                order.Sort(StringComparer.OrdinalIgnoreCase);
                order.Add(ReleaseManifest.Name);
                if (!keepExe) order.Add(SelfUpdate.ExeName);
                // Every path first, so a link stops the install before anything has moved.
                foreach (var rel in order) SelfUpdate.CheckNoLinks(root, rel);
                RemoveStrays(root, man);
                foreach (var rel in order)
                {
                    string from = Path.Combine(stage, rel.Replace('/', '\\')), to = Path.Combine(root, rel.Replace('/', '\\'));
                    SelfUpdate.CheckNoLinks(root, rel);
                    Directory.CreateDirectory(Path.GetDirectoryName(to));
                    SelfUpdate.CheckNoLinks(root, rel);
                    moved = true;
                    if (File.Exists(to))
                    {
                        File.SetAttributes(to, FileAttributes.Normal);
                        File.Delete(to);
                    }
                    File.Move(from, to);
                }
                var skipped = MakeShortcuts(exe, root, shortcutDir);
                Log.Info("setup: " + (repair ? "repaired " : "installed ") + ver + " in " + root);
                string note = skipped.Count == 0 ? "" : " A shortcut named '" + AppInfo.DisplayName + "' already exists for another program (" +
                    string.Join(", ", skipped) + "), so it was left as it is. The launcher is " + exe + ".";
                return new Result { Installed = true, Exe = exe, ExeSha = man.Files[SelfUpdate.ExeName], Repaired = repair, Message = (repair ? "Repaired." : "Installed.") + note };
            }
            catch (Exception ex)
            {
                Log.Info("setup failed: " + ex.Message);
                string msg = ex is InvalidOperationException ? ex.Message : "Something went wrong: " + ex.Message;
                if (moved) msg += " The install stopped part way, so the launcher isn't complete. Run this file again to finish it.";
                throw new InvalidOperationException(msg);
            }
            finally
            {
                try { SelfUpdate.DeleteTree(dl); } catch (Exception) { }
                try { SelfUpdate.DeleteTree(stage); } catch (Exception) { }
            }
        }

        // Starts the launcher setup installed, if it is still the file the manifest named. The
        // exe is hashed through a handle that shares neither write nor delete, kept open until
        // it has started, so the file that starts is the file that was hashed.
        public static void StartInstalled(Result r)
        {
            string changed = "The installed launcher changed before it could start. Start it from the '" + AppInfo.DisplayName + "' shortcut.";
            if (r.ExeSha == null) throw new InvalidOperationException(changed);
            FileStream held;
            try { held = new FileStream(r.Exe, FileMode.Open, FileAccess.Read, FileShare.Read); }
            catch (IOException) { throw new InvalidOperationException(changed); }
            catch (UnauthorizedAccessException) { throw new InvalidOperationException(changed); }
            using (held)
            {
                string sha;
                using (var h = SHA256.Create()) sha = BitConverter.ToString(h.ComputeHash(held)).Replace("-", "");
                if (!string.Equals(sha, r.ExeSha, StringComparison.OrdinalIgnoreCase)) throw new InvalidOperationException(changed);
                Process.Start(new ProcessStartInfo(r.Exe, r.Repaired ? RepairedFlag : "") { UseShellExecute = false, WorkingDirectory = Path.GetDirectoryName(r.Exe) }).Dispose();
            }
        }

        // ---------- files the release doesn't have (S197-8) ----------

        // Loadable code by extension. The launcher never writes such a file at the top of its
        // folder itself (its data: launcher.json and .log, update.json, changelog-latest.md,
        // art\, webview\, updates\, the .update-/.old-/.failed- names).
        static readonly string[] CodeExts = { ".dll", ".exe", ".config", ".manifest", ".local", ".winmd" };

        static void RemoveStrays(string root, ReleaseManifest man)
        {
            var keep = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { ReleaseManifest.Name };
            var owned = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (var rel in man.Files.Keys)
            {
                keep.Add(rel.Replace('/', '\\'));
                int slash = rel.IndexOf('/');
                if (slash > 0) owned.Add(rel.Substring(0, slash));
            }
            foreach (var f in Directory.GetFiles(root))
                if (!keep.Contains(Path.GetFileName(f)) && Array.IndexOf(CodeExts, Path.GetExtension(f).ToLowerInvariant()) >= 0) RemoveStray(root, f);
            foreach (var top in owned) RemoveStraysIn(root, Path.Combine(root, top), keep);
        }

        // A folder the release owns: every file in it must be one of the release's.
        static void RemoveStraysIn(string root, string dir, HashSet<string> keep)
        {
            if (!Directory.Exists(dir)) return;
            if (SelfUpdate.IsReparse(dir)) throw new InvalidOperationException(dir + " is a link; not installing into it.");
            foreach (var f in Directory.GetFiles(dir))
                if (!keep.Contains(f.Substring(root.Length + 1))) RemoveStray(root, f);
            foreach (var d in Directory.GetDirectories(dir)) RemoveStraysIn(root, d, keep);
        }

        static void RemoveStray(string root, string f)
        {
            Log.Info("setup: removing " + f.Substring(root.Length + 1) + ", which isn't part of the release");
            if (!SelfUpdate.IsReparse(f)) File.SetAttributes(f, FileAttributes.Normal);   // a link itself is deleted, never its target
            File.Delete(f);
        }

        // install.ps1's two shortcuts: Start menu (Programs) and desktop, named after the mod.
        // A shortcut of that name that starts another program is left alone; its path is
        // returned.
        static List<string> MakeShortcuts(string exe, string root, string shortcutDir)
        {
            var skipped = new List<string>();
            string[] paths = shortcutDir != null
                ? new[] { Path.Combine(shortcutDir, "StartMenu", AppInfo.DisplayName + ".lnk"), Path.Combine(shortcutDir, "Desktop", AppInfo.DisplayName + ".lnk") }
                : new[] { Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Programs), AppInfo.DisplayName + ".lnk"),
                          Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Desktop), AppInfo.DisplayName + ".lnk") };
            Type shellType = Type.GetTypeFromProgID("WScript.Shell");
            if (shellType == null) throw new InvalidOperationException("Windows Script Host isn't available, so no shortcuts were made. The launcher is in " + root + ".");
            object shell = Activator.CreateInstance(shellType);
            try
            {
                foreach (var path in paths)
                {
                    Directory.CreateDirectory(Path.GetDirectoryName(path));
                    if (File.Exists(path) && !StartsExe(shell, path, exe))
                    {
                        Log.Info("setup: left " + path + " alone: it starts another program");
                        skipped.Add(path);
                        continue;
                    }
                    object lnk = Call(shell, "CreateShortcut", path);
                    Set(lnk, "TargetPath", exe);
                    Set(lnk, "WorkingDirectory", root);
                    Set(lnk, "IconLocation", exe + ",0");
                    Set(lnk, "Description", AppInfo.DisplayName + " launcher");
                    Call(lnk, "Save");
                    System.Runtime.InteropServices.Marshal.FinalReleaseComObject(lnk);
                }
            }
            finally { System.Runtime.InteropServices.Marshal.FinalReleaseComObject(shell); }
            return skipped;
        }

        static bool StartsExe(object shell, string lnkPath, string exe)
        {
            object old = Call(shell, "CreateShortcut", lnkPath);
            try
            {
                string target = old.GetType().InvokeMember("TargetPath", BindingFlags.GetProperty, null, old, null) as string;
                return !string.IsNullOrEmpty(target) && string.Equals(Path.GetFullPath(target).TrimEnd('\\'), exe, StringComparison.OrdinalIgnoreCase);
            }
            catch (ArgumentException) { return false; }
            catch (NotSupportedException) { return false; }
            finally { System.Runtime.InteropServices.Marshal.FinalReleaseComObject(old); }
        }

        // A shortcut's target path, read through Windows Script Host (the uninstall's check).
        internal static string ShortcutTarget(string lnkPath)
        {
            Type shellType = Type.GetTypeFromProgID("WScript.Shell");
            if (shellType == null) return null;
            object shell = Activator.CreateInstance(shellType);
            try
            {
                object lnk = Call(shell, "CreateShortcut", lnkPath);
                try { return lnk.GetType().InvokeMember("TargetPath", BindingFlags.GetProperty, null, lnk, null) as string; }
                finally { System.Runtime.InteropServices.Marshal.FinalReleaseComObject(lnk); }
            }
            finally { System.Runtime.InteropServices.Marshal.FinalReleaseComObject(shell); }
        }

        static object Call(object o, string name, params object[] args)
        {
            return o.GetType().InvokeMember(name, BindingFlags.InvokeMethod, null, o, args);
        }

        static void Set(object o, string name, object value)
        {
            o.GetType().InvokeMember(name, BindingFlags.SetProperty, null, o, new[] { value });
        }

        // ---------- the window ----------

        // Shows a small progress window while Install runs, then starts the installed launcher.
        public static int Run(string selfDir)
        {
            Application.EnableVisualStyles();
            Updater u = null;
            string why = null;
            var feed = UpdateFeed.FromBuild();
            byte[] key = Updater.KeyFromBuild();
            if (feed == null || key == null)
                why = "This copy of the launcher is missing files next to it (the ui folder and the WebView2 DLLs), and this build can't fetch them. " +
                      "Keep the files from the zip together in one folder, or install with the one-line install from the Releases page.";
            else u = new Updater(feed, AppInfo.Version, AppInfo.DataDir, key);
            if (why != null)
            {
                MessageBox.Show(why, AppInfo.DisplayName, MessageBoxButtons.OK, MessageBoxIcon.Information);
                return 1;
            }

            // The installed launcher runs setup only when its own folder fails its checks.
            bool selfRepair = string.Equals(Path.GetFullPath(selfDir).TrimEnd('\\'), Path.GetFullPath(AppInfo.DataDir).TrimEnd('\\'), StringComparison.OrdinalIgnoreCase);
            if (AskBeforeRepair(selfDir, AppInfo.DataDir, LauncherConfig.Load()))
            {
                var ask = MessageBox.Show("Some of the launcher's files are missing or were changed, so it needs to repair itself. " +
                    "That downloads version " + AppInfo.Version + " again from the project's GitHub releases (GitHub sees your IP address). " +
                    "Update checks are off, so it asks first.\n\nRepair now?", AppInfo.DisplayName, MessageBoxButtons.YesNo, MessageBoxIcon.Question);
                if (ask != DialogResult.Yes)
                {
                    Log.Info("setup: repair declined (update checks are off)");
                    return 1;
                }
            }
            Result result = null;
            Exception failure = null;
            using (var form = new Form())
            {
                form.Text = AppInfo.DisplayName + " setup";
                form.FormBorderStyle = FormBorderStyle.FixedDialog;
                form.MaximizeBox = false;
                form.MinimizeBox = false;
                form.StartPosition = FormStartPosition.CenterScreen;
                form.ClientSize = new Size(460, 120);
                // The launcher's dark and gold, not the grey default controls (TASK-302).
                form.BackColor = Color.FromArgb(18, 13, 8);
                form.HandleCreated += (s, e) => { int dark = 1; DwmSetWindowAttribute(form.Handle, 20, ref dark, sizeof(int)); };
                var label = new Label { Left = 20, Top = 20, Width = 420, Height = 40, ForeColor = Color.FromArgb(243, 236, 224),
                    Font = new Font("Segoe UI", 10f), Text = (selfRepair ? "Repairing " : "Setting up ") + AppInfo.DisplayName + " " + AppInfo.Version + "..." };
                var bar = new GoldBar { Left = 20, Top = 72, Width = 420, Height = 12 };
                form.Controls.Add(label);
                form.Controls.Add(bar);
                bool done = false;
                form.FormClosing += (s, e) => { if (!done) e.Cancel = true; };   // can't be closed part way
                form.Shown += (s, e) =>
                {
                    var t = new Thread(() =>
                    {
                        try
                        {
                            result = Install(u, AppInfo.DataDir, selfDir, null, text => form.BeginInvoke((Action)(() => label.Text = text)));
                        }
                        catch (Exception ex) { failure = ex; }
                        form.BeginInvoke((Action)(() => { done = true; form.Close(); }));
                    }) { IsBackground = true };
                    t.Start();
                };
                Application.Run(form);
            }
            if (failure != null)
            {
                MessageBox.Show(failure.Message, AppInfo.DisplayName + " setup", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return 1;
            }
            if (result.RolledBack)
            {
                // As the window's start does after a rollback: the old launcher is back; start it.
                Process.Start(new ProcessStartInfo(result.Exe, "--update-failed unknown") { UseShellExecute = false, WorkingDirectory = Path.GetDirectoryName(result.Exe) }).Dispose();
                return 0;
            }
            if (!result.Installed)
            {
                MessageBox.Show(result.Message, AppInfo.DisplayName, MessageBoxButtons.OK, MessageBoxIcon.Information);
                return 0;
            }
            try { StartInstalled(result); }
            catch (Exception ex)
            {
                MessageBox.Show(ex.Message, AppInfo.DisplayName + " setup", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return 1;
            }
            return 0;
        }
    }
}
