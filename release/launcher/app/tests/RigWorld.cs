// TASK-671: the test rig's world cache, built with no window. Test exe only (build.ps1 compiles
// this file into LauncherTests.exe, never into CoopModLauncher.exe, and checks the player exe
// holds none of its names).
//   LauncherTests.exe --rig-world <repo>\studio\test-reports\_wcache
// (only from <repo>\release\launcher\app\build\obj, the repo whose _wcache it fills) finds the installed games through Steam the way the launcher does (no hand-located folders:
// launcher.json is never read), reads their map art from the game exes into
// <root>\CoopModLauncher\art, and runs the launcher's own builder (WorldCache.Ensure, fixed
// seeds) into <root>\CoopModLauncher\world, so <root> has a real data folder's layout and the rig
// can point the game's LOCALAPPDATA at it. The launcher's real data folder is refused for the
// whole run (AppInfo.TestOnDataDir throws). Nothing else runs: no suite, no test temp folder. One summary line, no path.
//   LauncherTests.exe --rig-world-tests   the rows below (synthetic art, in the test temp folder)
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text.RegularExpressions;

namespace CoopLauncher
{
    internal static partial class Tests
    {
        const string RigWorldFlag = "--rig-world", RigWorldTestsFlag = "--rig-world-tests";
        const string RigFolder = "_wcache";
        const string ReportsLine = "studio" + "/test-reports/";   // the .gitignore line the fence needs
        const int RigRefused = 3, RigNotAllGames = 4, RigFailed = 5;
        static int _suiteStarts, _rigDataDirAsks;

        // null when root is exactly <repo>\studio\test-reports\_wcache: a full local path with no
        // "." or ".." part, no link or junction on any existing part (root to drive, the repo's
        // .git and the root's CoopModLauncher and art folders included), <repo> holds a .git
        // folder and a .gitignore with the line ReportsLine and no "!" line for it, and
        // <repo> is thisRepo, the repo that holds this test exe (S671R-2). Nothing under the root
        // is a link or junction (S671R-1: the whole tree, so art\<game>, which Art.Load clears,
        // and world, current, build.tmp, old, which the builder clears and moves, are all in it).
        // Else a fixed reason (never a path).
        static string RigFence(string arg, string thisRepo) { return RigFenceIn(arg, thisRepo, RigFolder); }

