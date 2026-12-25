// The co-op mod's own options, set in the launcher (TASK-300c). The launcher had no other
// way to pass an option to the mod, so this is a small file in the game's Love save folder
// (%APPDATA%\<identity>\, next to the slot files), which the mod reads with
// love.filesystem.read(FileName) as data and never runs:
//
//   rally-settings.txt   printable ASCII (bytes 0x20-0x7E) plus TAB, CR and LF, at most
//                        MaxBytes (1024); any other byte means no options. One option per line:
//                        <key> = true   or   <key> = false
//                        key: a-z and _, 1-32 chars; spaces or tabs around "=" and at the
//                        ends; lines end in LF (a CR before it is ignored).
//   A missing file, a missing key or a line not in that form means the default.
//
// Keys: show_ping (the in-game ms counter; default true), classic_coop (TASK-710: true = the
// Classic Co-op rules, anything else = One Kingdom Rebalanced; default false), lock_cursor
// (w24c: keep the cursor inside the game window for edge panning; default true).
// The launcher writes only the keys it knows plus every other line in that form, in order,
// each ending in LF, through a temp file renamed over the old one.
using System;
using System.Collections.Generic;
using System.IO;
using System.Text;

namespace CoopLauncher
{
    internal static class CoopOptions
    {
        public const string FileName = "rally-settings.txt";
        public const string ShowPing = "show_ping";
        public const string ClassicCoop = "classic_coop";
        public const string LockCursor = "lock_cursor";
        public const int MaxBytes = 1024;
        const int MaxKey = 32;

        // One line -> key and value, or false when the line isn't "<key> = true|false".
        public static bool ParseLine(string line, out string key, out bool value)
        {
            key = null;
            value = false;
            if (line.EndsWith("\r", StringComparison.Ordinal)) line = line.Substring(0, line.Length - 1);
            int eq = line.IndexOf('=');
            if (eq < 0) return false;
            string k = line.Substring(0, eq).Trim(' ', '\t'), v = line.Substring(eq + 1).Trim(' ', '\t');
            if (k.Length < 1 || k.Length > MaxKey) return false;
            foreach (char c in k) if (!((c >= 'a' && c <= 'z') || c == '_')) return false;
            if (v == "true") value = true;
            else if (v != "false") return false;
            key = k;
            return true;
        }

        // The file's options in order, the last line winning for a repeated key. Anything that
        // isn't plain ASCII of at most MaxBytes reads as no options at all.
        public static List<KeyValuePair<string, bool>> Parse(byte[] data)
        {
            var list = new List<KeyValuePair<string, bool>>();
            if (data == null || data.Length > MaxBytes) return list;
            foreach (byte b in data) if (b > 0x7E || (b < 0x20 && b != (byte)'\n' && b != (byte)'\r' && b != (byte)'\t')) return list;
            foreach (string line in Encoding.ASCII.GetString(data).Split('\n'))
            {
                string k;
                bool v;
                if (!ParseLine(line, out k, out v)) continue;
                list.RemoveAll(p => p.Key == k);
                list.Add(new KeyValuePair<string, bool>(k, v));
            }
            return list;
        }

        public static bool Get(List<KeyValuePair<string, bool>> opts, string key, bool dflt)
        {
            foreach (var p in opts) if (p.Key == key) return p.Value;
            return dflt;
        }

        // The file's bytes with key set to value; every other option stays, in order.
        public static byte[] With(byte[] old, string key, bool value)
        {
            var sb = new StringBuilder();
            bool done = false;
            foreach (var p in Parse(old))
            {
                bool v = p.Key == key ? value : p.Value;
                if (p.Key == key) done = true;
                sb.Append(p.Key).Append(" = ").Append(v ? "true" : "false").Append('\n');
            }
            if (!done) sb.Append(key).Append(" = ").Append(value ? "true" : "false").Append('\n');
            return Encoding.ASCII.GetBytes(sb.ToString());
        }

        static bool IsLink(FileSystemInfo f) { return (f.Attributes & FileAttributes.ReparsePoint) != 0; }

