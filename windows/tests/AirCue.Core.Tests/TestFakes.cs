using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Core.Interop;
using AirCue.Core.Live;

namespace AirCue.Core.Tests;

/// <summary>
/// Resolves an optional native <c>cptdive_core</c> shared library for live FFI contract tests.
/// Honors <c>AIRCUE_CORE_DLL</c> first, then probes <see cref="AppContext.BaseDirectory"/> via
/// <see cref="CoreNative.TryEnsureLoaded"/>. Never searches CWD or PATH.
/// </summary>
internal static class NativeCoreProbe
{
    internal const string EnvVarName = "AIRCUE_CORE_DLL";

    private static readonly object Sync = new();
    private static bool _probed;
    private static bool _available;
    private static string? _unavailableReason;

    internal static bool TryResolve(out string? skipReason)
    {
        lock (Sync)
        {
            if (_probed)
            {
                skipReason = _unavailableReason;
                return _available;
            }

            _probed = true;
            string? envPath = Environment.GetEnvironmentVariable(EnvVarName);
            if (!string.IsNullOrWhiteSpace(envPath))
            {
                string trimmed = envPath.Trim();
                if (!Path.IsPathFullyQualified(trimmed))
                {
                    _unavailableReason = $"{EnvVarName} must be an absolute path (got '{trimmed}').";
                    skipReason = _unavailableReason;
                    return false;
                }

                if (!File.Exists(trimmed))
                {
                    _unavailableReason = $"{EnvVarName} points to missing file '{trimmed}'.";
                    skipReason = _unavailableReason;
                    return false;
                }

                try
                {
                    CoreNative.ConfigureLibraryPath(trimmed);
                }
                catch (ArgumentException ex)
                {
                    _unavailableReason = $"Invalid {EnvVarName}: {ex.Message}";
                    skipReason = _unavailableReason;
                    return false;
                }
            }

            if (CoreNative.TryEnsureLoaded(out string? loadError))
            {
                _available = true;
                _unavailableReason = null;
                skipReason = null;
                return true;
            }

            _available = false;
            _unavailableReason = $"Native cptdive_core library unavailable (set {EnvVarName} to an absolute path): {loadError}";
            skipReason = _unavailableReason;
            return false;
        }
    }
}

/// <summary>
/// xUnit <see cref="FactAttribute"/> that executes when <c>cptdive_core</c> is available
/// (via <c>AIRCUE_CORE_DLL</c> or app directory) and cleanly skips otherwise.
/// </summary>
internal sealed class LiveCoreFactAttribute : FactAttribute
{
    public LiveCoreFactAttribute()
    {
        if (!NativeCoreProbe.TryResolve(out string? reason))
        {
            Skip = reason;
        }
    }
}

/// <summary>
/// xUnit <see cref="TheoryAttribute"/> that executes when <c>cptdive_core</c> is available
/// (via <c>AIRCUE_CORE_DLL</c> or app directory) and cleanly skips otherwise.
/// </summary>
internal sealed class LiveCoreTheoryAttribute : TheoryAttribute
{
    public LiveCoreTheoryAttribute()
    {
        if (!NativeCoreProbe.TryResolve(out string? reason))
        {
            Skip = reason;
        }
    }
}

/// <summary>Deterministic synthetic image and observation factory for hermetic tests.</summary>
internal static class SyntheticFrameBuilder
{
    internal const int ProbeWidth = 1288;
    internal const int ProbeHeight = 728;
    internal const int BytesPerPixel = 4;

    internal static byte[] CreateRgbaChecker(int width, int height, int cellSize = 14)
    {
        byte[] buffer = new byte[width * height * BytesPerPixel];
        for (int y = 0; y < height; y++)
        {
            for (int x = 0; x < width; x++)
            {
                bool bright = (((x / cellSize) + (y / cellSize)) & 1) == 0;
                int idx = (y * width + x) * BytesPerPixel;
                byte lum = bright ? (byte)220 : (byte)32;
                buffer[idx] = lum;
                buffer[idx + 1] = lum;
                buffer[idx + 2] = lum;
                buffer[idx + 3] = 255;
            }
        }
        return buffer;
    }

    internal static byte[] CreateSolidPixels(int width, int height, byte r, byte g, byte b, bool isBgra = false)
    {
        byte[] buffer = new byte[width * height * BytesPerPixel];
        for (int i = 0; i < buffer.Length; i += BytesPerPixel)
        {
            buffer[i] = isBgra ? b : r;
            buffer[i + 1] = g;
            buffer[i + 2] = isBgra ? r : b;
            buffer[i + 3] = 255;
        }
        return buffer;
    }

    internal static byte[] CreateStructuredLuma(int width = 320, int height = 200)
    {
        byte[] luma = new byte[width * height];
        for (int y = 0; y < height; y++)
        {
            for (int x = 0; x < width; x++)
            {
                luma[y * width + x] = (byte)(((x / 8) + (y / 8)) % 2 == 0 ? 210 : 30);
            }
        }
        return luma;
    }

