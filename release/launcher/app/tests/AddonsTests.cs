// The Addons list (TASK-259 step 3): src/Addons.cs against the mod's rules in
// mod/coop/addons.lua. Fake save folders under the test temp folder only; no link is made
// (a stand-in predicate plays one).
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;

namespace CoopLauncher
{
    internal static partial class Tests
    {
        static void AddonsTests(string tmp)
        {
            AddonLimitsMatchTheMod();
            AddonsSoonTests();
            string save = Path.Combine(tmp, "addons", "save");
            Directory.CreateDirectory(save);
            var none = Addons.Scan(save);
            Check(!none.Exists && none.List.Count == 0 && none.Note == null, "addons: no rally-addons folder, nothing listed");
            Check(!Directory.Exists(Path.Combine(save, Addons.RootName)), "addons: the scan creates no folder");

            string root = Path.Combine(save, Addons.RootName);
            Func<string, string, string, string, string> addon = (folder, id, name, version) =>
            {
                string d = Path.Combine(root, folder);
                Directory.CreateDirectory(d);
                File.WriteAllText(Path.Combine(d, "addon.json"), "{\"id\": \"" + id + "\", \"name\": \"" + name + "\", \"version\": \"" + version + "\"}", new UTF8Encoding(false));
                return d;
            };
            Action<string, string> put = (dir, rel) =>
            {
                string p = Path.Combine(dir, rel.Replace('/', '\\'));
                Directory.CreateDirectory(Path.GetDirectoryName(p));
                File.WriteAllText(p, "x");
            };
            put(addon("a-look", "look-a", "Look A", "1.0.0"), "img/x.png");
            put(Path.Combine(root, "a-look"), "sounds/Y.OGG");
            put(addon("b-rules", "rules-b", "Rules B", "1.2.3"), "addon.lua");
            put(addon("c-rules", "rules-c", "Rules C", "0.1.0"), "kr1/data/x.lua");
            put(addon("d-mod", "mod-d", "Mod D", "1.0.0"), "Mod/net/x.lua");
            put(addon("e-root", "root-e", "Root E", "1.0.0"), "Rally-Addons-x/a.png");
            put(addon("f-top", "top-f", "Top F", "1.0.0"), "main.lua");
            put(addon("g-odd", "odd-g", "Odd G", "1.0.0"), "img/a.b/file");
            Directory.CreateDirectory(Path.Combine(root, "h-none"));
            put(Path.Combine(root, "h-none"), "img/x.png");
            addon("i-badid", "Bad_ID", "Bad", "1.0.0");
            addon("j-badver", "badver", "Bad", "1.2");
            addon("k-longname", "longname", new string('é', 17), "1.0.0");   // 34 UTF-8 bytes
            addon("l-ctrl", "ctrl", "A\u0007B", "1.0.0");   // a raw BEL byte in the name (T5)
            addon("l-rlo", "rlo", "A\u202EB", "1.0.0");      // U+202E in the name (F2)
            addon("m-bigver", "bigver", "Big", "12345.0.0");
            put(addon("y-dup", "dup-x", "First", "1.0.0"), "img/y.png");
            put(addon("z-dup", "dup-x", "Second", "1.0.0"), "addon.lua");
            string deep = addon("n-deep", "deep-n", "Deep", "1.0.0");
            put(deep, string.Join("/", Enumerable.Range(0, 17).Select(i => "d" + i)) + "/x.png");
            string ok16 = addon("o-deep16", "deep-o", "Deep 16", "1.0.0");
            put(ok16, string.Join("/", Enumerable.Range(0, 16).Select(i => "d" + i)) + "/x.png");
            File.WriteAllText(Path.Combine(root, "readme.txt"), "a file at the top is not a folder");
            File.WriteAllBytes(Path.Combine(root, "enabled.json"), E2(save, "look-a", "rules-b", "mod-d", "nope"));

            var before = TreeState(save);
            var r = Addons.Scan(save);
            Check(TreeState(save).SequenceEqual(before), "addons: the scan writes, moves and deletes nothing");
            Func<string, Addons.Addon> by = id => r.List.FirstOrDefault(a => a.Id == id);
            Func<string, string> why = folder => r.Others.Where(o => o.Folder == folder).Select(o => o.Why).FirstOrDefault();
            Check(r.Exists && !r.EnabledUnreadable && r.Note == null, "addons: folder read");
            Check(string.Join(",", r.List.Select(a => a.Id)) == "deep-n,deep-o,dup-x,dup-x,look-a,mod-d,odd-g,root-e,rules-b,rules-c,top-f", "addons: the addons, sorted by id");
            Check(by("look-a").Kind == "look" && by("look-a").Enabled && by("look-a").Folder == "a-look", "addons: images and sounds (any letter case) are Look");
            Check(by("rules-b").Kind == "rules" && by("rules-b").Enabled, "addons: addon.lua makes it Rules");
            Check(by("rules-c").Kind == "rules" && !by("rules-c").Enabled, "addons: game Lua makes it Rules; not in enabled.json is off");
            Check(by("mod-d").Kind == "refused" && by("mod-d").Why == "it changes the co-op mod", "addons: Mod/ (any case) is refused");
            Check(by("root-e").Kind == "refused" && by("root-e").Why == "it holds an addons folder", "addons: Rally-Addons* is refused");
            Check(by("top-f").Kind == "refused" && by("top-f").Why.StartsWith("a top-level file"), "addons: a top-level main.lua is refused");
            Check(by("odd-g").Kind == "refused" && by("odd-g").Why == "a file type add-ons can't hold", "addons: a name with no plain extension is refused (SEC10), as the mod reads it");
            Check(by("look-a").Pin != null && by("rules-b").Pin != null && !by("look-a").Reconsent, "SEC4: enabled addons whose entries match are accepted with their pins");
            Check(by("deep-n").Kind == "refused" && by("deep-n").Why == "folders too deep" && by("deep-o").Kind == "look", "addons: 17 folders deep refused, 16 fine");
            foreach (var f in new[] { "h-none", "i-badid", "j-badver", "k-longname", "l-ctrl", "l-rlo", "m-bigver" })
                Check(why(f) == "not an addon (no valid addon.json)", "addons: not an addon: " + f);
            var dups = r.List.Where(a => a.Id == "dup-x").ToList();
            Check(dups.Count == 2 && dups.All(a => a.Kind == "refused" && a.Why == "two folders share id dup-x") && dups[0].Folder == "y-dup",
                "addons: two folders with one id are both refused (S259L-1), listed in folder order");
            Throws<InvalidOperationException>(() => Addons.SetEnabled(save, "dup-x", true), "addons: a shared id can't be turned on");
            Check(why("readme.txt") == null, "addons: files at the top are not folders");
            AddonNameParityTests(tmp);

            // enabled.json that isn't a list of ids: every addon off.
            File.WriteAllText(Path.Combine(root, "enabled.json"), "{\"look-a\": true}");
            var off = Addons.Scan(save);
            Check(off.EnabledUnreadable && off.List.All(a => !a.Enabled), "addons: enabled.json that isn't a list turns everything off");
            File.WriteAllText(Path.Combine(root, "enabled.json"), "[\"look-a\"," + new string(' ', 70000) + "]");
            Check(Addons.Scan(save).EnabledUnreadable, "addons: enabled.json over 64 KB isn't read");
            File.WriteAllText(Path.Combine(root, "enabled.json"), new string('[', 5000) + new string(']', 5000));
            Check(Addons.Scan(save).EnabledUnreadable, "addons: nested enabled.json is unreadable (T5), not a crash");

            // Links: the launcher never enters one (a stand-in plays the link here).
            Func<FileSystemInfo, bool> pretend = f => f.Name.StartsWith("pretend-link", StringComparison.Ordinal);
            put(addon("p-link", "link-p", "Link", "1.0.0"), "pretend-link/x.lua");
            put(addon("q-linkmod", "link-q", "Link mod", "1.0.0"), "img/x.png");
            Directory.CreateDirectory(Path.Combine(root, "pretend-link-folder"));
            var lr = Addons.Scan(save, null, pretend);
            var lp = lr.List.First(a => a.Id == "link-p");
            Check(lp.Kind == "unchecked" && lp.Why.Contains("link"), "addons: an addon holding a link is not checked");
            Check(lr.Others.Any(o => o.Folder == "pretend-link-folder" && o.Why.Contains("link")), "addons: a link at the top is not looked into");
            Func<FileSystemInfo, bool> modLink = f => f.Name == "img" && f.FullName.Contains("q-linkmod");
            Check(Addons.Scan(save, null, modLink).List.First(a => a.Id == "link-q").Kind == "unchecked", "addons: a linked folder's files are never listed");
            Check(Addons.Scan(save, null, f => f is DirectoryInfo && f.Name == Addons.RootName).Note.Contains("link"), "addons: a linked rally-addons is not read");
            var ml = Addons.Scan(save, null, f => f is DirectoryInfo && f.Name == "Mod").List.First(a => a.Id == "mod-d");
            Check(ml.Kind == "refused" && ml.Why == "it changes the co-op mod", "addons: a linked Mod/ folder is still refused by its name");

            // The caps, with small limits so the test makes no big files.
            File.WriteAllBytes(Path.Combine(root, "enabled.json"), E2(save, "rules-b", "rules-c", "look-a"));
            var lim = new Addons.Limits { MaxRules = 1 };
            var cr = Addons.Scan(save, lim);
            Check(cr.List.First(a => a.Id == "rules-b").Kind == "rules" && cr.List.First(a => a.Id == "rules-c").Why == "more than 1 Rules addons", "addons: the Rules cap keeps the lowest id");
            // rules-b@1.2.3#xxxxxxxx is 22; with a comma rules-c@0.1.0#xxxxxxxx makes 45.
            cr = Addons.Scan(save, new Addons.Limits { MaxALen = 44 });
            Check(cr.List.First(a => a.Id == "rules-b").Kind == "rules" && cr.List.First(a => a.Id == "rules-c").Why == "the Rules list is too long", "addons: the a field stays within MAX_A_LEN");
            Check(Addons.Scan(save, new Addons.Limits { MaxALen = 45 }).List.First(a => a.Id == "rules-c").Kind == "rules", "addons: exactly MAX_A_LEN fits");
            // b-rules holds addon.json (69 bytes) + addon.lua (1); c-rules addon.json + 1.
            long bJson = new FileInfo(Path.Combine(root, "b-rules", "addon.json")).Length;
            cr = Addons.Scan(save, new Addons.Limits { MaxHashBytes = bJson });
            Check(cr.List.First(a => a.Id == "rules-b").Why == "too big to check", "addons: a Rules addon over the size cap is refused");
            Check(cr.List.First(a => a.Id == "look-a").Kind == "look", "addons: Look addons have no size cap");
            cr = Addons.Scan(save, new Addons.Limits { MaxSessionHashBytes = bJson + 1 + 5 });
            Check(cr.List.First(a => a.Id == "rules-b").Kind == "rules" && cr.List.First(a => a.Id == "rules-c").Why == "the addons together are too big to check", "addons: the budget across addons");
            Check(Addons.Scan(save, new Addons.Limits { MaxFiles = 2 }).List.First(a => a.Id == "look-a").Why == "too many files", "addons: the file cap");
            // C1: past a cap in rally-addons nothing is listed and nothing can go on; at the cap is fine.
            int items = Directory.GetFileSystemEntries(root).Length, dirs = Directory.GetDirectories(root).Length;
            var capped = Addons.Scan(save, new Addons.Limits { MaxFolders = dirs - 1 });
            Check(capped.Capped && capped.List.Count == 0 && capped.Others.Count == 0 && capped.Note.Contains("folders, so every addon is off"), "C1: one folder past the folder cap: every addon off");
            Check(!Addons.Scan(save, new Addons.Limits { MaxFolders = dirs }).Capped, "C1: exactly the folder cap is fine");
            capped = Addons.Scan(save, new Addons.Limits { MaxEntries = items - 1 });
            Check(capped.Capped && capped.List.Count == 0 && capped.Note.Contains("items, so every addon is off"), "C1: one item past the entry cap: every addon off");
            var atCap = Addons.Scan(save, new Addons.Limits { MaxEntries = items });
            Check(!atCap.Capped && atCap.List.Any(a => a.Id == "look-a"), "C1: exactly the entry cap is fine");
            Throws<InvalidOperationException>(() => Addons.SetEnabled(save, "look-a", true, new Addons.Limits { MaxFolders = dirs - 1 }), "C1: nothing can go on past a cap");
            // The per-addon entry cap, in a folder small enough to stay under the root's.
            string small = Path.Combine(tmp, "addons-small", "save");
            string sa = Path.Combine(small, Addons.RootName, "a");
            Directory.CreateDirectory(Path.Combine(sa, "img"));
            File.WriteAllText(Path.Combine(sa, "addon.json"), "{\"id\": \"a\", \"name\": \"A\", \"version\": \"1.0.0\"}");
            File.WriteAllText(Path.Combine(sa, "img", "x.png"), "x");
            File.WriteAllText(Path.Combine(sa, "img", "y.png"), "x");
            Check(Addons.Scan(small, new Addons.Limits { MaxEntries = 3 }).List.First().Why == "too many folder entries", "addons: the per-addon entry cap");
            Check(Addons.Scan(small, new Addons.Limits { MaxEntries = 4 }).List.First().Kind == "look", "addons: exactly the per-addon entry cap is fine");

            // O4: only plain ASCII folder names, 1-64 bytes, are looked at; the rest are refused unread.
            string o4 = Path.Combine(tmp, "addons-o4", "save"), o4r = Path.Combine(o4, Addons.RootName);
            var badNames = new[] { "\u00e9t\u00e9", "a b", "\U0001F600", "\uFF33kin", "a+b", new string('a', 65) };
            foreach (var n in badNames.Concat(new[] { new string('b', 64), "Ok.Name_1-x" }))
            {
                Directory.CreateDirectory(Path.Combine(o4r, n));
                File.WriteAllText(Path.Combine(o4r, n, "addon.json"), "{\"id\": \"" + (n.Length == 64 ? "long" : "skin") + "\", \"name\": \"S\", \"version\": \"1.0.0\"}");
                File.WriteAllText(Path.Combine(o4r, n, "addon.lua"), "x");
            }
            var o4s = Addons.Scan(o4);
            Check(badNames.All(n => o4s.Others.Any(o => o.Folder == n && o.Why == "its folder name isn't plain ASCII")), "O4: non-ASCII, spaces, other signs and 65 bytes are refused");
            Check(string.Join(",", o4s.List.Select(a => a.Id + " in " + a.Folder + ": " + a.Kind)) == "long in " + new string('b', 64) + ": rules,skin in Ok.Name_1-x: rules",
                "O4: 64 bytes of A-Z a-z 0-9 . _ - are looked at; a refused name never counts toward D");
            Check(Addons.Scan(o4, new Addons.Limits { MaxFolders = badNames.Length + 1 }).Capped, "O4/C1: refused names still count as folders");

            AddonSwitchTests(tmp);
            AddonPinTests(tmp);
            AddonImportTests(tmp);

            DecoderTests();

            // Classify edge cases, as the mod's pattern reads them.
            string w;
            Check(Addons.Classify(new[] { "addon.json", "x/Y.Png" }, out w) == "look", "classify: extension in any case");
            Check(Addons.Classify(new[] { "addon.json", "x/y." }, out w) == "refused" && w == "a file or folder name add-ons can't use", "classify: a name ending in a dot is refused (SEC8)");
            Check(Addons.Classify(new[] { "addon.json", "addon.lua" }, out w) == "rules", "classify: addon.lua alone is Rules");
            Check(Addons.Classify(new[] { "Addon.json" }, out w) == "refused", "classify: top-level names are exact");
            Check(Addons.Classify(new[] { "MOD/x.png" }, out w) == "refused" && w == "it changes the co-op mod", "classify: MOD/ refused");
            // T3's order and words: SEC8 names, then case-only twins, then SEC10 types.
            foreach (var bad in new[] { "kr1/CON.lua", "kr1/nul.txt", "kr1/com1", "img/.x.png", "a b/x.png", "kr1/\u00e9.lua", "kr1/" + new string('a', 252) + ".lua" })
                Check(Addons.Classify(new[] { "addon.json", bad }, out w) == "refused" && w == "a file or folder name add-ons can't use", "classify: SEC8 refuses " + (bad.Length > 30 ? "a 260-byte name" : bad));
            Check(Addons.Classify(new[] { "addon.json", "img/A.png", "img/a.png" }, out w) == "refused" && w == "two files differ only in letter case", "classify: case-only twins refused");
            foreach (var bad in new[] { "lib/x.dll", "x/y", "bin/a.exe", "img/a.b/file" })
                Check(Addons.Classify(new[] { "addon.json", bad }, out w) == "refused" && w == "a file type add-ons can't hold", "classify: SEC10 refuses " + bad);
            Check(Addons.Classify(new[] { "addon.json", "kr1/con-test.lua", "kr1/console.txt", "d/a.CSV", "f/b.Fbin" }, out w) == "rules", "classify: allowed names and types");
            Check(Addons.Classify(new[] { "addon.json", "img/x.png", "f/a.TTF" }, out w) == "look", "classify: Look types only is Look");
            Check(Addons.Classify(new[] { "addon.json", "kr1/CON.lua", "lib/x.dll" }, out w) == "refused" && w == "a file or folder name add-ons can't use", "classify: per file, names before types");
        }

