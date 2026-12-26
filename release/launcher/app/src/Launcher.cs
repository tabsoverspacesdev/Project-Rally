// What the page can ask the launcher to do. Every request comes through MainForm's
// web message handler; each command checks its own arguments. Installing, updating
// and removing the mod go through ModInstaller (built-in installer, exe path from detection).
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;

namespace CoopLauncher
{
    internal sealed class Launcher
    {
        public const string ArtHost = "art.launcher.example";
        // The game's title font, answered by MainForm with CORS for the page's origin only.
        // Only URLs this class built (game key, exe fingerprint, file name) are answered.
        public const string FontHost = "font.launcher.example";
        public const string FontName = "ObelixPro.ttf";
        volatile Dictionary<string, string> _fonts = new Dictionary<string, string>();   // font URL -> cached file

        readonly object _sync = new object();
        readonly string _expectedMainSha;
        readonly LauncherConfig _cfg;
        readonly ModInstaller _mod;
        readonly Updater _updater;
        readonly object _updSync = new object();   // network work never holds _sync
        readonly object _addonSync = new object(); // the Addons tab's folder scans never hold _sync
        Dictionary<string, FoundGame> _games = new Dictionary<string, FoundGame>();
        readonly Dictionary<string, GameArt> _art = new Dictionary<string, GameArt>();
        readonly Dictionary<string, string> _artError = new Dictionary<string, string>();
        // The world fill (WorldCache.cs), checked or built once per start, off the UI thread.
        int _worldStarted;
        // The check or build's state, Home's verified copy and gen (WorldView).
        readonly WorldView _world = new WorldView();
        // The first scan waits at most this long for the start's check.
        const int WorldDecideMs = 3000;
        // The page's first scan (Home) waits for the world itself: the check at most
        // WorldDecideMs after the world work began, a real build at most WorldBuildWaitMs; past
        // it Home shows board 41 and the world swaps in when the build ends.
        const int WorldBuildWaitMs = 10000;
        // The early scan (Program, before the window) and the page's scan: the early
        // scan's games used once, the wait with _sync free (PageScanGate, WorldHome.cs).
        bool _scanned;
        readonly PageScanGate _pageScan = new PageScanGate();
        readonly StartTimes _times = new StartTimes();
        public Action<Dictionary<string, object>> OnWorld;   // MainForm posts it to the page

        // Self-update (SelfUpdate.cs): how this start came about, and what the page has seen.
        string _updatedFrom, _failedTo;   // versions from Program's flags, or null
        bool _confirmed, _pageSeen, _reapplied;
        volatile bool _closing;           // restarting for an update: no new work
        public Action OnRestart;          // MainForm closes the window

        public Launcher(string expectedMainSha, ModInstaller mod, bool shot = false)
        {
            _expectedMainSha = expectedMainSha;
            _mod = mod;
            _cfg = LauncherConfig.Load();
            _updater = new Updater(UpdateFeed.FromBuild(), AppInfo.Version, AppInfo.DataDir, Updater.KeyFromBuild());
            _updater.Enabled = _cfg.checkUpdates;
            _updater.Hint(UpdateHint.Take(UpdateHint.SaveFolders()));
            // The Friends panel and its Steam helper exist only in a FRIENDS build
            // (build.ps1 $ShipFriends). Without it nothing here asks Steam for friends.
#if FRIENDS
            // The Steam friends helper. Off until the player turns it on in the
            // Friends panel after the first-run note; never in a --shot run.
            _steam = new SteamFriendsHost(() => HelperProcess.Start(Install), AnyGameActive, () => StubInstaller.PinnedBuildId(BuildInfo.PayloadPins));
            if (_cfg.steamFriends && !shot) _steam.Start();
            _friends = new FriendsPanel(_steam, () => _cfg.steamFriends, () => StubInstaller.PinnedBuildId(BuildInfo.PayloadPins),
                () => { lock (_cfgLock) return new List<string>(_cfg.friendMutes ?? new List<string>()); });
            _shot = shot;
#endif
        }

        readonly object _cfgLock = LauncherConfig.SaveLock;   // one lock for every config change and save; taken after _sync, never before
#if FRIENDS
        readonly FriendsPanel _friends;
        readonly bool _shot;

        static bool BoolArg(IDictionary<string, object> args, string name)
        {
            object v;
            if (args == null || !args.TryGetValue(name, out v) || !(v is bool)) throw new ArgumentException("missing " + name);
            return (bool)v;
        }

        // The view number the page got with friends_status. JSON gives an int or a long.
        static long GenArg(IDictionary<string, object> args)
        {
            object v;
            if (args == null || !args.TryGetValue("gen", out v)) throw new ArgumentException("missing gen");
            if (v is int) return (int)v;
            if (v is long) return (long)v;
            throw new ArgumentException("missing gen");
        }

        // The Friends panel's commands. None waits for _sync except Invite and Join,
        // which start KR1 as Play does.
        object FriendsCommand(string cmd, IDictionary<string, object> args)
        {
            if (cmd == "friends_status") return _friends.Status(UnixNow());
            if (cmd == "friends_set")
            {
                bool on = BoolArg(args, "on");
                lock (_cfgLock) { _cfg.steamFriends = on; _cfg.Save(); }
                if (on && !_shot) _steam.Start(); else _steam.Dispose();
                Log.Info("steam friends " + (on ? "on" : "off"));
                return _friends.Status(UnixNow());
            }
            if (cmd == "friends_mute")
            {
                string key = _friends.MuteKey(Arg<string>(args, "h"), GenArg(args), UnixNow());
                bool mute = BoolArg(args, "mute");
                lock (_cfgLock)
                {
                    if (_cfg.friendMutes == null) _cfg.friendMutes = new List<string>();
                    _cfg.friendMutes.Remove(key);
                    if (mute) _cfg.friendMutes.Add(key);
                    _cfg.Save();
                }
                return _friends.Status(UnixNow());
            }
            // friends_invite, friends_join: the ticket first, then KR1 starts.
            FoundGame g;
            lock (_sync) { if (!_games.TryGetValue("kr1", out g) || !g.Usable) throw new InvalidOperationException("Kingdom Rush was not found on this PC"); }
            if (Detect.IsRunning(g)) throw new InvalidOperationException("Close Kingdom Rush first.");
            Action<string, string, bool> write = (role, tag, open) => InviteTicket.Write(GameFiles.SaveFolder(), role, tag, open, UnixNow());
            if (cmd == "friends_invite") _friends.Invite(Arg<string>(args, "h"), GenArg(args), UnixNow(), write);
            else _friends.Join(Arg<string>(args, "h"), GenArg(args), UnixNow(), write);
            lock (_sync) return Play(g);
        }

