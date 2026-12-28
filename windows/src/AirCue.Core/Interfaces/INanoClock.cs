using System.Diagnostics;

namespace AirCue.Core.Interfaces;

/// <summary>
/// Injectable monotonic nanosecond clock and wall-clock abstraction for deterministic tests
/// of <c>VoiceOnsetTimeline</c>, <c>AudioInputGuard</c>, <c>ProgressGuard</c>, and ledger TTLs.
/// </summary>
public interface INanoClock
{
    /// <summary>Current monotonic uptime timestamp in nanoseconds.</summary>
    long NowUptimeNs { get; }

    /// <summary>Current UTC wall-clock timestamp.</summary>
    DateTimeOffset UtcNow { get; }

    /// <summary>Delays asynchronously for <paramref name="delay"/> honoring <paramref name="ct"/>.</summary>
    Task DelayAsync(TimeSpan delay, CancellationToken ct = default);
}

/// <summary>
/// Default high-resolution clock backed by <see cref="Stopwatch"/> without 64-bit multiplication overflow.
/// </summary>
public sealed class SystemNanoClock : INanoClock
{
    /// <summary>Shared process-wide monotonic clock instance.</summary>
    public static SystemNanoClock Shared { get; } = new();

    private static readonly double TickToNanoseconds = 1_000_000_000.0 / Stopwatch.Frequency;

    /// <inheritdoc />
    public long NowUptimeNs => (long)(Stopwatch.GetTimestamp() * TickToNanoseconds);

    /// <inheritdoc />
    public DateTimeOffset UtcNow => DateTimeOffset.UtcNow;

    /// <inheritdoc />
    public Task DelayAsync(TimeSpan delay, CancellationToken ct = default) =>
        delay <= TimeSpan.Zero ? Task.CompletedTask : Task.Delay(delay, ct);
}