        // F2 parity with the game (TASK-565). The first nine names and the bad UTF-8 row are
        // tests/lua/coop/test_t259_addons.lua section S (TASK-563 part B), same verdicts; keep the
        // two lists in step. The rest cover every other range TASK-563 B newly refuses (review
        // note 1) and the edges of each refuse class.
        static void AddonNameParityTests(string tmp)
        {
            string save = Path.Combine(tmp, "addons-names", "save"), root = Path.Combine(save, Addons.RootName);
            var rows = new List<Tuple<string, string, bool>> {
                // test_t259_addons.lua S_ROWS
                Tuple.Create("emoji plus U+FE0F", "Heart \u2764\uFE0F", false),
                Tuple.Create("U+2028 line separator", "A\u2028B", false),
                Tuple.Create("spaces only", "   ", false),
                Tuple.Create("three combining marks", "e\u0301\u0301\u0301", false),
                Tuple.Create("[unknown]", "[unknown]", false),
                Tuple.Create("U+3164 Hangul filler", "A\u3164", false),
                Tuple.Create("leading and trailing spaces", " Pack ", true),
                Tuple.Create("two combining marks", "e\u0301\u0301", true),
                Tuple.Create("emoji without a selector", "Heart \u2764", true),
                // The other newly refused ranges and the class edges.
                Tuple.Create("U+2029 paragraph separator", "A\u2029B", false),
                Tuple.Create("U+115F Hangul choseong filler", "A\u115FB", false),
                Tuple.Create("U+1160 Hangul jungseong filler", "A\u1160B", false),
                Tuple.Create("U+FFA0 halfwidth Hangul filler", "A\uFFA0B", false),
                Tuple.Create("U+FE00 variation selector 1", "A\uFE00B", false),
                Tuple.Create("U+202A (old range, still refused)", "A\u202AB", false),
                Tuple.Create("DEL", "A\u007FB", false),
                Tuple.Create("NBSP only", "\u00A0\u00A0", false),
                Tuple.Create("U+3000 only", "\u3000", false),
                Tuple.Create("U+2000 and U+200A only", " \u2000\u200A", false),
                Tuple.Create("NBSP between letters", "A\u00A0B", true),
                Tuple.Create("U+200A between letters", "A\u200AB", true),
                Tuple.Create("U+FE10 just past the selectors", "A\uFE10B", true),
                Tuple.Create("marks broken by a letter", "e\u0301\u0301a\u0301\u0301", true),
                Tuple.Create("[unknown] with more after it", "[unknown]x", true),
                // TASK-595 (name_filter after TASK-594): the 7 new drop ranges, ends and neighbours.
                Tuple.Create("U+1680 Ogham space mark", "A\u1680B", false),
                Tuple.Create("U+1680 alone", "\u1680", false),
                Tuple.Create("U+167F and U+1681 kept", "A\u167F\u1681", true),
                Tuple.Create("U+17B4 Khmer inherent vowel", "A\u17B4B", false),
                Tuple.Create("U+17B5 Khmer inherent vowel", "A\u17B5B", false),
                Tuple.Create("U+17B3 and U+17B6 kept", "A\u17B3\u17B6", true),
                Tuple.Create("U+180B Mongolian FVS1", "A\u180BB", false),
                Tuple.Create("U+180D Mongolian FVS3", "A\u180DB", false),
                Tuple.Create("U+180A kept", "A\u180AB", true),
                Tuple.Create("U+205F medium math space", "A\u205FB", false),
                Tuple.Create("U+205F alone", "\u205F", false),
                Tuple.Create("U+205E kept", "A\u205EB", true),
                Tuple.Create("U+2800 Braille blank", "A\u2800B", false),
                Tuple.Create("5 Braille blanks", "\u2800\u2800\u2800\u2800\u2800", false),
                Tuple.Create("U+27FF and U+2801 kept", "A\u27FF\u2801", true),
                Tuple.Create("U+FFFC object replacement", "A\uFFFCB", false),
                Tuple.Create("U+FFFD kept", "A\uFFFDB", true),
                Tuple.Create("U+1D173 musical begin beam", "A\U0001D173B", false),
                Tuple.Create("U+1D17A musical end phrase", "A\U0001D17AB", false),
                Tuple.Create("U+1D172 and U+1D17B kept", "A\U0001D172\U0001D17B", true),
                // Mark runs: all 5 blocks count together, more than 2 in a row is refused.
                Tuple.Create("U+0300 block x3", "e\u0300\u036F\u0300", false),
                Tuple.Create("U+1AB0 block x3", "a\u1AB0\u1AFF\u1AB0", false),
                Tuple.Create("U+1DC0 block x3", "a\u1DC0\u1DC0\u1DC0", false),
                Tuple.Create("U+1DFF block end x3", "a\u1DFF\u1DFF\u1DFF", false),
                Tuple.Create("U+20D0 block x3", "a\u20D0\u20FF\u20D0", false),
                Tuple.Create("U+FE20 block x3", "a\uFE20\uFE2F\uFE20", false),
                Tuple.Create("mixed run U+0301 U+20D0 U+0302", "a\u0301\u20D0\u0302", false),
                Tuple.Create("mixed run U+1AB0 U+1DC0 U+FE20", "a\u1AB0\u1DC0\uFE20", false),
                Tuple.Create("mixed run of 2 kept", "a\u20D0\u1DC0", true),
                Tuple.Create("block x2 kept", "a\u1AFF\u1AB0b\uFE2F\uFE20", true),
                Tuple.Create("U+1AAF U+1B00 not marks", "a\u0301\u0301\u1AAF\u1B00", true),
                Tuple.Create("U+1DBF U+20CF U+FE1F U+FE30 not marks", "a\u0301\u0301\u1DBF\u20CF\uFE1F\uFE30", true),
                Tuple.Create("finding example (3 repeats)", "a\u0301\u0301\u200B\u0301\u0301\u200B\u0301\u0301\u200B", false),
                // Nothing but spaces and marks.
                Tuple.Create("marks alone", "\u0301\u20D0", false),
                Tuple.Create("space and marks", " \u0301\u20D0", false),
                Tuple.Create("NBSP U+3000 and a mark", "\u00A0\u3000\u1DC0", false),
                Tuple.Create("one mark on a letter", "a\uFE20", true),
                // TASK-594's honest names that must not change.
                Tuple.Create("one char", "a", true),
                Tuple.Create("Arabic", "\u0645\u0631\u062D\u0628\u0627", true),
                Tuple.Create("Hebrew", "\u05E9\u05DC\u05D5\u05DD", true),
                Tuple.Create("Vietnamese two marks", "Vie\u0323\u0302t", true),
                Tuple.Create("two mark runs split by a letter (Vietnamese)", "e\u0323\u0302e\u0323\u0302", true),
                Tuple.Create("keycap 1 U+20E3", "1\u20E3", true),
                Tuple.Create("CJK", "\u4E2D\u4E2D\u4E2D", true),
            };
            // M.MAX_FOLDERS is 64, so rows from perScan on go in a second save folder, scanned alone.
            const int perScan = 40;
            string save2 = Path.Combine(tmp, "addons-names-2", "save"), root2 = Path.Combine(save2, Addons.RootName);
            for (int i = 0; i < rows.Count; i++)
            {
                string d = Path.Combine(i < perScan ? root : root2, "n" + i.ToString("00"));
                Directory.CreateDirectory(Path.Combine(d, "img"));
                File.WriteAllText(Path.Combine(d, "addon.json"), "{\"id\": \"n-" + i + "\", \"name\": \"" + rows[i].Item2 + "\", \"version\": \"1.0.0\"}", new UTF8Encoding(false));
                File.WriteAllText(Path.Combine(d, "img", "x.png"), "x");
            }
            // test_t259_addons.lua S_TEXT: bad UTF-8 in another value.
            string textDir = Path.Combine(root, "t-text");
            Directory.CreateDirectory(Path.Combine(textDir, "img"));
            File.WriteAllBytes(Path.Combine(textDir, "addon.json"), Encoding.GetEncoding(28591).GetBytes("{\"id\": \"t-text\", \"name\": \"T\", \"version\": \"1.0.0\", \"author\": \"x\xff\"}"));
            File.WriteAllText(Path.Combine(textDir, "img", "x.png"), "x");
            // S563B-1: Y is turned on, and a second folder with Y's id has a name the game refuses.
            // addons.lua's scan skips a folder look_at returns nil for before counting twins, so
            // the game runs Y; the launcher must show Y on and not "two folders share id".
            string yDir = Path.Combine(root, "y-ok"), zDir = Path.Combine(root, "z-badname");
            foreach (var p in new[] { Tuple.Create(yDir, "Y"), Tuple.Create(zDir, "Heart \u2764\uFE0F") })
            {
                Directory.CreateDirectory(Path.Combine(p.Item1, "img"));
                File.WriteAllText(Path.Combine(p.Item1, "addon.json"), "{\"id\": \"dup-y\", \"name\": \"" + p.Item2 + "\", \"version\": \"1.0.0\"}", new UTF8Encoding(false));
                File.WriteAllText(Path.Combine(p.Item1, "img", "x.png"), "x");
            }
            File.WriteAllBytes(Path.Combine(root, "enabled.json"), E2(save, "dup-y"));

            var r = Addons.Scan(save);
            var r2 = Addons.Scan(save2);
            Check(!r.Capped && !r2.Capped, "F2 parity: both name folders stay under the caps");
            for (int i = 0; i < rows.Count; i++)
            {
                var ri = i < perScan ? r : r2;
                var a = ri.List.FirstOrDefault(x => x.Id == "n-" + i);
                bool notAddon = ri.Others.Any(o => o.Folder == "n" + i.ToString("00") && o.Why == "not an addon (no valid addon.json)");
                Check(rows[i].Item3 ? a != null && a.Name == rows[i].Item2 && !notAddon : a == null && notAddon,
                    "F2 parity " + rows[i].Item1 + (rows[i].Item3 ? ": reads" : ": not an addon"));
            }
            Check(!r.List.Any(x => x.Id == "t-text") && r.Others.Any(o => o.Folder == "t-text"), "T parity bad UTF-8 in another value: not an addon");
            var ys = r.List.Where(x => x.Id == "dup-y").ToList();
            Check(ys.Count == 1 && ys[0].Folder == "y-ok" && ys[0].Kind == "look" && ys[0].Enabled && ys[0].Why == null && ys[0].Pin != null
                && r.Others.Any(o => o.Folder == "z-badname" && o.Why == "not an addon (no valid addon.json)"),
                "S563B-1: Y on plus a same-id folder with a refused name: Y is on, as the game runs it");
        }

