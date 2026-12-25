// CHANGELOG.md for the Changelog tab (format: release/docs/updates.md section 6).
// The file is untrusted when it comes from a download, so the parser is strict: any
// line it doesn't know fails the whole file, and the page then shows the bundled copy.
// The page sets text only (no HTML, no Markdown, no links).
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;

namespace CoopLauncher
{
    internal static class Changelog
    {
        public const int MaxBytes = 1024 * 1024;
        const int MaxEntries = 500;
        const int MaxBullet = 140;
        const int MaxHeadline = 24;
        static readonly Regex Heading = new Regex(@"^## ([0-9]{1,4})\.([0-9]{1,4})\.([0-9]{1,4}) - ([0-9]{4}-[0-9]{2}-[0-9]{2})( \[big\])?\z");
        static readonly Regex HeadlineRx = new Regex(@"^Headline: ([A-Za-z0-9 !?'\-.,:]{1," + MaxHeadline + @"})\z");
        static readonly string[] Sections = { "New", "Fixed", "Known issues" };
        static readonly string[] SectionKeys = { "new", "fixed", "known" };
        public const string BothLine = "Both players need this version.";

        public static List<Dictionary<string, object>> ParseFile(string path)
        {
            if (new FileInfo(path).Length > MaxBytes) throw new FormatException("the changelog is too large");
            return Parse(File.ReadAllBytes(path));
        }

        public static List<Dictionary<string, object>> Parse(byte[] data)
        {
            if (data.Length > MaxBytes) throw new FormatException("the changelog is too large");
            string text;
            try { text = new UTF8Encoding(false, true).GetString(data); }
            catch (ArgumentException) { throw new FormatException("the changelog is not UTF-8"); }
            if (text.Length > 0 && text[0] == '\uFEFF') text = text.Substring(1);
            var lines = text.Replace("\r\n", "\n").Split('\n');
            var list = new List<Dictionary<string, object>>();
            Dictionary<string, object> cur = null;
            int[] last = null;
            int section = -1;
            for (int n = 0; n < lines.Length; n++)
            {
                string line = lines[n].TrimEnd();
                string where = " (line " + (n + 1) + ")";
                if (line.Length == 0) continue;
                if (line == "# Changelog" && list.Count == 0 && cur == null) continue;
                // What's done since the last release; shown as "coming next" (version null).
                if (line == "## Unreleased")
                {
                    if (cur != null || list.Count > 0) throw new FormatException("Unreleased must come first" + where);
                    cur = NewEntry(null, null, false);
                    continue;
                }
                var m = Heading.Match(line);
                if (m.Success)
                {
                    var v = new[] { int.Parse(m.Groups[1].Value), int.Parse(m.Groups[2].Value), int.Parse(m.Groups[3].Value) };
                    if (last != null && SemVer.Compare(v, last) >= 0) throw new FormatException("versions must go down the file" + where);
                    Finish(cur, list);
                    if (list.Count >= MaxEntries) throw new FormatException("too many entries");
                    last = v;
                    section = -1;
                    cur = NewEntry(SemVer.Text(v), m.Groups[4].Value, m.Groups[5].Success);
                    continue;
                }
                if (cur == null) throw new FormatException("text before the first version" + where);
                if (line.StartsWith("### "))
                {
                    int s = Array.IndexOf(Sections, line.Substring(4));
                    if (s < 0 || s <= section) throw new FormatException("unknown or out-of-order section" + where);
                    section = s;
                    continue;
                }
                if (line.StartsWith("- "))
                {
                    if (section < 0) throw new FormatException("a bullet outside a section" + where);
                    string b = line.Substring(2).Trim();
                    if (b.Length == 0 || b.Length > MaxBullet || HasControl(b)) throw new FormatException("a bullet is empty, too long or has control characters" + where);
                    ((List<string>)cur[SectionKeys[section]]).Add(b);
                    continue;
                }
                if (section < 0 && line.StartsWith("Headline:"))
                {
                    var h = HeadlineRx.Match(line);
                    if (!h.Success || cur["headline"] != null) throw new FormatException("a headline must be at most " + MaxHeadline + " plain letters" + where);
                    cur["headline"] = h.Groups[1].Value;
                    continue;
                }
                if (section < 0 && line == BothLine)
                {
                    cur["both"] = true;
                    continue;
                }
                throw new FormatException("a line the changelog format doesn't have" + where);
            }
            Finish(cur, list);
            if (list.Count == 0) throw new FormatException("nothing in the changelog");
            return list;
        }

        static Dictionary<string, object> NewEntry(string version, string date, bool big)
        {
            return new Dictionary<string, object>
            {
                { "version", version }, { "date", date }, { "big", big }, { "headline", null }, { "both", false },
                { "new", new List<string>() }, { "fixed", new List<string>() }, { "known", new List<string>() },
            };
        }

        static void Finish(Dictionary<string, object> cur, List<Dictionary<string, object>> list)
        {
            if (cur == null) return;
            if (cur["version"] == null && ((List<string>)cur["new"]).Count + ((List<string>)cur["fixed"]).Count + ((List<string>)cur["known"]).Count == 0) return;
            if ((bool)cur["big"] && cur["headline"] == null) throw new FormatException("big entry " + cur["version"] + " has no headline");
            if (!(bool)cur["big"] && cur["headline"] != null) throw new FormatException("entry " + cur["version"] + " has a headline but isn't big");
            list.Add(cur);
        }

        static bool HasControl(string s)
        {
            foreach (char c in s)
            {
                var cat = CharUnicodeInfo.GetUnicodeCategory(c);
                if (char.IsControl(c) || cat == UnicodeCategory.Format || cat == UnicodeCategory.LineSeparator || cat == UnicodeCategory.ParagraphSeparator) return true;
            }
            return false;
        }
    }

    // MAJOR.MINOR.PATCH, numbers only.
    internal static class SemVer
    {
        // ASCII digits only: \d would also take other scripts' digits, which int.Parse refuses.
        static readonly Regex Rx = new Regex(@"^([0-9]{1,4})\.([0-9]{1,4})\.([0-9]{1,4})\z");
        static readonly Regex TagRx = new Regex(@"^v([0-9]{1,4})\.([0-9]{1,4})\.([0-9]{1,4})\z");

        public static int[] Parse(string s) { return Match(Rx, s); }
        public static int[] ParseTag(string s) { return Match(TagRx, s); }

        static int[] Match(Regex rx, string s)
        {
            if (s == null) return null;
            var m = rx.Match(s);
            if (!m.Success) return null;
            var v = new int[3];
            for (int i = 0; i < 3; i++)
                if (!int.TryParse(m.Groups[i + 1].Value, NumberStyles.None, CultureInfo.InvariantCulture, out v[i])) return null;
            return v;
        }

        public static int Compare(int[] a, int[] b)
        {
            for (int i = 0; i < 3; i++) if (a[i] != b[i]) return a[i].CompareTo(b[i]);
            return 0;
        }

        public static string Text(int[] v) { return v[0] + "." + v[1] + "." + v[2]; }
    }
}
