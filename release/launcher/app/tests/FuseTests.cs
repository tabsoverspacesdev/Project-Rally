// One Kingdom files: src/Fuse.cs, the request the launcher writes and the progress
// file it reads, on fake save folders under the test temp folder.
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;

namespace CoopLauncher
{
    internal static partial class Tests
    {
        static void FuseTests(string tmp)
        {
            // The set (g) the enable rule sends: Linirea plus at least one of the two.
            Check(Fuse.SetOf(true, true) == 3 && Fuse.SetOf(true, false) == 1 && Fuse.SetOf(false, true) == 2 && Fuse.SetOf(false, false) == 0, "fuse: g is 1 Frontiers, 2 Origins, 3 both, 0 neither");

            // The launcher's enable rule before a request: with the installer,
            // co-op must be installed AND current; detection's "ok" alone isn't enough.
            Func<bool, string, bool, string, bool, bool, bool, string> R = Fuse.RequestRefusal;
            Check(R(true, "ok", true, "installed", true, true, false) == null, "fuse rule: all three, co-op current");
            Check(R(true, "ok", true, "installed", true, false, false) == null && R(true, "ok", true, "installed", false, true, false) == null, "fuse rule: Linirea plus one is enough");
            Check(R(true, "ok", true, "out_of_date", true, true, false) == "Update co-op first.", "fuse rule: out-of-date co-op (detection still says ok) refused");
            Check(R(true, "gameupd", true, "game_updated", true, true, false) == "Update co-op first.", "fuse rule: game updated refused");
            Check(R(true, "ok", true, ModInstaller.StateTestBuild, true, true, false) == null && R(true, "ok", true, "test_build", true, false, false) == null, "fuse rule: a whole dev or newer build may start (TASK-434)");
            Check(R(true, "ok", true, "test_build", false, false, false) == "Needs Frontiers or Origins on this PC." && R(true, "ok", true, "test_build", true, true, true) != null, "fuse rule: a test build still needs the other checks (TASK-434)");
            Check(R(true, "none", true, "not_installed", true, true, false) == "Install co-op first.", "fuse rule: no co-op refused");
            Check(R(true, "ok", true, null, true, true, false) == "Install co-op first." && R(true, "ok", true, "weird", true, true, false) == "Install co-op first.", "fuse rule: an unknown installer state refused");
            Check(R(true, "ok", false, null, true, true, false) == null && R(true, "none", false, null, true, true, false) == "Install co-op first.", "fuse rule: no installer, detection decides");
            Check(R(false, null, true, null, true, true, false) == "Linirea isn't on this PC.", "fuse rule: no Linirea refused first");
            Check(R(true, "ok", true, "installed", false, false, false) == "Needs Frontiers or Origins on this PC.", "fuse rule: Linirea alone refused");
            Check(R(true, "ok", true, "installed", true, true, true) != null, "fuse rule: refused while Linirea runs");
            Check(R(false, null, true, "out_of_date", false, false, true) == "Linirea isn't on this PC." && R(true, "none", true, "not_installed", false, false, true) == "Install co-op first.", "fuse rule: the first failing check in table order");

            // Fuse.Request (the button and --test-rally) refuses before any file.
            int set402 = -1;
            ThrowsMsg(() => Fuse.Request(new ModInstaller(null, true, "none here"), null, true, true, out set402), "Linirea isn't on this PC.", "fuse request: no Linirea, no file");
            Check(set402 == -1, "fuse request: no set on a refusal");

            // A game never started normally has no save folder: a plain refusal, not the write's error.
            foreach (var spec in GameSpec.All)
            {
                string fresh = Path.Combine(tmp, "first-run", spec.SaveIdentity);
                Check(Fuse.FirstRunRefusal(fresh) == Fuse.NeverLaunched, "fuse first run: no " + spec.Key + " save folder refused");
                Directory.CreateDirectory(fresh);
                Check(Fuse.FirstRunRefusal(fresh) == null, "fuse first run: " + spec.Key + " save folder there, no refusal");
            }
            Check(Fuse.FirstRunRefusal(null) == Fuse.NeverLaunched && Fuse.FirstRunRefusal("") == Fuse.NeverLaunched, "fuse first run: no AppData path refused");
            Check(Fuse.NeverLaunched == "Launch Kingdom Rush once normally first, then close it before hosting One Kingdom or co-op.", "fuse first run: the page's words");

            Check(Math.Abs(Fuse.UnixNow() - DateTimeOffset.UtcNow.ToUnixTimeSeconds()) <= 2, "fuse: t is unix seconds now");

            // Request: exactly four lines, at most 64 bytes, a fresh 16-hex n per press.
            string save = Path.Combine(tmp, "fuse", "kingdom_rush");
            ThrowsMsg(() => Fuse.WriteRequest(save, 1700000000, 3), "isn't there", "fuse: no save folder, no request");
            Check(!Directory.Exists(save), "fuse: the save folder isn't created");
            Directory.CreateDirectory(save);
            string n1 = Fuse.WriteRequest(save, 1766000000, 3);
            byte[] req = File.ReadAllBytes(Path.Combine(save, Fuse.RequestName));
            Check(Encoding.ASCII.GetString(req) == "mp_fuse 1\nn=" + n1 + "\nt=1766000000\ng=3\n", "fuse: request is exactly mp_fuse 1, n, t, g");
            Check(req.Length <= 64 && System.Text.RegularExpressions.Regex.IsMatch(n1, "^[0-9a-f]{16}$"), "fuse: request at most 64 bytes, n is 16 lowercase hex");
            string n2 = Fuse.WriteRequest(save, 1766000001, 1);
            Check(n1 != n2 && Encoding.ASCII.GetString(File.ReadAllBytes(Path.Combine(save, Fuse.RequestName))) == "mp_fuse 1\nn=" + n2 + "\nt=1766000001\ng=1\n", "fuse: a new press replaces the request with a new n");
            Check(Directory.GetFiles(save).Length == 1, "fuse: no temp file left");
            Throws<ArgumentException>(() => Fuse.RequestBytes(n1, 1, 0), "fuse: no request with g=0");
            Throws<ArgumentException>(() => Fuse.RequestBytes(n1, 1, 4), "fuse: no request with g=4");
            Throws<ArgumentException>(() => Fuse.RequestBytes("ABCDEF0123456789", 1, 3), "fuse: no request with an upper-case n");
            string linked = Path.Combine(tmp, "fuse", "linked save"), target = Path.Combine(tmp, "fuse", "target");
            Directory.CreateDirectory(target);
            if (Junction(linked, target))
            {
                ThrowsMsg(() => Fuse.WriteRequest(linked, 1766000000, 3), "link", "fuse: never writes a request through a linked save folder");
                Check(Directory.GetFiles(target).Length == 0, "fuse: nothing written through the link");
            }
            else Check(false, "fuse: test junction made");

            // Progress parsing: good lines.
            const string N = "0123456789abcdef";
            Func<string, Fuse.Progress> P = s => Fuse.Parse(Encoding.ASCII.GetBytes(s), N);
            Func<int, int, string, int, string> line = (s, p, r, c) => "mp_fuse 1\nn=" + N + "\ns=" + s + "\np=" + p + "\nr=" + r + "\nc=" + c + "\n";
            var ok = P(line(4, 50, "run", 0));
            Check(ok != null && ok.Stage == 4 && ok.Pct == 50 && ok.Result == "run" && ok.Code == 0, "fuse: a good run line reads");
            var done = P(line(7, 100, "done", 0));
            Check(done != null && done.Stage == 7 && done.Pct == 100 && done.Result == "done", "fuse: done reads");
            var bad = P(line(5, 0, "fail", 999));
            Check(bad != null && bad.Result == "fail" && bad.Code == 999 && bad.Pct == 0, "fuse: fail with code 999 reads");
            Check(P(line(1, 0, "run", 0).TrimEnd('\n')) != null, "fuse: the last LF may be missing");

            // Bad input: each is ignored (null), never an exception.
            string good = line(3, 40, "run", 2), why = "";
            var bads = new[] {
                "", "\n", "mp_fuse 1\n", good.Replace("mp_fuse 1", "mp_fuse 2"), good.Replace("mp_fuse 1", "mp_fuse  1"),
                good.Replace(N, "fedcba9876543210"), good.Replace(N, N.ToUpperInvariant()), good.Replace(N, N + "0"),
                line(0, 40, "run", 0), line(8, 40, "run", 0), good.Replace("s=3", "s=03"), good.Replace("s=3", "s=-3"), good.Replace("s=3", "s="),
                line(3, 101, "run", 0), good.Replace("p=40", "p=040"), good.Replace("p=40", "p=4.5"), good.Replace("p=40", "p=+40"), good.Replace("p=40", "p= 40"),
                good.Replace("r=run", "r=RUN"), good.Replace("r=run", "r=ok"), good.Replace("r=run", "r=run "),
                good.Replace("c=2", "c=1000"), good.Replace("c=2", "c=02"), good.Replace("c=2", "c=-1"), good.Replace("c=2", "c=2x"),
                good.Replace("\n", "\r\n"), good + "x=1\n", good + "\n", "\n" + good, good.Replace("s=3\np=40", "p=40\ns=3"),
                good.Substring(0, good.Length / 2), good.Replace("r=run", "r=r\u00e9n"), good.Replace("c=2", "c=2\t"), good.Replace("c=2", "c=2\0"),
                good.Replace("n=", "N="), good.Replace("s=3", "s =3"),
            };
            foreach (var b in bads)
                if (Fuse.Parse(Latin1.GetBytes(b), N) != null) why += " [" + b.Replace("\n", "|") + "]";
            Check(why == "", "fuse: bad progress lines ignored" + why);
            Check(Fuse.Parse(null, N) == null && Fuse.Parse(Encoding.ASCII.GetBytes(good), null) == null && Fuse.Parse(Encoding.ASCII.GetBytes(good), "short") == null, "fuse: no nonce or no data reads as nothing");
            Check(Fuse.Parse(Encoding.ASCII.GetBytes(good), N) != null, "fuse: the base line of the bad list is good");
            byte[] big = Encoding.ASCII.GetBytes(good.TrimEnd('\n') + new string('0', Fuse.MaxProgressBytes));
            Check(Fuse.Parse(big, N) == null, "fuse: over 128 bytes ignored");

            // Reading the file: missing, good, stale run, too big, a link.
            string prog = Path.Combine(save, Fuse.ProgressName);
            Check(Fuse.Read(save, N) == null, "fuse: no progress file yet reads as nothing");
            File.WriteAllText(prog, good);
            var r1 = Fuse.Read(save, N);
            Check(r1 != null && r1.Stage == 3 && r1.Pct == 40 && r1.Code == 2, "fuse: progress file read");
            Check(Fuse.Read(save, "fedcba9876543210") == null, "fuse: another run's file is ignored");
            Check(Fuse.Read(save, null) == null && Fuse.Read(null, N) == null, "fuse: no request this session, nothing read");
            File.WriteAllText(prog, good + new string('#', 200));
            Check(Fuse.Read(save, N) == null, "fuse: an oversized progress file is ignored");
            File.Delete(prog);
            string dir = Path.Combine(tmp, "fuse", "progress target");
            Directory.CreateDirectory(dir);
            if (Junction(prog, dir)) { Check(Fuse.Read(save, N) == null, "fuse: a junction at the progress name is ignored"); Directory.Delete(prog, false); }
            else Check(false, "fuse: progress junction made");
            File.WriteAllText(Path.Combine(target, Fuse.ProgressName), good);
            if (Directory.Exists(linked)) Check(Fuse.Read(linked, N) == null, "fuse: a linked save folder's progress is ignored");

            // Store pages: only the fixed table, the same ids as the mod's hop panel.
            Check(Fuse.StoreUrl("krf") == "https://store.steampowered.com/app/458710/" && Fuse.StoreUrl("kro") == "https://store.steampowered.com/app/816340/"
                && Fuse.StoreUrl("kr1") == "https://store.steampowered.com/app/246420/", "fuse: store pages from the fixed ids");
            Check(new[] { null, "", "KRF", "kr2", "https://evil.example/", "krf/../x" }.All(k => Fuse.StoreUrl(k) == null), "fuse: any other game key has no store page");
            foreach (var spec in GameSpec.All)
                Check(Fuse.StoreAppIds[spec.Key] == spec.AppId, "fuse: store id matches the detected game's app id for " + spec.Key);
        }