    internal static byte[] CreateFlatLuma(byte value = 128, int width = 320, int height = 200)
    {
        byte[] luma = new byte[width * height];
        Array.Fill(luma, value);
        return luma;
    }

    internal static PictureFrame CreateStructuredFrame(int width = ProbeWidth, int height = ProbeHeight, bool isBlank = false) =>
        new(
            width: width,
            height: height,
            sampleLuma: isBlank ? CreateFlatLuma(0) : CreateStructuredLuma(),
            pixelData: isBlank ? default : CreateRgbaChecker(width, height),
            pixelFormat: "RGBA8",
            capturedUptimeNs: 1_000_000_000L,
            isBlankOrProtected: isBlank);

    internal static Observation CreateObservation(
        int pid = 4242,
        long windowId = 1001,
        string appId = "notepad.exe",
        string appName = "Notepad",
        string windowTitle = "Untitled - Notepad",
        ScreenRect? bounds = null,
        AccessibilityContext? accessibility = null,
        PictureFrame? frame = null,
        bool limitedSharing = false,
        bool isDesktop = false)
    {
        ScreenRect rect = bounds ?? new ScreenRect(0, 0, ProbeWidth, ProbeHeight);
        AccessibilityContext ax = accessibility ?? new AccessibilityContext(
            WindowTitle: windowTitle,
            WindowFrame: rect,
            Items: [],
            FocusedRole: ControlRole.TextField,
            Secure: false,
            FocusedFrame: new ScreenRect(100, 100, 300, 32));
        return new Observation(
            ProcessId: pid,
            BundleOrAppId: appId,
            AppName: appName,
            WindowId: windowId,
            Bounds: rect,
            Accessibility: ax,
            Picture: frame ?? CreateStructuredFrame(),
            CapturedAt: new DateTimeOffset(2026, 12, 28, 9, 0, 0, TimeSpan.Zero),
            LimitedSharing: limitedSharing,
            IsDesktop: isDesktop);
    }
}

/// <summary>Deterministic injectable clock for testing TTLs, cooldowns, and monotonic intervals.</summary>
internal sealed class FakeNanoClock : INanoClock
{
    private readonly object _lock = new();
    private long _nowUptimeNs;
    private DateTimeOffset _utcNow;
    private readonly List<TimeSpan> _recordedDelays = [];

    public long NowUptimeNs { get { lock (_lock) return _nowUptimeNs; } }
    public DateTimeOffset UtcNow { get { lock (_lock) return _utcNow; } }
    public List<TimeSpan> RecordedDelays { get { lock (_lock) return [.. _recordedDelays]; } }

    public FakeNanoClock(DateTimeOffset? startUtc = null, long startUptimeNs = 1_000_000_000L)
    {
        _utcNow = startUtc ?? new DateTimeOffset(2026, 12, 28, 9, 0, 0, TimeSpan.Zero);
        _nowUptimeNs = startUptimeNs;
    }

    public void Advance(TimeSpan delta)
    {
        lock (_lock)
        {
            _utcNow = _utcNow.Add(delta);
            _nowUptimeNs += (long)(delta.TotalMilliseconds * 1_000_000.0);
        }
    }

    public async Task DelayAsync(TimeSpan delay, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        lock (_lock)
        {
            _recordedDelays.Add(delay);
            if (delay > TimeSpan.Zero)
            {
                _utcNow = _utcNow.Add(delay);
                _nowUptimeNs += (long)(delay.TotalMilliseconds * 1_000_000.0);
            }
        }
        if (delay > TimeSpan.Zero)
        {
            await Task.Delay(1, ct).ConfigureAwait(false);
        }
    }
}

/// <summary>In-memory log sink recording all emitted entries.</summary>
internal sealed class RecordingLogSink : ILogSink
{
    public List<(LogLevel Level, string Category, string Message, Exception? Exception)> Entries { get; } = [];

    public bool IsEnabled(LogLevel level) => true;

    public void Write(LogLevel level, string category, string message, Exception? exception = null) =>
        Entries.Add((level, category, message, exception));
}

/// <summary>Hermetic fake <see cref="IPlatformPolicy"/> implementing RFC-v2 Windows hotkey translation rules.</summary>
internal sealed class FakePlatformPolicy : IPlatformPolicy
{
    public PlatformMode Platform => PlatformMode.Windows;
    public string OsName => "windows";

    private static readonly HashSet<string> ProtectedApps = new(StringComparer.OrdinalIgnoreCase)
    {
        "consent.exe",
        "credentialuibroker.exe",
        "logonui.exe",
        "lockapp.exe",
        "securityhealthhost.exe",
        "lsass.exe",
        "explorer.exe",
    };

    private static readonly HashSet<string> VaultApps = new(StringComparer.OrdinalIgnoreCase)
    {
        "1password.exe",
        "keepass.exe",
        "bitwarden.exe",
    };

