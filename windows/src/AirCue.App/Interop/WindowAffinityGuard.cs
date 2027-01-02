using System.Runtime.InteropServices;
using AirCue.Core.Domain;
using WinUI = Microsoft.UI.Xaml;

namespace AirCue.App.Interop;

/// <summary>
/// Centralizes Win32 window-affinity (<c>WDA_EXCLUDEFROMCAPTURE</c>), extended style flags,
/// PerMonitorV2 positioning, and foreground-HWND restoration helpers for AirCue.App surfaces.
/// </summary>
public static partial class WindowAffinityGuard
{
    [LibraryImport("user32.dll", EntryPoint = "MessageBoxW", StringMarshalling = StringMarshalling.Utf16)]
    private static partial int MessageBox(nint owner, string message, string title, uint flags);

    internal static bool ConfirmTask(nint owner, string message) =>
        MessageBox(owner, message, "AirCue · 确认本次任务", 0x04 | 0x30 | 0x100) == 6; // Yes/No, default No

    /// <summary>Windows 10 2004+ flag hiding the window from screen capture APIs (WGC/DXGI/GDI).</summary>
    public const uint WdaExcludeFromCapture = 0x00000011u;

    /// <summary>Fallback flag when capture exclusion is disabled (normal capturable window).</summary>
    public const uint WdaNone = 0x00000000u;

    /// <summary>Extended style index for <c>GetWindowLongPtrW</c> / <c>SetWindowLongPtrW</c>.</summary>
    public const int GwlExStyle = -20;

    /// <summary>Window style index for <c>GetWindowLongPtrW</c> / <c>SetWindowLongPtrW</c>.</summary>
    public const int GwlStyle = -16;

    /// <summary>Extended window styles used by overlays, capsules, and tool palettes.</summary>
    [Flags]
    public enum ExtendedWindowStyles : long
    {
        None = 0,
        TopMost = 0x00000008L,
        Transparent = 0x00000020L,
        ToolWindow = 0x00000080L,
        Layered = 0x00080000L,
        NoActivate = 0x08000000L,
    }

    private const uint SwpNoZOrder = 0x0004u;
    private const uint SwpNoActivate = 0x0010u;
    private const uint SwpFrameChanged = 0x0020u;
    private const uint SwpShowWindow = 0x0040u;
    private const uint SwpHideWindow = 0x0080u;
    private const nint HwndTopMost = -1;
    private const nint HwndNoTopMost = -2;
    private const uint MonitorDefaultToNearest = 2u;

    /// <summary>Extracts the underlying Win32 <c>HWND</c> for a WinUI 3 <see cref="WinUI.Window"/>.</summary>
    public static nint GetHwnd(WinUI.Window window)
    {
        ArgumentNullException.ThrowIfNull(window);
        return WinRT.Interop.WindowNative.GetWindowHandle(window);
    }

    /// <summary>
    /// Applies or clears <c>WDA_EXCLUDEFROMCAPTURE</c> on <paramref name="hwnd"/>.
    /// Returns <c>true</c> only when the OS confirmed the affinity update.
    /// </summary>
    public static bool TrySetExcludeFromCapture(nint hwnd, bool excludeFromCapture)
    {
        if (hwnd == nint.Zero)
        {
            return false;
        }

        uint affinity = excludeFromCapture ? WdaExcludeFromCapture : WdaNone;
        return SetWindowDisplayAffinity(hwnd, affinity);
    }

    /// <summary>Queries whether <paramref name="hwnd"/> currently has <c>WDA_EXCLUDEFROMCAPTURE</c> enabled.</summary>
    public static bool IsExcludedFromCapture(nint hwnd)
    {
        if (hwnd == nint.Zero || !GetWindowDisplayAffinity(hwnd, out uint affinity))
        {
            return false;
        }

        return affinity == WdaExcludeFromCapture;
    }

    /// <summary>
    /// Configures a window as a topmost, click-through, non-activating layered tool window
    /// suitable for Direct2D overlays (<see cref="AirCue.Platform.Windows.Overlay.Direct2DOverlayHost"/>).
    /// </summary>
    public static bool ApplyOverlayStyles(nint hwnd, bool clickThrough = true, bool excludeFromCapture = true)
    {
        if (hwnd == nint.Zero)
        {
            return false;
        }

        long current = GetWindowLongPtrCompat(hwnd, GwlExStyle);
        long desired = current
            | (long)ExtendedWindowStyles.Layered
            | (long)ExtendedWindowStyles.TopMost
            | (long)ExtendedWindowStyles.NoActivate
            | (long)ExtendedWindowStyles.ToolWindow;

        if (clickThrough)
        {
            desired |= (long)ExtendedWindowStyles.Transparent;
        }
        else
        {
            desired &= ~(long)ExtendedWindowStyles.Transparent;
        }

        SetWindowLongPtrCompat(hwnd, GwlExStyle, desired);
        SetWindowPos(hwnd, HwndTopMost, 0, 0, 0, 0, SwpNoActivate | SwpFrameChanged | 0x0001u | 0x0002u);

        return !excludeFromCapture || TrySetExcludeFromCapture(hwnd, true);
    }

