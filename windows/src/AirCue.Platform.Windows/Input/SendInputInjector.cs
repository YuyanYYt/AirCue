using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Core.Live;

namespace AirCue.Platform.Windows.Input;

/// <summary>
/// Windows 11 <c>SendInput</c> implementation of <see cref="IInputInjector"/>.
/// Tags every synthetic event with sentinel tag <c>0x41494355</c> (<c>"AICU"</c>) combined with a
/// per-process CSPRNG <c>dwExtraInfo</c> nonce, detects UIPI <c>ERROR_ACCESS_DENIED</c> failures,
/// re-checks focus/cancellation/secure-desktop state immediately before every multi-segment Unicode chunk,
/// and performs privacy-flagged clipboard fallback checking and restoring monitor-excluded/sensitive flags.
/// </summary>
/// <remarks>
/// Cursor restore or warp operations via <c>SendInput</c> may still emit <c>WM_MOUSEMOVE</c> or
/// <c>WM_MOUSELEAVE</c> in target applications.
/// </remarks>
public sealed class SendInputInjector : IInputInjector, IDisposable
{
    /// <summary>Fixed 32-bit ASCII sentinel tag (<c>"AICU"</c>) embedded in <c>dwExtraInfo</c>.</summary>
    public const uint SentinelTag = 0x41494355u;

    /// <summary>Win32 <c>ERROR_ACCESS_DENIED</c> indicating UIPI or privilege rejection.</summary>
    public const int ErrorAccessDenied = 5;

    private const int UnicodeSegmentUtf16Limit = 16;
    private const int ClipboardFallbackThreshold = 64;
    private const int MaxSavedClipboardBytes = 8 * 1024 * 1024;
    private const int PostPasteRestoreDelayMs = 300;
    private const int WheelDelta = 120;
    private const int MinKeyHoldMs = 25;
    private const int MaxKeyHoldMs = 2500;
    private const int DefaultKeyHoldMs = 18;
    private const int MaxHoldSliceMs = 12;
    private const uint DesktopReadObjects = 0x0001;
    private const int UoiName = 2;

    private const uint InputMouse = 0;
    private const uint InputKeyboard = 1;

    private const uint MouseEventFMove = 0x0001;
    private const uint MouseEventFLeftDown = 0x0002;
    private const uint MouseEventFLeftUp = 0x0004;
    private const uint MouseEventFRightDown = 0x0008;
    private const uint MouseEventFRightUp = 0x0010;
    private const uint MouseEventFMiddleDown = 0x0020;
    private const uint MouseEventFMiddleUp = 0x0040;
    private const uint MouseEventFWheel = 0x0800;
    private const uint MouseEventFHWheel = 0x1000;
    private const uint MouseEventFVirtualDesk = 0x4000;
    private const uint MouseEventFAbsolute = 0x8000;

    private const uint KeyEventFExtendedKey = 0x0001;
    private const uint KeyEventFKeyUp = 0x0002;
    private const uint KeyEventFUnicode = 0x0004;

    private const int SmXVirtualScreen = 76;
    private const int SmYVirtualScreen = 77;
    private const int SmCxVirtualScreen = 78;
    private const int SmCyVirtualScreen = 79;

    private const uint CfUnicodeText = 13;
    private const uint GmemMoveable = 0x0002;
    private const uint GmemZeroInit = 0x0040;

    // Canonical Windows clipboard privacy format names.
    private static readonly string[] PrivacyClipboardFormatNames =
    [
        "ExcludeClipboardContentFromMonitorProcessing",
        "CanIncludeInHistory",
        "CanUploadToCloudClipboard",
        "Clipboard Viewer Ignore",
    ];

    private static readonly Dictionary<string, (ushort Vk, bool Extended)> VirtualKeyTable =
        new(StringComparer.OrdinalIgnoreCase)
        {
            // Modifiers (CTRL / ALT / SHIFT / WIN)
            ["CTRL"] = (0x11, false),
            ["CONTROL"] = (0x11, false),
            ["LCTRL"] = (0xA2, false),
            ["RCTRL"] = (0xA3, true),
            ["ALT"] = (0x12, false),
            ["OPTION"] = (0x12, false),
            ["MENU"] = (0x12, false),
            ["LALT"] = (0xA4, false),
            ["RALT"] = (0xA5, true),
            ["SHIFT"] = (0x10, false),
            ["LSHIFT"] = (0xA0, false),
            ["RSHIFT"] = (0xA1, false),
            ["WIN"] = (0x5B, true),
            ["WINDOWS"] = (0x5B, true),
            ["SUPER"] = (0x5B, true),
            ["META"] = (0x5B, true),
            ["LWIN"] = (0x5B, true),
            ["RWIN"] = (0x5C, true),

            // Navigation & editing
            ["RETURN"] = (0x0D, false),
            ["ENTER"] = (0x0D, false),
            ["TAB"] = (0x09, false),
            ["ESC"] = (0x1B, false),
            ["ESCAPE"] = (0x1B, false),
            ["SPACE"] = (0x20, false),
            ["BACKSPACE"] = (0x08, false),
            ["BACK"] = (0x08, false),
            ["DELETE"] = (0x2E, true),
            ["DEL"] = (0x2E, true),
            ["FORWARD_DELETE"] = (0x2E, true),
            ["INSERT"] = (0x2D, true),
            ["INS"] = (0x2D, true),
            ["HOME"] = (0x24, true),
            ["END"] = (0x23, true),
            ["PAGEUP"] = (0x21, true),
            ["PAGE_UP"] = (0x21, true),
            ["PAGEDOWN"] = (0x22, true),
            ["PAGE_DOWN"] = (0x22, true),
            ["LEFT"] = (0x25, true),
            ["UP"] = (0x26, true),
            ["RIGHT"] = (0x27, true),
            ["DOWN"] = (0x28, true),
            ["CAPSLOCK"] = (0x14, false),
            ["NUMLOCK"] = (0x90, true),
            ["PRINTSCREEN"] = (0x2C, true),
            ["PAUSE"] = (0x13, false),

            // OEM punctuation (US layout)
            [","] = (0xBC, false),
            ["COMMA"] = (0xBC, false),
            ["."] = (0xBE, false),
            ["PERIOD"] = (0xBE, false),
            ["/"] = (0xBF, false),
            ["SLASH"] = (0xBF, false),
            [";"] = (0xBA, false),
            ["SEMICOLON"] = (0xBA, false),
            ["'"] = (0xDE, false),
            ["QUOTE"] = (0xDE, false),
            ["["] = (0xDB, false),
            ["LEFTBRACKET"] = (0xDB, false),
            ["]"] = (0xDD, false),
            ["RIGHTBRACKET"] = (0xDD, false),
            ["\\"] = (0xDC, false),
            ["BACKSLASH"] = (0xDC, false),
            ["`"] = (0xC0, false),
            ["GRAVE"] = (0xC0, false),
            ["-"] = (0xBD, false),
            ["MINUS"] = (0xBD, false),
            ["="] = (0xBB, false),
            ["EQUAL"] = (0xBB, false),
            ["PLUS"] = (0xBB, false),
        };

