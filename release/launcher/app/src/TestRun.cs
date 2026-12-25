// Test runs only, no window (TASK-402a): the rig installs the mod and asks for One Kingdom
// through the launcher's own code, the way a player does. Nothing here is on the page.
// Compiled only into test builds (build.ps1 -TestRun, -define:TESTRUN); every other build
// fails if its exe holds one of build.ps1's $TestRunTokens (S402a-1).
//   --test-install <game_dir>
//       The Install/Update button's code (ModInstaller.Act, the payload next to this exe) on
//       the Kingdom Rush.exe in <game_dir>, picked as Locate picks it (Detect.FromFolder).
//       not_installed: install; out_of_date: update; installed: nothing to do.
//   --test-remove <game_dir>
//       The Games page's Remove (TASK-423): ModInstaller.Act "remove" on that exe, as
//       Launcher.ModAct runs it. not_installed: nothing to do.
//   --test-rally <game_dir>
//       ONE KINGDOM's request (Fuse.Request, the button's code; Frontiers and Origins found
//       through Steam) for the Kingdom Rush.exe in <game_dir>.
//   --test-uninstall <launcher_folder>
//       The Uninstall button's routine after its yes (TASK-423): Uninstall.Installed on
//       Uninstall.PlayerScope(), then the same finish (Uninstall.StartFinish), with no dialog.
//       <launcher_folder> must name the folder that goes, %LOCALAPPDATA%\CoopModLauncher, or
//       nothing happens. As for the button, it must be that folder's own exe running, not
//       elevated. The log lives in that folder, so after "starting" the result is on stdout only.
// The only process any flag starts is the uninstall's finish (cmd.exe from System32, the
// button's own StartFinish), which deletes the files left in the launcher's folder after
// this exits. It inherits this exe's handles, so a caller reading stdout to the end returns
// once the finish is over (about 8 s). Play starts the game through Steam
// (steam://rungameid), which passes no args and runs only Steam's own copy, so the rig starts
// the exe itself, as before (S402a-1; WARDEN-283: no child holding the stdout pipe for long).
// One line to stdout and the launcher log. Exit codes: 0 done, 1 refused or failed,
// 2 bad arguments, 3 this launcher folder is incomplete or has no installer.
#if TESTRUN
using System;
using System.Collections.Generic;
using System.IO;

namespace CoopLauncher
{
    internal static class TestRun
    {
        public const string InstallFlag = "--test-install";
        public const string RemoveFlag = "--test-remove";
        public const string RallyFlag = "--test-rally";
        public const string UninstallFlag = "--test-uninstall";
        public const int Ok = 0, Failed = 1, BadArgs = 2, NotReady = 3;

        public static bool Wants(string[] args)
        {
            return args.Length > 0 && (args[0] == InstallFlag || args[0] == RemoveFlag || args[0] == RallyFlag || args[0] == UninstallFlag);
        }

        public static int RunFlags(string[] args, string selfDir)
        {
            int code;
            string line;
            try { line = Run(args, selfDir, out code); }
            catch (Exception ex)
            {
                code = Failed;
                line = "failed: " + ex.Message;
            }
            line = args[0].Substring(2) + " " + line;
            Log.Info(line);
            try { Console.Out.WriteLine(line); Console.Out.Flush(); }
            catch (Exception) { }   // no stdout: the log has the line
            return code;
        }

        static string Run(string[] args, string selfDir, out int code)
        {
            code = BadArgs;
            if (args[0] == UninstallFlag)
            {
                if (args.Length != 2) return "usage: " + args[0] + " <launcher_folder>";
                return UninstallLauncher(args[1], Uninstall.PlayerScope(), selfDir, null, Uninstall.StartFinish, out code);
            }
            if (args.Length != 2) return "usage: " + args[0] + " <game_dir>";
            string dir = args[1];
            if (!Detect.IsLocalPath(dir)) return "the game folder must be a full path on this PC's own drives";

            code = NotReady;
            if (Setup.Needed(selfDir)) return "this launcher folder is incomplete (ui\\ or WebView2 files); unzip the whole package";
            var mod = ModInstaller.FromBuild(selfDir);
            if (mod.Unavailable != null) return "no installer: " + mod.Unavailable;

            code = Failed;
            var spec = GameSpec.ByKey("kr1");
            var g = Detect.FromFolder(spec, dir, BuildInfo.ExpectedMainLuaSha256);
            if (g == null) return "no " + spec.ExeName + " in " + dir;
            if (!g.Usable) return g.Problem;
            if (args[0] == InstallFlag) return Install(mod, g, out code);
            if (args[0] == RemoveFlag) return Remove(mod, g, out code);
            return Rally(mod, g, out code);
        }