    /// <summary>
    /// Configures floating panels/capsules as tool windows hidden from Alt+Tab and optionally non-activating.
    /// </summary>
    public static bool ApplyFloatingToolWindowStyles(
        nint hwnd,
        bool topMost = true,
        bool noActivate = false,
        bool excludeFromCapture = true)
    {
        if (hwnd == nint.Zero)
        {
            return false;
        }

        long current = GetWindowLongPtrCompat(hwnd, GwlExStyle);
        long desired = current | (long)ExtendedWindowStyles.ToolWindow;
        if (topMost)
        {
            desired |= (long)ExtendedWindowStyles.TopMost;
        }
        if (noActivate)
        {
            desired |= (long)ExtendedWindowStyles.NoActivate;
        }

        SetWindowLongPtrCompat(hwnd, GwlExStyle, desired);
        SetWindowPos(
            hwnd,
            topMost ? HwndTopMost : HwndNoTopMost,
            0,
            0,
            0,
            0,
            SwpNoActivate | SwpFrameChanged | 0x0001u | 0x0002u);

        return !excludeFromCapture || TrySetExcludeFromCapture(hwnd, true);
    }

    /// <summary>Toggles <c>HWND_TOPMOST</c> z-order without activating the window.</summary>
    public static bool SetTopMost(nint hwnd, bool topMost)
    {
        if (hwnd == nint.Zero)
        {
            return false;
        }

        return SetWindowPos(
            hwnd,
            topMost ? HwndTopMost : HwndNoTopMost,
            0,
            0,
            0,
            0,
            SwpNoActivate | 0x0001u | 0x0002u);
    }

    /// <summary>Returns the effective DPI scale factor for <paramref name="hwnd"/> under PerMonitorV2.</summary>
    public static double GetDpiScale(nint hwnd)
    {
        if (hwnd == nint.Zero)
        {
            return 1.0;
        }

        uint dpi = GetDpiForWindow(hwnd);
        return dpi > 0 ? dpi / 96.0 : 1.0;
    }

    /// <summary>Converts logical DIP units to physical pixels using the window's effective DPI.</summary>
    public static int DipToPx(nint hwnd, double dip) =>
        (int)Math.Round(dip * GetDpiScale(hwnd), MidpointRounding.AwayFromZero);

    /// <summary>Moves and resizes <paramref name="hwnd"/> in physical virtual-screen pixels.</summary>
    public static bool MoveWindowPx(nint hwnd, int x, int y, int width, int height, bool topMost = true, bool activate = false)
    {
        if (hwnd == nint.Zero)
        {
            return false;
        }

        uint flags = activate ? 0u : SwpNoActivate;
        nint insertAfter = HwndTopMost;
        if (!topMost)
        {
            flags |= SwpNoZOrder;
            insertAfter = nint.Zero;
        }

        return SetWindowPos(hwnd, insertAfter, x, y, Math.Max(1, width), Math.Max(1, height), flags);
    }

    /// <summary>Returns the current foreground <c>HWND</c> (excluding <paramref name="selfHwnd"/> if supplied).</summary>
    public static nint CaptureForegroundWindow(nint selfHwnd = 0)
    {
        nint fg = GetForegroundWindow();
        if (fg == nint.Zero || fg == selfHwnd)
        {
            return nint.Zero;
        }

        return IsWindow(fg) ? fg : nint.Zero;
    }

    /// <summary>
    /// Restores keyboard focus and foreground activation to <paramref name="targetHwnd"/>
    /// (e.g., when <see cref="Views.CommandPaletteWindow"/> closes on Cancel/Esc).
    /// </summary>
    public static bool RestoreForegroundWindow(nint targetHwnd)
    {
        if (targetHwnd == nint.Zero || !IsWindow(targetHwnd))
        {
            return false;
        }

        uint currentThread = GetCurrentThreadId();
        uint targetThread = GetWindowThreadProcessId(targetHwnd, out _);
        nint foreground = GetForegroundWindow();
        uint foregroundThread = foreground != nint.Zero ? GetWindowThreadProcessId(foreground, out _) : 0;

        bool attachedTarget = false;
        bool attachedFg = false;
        try
        {
            if (targetThread != 0 && targetThread != currentThread)
            {
                attachedTarget = AttachThreadInput(currentThread, targetThread, true);
            }
            if (foregroundThread != 0 && foregroundThread != currentThread && foregroundThread != targetThread)
            {
                attachedFg = AttachThreadInput(currentThread, foregroundThread, true);
            }

            _ = BringWindowToTop(targetHwnd);
            return SetForegroundWindow(targetHwnd);
        }
        finally
        {
            if (attachedFg)
            {
                _ = AttachThreadInput(currentThread, foregroundThread, false);
            }
            if (attachedTarget)
            {
                _ = AttachThreadInput(currentThread, targetThread, false);
            }
        }
    }

