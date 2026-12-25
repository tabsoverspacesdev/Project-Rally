// Addon pins and file rules for TASK-314 (docs/design/addons-and-versions.md CM4, SEC3, SEC8,
// SEC10). Read only: nothing here writes a file.
//
// PIN1 (CM4), the one hash format, byte for byte as the game computes it (T3):
//   SHA-256 over the ASCII header "PIN1\n", then for each file, sorted by the path's bytes:
//   the path (relative, '/'-separated, case kept), 0x00, the size in decimal ASCII (no sign,
//   no leading zeros, "0" when empty), 0x00, the file's raw bytes, 0x0A.
//   Look addons hash the same way with no file bytes (names and sizes only).
//   An unreadable file, a link, a cap or a broken file rule gives "!failed", which never matches.
// The shared test vector is in tests/AddonsTests.cs (PinVector) and in the TASK-314 Log.
//
// The pin stops an earlier yes from carrying over to changed files. It is not a security
// boundary (SEC5): anything running as the player can rewrite the files and enabled.json too.
using System;
using System.Collections.Generic;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;

namespace CoopLauncher
{
    internal static class AddonPin
    {
        public const string Failed = "!failed";
        static readonly byte[] Header = Encoding.ASCII.GetBytes("PIN1\n");

        // SEC10: the file extensions the vanilla 6.4.46 exe holds (its 1,444 file entries, read
        // from the pinned directory: c csv fbin lua md ogg otf png ttf txt vbin), plus jpg, which
        // the design names. Lower case; a file's extension is compared after ASCII lower-casing.
        public static readonly HashSet<string> AllowedExt = new HashSet<string>(StringComparer.Ordinal) {
            "c", "csv", "fbin", "jpg", "lua", "md", "ogg", "otf", "png", "ttf", "txt", "vbin" };

        // The Tested in co-op list (CM4): SHA-256 PIN1 values of addons that passed the TASK-314
        // test plan on this release, with the id they were tested under. Hashes and ids only,
        // never a URL (SEC11). It ships inside the signed release. Empty until T5 adds entries.
        static readonly string[][] TestedList = new string[0][];

        // Tests swap the list; the launcher never does.
        internal static string[][] TestedOverride { get; set; }

        public static bool IsTested(string pin)
        {
            if (pin == null || pin.Length != 64) return false;
            foreach (var e in TestedOverride ?? TestedList)
                if (e.Length == 2 && string.Equals(e[1], pin, StringComparison.Ordinal)) return true;
            return false;
        }

        // ---------- SEC8: one path ----------

        static readonly Regex ComponentRx = new Regex(@"^[A-Za-z0-9._-]+\z", RegexOptions.CultureInvariant);
        static readonly Regex DeviceRx = new Regex(@"^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\..*)?\z", RegexOptions.CultureInvariant | RegexOptions.IgnoreCase);
        static readonly Regex ShortNameRx = new Regex(@"~[0-9]", RegexOptions.CultureInvariant);
        public const int MaxComponent = 255;

        // A Windows device name, with any extension (CON, nul.txt, COM1 ...).
        public static bool IsDeviceName(string c) { return DeviceRx.IsMatch(c ?? ""); }

        // Why a relative '/' path breaks SEC8, or null. maxDepth counts folders (the mod's
        // MAX_DEPTH, 16): "a/b.png" has depth 1.
        public static string PathProblem(string rel, int maxDepth)
        {
            if (string.IsNullOrEmpty(rel)) return "an empty name";
            var parts = rel.Split('/');
            if (parts.Length - 1 > maxDepth) return "folders too deep";
            foreach (var c in parts)
            {
                if (c.Length == 0) return "an empty name part";
                if (c.Length > MaxComponent) return "a name longer than " + MaxComponent + " characters";
                if (c.IndexOf(':') >= 0) return "a ':' in a name";
                if (!ComponentRx.IsMatch(c)) return "a name with characters other than A-Z, a-z, 0-9, '.', '_' and '-'";
                if (c[0] == '.') return "a name starting with '.'";
                if (c[c.Length - 1] == '.') return "a name ending in '.'";
                if (DeviceRx.IsMatch(c)) return "a Windows device name";
                if (ShortNameRx.IsMatch(c)) return "a short (8.3) name";
            }
            return null;
        }

        // SEC7/SEC8 normalisation for duplicates: '\' as '/', trailing dots and spaces cut from
        // each part, then ASCII lower case (non-ASCII is lowered too, so it can't slip past).
        public static string FoldName(string rel)
        {
            var parts = rel.Replace('\\', '/').Split('/');
            for (int i = 0; i < parts.Length; i++) parts[i] = parts[i].TrimEnd('.', ' ').ToLowerInvariant();
            return string.Join("/", parts);
        }

        // The extension SEC10 checks: after the last '.', ASCII lower case; null when none.
        public static string Ext(string rel)
        {
            int slash = rel.LastIndexOf('/');
            string name = rel.Substring(slash + 1);
            int dot = name.LastIndexOf('.');
            if (dot < 0 || dot == name.Length - 1) return null;
            var c = name.Substring(dot + 1).ToCharArray();
            for (int i = 0; i < c.Length; i++) if (c[i] >= 'A' && c[i] <= 'Z') c[i] = (char)(c[i] + 32);
            return new string(c);
        }

        // Why a file set breaks SEC8 or SEC10 by name, or null. addon.json at the top is the
        // manifest and needs no allowed extension.
        public static string SetProblem(IList<string> rels, int maxDepth)
        {
            var folded = new HashSet<string>(StringComparer.Ordinal);
            foreach (var rel in rels)
            {
                string p = PathProblem(rel, maxDepth);
                if (p != null) return p;
                if (!folded.Add(FoldName(rel))) return "two files whose names differ only in letter case";
                if (rel == Addons.Manifest) continue;
                string ext = Ext(rel);
                if (ext == null || !AllowedExt.Contains(ext)) return "a file of a type the game doesn't use (." + (ext ?? "") + ")";
            }
            return null;
        }

