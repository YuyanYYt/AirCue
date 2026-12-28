using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;

namespace AirCue.Platform.Windows.Capture;

/// <summary>
/// Win32 top-level window enumeration, <c>DWMWA_EXTENDED_FRAME_BOUNDS</c> and <c>DWMWA_CLOAKED</c>
/// filtering, <c>SetWindowDisplayAffinity(WDA_EXCLUDEFROMCAPTURE)</c> helper, and process token
/// elevation/integrity inspection (<c>TokenElevation</c> + <c>TokenIntegrityLevel</c>).
/// </summary>
[SupportedOSPlatform("windows10.0.19041.0")]
public static partial class WindowEnumerator
{
    /// <summary>Window is invisible to screen capture APIs on Windows 10 2004+ / Windows 11.</summary>
    public const uint WdaExcludeFromCapture = 0x00000011;

    /// <summary>No display affinity restriction.</summary>
    public const uint WdaNone = 0x00000000;

    private const uint DwmwaExtendedFrameBounds = 9;
    private const uint DwmwaCloaked = 14;
    private const uint ProcessQueryLimitedInformation = 0x1000;
    private const uint TokenQuery = 0x0008;
    private const int TokenElevationClass = 20;
    private const int TokenIntegrityLevelClass = 25;
    private const uint MonitorDefaultToNearest = 2;

    /// <summary>
    /// Excludes <paramref name="hwnd"/> from WGC, DXGI, and BitBlt screen captures via
    /// <c>SetWindowDisplayAffinity(WDA_EXCLUDEFROMCAPTURE)</c>.
    /// </summary>
    public static bool TryExcludeWindowFromCapture(nint hwnd, ILogSink? log = null)
    {
        if (hwnd == 0)
        {
            return false;
        }

        if (SetWindowDisplayAffinity(hwnd, WdaExcludeFromCapture) != 0)
        {
            return true;
        }

        int error = Marshal.GetLastPInvokeError();
        log?.Write(
            LogLevel.Warning,
            nameof(WindowEnumerator),
            $"SetWindowDisplayAffinity(WDA_EXCLUDEFROMCAPTURE) failed for HWND 0x{hwnd:X} with Win32 error {error}.");
        return false;
    }

    /// <summary>Returns <c>true</c> if <paramref name="hwnd"/> currently has <c>WDA_EXCLUDEFROMCAPTURE</c> set.</summary>
    public static unsafe bool IsExcludedFromCapture(nint hwnd)
    {
        if (hwnd == 0)
        {
            return false;
        }

        uint affinity = 0;
        return GetWindowDisplayAffinity(hwnd, &affinity) != 0 && affinity == WdaExcludeFromCapture;
    }

    /// <summary>Enumerates visible, non-cloaked top-level desktop windows in Z-order.</summary>
    public static unsafe IReadOnlyList<WindowSnapshot> EnumerateTopLevelWindows(
        bool includeSelf = false,
        bool includeCloaked = false)
    {
        nint foreground = GetForegroundWindow();
        nint shell = GetShellWindow();
        nint desktop = GetDesktopWindow();
        int selfPid = Environment.ProcessId;

        var state = new EnumState(foreground, shell, desktop, selfPid, includeSelf, includeCloaked);
        var gcHandle = GCHandle.Alloc(state);
        try
        {
            EnumWindows(&EnumWindowCallback, GCHandle.ToIntPtr(gcHandle));
        }
        finally
        {
            gcHandle.Free();
        }

        return state.Windows;
    }

    /// <summary>Builds a fresh <see cref="WindowSnapshot"/> for the current foreground window, if valid.</summary>
    public static WindowSnapshot? GetForegroundWindowSnapshot(bool includeSelf = false)
    {
        nint hwnd = GetForegroundWindow();
        if (hwnd == 0)
        {
            return null;
        }

        var snapshot = BuildSnapshot(hwnd, hwnd, Environment.ProcessId, GetShellWindow(), GetDesktopWindow());
        if (snapshot is null || snapshot.IsCloaked)
        {
            return null;
        }

        if (!includeSelf && snapshot.IsSelfProcess)
        {
            return null;
        }

        return snapshot;
    }

    /// <summary>Builds a fresh <see cref="WindowSnapshot"/> for a specific window handle.</summary>
    public static WindowSnapshot? GetWindowSnapshot(nint hwnd)
    {
        if (hwnd == 0 || IsWindow(hwnd) == 0)
        {
            return null;
        }

        return BuildSnapshot(hwnd, GetForegroundWindow(), Environment.ProcessId, GetShellWindow(), GetDesktopWindow());
    }

