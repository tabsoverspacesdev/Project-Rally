// Finding the supported games on this PC.
// Steps and traps: docs/research/game-detection-and-porting.md, section 1.
//   1. Steam root from HKCU\Software\Valve\Steam SteamPath (fallback HKLM InstallPath).
//   2. Library folders from <root>\steamapps\libraryfolders.vdf.
//   3. <lib>\steamapps\appmanifest_<appid>.acf gives installdir, StateFlags, buildid.
//      (It also holds LastOwner, a Steam ID: never read into anything we keep or show.)
//   4. Exe = <lib>\steamapps\common\<installdir>\<installdir>.exe, checked to be a Love
//      fused build holding main.lua and the game's own asset folder.
// The Uninstall registry keys are stale on moved installs and are not used.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Security.Cryptography;
using System.Text.RegularExpressions;
using Microsoft.Win32;

namespace CoopLauncher
{
    internal sealed class GameSpec
    {
        public string Key;          // kr1 | krf | kro (launcher's own ids)
        public string Title;
        public int AppId;
        public string ExeName;      // file name Steam installs
        public string AssetRoot;    // _assets/<AssetRoot>/ inside the exe's zip
        public string SaveIdentity; // %APPDATA%\<identity>\ (Love save folder)
        public bool CoopReady;      // co-op runs in this game today

        public static readonly GameSpec[] All =
        {
            new GameSpec { Key = "kr1", Title = "Kingdom Rush", AppId = 246420, ExeName = "Kingdom Rush.exe",
                AssetRoot = "kr1-desktop", SaveIdentity = "kingdom_rush", CoopReady = true },
            new GameSpec { Key = "krf", Title = "Kingdom Rush Frontiers", AppId = 458710, ExeName = "Kingdom Rush Frontiers.exe",
                AssetRoot = "kr2-desktop", SaveIdentity = "kingdom_rush_frontiers" },
            new GameSpec { Key = "kro", Title = "Kingdom Rush Origins", AppId = 816340, ExeName = "Kingdom Rush Origins.exe",
                AssetRoot = "kr3-desktop", SaveIdentity = "kingdom_rush_origins" },
        };

        public static GameSpec ByKey(string key)
        {
            foreach (var g in All) if (g.Key == key) return g;
            return null;
        }

