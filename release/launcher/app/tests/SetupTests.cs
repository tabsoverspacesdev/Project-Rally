// Tests for first-run setup (src/Setup.cs, TASK-197) against a fake release feed on
// 127.0.0.1, with an ephemeral release key. Everything is written in the temp folder;
// the shortcuts go to a temp folder and no launcher is started.
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;

namespace CoopLauncher
{
    internal static partial class Tests
    {
        // S323-2 (TASK-323): with %APPDATA% unresolved the settings path is relative; the launcher
        // must never read, make or write settings.lua in its working folder.
        static void SettingsPathTests(string tmp)
        {
            Check(GameSettings.IsFullPath(@"C:\Users\name\AppData\Roaming\kingdom_rush\settings.lua") && GameSettings.IsFullPath(@"\\server\share\settings.lua"), "S323-2: drive and UNC paths are full");
            foreach (var p in new[] { null, "", @"kingdom_rush\settings.lua", "settings.lua", @"\kingdom_rush\settings.lua", @"C:kingdom_rush\settings.lua", @".\kingdom_rush\settings.lua" })
                Check(!GameSettings.IsFullPath(p), "S323-2: not a full path: " + (p ?? "null"));
            string rel = Path.Combine("s323-2-" + Guid.NewGuid().ToString("N"), "settings.lua");
            ThrowsMsg(() => GameSettings.CreateNew(rel, new byte[] { 1 }), "AppData", "S323-2: CreateNew refuses a relative path");
            ThrowsMsg(() => GameSettings.WriteAtomically(rel, new byte[] { 1 }), "AppData", "S323-2: WriteAtomically refuses a relative path");
            ThrowsMsg(() => GameSettings.ReadFile(rel), "AppData", "S323-2: ReadFile refuses a relative path");
            Check(!Directory.Exists(Path.GetDirectoryName(rel)), "S323-2: nothing made in the working folder");
            string full = Path.Combine(tmp, "s323-2", "kingdom_rush", "settings.lua");
            GameSettings.CreateNew(full, System.Text.Encoding.ASCII.GetBytes("return {\n}\n"));
            Check(File.Exists(full), "S323-2: a full path still works");
        }

        static void SetupTests(string tmp)
        {
            SettingsPathTests(tmp);
            UninstallTests(tmp);
#if TESTRUN
            TestUninstallTests(tmp);
#endif
            string top = Path.Combine(tmp, "setup");
            string full = Path.Combine(top, "full");
            Directory.CreateDirectory(Path.Combine(full, "ui"));
            foreach (var f in new[] { @"ui\index.html", "Microsoft.Web.WebView2.Core.dll", "WebView2Loader.dll" }) File.WriteAllText(Path.Combine(full, f), "x");
            string sx = Sha(U("x"));
            var ui = new[] { "ui/index.html", sx };
            Check(!Setup.Needed(full, sx, sx, ui), "setup: a full folder with the pinned DLLs and ui runs the window");
            // S257-1: DLLs beside the exe that aren't this build's own never load; setup runs.
            Check(Setup.Needed(full), "setup: look-alike WebView2 DLLs beside the exe set up first");
            Check(Setup.Needed(full, sx, null, ui), "setup: no pin for the loader sets up first");
            // S257-3: the page gets the bridge only from exactly the ui\ files this build shipped.
            Check(Setup.Needed(full, sx, sx, null), "setup: no ui pins sets up first");
            Check(Setup.Needed(full, sx, sx, new[] { "ui/index.html", Sha(U("y")) }), "setup: a planted ui\\index.html sets up first");
            Check(Setup.Needed(full, sx, sx, new[] { "ui/index.html", sx, "ui/app.js", sx }), "setup: a pinned ui file that is missing sets up first");
            Directory.CreateDirectory(Path.Combine(full, @"ui\sub"));
            File.WriteAllText(Path.Combine(full, @"ui\sub\evil.html"), "x");
            Check(Setup.Needed(full, sx, sx, ui), "setup: an extra file in ui\\ (even in a subfolder) sets up first");
            Check(!Setup.Needed(full, sx, sx, new[] { "ui/index.html", sx, "ui/sub/evil.html", sx }), "setup: ui files in subfolders are pinned by their path");
            File.Delete(Path.Combine(full, @"ui\sub\evil.html"));
            File.WriteAllText(Path.Combine(full, "WebView2Loader.dll"), "y");
            Check(Setup.Needed(full, sx, sx, ui), "setup: a changed WebView2 loader sets up first");
            File.WriteAllText(Path.Combine(full, "WebView2Loader.dll"), "x");
            File.WriteAllText(Path.Combine(full, "Microsoft.Web.WebView2.Core.dll"), "y");
            Check(Setup.Needed(full, sx, sx, ui), "setup: a changed WebView2 Core DLL sets up first");
            // The tests run from build\obj; build\ holds the exe, ui\ and the DLLs it shipped.
            string shipped = Path.GetFullPath(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, ".."));
            Check(!Setup.Needed(shipped), "setup: the build's own folder, with the DLLs and ui it shipped, runs the window");
            Check(BuildInfo.UiPins.Length >= 8 && Array.IndexOf(BuildInfo.UiPins, "ui/index.html") >= 0, "setup: the build pins every ui file, index.html included");
            File.Delete(Path.Combine(full, "WebView2Loader.dll"));
            Check(Setup.Needed(full, sx, sx, ui), "setup: a folder without the WebView2 loader sets up first");
            Check(Setup.Needed(Path.Combine(top, "lone")), "setup: a lone exe sets up first");

