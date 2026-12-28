using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.IO.Compression;
using System.Text.Json;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;

namespace AirCue.Core.Protocols;

/// <summary>
/// Pure managed RGBA8 <c>1288×728</c> synthetic desktop calibration frame aligned simultaneously
/// to both 28px (<c>46×26</c>) and 14px (<c>92×52</c>) ViT patch grids.
/// </summary>
public sealed record CalibrationImage(
    ReadOnlyMemory<byte> RgbaPixels,
    int Width,
    int Height,
    ScreenPoint Target1Px,
    UnitPoint Target1Norm1000,
    ScreenPoint Target2Px,
    UnitPoint Target2Norm1000,
    ScreenPoint Distractor3Px);

/// <summary>
/// Result of a single execution of the v0.6.3 2-stage adaptive parallel A/B coordinate-space probe.
/// </summary>
public sealed record CoordinateSpaceProbeOutcome(
    CoordinateSpace CoordinateSpace,
    bool FromCache,
    bool TimedOutOrFailed,
    bool CooldownApplied,
    string CacheKey,
    CoordinateSpaceCacheEntry? CacheEntry,
    string Reason);

/// <summary>
/// Delegate sending a single raw un-normalized probe request (injectable for deterministic unit tests).
/// </summary>
public delegate Task<RawPoint?> ProbeRequestDelegate(
    ProviderPreset preset,
    string apiKey,
    string prompt,
    ReadOnlyMemory<byte> imageBytes,
    string imageMimeType,
    CoordinateSpace coordinateSpace,
    ScreenSize imagePixelSize,
    CancellationToken ct);

/// <summary>
/// EXACT v0.6.3 2-stage adaptive parallel A/B zero-config coordinate-space probe:
/// <list type="bullet">
///   <item>Pure managed RGBA <c>1288×728</c> synthetic desktop image (28px/14px patch-aligned).</item>
///   <item>Target 1 (bottom-right blue button <c>[✓ 1]</c>): px <c>(966, 602)</c> vs norm1000 <c>(750, 827)</c>.</item>
///   <item>Target 2 (top-right orange button <c>[+ 2]</c>): px <c>(1106, 182)</c> vs norm1000 <c>(859, 250)</c>.</item>
///   <item>Distractor 3 (mid-left green button <c>[▶ 3]</c>): px <c>(378, 378)</c>.</item>
///   <item>Max concurrency 2 (matching <c>MaxConnectionsPerServer = 2</c>).</item>
///   <item>Stage 1 fast-path (deterministic models): winner &lt;= 20px, loser &gt; 48px, gap &gt;= 36px.</item>
///   <item>Stage 2 decision: <c>ImagePixels</c> only when meanPx &lt;= 28px, diff &gt;= 10px, ratio &gt;= 1.35.</item>
///   <item>6s total timeout fallback to <see cref="CoordinateSpace.Norm1000"/> without polluting cache.</item>
///   <item>401/403/429 cooldown without polluting the 30-day TTL cache.</item>
///   <item>Background fire-and-forget post-save probe scheduling.</item>
/// </list>
/// </summary>
public sealed class CoordinateSpaceProbe
{
    /// <summary>Calibration image width (<c>46 × 28 = 92 × 14</c>).</summary>
    public const int CalibrationWidth = 1288;

    /// <summary>Calibration image height (<c>26 × 28 = 52 × 14</c>).</summary>
    public const int CalibrationHeight = 728;

    /// <summary>Target 1 blue button center in raw image pixels.</summary>
    public static readonly ScreenPoint Target1Pixels = new(966, 602);

    /// <summary>Target 1 blue button center in normalized <c>0..1000</c> space.</summary>
    public static readonly UnitPoint Target1Norm1000 = new(750, 827);

    /// <summary>Target 2 orange button center in raw image pixels.</summary>
    public static readonly ScreenPoint Target2Pixels = new(1106, 182);

    /// <summary>Target 2 orange button center in normalized <c>0..1000</c> space.</summary>
    public static readonly UnitPoint Target2Norm1000 = new(859, 250);

    /// <summary>Distractor 3 green button center in raw image pixels.</summary>
    public static readonly ScreenPoint Distractor3Pixels = new(378, 378);

    /// <summary>Stage 1 fast-path maximum winner error (pixels).</summary>
    public const double Stage1FastPathMaxWinnerPx = 20.0;

    /// <summary>Stage 1 fast-path minimum loser error (pixels).</summary>
    public const double Stage1FastPathMinLoserPx = 48.0;

    /// <summary>Stage 1 fast-path minimum gap between loser and winner (pixels).</summary>
    public const double Stage1FastPathMinGapPx = 36.0;

