// TASK-671 (f): the Home states of the option 71 SPEC (section 6), pictured from the launcher's
// own classes (Launcher, MainForm and a launcher build's ui\ page) with no window on the desktop.
// Test exe only: build.ps1 compiles this file, MainForm.cs and Launcher.cs with RIG_SHOTS into
// LauncherTests.exe, never into a player exe, and scans every player exe for the seams' names.
//   LauncherTests.exe --rig-shots <repo>\studio\test-reports\_lshots <repo>\release\launcher\app\build\<launcher build>
// (only with TEMP and TMP inside <repo>\studio\test-reports\_tmp: the browser keeps temp files there).
// Each run makes a new folder run-<UTC time> under the root: CoopModLauncher (the launcher's data
// folder: art, world, webview, all built here from the installed games), new-save (empty, state
// 7) and shots. This file deletes nothing and never writes over a file. Out of reach for the
// run (the RIG_SHOTS seams): the launcher's real data folder, the games' save folders' update
// hints, and every page command but the reads Home makes at load.
// The form is never shown: no Show, no Load. Its handle exists from MainForm's constructor, the
// page starts through RigStart, and each picture is the WebView's own CapturePreviewAsync
// (DrawToBitmap cannot draw a WebView2: its pixels live in the browser process). The run stops
// with 6 when the page gives no picture, or a one-colour one, while hidden, and with 7 when the
// form is ever visible or this process holds the foreground. Plain lines, no path.
// The seams stay set until this process ends (S671F-1): once the window part returns, the run
// ends the process at once, so a world build or a scan still running never sees the real folder.
// The pictures hold art built from the games: they stay in the git-ignored _lshots, never
// copied to a TASK report folder or any tracked folder (S671F-5).
//   LauncherTests.exe --rig-shots-tests   the rows below (in the test temp folder; no window)
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;
using Microsoft.Web.WebView2.Core;

namespace CoopLauncher
{
    internal static partial class Tests
    {
        const string RigShotsFlag = "--rig-shots", RigShotsTestsFlag = "--rig-shots-tests";
        const string RigShotsFolder = "_lshots";
        const int RigShotsHidden = 6, RigShotsShown = 7, RigShotsMissed = 8, RigShotsOffTarget = 9;
        const int RigSettleMs = 3500;      // as MainForm's --shot: the page's entry animations end
        const int RigCaptureMs = 20000;    // a hidden page that never draws gives no picture
        const int RigWaitMs = 30000, RigWorldMs = 240000;

        // SPEC 71 section 6, in its order. State 5 (an update downloading) needs a release feed,
        // which a launcher build without -ReleaseRepo does not have; state 8 is the reduced-motion
        // half (the launcher's game titles are fixed, so "long names" exists only in the harness).
        // TASK-710 (t710 spec 4.3): 9 is Settings, Rally (the rules row and the ReBBBorn credit) and About (Credits).
        // w21c (TASK-701 item 2): 2_zoom_<game>_<pct>, frames of the flight onto each game (held at
        // 0 and 50 % of it, then its end). TASK-683 item 2: 3_building is Home with board 41 at the
        // build limit, 3_swapped the world swapped in after the held build ends. TASK-701 item 3: 4_no_krf
        // (2 of 3 games) and 4_no_krf_kro (1 of 3) beside 4_two_games (Origins left out).
        static readonly string[] RigShotStates = { "1_home", "2_single",
            "2_zoom_kr1_000", "2_zoom_kr1_050", "2_zoom_kr1_100", "2_zoom_krf_000", "2_zoom_krf_050", "2_zoom_krf_100", "2_zoom_kro_000", "2_zoom_kro_050", "2_zoom_kro_100",
            "3_building", "3_swapped", "4_two_games", "4_no_krf", "4_no_krf_kro", "5_updating", "6_rally_off", "7_new_save", "8_reduced", "9_rally_rules", "9_about" };
        static readonly int[] RigZoomAt = { 0, 50, 100 };   // % of the flight; 100 is its own end (finish)
        static readonly string[] RigShotSizes = { "1280x720", "min" };
        // TASK-697: full bleed on the owner's 1440p screen (full screen, and maximized above the
        // taskbar) for the world (1, 2: its dim mask) and board 41's panels (4, and the two w21c states).
        static readonly string[] RigBleedSizes = { "2560x1440", "2560x1392" };
        static readonly string[] RigBleedStates = { "1_home", "2_single", "4_two_games", "4_no_krf", "4_no_krf_kro" };
        static readonly Color RigBareBlack = Color.FromArgb(5, 6, 8);   // the page's own #050608
        // the zoom frames: the stage's own size only (a resize mid-flight would move its end)
        static readonly string[] RigZoomSizes = { "1280x720" };

        static string[] RigSizesOf(string state)
        {
            if (state.StartsWith("2_zoom_", StringComparison.Ordinal)) return RigZoomSizes;
            return Array.IndexOf(RigBleedStates, state) >= 0 ? RigShotSizes.Concat(RigBleedSizes).ToArray() : RigShotSizes;
        }

        static string RigZoomState(string game, int pct) { return "2_zoom_" + game + "_" + pct.ToString("000", CultureInfo.InvariantCulture); }

        static List<string> RigShotNames()
        {
            var n = new List<string>();
            foreach (var s in RigShotStates)
                foreach (var z in RigSizesOf(s)) n.Add("s" + s + "_" + z + ".png");
            return n;
        }

        // The page's reads at load; anything else (play, installs, settings, dialogs, the window's
        // own commands, the uninstall) is refused before it reaches the launcher. No update_check
        // (S671F-2): a test exe built with a release feed would ask GitHub; the page shows nothing then.
        static readonly string[] RigShotsReads = { "scan", "progress", "world_status", "changelog" };
        static bool RigShotsAllowed(string cmd) { return cmd != null && Array.IndexOf(RigShotsReads, cmd) >= 0; }

        // The browser keeps drawing a window that is not on screen (Chromium's own switches; this
        // process only, never the launcher's).
        const string RigBrowserArgs = "--disable-features=CalculateNativeWinOcclusion --disable-backgrounding-occluded-windows --disable-renderer-backgrounding";

        internal sealed class RigShotsJob
        {
            public string Repo, Root, Run, App, Data, Saves, Shots;
        }

        internal sealed class RigShotsState
        {
            public volatile Func<Dictionary<string, FoundGame>, Dictionary<string, FoundGame>> Drop;   // this state's games
            public volatile string Why;   // the fence's own reason, set before Linked
            public volatile bool Linked;
        }

        // null when app is <this repo>\release\launcher\app\build\<one folder> holding ui\index.html
        // and the two WebView2 DLLs, with no link or junction on its path, at those files or under
        // ui\. Read only: the page and the DLLs come from there. Else a fixed reason (no path).
        static string RigShotsAppFence(string arg, string thisRepo)
        {
            if (string.IsNullOrEmpty(arg)) return "no launcher build";
            if (!Regex.IsMatch(arg, @"^[A-Za-z]:\\") || arg.IndexOf('/') >= 0) return "the launcher build is not a full local path";
            string trimmed = arg.TrimEnd('\\');
            if (trimmed.Split('\\').Any(p => p == "." || p == ".." || p.Length == 0)) return "the launcher build has an empty, . or .. part";
            string full;
            try { full = Path.GetFullPath(trimmed).TrimEnd('\\'); }
            catch (Exception) { return "the launcher build is not a valid path"; }
            if (!string.Equals(full, trimmed, StringComparison.OrdinalIgnoreCase)) return "the launcher build is not a plain full path";
            if (!Directory.Exists(full)) return "no such launcher build";
            for (string p = full; p != null; p = Path.GetDirectoryName(p))
                if ((File.GetAttributes(p) & FileAttributes.ReparsePoint) != 0) return "a link or junction on the launcher build's path";
            string real = FinalPath(full);
            if (thisRepo == null || real == null ||
                !string.Equals(Path.GetDirectoryName(real.TrimEnd('\\')), thisRepo.TrimEnd('\\') + "\\release\\launcher\\app\\build", StringComparison.OrdinalIgnoreCase))
                return "the launcher build is not a folder in this repo's release\\launcher\\app\\build";
            foreach (var f in new[] { "ui\\index.html", "Microsoft.Web.WebView2.Core.dll", "WebView2Loader.dll" })
            {
                string p = Path.Combine(full, f);
                if (!File.Exists(p)) return "the launcher build has no " + f;
                if ((File.GetAttributes(p) & FileAttributes.ReparsePoint) != 0) return "a link in the launcher build";
            }
            if ((File.GetAttributes(Path.Combine(full, "ui")) & FileAttributes.ReparsePoint) != 0 || RigTreeLinks(Path.Combine(full, "ui")) != null)
                return "a link or junction in the launcher build's ui";
            return null;
        }

        // The launcher's last word on the games found (AppInfo.RigShotsGames), called inside its
        // ScanGames right before the art read (Art.Load clears art\<game>): the whole fence is
        // checked again first (S671F-4: the parents up to the drive and where they resolve; round 3:
        // then only the run's delete sites, never the live webview profile), and on any refusal no
        // game is passed on (so no art read, no world build), the reason is kept and the run stops.
        static Func<Dictionary<string, FoundGame>, Dictionary<string, FoundGame>> RigGamesHook(string root, string runDir, string thisRepo, RigShotsState st)
        {
            return found =>
            {
                string why;
                try
                {
                    why = !Directory.Exists(runDir) || (File.GetAttributes(runDir) & FileAttributes.ReparsePoint) != 0 ? "the run's folder is gone or a link" :
                        RigFenceIn(root, thisRepo, RigShotsFolder, false) ?? RigHookSites(runDir);
                }
                catch (Exception ex) { why = "the fence could not read the run's folders (" + ex.GetType().Name + ")"; }
                if (why != null)
                {
                    if (st.Why == null) st.Why = why;
                    st.Linked = true;
                    return new Dictionary<string, FoundGame>();
                }
                var drop = st.Drop;
                return drop == null ? found : drop(found);
            };
        }

        // The run's delete sites (Art.Load clears art\<game>; the world builder clears and moves
        // under world) and the data folder that holds them: no link at them or under them.
        static string RigHookSites(string runDir)
        {
            string data = Path.Combine(runDir, AppInfo.DataFolderName);
            foreach (var site in new[] { data, Path.Combine(data, "art"), Path.Combine(data, "world") })
            {
                FileAttributes at;
                try { at = File.GetAttributes(site); }
                catch (FileNotFoundException) { continue; }
                catch (DirectoryNotFoundException) { continue; }
                if ((at & FileAttributes.ReparsePoint) != 0) return "a link or junction at a delete site";
            }
            return RigTreeLinks(Path.Combine(data, "art")) ?? RigTreeLinks(Path.Combine(data, "world"));
        }

        static int RigStopLinked(RigShotsState st)
        {
            Console.WriteLine("rig shots: refused: the fence failed during the run (" + (st.Why ?? "no reason kept") + ")");
            return RigRefused;
        }

        // The real run's end: the process stops here with every seam still set (S671F-1), so no
        // thread left running (the world worker, a page scan) ever reaches the real data folder.
        static void RigShotsEnd(int rc)
        {
            Console.Out.Flush();
            Environment.Exit(rc);
        }