    private readonly PhysicalTypingGate _typingGate;
    private readonly LowLevelHookThread _hookThread;
    private readonly GlobalHotkeyManager _hotkeyManager;
    private readonly INanoClock _clock;
    private readonly ILogSink _log;
    private readonly Lock _heldLock = new();
    private readonly HashSet<(ushort Vk, bool Extended)> _heldKeys = [];
    private readonly HashSet<PointerButton> _heldButtons = [];
    private readonly Dictionary<PointerButton, Guid> _heldButtonOwners = [];
    private readonly Dictionary<PointerButton, nint> _heldButtonWindows = [];
    private readonly List<PendingMousePress> _pendingPresses = [];
    private PointerButton? _primaryHeldButton;
    private readonly bool _ownsHookThread;
    private readonly bool _ownsHotkeyManager;
    private bool _disposed;

    /// <inheritdoc />
    public nuint ExtraInfoNonce { get; }

    /// <inheritdoc />
    public double SecondsSinceLastPhysicalKeyDown => _typingGate.SecondsSinceLastPhysicalKeyDown;

    /// <inheritdoc />
    public double SecondsSinceLastPhysicalPointerEvent => _typingGate.SecondsSinceLastPhysicalPointerEvent;

    /// <inheritdoc />
    public double? SecondsSinceLastSyntheticInput => _typingGate.SecondsSinceLastSyntheticInput;

    /// <inheritdoc />
    public long? LastPhysicalInputUptimeNs => _typingGate.LastPhysicalInputUptimeNs;

    /// <inheritdoc />
    public bool HasHeldMouseButton
    {
        get { lock (_heldLock) return _heldButtons.Count > 0; }
    }

    /// <inheritdoc />
    public PointerButton? PrimaryHeldButton
    {
        get { lock (_heldLock) return _primaryHeldButton; }
    }

    /// <inheritdoc />
    public bool OwnsPress(PointerButton button, Guid owner)
    {
        lock (_heldLock)
        {
            return _heldButtons.Contains(button)
                && _heldButtonOwners.TryGetValue(button, out Guid existing)
                && existing == owner;
        }
    }

    /// <inheritdoc />
    public event Action<bool>? HoldToTalkChanged
    {
        add => _hookThread.HoldToTalkChanged += value;
        remove => _hookThread.HoldToTalkChanged -= value;
    }

    /// <summary>Initializes a new Windows <c>SendInput</c> injector.</summary>
    public SendInputInjector(
        PhysicalTypingGate? typingGate = null,
        LowLevelHookThread? hookThread = null,
        GlobalHotkeyManager? hotkeyManager = null,
        VoiceTriggerHotkey? voiceTrigger = null,
        INanoClock? clock = null,
        ILogSink? log = null)
    {
        _clock = clock ?? SystemNanoClock.Shared;
        _log = log ?? NullLogSink.Instance;
        _typingGate = typingGate ?? new PhysicalTypingGate(PhysicalTypingGate.DefaultHoldoffSeconds, _clock);
        ExtraInfoNonce = GenerateExtraInfoNonce();

        if (hookThread is null)
        {
            _hookThread = new LowLevelHookThread(_typingGate, ExtraInfoNonce, voiceTrigger, _clock, _log);
            _ownsHookThread = true;
        }
        else
        {
            _hookThread = hookThread;
        }

        if (hotkeyManager is null)
        {
            _hotkeyManager = new GlobalHotkeyManager(log: _log);
            _ownsHotkeyManager = true;
        }
        else
        {
            _hotkeyManager = hotkeyManager;
        }
    }

    /// <summary>Returns <c>true</c> if <paramref name="extraInfo"/> carries the AirCue <c>0x41494355</c> sentinel tag.</summary>
    public static bool IsSentinelTagged(nuint extraInfo) =>
        nuint.Size >= 8
            ? (uint)(extraInfo >> 32) == SentinelTag
            : (uint)extraInfo == SentinelTag;

    /// <summary>Returns <c>true</c> when a Win32 error code reflects UIPI access denial.</summary>
    public static bool IsUipiBlockedError(int win32Error) => win32Error == ErrorAccessDenied;

    /// <summary>Resolves a canonical key token (e.g. <c>CTRL</c>, <c>ALT</c>, <c>SHIFT</c>, <c>WIN</c>, <c>A</c>, <c>F4</c>) to a virtual key code.</summary>
    public static bool TryResolveVirtualKey(string token, out ushort vk, out bool extended)
    {
        vk = 0;
        extended = false;
        string k = (token ?? string.Empty).Trim();
        if (k.Length == 0)
        {
            return false;
        }

        if (VirtualKeyTable.TryGetValue(k, out var mapped))
        {
            vk = mapped.Vk;
            extended = mapped.Extended;
            return true;
        }

        if (k.Length == 1)
        {
            char ch = char.ToUpperInvariant(k[0]);
            if (ch is (>= 'A' and <= 'Z') or (>= '0' and <= '9'))
            {
                vk = ch;
                return true;
            }
        }

        if ((k[0] is 'F' or 'f') && int.TryParse(k.AsSpan(1), out int fNum) && fNum is >= 1 and <= 24)
        {
            vk = (ushort)(0x6F + fNum);
            return true;
        }

        return false;
    }

    /// <inheritdoc />
    public Task MovePointerAsync(
        ScreenPoint pointGlobal,
        bool relative = false,
        int dx = 0,
        int dy = 0,
        double? speed = null,
        CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ct.ThrowIfCancellationRequested();

        if (relative)
        {
            DispatchInputs([CreateMouseInput(dx, dy, 0, MouseEventFMove)]);
            return Task.CompletedTask;
        }

        _ = speed;
        (int ax, int ay) = ToVirtualScreenAbsolute(pointGlobal);
        DispatchInputs([CreateMouseInput(ax, ay, 0, MouseEventFMove | MouseEventFAbsolute | MouseEventFVirtualDesk)]);
        return Task.CompletedTask;
    }

    /// <inheritdoc />
    public async Task ClickAsync(
        ScreenPoint pointGlobal,
        PointerButton button = PointerButton.Left,
        int count = 1,
        CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        int clampedCount = Math.Clamp(count, 1, 3);
        (int ax, int ay) = ToVirtualScreenAbsolute(pointGlobal);
        (uint downFlag, uint upFlag) = GetButtonFlags(button);

        var move = CreateMouseInput(ax, ay, 0, MouseEventFMove | MouseEventFAbsolute | MouseEventFVirtualDesk);
        DispatchInputs([move]);

        for (int i = 0; i < clampedCount; i++)
        {
            ct.ThrowIfCancellationRequested();
            DispatchInputs(
            [
                CreateMouseInput(ax, ay, 0, downFlag | MouseEventFAbsolute | MouseEventFVirtualDesk),
                CreateMouseInput(ax, ay, 0, upFlag | MouseEventFAbsolute | MouseEventFVirtualDesk),
            ]);
            if (i + 1 < clampedCount)
            {
                await _clock.DelayAsync(TimeSpan.FromMilliseconds(45), ct).ConfigureAwait(false);
            }
        }
    }