        readonly GameWatch _kr1Watch = new GameWatch();
        readonly GameWatch _otherWatch = new GameWatch();   // KRF or KRO started from here (the Steam helper waits for it)
        string _otherKey;
        readonly SteamFriendsHost _steam;
        static long UnixNow() { return (long)(DateTime.UtcNow - new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc)).TotalSeconds; }

        // KR1 as the launcher found it, running now. Read under _sync: Scan replaces _games.
        bool Kr1Running() { return GameRunning("kr1"); }

        bool GameRunning(string key)
        {
            FoundGame g;
            lock (_sync) { if (key == null || !_games.TryGetValue(key, out g) || !g.Usable) return false; }
            return Detect.IsRunning(g);
        }

        // A game the launcher started is starting or running (no helper then).
        bool AnyGameActive()
        {
            long now = UnixNow();
            bool kr1 = _kr1Watch.Active(now, Kr1Running);
            bool other = _otherWatch.Active(now, () => GameRunning(_otherKey));
            return kr1 || other;
        }
#endif

        static string Install { get { return AppDomain.CurrentDomain.BaseDirectory; } }

        public void SetUpdateStart(string updatedFrom, string failedTo)
        {
            _updatedFrom = updatedFrom;
            _failedTo = failedTo;
        }

        // The page has loaded and sent its first message: an update that started this
        // launcher is now confirmed (the applier stops watching), and its leftovers go.
        public void PageReady()
        {
            if (_pageSeen) return;
            _pageSeen = true;
            _times.Mark(StartTimes.Boot);   // the page drew its loading screen, then sent its first scan
            if (_updatedFrom == null) return;
            try { _confirmed = SelfUpdate.Confirm(Install, AppInfo.Version, AppInfo.DataDir); }
            catch (Exception ex) { Log.Info("update not confirmed: " + ex.Message); }
        }

        public object Handle(string cmd, IDictionary<string, object> args)
        {
            if (_closing) throw new InvalidOperationException("The launcher is restarting to finish the update.");
            if (cmd == "update_apply") return ApplyUpdate();
            if (cmd == "update_check")
            {
                object now;
                bool force = args != null && args.TryGetValue("now", out now) && now is bool && (bool)now;
                lock (_updSync)
                {
                    // The mod's rally-update-hint.txt, at start and again on each check,
                    // so a refused join while this window stays open still counts. It only starts
                    // a check (Updater.Hint).
                    _updater.Hint(UpdateHint.Take(UpdateHint.SaveFolders()));
                    return _updater.Check(force);
                }
            }
            // Files only, never the network: it doesn't wait for a check in progress.
            if (cmd == "changelog") return ChangelogInfo();
            // One Kingdom progress: the volatile nonce and one small file, so the 250 ms poll never
            // waits on Scan or Play, and a slow file can't hold them up.
            if (cmd == "fuse_progress") return FuseProgress();
            // The world fill build's progress; never _sync, so the poll never waits.
            if (cmd == "world_status") return WorldStatus();
            // Home's co-op progress: read only, numbers only, no argument read; one
            // read at a time with a 2 s cache, and never _sync or Scan.
            if (cmd == "progress") return _progress.Get(() => CoopProgress.Reply(GameFiles.SaveFolder(), ProgressGames()));
            // The page's scan waits for the world outside _sync (the world's push takes it).
            if (cmd == "scan") return PageScan();
#if FRIENDS
            if (cmd.StartsWith("friends_", StringComparison.Ordinal) && (cmd == "friends_status" || cmd == "friends_set" || cmd == "friends_mute" || cmd == "friends_invite" || cmd == "friends_join"))
                return FriendsCommand(cmd, args);
#endif
            // The addons folder is the player's own and can be large: its own lock, so a slow scan
            // never holds up Play or any other command.
            if (cmd == "addons_list" || cmd == "addons_open" || cmd == "addons_set" || cmd == "addons_clear_script")
            {
                string soon = AddonsSoonRefusal(cmd, args);
                if (soon != null) throw new InvalidOperationException(soon);
                string key = Arg<string>(args, "game");
                lock (_addonSync)
                {
                    if (cmd == "addons_list") return AddonsList(key);
                    if (cmd == "addons_open") return AddonsOpen(key);
                    if (cmd == "addons_clear_script") return AddonsClearScript(key);
                    return AddonsSet(key, Arg<string>(args, "id"), args);
                }
            }
            lock (_sync)
            {
                // Again under the lock: ApplyUpdate sets it while holding _sync.
                if (_closing) throw new InvalidOperationException("The launcher is restarting to finish the update.");
                switch (cmd)
                {
                    case "play": return Play(Game(args, true));
                    case "settings_load": return SettingsLoad(Game(args, true));
                    case "settings_save": return SettingsSave(Game(args, true), Arg<IDictionary<string, object>>(args, "values"));
                    case "display": return DisplayModes();
                    case "open_logs": return OpenLogs();
                    case "mod_status": return _mod.Status(Game(args, true));
                    case "mod_install": return ModAct(Game(args, true), "install");
                    case "mod_update": return ModAct(Game(args, true), "update");
                    case "mod_remove": return ModAct(Game(args, true), "remove");
                    case "update_settings": return UpdateSettings(args);
                    case "coop_options_set": return CoopOptionsSet(args);
                    case "open_discord": return OpenDiscord();
                    case "update_page": return OpenReleasePage();
                    case "coop_reapply": return ReapplyCoop();
                    case "fuse_request": return FuseRequest();
                    case "store_open": return StoreOpen(Arg<string>(args, "game"));
                    default: throw new ArgumentException("unknown request");
                }
            }
        }

