// Home's co-op progress (TASK-554): stars, stars available and the next co-op level of each
// installed game, read from the co-op saves in KR1's save folder. Built to
// release/launcher/progress-design.md; the security review's build checklist is B1-B11
// (TASK-554 design security review).
//
// Read only: the one open is FileMode.Open with FileAccess.Read and a share mode that never
// stands in the game's way (B2). The saves are Lua text that the game runs; this file never runs
// them. It checks them against the one shape klua.persistence writes (lib/klua/persistence.lua:31-101)
// with an iterative parser (no recursion anywhere in this file, B4) and keeps two small maps.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Text;
using System.Threading;

namespace CoopLauncher
{
    // One game's co-op save and the game's own constants, from the 2026 game files
    // (kr1/game_settings.lua, kr2/game_settings.lua, kr3/game_settings.lua in each exe).
    internal sealed class GameLimits
    {
        public string Key;          // the launcher's own key (Games.cs), never text from a file
        public string File;         // a constant name in KR1's save folder (B1)
        public int LastLevel;       // GS.last_level
        public int MaxDifficulty;   // GS.max_difficulty on desktop
        public int MaxStars;        // GS.max_stars
    }

    // What the page gets for one game. Why is the log word of a failure, or null; never sent.
    internal sealed class CoopCount
    {
        public bool Started;
        public int Stars, Max, Next;
        public string Why;
    }

    internal static class CoopProgress
    {
        public const int MaxBytes = 1024 * 1024;   // the cap FindCustomScript uses
        public const int MaxDepth = 16, MaxTokens = 200000, MaxNumber = 32, MaxString = 4096, MaxComment = 256;
        public const int MaxLevelKey = 99;         // level keys kept: whole numbers 1 to 99
        public const int CountBelow = 80;          // U.count_stars counts levels[i] for i < 80 (utils.lua:1127)
        public const int StarsMax = 3;             // stars of one level
        public const int RetryMs = 250;            // one retry after a torn read
        // File attribute bits, as numbers: .NET 4.8's enum has no names for the two Recall bits (B3).
        const int AttrLink = 0x400, AttrOffline = 0x1000, AttrRecallOnOpen = 0x40000, AttrRecallOnDataAccess = 0x400000;

        // kr1: the game's slot 9 (mod/coop/save_sync.lua:6). krf, kro: the One Kingdom saves, also in
        // KR1's save folder (mod/coop/fuse_switch.lua:24-30, :78). In GameSpec.All order.
        public static readonly GameLimits[] Games =
        {
            new GameLimits { Key = "kr1", File = "slot_9.lua", LastLevel = 26, MaxDifficulty = 3, MaxStars = 130 },
            new GameLimits { Key = "krf", File = "rally_krf.lua", LastLevel = 22, MaxDifficulty = 3, MaxStars = 110 },
            new GameLimits { Key = "kro", File = "rally_kro.lua", LastLevel = 22, MaxDifficulty = 4, MaxStars = 110 },
        };

        // The words a failure logs (B7); one line per game per run at most.
        public static readonly string[] Words = { "link", "cloud", "large", "unreadable", "malformed" };
        static readonly int[] _logged = new int[3];

        // The `progress` reply: one entry per installed game, five keys, whole numbers and a bool.
        public static Dictionary<string, object> Reply(string saveFolder, ICollection<string> installed,
            Func<FileSystemInfo, bool> isLink = null, Func<FileInfo, int> attributes = null)
        {
            var list = new List<object>();
            for (int i = 0; i < Games.Length; i++)
            {
                var g = Games[i];
                if (installed == null || !installed.Contains(g.Key)) continue;
                var c = Read(saveFolder, g, isLink, attributes);
                if (c.Why != null && Interlocked.Exchange(ref _logged[i], 1) == 0) Log.Info("progress " + g.Key + ": " + c.Why);
                list.Add(new Dictionary<string, object> { { "game", g.Key }, { "started", c.Started }, { "stars", c.Stars }, { "max", c.Max }, { "next", c.Next } });
            }
            return new Dictionary<string, object> { { "games", list } };
        }

