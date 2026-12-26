// One Kingdom: the two small files the launcher and the mod
// share in Linirea's save folder (%APPDATA%\kingdom_rush\). Steam's rungameid takes no
// arguments, so these carry the request and the progress. Neither holds a Steam id, name or path.
//
//   mp_fuse_request.txt   the launcher writes, the mod reads once at boot. Exactly, in ASCII:
//                           mp_fuse 1\n
//                           n=<16 lowercase hex, random per press>\n
//                           t=<unix seconds when written>\n
//                           g=<1 Frontiers, 2 Origins, 3 both>\n
//                         Written whole through GameFiles.ReplaceFile (a new temp file in the
//                         folder, renamed over the name; a linked folder is refused).
//
//   mp_fuse_progress.txt  the mod writes, the launcher reads. The launcher takes it only when
//                         it is all of this, else it ignores the file (and keeps its last value):
//                           at most 128 bytes; exactly these six lines in this order, each
//                           ending in LF (the last LF may be missing); no CR, no other spaces,
//                           only bytes 0x20-0x7E and LF:
//                           mp_fuse 1
//                           n=<the n of this launcher's last request>
//                           s=<one digit 1-7>
//                           p=<0-100, no leading zero>
//                           r=<run|done|fail>
//                           c=<0-999, no leading zero>
//                         Only these numbers go to the page; the page has its own wording.
using System;
using System.Collections.Generic;
using System.IO;
using System.Text;

namespace CoopLauncher
{
    internal static class Fuse
    {
        public const string RequestName = "mp_fuse_request.txt";
        public const string ProgressName = "mp_fuse_progress.txt";
        public const int MaxProgressBytes = 128;

        // Steam store pages for the store buttons: fixed ids, the same as
        // mod/coop/hop.lua GAMES and mod/ui/hop_panel.lua.
        public static readonly Dictionary<string, int> StoreAppIds = new Dictionary<string, int>
        {
            { "kr1", 246420 }, { "krf", 458710 }, { "kro", 816340 },
        };

        public static string StoreUrl(string game)
        {
            int id;
            if (game == null || !StoreAppIds.TryGetValue(game, out id)) return null;
            return "https://store.steampowered.com/app/" + id + "/";
        }

        // g: bit 1 Frontiers, bit 2 Origins. 0 means neither, and no One Kingdom.
        public static int SetOf(bool frontiers, bool origins) { return (frontiers ? 1 : 0) | (origins ? 2 : 0); }

        public static string NewNonce()
        {
            var b = new byte[8];
            using (var rng = System.Security.Cryptography.RandomNumberGenerator.Create()) rng.GetBytes(b);
            return BitConverter.ToString(b).Replace("-", "").ToLowerInvariant();
        }

        public static byte[] RequestBytes(string nonce, long unixNow, int set)
        {
            if (!IsNonce(nonce)) throw new ArgumentException("bad nonce");
            if (set < 1 || set > 3) throw new ArgumentException("bad set");
            if (unixNow < 0) throw new ArgumentException("bad time");
            return Encoding.ASCII.GetBytes("mp_fuse 1\nn=" + nonce + "\nt=" + unixNow + "\ng=" + set + "\n");
        }

        // The enable rule (fuse.md 2b) as the launcher checks it before writing a request, or null
        // when a One Kingdom session may start. Co-op must be in Linirea and current: with the installer,
        // its status must be "installed" (an out-of-date mod doesn't know mp_fuse) or
        // "test_build" (Status's testBuild, a whole dev or newer build); without one,
        // detection's CoopState "ok" is all the launcher can see.
        public static string RequestRefusal(bool kr1Found, string coopState, bool installer, string modState,
            bool frontiers, bool origins, bool kr1Running)
        {
            if (!kr1Found) return "Linirea isn't on this PC.";
            if (installer)
            {
                if (modState == "out_of_date" || modState == "game_updated") return "Update co-op first.";
                // A whole dev or newer build the player put in may start One Kingdom.
                if (modState != "installed" && modState != ModInstaller.StateTestBuild) return "Install co-op first.";
            }
            else if (coopState != "ok") return "Install co-op first.";
            if (SetOf(frontiers, origins) == 0) return "Needs Frontiers or Origins on this PC.";
            if (kr1Running) return "Linirea is already running. Close it, then start One Kingdom again.";
            return null;
        }

