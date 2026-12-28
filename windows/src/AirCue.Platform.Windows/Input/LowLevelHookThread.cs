using System.ComponentModel;
using System.Runtime.InteropServices;
using AirCue.Core.Interfaces;

namespace AirCue.Platform.Windows.Input;

/// <summary>Classification of the voice trigger hotkey interaction mode.</summary>
public enum VoiceTriggerMode
{
    /// <summary>Key held longer than 350ms and released (push-to-talk).</summary>
    PushToTalk,
    /// <summary>Key tapped and released within 350ms (toggle listening on/off).</summary>
    Toggle,
}

/// <summary>Configuration for the physical voice trigger hotkey monitored by <see cref="LowLevelHookThread"/>.</summary>
/// <param name="VirtualKey">Primary virtual key code (default <c>VK_RMENU</c> = Right Alt, 0xA5).</param>
/// <param name="RequireCtrl">Require physical Ctrl modifier held.</param>
/// <param name="RequireAlt">Require physical Alt modifier held.</param>
/// <param name="RequireShift">Require physical Shift modifier held.</param>
/// <param name="PushToTalkThresholdMs">Press-to-release duration above which the gesture counts as push-to-talk (default 350ms).</param>
public sealed record VoiceTriggerHotkey(
    uint VirtualKey = VoiceTriggerHotkey.DefaultVirtualKey,
    bool RequireCtrl = false,
    bool RequireAlt = false,
    bool RequireShift = false,
    int PushToTalkThresholdMs = 350)
{
    /// <summary>Canonical default push-to-talk virtual key (<c>VK_RMENU</c> = Right Alt, 0xA5).</summary>
    public const uint DefaultVirtualKey = 0xA5u;

    /// <summary>Canonical display label for the default push-to-talk trigger.</summary>
    public const string DefaultDisplayLabel = "Right Alt";

    /// <summary>Canonical key token sequence for the default push-to-talk trigger.</summary>
    public static readonly string[] DefaultCanonicalKeys = ["RALT"];
}

/// <summary>
/// Dedicated high-priority Win32 message-pump thread hosting <c>WH_KEYBOARD_LL</c> and <c>WH_MOUSE_LL</c>.
/// Hook callbacks are strictly wait-free: they filter injected events (<c>LLKHF_INJECTED</c>,
/// <c>LLKHF_LOWER_IL_INJECTED</c>, <c>LLMHF_INJECTED</c>, <c>LLMHF_LOWER_IL_INJECTED</c>) and AirCue's
/// sentinel/nonce <c>dwExtraInfo</c>, then enqueue value structs into a lock-free bounded ring buffer
/// to stay far below Windows' <c>LowLevelHooksTimeout</c>.
/// </summary>
public sealed class LowLevelHookThread : IDisposable
{
    private const int WhKeyboardLl = 13;
    private const int WhMouseLl = 14;
    private const uint WmQuit = 0x0012;
    private const uint WmKeyDown = 0x0100;
    private const uint WmKeyUp = 0x0101;
    private const uint WmSysKeyDown = 0x0104;
    private const uint WmSysKeyUp = 0x0105;
    private const uint PmNoRemove = 0x0000;

    private const uint LlkhfLowerIlInjected = 0x00000002;
    private const uint LlkhfInjected = 0x00000010;
    private const uint LlmhfInjected = 0x00000001;
    private const uint LlmhfLowerIlInjected = 0x00000002;

    private const uint VkLControl = 0xA2;
    private const uint VkRControl = 0xA3;
    private const uint VkControl = 0x11;
    private const uint VkLMenu = 0xA4;
    private const uint VkRMenu = 0xA5;
    private const uint VkMenu = 0x12;
    private const uint VkLShift = 0xA0;
    private const uint VkRShift = 0xA1;
    private const uint VkShift = 0x10;

    // Power-of-two capacity for branchless mask wrap.
    private const int RingCapacity = 1024;
    private const int RingMask = RingCapacity - 1;