        public string SettingsPath
        {
            get
            {
                return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), SaveIdentity, "settings.lua");
            }
        }

        public string SettingsDisplayPath { get { return "%APPDATA%\\" + SaveIdentity + "\\settings.lua"; } }
    }

    internal sealed class FoundGame
    {
        public GameSpec Spec;
        public string Folder;
        public string Exe;
        public string BuildId;      // from the Steam manifest; null for a located folder
        public int StateFlags;      // 4 = fully installed; -1 = unknown (located folder)
        public bool Located;        // picked by hand rather than found through Steam
        public long ExeSize;
        public DateTime ExeTimeUtc;
        public string CoopState;    // KR1 only: ok | none | gameupd
        public string Problem;      // why the exe failed the check, or null

        public bool Usable { get { return Problem == null; } }

        // Keys the art cache: changes whenever Steam or the mod rewrites the exe.
        public string Fingerprint
        {
            get
            {
                return "b" + (BuildId ?? "x") + "-" + ExeSize.ToString("x") + "-" + ExeTimeUtc.Ticks.ToString("x");
            }
        }
    }

    internal static class Detect
    {
        public const int StateFullyInstalled = 4;
        static readonly Regex BuildIdPattern = new Regex("^[0-9]{1,20}$");

        // A path on this PC's own drives: rooted with a drive letter, never \\server\share or
        // \\?\ (opening a network path starts a logon to that host).
        public static bool IsLocalPath(string p)
        {
            if (string.IsNullOrEmpty(p) || p.Length < 3) return false;
            if (p.StartsWith("\\\\") || p.StartsWith("//") || p.StartsWith("\\/") || p.StartsWith("/\\")) return false;
            return char.IsLetter(p[0]) && p[1] == ':' && (p[2] == '\\' || p[2] == '/');
        }

        public static string SteamRoot()
        {
            string p = RegString(Registry.CurrentUser, @"Software\Valve\Steam", "SteamPath");
            if (string.IsNullOrEmpty(p))
                p = RegString(Registry.LocalMachine, @"SOFTWARE\WOW6432Node\Valve\Steam", "InstallPath");
            if (string.IsNullOrEmpty(p)) return null;
            p = p.Replace('/', '\\');
            if (!IsLocalPath(p)) return null;
            return Directory.Exists(p) ? Path.GetFullPath(p) : null;
        }

        static string RegString(RegistryKey hive, string sub, string name)
        {
            try
            {
                using (var k = hive.OpenSubKey(sub))
                {
                    return k == null ? null : k.GetValue(name) as string;
                }
            }
            catch (Exception)
            {
                return null;
            }
        }

        public static List<string> Libraries(string steamRoot)
        {
            var libs = new List<string>();
            if (steamRoot == null) return libs;
            libs.Add(steamRoot);
            string vdf = Path.Combine(steamRoot, "steamapps", "libraryfolders.vdf");
            if (!File.Exists(vdf)) return libs;
            try
            {
                var root = Vdf.ParseFile(vdf);
                var lf = root.Block("libraryfolders");
                if (lf == null) return libs;
                foreach (var kv in lf.BlockList)
                {
                    string path = kv.Value.Get("path");
                    if (string.IsNullOrEmpty(path) || !IsLocalPath(path)) continue;
                    try
                    {
                        path = Path.GetFullPath(path);
                    }
                    catch (Exception)
                    {
                        continue;
                    }
                    if (!libs.Exists(x => string.Equals(x, path, StringComparison.OrdinalIgnoreCase)))
                        libs.Add(path);
                }
            }
            catch (Exception ex)
            {
                Log.Info("libraryfolders.vdf unreadable: " + ex.Message);
            }
            return libs;
        }

        public static Dictionary<string, FoundGame> FindAll(IDictionary<string, string> located, string expectedMainSha)
        {
            var found = new Dictionary<string, FoundGame>();
            var libs = Libraries(SteamRoot());
            foreach (var spec in GameSpec.All)
            {
                FoundGame g = null;
                string loc;
                if (located != null && located.TryGetValue(spec.Key, out loc) && !string.IsNullOrEmpty(loc) && Path.IsPathRooted(loc))
                    g = FromFolder(spec, loc, expectedMainSha);
                if (g == null || !g.Usable)
                {
                    var steam = FromSteam(spec, libs, expectedMainSha);
                    if (steam != null) g = steam;
                }
                if (g != null) found[spec.Key] = g;
            }
            return found;
        }

        static FoundGame FromSteam(GameSpec spec, List<string> libs, string expectedMainSha)
        {
            foreach (var lib in libs)
            {
                string acf = Path.Combine(lib, "steamapps", "appmanifest_" + spec.AppId + ".acf");
                if (!File.Exists(acf)) continue;
                VdfNode st;
                try
                {
                    var root = Vdf.ParseFile(acf);
                    st = root.Block("AppState");
                }
                catch (Exception ex)
                {
                    Log.Info(spec.Key + ": manifest unreadable: " + ex.Message);
                    continue;
                }
                if (st == null) continue;
                string installdir = st.Get("installdir");
                if (string.IsNullOrEmpty(installdir) || installdir.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0) continue;
                string folder = Path.Combine(lib, "steamapps", "common", installdir);
                string exe = Path.Combine(folder, installdir + ".exe");
                if (!File.Exists(exe)) continue;
                string build = st.Get("buildid");
                if (build != null && !BuildIdPattern.IsMatch(build)) build = null;   // it goes into a cache folder name
                var g = new FoundGame { Spec = spec, Folder = folder, Exe = exe, BuildId = build };
                int flags;
                g.StateFlags = int.TryParse(st.Get("StateFlags"), out flags) ? flags : -1;
                Check(g, expectedMainSha);
                return g;
            }
            return null;
        }

        // A folder the player picked: it must hold this game's exe, and the exe must pass the check.
        public static FoundGame FromFolder(GameSpec spec, string folder, string expectedMainSha)
        {
            if (string.IsNullOrEmpty(folder) || !IsLocalPath(folder)) return null;
            string exe = Path.Combine(folder, spec.ExeName);
            if (!File.Exists(exe)) return null;
            var g = new FoundGame { Spec = spec, Folder = Path.GetFullPath(folder), Exe = Path.GetFullPath(exe), StateFlags = -1, Located = true };
            Check(g, expectedMainSha);
            return g;
        }

        static void Check(FoundGame g, string expectedMainSha)
        {
            try
            {
                var fi = new FileInfo(g.Exe);
                g.ExeSize = fi.Length;
                g.ExeTimeUtc = fi.LastWriteTimeUtc;
                using (var z = new FusedZip(g.Exe))
                {
                    var main = z.Find("main.lua");
                    if (main == null) { g.Problem = "not a supported game file (no main.lua)"; return; }
                    if (!z.HasPrefix("_assets/" + g.Spec.AssetRoot + "/")) { g.Problem = "this exe is a different game"; return; }
                    if (g.Spec.CoopReady)
                    {
                        if (z.HasPrefix("mod/")) g.CoopState = "ok";
                        else if (expectedMainSha != null && Sha256Hex(z.Read(main)) != expectedMainSha) g.CoopState = "gameupd";
                        else g.CoopState = "none";
                    }
                }
            }
            catch (Exception ex)
            {
                g.Problem = "could not read the game file: " + ex.Message;
            }
        }

        public static string Sha256Hex(byte[] data)
        {
            using (var sha = SHA256.Create())
            {
                return BitConverter.ToString(sha.ComputeHash(data)).Replace("-", "").ToLowerInvariant();
            }
        }

        // True if a process is running from this exe. If a process with the same name
        // can't be inspected, it counts as running (better to refuse a write than race the game).
        public static bool IsRunning(FoundGame g)
        {
            string name = Path.GetFileNameWithoutExtension(g.Exe);
            foreach (var p in Process.GetProcessesByName(name))
            {
                try
                {
                    string file = p.MainModule.FileName;
                    if (string.Equals(Path.GetFullPath(file), g.Exe, StringComparison.OrdinalIgnoreCase)) return true;
                }
                catch (Exception)
                {
                    return true;
                }
                finally
                {
                    p.Dispose();
                }
            }
            return false;
        }
    }
}
