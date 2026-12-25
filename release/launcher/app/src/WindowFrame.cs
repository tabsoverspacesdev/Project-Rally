// The launcher window has no Windows title bar (TASK-283). The page draws its own bar and
// asks for window actions by name through the "win" command; nothing else is accepted.
// MainForm does the actions. This file holds the parts the self tests can check.
using System;
using System.Collections.Generic;
using System.Drawing;

namespace CoopLauncher
{
    internal static class WindowFrame
    {
        // Hit-test codes for WM_NCLBUTTONDOWN: the system's own move and size loops.
        public const int HTCAPTION = 2, HTTOP = 12, HTTOPLEFT = 13, HTTOPRIGHT = 14;

        public enum Op { None, Drag, Top, TopLeft, TopRight, Minimize, Maximize, Close }

        static readonly Dictionary<string, Op> Ops = new Dictionary<string, Op>(StringComparer.Ordinal)
        {
            { "drag", Op.Drag }, { "top", Op.Top }, { "topleft", Op.TopLeft }, { "topright", Op.TopRight },
            { "min", Op.Minimize }, { "max", Op.Maximize }, { "close", Op.Close },
        };

        // The page sends exactly { op: "<name>" }. A missing, unknown or non-string op, or any
        // other key, is None.
        public static Op Parse(IDictionary<string, object> args)
        {
            object o;
            Op op;
            if (args == null || args.Count != 1 || !args.TryGetValue("op", out o)) return Op.None;
            string s = o as string;
            return s != null && Ops.TryGetValue(s, out op) ? op : Op.None;
        }

        // The hit-test code that starts the system loop for a drag or top-edge op, else 0.
        public static int HitFor(Op op)
        {
            switch (op)
            {
                case Op.Drag: return HTCAPTION;
                case Op.Top: return HTTOP;
                case Op.TopLeft: return HTTOPLEFT;
                case Op.TopRight: return HTTOPRIGHT;
                default: return 0;
            }
        }

        // Client top for WM_NCCALCSIZE. The system keeps its left, right and bottom frame (the
        // resize edges, snap and shadow); the caption goes, so the client starts at the window's
        // top. A maximized window hangs its frame off the screen on every side, so there the top
        // moves down by the frame's width (how far the system moved the left edge in).
        public static int ClientTop(int windowTop, int windowLeft, int clientLeft, bool maximized)
        {
            return windowTop + (maximized ? clientLeft - windowLeft : 0);
        }

        // A window height from WinForms' client-to-window size, without the caption and top frame
        // that it adds (adjustedTop is AdjustWindowRectEx's top for an empty rect, at most 0).
        public static int HeightWithoutCaption(int baseHeight, int adjustedTop)
        {
            return baseHeight + adjustedTop;
        }

        [Flags]
        public enum Edges { None = 0, Left = 1, Top = 2, Right = 4, Bottom = 8 }
        public const int AutoHideInset = 2;

        // A maximized window whose client covers the whole monitor counts as full screen, and an
        // auto-hide taskbar then won't slide up over it. Move the client in by 2 px on each edge
        // that has an auto-hide bar (as Chromium and Windows Terminal do).
        public static void InsetForAutoHide(ref int left, ref int top, ref int right, ref int bottom, Edges bars)
        {
            if ((bars & Edges.Left) != 0) left += AutoHideInset;
            if ((bars & Edges.Top) != 0) top += AutoHideInset;
            if ((bars & Edges.Right) != 0) right -= AutoHideInset;
            if ((bars & Edges.Bottom) != 0) bottom -= AutoHideInset;
        }

        // A second press on the bar within the system's double-click time and size.
        public static bool IsDoubleClick(int lastTick, Point lastAt, int nowTick, Point at, int doubleClickMs, Size doubleClickSize)
        {
            int dt = unchecked(nowTick - lastTick);
            return dt >= 0 && dt <= doubleClickMs
                && Math.Abs(at.X - lastAt.X) <= doubleClickSize.Width / 2
                && Math.Abs(at.Y - lastAt.Y) <= doubleClickSize.Height / 2;
        }

        // A screen point packed as WM_NCLBUTTONDOWN's lParam (signed 16-bit x and y).
        public static IntPtr PointLParam(Point p)
        {
            return (IntPtr)(((p.Y & 0xFFFF) << 16) | (p.X & 0xFFFF));
        }
    }
}