    /// <summary>Stage 2 maximum mean pixel-mode error to win (pixels).</summary>
    public const double Stage2MaxPixelMeanErrorPx = 28.0;

    /// <summary>Stage 2 minimum improvement margin (<c>meanNorm - meanPx</c>) in pixels.</summary>
    public const double Stage2MinDiffPx = 10.0;

    /// <summary>Stage 2 minimum error ratio (<c>meanNorm / max(meanPx, 3)</c>).</summary>
    public const double Stage2MinRatio = 1.35;

    /// <summary>Hard total timeout per probe execution (6 seconds).</summary>
    public static readonly TimeSpan DefaultTimeout = TimeSpan.FromSeconds(6);

    private static readonly TimeSpan AuthCooldown = TimeSpan.FromMinutes(10);
    private static readonly TimeSpan RateLimitCooldown = TimeSpan.FromMinutes(2);
    private static readonly TimeSpan ErrorCooldown = TimeSpan.FromMinutes(5);

    private const string Target1Prompt = "这是一个桌面界面标定图。请点击右下角的蓝色按钮「✓ 1」中心位置。";
    private const string Target2Prompt = "这是一个桌面界面标定图。请点击右上角的橙色按钮「+ 2」中心位置。";

    private static readonly Lazy<CalibrationImage> CachedCalibrationImage = new(GenerateCalibrationImage);
    private static readonly Lazy<byte[]> CachedCalibrationPng = new(() => EncodePng(CachedCalibrationImage.Value));
    private static readonly uint[] Crc32Table = BuildCrc32Table();

    private readonly CoordinateSpaceCache _cache;
    private readonly ProbeRequestDelegate _sendProbe;
    private readonly INanoClock _clock;
    private readonly ILogSink _log;
    private readonly TimeSpan _timeout;
    private readonly ConcurrentDictionary<string, DateTimeOffset> _cooldownUntil = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, Task<CoordinateSpaceProbeOutcome>> _inFlight = new(StringComparer.Ordinal);

    /// <summary>Initializes a probe backed by a <see cref="ModelClient"/>.</summary>
    public CoordinateSpaceProbe(
        CoordinateSpaceCache cache,
        ModelClient modelClient,
        IImageCodecAndOcr? codec = null,
        INanoClock? clock = null,
        ILogSink? log = null,
        TimeSpan? timeout = null)
        : this(
            cache,
            async (preset, apiKey, prompt, imageBytes, mime, space, size, ct) =>
            {
                ReplyStream reply = await modelClient.SendRawProbeAsync(
                    preset, apiKey, prompt, imageBytes, mime, space, size, ct).ConfigureAwait(false);
                return reply.ExtractRawPoint();
            },
            codec,
            clock,
            log,
            timeout)
    {
        ArgumentNullException.ThrowIfNull(modelClient);
    }

    /// <summary>Initializes a probe with an injectable request delegate (for deterministic unit testing).</summary>
    public CoordinateSpaceProbe(
        CoordinateSpaceCache cache,
        ProbeRequestDelegate sendProbe,
        IImageCodecAndOcr? codec = null,
        INanoClock? clock = null,
        ILogSink? log = null,
        TimeSpan? timeout = null)
    {
        _cache = cache ?? throw new ArgumentNullException(nameof(cache));
        _sendProbe = sendProbe ?? throw new ArgumentNullException(nameof(sendProbe));
        _ = codec;
        _clock = clock ?? SystemNanoClock.Shared;
        _log = log ?? NullLogSink.Instance;
        _timeout = timeout ?? DefaultTimeout;
    }

