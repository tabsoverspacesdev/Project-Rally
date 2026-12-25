// Self tests for applying an update (src/SelfUpdate.cs). Every file is in the test's temp
// folder: a fake install holds a stand-in old launcher (FakeInjector.exe, file version
// 0.0.0) and the new launcher is this build's own CoopModLauncher.exe, packed into a
// release zip the way the release script will. Nothing is started: a fake host plays the
// new launcher and its window.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Web.Script.Serialization;

namespace CoopLauncher
{
    internal sealed class FakeChild : IApplyChild
    {
        public bool Exited, Killed;
        public bool HasExited { get { return Exited; } }
        public void Kill() { Killed = true; Exited = true; }
    }

    internal sealed class FakeHost : IApplyHost
    {
        public DateTime T = DateTime.UtcNow;
        public bool OldExits = true;
        public readonly List<string> Started = new List<string>();
        public Func<string, string, IApplyChild> OnStart = (e, a) => new FakeChild();
        public DateTime Now { get { return T; } }
        public void Sleep(int ms) { T = T.AddMilliseconds(ms); }
        public bool WaitForOld(int pid, string oldExe, int ms) { return OldExits; }
        public IApplyChild Start(string exe, string args)
        {
            Started.Add(Path.GetFileName(exe) + " " + args);
            return OnStart(exe, args);
        }
    }

