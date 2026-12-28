using System.Collections.Concurrent;
using System.ComponentModel;
using System.Runtime.InteropServices;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;

namespace AirCue.Platform.Windows.Input;

/// <summary>
/// Manages Win32 <c>RegisterHotKey</c> / <c>UnregisterHotKey</c> bindings on a dedicated hidden
/// message-only window thread and combines live registration probing with <see cref="PowerToysConflictDetector"/>.
/// </summary>
public sealed class GlobalHotkeyManager : IDisposable
{
    private const uint WmHotkey = 0x0312;
    private const uint WmAppExecute = 0x8001;
    private const uint WmQuit = 0x0012;
    private const nint HwndMessage = -3;

    private const uint ModAlt = 0x0001;
    private const uint ModControl = 0x0002;
    private const uint ModShift = 0x0004;
    private const uint ModWin = 0x0008;
    private const uint ModNoRepeat = 0x4000;
    private const int ErrorHotkeyAlreadyRegistered = 1409;

    private readonly PowerToysConflictDetector _conflictDetector;
    private readonly ILogSink _log;
    private readonly ConcurrentQueue<global::System.Action> _pendingOps = new();
    private readonly Dictionary<int, string> _registeredIds = [];
    private readonly Lock _lifecycleLock = new();
    private readonly ManualResetEventSlim _ready = new(false);

    private Thread? _pumpThread;
    private nint _hwnd;
    private uint _threadId;
    private int _nextHotkeyId = 0x4100;
    private volatile bool _stopRequested;
    private bool _disposed;

    /// <summary>Raised when a registered global hotkey fires, passing its logical binding ID.</summary>
    public event Action<string>? HotkeyPressed;

    /// <summary>Initializes a new global hotkey manager.</summary>
    public GlobalHotkeyManager(PowerToysConflictDetector? conflictDetector = null, ILogSink? log = null)
    {
        _conflictDetector = conflictDetector ?? new PowerToysConflictDetector();
        _log = log ?? NullLogSink.Instance;
    }

    /// <summary>Registers a global shortcut binding. Returns <c>false</c> if already claimed by another app or OS.</summary>
    public Task<bool> RegisterAsync(HotkeyBinding binding, CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ArgumentNullException.ThrowIfNull(binding);

        if (!TryTranslateBinding(binding.Keys, out uint modifiers, out uint vk))
        {
            return Task.FromResult(false);
        }

        EnsurePumpStarted();
        int id = Interlocked.Increment(ref _nextHotkeyId);
        return InvokeOnPumpAsync(() =>
        {
            bool ok = NativeMethods.RegisterHotKey(_hwnd, id, modifiers | ModNoRepeat, vk);
            if (ok)
            {
                _registeredIds[id] = binding.Id;
                return true;
            }

            int err = Marshal.GetLastWin32Error();
            if (err != ErrorHotkeyAlreadyRegistered)
            {
                _log.Write(LogLevel.Warning, nameof(GlobalHotkeyManager), $"RegisterHotKey failed for '{binding.Id}' (Win32={err}).");
            }
            return false;
        }, ct);
    }

    /// <summary>Unregisters a previously registered binding by logical ID.</summary>
    public Task UnregisterAsync(string bindingId, CancellationToken ct = default)
    {
        if (_disposed || _hwnd == nint.Zero)
        {
            return Task.CompletedTask;
        }

        return InvokeOnPumpAsync(() =>
        {
            foreach (var kv in _registeredIds.Where(p => string.Equals(p.Value, bindingId, StringComparison.Ordinal)).ToList())
            {
                _ = NativeMethods.UnregisterHotKey(_hwnd, kv.Key);
                _registeredIds.Remove(kv.Key);
            }
            return true;
        }, ct);
    }

    /// <summary>
    /// Scans requested global shortcuts using both <see cref="PowerToysConflictDetector"/> and a live
    /// non-destructive <c>RegisterHotKey</c> + immediate <c>UnregisterHotKey</c> probe.
    /// </summary>
    public async Task<IReadOnlyList<HotkeyConflict>> ScanConflictsAsync(
        IReadOnlyList<HotkeyBinding> bindings,
        CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ArgumentNullException.ThrowIfNull(bindings);

        var known = (await _conflictDetector.DetectConflictsAsync(bindings, ct).ConfigureAwait(false)).ToList();
        var seenIds = new HashSet<string>(known.Select(c => c.Requested.Id), StringComparer.Ordinal);

        if (bindings.Any(b => b.IsGlobal && !seenIds.Contains(b.Id)))
        {
            EnsurePumpStarted();
            foreach (HotkeyBinding binding in bindings)
            {
                ct.ThrowIfCancellationRequested();
                if (!binding.IsGlobal || seenIds.Contains(binding.Id))
                {
                    continue;
                }

                if (_registeredIds.Values.Contains(binding.Id, StringComparer.Ordinal))
                {
                    continue;
                }

                if (!TryTranslateBinding(binding.Keys, out uint modifiers, out uint vk))
                {
                    continue;
                }

                int probeId = Interlocked.Increment(ref _nextHotkeyId);
                int probeErr = await InvokeOnPumpAsync(() =>
                {
                    if (NativeMethods.RegisterHotKey(_hwnd, probeId, modifiers | ModNoRepeat, vk))
                    {
                        _ = NativeMethods.UnregisterHotKey(_hwnd, probeId);
                        return 0;
                    }
                    return Marshal.GetLastWin32Error();
                }, ct).ConfigureAwait(false);

                if (probeErr == ErrorHotkeyAlreadyRegistered)
                {
                    known.Add(new HotkeyConflict(
                        binding,
                        "Active Win32 Application",
                        "Live RegisterHotKey probe reported ERROR_HOTKEY_ALREADY_REGISTERED (1409)."));
                }
            }
        }

        return known;
    }