        // One game's count. Never throws: every failure is zeros and a log word (B7). isLink and
        // attributes stand in for the file system's answers in tests; whileOpen runs in tests while the
        // handle is open (the game's own write must still go through, B9). Production passes none.
        public static CoopCount Read(string saveFolder, GameLimits g, Func<FileSystemInfo, bool> isLink = null, Func<FileInfo, int> attributes = null,
            Action whileOpen = null)
        {
            try
            {
                for (int attempt = 0; ; attempt++)
                {
                    byte[] buf;
                    int n;
                    string why = Load(saveFolder, g.File, isLink, attributes, whileOpen, out buf, out n);
                    if (why == Missing) return Zero(g, null);
                    if (why != null) return Zero(g, why);
                    var save = Parse(buf, n);
                    if (save != null) return Count(save, g);
                    if (attempt >= 1) return Zero(g, "malformed");
                    // The game writes in place (storage_io_generic.lua:94): a read can catch it half
                    // written. The handle is already closed here (B6).
                    Thread.Sleep(RetryMs);
                }
            }
            catch (IOException) { return Zero(g, "unreadable"); }
            catch (UnauthorizedAccessException) { return Zero(g, "unreadable"); }
            catch (NotSupportedException) { return Zero(g, "unreadable"); }
            catch (Exception) { return Zero(g, "malformed"); }
        }

        static CoopCount Zero(GameLimits g, string why)
        {
            return new CoopCount { Started = false, Stars = 0, Max = g.MaxStars, Next = 0, Why = why };
        }

        const string Missing = "";

        // The file's bytes in buf[0..n), or a log word, or Missing (no folder or no file: not started).
        static string Load(string saveFolder, string fileName, Func<FileSystemInfo, bool> isLink, Func<FileInfo, int> attributes, Action whileOpen, out byte[] buf, out int n)
        {
            buf = null;
            n = 0;
            if (string.IsNullOrEmpty(saveFolder)) return Missing;
            if (SelfUpdate.IsReparse(saveFolder)) return "link";
            var f = new FileInfo(Path.Combine(saveFolder, fileName));
            if (!f.Exists) return Missing;
            int attr = attributes != null ? attributes(f) : (int)f.Attributes;
            if ((attr & AttrLink) != 0 || (isLink != null && isLink(f))) return "link";
            if ((attr & (AttrOffline | AttrRecallOnOpen | AttrRecallOnDataAccess)) != 0) return "cloud";
            return ReadCapped(f, MaxBytes, FileShare.ReadWrite | FileShare.Delete, whileOpen, out buf, out n) ? null : "large";
        }

        // The capped read for a file the game may be writing; AddonImport.FindCustomScript uses it
        // too (S554-7). False when the file is over max, before or during the read (it may have
        // grown since the length check). Read-only callers pass ReadWrite | Delete so the game can write
        // or delete the file while this handle is open (design section 2 step 5); a caller that writes
        // the file back passes Read, so it never reads a half-written file (S562-1). Throws on an
        // unreadable file.
        internal static bool ReadCapped(FileInfo f, int max, FileShare share, Action whileOpen, out byte[] buf, out int n)
        {
            buf = null;
            n = 0;
            if (f.Length > max) return false;
            buf = new byte[max + 1];
            using (var s = new FileStream(f.FullName, FileMode.Open, FileAccess.Read, share, 4096, FileOptions.SequentialScan))
            {
                if (whileOpen != null) whileOpen();
                int k;
                while (n < buf.Length && (k = s.Read(buf, n, buf.Length - n)) > 0) n += k;
            }
            return n <= max;
        }

        // ---------- counting (design section 4: save_sync.count_with_coop_won with clamps) ----------