        // An E2 enabled.json turning these ids on as their files are now (raw kind and pin;
        // tested "0"). An id the folder lacks, or one that can't go on, gets a zero pin.
        internal static byte[] E2(string save, params string[] ids)
        {
            var r = Addons.Scan(save, null, null, true, false);
            return Addons.EntriesBytes(ids.Select(id =>
            {
                var a = r.List.FirstOrDefault(x => x.Id == id && (x.Kind == "look" || x.Kind == "rules") && x.Pin != null);
                return new Addons.Consent { Id = id, Kind = a == null ? "rules" : a.Kind, Pin = a == null ? new string('0', 64) : a.Pin, Tested = "0" };
            }).ToList());
        }

        // The switch: only enabled.json changes, atomically, and the result is what the scan reads.
        static void AddonSwitchTests(string tmp)
        {
            string save = Path.Combine(tmp, "addons-switch", "save"), root = Path.Combine(save, Addons.RootName);
            Action<string, string, string> addon = (id, rel, version) =>
            {
                string d = Path.Combine(root, "f-" + id);
                Directory.CreateDirectory(Path.Combine(d, "img"));
                File.WriteAllText(Path.Combine(d, "addon.json"), "{\"id\": \"" + id + "\", \"name\": \"N " + id + "\", \"version\": \"" + version + "\"}");
                File.WriteAllText(Path.Combine(d, rel.Replace('/', '\\')), "x");
            };
            addon("look-a", "img/x.png", "1.0.0");
            addon("rules-b", "addon.lua", "1.2.3");
            addon("mod-d", "main.lua", "1.0.0");
            string en = Path.Combine(root, "enabled.json");
            Func<string> bytes = () => File.Exists(en) ? File.ReadAllText(en) : null;
            Func<bool> noTemp = () => Directory.GetFiles(root, "*.tmp").Length == 0;
            Func<string, bool> on = id => Addons.Scan(save).List.First(a => a.Id == id).Enabled;

            // E2 entries as Rally writes them: one line, keys in this order, plus LF.
            Func<string, string, string, string> ent = (id, kind, pin) => "{\"id\": \"" + id + "\", \"kind\": \"" + kind + "\", \"pin\": \"" + pin + "\", \"tested\": \"0\"}";
            Func<string[], string> file = es => "[" + string.Join(", ", es) + "]\n";
            string pinA = Addons.Scan(save).List.First(a => a.Id == "look-a").Pin;
            string eA = ent("look-a", "look", pinA);

            var before = TreeState(save);
            Addons.SetEnabled(save, "look-a", true);
            Check(bytes() == file(new[] { eA }) && on("look-a") && noTemp(), "switch: a new enabled.json, one E2 entry, no temp left");
            var after = TreeState(save);
            // rally-addons' own write time moves when a file appears in it; everything else is identical.
            Func<List<string>, IEnumerable<string>> rest = t => t.Where(x => !x.StartsWith(en + "|") && !x.StartsWith(root + "|"));
            Check(after.Count == before.Count + 1 && after.Any(x => x.StartsWith(en + "|")) && rest(after).SequenceEqual(rest(before)), "switch: only enabled.json is added; nothing else changes");
            // SEC3: a Rules addon needs the pin of its files as they are now.
            Throws<InvalidOperationException>(() => Addons.SetEnabled(save, "rules-b", true), "SEC3: no consent pin, a Rules addon stays off");
            Throws<InvalidOperationException>(() => Addons.SetEnabled(save, "rules-b", true, null, null, new string('0', 64)), "SEC3: a pin that isn't the files' stays off");
            Check(bytes() == file(new[] { eA }), "SEC3: ... and nothing was written");
            string pinB = Addons.Scan(save).List.First(a => a.Id == "rules-b").Pin;
            string eB = ent("rules-b", "rules", pinB);
            Addons.SetEnabled(save, "rules-b", true, null, null, pinB);
            Check(bytes() == file(new[] { eA, eB }), "switch: entries kept in order, the new one last");
            var sb = Addons.Scan(save).List.First(a => a.Id == "rules-b");
            Check(sb.Kind == "rules" && sb.Pin == pinB && !sb.Reconsent, "SEC4: the written entry is accepted as the game reads it");
            Addons.SetEnabled(save, "look-a", false);
            Check(bytes() == file(new[] { eB }) && !on("look-a") && on("rules-b") && noTemp(), "switch: off removes the entry");
            Addons.SetEnabled(save, "look-a", false);
            Check(bytes() == file(new[] { eB }), "switch: off twice is no change");
            Throws<InvalidOperationException>(() => Addons.SetEnabled(save, "mod-d", true), "switch: a refused addon can't go on");
            Throws<InvalidOperationException>(() => Addons.SetEnabled(save, "nope", true), "switch: an id not in the folder is refused");
            Check(bytes() == file(new[] { eB }) && noTemp(), "switch: a refused switch writes nothing");
            string eGone = ent("zz-gone", "look", new string('1', 64)), eD = ent("mod-d", "rules", new string('2', 64));
            File.WriteAllText(en, file(new[] { eGone, eB, eD }));
            Addons.SetEnabled(save, "mod-d", false);
            Check(bytes() == file(new[] { eGone, eB }), "switch: other entries kept as they are, in order; a refused one can go off");

            // SEC4: Look to Rules. A Look addon that gains a .lua is refused until asked again.
            Addons.SetEnabled(save, "look-a", true);
            File.WriteAllText(Path.Combine(root, "f-look-a", "img", "y.lua"), "x");
            var fa = Addons.Scan(save).List.First(a => a.Id == "look-a");
            Check(fa.Enabled && fa.Kind == "refused" && fa.Why == "its kind changed since it was turned on" && fa.Reconsent && fa.RawKind == "rules" && fa.Pin != null,
                "SEC4: Look to Rules is refused, to be asked again with its pin as it is now");
            Throws<InvalidOperationException>(() => Addons.SetEnabled(save, "look-a", true), "SEC4: ... and Rules now needs the consent pin");
            Addons.SetEnabled(save, "look-a", true, null, null, fa.Pin);
            Check(bytes() == file(new[] { eGone, eB, ent("look-a", "rules", fa.Pin) }), "SEC4: asking again replaces its entry with the new kind and pin");
            Check(Addons.Scan(save).List.First(a => a.Id == "look-a").Kind == "rules", "SEC4: ... which the scan accepts");
            File.Delete(Path.Combine(root, "f-look-a", "img", "y.lua"));   // this test's own file
            Check(Addons.Scan(save).List.First(a => a.Id == "look-a").Why == "its kind changed since it was turned on", "SEC4: Rules back to Look is a change too");
            Addons.SetEnabled(save, "look-a", true);
            Check(bytes() == file(new[] { eGone, eB, eA }), "SEC4: Look again needs no pin");
            // Changed files, and the game's order: the MZ check comes before the pin compare.
            File.WriteAllText(Path.Combine(root, "f-rules-b", "addon.lua"), "y");
            var fb = Addons.Scan(save).List.First(a => a.Id == "rules-b");
            Check(fb.Kind == "refused" && fb.Why == "its files changed since it was turned on" && fb.Reconsent && fb.Pin != pinB, "SEC4: changed files are refused, to be asked again");
            File.WriteAllText(Path.Combine(root, "f-rules-b", "addon.lua"), "x");
            File.WriteAllBytes(Path.Combine(root, "f-look-a", "img", "m.png"), new byte[] { (byte)'M', (byte)'Z', 1 });
            var fm = Addons.Scan(save).List.First(a => a.Id == "look-a");
            Check(fm.Kind == "refused" && fm.Why == "it holds a program file" && !fm.Reconsent, "MZ: refused before the pin compare, and not asked again");
            File.Delete(Path.Combine(root, "f-look-a", "img", "m.png"));
            Check(Addons.Scan(save).List.First(a => a.Id == "rules-b").Kind == "rules", "SEC4: the same files again are accepted");
            // tested comes from the entry, as the game reads it.
            File.WriteAllText(en, file(new[] { eB.Replace("\"tested\": \"0\"", "\"tested\": \"1\"") }));
            Check(!Addons.Scan(save).List.First(a => a.Id == "rules-b").Tested, "S314R-1: tested \"1\" written by hand doesn't show Tested");
            AddonPin.TestedOverride = new[] { new[] { "rules-b", pinB } };
            try
            {
                File.WriteAllText(en, file(new[] { eB }));
                Check(Addons.Scan(save).List.First(a => a.Id == "rules-b").Tested, "S314R-1: an enabled addon on the Tested list shows Tested, whatever the entry says");
            }
            finally { AddonPin.TestedOverride = null; }

            // E2: a bad entry anywhere makes the whole file unreadable; Rally leaves it alone.
            foreach (var t in new[] { "[\"rules-b\"]", file(new[] { eB, eB }), file(new[] { eB, eA.Replace("look", "skin") }), file(new[] { eB.Replace("\"0\"", "\"yes\"") }),
                file(new[] { eB.Replace("}", ", \"x\": \"y\"}") }), file(new[] { eB.Replace(pinB, pinB.ToUpperInvariant()) }), file(new[] { eB.Replace(pinB, pinB.Substring(1)) }),
                file(new[] { eB.Replace(", \"tested\": \"0\"", "") }), "[{}]" })
            {
                File.WriteAllText(en, t);
                var u = Addons.Scan(save);
                Check(u.EnabledUnreadable && u.List.All(a => !a.Enabled), "E2: unreadable, every addon off: " + t.Trim());
                Throws<InvalidOperationException>(() => Addons.SetEnabled(save, "look-a", true), "E2: ... and left alone");
                Check(bytes() == t && noTemp(), "E2: ... byte for byte");
            }
            File.WriteAllText(en, "[\"rules-b\", 7]");
            Throws<InvalidOperationException>(() => Addons.SetEnabled(save, "look-a", true), "switch: an unreadable enabled.json (a number, rule T5) is left alone");
            Check(bytes() == "[\"rules-b\", 7]" && noTemp(), "switch: ... byte for byte");
            File.WriteAllText(en, "{\"look-a\": true}");
            Throws<InvalidOperationException>(() => Addons.SetEnabled(save, "look-a", true), "switch: an enabled.json that isn't a list is left alone");
            Check(bytes() == "{\"look-a\": true}" && noTemp(), "switch: ... byte for byte");
            File.WriteAllText(en, "[]");
            Throws<InvalidOperationException>(() => Addons.SetEnabled(save, "look-a", true, null, f => f.Name == Addons.RootName), "switch: a linked rally-addons is refused");
            Throws<InvalidOperationException>(() => Addons.SetEnabled(save, "look-a", true, null, f => f.Name == "enabled.json"), "switch: a linked enabled.json is refused");
            Throws<InvalidOperationException>(() => Addons.SetEnabled(save, "look-a", true, null, f => f.Name == "save"), "switch: a linked save folder is refused");
            Check(bytes() == "[]" && noTemp(), "switch: refused links write nothing");
            using (new FileStream(en, FileMode.Open, FileAccess.Read, FileShare.None))
                Throws<InvalidOperationException>(() => Addons.SetEnabled(save, "look-a", true), "switch: a locked enabled.json fails cleanly");
            Check(bytes() == "[]" && noTemp(), "switch: a failed write leaves the old file and no temp");
            Throws<InvalidOperationException>(() => Addons.SetEnabled(Path.Combine(tmp, "addons-switch", "none"), "look-a", true), "switch: no rally-addons folder, nothing made");
            Check(!Directory.Exists(Path.Combine(tmp, "addons-switch", "none")), "switch: ... and no folder created");
        }

