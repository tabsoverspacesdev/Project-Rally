// The launcher's Addons list (TASK-259 step 3; docs/design/addons-and-versions.md R4).
//
// A read-only twin of the mod's scan (mod/coop/addons.lua): the same rally-addons folder in
// the game's save folder, the same addon.json and enabled.json rules, the same kinds and the
// same caps, so the list says what the game will do:
//   Look     every file is addon.json or a png/jpg/ogg/ttf/otf; only on this player's screen.
//   Rules    any other file; friends must have the same addon, at the same version.
//   Refused  a top-level mod/ or rally-addons* folder (any letter case), a top-level file
//            other than addon.json / addon.lua, or a cap the game would refuse it for.
// The list only reads. The one write is SetEnabled, on the player's click: it replaces
// rally-addons\enabled.json (a temp file in the same folder, then a rename) and touches no
// other file. Nothing here follows a link or junction: a folder or file that is one is not
// looked into, an addon holding one shows as not checked, and SetEnabled refuses a linked
// save folder, rally-addons or enabled.json. Names come only from the folder listing; nothing
// read from addon.json is used as a path.
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;

namespace CoopLauncher
{
    internal static class Addons
    {
        public const string RootName = "rally-addons";      // addons.lua M.ROOT
        public const string EnabledFile = "enabled.json";   // M.ENABLED_FILE
        public const string Manifest = "addon.json";        // M.MANIFEST
        public const string Entry = "addon.lua";            // M.ENTRY

        // The mod's caps (mod/coop/addons.lua and version_check.lua; the self tests read both
        // files from the payload and check these match).
        public sealed class Limits
        {
            public int MaxId = 32;                                  // M.MAX_ID
            public int MaxName = 32;                                // M.MAX_NAME, in UTF-8 bytes (Lua #)
            public int MaxVersionPart = 4;                          // M.MAX_VERSION_PART
            public int MaxJsonBytes = 65536;                        // M.MAX_JSON_BYTES
            public int MaxFolders = 64;                             // M.MAX_FOLDERS
            public int MaxRules = 32;                               // M.MAX_RULES
            public int MaxFiles = 4096;                             // M.MAX_FILES
            public int MaxEntries = 8192;                           // M.MAX_ENTRIES
            public int MaxDepth = 16;                               // M.MAX_DEPTH
            // M.MAX_HASH_BYTES. 192 MB (owner, TASK-314): ReBBBorn's changed files are about
            // 155-180 MB (estimated from its public listing; no local copy). The session budget
            // below still bounds the startup check as a whole.
            public long MaxHashBytes = 192L * 1024 * 1024;
            public long MaxSessionHashBytes = 256L * 1024 * 1024;   // M.MAX_SESSION_HASH_BYTES
            public int MaxALen = 512;                               // version_check.MAX_A_LEN
            public int HashHex = 8;                                 // M.CRC_HEX: hash8 in the a field
            public int MaxFolderName = 64;                          // M.MAX_FOLDER_NAME (rule O4)
        }

        static readonly HashSet<string> LookExt = new HashSet<string>(StringComparer.Ordinal) { "png", "jpg", "ogg", "ttf", "otf" };
        static readonly Regex IdRx = new Regex(@"^[a-z0-9-]+\z");
        static readonly Regex FolderNameRx = new Regex(@"^[A-Za-z0-9._-]+\z");   // M.FOLDER_NAME_PATTERN (rule O4)
        static readonly Regex VersionRx = new Regex(@"^([0-9]+)\.([0-9]+)\.([0-9]+)\z");

        public sealed class Addon
        {
            public string Id, Name, Version, Folder;
            public bool Enabled;
            public string Kind;      // look | rules | refused | unchecked
            public string Why;       // for refused and unchecked
            internal List<long> Sizes = new List<long>();   // file sizes in path order, for the size caps
            // TASK-314: the PIN1 pin of the files as they are now (null when not worked out in
            // this list: past the list's hash budget, or not Look/Rules), whether it is on the
            // Tested list, and why Rally won't turn it on (SEC8, SEC10, MZ), or null.
            public string Pin;
            public bool Tested;
            public string Blocked;
            // SEC4: the kind the files give before any consent check, and whether the addon is on
            // but refused because its kind or files changed since the yes (the page asks again).
            public string RawKind;
            public bool Reconsent;
            internal Consent Consent;                                     // its enabled.json entry, or null
            internal List<string> Files = new List<string>();             // its files in path order
        }

        // ---------- addon.json and enabled.json: the shared rules (TASK-259 Log, S259L-1) ----------
        // T. Text rules (addon.json and enabled.json). A file that breaks any rule is unreadable.
        //   T1. Read at most 65,536 bytes. A longer file is unreadable.          (ReadJson)
        //   T2. The bytes must be well-formed UTF-8 (RFC 3629): no overlong forms, no
        //       U+D800-U+DFFF, nothing above U+10FFFF.                           (Utf8Points)
        //   T3. No byte 0x5C (`\`) anywhere. That means no escapes at all.
        //   T4. No BOM. A file starting EF BB BF is unreadable.
        //   T5. The whole text must match one grammar, with nothing after it but ws.
        //       ws = zero or more of 0x20, 0x09, 0x0D, 0x0A.
        //       string = ", then zero or more bytes that are not " and not 0x00-0x1F, then ".
        //       addon.json = ws { ws } ws, or ws { ws member (ws , ws member)* ws } ws,
        //         where member = string ws : ws string.
        //       enabled.json (E2, TASK-314 SEC4) = ws [ ws ] ws, or
        //         ws [ ws object (ws , ws object)* ws ] ws, where object is the addon.json grammar.
        //   T6. In any object, a key that appears twice (byte-equal) makes the file unreadable.
        //       In addon.json, keys other than id, name and version are allowed and ignored.
        // E2. Each enabled.json object has exactly the four keys id, kind, pin and tested: id an
        //     F1 id, kind "look" or "rules", pin 64 of 0-9 a-f, tested "1" or "0". Any other
        //     object, or two objects with one id, makes the whole file unreadable (every addon
        //     off), as mod/coop/addons.lua enabled_entries reads it.

