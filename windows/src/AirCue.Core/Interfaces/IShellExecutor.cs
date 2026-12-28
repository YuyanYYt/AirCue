using AirCue.Core.Domain;

namespace AirCue.Core.Interfaces;

/// <summary>
/// Parameters for executing a bounded, job-sandboxed shell command through <see cref="IShellExecutor"/>.
/// </summary>
public sealed record ShellExecutionRequest(
    string Command,
    ShellKind ShellKind = ShellKind.Pwsh,
    int TimeoutSeconds = 30,
    string? WorkingDirectory = null,
    int LaunchEpoch = 0,
    IReadOnlyList<string>? AdditionalScrubbedEnvPrefixes = null);

/// <summary>
/// OS abstraction #5: <c>CreateProcessW</c> + Job Object (<c>JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE</c>,
/// forbidding <c>BREAKAWAY_OK</c>/<c>SILENT_BREAKAWAY_OK</c>, active-process cap, and
/// <c>JOB_OBJECT_UILIMIT_*</c> shatter-attack restrictions); <c>pwsh</c>/<c>powershell</c>/<c>cmd</c>;
/// 30s/120s timeouts; 16KB head + 16KB tail ring buffer (32KB capture); 6144B UTF-8 redacted output;
/// <c>launchEpoch</c> race guard; and explicit environment-variable scrub denylist.
/// </summary>
public interface IShellExecutor
{
    /// <summary>Default short command timeout in seconds (30s).</summary>
    public const int DefaultTimeoutSeconds = 30;

    /// <summary>Maximum extended command timeout in seconds (120s).</summary>
    public const int MaxTimeoutSeconds = 120;

    /// <summary>Head/tail capture ring size per side in bytes (16 KiB each, 32 KiB total).</summary>
    public const int RingHalfBytes = 16 * 1024;

    /// <summary>Maximum UTF-8 byte length of redacted output returned to planners (6144 bytes).</summary>
    public const int MaxOutputBytes = 6144;

    /// <summary>Current monotonic launch epoch used to prevent stale-process races.</summary>
    int CurrentLaunchEpoch { get; }

    /// <summary>Atomically increments <see cref="CurrentLaunchEpoch"/> and cancels superseded launches.</summary>
    int AdvanceLaunchEpoch();

    /// <summary>Runs a command inside a hardened Job Object and returns bounded redacted output.</summary>
    Task<ShellExecutionResult> ExecuteAsync(ShellExecutionRequest request, CancellationToken ct = default);

    /// <summary>Terminates any currently active child job immediately.</summary>
    void CancelActive();
}
