// Self tests for the launcher's file handling. Built and run by ..\build.ps1 -Test.
// Every file written is in a new temp folder; the player's real settings are only
// ever read (and copied) by --real-copy, never written.
//
//   LauncherTests.exe               fixtures only
//   LauncherTests.exe --real-copy   also round-trips temp copies of this PC's settings.lua files
//   LauncherTests.exe --detect      also lists the games found on this PC
//   LauncherTests.exe --art         also reads every found game's art into a temp cache
//   LauncherTests.exe --status      also reads the built-in installer's status (read only) of
//                                   every found game
//   LauncherTests.exe --stub-cli ...  one built-in installer call on a fake exe, for
//                                   tests/cross_check.py (see StubInstallTests.cs)
// The install tests run on fake game exes in the temp folder (FakeEngine, and the
// built-in installer in StubInstallTests.cs); no real game file is ever written.
using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Text;

namespace CoopLauncher
{
    internal static partial class Tests
    {
        // ---- the game's lua51.dll, only to compile test chunks to bytecode ----
        [System.Runtime.InteropServices.DllImport("kernel32", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
        static extern IntPtr LoadLibraryExW(string path, IntPtr file, uint flags);
        [System.Runtime.InteropServices.DllImport("kernel32", CharSet = System.Runtime.InteropServices.CharSet.Ansi)]
        static extern IntPtr GetProcAddress(IntPtr module, string name);
        [System.Runtime.InteropServices.UnmanagedFunctionPointer(System.Runtime.InteropServices.CallingConvention.Cdecl)]
        delegate IntPtr NewStateFn();
        [System.Runtime.InteropServices.UnmanagedFunctionPointer(System.Runtime.InteropServices.CallingConvention.Cdecl)]
        delegate int LoadBufferFn(IntPtr L, byte[] b, UIntPtr n, byte[] name);
        [System.Runtime.InteropServices.UnmanagedFunctionPointer(System.Runtime.InteropServices.CallingConvention.Cdecl)]
        delegate int WriterFn(IntPtr L, IntPtr p, UIntPtr sz, IntPtr ud);
        [System.Runtime.InteropServices.UnmanagedFunctionPointer(System.Runtime.InteropServices.CallingConvention.Cdecl)]
        delegate int DumpFn(IntPtr L, WriterFn w, IntPtr ud);
        [System.Runtime.InteropServices.UnmanagedFunctionPointer(System.Runtime.InteropServices.CallingConvention.Cdecl)]
        delegate void CloseFn(IntPtr L);

        static T Fn<T>(IntPtr m, string n) where T : class
        {
            return System.Runtime.InteropServices.Marshal.GetDelegateForFunctionPointer(GetProcAddress(m, n), typeof(T)) as T;
        }

        static byte[] Compile(string dll, string source)
        {
            IntPtr m = LoadLibraryExW(dll, IntPtr.Zero, 0x8);
            IntPtr L = Fn<NewStateFn>(m, "luaL_newstate")();
            var src = Encoding.ASCII.GetBytes(source);
            if (Fn<LoadBufferFn>(m, "luaL_loadbuffer")(L, src, new UIntPtr((ulong)src.Length), Encoding.ASCII.GetBytes("=t\0")) != 0) throw new Exception("test chunk did not compile");
            var ms = new MemoryStream();
            WriterFn w = (l, p, sz, ud) =>
            {
                var b = new byte[(int)sz.ToUInt64()];
                System.Runtime.InteropServices.Marshal.Copy(p, b, 0, b.Length);
                ms.Write(b, 0, b.Length);
                return 0;
            };
            Fn<DumpFn>(m, "lua_dump")(L, w, IntPtr.Zero);
            GC.KeepAlive(w);
            Fn<CloseFn>(m, "lua_close")(L);
            return ms.ToArray();
        }

        // Atlas reading is bounded: text chunks are refused, and a looping chunk stops.
        static void AtlasBoundsTests(string dll)
        {
            using (var r = new LuaAtlasReader(dll))
                Throws<InvalidDataException>(() => r.Read(Encoding.ASCII.GetBytes("return {}"), "text"), "atlas: text chunk refused");
            byte[] table = Compile(dll, "return { f = { a_name = 'p.png', f_quad = {1,2,3,4}, size = {5,6}, trim = {0,0,0,0}, a_size = {7,8} } }");
            using (var r = new LuaAtlasReader(dll))
                Check(r.Read(table, "table").ContainsKey("f"), "atlas: bytecode table read");
            byte[] loop = Compile(dll, "while true do end");
            var t0 = DateTime.UtcNow;
            using (var r = new LuaAtlasReader(dll))
                Throws<InvalidDataException>(() => r.Read(loop, "loop"), "atlas: endless chunk stopped");
            double ms = (DateTime.UtcNow - t0).TotalMilliseconds;
            Console.WriteLine("  endless chunk stopped after " + (int)ms + " ms");
            Check(ms < 10000, "atlas: endless chunk stopped within 10 s");
        }

        static int _fail, _pass;
        static readonly Encoding Latin1 = Encoding.GetEncoding(28591);

        static void Check(bool ok, string what)
        {
            if (ok) _pass++;
            else { _fail++; Console.WriteLine("FAIL: " + what); }
        }

        static void Throws<TEx>(Action a, string what) where TEx : Exception
        {
            try { a(); Check(false, what + " (no exception)"); }
            catch (TEx) { Check(true, what); }
            catch (Exception ex) { Check(false, what + " (threw " + ex.GetType().Name + ")"); }
        }

        static void ThrowsMsg(Action a, string part, string what)
        {
            try { a(); Check(false, what + " (no exception)"); }
            catch (InvalidOperationException ex)
            {
                Check(ex.Message.Contains(part), what);
                if (!ex.Message.Contains(part)) Console.WriteLine("  message was: " + ex.Message);
            }
            catch (Exception ex) { Check(false, what + " (threw " + ex.GetType().Name + ")"); }
        }

        // 0.0.2: co-op in Frontiers and Origins on their own (CoopReady), through the same fake installer:
        // the target is the game's own exe, never its .vanilla.exe copy; after a launcher update an
        // older co-op in Origins is put on the new version. Then the Rally Settings folders and g=.
        static void StandaloneCoopRows(string tmp, ModInstaller m, FakeEngine fake)
        {
            bool upd;
            foreach (var key in new[] { "krf", "kro" })
            {
                var sp = GameSpec.ByKey(key);
                Check(sp != null && sp.CoopReady, "standalone: " + key + " is a co-op game");
                string sd = Path.Combine(tmp, "standalone " + key);
                Directory.CreateDirectory(sd);
                string sx = Path.Combine(sd, sp.ExeName);
                FakeGame.Write(sx, null, false);
                var sg = new FoundGame { Spec = sp, Folder = sd, Exe = sx, StateFlags = -1 };
                Check((string)m.Status(sg)["state"] == "not_installed" && fake.Calls.Last() == "status|" + sx, "standalone: CheckTarget takes " + sp.ExeName);
                var r = m.Act(sg, "install");
                Check((string)r["state"] == "installed" && FakeGame.Read(sx, out upd) == "2" && fake.Calls.Contains("install|" + sx), "standalone: co-op installs into " + sp.ExeName);
                string vx = Path.Combine(sd, Path.GetFileNameWithoutExtension(sp.ExeName) + ".vanilla.exe");
                File.Copy(sx, vx);
                ThrowsMsg(() => m.Status(new FoundGame { Spec = sp, Folder = sd, Exe = vx, StateFlags = -1 }), "is not " + sp.ExeName, "standalone: " + Path.GetFileName(vx) + " is never a target");
                if (key != "kro") continue;
                File.WriteAllText(Path.Combine(sd, "fake_mod_version"), "3");
                var rr = SelfUpdate.ReapplyCoop(new[] { sg }, m);
                Check(rr.Count == 1 && (string)rr[0]["game"] == "kro" && (string)rr[0]["result"] == "updated" && FakeGame.Read(sx, out upd) == "3",
                    "standalone: after a launcher update an older co-op in Origins is updated");
            }

            // Rally Settings go to every found co-op game's save folder (Kingdom Rush first, read back)
            string ad = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
            Func<string, FoundGame> fg = k => new FoundGame { Spec = GameSpec.ByKey(k), Folder = tmp, Exe = Path.Combine(tmp, GameSpec.ByKey(k).ExeName), StateFlags = -1 };
            var three = new Dictionary<string, FoundGame> { { "kro", fg("kro") }, { "kr1", fg("kr1") }, { "krf", fg("krf") } };
            var folders = Launcher.OptionFolders(three);
            Check(folders.SequenceEqual(new[] { "kingdom_rush", "kingdom_rush_frontiers", "kingdom_rush_origins" }.Select(n => Path.Combine(ad, n))),
                "options: all three games' save folders, Kingdom Rush first");
            var noKr1 = new Dictionary<string, FoundGame> { { "kro", fg("kro") }, { "krf", fg("krf") } };
            Check(Launcher.OptionFolders(noKr1).SequenceEqual(new[] { Path.Combine(ad, "kingdom_rush_frontiers"), Path.Combine(ad, "kingdom_rush_origins") }),
                "options: Frontiers and Origins alone get their own folders");
            var bad = fg("krf"); bad.Problem = "x";
            Check(Launcher.OptionFolders(new Dictionary<string, FoundGame> { { "krf", bad } }).SequenceEqual(new[] { Path.Combine(ad, "kingdom_rush") }) &&
                  Launcher.OptionFolders(null).SequenceEqual(new[] { Path.Combine(ad, "kingdom_rush") }),
                "options: no usable game: Kingdom Rush's folder, as before");
            string od = Path.Combine(tmp, "options-all");
            string fa = Path.Combine(od, "a"), fb = Path.Combine(od, "b"), fc = Path.Combine(od, "c");
            Directory.CreateDirectory(fa); Directory.CreateDirectory(fc);
            var list = new List<string> { fa, fb, fc };
            int wrote = Launcher.SetOptionAll(list, CoopOptions.LockCursor, false);
            Check(wrote == 2 && !CoopOptions.LockCursorIn(fa) && !CoopOptions.LockCursorIn(fc) && !Directory.Exists(fb),
                "options: written to every game's save folder that exists; a game never started is skipped");
            Launcher.SetOptionAll(list, CoopOptions.ShowPing, false);
            Check(File.ReadAllText(Path.Combine(fc, CoopOptions.FileName)) == "lock_cursor = false\nshow_ping = false\n" && !CoopOptions.ShowPingIn(fa),
                "options: a second option lands in each folder too");
            ThrowsMsg(() => Launcher.SetOptionAll(new List<string> { fb }, CoopOptions.ShowPing, true), "save folder yet", "options: no save folder made yet anywhere: the first folder's refusal");

            // H1: g= counts a folder picked by hand only as Kingdom Rush's sibling in a Steam library
            string lib = Path.Combine(tmp, "h1", "steamapps", "common");
            Func<string, string, bool, FoundGame> at = (k, f, located) => new FoundGame { Spec = GameSpec.ByKey(k), Folder = f, Exe = Path.Combine(f, GameSpec.ByKey(k).ExeName), StateFlags = -1, Located = located };
            var k1 = at("kr1", Path.Combine(lib, "Kingdom Rush"), false);
            Check(Launcher.FuseCounts(k1, at("krf", Path.Combine(tmp, "elsewhere", "KRF"), false)), "fuse g=: a Steam-found Frontiers counts");
            Check(!Launcher.FuseCounts(k1, at("krf", Path.Combine(tmp, "elsewhere", "KRF"), true)), "fuse g=: a Frontiers picked by hand elsewhere doesn't count");
            Check(Launcher.FuseCounts(k1, at("kro", Path.Combine(lib, "Kingdom Rush Origins"), true)), "fuse g=: a hand-picked Origins next to Kingdom Rush in steamapps\\common counts");
            var k1x = at("kr1", Path.Combine(tmp, "h1x", "games", "Kingdom Rush"), true);
            Check(!Launcher.FuseCounts(k1x, at("kro", Path.Combine(tmp, "h1x", "games", "Kingdom Rush Origins"), true)), "fuse g=: siblings outside a Steam library don't count");
            var unusable = at("krf", Path.Combine(lib, "KRF"), false); unusable.Problem = "x";
            Check(!Launcher.FuseCounts(k1, unusable) && !Launcher.FuseCounts(k1, null), "fuse g=: a missing or unusable game doesn't count");

            // Add-ons stay Kingdom Rush's only (Coming soon), though Frontiers and Origins are CoopReady
            string la = File.ReadAllText(Path.Combine(Path.GetFullPath(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "..", "..", "src")), "Launcher.cs")).Replace("\r\n", "\n");
            Check(la.Contains("if (spec == null || !spec.CoopReady || spec.Key != \"kr1\") throw new ArgumentException(\"unknown game\");"),
                "addons: CoopGame still refuses every game but Kingdom Rush");
        }

        // Install, update and remove through a fake installer, on a fake game folder.
        static void ModInstallTests(string tmp)
        {
            var spec = GameSpec.ByKey("kr1");
            string dir = Path.Combine(tmp, "fake game");
            Directory.CreateDirectory(dir);
            string exe = Path.Combine(dir, spec.ExeName);
            var fake = new FakeEngine();
            Func<string> lastCall = () => fake.Calls.Last();
            Action<string> flagOn = n => File.WriteAllText(Path.Combine(dir, n), "");
            Action<string> flagOff = n => File.Delete(Path.Combine(dir, n));
            Func<FoundGame> find = () => Detect.FromFolder(spec, dir, null);
            bool upd;
            FakeGame.Write(exe, null, false);
            var m = new ModInstaller(fake, true, null);
            Check(m.Unavailable == null && (bool)m.Info()["available"], "mod: installer available");

            var g = find();
            Check(g != null && g.Usable && g.CoopState == "none", "mod: fake game found without co-op");
            Check((string)m.Status(g)["state"] == "not_installed", "mod: status not installed");
            Check(lastCall() == "status|" + exe, "mod: status gets the exe from detection");

            string h0 = ModInstaller.FileSha256(exe);
            var r = m.Act(g, "install");
            Check((string)r["state"] == "installed" && (string)r["action"] == "install", "mod: install reports installed");
            Check(ModInstaller.FileSha256(exe) != h0 && FakeGame.Read(exe, out upd) == "2", "mod: install changed the fake exe");
            Check(fake.Calls.Contains("install|" + exe), "mod: install gets the exe from detection");
            g = find();
            Check(g.CoopState == "ok", "mod: detection sees co-op after install");
            ThrowsMsg(() => m.Act(g, "install"), "is installed", "mod: install twice refused");
            ThrowsMsg(() => m.Act(g, "update"), "is installed", "mod: update when current refused");

            File.WriteAllText(Path.Combine(dir, "fake_mod_version"), "3");
            var st = m.Status(g);
            Check((string)st["state"] == "out_of_date", "mod: older install is out of date");
            Check(st["testBuild"] is bool && !(bool)st["testBuild"] && lastCall() == "testbuild|" + exe, "mod: an older install is no test build (TASK-434)");
            flagOn("fake_test_build");
            st = m.Status(g);
            Check((string)st["state"] == "out_of_date" && (bool)st["testBuild"], "mod: a whole dev build stays out_of_date, with testBuild (TASK-434)");
            r = m.Act(g, "update");
            Check((string)r["state"] == "installed" && FakeGame.Read(exe, out upd) == "3" && !(bool)r["testBuild"], "mod: Update still works over a test build (TASK-434)");
            Check(!(bool)m.Status(g)["testBuild"] && lastCall() == "status|" + exe, "mod: a current install never asks for a test build");
            flagOff("fake_test_build");
            FakeGame.Write(exe, "2", false);
            r = m.Act(g, "update");
            Check((string)r["state"] == "installed" && FakeGame.Read(exe, out upd) == "3", "mod: update changed the fake exe to the new version");

            ThrowsMsg(() => new ModInstaller(fake, false, null).Act(g, "remove"), "next update", "mod: remove off when the build says so");
            Check(FakeGame.Read(exe, out upd) == "3", "mod: refused remove left the exe alone");
            string hBefore = ModInstaller.FileSha256(exe);
            r = m.Act(g, "remove");
            Check((string)r["state"] == "not_installed" && FakeGame.Read(exe, out upd) == null, "mod: remove took co-op out of the fake exe");
            Check((string)r["message"] == "Restored the original game file.", "mod: remove passes the installer's closing line on");
            Check(lastCall() == "status|" + exe && fake.Calls.Contains("remove|" + exe), "mod: remove, then status");
            Check(ModInstaller.FileSha256(exe) != hBefore && find().CoopState == "none", "mod: detection sees vanilla after remove");
            ThrowsMsg(() => m.Act(g, "remove"), "not installed", "mod: remove when not installed refused");

            // Failures reach the caller (and so the page) with the installer's own words.
            string hv = ModInstaller.FileSha256(exe);
            flagOn("fake_fail_install");
            ThrowsMsg(() => m.Act(g, "install"), "Install failed: fake install failure", "mod: failed install shows the installer's error");
            flagOff("fake_fail_install");
            flagOn("fake_lie_install");
            ThrowsMsg(() => m.Act(g, "install"), "did not change", "mod: success without a change is an error");
            flagOff("fake_lie_install");
            Check(ModInstaller.FileSha256(exe) == hv, "mod: failed installs left the exe as it was");
            flagOn("fake_fail_status");
            ThrowsMsg(() => m.Status(g), "fake status failure", "mod: failed status shows the error");
            ThrowsMsg(() => m.Act(g, "install"), "fake status failure", "mod: no install without a status");
            flagOff("fake_fail_status");
            m.Act(g, "install");
            flagOn("fake_lie_remove");
            ThrowsMsg(() => m.Act(g, "remove"), "did not change", "mod: remove that changes nothing is an error");
            flagOff("fake_lie_remove");
            flagOn("fake_fail_remove");
            ThrowsMsg(() => m.Act(g, "remove"), "fake remove failure", "mod: failed remove shows the error");
            flagOff("fake_fail_remove");
            m.Act(g, "remove");

            FakeGame.Write(exe, null, true);
            g = find();
            Check((string)m.Status(g)["state"] == "game_updated", "mod: updated game reported");
            ThrowsMsg(() => m.Act(g, "install"), "was updated", "mod: install refused on an updated game");

            // Network paths are refused before anything opens them.
            var unc = new FoundGame { Spec = spec, Folder = @"\\127.0.0.1\nope", Exe = @"\\127.0.0.1\nope\Kingdom Rush.exe", StateFlags = -1 };
            ThrowsMsg(() => m.Status(unc), "network path", "mod: UNC game path refused");
            Check(!Detect.IsLocalPath(@"\\?\C:\x") && !Detect.IsLocalPath("//h/s/x") && !Detect.IsLocalPath("C:x") && Detect.IsLocalPath(@"C:\x"), "paths: only drive-letter paths are local");
            Check(Detect.FromFolder(spec, @"\\127.0.0.1\nope", null) == null, "detect: UNC folder not opened");

            // The page's run flags.
            var flags = new Dictionary<string, object>();
            ModInstaller.AddRunFlags(flags, find());
            Check(flags["running"] is bool && !(bool)flags["running"] && !(bool)flags["steamBusy"], "flags: fake game idle");
            var bz = find(); bz.StateFlags = 6;
            ModInstaller.AddRunFlags(flags, bz);
            Check((bool)flags["steamBusy"], "flags: Steam busy");

            // No installer, or a target that isn't the game's own exe.
            var none = new ModInstaller(null, false, null);
            Check(!(bool)none.Info()["available"], "mod: no installer in the build");
            ThrowsMsg(() => none.Status(g), "no co-op installer", "mod: no installer refuses");
            var gone = new ModInstaller(new StubInstaller(Path.Combine(tmp, "gone"), new[] { "stub/main.lua", new string('0', 64), "stub/overlay.lua", new string('0', 64), "mod/init.lua", new string('0', 64) }, new[] { new string('0', 64) }), true, null);
            ThrowsMsg(() => gone.Status(g), "missing", "mod: missing co-op files refuse");
            File.Copy(exe, Path.Combine(dir, "Kingdom Rush.vanilla.exe"));
            var copy = new FoundGame { Spec = spec, Folder = dir, Exe = Path.Combine(dir, "Kingdom Rush.vanilla.exe"), StateFlags = -1 };
            ThrowsMsg(() => m.Status(copy), "is not " + spec.ExeName, "mod: a vanilla copy is never a target");
            // 0.0.2: Frontiers is a co-op game now, so KR1's exe under its spec fails on the exe name;
            // a spec that isn't CoopReady is still refused first
            var other = new FoundGame { Spec = GameSpec.ByKey("krf"), Folder = dir, Exe = exe, StateFlags = -1 };
            ThrowsMsg(() => m.Status(other), "is not Kingdom Rush Frontiers.exe", "mod: a game's spec takes only its own exe name");
            var notReady = new GameSpec { Key = "krf", Title = "Kingdom Rush Frontiers", AppId = 458710, ExeName = spec.ExeName, AssetRoot = "kr2-desktop", SaveIdentity = "kingdom_rush_frontiers" };
            ThrowsMsg(() => m.Status(new FoundGame { Spec = notReady, Folder = dir, Exe = exe, StateFlags = -1 }), "doesn't run", "mod: only co-op games");
            StandaloneCoopRows(tmp, m, fake);
            var busy = find();
            busy.StateFlags = 6;
            ThrowsMsg(() => m.Act(busy, "install"), "Steam is updating", "mod: not while Steam updates the game");
            Throws<ArgumentException>(() => m.Act(find(), "format"), "mod: unknown action");

            // Status fields.
            Check((string)ModInstaller.MapStatus(J("{\"state\": \"out_of_date\", \"compatible\": true}"))["state"] == "out_of_date", "status: out of date read");
            Check((string)ModInstaller.MapStatus(J("{\"state\": \"not_installed\", \"compatible\": false}"))["state"] == "game_updated", "status: not compatible means game updated");
            Check((string)ModInstaller.MapStatus(J("{\"state\": \"not_installed\"}"))["state"] == "not_installed", "status: no compatible field, not installed");
            Check((string)ModInstaller.MapStatus(J("{\"state\": \"error\", \"detail\": \"x\"}"))["detail"] == "x", "status: error detail kept");
            ThrowsMsg(() => ModInstaller.MapStatus(J("{\"state\": \"weird\"}")), "doesn't know", "status: unknown state refused");
            ThrowsMsg(() => ModInstaller.MapStatus(null), "no status", "status: missing status refused");
            Check(((string)ModInstaller.MapStatus(J("{\"state\": \"installed\", \"detail\": \"1\\n2\"}"))["detail"]) == "12", "status: control characters dropped");
            Check(((string)ModInstaller.MapStatus(J("{\"state\": \"installed\", \"detail\": \"a\\u202Eb\\u2028c\\u2029d\\u200Be\"}"))["detail"]) == "abcde", "status: bidi, format and separator characters dropped");
        }

        static Dictionary<string, object> J(string json)
        {
            return new System.Web.Script.Serialization.JavaScriptSerializer().Deserialize<Dictionary<string, object>>(json);
        }

        // The built-in installer's status only, on this PC's games. Never install or remove here.
        static void RealStatusTests()
        {
            // Resolve as the launcher in build\\ does (this test exe is in build\\obj\\).
            var m = ModInstaller.FromBuild(Path.GetDirectoryName(AppDomain.CurrentDomain.BaseDirectory.TrimEnd('\\')));
            Check(m.Unavailable == null, "real: installer wired in this build" + (m.Unavailable != null ? " (" + m.Unavailable + ")" : ""));
            if (m.Unavailable != null) return;
            var found = Detect.FindAll(null, BuildInfo.ExpectedMainLuaSha256);
            foreach (var spec in GameSpec.All)
            {
                FoundGame g;
                if (!found.TryGetValue(spec.Key, out g) || !g.Usable) { Console.WriteLine("  " + spec.Key + ": not found, no status"); continue; }
                if (Detect.IsRunning(g)) { Check(false, spec.Key + ": game is running, status skipped"); continue; }
                string before = ModInstaller.FileSha256(g.Exe);
                // Status is offered only for co-op games; a stand-in spec with the same exe name
                // runs the same pinned path for the other two.
                var probe = g;
                if (!spec.CoopReady)
                {
                    var s2 = new GameSpec { Key = spec.Key, Title = spec.Title, AppId = spec.AppId, ExeName = spec.ExeName, AssetRoot = spec.AssetRoot, SaveIdentity = spec.SaveIdentity, CoopReady = true };
                    probe = new FoundGame { Spec = s2, Folder = g.Folder, Exe = g.Exe, StateFlags = g.StateFlags };
                }
                try
                {
                    var st = m.Status(probe);
                    Console.WriteLine("  " + spec.Key + ": state " + st["state"] + (st["detail"] != null ? " (" + st["detail"] + ")" : "") + ", detection said " + (g.CoopState ?? "n/a"));
                    Check(true, spec.Key + ": status read");
                }
                catch (InvalidOperationException ex)
                {
                    Check(false, spec.Key + ": status: " + ex.Message);
                }
                Check(ModInstaller.FileSha256(g.Exe) == before, spec.Key + ": exe unchanged by status");
            }
        }

        const string GoodLog =
            "# Changelog\n\n## Unreleased\n### Fixed\n- A thing for later.\n\n" +
            "## 0.1.0 - 2027-01-20 [big]\nHeadline: Heroes Together\nBoth players need this version.\n\n" +
            "### New\n- Each player picks a hero.\n\n### Fixed\n- The wave timer no longer jumps.\n\n### Known issues\n- Pausing can skip an animation.\n\n" +
            "## 0.0.1 - 2027-01-05\n### New\n- First release.\n";

        static void LogThrows(string text, string what)
        {
            Throws<FormatException>(() => Changelog.Parse(Encoding.UTF8.GetBytes(text)), "changelog: " + what);
        }

        static void ChangelogTests()
        {
            var e = Changelog.Parse(Encoding.UTF8.GetBytes(GoodLog.Replace("\n", "\r\n")));
            Check(e.Count == 3 && e[0]["version"] == null && ((List<string>)e[0]["fixed"]).Count == 1, "changelog: unreleased first, as coming next");
            Check((string)e[1]["version"] == "0.1.0" && (bool)e[1]["big"] && (string)e[1]["headline"] == "Heroes Together" && (bool)e[1]["both"], "changelog: big entry with headline");
            Check(((List<string>)e[1]["known"])[0] == "Pausing can skip an animation." && (string)e[2]["date"] == "2027-01-05", "changelog: sections and dates");
            LogThrows("## 0.0.1 - 2027-01-05\n### New\n- a\n## 0.0.2 - 2027-01-06\n### New\n- b\n", "versions must go down");
            LogThrows("## 0.1.0 - 2027-01-05 [big]\n### New\n- a\n", "big needs a headline");
            LogThrows("## 0.1.0 - 2027-01-05 [big]\nHeadline: <b>x</b>\n### New\n- a\n", "headline characters limited");
            LogThrows("## 0.1.0 - 2027-01-05 [big]\nHeadline: Twenty five characters long\n### New\n- a\n", "headline length limited");
            LogThrows("## 0.1.0 - 2027-01-05\nHeadline: Small\n### New\n- a\n", "headline only on big");
            LogThrows("## 0.1.0 - 2027-01-05\n### Fixed\n- a\n### New\n- b\n", "sections in order");
            LogThrows("## 0.1.0 - 2027-01-05\n### New\n- " + new string('a', 141) + "\n", "bullet length capped");
            LogThrows("## 0.1.0 - 2027-01-05\n### New\n- a\u202Eb\n", "no format characters");
            LogThrows("## 0.1.0 - 2027-01-05\n### New\n- a\n[link](http://x)\n", "unknown line refused");
            LogThrows("## 0.1.0 - 2027-01-05\n- a\n", "bullet outside a section");
            LogThrows("## v0.1.0 - 2027-01-05\n", "heading form");
            Throws<FormatException>(() => Changelog.Parse(new byte[] { 0x23, 0x20, 0xFF, 0xFE }), "changelog: not UTF-8 refused");
            string repoLog = Path.GetFullPath(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, @"..\..\..\..\..\CHANGELOG.md"));
            Check(File.Exists(repoLog) && Changelog.ParseFile(repoLog).Count > 0, "changelog: the repo's CHANGELOG.md parses");
            if (File.Exists(repoLog))
            {
                // 1.0 made these 0.0.1 lines false; the newest entry must not bring them back.
                var newest = Changelog.ParseFile(repoLog)[0];
                string text = string.Join("\n", (List<string>)newest["new"]) + "\n" + string.Join("\n", (List<string>)newest["fixed"]) + "\n" + string.Join("\n", (List<string>)newest["known"]);
                foreach (var stale in new[] { "shared gold", "work in progress", "comes later", "Kingdom Rush only", "Early, still in testing" })
                    Check(text.IndexOf(stale, StringComparison.OrdinalIgnoreCase) < 0, "changelog: the newest entry doesn't say \"" + stale + "\"");
                string headline = newest["headline"] as string;
                Check(headline == null || headline.IndexOf("Kingdom Rush", StringComparison.OrdinalIgnoreCase) < 0, "changelog: the newest headline doesn't brand the mod with the game's name");
            }
            Check(SemVer.ParseTag("v1.2.3") != null && SemVer.ParseTag("1.2.3") == null && SemVer.ParseTag("v1.2.3-beta") == null && SemVer.ParseTag("v1.2.3\n") == null, "semver: tag form");
            Check(SemVer.ParseTag("v\u0661.0.0") == null && SemVer.Parse("1.\u0662.3") == null, "semver: other scripts' digits refused, not thrown on");
            LogThrows("## \u0661.0.0 - 2027-01-05\n### New\n- a\n", "heading digits are ASCII only");
        }

