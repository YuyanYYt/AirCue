using AirCue.Core.Domain;

namespace AirCue.Core.Interfaces;

/// <summary>
/// Saved non-text-preserving clipboard lease returned before privacy-tagged clipboard fallback.
/// </summary>
public sealed record ClipboardLease(
    uint InitialSequenceNumber,
    bool HadOriginalData);

/// <summary>
/// OS abstraction #6: DPAPI (<c>CurrentUser</c>) vault with per-install <c>optionalEntropy</c>,
/// <c>CRYPTPROTECT_UI_FORBIDDEN</c>, <c>ZeroMemory</c>, and zero plaintext fallback; owner-only
/// protected DACLs; handle-based reparse-point and single-hardlink (<c>nNumberOfLinks == 1</c>) checks
/// across ancestor directories, JSON files, SQLite WAL/SHM, logs, and temp atomic-replace files;
/// endpoint key normalization (<c>/v1 &lt;-&gt; ""</c> and <c>"speech|&lt;normEndpoint&gt;"</c>);
/// <c>%LOCALAPPDATA%\AirCue\</c> (and <c>AirCue Dev</c> isolation); fail-closed secure-desktop detection
/// (<c>WTSRegisterSessionNotification</c> + synchronous <c>OpenInputDesktop</c> + canonical process denylist);
/// clipboard privacy formats with sequence-number guards; single-instance mutex + current-user-SID
/// named pipe (<c>PIPE_REJECT_REMOTE_CLIENTS</c>); and advisory <c>GetLastInputInfo</c> idle time.
/// </summary>
public interface ISecretVaultAndPaths
{
    /// <summary>Isolated application data root (<c>%LOCALAPPDATA%\AirCue\</c> or <c>AirCue Dev</c>).</summary>
    string DataDirectory { get; }

    /// <summary>Absolute path to <c>credentials.json</c>.</summary>
    string CredentialsPath { get; }

    /// <summary>Absolute path to <c>preferences.json</c>.</summary>
    string PreferencesPath { get; }

    /// <summary>Absolute path to <c>history.sqlite3</c>.</summary>
    string HistoryDatabasePath { get; }

    /// <summary>Absolute path to <c>Logs\</c>.</summary>
    string LogsDirectory { get; }

    /// <summary>Normalizes a credential scope key (handling <c>/v1 &lt;-&gt; ""</c> and <c>"speech|&lt;normEndpoint&gt;"</c>).</summary>
    string NormalizeCredentialKey(string rawScopeKey, bool isSpeech = false);

    /// <summary>Reads and decrypts a secret from DPAPI storage into caller memory. Returns <c>null</c> if absent.</summary>
    Task<string?> GetSecretAsync(string scopeKey, CancellationToken ct = default);

    /// <summary>Encrypts and persists a secret using DPAPI with no plaintext fallback. Wipes intermediate buffers.</summary>
    Task SetSecretAsync(string scopeKey, ReadOnlyMemory<char> secret, CancellationToken ct = default);

    /// <summary>Deletes a stored credential entry.</summary>
    Task DeleteSecretAsync(string scopeKey, CancellationToken ct = default);

    /// <summary>
    /// Validates owner-only DACL, absence of reparse points across ancestor directories,
    /// and <c>nNumberOfLinks == 1</c> for files before reading or writing.
    /// </summary>
    void EnsureSafeStoragePath(string path, bool isDirectory);

    /// <summary>Performs an atomic, reparse-safe write using a verified temp file and owner-only DACL.</summary>
    Task WriteAllBytesAtomicSafeAsync(string path, ReadOnlyMemory<byte> bytes, CancellationToken ct = default);

    /// <summary>
    /// Synchronously evaluates lock-screen/UAC/secure-desktop state. Must fail closed
    /// (<see cref="SecureDesktopStatus.IsSecure"/> = <c>true</c>) on NULL, error, or non-<c>"Default"</c> desktop.
    /// </summary>
    SecureDesktopStatus QuerySecureDesktopStatus();

    /// <summary>Raised when session lock/unlock/secure-desktop state changes.</summary>
    event Action<SecureDesktopStatus>? SecureDesktopChanged;

    /// <summary>Reads current clipboard sequence number (<c>GetClipboardSequenceNumber</c>).</summary>
    uint GetClipboardSequenceNumber();

    /// <summary>
    /// Snapshots existing clipboard state (preserving non-text formats) and writes privacy-excluded text
    /// (<c>ExcludeClipboardContentFromMonitorProcessing</c>, <c>CanIncludeInHistory</c>,
    /// <c>CanUploadToCloudClipboard</c>, <c>Clipboard Viewer Ignore</c>).
    /// </summary>
    Task<ClipboardLease> SetPrivateClipboardTextAsync(string text, CancellationToken ct = default);

    /// <summary>Restores the previously snapshotted clipboard only if the sequence number has not changed unexpectedly.</summary>
    Task RestoreClipboardAsync(ClipboardLease lease, CancellationToken ct = default);

    /// <summary>Attempts to acquire the per-user single-instance mutex and start the current-user-SID named pipe.</summary>
    bool TryAcquireSingleInstance(out IDisposable? instanceLease);

    /// <summary>Advisory elapsed idle time since last system input (<c>GetLastInputInfo</c>).</summary>
    TimeSpan GetAdvisoryLastInputIdleTime();
}
