using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AirCue.Core.Domain;

namespace AirCue.Platform.Windows.Capture;

/// <summary>
/// PerMonitorV2 DPI geometry, virtual desktop monitor enumeration, and
/// <c>SHAppBarMessage(ABM_GETTASKBARPOS)</c> taskbar bounds/mask calculations.
/// </summary>
[SupportedOSPlatform("windows10.0.19041.0")]
public static partial class DisplayMetrics
{
    private const uint MonitorDefaultToNull = 0;
    private const uint MonitorDefaultToNearest = 2;
    private const uint MonitorInfoFPrimary = 0x00000001;
    private const int MdtEffectiveDpi = 0;
    private const uint AbmGetTaskbarPos = 0x00000005;
    private const int SmXVirtualScreen = 76;
    private const int SmYVirtualScreen = 77;
    private const int SmCxVirtualScreen = 78;
    private const int SmCyVirtualScreen = 79;

    // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = (DPI_AWARENESS_CONTEXT)-4
    private static readonly nint DpiAwarenessContextPerMonitorAwareV2 = new(-4);

    /// <summary>
    /// Attempts to opt the current process into <c>PerMonitorV2</c> DPI awareness.
    /// Returns <c>false</c> if already set by manifest or rejected by Windows.
    /// </summary>
    public static bool TrySetPerMonitorV2Awareness()
    {
        try
        {
            return SetProcessDpiAwarenessContext(DpiAwarenessContextPerMonitorAwareV2) != 0;
        }
        catch (EntryPointNotFoundException)
        {
            return false;
        }
    }

    /// <summary>
    /// Computes normalized DPI scale relative to 96 DPI, falling back to <c>1.0</c> for invalid values.
    /// </summary>
    public static double ComputeDpiScale(uint effectiveDpi) =>
        effectiveDpi >= 24 && effectiveDpi <= 960 ? effectiveDpi / 96.0 : 1.0;

    /// <summary>
    /// Enumerates all active monitors and computes the union virtual desktop geometry
    /// under PerMonitorV2 physical pixel coordinates (supporting negative multi-monitor origins).
    /// </summary>
    public static unsafe VirtualDesktopGeometry GetVirtualDesktop()
    {
        var list = new List<ScreenGeometry>(4);
        var handle = GCHandle.Alloc(list);
        try
        {
            EnumDisplayMonitors(0, 0, &EnumMonitorCallback, GCHandle.ToIntPtr(handle));
        }
        finally
        {
            handle.Free();
        }

        if (list.Count == 0)
        {
            int vx = GetSystemMetrics(SmXVirtualScreen);
            int vy = GetSystemMetrics(SmYVirtualScreen);
            int vw = Math.Max(1, GetSystemMetrics(SmCxVirtualScreen));
            int vh = Math.Max(1, GetSystemMetrics(SmCyVirtualScreen));
            var fallbackRect = new ScreenRect(vx, vy, vw, vh);
            return new VirtualDesktopGeometry(
                [new ScreenGeometry("DISPLAY_PRIMARY", fallbackRect, fallbackRect, 1.0, true)],
                fallbackRect);
        }

        ScreenRect union = list[0].BoundsPx;
        for (int i = 1; i < list.Count; i++)
        {
            union = union.Union(list[i].BoundsPx);
        }

        return new VirtualDesktopGeometry(list, union);
    }

    /// <summary>
    /// Resolves the <c>HMONITOR</c> matching <paramref name="monitorId"/> (GDI device name such as
    /// <c>\\.\DISPLAY1</c>, or fallback primary monitor if empty). Returns <c>0</c> if not found.
    /// </summary>
    public static unsafe nint GetMonitorHandleById(string? monitorId)
    {
        var state = new MonitorLookupState(monitorId);
        var handle = GCHandle.Alloc(state);
        try
        {
            EnumDisplayMonitors(0, 0, &FindMonitorCallback, GCHandle.ToIntPtr(handle));
        }
        finally
        {
            handle.Free();
        }

        return state.MatchedHandle != 0 ? state.MatchedHandle : state.PrimaryHandle;
    }