        // window(job): the shot run proper (RigShotsWindow), or a row's stand-in. end(rc) runs once
        // the seams are set and the window part is over, however it ended (RigShotsEnd, or a row's
        // stand-in). The seams are never cleared here.
        static int RigShotsMain(string[] args, string thisRepo, string tempRefusal, Func<RigShotsJob, int> window, Action<int> end)
        {
            var sink = Log.Sink;
            bool toFile = Log.ToFile;
            Log.Sink = null;
            Log.ToFile = false;
            try
            {
                string why = args.Length == 3 ? null : "usage: --rig-shots <repo>\\studio\\test-reports\\_lshots <repo>\\release\\launcher\\app\\build\\<launcher build>";
                if (why == null && tempRefusal != null) why = "TEMP and TMP must be inside this repo's studio\\test-reports\\_tmp (the browser's temp files)";
                if (why == null) why = RigShotsAppFence(args[2], thisRepo);
                if (why == null) why = RigFenceIn(args[1], thisRepo, RigShotsFolder);
                if (why == null)
                {
                    Directory.CreateDirectory(args[1]);
                    why = RigFenceIn(args[1], thisRepo, RigShotsFolder);
                }
                if (why != null) { Console.WriteLine("rig shots: refused: " + why); return RigRefused; }
                string root = Path.GetFullPath(args[1].TrimEnd('\\'));
                string run = "run-" + DateTime.UtcNow.ToString("yyyyMMdd-HHmmss", CultureInfo.InvariantCulture);
                string runDir = Path.Combine(root, run);
                if (Directory.Exists(runDir) || File.Exists(runDir)) { Console.WriteLine("rig shots: refused: " + run + " exists"); return RigRefused; }
                var job = new RigShotsJob
                {
                    Repo = thisRepo, Root = root, Run = runDir, App = Path.GetFullPath(args[2].TrimEnd('\\')),
                    Data = Path.Combine(runDir, AppInfo.DataFolderName), Saves = Path.Combine(runDir, "new-save"), Shots = Path.Combine(runDir, "shots"),
                };
                foreach (var d in new[] { job.Data, job.Saves, job.Shots }) Directory.CreateDirectory(d);
                // again right before the launcher starts: every delete it can make is under job.Data
                why = RigFenceIn(args[1], thisRepo, RigShotsFolder);
                if (why != null) { Console.WriteLine("rig shots: refused: " + why); return RigRefused; }
                Console.WriteLine("rig shots: " + run);
                AppInfo.RigShotsDataDir = job.Data;
                AppInfo.RigShotsAppDir = job.App;
                int rc;
                try { rc = window(job); }
                catch (Exception ex)
                {
                    Console.WriteLine("rig shots: failed: " + ex.GetType().Name);
                    rc = RigFailed;
                }
                end(rc);
                return rc;
            }
            catch (Exception ex)
            {
                Console.WriteLine("rig shots: failed: " + ex.GetType().Name);
                return RigFailed;
            }
            finally
            {
                Log.Sink = sink;
                Log.ToFile = toFile;
            }
        }

        // The WebView2 Core DLL comes from the launcher build (this exe's folder has none); the
        // window's types are touched only past this point (NoInlining), on one STA thread.
        [MethodImpl(MethodImplOptions.NoInlining)]
        static int RigShotsWindow(RigShotsJob job)
        {
            string core = Path.Combine(job.App, "Microsoft.Web.WebView2.Core.dll");
            ResolveEventHandler resolve = (o, e) =>
                new System.Reflection.AssemblyName(e.Name).Name == "Microsoft.Web.WebView2.Core" ? System.Reflection.Assembly.LoadFrom(core) : null;
            AppDomain.CurrentDomain.AssemblyResolve += resolve;
            Environment.SetEnvironmentVariable("WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS", RigBrowserArgs);
            int rc = RigFailed;
            var t = new Thread(() => { rc = RigShotsThread(job); });
            t.SetApartmentState(ApartmentState.STA);
            t.Start();
            t.Join();
            AppDomain.CurrentDomain.AssemblyResolve -= resolve;
            return rc;
        }

        [MethodImpl(MethodImplOptions.NoInlining)]
        static int RigShotsThread(RigShotsJob job)
        {
            SynchronizationContext.SetSynchronizationContext(new WindowsFormsSynchronizationContext());
            var st = new RigShotsState();
            AppInfo.RigShotsGames = RigGamesHook(job.Root, job.Run, job.Repo, st);
            AppInfo.RigShotsWorldStep = RigWorldHold(_rigWorldHeld, _rigBuild);   // before the Launcher: its early scan starts the build
            var refused = new SortedDictionary<string, int>(StringComparer.Ordinal);
            var launcher = new Launcher(BuildInfo.ExpectedMainLuaSha256, ModInstaller.FromBuild(job.App), true);
            int rc = RigFailed;
            using (var form = new MainForm(false, launcher, null, null, new Size(1280, 720)))
            {
                form.RigAllow = c =>
                {
                    if (c == "scan") _rigBuild.Started();   // A-7's clock: the page's first scan starts the world work
                    if (RigShotsAllowed(c)) return true;
                    int n;
                    refused.TryGetValue(c, out n);
                    refused[c] = n + 1;
                    return false;
                };
                var ui = SynchronizationContext.Current;
                ui.Post(_ =>
                {
                    RigShotsRun(form, launcher, job, st).ContinueWith(t =>
                    {
                        if (t.IsFaulted) Console.WriteLine("rig shots: failed: " + t.Exception.GetBaseException().GetType().Name);
                        else rc = t.Result;
                        Application.ExitThread();
                    }, TaskScheduler.FromCurrentSynchronizationContext());
                }, null);
                Application.Run();   // a message loop with no form: nothing is shown
                if (refused.Count > 0)
                    Console.WriteLine("rig shots: page requests refused: " + string.Join(", ", refused.Select(kv => kv.Key + " x" + kv.Value)));
            }
            return rc;
        }

        [DllImport("user32.dll", EntryPoint = "IsWindowVisible")] static extern bool RigIsWindowVisible(IntPtr h);
        [DllImport("user32.dll", EntryPoint = "GetForegroundWindow")] static extern IntPtr RigForeground();
        [DllImport("user32.dll", EntryPoint = "GetWindowThreadProcessId")] static extern uint RigWindowPid(IntPtr h, out uint pid);

        // null while the form is hidden and another process has the foreground; else why not.
        static string RigShown(Form f)
        {
            if (f.Visible || RigIsWindowVisible(f.Handle)) return "the form became visible";
            uint pid;
            IntPtr fg = RigForeground();
            if (fg != IntPtr.Zero && RigWindowPid(fg, out pid) != 0 && pid == (uint)Process.GetCurrentProcess().Id) return "this process holds the foreground";
            return null;
        }

        static async Task<string> RigEval(CoreWebView2 wv, string js)
        {
            var t = wv.ExecuteScriptAsync(js);
            if (await Task.WhenAny(t, Task.Delay(5000)) != t) return null;
            return await t;
        }

        static async Task<bool> RigWaitFor(CoreWebView2 wv, string js, int ms)
        {
            var sw = Stopwatch.StartNew();
            while (sw.ElapsedMilliseconds < ms)
            {
                if (await RigEval(wv, js) == "true") return true;
                await Task.Delay(250);
            }
            return false;
        }

        // Page probes (ui/app.js): Home drawn, the world picture loaded, the status line's words.
        const string JsHome = "!!document.querySelector('.home')";
        const string JsWorld = "(function(){var i=document.querySelector('#bgroot .w-ov');return !!i&&i.complete&&i.naturalWidth>0;})()";
        // TASK-701 (owner 2026-12-22): a picked game's view is up: its flight ended on the merged map, world_full drawn, no per-game picture.
        const string JsZoomed = "(function(){var s=document.getElementById('stage'),i=document.querySelector('#bgroot .w-img'),f=document.querySelector('#bgroot .w-full');return !!s&&!!i&&!!f&&s.classList.contains('wz')&&i.getAnimations().length===0&&f.complete&&f.naturalWidth>0&&!document.querySelector('#bgroot .w-native');})()";
        static string JsFoot(string words)
        {
            return "(function(){var f=document.querySelector('.hm-foot');return !!f&&f.textContent.indexOf('" + words + "')>=0;})()";
        }
        const string JsTitle = "(function(){var h=document.querySelector('.home .hm-title');return h?h.textContent:'';})()";
        static string JsText(string words) { return "(document.body.textContent.indexOf('" + words + "')>=0)"; }
        static string JsAll(params string[] js) { return "(" + string.Join(")&&(", js) + ")"; }
        // TASK-710: a page act through the page's own click handler (a hidden control in #stage, as fake.js acts).
        static string JsAct(string act, string arg)
        {
            return "(function(){var b=document.createElement('button');b.dataset.act='" + act + "';b.dataset.arg='" + arg + "';b.style.display='none';document.getElementById('stage').appendChild(b);b.click();b.remove();return true;})()";
        }
        // TASK-683 item 2: Home's background is board 41's panels, no world map square yet.
        const string JsBoard41 = "(!document.querySelector('#bgroot .w-img')&&!!document.querySelector('#bgroot .bgset .bgp'))";
        // TASK-701 item 2: the world map at its overview, no flight running (Back's flight out ended).
        const string JsOverview = "(function(){var s=document.getElementById('stage'),i=document.querySelector('#bgroot .w-img');return !!s&&!!i&&!s.classList.contains('wz')&&i.getAnimations().filter(function(a){return a.constructor===Animation;}).length===0;})()";
        // The flight (the page's own img.animate, not a CSS transition) held at pct % of its length.
        static string JsZoomHold(int pct)
        {
            return "(function(){var i=document.querySelector('#bgroot .w-img');var a=window.__rigFlight||(i?i.getAnimations().filter(function(x){return x.constructor===Animation;})[0]:null);" +
                "if(!a)return false;a.pause();a.currentTime=a.effect.getTiming().duration*" + pct.ToString(CultureInfo.InvariantCulture) + "/100;window.__rigFlight=a;window.__rigZoom=" + pct.ToString(CultureInfo.InvariantCulture) + ";return true;})()";
        }
        static string JsZoomHeld(int pct) { return "(function(){var a=window.__rigFlight;return !!a&&a.playState==='paused'&&window.__rigZoom===" + pct.ToString(CultureInfo.InvariantCulture) + ";})()"; }
        const string JsZoomEnd = "(function(){var a=window.__rigFlight;window.__rigFlight=null;window.__rigZoom=-1;if(a)a.finish();return !!a;})()";
        static string JsPicked(string game) { return "!!document.querySelector('.dk-tile.on[data-arg=\"" + game + "\"]')"; }
        // the world map square's matrix as drawn ("s, 0, 0, s, tx, ty"), '' without one
        const string JsMatrix = "(function(){var i=document.querySelector('#bgroot .w-img');var m=i?/matrix\\(([^)]+)\\)/.exec(getComputedStyle(i).transform||''):null;return m?m[1]:'';})()";
        // Settings, Rally: the two rules radios, one checked, and the ReBBBorn credit on screen.
        const string JsRules = "(function(){var r=document.querySelectorAll('.rs-pick [role=\"radio\"]');return r.length===2&&document.querySelectorAll('.rs-pick [aria-checked=\"true\"]').length===1&&document.body.textContent.indexOf('ReBBBorn / ReBBBalanced')>=0;})()";