    private static readonly int KeyboardFlagsOffset = (int)Marshal.OffsetOf<KbdLlHookStruct>(nameof(KbdLlHookStruct.Flags));
    private static readonly int KeyboardVkOffset = (int)Marshal.OffsetOf<KbdLlHookStruct>(nameof(KbdLlHookStruct.VkCode));
    private static readonly int KeyboardExtraInfoOffset = (int)Marshal.OffsetOf<KbdLlHookStruct>(nameof(KbdLlHookStruct.DwExtraInfo));
    private static readonly int MouseFlagsOffset = (int)Marshal.OffsetOf<MsLlHookStruct>(nameof(MsLlHookStruct.Flags));
    private static readonly int MouseExtraInfoOffset = (int)Marshal.OffsetOf<MsLlHookStruct>(nameof(MsLlHookStruct.DwExtraInfo));

    private readonly PhysicalTypingGate _typingGate;
    private readonly nuint _expectedExtraInfoNonce;
    private readonly INanoClock _clock;
    private readonly ILogSink _log;
    private readonly VoiceTriggerHotkey _triggerHotkey;

    private readonly RawHookEvent[] _ring = new RawHookEvent[RingCapacity];
    private int _writeIndex;
    private int _readIndex;
    private int _signalPending;
    private long _droppedEvents;

    private readonly AutoResetEvent _eventAvailable = new(false);
    private readonly ManualResetEventSlim _ready = new(false);
    private readonly Lock _lifecycleLock = new();

    // Strong references prevent GC collection while native hooks are installed.
    private readonly LowLevelProc _keyboardProcDelegate;
    private readonly LowLevelProc _mouseProcDelegate;

    private Thread? _hookThread;
    private Thread? _consumerThread;
    private uint _hookThreadId;
    private Exception? _startupError;
    private volatile bool _stopRequested;
    private bool _running;
    private bool _disposed;

    // Consumer-thread-only hotkey state machine (no locking required).
    private bool _ctrlDown;
    private bool _altDown;
    private bool _shiftDown;
    private bool _triggerHeld;
    private bool _toggleActive;
    private bool _startedFromOffState;
    private long _triggerDownNs;

    /// <summary>Raised when hold-to-talk / voice capture active state changes.</summary>
    public event Action<bool>? HoldToTalkChanged;

    /// <summary>Raised with the classified interaction mode (<see cref="VoiceTriggerMode.PushToTalk"/> vs <see cref="VoiceTriggerMode.Toggle"/>).</summary>
    public event Action<VoiceTriggerMode, bool>? VoiceTriggerChanged;

    /// <summary>Initializes a new low-level hook thread.</summary>
    public LowLevelHookThread(
        PhysicalTypingGate typingGate,
        nuint expectedExtraInfoNonce,
        VoiceTriggerHotkey? triggerHotkey = null,
        INanoClock? clock = null,
        ILogSink? log = null)
    {
        ArgumentNullException.ThrowIfNull(typingGate);
        _typingGate = typingGate;
        _expectedExtraInfoNonce = expectedExtraInfoNonce;
        _triggerHotkey = triggerHotkey ?? new VoiceTriggerHotkey();
        _clock = clock ?? SystemNanoClock.Shared;
        _log = log ?? NullLogSink.Instance;
        _keyboardProcDelegate = KeyboardHookProc;
        _mouseProcDelegate = MouseHookProc;
    }

    /// <summary>True when both low-level hooks are actively pumping messages.</summary>
    public bool IsRunning
    {
        get
        {
            lock (_lifecycleLock)
            {
                return _running;
            }
        }
    }

    /// <summary>Number of hook events dropped because the bounded ring buffer was full.</summary>
    public long DroppedEventCount => Interlocked.Read(ref _droppedEvents);

    /// <summary>True when toggle mode is currently latched on.</summary>
    public bool IsToggleActive => Volatile.Read(ref _toggleActive);