            string ver = BuildInfo.Version;
            string built = Path.GetFullPath(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "..", SelfUpdate.ExeName));
            var files = new Dictionary<string, byte[]>
            {
                { SelfUpdate.ExeName, File.ReadAllBytes(built) }, { "ui/index.html", U("<html></html>") },
                { "Microsoft.Web.WebView2.Core.dll", U("core") }, { "WebView2Loader.dll", U("loader") }, { "mod/init.lua", U("return {}\n") },
            };
            var key = NewKey();
            string zipName = "Mod-" + ver + "-win64.zip", zipPath = Path.Combine(top, zipName);
            string dlPath = "/owner/repo/releases/download/v" + ver + "/";
            byte[] zip = null, sums = null, sig = null;
            Action<Dictionary<string, byte[]>, byte[]> publish = (fs, man) =>
            {
                MakeZip(zipPath, Entries("Mod", fs, man), -1);
                zip = File.ReadAllBytes(zipPath);
                sums = U(Sha(zip).ToLowerInvariant() + "  " + zipName + "\n");
                sig = SignB64(key, sums);
            };
            string lone = Path.Combine(top, "lone"), lnk = Path.Combine(top, "shortcuts"), data = Path.Combine(top, "data");
            int caseNo = 0;
            Func<string> freshRoot = () => Path.Combine(top, "case" + (caseNo++), Setup.FolderName);
            Action<string> quiet = s => { };
            using (var srv = new FakeFeed())
            {
                srv.Handler = (path, inm) =>
                {
                    if (path == dlPath + zipName) return new FakeResp { Body = zip };
                    if (path == dlPath + "SHA256SUMS.txt") return new FakeResp { Body = sums };
                    if (path == dlPath + "SHA256SUMS.txt.sig") return new FakeResp { Body = sig };
                    return new FakeResp { Status = 404 };
                };
                var feed = new UpdateFeed(srv.Base, srv.Base, "owner", "repo", null, true);
                Func<Updater> upd = () => new Updater(feed, ver, data, Pub(key)) { TimeoutMs = 5000 };
                // The tests' own pins for an installed folder (the fake release's DLLs and ui).
                var fakeUi = new[] { "ui/index.html", Sha(files["ui/index.html"]) };
                Func<string, bool> need = r => Setup.Needed(r, Sha(files["Microsoft.Web.WebView2.Core.dll"]), Sha(files["WebView2Loader.dll"]), fakeUi);
                Func<string, bool> clean = r => !Directory.Exists(Path.Combine(r, ".download-" + ver)) && !Directory.Exists(Path.Combine(r, ".install-" + ver));

                // The good path.
                publish(files, ManifestBytes(ver, files));
                string root = freshRoot();
                var res = Setup.Install(upd(), root, lone, lnk, quiet);
                Check(res.Installed && res.Exe == Path.Combine(root, SelfUpdate.ExeName) && res.ExeSha == Sha(files[SelfUpdate.ExeName]), "setup: installed, with the exe's hash from the checked manifest");
                Check(files.All(kv => File.Exists(Path.Combine(root, kv.Key.Replace('/', '\\'))) && File.ReadAllBytes(Path.Combine(root, kv.Key.Replace('/', '\\'))).SequenceEqual(kv.Value)) &&
                    File.Exists(Path.Combine(root, ReleaseManifest.Name)), "setup: every file and manifest.json in the install folder");
                Check(clean(root), "setup: the download and unpack folders are gone");
                Check(File.Exists(Path.Combine(lnk, "StartMenu", AppInfo.DisplayName + ".lnk")) && File.Exists(Path.Combine(lnk, "Desktop", AppInfo.DisplayName + ".lnk")), "setup: Start menu and desktop shortcuts made");
                var order = srv.Log.Select(l => l.Substring(l.LastIndexOf('/') + 1)).ToList();
                Check(order.SequenceEqual(new[] { "SHA256SUMS.txt", "SHA256SUMS.txt.sig", zipName }), "setup: the signed list first, then the zip");
                if (!order.SequenceEqual(new[] { "SHA256SUMS.txt", "SHA256SUMS.txt.sig", zipName })) Console.WriteLine("  requests: " + string.Join(", ", order));

                // Already installed: nothing downloaded, and nothing unchecked is ever started.
                int before = srv.Requests;
                string againLnk = Path.Combine(top, "shortcuts again");
                var again = Setup.Install(upd(), root, lone, againLnk, quiet, need);
                Check(!again.Installed && again.Message.Contains("already installed") && again.Message.Contains(again.Exe) && srv.Requests == before, "setup: an installed launcher is left alone, nothing downloaded");
                Check(!Directory.Exists(againLnk), "setup: no shortcut is made for a launcher setup didn't check");
                ThrowsMsg(() => Setup.StartInstalled(again), "changed", "setup: never starts a launcher it didn't check");
                File.AppendAllText(res.Exe, "x");
                ThrowsMsg(() => Setup.StartInstalled(res), "changed", "setup: a launcher changed after its check isn't started");

                // Refusals: nothing installed, nothing left behind.
                Action<string, string> refused = (what, part) =>
                {
                    string r = freshRoot();
                    ThrowsMsg(() => Setup.Install(upd(), r, lone, lnk, quiet), part, "setup: " + what + " refused");
                    Check(!File.Exists(Path.Combine(r, SelfUpdate.ExeName)) && clean(r), "setup: " + what + ": nothing installed or left behind");
                };
                int seen = srv.Log.Count;
                sig = SignB64(NewKey(), sums);
                refused("a list signed by another key", "didn't check out");
                Check(srv.Log.Skip(seen).All(l => !l.EndsWith(".zip")), "setup: with a bad signature the zip is never downloaded");
                sums = U(new string('0', 64) + "  " + zipName + "\n");
                sig = SignB64(key, sums);
                refused("a zip that doesn't match the signed list", "checksum");
                sums = U(Sha(zip).ToLowerInvariant() + "  Mod-0.0.0-win64.zip\n");
                sig = SignB64(key, sums);
                refused("a signed list without this version's zip", "no zip for version");
                var tampered = new Dictionary<string, byte[]>(files);
                tampered["ui/index.html"] = U("<script>evil</script>");
                publish(tampered, ManifestBytes(ver, files));
                refused("a file that doesn't match manifest.json", "unpack");
                var extra = new Dictionary<string, byte[]>(files);
                extra["ui/extra.js"] = U("not listed");
                publish(extra, ManifestBytes(ver, files));
                refused("a file manifest.json doesn't list", "unpack");
                publish(files, ManifestBytes("9.9.9", files));
                refused("a manifest for another version", "unpack");
                publish(files, ManifestBytes(ver, files));

                // Where it installs.
                ThrowsMsg(() => Setup.Install(upd(), Path.Combine(top, "Other"), lone, lnk, quiet), "must be named", "setup: only a folder named " + Setup.FolderName);
                string self = freshRoot();
                ThrowsMsg(() => Setup.Install(upd(), self, self, lnk, quiet), "missing files", "setup: an exe inside the install folder isn't set up over itself");
                string target = Path.Combine(top, "junction target");
                Directory.CreateDirectory(target);
                string jroot = freshRoot();
                Directory.CreateDirectory(Path.GetDirectoryName(jroot));
                if (Junction(jroot, target))
                {
                    ThrowsMsg(() => Setup.Install(upd(), jroot, lone, lnk, quiet), "is a link", "setup: never installs through a link");
                    Check(Directory.GetFiles(target).Length == 0, "setup: nothing written through the link");
                }
                else Check(false, "setup: test junction made");

                // S197-8: files the release doesn't have are removed first; the launcher's data stays.
                string sroot = freshRoot();
                Directory.CreateDirectory(Path.Combine(sroot, "ui", "deep"));
                Directory.CreateDirectory(Path.Combine(sroot, "art"));
                var strays = new[] { "profapi.dll", "CRYPTBASE.DLL", "CoopModLauncher.exe.config", @"ui\evil.js", @"ui\deep\x.html" };
                var kept = new[] { "launcher.json", "launcher.log", "update.json", @"art\keep.png", "notes.txt" };
                foreach (var f in strays.Concat(kept)) File.WriteAllText(Path.Combine(sroot, f), "planted");
                var sres = Setup.Install(upd(), sroot, lone, Path.Combine(top, "shortcuts strays"), quiet);
                Check(sres.Installed && strays.All(f => !File.Exists(Path.Combine(sroot, f))), "setup: stray code at the top and stray files in ui\\ are removed");
                Check(kept.All(f => File.ReadAllText(Path.Combine(sroot, f)) == "planted"), "setup: the launcher's own data is left alone");
                Check(File.ReadAllBytes(Path.Combine(sroot, "ui", "index.html")).SequenceEqual(files["ui/index.html"]), "setup: the release's ui\\ is in place");

                // Repair (TASK-257): an install that fails its pins is reinstalled over, through the
                // same signed path, keeping the launcher's data; never a dead end.
                Action<string> breakUi = r =>
                {
                    File.WriteAllText(Path.Combine(r, "ui", "index.html"), "<script>planted</script>");
                    File.WriteAllText(Path.Combine(r, "ui", "evil.js"), "planted");
                    File.WriteAllText(Path.Combine(r, "CoopModLauncher.exe.config"), "planted");
                    File.WriteAllText(Path.Combine(r, "launcher.json"), "{\"mine\": 1}");
                };
                Func<string, bool> repaired = r => files.All(kv => File.ReadAllBytes(Path.Combine(r, kv.Key.Replace('/', '\\'))).SequenceEqual(kv.Value)) &&
                    !File.Exists(Path.Combine(r, "ui", "evil.js")) && !File.Exists(Path.Combine(r, "CoopModLauncher.exe.config")) &&
                    File.ReadAllText(Path.Combine(r, "launcher.json")) == "{\"mine\": 1}" && !need(r) && clean(r);
                // From the lone exe, same version.
                string rroot = freshRoot();
                Setup.Install(upd(), rroot, lone, Path.Combine(top, "shortcuts repair"), quiet);
                breakUi(rroot);
                Check(need(rroot), "setup repair: the broken install fails its pins");
                var said = new List<string>();
                seen = srv.Log.Count;
                var rres = Setup.Install(upd(), rroot, lone, Path.Combine(top, "shortcuts repair"), s => said.Add(s), need);
                Check(rres.Installed && rres.Message.StartsWith("Repaired") && rres.ExeSha == Sha(files[SelfUpdate.ExeName]), "setup repair: the lone exe repairs an install of its version that fails its pins");
                Check(repaired(rroot), "setup repair: the release's files are back, strays removed, the launcher's data kept");
                Check(said.Count > 0 && said.All(s => s.StartsWith("Repairing")), "setup repair: the window says it is repairing");
                Check(srv.Log.Skip(seen).Select(l => l.Substring(l.LastIndexOf('/') + 1)).SequenceEqual(new[] { "SHA256SUMS.txt", "SHA256SUMS.txt.sig", zipName }), "setup repair: the signed list first, then the zip");
                // From the installed launcher itself (Main sends it to setup when its own folder fails).
                breakUi(rroot);
                var sres2 = Setup.Install(upd(), rroot, rroot, Path.Combine(top, "shortcuts repair"), quiet);
                Check(sres2.Installed && sres2.Message.StartsWith("Repaired") && repaired(rroot), "setup repair: the installed launcher repairs its own folder");
                Check(sres2.Repaired && rres.Repaired && !res.Repaired, "setup repair: a repair (and only a repair) starts the launcher with " + Setup.RepairedFlag);
                // S257-4: once, never a loop. Started after a repair, a folder that still fails stops.
                Check(Setup.Decide(rroot, true, need) == Setup.Start.Window && Setup.Decide(rroot, false, need) == Setup.Start.Window, "setup repair: a repaired folder opens the window");
                breakUi(rroot);
                before = srv.Requests;
                Check(Setup.Decide(rroot, false, need) == Setup.Start.Setup, "setup repair: a failing folder repairs on a plain start");
                Check(Setup.Decide(rroot, true, need) == Setup.Start.RepairFailed && srv.Requests == before, "setup repair: still failing after a repair stops, nothing downloaded");
                string failMsg = Setup.RepairFailedMessage(rroot);
                Check(failMsg.Contains("stopped") && failMsg.Contains("delete " + Path.Combine(rroot, SelfUpdate.ExeName)), "setup repair: the stop message says what to do");
                Check(Setup.Decide(Path.Combine(top, "lone"), true, need) == Setup.Start.RepairFailed, "setup repair: the flag never sends a lone exe back to setup");
                // S257-5: with update checks off, the installed launcher asks before a repair downloads.
                var off = new LauncherConfig { checkUpdates = false };
                Check(Setup.AskBeforeRepair(rroot, rroot, off) && !Setup.AskBeforeRepair(rroot, rroot, new LauncherConfig()), "setup repair: checks off asks first; checks on doesn't");
                Check(!Setup.AskBeforeRepair(lone, rroot, off), "setup repair: the lone exe (an install the player started) doesn't ask");                // A bad release is refused and the broken install is left as it was.
                breakUi(rroot);
                sig = SignB64(NewKey(), sums);
                ThrowsMsg(() => Setup.Install(upd(), rroot, rroot, lnk, quiet), "didn't check out", "setup repair: a list signed by another key is refused");
                Check(File.ReadAllText(Path.Combine(rroot, "ui", "evil.js")) == "planted" && clean(rroot), "setup repair: a refused repair changes nothing");
                publish(files, ManifestBytes(ver, files));
                // An installed exe that isn't the release's own can't repair itself, and says what to do.
                byte[] exeBytes = File.ReadAllBytes(Path.Combine(rroot, SelfUpdate.ExeName));
                File.AppendAllText(Path.Combine(rroot, SelfUpdate.ExeName), "x");
                ThrowsMsg(() => Setup.Install(upd(), rroot, rroot, lnk, quiet), "delete", "setup repair: a changed installed exe says to delete it and install again");
                Check(File.ReadAllText(Path.Combine(rroot, "ui", "evil.js")) == "planted" && clean(rroot), "setup repair: nothing moved for a changed installed exe");
                // From the lone exe, the changed installed exe is replaced (it isn't running there).
                var lres = Setup.Install(upd(), rroot, lone, Path.Combine(top, "shortcuts repair"), quiet, need);
                Check(lres.Installed && repaired(rroot) && File.ReadAllBytes(Path.Combine(rroot, SelfUpdate.ExeName)).SequenceEqual(exeBytes), "setup repair: the lone exe puts the release's own exe back");
                // An unfinished update: the installed launcher waits for it; the lone exe leaves it.
                breakUi(rroot);
                File.WriteAllText(Path.Combine(rroot, SelfUpdate.JournalName), "not json");
                ThrowsMsg(() => Setup.Install(upd(), rroot, rroot, lnk, quiet), "finishing an update", "setup repair: a fresh update journal waits");
                before = srv.Requests;
                var jres = Setup.Install(upd(), rroot, lone, lnk, quiet, need);
                Check(!jres.Installed && jres.Message.Contains("already installed") && srv.Requests == before, "setup repair: the lone exe leaves an install with an update journal to its own launcher");
                File.Delete(Path.Combine(rroot, SelfUpdate.JournalName));
                // Another version installed: left for that launcher to repair itself.
                string vroot = freshRoot();
                Directory.CreateDirectory(Path.Combine(vroot, "ui"));
                File.WriteAllText(Path.Combine(vroot, SelfUpdate.ExeName), "not this version");
                before = srv.Requests;
                var vres = Setup.Install(upd(), vroot, lone, lnk, quiet, need);
                Check(!vres.Installed && vres.Message.Contains("repairs itself") && srv.Requests == before, "setup repair: another version's install is left to repair itself, nothing downloaded");

                // A link under the root stops the install before anything moves.
                string lroot = freshRoot();
                Directory.CreateDirectory(lroot);
                string victim = Path.Combine(top, "victim");
                Directory.CreateDirectory(victim);
                File.WriteAllText(Path.Combine(victim, "keep.txt"), "victim");
                if (Junction(Path.Combine(lroot, "ui"), victim))
                {
                    string lmsg = null;
                    try { Setup.Install(upd(), lroot, lone, Path.Combine(top, "shortcuts link"), quiet); }
                    catch (InvalidOperationException ex) { lmsg = ex.Message; }
                    Check(lmsg != null && lmsg.Contains("is a link") && !lmsg.Contains("part way"), "setup: a link under the root is refused before anything moves");
                    Check(Directory.GetFiles(lroot).Length == 0 && Directory.GetFiles(victim).SequenceEqual(new[] { Path.Combine(victim, "keep.txt") }), "setup: nothing moved, nothing written through the link");
                }
                else Check(false, "setup: test junction under the root made");

                // A shortcut of the same name for another program is left alone.
                string olnk = Path.Combine(top, "shortcuts other");
                string otherExe = Path.Combine(top, "other program.exe");
                File.WriteAllText(otherExe, "x");
                string desk = Path.Combine(olnk, "Desktop", AppInfo.DisplayName + ".lnk");
                Directory.CreateDirectory(Path.GetDirectoryName(desk));
                SaveLnk(desk, otherExe);
                string oroot = freshRoot();
                var ores = Setup.Install(upd(), oroot, lone, olnk, quiet);
                Check(string.Equals(LnkTarget(desk), otherExe, StringComparison.OrdinalIgnoreCase) && ores.Message.Contains("another program"), "setup: another program's shortcut of the same name is kept");
                Check(string.Equals(LnkTarget(Path.Combine(olnk, "StartMenu", AppInfo.DisplayName + ".lnk")), ores.Exe, StringComparison.OrdinalIgnoreCase), "setup: the other shortcut is still made");

                // A build without a key or feed asks for nothing.
                int reqs = srv.Requests;
                ThrowsMsg(() => Setup.Install(new Updater(feed, ver, data, null), freshRoot(), lone, lnk, quiet), "no release key", "setup: no key, no install");
                ThrowsMsg(() => Setup.Install(new Updater(null, ver, data, Pub(key)), freshRoot(), lone, lnk, quiet), "no release feed", "setup: no feed, no install");
                Check(srv.Requests == reqs, "setup: without a key or feed nothing is requested");
            }
        }

        // TASK-315 c: the launcher's own uninstall, on a fake LocalAppData in the test temp.
        static void UninstallTests(string tmp)
        {
            string top = Path.Combine(tmp, "uninst"), lad = Path.Combine(top, "Local"), root = Path.Combine(lad, AppInfo.DataFolderName);
            string exe = Path.Combine(root, SelfUpdate.ExeName), victim = Path.Combine(top, "victim");
            Directory.CreateDirectory(Path.Combine(root, "art"));
            Directory.CreateDirectory(Path.Combine(root, "webview", "x"));
            Directory.CreateDirectory(victim);
            File.WriteAllText(exe, "x");
            File.WriteAllText(Path.Combine(root, "launcher.json"), "{}");
            File.WriteAllText(Path.Combine(root, "art", "a.png"), "x");
            File.SetAttributes(Path.Combine(root, "art", "a.png"), FileAttributes.ReadOnly);
            File.WriteAllText(Path.Combine(root, "webview", "x", "y.dat"), "x");
            File.WriteAllText(Path.Combine(victim, "keep.txt"), "keep");
            File.WriteAllText(Path.Combine(victim, "other.exe"), "x");
            bool junction = Junction(Path.Combine(root, "linkdir"), victim);
            Check(junction, "uninstall: the test junction was made");
            string sm = Path.Combine(top, "Programs", AppInfo.DisplayName + ".lnk"), dk = Path.Combine(top, "Desktop", AppInfo.DisplayName + ".lnk");
            Directory.CreateDirectory(Path.GetDirectoryName(sm));
            Directory.CreateDirectory(Path.GetDirectoryName(dk));
            SaveLnk(sm, exe);
            SaveLnk(dk, Path.Combine(victim, "other.exe"));
            var lnks = new[] { sm, dk };
            Func<int> count = () => Directory.GetFileSystemEntries(root, "*", SearchOption.TopDirectoryOnly).Length;
            int before = count();
            Func<bool> notAdmin = () => false;

            // S315U-6/8/9: the confirm refuses before the yes.
            var t0 = new DateTime(2026, 12, 17, 12, 0, 0, DateTimeKind.Utc);
            string hand = Uninstall.ByHand(root, lnks);
            Check(hand.Contains(root) && lnks.All(l => hand.Contains(l)), "S315U-8: the by-hand text lists the folder and both shortcuts");
            Check(Uninstall.AskProblem(false, false, 0, DateTime.MinValue, t0, hand) == null, "uninstall ask: free to ask");
            Check((Uninstall.AskProblem(false, true, 0, DateTime.MinValue, t0, hand) ?? "").Contains("waits"), "S315U-6: busy refuses the dialog");
            string adm = Uninstall.AskProblem(true, false, 0, DateTime.MinValue, t0, hand) ?? "";
            Check(adm.Contains("administrator") && adm.Contains(root), "S315U-8: elevated refuses before the yes, with the paths to delete by hand");
            Check(Uninstall.AskProblem(false, false, 1, t0, t0.AddSeconds(2), hand) != null, "S315U-9: right after a No the page can't reopen it");
            Check(Uninstall.AskProblem(false, false, 1, t0, t0.AddSeconds(Uninstall.DeclineWaitSeconds + 1), hand) == null, "S315U-9: a while after a No it can");
            Check(Uninstall.AskProblem(false, false, Uninstall.DeclineLimit, t0, t0.AddHours(1), hand) != null, "S315U-9: after the limit of Nos, not again this run");
            Check(Uninstall.YesProblem(true) == Uninstall.AskProblem(false, true, 0, DateTime.MinValue, t0, hand) && Uninstall.YesProblem(false) == null,
                "WARDEN-195: work started while the box was open stops the yes, with the same text");

            // S315U-2: never from an elevated launcher.
            ThrowsMsg(() => Uninstall.Run(root, lad, root, lnks, exe, Setup.ShortcutTarget, 1, 0, () => true), "administrator", "uninstall: an elevated launcher refuses");

            // Refused, and nothing deleted.
            string elsewhere = Path.Combine(top, "elsewhere");
            Directory.CreateDirectory(elsewhere);
            ThrowsMsg(() => Uninstall.Run(root, lad, elsewhere, lnks, exe, Setup.ShortcutTarget, 1, 0, notAdmin), "Only the installed launcher", "uninstall: a launcher running from another folder refuses");
            ThrowsMsg(() => Uninstall.Run(root, Path.Combine(top, "Other"), root, lnks, exe, Setup.ShortcutTarget, 1, 0, notAdmin), "can be uninstalled", "uninstall: a folder not under LocalAppData refuses");
            string twin = Path.Combine(lad, AppInfo.DataFolderName + "2");
            Directory.CreateDirectory(twin);
            ThrowsMsg(() => Uninstall.Run(twin, lad, twin, lnks, exe, Setup.ShortcutTarget, 1, 0, notAdmin), "can be uninstalled", "uninstall: another folder name refuses");
            string lad2 = Path.Combine(top, "Local2");
            Directory.CreateDirectory(lad2);
            if (Junction(Path.Combine(lad2, AppInfo.DataFolderName), victim))
                ThrowsMsg(() => Uninstall.Run(Path.Combine(lad2, AppInfo.DataFolderName), lad2, Path.Combine(lad2, AppInfo.DataFolderName), lnks, exe, Setup.ShortcutTarget, 1, 0, notAdmin),
                    "link", "uninstall: a launcher folder that is a junction refuses");
            Check(count() == before && File.Exists(sm) && File.Exists(dk) && File.Exists(Path.Combine(victim, "keep.txt")), "uninstall: refusals delete nothing");

            // Shortcuts: only ours, only at the expected paths.
            Check(Uninstall.OurShortcut(sm, lnks, exe, Setup.ShortcutTarget), "uninstall: our Start menu shortcut is ours");
            Check(!Uninstall.OurShortcut(dk, lnks, exe, Setup.ShortcutTarget), "uninstall: a shortcut of our name that starts another program isn't");
            Check(!Uninstall.OurShortcut(sm, new[] { dk }, exe, Setup.ShortcutTarget), "uninstall: a shortcut not at an expected path isn't");
            string renamed = Path.Combine(top, "Programs", "Other.lnk");
            SaveLnk(renamed, exe);
            Check(!Uninstall.OurShortcut(renamed, new[] { renamed }, exe, Setup.ShortcutTarget), "uninstall: a shortcut with another name isn't");
            // WARDEN-192: a Desktop that is a link (a synced folder) still counts; the target decides.
            string realDesk = Path.Combine(top, "SyncedDesktop"), deskLink = Path.Combine(top, "DesktopLink");
            Directory.CreateDirectory(realDesk);
            if (Junction(deskLink, realDesk))
            {
                string viaLink = Path.Combine(deskLink, AppInfo.DisplayName + ".lnk");
                SaveLnk(viaLink, exe);
                Check(Uninstall.OurShortcut(viaLink, new[] { viaLink }, exe, Setup.ShortcutTarget), "uninstall: our shortcut in a linked Desktop is ours");
                File.Delete(viaLink);   // this test's own file
            }
            else Check(false, "uninstall: couldn't make the Desktop junction");

            // S315U-2: a folder swapped for a junction between its check and the walk is never
            // walked; the stop says what was removed (S315U-5).
            string lad3 = Path.Combine(top, "Local3"), root3 = Path.Combine(lad3, AppInfo.DataFolderName);
            Directory.CreateDirectory(Path.Combine(root3, "swap"));
            File.WriteAllText(Path.Combine(root3, "swap", "f.txt"), "x");
            Action<string> swap = p =>
            {
                if (!p.EndsWith("\\swap", StringComparison.OrdinalIgnoreCase) || SelfUpdate.IsReparse(p)) return;
                Directory.Move(p, p + "-old");
                Junction(p, victim);
            };
            var rs = Uninstall.Run(root3, lad3, root3, new string[0], Path.Combine(root3, SelfUpdate.ExeName), Setup.ShortcutTarget, 1, 0, notAdmin, swap);
            Check(rs.Stopped != null && rs.Stopped.Contains("link") && File.Exists(Path.Combine(victim, "keep.txt")) && File.Exists(Path.Combine(victim, "other.exe")),
                "uninstall: a junction swapped in mid-walk stops it, and its target is untouched");
            string pm = Uninstall.PartialMessage(root3, rs);
            Check(pm.Contains("partly uninstalled") && pm.Contains(root3) && pm.Contains("No shortcut was removed"), "uninstall: the stop message says what was and wasn't removed");
            Check(!Uninstall.StillOurs(Path.Combine(root3, "swap"), AddonImport.Resolved(Path.Combine(root3, "swap-old"))), "uninstall: StillOurs refuses a folder that became a link");

            // The run: the exe is held open as the running launcher holds it.
            Uninstall.Result r;
            using (new FileStream(exe, FileMode.Open, FileAccess.Read, FileShare.None))
                r = Uninstall.Run(root, lad, root, lnks, exe, Setup.ShortcutTarget, 1, 0, notAdmin);
            Check(!File.Exists(sm) && r.ShortcutsRemoved.SequenceEqual(new[] { sm }), "uninstall: our shortcut is deleted");
            Check(File.Exists(dk) && r.ShortcutsKept.SequenceEqual(new[] { dk }) && File.Exists(renamed), "uninstall: other shortcuts are kept");
            Check(File.Exists(Path.Combine(victim, "keep.txt")) && File.Exists(Path.Combine(victim, "other.exe")), "uninstall: a junction's target is never touched");
            Check(r.Left.SequenceEqual(new[] { Path.GetFullPath(exe) }) && Directory.GetFileSystemEntries(root).SequenceEqual(new[] { exe }),
                "uninstall: everything but the running exe is gone (read-only files, the cache, the junction itself)");

            // The finish after exit: exact files, no /s, and only when it can be written safely.
            string line = Uninstall.FinishCommand(root, r.Left);
            Check(line != null && line.Contains("del /f /q \"" + Path.GetFullPath(exe) + "\"") && line.Contains("rd \"" + Path.GetFullPath(root) + "\"") &&
                !line.Contains("/s") && line.StartsWith("/d /v:off /c ", StringComparison.Ordinal), "uninstall: the finish deletes the exact files, then rd without /s");
            string sysPing = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "PING.EXE");
            Check(line.Contains("\"" + sysPing + "\" -n 3") && !System.Text.RegularExpressions.Regex.IsMatch(line, @"(^|[\s""&(])ping[ .]", System.Text.RegularExpressions.RegexOptions.IgnoreCase),
                "S315U-1: ping only by its full System32 path, never by bare name");
            Check(Uninstall.FinishCommand(root, new[] { Path.Combine(root, "a%PATH%.dll") }) == null, "uninstall: a '%' in a path: no finish, the player is told");
            Check(Uninstall.FinishCommand(root, new[] { Path.Combine(root, "webview", "y.dat") }) == null, "uninstall: something left below the top: no finish");
            // S315U-1 probe: a ping.bat where the old working folder was never runs.
            string plant = Path.Combine(Path.GetTempPath(), "ping.bat"), marker = Path.Combine(top, "planted-ran.txt");
            File.WriteAllText(plant, "@echo x> \"" + marker + "\"\r\n");
            Check(!Uninstall.StartFinish(root, r.Left, AddonImport.Resolved(victim)), "S315U-2: no finish when the folder no longer resolves to itself");
            Check(Uninstall.StartFinish(root, r.Left, r.ResolvedRoot), "uninstall: the finish starts");
            for (int i = 0; i < 40 && Directory.Exists(root); i++) System.Threading.Thread.Sleep(250);
            Check(!Directory.Exists(root) && Directory.Exists(lad) && File.Exists(Path.Combine(victim, "keep.txt")), "uninstall: after exit the folder is gone; its parent and the victim stay");
            Check(!File.Exists(marker), "S315U-1: the planted ping.bat in TEMP never ran");
            File.Delete(plant);   // this test's own file, in the test temp
        }

