using System.Text.Json;
using System.Text.Json.Serialization;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Core.Interop;
using AirCue.Core.Protocols;

namespace AirCue.Core.Storage;

/// <summary>
/// On-disk JSON envelope storing validated <see cref="Preferences"/> alongside the
/// cross-platform 30-day <c>CoordinateSpaceProbe</c> cache.
/// Zero credentials or API keys are ever persisted here.
/// </summary>
public sealed record PreferencesEnvelope
{
    /// <summary>Schema version marker.</summary>
    [JsonPropertyName("schemaVersion")]
    public int SchemaVersion { get; init; } = 1;

    /// <summary>Set only by the final action in the first-run wizard.</summary>
    [JsonPropertyName("onboardingCompleted")]
    public bool OnboardingCompleted { get; init; }

    /// <summary>Explicit manual selection, or null for automatic calibration.</summary>
    [JsonPropertyName("coordinateOverride")]
    public CoordinateSpace? CoordinateOverride { get; init; }

    /// <summary>Application preferences snapshot.</summary>
    [JsonPropertyName("preferences")]
    public required Preferences Preferences { get; init; }

    /// <summary>
    /// Cached probe results keyed by <c>"&lt;normalizedAPIBase&gt;|&lt;protocol&gt;|&lt;lowercasedModel&gt;"</c>.
    /// </summary>
    [JsonPropertyName("coordinateSpaceCache")]
    public Dictionary<string, CoordinateSpaceCacheEntry> CoordinateSpaceCache { get; init; } =
        new(StringComparer.Ordinal);
}

/// <summary>
/// Safe atomic JSON preference store with an integrated 30-day <c>CoordinateSpaceProbe</c> cache.
/// Honors <see cref="ISecretVaultAndPaths"/> reparse/DACL checks when supplied and rejects
/// symlinks/reparse points in standalone directory mode.
/// </summary>
public sealed class PreferenceStore : IDisposable
{
    /// <summary>Default TTL for cached <c>CoordinateSpaceProbe</c> entries (30 days).</summary>
    public static readonly TimeSpan CoordinateProbeTtl = TimeSpan.FromDays(30);

    /// <summary>Maximum permitted preference file size (2 MiB).</summary>
    public const int MaxFileBytes = 2 * 1024 * 1024;

    private readonly ISecretVaultAndPaths? _vault;
    private readonly string _dataDirectory;
    private readonly string _preferencesPath;
    private readonly INanoClock _clock;
    private readonly ILogSink _log;
    private readonly object _gate = new();
    private readonly SemaphoreSlim _writer = new(1, 1);

    /// <inheritdoc />
    public void Dispose() => _writer.Dispose();

    /// <summary>Absolute path to the backing <c>preferences.json</c> file.</summary>
    public string PreferencesPath => _preferencesPath;

    /// <summary>Absolute path to the owning data directory.</summary>
    public string DataDirectory => _dataDirectory;

    /// <summary>Initializes a preference store backed by <paramref name="vault"/>.</summary>
    public PreferenceStore(ISecretVaultAndPaths vault, INanoClock? clock = null, ILogSink? log = null)
    {
        ArgumentNullException.ThrowIfNull(vault);
        _vault = vault;
        _dataDirectory = vault.DataDirectory;
        _preferencesPath = vault.PreferencesPath;
        _clock = clock ?? SystemNanoClock.Shared;
        _log = log ?? NullLogSink.Instance;
    }

    /// <summary>Initializes a preference store targeting an explicit directory (primarily for tests).</summary>
    public PreferenceStore(string dataDirectory, INanoClock? clock = null, ILogSink? log = null)
    {
        if (string.IsNullOrWhiteSpace(dataDirectory))
        {
            throw new ArgumentException("Data directory must not be empty.", nameof(dataDirectory));
        }

        _vault = null;
        _dataDirectory = Path.GetFullPath(dataDirectory);
        _preferencesPath = Path.Combine(_dataDirectory, "preferences.json");
        _clock = clock ?? SystemNanoClock.Shared;
        _log = log ?? NullLogSink.Instance;
    }

