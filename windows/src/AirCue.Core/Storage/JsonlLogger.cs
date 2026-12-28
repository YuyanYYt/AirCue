using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Core.Protocols;

namespace AirCue.Core.Storage;

/// <summary>
/// Monotonic timing anchor mirroring macOS <c>Timeline.Anchor</c>.
/// </summary>
public readonly record struct TimelineAnchor(
    DateTimeOffset WallTime,
    long UptimeNs,
    ScreenPoint? CursorPoint = null)
{
    /// <summary>Captures a fresh timing anchor from <paramref name="clock"/>.</summary>
    public static TimelineAnchor Capture(INanoClock? clock = null, ScreenPoint? cursorPoint = null)
    {
        INanoClock effective = clock ?? SystemNanoClock.Shared;
        return new TimelineAnchor(effective.UtcNow, effective.NowUptimeNs, cursorPoint);
    }

    /// <summary>Elapsed milliseconds relative to <paramref name="clock"/>.</summary>
    public int ElapsedMs(INanoClock? clock = null)
    {
        INanoClock effective = clock ?? SystemNanoClock.Shared;
        long deltaNs = Math.Max(0L, effective.NowUptimeNs - UptimeNs);
        return (int)Math.Min(int.MaxValue, deltaNs / 1_000_000L);
    }
}

/// <summary>
/// Rotating, redacted, append-only local JSONL timeline logger with strict per-segment size,
/// total directory byte budget, and segment file count caps.
/// Mirrors macOS <c>Sources/Timeline.swift</c> while adding an explicit file-count cap and
/// implementing <see cref="ILogSink"/>.
/// </summary>
public sealed class JsonlLogger : ILogSink, IDisposable
{
    /// <summary>Default total log budget across all retained segments (200 MiB).</summary>
    public const long DefaultMaxTotalBytes = 200L * 1024 * 1024;

    /// <summary>Default maximum size per individual JSONL segment (16 MiB).</summary>
    public const long DefaultMaxSegmentBytes = 16L * 1024 * 1024;

    /// <summary>Default maximum number of retained JSONL segment files.</summary>
    public const int DefaultMaxFileCount = 64;

    private const string FilePrefix = "AirCue-";
    private const string FileSuffix = ".jsonl";

    private static readonly JsonSerializerOptions LineJsonOptions = CreateLineOptions();

    private readonly string _logsDirectory;
    private readonly ISecretVaultAndPaths? _vault;
    private readonly INanoClock _clock;
    private readonly long _maxTotalBytes;
    private readonly long _maxSegmentBytes;
    private readonly int _maxFileCount;
    private readonly LogLevel _minimumLevel;
    private readonly object _gate = new();

    private FileStream? _stream;
    private string _activeFileName = string.Empty;
    private long _activeStamp;
    private long _activeSizeBytes;
    private long _availableBytes;
    private long _ordinal;
    private bool _disposed;

    /// <summary>Active logs directory path.</summary>
    public string LogsDirectory => _logsDirectory;

    /// <summary>Active segment file path, or <c>null</c> if disposed.</summary>
    public string? ActiveFilePath
    {
        get
        {
            lock (_gate)
            {
                return string.IsNullOrEmpty(_activeFileName)
                    ? null
                    : Path.Combine(_logsDirectory, _activeFileName);
            }
        }
    }

    /// <summary>Initializes a rotating logger using <paramref name="vault"/>'s <see cref="ISecretVaultAndPaths.LogsDirectory"/>.</summary>
    public JsonlLogger(
        ISecretVaultAndPaths vault,
        long maxTotalBytes = DefaultMaxTotalBytes,
        long maxSegmentBytes = DefaultMaxSegmentBytes,
        int maxFileCount = DefaultMaxFileCount,
        LogLevel minimumLevel = LogLevel.Information,
        INanoClock? clock = null)
        : this(
            (vault ?? throw new ArgumentNullException(nameof(vault))).LogsDirectory,
            maxTotalBytes,
            maxSegmentBytes,
            maxFileCount,
            minimumLevel,
            vault,
            clock)
    {
    }