        // The page loads again (a fresh scan through the launcher), then the probe.
        static async Task<bool> RigReload(CoreWebView2 wv, string ready)
        {
            await RigEval(wv, "window.__rigOld=1;true");
            wv.Reload();
            return await RigWaitFor(wv, JsAll("!window.__rigOld", JsHome, ready), RigWaitMs);
        }

        static bool RigBlank(Bitmap b)
        {
            Color first = b.GetPixel(0, 0);
            for (int y = 0; y < 16; y++)
                for (int x = 0; x < 16; x++)
                    if (b.GetPixel(x * (b.Width - 1) / 15, y * (b.Height - 1) / 15).ToArgb() != first.ToArgb()) return false;
            return true;
        }

        // "WxH" as a client size; null for "min" (the form's smallest).
        static Size? RigSizeOf(string size)
        {
            var m = Regex.Match(size, @"^(\d{3,4})x(\d{3,4})\z");
            if (!m.Success) return null;
            return new Size(int.Parse(m.Groups[1].Value, CultureInfo.InvariantCulture), int.Parse(m.Groups[2].Value, CultureInfo.InvariantCulture));
        }

        // The edge pixels (all four sides) that are the page's bare #050608: a black bar (TASK-697).
        static int RigEdgeBlack(Bitmap b)
        {
            int n = 0, w = b.Width, h = b.Height, bare = RigBareBlack.ToArgb();
            for (int x = 0; x < w; x++)
            {
                if (b.GetPixel(x, 0).ToArgb() == bare) n++;
                if (h > 1 && b.GetPixel(x, h - 1).ToArgb() == bare) n++;
            }
            for (int y = 1; y < h - 1; y++)
            {
                if (b.GetPixel(0, y).ToArgb() == bare) n++;
                if (w > 1 && b.GetPixel(w - 1, y).ToArgb() == bare) n++;
            }
            return n;
        }

        // One state at each of its sizes. ready: the page probe for this state. Returns 0, or the
        // stop code. bleed[0] counts full-bleed shots taken whose picture is the size asked for, bleed[1] those with no bare edge.
        static async Task<int> RigShootState(MainForm form, CoreWebView2 wv, RigShotsJob job, string state, string ready, int[] saved, int[] bleed, bool home = true)
        {
            foreach (var size in RigSizesOf(state))
            {
                string name = "s" + state + "_" + size + ".png";
                Size? want = RigSizeOf(size);
                if (want == null) form.Size = form.MinimumSize;
                else form.ClientSize = want.Value;
                if (want != null && form.ClientSize != want.Value)
                {
                    Console.WriteLine("rig shots: " + name + " not taken: the window was held to " + form.ClientSize.Width + "x" + form.ClientSize.Height + " (screen size or display scaling)");
                    continue;
                }
                bool ok = await RigWaitFor(wv, home ? JsAll(JsHome, ready) : ready, RigWaitMs);
                await Task.Delay(RigSettleMs);
                string shown = RigShown(form);
                if (shown != null) { Console.WriteLine("rig shots: stopped: " + shown); return RigShotsShown; }
                if (!ok) { Console.WriteLine("rig shots: " + name + " not taken: the page never showed this state"); continue; }
                if (form.RigController.Bounds.Size != form.ClientSize) { Console.WriteLine("rig shots: " + name + " not taken: the page did not follow the window size"); continue; }
                var ms = new MemoryStream();
                Task cap = wv.CapturePreviewAsync(CoreWebView2CapturePreviewImageFormat.Png, ms);
                if (await Task.WhenAny(cap, Task.Delay(RigCaptureMs)) != cap)
                {
                    Console.WriteLine("rig shots: stopped: the page gave no picture in " + RigCaptureMs / 1000 + " s while hidden (" + name + ")");
                    return RigShotsHidden;
                }
                await cap;
                byte[] png = ms.ToArray();
                string dims;
                int edge;
                using (var bmp = new Bitmap(new MemoryStream(png)))
                {
                    if (RigBlank(bmp))
                    {
                        Console.WriteLine("rig shots: stopped: the picture is one colour, the page does not draw while hidden (" + name + ")");
                        return RigShotsHidden;
                    }
                    dims = bmp.Width + "x" + bmp.Height;
                    edge = RigEdgeBlack(bmp);
                }
                using (var f = new FileStream(Path.Combine(job.Shots, name), FileMode.CreateNew, FileAccess.Write))
                    f.Write(png, 0, png.Length);
                saved[0]++;
                if (Array.IndexOf(RigBleedSizes, size) >= 0 && dims == size) { bleed[0]++; if (edge == 0) bleed[1]++; }
                Console.WriteLine("rig shots: " + name + " saved, " + dims + " px, window client " + form.ClientSize.Width + "x" + form.ClientSize.Height + ", bare black edge px " + edge);
            }
            return 0;
        }

        // TASK-683: the build takes about 2 s, less than one settle, so "3_building" would miss it. The
        // world worker waits here after its last building step until the shot of 3 is taken (or 60 s).
        static readonly ManualResetEventSlim _rigWorldHeld = new ManualResetEventSlim(false);
        const int RigHoldMs = 60000;
        // w21c (TASK-683 item 2): the slow build. Launcher.WorldBuildWaitMs (private there; a row
        // pins this copy to it): the page's first scan waits that long for a real build, then Home
        // shows board 41. The run lets the held build go only RigPastLimitMs past it, once.
        const int RigBuildWaitMs = 10000, RigPastLimitMs = 2000;

        // The slow build's times in ms on one clock, from the page's first scan (it starts the
        // world work: WorldView.Begin follows the art read, so every time is a little long, never short).
        internal sealed class RigBuildClock
        {
            readonly Stopwatch _sw = new Stopwatch();
            long _held = -1, _released = -1;
            public void Started() { lock (_sw) { if (!_sw.IsRunning) _sw.Start(); } }
            public long Now { get { lock (_sw) { return _sw.IsRunning ? _sw.ElapsedMilliseconds : -1; } } }
            public long Held { get { return Interlocked.Read(ref _held); } }
            public long Released { get { return Interlocked.Read(ref _released); } }
            public void MarkHeld() { Interlocked.Exchange(ref _held, Now); }
            public void MarkReleased() { Interlocked.Exchange(ref _released, Now); }
        }
        static readonly RigBuildClock _rigBuild = new RigBuildClock();

        static Action<int> RigWorldHold(ManualResetEventSlim held, RigBuildClock clock)
        {
            return s =>
            {
                if (s != WorldCache.Steps - 1) return;
                clock.MarkHeld();
                held.Wait(RigHoldMs);
                clock.MarkReleased();
            };
        }

        static string RigSecs(long ms) { return ms < 0 ? "never" : (ms / 1000.0).ToString("0.0", CultureInfo.InvariantCulture) + " s"; }

        // Home's time against the limit: before it is a launcher fault (the scan did not wait).
        static string RigSlowHomeLine(bool seen, long homeMs)
        {
            string verdict = !seen || homeMs < 0 ? "NOT SEEN" : homeMs >= RigBuildWaitMs ? "at the limit" : "EARLY";
            return "rig shots: slow build: Home with board 41 at " + (seen ? RigSecs(homeMs) : "never") + " after the first scan (limit " + RigBuildWaitMs / 1000 + " s): " + verdict;
        }

        static string RigSlowSwapLine(RigBuildClock clock, bool seen, long swapMs)
        {
            return "rig shots: slow build: held at " + RigSecs(clock.Held) + ", released at " + RigSecs(clock.Released) +
                ", world swapped in at " + (seen ? RigSecs(swapMs) : "never") +
                (seen && clock.Released >= 0 ? " (" + RigSecs(swapMs - clock.Released) + " after the release)" : "");
        }

        // w21c (TASK-701 item 2): the picked game's 1920 x 1080 rectangle on the 1280 x 720 stage from
        // the square's matrix (JsMatrix: stage = t + s * c, c = world - (X0, Y0), the page's canvas
        // units). At a zoom's end it fills the stage: (0, 0, 1280, 720) within RigRectTol px each.
        const double RigRectTol = 0.5;
        static string RigTargetRect(string game, string matrix, out bool ok)
        {
            ok = false;
            string head = "rig shots: zoom " + game + " target rect ";
            var p = (matrix ?? "").Trim('"').Split(',');
            var v = new double[6];
            if (Array.IndexOf(WorldRecipe.Games, game) < 0 || p.Length != 6) return head + "not read: no matrix";
            for (int i = 0; i < 6; i++)
                if (!double.TryParse(p[i].Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out v[i])) return head + "not read: no matrix";
            if (v[1] != 0 || v[2] != 0 || v[0] != v[3] || !(v[0] > 0)) return head + "not read: not a plain scale";
            double s = v[0], cx = WorldRecipe.LX(game) - WorldRecipe.X0, cy = WorldRecipe.LY(game) - WorldRecipe.Y0;
            double x = v[4] + s * cx, y = v[5] + s * cy, w = s * WorldRecipe.MapW, h = s * WorldRecipe.MapH;
            ok = Math.Abs(x) <= RigRectTol && Math.Abs(y) <= RigRectTol && Math.Abs(w - 1280) <= RigRectTol && Math.Abs(h - 720) <= RigRectTol;
            return head + string.Format(CultureInfo.InvariantCulture, "{0:0.0},{1:0.0} {2:0.0}x{3:0.0} on the 1280x720 stage (the game's {4}x{5} at c {6},{7}, scale {8:0.0000}): {9}",
                x, y, w, h, WorldRecipe.MapW, WorldRecipe.MapH, cx, cy, s, ok ? "ok" : "OFF TARGET");
        }

        // Launcher.cs text: one RigShotsWorldStep read, inside a RIG_SHOTS block in StartWorld, and Ensure takes `step`.
        static bool RigWorldSeamOk(string lText)
        {
            int sw0 = lText.IndexOf("void StartWorld()", StringComparison.Ordinal);
            int seam = sw0 < 0 ? -1 : lText.IndexOf("AppInfo.RigShotsWorldStep;", sw0, StringComparison.Ordinal);
            int ifAt = seam < 0 ? -1 : lText.LastIndexOf("#if RIG_SHOTS\n", seam, StringComparison.Ordinal);
            int endAt = seam < 0 ? -1 : lText.IndexOf("#endif\n", seam, StringComparison.Ordinal);
            int ensure = sw0 < 0 ? -1 : lText.IndexOf("WorldCache.Ensure(WorldCache.DefaultRoot, sources, step, out verified)", sw0, StringComparison.Ordinal);
            int call = seam < 0 ? -1 : lText.IndexOf("rigStep(s)", seam, StringComparison.Ordinal);
            return sw0 > 0 && seam > sw0 && ifAt > sw0 && endAt > seam && call > seam && call < endAt && ensure > endAt &&
                lText.IndexOf("#endif\n", ifAt, StringComparison.Ordinal) == endAt &&
                Regex.Matches(lText, Regex.Escape("AppInfo.RigShotsWorldStep")).Count == 1;
        }