        // --addons-cli list|set <save folder> [<id> on|off], for tests/cross_check.py: the launcher's
        // reading and writing next to the mod's own addons.lua. Temp folder only.
        static int AddonsCli(string[] args)
        {
            Console.OutputEncoding = new UTF8Encoding(false);   // names and folders are UTF-8 for the Python side
            if (args.Length < 3) { Console.WriteLine("ERROR: usage: --addons-cli list|set <save> [<id> on|off]"); return 2; }
            string save = Path.GetFullPath(args[2]);
            if (!save.StartsWith(Path.GetFullPath(Path.GetTempPath()), StringComparison.OrdinalIgnoreCase)) { Console.WriteLine("ERROR: --addons-cli only works under the temp folder"); return 3; }
            try
            {
                // The test tool stands in for the consent screen: it sends the pin the list shows,
                // as the page does after the player says yes (SEC3).
                if (args[1] == "set" && args.Length == 5)
                {
                    var shown = Addons.Scan(save).List.FirstOrDefault(a => a.Id == args[3]);
                    Addons.SetEnabled(save, args[3], args[4] == "on", null, null, shown == null ? null : shown.Pin);
                }
                // import-scripts <save> <file>...: a script import (S3), for cross_check to run
                // the addon.lua Rally writes in the game's lua51.dll. Temp files only.
                else if (args[1] == "import-scripts" && args.Length >= 4)
                {
                    var picked = args.Skip(3).Select(Path.GetFullPath).ToArray();
                    if (picked.Any(p => !p.StartsWith(Path.GetFullPath(Path.GetTempPath()), StringComparison.OrdinalIgnoreCase))) { Console.WriteLine("ERROR: temp files only"); return 3; }
                    var rep = AddonImport.FromScripts(picked, save, null);
                    Console.WriteLine("{\"id\": \"" + rep.Id + "\"}");
                    return 0;
                }
                else if (args[1] != "list") { Console.WriteLine("ERROR: unknown op"); return 2; }
            }
            catch (InvalidOperationException ex) { Console.WriteLine("ERROR: " + ex.Message); return 1; }
            var r = Addons.Scan(save);
            var on = r.List.Where(a => a.Enabled).Select(a => "\"" + a.Id + "\"");
            // One JSON line: the flags and every listed addon with every field, in list order.
            Func<string, string> js = x => x == null ? "null" : "\"" + x.Replace("\\", "\\\\").Replace("\"", "\\\"") + "\"";
            var rows = r.List.Select(a => "{\"id\": " + js(a.Id) + ", \"name\": " + js(a.Name) + ", \"version\": " + js(a.Version) + ", \"folder\": " + js(a.Folder) +
                ", \"enabled\": " + (a.Enabled ? "true" : "false") + ", \"kind\": " + js(a.Kind) + ", \"why\": " + js(a.Why) +
                ", \"rawkind\": " + js(a.RawKind) + ", \"pin\": " + js(a.Pin) + ", \"tested\": " + (a.Tested ? "true" : "false") + ", \"reconsent\": " + (a.Reconsent ? "true" : "false") +
                ", \"entrytested\": " + js(a.Consent == null ? null : a.Consent.Tested) + "}");
            var others = r.Others.Select(o => "{\"folder\": " + js(o.Folder) + ", \"why\": " + js(o.Why) + "}");
            Console.WriteLine("{\"unreadable\": " + (r.EnabledUnreadable ? "true" : "false") + ", \"capped\": " + (r.Capped ? "true" : "false") + ", \"note\": " + js(r.Note) +
                ", \"on\": [" + string.Join(", ", on) + "], \"list\": [" + string.Join(", ", rows) + "], \"others\": [" + string.Join(", ", others) + "]}");
            return 0;
        }

        // The shared rules T, F2 and E on their own (cross_check runs the same shapes against the
        // mod's scan). Strings are written as Latin-1 so each char is one byte of the file.
        static void DecoderTests()
        {
            var lim = new Addons.Limits();
            var latin1 = Encoding.GetEncoding(28591);
            Func<string, bool, object> json = (t, obj) => Addons.StrictJson(latin1.GetBytes(t), obj, lim);
            const string ok = "{\"id\": \"t\", \"name\": \"T\", \"version\": \"1.0.0\"}";
            Check(json(ok, true) is Dictionary<string, string>, "T5: a plain manifest reads");
            var extra = json("\r\n\t {\r\n \"id\" : \"t\" ,\n\"name\":\"T\", \"version\":\"1.0.0\", \"author\": \"x y\"}\r\n ", true) as Dictionary<string, string>;
            Check(extra != null && extra["id"] == "t" && extra["author"] == "x y", "T5/T6: whitespace and an extra string key read");
            Check(json("{ }", true) is Dictionary<string, string> && json(" [ ] ", false) is List<Dictionary<string, string>>, "T5: empty object and list read");
            var bad = new Dictionary<string, string> {
                { "backslash escape", "{\"id\": \"t\", \"name\": \"T\\\"x\", \"version\": \"1.0.0\"}" },
                { "backslash u", "{\"id\": \"\\u00e9skin\", \"name\": \"S\", \"version\": \"1.0.0\"}" },
                { "BOM", "\xef\xbb\xbf" + ok }, { "invalid byte", ok.Replace("\"T\"", "\"T\xff\"") },
                { "overlong", ok.Replace("\"T\"", "\"T\xc0\xaf\"") }, { "surrogate", ok.Replace("\"T\"", "\"T\xed\xa0\x80\"") },
                { "cut sequence", ok.Replace("\"T\"", "\"T\xe2\x80\"") }, { "trailing text", ok + " x" }, { "second value", ok + "," + ok },
                { "trailing comma", ok.Replace("}", ",}") }, { "number value", ok.Replace("}", ", \"n\": 1}") },
                { "null value", ok.Replace("}", ", \"n\": null}") }, { "nested value", ok.Replace("}", ", \"n\": {}}") },
                { "single quotes", "{'id': 't', 'name': 'T', 'version': '1.0.0'}" }, { "unquoted keys", "{id: \"t\", name: \"T\", version: \"1.0.0\"}" },
                { "raw tab in a string", ok.Replace("\"T\"", "\"T\tx\"") }, { "duplicate key", "{\"id\": \"x\", " + ok.Substring(1) },
                { "vertical tab as space", "\v" + ok }, { "form feed as space", "\f" + ok }, { "array", "[\"t\"]" }, { "empty", "" }, { "only space", " " },
                { "unterminated", "{\"id\": \"t}" },
            };
            foreach (var kv in bad) Check(json(kv.Value, true) == null, "T: " + kv.Key + " is unreadable");
            Check(json("{\"a\": \"\xc3\xa9\xf0\x9f\x98\x80\"}", true) is Dictionary<string, string>, "T2: other UTF-8 reads");
            var list = json(" [ {\"id\": \"t\"} ,{ \"id\":\"other\" }]\r\n", false) as List<Dictionary<string, string>>;
            Check(list != null && string.Join(",", list.Select(o => o["id"])) == "t,other", "T5: a plain enabled list of objects reads");
            foreach (var e in new[] { "[\"t\"]", "[{\"id\": \"t\"}] x", "[{\"id\": \"\\u0074\"}]", "[{\"id\": \"t\"},]", "[{\"id\": \"t\"}, 1]", "[{\"id\": \"t\"}, null]",
                "{\"t\": \"t\"}", "\xef\xbb\xbf[]", "[{'id': 't'}]", "[[{\"id\": \"t\"}]]", "[{\"id\": \"t\", \"id\": \"t\"}]", "[{\"id\": 1}]" })
                Check(json(e, false) == null, "E2: enabled.json " + e.Replace("\xef\xbb\xbf", "BOM") + " is unreadable");
            Check(json(new string(' ', lim.MaxJsonBytes - 2) + "[]", false) is List<Dictionary<string, string>> && json(new string(' ', lim.MaxJsonBytes - 1) + "[]", false) == null,
                "T1: 65,536 bytes read, one more is unreadable");
        }