    /// <summary>Returns the <c>HMONITOR</c> containing <paramref name="point"/> (nearest if outside).</summary>
    public static nint GetMonitorHandleAt(ScreenPoint point)
    {
        var nativePoint = new POINT
        {
            X = (int)Math.Round(point.X, MidpointRounding.AwayFromZero),
            Y = (int)Math.Round(point.Y, MidpointRounding.AwayFromZero),
        };
        return MonitorFromPoint(nativePoint, MonitorDefaultToNearest);
    }

    /// <summary>Returns the monitor identifier and effective DPI scale for a given <c>HMONITOR</c>.</summary>
    public static unsafe (string MonitorId, double DpiScale, ScreenRect BoundsPx, ScreenRect WorkAreaPx) DescribeMonitor(nint hMonitor)
    {
        if (hMonitor == 0)
        {
            return (string.Empty, 1.0, ScreenRect.Empty, ScreenRect.Empty);
        }

        var info = new MONITORINFOEXW { Size = (uint)sizeof(MONITORINFOEXW) };
        if (GetMonitorInfoW(hMonitor, &info) == 0)
        {
            return (string.Empty, 1.0, ScreenRect.Empty, ScreenRect.Empty);
        }

        string deviceName = ReadDeviceName(ref info);
        var (dpiX, _) = QueryMonitorDpi(hMonitor);
        double scale = ComputeDpiScale(dpiX);
        return (deviceName, scale, info.Monitor.ToScreenRect(), info.Work.ToScreenRect());
    }

    /// <summary>Returns the effective DPI scale factor for a specific <c>HWND</c> under PerMonitorV2.</summary>
    public static double GetWindowDpiScale(nint hwnd)
    {
        if (hwnd != 0)
        {
            uint dpi = GetDpiForWindow(hwnd);
            if (dpi != 0)
            {
                return ComputeDpiScale(dpi);
            }

            nint hMonitor = MonitorFromWindow(hwnd, MonitorDefaultToNearest);
            if (hMonitor != 0)
            {
                var (dpiX, _) = QueryMonitorDpi(hMonitor);
                return ComputeDpiScale(dpiX);
            }
        }

        return 1.0;
    }

    /// <summary>
    /// Queries the primary shell taskbar rectangle via <c>SHAppBarMessage(ABM_GETTASKBARPOS)</c>.
    /// Falls back to inferring taskbar band from <c>BoundsPx - WorkAreaPx</c> for secondary monitors.
    /// </summary>
    public static unsafe ScreenRect? GetTaskbarBounds(string? monitorId = null)
    {
        var data = new APPBARDATA { CbSize = (uint)sizeof(APPBARDATA) };
        nuint ok = SHAppBarMessage(AbmGetTaskbarPos, &data);
        ScreenRect? primaryTaskbar = ok != 0 ? data.Rc.ToScreenRect() : null;
        if (primaryTaskbar is { IsEmpty: true })
        {
            primaryTaskbar = null;
        }

        if (string.IsNullOrEmpty(monitorId))
        {
            return primaryTaskbar;
        }

        var desktop = GetVirtualDesktop();
        var target = desktop.Monitors.FirstOrDefault(m =>
            string.Equals(m.MonitorId, monitorId, StringComparison.OrdinalIgnoreCase));
        if (target is null)
        {
            return primaryTaskbar;
        }

        if (primaryTaskbar is ScreenRect bar && !target.BoundsPx.Intersect(bar).IsEmpty)
        {
            return target.BoundsPx.Intersect(bar);
        }

        // Derive taskbar strip on secondary monitors when work area is strictly inset on one edge.
        return InferDockedAppBarStrip(target.BoundsPx, target.WorkAreaPx);
    }

    /// <summary>
    /// Returns the intersection mask of the taskbar relative to <paramref name="captureBoundsPx"/>
    /// (in capture-local pixel coordinates), or <see cref="ScreenRect.Empty"/> when no taskbar overlaps.
    /// </summary>
    public static ScreenRect GetLocalTaskbarMask(ScreenRect captureBoundsPx, string? monitorId = null)
    {
        if (captureBoundsPx.IsEmpty)
        {
            return ScreenRect.Empty;
        }

        ScreenRect? bar = GetTaskbarBounds(monitorId);
        if (bar is null || bar.Value.IsEmpty)
        {
            return ScreenRect.Empty;
        }

        var overlap = captureBoundsPx.Intersect(bar.Value);
        if (overlap.IsEmpty)
        {
            return ScreenRect.Empty;
        }

        return new ScreenRect(
            overlap.MinX - captureBoundsPx.MinX,
            overlap.MinY - captureBoundsPx.MinY,
            overlap.Width,
            overlap.Height);
    }