    /// <inheritdoc />
    public Task MouseDownAsync(
        ScreenPoint pointGlobal,
        PointerButton button = PointerButton.Left,
        CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ct.ThrowIfCancellationRequested();
        if (!pointGlobal.IsFinite)
        {
            throw new DiveError("鼠标按下坐标无效，已拒绝派发。");
        }
        if (!IsInputDesktopDefault())
        {
            throw new DiveError("当前输入桌面非 Default（可能处于 UAC/锁屏安全桌面），已拒绝按下鼠标。");
        }
        (int ax, int ay) = ToVirtualScreenAbsolute(pointGlobal);
        (uint downFlag, uint upFlag) = GetButtonFlags(button);
        var pending = new PendingMousePress(button, null);
        lock (_heldLock)
        {
            _pendingPresses.Add(pending);
        }

        bool releaseImmediately;
        try
        {
            DispatchInputs(
            [
                CreateMouseInput(ax, ay, 0, MouseEventFMove | MouseEventFAbsolute | MouseEventFVirtualDesk),
                CreateMouseInput(ax, ay, 0, downFlag | MouseEventFAbsolute | MouseEventFVirtualDesk),
            ]);
        }
        catch
        {
            lock (_heldLock)
            {
                _pendingPresses.Remove(pending);
            }
            throw;
        }

        lock (_heldLock)
        {
            _pendingPresses.Remove(pending);
            releaseImmediately = pending.Invalidated;
            if (!releaseImmediately)
            {
                _heldButtons.Add(button);
                _heldButtonOwners.Remove(button);
                _heldButtonWindows.Remove(button);
                RecomputePrimaryHeldButtonLocked();
            }
        }
        if (releaseImmediately)
        {
            TryDispatchInputsBestEffort([CreateMouseInput(0, 0, 0, upFlag)]);
        }
        return Task.CompletedTask;
    }

    /// <inheritdoc />
    public async Task DispatchMouseDownOwnedAsync(
        ScreenPoint pointGlobal,
        PointerButton button,
        Guid owner,
        PreDispatchSafetyCheck preDispatchCheck,
        CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ArgumentNullException.ThrowIfNull(preDispatchCheck);
        ct.ThrowIfCancellationRequested();

        if (!pointGlobal.IsFinite)
        {
            throw new DiveError("鼠标按下坐标无效，已拒绝派发。");
        }
        if (!IsInputDesktopDefault())
        {
            throw new DiveError("当前输入桌面非 Default（可能处于 UAC/锁屏安全桌面），已拒绝按住鼠标。");
        }
        if (!await preDispatchCheck(ct).ConfigureAwait(false))
        {
            throw new DiveError("派发前安全校验未通过，已取消按住鼠标。");
        }
        ct.ThrowIfCancellationRequested();
        if (!IsInputDesktopDefault())
        {
            throw new DiveError("当前输入桌面已切换为非 Default，已取消按住鼠标。");
        }

        nint fgHwnd = NativeMethods.GetForegroundWindow();
        if (fgHwnd == nint.Zero || !NativeMethods.IsWindow(fgHwnd))
        {
            throw new DiveError("无法确认有效前台窗口，已拒绝按住鼠标。");
        }

        var pending = new PendingMousePress(button, owner);
        lock (_heldLock)
        {
            if (_heldButtonOwners.TryGetValue(button, out Guid existingOwner) && existingOwner != owner)
            {
                throw new DiveError($"鼠标按键 {button} 已被其他跟踪会话按住，已拒绝覆盖。");
            }
            foreach (PendingMousePress inFlight in _pendingPresses)
            {
                if (inFlight.Button == button && inFlight.Owner != owner)
                {
                    throw new DiveError($"鼠标按键 {button} 正在被其他跟踪会话按下，已拒绝覆盖。");
                }
            }
            _pendingPresses.Add(pending);
        }

        (int ax, int ay) = ToVirtualScreenAbsolute(pointGlobal);
        (uint downFlag, uint upFlag) = GetButtonFlags(button);
        try
        {
            DispatchInputs(
            [
                CreateMouseInput(ax, ay, 0, MouseEventFMove | MouseEventFAbsolute | MouseEventFVirtualDesk),
                CreateMouseInput(ax, ay, 0, downFlag | MouseEventFAbsolute | MouseEventFVirtualDesk),
            ]);
        }
        catch
        {
            lock (_heldLock)
            {
                _pendingPresses.Remove(pending);
            }
            throw;
        }

        bool releaseImmediately;
        lock (_heldLock)
        {
            _pendingPresses.Remove(pending);
            releaseImmediately = pending.Invalidated;
            if (!releaseImmediately)
            {
                _heldButtons.Add(button);
                _heldButtonOwners[button] = owner;
                _heldButtonWindows[button] = fgHwnd;
                _primaryHeldButton ??= button;
                RecomputePrimaryHeldButtonLocked();
            }
        }
        if (releaseImmediately)
        {
            TryDispatchInputsBestEffort([CreateMouseInput(0, 0, 0, upFlag)]);
        }
    }

    /// <inheritdoc />
    public async Task PostHeldPointerUpdateAsync(
        ScreenPoint pointGlobal,
        PointerButton button,
        Guid owner,
        PreDispatchSafetyCheck preDispatchCheck,
        CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ArgumentNullException.ThrowIfNull(preDispatchCheck);

        nint pinnedHwnd;
        lock (_heldLock)
        {
            if (!_heldButtons.Contains(button)
                || !_heldButtonOwners.TryGetValue(button, out Guid existingOwner)
                || existingOwner != owner)
            {
                throw new InvalidOperationException($"Pointer button {button} is not owned by {owner}.");
            }
            _heldButtonWindows.TryGetValue(button, out pinnedHwnd);
        }

        try
        {
            ct.ThrowIfCancellationRequested();
            if (!pointGlobal.IsFinite)
            {
                throw new DiveError("按住跟踪坐标无效，已自动释放鼠标。");
            }
            if (!IsInputDesktopDefault())
            {
                throw new DiveError("当前输入桌面非 Default，已自动释放按住的鼠标键。");
            }
            if (pinnedHwnd == nint.Zero || !NativeMethods.IsWindow(pinnedHwnd) || NativeMethods.GetForegroundWindow() != pinnedHwnd)
            {
                throw new DiveError("前台窗口已切换或关闭，已自动释放按住的鼠标键。");
            }
            if (!await preDispatchCheck(ct).ConfigureAwait(false))
            {
                throw new DiveError("派发前安全校验未通过，已自动释放按住的鼠标键。");
            }
            ct.ThrowIfCancellationRequested();
            if (!IsInputDesktopDefault())
            {
                throw new DiveError("当前输入桌面已切换为非 Default，已自动释放按住的鼠标键。");
            }
            if (!NativeMethods.IsWindow(pinnedHwnd) || NativeMethods.GetForegroundWindow() != pinnedHwnd)
            {
                throw new DiveError("前台窗口已变更，已自动释放按住的鼠标键。");
            }
            if (!OwnsPress(button, owner))
            {
                throw new InvalidOperationException($"Pointer button {button} ownership was lost before dispatch.");
            }

            (int ax, int ay) = ToVirtualScreenAbsolute(pointGlobal);
            DispatchInputs([CreateMouseInput(ax, ay, 0, MouseEventFMove | MouseEventFAbsolute | MouseEventFVirtualDesk)]);
        }
        catch
        {
            ReleaseButtonIfOwnedBestEffort(button, owner);
            throw;
        }
    }