    /// <summary>
    /// Returns the effective coordinate space immediately from cache/override, or awaits the
    /// 2-stage adaptive probe bounded by <c>6s</c> timeout falling back to <see cref="CoordinateSpace.Norm1000"/>.
    /// </summary>
    public async Task<CoordinateSpaceProbeOutcome> ResolveOrProbeAsync(
        ProviderPreset preset,
        string apiKey,
        CoordinateSpaceOverride manualOverride = CoordinateSpaceOverride.Auto,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(preset);
        string cacheKey = CoordinateSpaceCacheEntry.BuildCacheKey(preset.BaseUrl, preset.ApiProtocol, preset.Model);

        if (manualOverride == CoordinateSpaceOverride.Norm1000)
        {
            return new CoordinateSpaceProbeOutcome(CoordinateSpace.Norm1000, FromCache: false, false, false, cacheKey, null, "manual_override_norm1000");
        }
        if (manualOverride == CoordinateSpaceOverride.ImagePixels)
        {
            return new CoordinateSpaceProbeOutcome(CoordinateSpace.ImagePixels, FromCache: false, false, false, cacheKey, null, "manual_override_imagePixels");
        }
        if (preset.ApiProtocol.IsRealtimeProtocol())
        {
            return new CoordinateSpaceProbeOutcome(CoordinateSpace.Norm1000, FromCache: false, false, false, cacheKey, null, "realtime_default_norm1000");
        }

        DateTimeOffset now = _clock.UtcNow;
        if (_cache.TryGetValid(cacheKey, now, out CoordinateSpaceCacheEntry? cached) && cached is not null)
        {
            return new CoordinateSpaceProbeOutcome(cached.CoordinateSpace, FromCache: true, false, false, cacheKey, cached, "cache_hit");
        }

        if (IsInCooldown(cacheKey, now))
        {
            return new CoordinateSpaceProbeOutcome(CoordinateSpace.Norm1000, FromCache: false, false, true, cacheKey, null, "cooldown_active");
        }

        Task<CoordinateSpaceProbeOutcome> probeTask = _inFlight.GetOrAdd(
            cacheKey,
            key => RunDeduplicatedProbeAsync(key, preset, apiKey, CancellationToken.None));
        try
        {
            return await probeTask.WaitAsync(_timeout, ct).ConfigureAwait(false);
        }
        catch (TimeoutException)
        {
            return new CoordinateSpaceProbeOutcome(CoordinateSpace.Norm1000, FromCache: false, true, false, cacheKey, null, "timeout_6s_fallback_norm1000");
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            return new CoordinateSpaceProbeOutcome(CoordinateSpace.Norm1000, FromCache: false, true, false, cacheKey, null, "timeout_6s_fallback_norm1000");
        }
    }

    /// <summary>
    /// Fires a non-blocking background probe after saving a model profile so the Save button
    /// never blocks and the first real task enjoys zero extra latency.
    /// </summary>
    public Task ScheduleProbeAfterSave(
        ProviderPreset preset,
        string apiKey,
        Action<CoordinateSpaceProbeOutcome>? onCompleted = null,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(preset);
        return Task.Run(async () =>
        {
            try
            {
                CoordinateSpaceProbeOutcome outcome = await ResolveOrProbeAsync(
                    preset, apiKey, CoordinateSpaceOverride.Auto, ct).ConfigureAwait(false);
                onCompleted?.Invoke(outcome);
            }
            catch (OperationCanceledException)
            {
                // Expected on shutdown or profile switch.
            }
            catch (Exception ex) when (ex is DiveError or HttpRequestException or ProbeHttpException or JsonException or OutputTruncatedException)
            {
                if (_log.IsEnabled(LogLevel.Warning))
                {
                    _log.Write(LogLevel.Warning, nameof(CoordinateSpaceProbe),
                        $"Background probe failed cleanly: {SecretRedactor.Redact(ex.Message)}");
                }
            }
        }, CancellationToken.None);
    }

    /// <summary>Returns <c>true</c> if <paramref name="cacheKey"/> is currently in error cooldown.</summary>
    public bool IsInCooldown(string cacheKey, DateTimeOffset now)
    {
        if (_cooldownUntil.TryGetValue(cacheKey, out DateTimeOffset until))
        {
            if (now < until) return true;
            _cooldownUntil.TryRemove(cacheKey, out _);
        }
        return false;
    }

    /// <summary>Clears any active cooldown and cached entry for <paramref name="cacheKey"/>.</summary>
    public void Invalidate(string cacheKey)
    {
        _cooldownUntil.TryRemove(cacheKey, out _);
        _cache.Remove(cacheKey);
    }

    /// <summary>
    /// Evaluates the pure Stage 1 fast-path decision rule without performing any I/O.
    /// </summary>
    public static CoordinateSpace? TryDecideStage1FastPath(double normErrorPx, double pixelErrorPx, bool isDeterministic)
    {
        if (!isDeterministic || !double.IsFinite(normErrorPx) || !double.IsFinite(pixelErrorPx))
        {
            return null;
        }
        double winner = Math.Min(normErrorPx, pixelErrorPx);
        double loser = Math.Max(normErrorPx, pixelErrorPx);
        if (winner <= Stage1FastPathMaxWinnerPx
            && loser > Stage1FastPathMinLoserPx
            && (loser - winner) >= Stage1FastPathMinGapPx)
        {
            return pixelErrorPx < normErrorPx ? CoordinateSpace.ImagePixels : CoordinateSpace.Norm1000;
        }
        return null;
    }