    /// <summary>Shows or hides a window without stealing focus when <paramref name="activate"/> is false.</summary>
    public static bool SetWindowVisible(nint hwnd, bool visible, bool activate = false)
    {
        if (hwnd == nint.Zero)
        {
            return false;
        }

        uint flags = (visible ? SwpShowWindow : SwpHideWindow) | SwpNoZOrder | 0x0001u | 0x0002u;
        if (!activate)
        {
            flags |= SwpNoActivate;
        }

        return SetWindowPos(hwnd, nint.Zero, 0, 0, 0, 0, flags);
    }

    /// <summary>Queries monitor bounds and work area in physical pixels for the display hosting <paramref name="hwnd"/>.</summary>
    public static (ScreenRect MonitorPx, ScreenRect WorkAreaPx) GetMonitorBoundsForWindow(nint hwnd)
    {
        nint hmon = hwnd != nint.Zero
            ? MonitorFromWindow(hwnd, MonitorDefaultToNearest)
            : MonitorFromPoint(new POINT(0, 0), MonitorDefaultToNearest);

        var info = new MONITORINFO { cbSize = (uint)Marshal.SizeOf<MONITORINFO>() };
        if (hmon != nint.Zero && GetMonitorInfoW(hmon, ref info))
        {
            var mon = new ScreenRect(
                info.rcMonitor.Left,
                info.rcMonitor.Top,
                info.rcMonitor.Right - info.rcMonitor.Left,
                info.rcMonitor.Bottom - info.rcMonitor.Top);
            var work = new ScreenRect(
                info.rcWork.Left,
                info.rcWork.Top,
                info.rcWork.Right - info.rcWork.Left,
                info.rcWork.Bottom - info.rcWork.Top);
            return (mon, work);
        }

        var fallback = new ScreenRect(0, 0, 1920, 1080);
        return (fallback, new ScreenRect(0, 0, 1920, 1032));
    }

    /// <summary>Returns the foreground window's monitor bounds and work area in physical pixels.</summary>
    public static (ScreenRect MonitorPx, ScreenRect WorkAreaPx) GetActiveMonitorBounds() =>
        GetMonitorBoundsForWindow(GetForegroundWindow());

    private static long GetWindowLongPtrCompat(nint hwnd, int index) =>
        nint.Size == 8 ? GetWindowLongPtrW(hwnd, index).ToInt64() : GetWindowLongW(hwnd, index);

    private static void SetWindowLongPtrCompat(nint hwnd, int index, long newValue)
    {
        if (nint.Size == 8)
        {
            _ = SetWindowLongPtrW(hwnd, index, new nint(newValue));
        }
        else
        {
            _ = SetWindowLongW(hwnd, index, unchecked((int)newValue));
        }
    }

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool SetWindowDisplayAffinity(nint hWnd, uint dwAffinity);

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool GetWindowDisplayAffinity(nint hWnd, out uint pdwAffinity);

    [LibraryImport("user32.dll", EntryPoint = "GetWindowLongPtrW", SetLastError = true)]
    private static partial nint GetWindowLongPtrW(nint hWnd, int nIndex);

    [LibraryImport("user32.dll", EntryPoint = "SetWindowLongPtrW", SetLastError = true)]
    private static partial nint SetWindowLongPtrW(nint hWnd, int nIndex, nint dwNewLong);

    [LibraryImport("user32.dll", EntryPoint = "GetWindowLongW", SetLastError = true)]
    private static partial int GetWindowLongW(nint hWnd, int nIndex);

    [LibraryImport("user32.dll", EntryPoint = "SetWindowLongW", SetLastError = true)]
    private static partial int SetWindowLongW(nint hWnd, int nIndex, int dwNewLong);

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool SetWindowPos(
        nint hWnd,
        nint hWndInsertAfter,
        int x,
        int y,
        int cx,
        int cy,
        uint uFlags);

    [LibraryImport("user32.dll")]
    private static partial uint GetDpiForWindow(nint hWnd);

    [LibraryImport("user32.dll")]
    private static partial nint GetForegroundWindow();

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool SetForegroundWindow(nint hWnd);

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool BringWindowToTop(nint hWnd);

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool IsWindow(nint hWnd);

    [LibraryImport("user32.dll")]
    private static partial uint GetWindowThreadProcessId(nint hWnd, out uint lpdwProcessId);

    [LibraryImport("kernel32.dll")]
    private static partial uint GetCurrentThreadId();

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool AttachThreadInput(uint idAttach, uint idAttachTo, [MarshalAs(UnmanagedType.Bool)] bool fAttach);

    [LibraryImport("user32.dll")]
    private static partial nint MonitorFromWindow(nint hwnd, uint dwFlags);

    [LibraryImport("user32.dll")]
    private static partial nint MonitorFromPoint(POINT pt, uint dwFlags);

    [LibraryImport("user32.dll", EntryPoint = "GetMonitorInfoW", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool GetMonitorInfoW(nint hMonitor, ref MONITORINFO lpmi);

    [StructLayout(LayoutKind.Sequential)]
    private readonly struct POINT(int x, int y)
    {
        public readonly int X = x;
        public readonly int Y = y;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct RECT
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MONITORINFO
    {
        public uint cbSize;
        public RECT rcMonitor;
        public RECT rcWork;
        public uint dwFlags;
    }
}