        static bool Present(Field f) { return f.Kind != FieldAbsent; }

        static bool WholeIn(Field f, int lo, int hi)
        {
            return f.Kind == FieldNumber && f.Value >= lo && f.Value <= hi && f.Value == Math.Floor(f.Value);
        }

        public static CoopCount Count(Save s, GameLimits g)
        {
            long stars = 0;
            for (int i = 1; i < CountBelow && i <= MaxLevelKey; i++)
            {
                var e = s.Levels[i];
                if (!e.Table) continue;
                if (WholeIn(e.Stars, 0, StarsMax)) stars += (int)e.Stars.Value;
                if (Present(e.M2)) stars++;
                if (Present(e.M3)) stars++;
            }
            bool started = false;
            int next = 0;
            for (int i = 1; i <= g.LastLevel && i <= MaxLevelKey; i++)
            {
                Entry l = s.Levels[i], w = s.Won[i];
                bool wonInCoop = w.Table && WholeIn(w.M1, 1, g.MaxDifficulty);
                if (w.Table && !l.Has)
                {
                    if (WholeIn(w.Stars, 0, StarsMax)) stars += (int)w.Stars.Value;
                    if (WholeIn(w.M2, 1, g.MaxDifficulty)) stars++;
                    if (WholeIn(w.M3, 1, g.MaxDifficulty)) stars++;
                }
                if ((l.Table && Present(l.M1)) || wonInCoop) started = true;
                if (next == 0 && l.Table && !Present(l.M1) && !wonInCoop) next = i;
            }
            if (stars < 0) stars = 0;
            if (stars > g.MaxStars) stars = g.MaxStars;
            return new CoopCount { Started = started, Stars = (int)stars, Max = g.MaxStars, Next = next };
        }

        // ---------- parsing (design section 3) ----------

        public const byte FieldAbsent = 0, FieldNumber = 1, FieldOther = 2;

        // A kept value: absent (nil, false or no key), a number (inf and nan included), or present
        // but not a number (a string, true or a table).
        public struct Field
        {
            public byte Kind;
            public double Value;
        }

        // levels[i] or coop_won[i]: Has when the key holds a non-nil value, Table when it is a table.
        public sealed class Entry
        {
            public bool Has, Table;
            public Field Stars, M1, M2, M3;
            public void Reset() { Has = Table = false; Stars = M1 = M2 = M3 = new Field(); }
        }

        // The two maps the parser keeps, at most 99 entries each; nothing is keyed by file text.
        public sealed class Save
        {
            public readonly Entry[] Levels = NewMap(), Won = NewMap();

            static Entry[] NewMap()
            {
                var m = new Entry[MaxLevelKey + 1];
                for (int i = 0; i < m.Length; i++) m[i] = new Entry();
                return m;
            }

            public Entry[] Map(int which) { return which == 0 ? Levels : Won; }
        }

        // Where a value goes, from the table it sits in and its key.
        const int TNone = 0, TRoot = 1, TMap = 2, TEntry = 3, TField = 4;
        // What a table on the stack is.
        const int RTop = 0, RMap = 1, REntry = 2, ROther = 3;

        static readonly byte[] KeyLevels = Encoding.ASCII.GetBytes("levels"), KeyWon = Encoding.ASCII.GetBytes("coop_won"),
            KeyStars = Encoding.ASCII.GetBytes("stars");

        // The parsed save, or null when the text isn't exactly the writer's shape or passes a limit.
        public static Save Parse(byte[] b, int n)
        {
            if (b == null || n < 0 || n > b.Length || n > MaxBytes) return null;
            return new Parser(b, n).Run();
        }

        sealed class Parser
        {
            readonly byte[] b;
            readonly int n;
            int p, tokens, depth;
            readonly Save save = new Save();
            // The table stack: what each open table is, and for a map or entry which map and index.
            readonly int[] role = new int[MaxDepth + 1], which = new int[MaxDepth + 1], index = new int[MaxDepth + 1];
            // The last token read: a word, a string or a number (start and length in b).
            int tokStart, tokLen;