    /// <inheritdoc />
    public Task ReleaseHeldMouseButtonsAsync(
        PointerButton? button = null,
        Guid? owner = null,
        CancellationToken ct = default)
    {
        _ = ct;
        var inputs = new List<NativeInput>(3);
        lock (_heldLock)
        {
            var matched = new List<PointerButton>(3);
            foreach (PointerButton held in _heldButtons)
            {
                if (button.HasValue && held != button.Value)
                {
                    continue;
                }
                if (owner.HasValue
                    && (!_heldButtonOwners.TryGetValue(held, out Guid heldOwner) || heldOwner != owner.Value))
                {
                    continue;
                }
                matched.Add(held);
            }

            foreach (PointerButton releaseBtn in matched)
            {
                _heldButtons.Remove(releaseBtn);
                _heldButtonOwners.Remove(releaseBtn);
                _heldButtonWindows.Remove(releaseBtn);
                (_, uint upFlag) = GetButtonFlags(releaseBtn);
                inputs.Add(CreateMouseInput(0, 0, 0, upFlag));
            }
            foreach (PendingMousePress pending in _pendingPresses)
            {
                if (button.HasValue && pending.Button != button.Value)
                {
                    continue;
                }
                if (owner.HasValue && pending.Owner != owner.Value)
                {
                    continue;
                }
                pending.Invalidated = true;
            }
            RecomputePrimaryHeldButtonLocked();
        }

        if (inputs.Count > 0)
        {
            TryDispatchInputsBestEffort(inputs.ToArray());
        }
        return Task.CompletedTask;
    }

    /// <inheritdoc />
    public Task MouseUpAsync(
        ScreenPoint pointGlobal,
        PointerButton button = PointerButton.Left,
        CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ct.ThrowIfCancellationRequested();
        // Never block MouseUp on desktop switch so stuck pointer presses can always be released.
        (int ax, int ay) = ToVirtualScreenAbsolute(pointGlobal);
        (_, uint upFlag) = GetButtonFlags(button);
        DispatchInputs(
        [
            CreateMouseInput(ax, ay, 0, MouseEventFMove | MouseEventFAbsolute | MouseEventFVirtualDesk),
            CreateMouseInput(ax, ay, 0, upFlag | MouseEventFAbsolute | MouseEventFVirtualDesk),
        ]);
        lock (_heldLock)
        {
            _heldButtons.Remove(button);
            _heldButtonOwners.Remove(button);
            _heldButtonWindows.Remove(button);
            RecomputePrimaryHeldButtonLocked();
        }
        return Task.CompletedTask;
    }

    /// <inheritdoc />
    public async Task DragAsync(
        ScreenPoint fromGlobal,
        ScreenPoint toGlobal,
        int durationMs = 300,
        PointerButton button = PointerButton.Left,
        CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        await MouseDownAsync(fromGlobal, button, ct).ConfigureAwait(false);
        try
        {
            int steps = Math.Clamp(durationMs / 16, 4, 40);
            TimeSpan stepDelay = TimeSpan.FromMilliseconds(Math.Max(4, durationMs / (double)steps));
            for (int i = 1; i <= steps; i++)
            {
                ct.ThrowIfCancellationRequested();
                double t = (double)i / steps;
                var pt = new ScreenPoint(
                    fromGlobal.X + (toGlobal.X - fromGlobal.X) * t,
                    fromGlobal.Y + (toGlobal.Y - fromGlobal.Y) * t);
                (int ax, int ay) = ToVirtualScreenAbsolute(pt);
                DispatchInputs([CreateMouseInput(ax, ay, 0, MouseEventFMove | MouseEventFAbsolute | MouseEventFVirtualDesk)]);
                await _clock.DelayAsync(stepDelay, ct).ConfigureAwait(false);
            }
        }
        finally
        {
            await MouseUpAsync(toGlobal, button, CancellationToken.None).ConfigureAwait(false);
        }
    }

    /// <inheritdoc />
    public async Task StrokeAsync(
        IReadOnlyList<ScreenPoint> pointsGlobal,
        int durationMs = 450,
        PointerButton button = PointerButton.Left,
        bool smooth = true,
        int? holdEndMs = null,
        CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        if (pointsGlobal is null || pointsGlobal.Count == 0)
        {
            return;
        }

        _ = smooth;
        await MouseDownAsync(pointsGlobal[0], button, ct).ConfigureAwait(false);
        try
        {
            TimeSpan stepDelay = pointsGlobal.Count > 1
                ? TimeSpan.FromMilliseconds(Math.Max(4, durationMs / (double)(pointsGlobal.Count - 1)))
                : TimeSpan.Zero;
            for (int i = 1; i < pointsGlobal.Count; i++)
            {
                ct.ThrowIfCancellationRequested();
                (int ax, int ay) = ToVirtualScreenAbsolute(pointsGlobal[i]);
                DispatchInputs([CreateMouseInput(ax, ay, 0, MouseEventFMove | MouseEventFAbsolute | MouseEventFVirtualDesk)]);
                if (stepDelay > TimeSpan.Zero)
                {
                    await _clock.DelayAsync(stepDelay, ct).ConfigureAwait(false);
                }
            }

            if (holdEndMs is > 0)
            {
                await _clock.DelayAsync(TimeSpan.FromMilliseconds(Math.Min(holdEndMs.Value, 5000)), ct).ConfigureAwait(false);
            }
        }
        finally
        {
            await MouseUpAsync(pointsGlobal[^1], button, CancellationToken.None).ConfigureAwait(false);
        }
    }