        // The button's path: the page offers install for not_installed and update for
        // out_of_date, and Act checks the state, runs the installer, and checks the result.
        public static string Install(ModInstaller mod, FoundGame g, out int code)
        {
            code = Failed;
            string state = mod.Status(g)["state"] as string;
            string action = state == ModInstaller.StateNotInstalled ? "install" : state == ModInstaller.StateOutdated ? "update" : null;
            if (action != null) mod.Act(g, action);
            else if (state != ModInstaller.StateInstalled) return "refused: co-op is " + state + " in " + g.Exe;
            code = Ok;
            return "ok " + (action ?? "current") + " v" + BuildInfo.Version + " sha256=" + ModInstaller.FileSha256(g.Exe).ToLowerInvariant() + " " + g.Exe;
        }

        // Remove's path: the page offers it for installed and out_of_date; Act checks the state
        // (any other one is refused with the page's text), removes, and checks the result.
        public static string Remove(ModInstaller mod, FoundGame g, out int code)
        {
            code = Failed;
            bool none = (mod.Status(g)["state"] as string) == ModInstaller.StateNotInstalled;
            if (!none) mod.Act(g, "remove");
            code = Ok;
            return "ok " + (none ? "none" : "remove") + " sha256=" + ModInstaller.FileSha256(g.Exe).ToLowerInvariant() + " " + g.Exe;
        }

        static string Rally(ModInstaller mod, FoundGame g, out int code)
        {
            code = Failed;
            FoundGame o;
            var steam = Detect.FindAll(null, BuildInfo.ExpectedMainLuaSha256);
            bool krf = steam.TryGetValue("krf", out o) && o.Usable, kro = steam.TryGetValue("kro", out o) && o.Usable;
            int set;
            Fuse.Request(mod, g, krf, kro, out set);
            code = Ok;
            return "ok g=" + set + " " + g.Exe;
        }

        // The Uninstall button's routine after the yes (Program.RunUninstall), without the dialog:
        // the same Installed on the same scope, the same Finishing test and the same finish. The
        // gate: confirm must be scope.Root itself, so a stray or partial argument deletes nothing.
        // elevated and startFinish are for tests (null elevated: the real check).
        public static string UninstallLauncher(string confirm, Uninstall.Scope s, string runningDir, Func<bool> elevated,
            Func<string, IList<string>, string, bool> startFinish, out int code)
        {
            code = Failed;
            if (string.IsNullOrEmpty(confirm) || !Path.IsPathRooted(confirm) || !string.Equals(Path.GetFullPath(confirm).TrimEnd('\\'),
                    Path.GetFullPath(s.Root).TrimEnd('\\'), StringComparison.OrdinalIgnoreCase))
                return "refused: the argument must be the launcher's folder, " + s.Root + "; nothing was deleted";
            Log.Info("launcher uninstall: starting (test run)");
            Log.ToFile = false;   // as the button: the log is in the folder that goes
            var r = Uninstall.Installed(s, runningDir, elevated);   // refusals throw before anything is deleted
            string counts = " deleted=" + r.Deleted + " left=" + r.Left.Count + " shortcuts_removed=" + r.ShortcutsRemoved.Count +
                " shortcuts_kept=" + r.ShortcutsKept.Count;
            if (r.Stopped != null) return "stopped:" + counts + " " + s.Root + ": " + r.Stopped;
            string finish = r.Left.Count == 0 ? "none"
                : !Uninstall.Finishing(s.Root, r) ? "impossible"
                : startFinish(s.Root, r.Left, r.ResolvedRoot) ? "started" : "not_started";
            if (finish == "none" || finish == "started") code = Ok;
            return (code == Ok ? "ok" : "partial") + counts + " finish=" + finish + " " + s.Root;
        }
    }
}
#endif