            public Parser(byte[] bytes, int count) { b = bytes; n = count; }

            bool Token()
            {
                if (tokens >= MaxTokens) return false;
                tokens++;
                return true;
            }

            void SkipWs()
            {
                while (p < n && (b[p] == ' ' || b[p] == '\t' || b[p] == '\r' || b[p] == '\n')) p++;
            }

            bool Punct(byte c)
            {
                if (p >= n || b[p] != c || !Token()) return false;
                p++;
                return true;
            }

            static bool WordByte(byte c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_'; }

            // A bare word: letters, digits and _. The longest word the grammar has is "return", so a
            // word over 16 bytes fails at once.
            bool Word()
            {
                if (p >= n || !((b[p] >= 'a' && b[p] <= 'z') || (b[p] >= 'A' && b[p] <= 'Z') || b[p] == '_') || !Token()) return false;
                tokStart = p;
                while (p < n && WordByte(b[p]))
                {
                    if (p - tokStart >= 16) return false;
                    p++;
                }
                tokLen = p - tokStart;
                return true;
            }

            bool Is(byte[] w) { return Same(tokStart, tokLen, w); }
            bool Is(string w) { return Same(tokStart, tokLen, Encoding.ASCII.GetBytes(w)); }

            bool Same(int start, int len, byte[] w)
            {
                if (len != w.Length) return false;
                for (int i = 0; i < len; i++) if (b[start + i] != w[i]) return false;
                return true;
            }

            // ["-"] DIGITS ["." DIGITS] [("e"|"E") ["+"|"-"] DIGITS], at most MaxNumber bytes, finite.
            bool Number(out double d)
            {
                d = 0;
                if (!Token()) return false;
                int start = p;
                if (p < n && b[p] == '-') { if (!Grow(start)) return false; }
                if (!Digits(start)) return false;
                if (p < n && b[p] == '.') { if (!Grow(start) || !Digits(start)) return false; }
                if (p < n && (b[p] == 'e' || b[p] == 'E'))
                {
                    if (!Grow(start)) return false;
                    if (p < n && (b[p] == '+' || b[p] == '-')) { if (!Grow(start)) return false; }
                    if (!Digits(start)) return false;
                }
                if (p < n && WordByte(b[p])) return false;   // 0x10, 1f, 12abc
                string text = Encoding.ASCII.GetString(b, start, p - start);
                // TryParse, not Parse: .NET Framework throws on overflow (S554-2). The result must be finite.
                if (!double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out d)) return false;
                return !double.IsNaN(d) && !double.IsInfinity(d);
            }

            // One more byte of a number, checked against the length limit before it is taken.
            bool Grow(int start)
            {
                if (p - start >= MaxNumber) return false;
                p++;
                return true;
            }

            bool Digits(int start)
            {
                if (p >= n || b[p] < '0' || b[p] > '9') return false;
                while (p < n && b[p] >= '0' && b[p] <= '9') { if (!Grow(start)) return false; }
                return true;
            }

            // '"' { plain byte except '"' '\' CR LF | escape } '"', at most MaxString bytes between the
            // quotes. Skipped in place; tokStart and tokLen mark the raw text for the three key names.
            bool Str()
            {
                if (p >= n || b[p] != '"' || !Token()) return false;
                p++;
                int start = p;
                while (true)
                {
                    if (p >= n) return false;
                    byte c = b[p];
                    if (c == '"') break;
                    if (p - start >= MaxString) return false;
                    if (c == '\r' || c == '\n') return false;
                    if (c != '\\') { p++; continue; }
                    if (p + 1 >= n) return false;
                    byte e = b[p + 1];
                    if (e == '"' || e == '\\' || e == 'n' || e == 'r' || e == 't' || e == 'a' || e == 'b' || e == 'f' || e == 'v' || e == '\n')
                    {
                        if (p + 2 - start > MaxString) return false;
                        p += 2;
                        continue;
                    }
                    if (e < '0' || e > '9') return false;
                    int q = p + 1, v = 0;
                    while (q < n && q < p + 4 && b[q] >= '0' && b[q] <= '9') { v = v * 10 + (b[q] - '0'); q++; }
                    if (v > 255 || q - start > MaxString) return false;
                    p = q;
                }
                tokStart = start;
                tokLen = p - start;
                p++;
                return true;
            }