#if TESTRUN
        // TASK-423: --test-uninstall runs the button's uninstall on the button's scope. Each case
        // gets its own fake LocalAppData with the launcher's folder, a read-only file, a cache,
        // a junction to a victim folder, our shortcut and another program's shortcut of our name.
        static void TestUninstallTests(string tmp)
        {
            string top = Path.Combine(tmp, "tuninst");
            Func<string, Uninstall.Scope> make = name =>
            {
                string home = Path.Combine(top, name), lad = Path.Combine(home, "Local"), root = Path.Combine(lad, AppInfo.DataFolderName);
                string victim = Path.Combine(home, "victim");
                Directory.CreateDirectory(Path.Combine(root, "art"));
                Directory.CreateDirectory(Path.Combine(root, "webview", "x"));
                Directory.CreateDirectory(victim);
                File.WriteAllText(Path.Combine(root, SelfUpdate.ExeName), "x");
                File.WriteAllText(Path.Combine(root, "launcher.json"), "{}");
                File.WriteAllText(Path.Combine(root, "art", "a.png"), "x");
                File.SetAttributes(Path.Combine(root, "art", "a.png"), FileAttributes.ReadOnly);
                File.WriteAllText(Path.Combine(root, "webview", "x", "y.dat"), "x");
                File.WriteAllText(Path.Combine(victim, "keep.txt"), "keep");
                File.WriteAllText(Path.Combine(victim, "other.exe"), "x");
                Check(Junction(Path.Combine(root, "linkdir"), victim), "test-uninstall: the junction for " + name + " was made");
                string sm = Path.Combine(home, "Programs", AppInfo.DisplayName + ".lnk"), dk = Path.Combine(home, "Desktop", AppInfo.DisplayName + ".lnk");
                Directory.CreateDirectory(Path.GetDirectoryName(sm));
                Directory.CreateDirectory(Path.GetDirectoryName(dk));
                SaveLnk(sm, Path.Combine(root, SelfUpdate.ExeName));
                SaveLnk(dk, Path.Combine(victim, "other.exe"));
                return new Uninstall.Scope { Root = root, LocalAppData = lad, Shortcuts = new[] { sm, dk }, TargetOf = Setup.ShortcutTarget };
            };
            // Everything under a case's folder, relative, never walking into a link.
            Func<Uninstall.Scope, string> listing = sc =>
            {
                string home = Path.GetDirectoryName(Path.GetDirectoryName(sc.Root));
                var all = new List<string>();
                var todo = new Stack<string>(new[] { home });
                while (todo.Count > 0)
                {
                    string d = todo.Pop();
                    foreach (var e in Directory.EnumerateFileSystemEntries(d))
                    {
                        var at = File.GetAttributes(e);
                        all.Add(e.Substring(home.Length) + ((at & FileAttributes.ReparsePoint) != 0 ? " (link)" : ""));
                        if ((at & FileAttributes.Directory) != 0 && (at & FileAttributes.ReparsePoint) == 0) todo.Push(e);
                    }
                }
                all.Sort(StringComparer.Ordinal);
                return string.Join("\n", all);
            };
            Func<bool> notAdmin = () => false;
            var finishes = new List<string>();
            Func<string, IList<string>, string, bool> fakeFinish = (fr, fl, fres) => { finishes.Add(fr + "|" + string.Join(",", fl) + "|" + fres); return true; };
            int code;
            string line;

            foreach (var f in new[] { TestRun.InstallFlag, TestRun.RemoveFlag, TestRun.RallyFlag, TestRun.UninstallFlag })
                Check(TestRun.Wants(new[] { f, "x" }), "test-uninstall: Wants takes " + f);
            Check(!TestRun.Wants(new[] { "--test-uninstall-now", "x" }) && !TestRun.Wants(new[] { "x", TestRun.UninstallFlag }), "test-uninstall: only the exact flag, first");

            // Without the gate argument naming the folder, it refuses and deletes nothing.
            var c = make("refuse");
            string before = listing(c);
            string lad0 = c.LocalAppData;
            foreach (var bad in new[] { "", "yes", AppInfo.DataFolderName, lad0, lad0 + "\\", Path.Combine(lad0, AppInfo.DataFolderName + "2"), Path.Combine(c.Root, "art"),
                Path.GetPathRoot(c.Root), Path.Combine(Path.GetDirectoryName(lad0), "Other", AppInfo.DataFolderName) })
            {
                line = TestRun.UninstallLauncher(bad, c, c.Root, notAdmin, fakeFinish, out code);
                Check(code == TestRun.Failed && line.StartsWith("refused: ", StringComparison.Ordinal), "test-uninstall: refuses the argument '" + bad + "'");
            }
            Check(listing(c) == before && finishes.Count == 0, "test-uninstall: refusals delete nothing and start no finish");
            // The button's own refusals hold too: elevated, or not the installed launcher running.
            ThrowsMsg(() => TestRun.UninstallLauncher(c.Root, c, c.Root, () => true, fakeFinish, out code), "administrator", "test-uninstall: an elevated launcher refuses");
            ThrowsMsg(() => TestRun.UninstallLauncher(c.Root, c, Path.Combine(top, "refuse"), notAdmin, fakeFinish, out code), "Only the installed launcher",
                "test-uninstall: a launcher running from another folder refuses");
            Check(listing(c) == before && finishes.Count == 0, "test-uninstall: the button's refusals delete nothing");

            // Same scope as the button: the button's call on one copy, the flag on a twin; the exe
            // is held open as the running launcher holds it, so both leave it for the finish.
            var a = make("button");
            var b = make("flag");
            Check(listing(a) == listing(b), "test-uninstall: the two copies start the same");
            Uninstall.Result ra;
            using (new FileStream(a.Exe, FileMode.Open, FileAccess.Read, FileShare.None))
                ra = Uninstall.Installed(a, a.Root, notAdmin);
            using (new FileStream(b.Exe, FileMode.Open, FileAccess.Read, FileShare.None))
                line = TestRun.UninstallLauncher(b.Root.ToUpperInvariant() + "\\", b, b.Root, notAdmin, fakeFinish, out code);
            Check(ra.Stopped == null && listing(a) == listing(b), "test-uninstall: deletes exactly what the button deletes");
            Check(File.Exists(Path.Combine(Path.GetDirectoryName(Path.GetDirectoryName(b.Root)), "victim", "keep.txt")) && File.Exists(b.Shortcuts[1]) && !File.Exists(b.Shortcuts[0]),
                "test-uninstall: the junction's target and another program's shortcut stay; ours goes");
            Check(code == TestRun.Ok && line == "ok deleted=" + ra.Deleted + " left=1 shortcuts_removed=1 shortcuts_kept=1 finish=started " + b.Root,
                "test-uninstall: the result line (" + line + ")");
            Check(finishes.Count == 1 && finishes[0] == b.Root + "|" + Path.GetFullPath(b.Exe) + "|" + AddonImport.Resolved(b.Root) && Uninstall.Finishing(a.Root, ra),
                "test-uninstall: the button's finish, on what is left");

            // Nothing left: no finish, as the button. A finish that can't start: not ok.
            var n = make("nothing");
            finishes.Clear();
            line = TestRun.UninstallLauncher(n.Root, n, n.Root, notAdmin, fakeFinish, out code);
            Check(code == TestRun.Ok && line.Contains(" left=0 ") && line.Contains(" finish=none ") && finishes.Count == 0 && Directory.GetFileSystemEntries(n.Root).Length == 0,
                "test-uninstall: nothing left, no finish");
            var p = make("nofinish");
            using (new FileStream(p.Exe, FileMode.Open, FileAccess.Read, FileShare.None))
                line = TestRun.UninstallLauncher(p.Root, p, p.Root, notAdmin, (fr, fl, fres) => false, out code);
            Check(code == TestRun.Failed && line.StartsWith("partial ", StringComparison.Ordinal) && line.Contains(" finish=not_started "), "test-uninstall: a finish that can't start is reported");
        }
#endif

        static object Shell() { return Activator.CreateInstance(Type.GetTypeFromProgID("WScript.Shell")); }

        static void SaveLnk(string path, string target)
        {
            object sh = Shell();
            object l = sh.GetType().InvokeMember("CreateShortcut", BindingFlags.InvokeMethod, null, sh, new object[] { path });
            l.GetType().InvokeMember("TargetPath", BindingFlags.SetProperty, null, l, new object[] { target });
            l.GetType().InvokeMember("Save", BindingFlags.InvokeMethod, null, l, null);
        }

        static string LnkTarget(string path)
        {
            if (!File.Exists(path)) return null;
            object sh = Shell();
            object l = sh.GetType().InvokeMember("CreateShortcut", BindingFlags.InvokeMethod, null, sh, new object[] { path });
            return l.GetType().InvokeMember("TargetPath", BindingFlags.GetProperty, null, l, null) as string;
        }
    }
}