        // The run's order: 3 first (this run's data folder is new, so the launcher builds the world
        // now; w21c: held past the limit, then the swap), then 1, 2 and the zoom frames on the built
        // world, 7, the three 4s and 6 through the launcher's inputs, 8, then 9.
        static async Task<int> RigShotsRun(MainForm form, Launcher launcher, RigShotsJob job, RigShotsState st)
        {
            var saved = new int[1];
            var bleed = new int[2];
            int onTarget = 0;   // w21c: games whose zoom ends on their 1920 x 1080 rectangle
            string shown = RigShown(form);
            if (shown != null) { Console.WriteLine("rig shots: stopped: " + shown); return RigShotsShown; }
            await form.RigStart();
            if (form.RigStartError != null) { Console.WriteLine("rig shots: failed: the page did not start (" + form.RigStartError + ")"); return RigFailed; }
            var wv = form.RigController.CoreWebView2;
            int rc;
            Func<int> done = () =>
            {
                Console.WriteLine("rig shots: s5_updating_1280x720.png and s5_updating_min.png not taken: an update in progress needs a release feed, and this launcher build has none");
                Console.WriteLine("rig shots: full bleed: " + bleed[1] + " of " + bleed[0] + " shots at " + string.Join(" and ", RigBleedSizes) + " have no bare black edge");
                Console.WriteLine("rig shots: " + saved[0] + " of " + RigShotNames().Count + " saved (they stay in _lshots: game art, never copied to a tracked folder)");
                if (saved[0] != RigShotNames().Count - 2) return RigShotsMissed;
                return onTarget == WorldRecipe.Games.Length ? 0 : RigShotsOffTarget;
            };

            // 3: the world builds (the status line says so). w21c (TASK-683 item 2): the slow build:
            // the build is held at its last step, so the first scan waits the whole limit and Home
            // comes up with board 41; its time is logged against the limit.
            string building = JsAll(JsFoot("Building the world map"), JsBoard41);
            bool home41 = await RigWaitFor(wv, JsAll(JsHome, building), RigWaitMs);
            Console.WriteLine(RigSlowHomeLine(home41, _rigBuild.Now));
            rc = await RigShootState(form, wv, job, "3_building", building, saved, bleed);
            // held past the limit once, then let go (whatever the shot's result)
            while (rc == 0 && _rigBuild.Now >= 0 && _rigBuild.Now < RigBuildWaitMs + RigPastLimitMs) await Task.Delay(100);
            _rigWorldHeld.Set();
            if (rc != 0) return rc;
            // the build's end: the launcher's own world state
            string world = null;
            var sw = Stopwatch.StartNew();
            while (sw.ElapsedMilliseconds < RigWorldMs)
            {
                var s = launcher.Handle("world_status", null) as Dictionary<string, object>;
                world = s == null ? null : s["state"] as string;
                if (world != "idle" && world != "building" && world != "checking") break;
                await Task.Delay(100);
            }
            bool built = world == "built" || world == "ok";
            if (!built || st.Linked)
            {
                if (st.Linked) return RigStopLinked(st);
                Console.WriteLine("rig shots: the world map was not built (" + (world ?? "no answer") + "): the next pictures show board 41's background");
            }
            else Console.WriteLine("rig shots: world map " + world);
            string bg = built ? JsWorld : "true";
            // 3_swapped: the launcher's push puts the world into the same Home (no reload)
            bool swapped = built && await RigWaitFor(wv, JsAll(JsHome, JsWorld), RigWaitMs);
            Console.WriteLine(RigSlowSwapLine(_rigBuild, swapped, _rigBuild.Now));
            if (swapped && (rc = await RigShootState(form, wv, job, "3_swapped", JsWorld, saved, bleed)) != 0) return rc;
            if (!swapped) Console.WriteLine("rig shots: s3_swapped_1280x720.png and s3_swapped_min.png not taken: the world map never swapped in");

            // 1: three games, the world, the player's own progress
            if ((rc = await RigShootState(form, wv, job, "1_home", bg, saved, bleed)) != 0) return rc;
            // TASK-605: Home's headline names the mode "One Kingdom"
            string title = await RigEval(wv, JsTitle);
            Console.WriteLine("rig shots: home title " + (title == "\"One Kingdom\"" ? "One Kingdom" : "NOT One Kingdom (" + (title == null ? "no answer" : title.Length > 40 ? "other text" : title) + ")"));
            // 2: one campaign picked, through the page's own click handler
            await RigEval(wv, "(function(){var b=document.querySelector('.dk-tile[data-arg=\"krf\"]');if(b)b.click();return !!b;})()");
            if ((rc = await RigShootState(form, wv, job, "2_single", JsAll(bg, "!!document.querySelector('.dk-tile.on[data-arg=\"krf\"]')", built ? JsZoomed : "true"), saved, bleed)) != 0) return rc;
            // 2_zoom (w21c, TASK-701 item 2): each game's flight from the overview, held at 0 and 50 %,
            // then its end, at the stage's own size; at the end the game's rectangle is checked.
            if (!built) Console.WriteLine("rig shots: the 2_zoom frames not taken: no world map to fly over");
            else
            {
                form.ClientSize = new Size(1280, 720);
                foreach (var g in WorldRecipe.Games)
                {
                    await RigEval(wv, JsAct("wback", ""));
                    bool over = await RigWaitFor(wv, JsOverview, RigWaitMs);
                    await RigEval(wv, JsAct("pick", g));
                    bool held = over && await RigWaitFor(wv, JsZoomHold(0), 5000);
                    if (!held) { Console.WriteLine("rig shots: the 2_zoom_" + g + " frames not taken: " + (over ? "no flight to hold" : "the overview never came back")); continue; }
                    foreach (var pct in RigZoomAt)
                    {
                        string ready;
                        if (pct < 100) { await RigEval(wv, JsZoomHold(pct)); ready = JsAll(JsPicked(g), JsZoomHeld(pct)); }
                        else { await RigEval(wv, JsZoomEnd); ready = JsAll(JsPicked(g), JsZoomed); }
                        if ((rc = await RigShootState(form, wv, job, RigZoomState(g, pct), ready, saved, bleed)) != 0) return rc;
                    }
                    bool ok;
                    Console.WriteLine(RigTargetRect(g, await RigEval(wv, JsMatrix), out ok));
                    if (ok) onTarget++;
                }
            }
            Console.WriteLine("rig shots: zoom target rect: " + onTarget + " of " + WorldRecipe.Games.Length + " games fill the 1280x720 stage");
            // 7: a new save: Home's progress reads an empty save folder (its reply is cached 2 s)
            AppInfo.RigShotsSaveFolder = job.Saves;
            await Task.Delay(2500);
            await RigReload(wv, bg);
            rc = await RigShootState(form, wv, job, "7_new_save", bg, saved, bleed);
            AppInfo.RigShotsSaveFolder = null;
            if (rc != 0) return rc;
            await Task.Delay(2500);
            // 4: two games found (Origins left out of the launcher's detection)
            st.Drop = found => { var d = new Dictionary<string, FoundGame>(found); d.Remove("kro"); return d; };
            await RigReload(wv, JsFoot("2 of 3 games found"));
            if ((rc = await RigShootState(form, wv, job, "4_two_games", JsFoot("2 of 3 games found"), saved, bleed)) != 0) return rc;
            // w21c (TASK-701 item 3): Frontiers left out, then Frontiers and Origins
            st.Drop = found => { var d = new Dictionary<string, FoundGame>(found); d.Remove("krf"); return d; };
            await RigReload(wv, JsFoot("2 of 3 games found"));
            if ((rc = await RigShootState(form, wv, job, "4_no_krf", JsFoot("2 of 3 games found"), saved, bleed)) != 0) return rc;
            st.Drop = found => { var d = new Dictionary<string, FoundGame>(found); d.Remove("krf"); d.Remove("kro"); return d; };
            await RigReload(wv, JsFoot("1 of 3 games found"));
            if ((rc = await RigShootState(form, wv, job, "4_no_krf_kro", JsFoot("1 of 3 games found"), saved, bleed)) != 0) return rc;
            // 6: One Kingdom unavailable: detection says co-op is not in Kingdom Rush
            st.Drop = found =>
            {
                FoundGame g;
                if (found.TryGetValue("kr1", out g)) g.CoopState = "none";
                return found;
            };
            await RigReload(wv, JsAll(bg, JsText("Install co-op")));
            if ((rc = await RigShootState(form, wv, job, "6_rally_off", JsAll(bg, JsText("Install co-op")), saved, bleed)) != 0) return rc;
            st.Drop = null;
            if (st.Linked) return RigStopLinked(st);
            // 8: reduced motion, as a player's Windows setting gives it to the page
            string media = null;
            try { await wv.CallDevToolsProtocolMethodAsync("Emulation.setEmulatedMedia", "{\"features\":[{\"name\":\"prefers-reduced-motion\",\"value\":\"reduce\"}]}"); }
            catch (Exception ex) { media = ex.GetType().Name; }
            if (media != null)
            {
                Console.WriteLine("rig shots: s8_reduced_1280x720.png and s8_reduced_min.png not taken: reduced motion could not be set (" + media + ")");
                return done();
            }
            await RigReload(wv, JsAll(bg, "matchMedia('(prefers-reduced-motion: reduce)').matches"));
            if ((rc = await RigShootState(form, wv, job, "8_reduced", JsAll(bg, "matchMedia('(prefers-reduced-motion: reduce)').matches"), saved, bleed)) != 0) return rc;
            if (st.Linked) return RigStopLinked(st);
            // 9 (TASK-710): Home's rules line opens Settings, Rally (the page's own act); then About.
            // Settings' own reads (settings_load, mod_status) get no answer here, so no game file is read.
            await RigEval(wv, JsAct("rules", ""));
            if ((rc = await RigShootState(form, wv, job, "9_rally_rules", JsRules, saved, bleed, false)) != 0) return rc;
            await RigEval(wv, JsAct("nav", "about"));
            if ((rc = await RigShootState(form, wv, job, "9_about", JsAll(JsText("Credits"), "!!document.querySelector('.rs-credit')"), saved, bleed, false)) != 0) return rc;
            if (st.Linked) return RigStopLinked(st);
            return done();
        }

        // ---------- rows (no window, no WebView: the fence, the names, the seams, the sources) ----------