            // After nil only: "--[[" { byte } "]]", at most MaxComment bytes inside.
            bool CommentAfterNil()
            {
                int back = p;
                SkipWs();
                if (p + 1 >= n || b[p] != '-' || b[p + 1] != '-') { p = back; return true; }
                if (p + 3 >= n || b[p + 2] != '[' || b[p + 3] != '[' || !Token()) return false;
                p += 4;
                int start = p;
                while (true)
                {
                    if (p + 1 >= n) return false;
                    if (b[p] == ']' && b[p + 1] == ']') break;
                    if (p - start >= MaxComment) return false;
                    p++;
                }
                p += 2;
                return true;
            }

            // A table opens: one more on the stack, checked against the depth limit first.
            bool Open(int r, int w, int i)
            {
                if (depth >= MaxDepth || !Punct((byte)'{')) return false;
                depth++;
                role[depth] = r;
                which[depth] = w;
                index[depth] = i;
                return true;
            }

            static void Set(Entry e, int field, byte kind, double v)
            {
                var f = new Field { Kind = kind, Value = v };
                if (field == 0) e.Stars = f;
                else if (field == 1) e.M1 = f;
                else if (field == 2) e.M2 = f;
                else e.M3 = f;
            }

            // One value for a target. A table pushes a frame (opened = true); the caller then reads its
            // body in the main loop. tw, ti, tf: the target's map, index and field.
            bool Value(int target, int tw, int ti, int tf, out bool opened)
            {
                opened = false;
                if (p >= n) return false;
                byte c = b[p];
                Entry e = (target == TEntry || target == TField) ? save.Map(tw)[ti] : null;
                if (target == TMap) { var m = save.Map(tw); for (int i = 0; i < m.Length; i++) m[i].Reset(); }
                if (target == TEntry) e.Reset();
                if (c == '{')
                {
                    int r = target == TRoot ? RTop : target == TMap ? RMap : target == TEntry ? REntry : ROther;
                    if (!Open(r, tw, ti)) return false;
                    opened = true;
                    if (target == TEntry) { e.Has = true; e.Table = true; }
                    if (target == TField) Set(e, tf, FieldOther, 0);
                    return true;
                }
                byte kind;
                double v = 0;
                if (c == '"') { if (!Str()) return false; kind = FieldOther; }
                else if (c == '-' && p + 1 < n && (b[p + 1] == 'i' || b[p + 1] == 'n'))
                {
                    // -inf, -nan: LuaJIT's tostring of a non-finite number (S554-3).
                    p++;
                    if (!Word() || !(Is("inf") || Is("nan"))) return false;
                    kind = FieldNumber;
                    v = Is("inf") ? double.NegativeInfinity : double.NaN;
                }
                else if (c == '-' || (c >= '0' && c <= '9')) { if (!Number(out v)) return false; kind = FieldNumber; }
                else
                {
                    if (!Word()) return false;
                    if (Is("true")) kind = FieldOther;
                    else if (Is("false")) kind = FieldAbsent;
                    else if (Is("inf")) { kind = FieldNumber; v = double.PositiveInfinity; }
                    else if (Is("nan")) { kind = FieldNumber; v = double.NaN; }
                    else if (Is("nil"))
                    {
                        if (!CommentAfterNil()) return false;
                        if (target == TEntry) return true;   // reset above: no value
                        if (target == TField) Set(e, tf, FieldAbsent, 0);
                        return true;
                    }
                    else return false;
                }
                if (target == TEntry) e.Has = true;
                if (target == TField) Set(e, tf, kind, v);
                return true;
            }

