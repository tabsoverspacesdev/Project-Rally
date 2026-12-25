// Tests for the built-in co-op installer (src/StubInstall.cs, TASK-197) on fake fused
// exes in the temp folder, plus FakeEngine for the ModInstaller tests and the
// --stub-cli entry that tests/cross_check.py drives. No real game file is read or
// written: the fake main.lua "bytecode" is a made-up string whose hash the tests pass
// in as the known build.
using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Text;
using System.Web.Script.Serialization;

namespace CoopLauncher
{
    // Stands in for the installer in the ModInstaller tests. Behaviour is set by files in
    // the fake game folder, as FakeInjector's was:
    //   fake_mod_version   the mod version this "installer" carries (default 2)
    //   fake_fail_<act>    <act> fails (act: install, remove); for status, state "error"
    //   fake_lie_<act>     <act> returns without changing the file
    //   fake_test_build    TestBuild says "dev"
    internal sealed class FakeEngine : IModEngine
    {
        public readonly List<string> Calls = new List<string>();
        public string Unavailable { get { return null; } }

        static bool Flag(string exe, string name) { return File.Exists(Path.Combine(Path.GetDirectoryName(exe), name)); }

        static string Carried(string exe)
        {
            string f = Path.Combine(Path.GetDirectoryName(exe), "fake_mod_version");
            return File.Exists(f) ? File.ReadAllText(f).Trim() : "2";
        }

        public Dictionary<string, object> Status(string exe)
        {
            Calls.Add("status|" + exe);
            if (Flag(exe, "fake_fail_status"))
                return new Dictionary<string, object> { { "state", "error" }, { "compatible", false }, { "detail", "fake status failure" } };
            bool updated;
            string have = FakeGame.Read(exe, out updated);
            string state = have == null ? "not_installed" : have == Carried(exe) ? "installed" : "out_of_date";
            return new Dictionary<string, object> { { "state", state }, { "game", "kr1" }, { "compatible", !updated }, { "vanilla_copy", "matches" },
                { "detail", updated ? "main.lua is from another game build" : null } };
        }

        // fake_test_build: the exe holds a whole dev build (TASK-434).
        public string TestBuild(string exe)
        {
            Calls.Add("testbuild|" + exe);
            return Flag(exe, "fake_test_build") ? "dev" : null;
        }

        public string Install(string exe)
        {
            Calls.Add("install|" + exe);
            if (Flag(exe, "fake_fail_install")) throw new InvalidOperationException("fake install failure");
            if (Flag(exe, "fake_lie_install")) return "SUCCESS (not really)";
            bool updated;
            FakeGame.Read(exe, out updated);
            if (updated) throw new InvalidOperationException("main.lua does not match; the game was updated");
            FakeGame.Write(exe, Carried(exe), false);
            return "Installed.";
        }

        public string Remove(string exe)
        {
            Calls.Add("remove|" + exe);
            if (Flag(exe, "fake_fail_remove")) throw new InvalidOperationException("fake remove failure");
            if (Flag(exe, "fake_lie_remove")) return "Restored (not really).";
            bool updated;
            if (FakeGame.Read(exe, out updated) == null) throw new InvalidOperationException("the mod is not installed");
            FakeGame.Write(exe, null, updated);
            return "Restored the original game file.";
        }
    }

    internal static partial class Tests
    {
        static readonly byte[] MainBc = Latin1.GetBytes("\u001bLJ\u0002 fake original main.lua bytecode");
        static readonly byte[] SteamBc = Latin1.GetBytes("\u001bLJ\u0002 fake steam module");

        static byte[] VersionLua(string konst) { return Latin1.GetBytes("\u001bLJ\u0002 version 6.4.46 \u000c" + konst); }

        static List<KeyValuePair<string, byte[]>> GameEntries(string game)
        {
            return new List<KeyValuePair<string, byte[]>>
            {
                E("main.lua", MainBc),
                E("main_globals.lua", Latin1.GetBytes("\u001bLJ\u0002 KR_GAME \u0008" + game + " \u000cdesktop")),
                E("version.lua", VersionLua("RELEASE")),
                E("all-desktop/platform_services_steam.lua", SteamBc),
                E(game + "/data/level01.lua", Latin1.GetBytes("level data 6.4.46")),
                E("_assets/" + game + "-desktop/x.txt", Latin1.GetBytes("asset")),
            };
        }

        static KeyValuePair<string, byte[]> E(string n, byte[] b) { return new KeyValuePair<string, byte[]>(n, b); }

        static byte[] FakeExeBytes(IList<KeyValuePair<string, byte[]>> entries)
        {
            var zipBytes = new MemoryStream();
            using (var z = new ZipArchive(zipBytes, ZipArchiveMode.Create, true))
                foreach (var kv in entries)
                    using (var s = z.CreateEntry(kv.Key).Open()) s.Write(kv.Value, 0, kv.Value.Length);
            var all = new MemoryStream();
            byte[] stub = Latin1.GetBytes(string.Concat(Enumerable.Repeat("MZ fake love stub ", 64)));
            all.Write(stub, 0, stub.Length);
            zipBytes.WriteTo(all);
            return all.ToArray();
        }