    /// <summary>Clamps <paramref name="regionPx"/> to the current virtual desktop bounds.</summary>
    public static ScreenRect ClampRegionToVirtualDesktop(ScreenRect regionPx, VirtualDesktopGeometry desktop) =>
        regionPx.IsEmpty || desktop.VirtualBoundsPx.IsEmpty
            ? ScreenRect.Empty
            : regionPx.Integral().Intersect(desktop.VirtualBoundsPx);

    /// <summary>Maps a virtual-screen physical pixel point into a monitor's normalized 0..1000 space.</summary>
    public static UnitPoint VirtualScreenToNormalized(ScreenPoint pointPx, ScreenRect boundsPx) =>
        UnitPoint.FromGlobal(pointPx, boundsPx);

    /// <summary>Returns the <c>HMONITOR</c> strictly containing <paramref name="rect"/>, or nearest if spanning displays.</summary>
    public static nint GetMonitorHandleForRect(ScreenRect rect)
    {
        var nativeRect = new RECT
        {
            Left = (int)Math.Floor(rect.MinX),
            Top = (int)Math.Floor(rect.MinY),
            Right = (int)Math.Ceiling(rect.MaxX),
            Bottom = (int)Math.Ceiling(rect.MaxY),
        };
        nint exact = MonitorFromRect(in nativeRect, MonitorDefaultToNull);
        return exact != 0 ? exact : MonitorFromRect(in nativeRect, MonitorDefaultToNearest);
    }

    private static ScreenRect? InferDockedAppBarStrip(ScreenRect bounds, ScreenRect workArea)
    {
        if (bounds.IsEmpty || workArea.IsEmpty)
        {
            return null;
        }

        double bottomGap = bounds.MaxY - workArea.MaxY;
        double topGap = workArea.MinY - bounds.MinY;
        double leftGap = workArea.MinX - bounds.MinX;
        double rightGap = bounds.MaxX - workArea.MaxX;

        if (bottomGap >= 16)
        {
            return new ScreenRect(bounds.MinX, workArea.MaxY, bounds.Width, bottomGap);
        }
        if (topGap >= 16)
        {
            return new ScreenRect(bounds.MinX, bounds.MinY, bounds.Width, topGap);
        }
        if (leftGap >= 16)
        {
            return new ScreenRect(bounds.MinX, bounds.MinY, leftGap, bounds.Height);
        }
        if (rightGap >= 16)
        {
            return new ScreenRect(workArea.MaxX, bounds.MinY, rightGap, bounds.Height);
        }

        return null;
    }

    private static unsafe (uint DpiX, uint DpiY) QueryMonitorDpi(nint hMonitor)
    {
        uint dpiX = 96;
        uint dpiY = 96;
        try
        {
            int hr = GetDpiForMonitor(hMonitor, MdtEffectiveDpi, &dpiX, &dpiY);
            if (hr != 0 || dpiX == 0 || dpiY == 0)
            {
                return (96, 96);
            }
        }
        catch (DllNotFoundException)
        {
            return (96, 96);
        }
        catch (EntryPointNotFoundException)
        {
            return (96, 96);
        }

        return (dpiX, dpiY);
    }