            public Save Run()
            {
                bool opened;
                SkipWs();
                if (!Word() || !Is("local")) return null;
                SkipWs();
                if (!Word() || !Is("obj1")) return null;
                SkipWs();
                if (!Punct((byte)'=')) return null;
                SkipWs();
                if (!Value(TRoot, 0, 0, 0, out opened)) return null;
                while (depth > 0)
                {
                    SkipWs();
                    if (p < n && b[p] == '}')
                    {
                        if (!Punct((byte)'}')) return null;
                        depth--;
                        if (depth > 0)
                        {
                            SkipWs();
                            if (!Punct((byte)';')) return null;
                        }
                        continue;
                    }
                    if (!Punct((byte)'[')) return null;
                    SkipWs();
                    // key := number | string | "true" | "false"
                    int r = role[depth], target = TNone, tw = which[depth], ti = index[depth], tf = 0;
                    if (p < n && b[p] == '"')
                    {
                        if (!Str()) return null;
                        if (r == RTop && Is(KeyLevels)) { target = TMap; tw = 0; }
                        else if (r == RTop && Is(KeyWon)) { target = TMap; tw = 1; }
                        else if (r == REntry && Is(KeyStars)) { target = TField; tf = 0; }
                    }
                    else if (p < n && (b[p] == '-' || (b[p] >= '0' && b[p] <= '9')))
                    {
                        double k;
                        if (!Number(out k)) return null;
                        bool whole = k == Math.Floor(k);
                        if (r == RMap && whole && k >= 1 && k <= MaxLevelKey) { target = TEntry; ti = (int)k; }
                        else if (r == REntry && whole && k >= 1 && k <= 3) { target = TField; tf = (int)k; }
                    }
                    else
                    {
                        if (!Word() || !(Is("true") || Is("false"))) return null;
                    }
                    SkipWs();
                    if (!Punct((byte)']')) return null;
                    SkipWs();
                    if (!Punct((byte)'=')) return null;
                    SkipWs();
                    if (!Value(target, tw, ti, tf, out opened)) return null;
                    if (opened) continue;
                    SkipWs();
                    if (!Punct((byte)';')) return null;
                }
                SkipWs();
                if (!Word() || !Is("return")) return null;
                SkipWs();
                if (!Word() || !Is("obj1")) return null;
                SkipWs();
                return p == n ? save : null;
            }
        }

        // ---------- the host side: one read at a time, and a 2 s cache (S554-1) ----------

        public sealed class Gate
        {
            public const int CacheMs = 2000;
            static readonly Stopwatch Clock = Stopwatch.StartNew();
            readonly Func<long> _now;
            readonly object _lk = new object();   // guards _last and _at only; nothing runs under it
            object _last;
            long _at;
            int _busy;

            public Gate(Func<long> nowMs = null) { _now = nowMs ?? (() => Clock.ElapsedMilliseconds); }

            // The last result while it is under 2 s old; else one read. A call while a read runs gets
            // the last result (or no games) instead of starting a second read.
            public object Get(Func<object> read)
            {
                lock (_lk) if (_last != null && _now() - _at < CacheMs) return _last;
                if (Interlocked.CompareExchange(ref _busy, 1, 0) != 0)
                    lock (_lk) return _last ?? new Dictionary<string, object> { { "games", new List<object>() } };
                try
                {
                    var r = read();
                    lock (_lk) { _last = r; _at = _now(); }
                    return r;
                }
                finally { Interlocked.Exchange(ref _busy, 0); }
            }
        }
    }
}