        static byte[] WriteFakeExe(string path, IList<KeyValuePair<string, byte[]>> entries)
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path));
            byte[] b = FakeExeBytes(entries);
            File.WriteAllBytes(path, b);
            return b;
        }

        static List<KeyValuePair<string, byte[]>> ReadEntries(string path)
        {
            var list = new List<KeyValuePair<string, byte[]>>();
            using (var z = new FusedZip(path))
                foreach (var e in z.Entries) list.Add(E(e.Name, z.Read(e)));
            return list;
        }

        static bool SameEntries(List<KeyValuePair<string, byte[]>> a, List<KeyValuePair<string, byte[]>> b)
        {
            if (a.Count != b.Count) return false;
            for (int i = 0; i < a.Count; i++)
                if (a[i].Key != b[i].Key || !a[i].Value.SequenceEqual(b[i].Value)) return false;
            return true;
        }

        static byte[] Entry(List<KeyValuePair<string, byte[]>> list, string name)
        {
            foreach (var kv in list) if (kv.Key == name) return kv.Value;
            return null;
        }

        // Writes the payload files under root and returns their pins.
        static string[] WritePayload(string root, Dictionary<string, string> files)
        {
            var pins = new List<string>();
            foreach (var kv in files)
            {
                string p = Path.Combine(root, kv.Key.Replace('/', '\\'));
                Directory.CreateDirectory(Path.GetDirectoryName(p));
                File.WriteAllText(p, kv.Value, new UTF8Encoding(false));
                pins.Add(kv.Key);
                pins.Add(Sha(File.ReadAllBytes(p)));
            }
            return pins.ToArray();
        }

        static void StubThrows(Action a, string part, string what)
        {
            ThrowsMsg(a, part, "stub: " + what);
        }

        static bool NoTemps(string dir) { return Directory.GetFiles(dir, "*.mpwrite.tmp").Length == 0; }

        [System.Runtime.InteropServices.DllImport("kernel32", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)]
        static extern bool CreateHardLinkW(string link, string target, IntPtr attrs);

        static void StubInstallTests(string tmp)
        {
            VersionLuaTests();
            string root = Path.Combine(tmp, "stub install");
            string pay = Path.Combine(root, "launcher");
            var files = new Dictionary<string, string>
            {
                { "stub/main.lua", "-- boot stub\nlocal x = 1\n" }, { "stub/overlay.lua", "-- overlay\n" },
                { "mod/init.lua", "return {}\n" }, { "mod/net/a.lua", "-- a\n" }, { "mod/net-b.lua", "-- b\n" },
                { "mod/Big.lua", "-- B\n" },
            };
            string[] pins = WritePayload(pay, files);
            string[] known = { Sha(MainBc) };
            var si = new StubInstaller(pay, pins, known);
            Check(si.Unavailable == null, "stub: installer available with its payload");
            Check(new StubInstaller(pay, pins, null).Unavailable != null, "stub: no known build, no installer");
            Check(new StubInstaller(pay, null, known).Unavailable != null, "stub: no pins, no installer");
            Check(new StubInstaller(pay, new[] { "../x.lua", pins[1] }, known).Unavailable != null, "stub: a pin outside the payload is refused");
            Check(new StubInstaller("relative", pins, known).Unavailable != null, "stub: relative payload folder refused");
            Check(StubInstaller.PathOrder("mod/net/x.lua", "mod/net-a.lua") < 0 && StubInstaller.PathOrder("mod/B.lua", "mod/a.lua") > 0 &&
                StubInstaller.PathOrder("mod/Net/b.lua", "mod/net/x.lua") < 0, "stub: mod files in the injector's order (parts, lower case)");

            string dir = Path.Combine(root, "game");
            string exe = Path.Combine(dir, "Kingdom Rush.exe");
            string van = Path.Combine(dir, "Kingdom Rush.vanilla.exe");
            byte[] clean = WriteFakeExe(exe, GameEntries("kr1"));
            var cleanEntries = ReadEntries(exe);

            var st = si.Status(exe);
            Check((string)st["state"] == "not_installed" && (bool)st["compatible"] && (string)st["game"] == "kr1" && (string)st["vanilla_copy"] == "missing",
                "stub: clean exe is not installed and compatible");

            si.Install(exe);
            var inst = ReadEntries(exe);
            var names = inst.Select(kv => kv.Key).ToList();
            var want = new List<string> { "main.lua", "main_globals.lua", "version.lua", "all-desktop/platform_services_steam.lua", "kr1/data/level01.lua", "_assets/kr1-desktop/x.txt",
                StubInstaller.GameMainEntry, StubInstaller.OverlayEntry, "mod/Big.lua", "mod/init.lua", "mod/net/a.lua", "mod/net-b.lua", StubInstaller.ModVersionEntry };
            Check(names.SequenceEqual(want), "stub: install writes the injector's entries in its order");
            if (!names.SequenceEqual(want)) Console.WriteLine("  entries: " + string.Join(", ", names));
            Check(Entry(inst, "main.lua").SequenceEqual(Encoding.UTF8.GetBytes(files["stub/main.lua"])), "stub: main.lua is the boot stub");
            Check(Entry(inst, StubInstaller.GameMainEntry).SequenceEqual(MainBc), "stub: the game's main.lua moved byte for byte");
            Check(Entry(inst, StubInstaller.OverlayEntry).SequenceEqual(Encoding.UTF8.GetBytes(files["stub/overlay.lua"])), "stub: overlay packed");
            Check(cleanEntries.Where(kv => kv.Key != "main.lua").All(kv => Entry(inst, kv.Key).SequenceEqual(kv.Value)), "stub: every other entry kept");
            Check(File.Exists(van) && File.ReadAllBytes(van).SequenceEqual(clean), "stub: the vanilla copy is the clean exe");
            Check(NoTemps(dir), "stub: no temp file left after install");
            var payloadPins = files.Select(kv => new KeyValuePair<string, byte[]>(kv.Key, Encoding.UTF8.GetBytes(kv.Value)));
            byte[] wantVersion = StubInstaller.VersionLuaBytes(BuildInfo.Version, StubInstaller.BuildId(payloadPins), StubInstaller.GameId(MainBc));
            Check(Entry(inst, StubInstaller.ModVersionEntry).SequenceEqual(wantVersion), "stub: mod/version.lua has this build's v, b over the packed files, g of the game's main.lua (TASK-258)");
            st = si.Status(exe);
            Check((string)st["state"] == "installed" && (string)st["vanilla_copy"] == "matches" && st["detail"] == null, "stub: installed and current, copy matches");
            st = new StubInstaller(pay, pins, known, "9.9.9").Status(exe);
            Check((string)st["state"] == "out_of_date" && (string)st["detail"] == StubInstaller.ModVersionEntry + " differs", "stub: another version's mod/version.lua is out of date");
            Check(new StubInstaller(pay, pins, known, "1 2").Unavailable != null, "stub: a badly shaped version, no installer");
            var spec = GameSpec.ByKey("kr1");
            Check(Detect.FromFolder(spec, dir, Sha(MainBc).ToLowerInvariant()).CoopState == "ok", "stub: detection sees co-op");

            // Update: a changed mod file.
            files["mod/net/a.lua"] = "-- a, version 2\n";
            var si2 = new StubInstaller(pay, WritePayload(pay, files), known);
            st = si2.Status(exe);
            Check((string)st["state"] == "out_of_date" && (string)st["detail"] == "mod/net/a.lua differs", "stub: a changed mod file is out of date");
            StubThrows(() => si.Status(exe), "changed after this launcher was built", "a payload file that differs from its pin is refused");
            si2.Install(exe);
            Check(Encoding.UTF8.GetString(Entry(ReadEntries(exe), "mod/net/a.lua")) == "-- a, version 2\n" && (string)si2.Status(exe)["state"] == "installed", "stub: update packs the new file");
            Check(Entry(ReadEntries(exe), StubInstaller.GameMainEntry).SequenceEqual(MainBc) && File.ReadAllBytes(van).SequenceEqual(clean), "stub: update keeps the original bytecode and the copy");

            // Remove: the exact copy.
            string msg = si2.Remove(exe);
            Check(File.ReadAllBytes(exe).SequenceEqual(clean) && msg.Contains("exact copy"), "stub: remove restores the exact vanilla bytes");
            Check((string)si2.Status(exe)["state"] == "not_installed" && NoTemps(dir), "stub: not installed after remove, no temp left");
            Check(si2.Remove(exe).StartsWith("Not installed"), "stub: remove on a clean exe changes nothing");

            // Remove without a copy: rebuilt to the same entries.
            si2.Install(exe);
            File.Delete(van);
            msg = si2.Remove(exe);
            Check(msg.Contains("rebuilt") && msg.Contains("no vanilla copy") && SameEntries(ReadEntries(exe), cleanEntries), "stub: remove without a copy rebuilds the clean entries");

            // The multi-instance patch is undone, and the copy still counts as exact.
            File.WriteAllBytes(exe, clean);
            si2.Install(exe);
            var patched = ReadEntries(exe).Select(kv => kv.Key == "version.lua" ? E(kv.Key, VersionLua("DEBUGGG")) : kv).ToList();
            WriteFakeExe(exe, patched);
            Check((string)si2.Status(exe)["vanilla_copy"] == "matches", "stub: multi-instance patched exe still matches its copy");
            si2.Remove(exe);
            Check(File.ReadAllBytes(exe).SequenceEqual(clean), "stub: remove of a patched exe restores the exact copy");
            si2.Install(exe);
            File.Delete(van);
            WriteFakeExe(exe, ReadEntries(exe).Select(kv => kv.Key == "version.lua" ? E(kv.Key, VersionLua("DEBUGGG")) : kv).ToList());
            si2.Remove(exe);
            Check(Entry(ReadEntries(exe), "version.lua").SequenceEqual(VersionLua("RELEASE")), "stub: rebuild undoes the multi-instance patch");

            // A copy with bytes after the end record is not trusted; the rebuild is used.
            File.WriteAllBytes(exe, clean);
            File.WriteAllBytes(van, clean.Concat(Latin1.GetBytes("hidden")).ToArray());
            si2.Install(exe);
            msg = si2.Remove(exe);
            Check(msg.Contains("rebuilt") && SameEntries(ReadEntries(exe), cleanEntries), "stub: a copy with trailing bytes is not restored");
            File.Delete(van);

            // Refusals leave the exe as it was.
            Action<string, List<KeyValuePair<string, byte[]>>, string> refused = (what, entries, part) =>
            {
                string d = Path.Combine(root, "refuse " + what);
                string x = Path.Combine(d, "Kingdom Rush.exe");
                byte[] b = WriteFakeExe(x, entries);
                StubThrows(() => si2.Install(x), part, what + " refused");
                Check(File.ReadAllBytes(x).SequenceEqual(b) && !File.Exists(StubInstaller.VanillaPath(x)) && NoTemps(d), "stub: " + what + " left the exe alone");
            };
            var g2 = GameEntries("kr1");
            g2[0] = E("main.lua", Latin1.GetBytes("\u001bLJ\u0002 another build"));
            refused("unknown main.lua", g2, "Game updated");
            var unknownDir = Path.Combine(root, "refuse unknown main.lua", "Kingdom Rush.exe");
            st = si2.Status(unknownDir);
            Check((string)st["state"] == "not_installed" && !(bool)st["compatible"], "stub: unknown build is not compatible (game updated)");
            g2 = GameEntries("kr1");
            g2[3] = E(g2[3].Key, Latin1.GetBytes("-- text steam module"));
            refused("text Steam module", g2, "not the game's own compiled copy");
            g2 = GameEntries("kr1");
            g2[1] = E("main_globals.lua", Latin1.GetBytes("no game here"));
            refused("unknown game", g2, "which game");
            g2 = GameEntries("kr1");
            g2.Add(E("main.lua", MainBc));
            refused("repeated main.lua", g2, "repeats an entry");
            g2 = GameEntries("kr1");
            g2[0] = E("main.lua", Latin1.GetBytes("-- _kr_mp text main"));
            g2.Add(E("mod/init.lua", Latin1.GetBytes("old")));
            refused("text main.lua without a copy", g2, "main.lua is text");
            StubThrows(() => si2.Remove(Path.Combine(root, "refuse text main.lua without a copy", "Kingdom Rush.exe")), "original main.lua", "remove of a text install with no original");

            // Old text-patch install with a copy: install takes the copy's main.lua.
            string td = Path.Combine(root, "text patch");
            string tx = Path.Combine(td, "Kingdom Rush.exe");
            WriteFakeExe(StubInstaller.VanillaPath(tx), GameEntries("kr1"));
            WriteFakeExe(tx, g2);
            st = si2.Status(tx);
            Check((string)st["state"] == "out_of_date" && (string)st["detail"] == "installed by the old text-patch mode" && (bool)st["compatible"], "stub: text-patch install is out of date and can move to the stub");
            si2.Install(tx);
            Check(Entry(ReadEntries(tx), StubInstaller.GameMainEntry).SequenceEqual(MainBc) && (string)si2.Status(tx)["state"] == "installed", "stub: text-patch install moves to the stub");

            // Names are read as zipfile reads them: '\' is '/', and a NUL ends the name.
            string bd = Path.Combine(root, "names");
            string bx = Path.Combine(bd, "Kingdom Rush.exe");
            g2 = GameEntries("kr1");
            g2.Add(E("mod/evil.lua", Latin1.GetBytes("evil")));
            byte[] raw = FakeExeBytes(g2);
            ReplaceBytes(raw, "mod/evil.lua", "mod\\evil.lua");
            Directory.CreateDirectory(bd);
            File.WriteAllBytes(bx, raw);
            using (var z = new FusedZip(bx)) Check(z.Find("mod/evil.lua") != null, "stub: a backslash entry name reads as mod/evil.lua");
            si2.Install(bx);
            Check(!ReadEntries(bx).Any(kv => kv.Key.Contains("evil")), "stub: install drops a backslash mod/ entry");
            g2 = GameEntries("kr1");
            g2.Add(E("main.luaXevil", Latin1.GetBytes("evil")));
            raw = FakeExeBytes(g2);
            ReplaceBytes(raw, "main.luaXevil", "main.lua\u0000evil");
            File.WriteAllBytes(bx, raw);
            StubThrows(() => si2.Install(bx), "repeats an entry", "a NUL-cut name that repeats main.lua is refused");

            // S198-2: an install with no main.lua is never "removed" into an exe that can't boot.
            File.WriteAllBytes(bx, clean);
            si2.Install(bx);
            File.Delete(StubInstaller.VanillaPath(bx));
            byte[] noMain = WriteFakeExe(bx, ReadEntries(bx).Where(kv => kv.Key != "main.lua").ToList());
            StubThrows(() => si2.Remove(bx), "no main.lua", "remove refuses an archive with no main.lua");
            Check(File.ReadAllBytes(bx).SequenceEqual(noMain), "stub: refused remove left the exe alone");

            // Targets: copies, odd names, hard links, a locked exe, stale temps.
            StubThrows(() => si2.Install(van), "vanilla copy or backup", "the vanilla copy is never a target");
            StubThrows(() => si2.Install(exe + "."), "dot or space", "a name ending in a dot is refused");
            File.WriteAllBytes(exe, clean);
            if (File.Exists(van)) File.Delete(van);
            string link = Path.Combine(dir, "other.exe");
            Check(CreateHardLinkW(link, exe, IntPtr.Zero), "stub: test hard link made");
            StubThrows(() => si2.Install(exe), "hard link", "install refuses a hard-linked exe");
            File.Delete(link);
            Check(CreateHardLinkW(van, exe, IntPtr.Zero), "stub: test link to the copy made");
            Check(((string)si2.Status(exe)["detail"] ?? "").Contains("same file as its vanilla copy"), "stub: an exe that is its own copy is refused");
            File.Delete(van);
            string stale = Path.Combine(dir, "Kingdom Rush.abc_e12h.mpwrite.tmp");
            string keepUpper = Path.Combine(dir, "Kingdom Rush.ABCDEFGH.mpwrite.tmp");
            string keepLong = Path.Combine(dir, "Kingdom Rush.abcdefgh.mpwrite.tmp.keep");
            foreach (var f in new[] { stale, keepUpper, keepLong }) File.WriteAllText(f, "x");
            using (new FileStream(exe, FileMode.Open, FileAccess.Read, FileShare.Read))
                StubThrows(() => si2.Install(exe), "Is the game running", "a locked exe is reported");
            Check(File.ReadAllBytes(exe).SequenceEqual(clean), "stub: a locked exe is left as it was");
            Check(!File.Exists(stale) && File.Exists(keepUpper) && File.Exists(keepLong), "stub: stale temps deleted by exact name only");
            File.Delete(keepUpper);
            File.Delete(keepLong);
            Check(NoTemps(dir), "stub: no temp left by the failed swap");
            File.Delete(van);

            StoredSizeTests(root, si2);

            // The payload: the pins are what a release ships, so every pinned file must be there
            // (a partial unzip or a quarantined file never packs a mod that can't boot), and a
            // changed file never installs.
            string netB = Path.Combine(pay, "mod", "net-b.lua");
            File.Delete(netB);
            File.WriteAllBytes(exe, clean);
            StubThrows(() => si2.Install(exe), "mod/net-b.lua is missing", "a missing pinned file is refused");
            Check(File.ReadAllBytes(exe).SequenceEqual(clean) && !File.Exists(van) && NoTemps(dir), "stub: refused install for a missing file left the exe alone");
            File.WriteAllText(netB, files["mod/net-b.lua"], new UTF8Encoding(false));
            si2.Install(exe);
            File.Delete(netB);
            StubThrows(() => si2.Status(exe), "mod/net-b.lua is missing", "status with a missing pinned file is an error, not \"installed\"");
            File.WriteAllText(netB, files["mod/net-b.lua"], new UTF8Encoding(false));
            si2.Remove(exe);
            Check(File.ReadAllBytes(exe).SequenceEqual(clean), "stub: remove after the missing-file checks restores the exact exe");
            File.Delete(van);
            int at = Array.IndexOf(pins, "mod/init.lua");
            var noInit = pins.Where((x, i) => i != at && i != at + 1).ToArray();
            Check(at >= 0 && new StubInstaller(pay, noInit, known).Unavailable != null, "stub: pins without mod/init.lua, no installer");
            File.WriteAllText(Path.Combine(pay, "mod", "init.lua"), "-- edited\n");
            File.WriteAllBytes(exe, clean);
            File.Delete(van);
            StubThrows(() => si2.Install(exe), "changed after this launcher was built", "an edited payload file is refused");
            Check(File.ReadAllBytes(exe).SequenceEqual(clean), "stub: refused payload left the exe alone");
            File.Delete(Path.Combine(pay, "mod", "init.lua"));
            StubThrows(() => si2.Install(exe), "missing", "mod/init.lua must ship");
            File.Delete(Path.Combine(pay, "stub", "main.lua"));
            Check(si2.Unavailable != null && si2.Unavailable.Contains("missing"), "stub: no boot stub, no installer");

            // Frontiers reads as kr2.
            string kd = Path.Combine(root, "frontiers", "Kingdom Rush Frontiers.exe");
            WriteFakeExe(kd, GameEntries("kr2"));
            Check((string)si.Status(kd)["game"] == "kr2", "stub: Frontiers detected as kr2");

            StubModInstallerTests(tmp);
            StubAssetPngTests(tmp);
        }

        // w17b-08: mod/assets/<name>.png (owner-made art) is pinned, packed byte for byte and
        // hashed into b like a .lua; any other PNG path or non-PNG bytes are refused.
        static void StubAssetPngTests(string tmp)
        {
            const string asset = "mod/assets/shop_kro_custom.png";
            string root = Path.Combine(tmp, "stub png");
            string pay = Path.Combine(root, "launcher");
            var files = new Dictionary<string, string> { { "stub/main.lua", "-- stub\nlocal game_main = load_from_exe(\"mod/_game_main.lua\")\n" },
                { "stub/overlay.lua", "-- overlay\n" }, { "mod/init.lua", "return {}\n" } };
            var basePins = WritePayload(pay, files);
            string[] known = { Sha(MainBc) };
            // CR LF, NUL and high bytes after the signature: any text step would change them.
            byte[] png = { 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x0D, 0x0A, 0xFF, 0x0A, 0x0D };
            Func<string, byte[], string[]> withFile = (rel, b) =>
            {
                string p = Path.Combine(pay, rel.Replace('/', '\\'));
                Directory.CreateDirectory(Path.GetDirectoryName(p));
                File.WriteAllBytes(p, b);
                return basePins.Concat(new[] { rel, Sha(b) }).ToArray();
            };
            string[] okPins = withFile(asset, png);
            var si = new StubInstaller(pay, okPins, known);
            Check(si.Unavailable == null, "stub png: a mod/assets PNG pins");

            string dir = Path.Combine(root, "game");
            string exe = Path.Combine(dir, "Kingdom Rush.exe");
            byte[] clean = WriteFakeExe(exe, GameEntries("kr1"));
            si.Install(exe);
            var inst = ReadEntries(exe);
            Check(Entry(inst, asset) != null && Entry(inst, asset).SequenceEqual(png), "stub png: packed byte for byte");
            var tail = inst.Skip(inst.Count - 4).Select(kv => kv.Key).ToList();
            Check(tail.SequenceEqual(new[] { StubInstaller.OverlayEntry, "mod/init.lua", asset, StubInstaller.ModVersionEntry }),
                "stub png: the PNG goes after every .lua, the injector's order");
            Check((string)si.Status(exe)["state"] == "installed", "stub png: status=installed with the PNG");
            var luaOnly = files.Select(kv => E(kv.Key, Encoding.UTF8.GetBytes(kv.Value))).ToList();
            var withPng = luaOnly.Concat(new[] { E(asset, png) }).ToList();
            string bid = StubInstaller.BuildId(withPng);
            Check(bid != StubInstaller.BuildId(luaOnly) && StubInstaller.PinnedBuildId(okPins) == bid, "stub png: the PNG is hashed into BuildId");
            Check(Entry(inst, StubInstaller.ModVersionEntry).SequenceEqual(StubInstaller.VersionLuaBytes(BuildInfo.Version, bid, StubInstaller.GameId(MainBc))),
                "stub png: mod/version.lua's b covers the PNG");
            new StubInstaller(pay, okPins, known, "dev").Install(exe);
            var dev = ReadEntries(exe);
            Check(si.TestBuild(exe) == "dev", "stub png: a dev build with a mod/assets PNG is a test build");
            byte[] notPng = Latin1.GetBytes("GIF89a not a png");
            WriteFakeExe(exe, Reversion(dev.Select(kv => kv.Key == asset ? E(asset, notPng) : kv).ToList(), "dev"));
            Check(si.TestBuild(exe) == null, "stub png: a test build whose PNG has no PNG signature is not one");
            foreach (var name in new[] { "mod/evil.png", "mod/assets/sub/x.png", "mod/assets/X.png" })
            {
                var more = dev.ToList();
                more.Add(E(name, png));
                WriteFakeExe(exe, Reversion(more, "dev"));
                Check(si.TestBuild(exe) == null, "stub png: a test build with " + name + " is not one");
            }
            WriteFakeExe(exe, dev);
            Check(si.TestBuild(exe) == "dev", "stub png: the dev build as packed still passes");
            si.Remove(exe);
            Check(File.ReadAllBytes(exe).SequenceEqual(clean), "stub png: remove restores the exact exe");
            File.Delete(StubInstaller.VanillaPath(exe));

            foreach (var bad in new[] { "mod/evil.png", "mod/assets/../x.png", "mod/assets/./x.png", "mod/assets/sub/x.png", "mod/assets/Shop.png",
                "mod/assets/x.PNG", "mod/assets/.png", "mod/assets/x.png\n", "stub/x.png", "mod\\assets\\x.png" })
                Check(new StubInstaller(pay, basePins.Concat(new[] { bad, Sha(png) }).ToArray(), known).Unavailable != null, "stub png: pin " + bad.Replace("\n", "\\n") + " is refused");

            var badMagic = new StubInstaller(pay, withFile("mod/assets/bad_magic.png", notPng), known);
            Check(badMagic.Unavailable == null, "stub png: a well-named pin is listed before its bytes are read");
            StubThrows(() => badMagic.Install(exe), "is not a PNG image", "a pinned PNG without the PNG signature is refused");
            Check(File.ReadAllBytes(exe).SequenceEqual(clean) && !File.Exists(StubInstaller.VanillaPath(exe)) && NoTemps(dir), "stub png: refused PNG left the exe alone");
            byte[] huge = new byte[4 * 1024 * 1024 + 1];
            Array.Copy(png, huge, png.Length);
            var tooBig = new StubInstaller(pay, withFile("mod/assets/huge.png", huge), known);
            StubThrows(() => tooBig.Install(exe), "too large", "a PNG over MaxPayloadFile is refused");
            Check(File.ReadAllBytes(exe).SequenceEqual(clean) && NoTemps(dir), "stub png: refused big PNG left the exe alone");
        }

        // A fused exe built by hand, so the directory's sizes can lie. Each entry: name,
        // method (0 or 8), the stored bytes, the CRC and the size the directory claims.
        sealed class HandEntry
        {
            public string Name; public int Method; public byte[] Stored; public uint Crc; public long Size;
            public static HandEntry Of(string name, byte[] data)
            {
                var ms = new MemoryStream();
                using (var ds = new DeflateStream(ms, CompressionMode.Compress, true)) ds.Write(data, 0, data.Length);
                return new HandEntry { Name = name, Method = 8, Stored = ms.ToArray(), Crc = Crc32.Compute(data), Size = data.Length };
            }
        }

        static byte[] HandExe(IList<HandEntry> entries)
        {
            var zip = new MemoryStream();
            var cd = new MemoryStream();
            var zw = new BinaryWriter(zip);
            var cw = new BinaryWriter(cd);
            foreach (var e in entries)
            {
                byte[] name = Encoding.ASCII.GetBytes(e.Name);
                uint offset = (uint)zip.Position;
                zw.Write(0x04034b50u); zw.Write((ushort)20); zw.Write((ushort)0); zw.Write((ushort)e.Method);
                zw.Write((ushort)0); zw.Write((ushort)0x21); zw.Write(e.Crc); zw.Write((uint)e.Stored.Length); zw.Write((uint)e.Size);
                zw.Write((ushort)name.Length); zw.Write((ushort)0); zw.Write(name); zw.Write(e.Stored);
                cw.Write(0x02014b50u); cw.Write((ushort)20); cw.Write((ushort)20); cw.Write((ushort)0); cw.Write((ushort)e.Method);
                cw.Write((ushort)0); cw.Write((ushort)0x21); cw.Write(e.Crc); cw.Write((uint)e.Stored.Length); cw.Write((uint)e.Size);
                cw.Write((ushort)name.Length); cw.Write((ushort)0); cw.Write((ushort)0); cw.Write((ushort)0); cw.Write((ushort)0);
                cw.Write(0u); cw.Write(offset); cw.Write(name);
            }
            zw.Flush(); cw.Flush();
            uint cdStart = (uint)zip.Position;
            cd.WriteTo(zip);
            zw.Write(0x06054b50u); zw.Write((ushort)0); zw.Write((ushort)0); zw.Write((ushort)entries.Count); zw.Write((ushort)entries.Count);
            zw.Write((uint)cd.Length); zw.Write(cdStart); zw.Write((ushort)0);
            zw.Flush();
            var all = new MemoryStream();
            byte[] stub = Latin1.GetBytes(string.Concat(Enumerable.Repeat("MZ fake love stub ", 64)));
            all.Write(stub, 0, stub.Length);
            zip.WriteTo(all);
            return all.ToArray();
        }

        // S197-7: a STORED entry whose two sizes differ is refused, and a small entry's stored
        // size is capped before anything is read.
        static void StoredSizeTests(string root, StubInstaller si)
        {
            var honest = GameEntries("kr1").Select(kv => HandEntry.Of(kv.Key, kv.Value)).ToList();
            using (var z = new FusedZip(HandExe(honest)))
                Check(z.Read("main.lua").SequenceEqual(MainBc), "stub: the hand-built test exe reads back");

            byte[] six = Latin1.GetBytes("abcdef");
            var stored = new List<HandEntry> { new HandEntry { Name = "a.txt", Method = 0, Stored = six, Crc = Crc32.Compute(six), Size = 6 } };
            using (var z = new FusedZip(HandExe(stored)))
                Check(Latin1.GetString(z.Read("a.txt")) == "abcdef", "stub: a STORED entry with equal sizes reads");
            foreach (long claimed in new long[] { 3, 9 })
            {
                stored[0].Size = claimed;
                string got = null;
                using (var z = new FusedZip(HandExe(stored)))
                    try { z.Read("a.txt"); } catch (InvalidDataException ex) { got = ex.Message; }
                Check(got != null && got.Contains("stored entry sizes differ"), "stub: a STORED entry claiming " + claimed + " of 6 bytes is refused");
            }

            string d = Path.Combine(root, "stored sizes");
            string x = Path.Combine(d, "Kingdom Rush.exe");
            Directory.CreateDirectory(d);
            // main.lua as STORED with a size that disagrees: install refuses, the exe is untouched.
            var lie = GameEntries("kr1").Select(kv => HandEntry.Of(kv.Key, kv.Value)).ToList();
            lie[0] = new HandEntry { Name = "main.lua", Method = 0, Stored = MainBc, Crc = Crc32.Compute(MainBc), Size = MainBc.Length - 1 };
            byte[] b = HandExe(lie);
            File.WriteAllBytes(x, b);
            StubThrows(() => si.Install(x), "stored entry sizes differ", "install of an exe with a lying STORED main.lua refused");
            Check(File.ReadAllBytes(x).SequenceEqual(b) && !File.Exists(StubInstaller.VanillaPath(x)) && NoTemps(d), "stub: lying STORED main.lua left the exe alone");
            // main.lua deflated with over 1 MB stored after it: small size, but never read.
            var big = GameEntries("kr1").Select(kv => HandEntry.Of(kv.Key, kv.Value)).ToList();
            big[0].Stored = big[0].Stored.Concat(new byte[1024 * 1024 + 1]).ToArray();
            b = HandExe(big);
            using (var z = new FusedZip(b))
                Check(z.Read("main.lua").SequenceEqual(MainBc), "stub: the padded main.lua is otherwise readable");
            File.WriteAllBytes(x, b);
            StubThrows(() => si.Install(x), "byte limit", "install refuses a main.lua stored over the small-entry limit");
            Check(File.ReadAllBytes(x).SequenceEqual(b) && !File.Exists(StubInstaller.VanillaPath(x)) && NoTemps(d), "stub: oversized stored main.lua left the exe alone");
        }

        static void ReplaceBytes(byte[] data, string from, string to)
        {
            byte[] f = Latin1.GetBytes(from), t = Latin1.GetBytes(to);
            int n = 0;
            for (int i = 0; i + f.Length <= data.Length; i++)
            {
                bool hit = true;
                for (int k = 0; k < f.Length && hit; k++) hit = data[i + k] == f[k];
                if (hit) { Buffer.BlockCopy(t, 0, data, i, t.Length); n++; }
            }
            Check(n == 2, "stub: test name patched in the local and central headers");
        }

        // The whole page path (ModInstaller over the built-in installer) on a fake KR1.
        static void StubModInstallerTests(string tmp)
        {
            string pay = Path.Combine(tmp, "stub page", "launcher");
            string[] pins = WritePayload(pay, new Dictionary<string, string> { { "stub/main.lua", "-- stub\n" }, { "stub/overlay.lua", "-- overlay\n" }, { "mod/init.lua", "return {}\n" } });
            var m = new ModInstaller(new StubInstaller(pay, pins, new[] { Sha(MainBc) }), true, null);
            var spec = GameSpec.ByKey("kr1");
            string dir = Path.Combine(tmp, "stub page", "game");
            byte[] clean = WriteFakeExe(Path.Combine(dir, spec.ExeName), GameEntries("kr1"));
            string sha = Sha(MainBc).ToLowerInvariant();
            Func<FoundGame> find = () => Detect.FromFolder(spec, dir, sha);
            Check(find().CoopState == "none" && (string)m.Status(find())["state"] == "not_installed", "page: fake KR1 without co-op");
            var r = m.Act(find(), "install");
            Check((string)r["state"] == "installed" && find().CoopState == "ok", "page: install through the built-in installer");
            r = m.Act(find(), "remove");
            Check((string)r["state"] == "not_installed" && ((string)r["message"]).Contains("exact copy") && File.ReadAllBytes(Path.Combine(dir, spec.ExeName)).SequenceEqual(clean),
                "page: remove restores the exact exe");
#if TESTRUN
            // TASK-402a: --test-install runs the button's path and leaves the same exe bytes.
            r = m.Act(find(), "install");
            byte[] byButton = File.ReadAllBytes(Path.Combine(dir, spec.ExeName));
            string dir2 = Path.Combine(tmp, "stub page", "game2");
            WriteFakeExe(Path.Combine(dir2, spec.ExeName), GameEntries("kr1"));
            int code;
            string line = TestRun.Install(m, Detect.FromFolder(spec, dir2, sha), out code);
            byte[] byTest = File.ReadAllBytes(Path.Combine(dir2, spec.ExeName));
            Check(code == TestRun.Ok && line.StartsWith("ok install v", StringComparison.Ordinal) && line.Contains("sha256=" + Sha(byTest).ToLowerInvariant()) && byTest.SequenceEqual(byButton),
                "test-install: same exe bytes as the button");
            line = TestRun.Install(m, Detect.FromFolder(spec, dir2, sha), out code);
            Check(code == TestRun.Ok && line.StartsWith("ok current v", StringComparison.Ordinal) && File.ReadAllBytes(Path.Combine(dir2, spec.ExeName)).SequenceEqual(byTest),
                "test-install: a current install is left alone");
            File.WriteAllBytes(Path.Combine(dir2, spec.ExeName), byTest.Take(100).ToArray());
            Throws<InvalidOperationException>(() => TestRun.Install(m, Detect.FromFolder(spec, dir2, sha), out code), "test-install: a broken exe fails");
            // TASK-423: --test-remove runs Remove's path: the same exact copy back as the button's remove.
            string dir3 = Path.Combine(tmp, "stub page", "game3");
            byte[] clean3 = WriteFakeExe(Path.Combine(dir3, spec.ExeName), GameEntries("kr1"));
            TestRun.Install(m, Detect.FromFolder(spec, dir3, sha), out code);
            Check(code == TestRun.Ok && !File.ReadAllBytes(Path.Combine(dir3, spec.ExeName)).SequenceEqual(clean3), "test-remove: co-op installed first");
            line = TestRun.Remove(m, Detect.FromFolder(spec, dir3, sha), out code);
            Check(code == TestRun.Ok && line.StartsWith("ok remove sha256=" + Sha(clean3).ToLowerInvariant() + " ", StringComparison.Ordinal) &&
                File.ReadAllBytes(Path.Combine(dir3, spec.ExeName)).SequenceEqual(clean3), "test-remove: the exact exe is back (" + line + ")");
            line = TestRun.Remove(m, Detect.FromFolder(spec, dir3, sha), out code);
            Check(code == TestRun.Ok && line.StartsWith("ok none sha256=", StringComparison.Ordinal) && File.ReadAllBytes(Path.Combine(dir3, spec.ExeName)).SequenceEqual(clean3),
                "test-remove: without co-op it does nothing");
#endif
            TestBuildTests(tmp);
        }

        // TASK-434: a whole dev or newer build the launcher didn't pack is a test build; a
        // damaged, edited or older one is not. Each refusal case below is a build whose
        // mod/version.lua is rewritten to match it (Reversion), so only the rule named fails.
        static void TestBuildTests(string tmp)
        {
            string root = Path.Combine(tmp, "test build");
            string devStub = "-- stub\nlocal game_main = load_from_exe(\"mod/_game_main.lua\")\n";
            var devFiles = new Dictionary<string, string>
            {
                { "stub/main.lua", devStub }, { "stub/overlay.lua", "-- overlay\n" },
                { "mod/init.lua", "return {}\n" }, { "mod/net/a.lua", "-- a, dev\n" }, { "mod/net/new.lua", "-- only in dev\n" },
            };
            var relFiles = new Dictionary<string, string>
            {
                { "stub/main.lua", devStub }, { "stub/overlay.lua", "-- overlay\n" },
                { "mod/init.lua", "return {}\n" }, { "mod/net/a.lua", "-- a, release\n" },
            };
            string[] known = { Sha(MainBc) };
            string devPay = Path.Combine(root, "dev"), relPay = Path.Combine(root, "rel");
            string[] devPins = WritePayload(devPay, devFiles), relPins = WritePayload(relPay, relFiles);
            var rel = new StubInstaller(relPay, relPins, known, "0.0.2");   // the player's launcher
            string dir = Path.Combine(root, "game");
            string exe = Path.Combine(dir, "Kingdom Rush.exe");
            WriteFakeExe(exe, GameEntries("kr1"));

            Func<string, string> devAs = v =>
            {
                WriteFakeExe(exe, GameEntries("kr1"));
                new StubInstaller(devPay, devPins, known, v).Install(exe);
                return rel.TestBuild(exe);
            };
            Check(devAs("dev") == "dev" && (string)rel.Status(exe)["state"] == "out_of_date", "test build: the injector's dev build is one, and still out of date");
            var devEntries = ReadEntries(exe);
            Check(devAs("0.0.3") == "0.0.3", "test build: a newer release is one");
            Check(devAs("0.0.2") == null, "test build: another build of this launcher's own version is not");
            Check(devAs("0.0.1") == null && devAs("0.0.10") == "0.0.10", "test build: an older release is not (numbers compare as numbers)");
            Check(devAs("1.0") == null && devAs("Dev") == null, "test build: a v that is neither dev nor X.Y.Z is not");

            // The released player: the launcher's own install is current, never a test build.
            WriteFakeExe(exe, GameEntries("kr1"));
            rel.Install(exe);
            Check((string)rel.Status(exe)["state"] == "installed" && rel.TestBuild(exe) == null, "test build: the launcher's own install is not one");
            var spec = GameSpec.ByKey("kr1");
            var g = Detect.FromFolder(spec, dir, Sha(MainBc).ToLowerInvariant());
            var mi = new ModInstaller(rel, true, null);
            Check(!(bool)mi.Status(g)["testBuild"], "test build: ModInstaller reports none over a current install");
            WriteFakeExe(exe, devEntries);
            var st = mi.Status(FoundAgain(spec, dir));
            Check((string)st["state"] == "out_of_date" && (bool)st["testBuild"], "test build: ModInstaller reports the dev build, still out_of_date");

            Func<List<KeyValuePair<string, byte[]>>, string, string> asBuild = (ents, v) =>
            {
                WriteFakeExe(exe, Reversion(ents, v));
                return rel.TestBuild(exe);
            };
            Check(asBuild(devEntries, "dev") == "dev", "test build: Reversion writes what install writes");
            Func<string, byte[], List<KeyValuePair<string, byte[]>>> swap = (name, b) =>
                devEntries.Select(kv => kv.Key == name ? E(name, b) : kv).ToList();
            Func<string, List<KeyValuePair<string, byte[]>>> drop = name => devEntries.Where(kv => kv.Key != name).ToList();

            // Broken builds: the boot stub, the game's main.lua, the files the stub needs.
            Check(asBuild(swap("main.lua", MainBc), "dev") == null, "test build: main.lua as bytecode (no stub) is not one");
            Check(asBuild(swap("main.lua", Latin1.GetBytes("-- some text main\n")), "dev") == null, "test build: a text main.lua that doesn't load the game's main.lua is not one");
            Check(asBuild(swap(StubInstaller.GameMainEntry, Latin1.GetBytes("\u001bLJ\u0002 another build")), "dev") == null, "test build: an unknown game main.lua is not one");
            Check(asBuild(drop(StubInstaller.GameMainEntry), "dev") == null, "test build: no game main.lua is not one");
            Check(asBuild(drop(StubInstaller.OverlayEntry), "dev") == null, "test build: no overlay is not one");
            Check(asBuild(drop("mod/init.lua"), "dev") == null, "test build: no mod/init.lua is not one");
            var withDll = devEntries.ToList();
            withDll.Add(E("mod/x.dll", Latin1.GetBytes("MZ")));
            Check(asBuild(withDll, "dev") == null, "test build: a mod entry that isn't .lua is not one");
            var big = devEntries.ToList();
            big.Add(E("mod/big.lua", new byte[4 * 1024 * 1024 + 1]));
            Check(asBuild(big, "dev") == null, "test build: a mod file over the size cap is not one");
            // S434-1: the 64 MB total counts size AND compressed size. 2.2 MB of noise per entry
            // stores about as big as it is: 14 entries (~62 MB counted) pass, 16 (~70 MB) don't,
            // though their sizes alone (~35 MB) are under the cap.
            var noise = new Random(434);
            Func<int, List<KeyValuePair<string, byte[]>>> noisy = n =>
            {
                var l = devEntries.ToList();
                for (int i = 0; i < n; i++) { var b = new byte[2200000]; noise.NextBytes(b); l.Add(E("mod/noise" + i + ".lua", b)); }
                return l;
            };
            Check(asBuild(noisy(14), "dev") == "dev", "test build: about 62 MB counted is under the total cap (S434-1)");
            Check(asBuild(noisy(16), "dev") == null, "test build: the total cap counts compressed size too (S434-1)");
            var twice = devEntries.ToList();
            twice.Add(E("mod/net/a.lua", Latin1.GetBytes("-- a again\n")));
            WriteFakeExe(exe, twice);
            Check(rel.TestBuild(exe) == null, "test build: a repeated entry is not one");

            // Edited after packing: mod/version.lua no longer vouches for the bytes.
            WriteFakeExe(exe, swap("mod/net/a.lua", Latin1.GetBytes("-- a, edited\n")));
            Check(rel.TestBuild(exe) == null, "test build: a mod file changed after packing is not one (b)");
            WriteFakeExe(exe, swap(StubInstaller.ModVersionEntry, StubInstaller.VersionLuaBytes("dev", StubInstaller.BuildId(new[] { E("mod/x.lua", new byte[1]) }), StubInstaller.GameId(MainBc))));
            Check(rel.TestBuild(exe) == null, "test build: a b over other files is not one");
            WriteFakeExe(exe, devEntries);
            Check(rel.TestBuild(exe) == "dev", "test build: the build as packed still passes");
            byte[] crlf = Latin1.GetBytes(Encoding.ASCII.GetString(Entry(devEntries, StubInstaller.ModVersionEntry)).Replace("\n", "\r\n"));
            WriteFakeExe(exe, swap(StubInstaller.ModVersionEntry, crlf));
            Check(rel.TestBuild(exe) == null, "test build: a CRLF mod/version.lua is not one");
            string gOther = StubInstaller.GameId(Latin1.GetBytes("other"));
            string vText = Encoding.ASCII.GetString(Entry(devEntries, StubInstaller.ModVersionEntry));
            WriteFakeExe(exe, swap(StubInstaller.ModVersionEntry, Latin1.GetBytes(vText.Replace(StubInstaller.GameId(MainBc), gOther))));
            Check(rel.TestBuild(exe) == null, "test build: a g of another game build is not one");

            // No installer in this launcher: never a test build.
            WriteFakeExe(exe, devEntries);
            Check(new StubInstaller(relPay, relPins, null, "0.0.2").TestBuild(exe) == null, "test build: no known game build, no test build");
        }

        static FoundGame FoundAgain(GameSpec spec, string dir) { return Detect.FromFolder(spec, dir, Sha(MainBc).ToLowerInvariant()); }

        // The entries with mod/version.lua rewritten to match them: v as given, b over the
        // packed stub, overlay and mod files, g of mod/_game_main.lua (or a placeholder).
        static List<KeyValuePair<string, byte[]>> Reversion(List<KeyValuePair<string, byte[]>> ents, string v)
        {
            var pins = ents.Where(kv => kv.Key.StartsWith("mod/", StringComparison.Ordinal) && kv.Key != StubInstaller.GameMainEntry && kv.Key != StubInstaller.ModVersionEntry)
                .Select(kv => E(kv.Key == StubInstaller.OverlayEntry ? "stub/overlay.lua" : kv.Key, kv.Value)).ToList();
            byte[] main = Entry(ents, "main.lua"), gm = Entry(ents, StubInstaller.GameMainEntry);
            if (main != null) pins.Add(E("stub/main.lua", main));
            var o = ents.Where(kv => kv.Key != StubInstaller.ModVersionEntry).ToList();
            o.Add(E(StubInstaller.ModVersionEntry, StubInstaller.VersionLuaBytes(v, StubInstaller.BuildId(pins), gm == null ? "000000000000" : StubInstaller.GameId(gm))));
            return o;
        }

        // --stub-cli <status|install|remove> <exe> <payload folder> <known sha256>: for
        // tests/cross_check.py. Only under the temp folder, so it can't reach a real game.
        // tools/test_inject_mod.py VersionLuaTest, the same sample and the same answers (TASK-258).
        static void VersionLuaTests()
        {
            var pins = new Dictionary<string, string>
            {
                { "stub/main.lua", "stub main\n" }, { "stub/overlay.lua", "overlay\n" }, { "mod/init.lua", "return {}\n" },
                { "mod/a/b.lua", "x\n" }, { "mod/a.lua", "y\n" }, { "mod/Z.lua", "z\n" }, { "mod/version.lua", "left out" },
            };
            Func<Dictionary<string, string>, string> b = d => StubInstaller.BuildId(d.Select(kv => new KeyValuePair<string, byte[]>(kv.Key, Encoding.UTF8.GetBytes(kv.Value))));
            byte[] gameMain = new byte[] { 0x1b, 0x4c, 0x4a, 0x02 }.Concat(Encoding.ASCII.GetBytes("sample main")).ToArray();
            Check(b(pins) == "54220382c826", "version.lua: b of the sample is the injector's 54220382c826");
            Check(StubInstaller.GameId(gameMain) == "62a0d2d9d591", "version.lua: g of the sample is the injector's 62a0d2d9d591");
            // T by hand, in byte order: mod/Z.lua < mod/a.lua < mod/a/b.lua < mod/init.lua < stub/...
            var t = new StringBuilder();
            foreach (var p in new[] { "mod/Z.lua", "mod/a.lua", "mod/a/b.lua", "mod/init.lua", "stub/main.lua", "stub/overlay.lua" })
                t.Append(p).Append('\n').Append(Sha(Encoding.UTF8.GetBytes(pins[p])).ToLowerInvariant()).Append('\n');
            Check(Sha(Encoding.UTF8.GetBytes(t.ToString())).Substring(0, 12).ToLowerInvariant() == "54220382c826", "version.lua: T spelled out by hand gives the same b");
            pins["mod/version.lua"] = "other bytes";
            Check(b(pins) == "54220382c826", "version.lua: mod/version.lua's own bytes don't change b");
            pins["mod/Z.lua"] = "z2\n";
            Check(b(pins) != "54220382c826", "version.lua: one changed file changes b");
            Check(Encoding.UTF8.GetString(StubInstaller.VersionLuaBytes("dev", "54220382c826", "62a0d2d9d591")) == "return {v = \"dev\", b = \"54220382c826\", g = \"62a0d2d9d591\"}\n" &&
                Encoding.UTF8.GetString(StubInstaller.VersionLuaBytes("1.2.3", "54220382c826", "62a0d2d9d591")) == "return {v = \"1.2.3\", b = \"54220382c826\", g = \"62a0d2d9d591\"}\n",
                "version.lua: the injector's exact bytes for v dev and 1.2.3");
            Check(StubInstaller.VersionLuaBytes("dev", "54220382c826", "62a0d2d9d591")[0] == (byte)'r', "version.lua: no BOM");
            foreach (var bad in new[] { new[] { "", "54220382c826", "62a0d2d9d591" }, new[] { "12345678901234567", "54220382c826", "62a0d2d9d591" },
                new[] { "1\"2", "54220382c826", "62a0d2d9d591" }, new[] { "dev", "54220382C826", "62a0d2d9d591" }, new[] { "dev", "54220382c82", "62a0d2d9d591" },
                new[] { "dev", "54220382c826", "62a0d2d9d591\n" }, new[] { "dev\n", "54220382c826", "62a0d2d9d591" } })
            {
                bool threw = false;
                try { StubInstaller.VersionLuaBytes(bad[0], bad[1], bad[2]); } catch (ArgumentException) { threw = true; }
                Check(threw, "version.lua: refuses v/b/g " + string.Join("|", bad).Replace("\n", "\\n"));
            }
        }

        static int StubCli(string[] args)
        {
            if (args.Length != 5 && args.Length != 6) { Console.WriteLine("ERROR: usage: --stub-cli <status|install|remove> <exe> <payload> <sha256> [<version>]"); return 2; }
            string exe = Path.GetFullPath(args[2]);
            string temp = Path.GetFullPath(Path.GetTempPath());
            if (!exe.StartsWith(temp, StringComparison.OrdinalIgnoreCase)) { Console.WriteLine("ERROR: --stub-cli only works under the temp folder"); return 3; }
            var si = new StubInstaller(Path.GetFullPath(args[3]), BuildInfo.PayloadPins, new[] { args[4] }, args.Length == 6 ? args[5] : null);
            try
            {
                if (args[1] == "status")
                {
                    Console.WriteLine(new JavaScriptSerializer().Serialize(si.Status(exe)));
                    return 0;
                }
                if (args[1] == "install") { Console.WriteLine(si.Install(exe)); return 0; }
                if (args[1] == "remove") { Console.WriteLine(si.Remove(exe)); return 0; }
                Console.WriteLine("ERROR: unknown op " + args[1]);
                return 2;
            }
            catch (InvalidOperationException ex)
            {
                Console.WriteLine("ERROR: " + ex.Message);
                return 1;
            }
        }
    }
}