        static T Arg<T>(IDictionary<string, object> args, string name) where T : class
        {
            object v;
            if (args == null || !args.TryGetValue(name, out v) || !(v is T)) throw new ArgumentException("missing " + name);
            return (T)v;
        }

        FoundGame Game(IDictionary<string, object> args, bool mustBeFound)
        {
            var key = Arg<string>(args, "game");
            var spec = GameSpec.ByKey(key);
            if (spec == null) throw new ArgumentException("unknown game");
            FoundGame g;
            if (!_games.TryGetValue(key, out g) || !g.Usable)
            {
                if (mustBeFound) throw new InvalidOperationException(spec.Title + " was not found on this PC");
                return null;
            }
            return g;
        }

        // ---------- detection and art ----------

        // The games that still hold co-op, as of the last scan (the uninstall offers Remove first).
        public List<string> CoopInstalledTitles()
        {
            var titles = new List<string>();
            lock (_sync)
                foreach (var g in _games.Values) if (g.Usable && g.CoopState == "ok") titles.Add(g.Spec.Title);
            return titles;
        }

        public Dictionary<string, object> Scan()
        {
            lock (_sync)
            {
                ScanGames();
                StartWorld();
                // The start's check decides first (bounded), so Home's first state has
                // the world when the cache is valid. The worker never needs _sync before it signals.
                _world.WaitDecided(WorldDecideMs);
                return State();
            }
        }

        // Program calls this on a worker before it makes the window, so the games are
        // found, their art read and the world check or build started while the window and the
        // page's loading screen come up. A failure here is only logged: the page's scan does it again.
        public void EarlyScan()
        {
            try { _pageScan.Early(_sync, () => _closing || _scanned, ScanGames, StartWorld); }
            catch (Exception ex) { Log.Info("early scan failed (" + ex.GetType().Name + "); the page's scan tries again"); }
        }

        // The page's scan (its first one shows Home): the games (the early scan's, once), then
        // outside _sync the wait for this start's world, bounded (WorldView.WaitHome), then the state.
        Dictionary<string, object> PageScan()
        {
            return _pageScan.Run(_sync, NotClosing, ScanGames, StartWorld,
                () => _world.WaitHome(WorldDecideMs, WorldBuildWaitMs),
                () =>
                {
                    var st = State();
                    _times.Mark(StartTimes.Home);
                    return st;
                });
        }

        void NotClosing()
        {
            if (_closing) throw new InvalidOperationException("The launcher is restarting to finish the update.");
        }

        // Under _sync: the games and their art, read again.
        void ScanGames()
        {
            _scanned = true;
            _games = Detect.FindAll(_cfg.located, _expectedMainSha);
#if RIG_SHOTS
            // Here, so the early scan and every page scan pass it before Art.Load.
            if (AppInfo.RigShotsGames != null) _games = AppInfo.RigShotsGames(_games);
#endif
            _art.Clear();
            _artError.Clear();
            foreach (var g in _games.Values)
            {
                if (!g.Usable) continue;
                try
                {
                    _art[g.Spec.Key] = Art.Load(g, AppInfo.ArtDir);
                }
                catch (Exception ex)
                {
                    _artError[g.Spec.Key] = ex.Message;
                    Log.Info(g.Spec.Key + ": no art: " + ex.Message);
                }
            }
        }