    /// <summary>
    /// Evaluates the pure Stage 2 decision rule without performing any I/O.
    /// Chooses <see cref="CoordinateSpace.ImagePixels"/> strictly when both arms are finite,
    /// <c>meanPx &lt;= 28</c>, <c>meanNorm - meanPx &gt;= 10</c>, and <c>meanNorm / max(meanPx, 3) &gt;= 1.35</c>.
    /// </summary>
    public static (CoordinateSpace Space, string Reason) DecideStage2(double meanNormErrorPx, double meanPixelErrorPx)
    {
        if (double.IsFinite(meanNormErrorPx)
            && double.IsFinite(meanPixelErrorPx)
            && meanPixelErrorPx <= Stage2MaxPixelMeanErrorPx
            && (meanNormErrorPx - meanPixelErrorPx >= Stage2MinDiffPx)
            && (meanNormErrorPx / Math.Max(meanPixelErrorPx, 3.0) >= Stage2MinRatio))
        {
            return (CoordinateSpace.ImagePixels, "stage2_pixels_win");
        }
        return (CoordinateSpace.Norm1000, "stage2_default_norm1000");
    }

    /// <summary>
    /// Converts a raw reported coordinate into calibration image pixels under <paramref name="requestedSpace"/>
    /// and computes Euclidean pixel error from <paramref name="expectedPx"/>.
    /// </summary>
    public static double ComputePixelError(RawPoint? raw, CoordinateSpace requestedSpace, ScreenPoint expectedPx)
    {
        if (raw is not { IsFinite: true } pt)
        {
            return double.PositiveInfinity;
        }
        double mappedX = requestedSpace == CoordinateSpace.Norm1000
            ? pt.X / 1000.0 * CalibrationWidth
            : pt.X;
        double mappedY = requestedSpace == CoordinateSpace.Norm1000
            ? pt.Y / 1000.0 * CalibrationHeight
            : pt.Y;
        double dx = mappedX - expectedPx.X;
        double dy = mappedY - expectedPx.Y;
        return Math.Sqrt(dx * dx + dy * dy);
    }

