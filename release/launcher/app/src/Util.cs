// Launcher-wide paths, its own small config file, a log, and the display mode list.
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Web.Script.Serialization;

namespace CoopLauncher
{
    internal static class AppInfo
    {
        // The mod's name (owner, 2026-12-16), in one place. The exe and data folder names stay neutral.
        public const string DisplayName = "Rally";
        public const string DataFolderName = "CoopModLauncher";
        public const string Version = BuildInfo.Version;   // from the repo's VERSION file

        public static string DataDir
        {
            get
            {
                var probe = TestOnDataDir;
                if (probe != null) probe();
#if RIG_SHOTS
                var rig = RigShotsDataDir;
                if (rig != null) return rig;
#endif
                return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), DataFolderName);
            }
        }
        // For tests (TASK-671, the rig's world build): runs before the real data folder is looked
        // up, so the test exe can refuse the lookup; always null in the launcher.
        internal static Action TestOnDataDir { get; set; }
#if RIG_SHOTS
        // TASK-671 (f), the test exe's shot run only (tests/RigShots.cs). build.ps1 defines RIG_SHOTS
        // for the test compile only, never for a player exe, and scans every player exe for these
        // names. The data folder (fenced in the repo's studio\test-reports\_lshots), the launcher
        // build whose ui\ and WebView2 DLLs the page uses, the save folder Home's progress reads
        // (null: the real one), and the last word on the games found (null: as detected).
        internal static string RigShotsDataDir { get; set; }
        internal static string RigShotsAppDir { get; set; }
        internal static string RigShotsSaveFolder { get; set; }
        internal static Func<Dictionary<string, FoundGame>, Dictionary<string, FoundGame>> RigShotsGames { get; set; }
        // TASK-683: called on the world worker after each build step (null: nothing); the shot run holds
        // the last building step here so "3_building" is shot while the world still builds.
        internal static Action<int> RigShotsWorldStep { get; set; }
#endif

        public static string ArtDir { get { return Path.Combine(DataDir, "art"); } }
        public static string WebViewDir { get { return Path.Combine(DataDir, "webview"); } }
        public static string ConfigPath { get { return Path.Combine(DataDir, "launcher.json"); } }
        public static string LogPath { get { return Path.Combine(DataDir, "launcher.log"); } }
#if RIG_SHOTS
        public static string UiDir { get { return Path.Combine(RigShotsAppDir ?? AppDomain.CurrentDomain.BaseDirectory, "ui"); } }
#else
        public static string UiDir { get { return Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "ui"); } }
#endif
    }

    // The launcher's own settings (never the game's files).
    internal sealed class LauncherConfig
    {
        public Dictionary<string, string> located = new Dictionary<string, string>();
        public bool checkUpdates = true;   // Settings, Launcher: "Check for updates" (a missing key stays on)
#if FRIENDS
        // TASK-379: FRIENDS builds only. A build without them drops both keys from launcher.json on its next save.
        public bool steamFriends = false;  // TASK-313 R6: the Steam friends helper; the Friends panel's first-run note and switch turn it on
        public List<string> friendMutes = new List<string>();   // TASK-313 L2: muted friends' Steam IDs; never logged or exported
#endif
        public string discordInvite = "";  // the Discord invite link (DiscordLink.Valid); empty hides it

        public static LauncherConfig Load() { return Load(AppInfo.ConfigPath); }
        public void Save() { Save(AppInfo.ConfigPath); }

        public static LauncherConfig Load(string path)
        {
            try
            {
                if (File.Exists(path))
                {
                    var c = new JavaScriptSerializer().Deserialize<LauncherConfig>(File.ReadAllText(path, Encoding.UTF8));
                    if (c != null && c.located != null) return c;
                }
            }
            catch (Exception ex)
            {
                Log.Info("launcher.json unreadable, using defaults: " + ex.Message);
            }
            return new LauncherConfig();
        }

        // Every change to a LauncherConfig and every save hold this one lock (TASK-313 4c review):
        // the temp file name is shared, so two saves at once would collide.
        public static readonly object SaveLock = new object();

        public void Save(string path)
        {
            lock (SaveLock)
            {
                Directory.CreateDirectory(Path.GetDirectoryName(path));
                string tmp = path + ".tmp";
                File.WriteAllText(tmp, new JavaScriptSerializer().Serialize(this), new UTF8Encoding(false));
                if (File.Exists(path)) File.Replace(tmp, path, null, true);
                else File.Move(tmp, path);
            }
        }
    }

    internal static class Log
    {
        static readonly object Lock = new object();
        public static bool ToFile = true;
        public static Action<string> Sink { get; set; }   // tests: sees every line

        public static void Info(string line)
        {
            string text = DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " " + line;
            lock (Lock)
            {
                if (Sink != null) Sink(line);
                if (!ToFile) return;
                try
                {
                    Directory.CreateDirectory(AppInfo.DataDir);
                    File.AppendAllText(AppInfo.LogPath, text + Environment.NewLine, Encoding.UTF8);
                }
                catch (Exception)
                {
                    // logging must never stop the launcher
                }
            }
        }
    }

    internal static class Display
    {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct DEVMODE
        {
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
            public short dmSpecVersion, dmDriverVersion, dmSize, dmDriverExtra;
            public int dmFields, dmPositionX, dmPositionY, dmDisplayOrientation, dmDisplayFixedOutput;
            public short dmColor, dmDuplex, dmYResolution, dmTTOption, dmCollate;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
            public short dmLogPixels;
            public int dmBitsPerPel, dmPelsWidth, dmPelsHeight, dmDisplayFlags, dmDisplayFrequency;
            public int dmICMMethod, dmICMIntent, dmMediaType, dmDitherType, dmReserved1, dmReserved2, dmPanningWidth, dmPanningHeight;
        }

        [DllImport("user32", CharSet = CharSet.Unicode)]
        static extern bool EnumDisplaySettingsW(string device, int mode, ref DEVMODE dm);
        const int ENUM_CURRENT_SETTINGS = -1;

        // Full-screen modes of the main monitor, largest last, like love.window.getFullscreenModes(1).
        public static List<int[]> Modes()
        {
            var seen = new HashSet<long>();
            var list = new List<int[]>();
            var dm = new DEVMODE();
            dm.dmSize = (short)Marshal.SizeOf(typeof(DEVMODE));
            for (int i = 0; EnumDisplaySettingsW(null, i, ref dm); i++)
            {
                long k = ((long)dm.dmPelsWidth << 32) | (uint)dm.dmPelsHeight;
                if (dm.dmPelsWidth > 0 && dm.dmPelsHeight > 0 && seen.Add(k)) list.Add(new[] { dm.dmPelsWidth, dm.dmPelsHeight });
            }
            list.Sort((a, b) => a[0] != b[0] ? a[0].CompareTo(b[0]) : a[1].CompareTo(b[1]));
            return list;
        }

        public static int[] Current()
        {
            var dm = new DEVMODE();
            dm.dmSize = (short)Marshal.SizeOf(typeof(DEVMODE));
            if (EnumDisplaySettingsW(null, ENUM_CURRENT_SETTINGS, ref dm)) return new[] { dm.dmPelsWidth, dm.dmPelsHeight };
            return null;
        }
    }
}