        // The button's request (Launcher.FuseRequest) and --test-rally (TestRun.cs):
        // the enable rule with the installer's own status read now, then the request file.
        // Returns the request's nonce; throws with the refusal.
        public static string Request(ModInstaller mod, FoundGame kr1, bool frontiers, bool origins, out int set)
        {
            bool found = kr1 != null && kr1.Usable, installer = mod.Unavailable == null;
            var st = found && installer ? mod.Status(kr1) : null;
            string modState = st == null ? null : st["state"] as string;
            if (modState == ModInstaller.StateOutdated && st["testBuild"] is bool && (bool)st["testBuild"]) modState = ModInstaller.StateTestBuild;
            string why = RequestRefusal(found, found ? kr1.CoopState : null, installer, modState, frontiers, origins, found && Detect.IsRunning(kr1));
            if (why != null) throw new InvalidOperationException(why);
            why = FirstRunRefusal(GameFiles.SaveFolder());
            if (why != null) throw new InvalidOperationException(why);
            set = SetOf(frontiers, origins);
            return WriteRequest(GameFiles.SaveFolder(), UnixNow(), set);
        }

        public const string NeverLaunched = "Launch Kingdom Rush once normally first, then close it before hosting One Kingdom or co-op.";

        // The game makes its save folder on its first normal start; until then the request has
        // nowhere to go. Null when the folder is there.
        public static string FirstRunRefusal(string saveFolder)
        {
            return !string.IsNullOrEmpty(saveFolder) && Directory.Exists(saveFolder) ? null : NeverLaunched;
        }

        public static long UnixNow() { return (long)(DateTime.UtcNow - new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc)).TotalSeconds; }

        // Writes a new request and returns its nonce.
        public static string WriteRequest(string saveFolder, long unixNow, int set)
        {
            string n = NewNonce();
            GameFiles.ReplaceFile(saveFolder, RequestName, RequestBytes(n, unixNow, set));
            return n;
        }

        static bool IsNonce(string s)
        {
            if (s == null || s.Length != 16) return false;
            foreach (char c in s) if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return false;
            return true;
        }

        // "0" or 1-3 digits with no leading zero, at most max; else -1.
        static int Num(string s, int max)
        {
            if (s.Length < 1 || s.Length > 3 || (s.Length > 1 && s[0] == '0')) return -1;
            int v = 0;
            foreach (char c in s) { if (c < '0' || c > '9') return -1; v = v * 10 + (c - '0'); }
            return v <= max ? v : -1;
        }

        public sealed class Progress
        {
            public int Stage, Pct, Code;
            public string Result;   // run | done | fail
        }

        public static Progress Parse(byte[] data, string nonce)
        {
            if (data == null || data.Length == 0 || data.Length > MaxProgressBytes || !IsNonce(nonce)) return null;
            foreach (byte b in data) if (b != (byte)'\n' && (b < 0x20 || b > 0x7E)) return null;   // a space only in line 1, below
            string text = Encoding.ASCII.GetString(data);
            if (text.EndsWith("\n", StringComparison.Ordinal)) text = text.Substring(0, text.Length - 1);
            string[] l = text.Split('\n');
            if (l.Length != 6 || l[0] != "mp_fuse 1") return null;
            string[] keys = { "n=", "s=", "p=", "r=", "c=" };
            for (int i = 0; i < 5; i++)
            {
                string line = l[i + 1];
                if (!line.StartsWith(keys[i], StringComparison.Ordinal) || line.IndexOf(' ') >= 0) return null;
                l[i + 1] = line.Substring(2);
            }
            if (l[1] != nonce) return null;
            int s = l[2].Length == 1 ? Num(l[2], 7) : -1, p = Num(l[3], 100), c = Num(l[5], 999);
            string r = l[4];
            if (s < 1 || p < 0 || c < 0 || (r != "run" && r != "done" && r != "fail")) return null;
            return new Progress { Stage = s, Pct = p, Result = r, Code = c };
        }

        // The progress file as of now, or null (none yet, a link, too big, half-written, another run).
        public static Progress Read(string saveFolder, string nonce)
        {
            if (string.IsNullOrEmpty(saveFolder) || nonce == null) return null;
            try
            {
                if (SelfUpdate.IsReparse(saveFolder)) return null;
                var f = new FileInfo(Path.Combine(saveFolder, ProgressName));
                if (!f.Exists || (f.Attributes & FileAttributes.ReparsePoint) != 0) return null;
                using (var s = new FileStream(f.FullName, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                {
                    var buf = new byte[MaxProgressBytes + 1];
                    int n = 0, k;
                    while (n < buf.Length && (k = s.Read(buf, n, buf.Length - n)) > 0) n += k;
                    if (n > MaxProgressBytes) return null;
                    var data = new byte[n];
                    Array.Copy(buf, data, n);
                    return Parse(data, nonce);
                }
            }
            catch (IOException) { return null; }
            catch (UnauthorizedAccessException) { return null; }
        }
    }
}
