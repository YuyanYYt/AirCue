using AirCue.Core.Domain;

namespace AirCue.Core.Interfaces;

/// <summary>Pointer button selector for <see cref="IInputInjector"/>.</summary>
public enum PointerButton
{
    /// <summary>Primary left mouse button.</summary>
    Left,
    /// <summary>Secondary right mouse button.</summary>
    Right,
    /// <summary>Middle mouse button.</summary>
    Middle,
}

/// <summary>
/// Callback checked immediately before every multi-segment Unicode chunk or synthetic step
/// to re-verify foreground focus, cancellation, <c>IsSecureDesktop</c>, and hard-block state.
/// </summary>
/// <param name="ct">Cancellation token for the active dispatch.</param>
/// <returns><c>true</c> if dispatch may continue; <c>false</c> to abort immediately.</returns>
public delegate ValueTask<bool> PreDispatchSafetyCheck(CancellationToken ct);

/// <summary>
/// OS abstraction #3: <c>SendInput</c> injection tagged with a per-process CSPRNG <c>dwExtraInfo</c> nonce,
/// virtual-screen coordinates, Unicode text / clipboard fallback, key chords, physical-only
/// <c>WH_KEYBOARD_LL</c>/<c>WH_MOUSE_LL</c> tap timestamps filtering both <c>LLKHF_INJECTED</c> and
/// <c>LLKHF_LOWER_IL_INJECTED</c>, hold-to-talk events, and hotkey conflict scanning.
/// Implementations must re-check focus, cancellation, secure desktop, and hard-block immediately before
/// every multi-segment Unicode chunk, and must not claim zero <c>WM_MOUSEMOVE</c>/<c>WM_MOUSELEAVE</c>
/// when restoring cursor position.
/// </summary>
public interface IInputInjector
{
    /// <summary>Per-process CSPRNG <c>dwExtraInfo</c> nonce used to tag all self-injected input events.</summary>
    nuint ExtraInfoNonce { get; }

    /// <summary>Elapsed seconds since the last physical (non-injected) keyboard down event.</summary>
    double SecondsSinceLastPhysicalKeyDown { get; }

    /// <summary>Elapsed seconds since the last physical (non-injected) pointer event.</summary>
    double SecondsSinceLastPhysicalPointerEvent { get; }

    /// <summary>Elapsed seconds since the last self-injected synthetic input event, or <c>null</c> if none.</summary>
    double? SecondsSinceLastSyntheticInput { get; }

    /// <summary>Monotonic nanosecond timestamp of the latest physical HID event, or <c>null</c> if none.</summary>
    long? LastPhysicalInputUptimeNs { get; }

    /// <summary>Raised on physical hold-to-talk hotkey press (<c>true</c>) and release (<c>false</c>).</summary>
    event System.Action<bool>? HoldToTalkChanged;

    /// <summary>Moves the pointer to <paramref name="pointGlobal"/> in virtual-screen pixels (or applies relative deltas).</summary>
    Task MovePointerAsync(
        ScreenPoint pointGlobal,
        bool relative = false,
        int dx = 0,
        int dy = 0,
        double? speed = null,
        CancellationToken ct = default);

    /// <summary>Dispatches a click sequence at <paramref name="pointGlobal"/>.</summary>
    Task ClickAsync(
        ScreenPoint pointGlobal,
        PointerButton button = PointerButton.Left,
        int count = 1,
        CancellationToken ct = default);

    /// <summary>Presses the specified mouse button down at <paramref name="pointGlobal"/>.</summary>
    Task MouseDownAsync(
        ScreenPoint pointGlobal,
        PointerButton button = PointerButton.Left,
        CancellationToken ct = default);

    /// <summary>Releases the specified mouse button at <paramref name="pointGlobal"/>.</summary>
    Task MouseUpAsync(
        ScreenPoint pointGlobal,
        PointerButton button = PointerButton.Left,
        CancellationToken ct = default);

    /// <summary>Drags between two virtual-screen pixel coordinates over <paramref name="durationMs"/>.</summary>
    Task DragAsync(
        ScreenPoint fromGlobal,
        ScreenPoint toGlobal,
        int durationMs = 300,
        PointerButton button = PointerButton.Left,
        CancellationToken ct = default);