        // ---------- PIN1 ----------

        public sealed class Result
        {
            public string Pin = Failed;   // 64 lowercase hex, or Failed
            public string Problem;        // why Failed, or null
            public long Bytes;            // file bytes read (Rules only)
            public bool Tested;
        }

        // PIN1 over files already in memory (the test vector and the importer's output).
        public static string FromBytes(IList<KeyValuePair<string, byte[]>> files, bool look)
        {
            var sorted = new List<KeyValuePair<string, byte[]>>(files);
            sorted.Sort((x, y) => ByteOrder(x.Key, y.Key));
            using (var h = SHA256.Create())
            {
                h.TransformBlock(Header, 0, Header.Length, null, 0);
                foreach (var f in sorted)
                {
                    Feed(h, Encoding.ASCII.GetBytes(f.Key + "\0" + f.Value.Length.ToString(System.Globalization.CultureInfo.InvariantCulture) + "\0"));
                    if (!look) Feed(h, f.Value);
                    Feed(h, new byte[] { 0x0A });
                }
                h.TransformFinalBlock(new byte[0], 0, 0);
                return Hex(h.Hash);
            }
        }

        // PIN1 of an addon folder, from the same listing the Addons scan uses (SEC6), plus the
        // SEC8/SEC10 names and the MZ check. Rules reads every byte; Look reads two per file.
        public static Result ForFolder(DirectoryInfo dir, bool look, Addons.Limits lim, Func<FileSystemInfo, bool> isLink)
        {
            var r = new Result();
            var files = new List<KeyValuePair<string, long>>();
            bool link;
            string why;
            try { why = Addons.ListFiles(dir, lim, isLink, files, out link); }
            catch (Exception ex) { if (!IsReadError(ex)) throw; r.Problem = "unreadable"; return r; }
            if (why != null) { r.Problem = why; return r; }
            if (link) { r.Problem = "it holds a link"; return r; }
            var rels = new List<string>();
            foreach (var f in files) rels.Add(f.Key);
            if ((why = SetProblem(rels, lim.MaxDepth)) != null) { r.Problem = why; return r; }
            files.Sort((x, y) => ByteOrder(x.Key, y.Key));
            long total = 0;
            foreach (var f in files) total += f.Value;
            if (!look && total > lim.MaxHashBytes) { r.Problem = "too big to check"; return r; }
            var buf = new byte[1 << 16];
            try
            {
                using (var h = SHA256.Create())
                {
                    h.TransformBlock(Header, 0, Header.Length, null, 0);
                    foreach (var f in files)
                    {
                        Feed(h, Encoding.ASCII.GetBytes(f.Key + "\0" + f.Value.ToString(System.Globalization.CultureInfo.InvariantCulture) + "\0"));
                        string full = Path.Combine(dir.FullName, f.Key.Replace('/', '\\'));
                        if (isLink(new FileInfo(full))) { r.Problem = "it holds a link"; return r; }
                        using (var s = new FileStream(full, FileMode.Open, FileAccess.Read, FileShare.Read))
                        {
                            // The first two bytes for the MZ check (Look reads no more).
                            int head = ReadUpTo(s, buf, 2);
                            if (head == 2 && IsMz(buf)) { r.Problem = "a program file (it starts with MZ)"; return r; }
                            long got = head;
                            if (!look)
                            {
                                Feed(h, buf, head);
                                int n;
                                while ((n = s.Read(buf, 0, buf.Length)) > 0)
                                {
                                    got += n;
                                    if (got > f.Value) { r.Problem = "a file changed while it was read"; return r; }
                                    Feed(h, buf, n);
                                }
                                r.Bytes += got;
                            }
                            else got = s.Length;
                            if (got != f.Value) { r.Problem = "a file changed while it was read"; return r; }
                        }
                        Feed(h, new byte[] { 0x0A });
                    }
                    h.TransformFinalBlock(new byte[0], 0, 0);
                    r.Pin = Hex(h.Hash);
                }
            }
            catch (Exception ex) { if (!IsReadError(ex)) throw; r.Pin = Failed; r.Problem = "unreadable"; return r; }
            r.Tested = IsTested(r.Pin);
            return r;
        }

        public static bool IsMz(byte[] b) { return b.Length >= 2 && b[0] == (byte)'M' && b[1] == (byte)'Z'; }

        static int ReadUpTo(Stream s, byte[] buf, int count)
        {
            int got = 0, n;
            while (got < count && (n = s.Read(buf, got, count - got)) > 0) got += n;
            return got;
        }

        static void Feed(HashAlgorithm h, byte[] b) { Feed(h, b, b.Length); }
        static void Feed(HashAlgorithm h, byte[] b, int n) { if (n > 0) h.TransformBlock(b, 0, n, null, 0); }

        public static string Hex(byte[] b)
        {
            var sb = new StringBuilder(b.Length * 2);
            foreach (var x in b) sb.Append(x.ToString("x2"));
            return sb.ToString();
        }

        // PIN1 order: plain byte order of the paths (ASCII after SEC8).
        public static int ByteOrder(string a, string b)
        {
            byte[] x = Encoding.UTF8.GetBytes(a), y = Encoding.UTF8.GetBytes(b);
            for (int i = 0; i < x.Length && i < y.Length; i++) if (x[i] != y[i]) return x[i] - y[i];
            return x.Length - y.Length;
        }

        static bool IsReadError(Exception ex)
        {
            return ex is IOException || ex is UnauthorizedAccessException || ex is System.Security.SecurityException;
        }
    }
}