    /// <summary>Initializes a rotating logger targeting <paramref name="logsDirectory"/>.</summary>
    public JsonlLogger(
        string logsDirectory,
        long maxTotalBytes = DefaultMaxTotalBytes,
        long maxSegmentBytes = DefaultMaxSegmentBytes,
        int maxFileCount = DefaultMaxFileCount,
        LogLevel minimumLevel = LogLevel.Information,
        ISecretVaultAndPaths? vault = null,
        INanoClock? clock = null)
    {
        if (string.IsNullOrWhiteSpace(logsDirectory))
        {
            throw new ArgumentException("Logs directory must not be empty.", nameof(logsDirectory));
        }

        _logsDirectory = Path.GetFullPath(logsDirectory);
        _vault = vault;
        _clock = clock ?? SystemNanoClock.Shared;
        _maxTotalBytes = Math.Max(4096L, maxTotalBytes);
        _maxSegmentBytes = Math.Clamp(maxSegmentBytes, 1024L, _maxTotalBytes);
        _maxFileCount = Math.Max(1, maxFileCount);
        _minimumLevel = minimumLevel;

        EnsureDirectorySafe();
        RotateCore();
        PruneCore(reservingBytes: 0);
    }

    /// <inheritdoc />
    public bool IsEnabled(LogLevel level) => !_disposed && level >= _minimumLevel;

    /// <inheritdoc />
    public void Write(LogLevel level, string category, string message, Exception? exception = null)
    {
        if (!IsEnabled(level))
        {
            return;
        }

        var details = new Dictionary<string, string>(StringComparer.Ordinal)
        {
            ["level"] = level.ToString(),
            ["category"] = SecretRedactor.Redact(category),
        };
        if (exception is not null)
        {
            details["exception"] = TextRedaction.Compact(SecretRedactor.Redact($"{exception.GetType().Name}: {exception.Message}"), 240);
        }

        TimelineAnchor now = TimelineAnchor.Capture(_clock);
        Record(
            stage: $"log.{level.ToString().ToLowerInvariant()}",
            since: now,
            runId: string.Empty,
            step: 0,
            appId: string.Empty,
            outcome: message,
            details: details);
    }