    internal static partial class Tests
    {
        [DllImport("kernel32", EntryPoint = "LoadLibraryExW", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern IntPtr LoadLibraryExW2(string path, IntPtr file, uint flags);
        [DllImport("kernel32")]
        static extern bool FreeLibrary(IntPtr m);

        static byte[] U(string s) { return Encoding.UTF8.GetBytes(s); }

        // Stage with the zip's hash as Download would hand it over (checked, in memory).
        static string StageT(string zip, string ver, string inst, string current)
        {
            string exeSha;
            return SelfUpdate.Stage(zip, Sha(File.ReadAllBytes(zip)), ver, inst, current, out exeSha);
        }

        static byte[] ManifestBytes(string version, Dictionary<string, byte[]> files)
        {
            var f = new Dictionary<string, object>();
            foreach (var kv in files) f[kv.Key] = Sha(kv.Value);
            return U(new JavaScriptSerializer().Serialize(new Dictionary<string, object> { { "version", version }, { "files", f } }));
        }

        // A release zip: one top folder, the files, and manifest.json (unless left out).
        static void MakeZip(string path, IEnumerable<KeyValuePair<string, byte[]>> entries, int symlinkAt)
        {
            if (File.Exists(path)) File.Delete(path);
            using (var fs = new FileStream(path, FileMode.CreateNew))
            using (var z = new ZipArchive(fs, ZipArchiveMode.Create))
            {
                int i = 0;
                foreach (var kv in entries)
                {
                    var e = z.CreateEntry(kv.Key);
                    if (i++ == symlinkAt) e.ExternalAttributes = unchecked((int)(0xA1FFu << 16));
                    using (var s = e.Open()) s.Write(kv.Value, 0, kv.Value.Length);
                }
            }
        }

        static List<KeyValuePair<string, byte[]>> Entries(string top, Dictionary<string, byte[]> files, byte[] manifest)
        {
            var l = files.Select(kv => new KeyValuePair<string, byte[]>(top + "/" + kv.Key, kv.Value)).ToList();
            if (manifest != null) l.Add(new KeyValuePair<string, byte[]>(top + "/manifest.json", manifest));
            return l;
        }

        // Every file of the install outside the update's own dot folders: path -> hash.
        static Dictionary<string, string> Snapshot(string dir)
        {
            var d = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            foreach (var f in Directory.GetFiles(dir, "*", SearchOption.AllDirectories))
            {
                string rel = f.Substring(dir.Length + 1);
                if (rel.StartsWith(".")) continue;
                d[rel] = ModInstaller.FileSha256(f);
            }
            return d;
        }

        static bool Same(Dictionary<string, string> a, Dictionary<string, string> b)
        {
            return a.Count == b.Count && a.All(kv => b.ContainsKey(kv.Key) && b[kv.Key] == kv.Value);
        }

        static void CopyTree(string from, string to)
        {
            Directory.CreateDirectory(to);
            foreach (var f in Directory.GetFiles(from)) File.Copy(f, Path.Combine(to, Path.GetFileName(f)));
            foreach (var d in Directory.GetDirectories(from)) CopyTree(d, Path.Combine(to, Path.GetFileName(d)));
        }

        static void SelfUpdateTests(string tmp)
        {
            string here = AppDomain.CurrentDomain.BaseDirectory;
            string built = Path.GetFullPath(Path.Combine(here, "..", SelfUpdate.ExeName));
            string fakeOld = Path.Combine(here, "FakeInjector.exe");
            string ver = BuildInfo.Version;
            Check(File.Exists(built) && FileVersionInfo.GetVersionInfo(built).FileVersion == ver + ".0", "self: this build's launcher is the new version");
            Check(FileVersionInfo.GetVersionInfo(fakeOld).FileVersion == "0.0.0.0", "self: the stand-in old launcher is version 0.0.0");

            // The old install, kept as a template; each case works on a fresh copy.
            string root = Path.Combine(tmp, "self");
            string tpl = Path.Combine(root, "template");
            var oldFiles = new Dictionary<string, byte[]>
            {
                { SelfUpdate.ExeName, File.ReadAllBytes(fakeOld) }, { "ui/app.js", U("old app") }, { "ui/old.css", U("old only") }, { "CHANGELOG.md", U("old log") },
            };
            foreach (var kv in oldFiles) { Directory.CreateDirectory(Path.GetDirectoryName(Path.Combine(tpl, kv.Key))); File.WriteAllBytes(Path.Combine(tpl, kv.Key.Replace('/', '\\')), kv.Value); }
            File.WriteAllBytes(Path.Combine(tpl, "manifest.json"), ManifestBytes("0.0.0", oldFiles));
            File.WriteAllText(Path.Combine(tpl, "player-notes.txt"), "not ours, never touched");
            var original = Snapshot(tpl);

            var newFiles = new Dictionary<string, byte[]>
            {
                { SelfUpdate.ExeName, File.ReadAllBytes(built) }, { "ui/app.js", U("new app") }, { "ui/sub/new.css", U("new only") }, { "CHANGELOG.md", U("new log") },
            };
            byte[] newMan = ManifestBytes(ver, newFiles);
            string zip = Path.Combine(root, "Mod-" + ver + "-win64.zip");
            Directory.CreateDirectory(root);
            MakeZip(zip, Entries("Mod", newFiles, newMan), -1);
            int caseNo = 0;
            Func<string> freshInstall = () => { string d = Path.Combine(root, "inst" + (caseNo++)); CopyTree(tpl, d); return d; };

            // ---- stage ----
            string inst = freshInstall();
            string exe = StageT(zip, ver, inst, "0.0.0");
            Check(exe == Path.Combine(SelfUpdate.StageDir(inst, ver), SelfUpdate.ExeName) && File.Exists(exe), "stage: unpacked into .update-<ver> inside the install");
            Check(Same(Snapshot(inst), original), "stage: the install itself is untouched");
            ThrowsMsg(() => StageT(zip, ver, inst, ver), "isn't newer", "stage: not newer refused");
            {
                string e2;
                ThrowsMsg(() => SelfUpdate.Stage(zip, new string('0', 64), ver, freshInstall(), "0.0.0", out e2), "changed after its download", "stage: a zip that isn't the checked one is refused (S176-6)");
            }

            Action<string, List<KeyValuePair<string, byte[]>>, int> bad = (what, entries, link) =>
            {
                string bz = Path.Combine(root, "bad.zip"), bi = freshInstall();
                MakeZip(bz, entries, link);
                ThrowsMsg(() => StageT(bz, ver, bi, "0.0.0"), "", "stage: " + what + " refused");
                Check(!Directory.Exists(SelfUpdate.StageDir(bi, ver)) && Same(Snapshot(bi), original) && !File.Exists(Path.Combine(root, "evil.txt")), "stage: " + what + " left nothing behind");
            };
            Func<string, byte[], List<KeyValuePair<string, byte[]>>> plus = (name, bytes) =>
            {
                var l = Entries("Mod", newFiles, newMan);
                l.Add(new KeyValuePair<string, byte[]>(name, bytes));
                return l;
            };
            bad("a file outside the top folder", plus("evil.txt", U("x")), -1);
            bad("'..'", plus("Mod/../evil.txt", U("x")), -1);
            bad("an absolute name", plus("/evil.txt", U("x")), -1);
            bad("a drive name", plus("Mod/C:evil.txt", U("x")), -1);
            bad("a stream name", plus("Mod/ui/app.js:evil", U("x")), -1);
            bad("a backslash", plus("Mod/ui\\evil.txt", U("x")), -1);
            bad("a device name", plus("Mod/CON.txt", U("x")), -1);
            bad("a trailing dot", plus("Mod/evil.", U("x")), -1);
            bad("a leading dot", plus("Mod/.old-0.0.0/x", U("x")), -1);
            bad("names equal but for case", plus("Mod/ui/APP.js", U("x")), -1);
            bad("two top folders", plus("Other/x.txt", U("x")), -1);
            bad("a file the manifest doesn't list", plus("Mod/extra.txt", U("x")), -1);
            bad("a symlink entry", Entries("Mod", newFiles, newMan), 1);
            bad("no manifest", Entries("Mod", newFiles, null), -1);
            var missing = new Dictionary<string, byte[]>(newFiles);
            missing.Remove("CHANGELOG.md");
            bad("a listed file missing", Entries("Mod", missing, newMan), -1);
            var changed = new Dictionary<string, byte[]>(newFiles);
            changed["ui/app.js"] = U("tampered");
            bad("a file that doesn't match the manifest", Entries("Mod", changed, newMan), -1);
            bad("a manifest for another version", Entries("Mod", newFiles, ManifestBytes("9.9.9", newFiles)), -1);
            var notNew = new Dictionary<string, byte[]>(newFiles);
            notNew[SelfUpdate.ExeName] = File.ReadAllBytes(fakeOld);
            bad("a launcher whose own version differs", Entries("Mod", notNew, ManifestBytes(ver, notNew)), -1);
            Check(ReleaseManifest.PathOk("ui/app.js") && !ReleaseManifest.PathOk("ui//x") && !ReleaseManifest.PathOk("nul") && !ReleaseManifest.PathOk("a/com1.txt") && !ReleaseManifest.PathOk("a "), "manifest: path rules");

            // ---- swap and rollback, with a crash at every step ----
            var nm = ReleaseManifest.Parse(newMan);
            var om = ReleaseManifest.Parse(File.ReadAllBytes(Path.Combine(tpl, "manifest.json")));
            bool allBack = true;
            int noExeSwap = 0, noExeRollback = 0;
            string exeAt = null;
            for (int k = -1; k <= 11; k++)
            {
                foreach (int j in (k == -1 ? Enumerable.Range(-1, 14).ToArray() : new[] { -1, 0, 2, 5 }))
                {
                    string ci = freshInstall();
                    StageT(zip, ver, ci, "0.0.0");
                    try { SelfUpdate.Swap(ci, "0.0.0", ver, nm, om, k); } catch (IOException) { }
                    exeAt = Path.Combine(ci, SelfUpdate.ExeName);
                    if (j == -1 && !File.Exists(exeAt)) noExeSwap++;
                    if (k == -1 && j == -1)
                    {
                        var after = Snapshot(ci);
                        Check(after.Count == 6 && after["ui\\app.js"] == Sha(U("new app")) && after.ContainsKey("ui\\sub\\new.css") && !after.ContainsKey("ui\\old.css") &&
                            after["player-notes.txt"] == original["player-notes.txt"] && after["manifest.json"] == Sha(newMan), "swap: new files in, old-only file out, the player's own file untouched");
                    }
                    try { SelfUpdate.Rollback(ci, j); } catch (IOException) { }
                    if (k == -1 && j >= 0 && !File.Exists(exeAt)) noExeRollback++;
                    if (SelfUpdate.HasJournal(ci)) SelfUpdate.Rollback(ci, -1);
                    if (!Same(Snapshot(ci), original) || SelfUpdate.HasJournal(ci)) { allBack = false; Console.WriteLine("  not restored: swap crash " + k + ", rollback crash " + j); }
                    SelfUpdate.DeleteTree(ci);
                }
            }
            Check(allBack, "rollback: after a crash at any step of the swap, and again in the rollback, the install is as it was");
            Check(noExeSwap == 1, "swap: the launcher exe is in place at every crash point but one (between its two renames), got " + noExeSwap);
            Check(noExeRollback == 1, "rollback: the launcher exe is in place at every crash point but one, got " + noExeRollback);

            // ---- apply, with a fake new launcher ----
            string data = Path.Combine(root, "data");
            Func<string> staged = () =>
            {
                string i = freshInstall();
                StageT(zip, ver, i, "0.0.0");
                Directory.CreateDirectory(Path.Combine(data, "updates", ver));
                return i;
            };
            inst = staged();
            var host = new FakeHost();
            string ai = inst;
            host.OnStart = (e, a) =>
            {
                if (a.StartsWith("--updated-from")) Check(SelfUpdate.Confirm(ai, ver, data), "apply: the new launcher confirms once its page is up");
                return new FakeChild();
            };
            Check(SelfUpdate.Apply(SelfUpdate.StageDir(inst, ver), ver, 1234, host) == "applied", "apply: confirmed update applied");
            Check(host.Started.Count == 1 && host.Started[0] == SelfUpdate.ExeName + " --updated-from 0.0.0", "apply: the new launcher starts by full path with fixed arguments");
            var applied = Snapshot(inst);
            Check(applied[SelfUpdate.ExeName] == Sha(newFiles[SelfUpdate.ExeName]) && !applied.ContainsKey("ui\\old.css") && applied.ContainsKey("player-notes.txt"), "apply: the install holds the new version");
            Check(!Directory.Exists(SelfUpdate.OldDir(inst, "0.0.0")) && !Directory.Exists(SelfUpdate.StageDir(inst, ver)) && !Directory.Exists(Path.Combine(data, "updates", ver)) && !SelfUpdate.HasJournal(inst),
                "apply: after the confirm, the old files, staging and download are gone");
            Check(!SelfUpdate.Confirm(inst, ver, data), "apply: a second confirm does nothing");

            Action<string, Func<FakeChild>> fails = (what, child) =>
            {
                string fi = staged();
                var h = new FakeHost();
                FakeChild c = null;
                h.OnStart = (e, a) => a.StartsWith("--updated-from") ? (c = child()) : new FakeChild();
                Check(SelfUpdate.Apply(SelfUpdate.StageDir(fi, ver), ver, 1234, h) == "rolled back", "apply: " + what + ", rolled back");
                Check(Same(Snapshot(fi), original) && !SelfUpdate.HasJournal(fi) && Directory.Exists(SelfUpdate.FailedDir(fi, ver)), "apply: " + what + ", the old launcher is back as it was");
                Check(h.Started.Count == 2 && h.Started[1] == SelfUpdate.ExeName + " --update-failed " + ver, "apply: " + what + ", the old launcher restarts and says so");
                Check(!SelfUpdate.Confirm(fi, ver, data), "apply: " + what + ", a late confirm can't win");
                if (c != null && !c.Exited) Check(false, "apply: " + what + ", the new launcher was left running");
            };
            fails("the new launcher closes before its page loads", () => new FakeChild { Exited = true });
            fails("the new launcher's page never loads", () => new FakeChild());
            {
                string fi = staged();
                var h = new FakeHost();
                h.OnStart = (e, a) => { if (a.StartsWith("--updated-from")) throw new System.ComponentModel.Win32Exception(193); return new FakeChild(); };
                Check(SelfUpdate.Apply(SelfUpdate.StageDir(fi, ver), ver, 1, h) == "rolled back" && Same(Snapshot(fi), original), "apply: a new launcher that won't start, rolled back");
            }
            {
                string fi = staged();
                var h = new FakeHost { OldExits = false };
                ThrowsMsg(() => SelfUpdate.Apply(SelfUpdate.StageDir(fi, ver), ver, 1, h), "didn't close", "apply: waits for the old launcher, or changes nothing");
                Check(Same(Snapshot(fi), original) && !SelfUpdate.HasJournal(fi) && h.Started.Count == 0, "apply: nothing changed while the old launcher runs");
                File.Copy(built, Path.Combine(fi, SelfUpdate.ExeName), true);
                var rh = new FakeHost();
                Check(SelfUpdate.Apply(SelfUpdate.StageDir(fi, ver), ver, 1, rh) == "refused" && !SelfUpdate.HasJournal(fi), "apply: never over the same or a newer launcher");
                Check(rh.Started.Count == 1 && rh.Started[0] == SelfUpdate.ExeName + " --update-failed " + ver, "apply: a refusal after the old launcher closed starts it again");
                ThrowsMsg(() => SelfUpdate.Apply(fi, ver, 1, new FakeHost()), "isn't a staged update", "apply: only from its own staging folder");
            }

            // A move that fails part way, inside Apply (S176-4): rolled back, the old launcher restarted.
            {
                bool allOk = true;
                for (int k = 0; k <= 9; k++)
                {
                    string fi = staged();
                    var h = new FakeHost();
                    SelfUpdate.SwapFailAfter = k;
                    string res;
                    try { res = SelfUpdate.Apply(SelfUpdate.StageDir(fi, ver), ver, 1, h); }
                    finally { SelfUpdate.SwapFailAfter = -1; }
                    bool ok = res == "rolled back" && Same(Snapshot(fi), original) && !SelfUpdate.HasJournal(fi) &&
                        h.Started.Count == 1 && h.Started[0] == SelfUpdate.ExeName + " --update-failed " + ver;
                    if (!ok) { allOk = false; Console.WriteLine("  failed move at step " + k + ": " + res + ", starts: " + string.Join("; ", h.Started)); }
                    SelfUpdate.DeleteTree(fi);
                }
                Check(allOk, "apply: a move failing at any step of the swap is rolled back and the old launcher restarts with --update-failed");
                string li = staged();
                var lh = new FakeHost();
                string lres;
                using (new FileStream(Path.Combine(li, "ui", "app.js"), FileMode.Open, FileAccess.Read, FileShare.Read))
                    lres = SelfUpdate.Apply(SelfUpdate.StageDir(li, ver), ver, 1, lh);
                Check(lres == "rolled back" && Same(Snapshot(li), original) && lh.Started.Count == 1 && lh.Started[0] == SelfUpdate.ExeName + " --update-failed " + ver,
                    "apply: a file held open by another program stops the swap; rolled back and restarted");

                // The rollback itself fails: the journal stays, the old launcher still starts, and
                // that start (--update-failed, so OnStart is forced) finishes the rollback.
                bool leftOk = true;
                foreach (int k in new[] { 2, 6, 9 })
                {
                    string ri = staged();
                    var fh = new FakeHost();
                    SelfUpdate.SwapFailAfter = k;
                    SelfUpdate.RollbackFailAfter = 1;
                    string rres;
                    try { rres = SelfUpdate.Apply(SelfUpdate.StageDir(ri, ver), ver, 1, fh); }
                    finally { SelfUpdate.SwapFailAfter = -1; SelfUpdate.RollbackFailAfter = -1; }
                    bool ok = rres == "left for the next start" && SelfUpdate.HasJournal(ri) && !File.Exists(Path.Combine(ri, SelfUpdate.ExeName + ".copy-tmp")) &&
                        fh.Started.Count == 1 && fh.Started[0] == SelfUpdate.ExeName + " --update-failed " + ver &&
                        SelfUpdate.OnStart(ri, data, DateTime.UtcNow, true) == "rolled back" && !SelfUpdate.HasJournal(ri) && Same(Snapshot(ri), original);
                    if (!ok) { leftOk = false; Console.WriteLine("  failed rollback after swap step " + k + ": " + rres + ", starts: " + string.Join("; ", fh.Started)); }
                    SelfUpdate.DeleteTree(ri);
                }
                Check(leftOk, "apply: a rollback that fails too keeps the journal, still restarts the old launcher, and that start rolls back");
                {
                    string ti = staged();
                    File.WriteAllBytes(Path.Combine(ti, SelfUpdate.ExeName + ".copy-tmp"), new byte[4096]);
                    Check(SelfUpdate.OnStart(ti, data, DateTime.UtcNow, false) == "ok" && !File.Exists(Path.Combine(ti, SelfUpdate.ExeName + ".copy-tmp")), "start: a copy-back cut short by a crash is removed");
                    SelfUpdate.DeleteTree(ti);
                }
            }

            // ---- a plain start after an update that never finished ----
            {
                string si = staged();
                SelfUpdate.Swap(si, "0.0.0", ver, nm, om, -1);
                Check(SelfUpdate.OnStart(si, data, DateTime.UtcNow, false) == "busy", "start: an update in progress, wait");
                Check(SelfUpdate.OnStart(si, data, DateTime.UtcNow.AddMinutes(3), false) == "rolled back" && Same(Snapshot(si), original), "start: a stale unfinished update is rolled back");
                Directory.CreateDirectory(SelfUpdate.OldDir(si, "1.2.3"));
                Directory.CreateDirectory(Path.Combine(si, ".update-7.7.7"));
                Check(SelfUpdate.OnStart(si, data, DateTime.UtcNow, false) == "ok" && !Directory.Exists(SelfUpdate.OldDir(si, "1.2.3")) && !Directory.Exists(SelfUpdate.FailedDir(si, ver)) &&
                    Directory.Exists(Path.Combine(si, ".update-7.7.7")), "start: leftovers removed, a fresh staging folder kept");
                File.WriteAllText(Path.Combine(si, SelfUpdate.JournalName), "{\"from\":\"..\\\\..\",\"to\":\"x\",\"phase\":\"moving\",\"time\":0}");
                Check(SelfUpdate.OnStart(si, data, DateTime.UtcNow, false) == "busy", "start: an unreadable fresh journal waits");
                File.SetLastWriteTimeUtc(Path.Combine(si, SelfUpdate.JournalName), DateTime.UtcNow.AddMinutes(-5));
                Check(SelfUpdate.OnStart(si, data, DateTime.UtcNow, false) == "ok" && !SelfUpdate.HasJournal(si) && Same(Snapshot(si), original), "start: an unreadable old journal is set aside; no path from it is used");
                // S176-5: stamps from the future count as stale; after --update-failed nothing waits.
                StageT(zip, ver, si, "0.0.0");
                SelfUpdate.Swap(si, "0.0.0", ver, nm, om, -1);
                Check(SelfUpdate.OnStart(si, data, DateTime.UtcNow.AddYears(-5), false) == "rolled back" && Same(Snapshot(si), original), "start: a journal stamped in the future is rolled back, not waited for");
                StageT(zip, ver, si, "0.0.0");
                SelfUpdate.Swap(si, "0.0.0", ver, nm, om, -1);
                Check(SelfUpdate.OnStart(si, data, DateTime.UtcNow, true) == "rolled back" && Same(Snapshot(si), original), "start: after --update-failed a fresh journal is rolled back at once");
                File.WriteAllText(Path.Combine(si, SelfUpdate.JournalName), "not json");
                File.SetLastWriteTimeUtc(Path.Combine(si, SelfUpdate.JournalName), DateTime.UtcNow.AddYears(900));
                Check(SelfUpdate.OnStart(si, data, DateTime.UtcNow, false) == "ok" && !SelfUpdate.HasJournal(si), "start: an unreadable journal dated in the future is set aside");
            }

            // ---- links are never followed ----
            {
                string victim = Path.Combine(root, "victim"), tree = Path.Combine(root, "tree");
                Directory.CreateDirectory(victim);
                File.WriteAllText(Path.Combine(victim, "keep.txt"), "keep");
                Directory.CreateDirectory(tree);
                if (Junction(Path.Combine(tree, "link"), victim))
                {
                    SelfUpdate.DeleteTree(tree);
                    Check(!Directory.Exists(tree) && File.Exists(Path.Combine(victim, "keep.txt")), "links: deleting a folder removes a junction in it, not what it points to");
                    string li = staged();
                    SelfUpdate.DeleteTree(Path.Combine(li, "ui"));
                    Junction(Path.Combine(li, "ui"), victim);
                    ThrowsMsg(() => SelfUpdate.Swap(li, "0.0.0", ver, nm, om, -1), "is a link", "links: a junction in the install stops the swap");
                    Check(File.Exists(Path.Combine(victim, "keep.txt")) && !SelfUpdate.HasJournal(li), "links: nothing moved through it");
                    SelfUpdate.DeleteTree(Path.Combine(li, "ui"));
                }
                else Check(false, "links: could not make a test junction");
            }

            // ---- a running image can be renamed (the applier moves its own exe) ----
            {
                string dll = Path.Combine(root, "img", "a.dll");
                Directory.CreateDirectory(Path.GetDirectoryName(dll));
                File.Copy(Path.GetFullPath(Path.Combine(here, "..", "WebView2Loader.dll")), dll);
                IntPtr m = LoadLibraryExW2(dll, IntPtr.Zero, 0x1);
                bool moved = false;
                try { File.Move(dll, Path.Combine(root, "img", "b.dll")); moved = true; } catch (IOException) { }
                Check(m != IntPtr.Zero && moved, "rename: a file mapped as a running image can be moved");
                if (m != IntPtr.Zero) FreeLibrary(m);
            }

            // ---- the switch's setting ----
            {
                string cfg = Path.Combine(root, "cfg", "launcher.json");
                Check(LauncherConfig.Load(cfg).checkUpdates, "config: checks on by default");
                var c = LauncherConfig.Load(cfg);
                c.checkUpdates = false;
                c.Save(cfg);
                Check(!LauncherConfig.Load(cfg).checkUpdates, "config: off is kept");
                File.WriteAllText(cfg, "{\"located\":{}}");
                Check(LauncherConfig.Load(cfg).checkUpdates, "config: an older file without the key stays on");
            }

            ReapplyTests(tmp);
            EndToEndTests(root, newFiles, newMan, ver, tpl, original);
        }

        static bool Junction(string link, string target)
        {
            string cmd = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "cmd.exe");
            var p = Process.Start(new ProcessStartInfo(cmd, "/c mklink /J \"" + link + "\" \"" + target + "\"") { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true });
            p.StandardOutput.ReadToEnd();
            p.WaitForExit(10000);
            return Directory.Exists(link) && SelfUpdate.IsReparse(link);
        }

        // Co-op after the update: through a fake installer, in a fake game.
        static void ReapplyTests(string tmp)
        {
            var spec = GameSpec.ByKey("kr1");
            string dir = Path.Combine(tmp, "reapply game");
            Directory.CreateDirectory(dir);
            string exe = Path.Combine(dir, spec.ExeName);
            FakeGame.Write(exe, null, false);
            var m = new ModInstaller(new FakeEngine(), true, null);
            Func<FoundGame> find = () => Detect.FromFolder(spec, dir, null);
            Check(SelfUpdate.ReapplyCoop(new[] { find() }, m).Count == 0, "reapply: a game without co-op is left alone");
            m.Act(find(), "install");
            File.WriteAllText(Path.Combine(dir, "fake_mod_version"), "3");
            var r = SelfUpdate.ReapplyCoop(new[] { find() }, m);
            bool upd;
            Check(r.Count == 1 && (string)r[0]["result"] == "updated" && FakeGame.Read(exe, out upd) == "3", "reapply: an older co-op is updated to the new version");
            r = SelfUpdate.ReapplyCoop(new[] { find() }, m);
            Check(r.Count == 1 && (string)r[0]["result"] == "current", "reapply: a current co-op is left as it is");
            File.WriteAllText(Path.Combine(dir, "fake_mod_version"), "4");
            File.WriteAllText(Path.Combine(dir, "fake_fail_install"), "");
            r = SelfUpdate.ReapplyCoop(new[] { find() }, m);
            Check(r.Count == 1 && (string)r[0]["result"] == "failed" && ((string)r[0]["message"]).Contains("fake install failure") && FakeGame.Read(exe, out upd) == "3", "reapply: a failure is reported and the game keeps its co-op");
            File.Delete(Path.Combine(dir, "fake_fail_install"));
            r = SelfUpdate.ReapplyCoop(new[] { find() }, new ModInstaller(null, true, null));
            Check(r.Count == 1 && (string)r[0]["result"] == "skipped", "reapply: no installer in the build, skipped with the reason");
            var other = Detect.FromFolder(GameSpec.ByKey("krf"), dir, null);
            Check(SelfUpdate.ReapplyCoop(new[] { other }, m).Count == 0, "reapply: games without co-op aren't touched");
        }

        // The whole chain against a fake release feed: check, signed download, stage, apply.
        static void EndToEndTests(string root, Dictionary<string, byte[]> newFiles, byte[] newMan, string ver, string tpl, Dictionary<string, string> original)
        {
            var key = NewKey();
            string zipName = "Mod-" + ver + "-win64.zip", zipPath = Path.Combine(root, "e2e.zip");
            MakeZip(zipPath, Entries("Mod", newFiles, newMan), -1);
            byte[] zip = File.ReadAllBytes(zipPath);
            byte[] sums = U(Sha(zip).ToLowerInvariant() + "  " + zipName + "\n");
            using (var srv = new FakeFeed())
            {
                string dl = "/owner/repo/releases/download/v" + ver + "/";
                srv.Handler = (path, inm) =>
                {
                    if (path == "/repos/owner/repo/releases/latest")
                        return new FakeResp { Body = U("{\"tag_name\":\"v" + ver + "\",\"assets\":[" +
                            "{\"name\":\"" + zipName + "\",\"browser_download_url\":\"" + srv.Base + dl + zipName + "\"}," +
                            "{\"name\":\"SHA256SUMS.txt\",\"browser_download_url\":\"" + srv.Base + dl + "SHA256SUMS.txt\"}," +
                            "{\"name\":\"SHA256SUMS.txt.sig\",\"browser_download_url\":\"" + srv.Base + dl + "SHA256SUMS.txt.sig\"}]}") };
                    if (path == dl + zipName) return new FakeResp { Body = zip };
                    if (path == dl + "SHA256SUMS.txt") return new FakeResp { Body = sums };
                    if (path == dl + "SHA256SUMS.txt.sig") return new FakeResp { Body = SignB64(key, sums) };
                    return new FakeResp { Status = 404 };
                };
                string data = Path.Combine(root, "e2e-data"), inst = Path.Combine(root, "e2e-inst");
                CopyTree(tpl, inst);
                var u = new Updater(new UpdateFeed(srv.Base, srv.Base, "owner", "repo", null, true), "0.0.0", data, Pub(key)) { TimeoutMs = 5000 };
                Check((string)u.Check(false)["state"] == "newer", "e2e: the fake feed offers " + ver);
                string zipSha, exeSha;
                string got = u.Download(out zipSha);
                string exe = SelfUpdate.Stage(got, zipSha, ver, inst, "0.0.0", out exeSha);
                Check(zipSha == Sha(zip) && exeSha == Sha(newFiles[SelfUpdate.ExeName]), "e2e: the checked hashes travel in memory from Download to Stage to StartApplier");
                var host = new FakeHost();
                host.OnStart = (e, a) => { if (a.StartsWith("--updated-from")) SelfUpdate.Confirm(inst, ver, data); return new FakeChild(); };
                Check(SelfUpdate.Apply(Path.GetDirectoryName(exe), ver, 1, host) == "applied" &&
                    ModInstaller.FileSha256(Path.Combine(inst, SelfUpdate.ExeName)) == Sha(newFiles[SelfUpdate.ExeName]) &&
                    !Directory.Exists(Path.Combine(data, "updates", ver)), "e2e: checked, downloaded, verified, staged, applied and cleaned up");
                Check(!Same(Snapshot(inst), original), "e2e: the install changed");
            }
        }
    }
}