        static string Sha(byte[] b) { return ModInstaller.FileSha256Bytes(b); }

        // An ephemeral release key for the tests (never written anywhere).
        static System.Security.Cryptography.CngKey NewKey()
        {
            return System.Security.Cryptography.CngKey.Create(System.Security.Cryptography.CngAlgorithm.ECDsaP256, null,
                new System.Security.Cryptography.CngKeyCreationParameters { ExportPolicy = System.Security.Cryptography.CngExportPolicies.AllowPlaintextExport });
        }

        static byte[] Pub(System.Security.Cryptography.CngKey k) { return k.Export(System.Security.Cryptography.CngKeyBlobFormat.EccPublicBlob); }

        // As release/tools/sign-release.ps1 writes it: base64 of the (r, s) signature, one line.
        static byte[] SignB64(System.Security.Cryptography.CngKey k, byte[] data)
        {
            using (var ec = new System.Security.Cryptography.ECDsaCng(k))
            {
                ec.HashAlgorithm = System.Security.Cryptography.CngAlgorithm.Sha256;
                return Encoding.ASCII.GetBytes(Convert.ToBase64String(ec.SignData(data)) + "\n");
            }
        }

        // The update check against a fake release feed on 127.0.0.1.
        // rally-update-hint.txt is taken once and deleted; only X.Y.Z (1-4 digits each) counts.
        static void UpdateHintTests(string tmp)
        {
            string a = Path.Combine(tmp, "hint-a"), b = Path.Combine(tmp, "hint-b"), none = Path.Combine(tmp, "hint-none");
            Directory.CreateDirectory(a);
            Directory.CreateDirectory(b);
            Func<string, string> at = d => Path.Combine(d, UpdateHint.FileName);
            File.WriteAllText(at(a), "1.2.3");
            var v = UpdateHint.Take(new[] { a, none });
            Check(v != null && SemVer.Text(v) == "1.2.3" && !File.Exists(at(a)), "hint: read and deleted");
            Check(UpdateHint.Take(new[] { a }) == null, "hint: taken only once");
            File.WriteAllText(at(a), "1.2.3");
            File.WriteAllText(at(b), "1.10.0");
            v = UpdateHint.Take(new[] { a, b });
            Check(v != null && SemVer.Text(v) == "1.10.0" && !File.Exists(at(a)) && !File.Exists(at(b)), "hint: the highest of the games' hints, numbers not text");
            foreach (var bad in new[] { "1.2.3\n", "1.2", "127.0.0.1", "12345.0.0", "v1.2.3", " 1.2.3", "1.2.x", "", "1.2.3/../x", "\u0661.2.3", new string('1', 70) })
            {
                File.WriteAllText(at(a), bad, new UTF8Encoding(false));
                Check(UpdateHint.Take(new[] { a }) == null && !File.Exists(at(a)), "hint: ignored and deleted: " + bad.Replace("\n", "\\n").Substring(0, Math.Min(bad.Length, 12)));
            }
        }

