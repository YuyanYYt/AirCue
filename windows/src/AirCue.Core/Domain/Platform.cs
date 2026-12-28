namespace AirCue.Core.Domain;

/// <summary>
/// Target platform identifier matching the approved C ABI constants
/// (<c>CPT_PLATFORM_MACOS = 1u</c>, <c>CPT_PLATFORM_WINDOWS = 2u</c>).
/// </summary>
public enum PlatformMode : uint
{
    /// <summary>macOS policy mode (<c>CPT_PLATFORM_MACOS</c>).</summary>
    MacOS = 1u,

    /// <summary>Windows policy mode (<c>CPT_PLATFORM_WINDOWS</c>).</summary>
    Windows = 2u,
}

/// <summary>
/// Runtime platform identity helpers.
/// </summary>
public static class PlatformIdentity
{
    /// <summary>Current host's corresponding <see cref="PlatformMode"/>.</summary>
    public static PlatformMode CurrentMode =>
        OperatingSystem.IsWindows() ? PlatformMode.Windows : PlatformMode.MacOS;

    /// <summary>Normalized OS string (<c>"windows"</c> or <c>"macos"</c>).</summary>
    public static string CurrentOsName =>
        OperatingSystem.IsWindows() ? "windows" : "macos";
}

/// <summary>
/// Result of inspecting a process token for elevation and UIPI integrity boundaries.
/// </summary>
public sealed record ElevationInspection(
    bool IsElevated,
    ProcessIntegrityLevel IntegrityLevel,
    bool RequiresUiAccess,
    bool IsSelfOrOwnedWindow,
    string? QueryError = null);

/// <summary>
/// Discovered desktop application metadata mirroring macOS <c>AppTarget</c> in <c>Sources/Desktop.swift</c>.
/// </summary>
public sealed record AppTarget(
    string Id,
    string Name,
    string ExecutablePath,
    string? Aumid = null,
    bool DefaultBrowser = false,
    bool DefaultMail = false,
    bool HandlesWeb = false,
    bool HandlesMail = false,
    IReadOnlyList<string>? LocalNames = null)
{
    /// <summary>True when this app handles HTTP(S) web URLs.</summary>
    public bool WebCapable => DefaultBrowser || HandlesWeb;

    /// <summary>True when this app handles mailto URLs or email workflows.</summary>
    public bool MailCapable => DefaultMail || HandlesMail;
}

/// <summary>Global or scoped keyboard shortcut descriptor.</summary>
public sealed record HotkeyBinding(
    string Id,
    IReadOnlyList<string> Keys,
    string DisplayLabel,
    bool IsGlobal);

/// <summary>Detected conflict between a requested shortcut and an OS or app binding.</summary>
public sealed record HotkeyConflict(
    HotkeyBinding Requested,
    string ConflictingSource,
    string Reason);

/// <summary>Supported Windows shell interpreters for <c>IShellExecutor</c>.</summary>
public enum ShellKind
{
    /// <summary>PowerShell 7+ (<c>pwsh.exe</c>).</summary>
    Pwsh,
    /// <summary>Windows PowerShell 5.1 (<c>powershell.exe</c>).</summary>
    PowerShell,
    /// <summary>Windows Command Prompt (<c>cmd.exe</c>).</summary>
    Cmd,
}

/// <summary>Bounded, redacted shell execution outcome.</summary>
public sealed record ShellExecutionResult(
    int ExitCode,
    string RedactedOutput,
    bool TimedOut,
    bool Truncated,
    long DurationMs,
    ShellKind ShellKind,
    int LaunchEpoch,
    string? ErrorMessage = null);

/// <summary>
/// Fail-closed secure-desktop inspection result (<c>OpenInputDesktop</c> + foreground image denylist).
/// </summary>
public sealed record SecureDesktopStatus(
    bool IsSecure,
    string DesktopName,
    string Reason,
    string? ActiveProcessImage = null)
{
    /// <summary>Fail-closed default indicating a secure/unverifiable desktop state.</summary>
    public static SecureDesktopStatus FailClosed(string reason) => new(true, string.Empty, reason);
}

/// <summary>Microphone permission, mute, and Bluetooth HFP degradation status.</summary>
public sealed record MicPrivacyStatus(
    bool HasAccess,
    bool IsMuted,
    bool IsBluetoothHfp,
    string? DeviceName = null,
    string? WarningMessage = null);

/// <summary>Single recognized OCR text box with confidence score.</summary>
public sealed record OcrTextBox(
    string Text,
    ScreenRect BoundsPx,
    double Confidence);

/// <summary>OCR recognition output returned by <c>IImageCodecAndOcr</c>.</summary>
public sealed record OcrResult(
    string FullText,
    IReadOnlyList<OcrTextBox> Boxes,
    string Engine,
    double DurationMs);