    private static readonly HashSet<string> TerminalApps = new(StringComparer.OrdinalIgnoreCase)
    {
        "windowsterminal.exe",
        "pwsh.exe",
        "powershell.exe",
        "cmd.exe",
    };

    public IReadOnlyList<string> TranslateHotkeys(
        IReadOnlyList<string> canonicalKeys,
        string? targetAppId = null,
        bool isDestructiveDeleteContext = false)
    {
        _ = targetAppId;
        if (canonicalKeys.Count == 0)
        {
            return [];
        }

        var upper = canonicalKeys.Select(k => k.Trim().ToUpperInvariant()).ToArray();
        if (upper.Length == 2 && upper[0] == "CMD")
        {
            return upper[1] switch
            {
                "Q" => ["ALT", "F4"],
                "[" => ["ALT", "LEFT"],
                "]" => ["ALT", "RIGHT"],
                "BACKSPACE" => isDestructiveDeleteContext ? ["SHIFT", "DELETE"] : ["DELETE"],
                _ => ["CTRL", upper[1]],
            };
        }

        return upper.Select(k => k == "CMD" ? "CTRL" : k).ToArray();
    }

    public bool IsProtectedApp(string appId, string? executablePath = null) =>
        ProtectedApps.Contains(Path.GetFileName(appId))
        || (!string.IsNullOrEmpty(executablePath) && ProtectedApps.Contains(Path.GetFileName(executablePath)));

    public bool IsHighRiskApp(string appId, string? executablePath = null) =>
        IsTerminalApp(appId, executablePath) || IsCredentialVaultApp(appId, executablePath);

    public bool IsOpaqueCanvasApp(string appId, string? executablePath = null) =>
        string.Equals(Path.GetFileName(appId), "canvas.exe", StringComparison.OrdinalIgnoreCase)
        || string.Equals(Path.GetFileName(executablePath), "canvas.exe", StringComparison.OrdinalIgnoreCase);

    public bool IsTerminalApp(string appId, string? executablePath = null) =>
        TerminalApps.Contains(Path.GetFileName(appId))
        || (!string.IsNullOrEmpty(executablePath) && TerminalApps.Contains(Path.GetFileName(executablePath)));

    public bool IsBrowserApp(string appId, string? executablePath = null) =>
        string.Equals(Path.GetFileName(appId), "msedge.exe", StringComparison.OrdinalIgnoreCase)
        || string.Equals(Path.GetFileName(executablePath), "msedge.exe", StringComparison.OrdinalIgnoreCase);

    public bool IsCredentialVaultApp(string appId, string? executablePath = null) =>
        VaultApps.Contains(Path.GetFileName(appId))
        || (!string.IsNullOrEmpty(executablePath) && VaultApps.Contains(Path.GetFileName(executablePath)));

    public bool ContainsSensitiveSubstring(string text) =>
        text.Contains("password", StringComparison.OrdinalIgnoreCase)
        || text.Contains("api_key", StringComparison.OrdinalIgnoreCase);

    public string? GetOpaqueInputHint(string appId) =>
        IsOpaqueCanvasApp(appId) ? "Self-drawn canvas: click input field once before typing." : null;

    public string GetPlatformPromptHints() => "os=windows; translate CMD shortcuts to CTRL/ALT equivalents.";
}

/// <summary>Hermetic fake <see cref="IInputInjector"/> verifying nonce and per-segment safety checks.</summary>
internal sealed class FakeInputInjector : IInputInjector
{
    public nuint ExtraInfoNonce { get; } = 0xA1B2C3D4u;
    public double SecondsSinceLastPhysicalKeyDown { get; set; } = 10.0;
    public double SecondsSinceLastPhysicalPointerEvent { get; set; } = 10.0;
    public double? SecondsSinceLastSyntheticInput { get; set; }
    public long? LastPhysicalInputUptimeNs { get; set; }

    public List<string> TypedSegments { get; } = [];
    public List<IReadOnlyList<string>> SentChords { get; } = [];
    public List<int> SentHoldDurationsMs { get; } = [];
    public List<(ScreenPoint Point, PointerButton Button, Guid Owner)> OwnedMouseDowns { get; } = [];
    public List<(ScreenPoint Point, PointerButton Button, Guid Owner)> HeldPointerUpdates { get; } = [];
    public FakeNanoClock? Clock { get; set; }
    public int PreDispatchCheckCalls { get; private set; }
    public int ReleasedCount { get; private set; }

    private readonly HashSet<PointerButton> _heldButtons = [];
    private readonly Dictionary<PointerButton, Guid> _heldButtonOwners = [];

    public bool HasHeldMouseButton => _heldButtons.Count > 0;
    public PointerButton? PrimaryHeldButton =>
        _heldButtons.Contains(PointerButton.Left) ? PointerButton.Left
        : _heldButtons.Contains(PointerButton.Right) ? PointerButton.Right
        : _heldButtons.Contains(PointerButton.Middle) ? PointerButton.Middle
        : null;
    public bool OwnsPress(PointerButton button, Guid owner) =>
        _heldButtons.Contains(button) && _heldButtonOwners.TryGetValue(button, out Guid current) && current == owner;