        static bool JsonWs(byte c) { return c == 0x20 || c == 0x09 || c == 0x0D || c == 0x0A; }
        static int SkipWs(byte[] s, int pos) { while (pos < s.Length && JsonWs(s[pos])) pos++; return pos; }

        // T5 string at pos: its text and the position after it, or null.
        static string StrictString(byte[] s, ref int pos)
        {
            if (pos >= s.Length || s[pos] != (byte)'"') return null;
            int start = pos + 1, i = start;
            while (i < s.Length && s[i] != (byte)'"')
            {
                if (s[i] < 0x20) return null;
                i++;
            }
            if (i >= s.Length) return null;
            pos = i + 1;
            return Encoding.UTF8.GetString(s, start, i - start);   // T2 already passed: lossless
        }

        // T5 object at pos: string keys to strings and the position after it, or null.
        static Dictionary<string, string> StrictObject(byte[] s, ref int pos)
        {
            if (pos >= s.Length || s[pos] != (byte)'{') return null;
            var obj = new Dictionary<string, string>(StringComparer.Ordinal);
            pos = SkipWs(s, pos + 1);
            if (pos < s.Length && s[pos] == (byte)'}') { pos++; return obj; }
            while (true)
            {
                string k = StrictString(s, ref pos);
                if (k == null) return null;
                pos = SkipWs(s, pos);
                if (pos >= s.Length || s[pos] != (byte)':') return null;
                pos = SkipWs(s, pos + 1);
                string v = StrictString(s, ref pos);
                if (v == null || obj.ContainsKey(k)) return null;                                      // T6
                obj[k] = v;
                pos = SkipWs(s, pos);
                if (pos < s.Length && s[pos] == (byte)'}') { pos++; return obj; }
                if (pos >= s.Length || s[pos] != (byte)',') return null;
                pos = SkipWs(s, pos + 1);
            }
        }

        // T1-T6: the bytes -> a Dictionary of string to string (wantObject: addon.json) or a
        // List of such Dictionaries (enabled.json, E2), or null when the file is unreadable.
        public static object StrictJson(byte[] s, bool wantObject, Limits lim)
        {
            if (s == null || s.Length > lim.MaxJsonBytes) return null;
            if (Array.IndexOf(s, (byte)0x5C) >= 0) return null;                                       // T3
            if (s.Length >= 3 && s[0] == 0xEF && s[1] == 0xBB && s[2] == 0xBF) return null;           // T4
            if (Utf8Points(s) == null) return null;                                                    // T2
            int pos = SkipWs(s, 0);
            object result;
            if (wantObject)
            {
                var obj = StrictObject(s, ref pos);
                if (obj == null) return null;
                result = obj;
            }
            else
            {
                var list = new List<Dictionary<string, string>>();
                if (pos >= s.Length || s[pos] != (byte)'[') return null;
                pos = SkipWs(s, pos + 1);
                if (pos < s.Length && s[pos] == (byte)']') pos++;
                else
                {
                    while (true)
                    {
                        var obj = StrictObject(s, ref pos);
                        if (obj == null) return null;
                        list.Add(obj);
                        pos = SkipWs(s, pos);
                        if (pos < s.Length && s[pos] == (byte)']') { pos++; break; }
                        if (pos >= s.Length || s[pos] != (byte)',') return null;
                        pos = SkipWs(s, pos + 1);
                    }
                }
                result = list;
            }
            if (SkipWs(s, pos) != s.Length) return null;                                               // T5: nothing after
            return result;
        }

        // One consent from enabled.json (E2).
        public sealed class Consent
        {
            public string Id, Kind, Pin, Tested;
        }

        static readonly Regex PinRx = new Regex(@"^[0-9a-f]{64}\z", RegexOptions.CultureInvariant);

        // E2: the entries in file order, or null when any entry breaks E2 or two share an id.
        static List<Consent> Entries(List<Dictionary<string, string>> objs, Limits lim)
        {
            var list = new List<Consent>();
            var seen = new HashSet<string>(StringComparer.Ordinal);
            foreach (var o in objs)
            {
                string id, kind, pin, tested;
                if (o.Count != 4 || !o.TryGetValue("id", out id) || !o.TryGetValue("kind", out kind) ||
                    !o.TryGetValue("pin", out pin) || !o.TryGetValue("tested", out tested)) return null;
                if (!ValidId(id, lim) || (kind != "look" && kind != "rules") || !PinRx.IsMatch(pin) || (tested != "1" && tested != "0")) return null;
                if (!seen.Add(id)) return null;
                list.Add(new Consent { Id = id, Kind = kind, Pin = pin, Tested = tested });
            }
            return list;
        }