    /// <summary>
    /// Appends a structured redacted timeline record mirroring <c>Timeline.record(...)</c>.
    /// Screenshots, raw audio, AX trees, and secrets are never written.
    /// </summary>
    public void Record(
        string stage,
        TimelineAnchor since,
        string runId,
        int step,
        string appId,
        string outcome,
        ScreenPoint? target = null,
        Observation? frame = null,
        double? changeRatio = null,
        string mode = "live",
        DateTimeOffset? wallStart = null,
        string? voiceRun = null,
        ScreenPoint? cursorFrom = null,
        ScreenPoint? cursorTo = null,
        string? route = null,
        IReadOnlyDictionary<string, string>? details = null,
        IReadOnlyDictionary<string, double>? clickMs = null)
    {
        TimelineAnchor end = TimelineAnchor.Capture(_clock);
        DateTimeOffset started = wallStart ?? since.WallTime;
        double durationMs = wallStart.HasValue
            ? Math.Max(0.0, (end.WallTime - wallStart.Value).TotalMilliseconds)
            : Math.Max(0.0, (end.UptimeNs - since.UptimeNs) / 1_000_000.0);

        Dictionary<string, string>? redactedDetails = null;
        if (details is { Count: > 0 })
        {
            redactedDetails = new Dictionary<string, string>(details.Count, StringComparer.Ordinal);
            foreach (var (k, v) in details)
            {
                redactedDetails[SecretRedactor.Redact(k)] = SecretRedactor.Redact(v);
            }
        }

        Dictionary<string, double>? roundedClickMs = null;
        if (clickMs is { Count: > 0 })
        {
            roundedClickMs = new Dictionary<string, double>(clickMs.Count, StringComparer.Ordinal);
            foreach (var (k, v) in clickMs)
            {
                roundedClickMs[k] = double.IsFinite(v) ? Math.Round(v, 3, MidpointRounding.AwayFromZero) : 0.0;
            }
        }

        int[]? target1000 = null;
        if (frame is not null && target is ScreenPoint pt)
        {
            UnitPoint unit = UnitPoint.FromGlobal(pt, frame.Bounds);
            target1000 = [unit.X, unit.Y];
        }

        lock (_gate)
        {
            if (_disposed)
            {
                return;
            }

            _ordinal++;
            var entry = new JsonlTimelineEntry
            {
                Seq = _ordinal,
                Run = SecretRedactor.Redact(runId),
                Step = step,
                Stage = SecretRedactor.Redact(stage),
                Mode = SecretRedactor.Redact(mode),
                Started = started.ToUniversalTime().ToString("O", CultureInfo.InvariantCulture),
                Ended = end.WallTime.ToUniversalTime().ToString("O", CultureInfo.InvariantCulture),
                DurationMs = Math.Round(durationMs, 3, MidpointRounding.AwayFromZero),
                App = SecretRedactor.Redact(appId),
                Outcome = SecretRedactor.Redact(outcome),
                MouseBefore = wallStart.HasValue ? null : FormatPoint(since.CursorPoint),
                MouseAfter = FormatPoint(end.CursorPoint),
                Target = FormatPoint(target),
                VoiceRun = voiceRun is null ? null : SecretRedactor.Redact(voiceRun),
                CursorFrom = FormatPoint(cursorFrom),
                CursorTo = FormatPoint(cursorTo),
                InputRoute = route is null ? null : SecretRedactor.Redact(route),
                LiveMeta = redactedDetails,
                ClickMs = roundedClickMs,
                WindowId = frame?.WindowId,
                WindowBounds = frame is null ? null : new RectDto(frame.Bounds.X, frame.Bounds.Y, frame.Bounds.Width, frame.Bounds.Height),
                AxCount = frame?.Accessibility.Items.Count,
                FramePx = frame is null ? null : frame.LimitedSharing ? [0, 0] : [frame.Picture.Width, frame.Picture.Height],
                CaptureRoute = (frame is not null && string.Equals(stage, "capture", StringComparison.Ordinal))
                    ? SecretRedactor.Redact(frame.CaptureRoute)
                    : null,
                FrameHasContrast = (frame is not null && string.Equals(stage, "capture", StringComparison.Ordinal))
                    ? frame.HasStructure
                    : null,
                Target1000 = target1000,
                ChangedRatio = changeRatio.HasValue && double.IsFinite(changeRatio.Value) ? changeRatio.Value : null,
            };

            byte[] jsonBytes = JsonSerializer.SerializeToUtf8Bytes(entry, LineJsonOptions);
            byte[] line = new byte[jsonBytes.Length + 1];
            jsonBytes.CopyTo(line, 0);
            line[^1] = (byte)'\n';
            AppendLineCore(line);
        }
    }

    /// <summary>Flushes buffered bytes to disk.</summary>
    public void Flush()
    {
        lock (_gate)
        {
            if (_disposed || _stream is null)
            {
                return;
            }
            try
            {
                _stream.Flush(flushToDisk: true);
            }
            catch (IOException)
            {
            }
        }
    }