    /// <summary>Drags along a multi-point virtual-screen path.</summary>
    Task StrokeAsync(
        IReadOnlyList<ScreenPoint> pointsGlobal,
        int durationMs = 450,
        PointerButton button = PointerButton.Left,
        bool smooth = true,
        int? holdEndMs = null,
        CancellationToken ct = default);

    /// <summary>Scrolls at <paramref name="pointGlobal"/> by pixel/wheel deltas.</summary>
    Task ScrollAsync(
        ScreenPoint pointGlobal,
        int dx,
        int dy,
        CancellationToken ct = default);

    /// <summary>Sends a platform-translated keyboard shortcut chord or key sequence.</summary>
    Task SendKeyChordAsync(
        IReadOnlyList<string> platformKeys,
        PreDispatchSafetyCheck? preDispatchCheck = null,
        CancellationToken ct = default);

    /// <summary>
    /// Injects Unicode text in bounded segments (with optional privacy-safe clipboard fallback).
    /// Must invoke <paramref name="preDispatchCheck"/> immediately before every segment.
    /// </summary>
    Task TypeTextAsync(
        string text,
        double perEventDelayMs = 0.25,
        bool allowClipboardFallback = true,
        PreDispatchSafetyCheck? preDispatchCheck = null,
        CancellationToken ct = default);

    /// <summary>Releases any held modifier keys and mouse buttons defensively.</summary>
    Task ReleaseAllAsync(CancellationToken ct = default);

    /// <summary>Starts physical-only low-level hook monitoring for timing guards and hold-to-talk.</summary>
    Task StartInputMonitorAsync(CancellationToken ct = default);

    /// <summary>Stops low-level input monitoring hooks.</summary>
    void StopInputMonitor();

    /// <summary>Scans requested global shortcuts for conflicts with OS or existing bindings.</summary>
    Task<IReadOnlyList<HotkeyConflict>> ScanHotkeyConflictsAsync(
        IReadOnlyList<HotkeyBinding> bindings,
        CancellationToken ct = default);

    /// <summary>True when at least one mouse button is currently held down by this injector.</summary>
    bool HasHeldMouseButton => false;

    /// <summary>Primary currently held mouse button, or <c>null</c> if none are held.</summary>
    PointerButton? PrimaryHeldButton => null;

    /// <summary>True when <paramref name="owner"/> currently owns the held press for <paramref name="button"/>.</summary>
    bool OwnsPress(PointerButton button, Guid owner) => false;

    /// <summary>
    /// Dispatches an owner-fenced mouse-down event after verifying the mandatory non-null
    /// <paramref name="preDispatchCheck"/> callback.
    /// </summary>
    Task DispatchMouseDownOwnedAsync(
        ScreenPoint pointGlobal,
        PointerButton button,
        Guid owner,
        PreDispatchSafetyCheck preDispatchCheck,
        CancellationToken ct = default) =>
        throw new NotSupportedException("Owned mouse-down dispatch is not supported by this IInputInjector implementation.");

    /// <summary>
    /// Dispatches an owner-fenced held-pointer move update after verifying the mandatory non-null
    /// <paramref name="preDispatchCheck"/> callback and pinned window ownership.
    /// </summary>
    Task PostHeldPointerUpdateAsync(
        ScreenPoint pointGlobal,
        PointerButton button,
        Guid owner,
        PreDispatchSafetyCheck preDispatchCheck,
        CancellationToken ct = default) =>
        throw new NotSupportedException("Held pointer updates are not supported by this IInputInjector implementation.");

    /// <summary>
    /// Releases held mouse buttons, optionally filtered by <paramref name="button"/> and/or <paramref name="owner"/>.
    /// </summary>
    Task ReleaseHeldMouseButtonsAsync(
        PointerButton? button = null,
        Guid? owner = null,
        CancellationToken ct = default) =>
        Task.CompletedTask;

    /// <summary>
    /// Sends a platform-translated keyboard shortcut chord held for <paramref name="holdMs"/> (25..2500ms),
    /// slicing hold duration into bounded chunks checked against <paramref name="preDispatchCheck"/> and live gate.
    /// </summary>
    Task SendKeyChordAsync(
        IReadOnlyList<string> platformKeys,
        int holdMs,
        PreDispatchSafetyCheck? preDispatchCheck = null,
        CancellationToken ct = default) =>
        throw new NotSupportedException("Key hold duration (holdMs) is not supported by this IInputInjector implementation.");
}
