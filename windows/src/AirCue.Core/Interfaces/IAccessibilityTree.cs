using AirCue.Core.Domain;

namespace AirCue.Core.Interfaces;

/// <summary>
/// OS abstraction #2: MTA COM <c>IUIAutomation</c> + <c>CacheRequest</c> accessibility inspection
/// running on a dedicated MTA worker thread, Chromium/Electron warm-up, normalized <see cref="ControlRole"/>,
/// <c>IsPassword</c> protection, <c>InvokePattern</c>, and best-effort <c>ValuePattern</c>/<c>TextPattern</c>.
/// No live COM/UIA object may ever cross method boundaries.
/// </summary>
public interface IAccessibilityTree
{
    /// <summary>
    /// Captures a bounded accessibility snapshot for <paramref name="window"/>.
    /// Never exposes password bounds, labels, or values.
    /// </summary>
    Task<AccessibilityContext> InspectWindowAsync(
        WindowSnapshot window,
        bool warmUpChromium = false,
        CancellationToken ct = default);

    /// <summary>
    /// Performs a fresh UIA hit-test at <paramref name="pointGlobal"/> inside <paramref name="window"/>.
    /// Returns <see cref="AccessibilityItem.ProtectedInput"/> when hitting a password field.
    /// </summary>
    Task<AccessibilityItem?> HitTestAsync(
        WindowSnapshot window,
        ScreenPoint pointGlobal,
        CancellationToken ct = default);

    /// <summary>Attempts semantic activation via <c>InvokePattern</c> or equivalent without synthesizing pointer clicks.</summary>
    Task<bool> TryInvokeAsync(
        WindowSnapshot window,
        AccessibilityItem item,
        CancellationToken ct = default);

    /// <summary>
    /// Best-effort read of a non-password control's value/text via <c>ValuePattern</c>/<c>TextPattern</c>.
    /// Must return <c>null</c> for protected/password controls (callers fall back to OCR where allowed).
    /// </summary>
    Task<string?> TryReadValueAsync(
        WindowSnapshot window,
        AccessibilityItem item,
        CancellationToken ct = default);

    /// <summary>Triggers Chromium/Electron accessibility tree hydration for a target window/process.</summary>
    Task WarmUpChromiumAsync(
        int processId,
        long windowHandle,
        CancellationToken ct = default);

    /// <summary>
    /// Returns <c>true</c> only when the hit-tested control (or one of its immediate 0..3 ancestors)
    /// is positively identified as a disabled interactive control without reading password/text values.
    /// Fails closed to <c>false</c> on timeout, cancellation, offscreen, cross-window, or secure-desktop states.
    /// </summary>
    Task<bool> IsDisabledControlAsync(
        WindowSnapshot window,
        ScreenPoint pointGlobal,
        CancellationToken ct = default) =>
        Task.FromResult(false);
}
