namespace AirCue.Core.Interfaces;

/// <summary>Severity levels for <see cref="ILogSink"/>.</summary>
public enum LogLevel
{
    /// <summary>Verbose diagnostic trace.</summary>
    Trace,
    /// <summary>Developer debugging information.</summary>
    Debug,
    /// <summary>Normal operational event.</summary>
    Information,
    /// <summary>Recoverable anomaly or degraded mode.</summary>
    Warning,
    /// <summary>Operation failure.</summary>
    Error,
    /// <summary>Fatal or security-boundary failure.</summary>
    Critical,
}

/// <summary>
/// Structured logging sink helper. Implementations must redact sensitive payloads
/// (using <c>TextRedaction.Redact</c> / <c>Redactor</c>) before persisting to disk or telemetry.
/// </summary>
public interface ILogSink
{
    /// <summary>Returns <c>true</c> if entries at <paramref name="level"/> should be formatted and emitted.</summary>
    bool IsEnabled(LogLevel level);

    /// <summary>Writes a structured log entry.</summary>
    void Write(LogLevel level, string category, string message, Exception? exception = null);
}

/// <summary>No-op <see cref="ILogSink"/> useful for tests and default parameters.</summary>
public sealed class NullLogSink : ILogSink
{
    /// <summary>Shared singleton instance.</summary>
    public static NullLogSink Instance { get; } = new();

    private NullLogSink()
    {
    }

    /// <inheritdoc />
    public bool IsEnabled(LogLevel level) => false;

    /// <inheritdoc />
    public void Write(LogLevel level, string category, string message, Exception? exception = null)
    {
    }
}
