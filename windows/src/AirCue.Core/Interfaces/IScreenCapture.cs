using AirCue.Core.Domain;

namespace AirCue.Core.Interfaces;

/// <summary>
/// OS abstraction #1: monitor-level screen capture (WGC <c>CreateForMonitor</c> + DXGI Desktop Duplication
/// fallback; never <c>CreateForWindow</c> so child popups, menus, and IME candidates are captured),
/// PerMonitorV2 virtual-screen rects, <c>DWMWA_EXTENDED_FRAME_BOUNDS</c> / <c>DWMWA_CLOAKED</c> filtering,
/// native 1:1 RGBA ROI crop, meeting-app screen-share heuristic, and fail-closed blank/protected frame detection.
/// </summary>
public interface IScreenCapture
{
    /// <summary>True when monitor-level capture backend is supported and initialized on this host.</summary>
    bool SupportsMonitorCapture { get; }

    /// <summary>Returns current PerMonitorV2 virtual desktop geometry across all active displays.</summary>
    Task<VirtualDesktopGeometry> GetVirtualDesktopAsync(CancellationToken ct = default);

    /// <summary>Captures a full monitor frame (including popups and IME windows).</summary>
    Task<PictureFrame> CaptureMonitorAsync(
        string monitorId,
        int? maxDimension = null,
        CancellationToken ct = default);

    /// <summary>Captures a native 1:1 RGBA ROI rectangle in virtual-screen physical pixels.</summary>
    Task<PictureFrame> CaptureRegionAsync(
        ScreenRect regionPx,
        bool nativeOneToOne = true,
        CancellationToken ct = default);

    /// <summary>
    /// Captures a window's visible region derived from <c>DWMWA_EXTENDED_FRAME_BOUNDS</c>
    /// (filtering cloaked windows). Must return <see cref="PictureFrame.IsBlankOrProtected"/> = <c>true</c>
    /// on blank, DRM-protected, or capture-denied frames.
    /// </summary>
    Task<PictureFrame> CaptureWindowAsync(
        WindowSnapshot window,
        int? maxDimension = null,
        CancellationToken ct = default);

    /// <summary>Heuristic detection of active meeting/screen-sharing sessions for privacy warnings.</summary>
    Task<bool> IsScreenSharingActiveAsync(CancellationToken ct = default);

    /// <summary>
    /// Captures an exact-size timeline probe frame resampled to <paramref name="exactSize"/>
    /// (minimum 2px per dimension) paired with the actual cropped virtual-screen bounds.
    /// Must return <c>null</c> on secure, cloaked, empty, blank, protected, or failed frames,
    /// and maintain zero background sessions while idle.
    /// </summary>
    Task<TimelineProbeFrame?> CaptureExactSizeProbeAsync(
        WindowSnapshot window,
        ScreenSize exactSize,
        CancellationToken ct = default) =>
        Task.FromResult<TimelineProbeFrame?>(null);
}