    /// <summary>Queries <c>DWMWA_EXTENDED_FRAME_BOUNDS</c> (shadow-free bounds in physical pixels).</summary>
    public static unsafe ScreenRect GetExtendedFrameBounds(nint hwnd)
    {
        if (hwnd == 0)
        {
            return ScreenRect.Empty;
        }

        DisplayMetrics.RECT rect = default;
        int hr = DwmGetWindowAttribute(hwnd, DwmwaExtendedFrameBounds, &rect, (uint)sizeof(DisplayMetrics.RECT));
        return hr == 0 ? rect.ToScreenRect() : ScreenRect.Empty;
    }

    /// <summary>Queries <c>DWMWA_CLOAKED</c> to filter hidden UWP/virtual-desktop/background windows.</summary>
    public static unsafe bool IsWindowCloaked(nint hwnd)
    {
        if (hwnd == 0)
        {
            return false;
        }

        uint cloaked = 0;
        int hr = DwmGetWindowAttribute(hwnd, DwmwaCloaked, &cloaked, sizeof(uint));
        return hr == 0 && cloaked != 0;
    }

    /// <summary>Reads a window's title text safely via <c>GetWindowTextW</c>.</summary>
    public static unsafe string GetWindowTitle(nint hwnd)
    {
        if (hwnd == 0)
        {
            return string.Empty;
        }

        int length = GetWindowTextLengthW(hwnd);
        if (length <= 0)
        {
            return string.Empty;
        }

        int capacity = Math.Min(length + 1, 2048);
        char[] buffer = new char[capacity];
        fixed (char* ptr = buffer)
        {
            int copied = GetWindowTextW(hwnd, ptr, capacity);
            return copied > 0 ? new string(ptr, 0, copied) : string.Empty;
        }
    }

    /// <summary>Reads a window's Win32 class name safely via <c>GetClassNameW</c>.</summary>
    public static unsafe string GetWindowClassName(nint hwnd)
    {
        if (hwnd == 0)
        {
            return string.Empty;
        }

        char* buffer = stackalloc char[256];
        int copied = GetClassNameW(hwnd, buffer, 256);
        return copied > 0 ? new string(buffer, 0, copied) : string.Empty;
    }

    /// <summary>Returns the owning PID of <paramref name="hwnd"/>, or <c>0</c> if invalid.</summary>
    public static unsafe int GetWindowProcessId(nint hwnd)
    {
        if (hwnd == 0)
        {
            return 0;
        }

        uint pid = 0;
        _ = GetWindowThreadProcessId(hwnd, &pid);
        return unchecked((int)pid);
    }

    /// <summary>Queries the canonical executable image path via <c>QueryFullProcessImageNameW</c>.</summary>
    public static unsafe string QueryProcessImagePath(int processId)
    {
        if (processId <= 0)
        {
            return string.Empty;
        }

        nint hProcess = OpenProcess(ProcessQueryLimitedInformation, 0, unchecked((uint)processId));
        if (hProcess == 0)
        {
            return string.Empty;
        }

        try
        {
            uint capacity = 1024;
            char[] buffer = new char[capacity];
            fixed (char* ptr = buffer)
            {
                if (QueryFullProcessImageNameW(hProcess, 0, ptr, &capacity) != 0 && capacity > 0)
                {
                    return new string(ptr, 0, (int)capacity);
                }
            }
            return string.Empty;
        }
        finally
        {
            _ = CloseHandle(hProcess);
        }
    }