    public event System.Action<bool>? HoldToTalkChanged;

    public void RaiseHoldToTalk(bool pressed) => HoldToTalkChanged?.Invoke(pressed);

    public Task MovePointerAsync(ScreenPoint pointGlobal, bool relative = false, int dx = 0, int dy = 0, double? speed = null, CancellationToken ct = default) => Task.CompletedTask;
    public List<ScreenPoint> Clicked { get; } = [];
    public Task ClickAsync(ScreenPoint pointGlobal, PointerButton button = PointerButton.Left, int count = 1, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        Clicked.Add(pointGlobal);
        return Task.CompletedTask;
    }
    public Task MouseDownAsync(ScreenPoint pointGlobal, PointerButton button = PointerButton.Left, CancellationToken ct = default)
    {
        _heldButtons.Add(button);
        _heldButtonOwners.Remove(button);
        return Task.CompletedTask;
    }
    public Task MouseUpAsync(ScreenPoint pointGlobal, PointerButton button = PointerButton.Left, CancellationToken ct = default)
    {
        _heldButtons.Remove(button);
        _heldButtonOwners.Remove(button);
        return Task.CompletedTask;
    }
    public async Task DispatchMouseDownOwnedAsync(
        ScreenPoint pointGlobal,
        PointerButton button,
        Guid owner,
        PreDispatchSafetyCheck preDispatchCheck,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(preDispatchCheck);
        ct.ThrowIfCancellationRequested();
        PreDispatchCheckCalls++;
        if (!await preDispatchCheck(ct).ConfigureAwait(false))
        {
            throw new DiveError("Pre-dispatch safety check rejected owned mouse-down.");
        }
        _heldButtons.Add(button);
        _heldButtonOwners[button] = owner;
        OwnedMouseDowns.Add((pointGlobal, button, owner));
    }
    public async Task PostHeldPointerUpdateAsync(
        ScreenPoint pointGlobal,
        PointerButton button,
        Guid owner,
        PreDispatchSafetyCheck preDispatchCheck,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(preDispatchCheck);
        if (!OwnsPress(button, owner))
        {
            throw new InvalidOperationException($"Pointer button {button} is not owned by {owner}.");
        }
        ct.ThrowIfCancellationRequested();
        PreDispatchCheckCalls++;
        if (!await preDispatchCheck(ct).ConfigureAwait(false))
        {
            _heldButtons.Remove(button);
            _heldButtonOwners.Remove(button);
            ReleasedCount++;
            throw new DiveError("Pre-dispatch safety check rejected held pointer update.");
        }
        HeldPointerUpdates.Add((pointGlobal, button, owner));
    }
    public Task ReleaseHeldMouseButtonsAsync(PointerButton? button = null, Guid? owner = null, CancellationToken ct = default)
    {
        _ = ct;
        var matched = _heldButtons
            .Where(b => (!button.HasValue || b == button.Value)
                && (!owner.HasValue || (_heldButtonOwners.TryGetValue(b, out Guid held) && held == owner.Value)))
            .ToArray();
        foreach (PointerButton b in matched)
        {
            _heldButtons.Remove(b);
            _heldButtonOwners.Remove(b);
        }
        if (matched.Length > 0)
        {
            ReleasedCount++;
        }
        return Task.CompletedTask;
    }
    public Task DragAsync(ScreenPoint fromGlobal, ScreenPoint toGlobal, int durationMs = 300, PointerButton button = PointerButton.Left, CancellationToken ct = default) => Task.CompletedTask;
    public Task StrokeAsync(IReadOnlyList<ScreenPoint> pointsGlobal, int durationMs = 450, PointerButton button = PointerButton.Left, bool smooth = true, int? holdEndMs = null, CancellationToken ct = default) => Task.CompletedTask;
    public Task ScrollAsync(ScreenPoint pointGlobal, int dx, int dy, CancellationToken ct = default) => Task.CompletedTask;

    public async Task SendKeyChordAsync(IReadOnlyList<string> platformKeys, PreDispatchSafetyCheck? preDispatchCheck = null, CancellationToken ct = default)
    {
        if (preDispatchCheck is not null)
        {
            PreDispatchCheckCalls++;
            if (!await preDispatchCheck(ct).ConfigureAwait(false))
            {
                return;
            }
        }
        SentChords.Add(platformKeys.ToArray());
    }