    /// <inheritdoc />
    public Task ScrollAsync(ScreenPoint pointGlobal, int dx, int dy, CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ct.ThrowIfCancellationRequested();
        (int ax, int ay) = ToVirtualScreenAbsolute(pointGlobal);
        var batch = new List<NativeInput>(3)
        {
            CreateMouseInput(ax, ay, 0, MouseEventFMove | MouseEventFAbsolute | MouseEventFVirtualDesk),
        };
        if (dy != 0)
        {
            int wheelY = Math.Abs(dy) <= 20 ? dy * WheelDelta : dy;
            batch.Add(CreateMouseInput(0, 0, unchecked((uint)wheelY), MouseEventFWheel));
        }
        if (dx != 0)
        {
            int wheelX = Math.Abs(dx) <= 20 ? dx * WheelDelta : dx;
            batch.Add(CreateMouseInput(0, 0, unchecked((uint)wheelX), MouseEventFHWheel));
        }
        DispatchInputs(batch.ToArray());
        return Task.CompletedTask;
    }

    /// <inheritdoc />
    public Task SendKeyChordAsync(
        IReadOnlyList<string> platformKeys,
        PreDispatchSafetyCheck? preDispatchCheck = null,
        CancellationToken ct = default) =>
        SendKeyChordCoreAsync(platformKeys, DefaultKeyHoldMs, preDispatchCheck, ct);

    /// <inheritdoc />
    public Task SendKeyChordAsync(
        IReadOnlyList<string> platformKeys,
        int holdMs,
        PreDispatchSafetyCheck? preDispatchCheck = null,
        CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        if (holdMs is < MinKeyHoldMs or > MaxKeyHoldMs)
        {
            throw new DiveError($"按键持续时长 hold_ms 必须在 {MinKeyHoldMs}..{MaxKeyHoldMs} 毫秒之间（收到 {holdMs}）。");
        }
        return SendKeyChordCoreAsync(platformKeys, holdMs, preDispatchCheck, ct);
    }

    private async Task SendKeyChordCoreAsync(
        IReadOnlyList<string> platformKeys,
        int holdMs,
        PreDispatchSafetyCheck? preDispatchCheck,
        CancellationToken ct)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        if (platformKeys is null || platformKeys.Count == 0)
        {
            return;
        }

        ct.ThrowIfCancellationRequested();
        if (preDispatchCheck is not null && !await preDispatchCheck(ct).ConfigureAwait(false))
        {
            throw new DiveError("派发前安全校验未通过，已取消按键操作。");
        }

        var resolved = new List<(ushort Vk, bool Extended)>(platformKeys.Count);
        foreach (string token in platformKeys)
        {
            if (!TryResolveVirtualKey(token, out ushort vk, out bool extended))
            {
                throw new DiveError($"无法识别的 Windows 按键：{token}");
            }
            resolved.Add((vk, extended));
        }

        var downBatch = new NativeInput[resolved.Count];
        var upBatch = new NativeInput[resolved.Count];
        for (int i = 0; i < resolved.Count; i++)
        {
            downBatch[i] = CreateKeyInput(resolved[i].Vk, 0, resolved[i].Extended ? KeyEventFExtendedKey : 0u);
        }
        for (int i = 0; i < resolved.Count; i++)
        {
            var entry = resolved[resolved.Count - 1 - i];
            uint flags = KeyEventFKeyUp | (entry.Extended ? KeyEventFExtendedKey : 0u);
            upBatch[i] = CreateKeyInput(entry.Vk, 0, flags);
        }

        lock (_heldLock)
        {
            foreach (var entry in resolved)
            {
                _heldKeys.Add(entry);
            }
        }