        static void UpdateTests(string tmp)
        {
            var zip = new byte[3000];
            new Random(3).NextBytes(zip);
            byte[] log = Encoding.UTF8.GetBytes(GoodLog);
            string tag = "v0.1.0";
            bool corruptZip = false, apiDown = false, redirectAway = false, otherRepo = false, drip = false, badSig = false, noSig = false;
            var key = NewKey();
            var otherKey = NewKey();
            using (var srv = new FakeFeed())
            {
                string zipName = "Mod-0.1.0-win64.zip";
                Func<byte[]> sums = () => Encoding.ASCII.GetBytes(Sha(zip).ToLowerInvariant() + "  " + zipName + "\n" + Sha(log).ToLowerInvariant() + "  CHANGELOG.md\n");
                srv.Handler = (path, inm) =>
                {
                    string dl = "/owner/repo/releases/download/" + tag + "/";
                    if (path == "/repos/owner/repo/releases/latest")
                    {
                        if (apiDown) return new FakeResp { Status = 503 };
                        if (drip) return new FakeResp { Body = Encoding.ASCII.GetBytes("{\"tag_name\":\"v0.1.0\"}"), DripMs = 400 };
                        if (inm == "\"e1\"") return new FakeResp { Status = 304, ETag = "\"e1\"" };
                        string zipLink = srv.Base + (otherRepo ? "/someoneelse/repo/releases/download/" + tag + "/" : dl) + zipName;
                        string json = "{\"tag_name\":\"" + tag + "\",\"assets\":[" +
                            "{\"name\":\"" + zipName + "\",\"browser_download_url\":\"" + zipLink + "\"}," +
                            "{\"name\":\"SHA256SUMS.txt\",\"browser_download_url\":\"" + srv.Base + dl + "SHA256SUMS.txt\"}," +
                            "{\"name\":\"CHANGELOG.md\",\"browser_download_url\":\"" + srv.Base + dl + "CHANGELOG.md\"}," +
                            (noSig ? "" : "{\"name\":\"SHA256SUMS.txt.sig\",\"browser_download_url\":\"" + srv.Base + dl + "SHA256SUMS.txt.sig\"},") +
                            "{\"name\":\"x\",\"browser_download_url\":\"https://elsewhere.example/x\"}]}";
                        return new FakeResp { Body = Encoding.UTF8.GetBytes(json), ETag = "\"e1\"" };
                    }
                    if (path == dl + zipName)
                    {
                        if (redirectAway) return new FakeResp { Status = 302, Location = "http://localhost:" + srv.Port + "/dl/zip2" };
                        if (corruptZip) { var bad = (byte[])zip.Clone(); bad[10] ^= 1; return new FakeResp { Body = bad }; }
                        return new FakeResp { Body = zip };
                    }
                    if (path == dl + "SHA256SUMS.txt") return new FakeResp { Body = sums() };
                    if (path == dl + "SHA256SUMS.txt.sig") return new FakeResp { Body = SignB64(badSig ? otherKey : key, sums()) };
                    if (path == dl + "CHANGELOG.md") return new FakeResp { Body = log };
                    return new FakeResp { Status = 404 };
                };
                var feed = new UpdateFeed(srv.Base, srv.Base, "owner", "repo", null, true);
                Func<string, Updater> fresh = name => new Updater(feed, "0.0.1", Path.Combine(tmp, "upd-" + name), Pub(key)) { TimeoutMs = 5000 };

                var u = fresh("newer");
                var r = u.Check(false);
                Check((string)r["state"] == "newer" && (string)r["latest"] == "0.1.0" && (string)r["current"] == "0.0.1", "update: newer release found");
                Check(File.Exists(u.LatestChangelogPath) && Changelog.ParseFile(u.LatestChangelogPath).Count == 3, "update: verified latest changelog kept");
                int n = srv.Requests;
                u.Check(false);
                Check(srv.Requests == n, "update: cached for hours, no second request");
                u.Check(true);
                Check(srv.Requests == n, "update: Check now within a minute uses the cache");
                var later = DateTime.UtcNow.AddMinutes(2);
                u.Now = () => later;
                r = u.Check(true);
                Check(srv.Requests == n + 1 && srv.Log[srv.Log.Count - 1].EndsWith(" inm") && (string)r["state"] == "newer", "update: Check now later sends If-None-Match, 304 keeps the result");

                string got = u.Download(), folder = Path.GetDirectoryName(got);
                Check(Path.GetFileName(got) == zipName && File.ReadAllBytes(got).SequenceEqual(zip) && Path.GetFileName(folder) == "0.1.0" &&
                    Directory.GetFiles(folder).Length == 2, "update: signed download checked, streamed to disk and kept (no .part left)");
                corruptZip = true;
                ThrowsMsg(() => u.Download(), "damaged or changed", "update: bad checksum refused");
                Check(!Directory.Exists(folder), "update: refused download deleted");
                corruptZip = false;
                redirectAway = true;
                ThrowsMsg(() => u.Download(), "damaged or changed", "update: redirect to another host refused");
                redirectAway = false;

                tag = "v0.0.1";
                r = fresh("same").Check(false);
                Check((string)r["state"] == "same", "update: same version, nothing offered");
                ThrowsMsg(() => fresh("same").Download(), "no newer version", "update: no download when up to date");
                tag = "v0.0.0";
                Check((string)fresh("older").Check(false)["state"] == "older", "update: older release never offered");
                tag = "latest";
                Check((string)fresh("badtag").Check(false)["state"] == "unknown", "update: odd tag ignored");
                tag = "v0.1.0";
                apiDown = true;
                r = fresh("down503").Check(false);
                Check((string)r["state"] == "unknown" && ((string)r["message"]).Contains("Couldn't check"), "update: 503 is quiet");
                apiDown = false;

                // The signature over SHA256SUMS.txt comes before anything in it is used.
                badSig = true;
                var bs = fresh("badsig");
                Check((string)bs.Check(false)["state"] == "newer" && !File.Exists(bs.LatestChangelogPath), "sig: a wrongly signed release's changelog isn't kept");
                ThrowsMsg(() => bs.Download(), "damaged or changed", "sig: a wrongly signed release isn't downloaded");
                Check(!Directory.Exists(Path.Combine(tmp, "upd-badsig", "updates", "0.1.0")), "sig: refused download deleted");
                badSig = false;
                noSig = true;
                var ns = fresh("nosig");
                Check((string)ns.Check(false)["state"] == "newer" && !File.Exists(ns.LatestChangelogPath), "sig: an unsigned release's changelog isn't kept");
                ThrowsMsg(() => ns.Download(), "files missing", "sig: an unsigned release isn't downloaded");
                noSig = false;
                var nk = new Updater(feed, "0.0.1", Path.Combine(tmp, "upd-nokey"), null);
                Check((string)nk.Check(false)["state"] == "newer" && !File.Exists(nk.LatestChangelogPath) && !nk.HasKey, "sig: a build without the key still finds the release, keeps no changelog");
                ThrowsMsg(() => nk.Download(), "genuine", "sig: a build without the key downloads nothing (fails closed)");
                Check(Updater.ParseKey("PLACEHOLDER") == null && Updater.ParseKey(Convert.ToBase64String(Pub(key))) != null && Updater.ParseKey(Convert.ToBase64String(new byte[72])) == null, "sig: only a P-256 public key blob is a key");
                Throws<InvalidDataException>(() => Updater.VerifySums(Pub(key), sums(), Encoding.ASCII.GetBytes("not base64!")), "sig: unreadable signature refused");

                // The switch off: no request at all, not even Check now, and no download.
                var off = fresh("switch");
                off.Enabled = false;
                n = srv.Requests;
                Check((string)off.Check(false)["state"] == "disabled" && (string)off.Check(true)["state"] == "disabled" && srv.Requests == n, "switch: off sends no request");
                ThrowsMsg(() => off.Download(), "are off", "switch: off downloads nothing");

                // A friend's newer version (rally-update-hint.txt) checks at once, past
                // the 6-hour cache, once per hint; with checks off, no request, only the note,
                // and the hint waits until checks are on.
                var hu = fresh("hint");
                hu.Check(false);
                n = srv.Requests;
                hu.Now = () => DateTime.UtcNow.AddMinutes(2);
                hu.Hint(new[] { 0, 0, 1 });
                hu.Check(false);
                hu.Hint(new[] { 0, 0, 0 });
                hu.Check(false);
                Check(srv.Requests == n, "hint: a friend on the same or an older version starts no check");
                hu.Hint(new[] { 0, 2, 0 });
                r = hu.Check(false);
                Check(srv.Requests == n + 1 && (string)r["state"] == "newer", "hint: a friend's newer version checks now, past the cache");
                hu.Now = () => DateTime.UtcNow.AddMinutes(4);
                hu.Check(false);
                Check(srv.Requests == n + 1, "hint: one forced check per hint");
                hu.Hint(new[] { 0, 2, 0 });
                hu.Check(false);
                Check(srv.Requests == n + 2, "hint: a new hint (another refused join) checks again");
                hu.Hint(null);
                hu.Now = () => DateTime.UtcNow.AddMinutes(6);
                hu.Check(false);
                Check(srv.Requests == n + 2, "hint: no hint file, nothing forced");
                var hoff = fresh("hintoff");
                hoff.Check(false);   // a fresh cache, so only the hint can force the next request
                hoff.Enabled = false;
                hoff.Now = () => DateTime.UtcNow.AddMinutes(2);
                n = srv.Requests;
                hoff.Hint(new[] { 0, 2, 0 });
                r = hoff.Check(false);
                Check(srv.Requests == n && (string)r["state"] == "disabled" && (string)r["message"] == "Updates are off. Your friend has v0.2.0.", "hint: checks off sends nothing and names the friend's version");
                hoff.Enabled = true;
                hoff.Check(false);
                hoff.Check(false);
                Check(srv.Requests == n + 1, "hint: turning checks on takes the waiting hint once");
                var hold = fresh("hintold");
                hold.Enabled = false;
                hold.Hint(new[] { 0, 0, 1 });
                Check((string)hold.Check(false)["message"] == "Update checks are off (Settings, Launcher).", "hint: no note for a friend who isn't newer");
                UpdateHintTests(tmp);

                // An asset link into another repo is dropped, so there is nothing to download.
                otherRepo = true;
                var other = fresh("otherrepo");
                Check((string)other.Check(false)["state"] == "newer", "update: release with a foreign asset link still read");
                ThrowsMsg(() => other.Download(), "files missing", "update: asset link into another repo refused");
                otherRepo = false;
                Check(feed.AssetOk("v0.1.0", "a.zip", srv.Base + "/owner/repo/releases/download/v0.1.0/a.zip") &&
                    !feed.AssetOk("v0.1.0", "a.zip", srv.Base + "/owner/repo/releases/download/v0.2.0/a.zip") &&
                    !feed.AssetOk("v0.1.0", "a.zip", srv.Base + "/owner/repo/releases/download/v0.1.0/b.zip") &&
                    !feed.AssetOk("v0.1.0", "../a.zip", srv.Base + "/owner/repo/releases/download/v0.1.0/../a.zip"), "feed: asset link must be this repo, this tag, this name");

                // A server that drips bytes is cut off at the overall deadline.
                drip = true;
                var slowU = fresh("drip");
                slowU.TimeoutMs = 2000;
                slowU.DeadlineMs = 2500;
                var td = DateTime.UtcNow;
                var rs = slowU.Check(false);
                double dripSecs = (DateTime.UtcNow - td).TotalSeconds;
                Console.WriteLine("  dripping feed cut off after " + dripSecs.ToString("0.0") + " s");
                Check((string)rs["state"] == "unknown" && dripSecs < 5, "update: a dripping feed is cut off at the deadline");
                drip = false;

                // A local update.json with values no check writes is dropped, not thrown on.
                var badU = fresh("badcache");
                Directory.CreateDirectory(Path.Combine(tmp, "upd-badcache"));
                File.WriteAllText(Path.Combine(tmp, "upd-badcache", "update.json"), "{\"checkedTicks\":9223372036854775807,\"triedTicks\":0,\"tag\":\"v0.1.0\",\"assets\":{}}");
                Check((string)badU.Check(false)["state"] == "newer", "update: out-of-range ticks in update.json start over");
                File.WriteAllText(Path.Combine(tmp, "upd-badcache", "update.json"), "{\"checkedTicks\":1,\"triedTicks\":0,\"tag\":\"v\u0661.0.0\",\"assets\":{}}");
                Check((string)badU.Check(false)["state"] == "newer", "update: a non-ASCII digit tag in update.json starts over");
            }
            // Nothing listening: quiet.
            int closedPort;
            var probe = new System.Net.Sockets.TcpListener(System.Net.IPAddress.Loopback, 0);
            probe.Start(); closedPort = ((System.Net.IPEndPoint)probe.LocalEndpoint).Port; probe.Stop();
            var down = new Updater(new UpdateFeed("http://127.0.0.1:" + closedPort, "http://127.0.0.1:" + closedPort, "owner", "repo", null, true), "0.0.1", Path.Combine(tmp, "upd-down"), null) { TimeoutMs = 3000 };
            var t0 = DateTime.UtcNow;
            var rd = down.Check(false);
            Check((string)rd["state"] == "unknown" && (DateTime.UtcNow - t0).TotalSeconds < 10, "update: network down is quiet and quick");
            Check((string)new Updater(null, "0.0.1", Path.Combine(tmp, "upd-off"), null).Check(true)["state"] == "off", "update: no feed in the build, checks off");

            // The real feed's rules.
            var gh = new UpdateFeed("https://api.github.com", "https://github.com", "example-org", "repo", UpdateFeed.GitHubHosts, false);
            Check(gh.AssetOk("v1.0.0", "x.zip", "https://github.com/example-org/repo/releases/download/v1.0.0/x.zip") &&
                !gh.AssetOk("v1.0.0", "x.zip", "https://github.com/other-example-org/x/releases/download/v1.0.0/x.zip") &&
                !gh.AssetOk("v1.0.0", "x.zip", "https://objects.githubusercontent.com/example-org/repo/releases/download/v1.0.0/x.zip"), "feed: GitHub asset links pinned to this repo");
            Check(gh.Allowed(new Uri("https://api.github.com/x")) && gh.Allowed(new Uri("https://objects.githubusercontent.com/y")), "feed: GitHub hosts allowed");
            Check(!gh.Allowed(new Uri("http://api.github.com/x")) && !gh.Allowed(new Uri("https://evil.example/x")) && !gh.Allowed(new Uri("https://github.com:8443/x")) && !gh.Allowed(new Uri("https://127.0.0.1/x")), "feed: http, other hosts and ports refused");
            Throws<ArgumentException>(() => new UpdateFeed("https://api.github.com", "https://github.com", "own/er", "repo", null, false), "feed: bad owner refused");
            Throws<ArgumentException>(() => new UpdateFeed("https://api.github.com", "https://github.com", "owner", "..", null, false), "feed: bad repo refused");
        }

        // The game's own format (klua.persistence), with keys this launcher doesn't know.
        const string Persist =
            "local obj1 = {\n" +
            "\t[\"fps\"] = 60;\n" +
            "\t[\"fullscreen\"] = false;\n" +
            "\t[\"height\"] = 960;\n" +
            "\t[\"key_up\"] = \"w\";\n" +
            "\t[\"locale\"] = \"en\";\n" +
            "\t[\"msaa\"] = 0;\n" +
            "\t[\"texture_size\"] = \"fullhd\";\n" +
            "\t[\"timestamp\"] = 1765800000;\n" +
            "\t[\"volume_fx\"] = 0.80000001192093;\n" +
            "\t[\"volume_music\"] = 0.5;\n" +
            "\t[\"vsync\"] = true;\n" +
            "\t[\"width\"] = 1280;\n" +
            "}\n" +
            "return obj1\n";

        const string Other =
            "-- hand edited\r\nreturn { width = 800, height = 600, nested = { 1, 2, { a = \"}\" } }, " +
            "note = [[long ; } text]], fullscreen = true --[[ a comment, ] ]]\r\n}\r\n";

        // ---- The temp guard, the C# twin of tools/temp_guard.py ----
        // build.ps1 -Test points TEMP and TMP at the repo's test temp folder (studio\test-reports\_tmp,
        // or .test-tmp in a copy without studio\, as tools/run_tests.py picks). Anything else and
        // nothing runs, so no test writes or deletes outside the repo. Links are resolved.
        const int TempRefused = 2;   // tools/run_tests.py REFUSED