        static byte[] ReadFile(FileInfo f)
        {
            f.Refresh();
            if (!f.Exists || IsLink(f) || f.Length > MaxBytes) return null;
            return File.ReadAllBytes(f.FullName);
        }

        // show_ping as the mod will read it (true when the file or the key is missing).
        public static bool ShowPingIn(string saveFolder)
        {
            if (string.IsNullOrEmpty(saveFolder)) return true;
            try { return Get(Parse(ReadFile(new FileInfo(Path.Combine(saveFolder, FileName)))), ShowPing, true); }
            catch (IOException) { return true; }
            catch (UnauthorizedAccessException) { return true; }
        }

        // w24c: lock_cursor as the mod will read it: false only for "lock_cursor = false"; true when
        // the folder, the file or the key is missing, or the line isn't "lock_cursor = true|false".
        public static bool LockCursorIn(string saveFolder)
        {
            if (string.IsNullOrEmpty(saveFolder)) return true;
            try { return Get(Parse(ReadFile(new FileInfo(Path.Combine(saveFolder, FileName)))), LockCursor, true); }
            catch (IOException) { return true; }
            catch (UnauthorizedAccessException) { return true; }
        }

        // TASK-710: classic_coop as the mod will read it: true only for "classic_coop = true";
        // false on any read problem (no folder, no file, a link, non-ASCII, too big, another value).
        public static bool ClassicCoopIn(string saveFolder)
        {
            if (string.IsNullOrEmpty(saveFolder)) return false;
            try { return Get(Parse(ReadFile(new FileInfo(Path.Combine(saveFolder, FileName)))), ClassicCoop, false); }
            catch (IOException) { return false; }
            catch (UnauthorizedAccessException) { return false; }
        }

        // Sets one option. The save folder must exist (the game makes it on its first start) and
        // neither it nor the file may be a link. A new temp file in the same folder, flushed, then
        // renamed over the old file; the temp is removed if anything fails.
        public static void Set(string saveFolder, string key, bool value)
        {
            if (string.IsNullOrEmpty(saveFolder)) throw new InvalidOperationException("The game's save folder is unknown on this PC.");
            var dir = new DirectoryInfo(saveFolder);
            if (!dir.Exists) throw new InvalidOperationException("The game hasn't made its save folder yet. Start it once, then change this.");
            if (IsLink(dir)) throw new InvalidOperationException("The game's save folder is a link, which the launcher doesn't change.");
            var target = new FileInfo(Path.Combine(dir.FullName, FileName));
            string tmp = null;
            try
            {
                if (target.Exists && IsLink(target)) throw new InvalidOperationException(FileName + " is a link, which the launcher doesn't change.");
                byte[] bytes = With(ReadFile(target), key, value);
                var rnd = new byte[6];
                using (var rng = System.Security.Cryptography.RandomNumberGenerator.Create()) rng.GetBytes(rnd);
                tmp = Path.Combine(dir.FullName, FileName + "." + BitConverter.ToString(rnd).Replace("-", "").ToLowerInvariant() + ".tmp");
                using (var f = new FileStream(tmp, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                {
                    f.Write(bytes, 0, bytes.Length);
                    f.Flush(true);
                }
                target.Refresh();
                dir.Refresh();
                if (IsLink(dir) || (target.Exists && IsLink(target))) throw new InvalidOperationException("The save folder changed into a link. Nothing was changed.");
                if (target.Exists) File.Replace(tmp, target.FullName, null, true);
                else File.Move(tmp, target.FullName);
                tmp = null;
            }
            catch (IOException ex) { throw new InvalidOperationException("Couldn't save " + FileName + ": " + ex.Message); }
            catch (UnauthorizedAccessException ex) { throw new InvalidOperationException("Couldn't save " + FileName + ": " + ex.Message); }
            finally
            {
                if (tmp != null) try { File.Delete(tmp); } catch (IOException) { } catch (UnauthorizedAccessException) { }
            }
        }
    }
}
