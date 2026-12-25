// Entry point. Flags:
//   --dev            developer tools and the browser context menu in the launcher window.
//   --page <hash>    open on this page, e.g. "s=settings&tab=display" (testing)
//   --shot <png>     save a picture of the window a few seconds after start, then exit (testing)
//   --size <W>x<H>   start with this client size, e.g. 640x400 (testing)
// With no ui\ or WebView2 DLLs beside it, the exe runs first-run setup instead (Setup.cs).
// Started by the launcher itself during an update (release/docs/updates.md section 5):
//   --apply-update --wait-pid <pid>   the staged new exe: swap the files, start the new launcher, watch it (no window)
//   --updated-from <X.Y.Z>            the new launcher's first start after an update
//   --update-failed <X.Y.Z>           the old launcher, back after an update to X.Y.Z failed
// Started by the launcher itself for the friends list (TASK-313, SteamFriends.cs):
//   --steam-helper                    the Steam helper: no window, commands on stdin, answers on stdout
// Test builds only (build.ps1 -TestRun; TASK-402a, TASK-423, TestRun.cs): the rig's headless install,
// remove, rally and uninstall flags.
using System;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace CoopLauncher
{
    internal static class Program
    {
        [DllImport("user32")]
        static extern bool SetProcessDPIAware();
        [DllImport("kernel32", SetLastError = true)]
        static extern bool SetDefaultDllDirectories(uint flags);
        const uint LOAD_LIBRARY_SEARCH_SYSTEM32 = 0x800;

        [STAThread]
        static int Main(string[] args)
        {
            // First, before anything can load a DLL: system DLLs only from System32, never from
            // this exe's folder, which for a lone exe is usually Downloads (S197-8). The one DLL
            // the window needs from the install folder, WebView2Loader.dll, is loaded by its full
            // path (MainForm: SetLoaderDllFolderPath).
            SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_SYSTEM32);
#if FRIENDS
            // TASK-313: the Steam friends helper, started by the launcher only (SteamFriends.cs).
            if (args.Length == 1 && args[0] == SteamHelper.Flag) return SteamHelper.RunHelper();
#endif
            if (Array.IndexOf(args, "--apply-update") >= 0) return ApplyUpdate(args);
#if TESTRUN
            // TASK-402a: test runs, no window and no setup (TestRun.cs). Test builds only (S402a-1).
            if (TestRun.Wants(args)) return TestRun.RunFlags(args, AppDomain.CurrentDomain.BaseDirectory);
#endif
            // A lone exe (no ui\ or WebView2 DLLs beside it) sets itself up first (TASK-197); an
            // install that fails its checks repairs itself, once (S257-4).
            var start = Setup.Decide(AppDomain.CurrentDomain.BaseDirectory, Array.IndexOf(args, Setup.RepairedFlag) >= 0);
            if (start == Setup.Start.RepairFailed) return RunRepairFailed();
            if (start == Setup.Start.Setup) return RunSetup();
            return RunWindow(args);
        }

        // Started right after a repair, and the folder still fails: stop, never repair again.
        [MethodImpl(MethodImplOptions.NoInlining)]
        static int RunRepairFailed()
        {
            SetProcessDPIAware();
            Log.Info("launcher " + AppInfo.Version + ": the folder still fails its checks after a repair; stopping");
            Application.EnableVisualStyles();
            MessageBox.Show(Setup.RepairFailedMessage(AppDomain.CurrentDomain.BaseDirectory), AppInfo.DisplayName, MessageBoxButtons.OK, MessageBoxIcon.Warning);
            return 1;
        }

        [MethodImpl(MethodImplOptions.NoInlining)]
        static int RunSetup()
        {
            SetProcessDPIAware();
            Log.Info("launcher " + AppInfo.Version + " first-run setup from " + AppDomain.CurrentDomain.BaseDirectory);
            return Setup.Run(AppDomain.CurrentDomain.BaseDirectory);
        }

        // No window, no WebView2: only file moves, one start and a watch.
        static int ApplyUpdate(string[] args)
        {
            int pid;
            string p = Flag(args, "--wait-pid");
            if (p == null || !int.TryParse(p, NumberStyles.None, CultureInfo.InvariantCulture, out pid)) return 2;
            try
            {
                Log.Info("launcher " + AppInfo.Version + " applying the update: " +
                    SelfUpdate.Apply(AppDomain.CurrentDomain.BaseDirectory, AppInfo.Version, pid, new RealApplyHost()));
                return 0;
            }
            catch (Exception ex)
            {
                Log.Info("update not applied: " + ex.Message);
                return 1;
            }
        }

        [MethodImpl(MethodImplOptions.NoInlining)]   // keeps the window's types out of the apply path
        static int RunWindow(string[] args)
        {
            bool dev = Array.IndexOf(args, "--dev") >= 0;
            string page = Flag(args, "--page"), shot = Flag(args, "--shot");
            string updatedFrom = Version(Flag(args, "--updated-from")), failedTo = Version(Flag(args, "--update-failed"));
            string install = AppDomain.CurrentDomain.BaseDirectory;
            Log.Info("launcher " + AppInfo.Version + " start");
            if (updatedFrom == null)
            {
                string left;
                // After --update-failed the applier has given up: a journal still there is rolled back now.
                try { left = SelfUpdate.OnStart(install, AppInfo.DataDir, DateTime.UtcNow, Flag(args, "--update-failed") != null); }
                catch (Exception ex)
                {
                    Log.Info("update leftovers: " + ex.Message);
                    left = "ok";
                }
                if (left == "busy")
                {
                    MessageBox.Show("The launcher is finishing an update. Start it again in a minute.", AppInfo.DisplayName, MessageBoxButtons.OK, MessageBoxIcon.Information);
                    return 0;
                }
                if (left == "rolled back")
                {
                    // The last update never finished: the old launcher is back in place; start it.
                    Process.Start(new ProcessStartInfo(Path.Combine(install, SelfUpdate.ExeName), "--update-failed unknown") { UseShellExecute = false, WorkingDirectory = install }).Dispose();
                    return 0;
                }
            }
            SetProcessDPIAware();
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            var launcher = new Launcher(BuildInfo.ExpectedMainLuaSha256, ModInstaller.FromBuild(install), shot != null);
            launcher.SetUpdateStart(updatedFrom, failedTo ?? (Flag(args, "--update-failed") != null ? "unknown" : null));
            // TASK-683: the games, their art and the world check or build start on a worker first,
            // so they run while the window and its loading screen come up.
            var form = StartOrder.EarlyThenWindow(launcher.EarlyScan,
                () => new MainForm(dev, launcher, page, shot == null ? null : Path.GetFullPath(shot), ClientSizeFlag(Flag(args, "--size"))));
            Application.Run(form);
            bool uninstall = form.UninstallAsked;
            form.Dispose();
            if (uninstall) return RunUninstall(install);
            return 0;
        }

        // TASK-315 c, after the window and its WebView2 are gone. Nothing logs from here on:
        // the log lives in the folder being deleted and would make it again.
        static int RunUninstall(string install)
        {
            Log.Info("launcher uninstall: starting");
            Log.ToFile = false;
            var scope = Uninstall.PlayerScope();
            string root = scope.Root;
            Uninstall.Result r;
            try
            {
                r = Uninstall.Installed(scope, install);
            }
            catch (Exception ex)
            {
                MessageBox.Show(AppInfo.DisplayName + " wasn't uninstalled: " + ex.Message + "\n\n" + Uninstall.ByHand(root, Uninstall.ShortcutPaths()),
                    AppInfo.DisplayName, MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return 1;
            }
            // The finish starts once the message is closed, so its tries run after this exits.
            if (r.Stopped != null)
            {
                MessageBox.Show(Uninstall.PartialMessage(root, r), AppInfo.DisplayName, MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return 1;
            }
            bool finishing = Uninstall.Finishing(root, r);
            string kept = r.ShortcutsKept.Count > 0 ? "\n\nLeft alone (they start another program): " + string.Join(", ", r.ShortcutsKept) : "";
            MessageBox.Show(finishing
                ? AppInfo.DisplayName + " is uninstalled. Its folder goes a few seconds after this closes." + kept
                : AppInfo.DisplayName + " is mostly uninstalled. Delete this folder to finish: " + root + kept,
                AppInfo.DisplayName, MessageBoxButtons.OK, MessageBoxIcon.Information);
            // WARDEN-194: when the finish can't start after all, say the folder stays.
            if (finishing && r.Left.Count > 0 && !Uninstall.StartFinish(root, r.Left, r.ResolvedRoot))
                MessageBox.Show("The last files couldn't be removed after all. Delete this folder to finish: " + root,
                    AppInfo.DisplayName, MessageBoxButtons.OK, MessageBoxIcon.Warning);
            return 0;
        }

        // "<W>x<H>", each 3-4 digits, or null.
        static System.Drawing.Size? ClientSizeFlag(string s)
        {
            var m = s == null ? null : System.Text.RegularExpressions.Regex.Match(s, @"\A([0-9]{3,4})x([0-9]{3,4})\z");
            if (m == null || !m.Success) return null;
            return new System.Drawing.Size(int.Parse(m.Groups[1].Value, CultureInfo.InvariantCulture), int.Parse(m.Groups[2].Value, CultureInfo.InvariantCulture));
        }

        static string Version(string s)
        {
            var v = SemVer.Parse(s);
            return v == null ? null : SemVer.Text(v);
        }

        static string Flag(string[] args, string name)
        {
            int i = Array.IndexOf(args, name);
            return i >= 0 && i + 1 < args.Length ? args[i + 1] : null;
        }
    }
}