    /// <inheritdoc />
    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed)
            {
                return;
            }
            _disposed = true;
            try
            {
                _stream?.Flush(flushToDisk: true);
            }
            catch (IOException)
            {
            }
            _stream?.Dispose();
            _stream = null;
        }
    }

    private void AppendLineCore(ReadOnlySpan<byte> line)
    {
        long bytes = line.Length;
        if (bytes > _maxTotalBytes)
        {
            return;
        }

        if (_activeSizeBytes > 0 && _activeSizeBytes + bytes > _maxSegmentBytes)
        {
            try
            {
                RotateCore();
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or DiveError)
            {
                return;
            }
            PruneCore(reservingBytes: bytes);
        }
        else if (_availableBytes < bytes)
        {
            PruneCore(reservingBytes: bytes);
        }

        if (_availableBytes < bytes || _stream is null)
        {
            return;
        }

        try
        {
            _stream.Write(line);
            _activeSizeBytes += bytes;
            _availableBytes -= bytes;
        }
        catch (IOException)
        {
            _availableBytes = 0;
        }
    }

    private void RotateCore()
    {
        EnsureDirectorySafe();
        long next = Math.Max(_activeStamp + 1, _clock.UtcNow.ToUnixTimeMilliseconds());
        for (int attempt = 0; attempt < 10_000; attempt++, next++)
        {
            string name = $"{FilePrefix}{next}{FileSuffix}";
            string fullPath = Path.Combine(_logsDirectory, name);
            try
            {
                var fs = new FileStream(
                    fullPath,
                    FileMode.CreateNew,
                    FileAccess.Write,
                    FileShare.Read,
                    bufferSize: 4096,
                    options: FileOptions.None);
                if (_vault is null)
                {
                    StandalonePathSecurity.EnsureSafeExistingFile(fullPath, "日志文件");
                    StandalonePathSecurity.ApplyOwnerOnlyAcl(fullPath, isDirectory: false);
                }
                _stream?.Dispose();
                _stream = fs;
                _activeFileName = name;
                _activeStamp = next;
                _activeSizeBytes = 0;
                return;
            }
            catch (IOException) when (File.Exists(fullPath))
            {
                continue;
            }
        }

        throw new DiveError("无法创建本地诊断日志文件。");
    }

    private void PruneCore(long reservingBytes)
    {
        long remainingBytes = _maxTotalBytes;
        var closedSegments = new List<(long Stamp, string FullPath, long Size)>();

        string[] files;
        try
        {
            files = Directory.GetFiles(_logsDirectory, $"{FilePrefix}*{FileSuffix}");
        }
        catch (IOException)
        {
            _availableBytes = 0;
            return;
        }

        foreach (string fullPath in files)
        {
            string fileName = Path.GetFileName(fullPath);
            if (!TryParseSegmentStamp(fileName, out long stamp))
            {
                continue;
            }

            FileInfo info;
            try
            {
                info = new FileInfo(fullPath);
                if (!info.Exists || (info.Attributes & FileAttributes.ReparsePoint) != 0)
                {
                    continue;
                }
            }
            catch (IOException)
            {
                continue;
            }

            remainingBytes -= info.Length;
            if (!string.Equals(fileName, _activeFileName, StringComparison.Ordinal))
            {
                closedSegments.Add((stamp, fullPath, info.Length));
            }
        }

        closedSegments.Sort(static (a, b) => a.Stamp.CompareTo(b.Stamp));
        int totalFiles = closedSegments.Count + (string.IsNullOrEmpty(_activeFileName) ? 0 : 1);

        int idx = 0;
        while (idx < closedSegments.Count && (remainingBytes < reservingBytes || totalFiles > _maxFileCount))
        {
            var entry = closedSegments[idx++];
            try
            {
                // Skip segments currently held exclusively by another live instance.
                File.Delete(entry.FullPath);
                remainingBytes += entry.Size;
                totalFiles--;
            }
            catch (IOException)
            {
            }
            catch (UnauthorizedAccessException)
            {
            }
        }

        _availableBytes = Math.Max(0L, remainingBytes);
    }

    private static bool TryParseSegmentStamp(string fileName, out long stamp)
    {
        stamp = 0;
        if (!fileName.StartsWith(FilePrefix, StringComparison.Ordinal)
            || !fileName.EndsWith(FileSuffix, StringComparison.Ordinal))
        {
            return false;
        }

        ReadOnlySpan<char> span = fileName.AsSpan(FilePrefix.Length, fileName.Length - FilePrefix.Length - FileSuffix.Length);
        return span.Length > 0
            && long.TryParse(span, NumberStyles.None, CultureInfo.InvariantCulture, out stamp)
            && stamp > 0
            && string.Equals(fileName, $"{FilePrefix}{stamp}{FileSuffix}", StringComparison.Ordinal);
    }

    private void EnsureDirectorySafe()
    {
        if (_vault is not null)
        {
            _vault.EnsureSafeStoragePath(_logsDirectory, isDirectory: true);
            return;
        }

        StandalonePathSecurity.EnsureSafeDirectory(_logsDirectory, createIfMissing: true);
    }

    private static PointDto? FormatPoint(ScreenPoint? pt) =>
        pt is { IsFinite: true } p
            ? new PointDto(Math.Round(p.X, 2, MidpointRounding.AwayFromZero), Math.Round(p.Y, 2, MidpointRounding.AwayFromZero))
            : null;

    private static JsonSerializerOptions CreateLineOptions()
    {
        var opts = new JsonSerializerOptions
        {
            DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
            WriteIndented = false,
            Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
        };
        opts.MakeReadOnly(populateMissingResolver: true);
        return opts;
    }

    private sealed record PointDto(
        [property: JsonPropertyName("x")] double X,
        [property: JsonPropertyName("y")] double Y);

    private sealed record RectDto(
        [property: JsonPropertyName("x")] double X,
        [property: JsonPropertyName("y")] double Y,
        [property: JsonPropertyName("w")] double W,
        [property: JsonPropertyName("h")] double H);

    private sealed class JsonlTimelineEntry
    {
        [JsonPropertyName("seq")] public required long Seq { get; init; }
        [JsonPropertyName("run")] public required string Run { get; init; }
        [JsonPropertyName("step")] public required int Step { get; init; }
        [JsonPropertyName("stage")] public required string Stage { get; init; }
        [JsonPropertyName("mode")] public required string Mode { get; init; }
        [JsonPropertyName("started")] public required string Started { get; init; }
        [JsonPropertyName("ended")] public required string Ended { get; init; }
        [JsonPropertyName("duration_ms")] public required double DurationMs { get; init; }
        [JsonPropertyName("bundle")] public required string App { get; init; }
        [JsonPropertyName("outcome")] public required string Outcome { get; init; }
        [JsonPropertyName("mouse_before_pt")] public PointDto? MouseBefore { get; init; }
        [JsonPropertyName("mouse_after_pt")] public PointDto? MouseAfter { get; init; }
        [JsonPropertyName("target_pt")] public PointDto? Target { get; init; }
        [JsonPropertyName("voice_run")] public string? VoiceRun { get; init; }
        [JsonPropertyName("cursor_from_pt")] public PointDto? CursorFrom { get; init; }
        [JsonPropertyName("cursor_to_pt")] public PointDto? CursorTo { get; init; }
        [JsonPropertyName("input_route")] public string? InputRoute { get; init; }
        [JsonPropertyName("live_meta")] public Dictionary<string, string>? LiveMeta { get; init; }
        [JsonPropertyName("click_ms")] public Dictionary<string, double>? ClickMs { get; init; }
        [JsonPropertyName("window_id")] public long? WindowId { get; init; }
        [JsonPropertyName("window_pt")] public RectDto? WindowBounds { get; init; }
        [JsonPropertyName("ax_count")] public int? AxCount { get; init; }
        [JsonPropertyName("frame_px")] public int[]? FramePx { get; init; }
        [JsonPropertyName("capture_route")] public string? CaptureRoute { get; init; }
        [JsonPropertyName("frame_has_contrast")] public bool? FrameHasContrast { get; init; }
        [JsonPropertyName("target_1000")] public int[]? Target1000 { get; init; }
        [JsonPropertyName("changed_ratio")] public double? ChangedRatio { get; init; }
    }
}