    public async Task SendKeyChordAsync(
        IReadOnlyList<string> platformKeys,
        int holdMs,
        PreDispatchSafetyCheck? preDispatchCheck = null,
        CancellationToken ct = default)
    {
        if (holdMs is < 25 or > 2500)
        {
            throw new DiveError($"hold_ms must be within 25..2500 (got {holdMs}).");
        }
        ct.ThrowIfCancellationRequested();
        if (preDispatchCheck is not null)
        {
            PreDispatchCheckCalls++;
            if (!await preDispatchCheck(ct).ConfigureAwait(false))
            {
                return;
            }
        }

        INanoClock clock = (INanoClock?)Clock ?? SystemNanoClock.Shared;
        ulong? gateGen = LiveDispatchGate.Current?.Generation;
        long deadlineNs = clock.NowUptimeNs + holdMs * 1_000_000L;
        do
        {
            LiveDispatchGate.CheckDrag(gateGen, ct);
            if (preDispatchCheck is not null)
            {
                PreDispatchCheckCalls++;
                if (!await preDispatchCheck(ct).ConfigureAwait(false))
                {
                    return;
                }
            }
            long remainingMs = (deadlineNs - clock.NowUptimeNs) / 1_000_000L;
            if (remainingMs <= 0)
            {
                break;
            }
            await clock.DelayAsync(TimeSpan.FromMilliseconds(Math.Min(12L, remainingMs)), ct).ConfigureAwait(false);
        }
        while (clock.NowUptimeNs < deadlineNs);

        LiveDispatchGate.CheckDrag(gateGen, ct);
        SentChords.Add(platformKeys.ToArray());
        SentHoldDurationsMs.Add(holdMs);
    }

    public async Task TypeTextAsync(string text, double perEventDelayMs = 0.25, bool allowClipboardFallback = true, PreDispatchSafetyCheck? preDispatchCheck = null, CancellationToken ct = default)
    {
        _ = perEventDelayMs;
        _ = allowClipboardFallback;
        const int chunkSize = 4;
        for (int i = 0; i < text.Length; i += chunkSize)
        {
            ct.ThrowIfCancellationRequested();
            if (preDispatchCheck is not null)
            {
                PreDispatchCheckCalls++;
                if (!await preDispatchCheck(ct).ConfigureAwait(false))
                {
                    return;
                }
            }
            TypedSegments.Add(text.Substring(i, Math.Min(chunkSize, text.Length - i)));
        }
    }

    public Task ReleaseAllAsync(CancellationToken ct = default)
    {
        _heldButtons.Clear();
        _heldButtonOwners.Clear();
        ReleasedCount++;
        return Task.CompletedTask;
    }

    public Task StartInputMonitorAsync(CancellationToken ct = default) => Task.CompletedTask;
    public void StopInputMonitor() { }
    public Task<IReadOnlyList<HotkeyConflict>> ScanHotkeyConflictsAsync(IReadOnlyList<HotkeyBinding> bindings, CancellationToken ct = default) =>
        Task.FromResult<IReadOnlyList<HotkeyConflict>>([]);
}

/// <summary>Hermetic fake <see cref="IAccessibilityTree"/> protecting password controls.</summary>
internal sealed class FakeAccessibilityTree : IAccessibilityTree
{
    public AccessibilityContext NextContext { get; set; } = AccessibilityContext.Empty();
    public AccessibilityItem? NextHit { get; set; }
    public string? NonProtectedValue { get; set; } = "hello";
    public int WarmUpCount { get; private set; }
    public int IsDisabledControlCalls { get; private set; }
    public HashSet<ScreenPoint> DisabledPoints { get; } = [];
    public Func<WindowSnapshot, ScreenPoint, bool>? DisabledControlPredicate { get; set; }

    public Task<AccessibilityContext> InspectWindowAsync(WindowSnapshot window, bool warmUpChromium = false, CancellationToken ct = default)
    {
        if (warmUpChromium) WarmUpCount++;
        return Task.FromResult(NextContext);
    }

    public Task<AccessibilityItem?> HitTestAsync(WindowSnapshot window, ScreenPoint pointGlobal, CancellationToken ct = default) =>
        Task.FromResult(NextHit is { IsProtectedInput: true } ? AccessibilityItem.ProtectedInput(pointGlobal) : NextHit);

    public Task<bool> IsDisabledControlAsync(WindowSnapshot window, ScreenPoint pointGlobal, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        IsDisabledControlCalls++;
        if (window.IsSecureDesktop || window.IsSelfProcess || !pointGlobal.IsFinite)
        {
            return Task.FromResult(false);
        }
        if (DisabledControlPredicate is not null)
        {
            return Task.FromResult(DisabledControlPredicate(window, pointGlobal));
        }
        return Task.FromResult(DisabledPoints.Any(p => p.DistanceTo(pointGlobal) <= 2.0));
    }

    public Task<bool> TryInvokeAsync(WindowSnapshot window, AccessibilityItem item, CancellationToken ct = default) =>
        Task.FromResult(item.CanPress && !item.IsProtectedInput);

    public Task<string?> TryReadValueAsync(WindowSnapshot window, AccessibilityItem item, CancellationToken ct = default) =>
        Task.FromResult(item.IsProtectedInput ? null : NonProtectedValue);

    public Task WarmUpChromiumAsync(int processId, long windowHandle, CancellationToken ct = default)
    {
        WarmUpCount++;
        return Task.CompletedTask;
    }
}