        // Called under _sync after the art is read: once per start, the world fill is checked
        // (and built when its keys changed) on a worker thread from the games' cached map art.
        void StartWorld()
        {
            if (System.Threading.Interlocked.Exchange(ref _worldStarted, 1) != 0) return;
            var sources = new Dictionary<string, WorldSource>();
            foreach (var kv in _art)
            {
                ArtFrame f;
                FoundGame g;
                if (kv.Value.frames.TryGetValue("map_bg", out f) && _games.TryGetValue(kv.Key, out g) && g.Usable)
                {
                    var clouds = new Dictionary<string, ArtFrame>();
                    foreach (var c in kv.Value.frames) if (Art.CloudId(c.Key)) clouds[c.Key] = c.Value;
                    sources[kv.Key] = new WorldSource { Game = kv.Key, ArtDir = Path.Combine(AppInfo.ArtDir, kv.Key, kv.Value.key), Map = f, Clouds = clouds };
                }
            }
            // A real build's start and the end push Home's world; the push reads _art under _sync,
            // after WorldView has signalled the scan, so a waiting scan never blocks it for good.
            _world.Changed = () =>
            {
                Dictionary<string, object> push;
                lock (_sync) push = WorldInfo();
                var cb = OnWorld;
                if (cb != null) cb(push);
            };
            _world.Begin();
            _times.Mark(StartTimes.Work);
            Action<int> step = _world.Step;
#if RIG_SHOTS
            // The shot run may hold a build step (tests/RigShots.cs), after the world state moved.
            var rigStep = AppInfo.RigShotsWorldStep;
            if (rigStep != null) { var plain = step; step = s => { plain(s); rigStep(s); }; }
#endif
            System.Threading.Tasks.Task.Run(() =>
            {
                string state, verified = null;
                try { state = WorldCache.Ensure(WorldCache.DefaultRoot, sources, step, out verified); }
                catch (Exception ex) { state = "failed: " + ex.GetType().Name; Log.Info("world: build failed (" + ex.GetType().Name + ")"); }
                // Only after this start's check passed, the verified copy for Home, of the
                // key that check verified, tried again while another launcher is busy.
                // A 2-of-3 set builds the game's tiles, but Home's background stays all three (WorldView.Info).
                bool allThree = sources.Count == WorldRecipe.Games.Length;
                string bgKey = null;
                if ((state == "ok" || state == "built") && allThree)
                {
                    try { bgKey = WorldHome.PublishRetry(WorldCache.DefaultRoot, AppInfo.ArtDir, verified, WorldHome.BusyTries, WorldHome.BusyDelayMs); }
                    catch (Exception ex) { Log.Info("world: home background not served (" + ex.GetType().Name + ")"); }
                }
                // Fewer than all three games: Home's old copy goes (Ensure removed
                // world\current unless it was a One Kingdom set; WorldHome.Withdraw never throws).
                else if (state == "not all games" || !allThree)
                {
                    string whyGone;
                    WorldHome.Withdraw(WorldCache.DefaultRoot, AppInfo.ArtDir, out whyGone);
                }
                // Home's whole-world map from the games on this PC (1, 2 or 3; none: its
                // old copy goes), checked or built, then its verified pictures copied for Home.
                HomeMap home = null;
                string homeState, homeVerified = null;
                try { homeState = WorldCache.EnsureHome(WorldCache.DefaultRoot, sources, step, out homeVerified); }
                catch (Exception ex) { homeState = "failed: " + ex.GetType().Name; Log.Info("world: home map failed (" + ex.GetType().Name + ")"); }
                if (homeState == "ok" || homeState == "built")
                {
                    try { home = WorldHome.PublishHomeRetry(WorldCache.DefaultRoot, AppInfo.ArtDir, homeVerified, WorldHome.BusyTries, WorldHome.BusyDelayMs); }
                    catch (Exception ex) { Log.Info("world: home map not served (" + ex.GetType().Name + ")"); }
                }
                else if (homeState == "no games")
                {
                    string whyHomeGone;
                    WorldHome.WithdrawHome(WorldCache.DefaultRoot, AppInfo.ArtDir, out whyHomeGone);
                }
                // A failed build or a refused copy: the last start's pictures go too, so
                // art\world never keeps a home map this start didn't verify.
                if (home == null && homeState != "no games")
                {
                    string whyHomeStale;
                    WorldHome.WithdrawHome(WorldCache.DefaultRoot, AppInfo.ArtDir, out whyHomeStale);
                }
                // The owned games' map clouds for the missing continents (none: they go)
                try { _world.Clouds(WorldClouds.Ensure(WorldCache.DefaultRoot, AppInfo.ArtDir, sources)); }
                catch (Exception ex) { Log.Info("world: clouds not served (" + ex.GetType().Name + ")"); }
                _world.End(state, bgKey, home);
                _times.Mark(StartTimes.Ready, state);
            });
        }

        // Home's world: the background URL only with all three games' art and this
        // start's verified copy; building only while a real build runs (WorldView).
        Dictionary<string, object> WorldInfo()
        {
            return _world.Info(ArtHost, g =>
            {
                FoundGame fg;
                return _art.ContainsKey(g) && _games.TryGetValue(g, out fg) && fg.Usable;
            }, MapBgInfo);
        }

        // A game's own map_bg frame (its native 1920 x 1080 map) on the art host, for
        // Home's zoom; null without its art.
        object MapBgInfo(string g)
        {
            GameArt art;
            ArtFrame f;
            if (!_art.TryGetValue(g, out art) || !art.frames.TryGetValue("map_bg", out f)) return null;
            return new Dictionary<string, object>
            {
                { "img", "https://" + ArtHost + "/" + g + "/" + art.key + "/" + f.page },
                { "x", f.x }, { "y", f.y }, { "w", f.w }, { "h", f.h }, { "pw", f.pw }, { "ph", f.ph },
            };
        }

        Dictionary<string, object> WorldStatus()
        {
            return _world.Status();
        }

        Dictionary<string, object> State()
        {
            var games = new Dictionary<string, object>();
            var fonts = new Dictionary<string, string>(StringComparer.Ordinal);
            foreach (var spec in GameSpec.All)
            {
                var o = new Dictionary<string, object>();
                o["title"] = spec.Title;
                o["coopReady"] = spec.CoopReady;
                o["settingsFile"] = spec.SettingsDisplayPath;
                // Has the game ever run here (its save folder exists)? Co-op hosting waits for that.
                string save = Addons.SaveFolder(spec);
                o["launched"] = save != null && Directory.Exists(save);
                FoundGame g;
                bool found = _games.TryGetValue(spec.Key, out g) && g.Usable;
                o["installed"] = found;
                if (g != null)
                {
                    o["folder"] = g.Folder;
                    o["located"] = g.Located;
                    o["problem"] = g.Problem;
                    ModInstaller.AddRunFlags(o, g);   // running, steamBusy
                    o["coop"] = g.CoopState;
                }
                GameArt art;
                if (found && _art.TryGetValue(spec.Key, out art))
                {
                    var frames = new Dictionary<string, object>();
                    foreach (var kv in art.frames)
                    {
                        if (Art.CloudId(kv.Key)) continue;   // the page gets only the cut clouds
                        var f = kv.Value;
                        frames[kv.Key] = new Dictionary<string, object>
                        {
                            { "img", "https://" + ArtHost + "/" + spec.Key + "/" + art.key + "/" + f.page },
                            { "x", f.x }, { "y", f.y }, { "w", f.w }, { "h", f.h }, { "fw", f.fw }, { "fh", f.fh },
                            { "tl", f.tl }, { "tt", f.tt }, { "pw", f.pw }, { "ph", f.ph },
                        };
                    }
                    o["art"] = new Dictionary<string, object> { { "frames", frames }, { "missing", art.missing.FindAll(id => !Art.CloudId(id)) } };
                    if (art.font == Art.FontFile)
                    {
                        string url = "https://" + FontHost + "/" + spec.Key + "/" + art.key + "/" + FontName;
                        fonts[url] = Path.Combine(AppInfo.ArtDir, spec.Key, art.key, "fonts", FontName);
                        o["font"] = url;
                    }
                }
                string err;
                if (_artError.TryGetValue(spec.Key, out err)) o["artError"] = err;
                games[spec.Key] = o;
            }
            _fonts = fonts;
            var order = new List<string>();
            foreach (var spec in GameSpec.All) order.Add(spec.Key);
            var self = new Dictionary<string, object>
            {
                { "updatedFrom", _confirmed ? _updatedFrom : null }, { "failedTo", _failedTo },
                { "reapplyDue", _confirmed && !_reapplied },
            };
            return new Dictionary<string, object>
            {
                { "launcherVersion", AppInfo.Version }, { "order", order }, { "games", games },
                { "installer", _mod.Info() }, { "checkUpdates", _cfg.checkUpdates }, { "selfUpdate", self },
                { "releasePage", UpdateFeed.FromBuild() != null },
                { "showPing", CoopOptions.ShowPingIn(OptionFolders(_games)[0]) },
                { "classicCoop", CoopOptions.ClassicCoopIn(OptionFolders(_games)[0]) },
                { "lockCursor", CoopOptions.LockCursorIn(OptionFolders(_games)[0]) },
                { "discord", DiscordLink.Valid(_cfg.discordInvite) != null },
                { "world", WorldInfo() },
            };
        }

