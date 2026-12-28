using AirCue.Core.Domain;

namespace AirCue.Core.Interfaces;

/// <summary>
/// OS abstraction #4: desktop application discovery (<c>Shell:AppsFolder</c>, Start Menu <c>.lnk</c>,
/// App Paths, <c>AssocQueryStringW</c>), HWND/PID/title/AUMID snapshots, activation/closing,
/// <c>SHAppBarMessage</c> taskbar bounds, UIPI token elevation inspection (<c>TokenElevation</c> +
/// <c>TokenIntegrityLevel</c>), and self-PID/HWND exclusion so AirCue can never automate its own UI.
/// </summary>
public interface IAppWorkspace
{
    /// <summary>Current AirCue host process ID excluded from automation.</summary>
    int SelfProcessId { get; }

    /// <summary>True when <paramref name="processId"/> or <paramref name="windowHandle"/> belongs to AirCue itself.</summary>
    bool IsSelfWindow(int processId, long windowHandle);

    /// <summary>Discovers installed desktop and packaged applications.</summary>
    Task<IReadOnlyList<AppTarget>> DiscoverAppsAsync(CancellationToken ct = default);

    /// <summary>Returns the current foreground window snapshot, or <c>null</c> if unavailable or cloaked.</summary>
    Task<WindowSnapshot?> GetForegroundWindowAsync(CancellationToken ct = default);

    /// <summary>Enumerates top-level visible, non-cloaked desktop windows.</summary>
    Task<IReadOnlyList<WindowSnapshot>> EnumerateWindowsAsync(
        bool includeSelf = false,
        CancellationToken ct = default);

    /// <summary>Refreshes metadata for a specific window handle.</summary>
    Task<WindowSnapshot?> GetWindowAsync(long windowHandle, CancellationToken ct = default);

    /// <summary>Launches or focuses an installed application target.</summary>
    Task<bool> ActivateAppAsync(AppTarget target, CancellationToken ct = default);

    /// <summary>Brings a specific window to the foreground (refusing self-owned windows).</summary>
    Task<bool> ActivateWindowAsync(WindowSnapshot window, CancellationToken ct = default);

    /// <summary>Closes a tab, window, or application using safe platform semantics.</summary>
    Task<bool> CloseAsync(WindowSnapshot window, CloseTarget target, CancellationToken ct = default);

    /// <summary>Queries taskbar/appbar bounds via <c>SHAppBarMessage</c> for <paramref name="monitorId"/>.</summary>
    Task<ScreenRect?> GetTaskbarBoundsAsync(string monitorId, CancellationToken ct = default);

    /// <summary>
    /// Inspects a target process token (<c>TokenElevation</c> + <c>TokenIntegrityLevel</c>)
    /// to enforce UIPI boundaries and detect self-owned windows.
    /// </summary>
    ElevationInspection InspectElevation(int processId, long windowHandle);
}
