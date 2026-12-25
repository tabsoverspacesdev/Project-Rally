// Reads and edits a game's settings.lua as data only: it is never run.
//
// The game writes the file with klua.persistence (decompiled/kr1/lib/klua/persistence.lua),
// which gives
//     local obj1 = {
//     	["fps"] = 60;
//     	...
//     }
//     return obj1
// and reads it back with storage:load_settings (decompiled/kr1/all/storage.lua:154).
// This file also accepts `return { ... }`, `key = value` entries and `,` separators.
// Anything else is refused, so a file we don't understand is never rewritten.
//
// Editing replaces only the bytes of the changed value (or adds one entry line for a
// key the file doesn't have yet). Every other byte, including keys we don't know,
// stays as it was. The text is handled as Latin-1 so bytes map one to one to chars.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;

namespace CoopLauncher
{
    internal sealed class SettingsFile
    {
        public const int MaxBytes = 1024 * 1024;
        static readonly Encoding Latin1 = Encoding.GetEncoding(28591);

        enum T { Name, Number, String, Punct }

        sealed class Tok
        {
            public T Type;
            public int Start, End;
            public string Text;   // identifier, number text, punctuation, or decoded string
        }

        public sealed class Entry
        {
            public string Key;      // null for positional entries and non-string keys
            public int ValueStart, ValueEnd;
            public bool HasSeparator;
            public object Value;    // bool, double, string, or null (nil / table / anything else)
            public bool IsNil;
        }

        string _text;
        List<Tok> _toks;
        int _open, _close;   // token indexes of the top-level table's braces
        readonly List<Entry> _entries = new List<Entry>();

        public static SettingsFile Parse(byte[] bytes)
        {
            if (bytes.Length > MaxBytes) throw new FormatException("settings file is too large");
            var f = new SettingsFile();
            f._text = Latin1.GetString(bytes);
            f.Reparse();
            return f;
        }

        public byte[] ToBytes() { return Latin1.GetBytes(_text); }

        public IList<Entry> Entries { get { return _entries; } }

        public Entry Find(string key)
        {
            // Lua keeps the last of duplicate keys, so read and edit that one.
            for (int i = _entries.Count - 1; i >= 0; i--) if (_entries[i].Key == key) return _entries[i];
            return null;
        }

        // Sets one key. Values: bool, int, double, string.
        public void Set(string key, object value)
        {
            if (!IsIdent(key)) throw new ArgumentException("bad settings key");
            string lit = Literal(value);
            var e = Find(key);
            if (e != null)
            {
                _text = _text.Substring(0, e.ValueStart) + lit + _text.Substring(e.ValueEnd);
            }
            else
            {
                int closeAt = _toks[_close].Start;
                if (_entries.Count > 0 && !_entries[_entries.Count - 1].HasSeparator)
                {
                    var last = _entries[_entries.Count - 1];
                    _text = _text.Substring(0, last.ValueEnd) + ";" + _text.Substring(last.ValueEnd);
                    closeAt++;
                }
                int lineStart = _text.LastIndexOf('\n', closeAt - 1) + 1;
                bool closeOnOwnLine = lineStart > 0 && _text.Substring(lineStart, closeAt - lineStart).Trim().Length == 0;
                string line = "[\"" + key + "\"] = " + lit + ";";
                if (closeOnOwnLine)
                {
                    // persistence style: one tab-indented entry per line, `}` on its own line
                    _text = _text.Substring(0, lineStart) + "\t" + line + "\n" + _text.Substring(lineStart);
                }
                else
                {
                    _text = _text.Substring(0, closeAt) + " " + line + " " + _text.Substring(closeAt);
                }
            }
            Reparse();
        }