        // enabled.json bytes for these entries: one line, plus LF. Every value is [a-z0-9-],
        // look/rules, hex or 1/0, so nothing needs escaping.
        public static byte[] EntriesBytes(IList<Consent> list)
        {
            var text = new StringBuilder("[");
            for (int i = 0; i < list.Count; i++)
                text.Append(i > 0 ? ", " : "").Append("{\"id\": \"").Append(list[i].Id).Append("\", \"kind\": \"").Append(list[i].Kind)
                    .Append("\", \"pin\": \"").Append(list[i].Pin).Append("\", \"tested\": \"").Append(list[i].Tested).Append("\"}");
            return Encoding.ASCII.GetBytes(text.Append("]\n").ToString());
        }

        // F2 (TASK-563 part B, TASK-565): addons.lua's manifest() keeps a name only when
        // mod/net/name_filter.lua's sanitize(name, nil, MAX_NAME) gives it back unchanged. So a
        // name is refused when it isn't valid UTF-8, holds a C0 control or DEL (Lua %c, ASCII only
        // in LuaJIT), is "[unknown]", holds a code point in name_filter's M.DROP, has more than
        // MARKS_MAX combining marks in a row (M.MARKS: U+0300-036F, U+1AB0-1AFF, U+1DC0-1DFF,
        // U+20D0-20FF and U+FE20-FE2F, all 5 blocks counted together), or holds nothing but the
        // spaces has_visible strips and those marks (TASK-594/595). cut_chars never cuts:
        // MAX_NAME bytes are at most MAX_NAME characters.
        // NameDrop is M.DROP and NameMarks is M.MARKS range by range; change both together.
        static readonly int[][] NameDrop = {
            new[] { 0x80, 0x9F }, new[] { 0xAD, 0xAD }, new[] { 0x61C, 0x61C }, new[] { 0x115F, 0x1160 }, new[] { 0x180E, 0x180E },
            new[] { 0x200B, 0x200F }, new[] { 0x2028, 0x202E }, new[] { 0x2060, 0x206F }, new[] { 0x3164, 0x3164 },
            new[] { 0xFE00, 0xFE0F }, new[] { 0xFEFF, 0xFEFF }, new[] { 0xFFA0, 0xFFA0 }, new[] { 0xFFF9, 0xFFFB },
            new[] { 0xE0000, 0xE007F },
            new[] { 0x1680, 0x1680 }, new[] { 0x17B4, 0x17B5 }, new[] { 0x180B, 0x180D }, new[] { 0x205F, 0x205F },
            new[] { 0x2800, 0x2800 }, new[] { 0xFFFC, 0xFFFC }, new[] { 0x1D173, 0x1D17A },
        };
        static readonly int[][] NameMarks = {
            new[] { 0x300, 0x36F }, new[] { 0x1AB0, 0x1AFF }, new[] { 0x1DC0, 0x1DFF }, new[] { 0x20D0, 0x20FF },
            new[] { 0xFE20, 0xFE2F },
        };
        const int NameMarksMax = 2;   // name_filter M.MARKS_MAX

        static bool ValidNamePoints(string name)
        {
            if (name == "[unknown]") return false;                       // is_valid_name
            var points = Utf8Points(Encoding.UTF8.GetBytes(name));
            if (points == null) return false;                            // valid_utf8
            int marks = 0;
            bool visible = false;
            foreach (int cp in points)
            {
                if (cp < 0x20 || cp == 0x7F) return false;                   // is_valid_name: no %c
                foreach (var r in NameDrop)
                    if (cp >= r[0] && cp <= r[1]) return false;              // strip_invisible drops it
                bool mark = false;
                foreach (var r in NameMarks)
                    if (cp >= r[0] && cp <= r[1]) mark = true;
                marks = mark ? marks + 1 : 0;
                if (marks > NameMarksMax) return false;                      // strip_invisible cuts the run
                if (!mark && !NameSpace(cp)) visible = true;                 // has_visible: not a space or mark
            }
            return visible;                                                  // has_visible
        }

        // The code points has_visible strips: U+00A0, U+2000-U+200A, U+3000 and Lua %s (space,
        // tab, LF, VT, FF, CR).
        static bool NameSpace(int cp)
        {
            return cp == 0x20 || (cp >= 0x09 && cp <= 0x0D) || cp == 0xA0 || (cp >= 0x2000 && cp <= 0x200A) || cp == 0x3000;
        }

        // T2: the code points of s, or null when s isn't well-formed UTF-8. Second-byte ranges
        // rule out overlong forms (E0, F0), surrogates (ED) and anything past U+10FFFF (F4), the
        // same table as addons.lua and steam_lobby.lua.
        public static List<int> Utf8Points(byte[] s)
        {
            var points = new List<int>();
            int i = 0, n = s.Length;
            while (i < n)
            {
                int c = s[i], len, cp;
                if (c < 0x80) { len = 1; cp = c; }
                else if (c >= 0xC2 && c <= 0xDF) { len = 2; cp = c & 0x1F; }
                else if (c >= 0xE0 && c <= 0xEF) { len = 3; cp = c & 0x0F; }
                else if (c >= 0xF0 && c <= 0xF4) { len = 4; cp = c & 0x07; }
                else return null;
                if (i + len > n) return null;
                for (int k = i + 1; k < i + len; k++)
                {
                    int lo = 0x80, hi = 0xBF;
                    if (k == i + 1)
                    {
                        if (c == 0xE0) lo = 0xA0; else if (c == 0xED) hi = 0x9F;
                        else if (c == 0xF0) lo = 0x90; else if (c == 0xF4) hi = 0x8F;
                    }
                    if (s[k] < lo || s[k] > hi) return null;
                    cp = (cp << 6) | (s[k] & 0x3F);
                }
                points.Add(cp);
                i += len;
            }
            return points;
        }