        static string TempRefusal()
        {
            // This exe is <launcher app>\build\obj\LauncherTests.exe; the repo is three above the app.
            string exeDir = Path.GetDirectoryName(Path.GetFullPath(System.Reflection.Assembly.GetExecutingAssembly().Location));
            string app = Path.GetFullPath(Path.Combine(exeDir, "..", ".."));
            if (!File.Exists(Path.Combine(app, "build.ps1"))) return "this test exe isn't in <launcher app>\\build\\obj";
            string repo = Path.GetFullPath(Path.Combine(app, "..", "..", ".."));
            string tmp = Directory.Exists(Path.Combine(repo, "studio")) ? Path.Combine(repo, "studio", "test-reports", "_tmp") : Path.Combine(repo, ".test-tmp");
            string realRepo = FinalPath(repo), realTmp = FinalPath(tmp);
            if (realRepo == null || realTmp == null) return tmp + " doesn't exist";
            if (!Inside(realTmp, realRepo)) return tmp + " resolves to " + realTmp + ", outside the repo";
            foreach (var name in new[] { "TEMP", "TMP" })
            {
                string v = Environment.GetEnvironmentVariable(name);
                if (string.IsNullOrEmpty(v)) return name + " is not set";
                string real = FinalPath(v);
                if (real == null || !Inside(real, realTmp)) return name + " is " + v + ", not inside " + tmp;
            }
            string chosen = FinalPath(Path.GetTempPath());
            if (chosen == null || !Inside(chosen, realTmp)) return "the temp folder is " + Path.GetTempPath() + ", not inside " + tmp;
            return null;
        }

        static bool Inside(string path, string folder)
        {
            path = path.TrimEnd('\\');
            folder = folder.TrimEnd('\\');
            return string.Equals(path, folder, StringComparison.OrdinalIgnoreCase) ||
                path.StartsWith(folder + "\\", StringComparison.OrdinalIgnoreCase);
        }

        [System.Runtime.InteropServices.DllImport("kernel32", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)]
        static extern Microsoft.Win32.SafeHandles.SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sec, uint disposition, uint flags, IntPtr template);
        [System.Runtime.InteropServices.DllImport("kernel32", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)]
        static extern uint GetFinalPathNameByHandleW(Microsoft.Win32.SafeHandles.SafeFileHandle h, StringBuilder buf, uint cap, uint flags);

