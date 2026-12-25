// The launcher's own uninstall (TASK-315 c, the owner's yes in STATUS): it deletes
// %LOCALAPPDATA%\CoopModLauncher and setup's two shortcuts (Start menu and desktop), the
// shortcuts only when they still start our exe. Nothing else, ever:
//   - the folder must be exactly <LocalAppData>\CoopModLauncher by name and path, not a link,
//     and the launcher running must be that copy (resolved identity); never when elevated;
//   - each folder is checked again, by resolved path, right before it is walked, and the root
//     once more right before the cmd finish starts (S315U-2);
//   - the tree is walked without following links: a link inside it is deleted as a link, and
//     its target is never touched; every path is checked to be inside the folder;
//   - a shortcut goes only when it is exactly <folder>\Rally.lnk in the Programs or Desktop
//     folder and its target is our exe.
// The running exe and the DLLs it loaded can't be deleted by this process. Those few top-level
// files and the empty folder are deleted by cmd.exe after the launcher exits, by exact path,
// never recursively. Co-op in the games stays: the page offers Remove first.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;

namespace CoopLauncher
{
    internal static class Uninstall
    {
        public sealed class Result
        {
            public int Deleted;                                     // files, links and folders removed
            public List<string> Left = new List<string>();          // still there after the in-process pass
            public List<string> ShortcutsRemoved = new List<string>();
            public List<string> ShortcutsKept = new List<string>(); // a shortcut of our name that starts another program
            public string Stopped { get; set; }                     // why deleting stopped part way, or null
            public string ResolvedRoot { get; set; }
        }