/// <summary>Hermetic fake <see cref="IAppWorkspace"/> enforcing self-PID exclusion.</summary>
internal sealed class FakeAppWorkspace : IAppWorkspace
{
    public WindowSnapshot? Foreground { get; set; }
    public int SelfProcessId { get; } = Environment.ProcessId;
    public long SelfWindowHandle { get; } = 0x5E1F;

    public bool IsSelfWindow(int processId, long windowHandle) =>
        processId == SelfProcessId || windowHandle == SelfWindowHandle;

    public Task<IReadOnlyList<AppTarget>> DiscoverAppsAsync(CancellationToken ct = default) =>
        Task.FromResult<IReadOnlyList<AppTarget>>([]);

    public Task<WindowSnapshot?> GetForegroundWindowAsync(CancellationToken ct = default) =>
        Task.FromResult(Foreground);

    public Task<IReadOnlyList<WindowSnapshot>> EnumerateWindowsAsync(bool includeSelf = false, CancellationToken ct = default) =>
        Task.FromResult<IReadOnlyList<WindowSnapshot>>([]);

    public Task<WindowSnapshot?> GetWindowAsync(long windowHandle, CancellationToken ct = default) =>
        Task.FromResult(Foreground?.WindowHandle == windowHandle ? Foreground : null);

    public Task<bool> ActivateAppAsync(AppTarget target, CancellationToken ct = default) =>
        Task.FromResult(true);

    public Task<bool> ActivateWindowAsync(WindowSnapshot window, CancellationToken ct = default) =>
        Task.FromResult(!IsSelfWindow(window.ProcessId, window.WindowHandle));

    public Task<bool> CloseAsync(WindowSnapshot window, CloseTarget target, CancellationToken ct = default) =>
        Task.FromResult(!IsSelfWindow(window.ProcessId, window.WindowHandle));

    public Task<ScreenRect?> GetTaskbarBoundsAsync(string monitorId, CancellationToken ct = default) =>
        Task.FromResult<ScreenRect?>(new ScreenRect(0, 1032, 1920, 48));

    public ElevationInspection InspectElevation(int processId, long windowHandle) =>
        new(false, ProcessIntegrityLevel.Medium, false, IsSelfWindow(processId, windowHandle));
}

/// <summary>Hermetic fake <see cref="IScreenCapture"/> for virtual desktop and fail-closed frame tests.</summary>
internal sealed class FakeScreenCapture : IScreenCapture
{
    public PictureFrame? WindowFrame { get; set; }
    public bool SupportsMonitorCapture { get; set; } = true;
    public bool ReturnBlankOrProtected { get; set; }
    public bool ScreenSharingActive { get; set; }
    public int CaptureExactSizeProbeCalls { get; private set; }
    public ScreenSize? LastExactProbeSize { get; private set; }
    public FakeNanoClock? Clock { get; set; }
    private long _syntheticProbeNs = 1_000_000_000L;

    public Task<VirtualDesktopGeometry> GetVirtualDesktopAsync(CancellationToken ct = default)
    {
        var primary = new ScreenGeometry(
            "DISPLAY1",
            new ScreenRect(0, 0, SyntheticFrameBuilder.ProbeWidth, SyntheticFrameBuilder.ProbeHeight),
            new ScreenRect(0, 0, SyntheticFrameBuilder.ProbeWidth, SyntheticFrameBuilder.ProbeHeight - 48),
            1.0,
            true);
        return Task.FromResult(new VirtualDesktopGeometry([primary], primary.BoundsPx));
    }

    public Task<PictureFrame> CaptureMonitorAsync(string monitorId, int? maxDimension = null, CancellationToken ct = default) =>
        Task.FromResult(SyntheticFrameBuilder.CreateStructuredFrame(isBlank: ReturnBlankOrProtected));

    public Task<PictureFrame> CaptureRegionAsync(ScreenRect regionPx, bool nativeOneToOne = true, CancellationToken ct = default) =>
        Task.FromResult(SyntheticFrameBuilder.CreateStructuredFrame((int)Math.Max(1, regionPx.Width), (int)Math.Max(1, regionPx.Height), ReturnBlankOrProtected));

    public Task<PictureFrame> CaptureWindowAsync(WindowSnapshot window, int? maxDimension = null, CancellationToken ct = default) =>
        Task.FromResult(WindowFrame ?? SyntheticFrameBuilder.CreateStructuredFrame(isBlank: ReturnBlankOrProtected || window.IsCloaked));

