// The game settings the launcher shows, with the game's own keys, values and defaults
// (release/launcher/PLAN.md, "Game settings"; defaults from decompiled/kr1/all/main_utils.lua:223).
// Only these keys are ever written; every other key in the file is kept as it is.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;

namespace CoopLauncher
{
    internal static class GameSettings
    {
        public static readonly string[] Locales = { "en", "de", "es", "fr", "pt", "ru", "ja", "ko", "zh-Hans", "zh-Hant" };

        // key -> default shown when the file doesn't have the key
        public static readonly Dictionary<string, object> Defaults = new Dictionary<string, object>
        {
            { "width", 1024 }, { "height", 768 }, { "fullscreen", false }, { "texture_size", "fullhd" },
            { "fps", 60 }, { "vsync", false }, { "large_pointer", false }, { "locale", "en" },
            { "volume_music", 0.5 }, { "volume_fx", 1.0 },
        };

        // The keys the game's storage:save_settings writes (SETTINGS_PARAMS,
        // decompiled/kr1/all/storage.lua:25-64; the 2026 game adds only `timestamp`). Any other
        // key is dropped by the game's next save, so a file the launcher makes holds only these.
        public static readonly HashSet<string> SavedKeys = new HashSet<string>(StringComparer.Ordinal) {
            "fps", "fullscreen", "height", "texture_size", "volume_fx", "volume_music", "volume_vibration", "vsync", "width", "msaa",
            "locale", "large_pointer", "highdpi", "pause_on_switch", "key_pow_1", "key_pow_2", "key_pow_3", "key_hero_1", "key_hero_2",
            "key_hero_3", "key_wave", "key_wave_info", "key_show_noti", "key_pointer", "key_up", "key_down", "key_left", "key_right",
            "joy_pointer_power", "joy_pointer_speed", "joy_pointer_threshold", "joy_pointer_accel", "joy_pointer_accel_max",
            "joy_pointer_accel_timeout", "joy_rate_limit_delay", "joy_rate_limit_delay_repeat", "joy_y_axis_factor", "nav_key_step",
            "nav_key_step_alt" };

        const int MinSide = 320, MaxSide = 16384;

        // Returns the value to write, or throws if the page sent something the game wouldn't accept.
        public static object Validate(string key, object v)
        {
            switch (key)
            {
                case "width":
                case "height":
                    {
                        int n = ToInt(v);
                        if (n < MinSide || n > MaxSide) throw new ArgumentException(key + " out of range");
                        return n;
                    }
                case "fps":
                    {
                        int n = ToInt(v);
                        if (n != 30 && n != 60) throw new ArgumentException("fps must be 30 or 60");
                        return n;
                    }
                case "fullscreen":
                case "vsync":
                case "large_pointer":
                    if (!(v is bool)) throw new ArgumentException(key + " must be on or off");
                    return v;
                case "texture_size":
                    if (!("fullhd".Equals(v) || "ipad".Equals(v))) throw new ArgumentException("bad image quality");
                    return v;
                case "locale":
                    if (Array.IndexOf(Locales, v as string) < 0) throw new ArgumentException("unknown language");
                    return v;
                case "volume_music":
                case "volume_fx":
                    {
                        if (v is bool || v is string || v == null) throw new ArgumentException(key + " must be a number");
                        double d = Convert.ToDouble(v, CultureInfo.InvariantCulture);
                        if (double.IsNaN(d) || d < 0 || d > 1) throw new ArgumentException(key + " out of range");
                        return Math.Round(d, 2);
                    }
                default:
                    throw new ArgumentException("not a setting the launcher changes: " + key);
            }
        }

        static int ToInt(object v)
        {
            if (v is bool || v is string || v == null) throw new ArgumentException("not a number");
            double d = Convert.ToDouble(v, CultureInfo.InvariantCulture);
            if (d != Math.Floor(d) || d > int.MaxValue || d < int.MinValue) throw new ArgumentException("not a whole number");
            return (int)d;
        }

        // Values for the page: the file's value where it has the right type, else the default.
        public static Dictionary<string, object> ReadValues(SettingsFile f)
        {
            var o = new Dictionary<string, object>();
            foreach (var kv in Defaults)
            {
                object v = kv.Value;
                var e = f == null ? null : f.Find(kv.Key);
                if (e != null && e.Value != null)
                {
                    try { v = Validate(kv.Key, e.Value); }
                    catch (ArgumentException) { v = kv.Value; }
                }
                o[kv.Key] = v;
            }
            return o;
        }