    /// <summary>
    /// Inspects a process token for <c>TokenElevation</c> and <c>TokenIntegrityLevel</c>
    /// (fails safe to <see cref="ProcessIntegrityLevel.Unknown"/> if access is denied).
    /// </summary>
    public static unsafe (bool IsElevated, ProcessIntegrityLevel IntegrityLevel, string? Error) InspectProcessToken(int processId)
    {
        if (processId <= 0)
        {
            return (false, ProcessIntegrityLevel.Unknown, "Invalid process ID.");
        }

        nint hProcess = OpenProcess(ProcessQueryLimitedInformation, 0, unchecked((uint)processId));
        if (hProcess == 0)
        {
            int err = Marshal.GetLastPInvokeError();
            return (false, ProcessIntegrityLevel.Unknown, $"OpenProcess failed ({err}).");
        }

        try
        {
            if (OpenProcessToken(hProcess, TokenQuery, out nint hToken) == 0)
            {
                int err = Marshal.GetLastPInvokeError();
                return (false, ProcessIntegrityLevel.Unknown, $"OpenProcessToken failed ({err}).");
            }

            try
            {
                bool elevated = false;
                uint elevationValue = 0;
                uint returnLen = 0;
                if (GetTokenInformation(hToken, TokenElevationClass, &elevationValue, sizeof(uint), &returnLen) != 0)
                {
                    elevated = elevationValue != 0;
                }

                ProcessIntegrityLevel integrity = ProcessIntegrityLevel.Unknown;
                uint needed = 0;
                _ = GetTokenInformation(hToken, TokenIntegrityLevelClass, null, 0, &needed);
                if (needed is > 0 and <= 4096)
                {
                    byte* buf = stackalloc byte[(int)needed];
                    if (GetTokenInformation(hToken, TokenIntegrityLevelClass, buf, needed, &needed) != 0)
                    {
                        var tml = *(TOKEN_MANDATORY_LABEL*)buf;
                        if (tml.Label.Sid != 0)
                        {
                            byte* subCountPtr = GetSidSubAuthorityCount(tml.Label.Sid);
                            if (subCountPtr != null && *subCountPtr > 0)
                            {
                                uint* ridPtr = GetSidSubAuthority(tml.Label.Sid, (uint)(*subCountPtr - 1));
                                if (ridPtr != null)
                                {
                                    integrity = MapIntegrityRid(*ridPtr);
                                    if (integrity >= ProcessIntegrityLevel.High)
                                    {
                                        elevated = true;
                                    }
                                }
                            }
                        }
                    }
                }

                return (elevated, integrity, null);
            }
            finally
            {
                _ = CloseHandle(hToken);
            }
        }
        finally
        {
            _ = CloseHandle(hProcess);
        }
    }

    private static ProcessIntegrityLevel MapIntegrityRid(uint rid) => rid switch
    {
        < 0x1000 => ProcessIntegrityLevel.Untrusted,
        < 0x2000 => ProcessIntegrityLevel.Low,
        < 0x2100 => ProcessIntegrityLevel.Medium,
        < 0x3000 => ProcessIntegrityLevel.MediumPlus,
        < 0x4000 => ProcessIntegrityLevel.High,
        < 0x5000 => ProcessIntegrityLevel.System,
        _ => ProcessIntegrityLevel.Protected,
    };