    public Task<TimelineProbeFrame?> CaptureExactSizeProbeAsync(WindowSnapshot window, ScreenSize exactSize, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        CaptureExactSizeProbeCalls++;
        LastExactProbeSize = exactSize;

        if (ReturnBlankOrProtected || window.IsSecureDesktop || window.IsCloaked || window.IsSelfProcess || !exactSize.IsValid)
        {
            return Task.FromResult<TimelineProbeFrame?>(null);
        }

        ScreenRect frameBoundsPx = window.IsDesktop
            ? new ScreenRect(0, 0, SyntheticFrameBuilder.ProbeWidth, SyntheticFrameBuilder.ProbeHeight)
            : window.EffectiveBoundsPx;
        if (frameBoundsPx.IsEmpty)
        {
            return Task.FromResult<TimelineProbeFrame?>(null);
        }

        int width = Math.Max(2, (int)Math.Round(exactSize.Width, MidpointRounding.AwayFromZero));
        int height = Math.Max(2, (int)Math.Round(exactSize.Height, MidpointRounding.AwayFromZero));
        long capturedNs;
        if (Clock is not null)
        {
            capturedNs = Clock.NowUptimeNs;
        }
        else
        {
            _syntheticProbeNs += 70_000_000L;
            capturedNs = _syntheticProbeNs;
        }

        var frame = new PictureFrame(
            width: width,
            height: height,
            sampleLuma: SyntheticFrameBuilder.CreateStructuredLuma(),
            pixelData: SyntheticFrameBuilder.CreateRgbaChecker(width, height),
            pixelFormat: "RGBA8",
            capturedUptimeNs: capturedNs,
            isBlankOrProtected: false);
        return Task.FromResult<TimelineProbeFrame?>(new TimelineProbeFrame(frame, frameBoundsPx));
    }

    public Task<bool> IsScreenSharingActiveAsync(CancellationToken ct = default) =>
        Task.FromResult(ScreenSharingActive);
}

/// <summary>Hermetic fake <see cref="ISecretVaultAndPaths"/> verifying key normalization and clipboard sequence guards.</summary>
internal sealed class FakeSecretVaultAndPaths : ISecretVaultAndPaths
{
    private readonly Dictionary<string, string> _secrets = new(StringComparer.Ordinal);
    private uint _clipboardSequence = 10;
    private string _clipboardText = "original";

    public string DataDirectory { get; } = "/virtual/AirCue";
    public string CredentialsPath { get; } = "/virtual/AirCue/credentials.json";
    public string PreferencesPath { get; } = "/virtual/AirCue/preferences.json";
    public string HistoryDatabasePath { get; } = "/virtual/AirCue/history.sqlite3";
    public string LogsDirectory { get; } = "/virtual/AirCue/Logs";
    public SecureDesktopStatus DesktopStatus { get; set; } = SecureDesktopStatus.FailClosed("initial");
    public string ClipboardText => _clipboardText;

    public event System.Action<SecureDesktopStatus>? SecureDesktopChanged;

    public void SetDesktopStatus(SecureDesktopStatus status)
    {
        DesktopStatus = status;
        SecureDesktopChanged?.Invoke(status);
    }

    public void SimulateExternalClipboardWrite(string externalText)
    {
        _clipboardText = externalText;
        _clipboardSequence++;
    }

    public string NormalizeCredentialKey(string rawScopeKey, bool isSpeech = false)
    {
        string trimmed = rawScopeKey.Trim().TrimEnd('/');
        if (trimmed.EndsWith("/v1", StringComparison.OrdinalIgnoreCase))
        {
            trimmed = trimmed[..^3];
        }
        return isSpeech ? $"speech|{trimmed}" : trimmed;
    }

    public Task<string?> GetSecretAsync(string scopeKey, CancellationToken ct = default) =>
        Task.FromResult(_secrets.TryGetValue(NormalizeCredentialKey(scopeKey), out string? value) ? value : null);

    public Task SetSecretAsync(string scopeKey, ReadOnlyMemory<char> secret, CancellationToken ct = default)
    {
        _secrets[NormalizeCredentialKey(scopeKey)] = new string(secret.Span);
        return Task.CompletedTask;
    }

    public Task DeleteSecretAsync(string scopeKey, CancellationToken ct = default)
    {
        _secrets.Remove(NormalizeCredentialKey(scopeKey));
        return Task.CompletedTask;
    }

    public void EnsureSafeStoragePath(string path, bool isDirectory)
    {
        if (string.IsNullOrWhiteSpace(path))
        {
            throw new ArgumentException("Path must be non-empty.", nameof(path));
        }
    }

    public Task WriteAllBytesAtomicSafeAsync(string path, ReadOnlyMemory<byte> bytes, CancellationToken ct = default) =>
        Task.CompletedTask;

    public SecureDesktopStatus QuerySecureDesktopStatus() => DesktopStatus;

    public uint GetClipboardSequenceNumber() => _clipboardSequence;

    public Task<ClipboardLease> SetPrivateClipboardTextAsync(string text, CancellationToken ct = default)
    {
        bool hadData = _clipboardText.Length > 0;
        _clipboardText = text;
        _clipboardSequence++;
        return Task.FromResult(new ClipboardLease(_clipboardSequence, hadData));
    }

    public Task RestoreClipboardAsync(ClipboardLease lease, CancellationToken ct = default)
    {
        if (_clipboardSequence == lease.InitialSequenceNumber)
        {
            _clipboardText = lease.HadOriginalData ? "original" : string.Empty;
            _clipboardSequence++;
        }
        return Task.CompletedTask;
    }