        // The same fence for another folder name under studio\test-reports (TASK-671 (f): _lshots).
        // walk false: everything but the walk under the root (a shot run walks only its delete sites).
        static string RigFenceIn(string arg, string thisRepo, string folder, bool walk = true)
        {
            if (string.IsNullOrEmpty(arg)) return "no root";
            if (!Regex.IsMatch(arg, @"^[A-Za-z]:\\")) return "root is not a full local path";
            if (arg.IndexOf('/') >= 0) return "root has a forward slash";
            string trimmed = arg.TrimEnd('\\');
            if (trimmed.Split('\\').Any(p => p == "." || p == ".." || p.Length == 0)) return "root has an empty, . or .. part";
            string full;
            try { full = Path.GetFullPath(trimmed).TrimEnd('\\'); }
            catch (Exception) { return "root is not a valid path"; }
            if (!string.Equals(full, trimmed, StringComparison.OrdinalIgnoreCase)) return "root is not a plain full path";
            string reports = Path.GetDirectoryName(full);
            string studio = reports == null ? null : Path.GetDirectoryName(reports);
            string repo = studio == null ? null : Path.GetDirectoryName(studio);
            if (repo == null || !string.Equals(Path.GetFileName(full), folder, StringComparison.OrdinalIgnoreCase) ||
                !string.Equals(Path.GetFileName(reports), "test-reports", StringComparison.OrdinalIgnoreCase) ||
                !string.Equals(Path.GetFileName(studio), "studio", StringComparison.OrdinalIgnoreCase))
                return "root is not <repo>\\studio\\test-reports\\" + folder;
            if (!Directory.Exists(reports)) return "no studio\\test-reports folder";
            if (!Directory.Exists(Path.Combine(repo, ".git"))) return "no .git folder: not a repo";
            string ignore = Path.Combine(repo, ".gitignore");
            if (!File.Exists(ignore)) return "no .gitignore";
            var lines = File.ReadAllText(ignore).Split('\n').Select(l => l.TrimEnd('\r')).ToList();
            if (!lines.Contains(ReportsLine)) return ".gitignore does not ignore " + ReportsLine;
            if (lines.Any(l => l.StartsWith("!") && l.IndexOf("test-reports", StringComparison.OrdinalIgnoreCase) >= 0)) return ".gitignore un-ignores part of " + ReportsLine;
            string data = Path.Combine(full, AppInfo.DataFolderName);
            var parts = new List<string> { Path.Combine(repo, ".git"), ignore, Path.Combine(data, "art"), data };
            for (string p = full; p != null; p = Path.GetDirectoryName(p)) parts.Add(p);
            foreach (var p in parts)
                if ((Directory.Exists(p) || File.Exists(p)) && (File.GetAttributes(p) & FileAttributes.ReparsePoint) != 0)
                    return "a link or junction on the path";
            string realRepo = FinalPath(repo), realReports = FinalPath(reports);
            if (realRepo == null || realReports == null ||
                !string.Equals(realReports.TrimEnd('\\'), realRepo.TrimEnd('\\') + "\\studio\\test-reports", StringComparison.OrdinalIgnoreCase))
                return "root resolves somewhere else";
            if (thisRepo == null || !string.Equals(realRepo.TrimEnd('\\'), thisRepo.TrimEnd('\\'), StringComparison.OrdinalIgnoreCase))
                return "root is not in the repo that holds this test exe";
            if (Directory.Exists(full))
            {
                string realRoot = FinalPath(full);
                if (realRoot == null || !string.Equals(realRoot.TrimEnd('\\'), realReports.TrimEnd('\\') + "\\" + folder, StringComparison.OrdinalIgnoreCase))
                    return "root resolves somewhere else";
            }
            string under = walk ? RigTreeLinks(full) : null;
            if (under != null) return under;
            return null;
        }

        // A link or junction anywhere under root (never followed), or too many entries: a fixed
        // reason; null when the tree is plain or root does not exist yet. An entry or folder that is
        // gone by the time it is read holds no link and is skipped (TASK-671 (f) round 3).
        const int RigMaxEntries = 20000;
        static Action<string> RigTreeProbe;   // rows only: sees each folder before its listing, each entry before its read
        static string RigTreeLinks(string root, int max = RigMaxEntries)
        {
            if (!Directory.Exists(root)) return null;
            var stack = new Stack<string>();
            stack.Push(root);
            int n = 0;
            while (stack.Count > 0)
            {
                string dir = stack.Pop();
                var probe = RigTreeProbe;
                if (probe != null) probe(dir);
                string[] entries;
                try { entries = Directory.GetFileSystemEntries(dir); }
                catch (DirectoryNotFoundException) { continue; }
                foreach (var e in entries)
                {
                    if (++n > max) return "too many entries under the root";
                    if (probe != null) probe(e);
                    FileAttributes at;
                    try { at = File.GetAttributes(e); }
                    catch (FileNotFoundException) { continue; }
                    catch (DirectoryNotFoundException) { continue; }
                    if ((at & FileAttributes.ReparsePoint) != 0) return "a link or junction under the root";
                    if ((at & FileAttributes.Directory) != 0) stack.Push(e);
                }
            }
            return null;
        }

        sealed class RigRefusal : Exception
        {
            public RigRefusal(string why) : base(why) { }
        }

        // The repo that holds this test exe, as TempRefusal finds it (<repo>\release\launcher\app\
        // build\obj\LauncherTests.exe), through FinalPath; null when the exe is anywhere else.
        static string ThisRepo()
        {
            string exeDir = Path.GetDirectoryName(Path.GetFullPath(System.Reflection.Assembly.GetExecutingAssembly().Location));
            string app = Path.GetFullPath(Path.Combine(exeDir, "..", ".."));
            if (!File.Exists(Path.Combine(app, "build.ps1"))) return null;
            return FinalPath(Path.GetFullPath(Path.Combine(app, "..", "..", "..")));
        }