        bool downDispatched = false;
        ulong? gateGen = LiveDispatchGate.Current?.Generation;
        try
        {
            DispatchInputs(downBatch);
            downDispatched = true;

            if (preDispatchCheck is null && holdMs == DefaultKeyHoldMs && gateGen is null)
            {
                await _clock.DelayAsync(TimeSpan.FromMilliseconds(holdMs), ct).ConfigureAwait(false);
            }
            else
            {
                long deadlineNs = _clock.NowUptimeNs + holdMs * 1_000_000L;
                do
                {
                    LiveDispatchGate.CheckDrag(gateGen, ct);
                    if (preDispatchCheck is not null && !await preDispatchCheck(ct).ConfigureAwait(false))
                    {
                        throw new DiveError("安全状态或前台焦点已变更，已释放按住的按键。");
                    }

                    long remainingMs = (deadlineNs - _clock.NowUptimeNs) / 1_000_000L;
                    if (remainingMs <= 0)
                    {
                        break;
                    }

                    int sliceMs = (int)Math.Min(MaxHoldSliceMs, remainingMs);
                    await _clock.DelayAsync(TimeSpan.FromMilliseconds(sliceMs), ct).ConfigureAwait(false);
                }
                while (_clock.NowUptimeNs < deadlineNs);

                LiveDispatchGate.CheckDrag(gateGen, ct);
            }
        }
        finally
        {
            if (downDispatched)
            {
                TryDispatchInputsBestEffort(upBatch);
            }
            lock (_heldLock)
            {
                foreach (var entry in resolved)
                {
                    _heldKeys.Remove(entry);
                }
            }
        }
    }

    /// <inheritdoc />
    public async Task TypeTextAsync(
        string text,
        double perEventDelayMs = 0.25,
        bool allowClipboardFallback = true,
        PreDispatchSafetyCheck? preDispatchCheck = null,
        CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        if (string.IsNullOrEmpty(text))
        {
            return;
        }

        // Core clean() rejects all control chars; reject CR/LF explicitly instead of synthesizing VK_RETURN.
        if (text.AsSpan().IndexOfAny('\r', '\n') >= 0)
        {
            throw new DiveError("TypeTextAsync 已拒绝包含换行符（\\r/\\n）的文本，请显式使用按键操作发送 Enter。");
        }

        if (allowClipboardFallback && text.Length >= ClipboardFallbackThreshold)
        {
            ct.ThrowIfCancellationRequested();
            if (preDispatchCheck is not null && !await preDispatchCheck(ct).ConfigureAwait(false))
            {
                throw new DiveError("派发前安全校验未通过，已取消剪贴板粘贴。");
            }

            if (await TryPasteWithPrivacyClipboardAsync(text, preDispatchCheck, ct).ConfigureAwait(false))
            {
                return;
            }
        }

        // Segment Unicode input cleanly without splitting UTF-16 surrogate pairs.
        // Re-check focus, cancellation, secure desktop, and hard-block before EVERY segment.
        int index = 0;
        while (index < text.Length)
        {
            ct.ThrowIfCancellationRequested();
            if (preDispatchCheck is not null && !await preDispatchCheck(ct).ConfigureAwait(false))
            {
                throw new DiveError("安全状态或前台焦点已变更，已中止后续文本输入。");
            }

            int end = Math.Min(text.Length, index + UnicodeSegmentUtf16Limit);
            if (end < text.Length && char.IsHighSurrogate(text[end - 1]))
            {
                end--;
                if (end == index)
                {
                    end = Math.Min(text.Length, index + 2);
                }
            }

            var events = new List<NativeInput>((end - index) * 2);
            for (int i = index; i < end; i++)
            {
                char ch = text[i];
                if (ch is '\r' or '\n')
                {
                    throw new DiveError("TypeTextAsync 已拒绝包含换行符（\\r/\\n）的文本，请显式使用按键操作发送 Enter。");
                }
                else if (ch == '\t')
                {
                    events.Add(CreateKeyInput(0x09, 0, 0));
                    events.Add(CreateKeyInput(0x09, 0, KeyEventFKeyUp));
                }
                else
                {
                    events.Add(CreateKeyInput(0, ch, KeyEventFUnicode));
                    events.Add(CreateKeyInput(0, ch, KeyEventFUnicode | KeyEventFKeyUp));
                }
            }

            if (events.Count > 0)
            {
                DispatchInputs(events.ToArray());
            }

            index = end;
            if (index < text.Length && perEventDelayMs > 0.0)
            {
                await _clock.DelayAsync(TimeSpan.FromMilliseconds(Math.Clamp(perEventDelayMs, 0.25, 50.0)), ct).ConfigureAwait(false);
            }
        }
    }

    /// <inheritdoc />
    public Task ReleaseAllAsync(CancellationToken ct = default)
    {
        _ = ct;
        ReleaseAllHeldInputs();
        return Task.CompletedTask;
    }

    private void ReleaseAllHeldInputs()
    {
        var batch = new List<NativeInput>();
        lock (_heldLock)
        {
            foreach (var (vk, extended) in _heldKeys)
            {
                batch.Add(CreateKeyInput(vk, 0, KeyEventFKeyUp | (extended ? KeyEventFExtendedKey : 0u)));
            }
            _heldKeys.Clear();

            foreach (PointerButton btn in _heldButtons)
            {
                (_, uint upFlag) = GetButtonFlags(btn);
                batch.Add(CreateMouseInput(0, 0, 0, upFlag));
            }
            _heldButtons.Clear();
            _heldButtonOwners.Clear();
            _heldButtonWindows.Clear();
            foreach (PendingMousePress pending in _pendingPresses)
            {
                pending.Invalidated = true;
            }
            _primaryHeldButton = null;
        }

        // Defensively release standard modifiers even if untracked.
        batch.Add(CreateKeyInput(0x11, 0, KeyEventFKeyUp));
        batch.Add(CreateKeyInput(0x12, 0, KeyEventFKeyUp));
        batch.Add(CreateKeyInput(0x10, 0, KeyEventFKeyUp));
        batch.Add(CreateKeyInput(0x5B, 0, KeyEventFKeyUp | KeyEventFExtendedKey));
        batch.Add(CreateKeyInput(0x5C, 0, KeyEventFKeyUp | KeyEventFExtendedKey));

        TryDispatchInputsBestEffort(batch.ToArray());
    }

    /// <inheritdoc />
    public Task StartInputMonitorAsync(CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ct.ThrowIfCancellationRequested();
        _hookThread.Start();
        return Task.CompletedTask;
    }

    /// <inheritdoc />
    public void StopInputMonitor()
    {
        _hookThread.Stop();
    }

    /// <inheritdoc />
    public Task<IReadOnlyList<HotkeyConflict>> ScanHotkeyConflictsAsync(
        IReadOnlyList<HotkeyBinding> bindings,
        CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        return _hotkeyManager.ScanConflictsAsync(bindings, ct);
    }

    /// <inheritdoc />
    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }

        if (_ownsHookThread)
        {
            _hookThread.Dispose();
        }
        if (_ownsHotkeyManager)
        {
            _hotkeyManager.Dispose();
        }

        _disposed = true;
    }

    private async Task<bool> TryPasteWithPrivacyClipboardAsync(
        string text,
        PreDispatchSafetyCheck? preDispatchCheck,
        CancellationToken ct)
    {
        ClipboardBackup? backup = SnapshotClipboard();
        if (backup is null)
        {
            _log.Write(
                LogLevel.Warning,
                nameof(SendInputInjector),
                "Aborting clipboard fallback because existing clipboard snapshot failed; falling back to KEYEVENTF_UNICODE.");
            return false;
        }

        uint writeSeq = 0;
        bool clipboardModified = false;
        try
        {
            if (!TryWritePrivacyClipboardText(text, out writeSeq, out clipboardModified))
            {
                return false;
            }

            if (preDispatchCheck is not null && !await preDispatchCheck(ct).ConfigureAwait(false))
            {
                throw new DiveError("派发前安全校验未通过，已中止 Ctrl+V 粘贴。");
            }

            await SendKeyChordAsync(["CTRL", "V"], preDispatchCheck, ct).ConfigureAwait(false);
            // Residual Win32 race: Ctrl+V dispatch is asynchronous and Win32 provides no target-read ACK,
            // so a slow target process could still read after PostPasteRestoreDelayMs (300ms) and see restored data.
            await _clock.DelayAsync(TimeSpan.FromMilliseconds(PostPasteRestoreDelayMs), ct).ConfigureAwait(false);
            return true;
        }
        finally
        {
            if (clipboardModified && NativeMethods.GetClipboardSequenceNumber() == writeSeq)
            {
                RestoreClipboardSnapshot(backup);
            }
            backup.ZeroAndClear();
        }
    }

    private ClipboardBackup? SnapshotClipboard()
    {
        if (!NativeMethods.OpenClipboard(nint.Zero))
        {
            return null;
        }

        try
        {
            var entries = new List<SavedClipboardEntry>();
            bool hadMonitorExcluded = false;
            uint format = 0;
            while ((format = NativeMethods.EnumClipboardFormats(format)) != 0)
            {
                // Abort clipboard fallback rather than wiping non-memory handles (GDI bitmaps/metafiles/palettes, CF_OWNERDISPLAY, CF_DSP*).
                if (format is 2 or 3 or 9 or 14 or 0x80 or 0x81 or 0x82 or 0x83 or 0x8E)
                {
                    return null;
                }

                nint hData = NativeMethods.GetClipboardData(format);
                if (hData == nint.Zero)
                {
                    return null;
                }

                nuint size = NativeMethods.GlobalSize(hData);
                if (size == 0 || size > (nuint)MaxSavedClipboardBytes)
                {
                    return null;
                }

                nint locked = NativeMethods.GlobalLock(hData);
                if (locked == nint.Zero)
                {
                    return null;
                }

                try
                {
                    byte[] copy = new byte[(int)size];
                    Marshal.Copy(locked, copy, 0, copy.Length);
                    entries.Add(new SavedClipboardEntry(format, copy));
                    if (format == RegisterPrivacyFormat("ExcludeClipboardContentFromMonitorProcessing"))
                    {
                        hadMonitorExcluded = true;
                    }
                }
                finally
                {
                    _ = NativeMethods.GlobalUnlock(hData);
                }
            }

            return new ClipboardBackup(entries, hadMonitorExcluded);
        }
        finally
        {
            _ = NativeMethods.CloseClipboard();
        }
    }

    private static bool TryWritePrivacyClipboardText(string text, out uint resultingSeq, out bool clipboardModified)
    {
        resultingSeq = 0;
        clipboardModified = false;
        if (!NativeMethods.OpenClipboard(nint.Zero))
        {
            return false;
        }

        try
        {
            if (!NativeMethods.EmptyClipboard())
            {
                return false;
            }
            clipboardModified = true;

            byte[] utf16 = Encoding.Unicode.GetBytes(text + "\0");
            try
            {
                if (!SetClipboardBytes(CfUnicodeText, utf16))
                {
                    return false;
                }
            }
            finally
            {
                CryptographicOperations.ZeroMemory(utf16);
            }

            // Exclude synthetic paste from Clipboard History, Cloud Sync, Recall/monitor processing, and viewers.
            // Abort clipboard fallback immediately if ANY privacy format fails to write.
            byte[] zeroDword = [0, 0, 0, 0];
            foreach (string formatName in PrivacyClipboardFormatNames)
            {
                uint fmt = RegisterPrivacyFormat(formatName);
                if (fmt == 0 || !SetClipboardBytes(fmt, zeroDword))
                {
                    _ = NativeMethods.EmptyClipboard();
                    return false;
                }
            }

            return true;
        }
        finally
        {
            if (clipboardModified)
            {
                resultingSeq = NativeMethods.GetClipboardSequenceNumber();
            }
            _ = NativeMethods.CloseClipboard();
        }
    }

    private void RestoreClipboardSnapshot(ClipboardBackup backup)
    {
        if (!NativeMethods.OpenClipboard(nint.Zero))
        {
            _log.Write(LogLevel.Warning, nameof(SendInputInjector), "Unable to re-open clipboard to restore prior contents.");
            return;
        }

        try
        {
            if (!NativeMethods.EmptyClipboard())
            {
                return;
            }

            uint excludeFmt = RegisterPrivacyFormat("ExcludeClipboardContentFromMonitorProcessing");
            bool restoredExcludeFlag = false;
            foreach (SavedClipboardEntry entry in backup.Entries)
            {
                if (SetClipboardBytes(entry.Format, entry.Data) && excludeFmt != 0 && entry.Format == excludeFmt)
                {
                    restoredExcludeFlag = true;
                }
            }

            if (backup.HadMonitorExcludedFlag && !restoredExcludeFlag && excludeFmt != 0)
            {
                byte[] zeroDword = [0, 0, 0, 0];
                if (!SetClipboardBytes(excludeFmt, zeroDword))
                {
                    _log.Write(
                        LogLevel.Warning,
                        nameof(SendInputInjector),
                        "Unable to restore ExcludeClipboardContentFromMonitorProcessing flag.");
                }
            }
        }
        finally
        {
            _ = NativeMethods.CloseClipboard();
        }
    }

    private static bool SetClipboardBytes(uint format, byte[] data)
    {
        nint hMem = NativeMethods.GlobalAlloc(GmemMoveable | GmemZeroInit, (nuint)data.Length);
        if (hMem == nint.Zero)
        {
            return false;
        }

        nint locked = NativeMethods.GlobalLock(hMem);
        if (locked == nint.Zero)
        {
            _ = NativeMethods.GlobalFree(hMem);
            return false;
        }

        try
        {
            Marshal.Copy(data, 0, locked, data.Length);
        }
        finally
        {
            _ = NativeMethods.GlobalUnlock(hMem);
        }

        if (NativeMethods.SetClipboardData(format, hMem) == nint.Zero)
        {
            // Re-lock and scrub plaintext bytes before returning memory to the heap.
            nint wipePtr = NativeMethods.GlobalLock(hMem);
            if (wipePtr != nint.Zero)
            {
                try
                {
                    ZeroUnmanagedMemory(wipePtr, data.Length);
                }
                finally
                {
                    _ = NativeMethods.GlobalUnlock(hMem);
                }
            }
            _ = NativeMethods.GlobalFree(hMem);
            return false;
        }

        // Clipboard owns hMem after SetClipboardData succeeds.
        return true;
    }

    private static unsafe void ZeroUnmanagedMemory(nint ptr, int length)
    {
        if (ptr == nint.Zero || length <= 0)
        {
            return;
        }
        CryptographicOperations.ZeroMemory(new Span<byte>((void*)ptr, length));
    }

    private static uint RegisterPrivacyFormat(string name) => NativeMethods.RegisterClipboardFormatW(name);

    private void DispatchInputs(NativeInput[] inputs)
    {
        if (inputs.Length == 0)
        {
            return;
        }

        int cbSize = Marshal.SizeOf<NativeInput>();
        uint sent = NativeMethods.SendInput((uint)inputs.Length, inputs, cbSize);
        _typingGate.RecordSyntheticInput(_clock.NowUptimeNs);

        if (sent != (uint)inputs.Length)
        {
            int err = Marshal.GetLastWin32Error();
            ReleaseAllHeldInputs();
            string reason = IsUipiBlockedError(err)
                ? "SendInput 被 Windows UIPI 或安全边界拦截"
                : "SendInput 仅部分写入或失败，已触发全量释放";
            throw new DiveError(
                $"{reason}（sent={sent}/{inputs.Length}, Win32={err}）。" +
                "请勿向管理员或受保护窗口注入输入，或在受控场景下启用已签名 uiAccess。");
        }
    }

    private void TryDispatchInputsBestEffort(NativeInput[] inputs)
    {
        if (inputs.Length == 0)
        {
            return;
        }
        _ = NativeMethods.SendInput((uint)inputs.Length, inputs, Marshal.SizeOf<NativeInput>());
        _typingGate.RecordSyntheticInput(_clock.NowUptimeNs);
    }

    private NativeInput CreateMouseInput(int dx, int dy, uint mouseData, uint flags) => new()
    {
        Type = InputMouse,
        Union = new InputUnion
        {
            Mouse = new MouseInput
            {
                Dx = dx,
                Dy = dy,
                MouseData = mouseData,
                DwFlags = flags,
                Time = 0,
                DwExtraInfo = ExtraInfoNonce,
            },
        },
    };

    private NativeInput CreateKeyInput(ushort vk, ushort scan, uint flags) => new()
    {
        Type = InputKeyboard,
        Union = new InputUnion
        {
            Keyboard = new KeybdInput
            {
                WVk = vk,
                WScan = scan,
                DwFlags = flags,
                Time = 0,
                DwExtraInfo = ExtraInfoNonce,
            },
        },
    };

    private void RecomputePrimaryHeldButtonLocked()
    {
        if (_primaryHeldButton is PointerButton current && _heldButtons.Contains(current))
        {
            return;
        }
        _primaryHeldButton = _heldButtons.Contains(PointerButton.Left) ? PointerButton.Left
            : _heldButtons.Contains(PointerButton.Right) ? PointerButton.Right
            : _heldButtons.Contains(PointerButton.Middle) ? PointerButton.Middle
            : null;
    }

    private void ReleaseButtonIfOwnedBestEffort(PointerButton button, Guid owner)
    {
        bool shouldRelease = false;
        lock (_heldLock)
        {
            foreach (PendingMousePress pending in _pendingPresses)
            {
                if (pending.Button == button && pending.Owner == owner)
                {
                    pending.Invalidated = true;
                }
            }
            if (_heldButtons.Contains(button)
                && _heldButtonOwners.TryGetValue(button, out Guid existing)
                && existing == owner)
            {
                _heldButtons.Remove(button);
                _heldButtonOwners.Remove(button);
                _heldButtonWindows.Remove(button);
                RecomputePrimaryHeldButtonLocked();
                shouldRelease = true;
            }
        }

        if (shouldRelease)
        {
            (_, uint upFlag) = GetButtonFlags(button);
            TryDispatchInputsBestEffort([CreateMouseInput(0, 0, 0, upFlag)]);
        }
    }

    private static bool IsInputDesktopDefault()
    {
        nint hDesk = NativeMethods.OpenInputDesktop(0, false, DesktopReadObjects);
        if (hDesk == nint.Zero)
        {
            return false;
        }

        try
        {
            char[] nameBuffer = new char[128];
            if (!NativeMethods.GetUserObjectInformationW(
                    hDesk,
                    UoiName,
                    nameBuffer,
                    (uint)(nameBuffer.Length * sizeof(char)),
                    out uint neededBytes)
                || neededBytes < 2)
            {
                return false;
            }

            int maxChars = Math.Min(nameBuffer.Length, (int)(neededBytes / sizeof(char)));
            int length = 0;
            while (length < maxChars && nameBuffer[length] != '\0')
            {
                length++;
            }

            return string.Equals(new string(nameBuffer, 0, length), "Default", StringComparison.OrdinalIgnoreCase);
        }
        finally
        {
            _ = NativeMethods.CloseDesktop(hDesk);
        }
    }

    private static (uint DownFlag, uint UpFlag) GetButtonFlags(PointerButton button) => button switch
    {
        PointerButton.Right => (MouseEventFRightDown, MouseEventFRightUp),
        PointerButton.Middle => (MouseEventFMiddleDown, MouseEventFMiddleUp),
        _ => (MouseEventFLeftDown, MouseEventFLeftUp),
    };

    private static (int AbsX, int AbsY) ToVirtualScreenAbsolute(ScreenPoint pointGlobal)
    {
        int vx = NativeMethods.GetSystemMetrics(SmXVirtualScreen);
        int vy = NativeMethods.GetSystemMetrics(SmYVirtualScreen);
        int vw = Math.Max(2, NativeMethods.GetSystemMetrics(SmCxVirtualScreen));
        int vh = Math.Max(2, NativeMethods.GetSystemMetrics(SmCyVirtualScreen));

        double nx = ((pointGlobal.X - vx) * 65535.0) / (vw - 1.0);
        double ny = ((pointGlobal.Y - vy) * 65535.0) / (vh - 1.0);
        return (
            Math.Clamp((int)Math.Round(nx, MidpointRounding.AwayFromZero), 0, 65535),
            Math.Clamp((int)Math.Round(ny, MidpointRounding.AwayFromZero), 0, 65535));
    }

    private static nuint GenerateExtraInfoNonce()
    {
        Span<byte> buf = stackalloc byte[4];
        RandomNumberGenerator.Fill(buf);
        uint nonce32 = BitConverter.ToUInt32(buf);
        if (nonce32 == 0)
        {
            nonce32 = 1;
        }
        return nuint.Size >= 8 ? (((nuint)SentinelTag) << 32) | nonce32 : SentinelTag;
    }

    private sealed class PendingMousePress(PointerButton button, Guid? owner)
    {
        public PointerButton Button { get; } = button;
        public Guid? Owner { get; } = owner;
        public bool Invalidated { get; set; }
    }

    private sealed record SavedClipboardEntry(uint Format, byte[] Data);

    private sealed class ClipboardBackup(List<SavedClipboardEntry> entries, bool hadMonitorExcludedFlag)
    {
        public List<SavedClipboardEntry> Entries { get; } = entries;
        public bool HadMonitorExcludedFlag { get; } = hadMonitorExcludedFlag;

        public void ZeroAndClear()
        {
            foreach (SavedClipboardEntry entry in Entries)
            {
                CryptographicOperations.ZeroMemory(entry.Data);
            }
            Entries.Clear();
            _ = HadMonitorExcludedFlag;
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct NativeInput
    {
        public uint Type;
        public InputUnion Union;
    }

    [StructLayout(LayoutKind.Explicit)]
    private struct InputUnion
    {
        [FieldOffset(0)]
        public MouseInput Mouse;
        [FieldOffset(0)]
        public KeybdInput Keyboard;
        [FieldOffset(0)]
        public HardwareInput Hardware;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MouseInput
    {
        public int Dx;
        public int Dy;
        public uint MouseData;
        public uint DwFlags;
        public uint Time;
        public nuint DwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct KeybdInput
    {
        public ushort WVk;
        public ushort WScan;
        public uint DwFlags;
        public uint Time;
        public nuint DwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct HardwareInput
    {
        public uint UMsg;
        public ushort WParamL;
        public ushort WParamH;
    }

    private static class NativeMethods
    {
        [DllImport("user32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern uint SendInput(uint cInputs, [In] NativeInput[] pInputs, int cbSize);

        [DllImport("user32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern int GetSystemMetrics(int nIndex);

        [DllImport("user32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nint GetForegroundWindow();

        [DllImport("user32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool IsWindow(nint hWnd);

        [DllImport("user32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nint OpenInputDesktop(uint dwFlags, [MarshalAs(UnmanagedType.Bool)] bool fInherit, uint dwDesiredAccess);

        [DllImport("user32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool CloseDesktop(nint hDesktop);

        [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool GetUserObjectInformationW(
            nint hObj,
            int nIndex,
            [Out] char[] pvInfo,
            uint nLength,
            out uint lpnLengthNeeded);

        [DllImport("user32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool OpenClipboard(nint hWndNewOwner);

        [DllImport("user32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool CloseClipboard();

        [DllImport("user32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool EmptyClipboard();

        [DllImport("user32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern uint EnumClipboardFormats(uint format);

        [DllImport("user32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nint GetClipboardData(uint uFormat);

        [DllImport("user32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nint SetClipboardData(uint uFormat, nint hMem);

        [DllImport("user32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern uint GetClipboardSequenceNumber();

        [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern uint RegisterClipboardFormatW(string lpszFormat);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nint GlobalAlloc(uint uFlags, nuint dwBytes);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nint GlobalFree(nint hMem);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nint GlobalLock(nint hMem);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool GlobalUnlock(nint hMem);

        [DllImport("kernel32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nuint GlobalSize(nint hMem);
    }
}
