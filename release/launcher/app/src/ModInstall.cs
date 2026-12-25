// Install, update and remove the co-op mod (TASK-171; built in since TASK-197).
//
// The installer is StubInstaller (StubInstall.cs), a port of the repo injector's stub
// mode that runs inside the launcher: no Python and no other program. The only value
// that goes into it is the game exe path, and that comes from detection (FoundGame),
// never from the page. The page can only say which game and which of the four actions.
//
// The installer's status fields are the injector's --status JSON (TASK-162):
//   {"state", "compatible", "detail", ...}; state installed | not_installed |
//   out_of_date | error.
//
// Never a silent success: after install, update or remove, the game file must have
// changed and the status must report the expected state, or the action is an error.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Security.Cryptography;
using System.Text;

namespace CoopLauncher
{
    internal sealed class ModInstaller
    {
        public const string StateInstalled = "installed";
        public const string StateNotInstalled = "not_installed";
        public const string StateOutdated = "out_of_date";
        public const string StateErrorName = "error";
        const string StateError = StateErrorName;
        // Not an injector state: not_installed with compatible false (the game was updated
        // and this mod build doesn't match it yet).
        public const string StateGameUpdated = "game_updated";
        // Not an injector state either: out_of_date, but the exe holds a whole dev or newer
        // build (IModEngine.TestBuild). Status reports it as out_of_date with testBuild true;
        // only the One Kingdom rule (Fuse.Request) uses this name.
        public const string StateTestBuild = "test_build";
        static readonly string[] KnownStates = { StateInstalled, StateNotInstalled, StateOutdated, StateError };

        const int MaxErrorChars = 700;
        static readonly string[] ProtectedSuffixes = { ".vanilla.exe", ".exe.backup" };

        readonly IModEngine _engine;
        readonly string _unavailable;   // why there is no installer in this build, or null
        public readonly bool RemoveReady;

        public ModInstaller(IModEngine engine, bool removeReady, string unavailable)
        {
            _engine = engine;
            RemoveReady = removeReady;
            _unavailable = unavailable;
            if (_unavailable == null && _engine == null) _unavailable = "this launcher build has no co-op installer";
        }

        // The built-in installer, with the co-op files next to the launcher (mod\, stub\),
        // each pinned by SHA-256 when the launcher was built.
        public static ModInstaller FromBuild(string launcherDir)
        {
            return new ModInstaller(StubInstaller.FromBuild(launcherDir), true, null);
        }

        public string Unavailable
        {
            get { return _unavailable ?? _engine.Unavailable; }
        }

        // What the page needs to grey out the buttons. Act still checks both itself.
        public static void AddRunFlags(Dictionary<string, object> o, FoundGame g)
        {
            o["running"] = g != null && g.Usable && Detect.IsRunning(g);
            o["steamBusy"] = g != null && g.StateFlags >= 0 && g.StateFlags != Detect.StateFullyInstalled;
        }

        public Dictionary<string, object> Info()
        {
            var u = Unavailable;
            return new Dictionary<string, object> { { "available", u == null }, { "reason", u }, { "removeReady", RemoveReady } };
        }

        // ---------- status ----------

        public Dictionary<string, object> Status(FoundGame g)
        {
            string exe = CheckTarget(g);
            Ready();
            Dictionary<string, object> raw;
            try { raw = _engine.Status(exe); }
            catch (InvalidOperationException ex) { throw new InvalidOperationException("Couldn't read the co-op state: " + Short(ex.Message, MaxErrorChars)); }
            var st = MapStatus(raw);
            if ((string)st["state"] == StateError)
                throw new InvalidOperationException("Couldn't read the co-op state: " + ((string)st["detail"] ?? "no reason given"));
            // TASK-434: a test build stays out_of_date (Update still works); the page and the
            // One Kingdom rule read testBuild.
            st["testBuild"] = (string)st["state"] == StateOutdated && _engine.TestBuild(exe) != null;
            return st;
        }

        void Ready()
        {
            string unavailable = Unavailable;
            if (unavailable != null) throw new InvalidOperationException("Can't change co-op: " + unavailable + ".");
        }

        // The installer's status fields. Read:
        //   state       installed | not_installed | out_of_date | error
        //   compatible  bool: install would accept this game build (false + not_installed
        //               is reported to the page as game_updated)
        //   detail      reason text or null, shown as it is (control characters dropped)
        public static Dictionary<string, object> MapStatus(Dictionary<string, object> j)
        {
            if (j == null) throw new InvalidOperationException("The co-op installer gave no status.");
            object v;
            string state = j.TryGetValue("state", out v) ? v as string : null;
            if (state == null || Array.IndexOf(KnownStates, state) < 0)
                throw new InvalidOperationException("The co-op installer gave a state this launcher doesn't know: " + Short(state ?? "(none)", 40));
            bool compatible = j.TryGetValue("compatible", out v) && v is bool && (bool)v;
            if (state == StateNotInstalled && j.ContainsKey("compatible") && !compatible) state = StateGameUpdated;
            var o = new Dictionary<string, object> { { "state", state } };
            o["detail"] = j.TryGetValue("detail", out v) && v is string ? Short((string)v, MaxErrorChars) : null;
            return o;
        }

        // ---------- install, update, remove ----------