        public static string Literal(object v)
        {
            if (v is bool) return (bool)v ? "true" : "false";
            if (v is int) return ((int)v).ToString(CultureInfo.InvariantCulture);
            if (v is double)
            {
                double d = (double)v;
                if (double.IsNaN(d) || double.IsInfinity(d)) throw new ArgumentException("not a finite number");
                if (d == Math.Floor(d) && Math.Abs(d) < 1e15) return ((long)d).ToString(CultureInfo.InvariantCulture);
                return d.ToString("0.##############", CultureInfo.InvariantCulture);
            }
            var s = v as string;
            if (s != null)
            {
                var sb = new StringBuilder("\"");
                foreach (char c in s)
                {
                    if (c == '"' || c == '\\') sb.Append('\\').Append(c);
                    else if (c == '\n') sb.Append("\\\n");
                    else if (c == '\r') sb.Append("\\r");
                    else if (c == '\0') sb.Append("\\000");
                    else if (c > 0xFF) throw new ArgumentException("text outside Latin-1");
                    else sb.Append(c);
                }
                return sb.Append('"').ToString();
            }
            throw new ArgumentException("unsupported settings value");
        }

        static bool IsIdent(string s)
        {
            if (string.IsNullOrEmpty(s) || s.Length > 64 || char.IsDigit(s[0])) return false;
            foreach (char c in s) if (!(c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9'))) return false;
            return true;
        }

        // ---------- parsing ----------

        void Reparse()
        {
            _toks = Tokenize(_text);
            _entries.Clear();
            int i = 0;
            string localName = null;
            if (IsName(i, "local"))
            {
                if (!Is(i + 1, T.Name) || !IsPunct(i + 2, "=")) throw Bad("expected local <name> =");
                localName = _toks[i + 1].Text;
                i += 3;
            }
            else if (IsName(i, "return"))
            {
                i += 1;
            }
            else
            {
                throw Bad("expected `local obj1 = {` or `return {`");
            }
            if (!IsPunct(i, "{")) throw Bad("expected a table");
            _open = i;
            i = ParseTable(i, true);
            _close = i - 1;
            if (localName != null)
            {
                if (!IsName(i, "return") || !Is(i + 1, T.Name) || _toks[i + 1].Text != localName) throw Bad("expected return " + localName);
                i += 2;
            }
            if (i != _toks.Count) throw Bad("unexpected text after the table");
        }

        // Parses a table constructor starting at the `{` token; returns the index after `}`.
        int ParseTable(int i, bool top)
        {
            i++;
            while (true)
            {
                if (i >= _toks.Count) throw Bad("unterminated table");
                if (IsPunct(i, "}")) return i + 1;
                string key = null;
                if (IsPunct(i, "["))
                {
                    if (Is(i + 1, T.String) && IsPunct(i + 2, "]") && IsPunct(i + 3, "="))
                    {
                        key = _toks[i + 1].Text;
                        i += 4;
                    }
                    else
                    {
                        int j = SkipBalanced(i, "[", "]");
                        if (!IsPunct(j, "=")) throw Bad("expected = after a [key]");
                        i = j + 1;
                    }
                }
                else if (Is(i, T.Name) && IsPunct(i + 1, "="))
                {
                    key = _toks[i].Text;
                    i += 2;
                }
                int vStartTok = i;
                i = SkipValue(i);
                if (i == vStartTok) throw Bad("missing value");
                var e = new Entry
                {
                    Key = key,
                    ValueStart = _toks[vStartTok].Start,
                    ValueEnd = _toks[i - 1].End,
                };
                Classify(e, vStartTok, i);
                if (IsPunct(i, ",") || IsPunct(i, ";"))
                {
                    e.HasSeparator = true;
                    i++;
                }
                else if (!IsPunct(i, "}"))
                {
                    throw Bad("expected , ; or }");
                }
                if (top) _entries.Add(e);
            }
        }

        // A value runs until `,` `;` or `}` at depth 0; brackets inside it must balance.
        int SkipValue(int i)
        {
            int depth = 0;
            while (i < _toks.Count)
            {
                var t = _toks[i];
                if (t.Type == T.Punct)
                {
                    if (depth == 0 && (t.Text == "," || t.Text == ";" || t.Text == "}")) return i;
                    if (t.Text == "{" || t.Text == "(" || t.Text == "[") depth++;
                    else if (t.Text == "}" || t.Text == ")" || t.Text == "]")
                    {
                        depth--;
                        if (depth < 0) throw Bad("unbalanced brackets");
                    }
                }
                i++;
            }
            throw Bad("unterminated value");
        }

        int SkipBalanced(int i, string open, string close)
        {
            int depth = 0;
            for (; i < _toks.Count; i++)
            {
                if (IsPunct(i, open)) depth++;
                else if (IsPunct(i, close) && --depth == 0) return i + 1;
            }
            throw Bad("unbalanced " + open + close);
        }

        void Classify(Entry e, int a, int b)
        {
            bool neg = false;
            if (b - a == 2 && IsPunct(a, "-") && Is(a + 1, T.Number)) { neg = true; a++; }
            if (b - a != 1) return;
            var t = _toks[a];
            if (t.Type == T.Number)
            {
                double d;
                if (TryNumber(t.Text, out d)) e.Value = neg ? -d : d;
            }
            else if (neg)
            {
                return;
            }
            else if (t.Type == T.String) e.Value = t.Text;
            else if (t.Type == T.Name && t.Text == "true") e.Value = true;
            else if (t.Type == T.Name && t.Text == "false") e.Value = false;
            else if (t.Type == T.Name && t.Text == "nil") e.IsNil = true;
        }

        static bool TryNumber(string s, out double d)
        {
            if (s.StartsWith("0x", StringComparison.OrdinalIgnoreCase))
            {
                long v;
                bool ok = long.TryParse(s.Substring(2), NumberStyles.AllowHexSpecifier, CultureInfo.InvariantCulture, out v);
                d = v;
                return ok;
            }
            return double.TryParse(s, NumberStyles.Float, CultureInfo.InvariantCulture, out d);
        }

        bool Is(int i, T type) { return i < _toks.Count && _toks[i].Type == type; }
        bool IsPunct(int i, string p) { return i < _toks.Count && _toks[i].Type == T.Punct && _toks[i].Text == p; }
        bool IsName(int i, string n) { return i < _toks.Count && _toks[i].Type == T.Name && _toks[i].Text == n; }
        static FormatException Bad(string why) { return new FormatException("settings file not understood: " + why); }

        // ---------- tokenizer ----------

        static List<Tok> Tokenize(string s)
        {
            var toks = new List<Tok>();
            int i = 0;
            while (i < s.Length)
            {
                char c = s[i];
                if (c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f' || c == '\v') { i++; continue; }
                if (c == '-' && i + 1 < s.Length && s[i + 1] == '-')
                {
                    i += 2;
                    int level;
                    if (LongOpen(s, i, out level)) i = LongClose(s, i, level);
                    else while (i < s.Length && s[i] != '\n' && s[i] != '\r') i++;
                    continue;
                }
                int start = i;
                if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_')
                {
                    while (i < s.Length && (IsAsciiLetterOrDigit(s[i]) || s[i] == '_')) i++;
                    toks.Add(new Tok { Type = T.Name, Start = start, End = i, Text = s.Substring(start, i - start) });
                    continue;
                }
                if ((c >= '0' && c <= '9') || (c == '.' && i + 1 < s.Length && s[i + 1] >= '0' && s[i + 1] <= '9'))
                {
                    bool hex = c == '0' && i + 1 < s.Length && (s[i + 1] == 'x' || s[i + 1] == 'X');
                    if (hex) i += 2;
                    while (i < s.Length)
                    {
                        char d = s[i];
                        bool expo = hex ? (d == 'p' || d == 'P') : (d == 'e' || d == 'E');
                        if (expo && i + 1 < s.Length && (s[i + 1] == '+' || s[i + 1] == '-')) { i += 2; continue; }
                        if (IsAsciiLetterOrDigit(d) || d == '.') { i++; continue; }
                        break;
                    }
                    toks.Add(new Tok { Type = T.Number, Start = start, End = i, Text = s.Substring(start, i - start) });
                    continue;
                }
                if (c == '"' || c == '\'')
                {
                    string val;
                    i = QuotedString(s, i, out val);
                    toks.Add(new Tok { Type = T.String, Start = start, End = i, Text = val });
                    continue;
                }
                if (c == '[')
                {
                    int level;
                    if (LongOpen(s, i, out level))
                    {
                        int bodyStart = i + level + 2;
                        int end = LongClose(s, i, level);
                        string body = s.Substring(bodyStart, end - bodyStart - level - 2);
                        if (body.StartsWith("\r\n") || body.StartsWith("\n\r")) body = body.Substring(2);
                        else if (body.StartsWith("\n") || body.StartsWith("\r")) body = body.Substring(1);
                        toks.Add(new Tok { Type = T.String, Start = start, End = end, Text = body });
                        i = end;
                        continue;
                    }
                }
                if ("{}[]()=,;-+*/.:#<>~^%".IndexOf(c) >= 0)
                {
                    toks.Add(new Tok { Type = T.Punct, Start = start, End = i + 1, Text = c.ToString() });
                    i++;
                    continue;
                }
                throw Bad("unexpected character at byte " + i);
            }
            return toks;
        }

        static bool IsAsciiLetterOrDigit(char c)
        {
            return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9');
        }

        // `[[` or `[==[` at i: level is the number of `=`.
        static bool LongOpen(string s, int i, out int level)
        {
            level = 0;
            if (i >= s.Length || s[i] != '[') return false;
            int j = i + 1;
            while (j < s.Length && s[j] == '=') j++;
            if (j < s.Length && s[j] == '[') { level = j - i - 1; return true; }
            return false;
        }

        // Returns the index just after the matching `]==]`.
        static int LongClose(string s, int i, int level)
        {
            string close = "]" + new string('=', level) + "]";
            int at = s.IndexOf(close, i + level + 2, StringComparison.Ordinal);
            if (at < 0) throw Bad("unterminated long string or comment");
            return at + close.Length;
        }

        static int QuotedString(string s, int i, out string val)
        {
            char q = s[i++];
            var sb = new StringBuilder();
            while (true)
            {
                if (i >= s.Length || s[i] == '\n' || s[i] == '\r') throw Bad("unterminated string");
                char c = s[i++];
                if (c == q) break;
                if (c != '\\') { sb.Append(c); continue; }
                if (i >= s.Length) throw Bad("unterminated string");
                char e = s[i++];
                switch (e)
                {
                    case 'a': sb.Append('\a'); break;
                    case 'b': sb.Append('\b'); break;
                    case 'f': sb.Append('\f'); break;
                    case 'n': sb.Append('\n'); break;
                    case 'r': sb.Append('\r'); break;
                    case 't': sb.Append('\t'); break;
                    case 'v': sb.Append('\v'); break;
                    case '\\': sb.Append('\\'); break;
                    case '"': sb.Append('"'); break;
                    case '\'': sb.Append('\''); break;
                    case '\n': sb.Append('\n'); break;
                    case '\r':
                        sb.Append('\n');
                        if (i < s.Length && s[i] == '\n') i++;
                        break;
                    case 'x':
                        if (i + 2 > s.Length) throw Bad("bad \\x escape");
                        sb.Append((char)Convert.ToInt32(s.Substring(i, 2), 16));
                        i += 2;
                        break;
                    case 'z':
                        while (i < s.Length && char.IsWhiteSpace(s[i])) i++;
                        break;
                    default:
                        if (e >= '0' && e <= '9')
                        {
                            int n = e - '0', k = 1;
                            while (k < 3 && i < s.Length && s[i] >= '0' && s[i] <= '9') { n = n * 10 + (s[i] - '0'); i++; k++; }
                            if (n > 255) throw Bad("bad decimal escape");
                            sb.Append((char)n);
                        }
                        else
                        {
                            throw Bad("bad escape");
                        }
                        break;
                }
            }
            val = sb.ToString();
            return i;
        }
    }
}