        // The installed games as the launcher finds them through Steam (launcher.json is never read).
        static IEnumerable<FoundGame> RigGames() { return Detect.FindAll(null, BuildInfo.ExpectedMainLuaSha256).Values; }

        // The launcher's own art read (Launcher.Scan), into <artRoot> instead of the real art cache;
        // only usable games with the map frame. Reads the game folders only. The tree under root is
        // checked again right before each Art.Load (S671R-1, S671R-3: Art.Load deletes inside
        // art\<game>).
        static Dictionary<string, WorldSource> RigSources(string root, string artRoot, IEnumerable<FoundGame> games)
        {
            var d = new Dictionary<string, WorldSource>();
            foreach (var g in games)
            {
                if (!g.Usable) continue;
                string why = RigTreeLinks(root);
                if (why != null) throw new RigRefusal(why);
                var art = Art.Load(g, artRoot);
                ArtFrame f;
                if (art.frames.TryGetValue("map_bg", out f))
                    d[g.Spec.Key] = new WorldSource { Game = g.Spec.Key, ArtDir = Path.Combine(artRoot, g.Spec.Key, art.key), Map = f };
            }
            return d;
        }

        // sources(root, artRoot); thisRepo: the only repo whose _wcache is accepted.
        static int RigWorldMain(string[] args, Func<string, string, Dictionary<string, WorldSource>> sources, string thisRepo)
        {
            var sw = System.Diagnostics.Stopwatch.StartNew();
            Action probe = AppInfo.TestOnDataDir;
            var sink = Log.Sink;
            bool toFile = Log.ToFile;
            AppInfo.TestOnDataDir = () => { _rigDataDirAsks++; throw new InvalidOperationException("the real data folder"); };
            Log.Sink = null;
            Log.ToFile = false;
            try
            {
                string why = args.Length == 2 ? RigFence(args[1], thisRepo) : "usage: --rig-world <repo>\\studio\\test-reports\\_wcache";
                if (why == null)
                {
                    Directory.CreateDirectory(args[1]);
                    why = RigFence(args[1], thisRepo);
                }
                if (why != null) { Console.WriteLine("rig world: refused: " + why); return RigRefused; }
                string full = Path.GetFullPath(args[1].TrimEnd('\\'));
                string data = Path.Combine(full, AppInfo.DataFolderName);
                string artRoot = Path.Combine(data, "art"), worldRoot = Path.Combine(data, "world");
                Dictionary<string, WorldSource> src;
                try { src = sources(full, artRoot); }
                catch (RigRefusal r) { Console.WriteLine("rig world: refused: " + r.Message); return RigRefused; }
                catch (Exception ex) { Console.WriteLine("rig world: failed: art read (" + ex.GetType().Name + ")"); return RigFailed; }
                // again before the builder (it re-checks world, current, build.tmp and old itself
                // before each clear and the swap: WorldCache.NoLinks, ClearDir)
                why = RigTreeLinks(full);
                if (why != null) { Console.WriteLine("rig world: refused: " + why); return RigRefused; }
                var missing = WorldRecipe.Games.Where(g => !src.ContainsKey(g)).ToList();
                if (missing.Count > 0)
                {
                    Console.WriteLine("rig world: refused: the world is built only with all three games (missing " + string.Join(", ", missing) + ")");
                    return RigNotAllGames;
                }
                string key;
                string res = WorldCache.Ensure(worldRoot, src, null, out key);
                if (res != "built" && res != "ok") { Console.WriteLine("rig world: failed: " + res); return RigFailed; }
                string cur = Path.Combine(worldRoot, "current");
                var ix = WorldCache.ReadIndex(File.ReadAllBytes(Path.Combine(cur, "world.json")));
                long bytes = Directory.GetFiles(cur).Sum(f => new FileInfo(f).Length);
                Console.WriteLine("rig world: " + res + ", " + ix.Tiles.Count + " tiles, " + bytes + " bytes, key " + key.Substring(0, 8) + ", " +
                    (sw.ElapsedMilliseconds / 1000.0).ToString("0.0", CultureInfo.InvariantCulture) + " s");
                return 0;
            }
            catch (Exception ex)
            {
                Console.WriteLine("rig world: failed: " + ex.GetType().Name);
                return RigFailed;
            }
            finally
            {
                AppInfo.TestOnDataDir = probe;
                Log.Sink = sink;
                Log.ToFile = toFile;
            }
        }