    /// <summary>
    /// Builds the canonical cross-platform cache key
    /// <c>"&lt;normalizedAPIBase&gt;|&lt;protocol&gt;|&lt;lowercasedModel&gt;"</c>.
    /// </summary>
    public static string BuildCoordinateProbeKey(string apiBase, ApiProtocol protocol, string model) =>
        CoordinateSpaceCacheEntry.BuildCacheKey(apiBase, protocol, model);

    /// <summary>Normalizes an API base URL for cache scoping without embedding query strings or secrets.</summary>
    public static string NormalizeApiBase(string? rawBase)
    {
        string trimmed = TextRedaction.Trimmed(rawBase);
        if (trimmed.Length == 0)
        {
            return string.Empty;
        }

        if (Uri.TryCreate(trimmed, UriKind.Absolute, out Uri? uri))
        {
            string scheme = uri.Scheme.ToLowerInvariant();
            string host = uri.IdnHost.ToLowerInvariant();
            string portPart = uri.IsDefaultPort ? string.Empty : $":{uri.Port}";
            string path = uri.AbsolutePath.TrimEnd('/');
            if (path.EndsWith("/v1", StringComparison.OrdinalIgnoreCase))
            {
                path = path[..^3];
            }
            return $"{scheme}://{host}{portPart}{path.ToLowerInvariant()}";
        }

        // Strip query/fragment heuristically even for non-standard strings.
        int cut = trimmed.IndexOfAny(['?', '#']);
        string withoutQuery = cut >= 0 ? trimmed[..cut] : trimmed;
        string cleaned = withoutQuery.TrimEnd('/').ToLowerInvariant();
        if (cleaned.EndsWith("/v1", StringComparison.Ordinal))
        {
            cleaned = cleaned[..^3];
        }
        return cleaned;
    }

    /// <summary>Loads the full preferences envelope, returning safe defaults when absent.</summary>
    public PreferencesEnvelope LoadEnvelope()
    {
        lock (_gate)
        {
            return LoadEnvelopeCore();
        }
    }

    /// <summary>Loads validated <see cref="Preferences"/> from disk.</summary>
    public Preferences Load() => LoadEnvelope().Preferences;

    /// <summary>Saves validated <see cref="Preferences"/> atomically while preserving valid cached probes.</summary>
    public Task SaveAsync(Preferences preferences, CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(preferences);
        return UpdateAsync(current => current with { Preferences = preferences.Validated() }, ct);
    }

    /// <summary>Commit the settings page without changing the first-run state or cached probes.</summary>
    public Task SaveSettingsAsync(Preferences preferences, CoordinateSpace? coordinateOverride, CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(preferences);
        return UpdateAsync(current => current with
        {
            Preferences = preferences.Validated(),
            CoordinateOverride = coordinateOverride,
        }, ct);
    }

    /// <summary>Record explicit completion without committing transient session settings or an open draft.</summary>
    public Task CompleteOnboardingAsync(CancellationToken ct = default) =>
        UpdateAsync(current => current with { OnboardingCompleted = true }, ct);