        public Dictionary<string, object> Act(FoundGame g, string action)
        {
            if (action == "remove" && !RemoveReady) throw new InvalidOperationException("Removing co-op from the launcher comes with the next update.");
            if (action != "install" && action != "update" && action != "remove") throw new ArgumentException("unknown action");
            string exe = CheckTarget(g);
            if (Detect.IsRunning(g)) throw new InvalidOperationException("Close " + g.Spec.Title + " first.");
            if (g.StateFlags >= 0 && g.StateFlags != Detect.StateFullyInstalled)
                throw new InvalidOperationException("Steam is updating " + g.Spec.Title + ". Wait until it's done.");

            string before = Status(g)["state"] as string;
            if (action == "install" && before != StateNotInstalled) throw new InvalidOperationException(WhyNot(g, action, before));
            if (action == "update" && before != StateOutdated) throw new InvalidOperationException(WhyNot(g, action, before));
            if (action == "remove" && before != StateInstalled && before != StateOutdated) throw new InvalidOperationException(WhyNot(g, action, before));

            string hashBefore = FileSha256(exe);
            string message;
            try { message = action == "remove" ? _engine.Remove(exe) : _engine.Install(exe); }
            catch (InvalidOperationException ex)
            {
                Log.Info(g.Spec.Key + ": mod " + action + " failed: " + ex.Message);
                throw new InvalidOperationException(Verb(action) + " failed: " + Short(ex.Message, MaxErrorChars));
            }
            Log.Info(g.Spec.Key + ": mod " + action + ": " + message);

            string hashAfter = FileSha256(exe);
            if (hashAfter == hashBefore)
                throw new InvalidOperationException("The installer said it finished, but " + g.Spec.ExeName + " did not change. Co-op was not " + Past(action) + ".");
            var after = Status(g);
            string want = action == "remove" ? StateNotInstalled : StateInstalled;
            if ((string)after["state"] != want)
                throw new InvalidOperationException("The installer said it finished, but the game now reports co-op as " + Words((string)after["state"]) + ".");
            Log.Info(g.Spec.Key + ": mod " + Past(action));
            after["action"] = action;
            // Remove's closing line says how it restored the game (exact copy or rebuilt).
            after["message"] = action == "remove" ? Short(message, MaxErrorChars) : null;
            return after;
        }

        static string WhyNot(FoundGame g, string action, string state)
        {
            if (state == StateGameUpdated) return g.Spec.Title + " was updated. Co-op waits for a version made for this game update.";
            return "Can't " + action + ": co-op is " + Words(state) + " in " + g.Spec.Title + ".";
        }

        static string Words(string state)
        {
            switch (state)
            {
                case StateInstalled: return "installed";
                case StateNotInstalled: return "not installed";
                case StateOutdated: return "installed in an older version";
                case StateGameUpdated: return "waiting for a version that matches the game";
                default: return state;
            }
        }

        static string Verb(string action) { return action == "install" ? "Install" : action == "update" ? "Update" : "Remove"; }
        static string Past(string action) { return action == "install" ? "installed" : action == "update" ? "updated" : "removed"; }

        // The exe path that goes to the installer: from detection only, and only the
        // game's own exe name (never a vanilla copy or a backup).
        static string CheckTarget(FoundGame g)
        {
            if (g == null || !g.Usable) throw new InvalidOperationException("The game was not found on this PC.");
            if (!g.Spec.CoopReady) throw new InvalidOperationException("Co-op doesn't run in " + g.Spec.Title + " yet.");
            string exe = g.Exe;
            if (string.IsNullOrEmpty(exe) || !Path.IsPathRooted(exe) || exe.IndexOf('"') >= 0 || exe.IndexOf('\0') >= 0)
                throw new InvalidOperationException("The game's path can't be used.");
            if (!Detect.IsLocalPath(exe)) throw new InvalidOperationException("The game is on a network path. Co-op installs only into a game on this PC's own drives.");
            if (!string.Equals(Path.GetFileName(exe), g.Spec.ExeName, StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("The game file is not " + g.Spec.ExeName + ".");
            foreach (var s in ProtectedSuffixes)
                if (exe.EndsWith(s, StringComparison.OrdinalIgnoreCase)) throw new InvalidOperationException("That is a copy of the game, not the game.");
            if (!File.Exists(exe)) throw new InvalidOperationException(g.Spec.ExeName + " is gone. Rescan in Settings, Games.");
            return exe;
        }

        static string Short(string s, int max)
        {
            var b = new StringBuilder();
            foreach (char c in s)
            {
                // No controls, and no format (bidi overrides) or line/paragraph separators.
                var cat = CharUnicodeInfo.GetUnicodeCategory(c);
                if (char.IsControl(c) || cat == UnicodeCategory.Format || cat == UnicodeCategory.LineSeparator || cat == UnicodeCategory.ParagraphSeparator) continue;
                b.Append(c);
            }
            s = b.ToString();
            return s.Length <= max ? s : s.Substring(0, max) + "...";
        }

        public static string FileSha256Bytes(byte[] data)
        {
            using (var sha = SHA256.Create())
            {
                return BitConverter.ToString(sha.ComputeHash(data)).Replace("-", "");
            }
        }

        public static string FileSha256(string path)
        {
            using (var sha = SHA256.Create())
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read))
            {
                return BitConverter.ToString(sha.ComputeHash(fs)).Replace("-", "");
            }
        }
    }
}
