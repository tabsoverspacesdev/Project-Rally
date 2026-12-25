// Minimal reader for Steam's KeyValues text files (libraryfolders.vdf, appmanifest_*.acf).
// Only quoted keys and values, nested blocks and the \\ \" \n \t escapes are used by
// these files; anything else is a parse error.
using System;
using System.Collections.Generic;
using System.IO;
using System.Text;

namespace CoopLauncher
{
    internal sealed class VdfNode
    {
        public readonly Dictionary<string, string> Values = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        public readonly Dictionary<string, VdfNode> Blocks = new Dictionary<string, VdfNode>(StringComparer.OrdinalIgnoreCase);
        public readonly List<KeyValuePair<string, VdfNode>> BlockList = new List<KeyValuePair<string, VdfNode>>();

        public string Get(string key)
        {
            string v;
            return Values.TryGetValue(key, out v) ? v : null;
        }

        public VdfNode Block(string key)
        {
            VdfNode n;
            return Blocks.TryGetValue(key, out n) ? n : null;
        }
    }

    internal static class Vdf
    {
        const int MaxFileBytes = 4 * 1024 * 1024;
        const int MaxDepth = 64;   // Steam's files nest 3 deep; recursion must never overflow the stack

        public static VdfNode ParseFile(string path)
        {
            var info = new FileInfo(path);
            if (info.Length > MaxFileBytes) throw new InvalidDataException("file too large: " + path);
            return Parse(File.ReadAllText(path, Encoding.UTF8));
        }

        public static VdfNode Parse(string text)
        {
            int i = 0;
            var root = new VdfNode();
            ParseBlock(text, ref i, root, true, 0);
            return root;
        }

        static void ParseBlock(string s, ref int i, VdfNode node, bool top, int depth)
        {
            if (depth > MaxDepth) throw new FormatException("nested too deeply");
            while (true)
            {
                SkipSpace(s, ref i);
                if (i >= s.Length)
                {
                    if (top) return;
                    throw new FormatException("unexpected end of file");
                }
                if (s[i] == '}')
                {
                    if (top) throw new FormatException("unexpected }");
                    i++;
                    return;
                }
                string key = ReadString(s, ref i);
                SkipSpace(s, ref i);
                if (i >= s.Length) throw new FormatException("key without value");
                if (s[i] == '{')
                {
                    i++;
                    var child = new VdfNode();
                    ParseBlock(s, ref i, child, false, depth + 1);
                    node.Blocks[key] = child;
                    node.BlockList.Add(new KeyValuePair<string, VdfNode>(key, child));
                }
                else
                {
                    node.Values[key] = ReadString(s, ref i);
                }
            }
        }

        static void SkipSpace(string s, ref int i)
        {
            while (i < s.Length)
            {
                if (char.IsWhiteSpace(s[i]) || s[i] == '\uFEFF') { i++; continue; }
                if (s[i] == '/' && i + 1 < s.Length && s[i + 1] == '/')
                {
                    while (i < s.Length && s[i] != '\n') i++;
                    continue;
                }
                break;
            }
        }

        static string ReadString(string s, ref int i)
        {
            if (s[i] != '"') throw new FormatException("expected a quoted string at " + i);
            i++;
            var sb = new StringBuilder();
            while (i < s.Length && s[i] != '"')
            {
                char c = s[i++];
                if (c == '\\' && i < s.Length)
                {
                    char n = s[i++];
                    switch (n)
                    {
                        case 'n': sb.Append('\n'); break;
                        case 't': sb.Append('\t'); break;
                        case '\\': sb.Append('\\'); break;
                        case '"': sb.Append('"'); break;
                        default: sb.Append('\\').Append(n); break;
                    }
                }
                else
                {
                    sb.Append(c);
                }
            }
            if (i >= s.Length) throw new FormatException("unterminated string");
            i++;
            return sb.ToString();
        }
    }
}