    private async Task<CoordinateSpaceProbeOutcome> RunDeduplicatedProbeAsync(
        string cacheKey,
        ProviderPreset preset,
        string apiKey,
        CancellationToken callerCt)
    {
        try
        {
            using var deadlineCts = CancellationTokenSource.CreateLinkedTokenSource(callerCt);
            deadlineCts.CancelAfter(_timeout);
            using var concurrency = new SemaphoreSlim(2, 2);

            byte[] pngBytes = CachedCalibrationPng.Value;
            var imageSize = new ScreenSize(CalibrationWidth, CalibrationHeight);
            bool isDeterministic = (preset.Capabilities.FixedTemperature ?? 0.0) <= 0.2;

            // Stage 1: parallel A/B targeting blue button [✓ 1] at px (966,602) vs norm1000 (750,827).
            (RawPoint? norm1, RawPoint? px1, int? fatalStatus1, TimeSpan? retry1) =
                await RunParallelStageAsync(preset, apiKey, Target1Prompt, pngBytes, imageSize, concurrency, deadlineCts.Token).ConfigureAwait(false);
            if (fatalStatus1 is int st1)
            {
                return HandleCooldownFailure(cacheKey, st1, retry1);
            }

            double eNorm1 = ComputePixelError(norm1, CoordinateSpace.Norm1000, Target1Pixels);
            double ePx1 = ComputePixelError(px1, CoordinateSpace.ImagePixels, Target1Pixels);

            if (!double.IsFinite(eNorm1) && !double.IsFinite(ePx1))
            {
                _cooldownUntil[cacheKey] = _clock.UtcNow + ErrorCooldown;
                return new CoordinateSpaceProbeOutcome(CoordinateSpace.Norm1000, false, true, true, cacheKey, null, "stage1_no_coordinates_cooldown");
            }

            if (TryDecideStage1FastPath(eNorm1, ePx1, isDeterministic) is CoordinateSpace fastWinner)
            {
                string reason = fastWinner == CoordinateSpace.ImagePixels
                    ? "stage1_fast_path_pixels"
                    : "stage1_fast_path_norm1000";
                var entry = new CoordinateSpaceCacheEntry
                {
                    CoordinateSpace = fastWinner,
                    MeasuredAt = _clock.UtcNow,
                    Stage1NormErrorPx = SanitizeErrorForJson(eNorm1),
                    Stage1PixelErrorPx = SanitizeErrorForJson(ePx1),
                    MeanNormErrorPx = SanitizeErrorForJson(eNorm1),
                    MeanPixelErrorPx = SanitizeErrorForJson(ePx1),
                    StagesRun = 1,
                    DecisionReason = reason,
                };
                _cache.Set(cacheKey, entry);
                return new CoordinateSpaceProbeOutcome(fastWinner, false, false, false, cacheKey, entry, reason);
            }

            // Stage 2: parallel A/B verification targeting orange button [+ 2] at px (1106,182) vs norm1000 (859,250).
            (RawPoint? norm2, RawPoint? px2, int? fatalStatus2, TimeSpan? retry2) =
                await RunParallelStageAsync(preset, apiKey, Target2Prompt, pngBytes, imageSize, concurrency, deadlineCts.Token).ConfigureAwait(false);
            if (fatalStatus2 is int st2)
            {
                return HandleCooldownFailure(cacheKey, st2, retry2);
            }

            double eNorm2 = ComputePixelError(norm2, CoordinateSpace.Norm1000, Target2Pixels);
            double ePx2 = ComputePixelError(px2, CoordinateSpace.ImagePixels, Target2Pixels);

            double meanNorm = (eNorm1 + eNorm2) * 0.5;
            double meanPx = (ePx1 + ePx2) * 0.5;
            (CoordinateSpace decided, string decisionReason) = DecideStage2(meanNorm, meanPx);

            if (!double.IsFinite(meanNorm) && !double.IsFinite(meanPx))
            {
                _cooldownUntil[cacheKey] = _clock.UtcNow + ErrorCooldown;
                return new CoordinateSpaceProbeOutcome(CoordinateSpace.Norm1000, false, true, true, cacheKey, null, "stage2_no_coordinates_cooldown");
            }

            var finalEntry = new CoordinateSpaceCacheEntry
            {
                CoordinateSpace = decided,
                MeasuredAt = _clock.UtcNow,
                Stage1NormErrorPx = SanitizeErrorForJson(eNorm1),
                Stage1PixelErrorPx = SanitizeErrorForJson(ePx1),
                Stage2NormErrorPx = SanitizeErrorForJson(eNorm2),
                Stage2PixelErrorPx = SanitizeErrorForJson(ePx2),
                MeanNormErrorPx = SanitizeErrorForJson(meanNorm),
                MeanPixelErrorPx = SanitizeErrorForJson(meanPx),
                StagesRun = 2,
                DecisionReason = decisionReason,
            };
            _cache.Set(cacheKey, finalEntry);
            return new CoordinateSpaceProbeOutcome(decided, false, false, false, cacheKey, finalEntry, decisionReason);
        }
        catch (OperationCanceledException)
        {
            return new CoordinateSpaceProbeOutcome(CoordinateSpace.Norm1000, false, true, false, cacheKey, null, "timeout_6s_fallback_norm1000");
        }
        catch (Exception ex) when (ex is DiveError or HttpRequestException or ProbeHttpException or JsonException or OutputTruncatedException)
        {
            _cooldownUntil[cacheKey] = _clock.UtcNow + ErrorCooldown;
            if (_log.IsEnabled(LogLevel.Warning))
            {
                _log.Write(LogLevel.Warning, nameof(CoordinateSpaceProbe),
                    $"Probe failed without caching: {SecretRedactor.Redact(ex.Message)}");
            }
            return new CoordinateSpaceProbeOutcome(CoordinateSpace.Norm1000, false, true, true, cacheKey, null, "probe_error_cooldown");
        }
        finally
        {
            _inFlight.TryRemove(cacheKey, out _);
        }
    }

    private async Task<(RawPoint? Norm, RawPoint? Px, int? FatalStatus, TimeSpan? RetryAfter)> RunParallelStageAsync(
        ProviderPreset preset,
        string apiKey,
        string prompt,
        byte[] pngBytes,
        ScreenSize imageSize,
        SemaphoreSlim concurrency,
        CancellationToken ct)
    {
        int? fatalStatus = null;
        TimeSpan? retryAfter = null;
        object statusLock = new();

        async Task<RawPoint?> CallArmAsync(CoordinateSpace space)
        {
            await concurrency.WaitAsync(ct).ConfigureAwait(false);
            try
            {
                return await _sendProbe(preset, apiKey, prompt, pngBytes, "image/png", space, imageSize, ct).ConfigureAwait(false);
            }
            catch (ProbeHttpException ex)
            {
                if (ex.StatusCode is 401 or 403 or 429 or 400 or 404 or 422)
                {
                    lock (statusLock)
                    {
                        if (ex.StatusCode is 401 or 403)
                        {
                            if (fatalStatus is not (401 or 403))
                            {
                                fatalStatus = ex.StatusCode;
                                retryAfter = ex.RetryAfter;
                            }
                        }
                        else if (ex.StatusCode == 429)
                        {
                            if (fatalStatus is not (401 or 403))
                            {
                                if (fatalStatus != 429)
                                {
                                    fatalStatus = 429;
                                    retryAfter = ex.RetryAfter;
                                }
                                else if (ex.RetryAfter is { } r && (retryAfter is null || r > retryAfter.Value))
                                {
                                    retryAfter = r;
                                }
                            }
                        }
                        else if (fatalStatus is null)
                        {
                            fatalStatus = ex.StatusCode;
                            retryAfter = ex.RetryAfter;
                        }
                    }
                }
                return null;
            }
            catch (Exception ex) when (ex is DiveError or HttpRequestException or JsonException or OutputTruncatedException)
            {
                return null;
            }
            finally
            {
                concurrency.Release();
            }
        }

        Task<RawPoint?> normTask = CallArmAsync(CoordinateSpace.Norm1000);
        Task<RawPoint?> pxTask = CallArmAsync(CoordinateSpace.ImagePixels);
        await Task.WhenAll(normTask, pxTask).ConfigureAwait(false);
        return (await normTask.ConfigureAwait(false), await pxTask.ConfigureAwait(false), fatalStatus, retryAfter);
    }

