// The launcher window: a WinForms window hosting a WebView2 controller (the SDK's
// Core DLL only) that shows the pages in ui/. The page and the launcher talk only
// through postMessage. There is no local web server, no host objects, and the view
// can't leave the launcher's own pages.
// The window has no Windows title bar (TASK-283): FramelessForm drops the caption and keeps
// the system's left, right and bottom frame, and the page draws its own bar (WindowFrame.cs).
using System;
using System.Collections.Generic;
using System.Drawing;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using Microsoft.Web.WebView2.Core;

namespace CoopLauncher
{
    internal sealed class MainForm : FramelessForm
    {
        const string UiHost = "ui.launcher.example";
        const string UiOrigin = "https://" + UiHost + "/";
        const int MaxMessageChars = 256 * 1024;
        const int StageW = 1280, StageH = 720;

        readonly bool _dev;
        readonly Launcher _launcher;
        readonly string _page, _shot;   // test aids: start page (URL hash) and screenshot-then-exit path
        readonly JavaScriptSerializer _json = new JavaScriptSerializer { MaxJsonLength = 64 * 1024 * 1024 };
        CoreWebView2Controller _controller;
        CoreWebView2Environment _env;
        const int MaxFontBytes = 2 * 1024 * 1024;
        int _pressTick = Environment.TickCount - 100000;   // the last press on the page's title bar
        Point _pressAt;
        bool _inLoop, _closeAfterLoop;    // the system move or size loop is running (S283-2)
        bool? _sentMax;                   // the maximized state the page last heard