        // An existing folder's real path, every link and junction followed, or null.
        static string FinalPath(string dir)
        {
            const uint ShareAll = 7, OpenExisting = 3, BackupSemantics = 0x02000000;   // FILE_SHARE_READ|WRITE|DELETE; a folder handle
            const int MaxPath = 32768;
            using (var h = CreateFileW(Path.GetFullPath(dir), 0, ShareAll, IntPtr.Zero, OpenExisting, BackupSemantics, IntPtr.Zero))
            {
                if (h.IsInvalid) return null;
                var sb = new StringBuilder(MaxPath);
                uint n = GetFinalPathNameByHandleW(h, sb, (uint)sb.Capacity, 0);
                if (n == 0 || n >= sb.Capacity) return null;
                string p = sb.ToString();
                if (p.StartsWith(@"\\?\UNC\", StringComparison.Ordinal)) return @"\\" + p.Substring(8);
                if (p.StartsWith(@"\\?\", StringComparison.Ordinal)) return p.Substring(4);
                return p;
            }
        }

        static int Main(string[] args)
        {
            Log.ToFile = false;
            // The rig's world cache (tests/RigWorld.cs); nothing else runs.
            if (args.Length > 0 && args[0] == RigWorldFlag) return RigWorldMain(args, (r, a) => RigSources(r, a, RigGames()), ThisRepo());
            // The Home states on the launcher's own classes, no window (tests/RigShots.cs).
            if (args.Length > 0 && args[0] == RigShotsFlag) return RigShotsMain(args, ThisRepo(), TempRefusal(), RigShotsWindow, RigShotsEnd);
            string refused = TempRefusal();
            if (refused != null)
            {
                Console.WriteLine("REFUSED, nothing ran: " + refused + ". Run the tests with build.ps1 -Test (it points TEMP and TMP at the repo's test temp folder).");
                return TempRefused;
            }
            if (args.Length > 0 && args[0] == "--stub-cli") return StubCli(args);
            if (args.Length > 0 && args[0] == "--addons-cli") return AddonsCli(args);
            if (args.Length == 1 && args[0] == RigWorldTestsFlag) return RigWorldTestsMain();
            if (args.Length == 1 && args[0] == RigShotsTestsFlag) return RigShotsTestsMain();
            _suiteStarts++;
            string tmpRoot = Path.Combine(Path.GetTempPath(), "launcher-tests-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(tmpRoot);
            try
            {
                SettingsTests(tmpRoot);
                VdfTests();
                ZipTests(tmpRoot);
                LocateFlowTests();
                WindowFrameTests();
                FramelessRestoreTests();
                ModInstallTests(tmpRoot);
                StubInstallTests(tmpRoot);
                ChangelogTests();
                UpdateTests(tmpRoot);
                SelfUpdateTests(tmpRoot);
                SetupTests(tmpRoot);
                AddonsTests(tmpRoot);
                CoopOptionsTests(tmpRoot);
                FuseTests(tmpRoot);
                WorldTests(tmpRoot);
                if (args.Contains("--world")) WorldBuildTests(tmpRoot);
                int wr = Array.IndexOf(args, "--world-real");
                if (wr >= 0 && wr + 1 < args.Length) WorldRealTests(args[wr + 1]);
                int wc = Array.IndexOf(args, "--world-compare");
                if (wc >= 0 && wc + 1 < args.Length) WorldCompareTests(args[wc + 1]);
                CoopProgressTests(tmpRoot);
                DiscordLinkTests(tmpRoot);
                GameWatchTests();
                ReplaceFileTests(tmpRoot);
#if FRIENDS
                SteamFriendsTests(tmpRoot);
#else
                FriendsOffConfigTests(tmpRoot);
#endif
                if (args.Contains("--real-copy")) RealCopyTests(tmpRoot);
                if (args.Contains("--detect") || args.Contains("--art")) DetectTests(tmpRoot, args.Contains("--art"));
                if (args.Contains("--status")) RealStatusTests();
            }
            catch (Exception ex)
            {
                _fail++;
                Console.WriteLine("FAIL: unexpected " + ex);
            }
            finally
            {
                try { Directory.Delete(tmpRoot, true); } catch (Exception) { }
            }
            Console.WriteLine((_fail == 0 ? "PASS" : "FAILED") + ": " + _pass + " checks passed, " + _fail + " failed");
            return _fail == 0 ? 0 : 1;
        }

        // Changing one existing key must change exactly that value's bytes.
        static void ExpectSplice(string before, string key, object value, string newLiteral)
        {
            var f = SettingsFile.Parse(Latin1.GetBytes(before));
            var e = f.Find(key);
            Check(e != null, key + " found");
            if (e == null) return;
            string expect = before.Substring(0, e.ValueStart) + newLiteral + before.Substring(e.ValueEnd);
            var changed = GameSettings.Apply(f, new Dictionary<string, object> { { key, value } });
            string after = Latin1.GetString(f.ToBytes());
            Check(changed.Count == 1 && changed[0] == key, key + " reported as changed");
            Check(after == expect, key + ": only the value's bytes changed");
            var again = SettingsFile.Parse(f.ToBytes());
            Check(again.Entries.Count == SettingsFile.Parse(Latin1.GetBytes(before)).Entries.Count, key + ": same number of entries");
        }

        // With the game's settings window gone, the launcher makes settings.lua.
        static void NewSettingsFileTests(string tmp)
        {
            var chosen = new Dictionary<string, object> { { "width", 1920.0 }, { "height", 1080.0 }, { "fullscreen", true }, { "fps", 60.0 }, { "locale", "de" },
                { "texture_size", "fullhd" }, { "vsync", false }, { "large_pointer", false }, { "volume_music", 0.5 }, { "volume_fx", 1.0 } };
            foreach (var k in GameSettings.Defaults.Keys) Check(GameSettings.SavedKeys.Contains(k), "323b: " + k + " is a key the game saves");
            var made = GameSettings.NewFile(chosen);
            var back = SettingsFile.Parse(made.ToBytes());
            Check(back.Entries.Count == chosen.Count && back.Entries.All(e => GameSettings.SavedKeys.Contains(e.Key)), "323b: the new file holds only the chosen keys, all ones the game saves");
            var v = GameSettings.ReadValues(back);
            Check((int)v["width"] == 1920 && (int)v["height"] == 1080 && (bool)v["fullscreen"] && (int)v["fps"] == 60 && (string)v["locale"] == "de",
                "323b: values read back, defaults included");
            string text = Latin1.GetString(made.ToBytes());
            Check(text.StartsWith("return {\n", StringComparison.Ordinal) && text.EndsWith("}\n", StringComparison.Ordinal), "323b: the game's return { ... } form");
            Throws<ArgumentException>(() => GameSettings.NewFile(new Dictionary<string, object> { { "custom_script", "x" } }), "323b: a key the game doesn't save is refused");
            Throws<ArgumentException>(() => GameSettings.NewFile(new Dictionary<string, object> { { "fps", 144.0 } }), "323b: values are checked as for an edit");

            // In a fake save folder only: made with its folder, never over a file that exists.
            string path = Path.Combine(tmp, "settings323", "kingdom_rush", "settings.lua");
            GameSettings.CreateNew(path, made.ToBytes());
            Check(File.ReadAllBytes(path).SequenceEqual(made.ToBytes()), "323b: the file and its save folder are made");
            Throws<IOException>(() => GameSettings.CreateNew(path, Latin1.GetBytes("return {}\n")), "323b: never over an existing file");
            Check(File.ReadAllBytes(path).SequenceEqual(made.ToBytes()), "323b: ... which is left as it was");
            // Then the normal edit path takes over.
            var f2 = GameSettings.ReadFile(path);
            Check(GameSettings.Apply(f2, new Dictionary<string, object> { { "fps", 30.0 } }).SequenceEqual(new[] { "fps" }), "323b: the made file is edited like the game's own");
        }

        static void SettingsTests(string tmp)
        {
            NewSettingsFileTests(tmp);
            var f = SettingsFile.Parse(Latin1.GetBytes(Persist));
            Check(f.Entries.Count == 12, "persistence file: 12 entries");
            var v = GameSettings.ReadValues(f);
            Check((int)v["width"] == 1280 && (int)v["height"] == 960, "reads resolution");
            Check((bool)v["vsync"] && !(bool)v["fullscreen"], "reads booleans");
            Check((double)v["volume_fx"] == 0.8, "reads volume rounded for display");
            Check((bool)v["large_pointer"] == false, "missing key shows the game's default");
            Check(Latin1.GetString(f.ToBytes()) == Persist, "parse alone changes nothing");

            ExpectSplice(Persist, "width", 1920, "1920");
            ExpectSplice(Persist, "vsync", false, "false");
            ExpectSplice(Persist, "locale", "fr", "\"fr\"");
            ExpectSplice(Persist, "volume_music", 0.35, "0.35");
            ExpectSplice(Persist, "texture_size", "ipad", "\"ipad\"");
            ExpectSplice(Other, "width", 1024, "1024");
            ExpectSplice(Other, "fullscreen", false, "false");

            // Same value: nothing written.
            f = SettingsFile.Parse(Latin1.GetBytes(Persist));
            var none = GameSettings.Apply(f, new Dictionary<string, object> { { "fps", 60 }, { "volume_fx", 0.8000000119 } });
            Check(none.Count == 1 && none[0] == "volume_fx", "same fps is skipped; a different volume is not");
            f = SettingsFile.Parse(Latin1.GetBytes(Persist));
            none = GameSettings.Apply(f, new Dictionary<string, object> { { "large_pointer", false } });
            Check(none.Count == 0 && Latin1.GetString(f.ToBytes()) == Persist, "a missing key set to its default is not added");

            // Missing key: one line added before the closing brace, nothing else moves.
            f = SettingsFile.Parse(Latin1.GetBytes(Persist));
            GameSettings.Apply(f, new Dictionary<string, object> { { "large_pointer", true } });
            string added = Latin1.GetString(f.ToBytes());
            Check(added == Persist.Replace("}\nreturn obj1", "\t[\"large_pointer\"] = true;\n}\nreturn obj1"), "missing key added as one persistence line");
            Check(SettingsFile.Parse(f.ToBytes()).Find("large_pointer").Value.Equals(true), "added key reads back");

            f = SettingsFile.Parse(Latin1.GetBytes("return {width=800}"));
            f.Set("vsync", true);
            Check((bool)SettingsFile.Parse(f.ToBytes()).Find("vsync").Value, "added to a one-line table");
            Check((int)GameSettings.ReadValues(SettingsFile.Parse(f.ToBytes()))["width"] == 800, "one-line table keeps width");

            // Not data: refused, never rewritten.
            Throws<FormatException>(() => SettingsFile.Parse(Latin1.GetBytes("os.execute('x') return {}")), "code before the table is refused");
            Throws<FormatException>(() => SettingsFile.Parse(Latin1.GetBytes("return setmetatable({}, x)")), "a call instead of a table is refused");
            Throws<FormatException>(() => SettingsFile.Parse(Latin1.GetBytes("local obj1 = { [\"a\"] = 1; }\nreturn obj2\n")), "wrong return name is refused");
            Throws<FormatException>(() => SettingsFile.Parse(Latin1.GetBytes("return { a = 1 ")), "unterminated table is refused");
            Throws<FormatException>(() => SettingsFile.Parse(Latin1.GetBytes("return { a = \"x }")), "unterminated string is refused");
            // An odd value inside is kept as opaque bytes and never runs.
            f = SettingsFile.Parse(Latin1.GetBytes("return { f = loadstring(\"x\"), width = 640 }"));
            Check(f.Find("f").Value == null && (int)GameSettings.ReadValues(f)["width"] == 640, "opaque value kept, width still read");

            // Duplicate keys: Lua keeps the last, so the launcher reads and edits the last.
            const string Dup = "return { fps = 60, fps = 30 }";
            f = SettingsFile.Parse(Latin1.GetBytes(Dup));
            Check((int)GameSettings.ReadValues(f)["fps"] == 30, "duplicate key: last value read");
            var dupChanged = GameSettings.Apply(f, new Dictionary<string, object> { { "fps", 60 } });
            Check(dupChanged.Count == 1 && Latin1.GetString(f.ToBytes()) == "return { fps = 60, fps = 60 }", "duplicate key: last entry edited");

            // A line comment ends at a bare CR too, as in Lua's lexer.
            f = SettingsFile.Parse(Latin1.GetBytes("return { -- note\rwidth = 800 }"));
            Check(f.Find("width") != null && (int)GameSettings.ReadValues(f)["width"] == 800, "comment ends at a bare CR");

            // Validation of what the page may write.
            Throws<ArgumentException>(() => GameSettings.Validate("fps", 45), "fps 45 refused");
            Throws<ArgumentException>(() => GameSettings.Validate("width", 99999), "huge width refused");
            Throws<ArgumentException>(() => GameSettings.Validate("width", 1280.5), "fractional width refused");
            Throws<ArgumentException>(() => GameSettings.Validate("locale", "xx"), "unknown locale refused");
            Throws<ArgumentException>(() => GameSettings.Validate("volume_fx", 1.5), "volume over 1 refused");
            Throws<ArgumentException>(() => GameSettings.Validate("volume_fx", true), "boolean for a volume refused");
            Throws<ArgumentException>(() => GameSettings.Validate("volume_music", "0.5"), "string for a volume refused");
            Throws<ArgumentException>(() => GameSettings.Validate("vsync", "true"), "string for a boolean refused");
            Throws<ArgumentException>(() => GameSettings.Validate("key_up", "w"), "keys outside the list refused");
            Throws<ArgumentException>(() => GameSettings.Validate("pause_on_switch", true), "pause_on_switch not written (co-op pause)");

            // Atomic write in a temp folder.
            string path = Path.Combine(tmp, "settings.lua");
            File.WriteAllBytes(path, Latin1.GetBytes(Persist));
            f = GameSettings.ReadFile(path);
            GameSettings.Apply(f, new Dictionary<string, object> { { "fps", 30 } });
            GameSettings.WriteAtomically(path, f.ToBytes());
            Check(Latin1.GetString(File.ReadAllBytes(path)) == Persist.Replace("[\"fps\"] = 60;", "[\"fps\"] = 30;"), "file on disk has only fps changed");
            Check(Directory.GetFiles(tmp).Length == 1, "no temp file left behind");
        }

        static void VdfTests()
        {
            var root = Vdf.Parse("\"libraryfolders\"\n{\n\t\"0\"\n\t{\n\t\t\"path\"\t\t\"C:\\\\Games\\\\Steam\"\n\t\t\"apps\"\n\t\t{\n\t\t\t\"246420\"\t\t\"1\"\n\t\t}\n\t}\n\t\"1\"\n\t{\n\t\t\"path\"\t\t\"D:\\\\Lib\"\n\t}\n}\n");
            var lf = root.Block("libraryfolders");
            Check(lf != null && lf.BlockList.Count == 2, "vdf: two libraries");
            Check(lf.BlockList[0].Value.Get("path") == @"C:\Games\Steam", "vdf: escaped backslashes");
            Check(lf.BlockList[0].Value.Block("apps").Get("246420") == "1", "vdf: nested apps");
            var acf = Vdf.Parse("\"AppState\"\n{\n\t\"appid\"\t\t\"246420\"\n\t\"StateFlags\"\t\t\"4\"\n\t\"installdir\"\t\t\"Kingdom Rush\"\n\t\"buildid\"\t\t\"123\"\n}\n");
            Check(acf.Block("AppState").Get("installdir") == "Kingdom Rush" && acf.Block("appstate").Get("buildid") == "123", "acf fields");
            Throws<FormatException>(() => Vdf.Parse("\"a\" { \"b\" "), "vdf: truncated file refused");
            var deep = new StringBuilder();
            for (int i = 0; i < 20000; i++) deep.Append("\"a\"{");
            Throws<FormatException>(() => Vdf.Parse(deep.ToString()), "vdf: 20,000 levels refused, no stack overflow");
            var ok64 = new StringBuilder();
            for (int i = 0; i < 10; i++) ok64.Append("\"a\"{");
            ok64.Append(new string('}', 10));
            Check(Vdf.Parse(ok64.ToString()).Block("a") != null, "vdf: normal nesting still reads");
        }

#if !FRIENDS
        // A launcher.json from a FRIENDS build still loads in a build without them,
        // keeps its other settings, and loses the two friends keys on the next save.
        static void FriendsOffConfigTests(string tmp)
        {
            string cfgPath = Path.Combine(tmp, "friendsoff", "launcher.json");
            Directory.CreateDirectory(Path.GetDirectoryName(cfgPath));
            File.WriteAllText(cfgPath, "{\"located\":{\"kr1\":\"X:\\\\kr1\"},\"checkUpdates\":false,\"steamFriends\":true,\"friendMutes\":[\"1\"],\"discordInvite\":\"https://discord.gg/abcd\"}");
            var c = LauncherConfig.Load(cfgPath);
            Check(c.located.Count == 1 && c.located["kr1"] == "X:\\kr1" && !c.checkUpdates && c.discordInvite == "https://discord.gg/abcd",
                "friends off: an old launcher.json with friends keys keeps its other settings");
            c.Save(cfgPath);
            string saved = File.ReadAllText(cfgPath);
            Check(!saved.Contains("steamFriends") && !saved.Contains("friendMutes"), "friends off: saving drops the friends keys");
        }
#endif

#if FRIENDS
        // A Steam side with made-up ids (not real accounts) and placeholder names.
        // FakeSteam whose SetPresence throws.
        sealed class ThrowingSet : ISteamSide
        {
            readonly FakeSteam _s;
            public ThrowingSet(FakeSteam s) { _s = s; }
            public bool Init(out string why) { return _s.Init(out why); }
            public ulong MyId() { return _s.MyId(); }
            public int FriendCount() { return _s.FriendCount(); }
            public ulong FriendAt(int i) { return _s.FriendAt(i); }
            public int PersonaState(ulong id) { return _s.PersonaState(id); }
            public byte[] PersonaName(ulong id) { return _s.PersonaName(id); }
            public uint GamePlayed(ulong id) { return _s.GamePlayed(id); }
            public string Presence(ulong id, string key) { return _s.Presence(id, key); }
            public void RequestPresence(ulong id) { _s.RequestPresence(id); }
            public bool SetPresence(string key, string value) { throw new InvalidOperationException("steam call failed"); }
            public void ClearPresence() { _s.ClearPresence(); }
            public void RunCallbacks() { _s.RunCallbacks(); }
            public void Shutdown() { _s.Shutdown(); }
        }

        sealed class FakeSteam : ISteamSide
        {
            public bool InitOk = true, Inited, Cleared, ShutDown, ClearedBeforeShutdown;
            public ulong Me = 76561190000000001UL;
            public List<ulong> Ids = new List<ulong>();
            public Dictionary<ulong, int> States = new Dictionary<ulong, int>();
            public Dictionary<ulong, uint> Apps = new Dictionary<ulong, uint>();
            public Dictionary<ulong, byte[]> Names = new Dictionary<ulong, byte[]>();
            public Dictionary<string, string> Rp = new Dictionary<string, string>();   // "<id>/<key>"
            public Dictionary<string, string> Mine = new Dictionary<string, string>();
            public int Requests;
            public ulong Throws;
            public bool Init(out string why) { why = InitOk ? null : "no"; Inited = InitOk; return InitOk; }
            public ulong MyId() { return Me; }
            public int FriendCount() { return Ids.Count; }
            public ulong FriendAt(int i) { return Ids[i]; }
            public int PersonaState(ulong id) { if (id == Throws) throw new InvalidOperationException(); int s; return States.TryGetValue(id, out s) ? s : 0; }
            public byte[] PersonaName(ulong id) { byte[] b; return Names.TryGetValue(id, out b) ? b : null; }
            public uint GamePlayed(ulong id) { uint a; return Apps.TryGetValue(id, out a) ? a : 0; }
            public string Presence(ulong id, string key) { string v; return Rp.TryGetValue(id + "/" + key, out v) ? v : null; }
            public void RequestPresence(ulong id) { Requests++; }
            public bool SetPresence(string key, string value) { Mine[key] = value; return true; }
            public void ClearPresence() { Cleared = true; Mine.Clear(); }
            public void RunCallbacks() { }
            public void Shutdown() { ClearedBeforeShutdown = Cleared; ShutDown = true; }
        }

        sealed class FakeHelper : IHelperProcess
        {
            public readonly Queue<string> Replies = new Queue<string>();
            public readonly List<string> Sent = new List<string>();
            public bool Gone, Stopped;
            public Func<string, string> Answer;
            public List<string> Raw = new List<string>();
            // Lines are "<seq> <command>"; Sent keeps the command, answers repeat the seq.
            public bool Send(string line)
            {
                if (Gone) return false;
                Raw.Add(line);
                string seq, cmd;
                if (!SteamHelper.SplitSeq(line, out seq, out cmd)) { seq = "?"; cmd = line; }
                Sent.Add(cmd);
                if (Answer != null) { var a = Answer(cmd); if (a != null) Replies.Enqueue(seq + " " + a); }
                return true;
            }
            public string Receive(int timeoutMs) { return Replies.Count > 0 ? Replies.Dequeue() : null; }
            public bool Exited { get { return Gone; } }
            public void Stop(int waitMs) { Stopped = true; Gone = true; }
            public void Dispose() { }
        }

        // A helper that answers nothing until it is stopped (a slow Steam start).
        sealed class SlowHelper : IHelperProcess
        {
            public readonly System.Threading.ManualResetEventSlim Waiting = new System.Threading.ManualResetEventSlim();
            readonly System.Threading.ManualResetEventSlim _stopped = new System.Threading.ManualResetEventSlim();
            public bool Send(string line) { return !_stopped.IsSet; }
            public string Receive(int timeoutMs) { Waiting.Set(); _stopped.Wait(timeoutMs); return null; }
            public bool Exited { get { return _stopped.IsSet; } }
            public void Stop(int waitMs) { _stopped.Set(); }
            public void Dispose() { }
        }

        // Two threads, with a time limit, so a lock-order bug hangs or fails here.
        static void FriendsLockTests()
        {
            // Item 1: Play holds the launcher's lock and calls Started while a background check
            // is inside GameWatch waiting for that lock.
            var sync = new object();
            var watch = new GameWatch();
            watch.Started(100);
            var inCheck = new System.Threading.ManualResetEventSlim();
            var checker = new System.Threading.Thread(() => watch.Active(101, () => { inCheck.Set(); lock (sync) return true; })) { IsBackground = true };
            var player = new System.Threading.Thread(() => { lock (sync) { inCheck.Wait(5000); System.Threading.Thread.Sleep(100); watch.Started(102); } }) { IsBackground = true };
            player.Start();
            System.Threading.Thread.Sleep(50);   // the player holds the lock first
            checker.Start();
            bool done = player.Join(5000) && checker.Join(5000);
            Check(done, "lock order: Play's Started never waits for a game check that waits for Play's lock (no deadlock in 5 s)");

            // Item 2: Play stops the helper while a Step is waiting on a slow helper.
            var slow = new SlowHelper();
            var host = new SteamFriendsHost(() => slow, () => false, () => null);
            host.Start(false);
            string stepResult = null;
            var stepper = new System.Threading.Thread(() => stepResult = host.Step()) { IsBackground = true };
            stepper.Start();
            Check(slow.Waiting.Wait(5000), "slow helper: the Step is waiting for it");
            var clock = System.Diagnostics.Stopwatch.StartNew();
            host.StopForGame();
            long ms = clock.ElapsedMilliseconds;
            Check(ms < 1000 && host.State == "paused", "slow helper: StopForGame returns at once, not after the Step's waits (" + ms + " ms)");
            Check(stepper.Join(3000) && stepResult == "stopped", "slow helper: the Step gives up once the helper is taken away (" + stepResult + ")");
        }

        // The panel's view, toasts, tickets and handles.
        static SteamFriend Fr(ulong id, string group, string name, Dictionary<string, string> p, uint app = 246420, int st = 1)
        {
            var r = RallyPresence.Parse(p ?? new Dictionary<string, string>());
            return new SteamFriend { Id = id, Group = group, Name = name, Rally = r, App = app, PersonaState = st };
        }

        static void FriendsPanelTests(string tmp)
        {
            const string me = "4281ca19", b = "0123456789ab";
            Func<string, string, Dictionary<string, string>> P = (state, build) => new Dictionary<string, string> { { "rally", state }, { "rally_b", build } };
            var hostInv = Fr(11, "rally", "Friend B", new Dictionary<string, string> { { "rally", "host" }, { "rally_b", b }, { "rally_inv", me }, { "rally_seats", "1" } });
            var hostOpen = Fr(12, "rally", "Friend C", new Dictionary<string, string> { { "rally", "host" }, { "rally_b", b }, { "rally_open", "1" }, { "rally_seats", "1" } });
            var hostFull = Fr(13, "rally", "Friend D", new Dictionary<string, string> { { "rally", "host" }, { "rally_b", b }, { "rally_open", "1" }, { "rally_seats", "0" } });
            var hostClosed = Fr(14, "rally", "Friend E", new Dictionary<string, string> { { "rally", "host" }, { "rally_b", b }, { "rally_seats", "1" } });
            var inLauncher = Fr(15, "rally", "Friend F", P("launcher", b));
            var otherBuild = Fr(16, "rally", "Friend G", P("launcher", "ba9876543210"));
            var coop = Fr(17, "rally", "Friend H", new Dictionary<string, string> { { "rally", "coop" }, { "rally_b", b }, { "rally_lvl", "7:3" } });
            var krf = Fr(18, "kr", "Friend I", null, 458710);
            var online = Fr(19, "online", null, null, 0, 3);
            Check(FriendsView.Line(hostInv, me, b) == "Hosting co-op, waiting for you" && FriendsView.CanJoin(hostInv, me, b), "panel: invited, Join");
            Check(FriendsView.Line(hostOpen, me, b) == "Hosting co-op, open to friends" && FriendsView.CanJoin(hostOpen, me, b), "panel: open host, Join");
            Check(!FriendsView.CanJoin(hostFull, me, b) && !FriendsView.CanJoin(hostClosed, me, b), "panel: no Join when full or not invited");
            Check(FriendsView.CanInvite(inLauncher, b) && FriendsView.Line(inLauncher, me, b) == "In the launcher", "panel: Invite on a friend in the launcher");
            Check(FriendsView.Line(otherBuild, me, b) == "Different Rally build" && !FriendsView.CanInvite(otherBuild, b), "panel: other build, no Invite");
            Check(!FriendsView.CanInvite(inLauncher, null) && !FriendsView.CanJoin(hostOpen, me, null), "panel: no buttons without this launcher's build");
            Check(FriendsView.Line(coop, me, b) == "In co-op, Level 7 (Veteran)", "panel: level and difficulty (KR1 DIFFICULTY_HARD = 3)");
            Check(FriendsView.Line(krf, me, b) == "Playing Kingdom Rush Frontiers · Not in Rally co-op" && FriendsView.Line(online, me, b) == "Away", "panel: other groups' lines");
            var sorted = FriendsView.Sorted(new[] { online, krf, inLauncher, hostInv });
            Check(sorted.Select(f => f.Id).SequenceEqual(new ulong[] { 11, 15, 18, 19 }), "panel: In Rally, then Kingdom Rush, then Online, by name");

            // Toasts: per friend 30 s, 3 a minute, muted never, the same invite once.
            var t = new InviteToasts();
            var mutes = new List<string> { "99" };
            Check(t.Take(1, "a", 1000, mutes) && !t.Take(1, "a", 1001, mutes), "toasts: once per invite");
            Check(!t.Take(1, "b", 1010, mutes) && t.Take(1, "b", 1031, mutes), "toasts: a new invite from the same friend waits 30 s");
            Check(t.Take(2, "a", 1032, mutes) && !t.Take(3, "a", 1033, mutes) && t.Take(3, "a", 1061, mutes), "toasts: at most 3 a minute in all");
            Check(!t.Take(99, "a", 2000, mutes), "toasts: muted friend, none");

            // Tickets (R4).
            var tx = Encoding.ASCII.GetString(InviteTicket.Text("join", me, false, 1700000000));
            Check(tx == "mp_invite 1\nrole=join\nfriend=4281ca19\nopen=0\ntime=1700000000\n" && tx.Length <= InviteTicket.MaxBytes, "ticket: R4 text, under 128 bytes");
            Throws<ArgumentException>(() => InviteTicket.Text("spy", me, false, 1), "ticket: unknown role refused");
            Throws<ArgumentException>(() => InviteTicket.Text("host", "4281CA19", false, 1), "ticket: tag must be 8 lowercase hex");
            string save = Path.Combine(tmp, "ticket-save");
            Directory.CreateDirectory(save);
            InviteTicket.Write(save, "host", me, true, 5);
            Check(File.ReadAllText(Path.Combine(save, InviteTicket.FileName)) == "mp_invite 1\nrole=host\nfriend=4281ca19\nopen=1\ntime=5\n" && Directory.GetFiles(save).Length == 1, "ticket: written in place, no temp left");
            string linkedSave = Path.Combine(tmp, "ticket-linked");
            if (Junction(linkedSave, save)) ThrowsMsg(() => InviteTicket.Write(linkedSave, "host", me, false, 5), "link", "ticket: never written through a linked save folder");

            // The panel over a fake helper: handles, no ids or tags on the page, Invite and Join.
            var ser = new System.Web.Script.Serialization.JavaScriptSerializer();
            string listLine = "friends " + ser.Serialize(new Dictionary<string, object>
            {
                { "me", me },
                { "f", new object[] {
                    new Dictionary<string, object> { { "id", "11" }, { "st", 1 }, { "app", 246420 }, { "n", "Friend B" }, { "p", new Dictionary<string, object> { { "rally", "host" }, { "rally_b", b }, { "rally_inv", me }, { "rally_seats", "1" } } } },
                    new Dictionary<string, object> { { "id", "15" }, { "st", 1 }, { "app", 246420 }, { "n", "Friend Z <i>F</i>" }, { "p", new Dictionary<string, object> { { "rally", "launcher" }, { "rally_b", b } } } },
                    new Dictionary<string, object> { { "id", "19" }, { "st", 3 }, { "app", 0 } } } },
            });
            var helper = new FakeHelper();
            helper.Replies.Enqueue("0 ready");
            helper.Answer = l => l == "list" ? listLine : l == "quit" ? null : "ok";
            var host = new SteamFriendsHost(() => helper, () => false, () => b);
            host.Start(false);
            string hs = host.Step();
            Check(hs == "list 3", "panel: helper listed (" + hs + ")");
            bool on = true;
            var muteList = new List<string>();
            var panel = new FriendsPanel(host, () => on, () => b, () => muteList);
            var view = panel.Status(1000);
            var rows = ((object[])view["rows"]).Cast<Dictionary<string, object>>().ToList();
            string json = ser.Serialize(view);
            Check((string)view["state"] == "on" && rows.Count == 3 && (string)rows[0]["h"] == "h1" && (bool)rows[0]["join"] && (bool)rows[1]["invite"] && (string)rows[2]["name"] == FriendsPanel.NoName,
                "panel: rows with handles, buttons, and Steam friend for no name");
            Check(!json.Contains(me) && !json.Contains("\"11\"") && !json.Contains("\"15\"") && !json.Contains("rally_"), "panel: no Steam ID, tag or presence value reaches the page");
            long cardGen = (long)view["gen"];   // the invite card keeps the view it came with
            Check(((object[])view["toasts"]).Length == 1 && ((object[])panel.Status(1001)["toasts"]).Length == 0, "panel: the invite toasts once");
            var written = new List<string>();
            Action<string, string, bool> write = (role, tag, open) => written.Add(role + " " + tag);
            long g2 = (long)panel.Status(1002)["gen"];
            Check(g2 > cardGen, "panel: every view has a new number");
            panel.Join("h1", g2, 1002, write);
            panel.Invite("h2", g2, 1002, write);
            Check(written.SequenceEqual(new[] { "join " + RallyTag.Of(11), "host " + RallyTag.Of(15) }), "panel: Join and Invite write the friend's tag, resolved in C#");
            ThrowsMsg(() => panel.Invite("h1", g2, 1002, write), "same build", "panel: no Invite on a host");
            ThrowsMsg(() => panel.Join("h9", g2, 1002, write), "changed", "panel: unknown handle refused");
            ThrowsMsg(() => panel.Join("h1", 999999, 1002, write), "changed", "S313P-1: unknown view number refused");
            ThrowsMsg(() => panel.Join("h3", g2, 1002, write), "can't be joined", "panel: no Join on an Online friend");
            Check(panel.MuteKey("h1", g2, 1002) == "11", "panel: mute key is the Steam ID, kept by the launcher");
            on = false;
            var offView = panel.Status(1003);
            Check((string)offView["state"] == "off" && ((object[])offView["rows"]).Length == 0, "panel: switched off, nothing listed");
            ThrowsMsg(() => panel.Join("h1", g2, 1003, write), "changed", "panel: switched off, old handles are dead");
            panel.TestNames = true;
            on = true;
            var testView = panel.Status(1004);
            Check(((object[])testView["rows"]).Cast<Dictionary<string, object>>().Select(r => (string)r["name"]).SequenceEqual(new[] { "Friend 1", "Friend 2", "Friend 3" }), "panel: test mode shows Friend 1, 2, 3");
            panel.TestNames = false;

            // The list reorders (a new host sorts first, Friend Z left). The
            // card's old handle still opens the friend it showed, never whoever took that row.
            listLine = "friends " + ser.Serialize(new Dictionary<string, object>
            {
                { "me", me },
                { "f", new object[] {
                    new Dictionary<string, object> { { "id", "10" }, { "st", 1 }, { "app", 246420 }, { "n", "Friend A" }, { "p", new Dictionary<string, object> { { "rally", "host" }, { "rally_b", b }, { "rally_open", "1" }, { "rally_seats", "1" } } } },
                    new Dictionary<string, object> { { "id", "11" }, { "st", 1 }, { "app", 246420 }, { "n", "Friend B" }, { "p", new Dictionary<string, object> { { "rally", "host" }, { "rally_b", b }, { "rally_inv", me }, { "rally_seats", "1" } } } },
                    new Dictionary<string, object> { { "id", "19" }, { "st", 3 }, { "app", 0 } } } },
            });
            Check(host.Step() == "list 3", "panel: reordered list read");
            var reView = panel.Status(1010);
            long g3 = (long)reView["gen"];
            var re = ((object[])reView["rows"]).Cast<Dictionary<string, object>>().ToList();
            string hA = (string)re[0]["h"];
            Check((string)re[0]["name"] == "Friend A" && hA != "h1" && hA != "h2" && hA != "h3" && (string)re[1]["h"] == "h1" && (string)re[2]["h"] == "h3",
                "panel: a new friend gets a new handle; the others keep theirs (" + string.Join(",", re.Select(r => (string)r["h"])) + ")");
            written.Clear();
            panel.Join("h1", cardGen, 1010, write);
            Check(written.SequenceEqual(new[] { "join " + RallyTag.Of(11) }), "S313P-1: the 10 s-old card joins the friend it showed (Friend B), not the new first row (Friend A)");
            ThrowsMsg(() => panel.Join(hA, cardGen, 1010, write), "changed", "S313P-1: a handle that wasn't on the card's view is refused");
            ThrowsMsg(() => panel.Invite("h2", g3, 1010, write), "changed", "panel: a friend who left can't be resolved");
            ThrowsMsg(() => panel.Join("h1", cardGen, 1061, write), "changed", "S313P-1: a card whose view is over 60 s old is refused");
            panel.Status(1080);
            ThrowsMsg(() => panel.Invite("h2", g2, 1080, write), "changed", "panel: and their handle is gone after 60 s");
            var lateView = panel.Status(1200);
            var late = ((object[])lateView["rows"]).Cast<Dictionary<string, object>>().ToList();
            Check(late.All(r => (string)r["h"] != "h1" && (string)r["h"] != "h2"), "panel: a handle unseen for over 60 s is never handed out again");
            ThrowsMsg(() => panel.Join("h1", (long)lateView["gen"], 1200, write), "changed", "panel: and the expired handle no longer resolves");
        }

        static void SteamFriendsTests(string tmp)
        {
            FriendsLockTests();
            FriendsPanelTests(tmp);
            // R3 tag, against values computed outside this code (Python FNV-1a) for made-up ids.
            Check(RallyTag.Of(76561190000000001UL) == "4281ca19" && RallyTag.Of(76561190000000002UL) == "3f81c560" && RallyTag.Of(76561199999999999UL) == "3b9dee84",
                "steam: tag is FNV-1a of rally:<id>, 8 lowercase hex");

            // Presence patterns (S308-H2).
            var good = RallyPresence.Parse(new Dictionary<string, string> { { "rally", "host" }, { "rally_b", "0123456789ab" }, { "rally_open", "1" }, { "rally_seats", "1" }, { "rally_inv", "4281ca19,3f81c560" }, { "rally_lvl", "7:2" } });
            Check(good.State == "host" && good.Build == "0123456789ab" && good.Open && good.Seats == 1 && good.Invites.Count == 2 && good.Level == 7 && good.Difficulty == 2, "steam: good presence parses");
            foreach (var kv in new[] {
                new[] { "rally", "HOST" }, new[] { "rally", "host " }, new[] { "rally", "hosting" }, new[] { "rally_b", "0123456789AB" }, new[] { "rally_b", "0123456789abc" },
                new[] { "rally_open", "0" }, new[] { "rally_seats", "8" }, new[] { "rally_seats", "-1" }, new[] { "rally_inv", "4281ca1" }, new[] { "rally_inv", "4281ca19," },
                new[] { "rally_inv", string.Join(",", Enumerable.Repeat("4281ca19", 8)) }, new[] { "rally_lvl", "0:1" }, new[] { "rally_lvl", "7:" }, new[] { "rally_lvl", "1000:1" }, new[] { "rally_lvl", "7:2\n" } })
                Check(!RallyPresence.ValueOk(kv[0], kv[1]), "steam: presence " + kv[0] + " refuses a bad value (len " + kv[1].Length + ")");
            var bad = RallyPresence.Parse(new Dictionary<string, string> { { "rally", "<b>x</b>" }, { "rally_lvl", "99999:9" }, { "connect", "+connect 1" } });
            Check(bad.State == null && bad.Level == -1, "steam: bad values count as absent, other keys ignored");
            Check(RallyPresence.ValueOk("status", "Rally co-op: level 7") && !RallyPresence.ValueOk("status", "Rally co-op: Friend 1"), "steam: status is a fixed text");

            // Names (hard rule 3).
            Check(SteamNames.Clean("Friend\u202E 1") == "Friend 1" && SteamNames.Clean("a\u200Bb") == "ab", "steam: bidi and zero-width characters stripped");
            Check(SteamNames.Clean("a\tb") == null && SteamNames.Clean("a\u0085b") == null && SteamNames.Clean("[unknown]") == null && SteamNames.Clean("\u200B") == null && SteamNames.Clean("a\uD800") == null,
                "steam: control characters, [unknown], empty and lone surrogates fail");
            Check(SteamNames.Clean(new string('x', 40)).Length == 32 && SteamNames.Clean(string.Concat(Enumerable.Repeat("\U0001F600", 40))).Length == 64, "steam: cut at 32 characters, never inside one");
            Check(SteamNames.FromBytes(new byte[] { 0x46, 0xC3 }) == null && SteamNames.FromBytes(Encoding.UTF8.GetBytes("Friend 2")) == "Friend 2" && SteamNames.FromBytes(new byte[200]) == null,
                "steam: names must be UTF-8 and short");

            // The helper's command loop with a fake Steam.
            var s = new FakeSteam();
            ulong f1 = 76561190000000002UL, f2 = 76561190000000003UL, f3 = 76561190000000004UL, f4 = 76561190000000005UL, f5 = 76561190000000006UL;
            s.Ids.AddRange(new[] { f1, f2, f3, f4, f5 });
            s.States[f1] = 1; s.Apps[f1] = 246420; s.Names[f1] = Encoding.UTF8.GetBytes("Friend 1");
            s.Rp[f1 + "/rally"] = "host"; s.Rp[f1 + "/rally_inv"] = RallyTag.Of(s.Me); s.Rp[f1 + "/rally_b"] = "0123456789ab"; s.Rp[f1 + "/connect"] = "+connect x";
            s.States[f2] = 3; s.Apps[f2] = 458710; s.Names[f2] = Encoding.UTF8.GetBytes("Friend\u202E 2");
            s.States[f3] = 1;
            s.States[f4] = 0;
            s.Throws = f5;
            var input = new StringReader("1 list\n2 set rally launcher\n3 set rally_b 0123456789ab\n4 set rally hacked\n5 set connect +connect 1\n6 set status Rally co-op\n7 list\n" +
                "8 " + new string('x', 400) + "\n9 bogus\n10 clear\nlist\n011 clear\n");
            var output = new StringWriter();
            int code = SteamHelper.Serve(s, input, output);
            var replies = output.ToString().Split('\n');
            Check(code == SteamHelper.ExitOk && replies[0] == "0 ready" && replies[1].StartsWith("1 friends ") && replies[2] == "2 ok" && replies[3] == "3 ok" && replies[4] == "4 bad" && replies[5] == "5 bad" && replies[6] == "6 ok" &&
                replies[7].StartsWith("7 friends ") && replies[8] == "0 unknown" && replies[9] == "9 unknown" && replies[10] == "10 ok" && replies[11] == "0 unknown" && replies[12] == "0 unknown",
                "steam helper: numbered fixed commands; bad keys, values, long lines and unnumbered lines refused (" + string.Join("|", replies.Select(r => r.Length > 12 ? r.Substring(0, 12) : r)) + ")");
            replies[1] = replies[1].Substring(2);
            Check(s.ClearedBeforeShutdown && s.ShutDown && s.Mine.Count == 0, "steam helper: EOF clears presence, then shuts Steam down");
            Check(s.Requests == 1, "steam helper: presence asked once a minute per friend in KR1, not per list");
            Check(!replies[1].Contains("+connect") && !replies[1].Contains("\u202E"), "steam helper: only R3 keys and clean names leave the helper");

            // The launcher's strict parse of that line.
            var list = SteamFriendList.Parse(replies[1]);
            Check(list != null && list.MyTag == RallyTag.Of(s.Me) && list.Friends.Count == 3, "steam list: parsed; offline and the friend whose read threw are left out");
            var row1 = list.Friends.Single(f => f.Id == f1);
            Check(row1.Group == "rally" && row1.Rally.State == "host" && row1.Rally.Invites.Contains(list.MyTag) && row1.Name == "Friend 1", "steam list: In Rally, hosting, has invited me");
            Check(list.Friends.Single(f => f.Id == f2).Group == "kr" && list.Friends.Single(f => f.Id == f2).Name == "Friend 2", "steam list: Playing Kingdom Rush; name cleaned");
            Check(list.Friends.Single(f => f.Id == f3).Group == "online", "steam list: Online");
            foreach (var badLine in new[] { null, "", "friends", "friends {", "friends []", "friends {\"me\":\"XYZ\",\"f\":[]}", "friends {\"me\":\"4281ca19\"}", "list {}", "friends " + new string(' ', SteamFriendList.MaxLine) })
                Check(SteamFriendList.Parse(badLine) == null, "steam list: refused: " + (badLine == null ? "null" : badLine.Length > 30 ? badLine.Substring(0, 30) : badLine));
            var mixed = SteamFriendList.Parse("friends {\"me\":\"4281ca19\",\"f\":[{\"id\":\"0\",\"st\":1},{\"id\":\"12\",\"st\":9},{\"id\":\"12\",\"st\":1,\"app\":-1},{\"id\":\"x\",\"st\":1},{\"id\":\"76561190000000002\",\"st\":1,\"n\":\"a\\tb\",\"p\":{\"rally\":\"host\"}}]}");
            Check(mixed != null && mixed.Dropped == 4 && mixed.Friends.Count == 1 && mixed.Friends[0].Name == null && mixed.Friends[0].Group == "online", "steam list: a bad row drops alone; a bad name shows as Steam friend; presence outside KR1 doesn't count");

            var noInit = new FakeSteam { InitOk = false };
            Check(SteamHelper.Serve(noInit, new StringReader("1 list\n"), new StringWriter()) == SteamHelper.ExitInitFailed && noInit.ShutDown == false, "steam helper: init failure ends it");

            // A throwing Steam call answers "error" and the helper keeps serving.
            var throwing = new FakeSteam();
            throwing.Ids.Add(1);
            var thOut = new StringWriter();
            var th = new ThrowingSet(throwing);
            int thCode = SteamHelper.Serve(th, new StringReader("1 set rally launcher\n2 clear\n3 list\n"), thOut);
            var thReplies = thOut.ToString().Split('\n');
            Check(thCode == SteamHelper.ExitOk && thReplies[1] == "1 error" && thReplies[2] == "2 ok" && thReplies[3].StartsWith("3 friends ") && throwing.ShutDown,
                "S313H-5: an exception in one command answers error; the helper goes on and still shuts down cleanly");
            var quitSteam = new FakeSteam();
            var quitOut = new StringWriter();
            Check(SteamHelper.Serve(quitSteam, new StringReader("1 quit\n2 list\n"), quitOut) == SteamHelper.ExitOk && quitOut.ToString() == "0 ready\n" && quitSteam.ShutDown,
                "steam helper: the launcher's numbered quit ends it at once (" + quitOut.ToString().Replace("\n", "|") + ")");

            // The host: start, presence set, list, stop for a game, back after, 3 failed starts.
            bool gameActive = false;
            var helpers = new List<FakeHelper>();
            Func<FakeHelper> good1 = () =>
            {
                var h = new FakeHelper();
                h.Replies.Enqueue("0 ready");
                h.Answer = l => l == "list" ? replies[1] : l == "quit" ? null : "ok";
                helpers.Add(h);
                return h;
            };
            Func<FakeHelper> next = good1;
            var host = new SteamFriendsHost(() => next(), () => gameActive, () => "0123456789ab");
            Check(host.Step() == null && helpers.Count == 0, "steam host: off until started");
            host.Start(false);   // no timer: Step by hand
            string st1 = host.Step();
            Check(st1 == "list 3" && host.State == "on" && helpers.Count == 1 &&
                helpers[0].Sent.Take(3).SequenceEqual(new[] { "set rally launcher", "set rally_b 0123456789ab", "set status Rally co-op" }), "steam host: started, own presence set (launcher, build), listed (" + st1 + ")");
            gameActive = true;
            host.StopForGame();
            Check(helpers[0].Stopped && helpers[0].Sent.Contains("quit") && host.State == "paused" && host.Last == null, "steam host: stopped before a game starts");
            Check(host.Step() == "paused" && helpers.Count == 1, "steam host: no helper while the game is starting or running");
            gameActive = false;
            Check(host.Step() == "list 3" && helpers.Count == 2, "steam host: back once the game has ended");
            helpers[1].Gone = true;
            next = () => { var h = new FakeHelper(); h.Replies.Enqueue("0 unavailable no steam_api.dll"); helpers.Add(h); return h; };
            host.Step(); host.Step();
            Check(host.Step() == "unavailable" && host.State == "unavailable" && host.Step() == null, "steam host: 3 failed starts, then unavailable until the launcher starts again");
            int made = helpers.Count;
            host.Step();
            Check(helpers.Count == made, "steam host: no more starts");

            // A stray line and a late answer to an earlier command never stand in for
            // this command's answer.
            var stray = new FakeHelper();
            stray.Replies.Enqueue("0 ready");
            int listCalls = 0;
            stray.Answer = l =>
            {
                if (l != "list") return l == "quit" ? null : "ok";
                listCalls++;
                // Before the real answer: a line with no number, and an old command's number.
                stray.Replies.Enqueue("friends {\"me\":\"deadbeef\",\"f\":[]}");
                stray.Replies.Enqueue("1 friends {\"me\":\"deadbeef\",\"f\":[]}");
                return replies[1];
            };
            var strayHost = new SteamFriendsHost(() => stray, () => false, () => "0123456789ab");
            strayHost.Start(false);
            string ss = strayHost.Step();
            Check(ss == "list 3" && strayHost.Last.MyTag == RallyTag.Of(s.Me) && stray.Raw.All(r => { string q, c; return SteamHelper.SplitSeq(r, out q, out c); }),
                "S313H-4: every command is numbered and only its own numbered answer counts (" + ss + ")");

            // Exports allow-list and the build id from pins.
            Check(SteamApi.Exports.Length == 16 && SteamApi.Exports.All(e => e.StartsWith("SteamAPI_", StringComparison.Ordinal)) &&
                !SteamApi.Exports.Any(e => e.Contains("Matchmaking") || e.Contains("Networking") || e.Contains("AcceptP2P") || e == "SteamAPI_ISteamFriends_GetPersonaName"),"steam: only the 16 allow-listed exports, no networking or lobby calls");
            var pinFiles = new Dictionary<string, byte[]> { { "mod/a.lua", Encoding.ASCII.GetBytes("a") }, { "mod/b.lua", Encoding.ASCII.GetBytes("b") }, { "stub/main.lua", Encoding.ASCII.GetBytes("m") }, { "stub/overlay.lua", Encoding.ASCII.GetBytes("o") } };
            var pins = new List<string>();
            foreach (var kv in pinFiles) { pins.Add(kv.Key); pins.Add(ModInstaller.FileSha256Bytes(kv.Value)); }
            var pinsWithSkipped = new List<string>(pins) { StubInstaller.GameMainEntry, new string('A', 64), StubInstaller.ModVersionEntry, new string('B', 64) };
            Check(StubInstaller.PinnedBuildId(pinsWithSkipped.ToArray()) == StubInstaller.BuildId(pinFiles) && StubInstaller.PinnedBuildId(new string[0]) == null, "steam: rally_b from the pins equals the b an install writes");
        }
#endif

        // GameWatch (the Steam helper waits for a game the launcher started).
        static void GameWatchTests()
        {
            var gw = new GameWatch();
            bool up = false;
            Check(!gw.Running(100, () => true), "gamewatch: nothing started, not running (even if the game runs)");
            gw.Started(100);
            Check(!gw.Running(150, () => up), "gamewatch: started, not up yet");
            up = true;
            Check(gw.Running(160, () => up), "gamewatch: up");
            up = false;
            Check(!gw.Running(170, () => up) && !gw.Running(171, () => true), "gamewatch: gone, ended until the next Play");
            gw.Started(200);
            Check(!gw.Running(200 + GameWatch.StartGraceS + 1, () => false) && !gw.Running(500, () => true), "gamewatch: never showed up in the grace time, ended");
            gw.Started(600);
            Check(!gw.Running(601, () => { throw new InvalidOperationException(); }), "gamewatch: a failing check counts as not running");
        }

        // GameFiles.ReplaceFile (the invite ticket's writer): a new temp, then a rename over the
        // name; links are replaced, never written through.
        static void ReplaceFileTests(string tmp)
        {
            string root = Path.Combine(tmp, "replacefile");
            string save = Path.Combine(root, "kingdom_rush");
            Directory.CreateDirectory(save);
            const string name = "mp_invite.txt";
            string file = Path.Combine(save, name);
            byte[] data = Encoding.ASCII.GetBytes("mp_invite 1\n");
            GameFiles.ReplaceFile(save, name, data);
            Check(File.ReadAllBytes(file).SequenceEqual(data) && Directory.GetFiles(save).Length == 1, "replacefile: written, no temp left");
            string victim = Path.Combine(root, "victim.txt");
            File.WriteAllText(victim, "keep");
            File.Delete(file);
            Check(CreateHardLinkW(file, victim, IntPtr.Zero), "replacefile: test hard link made");
            GameFiles.ReplaceFile(save, name, data);
            Check(File.ReadAllText(victim) == "keep" && File.ReadAllBytes(file).SequenceEqual(data), "replacefile: a hard link at the name is replaced, its other name untouched");
            File.Delete(file);
            string vdir = Path.Combine(root, "victimdir");
            Directory.CreateDirectory(vdir);
            File.WriteAllText(Path.Combine(vdir, "keep.txt"), "keep");
            if (Junction(file, vdir))
            {
                Throws<IOException>(() => GameFiles.ReplaceFile(save, name, data), "replacefile: a junction at the name refuses the write");
                Check(Directory.GetFiles(vdir).SequenceEqual(new[] { Path.Combine(vdir, "keep.txt") }) && Directory.GetFiles(save).Length == 0, "replacefile: nothing written into the junction, no temp left");
                Directory.Delete(file, false);
            }
            else Check(false, "replacefile: couldn't make the junction");
            string linkSave = Path.Combine(root, "linked_save");
            if (Junction(linkSave, save))
                ThrowsMsg(() => GameFiles.ReplaceFile(linkSave, name, data), "link", "replacefile: a save folder that is a link refuses");
            ThrowsMsg(() => GameFiles.ReplaceFile(Path.Combine(root, "missing"), name, data), "isn't there", "replacefile: no save folder, nothing made");
            Check(!Directory.Exists(Path.Combine(root, "missing")), "replacefile: the save folder isn't created");
        }

        // The Discord invite comes only from launcher.json and only in two forms.
        static void DiscordLinkTests(string tmp)
        {
            string cfgPath = Path.Combine(tmp, "discord", "launcher.json");
            Directory.CreateDirectory(Path.GetDirectoryName(cfgPath));
            File.WriteAllText(cfgPath, "{\"located\":{},\"checkUpdates\":true}");
            var none = LauncherConfig.Load(cfgPath);
            Check(none.discordInvite == "" && DiscordLink.Valid(none.discordInvite) == null, "discord: no key in launcher.json, no link");
            File.WriteAllText(cfgPath, "{\"located\":{},\"discordInvite\":\"https://discord.gg/AbC-12\"}");
            var set = LauncherConfig.Load(cfgPath);
            Check(DiscordLink.Valid(set.discordInvite) == "https://discord.gg/AbC-12", "discord: invite read from launcher.json");
            set.Save(cfgPath);
            Check(LauncherConfig.Load(cfgPath).discordInvite == "https://discord.gg/AbC-12", "discord: invite kept when launcher.json is saved");
            Check(DiscordLink.Valid("https://discord.com/invite/xY9z") == "https://discord.com/invite/xY9z"
                && DiscordLink.Valid("  https://discord.gg/abcd \n") == "https://discord.gg/abcd", "discord: both invite forms, outer spaces trimmed");
            string why = "";
            foreach (var bad in new[] { null, "", "http://discord.gg/abcd", "https://discord.gg/", "https://discord.gg/a", "https://discord.gg/abcd/",
                "https://discord.gg/abcd?x=1", "https://discord.gg/abcd#x", "https://discord.gg.evil.example/abcd", "https://evil.example/discord.gg/abcd",
                "https://user:@discord.gg/abcd", "https://discord.gg:443/abcd", "https://Discord.gg/abcd", "https://www.discord.gg/abcd",
                "https://discord.com/abcd", "https://discord.com/invite/", "https://discordapp.com/invite/abcd", "https://discord.gg/ab cd",
                "https://discord.gg/abcd\nhttps://evil.example", "javascript:alert(1)", "https://discord.gg/" + new string('a', 33), "https://discord.gg/ab%2F" })
                if (DiscordLink.Valid(bad) != null) why += " [" + bad + "]";
            Check(why == "", "discord: anything else refused" + why);
        }

        // The mod's options file: rally-settings.txt in a fake save folder.
        static void CoopOptionsTests(string tmp)
        {
            string save = Path.Combine(tmp, "coop-options", "kingdom_rush");
            string file = Path.Combine(save, CoopOptions.FileName);
            Check(CoopOptions.ShowPingIn(save) && CoopOptions.ShowPingIn(null), "options: ping on with no save folder");
            ThrowsMsg(() => CoopOptions.Set(save, CoopOptions.ShowPing, false), "save folder yet", "options: no save folder, nothing written");
            Directory.CreateDirectory(save);
            Check(CoopOptions.ShowPingIn(save), "options: ping on by default (no file)");
            CoopOptions.Set(save, CoopOptions.ShowPing, false);
            Check(File.ReadAllText(file) == "show_ping = false\n" && !CoopOptions.ShowPingIn(save), "options: ping off written as show_ping = false");
            CoopOptions.Set(save, CoopOptions.ShowPing, true);
            Check(File.ReadAllText(file) == "show_ping = true\n" && CoopOptions.ShowPingIn(save), "options: ping on written as show_ping = true");
            Check(Directory.GetFiles(save).Length == 1, "options: no temp file left");
            File.WriteAllBytes(file, Encoding.ASCII.GetBytes("other_key = true\r\njunk line\n  show_ping\t=\tfalse \nshow_ping = true\nshow_ping=false"));
            Check(!CoopOptions.ShowPingIn(save), "options: spaces, tabs, CRLF and the last repeated line read");
            CoopOptions.Set(save, CoopOptions.ShowPing, true);
            Check(File.ReadAllText(file) == "other_key = true\nshow_ping = true\n", "options: other options kept in order, junk dropped");
            string k, why = "";
            bool v;
            foreach (var bad in new[] { "Show_ping = false", "show_ping = FALSE", "show_ping = 0", "show-ping = false", "= false",
                "show_ping = false x", "show_ping == false", new string('a', 33) + " = false" })
                if (CoopOptions.ParseLine(bad, out k, out v)) why += " [" + bad + "]";
            Check(why == "", "options: lines not in the form ignored" + why);
            Check(CoopOptions.ParseLine(new string('a', 32) + "=true", out k, out v) && v && k.Length == 32, "options: 32-char key, no spaces");
            File.WriteAllBytes(file, new byte[] { (byte)'s', 0xC3, 0xA9, (byte)'\n' }.Concat(Encoding.ASCII.GetBytes("show_ping = false\n")).ToArray());
            Check(CoopOptions.ShowPingIn(save), "options: non-ASCII file reads as defaults");
            File.WriteAllBytes(file, Encoding.ASCII.GetBytes("show_ping = false\n" + new string('#', CoopOptions.MaxBytes)));
            Check(CoopOptions.ShowPingIn(save), "options: oversized file reads as defaults");

            // classic_coop, read as the mod reads it; default false (One Kingdom Rebalanced)
            Check(!CoopOptions.ClassicCoopIn(save) && !CoopOptions.ClassicCoopIn(null) && !CoopOptions.ClassicCoopIn(Path.Combine(tmp, "coop-options", "none")),
                "options: rules default to One Kingdom Rebalanced (oversized file, no folder, no save folder)");
            File.WriteAllText(file, "show_ping = false\n");
            Check(!CoopOptions.ClassicCoopIn(save), "options: no classic_coop key reads as One Kingdom Rebalanced");
            CoopOptions.Set(save, CoopOptions.ClassicCoop, true);
            Check(File.ReadAllText(file) == "show_ping = false\nclassic_coop = true\n" && CoopOptions.ClassicCoopIn(save) && !CoopOptions.ShowPingIn(save),
                "options: classic_coop = true is written after show_ping, which stays");
            Check(Encoding.ASCII.GetString(CoopOptions.With(Encoding.ASCII.GetBytes("show_ping = false\n"), CoopOptions.ClassicCoop, true)) == "show_ping = false\nclassic_coop = true\n",
                "options: With(old, classic_coop, true) keeps show_ping");
            foreach (var odd in new[] { "classic_coop = yes\n", "classic_coop = TRUE\n", "classic_coop = 1\n", "Classic_coop = true\n" })
            {
                File.WriteAllText(file, odd);
                Check(!CoopOptions.ClassicCoopIn(save), "options: '" + odd.Trim() + "' reads as One Kingdom Rebalanced");
            }
            File.WriteAllBytes(file, new byte[] { 0xC3, 0xA9, (byte)'\n' }.Concat(Encoding.ASCII.GetBytes("classic_coop = true\n")).ToArray());
            Check(!CoopOptions.ClassicCoopIn(save), "options: a non-ASCII file reads as One Kingdom Rebalanced");
            CoopOptions.Set(save, CoopOptions.ClassicCoop, false);
            Check(File.ReadAllText(file) == "classic_coop = false\n" && !CoopOptions.ClassicCoopIn(save), "options: classic_coop = false written back");

            // lock_cursor, default true (no folder, no file, no key, a bad value or a bad file).
            Check(CoopOptions.LockCursorIn(null) && CoopOptions.LockCursorIn(Path.Combine(tmp, "coop-options", "none")),
                "options: cursor lock on with no save folder");
            Check(CoopOptions.LockCursorIn(save), "options: no lock_cursor key reads as on");
            CoopOptions.Set(save, CoopOptions.LockCursor, false);
            Check(File.ReadAllText(file) == "classic_coop = false\nlock_cursor = false\n" && !CoopOptions.LockCursorIn(save) && !CoopOptions.ClassicCoopIn(save),
                "options: lock_cursor = false written after classic_coop and read back");
            CoopOptions.Set(save, CoopOptions.LockCursor, true);
            Check(File.ReadAllText(file) == "classic_coop = false\nlock_cursor = true\n" && CoopOptions.LockCursorIn(save),
                "options: lock_cursor = true written in place and read back");
            foreach (var odd in new[] { "lock_cursor = no\n", "lock_cursor = FALSE\n", "lock_cursor = 0\n", "Lock_cursor = false\n", "lock-cursor = false\n" })
            {
                File.WriteAllText(file, odd);
                Check(CoopOptions.LockCursorIn(save), "options: '" + odd.Trim() + "' reads as cursor lock on");
            }
            File.WriteAllBytes(file, new byte[] { 0xC3, 0xA9, (byte)'\n' }.Concat(Encoding.ASCII.GetBytes("lock_cursor = false\n")).ToArray());
            Check(CoopOptions.LockCursorIn(save), "options: a non-ASCII file reads as cursor lock on");
            File.WriteAllText(file, "show_ping = false\r\n\tlock_cursor\t=  false \r\n");
            Check(!CoopOptions.LockCursorIn(save) && !CoopOptions.ShowPingIn(save), "options: lock_cursor = false with CRLF, tabs and spaces reads off");
            CoopOptions.Set(save, CoopOptions.ShowPing, true);
            Check(File.ReadAllText(file) == "show_ping = true\nlock_cursor = false\n" && !CoopOptions.LockCursorIn(save),
                "options: setting show_ping keeps lock_cursor = false");

            // A file the launcher can't replace: refused, and no temp file is left behind.
            File.WriteAllText(file, "show_ping = true\n");
            File.SetAttributes(file, FileAttributes.ReadOnly);
            try
            {
                ThrowsMsg(() => CoopOptions.Set(save, CoopOptions.ShowPing, false), "Couldn't save", "options: a file that can't be replaced is refused");
                Check(Directory.GetFiles(save).Length == 1 && File.ReadAllText(file) == "show_ping = true\n", "options: no temp left after a failed save, file unchanged");
            }
            finally { File.SetAttributes(file, FileAttributes.Normal); }

            // A save folder that is a link is never written through.
            string target = Path.Combine(tmp, "coop-options", "junction target");
            string linked = Path.Combine(tmp, "coop-options", "linked save");
            Directory.CreateDirectory(target);
            if (Junction(linked, target))
            {
                ThrowsMsg(() => CoopOptions.Set(linked, CoopOptions.ShowPing, false), "is a link", "options: never writes through a linked save folder");
                Check(Directory.GetFiles(target).Length == 0, "options: nothing written through the link");
                Check(CoopOptions.ShowPingIn(linked), "options: a linked save folder still reads as ping on");
                Check(!CoopOptions.ClassicCoopIn(linked), "options: a linked save folder reads as One Kingdom Rebalanced");
            }
            else Check(false, "options: test junction made");
        }

        // The page's title bar: only the known window ops, with no other argument.
        static void WindowFrameTests()
        {
            Func<object, WindowFrame.Op> op = v => WindowFrame.Parse(new Dictionary<string, object> { { "op", v } });
            Check(op("drag") == WindowFrame.Op.Drag && op("top") == WindowFrame.Op.Top && op("topleft") == WindowFrame.Op.TopLeft
                && op("topright") == WindowFrame.Op.TopRight && op("min") == WindowFrame.Op.Minimize
                && op("max") == WindowFrame.Op.Maximize && op("close") == WindowFrame.Op.Close, "window: known ops");
            Check(op("Close") == WindowFrame.Op.None && op("bottom") == WindowFrame.Op.None && op("") == WindowFrame.Op.None
                && op(null) == WindowFrame.Op.None && op(2) == WindowFrame.Op.None && op(new object[] { "close" }) == WindowFrame.Op.None, "window: other ops refused");
            Check(WindowFrame.Parse(null) == WindowFrame.Op.None && WindowFrame.Parse(new Dictionary<string, object>()) == WindowFrame.Op.None
                && WindowFrame.Parse(new Dictionary<string, object> { { "op", "close" }, { "x", 1 } }) == WindowFrame.Op.None
                && WindowFrame.Parse(new Dictionary<string, object> { { "cmd", "close" } }) == WindowFrame.Op.None, "window: no args, extra args, wrong key refused");
            Check(WindowFrame.HitFor(WindowFrame.Op.Drag) == 2 && WindowFrame.HitFor(WindowFrame.Op.Top) == 12 && WindowFrame.HitFor(WindowFrame.Op.TopLeft) == 13
                && WindowFrame.HitFor(WindowFrame.Op.TopRight) == 14 && WindowFrame.HitFor(WindowFrame.Op.Close) == 0, "window: hit-test codes");
            Check(WindowFrame.ClientTop(100, 50, 58, false) == 100 && WindowFrame.ClientTop(-8, -8, 0, true) == 0
                && WindowFrame.ClientTop(-11, 1909, 1920, true) == 0, "window: caption dropped, maximized top on screen");
            var dc = new System.Drawing.Size(4, 4);
            var at = new System.Drawing.Point(300, 10);
            Check(WindowFrame.IsDoubleClick(1000, at, 1400, new System.Drawing.Point(301, 9), 500, dc), "window: double-click");
            Check(!WindowFrame.IsDoubleClick(1000, at, 1600, at, 500, dc) && !WindowFrame.IsDoubleClick(1000, at, 1100, new System.Drawing.Point(320, 10), 500, dc)
                && !WindowFrame.IsDoubleClick(1000, at, 900, at, 500, dc), "window: slow, moved or earlier press is no double-click");
            Check(WindowFrame.IsDoubleClick(int.MaxValue - 100, at, int.MinValue + 100, at, 500, dc), "window: double-click across the tick wrap");
            Check(WindowFrame.PointLParam(new System.Drawing.Point(-5, 20)).ToInt64() == ((20L << 16) | 0xFFFB)
                && (WindowFrame.PointLParam(new System.Drawing.Point(10, -2)).ToInt64() & 0xFFFFFFFFL) == 0xFFFE000AL, "window: lParam packs signed x and y");
            int l = 0, t = 0, r = 1920, bt = 1080;
            WindowFrame.InsetForAutoHide(ref l, ref t, ref r, ref bt, WindowFrame.Edges.None);
            Check(l == 0 && t == 0 && r == 1920 && bt == 1080, "window: no auto-hide bar, no inset");
            WindowFrame.InsetForAutoHide(ref l, ref t, ref r, ref bt, WindowFrame.Edges.Bottom);
            Check(l == 0 && t == 0 && r == 1920 && bt == 1078, "window: auto-hide bar at the bottom, bottom 2 px in");
            l = -1920; t = 0; r = 0; bt = 1080;
            WindowFrame.InsetForAutoHide(ref l, ref t, ref r, ref bt, WindowFrame.Edges.Left | WindowFrame.Edges.Top);
            Check(l == -1918 && t == 2 && r == 0 && bt == 1080, "window: auto-hide bars left and top, those edges 2 px in");
            Check(WindowFrame.HeightWithoutCaption(759, -31) == 728, "window: caption height taken off WinForms' window size");
            l = 0; t = 0; r = 1920; bt = 1080;
            WindowFrame.InsetForAutoHide(ref l, ref t, ref r, ref bt, WindowFrame.Edges.Right);
            Check(l == 0 && t == 0 && r == 1918 && bt == 1080, "window: auto-hide bar at the right, right 2 px in");
        }

        // A real FramelessForm (no caption) keeps its size through seven maximize and
        // restore cycles by each route: WindowState (the page's button and double-click), the
        // system menu commands (Win+Up/Down, title-bar menus) and ShowWindow. The window is
        // fully transparent and has no taskbar button; it shows for well under a second.
        static void FramelessRestoreTests()
        {
            Exception err = null;
            var t = new System.Threading.Thread(() => { try { FramelessOpensCentred(); FramelessRestoreCycles(); } catch (Exception ex) { err = ex; } });
            t.SetApartmentState(System.Threading.ApartmentState.STA);
            t.Start();
            t.Join();
            Check(err == null, "window: restore cycles ran" + (err == null ? "" : " (" + err.Message + ")"));
        }

        [System.Runtime.InteropServices.DllImport("user32.dll")]
        static extern IntPtr SendMessageW(IntPtr hWnd, int msg, IntPtr wParam, IntPtr lParam);
        [System.Runtime.InteropServices.DllImport("user32.dll")]
        static extern bool ShowWindow(IntPtr hWnd, int cmd);

        // Opens centred on its screen, built the way MainForm builds it (handle first, then size).
        static void FramelessOpensCentred()
        {
            using (var f = new FramelessForm())
            {
                f.Opacity = 0;
                f.ShowInTaskbar = false;
                f.StartPosition = System.Windows.Forms.FormStartPosition.CenterScreen;
                using (f.CreateGraphics()) { }
                f.ClientSize = new System.Drawing.Size(1280, 720);
                f.Show();
                System.Windows.Forms.Application.DoEvents();
                var wa = System.Windows.Forms.Screen.FromControl(f).WorkingArea;
                int cx = wa.X + (wa.Width - f.Width) / 2, cy = wa.Y + (wa.Height - f.Height) / 2;
                Check(Math.Abs(f.Left - cx) <= 1 && Math.Abs(f.Top - cy) <= 1, "window: opens centred on its screen (" + f.Bounds + " in " + wa + ")");
                f.Close();
            }
        }

        static void FramelessRestoreCycles()
        {
            const int WM_SYSCOMMAND = 0x0112, SC_MAXIMIZE = 0xF030, SC_RESTORE = 0xF120, SW_MAXIMIZE = 3, SW_RESTORE = 9;
            var want = new System.Drawing.Size(1280, 720);
            using (var f = new FramelessForm())
            {
                f.Opacity = 0;
                f.ShowInTaskbar = false;
                f.StartPosition = System.Windows.Forms.FormStartPosition.Manual;
                f.Location = new System.Drawing.Point(40, 40);
                f.ClientSize = want;
                f.MinimumSize = new System.Drawing.Size(640, 400);
                f.Show();
                System.Windows.Forms.Application.DoEvents();
                Check(f.ClientSize == want, "window: client is the size asked for (" + f.ClientSize + ")");
                var start = f.Bounds;
                var routes = new Dictionary<string, Action<bool>>
                {
                    { "WindowState", max => f.WindowState = max ? System.Windows.Forms.FormWindowState.Maximized : System.Windows.Forms.FormWindowState.Normal },
                    { "system command", max => SendMessageW(f.Handle, WM_SYSCOMMAND, (IntPtr)(max ? SC_MAXIMIZE : SC_RESTORE), IntPtr.Zero) },
                    { "ShowWindow", max => ShowWindow(f.Handle, max ? SW_MAXIMIZE : SW_RESTORE) },
                };
                foreach (var route in routes)
                {
                    bool maxed = true;
                    for (int i = 0; i < 7; i++)
                    {
                        route.Value(true);
                        System.Windows.Forms.Application.DoEvents();
                        maxed &= f.WindowState == System.Windows.Forms.FormWindowState.Maximized;
                        route.Value(false);
                        System.Windows.Forms.Application.DoEvents();
                    }
                    Check(maxed && f.WindowState == System.Windows.Forms.FormWindowState.Normal, "window: " + route.Key + " maximizes and restores");
                    Check(f.Bounds == start && f.ClientSize == want, "window: seven " + route.Key + " cycles keep the size (" + start + " -> " + f.Bounds + ")");
                }
                Action<System.Windows.Forms.FormWindowState> to = st => { f.WindowState = st; System.Windows.Forms.Application.DoEvents(); };
                for (int i = 0; i < 7; i++) { to(System.Windows.Forms.FormWindowState.Minimized); to(System.Windows.Forms.FormWindowState.Normal); }
                Check(f.Bounds == start, "window: seven minimize and restore cycles keep the size (" + f.Bounds + ")");
                for (int i = 0; i < 7; i++)
                {
                    to(System.Windows.Forms.FormWindowState.Maximized);
                    to(System.Windows.Forms.FormWindowState.Minimized);
                    to(System.Windows.Forms.FormWindowState.Maximized);
                    to(System.Windows.Forms.FormWindowState.Normal);
                }
                Check(f.Bounds == start, "window: seven maximize, minimize, maximize, restore cycles keep the size (" + f.Bounds + ")");
                f.Bounds = new System.Drawing.Rectangle(60, 70, 900, 600);
                System.Windows.Forms.Application.DoEvents();
                var moved = f.Bounds;
                to(System.Windows.Forms.FormWindowState.Maximized);
                to(System.Windows.Forms.FormWindowState.Normal);
                Check(moved == new System.Drawing.Rectangle(60, 70, 900, 600) && f.Bounds == moved, "window: a resized window restores to its own size (" + f.Bounds + ")");
                f.Close();
            }
        }

        // A fused file: arbitrary bytes, then a zip whose offsets ignore those bytes.
        // The folder dialog must open only after the WebView2 message handler returns.
        static void LocateFlowTests()
        {
            var queue = new Queue<Action>();
            var log = new List<string>();
            LocateFlow.Start(a => queue.Enqueue(a), () => { log.Add("pick"); return @"X:\Game"; }, () => log.Add("cancel"), f => log.Add("locate " + f));
            log.Add("handler returned");
            while (queue.Count > 0) queue.Dequeue()();
            Check(string.Join("|", log) == @"handler returned|pick|locate X:\Game", "locate: dialog opens after the handler returns");
            log.Clear();
            LocateFlow.Start(a => queue.Enqueue(a), () => null, () => log.Add("cancel"), f => log.Add("locate"));
            Check(log.Count == 0, "locate: nothing runs inside the handler");
            while (queue.Count > 0) queue.Dequeue()();
            Check(string.Join("|", log) == "cancel", "locate: cancel replies once");
        }

        static void ZipTests(string tmp)
        {
            var ms = new MemoryStream();
            using (var z = new ZipArchive(ms, ZipArchiveMode.Create, true))
            {
                using (var w = new StreamWriter(z.CreateEntry("main.lua").Open())) w.Write("print('hi')");
                using (var w = new StreamWriter(z.CreateEntry("_assets/kr1-desktop/x.txt", CompressionLevel.NoCompression).Open())) w.Write("stored");
                using (var w = new StreamWriter(z.CreateEntry("mod/a.lua").Open())) w.Write(new string('a', 5000));
            }
            string path = Path.Combine(tmp, "fake.exe");
            var prefix = new byte[12345];
            new Random(1).NextBytes(prefix);
            File.WriteAllBytes(path, prefix.Concat(ms.ToArray()).ToArray());
            using (var z = new FusedZip(path))
            {
                Check(z.Entries.Count == 3, "fused zip: 3 entries");
                Check(Encoding.UTF8.GetString(z.Read("main.lua")) == "print('hi')", "fused zip: deflated entry");
                Check(Encoding.UTF8.GetString(z.Read("_assets/kr1-desktop/x.txt")) == "stored", "fused zip: stored entry");
                Check(z.Read("mod/a.lua").Length == 5000, "fused zip: larger entry");
                Check(z.HasPrefix("mod/") && !z.HasPrefix("nope/"), "fused zip: prefix check");
            }
            File.WriteAllBytes(path, prefix);
            Throws<InvalidDataException>(() => new FusedZip(path).Dispose(), "no zip: refused");
        }

        // Round-trips temp COPIES of this PC's settings files; the originals are only read.
        static void RealCopyTests(string tmp)
        {
            int n = 0;
            foreach (var spec in GameSpec.All)
            {
                string real = spec.SettingsPath;
                if (!File.Exists(real)) { Console.WriteLine(spec.Key + ": no settings.lua on this PC"); continue; }
                byte[] orig = File.ReadAllBytes(real);
                string copy = Path.Combine(tmp, spec.Key + "-settings.lua");
                File.WriteAllBytes(copy, orig);

                var f = GameSettings.ReadFile(copy);
                bool vs = (bool)GameSettings.ReadValues(f)["vsync"];
                var e = f.Find("vsync");
                var changed = GameSettings.Apply(f, new Dictionary<string, object> { { "vsync", !vs } });
                GameSettings.WriteAtomically(copy, f.ToBytes());
                byte[] after = File.ReadAllBytes(copy);
                string a = Latin1.GetString(orig), b = Latin1.GetString(after);
                bool ok;
                if (e != null)
                    ok = b == a.Substring(0, e.ValueStart) + (!vs ? "true" : "false") + a.Substring(e.ValueEnd);
                else
                    ok = b.Replace("\t[\"vsync\"] = " + (!vs ? "true" : "false") + ";\n", "") == a;
                Check(changed.Count == 1 && ok, spec.Key + ": temp copy differs from the original only in vsync");
                Check(File.ReadAllBytes(real).SequenceEqual(orig), spec.Key + ": the real settings file is untouched");
                Console.WriteLine(spec.Key + ": settings copy round-trip " + (ok ? "ok" : "FAILED") + " (" + orig.Length + " bytes, " + f.Entries.Count + " keys)");
                n++;
            }
            if (n == 0) Console.WriteLine("no settings.lua on this PC to copy");
        }

        static void DetectTests(string tmp, bool art)
        {
            var games = Detect.FindAll(null, BuildInfo.ExpectedMainLuaSha256);
            foreach (var spec in GameSpec.All)
            {
                FoundGame g;
                if (!games.TryGetValue(spec.Key, out g)) { Console.WriteLine(spec.Key + ": not found"); continue; }
                Console.WriteLine(spec.Key + ": " + (g.Usable ? "found" : "REJECTED (" + g.Problem + ")") +
                    ", Steam state " + g.StateFlags + ", co-op " + (g.CoopState ?? "n/a") + ", in " + g.Folder);
                if (!art || !g.Usable) continue;
                var t0 = DateTime.UtcNow;
                var ga = Art.Load(g, Path.Combine(tmp, "art"));
                var t1 = DateTime.UtcNow;
                var cached = Art.Load(g, Path.Combine(tmp, "art"));
                Console.WriteLine("  art: " + ga.frames.Count + " frames, missing [" + string.Join(",", ga.missing) + "], " +
                    (int)(t1 - t0).TotalMilliseconds + " ms first read, cache hit " + (cached.key == ga.key));
                Check(ga.frames.ContainsKey("map_bg") && ga.frames.ContainsKey("panel"), spec.Key + ": background and panel art read");
                    Check(ga.font == Art.FontFile, spec.Key + ": title font read from the game");
                if (spec.Key == "kr1") AtlasBoundsTests(Path.Combine(g.Folder, "lua51.dll"));
            }
        }
    }
}