        // O. Every sort is plain byte order of the UTF-8 bytes, unsigned, as memcmp does it, with
        // a shorter prefix first. UTF-16 order is never used.
        static int Utf8Order(string a, string b)
        {
            byte[] x = Encoding.UTF8.GetBytes(a), y = Encoding.UTF8.GetBytes(b);
            for (int i = 0; i < x.Length && i < y.Length; i++) if (x[i] != y[i]) return x[i] - y[i];
            return x.Length - y.Length;
        }

        public sealed class Other
        {
            public string Folder, Why;   // a folder that isn't an addon, or a second one with an id seen
        }

        public sealed class Report
        {
            public bool Exists;          // rally-addons is there (and not a link)
            public bool Capped;          // rule C1: past a cap, so nothing is listed and every addon is off
            public string Note;          // one line about the folder itself, or null
            public bool EnabledUnreadable;
            public List<Addon> List = new List<Addon>();
            public List<Other> Others = new List<Other>();
        }

        // The game's save folder (%APPDATA%\<identity>), or null.
        public static string SaveFolder(GameSpec g)
        {
            string appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
            if (string.IsNullOrEmpty(appData) || !Path.IsPathRooted(appData) || g == null) return null;
            return Path.Combine(appData, g.SaveIdentity);
        }

        static bool IsLink(FileSystemInfo f) { return (f.Attributes & FileAttributes.ReparsePoint) != 0; }

        // isLink: tests stand in for a real link (the launcher never makes one).
        // pins: also work out each Look and Rules addon's PIN1 pin (TASK-314), Rules ones within
        // the session hash budget in list order.
        // consent: check each enabled addon against its enabled.json entry as the game does
        // (SEC4). false gives the kinds the files alone decide; the switch uses that, so an
        // addon whose kind changed can be asked again.
        public static Report Scan(string saveFolder, Limits lim = null, Func<FileSystemInfo, bool> isLink = null, bool pins = true, bool consent = true)
        {
            var r = ScanList(saveFolder, lim, isLink, consent);
            if (!pins || r.Capped || r.List.Count == 0) return r;
            lim = lim ?? new Limits();
            isLink = isLink ?? IsLink;
            long budget = lim.MaxSessionHashBytes;
            var root = new DirectoryInfo(Path.Combine(saveFolder, RootName));
            foreach (var a in r.List)
            {
                // An accepted enabled addon has its pin from the game-order check already. One to
                // ask again is pinned as its files now are, so the question can carry that pin.
                string kind = a.Reconsent ? a.RawKind : a.Kind;
                if ((kind != "look" && kind != "rules") || (a.Pin != null && !a.Reconsent)) continue;
                long size = a.Sizes.Sum();
                if (kind == "rules" && size > budget) { if (a.Reconsent) a.Pin = null; continue; }
                Pin(root, a, kind, lim, isLink);
                if (kind == "rules") budget -= size;
            }
            return r;
        }

        static void Pin(DirectoryInfo root, Addon a, string kind, Limits lim, Func<FileSystemInfo, bool> isLink)
        {
            var p = AddonPin.ForFolder(new DirectoryInfo(Path.Combine(root.FullName, a.Folder)), kind == "look", lim, isLink);
            a.Pin = p.Pin;
            a.Tested = p.Tested;
            a.Blocked = p.Problem;
        }

