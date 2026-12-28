using System.ComponentModel;
using System.Runtime.InteropServices;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using Microsoft.Win32.SafeHandles;

namespace AirCue.Platform.Windows.OsSystem;

/// <summary>High-level desktop state classification derived from WTS session notifications and <c>OpenInputDesktop</c>.</summary>
public enum DesktopState
{
    /// <summary>Interactive user <c>"Default"</c> desktop with no protected foreground process.</summary>
    Normal,
    /// <summary>Session is locked or running Windows LockApp/LogonUI.</summary>
    LockScreen,
    /// <summary>UAC elevation or credential prompt secure desktop (<c>Winlogon</c> / <c>consent.exe</c> / <c>CredentialUIBroker.exe</c>).</summary>
    UacSecureDesktop,
    /// <summary>Disconnected or non-console/remote session desktop.</summary>
    Disconnected,
    /// <summary>Desktop could not be opened or inspected; treated as secure (fail-closed).</summary>
    Unknown,
}

/// <summary>
/// Monitors Windows Terminal Services session changes (<c>WTSRegisterSessionNotification</c>)
/// and performs synchronous fail-closed <c>OpenInputDesktop</c> + foreground image denylist checks
/// to distinguish Normal, Lock Screen, and UAC Secure Desktop states.
/// </summary>
public sealed class WtsSessionMonitor : IDisposable
{
    private const uint NotifyForThisSession = 0;
    private const uint WmWtsSessionChange = 0x02B1;
    private const uint WmQuit = 0x0012;
    private const uint DesktopReadObjects = 0x0001;
    private const int UoiName = 2;
    private const uint ProcessQueryLimitedInformation = 0x1000;

    private const int WtsConsoleConnect = 0x1;
    private const int WtsConsoleDisconnect = 0x2;
    private const int WtsRemoteConnect = 0x3;
    private const int WtsRemoteDisconnect = 0x4;
    private const int WtsSessionLogon = 0x5;
    private const int WtsSessionLogoff = 0x6;
    private const int WtsSessionLock = 0x7;
    private const int WtsSessionUnlock = 0x8;

    private const int WtsSessionInfoEx = 25;
    private const int WtsSessionStateLock = 0;

    private static readonly HashSet<string> UacOrCredentialImages = new(StringComparer.OrdinalIgnoreCase)
    {
        "consent.exe",
        "credentialuibroker.exe",
        "securityhealthhost.exe",
    };

    private static readonly HashSet<string> LockScreenImages = new(StringComparer.OrdinalIgnoreCase)
    {
        "logonui.exe",
        "lockapp.exe",
    };

    private readonly ILogSink _log;
    private readonly Lock _lifecycleLock = new();
    private readonly ManualResetEventSlim _ready = new(false);
    private readonly WndProcDelegate _wndProcDelegate;

    private Thread? _messageThread;
    private nint _hwnd;
    private uint _threadId;
    private volatile bool _stopRequested;
    private volatile bool _sessionLockedHint;
    private volatile bool _sessionDisconnectedHint;
    private int _currentDesktopStateInt = (int)DesktopState.Unknown;
    private bool _disposed;

    /// <summary>Raised whenever lock screen, UAC secure desktop, or session state changes.</summary>
    public event Action<SecureDesktopStatus>? SecureDesktopChanged;

    /// <summary>Last classified <see cref="DesktopState"/>.</summary>
    public DesktopState CurrentDesktopState => (DesktopState)Volatile.Read(ref _currentDesktopStateInt);

    /// <summary>Initializes a new WTS session and secure desktop monitor.</summary>
    public WtsSessionMonitor(ILogSink? log = null)
    {
        _log = log ?? NullLogSink.Instance;
        _wndProcDelegate = WindowProc;
    }

    /// <summary>Starts the hidden message window listening for <c>WM_WTSSESSION_CHANGE</c>.</summary>
    public void Start()
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        lock (_lifecycleLock)
        {
            if (_messageThread is not null)
            {
                return;
            }

            _stopRequested = false;
            _ready.Reset();
            _messageThread = new Thread(MessageLoop)
            {
                Name = "AirCue.WtsSessionMonitor",
                IsBackground = true,
            };
            _messageThread.Start();
            _ready.Wait(TimeSpan.FromSeconds(5));
        }