        // Setup's two shortcut paths (Setup.MakeShortcuts).
        public static string[] ShortcutPaths()
        {
            return new[] {
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Programs), AppInfo.DisplayName + ".lnk"),
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Desktop), AppInfo.DisplayName + ".lnk") };
        }

        // What the Uninstall button deletes: the launcher's folder and setup's two shortcuts. The
        // button (Program.RunUninstall) and the rig's test-build flag (TASK-423) both delete
        // through Installed with PlayerScope, so neither can delete more than the other.
        public sealed class Scope
        {
            public string Root { get; set; }
            public string LocalAppData { get; set; }
            public string[] Shortcuts { get; set; }
            public Func<string, string> TargetOf { get; set; }
            public string Exe { get { return Path.Combine(Root, SelfUpdate.ExeName); } }
        }

        public static Scope PlayerScope()
        {
            return new Scope { Root = AppInfo.DataDir, LocalAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                Shortcuts = ShortcutPaths(), TargetOf = Setup.ShortcutTarget };
        }

        // The uninstall after the yes. runningDir: the folder of the exe running now.
        public static Result Installed(Scope s, string runningDir, Func<bool> elevated = null)
        {
            return Run(s.Root, s.LocalAppData, runningDir, s.Shortcuts, s.Exe, s.TargetOf, 20, 500, elevated);
        }

        // Whether the finish after exit can take what is left; otherwise the folder stays and the
        // player is told to delete it.
        public static bool Finishing(string root, Result r)
        {
            return r.Left.Count == 0 || FinishCommand(root, r.Left) != null;
        }

        static string Full(string p) { return Path.GetFullPath(p).TrimEnd('\\'); }
        static bool Same(string a, string b) { return string.Equals(a, b, StringComparison.OrdinalIgnoreCase); }

        // Why root can't be uninstalled, or null. runningDir is the folder of the exe running now.
        public static string RootProblem(string root, string localAppData, string runningDir)
        {
            if (string.IsNullOrEmpty(root) || string.IsNullOrEmpty(localAppData) || !Path.IsPathRooted(localAppData)) return "The launcher's folder is unknown.";
            string want = Path.Combine(Full(localAppData), AppInfo.DataFolderName);
            if (!Same(Path.GetFileName(Full(root)), AppInfo.DataFolderName) || !Same(Full(root), want))
                return "Only " + want + " can be uninstalled.";
            if (!Directory.Exists(root)) return "The launcher's folder isn't there.";
            if (SelfUpdate.IsReparse(root)) return "The launcher's folder is a link; nothing was deleted.";
            // The guard that matters (S315U-3): the running launcher sits in this very folder.
            if (runningDir == null || !Same(AddonImport.Resolved(runningDir), AddonImport.Resolved(root)))
                return "Only the installed launcher can uninstall itself. This one runs from another folder.";
            return null;
        }

        // S315U-2: an elevated launcher must not delete: a same-user junction swap could then
        // aim an admin delete anywhere.
        public static bool IsElevated()
        {
            using (var id = System.Security.Principal.WindowsIdentity.GetCurrent())
                return new System.Security.Principal.WindowsPrincipal(id).IsInRole(System.Security.Principal.WindowsBuiltInRole.Administrator);
        }

        // What to delete by hand when the launcher can't do it (S315U-8: an admin account with
        // UAC off can never run it unelevated).
        public static string ByHand(string root, IEnumerable<string> shortcuts)
        {
            return "To remove it by hand, close the launcher, then delete:\n  " + root + "\n  " + string.Join("\n  ", shortcuts) + "\n(the shortcuts only if they are there)";
        }

        public const int DeclineLimit = 3, DeclineWaitSeconds = 10;

        // Why the confirm dialog must not open now, or null. Checked before the yes, in the
        // window (S315U-6, S315U-8, S315U-9): never while an update or a co-op change runs,
        // never elevated, and a page can't reopen it right after a No, or after DeclineLimit Nos.
        public static string AskProblem(bool elevated, bool busy, int declines, DateTime lastNo, DateTime now, string byHand)
        {
            if (busy) return "Uninstall waits until the launcher update or the co-op change has finished.";
            if (elevated) return "The launcher is running as administrator, so it won't delete anything. Start it normally and uninstall again. " + byHand;
            if (declines >= DeclineLimit) return "Uninstall was declined " + DeclineLimit + " times. Restart the launcher to uninstall.";
            if (declines > 0 && (now - lastNo).TotalSeconds < DeclineWaitSeconds) return "You chose No a moment ago. Wait a few seconds to ask again.";
            return null;
        }

        // After the yes (WARDEN-195): only the busy check, with AskProblem's text; Nos don't count.
        public static string YesProblem(bool busy)
        {
            return busy ? AskProblem(false, true, 0, DateTime.MinValue, DateTime.UtcNow, "") : null;
        }

        // The folder is still the plain folder it was: not a link, resolving to itself.
        public static bool StillOurs(string root, string resolvedRoot)
        {
            return Directory.Exists(root) && !SelfUpdate.IsReparse(root) && Same(AddonImport.Resolved(root), resolvedRoot);
        }

        // A shortcut that is ours to delete: exactly <dir>\Rally.lnk for one of the expected
        // folders, a plain file, and it starts exe.
        public static bool OurShortcut(string lnk, string[] expected, string exe, Func<string, string> targetOf)
        {
            if (!expected.Any(e => Same(Full(e), Full(lnk)))) return false;
            if (!Same(Path.GetFileName(lnk), AppInfo.DisplayName + ".lnk")) return false;
            // No link checks here (WARDEN-192): deleting a link never touches its target, and a
            // synced Desktop can be one. The target being our exe is what decides.
            if (!File.Exists(lnk)) return false;
            string target;
            try { target = targetOf(lnk); }
            catch (Exception) { return false; }
            if (string.IsNullOrEmpty(target)) return false;
            try { return Same(Full(target), Full(exe)); }
            catch (ArgumentException) { return false; }
            catch (NotSupportedException) { return false; }
        }

        // Deletes what it may and returns what is left. attempts: passes over the tree while
        // anything below the top level is still in use (the WebView2 cache is released a moment
        // after the window closes); the top-level exe and DLLs stay in use until exit.
        // Throws before anything is deleted. Once deleting has begun, a stop is returned in
        // Result.Stopped with what was removed so far (S315U-5). elevated and beforeWalk are for
        // tests: beforeWalk runs between a folder's check and the walk into it.
        public static Result Run(string root, string localAppData, string runningDir, string[] shortcuts, string exe,
            Func<string, string> targetOf, int attempts = 20, int waitMs = 500, Func<bool> elevated = null, Action<string> beforeWalk = null)
        {
            if ((elevated ?? IsElevated)()) throw new InvalidOperationException("The launcher is running as administrator. Close it, start it normally, then uninstall.");
            string why = RootProblem(root, localAppData, runningDir);
            if (why != null) throw new InvalidOperationException(why);
            root = Full(root);
            var r = new Result { ResolvedRoot = AddonImport.Resolved(root) };
            try
            {
                foreach (var lnk in shortcuts)
                {
                    if (!File.Exists(lnk)) continue;
                    if (OurShortcut(lnk, shortcuts, exe, targetOf)) { File.Delete(lnk); r.ShortcutsRemoved.Add(lnk); }
                    else r.ShortcutsKept.Add(lnk);
                }
                for (int i = 0; i < Math.Max(1, attempts); i++)
                {
                    r.Left.Clear();
                    DeleteTree(root, root, r, beforeWalk);
                    if (r.Left.All(p => Same(Path.GetDirectoryName(p), root))) break;
                    Thread.Sleep(waitMs);
                }
            }
            catch (Exception ex)
            {
                if (!(ex is InvalidOperationException || ex is IOException || ex is UnauthorizedAccessException)) throw;
                r.Stopped = ex.Message;
            }
            return r;
        }

        // What the closing message says after a stop.
        public static string PartialMessage(string root, Result r)
        {
            var sb = new StringBuilder(AppInfo.DisplayName + " was only partly uninstalled: " + r.Stopped + "\n\n");
            sb.Append(r.ShortcutsRemoved.Count > 0 ? "Removed: " + string.Join(", ", r.ShortcutsRemoved) + "\n" : "No shortcut was removed.\n");
            sb.Append(r.Deleted + " files and folders in " + root + " were removed. The rest of that folder is still there; delete it by hand if you want it gone.");
            if (r.ShortcutsKept.Count > 0) sb.Append("\nLeft alone (they start another program): " + string.Join(", ", r.ShortcutsKept));
            return sb.ToString();
        }

        static void DeleteTree(string root, string dir, Result r, Action<string> beforeWalk)
        {
            // S315U-2: the folder is checked again right before it is read, by resolved path, so
            // a folder swapped for a junction after its first check is never walked.
            if (SelfUpdate.IsReparse(dir)) throw new InvalidOperationException("A folder inside it turned into a link; stopped.");
            string rd = AddonImport.Resolved(dir);
            if (!Same(rd, r.ResolvedRoot) && !rd.StartsWith(r.ResolvedRoot + "\\", StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("A folder inside it resolves outside the launcher's folder; stopped.");
            List<string> entries;
            try { entries = Directory.EnumerateFileSystemEntries(dir).ToList(); }
            catch (IOException) { r.Left.Add(dir); return; }
            catch (UnauthorizedAccessException) { r.Left.Add(dir); return; }
            foreach (var e in entries)
            {
                string p = Full(e);
                if (!p.StartsWith(root + "\\", StringComparison.OrdinalIgnoreCase)) throw new InvalidOperationException("A path outside the launcher's folder came up; stopped.");
                try
                {
                    var attr = File.GetAttributes(p);
                    if ((attr & FileAttributes.ReparsePoint) != 0)
                    {
                        // The link itself, never its target: RemoveDirectory on a junction or a
                        // directory symlink removes the link only.
                        if ((attr & FileAttributes.Directory) != 0) Directory.Delete(p, false);
                        else File.Delete(p);
                    }
                    else if ((attr & FileAttributes.Directory) != 0)
                    {
                        if (beforeWalk != null) beforeWalk(p);
                        DeleteTree(root, p, r, beforeWalk);
                        if (Directory.EnumerateFileSystemEntries(p).Any()) continue;   // what's in it is in Left
                        Directory.Delete(p, false);
                    }
                    else
                    {
                        if ((attr & FileAttributes.ReadOnly) != 0) File.SetAttributes(p, attr & ~FileAttributes.ReadOnly);
                        File.Delete(p);
                    }
                    r.Deleted++;
                }
                catch (IOException) { r.Left.Add(p); }
                catch (UnauthorizedAccessException) { r.Left.Add(p); }
            }
        }

        // The cmd.exe line that deletes the files left at the top of root, then root itself if
        // empty, after this process exits: each file by exact path, never a folder's contents
        // (a path that became a folder is skipped), and rd without /s. null when it can't be
        // written safely (a '%' or '"' in a path, something left below the top, or too long).
        // S315U-1: every program by its full System32 path (never a ping.* found in the working
        // folder), and the working folder is System32.
        static string SystemDir { get { return Environment.GetFolderPath(Environment.SpecialFolder.System); } }

        public static string FinishCommand(string root, IList<string> left)
        {
            root = Full(root);
            string ping = Path.Combine(SystemDir, "PING.EXE");
            var all = left.Concat(new[] { root, ping }).ToList();
            if (all.Any(p => p.IndexOf('%') >= 0 || p.IndexOf('"') >= 0 || p.IndexOf('\n') >= 0 || p.IndexOf('\r') >= 0)) return null;
            if (left.Any(p => !Same(Path.GetDirectoryName(Full(p)), root))) return null;
            var round = new StringBuilder();
            foreach (var f in left) round.Append(" & (if not exist \"").Append(Full(f)).Append("\\*\" del /f /q \"").Append(Full(f)).Append("\") 2>nul");
            round.Append(" & rd \"").Append(root).Append("\" 2>nul");
            string wait = "\"" + ping + "\" -n ";
            string line = "/d /v:off /c \"" + wait + "3 127.0.0.1 >nul" + round + " & " + wait + "5 127.0.0.1 >nul" + round + "\"";
            return line.Length > 7000 ? null : line;
        }

        // Starts the finish after exit, or returns false when it can't (the player is told
        // which folder to delete).
        // resolvedRoot: the folder is checked once more right before cmd starts (S315U-2).
        public static bool StartFinish(string root, IList<string> left, string resolvedRoot)
        {
            string line = FinishCommand(root, left);
            if (line == null || !StillOurs(Full(root), resolvedRoot)) return false;
            string cmd = Path.Combine(SystemDir, "cmd.exe");
            if (!File.Exists(cmd) || !File.Exists(Path.Combine(SystemDir, "PING.EXE"))) return false;
            var psi = new ProcessStartInfo(cmd, line) { UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = SystemDir };
            Process.Start(psi).Dispose();
            return true;
        }
    }
}