        static int RigWorldTestsMain()
        {
            string tmpRoot = Path.Combine(Path.GetTempPath(), "rig-world-tests-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(tmpRoot);
            try { RigWorldTests(tmpRoot); }
            catch (Exception ex) { _fail++; Console.WriteLine("FAIL: unexpected " + ex); }
            finally { try { Directory.Delete(tmpRoot, true); } catch (Exception) { } }
            Console.WriteLine((_fail == 0 ? "PASS" : "FAILED") + ": " + _pass + " checks passed, " + _fail + " failed");
            return _fail == 0 ? 0 : 1;
        }

        // git: 1 a .git folder, 0 none, 2 a .git file
        static string FakeRigRepo(string tmp, string name, string gitignore, int git = 1)
        {
            string repo = Path.Combine(tmp, name);
            Directory.CreateDirectory(Path.Combine(repo, "studio", "test-reports"));
            if (git == 1) Directory.CreateDirectory(Path.Combine(repo, ".git"));
            if (git == 2) File.WriteAllText(Path.Combine(repo, ".git"), "gitdir: elsewhere\n");
            File.WriteAllText(Path.Combine(repo, ".gitignore"), gitignore);
            return Path.Combine(repo, "studio", "test-reports", RigFolder);
        }

        // For rows: the root's repo (three up), through FinalPath, stands in for this test exe's repo.
        static string RigRepoOf(string root)
        {
            try
            {
                string r = Path.GetDirectoryName(Path.GetDirectoryName(Path.GetDirectoryName(Path.GetFullPath(root.TrimEnd('\\')))));
                return r != null && Directory.Exists(r) ? FinalPath(r) : null;
            }
            catch (Exception) { return null; }
        }

        static string RigFenceOwn(string root) { return RigFence(root, root == null ? null : RigRepoOf(root)); }

        // A small synthetic game for the real Art.Load path: an exe and no lua51.dll, so Art.Load
        // clears and makes art\<game>\<fingerprint>.tmp, then stops at the atlas reader.
        static FoundGame RigFakeGame(string tmp, string key)
        {
            string dir = Path.Combine(tmp, "game-" + key);
            Directory.CreateDirectory(dir);
            var spec = GameSpec.ByKey(key);
            string exe = Path.Combine(dir, spec.ExeName);
            File.WriteAllBytes(exe, new byte[] { 0x4d, 0x5a });
            return new FoundGame { Spec = spec, Folder = dir, Exe = exe, BuildId = "1", StateFlags = 4, ExeSize = 2, ExeTimeUtc = new DateTime(2026, 12, 21, 0, 0, 0, DateTimeKind.Utc) };
        }

        // A folder outside the root with a marker in a subfolder (Art.Load deletes subfolders) and
        // in <fp>.tmp (the folder Art.Load clears first); true while both markers are there.
        static string RigVictim(string tmp, string name, string fp)
        {
            string v = Path.Combine(tmp, "outside", name);
            foreach (var sub in new[] { "keep", fp + ".tmp" })
            {
                Directory.CreateDirectory(Path.Combine(v, sub));
                File.WriteAllText(Path.Combine(v, sub, "marker.txt"), "marker");
            }
            return v;
        }
        static bool RigVictimWhole(string v, string fp)
        {
            return File.Exists(Path.Combine(v, "keep", "marker.txt")) && File.Exists(Path.Combine(v, fp + ".tmp", "marker.txt")) &&
                Directory.GetFileSystemEntries(v).Length == 2;
        }

        static int RigRun(string root, Func<string, string, Dictionary<string, WorldSource>> sources, out string output)
        {
            var was = Console.Out;
            var sw = new StringWriter();
            Console.SetOut(sw);
            int rc;
            try { rc = RigWorldMain(new[] { RigWorldFlag, root }, sources, RigRepoOf(root)); }
            finally { Console.SetOut(was); }
            output = sw.ToString();
            Console.Write("  " + output);
            return rc;
        }

        static void RigWorldTests(string tmp)
        {
            const string Ignore = "build/\nstudio/test-reports/\n";
            string root = FakeRigRepo(tmp, "repo", Ignore);
            string reports = Path.GetDirectoryName(root), repo = Path.GetDirectoryName(Path.GetDirectoryName(reports));

            // the fence
            Check(RigFenceOwn(root) == null && RigFenceOwn(root + "\\") == null, "rig fence: <repo>\\studio\\test-reports\\_wcache is accepted");
            Check(RigFenceOwn(Path.Combine(reports, "other")) != null, "rig fence: another name under test-reports is refused");
            Check(RigFenceOwn(Path.Combine(repo, "studio", RigFolder)) != null && RigFenceOwn(Path.Combine(repo, RigFolder)) != null, "rig fence: _wcache outside studio\\test-reports is refused");
            Check(RigFenceOwn(Path.Combine(reports, "x") + "\\..\\" + RigFolder) != null && RigFenceOwn(reports + "\\.\\" + RigFolder) != null, "rig fence: a root with .. or . is refused");
            Check(RigFenceOwn("studio\\test-reports\\" + RigFolder) != null && RigFenceOwn(root.Replace('\\', '/')) != null && RigFenceOwn(null) != null,
                "rig fence: a relative root, forward slashes, no root are refused");
            Check(RigFenceOwn(FakeRigRepo(tmp, "nogit", Ignore, 0)) != null, "rig fence: a root outside a repo (no .git folder) is refused");
            Check(RigFenceOwn(FakeRigRepo(tmp, "gitfile", Ignore, 2)) != null, "rig fence: a .git file (not a folder) is refused");
            Check(RigFenceOwn(FakeRigRepo(tmp, "noignore", "build/\n")) != null, "rig fence: a repo whose .gitignore lacks " + ReportsLine + " is refused");
            Check(RigFenceOwn(FakeRigRepo(tmp, "unignore", Ignore + "!" + ReportsLine + RigFolder + "/\n")) != null, "rig fence: a .gitignore that un-ignores part of test-reports is refused");
            // S671R-2: only this test exe's repo; a repo-shaped folder elsewhere is refused
            string elsewhere = FakeRigRepo(tmp, "elsewhere", Ignore);
            Check(RigFence(elsewhere, RigRepoOf(root)) != null && RigFence(root, null) != null && RigFence(root, ThisRepo()) != null,
                "rig fence: a repo-shaped folder that is not this test exe's repo is refused");
            // a junction on the path: at test-reports, and at the root itself
            string jrepo = Path.Combine(tmp, "jrepo"), away = Path.Combine(tmp, "away", "test-reports");
            Directory.CreateDirectory(Path.Combine(jrepo, "studio"));
            Directory.CreateDirectory(Path.Combine(jrepo, ".git"));
            File.WriteAllText(Path.Combine(jrepo, ".gitignore"), Ignore);
            Directory.CreateDirectory(away);
            string jReports = Path.Combine(jrepo, "studio", "test-reports");
            bool j1 = Junction(jReports, away);
            Check(j1 && RigFenceOwn(Path.Combine(jReports, RigFolder)) != null, "rig fence: a junction at studio\\test-reports is refused");
            string jroot = FakeRigRepo(tmp, "jroot", Ignore), awayRoot = Path.Combine(tmp, "away-root");
            Directory.CreateDirectory(awayRoot);
            bool j2 = Junction(jroot, awayRoot);
            Check(j2 && RigFenceOwn(jroot) != null, "rig fence: a junction at _wcache itself is refused");
            string jdata = FakeRigRepo(tmp, "jdata", Ignore);
            Directory.CreateDirectory(jdata);
            bool j3 = Junction(Path.Combine(jdata, AppInfo.DataFolderName), awayRoot);
            Check(j3 && RigFenceOwn(jdata) != null, "rig fence: a junction at _wcache\\CoopModLauncher is refused");
            string outRun;
            int before = _suiteStarts;
            Check(RigRun(jroot, (r, a) => { throw new InvalidOperationException("art read on a refused root"); }, out outRun) == RigRefused &&
                Directory.GetFileSystemEntries(awayRoot).Length == 0, "rig world: a refused root reads no art and writes nothing");
            if (j1) Directory.Delete(jReports, false);
            if (j2) Directory.Delete(jroot, false);
            if (j3) Directory.Delete(Path.Combine(jdata, AppInfo.DataFolderName), false);

            // S671R-1: a junction at art\kr1, art\kro or world, its target outside the root (in
            // this row's own test folder) with markers. The fence refuses it, the run refuses it
            // through the real Art.Load path, and the targets keep every marker.
            var kr1 = RigFakeGame(tmp, "kr1");
            string fp = kr1.Fingerprint;
            Func<string, string, Dictionary<string, WorldSource>> realArt = (r, a) => RigSources(r, a, new[] { kr1 });
            {
                string clean = FakeRigRepo(tmp, "artclean", Ignore);
                Directory.CreateDirectory(clean);
                string ca = Path.Combine(clean, AppInfo.DataFolderName, "art");
                Exception got = null;
                try { RigSources(clean, ca, new[] { kr1 }); } catch (Exception ex) { got = ex; }
                Check(got is FileNotFoundException && Directory.Exists(Path.Combine(ca, "kr1", fp + ".tmp")),
                    "rig world: the real art read runs on a synthetic game (Art.Load makes art\\kr1\\<fp>.tmp in the root, stops at the missing lua51.dll)");
            }
            foreach (var spot in new[] { "art\\kr1", "art\\kro", "world" })
            {
                string jr = FakeRigRepo(tmp, "j-" + spot.Replace('\\', '-'), Ignore);
                string at = Path.Combine(jr, AppInfo.DataFolderName, spot);
                Directory.CreateDirectory(Path.GetDirectoryName(at));
                string victim = RigVictim(tmp, spot.Replace('\\', '-'), fp);
                bool made = Junction(at, victim);
                Check(made && RigFenceOwn(jr) != null, "rig fence: a junction at _wcache\\CoopModLauncher\\" + spot + " is refused");
                Check(made && RigRun(jr, realArt, out outRun) == RigRefused && RigVictimWhole(victim, fp),
                    "rig world: a run with a junction at " + spot + " is refused and the folder outside keeps its markers");
                if (spot == "art\\kr1")
                {
                    // the re-check right before Art.Load on its own (the fence ran minutes before)
                    Exception got = null;
                    try { RigSources(jr, Path.Combine(jr, AppInfo.DataFolderName, "art"), new[] { kr1 }); } catch (Exception ex) { got = ex; }
                    Check(made && got is RigRefusal && RigVictimWhole(victim, fp),
                        "rig world: right before Art.Load a junction at art\\kr1 is refused, nothing outside is touched");
                }
                if (made) Directory.Delete(at, false);
            }

            // the switch runs nothing else
            var was = Console.Out;
            var swr = new StringWriter();
            Console.SetOut(swr);
            int m1, m2;
            // refused by the argument count, not the fence, so a fence mutant never reaches real games here
            try { m1 = Main(new[] { RigWorldFlag, root, "extra" }); m2 = Main(new[] { RigWorldFlag }); }
            finally { Console.SetOut(was); }
            string mo = swr.ToString();
            Check(m1 == RigRefused && m2 == RigRefused && _suiteStarts == before && !mo.Contains("checks passed"),
                "rig world: the switch returns before the suite (no test group runs)");
            Check(mo.IndexOf(tmp, StringComparison.OrdinalIgnoreCase) < 0 && mo.IndexOf(Environment.UserName, StringComparison.OrdinalIgnoreCase) < 0,
                "rig world: refusal lines hold no path or user name");

            // no read of the real data folder: the source never names it, the run never asks for it
            string app = Path.GetFullPath(Path.Combine(Path.GetDirectoryName(System.Reflection.Assembly.GetExecutingAssembly().Location), "..", ".."));
            string me = Path.Combine(app, "tests", "RigWorld.cs");
            string local = "Local" + "ApplicationData";
            var named = Directory.Exists(Path.Combine(app, "src")) ? Directory.GetFiles(Path.Combine(app, "src"), "*.cs").Where(f => File.ReadAllText(f).Contains(local)).Select(Path.GetFileName).OrderBy(n => n, StringComparer.Ordinal).ToList() : null;
            string mine = File.Exists(me) ? File.ReadAllText(me) : null;
            Check(named != null && named.SequenceEqual(new[] { "Uninstall.cs", "Util.cs" }) && mine != null &&
                new[] { local, "AppInfo." + "DataDir", "AppInfo." + "ArtDir", "AppInfo." + "LogPath", "AppInfo." + "ConfigPath", "Default" + "Root", "GetFolder" + "Path" }.All(t => !mine.Contains(t)),
                "rig world: only AppInfo (Util.cs) and Uninstall's scope name the user's local data folder, and RigWorld.cs names neither");

            // a synthetic build through the switch's own code, then a rerun
            int asks = _rigDataDirAsks;
            string data = Path.Combine(root, AppInfo.DataFolderName), cur = Path.Combine(data, "world", "current");
            Func<string, string, Dictionary<string, WorldSource>> fake = (r, artRoot) => FakeWorldSources(artRoot, "rig", 0);
            int rc = RigRun(root, fake, out outRun);
            Check(rc == 0 && Regex.IsMatch(outRun, @"^rig world: built, \d+ tiles, \d+ bytes, key [0-9a-f]{8}, \d+\.\d s\r?\n\z"), "rig world: a build into the fenced root, one summary line");
            Check(_rigDataDirAsks == asks, "rig world: the launcher's real data folder is never asked for");
            Check(outRun.IndexOf(tmp, StringComparison.OrdinalIgnoreCase) < 0 && outRun.IndexOf(Environment.UserName, StringComparison.OrdinalIgnoreCase) < 0, "rig world: the summary holds no path or user name");
            Check(File.Exists(Path.Combine(cur, "world.json")) && Directory.Exists(Path.Combine(data, "art", "world-art-rig")) &&
                Directory.GetFileSystemEntries(root).Select(Path.GetFileName).SequenceEqual(new[] { AppInfo.DataFolderName }) &&
                Directory.GetFileSystemEntries(data).Select(Path.GetFileName).OrderBy(n => n, StringComparer.Ordinal).SequenceEqual(new[] { "art", "world" }),
                "rig world: <root>\\CoopModLauncher\\world\\current and \\art, a data folder's layout, nothing else");
            Func<string> snap = () => string.Join("|", Directory.GetFileSystemEntries(Path.Combine(data, "world"), "*", SearchOption.AllDirectories)
                .OrderBy(n => n, StringComparer.Ordinal).Select(f => f + ":" + (File.Exists(f) ? new FileInfo(f).Length + "@" + File.GetLastWriteTimeUtc(f).Ticks : "dir")));
            string s1 = snap();
            System.Threading.Thread.Sleep(50);
            rc = RigRun(root, fake, out outRun);
            Check(rc == 0 && outRun.StartsWith("rig world: ok, ") && snap() == s1, "rig world: a rerun with unchanged art says ok and writes nothing in world");
            Check(_rigDataDirAsks == asks, "rig world: the rerun never asks for the real data folder either");

            // two games: refused, nothing built
            string root2 = FakeRigRepo(tmp, "two", Ignore);
            rc = RigRun(root2, (r, artRoot) => { var d = FakeWorldSources(artRoot, "two", 0); d.Remove("kro"); return d; }, out outRun);
            Check(rc == RigNotAllGames && outRun == "rig world: refused: the world is built only with all three games (missing kro)" + Environment.NewLine &&
                !Directory.Exists(Path.Combine(root2, AppInfo.DataFolderName, "world")), "rig world: two games refuse with a plain line and build nothing");
        }
    }
}