        _ = QuerySecureDesktopStatus();
    }

    /// <summary>Stops listening for WTS session notifications.</summary>
    public void Stop()
    {
        lock (_lifecycleLock)
        {
            _stopRequested = true;
            uint tid = Volatile.Read(ref _threadId);
            if (tid != 0)
            {
                _ = NativeMethods.PostThreadMessageW(tid, WmQuit, 0, 0);
            }

            if (_messageThread is not null && Thread.CurrentThread != _messageThread)
            {
                _messageThread.Join(TimeSpan.FromSeconds(3));
            }

            _messageThread = null;
            _threadId = 0;
            _hwnd = nint.Zero;
        }
    }

    /// <summary>
    /// Synchronously evaluates the active input desktop and foreground process image.
    /// Fails closed (<see cref="SecureDesktopStatus.IsSecure"/> = <c>true</c>) on NULL, error,
    /// or any desktop whose <c>UOI_NAME</c> is not <c>"Default"</c>.
    /// </summary>
    public SecureDesktopStatus QuerySecureDesktopStatus()
    {
        if (_sessionDisconnectedHint)
        {
            return UpdateState(
                DesktopState.Disconnected,
                new SecureDesktopStatus(true, "Disconnect", "session_disconnected"));
        }

        string? activeImage = TryGetForegroundProcessImageName();
        string? activeExe = string.IsNullOrEmpty(activeImage) ? null : Path.GetFileName(activeImage);

        using SafeDesktopHandle hDesk = NativeMethods.OpenInputDesktop(0, false, DesktopReadObjects);
        if (hDesk.IsInvalid)
        {
            int err = Marshal.GetLastWin32Error();
            DesktopState state = _sessionLockedHint ? DesktopState.LockScreen : DesktopState.UacSecureDesktop;
            return UpdateState(
                state,
                new SecureDesktopStatus(true, string.Empty, $"open_input_desktop_failed_{err}", activeImage));
        }

        if (!TryGetDesktopName(hDesk, out string desktopName))
        {
            return UpdateState(
                DesktopState.Unknown,
                SecureDesktopStatus.FailClosed("desktop_name_query_failed"));
        }

        bool isDefaultDesktop = string.Equals(desktopName, "Default", StringComparison.OrdinalIgnoreCase);
        if (!isDefaultDesktop)
        {
            DesktopState nonDefaultState;
            string reason;
            if (string.Equals(desktopName, "Disconnect", StringComparison.OrdinalIgnoreCase))
            {
                nonDefaultState = DesktopState.Disconnected;
                reason = "desktop_disconnected";
            }
            else if (_sessionLockedHint
                || (activeExe is not null && LockScreenImages.Contains(activeExe))
                || IsCurrentSessionLockedViaWts())
            {
                nonDefaultState = DesktopState.LockScreen;
                reason = "lock_screen_desktop";
            }
            else
            {
                nonDefaultState = DesktopState.UacSecureDesktop;
                reason = "uac_or_secure_desktop";
            }

            return UpdateState(
                nonDefaultState,
                new SecureDesktopStatus(true, desktopName, reason, activeImage));
        }

        if (activeExe is not null && UacOrCredentialImages.Contains(activeExe))
        {
            return UpdateState(
                DesktopState.UacSecureDesktop,
                new SecureDesktopStatus(true, desktopName, $"protected_process_{activeExe}", activeImage));
        }

        if (_sessionLockedHint || (activeExe is not null && LockScreenImages.Contains(activeExe)) || IsCurrentSessionLockedViaWts())
        {
            return UpdateState(
                DesktopState.LockScreen,
                new SecureDesktopStatus(true, desktopName, "session_locked", activeImage));
        }

        return UpdateState(
            DesktopState.Normal,
            new SecureDesktopStatus(false, desktopName, "normal_desktop", activeImage));
    }

    /// <inheritdoc />
    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }

        Stop();
        _disposed = true;
        _ready.Dispose();
    }

    private SecureDesktopStatus UpdateState(DesktopState state, SecureDesktopStatus status)
    {
        DesktopState prev = (DesktopState)Interlocked.Exchange(ref _currentDesktopStateInt, (int)state);
        if (prev != state)
        {
            try
            {
                SecureDesktopChanged?.Invoke(status);
            }
            catch (Exception ex) when (ex is not OutOfMemoryException)
            {
                _log.Write(LogLevel.Warning, nameof(WtsSessionMonitor), "SecureDesktopChanged listener failed.", ex);
            }
        }
        return status;
    }

    private void MessageLoop()
    {
        nint hwnd = nint.Zero;
        bool registeredWts = false;
        string className = $"AirCueWtsMonitor_{Environment.ProcessId}";
        nint hInstance = NativeMethods.GetModuleHandleW(null);

        try
        {
            uint tid = NativeMethods.GetCurrentThreadId();
            var wc = new WndClassExW
            {
                CbSize = (uint)Marshal.SizeOf<WndClassExW>(),
                LpfnWndProc = Marshal.GetFunctionPointerForDelegate(_wndProcDelegate),
                HInstance = hInstance,
                LpszClassName = className,
            };

            ushort atom = NativeMethods.RegisterClassExW(ref wc);
            if (atom == 0)
            {
                int err = Marshal.GetLastWin32Error();
                if (err != 1410) // ERROR_CLASS_ALREADY_EXISTS
                {
                    throw new Win32Exception(err, "RegisterClassExW failed for WtsSessionMonitor.");
                }
            }

            // Hidden top-level zero-size window receives WM_WTSSESSION_CHANGE reliably on all Win10/11 builds.
            hwnd = NativeMethods.CreateWindowExW(
                0,
                className,
                "AirCueSessionMonitor",
                0x80000000u, // WS_POPUP (hidden, no WS_VISIBLE)
                0, 0, 0, 0,
                nint.Zero,
                nint.Zero,
                hInstance,
                nint.Zero);
            if (hwnd == nint.Zero)
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateWindowExW failed for WtsSessionMonitor.");
            }

            registeredWts = NativeMethods.WTSRegisterSessionNotification(hwnd, NotifyForThisSession);
            if (!registeredWts)
            {
                _log.Write(LogLevel.Warning, nameof(WtsSessionMonitor), $"WTSRegisterSessionNotification failed (Win32={Marshal.GetLastWin32Error()}).");
            }

            _hwnd = hwnd;
            Volatile.Write(ref _threadId, tid);
            _ready.Set();

            while (!_stopRequested)
            {
                int res = NativeMethods.GetMessageW(out NativeMsg msg, nint.Zero, 0, 0);
                if (res <= 0)
                {
                    break;
                }
                _ = NativeMethods.TranslateMessage(ref msg);
                _ = NativeMethods.DispatchMessageW(ref msg);
            }
        }
        catch (Win32Exception ex)
        {
            _log.Write(LogLevel.Error, nameof(WtsSessionMonitor), "WtsSessionMonitor message loop failed.", ex);
            lock (_lifecycleLock)
            {
                if (ReferenceEquals(_messageThread, Thread.CurrentThread))
                {
                    _messageThread = null;
                    _threadId = 0;
                    _hwnd = nint.Zero;
                }
            }
            _ready.Set();
        }
        finally
        {
            if (registeredWts && hwnd != nint.Zero)
            {
                _ = NativeMethods.WTSUnRegisterSessionNotification(hwnd);
            }
            if (hwnd != nint.Zero)
            {
                _ = NativeMethods.DestroyWindow(hwnd);
            }
            lock (_lifecycleLock)
            {
                if (ReferenceEquals(_messageThread, Thread.CurrentThread))
                {
                    _messageThread = null;
                    _threadId = 0;
                    _hwnd = nint.Zero;
                }
            }
            GC.KeepAlive(_wndProcDelegate);
            _ready.Set();
        }
    }

    private nint WindowProc(nint hwnd, uint msg, nuint wParam, nint lParam)
    {
        if (msg == WmWtsSessionChange)
        {
            int eventCode = unchecked((int)wParam);
            switch (eventCode)
            {
                case WtsSessionLock:
                case WtsSessionLogoff:
                    _sessionLockedHint = true;
                    break;
                case WtsSessionUnlock:
                case WtsSessionLogon:
                    _sessionLockedHint = false;
                    break;
                case WtsConsoleDisconnect:
                case WtsRemoteDisconnect:
                    _sessionDisconnectedHint = true;
                    break;
                case WtsConsoleConnect:
                case WtsRemoteConnect:
                    _sessionDisconnectedHint = false;
                    break;
            }

            _ = QuerySecureDesktopStatus();
            return nint.Zero;
        }

        return NativeMethods.DefWindowProcW(hwnd, msg, wParam, lParam);
    }

    private static bool TryGetDesktopName(SafeDesktopHandle hDesk, out string desktopName)
    {
        desktopName = string.Empty;
        char[] buffer = new char[256];
        GCHandle handle = GCHandle.Alloc(buffer, GCHandleType.Pinned);
        try
        {
            if (!NativeMethods.GetUserObjectInformationW(
                    hDesk,
                    UoiName,
                    handle.AddrOfPinnedObject(),
                    (uint)(buffer.Length * sizeof(char)),
                    out uint needed)
                || needed == 0)
            {
                return false;
            }

            int charCount = (int)Math.Min(buffer.Length, needed / sizeof(char));
            int nul = Array.IndexOf(buffer, '\0', 0, charCount);
            desktopName = new string(buffer, 0, nul >= 0 ? nul : charCount);
            return desktopName.Length > 0;
        }
        finally
        {
            handle.Free();
        }
    }

    private static string? TryGetForegroundProcessImageName()
    {
        nint hwnd = NativeMethods.GetForegroundWindow();
        if (hwnd == nint.Zero)
        {
            return null;
        }

        _ = NativeMethods.GetWindowThreadProcessId(hwnd, out uint pid);
        if (pid == 0)
        {
            return null;
        }

        using SafeProcessHandle hProc = NativeMethods.OpenProcess(ProcessQueryLimitedInformation, false, pid);
        if (hProc.IsInvalid)
        {
            return null;
        }

        char[] buf = new char[1024];
        uint len = (uint)buf.Length;
        return NativeMethods.QueryFullProcessImageNameW(hProc, 0, buf, ref len) && len > 0
            ? new string(buf, 0, (int)len)
            : null;
    }

    private static unsafe bool IsCurrentSessionLockedViaWts()
    {
        if (!NativeMethods.WTSQuerySessionInformationW(
                nint.Zero,
                unchecked((uint)-1), // WTS_CURRENT_SESSION
                WtsSessionInfoEx,
                out nint buffer,
                out uint bytesReturned)
            || buffer == nint.Zero)
        {
            return false;
        }

        try
        {
            if (bytesReturned >= (uint)sizeof(WtsInfoExW))
            {
                WtsInfoExW info = *(WtsInfoExW*)buffer;
                if (info.Level == 1)
                {
                    return info.Data.WtsInfoExLevel1.SessionFlags == WtsSessionStateLock;
                }
            }
            return false;
        }
        finally
        {
            NativeMethods.WTSFreeMemory(buffer);
        }
    }

    private enum WtsConnectStateClass
    {
        Active = 0,
        Connected = 1,
        ConnectQuery = 2,
        Shadow = 3,
        Disconnected = 4,
        Idle = 5,
        Listen = 6,
        Reset = 7,
        Down = 8,
        Init = 9,
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private unsafe struct WtsInfoExLevel1W
    {
        public uint SessionId;
        public WtsConnectStateClass SessionState;
        public int SessionFlags;
        public fixed char WinStationName[33]; // WINSTATIONNAME_LENGTH (32) + 1
        public fixed char UserName[21];       // USERNAME_LENGTH (20) + 1
        public fixed char DomainName[18];     // DOMAIN_LENGTH (17) + 1
        public long LogonTime;
        public long ConnectTime;
        public long DisconnectTime;
        public long LastInputTime;
        public long CurrentTime;
        public uint IncomingBytes;
        public uint OutgoingBytes;
        public uint IncomingFrames;
        public uint OutgoingFrames;
        public uint IncomingCompressedBytes;
        public uint OutgoingCompressedBytes;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct WtsInfoExLevelW
    {
        public WtsInfoExLevel1W WtsInfoExLevel1;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct WtsInfoExW
    {
        public uint Level;
        public WtsInfoExLevelW Data;
    }

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate nint WndProcDelegate(nint hwnd, uint msg, nuint wParam, nint lParam);

    private sealed class SafeDesktopHandle : SafeHandleZeroOrMinusOneIsInvalid
    {
        private SafeDesktopHandle() : base(ownsHandle: true)
        {
        }

        protected override bool ReleaseHandle() => NativeMethods.CloseDesktop(handle);
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct WndClassExW
    {
        public uint CbSize;
        public uint Style;
        public nint LpfnWndProc;
        public int CbClsExtra;
        public int CbWndExtra;
        public nint HInstance;
        public nint HIcon;
        public nint HCursor;
        public nint HbrBackground;
        public string? LpszMenuName;
        public string LpszClassName;
        public nint HIconSm;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct NativeMsg
    {
        public nint Hwnd;
        public uint Message;
        public nuint WParam;
        public nint LParam;
        public uint Time;
        public int PtX;
        public int PtY;
        public uint LPrivate;
    }

    private static class NativeMethods
    {
        [DllImport("wtsapi32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool WTSRegisterSessionNotification(nint hWnd, uint dwFlags);

        [DllImport("wtsapi32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool WTSUnRegisterSessionNotification(nint hWnd);

        [DllImport("wtsapi32.dll", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool WTSQuerySessionInformationW(
            nint hServer,
            uint sessionId,
            int wtsInfoClass,
            out nint ppBuffer,
            out uint pBytesReturned);

        [DllImport("wtsapi32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern void WTSFreeMemory(nint pMemory);

        [DllImport("user32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern SafeDesktopHandle OpenInputDesktop(uint dwFlags, [MarshalAs(UnmanagedType.Bool)] bool fInherit, uint dwDesiredAccess);

        [DllImport("user32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool CloseDesktop(nint hDesktop);

        [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool GetUserObjectInformationW(
            SafeDesktopHandle hObj,
            int nIndex,
            nint pvInfo,
            uint nLength,
            out uint lpnLengthNeeded);

        [DllImport("user32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nint GetForegroundWindow();

        [DllImport("user32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern uint GetWindowThreadProcessId(nint hWnd, out uint lpdwProcessId);

        [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern ushort RegisterClassExW(ref WndClassExW lpwcx);

        [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nint CreateWindowExW(
            uint dwExStyle,
            string lpClassName,
            string lpWindowName,
            uint dwStyle,
            int x, int y, int nWidth, int nHeight,
            nint hWndParent,
            nint hMenu,
            nint hInstance,
            nint lpParam);

        [DllImport("user32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool DestroyWindow(nint hWnd);

        [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nint DefWindowProcW(nint hWnd, uint msg, nuint wParam, nint lParam);

        [DllImport("user32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern int GetMessageW(out NativeMsg lpMsg, nint hWnd, uint wMsgFilterMin, uint wMsgFilterMax);

        [DllImport("user32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool TranslateMessage(ref NativeMsg lpMsg);

        [DllImport("user32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nint DispatchMessageW(ref NativeMsg lpMsg);

        [DllImport("user32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool PostThreadMessageW(uint idThread, uint msg, nuint wParam, nint lParam);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern SafeProcessHandle OpenProcess(uint dwDesiredAccess, [MarshalAs(UnmanagedType.Bool)] bool bInheritHandle, uint dwProcessId);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool QueryFullProcessImageNameW(SafeProcessHandle hProcess, uint dwFlags, [Out] char[] lpExeName, ref uint lpdwSize);

        [DllImport("kernel32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern uint GetCurrentThreadId();

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nint GetModuleHandleW(string? lpModuleName);
    }
}