    private CoordinateSpaceProbeOutcome HandleCooldownFailure(string cacheKey, int statusCode, TimeSpan? retryAfter)
    {
        TimeSpan duration = statusCode switch
        {
            401 or 403 => AuthCooldown,
            429 => retryAfter is { } r && r > RateLimitCooldown ? r : RateLimitCooldown,
            _ => ErrorCooldown,
        };
        _cooldownUntil[cacheKey] = _clock.UtcNow + duration;
        return new CoordinateSpaceProbeOutcome(
            CoordinateSpace.Norm1000,
            FromCache: false,
            TimedOutOrFailed: true,
            CooldownApplied: true,
            cacheKey,
            CacheEntry: null,
            $"http_{statusCode}_cooldown");
    }

    private static double SanitizeErrorForJson(double value) =>
        double.IsFinite(value) ? Math.Round(value, 2) : 9999.0;

    /// <summary>
    /// Generates the pure managed RGBA8 <c>1288×728</c> synthetic desktop calibration frame
    /// with zero font or OS dependencies.
    /// </summary>
    public static CalibrationImage GenerateCalibrationImage()
    {
        const int w = CalibrationWidth;
        const int h = CalibrationHeight;
        byte[] rgba = new byte[w * h * 4];

        // Light-gray desktop canvas (#F2F4F7).
        FillRect(rgba, w, h, 0, 0, w, h, 242, 244, 247, 255);
        // Subtle 28px faint grid to sharpen visual scale perception.
        for (int gx = 0; gx < w; gx += 28) FillRect(rgba, w, h, gx, 0, 1, h, 232, 236, 242, 255);
        for (int gy = 0; gy < h; gy += 28) FillRect(rgba, w, h, 0, gy, w, 1, 232, 236, 242, 255);

        // Top bar (#FFFFFF) + divider (#D0D7DE).
        FillRect(rgba, w, h, 0, 0, w, 56, 255, 255, 255, 255);
        FillRect(rgba, w, h, 0, 56, w, 2, 208, 215, 222, 255);
        // Window chrome dots (top-left, neutral muted gray).
        FillRect(rgba, w, h, 22, 20, 14, 14, 180, 186, 196, 255);
        FillRect(rgba, w, h, 46, 20, 14, 14, 180, 186, 196, 255);
        FillRect(rgba, w, h, 70, 20, 14, 14, 180, 186, 196, 255);
        // Title placeholder bar.
        FillRect(rgba, w, h, 112, 20, 224, 16, 210, 216, 224, 255);

        // Left sidebar (#EBEEF2) + divider.
        FillRect(rgba, w, h, 0, 58, 224, h - 58, 235, 238, 242, 255);
        FillRect(rgba, w, h, 224, 58, 2, h - 58, 208, 215, 222, 255);
        for (int row = 0; row < 6; row++)
        {
            FillRect(rgba, w, h, 24, 92 + row * 56, 176, 22, 212, 218, 226, 255);
        }

        // Four desktop cards (#FFFFFF with #D0D7DE border).
        DrawCard(rgba, w, h, 252, 84, 980, 196);
        DrawCard(rgba, w, h, 252, 308, 476, 196);
        DrawCard(rgba, w, h, 756, 308, 476, 196);
        DrawCard(rgba, w, h, 252, 532, 980, 168);

        // Neutral content skeleton bars inside cards.
        FillRect(rgba, w, h, 280, 118, 340, 16, 214, 220, 228, 255);
        FillRect(rgba, w, h, 280, 152, 520, 12, 226, 230, 236, 255);
        FillRect(rgba, w, h, 280, 180, 460, 12, 226, 230, 236, 255);
        FillRect(rgba, w, h, 280, 566, 320, 16, 214, 220, 228, 255);
        FillRect(rgba, w, h, 280, 600, 420, 12, 226, 230, 236, 255);
        FillRect(rgba, w, h, 784, 342, 260, 16, 214, 220, 228, 255);
        FillRect(rgba, w, h, 784, 376, 360, 12, 226, 230, 236, 255);

        // Target 1: Bottom-right blue button [✓ 1] centered at (966, 602), size 140×56.
        DrawButton(rgba, w, h, 966, 602, 140, 56, 37, 99, 235, 29, 78, 216);
        DrawCheckmark(rgba, w, h, 938, 602);
        DrawDigit1(rgba, w, h, 988, 602);

        // Target 2: Top-right orange button [+ 2] centered at (1106, 182), size 140×56.
        DrawButton(rgba, w, h, 1106, 182, 140, 56, 234, 88, 12, 194, 65, 12);
        DrawPlus(rgba, w, h, 1078, 182);
        DrawDigit2(rgba, w, h, 1128, 182);

        // Distractor 3: Mid-left green button [▶ 3] centered at (378, 378), size 140×56.
        DrawButton(rgba, w, h, 378, 378, 140, 56, 22, 163, 74, 21, 128, 61);
        DrawPlayTriangle(rgba, w, h, 350, 378);
        DrawDigit3(rgba, w, h, 400, 378);

        return new CalibrationImage(
            rgba, w, h,
            Target1Pixels, Target1Norm1000,
            Target2Pixels, Target2Norm1000,
            Distractor3Pixels);
    }