        // ---------- Home's read-only co-op progress (src/CoopProgress.cs) ----------
        // Every save is fixture text written by this test into the test temp folder; no player's
        // save folder is ever read.

        static readonly GameLimits PKr1 = CoopProgress.Games[0], PKrf = CoopProgress.Games[1], PKro = CoopProgress.Games[2];

        // A save in the writer's shape (klua.persistence): "local obj1 = {", tab-indented
        // "[key] = value;" lines, "}", "return obj1".
        static string Obj(string body) { return "local obj1 = {\n" + body + "}\nreturn obj1\n"; }

        // A real-shape KR1 co-op slot: 8 stars in levels (3+heroic, 2, 1+iron), level 4 open and not
        // won, and a co-op win of level 5 (3 stars) that levels doesn't hold yet: 11 stars, next 4.
        const string RealSlot =
            "local obj1 = {\n" +
            "\t[\"coop_won\"] = {\n\t\t[5] = {\n\t\t\t[1] = 2;\n\t\t\t[\"stars\"] = 3;\n\t\t};\n\t};\n" +
            "\t[\"difficulty\"] = 2;\n" +
            "\t[\"heroes\"] = {\n\t\t[\"selected\"] = \"hero_gerald\";\n\t\t[\"status\"] = {\n\t\t\t[\"hero_gerald\"] = {\n" +
            "\t\t\t\t[\"skills\"] = {\n\t\t\t\t\t[\"courage\"] = 1;\n\t\t\t\t};\n\t\t\t\t[\"xp\"] = 1250.5;\n\t\t\t};\n\t\t};\n\t};\n" +
            "\t[\"levels\"] = {\n" +
            "\t\t[1] = {\n\t\t\t[1] = 2;\n\t\t\t[2] = 1;\n\t\t\t[\"stars\"] = 3;\n\t\t};\n" +
            "\t\t[2] = {\n\t\t\t[1] = 3;\n\t\t\t[\"stars\"] = 2;\n\t\t};\n" +
            "\t\t[3] = {\n\t\t\t[1] = 1;\n\t\t\t[3] = 1;\n\t\t\t[\"stars\"] = 1;\n\t\t};\n" +
            "\t\t[4] = {\n\t\t};\n" +
            "\t};\n" +
            "\t[\"seen\"] = {\n\t\t[\"tip\"] = true;\n\t\t[\"intro\"] = false;\n\t};\n" +
            "\t[\"upgrades\"] = {\n\t\t[\"archers\"] = -1;\n\t\t[\"rate\"] = 1e+20;\n\t\t[\"small\"] = 2.5e-07;\n\t};\n" +
            "\t[\"x_func\"] = nil --[[functions with upvalue not supported]];\n" +
            "}\nreturn obj1\n";