        // Applies the changed keys to a copy of the file's bytes. Keys whose value
        // already matches are left alone. Returns the keys that changed.
        public static List<string> Apply(SettingsFile f, IDictionary<string, object> changes)
        {
            var current = ReadValues(f);
            var changed = new List<string>();
            var keys = new List<string>(changes.Keys);
            keys.Sort(StringComparer.Ordinal);
            foreach (var key in keys)
            {
                object v = Validate(key, changes[key]);
                var e = f.Find(key);
                if (e != null && e.Value != null && Same(e.Value, v)) continue;
                if (e == null && Same(current[key], v)) continue;   // the game already uses this default
                f.Set(key, v);
                changed.Add(key);
            }
            return changed;
        }

        static bool Same(object a, object b)
        {
            if (a is string || b is string || a is bool || b is bool) return Equals(a, b);
            return Math.Abs(Convert.ToDouble(a, CultureInfo.InvariantCulture) - Convert.ToDouble(b, CultureInfo.InvariantCulture)) < 1e-9;
        }

        // TASK-323b: the game no longer shows its settings window, which made settings.lua, so the
        // launcher makes it when it's missing: `return { ... }` with the values the player chose,
        // each one written even when it equals a default (the game fills the rest from its own
        // defaults). Only SavedKeys: the launcher's keys are all in it.
        public static SettingsFile NewFile(IDictionary<string, object> values)
        {
            var f = SettingsFile.Parse(System.Text.Encoding.ASCII.GetBytes("return {\n}\n"));
            var keys = new List<string>(values.Keys);
            keys.Sort(StringComparer.Ordinal);
            foreach (var key in keys)
            {
                if (!SavedKeys.Contains(key)) throw new ArgumentException("not a key the game saves: " + key);
                f.Set(key, Validate(key, values[key]));
            }
            return f;
        }

        public const string NoAppData = "Windows didn't say where your AppData folder is, so the launcher won't read or write the game's settings file.";

        // A drive path (C:\...) or a UNC path: never relative, and never drive-relative ("C:x", "\x").
        public static bool IsFullPath(string path)
        {
            if (string.IsNullOrEmpty(path) || !Path.IsPathRooted(path)) return false;
            if (path.StartsWith(@"\\", StringComparison.Ordinal)) return true;
            return path.Length >= 3 && char.IsLetter(path[0]) && path[1] == ':' && (path[2] == '\\' || path[2] == '/');
        }

        // A new settings file, never over one that appeared meanwhile. The save folder is made
        // if the game hasn't made it yet; a save folder that is a link is refused.
        public static void CreateNew(string path, byte[] bytes)
        {
            // S323-2: with %APPDATA% unresolved the path is relative; never make it in the working folder.
            if (!IsFullPath(path)) throw new InvalidOperationException(NoAppData);
            string dir = Path.GetDirectoryName(path);
            if (Directory.Exists(dir) && SelfUpdate.IsReparse(dir)) throw new InvalidOperationException("The game's save folder is a link; the launcher won't write into it.");
            Directory.CreateDirectory(dir);
            using (var s = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                s.Write(bytes, 0, bytes.Length);
                s.Flush(true);
            }
        }

        // Writes the file through a temp file in the same folder and an atomic replace.
        public static void WriteAtomically(string path, byte[] bytes)
        {
            if (!IsFullPath(path)) throw new InvalidOperationException(NoAppData);
            string tmp = path + ".launcher-tmp";
            try
            {
                File.WriteAllBytes(tmp, bytes);
                File.Replace(tmp, path, null, true);
            }
            finally
            {
                if (File.Exists(tmp)) File.Delete(tmp);
            }
        }

        public static SettingsFile ReadFile(string path)
        {
            if (!IsFullPath(path)) throw new InvalidOperationException(NoAppData);
            var info = new FileInfo(path);
            if (info.Length > SettingsFile.MaxBytes) throw new FormatException("settings file is too large");
            return SettingsFile.Parse(File.ReadAllBytes(path));
        }
    }
}