    /// <summary>
    /// Pure managed lossless RGBA8 PNG encoder using <see cref="ZLibStream"/> (zero external dependencies).
    /// </summary>
    public static byte[] EncodePng(CalibrationImage image)
    {
        ArgumentNullException.ThrowIfNull(image);
        return EncodePng(image.RgbaPixels.Span, image.Width, image.Height);
    }

    /// <summary>
    /// Encodes a tightly packed RGBA8 buffer into a valid lossless PNG byte array.
    /// </summary>
    public static byte[] EncodePng(ReadOnlySpan<byte> rgba, int width, int height)
    {
        if (width <= 0 || height <= 0 || rgba.Length != width * height * 4)
        {
            throw new ArgumentException("Invalid RGBA8 dimensions or buffer length.");
        }

        byte[] ihdr = new byte[13];
        BinaryPrimitives.WriteInt32BigEndian(ihdr.AsSpan(0, 4), width);
        BinaryPrimitives.WriteInt32BigEndian(ihdr.AsSpan(4, 4), height);
        ihdr[8] = 8; // 8-bit depth
        ihdr[9] = 6; // RGBA color type
        ihdr[10] = 0; // Deflate
        ihdr[11] = 0; // Standard filtering
        ihdr[12] = 0; // Non-interlaced

        byte[] compressedIdat;
        using (var idatStream = new MemoryStream())
        {
            using (var zlib = new ZLibStream(idatStream, CompressionLevel.Fastest, leaveOpen: true))
            {
                int rowBytes = width * 4;
                byte[] filterZero = [0];
                for (int y = 0; y < height; y++)
                {
                    zlib.Write(filterZero);
                    zlib.Write(rgba.Slice(y * rowBytes, rowBytes));
                }
            }
            compressedIdat = idatStream.ToArray();
        }

        using var outStream = new MemoryStream(64 + compressedIdat.Length);
        outStream.Write([137, 80, 78, 71, 13, 10, 26, 10]); // PNG signature
        WritePngChunk(outStream, "IHDR"u8, ihdr);
        WritePngChunk(outStream, "IDAT"u8, compressedIdat);
        WritePngChunk(outStream, "IEND"u8, []);
        return outStream.ToArray();
    }

    private static void DrawCard(byte[] buf, int w, int h, int x, int y, int cw, int ch)
    {
        FillRect(buf, w, h, x, y, cw, ch, 208, 215, 222, 255);
        FillRect(buf, w, h, x + 2, y + 2, cw - 4, ch - 4, 255, 255, 255, 255);
    }

    private static void DrawButton(byte[] buf, int w, int h, int cx, int cy, int bw, int bh,
        byte r, byte g, byte b, byte br, byte bg, byte bb)
    {
        int x = cx - bw / 2;
        int y = cy - bh / 2;
        FillRect(buf, w, h, x, y, bw, bh, br, bg, bb, 255);
        FillRect(buf, w, h, x + 3, y + 3, bw - 6, bh - 6, r, g, b, 255);
    }

    private static void DrawCheckmark(byte[] buf, int w, int h, int cx, int cy)
    {
        for (int i = 0; i <= 7; i++) FillRect(buf, w, h, cx - 10 + i, cy + 1 + i, 4, 4, 255, 255, 255, 255);
        for (int i = 0; i <= 13; i++) FillRect(buf, w, h, cx - 3 + i, cy + 8 - i, 4, 4, 255, 255, 255, 255);
    }