        // A folder the player picked. Returns the scan result plus which games it matched.
        public Dictionary<string, object> Locate(string folder)
        {
            lock (_sync)
            {
                var matched = new List<string>();
                foreach (var spec in GameSpec.All)
                {
                    var g = Detect.FromFolder(spec, folder, _expectedMainSha);
                    if (g != null && g.Usable)
                    {
                        lock (_cfgLock) _cfg.located[spec.Key] = g.Folder;
                        matched.Add(spec.Key);
                    }
                }
                if (matched.Count == 0)
                    throw new InvalidOperationException("No supported game in that folder. Pick the folder that holds the game's .exe.");
                lock (_cfgLock) _cfg.Save();
                var state = Scan();
                state["matched"] = matched;
                return state;
            }
        }

        // The cached font file for a URL from the last State(), else null. Called on the UI thread.
        public string FontFileFor(string url)
        {
            string file;
            return url != null && _fonts.TryGetValue(url, out file) ? file : null;
        }

        // ---------- changelog ----------

        // The newest verified CHANGELOG.md the launcher has seen, else the one it shipped with.
        Dictionary<string, object> ChangelogInfo()
        {
            var o = new Dictionary<string, object> { { "current", AppInfo.Version } };
            string bundled = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, Updater.ChangelogName);
            foreach (var pick in new[] { new[] { _updater.LatestChangelogPath, "latest" }, new[] { bundled, "bundled" } })
            {
                if (!File.Exists(pick[0])) continue;
                try
                {
                    o["entries"] = Changelog.ParseFile(pick[0]);
                    o["source"] = pick[1];
                    return o;
                }
                catch (Exception ex)
                {
                    Log.Info("changelog (" + pick[1] + ") not shown: " + ex.Message);
                }
            }
            o["entries"] = new List<object>();
            o["error"] = "This launcher has no changelog to show.";
            return o;
        }

        // ---------- self-update ----------

        // Download (signed, checked), stage (manifest checked), start the staged launcher to
        // swap the files, then close. The page passes nothing: no URL, version or path.
        object ApplyUpdate()
        {
            lock (_updSync)
            {
                if (!_updater.HasKey) throw new InvalidOperationException("This launcher can't check that an update is genuine (no release key in this build). Get the new version from the release page.");
                SelfUpdate.CheckWritable(Install);
                string zipSha, exeSha;
                string zip = _updater.Download(out zipSha);
                string ver = Path.GetFileName(Path.GetDirectoryName(zip));
                SelfUpdate.Stage(zip, zipSha, ver, Install, AppInfo.Version, out exeSha);
                // No co-op change may be running when the window closes.
                lock (_sync)
                {
                    SelfUpdate.StartApplier(Install, ver, Process.GetCurrentProcess().Id, exeSha);
                    _closing = true;
                }
            }
            var restart = OnRestart;
            if (restart != null) restart();
            return new Dictionary<string, object> { { "restarting", true } };
        }

        object UpdateSettings(IDictionary<string, object> args)
        {
            object v;
            if (args == null || !args.TryGetValue("checkUpdates", out v) || !(v is bool)) throw new ArgumentException("missing checkUpdates");
            lock (_cfgLock)
            {
                _cfg.checkUpdates = (bool)v;
                _cfg.Save();
            }
            _updater.Enabled = _cfg.checkUpdates;
            Log.Info("update checks " + (_cfg.checkUpdates ? "on" : "off"));
            return new Dictionary<string, object> { { "checkUpdates", _cfg.checkUpdates } };
        }

        // The mod's own options in Kingdom Rush's save folder (CoopOptions.cs). Only
        // showPing, a bool (the game may run: the mod reads it live), or classicCoop, a
        // bool (read once at the game's boot, so refused while Kingdom Rush runs). Both read back.
        object CoopOptionsSet(IDictionary<string, object> args)
        {
            object v;
            // Every found co-op game's save folder gets the option, so standalone Frontiers
            // and Origins read the same Rally Settings; the first folder is read back.
            List<string> folders = OptionFolders(_games);
            string save = folders[0];
            if (args != null && args.TryGetValue("classicCoop", out v))
            {
                if (!(v is bool)) throw new ArgumentException("missing classicCoop");
                foreach (var g in _games.Values)
                    if (g.Usable && g.Spec.CoopReady && Detect.IsRunning(g)) throw new InvalidOperationException("Close the game before changing the rules.");
                SetOptionAll(folders, CoopOptions.ClassicCoop, (bool)v);
                Log.Info("co-op rules " + ((bool)v ? "Classic Co-op" : "One Kingdom Rebalanced"));
            }
            else if (args != null && args.TryGetValue("lockCursor", out v))
            {
                if (!(v is bool)) throw new ArgumentException("missing lockCursor");
                SetOptionAll(folders, CoopOptions.LockCursor, (bool)v);
                Log.Info("co-op cursor lock " + ((bool)v ? "on" : "off"));
            }
            else
            {
                if (args == null || !args.TryGetValue("showPing", out v) || !(v is bool)) throw new ArgumentException("missing showPing");
                SetOptionAll(folders, CoopOptions.ShowPing, (bool)v);
                Log.Info("co-op ping counter " + ((bool)v ? "on" : "off"));
            }
            return new Dictionary<string, object> { { "showPing", CoopOptions.ShowPingIn(save) }, { "classicCoop", CoopOptions.ClassicCoopIn(save) }, { "lockCursor", CoopOptions.LockCursorIn(save) } };
        }

        // The save folders Rally Settings go to: every usable CoopReady game found, in GameSpec
        // order (Kingdom Rush first, so it stays the one read back). No game found: Kingdom Rush's
        // folder, as before 0.0.2. Never empty; an entry is null only when %APPDATA% is unknown.
        internal static List<string> OptionFolders(IDictionary<string, FoundGame> games)
        {
            var list = new List<string>();
            foreach (var spec in GameSpec.All)
            {
                FoundGame g;
                if (!spec.CoopReady || games == null || !games.TryGetValue(spec.Key, out g) || g == null || !g.Usable) continue;
                string f = Addons.SaveFolder(spec);
                if (f != null && !list.Contains(f)) list.Add(f);
            }
            if (list.Count == 0) list.Add(Addons.SaveFolder(GameSpec.ByKey("kr1")));
            return list;
        }

        // Writes one option to each folder whose game has made its save folder (a game never
        // started has none yet). None made yet: the first folder's own refusal. A link or a write
        // failure stops at that folder with CoopOptions.Set's message.
        internal static int SetOptionAll(List<string> folders, string key, bool value)
        {
            int written = 0;
            foreach (var f in folders)
            {
                if (string.IsNullOrEmpty(f) || !Directory.Exists(f)) continue;
                CoopOptions.Set(f, key, value);
                written++;
            }
            if (written == 0) CoopOptions.Set(folders.Count > 0 ? folders[0] : null, key, value);
            return written;
        }

        // ---------- One Kingdom (Fuse.cs) ----------

        volatile string _fuseNonce;   // the last request's n; progress with any other n is a stale run

        // The enable rule again, as of the last scan: Linirea found with co-op in it and not
        // running, plus at least one of Frontiers and Origins. Then the request file; the page
        // starts Linirea with play next. The page sends nothing but the command.
        object FuseRequest()
        {
            FoundGame kr1, g;
            _games.TryGetValue("kr1", out kr1);
            bool krf = _games.TryGetValue("krf", out g) && FuseCounts(kr1, g), kro = _games.TryGetValue("kro", out g) && FuseCounts(kr1, g);
            // The installer's own status, read now (the page's copy is only as fresh as its last call).
            int set;
            _fuseNonce = Fuse.Request(_mod, kr1, krf, kro, out set);
            Log.Info("fuse request g=" + set);
            return new Dictionary<string, object> { { "set", set } };
        }

        // H1 (0.0.2): the mod finds Frontiers/Origins only through Steam or as Kingdom Rush's sibling
        // folder, so a folder picked by hand elsewhere stays out of g=.
        internal static bool FuseCounts(FoundGame kr1, FoundGame g)
        {
            if (g == null || !g.Usable) return false;
            if (!g.Located) return true;
            if (kr1 == null || kr1.Folder == null || g.Folder == null) return false;
            string a = Path.GetDirectoryName(Path.GetFullPath(kr1.Folder).TrimEnd('\\', '/'));
            string b = Path.GetDirectoryName(Path.GetFullPath(g.Folder).TrimEnd('\\', '/'));
            // xgame.lua sibling_exe_path: <lib>\steamapps\common\<game> only.
            string up = a == null ? null : Path.GetDirectoryName(a);
            return a != null && up != null && string.Equals(a, b, StringComparison.OrdinalIgnoreCase)
                && string.Equals(Path.GetFileName(a), "common", StringComparison.OrdinalIgnoreCase)
                && string.Equals(Path.GetFileName(up), "steamapps", StringComparison.OrdinalIgnoreCase);
        }

        // Home's co-op progress: one read at a time and the last reply for 2 s.
        readonly CoopProgress.Gate _progress = new CoopProgress.Gate();

        // The installed games as of the last scan: one read of the dictionary Scan replaces whole
        // and never changes in place, so no _sync.
        HashSet<string> ProgressGames()
        {
            var games = System.Threading.Volatile.Read(ref _games);
            var keys = new HashSet<string>();
            foreach (var kv in games) if (kv.Value.Usable) keys.Add(kv.Key);
            return keys;
        }

        // Numbers only (s, p, r, c), or null while there is no good file for the last request.
        object FuseProgress()
        {
            var p = Fuse.Read(GameFiles.SaveFolder(), _fuseNonce);
            if (p == null) return null;
            return new Dictionary<string, object> { { "s", p.Stage }, { "p", p.Pct }, { "r", p.Result }, { "c", p.Code } };
        }

        // A game's Steam store page from the fixed table; open only, nothing else changes.
        static object StoreOpen(string game)
        {
            string url = Fuse.StoreUrl(game);
            if (url == null) throw new ArgumentException("unknown game");
            Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });
            Log.Info("store page " + Fuse.StoreAppIds[game]);
            return true;
        }

        // Only the fixed page of the repo this launcher was built for, never a URL from the feed.
        static object OpenReleasePage()
        {
            var feed = UpdateFeed.FromBuild();
            if (feed == null) throw new InvalidOperationException("This launcher has no release page set.");
            string url = "https://github.com/" + feed.Owner + "/" + feed.Repo + "/releases";
            Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });
            return true;
        }

        // The Discord invite from launcher.json, only in a form DiscordLink takes. The page sends
        // no URL; it only asks.
        object OpenDiscord()
        {
            string url = DiscordLink.Valid(_cfg.discordInvite);
            if (url == null) throw new InvalidOperationException("This launcher has no Discord link set.");
            Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });
            return true;
        }

        // Once, on the first start after a confirmed update: co-op goes to the new version in
        // every game that had an older one.
        object ReapplyCoop()
        {
            if (!_confirmed || _reapplied) throw new InvalidOperationException("Nothing to update after a launcher update.");
            _reapplied = true;
            Scan();
            var result = SelfUpdate.ReapplyCoop(_games.Values, _mod);
            var state = Scan();
            state["reapply"] = result;
            return state;
        }

        // ---------- co-op mod ----------

        // Runs the action, then rescans so the page gets the game's new state either way.
        object ModAct(FoundGame g, string action)
        {
            Dictionary<string, object> result;
            try
            {
                result = _mod.Act(g, action);
            }
            finally
            {
                Scan();
            }
            var state = State();
            state["mod"] = result;
            return state;
        }

        // ---------- play ----------

        object Play(FoundGame g)
        {
            // Through Steam, so Steam starts the game the way it always does (and the mod's Steam P2P works).
#if FRIENDS
            // The Steam helper (running as KR1) exits before any game starts.
            if (g.Spec.Key == "kr1") _kr1Watch.Started(UnixNow());   // the Steam helper stays stopped while it runs
            else { _otherKey = g.Spec.Key; _otherWatch.Started(UnixNow()); }
            _steam.StopForGame();
#endif
            Process.Start(new ProcessStartInfo("steam://rungameid/" + g.Spec.AppId) { UseShellExecute = true });
            Log.Info("play " + g.Spec.Key);
            return true;
        }

        object OpenLogs()
        {
            FoundGame g;
            if (!_games.TryGetValue("kr1", out g) || !g.Usable) throw new InvalidOperationException("Kingdom Rush was not found on this PC");
            // Full path: a bare "explorer.exe" would be searched for in the launcher's and the current folder first.
            string explorer = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe");
            Process.Start(new ProcessStartInfo(explorer, "\"" + g.Folder + "\"") { UseShellExecute = false });
            return true;
        }

        // ---------- addons: read and open only ----------

        // Add-ons are Coming soon in 1.0: the page's controls
        // are off, and the launcher also refuses the two commands that add a mod or switch one
        // on. Switching one off, the list, Open folder and clearing the script line still work.
        internal const string AddonsSoonText = "Adding other mods and towers comes in a future update.";

        internal static string AddonsSoonRefusal(string cmd, IDictionary<string, object> args)
        {
            if (cmd == "addons_import") return AddonsSoonText;
            if (cmd != "addons_set") return null;
            // Only an explicit off passes; anything else counts as a switch on.
            object v;
            bool off = args != null && args.TryGetValue("on", out v) && v is bool && !(bool)v;
            return off ? null : AddonsSoonText;
        }

        static GameSpec CoopGame(string key)
        {
            var spec = GameSpec.ByKey(key);
            // 0.0.2: Frontiers and Origins are CoopReady too, but Add-ons (Coming soon) stay Kingdom Rush's only.
            if (spec == null || !spec.CoopReady || spec.Key != "kr1") throw new ArgumentException("unknown game");
            return spec;
        }

        object AddonsList(string key)
        {
            var spec = CoopGame(key);
            var r = Addons.Scan(Addons.SaveFolder(spec));
            var list = new List<object>();
            foreach (var a in r.List)
                list.Add(new Dictionary<string, object> { { "id", a.Id }, { "name", a.Name }, { "version", a.Version },
                    { "folder", a.Folder }, { "enabled", a.Enabled }, { "kind", a.Kind }, { "why", a.Why },
                    { "pin", a.Pin }, { "tested", a.Tested }, { "blocked", a.Blocked },
                    { "rawKind", a.RawKind }, { "reconsent", a.Reconsent } });
            var others = new List<object>();
            foreach (var o in r.Others) others.Add(new Dictionary<string, object> { { "folder", o.Folder }, { "why", o.Why } });
            // Counts only in the log: folder names and addon names are the player's own.
            Log.Info("addons: " + r.List.Count + " listed, " + others.Count + " other folders");
            return new Dictionary<string, object> {
                { "exists", r.Exists }, { "capped", r.Capped }, { "note", r.Note }, { "enabledUnreadable", r.EnabledUnreadable },
                { "folder", "%APPDATA%\\" + spec.SaveIdentity + "\\" + Addons.RootName }, { "addons", list }, { "others", others } };
        }

        // The switch: one click turns one addon on or off in enabled.json. Refused
        // while the game runs: it reads the list only when it starts.
        object AddonsSet(string key, string id, IDictionary<string, object> args)
        {
            object v;
            if (!args.TryGetValue("on", out v) || !(v is bool)) throw new ArgumentException("missing on");
            var spec = CoopGame(key);
            FoundGame g;
            lock (_sync)
                if (!_games.TryGetValue(key, out g) || !g.Usable) throw new InvalidOperationException(spec.Title + " was not found on this PC");
            if (Detect.IsRunning(g)) throw new InvalidOperationException("Close " + spec.Title + " first: it reads the addons list only when it starts.");
            // The pin the consent screen showed. SetEnabled recomputes it from the files
            // and refuses a Rules addon whose pin isn't this one.
            object pin;
            args.TryGetValue("pin", out pin);
            Addons.SetEnabled(Addons.SaveFolder(spec), id, (bool)v, null, null, pin as string);
            Log.Info("addons: one switched " + ((bool)v ? "on" : "off"));
            return AddonsList(key);
        }

        // "Add a mod". Reached only from MainForm after the native dialog: the
        // page can't name a path, and Handle has no route here. mode: file | folder | scripts.
        public object AddonsImport(string key, string mode, string[] paths)
        {
            string soon = AddonsSoonRefusal("addons_import", null);
            if (soon != null) throw new InvalidOperationException(soon);
            lock (_addonSync)
            {
                var spec = CoopGame(key);
                FoundGame g;
                lock (_sync)
                    if (!_games.TryGetValue(key, out g) || !g.Usable) throw new InvalidOperationException(spec.Title + " was not found on this PC");
                if (Detect.IsRunning(g)) throw new InvalidOperationException("Close " + spec.Title + " first.");
                string save = Addons.SaveFolder(spec);
                var sw = System.Diagnostics.Stopwatch.StartNew();
                AddonImport.Report r;
                if (mode == "scripts") r = AddonImport.FromScripts(paths, save, g.Folder);
                else
                {
                    var b = AddonImport.LoadBase(g.Exe);
                    r = mode == "folder" ? AddonImport.FromFolder(paths[0], save, g.Folder, b) : AddonImport.FromArchive(paths[0], save, b);
                }
                // Counts only: names and paths stay on the page.
                Log.Info("addons: imported one " + r.Kind + " addon, " + r.Copied.Count + " files, " + sw.ElapsedMilliseconds + " ms");
                return new Dictionary<string, object> {
                    { "id", r.Id }, { "name", r.Name }, { "kind", r.Kind }, { "pin", r.Pin }, { "tested", r.Tested },
                    { "copied", r.Copied }, { "notImported", r.NotImported }, { "programFiles", r.ProgramFiles },
                    { "otherTypes", r.OtherTypes }, { "unchanged", r.Unchanged }, { "customScriptLine", r.CustomScriptLine },
                    { "list", AddonsList(key) } };
            }
        }

        // Takes the one exact custom_script line out of settings.lua, after a backup.
        object AddonsClearScript(string key)
        {
            var spec = CoopGame(key);
            FoundGame g;
            lock (_sync)
                if (!_games.TryGetValue(key, out g) || !g.Usable) throw new InvalidOperationException(spec.Title + " was not found on this PC");
            if (Detect.IsRunning(g)) throw new InvalidOperationException("Close " + spec.Title + " first.");
            string backup = AddonImport.ClearCustomScript(Addons.SaveFolder(spec));
            Log.Info("addons: custom_script line removed from settings.lua, backup kept");
            return new Dictionary<string, object> { { "backup", backup } };
        }

        // Opens rally-addons in Explorer, or the save folder while there is none yet. Creates
        // nothing, and never opens a link.
        object AddonsOpen(string key)
        {
            var spec = CoopGame(key);
            string save = Addons.SaveFolder(spec);
            if (save == null) throw new InvalidOperationException("The game's save folder is unknown on this PC");
            var target = new DirectoryInfo(Path.Combine(save, Addons.RootName));
            bool root = target.Exists;
            if (!root) target = new DirectoryInfo(save);
            if (!target.Exists) throw new InvalidOperationException("Start " + spec.Title + " once first: it makes its save folder then");
            if ((target.Attributes & FileAttributes.ReparsePoint) != 0) throw new InvalidOperationException("That folder is a link, which the launcher doesn't open");
            string explorer = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe");
            Process.Start(new ProcessStartInfo(explorer, "\"" + target.FullName + "\"") { UseShellExecute = false });
            return new Dictionary<string, object> { { "opened", root ? "addons" : "save" } };
        }

        // ---------- settings ----------

        object SettingsLoad(FoundGame g)
        {
            string path = g.Spec.SettingsPath;
            var o = new Dictionary<string, object> { { "file", g.Spec.SettingsDisplayPath } };
            o["exists"] = File.Exists(path);
            SettingsFile f = null;
            if (File.Exists(path))
            {
                try { f = GameSettings.ReadFile(path); }
                catch (Exception ex) { o["error"] = ex.Message; }
            }
            o["values"] = GameSettings.ReadValues(f);
            o["running"] = Detect.IsRunning(g);
            return o;
        }

        object SettingsSave(FoundGame g, IDictionary<string, object> values)
        {
            if (values.Count == 0) return new Dictionary<string, object> { { "changed", new List<string>() } };
            if (Detect.IsRunning(g)) throw new InvalidOperationException("Close " + g.Spec.Title + " first: it would overwrite these settings when it quits.");
            string path = g.Spec.SettingsPath;
            if (!File.Exists(path))
            {
                // With the game's settings window gone, the launcher makes the file.
                var made = GameSettings.NewFile(values);
                try { GameSettings.CreateNew(path, made.ToBytes()); }
                catch (IOException)
                {
                    if (File.Exists(path)) throw new InvalidOperationException(g.Spec.Title + " made its settings file just now. Try again.");
                    throw;
                }
                var keys = new List<string>(values.Keys);
                keys.Sort(StringComparer.Ordinal);
                Log.Info(g.Spec.Key + ": settings file made: " + string.Join(", ", keys));
                return new Dictionary<string, object> { { "changed", keys } };
            }
            var f = GameSettings.ReadFile(path);
            var changed = GameSettings.Apply(f, values);
            if (changed.Count > 0)
            {
                GameSettings.WriteAtomically(path, f.ToBytes());
                Log.Info(g.Spec.Key + ": settings saved: " + string.Join(", ", changed));
            }
            return new Dictionary<string, object> { { "changed", changed } };
        }

        static object DisplayModes()
        {
            return new Dictionary<string, object> { { "modes", Display.Modes() }, { "current", Display.Current() } };
        }
    }
}
