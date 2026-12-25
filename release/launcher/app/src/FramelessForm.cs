// A window with no Windows title bar (TASK-283, TASK-294). WndProc drops the caption and
// keeps the system's left, right and bottom frame, so the taskbar, Aero Snap, Win+arrows,
// the edges and the shadow stay the system's own. MainForm builds on it; no WebView2 type
// is used here, so the self tests can open one.
using System;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace CoopLauncher
{
    internal class FramelessForm : Form
    {
        const int WM_NCCALCSIZE = 0x0083, WM_WINDOWPOSCHANGED = 0x0047;
        bool _inPosChanged;               // inside WinForms' WM_WINDOWPOSCHANGED handling (TASK-294)
        const int DWMWA_USE_IMMERSIVE_DARK_MODE = 20, DWMWA_WINDOW_CORNER_PREFERENCE = 33, DWMWCP_ROUND = 2;

        [StructLayout(LayoutKind.Sequential)]
        struct RECT { public int Left, Top, Right, Bottom; }

        [DllImport("user32.dll")] static extern bool IsZoomed(IntPtr hWnd);
        [DllImport("user32.dll")] static extern bool AdjustWindowRectEx(ref RECT rect, int style, bool menu, int exStyle);
        [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr hWnd, int attr, ref int value, int size);

        const uint ABM_GETSTATE = 4, ABM_GETAUTOHIDEBAREX = 11, ABS_AUTOHIDE = 1, MONITOR_DEFAULTTONEAREST = 2;
        [StructLayout(LayoutKind.Sequential)]
        struct APPBARDATA { public int cbSize; public IntPtr hWnd; public uint uCallbackMessage; public uint uEdge; public RECT rc; public IntPtr lParam; }
        [StructLayout(LayoutKind.Sequential)]
        struct MONITORINFO { public int cbSize; public RECT rcMonitor, rcWork; public uint dwFlags; }
        [DllImport("shell32.dll")] static extern UIntPtr SHAppBarMessage(uint msg, ref APPBARDATA data);
        [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr hWnd, uint flags);
        [DllImport("user32.dll")] static extern bool GetMonitorInfo(IntPtr monitor, ref MONITORINFO info);

        // The edges of this window's monitor that have an auto-hide taskbar (none when the
        // taskbar doesn't auto-hide).
        static WindowFrame.Edges AutoHideBars(IntPtr hWnd)
        {
            var abd = new APPBARDATA { cbSize = Marshal.SizeOf(typeof(APPBARDATA)) };
            if (((uint)SHAppBarMessage(ABM_GETSTATE, ref abd) & ABS_AUTOHIDE) == 0) return WindowFrame.Edges.None;
            var mi = new MONITORINFO { cbSize = Marshal.SizeOf(typeof(MONITORINFO)) };
            if (!GetMonitorInfo(MonitorFromWindow(hWnd, MONITOR_DEFAULTTONEAREST), ref mi)) return WindowFrame.Edges.None;
            var bars = WindowFrame.Edges.None;
            var edges = new[] { WindowFrame.Edges.Left, WindowFrame.Edges.Top, WindowFrame.Edges.Right, WindowFrame.Edges.Bottom };
            for (uint edge = 0; edge < 4; edge++)   // ABE_LEFT, ABE_TOP, ABE_RIGHT, ABE_BOTTOM
            {
                var q = new APPBARDATA { cbSize = abd.cbSize, uEdge = edge, rc = mi.rcMonitor };
                if (SHAppBarMessage(ABM_GETAUTOHIDEBAREX, ref q) != UIntPtr.Zero) bars |= edges[edge];
            }
            return bars;
        }

        // No caption: the client starts at the window's top.
        protected override void WndProc(ref Message m)
        {
            if (m.Msg == WM_NCCALCSIZE && m.WParam != IntPtr.Zero)
            {
                var win = (RECT)Marshal.PtrToStructure(m.LParam, typeof(RECT));
                base.WndProc(ref m);
                var client = (RECT)Marshal.PtrToStructure(m.LParam, typeof(RECT));
                bool zoomed = IsZoomed(m.HWnd);
                client.Top = WindowFrame.ClientTop(win.Top, win.Left, client.Left, zoomed);
                if (zoomed) WindowFrame.InsetForAutoHide(ref client.Left, ref client.Top, ref client.Right, ref client.Bottom, AutoHideBars(m.HWnd));
                Marshal.StructureToPtr(client, m.LParam, false);
                return;
            }
            if (m.Msg == WM_WINDOWPOSCHANGED)
            {
                _inPosChanged = true;
                try { base.WndProc(ref m); }
                finally { _inPosChanged = false; }
                return;
            }
            base.WndProc(ref m);
        }

        // On a restore from maximized or minimized, the system has already put the window back
        // at its own normal position and size. WinForms then sets the bounds again, in its
        // WM_WINDOWPOSCHANGED handling (Form.RestoreWindowBoundsIfNecessary), from the client
        // size it saved, converted with a caption this window doesn't have: every restore grew
        // by the caption height, 31 px (TASK-294). Keep the system's bounds. So no Resize or
        // Move handler on this form may set its bounds; none in the launcher does.
        protected override void SetBoundsCore(int x, int y, int width, int height, BoundsSpecified specified)
        {
            if (_inPosChanged && WindowState == FormWindowState.Normal) return;
            base.SetBoundsCore(x, y, width, height, specified);
        }

        // ClientSize sets the window's size from here: the base sizes for a caption this window
        // doesn't have.
        protected override void SetClientSizeCore(int x, int y)
        {
            Size = SizeFromClientSize(new Size(x, y));
        }

        // The window size for a client size: the base's, less the caption and top frame.
        protected override Size SizeFromClientSize(Size clientSize)
        {
            var s = base.SizeFromClientSize(clientSize);
            var cp = CreateParams;
            var r = new RECT();
            AdjustWindowRectEx(ref r, cp.Style, false, cp.ExStyle);
            return new Size(s.Width, WindowFrame.HeightWithoutCaption(s.Height, r.Top));
        }

        // Centre again once the real size is set. MainForm's constructor creates the handle early
        // (CreateGraphics), while the form still has WinForms' default 300x300, so CenterScreen
        // centred that size and the full window grew down and right of centre (TASK-294 review).
        protected override void OnLoad(EventArgs e)
        {
            base.OnLoad(e);
            if (StartPosition == FormStartPosition.CenterScreen) CenterToScreen();
        }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            // Windows 11: rounded corners and a dark edge. Windows 10 keeps its square corners.
            int round = DWMWCP_ROUND, dark = 1;
            DwmSetWindowAttribute(Handle, DWMWA_WINDOW_CORNER_PREFERENCE, ref round, sizeof(int));
            DwmSetWindowAttribute(Handle, DWMWA_USE_IMMERSIVE_DARK_MODE, ref dark, sizeof(int));
        }
    }
}