        static Report ScanList(string saveFolder, Limits lim, Func<FileSystemInfo, bool> isLink, bool consent)
        {
            lim = lim ?? new Limits();
            isLink = isLink ?? IsLink;
            var r = new Report();
            if (string.IsNullOrEmpty(saveFolder)) { r.Note = "The game's save folder is unknown."; return r; }
            DirectoryInfo root;
            try { root = new DirectoryInfo(Path.Combine(saveFolder, RootName)); if (!root.Exists) return r; }
            catch (Exception ex) { if (!IsReadError(ex)) throw; r.Note = "The rally-addons folder can't be read."; return r; }
            if (isLink(root)) { r.Note = "The rally-addons folder is a link, which the launcher doesn't follow."; return r; }
            r.Exists = true;
            var enabled = EnabledEntries(root, lim, isLink, r);
            // C1. Caps fail closed. When rally-addons holds more than 8,192 items, or more than 64
            // folders, no addon is looked at and every addon is off for the session. Items are
            // files and folders. Every folder counts, whatever its name and wherever it resolves.
            // Exactly 64 folders, or exactly 8,192 items, is still fine. So the folder is read
            // only up to one item past the cap (S259L-3).
            var items = new List<FileSystemInfo>();
            try
            {
                foreach (var it in root.EnumerateFileSystemInfos())
                {
                    items.Add(it);
                    if (items.Count > lim.MaxEntries) return Capped(r, "The rally-addons folder holds more than " + lim.MaxEntries + " items, so every addon is off. Remove some to use addons.");
                }
            }
            catch (Exception ex) { if (!IsReadError(ex)) throw; r.Note = "The rally-addons folder can't be read."; return r; }
            // O1. Items in rally-addons (files and folders) are sorted by name in byte order. The
            // order no longer picks which folders are seen: C1 never truncates.
            items.Sort((a, b) => Utf8Order(a.Name, b.Name));
            var folders = items.OfType<DirectoryInfo>().ToList();
            if (folders.Count > lim.MaxFolders) return Capped(r, "The rally-addons folder holds more than " + lim.MaxFolders + " folders, so every addon is off. Remove some to use addons.");
            var byId = new Dictionary<string, List<Addon>>(StringComparer.Ordinal);
            var found = new List<Addon>();
            long budget = lim.MaxSessionHashBytes;
            foreach (var d in folders)
            {
                // O4. A folder in rally-addons is looked at only when its name is 1-64 bytes, each
                // one of A-Z, a-z, 0-9, ., _ or -. Any other folder is refused without reading
                // anything in it. Such a folder never counts toward D, but it does count for C1.
                if (d.Name.Length < 1 || d.Name.Length > lim.MaxFolderName || !FolderNameRx.IsMatch(d.Name))
                {
                    r.Others.Add(new Other { Folder = d.Name, Why = "its folder name isn't plain ASCII" });
                    continue;
                }
                if (isLink(d)) { r.Others.Add(new Other { Folder = d.Name, Why = "a link, which the launcher doesn't follow" }); continue; }
                Addon a;
                try { a = LookAt(d, enabled, lim, isLink); }
                catch (Exception ex) { if (!IsReadError(ex)) throw; r.Others.Add(new Other { Folder = d.Name, Why = "unreadable" }); continue; }   // S259L-4
                if (a == null) { r.Others.Add(new Other { Folder = d.Name, Why = "not an addon (no valid addon.json)" }); continue; }
                // look_at and hash_files: only an enabled addon is checked against its entry and
                // hashed, in folder order, as the game does. A disabled Rules one gets the
                // per-addon cap alone, so the list shows what switching it on would do.
                if (a.Enabled && consent && (a.Kind == "look" || a.Kind == "rules"))
                {
                    try { ConsentCheck(d, a, lim, ref budget); }
                    catch (Exception ex) { if (!IsReadError(ex)) throw; Refuse(a, "unreadable file"); }
                }
                else if (a.Kind == "rules")
                {
                    if (a.Enabled) SizeCheck(a, lim, ref budget);
                    else { long none = long.MaxValue; SizeCheck(a, lim, ref none); }
                }
                List<Addon> same;
                if (!byId.TryGetValue(a.Id, out same)) byId[a.Id] = same = new List<Addon>();
                same.Add(a);
                found.Add(a);
            }
            // D. When two or more of the 64 folders looked at read as valid addons with the same
            // id, all of them are refused, whatever enabled.json says. A folder that is "not an
            // addon" doesn't count toward a duplicate.
            foreach (var a in found)
            {
                if (byId[a.Id].Count > 1) Refuse(a, "two folders share id " + a.Id);
                r.List.Add(a);
            }
            r.List.Sort((x, y) => { int c = string.CompareOrdinal(x.Id, y.Id); return c != 0 ? c : Utf8Order(x.Folder, y.Folder); });
            // mount_all's caps, lowest ids kept: at most MaxRules, and the a field within MaxALen.
            int rules = 0, length = 0;
            bool full = false;
            foreach (var a in r.List)
            {
                if (!a.Enabled || a.Kind != "rules") continue;
                rules++;
                int add = a.Id.Length + 1 + a.Version.Length + 1 + lim.HashHex + (length > 0 ? 1 : 0);
                if (rules > lim.MaxRules) Refuse(a, "more than " + lim.MaxRules + " Rules addons");
                else if (full || length + add > lim.MaxALen) { full = true; Refuse(a, "the Rules list is too long"); }
                else length += add;
            }
            return r;
        }

        static Report Capped(Report r, string note) { r.Capped = true; r.Note = note; r.List.Clear(); r.Others.Clear(); return r; }

        static void Refuse(Addon a, string why) { a.Kind = "refused"; a.Why = why; }

        // ---------- the switches: enabled.json ----------

        const string TempSuffix = ".tmp";
        const int TempRandomBytes = 6;