    private static void DrawPlus(byte[] buf, int w, int h, int cx, int cy)
    {
        FillRect(buf, w, h, cx - 10, cy - 2, 20, 4, 255, 255, 255, 255);
        FillRect(buf, w, h, cx - 2, cy - 10, 4, 20, 255, 255, 255, 255);
    }

    private static void DrawPlayTriangle(byte[] buf, int w, int h, int cx, int cy)
    {
        for (int row = -9; row <= 9; row++)
        {
            int span = Math.Max(1, (10 - Math.Abs(row)) * 2 - 2);
            FillRect(buf, w, h, cx - 7, cy + row, span, 1, 255, 255, 255, 255);
        }
    }

    private static void DrawDigit1(byte[] buf, int w, int h, int cx, int cy)
    {
        FillRect(buf, w, h, cx - 2, cy - 11, 5, 22, 255, 255, 255, 255);
        FillRect(buf, w, h, cx - 7, cy - 7, 5, 4, 255, 255, 255, 255);
        FillRect(buf, w, h, cx - 7, cy + 9, 15, 4, 255, 255, 255, 255);
    }

    private static void DrawDigit2(byte[] buf, int w, int h, int cx, int cy)
    {
        FillRect(buf, w, h, cx - 7, cy - 11, 15, 4, 255, 255, 255, 255);
        FillRect(buf, w, h, cx + 4, cy - 7, 4, 7, 255, 255, 255, 255);
        FillRect(buf, w, h, cx - 7, cy - 1, 15, 4, 255, 255, 255, 255);
        FillRect(buf, w, h, cx - 7, cy + 2, 4, 7, 255, 255, 255, 255);
        FillRect(buf, w, h, cx - 7, cy + 9, 15, 4, 255, 255, 255, 255);
    }

    private static void DrawDigit3(byte[] buf, int w, int h, int cx, int cy)
    {
        FillRect(buf, w, h, cx - 7, cy - 11, 15, 4, 255, 255, 255, 255);
        FillRect(buf, w, h, cx + 4, cy - 11, 4, 24, 255, 255, 255, 255);
        FillRect(buf, w, h, cx - 5, cy - 1, 13, 4, 255, 255, 255, 255);
        FillRect(buf, w, h, cx - 7, cy + 9, 15, 4, 255, 255, 255, 255);
    }

    private static void FillRect(byte[] buf, int w, int h, int rx, int ry, int rw, int rh, byte r, byte g, byte b, byte a)
    {
        int x0 = Math.Clamp(rx, 0, w);
        int y0 = Math.Clamp(ry, 0, h);
        int x1 = Math.Clamp(rx + rw, 0, w);
        int y1 = Math.Clamp(ry + rh, 0, h);
        for (int y = y0; y < y1; y++)
        {
            int rowStart = y * w * 4;
            for (int x = x0; x < x1; x++)
            {
                int i = rowStart + x * 4;
                buf[i] = r;
                buf[i + 1] = g;
                buf[i + 2] = b;
                buf[i + 3] = a;
            }
        }
    }

    private static void WritePngChunk(Stream output, ReadOnlySpan<byte> type, ReadOnlySpan<byte> data)
    {
        Span<byte> lenBytes = stackalloc byte[4];
        BinaryPrimitives.WriteInt32BigEndian(lenBytes, data.Length);
        output.Write(lenBytes);
        output.Write(type);
        output.Write(data);
        uint crc = ComputeCrc32(type, data);
        Span<byte> crcBytes = stackalloc byte[4];
        BinaryPrimitives.WriteUInt32BigEndian(crcBytes, crc);
        output.Write(crcBytes);
    }

    private static uint[] BuildCrc32Table()
    {
        var table = new uint[256];
        for (uint i = 0; i < 256; i++)
        {
            uint c = i;
            for (int k = 0; k < 8; k++)
            {
                c = (c & 1) != 0 ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
            }
            table[i] = c;
        }
        return table;
    }

    private static uint ComputeCrc32(ReadOnlySpan<byte> type, ReadOnlySpan<byte> data)
    {
        uint crc = 0xFFFFFFFFu;
        uint[] table = Crc32Table;
        for (int i = 0; i < type.Length; i++) crc = table[(crc ^ type[i]) & 0xFF] ^ (crc >> 8);
        for (int i = 0; i < data.Length; i++) crc = table[(crc ^ data[i]) & 0xFF] ^ (crc >> 8);
        return crc ^ 0xFFFFFFFFu;
    }
}