    public bool TryAcquireSingleInstance(out IDisposable? instanceLease)
    {
        instanceLease = new NoopDisposable();
        return true;
    }

    public TimeSpan GetAdvisoryLastInputIdleTime() => TimeSpan.FromSeconds(5);

    private sealed class NoopDisposable : IDisposable
    {
        public void Dispose() { }
    }
}

/// <summary>Hermetic fake <see cref="IAudioCaptureAndGuard"/> verifying 1.25s typing guard and buffer purge.</summary>
internal sealed class FakeAudioCaptureAndGuard : IAudioCaptureAndGuard
{
    public bool IsCapturing { get; private set; }
    public int SampleRateHz { get; private set; } = 16000;
    public bool IsScreenLocked { get; set; }
    public double SecondsSincePhysicalKeyDown { get; set; } = 10.0;
    public int BufferedBytes { get; set; }
    public int PurgeCallCount { get; private set; }

    public event System.Action<AudioIntakeSuppressionReason>? SuppressionChanged;

    public Task<MicPrivacyStatus> GetMicPrivacyStatusAsync(CancellationToken ct = default) =>
        Task.FromResult(new MicPrivacyStatus(true, false, false, "Virtual Mic"));

    public AudioIntakeSuppressionReason EvaluateSuppression(bool speechActive)
    {
        if (IsScreenLocked)
        {
            SuppressionChanged?.Invoke(AudioIntakeSuppressionReason.ScreenLocked);
            return AudioIntakeSuppressionReason.ScreenLocked;
        }
        if (!speechActive && SecondsSincePhysicalKeyDown < IAudioCaptureAndGuard.DefaultTypingHoldoffSeconds)
        {
            SuppressionChanged?.Invoke(AudioIntakeSuppressionReason.PhysicalTyping);
            return AudioIntakeSuppressionReason.PhysicalTyping;
        }
        return AudioIntakeSuppressionReason.None;
    }

    public Task StartCaptureAsync(int targetSampleRateHz, Pcm16FrameCallback onFrame, CancellationToken ct = default)
    {
        IsCapturing = true;
        SampleRateHz = targetSampleRateHz;
        onFrame(new byte[320], targetSampleRateHz, 1_000_000_000L);
        return Task.CompletedTask;
    }

    public Task StopCaptureAsync(CancellationToken ct = default)
    {
        IsCapturing = false;
        return Task.CompletedTask;
    }

    public void PurgeBufferedAudio()
    {
        BufferedBytes = 0;
        PurgeCallCount++;
    }

    public bool TryGetPinnedLocalAsrModel(out string? modelPath, out string? expectedSha256Hex)
    {
        modelPath = null;
        expectedSha256Hex = null;
        return false;
    }
}

/// <summary>Hermetic fake <see cref="IWebRTCPeer"/> validating URL-decoded query-secret rejection.</summary>
internal sealed class FakeWebRTCPeer : IWebRTCPeer
{
    private static readonly HashSet<string> ForbiddenQueryKeys = new(StringComparer.OrdinalIgnoreCase)
    {
        "api_key",
        "apikey",
        "token",
        "access_token",
        "key",
        "secret",
        "authorization",
    };

    public bool IsAvailable => false;
    public bool IsConnected { get; private set; }
    public string TransportName => "null";

    public event System.Action<WebRtcPeerEvent>? EventReceived;

    public bool ValidateEndpointNoQuerySecrets(Uri endpoint, out string? offendingParameter)
    {
        offendingParameter = null;
        string query = endpoint.Query;
        if (string.IsNullOrEmpty(query))
        {
            return true;
        }

        foreach (string part in query.TrimStart('?').Split('&', StringSplitOptions.RemoveEmptyEntries))
        {
            int eq = part.IndexOf('=');
            string rawKey = eq >= 0 ? part[..eq] : part;
            string decodedKey = Uri.UnescapeDataString(rawKey.Replace('+', ' '));
            if (ForbiddenQueryKeys.Contains(decodedKey))
            {
                offendingParameter = decodedKey;
                return false;
            }
        }
        return true;
    }

    public Task ConnectAsync(WebRtcConnectOptions options, CancellationToken ct = default)
    {
        IsConnected = true;
        EventReceived?.Invoke(new WebRtcPeerEvent.Connected());
        return Task.CompletedTask;
    }

    public Task PushVideoFrameAsync(PictureFrame frame, CancellationToken ct = default) => Task.CompletedTask;
    public Task PushPcm16AudioAsync(ReadOnlyMemory<byte> pcm16Bytes, int sampleRateHz, CancellationToken ct = default) => Task.CompletedTask;
    public Task SendDataMessageAsync(string jsonPayload, CancellationToken ct = default) => Task.CompletedTask;

    public Task DisconnectAsync(CancellationToken ct = default)
    {
        IsConnected = false;
        EventReceived?.Invoke(new WebRtcPeerEvent.Disconnected("closed"));
        return Task.CompletedTask;
    }

    public ValueTask DisposeAsync() => ValueTask.CompletedTask;
}