    private static unsafe WindowSnapshot? BuildSnapshot(
        nint hwnd,
        nint foreground,
        int selfPid,
        nint shell,
        nint desktop)
    {
        int pid = GetWindowProcessId(hwnd);
        if (pid <= 0)
        {
            return null;
        }

        DisplayMetrics.RECT rawRect = default;
        if (GetWindowRect(hwnd, &rawRect) == 0)
        {
            return null;
        }

        ScreenRect boundsPx = rawRect.ToScreenRect();
        ScreenRect extBoundsPx = GetExtendedFrameBounds(hwnd);
        bool isCloaked = IsWindowCloaked(hwnd);
        bool isMinimized = IsIconic(hwnd) != 0;
        bool isMaximized = IsZoomed(hwnd) != 0;
        bool isSelf = pid == selfPid;
        bool isDesktop = hwnd == shell || hwnd == desktop;

        string title = GetWindowTitle(hwnd);
        string exePath = QueryProcessImagePath(pid);
        string appName = !string.IsNullOrEmpty(exePath)
            ? Path.GetFileNameWithoutExtension(exePath)
            : title;
        string appId = !string.IsNullOrEmpty(exePath)
            ? Path.GetFileName(exePath)
            : $"pid:{pid}";

        var (isElevated, integrity, _) = InspectProcessToken(pid);
        nint hMonitor = MonitorFromWindow(hwnd, MonitorDefaultToNearest);
        var (monitorId, dpiScale, _, _) = DisplayMetrics.DescribeMonitor(hMonitor);

        return new WindowSnapshot(
            ProcessId: pid,
            WindowHandle: hwnd,
            AppId: appId,
            ExecutablePath: exePath,
            AppName: appName,
            Title: title,
            BoundsPx: boundsPx,
            ExtendedFrameBoundsPx: extBoundsPx,
            IsCloaked: isCloaked,
            IsMinimized: isMinimized,
            IsMaximized: isMaximized,
            IsForeground: hwnd == foreground,
            IsElevated: isElevated,
            IntegrityLevel: integrity,
            IsSelfProcess: isSelf,
            IsDesktop: isDesktop,
            IsSecureDesktop: false,
            MonitorId: monitorId,
            DpiScale: dpiScale);
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static int EnumWindowCallback(nint hwnd, nint lParam)
    {
        var handle = GCHandle.FromIntPtr(lParam);
        if (handle.Target is not EnumState state)
        {
            return 0;
        }

        if (IsWindowVisible(hwnd) == 0 || hwnd == state.Shell || hwnd == state.Desktop)
        {
            return 1;
        }

        var snapshot = BuildSnapshot(hwnd, state.Foreground, state.SelfPid, state.Shell, state.Desktop);
        if (snapshot is null)
        {
            return 1;
        }

        if (!state.IncludeCloaked && snapshot.IsCloaked)
        {
            return 1;
        }

        if (!state.IncludeSelf && snapshot.IsSelfProcess)
        {
            return 1;
        }

        if (!snapshot.IsMinimized && snapshot.EffectiveBoundsPx.IsEmpty)
        {
            return 1;
        }

        state.Windows.Add(snapshot);
        return 1;
    }

    private sealed class EnumState(
        nint foreground,
        nint shell,
        nint desktop,
        int selfPid,
        bool includeSelf,
        bool includeCloaked)
    {
        public nint Foreground { get; } = foreground;
        public nint Shell { get; } = shell;
        public nint Desktop { get; } = desktop;
        public int SelfPid { get; } = selfPid;
        public bool IncludeSelf { get; } = includeSelf;
        public bool IncludeCloaked { get; } = includeCloaked;
        public List<WindowSnapshot> Windows { get; } = [];
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SID_AND_ATTRIBUTES
    {
        public nint Sid;
        public uint Attributes;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct TOKEN_MANDATORY_LABEL
    {
        public SID_AND_ATTRIBUTES Label;
    }

    [LibraryImport("user32.dll")]
    private static unsafe partial int EnumWindows(
        delegate* unmanaged[Stdcall]<nint, nint, int> lpEnumFunc,
        nint lParam);

    [LibraryImport("user32.dll")]
    private static partial nint GetForegroundWindow();

    [LibraryImport("user32.dll")]
    private static partial nint GetShellWindow();

    [LibraryImport("user32.dll")]
    private static partial nint GetDesktopWindow();

    [LibraryImport("user32.dll")]
    private static partial int IsWindow(nint hwnd);

    [LibraryImport("user32.dll")]
    private static partial int IsWindowVisible(nint hwnd);

    [LibraryImport("user32.dll")]
    private static partial int IsIconic(nint hwnd);

    [LibraryImport("user32.dll")]
    private static partial int IsZoomed(nint hwnd);

    [LibraryImport("user32.dll")]
    private static unsafe partial int GetWindowRect(nint hwnd, DisplayMetrics.RECT* lpRect);

    [LibraryImport("user32.dll")]
    private static partial int GetWindowTextLengthW(nint hwnd);

    [LibraryImport("user32.dll")]
    private static unsafe partial int GetWindowTextW(nint hwnd, char* lpString, int nMaxCount);

    [LibraryImport("user32.dll")]
    private static unsafe partial int GetClassNameW(nint hwnd, char* lpClassName, int nMaxCount);

    [LibraryImport("user32.dll")]
    private static unsafe partial uint GetWindowThreadProcessId(nint hwnd, uint* lpdwProcessId);

    [LibraryImport("user32.dll")]
    private static partial nint MonitorFromWindow(nint hwnd, uint dwFlags);

    [LibraryImport("user32.dll", SetLastError = true)]
    private static partial int SetWindowDisplayAffinity(nint hwnd, uint dwAffinity);

    [LibraryImport("user32.dll", SetLastError = true)]
    private static unsafe partial int GetWindowDisplayAffinity(nint hwnd, uint* pdwAffinity);

    [LibraryImport("dwmapi.dll")]
    private static unsafe partial int DwmGetWindowAttribute(
        nint hwnd,
        uint dwAttribute,
        void* pvAttribute,
        uint cbAttribute);

    [LibraryImport("kernel32.dll", SetLastError = true)]
    private static partial nint OpenProcess(uint dwDesiredAccess, int bInheritHandle, uint dwProcessId);

    [LibraryImport("kernel32.dll", SetLastError = true)]
    private static unsafe partial int QueryFullProcessImageNameW(
        nint hProcess,
        uint dwFlags,
        char* lpExeName,
        uint* lpdwSize);

    [LibraryImport("kernel32.dll", SetLastError = true)]
    private static partial int CloseHandle(nint hObject);

    [LibraryImport("advapi32.dll", SetLastError = true)]
    private static partial int OpenProcessToken(nint processHandle, uint desiredAccess, out nint tokenHandle);

    [LibraryImport("advapi32.dll", SetLastError = true)]
    private static unsafe partial int GetTokenInformation(
        nint tokenHandle,
        int tokenInformationClass,
        void* tokenInformation,
        uint tokenInformationLength,
        uint* returnLength);

    [LibraryImport("advapi32.dll")]
    private static unsafe partial byte* GetSidSubAuthorityCount(nint pSid);

    [LibraryImport("advapi32.dll")]
    private static unsafe partial uint* GetSidSubAuthority(nint pSid, uint nSubAuthority);
}