    /// <summary>Starts the high-priority hook thread and bounded ring consumer thread.</summary>
    public void Start()
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        lock (_lifecycleLock)
        {
            if (_running)
            {
                return;
            }

            _stopRequested = false;
            _startupError = null;
            _ready.Reset();
            Volatile.Write(ref _writeIndex, 0);
            Volatile.Write(ref _readIndex, 0);
            Volatile.Write(ref _signalPending, 0);

            _consumerThread = new Thread(ConsumerLoop)
            {
                Name = "AirCue.LowLevelHookConsumer",
                IsBackground = true,
                Priority = ThreadPriority.AboveNormal,
            };
            _consumerThread.Start();

            _hookThread = new Thread(HookThreadMain)
            {
                Name = "AirCue.LowLevelHookPump",
                IsBackground = true,
                Priority = ThreadPriority.Highest,
            };
            _hookThread.Start();

            _ready.Wait(TimeSpan.FromSeconds(5));
            if (_startupError is not null)
            {
                StopInternal();
                throw _startupError;
            }

            if (_hookThreadId == 0)
            {
                StopInternal();
                throw new InvalidOperationException("Low-level hook message pump failed to initialize within timeout.");
            }

            _running = true;
        }
    }

    /// <summary>Unhooks <c>WH_KEYBOARD_LL</c>/<c>WH_MOUSE_LL</c> and joins background threads.</summary>
    public void Stop()
    {
        lock (_lifecycleLock)
        {
            StopInternal();
        }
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
        _eventAvailable.Dispose();
        _ready.Dispose();
    }

    private void StopInternal()
    {
        _stopRequested = true;
        uint tid = Volatile.Read(ref _hookThreadId);
        if (tid != 0)
        {
            _ = NativeMethods.PostThreadMessageW(tid, WmQuit, 0, 0);
        }

        _eventAvailable.Set();

        if (_hookThread is not null && Thread.CurrentThread != _hookThread)
        {
            _hookThread.Join(TimeSpan.FromSeconds(3));
        }

        if (_consumerThread is not null && Thread.CurrentThread != _consumerThread)
        {
            _consumerThread.Join(TimeSpan.FromSeconds(3));
        }

        _hookThread = null;
        _consumerThread = null;
        _hookThreadId = 0;
        _running = false;
    }

    private void HookThreadMain()
    {
        nint kbdHook = nint.Zero;
        nint mouseHook = nint.Zero;
        try
        {
            // Force Win32 message queue creation before signaling readiness.
            _ = NativeMethods.PeekMessageW(out _, nint.Zero, 0, 0, PmNoRemove);
            uint threadId = NativeMethods.GetCurrentThreadId();
            nint moduleHandle = NativeMethods.GetModuleHandleW(null);

            kbdHook = NativeMethods.SetWindowsHookExW(WhKeyboardLl, _keyboardProcDelegate, moduleHandle, 0);
            if (kbdHook == nint.Zero)
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "SetWindowsHookExW(WH_KEYBOARD_LL) failed.");
            }

            mouseHook = NativeMethods.SetWindowsHookExW(WhMouseLl, _mouseProcDelegate, moduleHandle, 0);
            if (mouseHook == nint.Zero)
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "SetWindowsHookExW(WH_MOUSE_LL) failed.");
            }

            Volatile.Write(ref _hookThreadId, threadId);
            _ready.Set();

            while (!_stopRequested)
            {
                int status = NativeMethods.GetMessageW(out NativeMsg msg, nint.Zero, 0, 0);
                if (status <= 0)
                {
                    break;
                }

                _ = NativeMethods.TranslateMessage(ref msg);
                _ = NativeMethods.DispatchMessageW(ref msg);
            }
        }
        catch (Exception ex) when (ex is Win32Exception or InvalidOperationException)
        {
            _startupError = ex;
            _ready.Set();
        }
        finally
        {
            if (mouseHook != nint.Zero)
            {
                _ = NativeMethods.UnhookWindowsHookEx(mouseHook);
            }
            if (kbdHook != nint.Zero)
            {
                _ = NativeMethods.UnhookWindowsHookEx(kbdHook);
            }

            GC.KeepAlive(_keyboardProcDelegate);
            GC.KeepAlive(_mouseProcDelegate);
        }
    }

    // WAIT-FREE, ZERO-ALLOCATION, NON-BLOCKING keyboard hook callback.
    private nint KeyboardHookProc(int nCode, nint wParam, nint lParam)
    {
        if (nCode >= 0 && lParam != nint.Zero)
        {
            uint flags = unchecked((uint)Marshal.ReadInt32(lParam, KeyboardFlagsOffset));
            nuint extraInfo = unchecked((nuint)Marshal.ReadIntPtr(lParam, KeyboardExtraInfoOffset));

            if (!IsInjectedOrSelfKeyboard(flags, extraInfo, _expectedExtraInfoNonce))
            {
                uint msg = unchecked((uint)wParam);
                bool isDown = msg is WmKeyDown or WmSysKeyDown;
                bool isUp = msg is WmKeyUp or WmSysKeyUp;
                if (isDown || isUp)
                {
                    uint vkCode = unchecked((uint)Marshal.ReadInt32(lParam, KeyboardVkOffset));
                    long nowNs = _clock.NowUptimeNs;
                    if (isDown)
                    {
                        _typingGate.RecordPhysicalKeyDown(nowNs);
                    }

                    EnqueueWaitFree(new RawHookEvent(
                        isDown ? RawEventKind.KeyDown : RawEventKind.KeyUp,
                        vkCode,
                        nowNs));
                }
            }
        }

        return NativeMethods.CallNextHookEx(nint.Zero, nCode, wParam, lParam);
    }

    // WAIT-FREE, ZERO-ALLOCATION, NON-BLOCKING mouse hook callback.
    private nint MouseHookProc(int nCode, nint wParam, nint lParam)
    {
        if (nCode >= 0 && lParam != nint.Zero)
        {
            uint flags = unchecked((uint)Marshal.ReadInt32(lParam, MouseFlagsOffset));
            nuint extraInfo = unchecked((nuint)Marshal.ReadIntPtr(lParam, MouseExtraInfoOffset));

            if (!IsInjectedOrSelfMouse(flags, extraInfo, _expectedExtraInfoNonce))
            {
                long nowNs = _clock.NowUptimeNs;
                _typingGate.RecordPhysicalPointerEvent(nowNs);
            }
        }

        return NativeMethods.CallNextHookEx(nint.Zero, nCode, wParam, lParam);
    }

    private void EnqueueWaitFree(in RawHookEvent ev)
    {
        int write = Volatile.Read(ref _writeIndex);
        int read = Volatile.Read(ref _readIndex);
        if (unchecked(write - read) >= RingCapacity)
        {
            Interlocked.Increment(ref _droppedEvents);
            return;
        }

        _ring[write & RingMask] = ev;
        Volatile.Write(ref _writeIndex, unchecked(write + 1));

        if (Interlocked.Exchange(ref _signalPending, 1) == 0)
        {
            _eventAvailable.Set();
        }
    }

    private void ConsumerLoop()
    {
        while (!_stopRequested)
        {
            _eventAvailable.WaitOne(250);
            Volatile.Write(ref _signalPending, 0);
            DrainRing();
        }

        DrainRing();
    }

    private void DrainRing()
    {
        while (true)
        {
            int read = Volatile.Read(ref _readIndex);
            int write = Volatile.Read(ref _writeIndex);
            if (read == write)
            {
                return;
            }

            RawHookEvent ev = _ring[read & RingMask];
            Volatile.Write(ref _readIndex, unchecked(read + 1));
            ProcessKeyEvent(ev);
        }
    }

    private void ProcessKeyEvent(in RawHookEvent ev)
    {
        bool isDown = ev.Kind == RawEventKind.KeyDown;
        UpdateModifierState(ev.VirtualKey, isDown);

        if (ev.VirtualKey == _triggerHotkey.VirtualKey)
        {
            if (isDown)
            {
                if (!_triggerHeld && ModifiersMatch())
                {
                    _triggerHeld = true;
                    _triggerDownNs = ev.UptimeNs;
                    _startedFromOffState = !_toggleActive;
                    if (_startedFromOffState)
                    {
                        EmitHoldToTalk(true);
                    }
                }
            }
            else if (_triggerHeld)
            {
                _triggerHeld = false;
                double heldMs = Math.Max(0.0, (ev.UptimeNs - _triggerDownNs) / 1_000_000.0);
                if (heldMs > _triggerHotkey.PushToTalkThresholdMs)
                {
                    // Hold > 350ms: Push-to-Talk release ends capture immediately.
                    Volatile.Write(ref _toggleActive, false);
                    EmitVoiceTrigger(VoiceTriggerMode.PushToTalk, false);
                    EmitHoldToTalk(false);
                }
                else
                {
                    // Short tap <= 350ms: Toggle mode flips active state cleanly.
                    bool nextToggle = _startedFromOffState;
                    Volatile.Write(ref _toggleActive, nextToggle);
                    EmitVoiceTrigger(VoiceTriggerMode.Toggle, nextToggle);
                    if (!nextToggle)
                    {
                        EmitHoldToTalk(false);
                    }
                }
            }
        }
    }

    private void UpdateModifierState(uint vk, bool isDown)
    {
        switch (vk)
        {
            case VkControl or VkLControl or VkRControl:
                _ctrlDown = isDown;
                break;
            case VkMenu or VkLMenu or VkRMenu:
                _altDown = isDown;
                break;
            case VkShift or VkLShift or VkRShift:
                _shiftDown = isDown;
                break;
        }
    }

    private bool ModifiersMatch()
    {
        bool ctrlOk = _triggerHotkey.RequireCtrl == _ctrlDown;
        bool altOk = _triggerHotkey.RequireAlt == _altDown || _triggerHotkey.VirtualKey is VkLMenu or VkRMenu or VkMenu;
        bool shiftOk = _triggerHotkey.RequireShift == _shiftDown;
        return ctrlOk && altOk && shiftOk;
    }

    private void EmitHoldToTalk(bool active)
    {
        try
        {
            HoldToTalkChanged?.Invoke(active);
        }
        catch (Exception ex) when (ex is not OutOfMemoryException)
        {
            _log.Write(LogLevel.Warning, nameof(LowLevelHookThread), "HoldToTalkChanged handler failed.", ex);
        }
    }

    private void EmitVoiceTrigger(VoiceTriggerMode mode, bool active)
    {
        try
        {
            VoiceTriggerChanged?.Invoke(mode, active);
        }
        catch (Exception ex) when (ex is not OutOfMemoryException)
        {
            _log.Write(LogLevel.Warning, nameof(LowLevelHookThread), "VoiceTriggerChanged handler failed.", ex);
        }
    }

    private static bool IsInjectedOrSelfKeyboard(uint flags, nuint extraInfo, nuint expectedNonce) =>
        (flags & (LlkhfInjected | LlkhfLowerIlInjected)) != 0
        || extraInfo == expectedNonce
        || SendInputInjector.IsSentinelTagged(extraInfo);

    private static bool IsInjectedOrSelfMouse(uint flags, nuint extraInfo, nuint expectedNonce) =>
        (flags & (LlmhfInjected | LlmhfLowerIlInjected)) != 0
        || extraInfo == expectedNonce
        || SendInputInjector.IsSentinelTagged(extraInfo);

    private enum RawEventKind : byte
    {
        KeyDown = 1,
        KeyUp = 2,
    }

    private readonly record struct RawHookEvent(RawEventKind Kind, uint VirtualKey, long UptimeNs);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate nint LowLevelProc(int nCode, nint wParam, nint lParam);

    [StructLayout(LayoutKind.Sequential)]
    private struct KbdLlHookStruct
    {
        public uint VkCode;
        public uint ScanCode;
        public uint Flags;
        public uint Time;
        public nuint DwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MsLlHookStruct
    {
        public int PtX;
        public int PtY;
        public uint MouseData;
        public uint Flags;
        public uint Time;
        public nuint DwExtraInfo;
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
        public static extern nint SetWindowsHookExW(int idHook, LowLevelProc lpfn, nint hmod, uint dwThreadId);

        [DllImport("user32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool UnhookWindowsHookEx(nint hhk);

        [DllImport("user32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nint CallNextHookEx(nint hhk, int nCode, nint wParam, nint lParam);

        [DllImport("user32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern int GetMessageW(out NativeMsg lpMsg, nint hWnd, uint wMsgFilterMin, uint wMsgFilterMax);

        [DllImport("user32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool PeekMessageW(out NativeMsg lpMsg, nint hWnd, uint wMsgFilterMin, uint wMsgFilterMax, uint wRemoveMsg);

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