    private static unsafe string ReadDeviceName(ref MONITORINFOEXW info)
    {
        fixed (char* ptr = info.DeviceName)
        {
            return MemoryMarshal.CreateReadOnlySpanFromNullTerminated(ptr).ToString();
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(System.Runtime.CompilerServices.CallConvStdcall)])]
    private static unsafe int EnumMonitorCallback(nint hMonitor, nint hdcMonitor, RECT* lprcMonitor, nint dwData)
    {
        var handle = GCHandle.FromIntPtr(dwData);
        if (handle.Target is not List<ScreenGeometry> list)
        {
            return 0;
        }

        var info = new MONITORINFOEXW { Size = (uint)sizeof(MONITORINFOEXW) };
        if (GetMonitorInfoW(hMonitor, &info) != 0)
        {
            string deviceName = ReadDeviceName(ref info);
            bool isPrimary = (info.Flags & MonitorInfoFPrimary) != 0;
            var (dpiX, dpiY) = QueryMonitorDpi(hMonitor);
            list.Add(new ScreenGeometry(
                MonitorId: deviceName,
                BoundsPx: info.Monitor.ToScreenRect(),
                WorkAreaPx: info.Work.ToScreenRect(),
                DpiScale: ComputeDpiScale(dpiX),
                IsPrimary: isPrimary,
                RawDpiX: dpiX,
                RawDpiY: dpiY,
                IsProtectedOrBlank: false));
        }

        return 1;
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(System.Runtime.CompilerServices.CallConvStdcall)])]
    private static unsafe int FindMonitorCallback(nint hMonitor, nint hdcMonitor, RECT* lprcMonitor, nint dwData)
    {
        var handle = GCHandle.FromIntPtr(dwData);
        if (handle.Target is not MonitorLookupState state)
        {
            return 0;
        }

        var info = new MONITORINFOEXW { Size = (uint)sizeof(MONITORINFOEXW) };
        if (GetMonitorInfoW(hMonitor, &info) != 0)
        {
            if ((info.Flags & MonitorInfoFPrimary) != 0)
            {
                state.PrimaryHandle = hMonitor;
            }

            if (!string.IsNullOrEmpty(state.RequestedId))
            {
                string deviceName = ReadDeviceName(ref info);
                if (string.Equals(deviceName, state.RequestedId, StringComparison.OrdinalIgnoreCase))
                {
                    state.MatchedHandle = hMonitor;
                    return 0;
                }
            }
        }

        return 1;
    }

    private sealed class MonitorLookupState(string? requestedId)
    {
        public string? RequestedId { get; } = requestedId;
        public nint MatchedHandle { get; set; }
        public nint PrimaryHandle { get; set; }
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct POINT
    {
        public int X;
        public int Y;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct RECT
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;

        public readonly ScreenRect ToScreenRect() =>
            Right > Left && Bottom > Top
                ? new ScreenRect(Left, Top, Right - Left, Bottom - Top)
                : ScreenRect.Empty;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private unsafe struct MONITORINFOEXW
    {
        public uint Size;
        public RECT Monitor;
        public RECT Work;
        public uint Flags;
        public fixed char DeviceName[32];
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct APPBARDATA
    {
        public uint CbSize;
        public nint HWnd;
        public uint UCallbackMessage;
        public uint UEdge;
        public RECT Rc;
        public nint LParam;
    }

    [LibraryImport("user32.dll")]
    private static unsafe partial int EnumDisplayMonitors(
        nint hdc,
        nint lprcClip,
        delegate* unmanaged[Stdcall]<nint, nint, RECT*, nint, int> lpfnEnum,
        nint dwData);

    [LibraryImport("user32.dll")]
    private static unsafe partial int GetMonitorInfoW(nint hMonitor, MONITORINFOEXW* lpmi);

    [LibraryImport("user32.dll")]
    private static partial nint MonitorFromPoint(POINT pt, uint dwFlags);

    [LibraryImport("user32.dll")]
    private static partial nint MonitorFromRect(in RECT lprc, uint dwFlags);

    [LibraryImport("user32.dll")]
    private static partial nint MonitorFromWindow(nint hwnd, uint dwFlags);

    [LibraryImport("user32.dll")]
    private static partial uint GetDpiForWindow(nint hwnd);

    [LibraryImport("user32.dll")]
    private static partial int SetProcessDpiAwarenessContext(nint value);

    [LibraryImport("user32.dll")]
    private static partial int GetSystemMetrics(int nIndex);

    [LibraryImport("shcore.dll")]
    private static unsafe partial int GetDpiForMonitor(nint hMonitor, int dpiType, uint* dpiX, uint* dpiY);

    [LibraryImport("shell32.dll")]
    private static unsafe partial nuint SHAppBarMessage(uint dwMessage, APPBARDATA* pData);
}