        // TASK-314: PIN1, the SEC8 path rules, SEC10 and MZ, the Tested list.
        // PIN1 test vector, shared with the game's stub test (T3). Files, in byte order:
        //   addon.json          {"id": "pin-vector", "name": "PIN1 vector", "version": "1.0.0"}\n
        //   addon.lua           return {}\n
        //   img/a.png           89 50 4E 47 00 0A
        //   kr1/data/Tower.lua  (empty)
        const string PinVectorRules = "10db26b17316954d759fa55ba171c502a0636a8e5c03822d392d89020927fed4";
        const string PinVectorLook = "a2803454ecf51b64464a0d1702c1afe0061d7531b4a1d4379411af12d6306a40";
        // The same files plus img/B.png = 42 (WARDEN-178; T3 checks the same values).
        const string PinVectorOrderRules = "f7742248dd301a5b49f0c36bd1d9f999f34ae8d1c71bad88d4d720469a95b253";
        const string PinVectorOrderLook = "174e070b5a33f69578a551512d01359dae6fc6f5df8c9b3a702c4587eac8a466";

        static List<KeyValuePair<string, byte[]>> PinVectorFiles()
        {
            return new List<KeyValuePair<string, byte[]>> {
                new KeyValuePair<string, byte[]>("kr1/data/Tower.lua", new byte[0]),
                new KeyValuePair<string, byte[]>("addon.lua", Encoding.ASCII.GetBytes("return {}\n")),
                new KeyValuePair<string, byte[]>("img/a.png", new byte[] { 0x89, 0x50, 0x4E, 0x47, 0x00, 0x0A }),
                new KeyValuePair<string, byte[]>("addon.json", Encoding.ASCII.GetBytes("{\"id\": \"pin-vector\", \"name\": \"PIN1 vector\", \"version\": \"1.0.0\"}\n")),
            };
        }

        static void AddonPinTests(string tmp)
        {
            var lim = new Addons.Limits();
            Func<FileSystemInfo, bool> noLink = f => (f.Attributes & FileAttributes.ReparsePoint) != 0;
            Check(AddonPin.FromBytes(PinVectorFiles(), false) == PinVectorRules, "PIN1: the shared test vector (Rules)");
            Check(AddonPin.FromBytes(PinVectorFiles(), true) == PinVectorLook, "PIN1: the shared test vector (Look, names and sizes)");
            // WARDEN-178 item 2: with img/B.png (one byte 42) the byte order (B before a) differs
            // from a case-folded order, so a sort that folds case fails here.
            var ordered = PinVectorFiles();
            ordered.Add(new KeyValuePair<string, byte[]>("img/B.png", new byte[] { 0x42 }));
            Check(AddonPin.FromBytes(ordered, false) == PinVectorOrderRules, "PIN1: the byte-order vector (Rules)");
            Check(AddonPin.FromBytes(ordered, true) == PinVectorOrderLook, "PIN1: the byte-order vector (Look)");
            string odir = Path.Combine(tmp, "addons-pin-order", "o");
            foreach (var f in ordered)
            {
                string p = Path.Combine(odir, f.Key.Replace('/', '\\'));
                Directory.CreateDirectory(Path.GetDirectoryName(p));
                File.WriteAllBytes(p, f.Value);
            }
            Check(AddonPin.ForFolder(new DirectoryInfo(odir), false, lim, noLink).Pin == PinVectorOrderRules, "PIN1: the byte-order vector from disk");
            string save = Path.Combine(tmp, "addons-pin", "save"), dir = Path.Combine(save, Addons.RootName, "vec");
            foreach (var f in PinVectorFiles())
            {
                string p = Path.Combine(dir, f.Key.Replace('/', '\\'));
                Directory.CreateDirectory(Path.GetDirectoryName(p));
                File.WriteAllBytes(p, f.Value);
            }
            var pr = AddonPin.ForFolder(new DirectoryInfo(dir), false, lim, noLink);
            Check(pr.Pin == PinVectorRules && pr.Problem == null && pr.Bytes == PinVectorFiles().Sum(f => f.Value.LongLength), "PIN1: the folder on disk gives the vector");
            Check(AddonPin.ForFolder(new DirectoryInfo(dir), true, lim, noLink).Pin == PinVectorLook, "PIN1: Look on disk gives the vector");
            Check(AddonPin.ForFolder(new DirectoryInfo(dir), false, lim, f => f.Name == "img").Pin == AddonPin.Failed, "PIN1: a link fails closed");
            Check(AddonPin.ForFolder(new DirectoryInfo(dir), false, new Addons.Limits { MaxHashBytes = 10 }, noLink).Pin == AddonPin.Failed, "PIN1: past the size cap fails closed");

            // Tested (CM4): an exact SHA-256 only; 4 appended bytes are not tested.
            AddonPin.TestedOverride = new[] { new[] { "pin-vector", PinVectorRules } };
            try
            {
                var a = Addons.Scan(save).List.First(x => x.Id == "pin-vector");
                Check(a.Kind == "rules" && a.Pin == PinVectorRules && a.Tested && a.Blocked == null, "CM4: a listed pin shows Tested");
                File.AppendAllText(Path.Combine(dir, "addon.lua"), "--xy");
                var b = Addons.Scan(save).List.First(x => x.Id == "pin-vector");
                Check(b.Pin != PinVectorRules && !b.Tested, "CM4: 4 appended bytes: Not tested");
                Throws<InvalidOperationException>(() => Addons.SetEnabled(save, "pin-vector", true, null, null, PinVectorRules), "SEC3: the old pin can't turn on changed files");
                Addons.SetEnabled(save, "pin-vector", true, null, null, b.Pin);
                Check(Addons.Scan(save).List.First(x => x.Id == "pin-vector").Enabled, "SEC3: the current pin turns it on");
            }
            finally { AddonPin.TestedOverride = null; }

            // SEC10 and MZ: Rally won't turn such an addon on, Look or Rules.
            string dll = Path.Combine(save, Addons.RootName, "dll");
            Directory.CreateDirectory(Path.Combine(dll, "lib"));
            File.WriteAllText(Path.Combine(dll, "addon.json"), "{\"id\": \"has-dll\", \"name\": \"D\", \"version\": \"1.0.0\"}");
            File.WriteAllText(Path.Combine(dll, "lib", "x.dll"), "hello");
            string mz = Path.Combine(save, Addons.RootName, "mz");
            Directory.CreateDirectory(Path.Combine(mz, "img"));
            File.WriteAllText(Path.Combine(mz, "addon.json"), "{\"id\": \"has-mz\", \"name\": \"M\", \"version\": \"1.0.0\"}");
            File.WriteAllBytes(Path.Combine(mz, "img", "x.png"), new byte[] { (byte)'M', (byte)'Z', 0x90, 0 });
            var sr = Addons.Scan(save);
            var hd = sr.List.First(x => x.Id == "has-dll");
            Check(hd.Kind == "refused" && hd.Why == "a file type add-ons can't hold", "SEC10: a .dll is not an allowed type");
            var hm = sr.List.First(x => x.Id == "has-mz");
            Check(hm.Kind == "look" && hm.Blocked != null && hm.Blocked.Contains("MZ"), "SEC10: a Look file starting MZ is caught");
            Throws<InvalidOperationException>(() => Addons.SetEnabled(save, "has-dll", true, null, null, hd.Pin), "SEC10: it can't be turned on");
            Throws<InvalidOperationException>(() => Addons.SetEnabled(save, "has-mz", true), "MZ: a Look addon with a program file can't be turned on");

            // SEC8 path rules.
            int d = lim.MaxDepth;
            foreach (var bad in new[] { "../x.lua", "a/../x.lua", "./x.lua", "a//x.lua", "a:b.lua", "kr1/CON.lua", "kr1/con", "kr1/Lpt9.png", "x~1.png", ".hidden/x.lua",
                "a./x.lua", "a b/x.lua", "kr1/\u00e9.lua", "kr1/\uFF41.lua", new string('a', 256) + ".lua", string.Join("/", Enumerable.Range(0, 17).Select(i => "d")) + "/x.png" })
                Check(AddonPin.PathProblem(bad, d) != null, "SEC8: refused " + (bad.Length > 40 ? bad.Substring(0, 40) + "..." : bad));
            foreach (var ok in new[] { "kr1/data/x.lua", "Comic_Book.ttf", "a.b-c_d/e.png", "kr1/console.lua", new string('a', 251) + ".lua", string.Join("/", Enumerable.Range(0, 16).Select(i => "d")) + "/x.png" })
                Check(AddonPin.PathProblem(ok, d) == null, "SEC8: allowed " + (ok.Length > 40 ? ok.Substring(0, 40) + "..." : ok));
            Check(AddonPin.SetProblem(new[] { "addon.json", "kr1/A.lua", "kr1/a.lua" }, d) != null, "SEC8: names equal after folding are refused");
            Check(AddonPin.SetProblem(new[] { "addon.json", "kr1/a.LUA", "img/b.Png" }, d) == null, "SEC10: extensions in any case");
            Check(AddonPin.SetProblem(new[] { "addon.json", "kr1/a" }, d) != null && AddonPin.SetProblem(new[] { "addon.json", "kr1/a.json" }, d) != null, "SEC10: no extension, or .json, refused");

            // Optional: the hash time for the owner's cap question (KR_PIN_TIMING=1).
            if (Environment.GetEnvironmentVariable("KR_PIN_TIMING") == "1")
                foreach (int mb in new[] { 64, 200 })
                {
                    string big = Path.Combine(tmp, "addons-pin-time", mb.ToString());
                    Directory.CreateDirectory(Path.Combine(big, "img"));
                    File.WriteAllText(Path.Combine(big, "addon.json"), "{}");
                    var chunk = new byte[1 << 20];
                    new Random(7).NextBytes(chunk);
                    for (int i = 0; i < mb / 4; i++)
                        using (var w = File.Create(Path.Combine(big, "img", "f" + i + ".png"))) for (int k = 0; k < 4; k++) w.Write(chunk, 0, chunk.Length);
                    var sw = System.Diagnostics.Stopwatch.StartNew();
                    var t = AddonPin.ForFolder(new DirectoryInfo(big), false, new Addons.Limits { MaxHashBytes = 1L << 30 }, noLink);
                    Console.WriteLine("PIN1 timing: " + mb + " MB in " + (mb / 4) + " files: " + sw.ElapsedMilliseconds + " ms (" + t.Bytes + " bytes)");
                }
        }