        static CoopProgress.Save P(string text) { return P(Latin1.GetBytes(text)); }

        // Parse that must never throw: an exception counts as a failed check, not as "malformed".
        static CoopProgress.Save P(byte[] b)
        {
            try { return CoopProgress.Parse(b, b.Length); }
            catch (Exception ex) { Check(false, "progress: parse threw " + ex.GetType().Name); return null; }
        }

        static CoopCount C(string text, GameLimits g)
        {
            var s = P(text);
            return s == null ? null : CoopProgress.Count(s, g);
        }

        static bool Is(CoopCount c, bool started, int stars, int next)
        {
            return c != null && c.Started == started && c.Stars == stars && c.Next == next;
        }

        static string Nest(int tables)
        {
            var sb = new StringBuilder("local obj1 = ");
            // Compact, so 100,000 tables stay under the 1 MiB cap and reach the depth check.
            for (int i = 0; i < tables; i++) sb.Append(i == 0 ? "{" : "[1]={");
            for (int i = 0; i < tables; i++) sb.Append(i == tables - 1 ? "}\n" : "};");
            return sb.Append("return obj1\n").ToString();
        }

        static void CoopProgressTests(string tmp)
        {
            string save = Path.Combine(tmp, "progress", "kingdom_rush");
            Directory.CreateDirectory(save);
            string slot = Path.Combine(save, PKr1.File);
            var all = new[] { "kr1", "krf", "kro" };

            // A failure logs one fixed word per game per run, never a path or file text. First, while
            // no game has logged yet this run.
            var lines = new List<string>();
            Log.Sink = lines.Add;
            File.WriteAllText(slot, "os.execute(\"x\")");
            CoopProgress.Reply(save, all);
            CoopProgress.Reply(save, all);
            Log.Sink = null;
            Check(lines.Count == 1 && lines[0] == "progress kr1: malformed", "progress: one log line per game per run, a fixed word only");
            Check(lines.All(l => !l.Contains(tmp) && !l.Contains("execute")), "progress: no path or file text in the log");

            // The constants: GameSpec.All order and keys; files and numbers from the 2026 game_settings.lua.
            Check(CoopProgress.Games.Select(g => g.Key).SequenceEqual(GameSpec.All.Select(s => s.Key)), "progress: one entry per game, in GameSpec.All order");
            Check(PKr1.File == "slot_9.lua" && PKrf.File == "rally_krf.lua" && PKro.File == "rally_kro.lua", "progress: the three file names are constants");
            Check(PKr1.LastLevel == 26 && PKr1.MaxDifficulty == 3 && PKr1.MaxStars == 130, "progress: kr1 constants (kr1/game_settings.lua)");
            Check(PKrf.LastLevel == 22 && PKrf.MaxDifficulty == 3 && PKrf.MaxStars == 110, "progress: krf constants (kr2/game_settings.lua)");
            Check(PKro.LastLevel == 22 && PKro.MaxDifficulty == 4 && PKro.MaxStars == 110, "progress: kro constants (kr3/game_settings.lua, desktop)");

            // ---- shapes ----
            Check(Is(C(RealSlot, PKr1), true, 11, 4), "progress: real-shape KR1 slot, 11 stars, next level 4");
            Check(Is(C(RealSlot.Replace("\n", "\r\n"), PKr1), true, 11, 4), "progress: the same slot with CRLF line ends");
            Check(Is(C(Obj("\t[\"levels\"] = {\n\t\t[1] = {\n\t\t};\n\t};\n"), PKr1), false, 0, 1), "progress: a fresh slot (level 1 open) is not started, next 1");
            Check(Is(C(Obj(""), PKr1), false, 0, 0) && Is(C("local obj1 = 5\nreturn obj1\n", PKr1), false, 0, 0), "progress: no levels at all, not started");
            string allWon = Obj("\t[\"levels\"] = {\n\t\t[1] = {\n\t\t\t[1] = 1;\n\t\t\t[\"stars\"] = 3;\n\t\t};\n\t\t[2] = {\n\t\t\t[1] = 3;\n\t\t\t[\"stars\"] = 1;\n\t\t};\n\t};\n");
            Check(Is(C(allWon, PKr1), true, 4, 0), "progress: every open level won, next 0");
            string wonOnly = Obj("\t[\"coop_won\"] = {\n\t\t[1] = {\n\t\t\t[1] = 1;\n\t\t\t[2] = 2;\n\t\t\t[3] = 3;\n\t\t\t[\"stars\"] = 3;\n\t\t};\n\t\t[2] = {\n\t\t\t[1] = 2;\n\t\t\t[\"stars\"] = 2;\n\t\t};\n\t};\n");
            Check(Is(C(wonOnly, PKr1), true, 7, 0), "progress: coop_won-only levels count by the game's rule (stars + heroic + iron)");
            // A rally save: Frontiers' 22 levels, Origins' Impossible (4) counts only in Origins.
            string rally = Obj("\t[\"coop_won\"] = {\n\t\t[22] = {\n\t\t\t[1] = 4;\n\t\t\t[2] = 4;\n\t\t\t[\"stars\"] = 3;\n\t\t};\n\t\t[23] = {\n\t\t\t[1] = 1;\n\t\t\t[\"stars\"] = 3;\n\t\t};\n\t};\n" +
                "\t[\"levels\"] = {\n\t\t[1] = {\n\t\t\t[1] = 2;\n\t\t\t[\"stars\"] = 3;\n\t\t};\n\t\t[2] = {\n\t\t};\n\t};\n");
            Check(Is(C(rally, PKro), true, 3 + 3 + 1, 2), "progress: Origins rally save, Impossible counts, level 23 is past the last level");
            Check(Is(C(rally, PKrf), true, 3 + 3, 2), "progress: Frontiers rally save, difficulty 4 is past its max");
            Check(Is(C(Obj("\t[\"levels\"] = {\n\t\t[0] = {\n\t\t\t[2] = 1;\n\t\t\t[\"stars\"] = 3;\n\t\t};\n\t\t[80] = {\n\t\t\t[\"stars\"] = 3;\n\t\t};\n\t\t[1.5] = {\n\t\t\t[\"stars\"] = 3;\n\t\t};\n\t};\n"), PKr1), false, 0, 0),
                "progress: levels[0], levels[80] and levels[1.5] are not counted");
            Check(Is(C(Obj("\t[\"levels\"] = {\n\t\t[1] = {\n\t\t\t[\"stars\"] = 3;\n\t\t};\n\t\t[1] = {\n\t\t\t[\"stars\"] = 1;\n\t\t};\n\t};\n"), PKr1), false, 1, 1),
                "progress: a repeated key, the last one wins (as in Lua)");
            Check(Is(C(Obj("\t[\"levels\"] = {\n\t\t[1] = {\n\t\t\t[\"stars\"] = 3;\n\t\t};\n\t};\n\t[\"levels\"] = 5;\n"), PKr1), false, 0, 0),
                "progress: levels replaced by a number counts nothing");
            // coop_only (save_sync.lua:861-865) skips a co-op win when levels[i] is anything but nil,
            // even false or a number.
            Check(Is(C(Obj("\t[\"coop_won\"] = {\n\t\t[5] = {\n\t\t\t[1] = 1;\n\t\t\t[\"stars\"] = 3;\n\t\t};\n\t\t[6] = {\n\t\t\t[\"stars\"] = 2;\n\t\t};\n\t};\n" +
                "\t[\"levels\"] = {\n\t\t[5] = false;\n\t\t[6] = 1;\n\t};\n"), PKr1), true, 0, 0),
                "progress: a co-op win under a non-nil, non-table levels[i] isn't counted");
            Check(Is(C(Obj("\t[\"name\"] = \"a\\\"b\\\\c\\n\\\n\\0\\034\\255\\t\";\n\t[\"levels\"] = {\n\t\t[1] = {\n\t\t\t[1] = 1;\n\t\t\t[\"stars\"] = 2;\n\t\t};\n\t};\n"), PKr1), true, 2, 0),
                "progress: the writer's string escapes (%q) are read");
            Check(Is(C(Obj("\t[true] = 1;\n\t[false] = \"x\";\n\t[-3] = {\n\t};\n\t[\"levels\"] = {\n\t\t[\"1\"] = {\n\t\t\t[\"stars\"] = 3;\n\t\t};\n\t};\n"), PKr1), false, 0, 0),
                "progress: boolean, negative and string level keys are skipped");

            // ---- clamps ----
            Func<string, string> lv1 = v => Obj("\t[\"levels\"] = {\n\t\t[1] = {\n\t\t\t[1] = 1;\n\t\t\t[\"stars\"] = " + v + ";\n\t\t};\n\t};\n");
            foreach (var v in new[] { "1e9", "-1", "2.5", "\"3\"", "true", "4", "inf", "nan", "-nan", "-inf", "{\n\t\t\t}" })
                Check(Is(C(lv1(v), PKr1), true, 0, 0), "progress: stars = " + v.Replace("\n", "").Replace("\t", "") + " counts 0");
            Check(Is(C(lv1("3"), PKr1), true, 3, 0) && Is(C(lv1("0"), PKr1), true, 0, 0), "progress: stars 0 to 3 count as they are");
            string mark99 = Obj("\t[\"coop_won\"] = {\n\t\t[1] = {\n\t\t\t[1] = 99;\n\t\t\t[2] = 99;\n\t\t\t[3] = 1.5;\n\t\t\t[\"stars\"] = 3;\n\t\t};\n\t};\n");
            Check(Is(C(mark99, PKr1), false, 3, 0), "progress: coop_won marks outside 1..max difficulty don't count and don't start");
            var many = new StringBuilder();
            for (int i = 1; i <= 200; i++) many.Append("\t\t[" + i + "] = {\n\t\t\t[1] = 1;\n\t\t\t[2] = 1;\n\t\t\t[3] = 1;\n\t\t\t[\"stars\"] = 3;\n\t\t};\n");
            Check(Is(C(Obj("\t[\"levels\"] = {\n" + many + "\t};\n"), PKr1), true, 130, 0), "progress: 200 levels clamp to the stars available");
            // levels[i][2] counts when present at all (U.count_stars), false is absent.
            Check(Is(C(Obj("\t[\"levels\"] = {\n\t\t[1] = {\n\t\t\t[2] = \"x\";\n\t\t\t[3] = false;\n\t\t};\n\t};\n"), PKr1), false, 1, 1), "progress: levels marks count when present, false doesn't");
            // LuaJIT writes inf, -inf, nan, -nan; one in any field doesn't zero the game.
            string nonFinite = Obj("\t[\"a\"] = inf;\n\t[\"b\"] = -inf;\n\t[\"c\"] = nan;\n\t[\"d\"] = -nan;\n\t[\"levels\"] = {\n\t\t[1] = {\n\t\t\t[1] = 1;\n\t\t\t[\"stars\"] = 3;\n\t\t};\n\t};\n");
            Check(Is(C(nonFinite, PKr1), true, 3, 0), "progress: inf, -inf, nan and -nan values are read as not finite (S554-3)");

            // ---- malformed: each gives zeros (null here), never an exception ----
            string mref = "local multiRefObjects = {\n{};\n} -- multiRefObjects\nmultiRefObjects[1][\"a\"] = 1;\nlocal obj1 = {\n\t[\"x\"] = multiRefObjects[1];\n\t[\"y\"] = multiRefObjects[1];\n}\nreturn obj1\n";
            var bad = new Dictionary<string, string>
            {
                { "empty", "" },
                { "BOM", "\u00EF\u00BB\u00BF" + RealSlot },
                { "truncated mid-table", RealSlot.Substring(0, RealSlot.Length / 2) },
                { "multiRefObjects", mref },
                { "loadstring", Obj("\t[\"f\"] = loadstring(\"\\027LJ\");\n") },
                { "os.execute", Obj("\t[\"f\"] = os.execute(\"x\");\n") },
                { "inf key", Obj("\t[inf] = 1;\n") },
                { "nan key", Obj("\t[nan] = 1;\n") },
                { "bare name", Obj("\t[\"f\"] = infinity;\n") },
                { "math.huge", Obj("\t[\"f\"] = math.huge;\n") },
                { "1e999", Obj("\t[\"f\"] = 1e999;\n") },
                { "-1e999", Obj("\t[\"f\"] = -1e999;\n") },
                { "long string", Obj("\t[\"f\"] = [[x]];\n") },
                { "unclosed string", Obj("\t[\"f\"] = \"abc;\n") },
                { "string with a raw newline", Obj("\t[\"f\"] = \"a\nb\";\n") },
                { "\\999 escape", Obj("\t[\"f\"] = \"\\999\";\n") },
                { "\\x escape", Obj("\t[\"f\"] = \"\\x41\";\n") },
                { "33-digit number", Obj("\t[\"f\"] = " + new string('1', 33) + ";\n") },
                { "hex number", Obj("\t[\"f\"] = 0x10;\n") },
                { "locale comma", Obj("\t[\"f\"] = 1,5;\n") },
                { "concat", Obj("\t[\"f\"] = \"a\"..\"b\";\n") },
                { "a call", Obj("\t[\"f\"] = print(1);\n") },
                { "no semicolon", Obj("\t[\"f\"] = 1\n") },
                { "bare key", Obj("\tf = 1;\n") },
                { "text after return obj1", RealSlot + "os.exit()\n" },
                { "return obj2", "local obj1 = {\n}\nreturn obj2\n" },
                { "two returns", "local obj1 = {\n}\nreturn obj1 ,obj2\n" },
                { "second statement", "local obj1 = {\n}\nlocal obj2 = {\n}\nreturn obj1\n" },
                { "comment not after nil", Obj("\t[\"f\"] = 1 --[[x]];\n") },
                { "unclosed comment", Obj("\t[\"f\"] = nil --[[x;\n") },
                { "nested comment brackets", Obj("\t[\"f\"] = nil --[=[x]=];\n") },
                { "localobj1", "localobj1 = {\n}\nreturn obj1\n" },
                { "100,000 nested tables", Nest(100000) },
            };
            foreach (var kv in bad) Check(P(kv.Value) == null, "progress: malformed, " + kv.Key);

            // ---- limits: at the limit it reads, one past it fails (each check before the step) ----
            Check(P(Nest(CoopProgress.MaxDepth)) != null && P(Nest(CoopProgress.MaxDepth + 1)) == null, "progress: table depth 16 reads, 17 fails");
            Check(P(Obj("\t[\"f\"] = " + new string('1', 32) + ";\n")) != null, "progress: a 32-byte number reads");
            Check(P(Obj("\t[\"f\"] = -" + new string('1', 31) + ";\n")) != null && P(Obj("\t[\"f\"] = -" + new string('1', 32) + ";\n")) == null, "progress: the number limit counts the sign");
            Check(P(Obj("\t[\"f\"] = \"" + new string('a', 4096) + "\";\n")) != null && P(Obj("\t[\"f\"] = \"" + new string('a', 4097) + "\";\n")) == null, "progress: a 4096-byte string reads, 4097 fails");
            Check(P(Obj("\t[\"f\"] = \"" + new string('a', 4094) + "\\n\";\n")) != null && P(Obj("\t[\"f\"] = \"" + new string('a', 4095) + "\\n\";\n")) == null, "progress: escapes count toward the string limit");
            Check(P(Obj("\t[\"f\"] = nil --[[" + new string('a', 256) + "]];\n")) != null && P(Obj("\t[\"f\"] = nil --[[" + new string('a', 257) + "]];\n")) == null, "progress: a 256-byte comment reads, 257 fails");
            // Tokens: "local obj1 = { } return obj1" is 7, each "[1] = 1;" 6 more.
            Func<int, string> tok = k => { var sb = new StringBuilder("local obj1 = {\n"); for (int i = 0; i < k; i++) sb.Append("[1] = 1;\n"); return sb.Append("}\nreturn obj1\n").ToString(); };
            int fit = (CoopProgress.MaxTokens - 7) / 6;
            Check(P(tok(fit)) != null && P(tok(fit + 1)) == null, "progress: " + (7 + 6 * fit) + " tokens read, one entry more fails (200,000 cap)");
            var huge = Latin1.GetBytes(Obj("\t[\"f\"] = \"" + new string('a', 100) + "\";\n" + new string(' ', CoopProgress.MaxBytes)));
            Check(huge.Length > CoopProgress.MaxBytes && P(huge) == null, "progress: over 1 MiB never parses");
            Check(CoopProgress.Parse(new byte[4], 5) == null && CoopProgress.Parse(null, 0) == null, "progress: a count past the buffer is refused");

            // ---- files ----
            Func<CoopCount, string, bool> zero = (c, why) => c != null && !c.Started && c.Stars == 0 && c.Next == 0 && c.Max == 130 && c.Why == why;
            File.WriteAllText(slot, RealSlot);
            var rc = CoopProgress.Read(save, PKr1);
            Check(Is(rc, true, 11, 4) && rc.Max == 130 && rc.Why == null, "progress: the slot file read");
            File.WriteAllBytes(slot, huge);
            Check(zero(CoopProgress.Read(save, PKr1), "large"), "progress: a file over 1 MiB gives zeros, large");
            var t0 = DateTime.UtcNow;
            File.WriteAllText(slot, RealSlot.Substring(0, 300));
            Check(zero(CoopProgress.Read(save, PKr1), "malformed"), "progress: a malformed file gives zeros, malformed");
            Check((DateTime.UtcNow - t0).TotalMilliseconds >= CoopProgress.RetryMs - 20, "progress: a failed parse is read once more after 250 ms");
            File.WriteAllText(slot, Obj("\t[\"f\"] = 1e999;\n"));
            Check(zero(CoopProgress.Read(save, PKr1), "malformed"), "progress: 1e999 in a file gives zeros, no exception (S554-2)");
            File.Delete(slot);
            Check(zero(CoopProgress.Read(save, PKr1), null), "progress: no file, not started, nothing logged");
            Check(zero(CoopProgress.Read(Path.Combine(tmp, "progress", "no such folder"), PKr1), null) && zero(CoopProgress.Read(null, PKr1), null), "progress: no save folder, not started");
            File.WriteAllText(slot, RealSlot);
            Check(zero(CoopProgress.Read(save, PKr1, f => true), "link"), "progress: a linked file is refused (injected link)");
            Check(zero(CoopProgress.Read(save, PKr1, null, f => 0x400 | (int)FileAttributes.Archive), "link"), "progress: the reparse bit (0x400) is refused");
            foreach (int bit in new[] { 0x1000, 0x40000, 0x400000 })
                Check(zero(CoopProgress.Read(save, PKr1, null, f => bit | (int)FileAttributes.Archive), "cloud"), "progress: attribute 0x" + bit.ToString("x") + " (offline or cloud placeholder) is refused");
            Check(Is(CoopProgress.Read(save, PKr1, null, f => (int)(FileAttributes.Archive | FileAttributes.ReadOnly)), true, 11, 4), "progress: ordinary attributes read");
            string linkedSave = Path.Combine(tmp, "progress", "linked save");
            if (Junction(linkedSave, save)) { Check(zero(CoopProgress.Read(linkedSave, PKr1), "link"), "progress: a linked save folder is refused"); Directory.Delete(linkedSave, false); }
            else Check(false, "progress: save folder junction made");
            // Held by another writer the way the game holds it: still read.
            using (var w = new FileStream(slot, FileMode.Open, FileAccess.ReadWrite, FileShare.ReadWrite))
                Check(Is(CoopProgress.Read(save, PKr1), true, 11, 4), "progress: read while another handle has it open for write");
            // While the reader holds the file, the game's write (create, write, share read) and a
            // delete both go through.
            string newer = Obj("\t[\"levels\"] = {\n\t\t[1] = {\n\t\t\t[1] = 1;\n\t\t\t[\"stars\"] = 2;\n\t\t};\n\t};\n");
            bool wrote = false;
            var held = CoopProgress.Read(save, PKr1, null, null, () =>
            {
                using (var g = new FileStream(slot, FileMode.Create, FileAccess.Write, FileShare.Read))
                {
                    var bytes = Latin1.GetBytes(newer);
                    g.Write(bytes, 0, bytes.Length);
                }
                wrote = true;
            });
            Check(wrote && Is(held, true, 2, 0), "progress: the game's own write goes through while the reader holds the file");
            Check(File.ReadAllText(slot) == newer, "progress: the game's write is on disk");
            bool deleted = false;
            CoopProgress.Read(save, PKr1, null, null, () => { File.Delete(slot); deleted = true; });
            Check(deleted && !File.Exists(slot), "progress: a delete goes through while the reader holds the file");
            // A file that grows past the cap after the length check fails the read on the
            // post-read check alone (n <= max), and no more than max + 1 bytes are read.
            File.WriteAllText(slot, "0123456789");
            byte[] grownBuf;
            int grownN;
            bool grownOk = CoopProgress.ReadCapped(new FileInfo(slot), 64, FileShare.ReadWrite | FileShare.Delete, () =>
            {
                using (var g = new FileStream(slot, FileMode.Append, FileAccess.Write, FileShare.ReadWrite))
                    g.Write(new byte[200], 0, 200);
            }, out grownBuf, out grownN);
            Check(!grownOk && grownN == 65, "S562-1: a file grown past the cap during the read is refused");
            File.WriteAllText(slot, RealSlot);
            Check(File.ReadAllText(slot) == RealSlot && Directory.GetFiles(save).Length == 1, "progress: reading leaves the folder as it was");

            // ---- the reply: installed games only, five keys, whole numbers ----
            File.WriteAllText(Path.Combine(save, PKro.File), rally);
            var reply = CoopProgress.Reply(save, new HashSet<string> { "kro", "kr1" });
            var gl = reply["games"] as List<object>;
            Check(reply.Count == 1 && gl != null && gl.Count == 2, "progress reply: one games list, installed games only");
            if (gl != null && gl.Count == 2)
            {
                var e0 = (Dictionary<string, object>)gl[0];
                var e1 = (Dictionary<string, object>)gl[1];
                Check((string)e0["game"] == "kr1" && (string)e1["game"] == "kro", "progress reply: in GameSpec.All order");
                foreach (var e in new[] { e0, e1 })
                    Check(e.Keys.OrderBy(k => k, StringComparer.Ordinal).SequenceEqual(new[] { "game", "max", "next", "stars", "started" })
                        && e["game"] is string && e["started"] is bool && e["stars"] is int && e["max"] is int && e["next"] is int,
                        "progress reply: exactly game, started, stars, max, next, as string, bool and ints");
                Check((bool)e0["started"] && (int)e0["stars"] == 11 && (int)e0["max"] == 130 && (int)e0["next"] == 4, "progress reply: kr1 numbers");
                Check((bool)e1["started"] && (int)e1["stars"] == 7 && (int)e1["max"] == 110 && (int)e1["next"] == 2, "progress reply: kro numbers");
            }
            string json = new System.Web.Script.Serialization.JavaScriptSerializer().Serialize(reply);
            Check(!json.Contains(tmp.Replace("\\", "\\\\")) && !json.Contains("slot_9") && !json.Contains("NaN") && !json.Contains("."), "progress reply: no path, file name, NaN or fraction");
            Check(((List<object>)CoopProgress.Reply(save, new HashSet<string>())["games"]).Count == 0 && ((List<object>)CoopProgress.Reply(save, null)["games"]).Count == 0, "progress reply: no game installed, empty list");

            // ---- one read at a time, cached 2 s ----
            long now = 1000;
            var gate = new CoopProgress.Gate(() => now);
            int reads = 0;
            Func<object> read = () => { reads++; return "r" + reads; };
            Check((string)gate.Get(read) == "r1" && (string)gate.Get(read) == "r1" && reads == 1, "progress gate: a second call within 2 s gets the cached result");
            now += CoopProgress.Gate.CacheMs;
            Check((string)gate.Get(read) == "r2" && reads == 2, "progress gate: after 2 s it reads again");
            var started554 = new System.Threading.ManualResetEvent(false);
            var release554 = new System.Threading.ManualResetEvent(false);
            var gate2 = new CoopProgress.Gate(() => now);
            object slowResult = null;
            var slow = new System.Threading.Thread(() => { slowResult = gate2.Get(() => { started554.Set(); release554.WaitOne(10000); return "slow"; }); });
            slow.Start();
            started554.WaitOne(5000);
            int extra = 0;
            var during = gate2.Get(() => { extra++; return "second"; }) as Dictionary<string, object>;
            Check(extra == 0 && during != null && ((List<object>)during["games"]).Count == 0, "progress gate: a call while a read runs starts no second read");
            release554.Set();
            Check(slow.Join(5000) && (string)slowResult == "slow" && (string)gate2.Get(read) == "slow", "progress gate: the running read's result is then cached");

            // ---- source checks: never a write, create, lock or delete; the command reads no argument ----
            string srcDir = Path.GetFullPath(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "..", "..", "src"));
            string cp = File.ReadAllText(Path.Combine(srcDir, "CoopProgress.cs")).Replace("\r\n", "\n");
            string ln = File.ReadAllText(Path.Combine(srcDir, "Launcher.cs")).Replace("\r\n", "\n");
            var never = new[] { "FileAccess.Write", "FileAccess.ReadWrite", "FileMode.Create", "FileMode.OpenOrCreate", "FileMode.Append", "FileMode.Truncate",
                "File.Write", "File.Delete", "File.Move", "File.Replace", "File.Copy", "ReplaceFile", "File.ReadAll", "File.Open(", "File.OpenWrite", "File.Create",
                "File.AppendAll", "Process.Start", "FileShare.None", "FileShare.Read)", "FileShare.Read,", "DeleteOnClose", "Encrypted", ".Lock(", "LockFile",
                "SetLength", "File.SetAttributes", "File.SetCreationTime", "File.SetLastWriteTime", "File.SetLastAccessTime", "Directory.Create", "Directory.Delete",
                "Directory.Move", "StreamWriter", "File.Encrypt", "lua51", "luaL_", "LuaAtlasReader", "DllImport", "Assembly.Load", "ex.Message" };
            int lnStart = ln.IndexOf("if (cmd == \"progress\")", StringComparison.Ordinal);
            int pgStart = ln.IndexOf("HashSet<string> ProgressGames()", StringComparison.Ordinal);
            string branch = lnStart < 0 ? "" : ln.Substring(lnStart, ln.IndexOf('\n', lnStart) - lnStart);
            string pg = pgStart < 0 ? "" : ln.Substring(pgStart, ln.IndexOf("\n        }\n", pgStart, StringComparison.Ordinal) - pgStart);
            Check(cp.Length > 0 && branch.Length > 0 && pg.Length > 0, "progress source: CoopProgress.cs, the progress branch and ProgressGames found");
            foreach (var t in never)
                Check(!cp.Contains(t) && !branch.Contains(t) && !pg.Contains(t), "progress source: no " + t);
            Check(cp.Split('\n').Count(l => l.Contains("new FileStream(")) == 1
                && cp.Contains("new FileStream(f.FullName, FileMode.Open, FileAccess.Read, share, 4096, FileOptions.SequentialScan)")
                && cp.Split('\n').Count(l => l.Contains("ReadCapped(")) == 2
                && cp.Contains("return ReadCapped(f, MaxBytes, FileShare.ReadWrite | FileShare.Delete, whileOpen, out buf, out n)"),
                "progress source: one open, exactly Open, Read, ReadWrite | Delete (B2)");
            Check(!branch.Contains("args") && !pg.Contains("args") && !branch.Contains("Scan(") && !pg.Contains("Scan(") && !pg.Contains("lock"), "progress source: no argument read, no Scan, no lock (B1, S554-5)");
            int syncAt = ln.IndexOf("lock (_sync)\n            {\n                // Again under the lock", StringComparison.Ordinal);
            int closingAt = ln.IndexOf("if (_closing) throw", StringComparison.Ordinal);
            Check(lnStart > closingAt && closingAt > 0 && syncAt > lnStart, "progress source: after the _closing check, before the _sync lock (B8)");
            Check(cp.Contains("0x400") && cp.Contains("0x1000") && cp.Contains("0x40000") && cp.Contains("0x400000") && !cp.Contains("FileAttributes.Offline"), "progress source: refused bits as numbers (B3)");
            Check(cp.Contains("double.TryParse(") && !cp.Contains("double.Parse("), "progress source: TryParse only (S554-2)");
            // .NET Framework's TryParse already refuses 1e999, so no fixture reaches the finite check; it
            // stays for a runtime that returns infinity, pinned here.
            Check(cp.Contains("return !double.IsNaN(d) && !double.IsInfinity(d);"), "progress source: parsed numbers must be finite (S554-2)");
        }
    }
}