    /// <inheritdoc />
    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }

        lock (_lifecycleLock)
        {
            _stopRequested = true;
            uint tid = Volatile.Read(ref _threadId);
            if (tid != 0)
            {
                _ = NativeMethods.PostThreadMessageW(tid, WmQuit, 0, 0);
            }

            if (_pumpThread is not null && Thread.CurrentThread != _pumpThread)
            {
                _pumpThread.Join(TimeSpan.FromSeconds(3));
            }

            _pumpThread = null;
            _hwnd = nint.Zero;
            _threadId = 0;
            _disposed = true;
        }

        _ready.Dispose();
    }

    private void EnsurePumpStarted()
    {
        lock (_lifecycleLock)
        {
            if (_pumpThread is not null && _hwnd != nint.Zero)
            {
                return;
            }

            _stopRequested = false;
            _ready.Reset();
            _pumpThread = new Thread(PumpMain)
            {
                Name = "AirCue.GlobalHotkeyPump",
                IsBackground = true,
            };
            _pumpThread.Start();

            if (!_ready.Wait(TimeSpan.FromSeconds(5)) || _hwnd == nint.Zero)
            {
                throw new InvalidOperationException("Failed to initialize message-only window for global hotkeys.");
            }
        }
    }

    private Task<T> InvokeOnPumpAsync<T>(Func<T> action, CancellationToken ct)
    {
        var tcs = new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously);
        using CancellationTokenRegistration reg = ct.Register(() => tcs.TrySetCanceled(ct));

        _pendingOps.Enqueue(() =>
        {
            if (tcs.Task.IsCanceled)
            {
                return;
            }
            try
            {
                tcs.TrySetResult(action());
            }
            catch (Exception ex) when (ex is not OutOfMemoryException)
            {
                tcs.TrySetException(ex);
            }
        });

        uint tid = Volatile.Read(ref _threadId);
        if (tid != 0)
        {
            _ = NativeMethods.PostThreadMessageW(tid, WmAppExecute, 0, 0);
        }
        else
        {
            tcs.TrySetException(new InvalidOperationException("Hotkey pump thread is not running."));
        }

        return tcs.Task;
    }

    private void PumpMain()
    {
        nint hwnd = nint.Zero;
        try
        {
            uint tid = NativeMethods.GetCurrentThreadId();
            hwnd = NativeMethods.CreateWindowExW(
                0,
                "STATIC",
                "AirCueHotkeyHost",
                0,
                0, 0, 0, 0,
                HwndMessage,
                nint.Zero,
                NativeMethods.GetModuleHandleW(null),
                nint.Zero);
            if (hwnd == nint.Zero)
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateWindowExW(HWND_MESSAGE) failed.");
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

                if (msg.Message == WmAppExecute)
                {
                    while (_pendingOps.TryDequeue(out global::System.Action? op))
                    {
                        op();
                    }
                    continue;
                }

                if (msg.Message == WmHotkey)
                {
                    int id = unchecked((int)msg.WParam);
                    if (_registeredIds.TryGetValue(id, out string? bindingId))
                    {
                        try
                        {
                            HotkeyPressed?.Invoke(bindingId);
                        }
                        catch (Exception ex) when (ex is not OutOfMemoryException)
                        {
                            _log.Write(LogLevel.Warning, nameof(GlobalHotkeyManager), $"HotkeyPressed handler failed for '{bindingId}'.", ex);
                        }
                    }
                    continue;
                }

                _ = NativeMethods.TranslateMessage(ref msg);
                _ = NativeMethods.DispatchMessageW(ref msg);
            }
        }
        finally
        {
            if (hwnd != nint.Zero)
            {
                foreach (int id in _registeredIds.Keys)
                {
                    _ = NativeMethods.UnregisterHotKey(hwnd, id);
                }
                _registeredIds.Clear();
                _ = NativeMethods.DestroyWindow(hwnd);
            }

            _ready.Set();
        }
    }

    private static bool TryTranslateBinding(IReadOnlyList<string> keys, out uint modifiers, out uint vk)
    {
        modifiers = 0;
        vk = 0;
        if (keys.Count == 0)
        {
            return false;
        }

        foreach (string raw in keys)
        {
            string token = (raw ?? string.Empty).Trim().ToUpperInvariant();
            switch (token)
            {
                case "CTRL" or "CONTROL" or "LCTRL" or "RCTRL":
                    modifiers |= ModControl;
                    break;
                case "ALT" or "OPTION" or "MENU" or "LALT" or "RALT":
                    modifiers |= ModAlt;
                    break;
                case "SHIFT" or "LSHIFT" or "RSHIFT":
                    modifiers |= ModShift;
                    break;
                case "WIN" or "WINDOWS" or "SUPER" or "META" or "LWIN" or "RWIN":
                    modifiers |= ModWin;
                    break;
                default:
                    if (!SendInputInjector.TryResolveVirtualKey(token, out ushort resolved, out _))
                    {
                        return false;
                    }
                    vk = resolved;
                    break;
            }
        }

        return vk != 0;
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
        [DllImport("user32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool RegisterHotKey(nint hWnd, int id, uint fsModifiers, uint vk);

        [DllImport("user32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool UnregisterHotKey(nint hWnd, int id);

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

        [DllImport("kernel32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern uint GetCurrentThreadId();

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nint GetModuleHandleW(string? lpModuleName);
    }
}