        // A zip written by hand, so the tests can make every lie SEC7 refuses.
        sealed class ZEnt
        {
            public string Name; public byte[] Data; public int Method = 8; public int Flags;
            public uint? Crc; public long? Size; public string LocalName;
        }

        static byte[] MakeZip(IEnumerable<ZEnt> ents, byte[] prefix = null)
        {
            var ms = new MemoryStream();
            if (prefix != null) ms.Write(prefix, 0, prefix.Length);
            var cd = new MemoryStream();
            int n = 0;
            foreach (var e in ents)
            {
                byte[] stored = e.Data;
                if (e.Method == 8)
                {
                    var c = new MemoryStream();
                    using (var ds = new System.IO.Compression.DeflateStream(c, System.IO.Compression.CompressionMode.Compress, true)) ds.Write(e.Data, 0, e.Data.Length);
                    stored = c.ToArray();
                }
                uint crc = e.Crc ?? Crc32.Compute(e.Data);
                long size = e.Size ?? e.Data.Length;
                byte[] name = Encoding.ASCII.GetBytes(e.Name), lname = Encoding.ASCII.GetBytes(e.LocalName ?? e.Name);
                long off = ms.Position - (prefix == null ? 0 : prefix.Length);
                var lw = new BinaryWriter(ms);
                lw.Write(0x04034b50u); lw.Write((ushort)20); lw.Write((ushort)e.Flags); lw.Write((ushort)e.Method); lw.Write((ushort)0); lw.Write((ushort)0);
                lw.Write(crc); lw.Write((uint)stored.Length); lw.Write((uint)size); lw.Write((ushort)lname.Length); lw.Write((ushort)0); lw.Write(lname); lw.Write(stored);
                var cw = new BinaryWriter(cd);
                cw.Write(0x02014b50u); cw.Write((ushort)20); cw.Write((ushort)20); cw.Write((ushort)e.Flags); cw.Write((ushort)e.Method); cw.Write((ushort)0); cw.Write((ushort)0);
                cw.Write(crc); cw.Write((uint)stored.Length); cw.Write((uint)size); cw.Write((ushort)name.Length); cw.Write((ushort)0); cw.Write((ushort)0);
                cw.Write((ushort)0); cw.Write((ushort)0); cw.Write(0u); cw.Write((uint)off); cw.Write(name);
                n++;
            }
            long cdOff = ms.Position - (prefix == null ? 0 : prefix.Length);
            byte[] cdb = cd.ToArray();
            ms.Write(cdb, 0, cdb.Length);
            var ew = new BinaryWriter(ms);
            ew.Write(0x06054b50u); ew.Write((ushort)0); ew.Write((ushort)0); ew.Write((ushort)n); ew.Write((ushort)n); ew.Write((uint)cdb.Length); ew.Write((uint)cdOff); ew.Write((ushort)0);
            return ms.ToArray();
        }