        // Turns one addon on or off and returns the ids now in enabled.json. Only an addon the
        // scan lists can change, and only a Look or Rules one can go on. The file keeps the
        // other entries it had, in order; it is written in grammar E2 (EntriesBytes), which the
        // mod's reader takes as is. A file that isn't valid E2 is left alone.
        //
        // SEC3 (TASK-314): a Rules addon goes on only when consentPin is the PIN1 pin the consent
        // screen showed and it equals the pin worked out here from the files as they are now.
        // Look and Rules addons that break SEC8, SEC10 or the MZ check never go on.
        // SEC4: turning on writes {id, kind, pin, tested} for the files as they are now. Turning
        // on an addon that is already on replaces its entry: that is the "ask again" after its
        // kind or files changed.
        public static List<string> SetEnabled(string saveFolder, string id, bool on, Limits lim = null, Func<FileSystemInfo, bool> isLink = null, string consentPin = null)
        {
            lim = lim ?? new Limits();
            isLink = isLink ?? IsLink;
            if (string.IsNullOrEmpty(saveFolder)) throw new InvalidOperationException("The game's save folder is unknown on this PC.");
            var save = new DirectoryInfo(saveFolder);
            var root = new DirectoryInfo(Path.Combine(saveFolder, RootName));
            if (!save.Exists || !root.Exists) throw new InvalidOperationException("There is no rally-addons folder.");
            if (isLink(save) || isLink(root)) throw new InvalidOperationException("The addons folder is a link, which the launcher doesn't change.");
            var r = Scan(saveFolder, lim, isLink, false, false);
            if (r.Capped) throw new InvalidOperationException(r.Note);
            if (r.EnabledUnreadable) throw new InvalidOperationException("enabled.json can't be read or isn't a list the game can read, so the launcher won't change it. Close any program that has it open, fix it, or delete it to turn every addon off.");
            Addon a = null;
            int count = 0;
            foreach (var x in r.List) if (x.Id == id) { a = x; count++; }
            if (a == null) throw new InvalidOperationException("That addon isn't in the folder any more. Refresh the list.");
            if (on && (count > 1 || (a.Kind != "look" && a.Kind != "rules"))) throw new InvalidOperationException(a.Name + " can't be turned on: " + a.Why + ".");
            if (on)
            {
                Pin(root, a, a.Kind, lim, isLink);
                if (a.Blocked != null || a.Pin == AddonPin.Failed) throw new InvalidOperationException(a.Name + " can't be turned on: " + (a.Blocked ?? "its files can't be checked") + ".");
                if (a.Kind == "rules" && !string.Equals(consentPin, a.Pin, StringComparison.Ordinal))
                    throw new InvalidOperationException(consentPin == null
                        ? a.Name + " runs code, so it goes on only from its consent question, which needs its files checked first. Refresh the list (turn another add-on off if it says there are too many files to check), then turn it on again."
                        : a.Name + "'s files changed since you said yes. Refresh the list and look again.");
            }
            var target = new FileInfo(Path.Combine(root.FullName, EnabledFile));
            var entries = new List<Consent>();
            if (target.Exists)
            {
                var objs = ReadJson(target, false, lim) as List<Dictionary<string, string>>;
                entries = objs == null ? null : Entries(objs, lim);
                if (entries == null) throw new InvalidOperationException("enabled.json changed while it was read. Try again.");
            }
            entries.RemoveAll(e => e.Id == id);
            if (on) entries.Add(new Consent { Id = id, Kind = a.Kind, Pin = a.Pin, Tested = AddonPin.IsTested(a.Pin) ? "1" : "0" });
            byte[] bytes = EntriesBytes(entries);
            if (bytes.Length > lim.MaxJsonBytes) throw new InvalidOperationException("Too many addons are listed as on.");
            WriteReplace(root, target, bytes, isLink);
            return entries.Select(e => e.Id).ToList();
        }