        public MainForm(bool dev, Launcher launcher, string page, string shot, Size? size)
        {
            _dev = dev;
            _launcher = launcher;
            // After an update is handed to the staged launcher, this window closes.
            _launcher.OnRestart = () => BeginInvoke((Action)Close);
            // TASK-648: when the world map build ends, Home gets the new world state (no restart).
            // TASK-683: the worker may end before or after the window closes (UiPost: nothing then).
            _launcher.OnWorld = w => UiPost.Try(this, () => SendWorld(w));
            _page = page;
            _shot = shot;
            Text = AppInfo.DisplayName;
            // The taskbar and Alt+Tab icon: the exe's own (build.ps1 -win32icon, the rally pennant).
            try { Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch (Exception) { }
            BackColor = Color.FromArgb(18, 13, 8);
            StartPosition = FormStartPosition.CenterScreen;
            // The minimum is set before the handle exists: once it does, Form.MinimumSize moves the
            // window by SetWindowPos with no SWP_NOACTIVATE, which activates the hidden form and hands
            // this process the foreground (every hidden shot run stopped there, rel-w11). The screen's
            // DPI is the window's: GetDeviceCaps gives the system DPI on every DC.
            float s;
            using (var screen = Graphics.FromHwnd(IntPtr.Zero)) s = screen.DpiX / 96f;
            MinimumSize = new Size((int)(640 * s), (int)(400 * s));
            using (CreateGraphics())   // the handle, as before (FramelessForm.OnLoad, the test exe)
            {
                // --size (testing) asks for a client size; the minimum still applies.
                ClientSize = size ?? new Size((int)(StageW * s), (int)(StageH * s));
            }
            Load += async (o, e) => await StartWebView();
            Resize += (o, e) =>
            {
                if (_controller == null) return;
                _controller.Bounds = ClientRectangle;
                SendWindowState();
            };
            Move += (o, e) => { if (_controller != null) _controller.NotifyParentWindowPositionChanged(); };
        }

        // A --shot run never takes the keyboard from whatever the owner is typing in: the window
        // shows without activation, and ShotWindow raises it above the rest without activating.
        protected override bool ShowWithoutActivation { get { return _shot != null; } }
#if RIG_SHOTS
        // TASK-671 (f), the test exe's shot run only (tests/RigShots.cs; never in a player exe):
        // the window is never shown, so Load never runs and the page starts here; a start failure
        // is kept here instead of a message box; only the commands RigAllow passes reach the
        // launcher (the reads Home makes at load), every other one is refused.
        internal Func<string, bool> RigAllow;
        internal string RigStartError;
        internal CoreWebView2Controller RigController { get { return _controller; } }
        // WebView2 makes the controller with a hidden parent not visible: the page is then
        // "hidden", never draws and gives no picture (exit 6, rel-w11). Only the browser's own
        // child window is marked visible; the form stays hidden (RigShown checks before every picture).
        internal async Task RigStart()
        {
            await StartWebView();
            if (_controller != null) _controller.IsVisible = true;
        }
#endif

        const int WM_NCLBUTTONDOWN = 0x00A1;
        [DllImport("user32.dll")] static extern bool ReleaseCapture();
        [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, IntPtr lParam);

        // The page's title bar, after the message handler has returned: a move or size loop
        // must not run inside a WebView2 event (as LocateFlow).
        void WindowAction(WindowFrame.Op op)
        {
            // The system loop below still runs posted messages, this one included: start no
            // second loop inside it, and close only once it has returned (S283-2).
            if (_inLoop)
            {
                if (op == WindowFrame.Op.Close) _closeAfterLoop = true;
                return;
            }
            switch (op)
            {
                case WindowFrame.Op.Minimize: WindowState = FormWindowState.Minimized; return;
                case WindowFrame.Op.Maximize: ToggleMaximize(); return;
                case WindowFrame.Op.Close: Close(); return;
            }
            Point at = Cursor.Position;
            if (op == WindowFrame.Op.Drag)
            {
                int now = Environment.TickCount;
                if (WindowFrame.IsDoubleClick(_pressTick, _pressAt, now, at, SystemInformation.DoubleClickTime, SystemInformation.DoubleClickSize))
                {
                    _pressTick = now - SystemInformation.DoubleClickTime - 1;
                    ToggleMaximize();
                    return;
                }
                _pressTick = now;
                _pressAt = at;
            }
            else if (WindowState != FormWindowState.Normal) return;
            // The press may be over by now; a loop started without the left button would follow
            // the mouse (S283-1).
            if ((MouseButtons & MouseButtons.Left) == 0) return;
            _inLoop = true;
            try
            {
                ReleaseCapture();
                SendMessage(Handle, WM_NCLBUTTONDOWN, (IntPtr)WindowFrame.HitFor(op), WindowFrame.PointLParam(at));
            }
            finally { _inLoop = false; }
            if (_closeAfterLoop) BeginInvoke((Action)Close);
        }

        void ToggleMaximize()
        {
            WindowState = WindowState == FormWindowState.Maximized ? FormWindowState.Normal : FormWindowState.Maximized;
        }

        // Tells the page whether the window is maximized (its button shows Restore then).
        void SendWindowState()
        {
            if (_controller == null || WindowState == FormWindowState.Minimized) return;
            bool max = WindowState == FormWindowState.Maximized;
            if (_sentMax == max) return;
            _sentMax = max;
            var w = new Dictionary<string, object> { { "max", max } };
            _controller.CoreWebView2.PostWebMessageAsJson(_json.Serialize(new Dictionary<string, object> { { "win", w } }));
        }

        void SendWorld(Dictionary<string, object> w)
        {
            if (_controller == null || IsDisposed) return;
            _controller.CoreWebView2.PostWebMessageAsJson(_json.Serialize(new Dictionary<string, object> { { "world", w } }));
        }

        async Task StartWebView()
        {
            try
            {
                // The exe's folder is off the DLL search path (Program.Main, S197-8): name it
                // for the loader, before anything loads it.
#if RIG_SHOTS
                if (AppInfo.RigShotsAppDir != null) CoreWebView2Environment.SetLoaderDllFolderPath(AppInfo.RigShotsAppDir); else
#endif
                CoreWebView2Environment.SetLoaderDllFolderPath(AppDomain.CurrentDomain.BaseDirectory);
                CoreWebView2Environment.GetAvailableBrowserVersionString();
            }
            catch (WebView2RuntimeNotFoundException)
            {
#if RIG_SHOTS
                if (RigAllow != null) { RigStartError = "no WebView2 runtime"; return; }
#endif
                MessageBox.Show(this,
                    "This launcher needs the Microsoft Edge WebView2 Runtime, which comes with Windows 11 and recent Windows 10.\n\n" +
                    "Install it from Microsoft (search for \"WebView2 Runtime\"), then start the launcher again.",
                    Text, MessageBoxButtons.OK, MessageBoxIcon.Information);
                Close();
                return;
            }
            try
            {
                Directory.CreateDirectory(AppInfo.WebViewDir);
                Directory.CreateDirectory(AppInfo.ArtDir);
                var env = await CoreWebView2Environment.CreateAsync(null, AppInfo.WebViewDir, null);
                _env = env;
                _controller = await env.CreateCoreWebView2ControllerAsync(Handle);
                _controller.DefaultBackgroundColor = BackColor;
                _controller.Bounds = ClientRectangle;
                var wv = _controller.CoreWebView2;
                var st = wv.Settings;
                st.AreHostObjectsAllowed = false;
                st.IsWebMessageEnabled = true;
                st.AreDevToolsEnabled = _dev;
                st.AreDefaultContextMenusEnabled = _dev;
                st.AreBrowserAcceleratorKeysEnabled = _dev;
                st.IsStatusBarEnabled = false;
                st.IsZoomControlEnabled = false;
                st.IsPasswordAutosaveEnabled = false;
                st.IsGeneralAutofillEnabled = false;

                wv.SetVirtualHostNameToFolderMapping(UiHost, AppInfo.UiDir, CoreWebView2HostResourceAccessKind.Deny);
                wv.SetVirtualHostNameToFolderMapping(Launcher.ArtHost, AppInfo.ArtDir, CoreWebView2HostResourceAccessKind.DenyCors);
                // @font-face loads are CORS fetches, which the DenyCors art host refuses.
                // The font host has no folder behind it: OnFontRequest answers it.
                wv.AddWebResourceRequestedFilter("https://" + Launcher.FontHost + "/*", CoreWebView2WebResourceContext.All);
                wv.WebResourceRequested += OnFontRequest;
                wv.NavigationStarting += (o, e) =>
                {
                    if (!e.Uri.StartsWith(UiOrigin, StringComparison.Ordinal)) e.Cancel = true;
                };
                wv.FrameNavigationStarting += (o, e) => { e.Cancel = true; };
                wv.NewWindowRequested += (o, e) => { e.Handled = true; };
                wv.DownloadStarting += (o, e) => { e.Cancel = true; };
                wv.PermissionRequested += (o, e) => { e.State = CoreWebView2PermissionState.Deny; };
                wv.WebMessageReceived += OnMessage;
                wv.NavigationCompleted += (o, e) => { _sentMax = null; SendWindowState(); };
                if (_shot != null) wv.NavigationCompleted += async (o, e) => await Screenshot();
                wv.Navigate(UiOrigin + "index.html" + (_page != null ? "#" + Uri.EscapeUriString(_page) : ""));
            }
            catch (Exception ex)
            {
                Log.Info("webview start failed: " + ex);
#if RIG_SHOTS
                if (RigAllow != null) { RigStartError = ex.GetType().Name; return; }
#endif
                MessageBox.Show(this, "The launcher window could not start:\n" + ex.Message, Text, MessageBoxButtons.OK, MessageBoxIcon.Error);
                Close();
            }
        }

        // Only GET, only a URL the launcher built itself (Launcher.FontFileFor), with CORS
        // for the page's own origin only. Anything else on the font host is a 404.
        void OnFontRequest(object sender, CoreWebView2WebResourceRequestedEventArgs e)
        {
            const string cors = "Access-Control-Allow-Origin: https://" + UiHost;
            string file = e.Request.Method == "GET" ? _launcher.FontFileFor(e.Request.Uri) : null;
            byte[] data = null;
            try
            {
                if (file != null && File.Exists(file) && new FileInfo(file).Length <= MaxFontBytes) data = File.ReadAllBytes(file);
            }
            catch (Exception ex)
            {
                Log.Info("font not served: " + ex.Message);
            }
            e.Response = data == null
                ? _env.CreateWebResourceResponse(null, 404, "Not Found", cors)
                : _env.CreateWebResourceResponse(new MemoryStream(data), 200, "OK", "Content-Type: font/ttf\r\n" + cors + "\r\nCache-Control: no-store");
        }

        void OnMessage(object sender, CoreWebView2WebMessageReceivedEventArgs e)
        {
            if (!e.Source.StartsWith(UiOrigin, StringComparison.Ordinal)) return;
            string raw = e.WebMessageAsJson;
            if (raw == null || raw.Length > MaxMessageChars) return;
            Dictionary<string, object> msg;
            try { msg = _json.Deserialize<Dictionary<string, object>>(raw); }
            catch (Exception) { return; }
            if (msg == null) return;
            object idObj, cmdObj, argsObj;
            msg.TryGetValue("id", out idObj);
            msg.TryGetValue("cmd", out cmdObj);
            msg.TryGetValue("args", out argsObj);
            string cmd = cmdObj as string;
            var args = argsObj as IDictionary<string, object>;
            if (cmd == null) return;
#if RIG_SHOTS
            if (RigAllow != null && !RigAllow(cmd)) return;   // no reply: a refusal text would show in the page's co-op note (TASK-648 item 6)
#endif
            // The page's script runs: a launcher started by an update confirms it here.
            _launcher.PageReady();

            if (cmd == "win")
            {
                var op = WindowFrame.Parse(args);
                if (op == WindowFrame.Op.None) { Reply(idObj, false, null, "Unknown window command."); return; }
                Reply(idObj, true, null, null);
                BeginInvoke((Action)(() => WindowAction(op)));
                return;
            }

            if (cmd == "locate")
            {
                LocateFlow.Start(
                    a => BeginInvoke(a),
                    PickFolder,
                    () => Reply(idObj, true, null, null),
                    folder => Run(idObj, () => _launcher.Locate(folder)));
                return;
            }
            if (cmd == "addons_import")
            {
                // TASK-314 CM2.1: the path comes only from the native dialog, opened after this
                // handler returns (as for locate). The page sends the mode, never a path.
                object modeObj = null;
                if (args != null) args.TryGetValue("mode", out modeObj);
                string mode = modeObj as string;
                // Coming soon in 1.0: refused before the file picker opens.
                string soon = Launcher.AddonsSoonRefusal(cmd, args);
                if (soon != null) { Reply(idObj, false, null, soon); return; }
                if (mode != "file" && mode != "folder" && mode != "scripts") { Reply(idObj, false, null, "Unknown import."); return; }
                LocateFlow.Start(
                    a => BeginInvoke(a),
                    () => { var p = PickMod(mode); return p == null ? null : string.Join("\n", p); },
                    () => Reply(idObj, true, null, null),
                    picked => Run(idObj, () => _launcher.AddonsImport("kr1", mode, picked.Split('\n'))));
                return;
            }
            if (cmd == "launcher_uninstall")
            {
                // TASK-315 c: the yes is a native dialog, so the page alone can't uninstall.
                BeginInvoke((Action)(() => ConfirmUninstall(idObj)));
                return;
            }
            if (BusyCommands.Contains(cmd))
            {
                _busyWork++;
                Run(idObj, () => _launcher.Handle(cmd, args), () => _busyWork--);
                return;
            }
            Run(idObj, () => _launcher.Handle(cmd, args));
        }

        // Set when the player said yes; Program runs the uninstall once the window is gone.
        public bool UninstallAsked { get; private set; }
        bool _confirmingUninstall;   // S315U-4: one confirm at a time
        int _busyWork;               // S315U-6: update or co-op requests still running (UI thread only)
        int _uninstallDeclines;      // S315U-9
        DateTime _lastUninstallNo;
        static readonly HashSet<string> BusyCommands = new HashSet<string> { "update_apply", "coop_reapply", "mod_install", "mod_update", "mod_remove" };

        void ConfirmUninstall(object id)
        {
            if (IsDisposed || UninstallAsked) return;
            if (_confirmingUninstall) { Reply(id, true, new Dictionary<string, object> { { "uninstalling", false } }, null); return; }
            string why = Uninstall.AskProblem(Uninstall.IsElevated(), _busyWork > 0, _uninstallDeclines, _lastUninstallNo, DateTime.UtcNow,
                Uninstall.ByHand(AppInfo.DataDir, Uninstall.ShortcutPaths()));
            if (why != null)
            {
                _confirmingUninstall = true;
                try { if (why.Contains("administrator")) MessageBox.Show(this, why, AppInfo.DisplayName, MessageBoxButtons.OK, MessageBoxIcon.Warning); }
                finally { _confirmingUninstall = false; }
                Reply(id, false, null, why);
                return;
            }
            _confirmingUninstall = true;
            try { AskUninstall(id); }
            finally { _confirmingUninstall = false; }
        }

        void AskUninstall(object id)
        {
            var coop = _launcher.CoopInstalledTitles();
            string text = "Uninstall " + AppInfo.DisplayName + "?\n\nThis deletes:\n  " + AppInfo.DataDir +
                "\n  (the launcher, its settings and its art cache)\n  its Start menu and desktop shortcuts\n\n" +
                (coop.Count > 0
                    ? "Co-op is still installed in " + string.Join(", ", coop) + ". To remove it too, choose No, then Remove in Settings, Rally first. Uninstalling the launcher leaves co-op in the game."
                    : "Your games and their saves are not touched.");
            var answer = MessageBox.Show(this, text, AppInfo.DisplayName, MessageBoxButtons.YesNo, MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2);
            if (answer != DialogResult.Yes) { _uninstallDeclines++; _lastUninstallNo = DateTime.UtcNow; Reply(id, true, new Dictionary<string, object> { { "uninstalling", false } }, null); return; }
            // WARDEN-195: the box pumps page messages, so work may have started while it was open.
            // Checked again after the yes; not counted as a No.
            string busyNow = Uninstall.YesProblem(_busyWork > 0);
            if (busyNow != null)
            {
                MessageBox.Show(this, busyNow, AppInfo.DisplayName, MessageBoxButtons.OK, MessageBoxIcon.Information);
                Reply(id, false, null, busyNow);
                return;
            }
            UninstallAsked = true;
            Reply(id, true, new Dictionary<string, object> { { "uninstalling", true } }, null);
            Close();
        }

        // The native pickers for "Add a mod". No thumbnails or link following asked for; the
        // files are only read later, as bytes.
        string[] PickMod(string mode)
        {
            if (mode == "folder")
            {
                using (var dlg = new FolderBrowserDialog())
                {
                    dlg.Description = "Choose the mod's folder.";
                    dlg.ShowNewFolderButton = false;
                    return dlg.ShowDialog(this) == DialogResult.OK ? new[] { dlg.SelectedPath } : null;
                }
            }
            using (var dlg = new OpenFileDialog())
            {
                dlg.DereferenceLinks = false;
                dlg.CheckFileExists = true;
                dlg.Multiselect = mode == "scripts";
                dlg.Title = mode == "scripts" ? "Choose the mod's script files" : "Choose the mod you downloaded";
                dlg.Filter = mode == "scripts" ? "Lua scripts (*.lua)|*.lua" : "Mods (*.exe;*.zip;*.love)|*.exe;*.zip;*.love";
                return dlg.ShowDialog(this) == DialogResult.OK ? dlg.FileNames : null;
            }
        }

        void Run(object id, Func<object> work, Action done = null)
        {
            Task.Run(work).ContinueWith(t =>
            {
                if (done != null) done();
                if (t.IsFaulted)
                {
                    var ex = t.Exception.GetBaseException();
                    if (!(ex is ArgumentException || ex is InvalidOperationException || ex is IOException || ex is FormatException || ex is UnauthorizedAccessException))
                        Log.Info("request failed: " + ex);
                    Reply(id, false, null, ex.Message);
                }
                else
                {
                    Reply(id, true, t.Result, null);
                }
            }, TaskScheduler.FromCurrentSynchronizationContext());
        }

        void Reply(object id, bool ok, object result, string error)
        {
            if (_controller == null) return;
            var o = new Dictionary<string, object> { { "id", id }, { "ok", ok } };
            if (ok) o["result"] = result;
            else o["error"] = error;
            _controller.CoreWebView2.PostWebMessageAsJson(_json.Serialize(o));
        }

        async Task Screenshot()
        {
            await Task.Delay(ShotDelayMs);
            using (var fs = File.Create(_shot))
                await _controller.CoreWebView2.CapturePreviewAsync(CoreWebView2CapturePreviewImageFormat.Png, fs);
            // A locked screen has no desktop to copy; the shot run must still end.
            try { await ShotWindow(Path.ChangeExtension(_shot, ".window.png")); }
            catch (Exception ex) { Log.Info("window shot failed: " + ex.Message); }
            Close();
        }

        // The window as it shows on screen, so its corners and edges can be checked (TASK-283).
        // The page picture above has no window around it. A plain grey backdrop goes behind the
        // window first, so no other window or desktop shows in the margin (S283-4).
        async Task ShotWindow(string path)
        {
            var r = Rectangle.Inflate(Bounds, 16, 16);
            using (var back = new QuietForm())
            {
                back.FormBorderStyle = FormBorderStyle.None;
                back.ShowInTaskbar = false;
                back.StartPosition = FormStartPosition.Manual;
                back.BackColor = Color.FromArgb(128, 128, 128);
                back.TopMost = true;
                back.Bounds = r;
                back.Show();
                back.Bounds = r;
                SetWindowPos(Handle, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOSIZE | SWP_NOMOVE | SWP_NOACTIVATE);
                await Task.Delay(500);
                using (var bmp = new Bitmap(r.Width, r.Height))
                {
                    using (var g = Graphics.FromImage(bmp)) g.CopyFromScreen(r.Location, Point.Empty, r.Size);
                    bmp.Save(path, System.Drawing.Imaging.ImageFormat.Png);
                }
            }
        }
        const int ShotDelayMs = 3500;

        static readonly IntPtr HWND_TOPMOST = new IntPtr(-1);
        const uint SWP_NOSIZE = 0x1, SWP_NOMOVE = 0x2, SWP_NOACTIVATE = 0x10;
        [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int x, int y, int cx, int cy, uint flags);

        // The --shot backdrop: shows without taking the keyboard.
        sealed class QuietForm : Form
        {
            protected override bool ShowWithoutActivation { get { return true; } }
        }

        string PickFolder()
        {
            using (var dlg = new FolderBrowserDialog())
            {
                dlg.Description = "Choose the game's folder, the one with its .exe in it.";
                dlg.ShowNewFolderButton = false;
                return dlg.ShowDialog(this) == DialogResult.OK ? dlg.SelectedPath : null;
            }
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing && _controller != null)
            {
                _controller.Close();
                _controller = null;
            }
            base.Dispose(disposing);
        }
    }
}