        static void AddonImportTests(string tmp)
        {
            Func<string, byte[]> B = s => Encoding.ASCII.GetBytes(s);
            byte[] vanA = B("return { cost = 70 }\n"), vanB = B("return { hp = 10 }\n");
            var bs = new AddonImport.Base { Entries = new Dictionary<string, KeyValuePair<uint, long>>(StringComparer.Ordinal) {
                { "kr1/data/a.lua", new KeyValuePair<uint, long>(Crc32.Compute(vanA), vanA.Length) },
                { "kr1/data/b.lua", new KeyValuePair<uint, long>(Crc32.Compute(vanB), vanB.Length) },
                { "kr1/game_settings.lua", new KeyValuePair<uint, long>(1, 1) } } };
            string save = Path.Combine(tmp, "addons-import", "save"), root = Path.Combine(save, Addons.RootName), src = Path.Combine(tmp, "addons-import", "src");
            Directory.CreateDirectory(save);
            Directory.CreateDirectory(src);
            int nz = 0;
            Func<IEnumerable<ZEnt>, string, string> zip = (ents, ext) =>
            {
                string p = Path.Combine(src, "My Mod v" + (++nz) + "." + ext);
                File.WriteAllBytes(p, MakeZip(ents));
                return p;
            };
            Func<string[]> folders = () => Directory.Exists(root) ? Directory.GetDirectories(root).Select(Path.GetFileName).OrderBy(x => x, StringComparer.Ordinal).ToArray() : new string[0];

            // Test 1 and 10: a fake repack. Exactly the changed and added files are copied.
            var repack = new List<ZEnt> {
                new ZEnt { Name = "kr1/data/a.lua", Data = vanA },
                new ZEnt { Name = "kr1/data/b.lua", Data = B("return { hp = 99 }\n") },
                new ZEnt { Name = "kr1/data/new.png", Data = B("png"), Method = 0 },
                new ZEnt { Name = "kr1/", Data = new byte[0], Method = 0 },
                new ZEnt { Name = "version.lua", Data = B("v") }, new ZEnt { Name = "args.lua", Data = B("-repl") },
                new ZEnt { Name = "settings.lua", Data = B("s") }, new ZEnt { Name = "slot_1.lua", Data = B("s") },
                new ZEnt { Name = "conf.lua", Data = B("c") }, new ZEnt { Name = "mod/x.lua", Data = B("m") },
                new ZEnt { Name = "rally-addons/x/addon.json", Data = B("{}") }, new ZEnt { Name = "readme.txt", Data = B("hi") },
                new ZEnt { Name = "steam_api64.dll", Data = B("MZ..") }, new ZEnt { Name = "lib/sneaky.png", Data = B("MZ\x90\x00") },
                new ZEnt { Name = "kr1/data/extra.json", Data = B("{}") },
                new ZEnt { Name = "kr1/data/slot_template.lua", Data = B("x") },
            };
            string z1 = zip(repack, "zip");
            var r1 = AddonImport.FromArchive(z1, save, bs);
            Check(r1.Id == "my-mod-v1" && r1.Kind == "rules" && r1.Copied.SequenceEqual(new[] { "kr1/data/b.lua", "kr1/data/new.png", "kr1/data/slot_template.lua" }), "CM2: only changed and added game files are copied (" + string.Join(",", r1.Copied) + ")");
            Check(r1.Unchanged == 1, "CM2: the unchanged file is left out");
            foreach (var x in new[] { "version.lua", "args.lua", "settings.lua", "slot_1.lua", "conf.lua", "mod/x.lua", "rally-addons/x/addon.json", "readme.txt" })
                Check(r1.NotImported.Any(s => s.StartsWith(x + ": ")), "CM2.4: never imported, and listed: " + x);
            Check(r1.ProgramFiles.Contains("steam_api64.dll") && r1.ProgramFiles.Contains("lib/sneaky.png"), "CM2.5: program files (by type or MZ) listed, not copied");
            Check(r1.OtherTypes.SequenceEqual(new[] { "kr1/data/extra.json" }), "SEC10: other types listed, not copied");
            string f1 = Path.Combine(root, r1.Id);
            var onDisk = Directory.GetFiles(f1, "*", SearchOption.AllDirectories).Select(p => p.Substring(f1.Length + 1).Replace('\\', '/')).OrderBy(x => x, StringComparer.Ordinal).ToArray();
            Check(onDisk.SequenceEqual(new[] { "addon.json", "kr1/data/b.lua", "kr1/data/new.png", "kr1/data/slot_template.lua" }), "CM2.3: the new folder holds exactly those files");
            Check(File.ReadAllText(Path.Combine(f1, "addon.json")) == "{\"id\": \"my-mod-v1\", \"name\": \"My Mod v1\", \"version\": \"1.0.0\", \"source\": \"import\"}\n", "CM2.3: addon.json with source import");
            var l1 = Addons.Scan(save).List.First(a => a.Id == r1.Id);
            Check(!l1.Enabled && l1.Kind == "rules" && l1.Pin == r1.Pin && r1.Pin.Length == 64 && l1.Blocked == null, "CM2.3: it starts off, Rules, and the list's pin is the import's");
            Check(!folders().Any(x => x.StartsWith("import-")), "CM2.3: no temp folder left");
            // The same file again: a new id with a number, never a merge.
            var r1b = AddonImport.FromArchive(z1, save, bs);
            Check(r1b.Id == "my-mod-v1-2" && File.ReadAllText(Path.Combine(root, "my-mod-v1-2", "addon.json")).Contains("\"my-mod-v1-2\""), "CM2.3: a taken id gets a number");
            Check(r1b.Pin != r1.Pin, "CM2.3: ... and its own pin (the id is in addon.json)");
            // An exe: the zip after a program.
            string exe = Path.Combine(src, "Repack.exe");
            File.WriteAllBytes(exe, MakeZip(repack.Take(3), B("MZ fake program bytes")));
            Check(AddonImport.FromArchive(exe, save, bs).Copied.Count == 2, "CM2.1: an exe is read as a zip after its program bytes");

            // Refusals: nothing is created, no temp is left.
            var before = folders();
            Action<string, Action> refused = (what, act) =>
            {
                Throws<AddonImport.Refused>(act, what);
                Check(folders().SequenceEqual(before), what + ": no folder made or left");
            };
            Func<ZEnt[], Action> imp = ents => () => AddonImport.FromArchive(zip(ents, "zip"), save, bs);
            var good = new ZEnt { Name = "kr1/data/new2.lua", Data = B("x") };
            refused("S2: a changed main.lua", imp(new[] { good, new ZEnt { Name = "main.lua", Data = B("print(1)") } }));
            refused("CM3: an early file", imp(new[] { good, new ZEnt { Name = "kr1/game_settings.lua", Data = B("x") } }));
            refused("CM3: a strings file", imp(new[] { good, new ZEnt { Name = "_assets/kr1-desktop/strings/en.lua", Data = B("x") } }));
            refused("SEC7: duplicate names after folding", imp(new[] { good, new ZEnt { Name = "kr1/data/NEW2.lua", Data = B("y") } }));
            refused("SEC7: duplicate names with a trailing dot", imp(new[] { good, new ZEnt { Name = "kr1/data/new2.lua.", Data = B("y") } }));
            refused("SEC7: backslash duplicate", imp(new[] { good, new ZEnt { Name = "kr1\\data\\new2.lua", Data = B("y") } }));
            refused("SEC8: ..", imp(new[] { new ZEnt { Name = "kr1/../../evil.lua", Data = B("x") } }));
            refused("SEC8: absolute", imp(new[] { new ZEnt { Name = "/kr1/x.lua", Data = B("x") } }));
            refused("SEC8: drive", imp(new[] { new ZEnt { Name = "C:/x.lua", Data = B("x") } }));
            refused("SEC8: stream", imp(new[] { new ZEnt { Name = "kr1/x.lua:ads", Data = B("x") } }));
            refused("SEC8: device name", imp(new[] { new ZEnt { Name = "kr1/AUX.lua", Data = B("x") } }));
            refused("SEC8: short name", imp(new[] { new ZEnt { Name = "kr1/PROGRA~1.lua", Data = B("x") } }));
            refused("SEC8: space", imp(new[] { new ZEnt { Name = "kr1/a b.lua", Data = B("x") } }));
            refused("SEC7: CRC lie", imp(new[] { new ZEnt { Name = "kr1/x.lua", Data = B("x"), Crc = 12345 } }));
            refused("SEC7: stored CRC lie", imp(new[] { new ZEnt { Name = "kr1/x.lua", Data = B("x"), Method = 0, Crc = 12345 } }));
            refused("SEC7: local name differs", imp(new[] { new ZEnt { Name = "kr1/x.lua", Data = B("x"), LocalName = "kr1/y.lua" } }));
            refused("SEC7: encrypted", imp(new[] { new ZEnt { Name = "kr1/x.lua", Data = B("x"), Flags = 1 } }));
            refused("SEC7: method", imp(new[] { new ZEnt { Name = "kr1/x.lua", Data = B("x"), Method = 12 } }));
            refused("SEC7: declared size smaller than the data", imp(new[] { new ZEnt { Name = "kr1/x.lua", Data = B("xxxxxxxx"), Size = 2 } }));
            refused("SEC7: declared size larger than the data", imp(new[] { new ZEnt { Name = "kr1/x.lua", Data = B("xx"), Size = 2000 } }));
            refused("SEC7: ratio bomb", imp(new[] { new ZEnt { Name = "kr1/x.lua", Data = new byte[4 << 20] } }));
            refused("nothing changed", imp(new[] { new ZEnt { Name = "kr1/data/a.lua", Data = vanA } }));
            refused("SEC7: total cap", () => AddonImport.FromArchive(zip(new[] { new ZEnt { Name = "kr1/x.lua", Data = new byte[3000], Method = 0 } }, "zip"), save, bs, new AddonImport.Limits { MaxTotal = 2000 }));
            refused("SEC7: 64 MB cap (small here)", () => AddonImport.FromArchive(zip(new[] { new ZEnt { Name = "kr1/x.lua", Data = new byte[3000], Method = 0 } }, "zip"), save, bs, new AddonImport.Limits { MaxBytes = 2000 }));
            refused("not a zip", () => { string p = Path.Combine(src, "x.zip"); File.WriteAllText(p, "not a zip at all, just text"); AddonImport.FromArchive(p, save, bs); });
            refused("CM2.1: other file types", () => AddonImport.FromArchive(z1.Replace(".zip", ".rar"), save, bs));
            foreach (var bad in new[] { @"\\server\share\m.zip", @"\\?\C:\m.zip", @"\\.\C:\m.zip", @"\\?\UNC\server\m.zip", "m.zip", @"C:m.zip", z1 + ":ads", "http://example.invalid/m.zip" })
                Check(AddonImport.SourceProblem(bad) != null, "CM2.1: path refused: " + bad);
            Check(AddonImport.SourceProblem(z1) == null, "CM2.1: a local path is fine");

            // Folder imports: links refused at every level; never the save or game folder.
            string mf = Path.Combine(src, "folder-mod");
            Directory.CreateDirectory(Path.Combine(mf, "kr1", "data"));
            File.WriteAllBytes(Path.Combine(mf, "kr1", "data", "b.lua"), B("return { hp = 5 }\n"));
            File.WriteAllBytes(Path.Combine(mf, "kr1", "data", "a.lua"), vanA);
            File.WriteAllBytes(Path.Combine(mf, "love.dll"), B("MZ"));
            refused("SEC8: a link deep in the folder", () => AddonImport.FromFolder(mf, save, null, bs, null, f => f.Name == "data"));
            refused("SEC8: the picked folder is a link", () => AddonImport.FromFolder(mf, save, null, bs, null, f => f.Name == "folder-mod"));
            refused("SEC9: the save folder", () => AddonImport.FromFolder(save, save, null, bs));
            refused("SEC9: a parent of the save folder", () => AddonImport.FromFolder(Path.GetDirectoryName(save), save, null, bs));
            refused("SEC9: rally-addons itself", () => AddonImport.FromFolder(root, save, null, bs));
            refused("CM2.5: the game folder", () => AddonImport.FromFolder(mf, save, mf, bs));
            var rf = AddonImport.FromFolder(mf, save, null, bs);
            Check(rf.Id == "folder-mod" && rf.Copied.SequenceEqual(new[] { "kr1/data/b.lua" }) && rf.ProgramFiles.Contains("love.dll") && rf.Unchanged == 1, "CM2: a folder imports the same way");
            before = folders();

            // DeleteOwn: only inside its own temp folder.
            Throws<InvalidOperationException>(() => AddonImport.DeleteOwn(root, Path.Combine(root, "my-mod-v1"), new List<string> { Path.Combine(root, "my-mod-v1", "addon.json") }, new List<string>()), "cleanup: refuses a folder that isn't its temp");
            Throws<InvalidOperationException>(() => AddonImport.DeleteOwn(root, Path.Combine(save, "import-0123456789ab.tmp"), new List<string> { "x" }, new List<string>()), "cleanup: refuses a temp outside rally-addons");
            Throws<InvalidOperationException>(() => AddonImport.DeleteOwn(save, Path.Combine(save, "import-0123456789ab.tmp"), new List<string> { "x" }, new List<string>()), "cleanup: refuses a root that isn't rally-addons");
            Check(File.Exists(Path.Combine(root, "my-mod-v1", "addon.json")), "cleanup: ... and deleted nothing");

            // Script imports (S3, SEC9).
            string sf = Path.Combine(tmp, "addons-import", "scripts");
            Directory.CreateDirectory(sf);
            File.WriteAllText(Path.Combine(sf, "gold_mod.lua"), "return { init = function(self) end }\n");
            File.WriteAllText(Path.Combine(sf, "plugin_a.lua"), "return {}\n");
            string settings = Path.Combine(save, "settings.lua");
            string settingsText = "return {\r\n  volume = 1,\r\n  custom_script = \"gold_mod\",\r\n  other = 2\r\n}\r\n";
            File.WriteAllText(settings, settingsText);
            var rs = AddonImport.FromScripts(new[] { Path.Combine(sf, "gold_mod.lua"), Path.Combine(sf, "plugin_a.lua") }, save, null);
            Check(rs.Id == "gold-mod" && rs.Kind == "rules" && rs.CustomScriptLine == "custom_script = \"gold_mod\",", "S3: the main script is settings.lua's custom_script; the line is shown");
            string sd = Path.Combine(root, "gold-mod");
            Check(File.Exists(Path.Combine(sd, "script-gold-mod", "gold_mod.lua")) && File.Exists(Path.Combine(sd, "script-gold-mod", "plugin_a.lua")) &&
                File.ReadAllText(Path.Combine(sd, "addon.lua")).Contains("require(\"gold_mod\")"), "S3: scripts under script-<id>/ and Rally's addon.lua");
            Check(File.ReadAllText(settings) == settingsText, "SEC9: importing never touches settings.lua");
            before = folders();
            refused("S3: two files and no custom_script", () => { File.WriteAllText(settings, "return {}\n"); AddonImport.FromScripts(new[] { Path.Combine(sf, "gold_mod.lua"), Path.Combine(sf, "plugin_a.lua") }, save, null); });
            File.WriteAllText(Path.Combine(sf, "settings.lua"), "x");
            File.WriteAllText(Path.Combine(sf, "slot_2.lua"), "x");
            File.WriteAllText(Path.Combine(sf, "bad name.lua"), "x");
            File.WriteAllBytes(Path.Combine(sf, "prog.lua"), B("MZ"));
            foreach (var n in new[] { "settings.lua", "slot_2.lua", "bad name.lua", "prog.lua" })
                refused("SEC9: script file refused: " + n, () => AddonImport.FromScripts(new[] { Path.Combine(sf, n) }, save, null));
            refused("SEC9: a script in the game folder", () => AddonImport.FromScripts(new[] { Path.Combine(sf, "gold_mod.lua") }, save, sf));
            refused("SEC9: a script in rally-addons", () => AddonImport.FromScripts(new[] { Path.Combine(sd, "addon.lua") }, save, null));

            // SEC9: the exact line only, with a backup.
            File.WriteAllText(settings, settingsText);
            string backup = AddonImport.ClearCustomScript(save);
            Check(File.ReadAllText(settings) == "return {\r\n  volume = 1,\r\n  other = 2\r\n}\r\n", "SEC9: only that line removed, line ends kept");
            Check(File.ReadAllText(Path.Combine(save, backup)) == settingsText && backup.StartsWith("settings.lua.rally-backup-"), "SEC9: the backup is the old file");
            Check(Directory.GetFiles(save, "*.tmp").Length == 0, "SEC9: no temp left");
            // S562-1: over the 1 MiB cap is refused with the usual message and the file is left as it was.
            var bigClear = new byte[CoopProgress.MaxBytes + 4096];
            for (int i = 0; i < bigClear.Length; i++) bigClear[i] = (byte)'\n';
            var bigClearLine = Encoding.ASCII.GetBytes("custom_script = \"big\"\n");
            Buffer.BlockCopy(bigClearLine, 0, bigClear, 0, bigClearLine.Length);
            // Each S562-1 row has its own new save folder, so no clear meets an earlier backup name
            // and the "left as it was" rows see only the read under test.
            string bigSave = Path.Combine(tmp, "addons-import", "s562-big"), bigSettings562 = Path.Combine(bigSave, "settings.lua");
            Directory.CreateDirectory(bigSave);
            File.WriteAllBytes(bigSettings562, bigClear);
            ThrowsMsg(() => AddonImport.ClearCustomScript(bigSave), "exactly one plain custom_script line", "S562-1: settings.lua over the cap is refused");
            Check(File.ReadAllBytes(bigSettings562).SequenceEqual(bigClear), "S562-1: ... and left byte for byte");
            // S562-1: no write sharing, so a file another handle holds open for write is not cleared.
            // The holder shares Delete too, so only Clear's own share mode can refuse it.
            string heldSave = Path.Combine(tmp, "addons-import", "s562-held"), heldSettings = Path.Combine(heldSave, "settings.lua");
            Directory.CreateDirectory(heldSave);
            File.WriteAllText(heldSettings, settingsText);
            using (var w = new FileStream(heldSettings, FileMode.Open, FileAccess.ReadWrite, FileShare.ReadWrite | FileShare.Delete))
                Throws<IOException>(() => AddonImport.ClearCustomScript(heldSave), "S562-1: settings.lua held open for write is not read (FileShare.Read)");
            Check(File.ReadAllText(heldSettings) == settingsText, "S562-1: ... and left as it was");
            foreach (var t in new[] { "custom_script = \"a\"\ncustom_script = \"b\"\n", "custom_script = \"m\u00e0in\"\n", "custom_script = \"a\" .. x\n", "custom_script=\"a\"--x\n",
                "custom_script = \"a\"\u00a0\n", "custom_script = \"\u0661\"\n", "CUSTOM_SCRIPT = \"a\"\n" })
            {
                File.WriteAllText(settings, t, new UTF8Encoding(false));
                Throws<InvalidOperationException>(() => AddonImport.ClearCustomScript(save), "SEC9: not one exact ASCII line, left alone: " + t.Replace("\n", "|"));
                Check(File.ReadAllText(settings, new UTF8Encoding(false)) == t, "SEC9: ... byte for byte");
            }
            string v;
            File.WriteAllText(settings, "  custom_script\t=\t\"my.mod-1_x\" ,\t\n");
            Check(AddonImport.FindCustomScript(save, out v) != null && v == "my.mod-1_x", "SEC9: spaces, tabs and the comma as the rule allows");
            // S554-7: held open for write by another handle the way the game holds it, still read.
            using (var w = new FileStream(settings, FileMode.Open, FileAccess.ReadWrite, FileShare.ReadWrite))
                Check(AddonImport.FindCustomScript(save, out v) != null && v == "my.mod-1_x", "S554-7: settings.lua read while another handle has it open for write");
            using (var w = new FileStream(settings, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
                Check(AddonImport.FindCustomScript(save, out v) == null && v == null, "S554-7: settings.lua locked exclusively reads as no line, no exception");
            var bigSettings = new byte[CoopProgress.MaxBytes + 4096];
            for (int i = 0; i < bigSettings.Length; i++) bigSettings[i] = (byte)'\n';
            var bigLine = B("custom_script = \"big\"\n");
            Buffer.BlockCopy(bigLine, 0, bigSettings, 0, bigLine.Length);
            File.WriteAllBytes(settings, bigSettings);
            Check(AddonImport.FindCustomScript(save, out v) == null && v == null, "S554-7: settings.lua over the 1 MiB cap is refused");
            File.Delete(settings);
            Check(AddonImport.FindCustomScript(save, out v) == null && v == null, "S554-7: no settings.lua reads as no line");

            // The id rule.
            Check(AddonImport.IdFrom("ReBBBorn v2.1 (Final)!") == "rebbborn-v2-1-final" && AddonImport.IdFrom("\u00e9\u00e9") == "mod" && AddonImport.IdFrom(new string('a', 40)).Length == 32, "CM2.3: ids are [a-z0-9-]{1,32}");
            // S314T2-1: never a Windows device name.
            foreach (var dev in new[] { "con", "NUL", "aux", "prn", "com1", "LPT9" })
                Check(AddonImport.IdFrom(dev) == dev.ToLowerInvariant() + "-mod", "S314T2-1: " + dev + " gets -mod");
            Check(AddonImport.IdFrom("console") == "console" && AddonImport.IdFrom("com10") == "com10", "S314T2-1: names that only start like a device are kept");
            string conZip = Path.Combine(src, "con.zip");
            File.WriteAllBytes(conZip, MakeZip(new[] { new ZEnt { Name = "kr1/data/con-test.lua", Data = B("x") } }));
            var rc = AddonImport.FromArchive(conZip, save, bs);
            Check(rc.Id == "con-mod" && Directory.Exists(Path.Combine(root, "con-mod")), "S314T2-1: con.zip imports as con-mod");
            before = folders();

            // S314T2-2: folders compare by identity, so a junction above the picked folder can't
            // hide the save folder or rally-addons.
            string jl = Path.Combine(tmp, "addons-import", "jlink");
            if (Junction(jl, Path.GetDirectoryName(save)))
            {
                refused("S314T2-2: the save folder through a junction above it", () => AddonImport.FromFolder(Path.Combine(jl, "save"), save, null, bs));
                refused("S314T2-2: rally-addons through a junction above it", () => AddonImport.FromFolder(Path.Combine(jl, "save", Addons.RootName), save, null, bs));
                refused("S314T2-2: a script under rally-addons through a junction", () => AddonImport.FromScripts(new[] { Path.Combine(jl, "save", Addons.RootName, "gold-mod", "addon.lua") }, save, null));
                Directory.Delete(jl);   // the junction only, which this test made in its temp
            }
            else Check(false, "S314T2-2: couldn't make a test junction");
            // The base pin: a listing that isn't 6.4.46 is refused.
            using (var fz = new FusedZip(MakeZip(new[] { new ZEnt { Name = "kr1/x.lua", Data = B("x") } })))
                Throws<AddonImport.Refused>(() => AddonImport.BaseFrom(fz), "CM2.2: a game whose files don't pin to 6.4.46 is refused");
        }

        // Every path under dir with its size and write time, sorted.
        static List<string> TreeState(string dir)
        {
            return Directory.GetFileSystemEntries(dir, "*", SearchOption.AllDirectories).OrderBy(p => p, StringComparer.Ordinal)
                .Select(p => p + "|" + (File.Exists(p) ? new FileInfo(p).Length : -1) + "|" + File.GetLastWriteTimeUtc(p).Ticks).ToList();
        }

        // Add-ons are Coming soon in 1.0: whatever the page sends, the launcher refuses switching
        // one on and the import; switching off and the read-only commands pass.
        static void AddonsSoonTests()
        {
            Func<object, Dictionary<string, object>> with = v =>
            {
                var d = new Dictionary<string, object> { { "game", "kr1" }, { "id", "look-a" } };
                if (v != null) d["on"] = v;
                return d;
            };
            Check(Launcher.AddonsSoonRefusal("addons_set", with(true)) == Launcher.AddonsSoonText, "addons soon: switching one on refused");
            Check(Launcher.AddonsSoonRefusal("addons_set", with(null)) != null && Launcher.AddonsSoonRefusal("addons_set", with("false")) != null
                && Launcher.AddonsSoonRefusal("addons_set", with(0)) != null && Launcher.AddonsSoonRefusal("addons_set", null) != null,
                "addons soon: a missing or non-bool on counts as on");
            Check(Launcher.AddonsSoonRefusal("addons_set", with(false)) == null, "addons soon: switching one off still works");
            Check(Launcher.AddonsSoonRefusal("addons_import", null) == Launcher.AddonsSoonText && Launcher.AddonsSoonRefusal("addons_import", with(false)) != null,
                "addons soon: import refused");
            foreach (var c in new[] { "addons_list", "addons_open", "addons_clear_script", "scan", "play", "" })
                Check(Launcher.AddonsSoonRefusal(c, with(true)) == null, "addons soon: " + (c.Length > 0 ? c : "(empty)") + " not refused");
            Check(Launcher.AddonsSoonText.IndexOf("Kingdom Rush", StringComparison.Ordinal) < 0, "addons soon: the refusal names no game");

            // Each place the work starts asks the gate first: Handle's addons branch before its
            // lock, AddonsImport before its lock, and MainForm before the file picker opens.
            string srcDir = Path.GetFullPath(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "..", "..", "src"));
            string ln = File.ReadAllText(Path.Combine(srcDir, "Launcher.cs")).Replace("\r\n", "\n");
            string mf = File.ReadAllText(Path.Combine(srcDir, "MainForm.cs")).Replace("\r\n", "\n");
            const StringComparison O = StringComparison.Ordinal;
            int h = ln.IndexOf("if (cmd == \"addons_list\" || cmd == \"addons_open\" || cmd == \"addons_set\"", O);
            int hl = h < 0 ? -1 : ln.IndexOf("lock (_addonSync)", h, O);
            int hg = h < 0 ? -1 : ln.IndexOf("string soon = AddonsSoonRefusal(cmd, args);\n                if (soon != null) throw new InvalidOperationException(soon);", h, O);
            Check(h >= 0 && hg > h && hg < hl, "addons soon source: Handle asks the gate before the addons lock");
            int ai = ln.IndexOf("public object AddonsImport(", O);
            int al = ai < 0 ? -1 : ln.IndexOf("lock (_addonSync)", ai, O);
            int ag = ai < 0 ? -1 : ln.IndexOf("string soon = AddonsSoonRefusal(\"addons_import\", null);\n            if (soon != null) throw new InvalidOperationException(soon);", ai, O);
            Check(ai >= 0 && ag > ai && ag < al, "addons soon source: AddonsImport asks the gate before its lock");
            int mi = mf.IndexOf("if (cmd == \"addons_import\")", O);
            int mp = mi < 0 ? -1 : mf.IndexOf("LocateFlow.Start(", mi, O);
            int mg = mi < 0 ? -1 : mf.IndexOf("string soon = Launcher.AddonsSoonRefusal(cmd, args);\n                if (soon != null) { Reply(idObj, false, null, soon); return; }", mi, O);
            Check(mi >= 0 && mg > mi && mg < mp, "addons soon source: MainForm refuses the import before the file picker");
            // W25A-10 S2: Remove is in Settings, Rally; there is no Games page.
            Check(mf.IndexOf("Games page", O) < 0 && mf.IndexOf("then Remove in Settings, Rally first.", O) > 0, "uninstall dialog: Remove points to Settings, Rally");
        }

        // Addons.Limits defaults are the mod's constants, read from the payload build.ps1 copied
        // next to this exe (build\mod).
        static void AddonLimitsMatchTheMod()
        {
            string mod = Path.GetFullPath(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "..", "mod"));
            string lua = File.ReadAllText(Path.Combine(mod, "coop", "addons.lua"));
            string vc = File.ReadAllText(Path.Combine(mod, "net", "version_check.lua"));
            Func<string, string, long> num = (text, name) =>
            {
                var m = Regex.Match(text, @"^M\." + name + @"\s*=\s*([0-9 *]+?)\s*(--|$)", RegexOptions.Multiline);
                if (!m.Success) return -1;
                long v = 1;
                foreach (var part in m.Groups[1].Value.Split('*')) v *= long.Parse(part.Trim());
                return v;
            };
            var d = new Addons.Limits();
            var pairs = new Dictionary<string, long> {
                { "MAX_ID", d.MaxId }, { "MAX_NAME", d.MaxName }, { "MAX_VERSION_PART", d.MaxVersionPart }, { "MAX_JSON_BYTES", d.MaxJsonBytes },
                { "MAX_FOLDERS", d.MaxFolders }, { "MAX_RULES", d.MaxRules }, { "MAX_FILES", d.MaxFiles }, { "MAX_ENTRIES", d.MaxEntries },
                { "MAX_DEPTH", d.MaxDepth }, { "MAX_FOLDER_NAME", d.MaxFolderName }, { "MAX_HASH_BYTES", d.MaxHashBytes }, { "MAX_SESSION_HASH_BYTES", d.MaxSessionHashBytes }, { "CRC_HEX", d.HashHex } };
            foreach (var kv in pairs) Check(num(lua, kv.Key) == kv.Value, "addons: " + kv.Key + " is the mod's (" + num(lua, kv.Key) + ")");
            // TASK-314 (owner): the per-addon cap fits ReBBBorn's changed files (about 180 MB),
            // and an import may copy as much as the game will hash.
            Check(d.MaxHashBytes == 192L << 20 && new AddonImport.Limits().MaxBytes == d.MaxHashBytes && d.MaxSessionHashBytes >= d.MaxHashBytes,
                "addons: the per-addon cap is 192 MB, and the importer copies up to it");
            Check(num(vc, "MAX_A_LEN") == d.MaxALen, "addons: MAX_A_LEN is version_check's");
            Check(Regex.IsMatch(lua, @"M\.ROOT = ""rally-addons""") && Regex.IsMatch(lua, @"M\.ENABLED_FILE = ""enabled\.json""") &&
                Regex.IsMatch(lua, @"M\.MANIFEST = ""addon\.json""") && Regex.IsMatch(lua, @"M\.ENTRY = ""addon\.lua"""), "addons: the mod's folder and file names");
            Check(lua.Contains(@"M.FOLDER_NAME_PATTERN = ""^[A-Za-z0-9%._%-]+$"""), "addons: the mod's folder-name pattern is O4's");
            Check(lua.Contains("M.LOOK_EXT = { png = true, jpg = true, ogg = true, ttf = true, otf = true }") &&
                lua.Contains(@"M.TOP_FILES_OK = { [""addon.json""] = true, [""addon.lua""] = true }"), "addons: the mod's Look types and top-level files");
        }
    }
}