    // An atomic rename alone does not serialize two read-modify-write operations.
    private async Task UpdateAsync(Func<PreferencesEnvelope, PreferencesEnvelope> update, CancellationToken ct)
    {
        await _writer.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            // Never replace an unreadable profile with defaults on a write.
            var next = update(LoadEnvelope());
            await WriteEnvelopeAtomicAsync(next, ct).ConfigureAwait(false);
        }
        finally
        {
            _writer.Release();
        }
    }

    /// <summary>
    /// Looks up a fresh (non-expired, 30-day TTL) cached coordinate space entry.
    /// Returns <c>null</c> if missing, expired, or invalid.
    /// </summary>
    public CoordinateSpaceCacheEntry? TryGetCachedCoordinateSpace(
        string apiBase,
        ApiProtocol protocol,
        string model)
    {
        string key = BuildCoordinateProbeKey(apiBase, protocol, model);
        if (key.EndsWith('|'))
        {
            return null;
        }

        lock (_gate)
        {
            PreferencesEnvelope env = LoadEnvelopeSafeForMerge();
            if (!env.CoordinateSpaceCache.TryGetValue(key, out CoordinateSpaceCacheEntry? entry))
            {
                return null;
            }
            if (entry.IsExpired(_clock.UtcNow, CoordinateProbeTtl))
            {
                return null;
            }
            return entry;
        }
    }

    /// <summary>Persists a <c>CoordinateSpaceProbe</c> calibration entry atomically with 30-day TTL.</summary>
    public async Task RecordCoordinateSpaceProbeAsync(
        string apiBase,
        ApiProtocol protocol,
        string model,
        CoordinateSpace detectedSpace,
        double? norm1000ErrorPx = null,
        double? imagePixelsErrorPx = null,
        CancellationToken ct = default)
    {
        string key = BuildCoordinateProbeKey(apiBase, protocol, model);
        if (key.StartsWith('|') || key.EndsWith('|'))
        {
            throw new ArgumentException("API base and model must be non-empty when caching a coordinate probe.");
        }

        ct.ThrowIfCancellationRequested();
        DateTimeOffset now = _clock.UtcNow;
        double normErr = IsFiniteNonNegative(norm1000ErrorPx) ? norm1000ErrorPx!.Value : 9999.0;
        double pxErr = IsFiniteNonNegative(imagePixelsErrorPx) ? imagePixelsErrorPx!.Value : 9999.0;
        var entry = new CoordinateSpaceCacheEntry
        {
            CoordinateSpace = detectedSpace,
            MeasuredAt = now,
            Stage1NormErrorPx = normErr,
            Stage1PixelErrorPx = pxErr,
            MeanNormErrorPx = normErr,
            MeanPixelErrorPx = pxErr,
            StagesRun = 1,
            ProbeVersion = 1,
            DecisionReason = "preference_store_record",
        };

        await UpdateAsync(existing =>
        {
            existing.CoordinateSpaceCache[key] = entry;
            return existing;
        }, ct).ConfigureAwait(false);
    }

    /// <summary>Removes one cached entry or clears the entire <c>CoordinateSpaceProbe</c> cache.</summary>
    public async Task InvalidateCoordinateSpaceCacheAsync(
        string? apiBase = null,
        ApiProtocol? protocol = null,
        string? model = null,
        CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        await UpdateAsync(existing =>
        {
            var cache = existing.CoordinateSpaceCache;
            if (apiBase is not null && protocol.HasValue && model is not null)
            {
                cache.Remove(BuildCoordinateProbeKey(apiBase, protocol.Value, model));
            }
            else
            {
                cache.Clear();
            }
            return existing;
        }, ct).ConfigureAwait(false);
    }

    private PreferencesEnvelope LoadEnvelopeSafeForMerge()
    {
        try
        {
            return LoadEnvelopeCore();
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException or DiveError)
        {
            _log.Write(LogLevel.Warning, nameof(PreferenceStore), "Cannot read the preferences cache.");
            return new PreferencesEnvelope { Preferences = new Preferences().Validated() };
        }
    }

    private PreferencesEnvelope LoadEnvelopeCore()
    {
        EnsureDirectorySafe();
        if (!File.Exists(_preferencesPath))
        {
            return new PreferencesEnvelope { Preferences = new Preferences().Validated() };
        }

        EnsureFileNotReparsePoint(_preferencesPath);
        var info = new FileInfo(_preferencesPath);
        if (info.Length > MaxFileBytes)
        {
            throw new DiveError("偏好配置文件过大，已拒绝读取。");
        }

        byte[] bytes = File.ReadAllBytes(_preferencesPath);
        using var doc = JsonDocument.Parse(bytes, new JsonDocumentOptions
        {
            AllowTrailingCommas = false,
            CommentHandling = JsonCommentHandling.Disallow,
            MaxDepth = 32,
        });

        JsonElement root = doc.RootElement;
        if (root.ValueKind != JsonValueKind.Object)
        {
            throw new JsonException("Preferences root must be a JSON object.");
        }

        // Support both wrapped PreferencesEnvelope and legacy raw Preferences JSON seamlessly.
        if (root.TryGetProperty("preferences", out _) || root.TryGetProperty("schemaVersion", out _))
        {
            PreferencesEnvelope? env = JsonSerializer.Deserialize<PreferencesEnvelope>(bytes, CoreJsonOptions.Preferences);
            if (env?.Preferences is null || env.SchemaVersion != 1)
            {
                throw new JsonException("Missing preferences or unsupported preferences version.");
            }
            return env with
            {
                Preferences = ValidateLoaded(env.Preferences),
                CoordinateSpaceCache = PruneExpired(env.CoordinateSpaceCache, _clock.UtcNow),
            };
        }

        Preferences? rawPrefs = JsonSerializer.Deserialize<Preferences>(bytes, CoreJsonOptions.Preferences);
        return new PreferencesEnvelope
        {
            SchemaVersion = 1,
            Preferences = ValidateLoaded(rawPrefs ?? new Preferences()),
        };
    }

    private static Preferences ValidateLoaded(Preferences preferences)
    {
        var validated = preferences.Validated();
        if (validated.Providers.Any(provider => provider is null || provider.Capabilities is null))
        {
            throw new JsonException("Invalid provider in preferences.");
        }
        return validated;
    }

    private async Task WriteEnvelopeAtomicAsync(PreferencesEnvelope envelope, CancellationToken ct)
    {
        EnsureDirectorySafe();
        byte[] payload = JsonSerializer.SerializeToUtf8Bytes(envelope, CoreJsonOptions.Preferences);
        if (payload.Length > MaxFileBytes)
        {
            throw new DiveError("偏好配置序列化后超出 2 MiB 上限。");
        }

        if (_vault is not null)
        {
            _vault.EnsureSafeStoragePath(_preferencesPath, isDirectory: false);
            await _vault.WriteAllBytesAtomicSafeAsync(_preferencesPath, payload, ct).ConfigureAwait(false);
            return;
        }

        // Standalone atomic write with symlink/reparse guard and fsync.
        if (File.Exists(_preferencesPath))
        {
            EnsureFileNotReparsePoint(_preferencesPath);
        }

        string tempName = $".preferences.{Guid.NewGuid():N}.tmp";
        string tempPath = Path.Combine(_dataDirectory, tempName);
        try
        {
            await using (var fs = new FileStream(
                tempPath,
                FileMode.CreateNew,
                FileAccess.Write,
                FileShare.None,
                bufferSize: 4096,
                options: FileOptions.WriteThrough | FileOptions.Asynchronous))
            {
                await fs.WriteAsync(payload, ct).ConfigureAwait(false);
                await fs.FlushAsync(ct).ConfigureAwait(false);
            }

            if (File.Exists(_preferencesPath))
            {
                EnsureFileNotReparsePoint(_preferencesPath);
            }

            File.Move(tempPath, _preferencesPath, overwrite: true);
        }
        catch
        {
            TryDeleteQuietly(tempPath);
            throw;
        }
    }

    private void EnsureDirectorySafe()
    {
        if (_vault is not null)
        {
            _vault.EnsureSafeStoragePath(_dataDirectory, isDirectory: true);
            return;
        }

        Directory.CreateDirectory(_dataDirectory);
        FileAttributes attrs = File.GetAttributes(_dataDirectory);
        if ((attrs & FileAttributes.ReparsePoint) != 0)
        {
            throw new DiveError("偏好目录不得为符号链接或重解析点。");
        }
    }

    private void EnsureFileNotReparsePoint(string path)
    {
        if (_vault is not null)
        {
            _vault.EnsureSafeStoragePath(path, isDirectory: false);
            return;
        }

        FileAttributes attrs = File.GetAttributes(path);
        if ((attrs & FileAttributes.ReparsePoint) != 0)
        {
            throw new DiveError("偏好文件不得为符号链接或重解析点。");
        }
    }

    private static Dictionary<string, CoordinateSpaceCacheEntry> PruneExpired(
        Dictionary<string, CoordinateSpaceCacheEntry>? cache,
        DateTimeOffset now)
    {
        var result = new Dictionary<string, CoordinateSpaceCacheEntry>(StringComparer.Ordinal);
        if (cache is null)
        {
            return result;
        }

        foreach (var (key, entry) in cache)
        {
            if (!string.IsNullOrWhiteSpace(key) && entry is not null && !entry.IsExpired(now, CoordinateProbeTtl))
            {
                result[key] = entry;
            }
        }
        return result;
    }

    private static bool IsFiniteNonNegative(double? value) =>
        value.HasValue && double.IsFinite(value.Value) && value.Value >= 0.0;

    private static void TryDeleteQuietly(string path)
    {
        try
        {
            if (File.Exists(path))
            {
                File.Delete(path);
            }
        }
        catch (IOException)
        {
        }
        catch (UnauthorizedAccessException)
        {
        }
    }
}