        // A new temp file in the same folder (never an existing one, so never a link), flushed
        // to disk, then renamed over enabled.json. The temp is removed if anything fails.
        static void WriteReplace(DirectoryInfo root, FileInfo target, byte[] bytes, Func<FileSystemInfo, bool> isLink)
        {
            var rnd = new byte[TempRandomBytes];
            using (var rng = System.Security.Cryptography.RandomNumberGenerator.Create()) rng.GetBytes(rnd);
            string tmp = Path.Combine(root.FullName, EnabledFile + "." + BitConverter.ToString(rnd).Replace("-", "").ToLowerInvariant() + TempSuffix);
            try
            {
                using (var f = new FileStream(tmp, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                {
                    f.Write(bytes, 0, bytes.Length);
                    f.Flush(true);
                }
                target.Refresh();
                root.Refresh();
                if (isLink(root) || (target.Exists && isLink(target))) throw new InvalidOperationException("The addons folder changed into a link. Nothing was changed.");
                if (target.Exists) File.Replace(tmp, target.FullName, null, true);
                else File.Move(tmp, target.FullName);
                tmp = null;
            }
            catch (IOException ex) { throw new InvalidOperationException("Couldn't save enabled.json: " + ex.Message); }
            catch (UnauthorizedAccessException ex) { throw new InvalidOperationException("Couldn't save enabled.json: " + ex.Message); }
            finally
            {
                if (tmp != null) try { File.Delete(tmp); } catch (IOException) { } catch (UnauthorizedAccessException) { }
            }
        }

        // addons.lua hash_files, by size only: each file's size is checked against the addon's
        // cap, then the session budget, before it would be read; what was read stays spent.
        static void SizeCheck(Addon a, Limits lim, ref long left)
        {
            long total = 0;
            foreach (long size in a.Sizes)
            {
                if (total + size > lim.MaxHashBytes) { Refuse(a, "too big to check"); return; }
                if (size > left) { Refuse(a, "the addons together are too big to check"); return; }
                total += size;
                left -= size;
            }
        }

        // E2. enabled.json: id -> its entry. No file means every addon is off. A file that breaks
        // T or E2 anywhere (or a link) turns every addon off; no entry is skipped on its own.
        static Dictionary<string, Consent> EnabledEntries(DirectoryInfo root, Limits lim, Func<FileSystemInfo, bool> isLink, Report r)
        {
            var set = new Dictionary<string, Consent>(StringComparer.Ordinal);
            var f = new FileInfo(Path.Combine(root.FullName, EnabledFile));
            if (!f.Exists) return set;
            if (isLink(f)) { r.EnabledUnreadable = true; return set; }
            var objs = ReadJson(f, false, lim) as List<Dictionary<string, string>>;
            var list = objs == null ? null : Entries(objs, lim);
            if (list == null) { r.EnabledUnreadable = true; return set; }
            foreach (var e in list) set[e.Id] = e;
            return set;
        }

        // look_at's checks for an enabled Look or Rules addon, in the game's order and with its
        // words: the kind against the entry, then hash_files file by file (Rules: the caps, then
        // the bytes; Look: the first two bytes), the MZ check, then the pin against the entry.
        static void ConsentCheck(DirectoryInfo dir, Addon a, Limits lim, ref long budget)
        {
            if (a.Kind != a.Consent.Kind) { Refuse(a, "its kind changed since it was turned on"); a.Reconsent = true; return; }
            bool rules = a.Kind == "rules";
            long total = 0;
            using (var h = System.Security.Cryptography.SHA256.Create())
            {
                Action<byte[]> feed = b => h.TransformBlock(b, 0, b.Length, null, 0);
                feed(Encoding.ASCII.GetBytes("PIN1\n"));
                for (int i = 0; i < a.Files.Count; i++)
                {
                    string path = Path.Combine(dir.FullName, a.Files[i].Replace('/', '\\'));
                    long size = a.Sizes[i];
                    byte[] bytes = new byte[0], head;
                    if (rules)
                    {
                        if (total + size > lim.MaxHashBytes) { Refuse(a, "too big to check"); return; }
                        if (size > budget) { Refuse(a, "the addons together are too big to check"); return; }
                        bytes = head = File.ReadAllBytes(path);
                        size = bytes.LongLength;
                        budget -= size;
                        if (total + size > lim.MaxHashBytes || budget < 0) { Refuse(a, "too big to check"); return; }
                    }
                    else
                    {
                        head = new byte[0];
                        if (size >= 2)
                            using (var s = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read))
                            {
                                head = new byte[2];
                                int n = 0, k;
                                while (n < 2 && (k = s.Read(head, n, 2 - n)) > 0) n += k;
                                if (n < 2) Array.Resize(ref head, n);
                            }
                    }
                    total += size;
                    if (AddonPin.IsMz(head)) { Refuse(a, "it holds a program file"); return; }
                    feed(Encoding.ASCII.GetBytes(a.Files[i] + "\0" + size.ToString(System.Globalization.CultureInfo.InvariantCulture) + "\0"));
                    feed(bytes);
                    feed(new byte[] { 0x0A });
                }
                h.TransformFinalBlock(new byte[0], 0, 0);
                string pin = BitConverter.ToString(h.Hash).Replace("-", "").ToLowerInvariant();
                if (pin != a.Consent.Pin) { Refuse(a, "its files changed since it was turned on"); a.Reconsent = true; return; }
                a.Pin = pin;
                // S314R-1: the tag comes from the Tested list only. The entry's tested flag can be
                // written by hand, so it is for the game alone.
                a.Tested = AddonPin.IsTested(pin);
            }
        }

        // F1. id: 1-32 bytes, each a-z, 0-9 or -.
        static bool ValidId(string s, Limits lim) { return s != null && s.Length >= 1 && s.Length <= lim.MaxId && IdRx.IsMatch(s); }

        // T1: at most MaxJsonBytes, size first, then a capped read; then StrictJson. null when
        // the file is unreadable.
        static object ReadJson(FileInfo f, bool wantObject, Limits lim)
        {
            try
            {
                if (f.Length > lim.MaxJsonBytes) return null;
                byte[] b;
                using (var s = new FileStream(f.FullName, FileMode.Open, FileAccess.Read, FileShare.Read))
                {
                    b = new byte[lim.MaxJsonBytes + 1];
                    int n = 0, k;
                    while (n < b.Length && (k = s.Read(b, n, b.Length - n)) > 0) n += k;
                    if (n > lim.MaxJsonBytes) return null;
                    Array.Resize(ref b, n);
                }
                return StrictJson(b, wantObject, lim);
            }
            catch (Exception ex)
            {
                if (IsReadError(ex)) return null;
                throw;
            }
        }

        // One folder -> an addon, or null (not an addon).
        static Addon LookAt(DirectoryInfo dir, Dictionary<string, Consent> enabled, Limits lim, Func<FileSystemInfo, bool> isLink)
        {
            var mf = new FileInfo(Path.Combine(dir.FullName, Manifest));
            if (!mf.Exists || isLink(mf)) return null;
            var t = ReadJson(mf, true, lim) as Dictionary<string, string>;
            if (t == null) return null;
            // F. Any field missing makes the folder "not an addon".
            string id, name, version;
            t.TryGetValue("id", out id);
            t.TryGetValue("name", out name);
            t.TryGetValue("version", out version);
            if (!ValidId(id, lim)) return null;                                                               // F1
            if (name == null || name.Length < 1 || Encoding.UTF8.GetByteCount(name) > lim.MaxName || !ValidNamePoints(name)) return null;   // F2: 1-32 bytes
            if (!ValidVersion(version, lim)) return null;
            Consent consent;
            enabled.TryGetValue(id, out consent);
            var a = new Addon { Id = id, Name = name, Version = version, Folder = dir.Name, Enabled = consent != null, Consent = consent };
            var files = new List<KeyValuePair<string, long>>();
            bool link;
            string why = ListFiles(dir, lim, isLink, files, out link);
            if (why != null) { Refuse(a, why); a.RawKind = a.Kind; return a; }
            foreach (var f in files) { a.Files.Add(f.Key); a.Sizes.Add(f.Value); }
            string kind = Classify(a.Files, out why);
            if (kind == "refused") Refuse(a, why);
            else if (link) { a.Kind = "unchecked"; a.Why = "it holds a link, which the launcher doesn't follow"; }
            else a.Kind = kind;
            a.RawKind = a.Kind;
            return a;
        }

        // F3. version: X.Y.Z, each part 1-4 ASCII digits.
        static bool ValidVersion(string v, Limits lim)
        {
            if (v == null) return false;
            var m = VersionRx.Match(v);
            if (!m.Success) return false;
            for (int i = 1; i <= 3; i++) if (m.Groups[i].Value.Length > lim.MaxVersionPart) return false;
            return true;
        }

        // Every file under dir as a '/' path, with the mod's bounds; a link is listed by name
        // (so its top-level name still counts) but never entered. Returns why, or null.
        internal static string ListFiles(DirectoryInfo dir, Limits lim, Func<FileSystemInfo, bool> isLink, List<KeyValuePair<string, long>> files, out bool link)
        {
            link = false;
            int entries = 0;
            var stack = new Stack<KeyValuePair<string, int>>();
            stack.Push(new KeyValuePair<string, int>("", 0));
            while (stack.Count > 0)
            {
                var top = stack.Pop();
                if (top.Value > lim.MaxDepth) return "folders too deep";
                // The game counts a whole folder's entries before it walks them; read no more than
                // would pass that count (S259L-3).
                var items = new List<FileSystemInfo>();
                try
                {
                    foreach (var it in new DirectoryInfo(top.Key == "" ? dir.FullName : Path.Combine(dir.FullName, top.Key.Replace('/', '\\'))).EnumerateFileSystemInfos())
                    {
                        items.Add(it);
                        if (entries + items.Count > lim.MaxEntries) return "too many folder entries";
                    }
                }
                catch (Exception ex) { if (!IsReadError(ex)) throw; return "unreadable folder"; }
                entries += items.Count;
                foreach (var it in items)
                {
                    string rel = top.Key == "" ? it.Name : top.Key + "/" + it.Name;
                    // A linked folder counts as a folder of that name ("<name>/"), so the top-level
                    // folder rules still apply to it; its contents are never listed.
                    if (isLink(it)) { link = true; files.Add(new KeyValuePair<string, long>(it is DirectoryInfo ? rel + "/" : rel, 0)); continue; }
                    if (it is DirectoryInfo) stack.Push(new KeyValuePair<string, int>(rel, top.Value + 1));
                    else
                    {
                        files.Add(new KeyValuePair<string, long>(rel, ((FileInfo)it).Length));
                        if (files.Count > lim.MaxFiles) return "too many files";
                    }
                }
            }
            files.Sort((x, y) => Utf8Order(x.Key, y.Key));   // O3
            return null;
        }

        // addons.lua classify: "look" | "rules", or "refused" and why.
        // Per file, in path order, as the game does: the top-level rules, then SEC8 for each name
        // part, then two paths that differ only in A-Z case, then the SEC10 extension list. A
        // link is listed by name with a trailing '/' and gets the top-level rules only.
        public static string Classify(IList<string> files, out string why)
        {
            why = null;
            bool rules = false;
            var folded = new HashSet<string>(StringComparer.Ordinal);
            foreach (var rel in files)
            {
                int slash = rel.IndexOf('/');
                string top = slash < 0 ? null : rel.Substring(0, slash);
                if (top == null)
                {
                    if (rel != Manifest && rel != Entry) { why = "a top-level file other than addon.json / addon.lua"; return "refused"; }
                }
                else if (AsciiLower(top) == "mod") { why = "it changes the co-op mod"; return "refused"; }
                else if (AsciiLower(top).StartsWith(RootName, StringComparison.Ordinal)) { why = "it holds an addons folder"; return "refused"; }
                if (rel.EndsWith("/", StringComparison.Ordinal)) continue;
                foreach (var c in rel.Split(new[] { '/' }, StringSplitOptions.RemoveEmptyEntries))
                    if (BadComponent(c)) { why = "a file or folder name add-ons can't use"; return "refused"; }
                if (!folded.Add(AsciiLower(rel))) { why = "two files differ only in letter case"; return "refused"; }
                if (rel != Manifest)
                {
                    // The game's (rest or rel):match("%.([^./]+)$"): the text after the last dot,
                    // when it holds no '/'.
                    string rest = slash < 0 ? rel : rel.Substring(slash + 1);
                    int dot = rest.LastIndexOf('.');
                    string ext = dot < 0 ? null : AsciiLower(rest.Substring(dot + 1));
                    if (string.IsNullOrEmpty(ext) || ext.IndexOf('/') >= 0 || !AddonPin.AllowedExt.Contains(ext)) { why = "a file type add-ons can't hold"; return "refused"; }
                    if (!LookExt.Contains(ext)) rules = true;
                }
            }
            return rules ? "rules" : "look";
        }

        // addons.lua bad_component (SEC8): 1-255 of A-Z a-z 0-9 . _ -, no dot first or last,
        // no Windows device name before the first dot.
        static readonly Regex ComponentRx = new Regex(@"^[A-Za-z0-9._-]+\z", RegexOptions.CultureInvariant);
        static bool BadComponent(string c)
        {
            if (c.Length > AddonPin.MaxComponent || !ComponentRx.IsMatch(c)) return true;
            if (c[0] == '.' || c[c.Length - 1] == '.') return true;
            return AddonPin.IsDeviceName(c);
        }

        // Lua's string.lower in the C locale: A-Z only.
        static string AsciiLower(string s)
        {
            var c = s.ToCharArray();
            for (int i = 0; i < c.Length; i++) if (c[i] >= 'A' && c[i] <= 'Z') c[i] = (char)(c[i] + 32);
            return new string(c);
        }

        static bool IsReadError(Exception ex)
        {
            return ex is IOException || ex is UnauthorizedAccessException || ex is System.Security.SecurityException;
        }
    }
}