        static int RigShotsTestsMain()
        {
            string tmpRoot = Path.Combine(Path.GetTempPath(), "rig-shots-tests-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(tmpRoot);
            try { RigShotsTests(tmpRoot); }
            catch (Exception ex) { _fail++; Console.WriteLine("FAIL: unexpected " + ex); }
            finally { try { Directory.Delete(tmpRoot, true); } catch (Exception) { } }
            Console.WriteLine((_fail == 0 ? "PASS" : "FAILED") + ": " + _pass + " checks passed, " + _fail + " failed");
            return _fail == 0 ? 0 : 1;
        }

        // A launcher build's shape in a fake repo: ui\index.html and the two DLL names (bytes only).
        static string RigFakeApp(string repo, string name)
        {
            string app = Path.Combine(repo, "release", "launcher", "app", "build", name);
            Directory.CreateDirectory(Path.Combine(app, "ui"));
            File.WriteAllText(Path.Combine(app, "ui", "index.html"), "<!doctype html>");
            File.WriteAllBytes(Path.Combine(app, "Microsoft.Web.WebView2.Core.dll"), new byte[] { 0x4d, 0x5a });
            File.WriteAllBytes(Path.Combine(app, "WebView2Loader.dll"), new byte[] { 0x4d, 0x5a });
            return app;
        }

        static int RigShotsCall(string[] args, string thisRepo, string tempRefusal, Func<RigShotsJob, int> window, out string output)
        {
            var was = Console.Out;
            var sw = new StringWriter();
            Console.SetOut(sw);
            int rc;
            try { rc = RigShotsMain(args, thisRepo, tempRefusal, window, e => _rigShotEnds.Add(e)); }
            finally { Console.SetOut(was); }
            output = sw.ToString();
            Console.Write("  " + output);
            return rc;
        }

        // The rows' stand-in for RigShotsEnd records each end; the rows clear the seams themselves
        // (the real run never does: its process ends with them set).
        static readonly List<int> _rigShotEnds = new List<int>();
        static void RigShotsClearForRows()
        {
            AppInfo.RigShotsDataDir = null;
            AppInfo.RigShotsAppDir = null;
            AppInfo.RigShotsSaveFolder = null;
            AppInfo.RigShotsGames = null;
            AppInfo.RigShotsWorldStep = null;
        }

        // A src file with each RIG_SHOTS block cut (its #else part kept): the player exe's source.
        // null when the markers do not pair up.
        static string RigShotsCut(string text)
        {
            var keep = new List<string>();
            int mode = 0;   // 0 outside, 1 the RIG_SHOTS part, 2 its #else part
            foreach (var line in text.Replace("\r\n", "\n").Split('\n'))
            {
                string t = line.Trim();
                if (t == "#if RIG_SHOTS") { if (mode != 0) return null; mode = 1; continue; }
                if (mode != 0 && t.StartsWith("#if", StringComparison.Ordinal)) return null;
                if (mode == 1 && t == "#else") { mode = 2; continue; }
                if (mode != 0 && t == "#endif") { mode = 0; continue; }
                if (mode != 1) keep.Add(line);
            }
            return mode == 0 ? string.Join("\n", keep) : null;
        }

        static void RigShotsTests(string tmp)
        {
            const string Ignore = "build/\nstudio/test-reports/\n";
            Func<string, string> reportsOf = name => Path.GetDirectoryName(FakeRigRepo(tmp, name, Ignore));
            string reports = reportsOf("repo");
            string repo = Path.GetDirectoryName(Path.GetDirectoryName(reports));
            string root = Path.Combine(reports, RigShotsFolder);
            Func<string, string> fence = r => RigFenceIn(r, r == null ? null : RigRepoOf(r), RigShotsFolder);
            string app = RigFakeApp(repo, "owner-test");
            string mine = RigRepoOf(root);

            // the fence: only <this repo>\studio\test-reports\_lshots
            Check(fence(root) == null && fence(root + "\\") == null, "rig shots fence: <repo>\\studio\\test-reports\\_lshots is accepted");
            Check(fence(Path.Combine(reports, RigFolder)) != null && RigFenceOwn(root) != null && fence(Path.Combine(reports, "other")) != null,
                "rig shots fence: each mode takes only its own folder (_wcache and other names refused here, _lshots refused for the world build)");
            Check(fence(Path.Combine(repo, RigShotsFolder)) != null && fence(Path.Combine(repo, "studio", RigShotsFolder)) != null,
                "rig shots fence: _lshots outside studio\\test-reports is refused");
            string elsewhere = Path.Combine(reportsOf("elsewhere"), RigShotsFolder);
            Check(RigFenceIn(elsewhere, mine, RigShotsFolder) != null && RigFenceIn(root, null, RigShotsFolder) != null && RigFenceIn(root, ThisRepo(), RigShotsFolder) != null,
                "rig shots fence: a root outside this test exe's repo is refused");
            Check(fence(Path.Combine(reports, "x") + "\\..\\" + RigShotsFolder) != null && fence(root.Replace('\\', '/')) != null && fence("studio\\test-reports\\" + RigShotsFolder) != null,
                "rig shots fence: .., forward slashes and a relative root are refused");
            string jls = Path.Combine(reportsOf("jls"), RigShotsFolder), away = Path.Combine(tmp, "away-ls");
            Directory.CreateDirectory(away);
            bool j1 = Junction(jls, away);
            Check(j1 && fence(jls) != null, "rig shots fence: a junction at _lshots itself is refused");
            if (j1) Directory.Delete(jls, false);

            // a delete site under the root: art\kr1 of an earlier run (Art.Load clears art\<game>)
            // is a junction to a folder outside; the run is refused before the launcher starts and
            // the folder outside keeps its markers
            string dReports = reportsOf("jdel"), dRepo = Path.GetDirectoryName(Path.GetDirectoryName(dReports));
            string dRoot = Path.Combine(dReports, RigShotsFolder);
            string dApp = RigFakeApp(dRepo, "owner-test");
            string at = Path.Combine(dRoot, "run-old", AppInfo.DataFolderName, "art", "kr1");
            Directory.CreateDirectory(Path.GetDirectoryName(at));
            string victim = RigVictim(tmp, "shots-art-kr1", "fp");
            bool j2 = Junction(at, victim);
            int calls = 0;
            string o;
            int rc = RigShotsCall(new[] { RigShotsFlag, dRoot, dApp }, RigRepoOf(dRoot), null, j => { calls++; return 0; }, out o);
            Check(j2 && rc == RigRefused && calls == 0 && RigVictimWhole(victim, "fp") && o.StartsWith("rig shots: refused: "),
                "rig shots: a junction at a delete site under the root refuses the run before the launcher starts; the folder outside keeps its markers");
            if (j2) Directory.Delete(at, false);

            // the same inside a run: the launcher's scan asks the hook right before its art read
            string hRun = Path.Combine(dRoot, "run-hook");
            string hAt = Path.Combine(hRun, AppInfo.DataFolderName, "art", "kro");
            Directory.CreateDirectory(Path.GetDirectoryName(hAt));
            var hst = new RigShotsState();
            var hook = RigGamesHook(dRoot, hRun, RigRepoOf(dRoot), hst);
            var found = new Dictionary<string, FoundGame> { { "kr1", RigFakeGame(tmp, "kr1") } };
            bool plain = hook(found) == found && !hst.Linked;
            hst.Drop = f => new Dictionary<string, FoundGame>();
            bool dropped = hook(found).Count == 0 && !hst.Linked;
            hst.Drop = null;
            string victim2 = RigVictim(tmp, "shots-art-kro", "fp");
            bool j3 = Junction(hAt, victim2);
            var after = hook(found);
            Check(plain && dropped && j3 && after.Count == 0 && hst.Linked && hst.Why == "a link or junction under the root" && RigVictimWhole(victim2, "fp"),
                "rig shots: in a run, a junction under the run's folder makes the launcher's scan see no game (no art read, no delete) and stops the run with the fence's reason");
            if (j3) Directory.Delete(hAt, false);

            // round 3: in a run the hook walks only the delete sites, never the live webview profile
            string sData = Path.Combine(dRoot, "run-sites", AppInfo.DataFolderName), sWeb = Path.Combine(sData, "webview");
            foreach (var f in new[] { "art\\kr1\\a.png", "world\\current\\w.png", "webview\\Default\\Cookies" })
            {
                Directory.CreateDirectory(Path.GetDirectoryName(Path.Combine(sData, f)));
                File.WriteAllText(Path.Combine(sData, f), "x");
            }
            var sSeen = new List<string>();
            var sst = new RigShotsState();
            var sHook = RigGamesHook(dRoot, Path.GetDirectoryName(sData), RigRepoOf(dRoot), sst);
            Dictionary<string, FoundGame> sGot;
            RigTreeProbe = p => { lock (sSeen) sSeen.Add(p); };
            try { sGot = sHook(found); } finally { RigTreeProbe = null; }
            Check(sGot == found && !sst.Linked && sst.Why == null && sSeen.Contains(Path.Combine(sData, "art", "kr1", "a.png")) &&
                sSeen.Contains(Path.Combine(sData, "world", "current", "w.png")) && !sSeen.Any(p => p.StartsWith(sWeb, StringComparison.OrdinalIgnoreCase)),
                "rig shots (round 3): in a run the hook walks the delete sites art and world, never the live webview profile");
            string sWorld = Path.Combine(sData, "world"), sVictim = RigVictim(tmp, "shots-world", "fp");
            Directory.Delete(sWorld, true);
            bool j6 = Junction(sWorld, sVictim);
            var sAfter = sHook(found);
            Check(j6 && sAfter.Count == 0 && sst.Linked && sst.Why == "a link or junction at a delete site" && RigVictimWhole(sVictim, "fp"),
                "rig shots (round 3): a junction at the run's world folder itself makes the scan see no game, with that reason");
            if (j6) Directory.Delete(sWorld, false);

            // round 3: a file or folder gone between the listing and its read (the browser's own
            // files come and go) is no link and no error; the cap gives its own reason
            string vRoot = Path.Combine(tmp, "shots-vanish"), vGone = Path.Combine(vRoot, "gone.txt"), vSub = Path.Combine(vRoot, "sub");
            Directory.CreateDirectory(vSub);
            File.WriteAllText(vGone, "x");
            File.WriteAllText(Path.Combine(vSub, "in.txt"), "x");
            var vSeen = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
            string vWhy = "threw";
            RigTreeProbe = p =>
            {
                int c;
                vSeen.TryGetValue(p, out c);
                vSeen[p] = ++c;
                if (p == vGone) File.Delete(p);
                else if (p == vSub && c == 2) Directory.Delete(p, true);
            };
            try { vWhy = RigTreeLinks(vRoot); }
            catch (Exception) { }
            finally { RigTreeProbe = null; }
            Check(vWhy == null && vSeen.ContainsKey(vGone) && vSeen.ContainsKey(vSub) && vSeen[vSub] == 2 && !File.Exists(vGone) && !Directory.Exists(vSub),
                "rig shots (round 3): a file or folder gone between the listing and its read counts as gone, not as a link, and throws nothing");
            string cRoot = Path.Combine(tmp, "shots-cap");
            Directory.CreateDirectory(Path.Combine(cRoot, "a"));
            File.WriteAllText(Path.Combine(cRoot, "a", "1.txt"), "x");
            File.WriteAllText(Path.Combine(cRoot, "2.txt"), "x");
            Check(RigTreeLinks(cRoot, 3) == null && RigTreeLinks(cRoot, 2) == "too many entries under the root",
                "rig shots (round 3): past the entry cap the walk stops with its own reason, not as a link");

            // S671F-4: a junction placed at a parent (studio\test-reports) after the run began: the
            // hook's next call sees it and passes no game on
            string pReports = reportsOf("jpar"), pRoot = Path.Combine(pReports, RigShotsFolder), pRun = Path.Combine(pRoot, "run-par");
            Directory.CreateDirectory(pRun);
            var pst = new RigShotsState();
            var pHook = RigGamesHook(pRoot, pRun, RigRepoOf(pRoot), pst);
            bool pPlain = pHook(found) == found && !pst.Linked;
            string pReal = pReports + "-moved";
            Directory.Move(pReports, pReal);
            bool j5 = Junction(pReports, pReal);
            var pAfter = pHook(found);
            Check(pPlain && j5 && Directory.Exists(pRun) && pAfter.Count == 0 && pst.Linked && pst.Why == "a link or junction on the path",
                "rig shots: in a run, a junction at a parent of the root (studio\\test-reports) makes the launcher's scan see no game and stops the run");
            if (j5) Directory.Delete(pReports, false);

            // the launcher build: only a folder of this repo's release\launcher\app\build, whole, no links
            Check(RigShotsAppFence(app, mine) == null, "rig shots app: <repo>\\release\\launcher\\app\\build\\<build> with ui\\ and the WebView2 DLLs is accepted");
            string other = Path.Combine(repo, "release", "launcher", "app", "other");
            Directory.CreateDirectory(Path.Combine(other, "ui"));
            Check(RigShotsAppFence(other, mine) != null && RigShotsAppFence(Path.Combine(repo, "release", "launcher", "app", "build"), mine) != null &&
                RigShotsAppFence(app, RigRepoOf(elsewhere)) != null && RigShotsAppFence(app + "\\..\\owner-test", mine) != null,
                "rig shots app: a folder outside build, build itself, another repo's build and a .. path are refused");
            string noLoader = RigFakeApp(repo, "no-loader");
            File.Delete(Path.Combine(noLoader, "WebView2Loader.dll"));
            Check(RigShotsAppFence(noLoader, mine) != null, "rig shots app: a build without WebView2Loader.dll is refused");
            string jApp = RigFakeApp(repo, "j-ui");
            Directory.Delete(Path.Combine(jApp, "ui"), true);
            string awayUi = Path.Combine(tmp, "away-ui");
            Directory.CreateDirectory(awayUi);
            File.WriteAllText(Path.Combine(awayUi, "index.html"), "x");
            bool j4 = Junction(Path.Combine(jApp, "ui"), awayUi);
            Check(j4 && RigShotsAppFence(jApp, mine) != null, "rig shots app: a junction at the build's ui is refused");
            if (j4) Directory.Delete(Path.Combine(jApp, "ui"), false);

            // TEMP outside the repo's test temp: refused, nothing made
            string tReports = reportsOf("temp"), tRoot = Path.Combine(tReports, RigShotsFolder);
            string tApp = RigFakeApp(Path.GetDirectoryName(Path.GetDirectoryName(tReports)), "owner-test");
            calls = 0;
            _rigShotEnds.Clear();
            rc = RigShotsCall(new[] { RigShotsFlag, tRoot, tApp }, RigRepoOf(tReports + "\\x"), "TEMP is elsewhere", j => { calls++; return 0; }, out o);
            Check(rc == RigRefused && calls == 0 && !Directory.Exists(tRoot) && _rigShotEnds.Count == 0 && AppInfo.RigShotsDataDir == null,
                "rig shots: TEMP outside the repo's test temp refuses the run and makes nothing (no seam set, no end)");

            // an accepted run: a new run folder with the data folder, the empty save folder and shots\,
            // the seams set for the window part, one line with no path
            string seen = null, seenApp = null;
            RigShotsJob got = null;
            calls = 0;
            _rigShotEnds.Clear();
            rc = RigShotsCall(new[] { RigShotsFlag, root, app }, mine, null, j => { calls++; got = j; seen = AppInfo.DataDir; seenApp = AppInfo.UiDir; return 0; }, out o);
            Check(rc == 0 && calls == 1 && got != null && seen == got.Data && seenApp == Path.Combine(app, "ui") &&
                Path.GetDirectoryName(got.Run) == root && Path.GetDirectoryName(got.Data) == got.Run &&
                Directory.Exists(got.Data) && Directory.Exists(got.Saves) && Directory.Exists(got.Shots) &&
                Directory.GetFileSystemEntries(got.Saves).Length == 0 && Directory.GetFileSystemEntries(got.Data).Length == 0,
                "rig shots: a run gets a new run-<time> folder under the root (data folder, empty save folder, shots), and the launcher's data folder and page are those");
            string oRun = o;
            Check(got != null && _rigShotEnds.SequenceEqual(new[] { 0 }) && AppInfo.RigShotsDataDir == got.Data && AppInfo.DataDir == got.Data &&
                AppInfo.RigShotsAppDir == got.App && WorldCache.DefaultRoot == Path.Combine(got.Data, "world"),
                "rig shots (S671F-1): after the window part the run ends with every seam still set (data folder, art, world, page)");
            RigShotsClearForRows();

            // S671F-1: the window part stops early (exit 6) while work it queued still runs; that work
            // sees the run's data folder, never the real one, and the end gets the stop code
            string eRoot = Path.Combine(reportsOf("early"), RigShotsFolder), eApp = RigFakeApp(Path.GetDirectoryName(Path.GetDirectoryName(Path.GetDirectoryName(eRoot))), "owner-test");
            var gate = new ManualResetEventSlim(false);
            string late = null, lateArt = null, lateWorld = null;
            Task queued = null;
            RigShotsJob eJob = null;
            _rigShotEnds.Clear();
            rc = RigShotsCall(new[] { RigShotsFlag, eRoot, eApp }, RigRepoOf(eRoot), null, j =>
            {
                eJob = j;
                queued = Task.Run(() => { gate.Wait(10000); late = AppInfo.DataDir; lateArt = AppInfo.ArtDir; lateWorld = WorldCache.DefaultRoot; });
                return RigShotsHidden;
            }, out o);
            gate.Set();
            bool joined = queued != null && queued.Wait(10000);
            Check(rc == RigShotsHidden && _rigShotEnds.SequenceEqual(new[] { RigShotsHidden }) && joined && eJob != null && late == eJob.Data &&
                lateArt == Path.Combine(eJob.Data, "art") && lateWorld == Path.Combine(eJob.Data, "world"),
                "rig shots (S671F-1): work still running after an early stop writes only under the run's data folder (art, world)");
            RigShotsClearForRows();
            string fRoot = Path.Combine(reportsOf("throws"), RigShotsFolder), fApp = RigFakeApp(Path.GetDirectoryName(Path.GetDirectoryName(Path.GetDirectoryName(fRoot))), "owner-test");
            RigShotsJob fJob = null;
            _rigShotEnds.Clear();
            rc = RigShotsCall(new[] { RigShotsFlag, fRoot, fApp }, RigRepoOf(fRoot), null, j => { fJob = j; throw new InvalidOperationException("x"); }, out o);
            Check(rc == RigFailed && _rigShotEnds.SequenceEqual(new[] { RigFailed }) && fJob != null && AppInfo.RigShotsDataDir == fJob.Data && o.Contains("rig shots: failed: InvalidOperationException"),
                "rig shots (S671F-1): a window part that throws still ends the run with the seams set");
            RigShotsClearForRows();
            Check(Regex.IsMatch(oRun, @"^rig shots: run-\d{8}-\d{6}\r?\n\z") && oRun.IndexOf(tmp, StringComparison.OrdinalIgnoreCase) < 0 &&
                oRun.IndexOf(Environment.UserName, StringComparison.OrdinalIgnoreCase) < 0, "rig shots: the run's lines hold no path or user name");
            var was = Console.Out;
            var swr = new StringWriter();
            Console.SetOut(swr);
            int before = _suiteStarts, m1;
            try { m1 = Main(new[] { RigShotsFlag, root }); }
            finally { Console.SetOut(was); }
            Check(m1 == RigRefused && _suiteStarts == before && !swr.ToString().Contains("checks passed") && swr.ToString().IndexOf(tmp, StringComparison.OrdinalIgnoreCase) < 0,
                "rig shots: the switch returns before the suite and refuses a wrong argument count, no path in its line");

            // the seams: the data folder, the page's folder, the save folder, no update hints
            string sd = Path.Combine(tmp, "seam-data"), sa = Path.Combine(tmp, "seam-app"), ss = Path.Combine(tmp, "seam-save");
            int hints = UpdateHint.SaveFolders().Count;
            AppInfo.RigShotsDataDir = sd;
            AppInfo.RigShotsAppDir = sa;
            AppInfo.RigShotsSaveFolder = ss;
            bool seams;
            try
            {
                seams = AppInfo.DataDir == sd && AppInfo.ArtDir == Path.Combine(sd, "art") && AppInfo.WebViewDir == Path.Combine(sd, "webview") &&
                    AppInfo.ConfigPath == Path.Combine(sd, "launcher.json") && WorldCache.DefaultRoot == Path.Combine(sd, "world") &&
                    AppInfo.UiDir == Path.Combine(sa, "ui") && GameFiles.SaveFolder() == ss && UpdateHint.SaveFolders().Count == 0;
            }
            finally
            {
                AppInfo.RigShotsDataDir = null;
                AppInfo.RigShotsAppDir = null;
                AppInfo.RigShotsSaveFolder = null;
            }
            Check(seams && hints == GameSpec.All.Count() && UpdateHint.SaveFolders().Count == hints && AppInfo.DataDir != sd && GameFiles.SaveFolder() != ss,
                "rig shots: in a run the data folder, page, save folder and hint folders are the run's (no hint read or deleted); without it, the launcher's own");

            // the page's commands: only Home's reads at load
            Check(new[] { "scan", "progress", "world_status", "changelog" }.All(RigShotsAllowed) &&
                !new[] { "update_check", "play", "mod_install", "mod_update", "mod_remove", "mod_status", "coop_reapply", "coop_options_set", "update_apply", "update_settings",
                    "settings_load", "settings_save", "fuse_request", "fuse_progress", "addons_set", "addons_open", "addons_clear_script", "addons_list",
                    "open_logs", "open_discord", "store_open", "update_page", "display", "locate", "addons_import", "launcher_uninstall", "win", "", null }.Any(RigShotsAllowed),
                "rig shots: only scan, progress, world_status and changelog reach the launcher (no update_check: no network, S671F-2)");

            // the 45 names: the 13 plain states at 1280x720 and the smallest window, 1, 2 and the three
            // 4s full bleed too, and the 9 zoom frames at 1280x720 only (w21c)
            var names = RigShotNames();
            var bleedNames = names.Where(n => n.EndsWith("_2560x1440.png", StringComparison.Ordinal) || n.EndsWith("_2560x1392.png", StringComparison.Ordinal)).ToList();
            var zoomNames = names.Where(n => n.StartsWith("s2_zoom_", StringComparison.Ordinal)).ToList();
            var wantZoom = new List<string>();
            foreach (var g in new[] { "kr1", "krf", "kro" }) foreach (var p in new[] { "000", "050", "100" }) wantZoom.Add("s2_zoom_" + g + "_" + p + "_1280x720.png");
            Check(names.Count == 45 && names.Distinct().Count() == 45 && names[0] == "s1_home_1280x720.png" && names[40] == "s8_reduced_min.png" &&
                names.Skip(41).SequenceEqual(new[] { "s9_rally_rules_1280x720.png", "s9_rally_rules_min.png", "s9_about_1280x720.png", "s9_about_min.png" }) &&
                names.All(n => Regex.IsMatch(n, @"^s[1-9]_[a-z0-9_]+_(1280x720|min|2560x1440|2560x1392)\.png\z")) &&
                Enumerable.Range(1, 9).All(i => names.Count(n => n.StartsWith("s" + i + "_")) == new[] { 0, 4, 13, 4, 12, 2, 2, 2, 2, 4 }[i]) &&
                zoomNames.SequenceEqual(wantZoom) && names.IndexOf("s2_zoom_kr1_000_1280x720.png") == names.IndexOf("s2_single_2560x1392.png") + 1 &&
                names.Skip(names.IndexOf("s3_building_1280x720.png")).Take(4).SequenceEqual(new[] { "s3_building_1280x720.png", "s3_building_min.png", "s3_swapped_1280x720.png", "s3_swapped_min.png" }) &&
                bleedNames.SequenceEqual(new[] { "s1_home_2560x1440.png", "s1_home_2560x1392.png", "s2_single_2560x1440.png", "s2_single_2560x1392.png", "s4_two_games_2560x1440.png", "s4_two_games_2560x1392.png",
                    "s4_no_krf_2560x1440.png", "s4_no_krf_2560x1392.png", "s4_no_krf_kro_2560x1440.png", "s4_no_krf_kro_2560x1392.png" }),
                "rig shots: 45 fixed names, the 13 plain states at 1280x720 and the smallest window, 1, 2 and 4 (two games, no Frontiers, Frontiers and Origins gone) also at 2560x1440 and 2560x1392, the 9 zoom frames (kr1, krf, kro at 0, 50, 100 %) at 1280x720 only, 3 building then swapped (w21c)");
            Check(RigShotStates.Where(s => s.StartsWith("2_zoom_", StringComparison.Ordinal)).SequenceEqual(WorldRecipe.Games.SelectMany(g => RigZoomAt.Select(p => RigZoomState(g, p)))) &&
                RigZoomAt.SequenceEqual(new[] { 0, 50, 100 }),
                "rig shots (w21c): the zoom states are the run's own loop (every game in WorldRecipe.Games order, each frame of RigZoomAt)");

            // w21c (TASK-701 item 2): the target rectangle from the page's matrix
            Func<string, double, double, double, string> mx = (g, s, dx, dy) =>
                string.Format(CultureInfo.InvariantCulture, "\"{0}, 0, 0, {0}, {1}, {2}\"", s, -s * (WorldRecipe.LX(g) - WorldRecipe.X0) + dx, -s * (WorldRecipe.LY(g) - WorldRecipe.Y0) + dy);
            bool rOk, rAll = true, rOff1, rOff2, rOff3, rBad1, rBad2, rBad3;
            string rLine = "";
            foreach (var g in WorldRecipe.Games) { rLine = RigTargetRect(g, mx(g, 2.0 / 3, 0, 0), out rOk); rAll &= rOk && rLine.EndsWith(": ok", StringComparison.Ordinal); }
            RigTargetRect("krf", mx("krf", 2.0 / 3, 1, 0), out rOff1);
            RigTargetRect("kro", mx("kro", 2.0 / 3, 0, -0.6), out rOff2);
            RigTargetRect("kr1", mx("kr1", 0.7, 0, 0), out rOff3);
            RigTargetRect("kr1", "\"\"", out rBad1);
            RigTargetRect("kr1", "\"0.6, 0.1, 0, 0.6, 0, 0\"", out rBad2);
            string offLine = RigTargetRect("krf", mx("kr1", 2.0 / 3, 0, 0), out rBad3);   // kr1's view read as krf's
            Check(rAll && !rOff1 && !rOff2 && !rOff3 && !rBad1 && !rBad2 && !rBad3 && offLine.EndsWith(": OFF TARGET", StringComparison.Ordinal) &&
                rLine.Contains("on the 1280x720 stage (the game's 1920x1080 at c 0,2316") && RigTargetRect("kr9", mx("kr1", 2.0 / 3, 0, 0), out rOk).Contains("no matrix") && !rOk,
                "rig shots (w21c): the zoom's end fills the 1280x720 stage with the game's 1920x1080 rectangle; 1 px off, 0.6 px off, another scale, another game's view, no matrix and a skewed one all fail");
            Check(RigShotsOffTarget != RigShotsMissed && new[] { RigShotsHidden, RigShotsShown, RigShotsMissed, RigShotsOffTarget, RigRefused, RigNotAllGames, RigFailed }.Distinct().Count() == 7,
                "rig shots (w21c): an off-target zoom ends the run with its own code (9)");
            Check(RigSizeOf("2560x1392") == new Size(2560, 1392) && RigSizeOf("1280x720") == new Size(1280, 720) && RigSizeOf("min") == null && RigSizeOf("2560x1392x") == null,
                "rig shots: a size name is a client size, min the form's smallest");
            int edgeNone, edgeLeft, edgeAll;
            using (var b = new Bitmap(40, 30))
            {
                using (var g = Graphics.FromImage(b)) g.Clear(Color.FromArgb(40, 30, 20));
                edgeNone = RigEdgeBlack(b);
                for (int y = 0; y < 30; y++) b.SetPixel(0, y, RigBareBlack);
                edgeLeft = RigEdgeBlack(b);
                using (var g = Graphics.FromImage(b)) g.Clear(RigBareBlack);
                edgeAll = RigEdgeBlack(b);
            }
            Check(edgeNone == 0 && edgeLeft == 30 && edgeAll == 2 * 40 + 2 * 28,
                "rig shots: the bare black edge count (TASK-697) sees a bar on any side and counts each edge pixel once");

            // S671F-1: the real dispatch ends the process with RigShotsEnd, and nothing clears a seam
            // before the rows (the rows' own helper is the only place)
            string testsCs = Path.Combine(Path.GetFullPath(Path.Combine(Path.GetDirectoryName(System.Reflection.Assembly.GetExecutingAssembly().Location), "..", "..")), "tests", "Tests.cs");
            string tText = File.Exists(testsCs) ? File.ReadAllText(testsCs).Replace("\r\n", "\n") : "";
            string meAll = File.Exists(Path.Combine(Path.GetDirectoryName(testsCs), "RigShots.cs")) ? File.ReadAllText(Path.Combine(Path.GetDirectoryName(testsCs), "RigShots.cs")).Replace("\r\n", "\n") : "";
            int rowsAt = meAll.IndexOf("// ---------- rows", StringComparison.Ordinal);
            string runPart = rowsAt < 0 ? meAll : meAll.Substring(0, rowsAt);
            int endAt = meAll.IndexOf("static void RigShotsEnd(int rc)", StringComparison.Ordinal);
            string endBody = endAt < 0 ? "" : meAll.Substring(endAt, Math.Max(0, meAll.IndexOf("}", endAt, StringComparison.Ordinal) - endAt));
            Check(tText.Contains("return RigShotsMain(args, ThisRepo(), TempRefusal(), RigShotsWindow, RigShotsEnd);") && endBody.Contains("Environment.Exit(rc);") &&
                rowsAt > 0 && !Regex.IsMatch(runPart, @"AppInfo\.RigShots(DataDir|AppDir|Games)\s*=\s*null"),
                "rig shots (S671F-1): the real run ends the process in RigShotsEnd, and no seam is cleared on its path");

            // S671F-3: the games seam sits in ScanGames, before its art read (the early and page scans both pass it)
            string lc = Path.Combine(Path.GetDirectoryName(Path.GetDirectoryName(testsCs)), "src", "Launcher.cs");
            string lText = File.Exists(lc) ? File.ReadAllText(lc).Replace("\r\n", "\n") : "";
            int sg = lText.IndexOf("void ScanGames()", StringComparison.Ordinal);
            int seamAt = sg < 0 ? -1 : lText.IndexOf("_games = AppInfo.RigShotsGames(_games);", sg, StringComparison.Ordinal);
            int artAt = sg < 0 ? -1 : lText.IndexOf("Art.Load(", sg, StringComparison.Ordinal);
            int nextFn = sg < 0 ? -1 : lText.IndexOf("void StartWorld()", sg, StringComparison.Ordinal);
            Check(sg > 0 && seamAt > sg && seamAt < artAt && artAt < nextFn && Regex.Matches(lText, Regex.Escape("AppInfo.RigShotsGames(")).Count == 1 &&
                Regex.Matches(lText, Regex.Escape("ScanGames")).Count >= 3,
                "rig shots (S671F-3): the games seam is in ScanGames before Art.Load, once in Launcher.cs");

            // TASK-683: the world step seam sits in StartWorld inside RIG_SHOTS, and what it builds is what Ensure gets
            Check(RigWorldSeamOk(lText), "rig shots (TASK-683): the world step seam is in StartWorld once, inside RIG_SHOTS, and Ensure gets its step");
            string mut1 = lText.Replace("if (rigStep != null) { var plain = step; step = s => { plain(s); rigStep(s); }; }", "");
            string mut2 = lText.Replace("sources, step, out verified", "sources, _world.Step, out verified");
            string mut3 = lText.Replace("#if RIG_SHOTS\n            // TASK-683", "            // TASK-683");
            Check(lText.Length > 0 && mut1 != lText && mut2 != lText && mut3 != lText && !RigWorldSeamOk(mut1) && !RigWorldSeamOk(mut2) && !RigWorldSeamOk(mut3),
                "rig shots (TASK-683, mutants): a seam removed, an Ensure without it, or a seam outside RIG_SHOTS each fail the seam check");
            // the hold: only the last building step waits, and Set lets it go
            var heldEv = new ManualResetEventSlim(false);
            var clock = new RigBuildClock();
            var hold = RigWorldHold(heldEv, clock);
            bool clockIdle = clock.Now == -1;
            clock.Started();
            var swh = Stopwatch.StartNew();
            for (int hs = 1; hs < WorldCache.Steps - 1; hs++) hold(hs);
            bool freeBefore = swh.ElapsedMilliseconds < 1000 && clock.Held == -1;
            var waiter = Task.Run(() => hold(WorldCache.Steps - 1));
            bool waiting = !waiter.Wait(300);
            long heldMs = clock.Held;
            heldEv.Set();
            bool freed = waiter.Wait(5000);
            Check(freeBefore && waiting && freed && clockIdle && heldMs >= 0 && clock.Released >= heldMs + 250 && clock.Now >= clock.Released,
                "rig shots (TASK-683): the hold waits at the last building step only, Set releases it, and the clock (started by the first scan) records both");

            // w21c (TASK-683 item 2): the slow build's limit is the launcher's, its lines say where Home came
            Check(Regex.IsMatch(lText, @"\n        const int WorldBuildWaitMs = " + RigBuildWaitMs + @";\n") && Regex.Matches(lText, "WorldBuildWaitMs").Count >= 2 &&
                lText.Contains("_world.WaitHome(WorldDecideMs, WorldBuildWaitMs)"),
                "rig shots (w21c): RigBuildWaitMs is Launcher.WorldBuildWaitMs (10 s), the limit the page's first scan waits");
            Check(RigSlowHomeLine(true, 10040).EndsWith("at 10.0 s after the first scan (limit 10 s): at the limit", StringComparison.Ordinal) &&
                RigSlowHomeLine(true, 3500).EndsWith(": EARLY", StringComparison.Ordinal) && RigSlowHomeLine(true, 9999).EndsWith(": EARLY", StringComparison.Ordinal) &&
                RigSlowHomeLine(false, 12000).EndsWith(": NOT SEEN", StringComparison.Ordinal) && RigSlowHomeLine(true, -1).EndsWith(": NOT SEEN", StringComparison.Ordinal),
                "rig shots (w21c): Home's line: at or past the limit is at the limit, any sooner is EARLY, never seen is NOT SEEN");
            string swapLine = RigSlowSwapLine(clock, true, clock.Released + 1500);
            Check(swapLine.StartsWith("rig shots: slow build: held at ", StringComparison.Ordinal) && swapLine.EndsWith("(1.5 s after the release)", StringComparison.Ordinal) &&
                RigSlowSwapLine(new RigBuildClock(), false, -1) == "rig shots: slow build: held at never, released at never, world swapped in at never",
                "rig shots (w21c): the swap line gives the hold, the release, the swap and the swap after the release, or never");
            // the run's order (source): Home with board 41 is awaited and logged before the 3 shot,
            // the release waits past the limit, then the swap is awaited, logged and shot; the clock starts at the first scan
            string mR = runPart;   // the run's code only, so no row's own text can match
            int r3 = mR.IndexOf("bool home41 = await RigWaitFor(wv, JsAll(JsHome, building), RigWaitMs);", StringComparison.Ordinal);
            int rLog = mR.IndexOf("Console.WriteLine(RigSlowHomeLine(home41, _rigBuild.Now));", StringComparison.Ordinal);
            int rShot = mR.IndexOf("\"3_building\", building,", StringComparison.Ordinal);
            int rPast = mR.IndexOf("_rigBuild.Now < RigBuildWaitMs + RigPastLimitMs) await Task.Delay(100);", StringComparison.Ordinal);
            int rSet = mR.IndexOf("_rigWorldHeld.Set();", StringComparison.Ordinal);
            int rSwap = mR.IndexOf("Console.WriteLine(RigSlowSwapLine(_rigBuild, swapped, _rigBuild.Now));", StringComparison.Ordinal);
            int rSwapShot = mR.IndexOf("\"3_swapped\", JsWorld,", StringComparison.Ordinal);
            int rOne = mR.IndexOf("\"1_home\", bg,", StringComparison.Ordinal);
            Check(r3 > 0 && rLog > r3 && rShot > rLog && rPast > rShot && rSet > rPast && rSwap > rSet && rSwapShot > rSwap && rOne > rSwapShot &&
                Regex.Matches(mR, Regex.Escape("_rigWorldHeld.Set();")).Count == 1 && mR.Contains("const string JsBoard41 = ") && mR.Contains("string building = JsAll(JsFoot(\"Building the world map\"), JsBoard41);") &&
                mR.Contains("if (c == \"scan\") _rigBuild.Started();") && mR.Contains("RigWorldHold(_rigWorldHeld, _rigBuild);"),
                "rig shots (w21c): Home with board 41 is awaited and logged, shot, held past the limit, released once, then the swap is awaited, logged and shot before 1; the first scan starts the clock");
            // the zoom series and the drop states (source): each frame through RigShootState, the rect checked per game, the drops as the run sets them
            int zLoop = mR.IndexOf("foreach (var g in WorldRecipe.Games)\n                {\n                    await RigEval(wv, JsAct(\"wback\", \"\"));", StringComparison.Ordinal);
            int zShot = mR.IndexOf("RigShootState(form, wv, job, RigZoomState(g, pct), ready, saved, bleed)", StringComparison.Ordinal);
            int zRect = mR.IndexOf("Console.WriteLine(RigTargetRect(g, await RigEval(wv, JsMatrix), out ok));", StringComparison.Ordinal);
            int zDone = mR.IndexOf("return onTarget == WorldRecipe.Games.Length ? 0 : RigShotsOffTarget;", StringComparison.Ordinal);
            Check(zLoop > 0 && zShot > zLoop && zRect > zShot && zDone > 0 && zDone < zLoop && mR.Contains("form.ClientSize = new Size(1280, 720);\n                foreach (var g in WorldRecipe.Games)") &&
                mR.Contains("d.Remove(\"krf\"); return d; };\n            await RigReload(wv, JsFoot(\"2 of 3 games found\"));\n            if ((rc = await RigShootState(form, wv, job, \"4_no_krf\", JsFoot(\"2 of 3 games found\")") &&
                mR.Contains("d.Remove(\"krf\"); d.Remove(\"kro\"); return d; };\n            await RigReload(wv, JsFoot(\"1 of 3 games found\"));\n            if ((rc = await RigShootState(form, wv, job, \"4_no_krf_kro\", JsFoot(\"1 of 3 games found\")"),
                "rig shots (w21c): each game's zoom frames are shot at 1280x720 and its rectangle checked; no Frontiers shows 2 of 3, no Frontiers or Origins 1 of 3");

            // no window: by reading this file and MainForm's start
            string appDir = Path.GetFullPath(Path.Combine(Path.GetDirectoryName(System.Reflection.Assembly.GetExecutingAssembly().Location), "..", ".."));
            string me = Path.Combine(appDir, "tests", "RigShots.cs"), mf = Path.Combine(appDir, "src", "MainForm.cs");
            string meText = File.Exists(me) ? File.ReadAllText(me).Replace("\r\n", "\n") : null;
            string mfText = File.Exists(mf) ? File.ReadAllText(mf).Replace("\r\n", "\n") : null;
            var showing = new[] { ".Show" + "(", "Show" + "Dialog", "Visible" + " = true", ".Activate" + "(", "Top" + "Most", "BringTo" + "Front", "Application.Run" + "(form", "Message" + "Box", "ShowWindow" + "(", "SetForeground" + "Window" };
            int start = mfText == null ? -1 : mfText.IndexOf("async Task StartWebView()", StringComparison.Ordinal);
            int end = start < 0 ? -1 : mfText.IndexOf("void OnFontRequest(", start, StringComparison.Ordinal);
            string sweb = end < 0 ? "" : mfText.Substring(start, end - start);
            int boxes = Regex.Matches(sweb, Regex.Escape("Message" + "Box." + "Show(")).Count;
            int guards = Regex.Matches(sweb, Regex.Escape("if (RigAllow != null) { RigStartError = ")).Count;
            Check(meText != null && showing.All(t => !meText.Contains(t)) && meText.Contains("Application.Run();") && meText.Contains("RigShown(form)") &&
                meText.IndexOf("form.RigAllow = ", StringComparison.Ordinal) < meText.IndexOf("await form.RigStart()", StringComparison.Ordinal),
                "rig shots: no show, dialog, activation or message box in this file; a message loop with no form; the hidden check before every picture; RigAllow set before the page starts");
            Check(boxes == 2 && guards == 2, "rig shots: MainForm's start shows no message box in a shot run (both boxes have the RIG_SHOTS guard)");
            // rel-w11: with a handle, Form.MinimumSize's SetWindowPos activates the hidden form (exit 7 at the first check)
            int ctorAt = mfText == null ? -1 : mfText.IndexOf("public MainForm(", StringComparison.Ordinal);
            int ctorEnd = ctorAt < 0 ? -1 : mfText.IndexOf("\n        }\n", ctorAt, StringComparison.Ordinal);
            int minAt = ctorAt < 0 ? -1 : mfText.IndexOf("MinimumSize = ", ctorAt, StringComparison.Ordinal);
            string beforeMin = minAt > ctorAt ? mfText.Substring(ctorAt, minAt - ctorAt) : "";
            int gfxAt = minAt < 0 ? -1 : mfText.IndexOf("CreateGraphics()", minAt, StringComparison.Ordinal);
            Check(ctorAt > 0 && minAt > ctorAt && minAt < ctorEnd && Regex.Matches(mfText, Regex.Escape("MinimumSize = ")).Count == 1 &&
                new[] { "CreateGraphics", "Handle", "CreateControl", "Size = " }.All(t => !beforeMin.Contains(t)) && gfxAt > minAt && gfxAt < ctorEnd,
                "rig shots: MainForm's constructor sets MinimumSize before the handle exists (with one it activates the hidden form)");
            // rel-w11: the hidden form's WebView starts not visible (a "hidden" page draws nothing); RigStart marks only it visible
            const string ctlShow = "            await StartWebView();\n            if (_controller != null) _controller.Is" + "Visible = " + "true;\n        }\n#endif\n";
            int rigStartAt = mfText == null ? -1 : mfText.IndexOf("        internal async Task RigStart()\n        {\n", StringComparison.Ordinal);
            Check(rigStartAt > 0 && mfText.IndexOf(ctlShow, rigStartAt, StringComparison.Ordinal) == rigStartAt + "        internal async Task RigStart()\n        {\n".Length &&
                Regex.Matches(mfText, Regex.Escape("Visible" + " = ")).Count == 1,
                "rig shots: RigStart marks the WebView visible once the page started, inside RIG_SHOTS; nothing else in MainForm sets a visibility");
            // round 3 item 1: the real handler calls the allow-list, not only the rows
            const string nullCmd = "            if (cmd == null) return;\n";
            int nullAt = mfText == null ? -1 : mfText.IndexOf(nullCmd, StringComparison.Ordinal);
            int gateAt = mfText == null ? -1 : mfText.IndexOf("            if (RigAllow != null && !RigAllow(cmd))", StringComparison.Ordinal);
            int readyAt = gateAt < 0 ? -1 : mfText.IndexOf("_launcher.PageReady();", StringComparison.Ordinal);
            int dispatchAt = nullAt < 0 ? -1 : mfText.IndexOf("cmd == \"", nullAt, StringComparison.Ordinal);
            Check(mfText != null && nullAt > 0 && gateAt > nullAt && readyAt > gateAt && dispatchAt > gateAt &&
                Regex.Matches(mfText, Regex.Escape("RigAllow(cmd)")).Count == 1 && Regex.Matches(mfText, Regex.Escape(nullCmd)).Count == 1 &&
                mfText.Substring(nullAt, gateAt - nullAt) == nullCmd + "#if RIG_SHOTS\n",
                "rig shots: OnMessage asks RigAllow once, inside RIG_SHOTS, after the null command and before PageReady and the first command");
            // TASK-648 item 6: a refused command gets no reply, so no gate text can reach the page's co-op note
            int gateEnd = gateAt < 0 ? -1 : mfText.IndexOf('\n', gateAt);
            string gateLine = gateEnd < 0 ? "" : mfText.Substring(gateAt, gateEnd - gateAt);
            Check(gateLine.StartsWith("            if (RigAllow != null && !RigAllow(cmd)) return;", StringComparison.Ordinal) && !gateLine.Contains("Reply(") &&
                mfText.IndexOf("Not in a shot run", StringComparison.Ordinal) < 0,
                "rig shots: a command the gate refuses gets no reply, and no refusal text exists in the launcher");

            // the player exe's source: with every RIG_SHOTS block cut, no seam is left
            var seamNames = new[] { "RigShots", "RigAllow", "RigStart", "RigController" };
            var src = Directory.Exists(Path.Combine(appDir, "src")) ? Directory.GetFiles(Path.Combine(appDir, "src"), "*.cs") : new string[0];
            var cut = src.Select(f => RigShotsCut(File.ReadAllText(f))).ToList();
            var withSeams = src.Where(f => File.ReadAllText(f).Contains("RIG_SHOTS")).Select(Path.GetFileName).OrderBy(n => n, StringComparer.Ordinal).ToList();
            Check(src.Length > 0 && cut.All(c => c != null && seamNames.All(s => !c.Contains(s))) &&
                withSeams.SequenceEqual(new[] { "GameFiles.cs", "Launcher.cs", "MainForm.cs", "Updates.cs", "Util.cs" }),
                "rig shots: every seam sits inside #if RIG_SHOTS (the player source, blocks cut, names none), in 5 src files only");
            string bps = Path.Combine(appDir, "build.ps1");
            var lines = File.Exists(bps) ? File.ReadAllText(bps).Replace("\r\n", "\n").Split('\n') : new string[0];
            Check(lines.Where(l => l.Contains("RIG_SHOTS")).Count() == 1 && lines.Any(l => l.Contains("-define:RIG_SHOTS") && l.Contains("-out:$testExe")) &&
                lines.Where(l => l.Contains("'-target:winexe'")).All(l => !l.Contains("RIG_SHOTS")) &&
                lines.Any(l => l.StartsWith("$TestExeOnlyTokens = ") && new[] { "'--rig-shots'", "'RigShots'", "'_lshots'", "'RigAllow'", "'RigStart'", "'RigController'" }.All(l.Contains)),
                "rig shots: build.ps1 defines RIG_SHOTS for the test exe only and scans every player exe for the seams' names");
        }
    }
}
