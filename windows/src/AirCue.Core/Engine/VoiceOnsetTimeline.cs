using System.Buffers.Binary;
using System.Globalization;
using System.Security.Cryptography;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Core.Interop;
using AirCue.Core.Protocols;

namespace AirCue.Core.Engine;

/// <summary>
/// Zero-RTT local acoustic RMS voice-onset tracker faithfully ported from macOS
/// <c>LocalPCMOnsetTracker</c> in <c>Sources/VoiceOnsetTimeline.swift</c>.
/// Requires consecutive onset frames to reject clicks/coughs while preserving the first candidate's timestamp.
/// </summary>
public sealed class LocalPcmOnsetTracker
{
    /// <summary>Default onset RMS threshold (linear [0, 1]).</summary>
    public const double DefaultOnsetRmsThreshold = 0.012;

    /// <summary>Default silence RMS threshold (linear [0, 1]).</summary>
    public const double DefaultSilenceRmsThreshold = 0.005;

    /// <summary>Default silence reset duration (300ms).</summary>
    public const long DefaultSilenceResetNs = 300_000_000L;

    /// <summary>Default consecutive onset frames required (~42ms).</summary>
    public const int DefaultMinConsecutiveOnsetFrames = 2;

    private readonly object _lock = new();
    private bool _isSpeaking;
    private long? _lastOnsetTicks;
    private long? _silenceStartTicks;
    private int _pendingOnsetFrames;
    private long? _pendingFirstOnsetTicks;

    /// <summary>Onset RMS amplitude threshold.</summary>
    public double OnsetRmsThreshold { get; }

    /// <summary>Silence RMS amplitude threshold.</summary>
    public double SilenceRmsThreshold { get; }

    /// <summary>Silence duration before resetting speaking state (ns).</summary>
    public long SilenceResetNs { get; }

    /// <summary>Consecutive buffers required above <see cref="OnsetRmsThreshold"/>.</summary>
    public int MinConsecutiveOnsetFrames { get; }

    /// <summary>True when actively speaking.</summary>
    public bool IsSpeaking { get { lock (_lock) return _isSpeaking; } }

    /// <summary>True when speaking or accumulating onset confirmation frames.</summary>
    public bool IsActiveOrPending { get { lock (_lock) return _isSpeaking || _pendingOnsetFrames > 0; } }

    /// <summary>Monotonic timestamp of the latest confirmed voice onset.</summary>
    public long? LastOnsetTicks { get { lock (_lock) return _lastOnsetTicks; } }

    /// <summary>Initializes a new <see cref="LocalPcmOnsetTracker"/>.</summary>
    public LocalPcmOnsetTracker(
        double onsetRmsThreshold = DefaultOnsetRmsThreshold,
        double silenceRmsThreshold = DefaultSilenceRmsThreshold,
        long silenceResetNs = DefaultSilenceResetNs,
        int minConsecutiveOnsetFrames = DefaultMinConsecutiveOnsetFrames)
    {
        OnsetRmsThreshold = onsetRmsThreshold;
        SilenceRmsThreshold = silenceRmsThreshold;
        SilenceResetNs = Math.Max(0, silenceResetNs);
        MinConsecutiveOnsetFrames = Math.Max(1, minConsecutiveOnsetFrames);
    }

    /// <summary>Computes normalized RMS [0, 1] from even-byte little-endian PCM16 samples.</summary>
    public static double ComputeRmsPcm16(ReadOnlySpan<byte> pcm16Bytes, int sampleStep = 4)
    {
        int sampleCount = pcm16Bytes.Length / 2;
        if (sampleCount <= 0)
        {
            return 0.0;
        }
        int step = Math.Max(1, sampleStep);
        double sum = 0.0;
        int sampled = 0;
        for (int i = 0; i < sampleCount; i += step)
        {
            short s = BinaryPrimitives.ReadInt16LittleEndian(pcm16Bytes.Slice(i * 2, 2));
            double norm = s / 32768.0;
            sum += norm * norm;
            sampled++;
        }
        return sampled > 0 ? Math.Sqrt(sum / sampled) : 0.0;
    }

    /// <summary>Processes one audio buffer RMS at <paramref name="uptimeNs"/>, returning the confirmed onset timestamp once.</summary>
    public long? Process(double rms, long uptimeNs)
    {
        if (!double.IsFinite(rms) || rms < 0.0)
        {
            return null;
        }
        lock (_lock)
        {
            if (!_isSpeaking)
            {
                if (rms >= OnsetRmsThreshold)
                {
                    if (_pendingOnsetFrames == 0)
                    {
                        _pendingFirstOnsetTicks = uptimeNs;
                    }
                    _pendingOnsetFrames++;
                    if (_pendingOnsetFrames >= MinConsecutiveOnsetFrames)
                    {
                        long onset = _pendingFirstOnsetTicks ?? uptimeNs;
                        _isSpeaking = true;
                        _silenceStartTicks = null;
                        _pendingOnsetFrames = 0;
                        _pendingFirstOnsetTicks = null;
                        _lastOnsetTicks = onset;
                        return onset;
                    }
                }
                else
                {
                    _pendingOnsetFrames = 0;
                    _pendingFirstOnsetTicks = null;
                }
                return null;
            }

            if (rms < SilenceRmsThreshold)
            {
                if (_silenceStartTicks is long start)
                {
                    if (uptimeNs >= start && (uptimeNs - start) >= SilenceResetNs)
                    {
                        _isSpeaking = false;
                        _silenceStartTicks = null;
                    }
                }
                else
                {
                    _silenceStartTicks = uptimeNs;
                }
            }
            else
            {
                _silenceStartTicks = null;
            }
            return null;
        }
    }

    /// <summary>Resets tracker state.</summary>
    public void Reset(bool clearLastOnset = false)
    {
        lock (_lock)
        {
            _isSpeaking = false;
            _silenceStartTicks = null;
            _pendingOnsetFrames = 0;
            _pendingFirstOnsetTicks = null;
            if (clearLastOnset)
            {
                _lastOnsetTicks = null;
            }
        }
    }
}

/// <summary>
/// Captures acoustic onset and active surface of a spoken utterance for temporal keyframe recall.
/// </summary>
public sealed record PendingVoiceWindow(
    long OnsetTicks,
    long EndTicks,
    string Utterance,
    long CreatedTicks,
    int ProcessId,
    long WindowId,
    string AppId)
{
    /// <summary>Default lifetime of a pending voice recall window (22 seconds).</summary>
    public const long DefaultTtlNs = 22_000_000_000L;

    /// <summary>True when this window has expired at <paramref name="nowTicks"/>.</summary>
    public bool IsExpired(long nowTicks, long ttlNs = DefaultTtlNs) =>
        nowTicks >= CreatedTicks && (nowTicks - CreatedTicks) > ttlNs;
}

/// <summary>Ephemeral 5-frame temporal keyframe recall bundle centered on voice onset (<c>[-2, -1, ★0, +1, +2]</c>).</summary>
public sealed record TemporalKeyframeWindow(
    string PromptHeader,
    IReadOnlyList<string> Labels,
    IReadOnlyList<byte[]> Images,
    int AnchorIndex,
    IReadOnlyList<int> SceneOffsets,
    int MatchedSceneCount);

/// <summary>
/// Pure-RAM, privacy-hardened 5-frame temporal keyframe timeline aligned with acoustic voice onset,
/// faithfully ported from macOS <c>VoiceOnsetSceneTimeline</c> in <c>Sources/VoiceOnsetTimeline.swift</c>
/// with an enforced 4 MB hard memory cap, buffer zeroing, synchronous audio purge, and generation bump
/// on password, payment, confirmation, and lock-screen apps.
/// </summary>
public sealed class VoiceOnsetTimeline
{
    /// <summary>Default maximum deduplicated scene count.</summary>
    public const int DefaultMaxScenes = 28;

    /// <summary>Hard RAM cap (4 MiB) across all retained JPEG and luma buffers.</summary>
    public const int DefaultMaxMemoryBytes = 4 * 1024 * 1024;

    /// <summary>Minimum scene-change fraction to record a new keyframe (6.5%).</summary>
    public const double DefaultSceneChangeThreshold = 0.065;

    /// <summary>Default compact JPEG max edge (640px).</summary>
    public const int DefaultCompactMaxEdge = 640;

    /// <summary>Default compact JPEG quality (0.55).</summary>
    public const double DefaultCompactQuality = 0.55;

    /// <summary>Default recall lookback window before onset (10s).</summary>
    public const long DefaultLookbackNs = 10_000_000_000L;

    /// <summary>Default post-action transient flash grace window (400ms).</summary>
    public const long DefaultPostActionGraceNs = 400_000_000L;

    /// <summary>Direct onset match tolerance (±80ms).</summary>
    public const long DefaultOnsetToleranceNs = 80_000_000L;

    /// <summary>Nearest-prior fallback tolerance (+120ms).</summary>
    public const long DefaultFallbackToleranceNs = 120_000_000L;

    private static readonly string[] SensitiveAppSubstrings =
    [
        "1password", "bitwarden", "keepass", "lastpass", "dashlane", "keychain", "enpass",
        "consent.exe", "credentialuibroker", "logonui", "lockapp", "securityhealthhost",
        "alipay", "wechatpay", "paypal", "stripe", "bank", "wallet", "checkout", "payment",
    ];

    private static readonly string[] SensitiveTitleSubstrings =
    [
        "密码", "口令", "验证码", "支付", "付款", "转账", "收银台", "确认付款", "确认订单", "安全验证", "用户账户控制",
        "私钥", "助记词", "恢复码", "安全密钥", "支付密码", "银行卡", "信用卡", "密钥",
        "password", "passcode", "passphrase", "otp", "2fa", "mfa", "totp", "payment", "checkout", "billing",
        "credit card", "cvv", "bank", "wallet", "user account control", "confirm transaction", "confirm payment",
        "sign in", "secret", "api key", "api_key", "private key", "recovery code", "seed phrase", "credential",
    ];

    private readonly object _lock = new();
    private readonly INanoClock _clock;
    private readonly IPlatformPolicy? _platformPolicy;
    private readonly IAudioCaptureAndGuard? _audioGuard;
    private readonly Func<bool> _isScreenLocked;
    private readonly Func<bool> _isSecureInput;
    private readonly List<SceneSlice> _scenes = [];
    private ulong _nextId = 1;
    private ulong _generation;
    private long? _lastSceneChangeTicks;
    private long? _lastVoiceActivityTicks;

    /// <summary>Maximum number of stored deduplicated scene slices.</summary>
    public int MaxScenes { get; }

    /// <summary>Hard RAM cap in bytes (default 4 MiB).</summary>
    public int MaxMemoryBytes { get; }

    /// <summary>Normalized luma delta threshold triggering a new scene slice.</summary>
    public double SceneChangeThreshold { get; }

    /// <summary>Maximum JPEG edge dimension in pixels.</summary>
    public int CompactMaxEdge { get; }

    /// <summary>JPEG encoding quality in [0.25, 0.85].</summary>
    public double CompactQuality { get; }

    /// <summary>Recall lookback horizon before acoustic onset in nanoseconds.</summary>
    public long LookbackNs { get; }

    /// <summary>Post-action flash exclusion grace window in nanoseconds.</summary>
    public long PostActionGraceNs { get; }

    /// <summary>Initializes a new <see cref="VoiceOnsetTimeline"/>.</summary>
    public VoiceOnsetTimeline(
        int maxScenes = DefaultMaxScenes,
        int maxMemoryBytes = DefaultMaxMemoryBytes,
        double sceneChangeThreshold = DefaultSceneChangeThreshold,
        int compactMaxEdge = DefaultCompactMaxEdge,
        double compactQuality = DefaultCompactQuality,
        long lookbackNs = DefaultLookbackNs,
        long postActionGraceNs = DefaultPostActionGraceNs,
        INanoClock? clock = null,
        IPlatformPolicy? platformPolicy = null,
        IAudioCaptureAndGuard? audioGuard = null,
        Func<bool>? isScreenLocked = null,
        Func<bool>? isSecureInput = null)
    {
        MaxScenes = Math.Max(4, maxScenes);
        MaxMemoryBytes = Math.Clamp(maxMemoryBytes, 64 * 1024, DefaultMaxMemoryBytes);
        SceneChangeThreshold = Math.Max(0.01, sceneChangeThreshold);
        CompactMaxEdge = Math.Max(128, compactMaxEdge);
        CompactQuality = Math.Clamp(compactQuality, 0.25, 0.85);
        LookbackNs = Math.Max(0, lookbackNs);
        PostActionGraceNs = Math.Max(0, postActionGraceNs);
        _clock = clock ?? SystemNanoClock.Shared;
        _platformPolicy = platformPolicy;
        _audioGuard = audioGuard;
        _isScreenLocked = isScreenLocked ?? (static () => false);
        _isSecureInput = isSecureInput ?? (static () => false);
    }

    /// <summary>Number of currently retained scene slices.</summary>
    public int Count { get { lock (_lock) return _scenes.Count; } }

    /// <summary>Monotonic privacy/reset generation counter incremented on every purge.</summary>
    public ulong CurrentGeneration { get { lock (_lock) return _generation; } }

    /// <summary>Total estimated bytes held across all JPEG and luma buffers.</summary>
    public int EstimatedMemoryBytes
    {
        get
        {
            lock (_lock) return EstimatedMemoryBytesLocked();
        }
    }

    /// <summary>Monotonic timestamp of the latest recorded scene transition, or 0 if none.</summary>
    public long LastSceneChangeTicks { get { lock (_lock) return _lastSceneChangeTicks ?? 0; } }

    /// <summary>Monotonic timestamp of the latest voice activity note, or 0 if none.</summary>
    public long LastVoiceActivityTicks { get { lock (_lock) return _lastVoiceActivityTicks ?? 0; } }

    /// <summary>Records recent voice activity to tighten adaptive frame sampling cadence.</summary>
    public void NoteVoiceActivity(long? ticks = null)
    {
        long t = ticks ?? _clock.NowUptimeNs;
        lock (_lock)
        {
            _lastVoiceActivityTicks = _lastVoiceActivityTicks.HasValue ? Math.Max(_lastVoiceActivityTicks.Value, t) : t;
        }
    }

    /// <summary>Progressive adaptive sampling interval (110ms active / 280ms quiet / 650ms idle).</summary>
    public int RecommendedSampleIntervalMs(long? nowTicks = null)
    {
        long now = nowTicks ?? _clock.NowUptimeNs;
        long? lastChange;
        long? lastVoice;
        lock (_lock)
        {
            lastChange = _lastSceneChangeTicks;
            lastVoice = _lastVoiceActivityTicks;
        }
        long? changeAge = lastChange.HasValue && now >= lastChange.Value ? now - lastChange.Value : null;
        long? voiceAge = lastVoice.HasValue && now >= lastVoice.Value ? now - lastVoice.Value : null;
        if ((changeAge.HasValue && changeAge.Value < 4_000_000_000L)
            || (voiceAge.HasValue && voiceAge.Value < 5_000_000_000L))
        {
            return 110;
        }
        if ((changeAge.HasValue && changeAge.Value < 15_000_000_000L)
            || (voiceAge.HasValue && voiceAge.Value < 15_000_000_000L))
        {
            return 280;
        }
        return 650;
    }

    /// <summary>
    /// Immediately purges and zeroes all buffered keyframes in RAM, increments <see cref="CurrentGeneration"/>,
    /// and synchronously purges buffered PCM16 audio via <see cref="IAudioCaptureAndGuard.PurgeBufferedAudio"/>.
    /// </summary>
    public void Reset()
    {
        lock (_lock)
        {
            for (int i = 0; i < _scenes.Count; i++)
            {
                WipeSlice(_scenes[i]);
            }
            _scenes.Clear();
            _generation++;
            _lastSceneChangeTicks = null;
            _lastVoiceActivityTicks = null;
        }
        _audioGuard?.PurgeBufferedAudio();
    }

    /// <summary>Resolves the active window surface recorded at <paramref name="ticks"/>, if available.</summary>
    public (int ProcessId, long WindowId, string AppId)? SurfaceAt(long ticks)
    {
        SceneSlice[] snapshot;
        lock (_lock)
        {
            snapshot = _scenes.ToArray();
        }
        for (int i = snapshot.Length - 1; i >= 0; i--)
        {
            var s = snapshot[i];
            bool startOk = s.StartTicks <= SaturatingAdd(ticks, DefaultOnsetToleranceNs);
            bool endOk = ticks <= SaturatingAdd(s.EndTicks, DefaultOnsetToleranceNs);
            if (startOk && endOk && s.ProcessId > 0 && s.WindowId != 0 && !string.IsNullOrEmpty(s.AppId))
            {
                return (s.ProcessId, s.WindowId, s.AppId);
            }
        }
        long fallbackLimit = SaturatingAdd(ticks, DefaultFallbackToleranceNs);
        for (int i = snapshot.Length - 1; i >= 0; i--)
        {
            var s = snapshot[i];
            if (s.StartTicks <= fallbackLimit && s.ProcessId > 0 && s.WindowId != 0 && !string.IsNullOrEmpty(s.AppId))
            {
                return (s.ProcessId, s.WindowId, s.AppId);
            }
        }
        return null;
    }

    /// <summary>
    /// Evaluates an observation frame, triggering an immediate privacy purge on protected/password/payment/confirm
    /// windows and encoding compact JPEGs strictly outside the lock.
    /// </summary>
    public bool RecordObservation(
        Observation observation,
        IImageCodecAndOcr codec,
        long? ticks = null,
        ulong? expectedGeneration = null,
        Func<bool>? isCancelled = null)
    {
        ArgumentNullException.ThrowIfNull(observation);
        ArgumentNullException.ThrowIfNull(codec);
        if (observation.IsIsolatedUnderlay)
        {
            return false;
        }
        return RecordSample(
            observation.ProcessId,
            observation.WindowId,
            observation.BundleOrAppId,
            observation.Accessibility.WindowTitle,
            observation.Picture.SampleLuma,
            observation.Picture,
            codec,
            ticks ?? _clock.NowUptimeNs,
            isSecure: observation.Accessibility.Secure || observation.Accessibility.FocusedRole.IsProtectedInput(),
            limitedSharing: observation.LimitedSharing || observation.Picture.IsBlankOrProtected,
            expectedGeneration,
            isCancelled);
    }

    /// <summary>Evaluates a live frame sample with JPEG compression executed outside the lock.</summary>
    public bool RecordSample(
        int pid,
        long windowId,
        string appId,
        string windowTitle,
        byte[] luma,
        PictureFrame picture,
        IImageCodecAndOcr codec,
        long? ticks = null,
        bool isSecure = false,
        bool limitedSharing = false,
        ulong? expectedGeneration = null,
        Func<bool>? isCancelled = null)
    {
        ArgumentNullException.ThrowIfNull(luma);
        ArgumentNullException.ThrowIfNull(picture);
        ArgumentNullException.ThrowIfNull(codec);
        if (isCancelled?.Invoke() == true)
        {
            return false;
        }
        var gate = CheckPrivacyGate(appId, windowTitle, isSecure, limitedSharing);
        if (gate.Blocked)
        {
            if (gate.PurgeAll) Reset();
            return false;
        }
        if (pid <= 0 || windowId == 0 || luma.Length == 0)
        {
            return false;
        }

        long ts = ticks ?? _clock.NowUptimeNs;
        SamplePlan plan;
        ulong capturedGen = 0;
        ulong refreshSliceId = 0;

        lock (_lock)
        {
            if (expectedGeneration.HasValue && _generation != expectedGeneration.Value)
            {
                return false;
            }
            if (isCancelled?.Invoke() == true)
            {
                return false;
            }
            if (_scenes.Count == 0)
            {
                plan = SamplePlan.EncodeNew;
                capturedGen = _generation;
            }
            else
            {
                var last = _scenes[^1];
                bool sameSurface = SameSurface(last.ProcessId, last.WindowId, last.AppId, pid, windowId, appId);
                if (sameSurface && ts < last.StartTicks)
                {
                    return false;
                }
                double delta = sameSurface ? CoreFfiClient.Delta(last.ReferenceLuma, luma) : 1.0;
                if (!sameSurface || delta >= SceneChangeThreshold)
                {
                    plan = SamplePlan.EncodeNew;
                    capturedGen = _generation;
                }
                else if (last.FrameCount == 1)
                {
                    plan = SamplePlan.RefreshSecond;
                    capturedGen = _generation;
                    refreshSliceId = last.Id;
                }
                else
                {
                    last.EndTicks = Math.Max(last.EndTicks, ts);
                    CryptographicOperations.ZeroMemory(last.LastLuma);
                    last.LastLuma = (byte[])luma.Clone();
                    last.FrameCount++;
                    return false;
                }
            }
        }

        if (isCancelled?.Invoke() == true)
        {
            return false;
        }

        byte[] jpeg = codec.EncodeJpeg(picture, CompactMaxEdge, CompactQuality);
        if (jpeg.Length == 0)
        {
            return false;
        }

        if (plan == SamplePlan.EncodeNew)
        {
            return CommitPreEncoded(pid, windowId, appId, windowTitle, luma, jpeg, ts, isSecure, limitedSharing, capturedGen, isCancelled);
        }

        var postGate = CheckPrivacyGate(appId, windowTitle, isSecure, limitedSharing);
        if (postGate.Blocked)
        {
            CryptographicOperations.ZeroMemory(jpeg);
            if (postGate.PurgeAll) Reset();
            return false;
        }

        lock (_lock)
        {
            if (isCancelled?.Invoke() == true
                || _generation != capturedGen
                || _isScreenLocked()
                || _isSecureInput()
                || _scenes.Count == 0)
            {
                CryptographicOperations.ZeroMemory(jpeg);
                return false;
            }
            var last = _scenes[^1];
            if (last.Id != refreshSliceId || last.FrameCount != 1 || ts < last.StartTicks)
            {
                CryptographicOperations.ZeroMemory(jpeg);
                return false;
            }
            CryptographicOperations.ZeroMemory(last.JpegData);
            CryptographicOperations.ZeroMemory(last.ReferenceLuma);
            CryptographicOperations.ZeroMemory(last.LastLuma);
            last.EndTicks = Math.Max(last.EndTicks, ts);
            last.ReferenceLuma = (byte[])luma.Clone();
            last.LastLuma = (byte[])luma.Clone();
            last.JpegData = jpeg;
            last.FrameCount = 2;
            EnforceCapsLocked();
            return false;
        }
    }

    /// <summary>Pre-encoded ingestion path for deterministic tests and pre-compressed frames.</summary>
    public bool RecordPreEncodedSample(
        int pid,
        long windowId,
        string appId,
        string windowTitle,
        byte[] luma,
        byte[] jpegData,
        long ticks,
        bool isSecure = false,
        bool limitedSharing = false,
        ulong? expectedGeneration = null)
    {
        ArgumentNullException.ThrowIfNull(luma);
        ArgumentNullException.ThrowIfNull(jpegData);
        var gate = CheckPrivacyGate(appId, windowTitle, isSecure, limitedSharing);
        if (gate.Blocked)
        {
            if (gate.PurgeAll) Reset();
            return false;
        }
        if (pid <= 0 || windowId == 0 || luma.Length == 0 || jpegData.Length == 0)
        {
            return false;
        }
        return CommitPreEncoded(pid, windowId, appId, windowTitle, luma, (byte[])jpegData.Clone(), ticks, isSecure, limitedSharing, expectedGeneration, null);
    }

    /// <summary>
    /// Builds a 5-frame temporal keyframe recall window (<c>[-2, -1, ★0, +1, +2]</c>) aligned on
    /// <paramref name="pending"/>.<see cref="PendingVoiceWindow.OnsetTicks"/>. Returns <c>null</c>
    /// on static screens, expired windows, app switches, or privacy-protected surfaces.
    /// </summary>
    public TemporalKeyframeWindow? BuildWindow(
        PendingVoiceWindow pending,
        Observation currentFrame,
        long? lastNonWaitActionTicks,
        long? nowTicks = null,
        int maxRadius = 2)
    {
        ArgumentNullException.ThrowIfNull(pending);
        ArgumentNullException.ThrowIfNull(currentFrame);

        var gate = CheckPrivacyGate(
            currentFrame.BundleOrAppId,
            currentFrame.Accessibility.WindowTitle,
            currentFrame.Accessibility.Secure || currentFrame.Accessibility.FocusedRole.IsProtectedInput(),
            currentFrame.LimitedSharing || currentFrame.Picture.IsBlankOrProtected);
        if (gate.Blocked)
        {
            if (gate.PurgeAll) Reset();
            return null;
        }

        long now = nowTicks ?? _clock.NowUptimeNs;
        if (pending.IsExpired(now) || currentFrame.IsIsolatedUnderlay)
        {
            return null;
        }
        if (pending.ProcessId <= 0 || pending.WindowId == 0 || string.IsNullOrEmpty(pending.AppId)
            || currentFrame.ProcessId != pending.ProcessId
            || currentFrame.WindowId != pending.WindowId
            || !string.Equals(currentFrame.BundleOrAppId, pending.AppId, StringComparison.Ordinal))
        {
            return null;
        }

        // Snapshot metadata and clone buffers strictly inside _lock so concurrent Reset/ZeroMemory cannot race.
        ulong capturedGen;
        List<(long StartTicks, long EndTicks, byte[] ReferenceLuma, byte[] JpegCopy)> surfaceScenes;
        lock (_lock)
        {
            if (_scenes.Count == 0 || _isScreenLocked() || _isSecureInput())
            {
                return null;
            }
            capturedGen = _generation;
            surfaceScenes = [];
            for (int i = 0; i < _scenes.Count; i++)
            {
                var s = _scenes[i];
                if (SameSurface(s.ProcessId, s.WindowId, s.AppId, currentFrame.ProcessId, currentFrame.WindowId, currentFrame.BundleOrAppId))
                {
                    surfaceScenes.Add((s.StartTicks, s.EndTicks, (byte[])s.ReferenceLuma.Clone(), (byte[])s.JpegData.Clone()));
                }
            }
        }
        if (surfaceScenes.Count == 0)
        {
            return null;
        }

        (long StartTicks, long EndTicks, byte[] ReferenceLuma, byte[] JpegCopy)? droppedTail = null;
        if (currentFrame.Picture.SampleLuma.Length > 0
            && CoreFfiClient.Delta(surfaceScenes[^1].ReferenceLuma, currentFrame.Picture.SampleLuma) < SceneChangeThreshold)
        {
            droppedTail = surfaceScenes[^1];
            surfaceScenes.RemoveAt(surfaceScenes.Count - 1);
            CryptographicOperations.ZeroMemory(droppedTail.Value.ReferenceLuma);
            CryptographicOperations.ZeroMemory(droppedTail.Value.JpegCopy);
        }
        if (surfaceScenes.Count == 0)
        {
            return null;
        }

        long lookbackFloor = pending.OnsetTicks > LookbackNs ? pending.OnsetTicks - LookbackNs : 0;
        long? graceEnd = lastNonWaitActionTicks.HasValue ? SaturatingAdd(lastNonWaitActionTicks.Value, PostActionGraceNs) : null;
        var pastScenes = new List<(long StartTicks, long EndTicks, byte[] JpegCopy)>(surfaceScenes.Count);
        for (int i = 0; i < surfaceScenes.Count; i++)
        {
            var s = surfaceScenes[i];
            CryptographicOperations.ZeroMemory(s.ReferenceLuma);
            bool excluded = s.EndTicks < lookbackFloor
                || (lastNonWaitActionTicks.HasValue && graceEnd.HasValue
                    && (s.StartTicks <= lastNonWaitActionTicks.Value || s.EndTicks <= graceEnd.Value));
            if (excluded)
            {
                CryptographicOperations.ZeroMemory(s.JpegCopy);
            }
            else
            {
                pastScenes.Add((s.StartTicks, s.EndTicks, s.JpegCopy));
            }
        }

        void WipePast(List<(long StartTicks, long EndTicks, byte[] JpegCopy)> items, int keepLo = -1, int keepHi = -1)
        {
            for (int i = 0; i < items.Count; i++)
            {
                if (i < keepLo || i > keepHi)
                {
                    CryptographicOperations.ZeroMemory(items[i].JpegCopy);
                }
            }
        }
        if (pastScenes.Count == 0)
        {
            return null;
        }

        long onset = pending.OnsetTicks;
        int anchorIdx;
        bool onsetOnLive;
        if (droppedTail is not null && onset >= droppedTail.Value.StartTicks)
        {
            anchorIdx = pastScenes.Count;
            onsetOnLive = true;
        }
        else
        {
            onsetOnLive = false;
            int found = -1;
            for (int i = 0; i < pastScenes.Count; i++)
            {
                var s = pastScenes[i];
                bool upperOk = i == pastScenes.Count - 1 ? onset <= s.EndTicks : onset < s.EndTicks;
                if (s.StartTicks <= onset && upperOk)
                {
                    found = i;
                    break;
                }
            }
            if (found < 0)
            {
                long bestDist = long.MaxValue;
                for (int i = 0; i < pastScenes.Count; i++)
                {
                    var s = pastScenes[i];
                    long dist = onset < s.StartTicks ? s.StartTicks - onset : (onset > s.EndTicks ? onset - s.EndTicks : 0);
                    if (dist <= DefaultOnsetToleranceNs && dist <= bestDist)
                    {
                        bestDist = dist;
                        found = i;
                    }
                }
            }
            if (found < 0)
            {
                long fallback = SaturatingAdd(onset, DefaultFallbackToleranceNs);
                for (int i = pastScenes.Count - 1; i >= 0; i--)
                {
                    if (pastScenes[i].StartTicks <= fallback)
                    {
                        found = i;
                        break;
                    }
                }
            }
            if (found < 0)
            {
                WipePast(pastScenes);
                return null;
            }
            anchorIdx = found;
        }

        int radius = Math.Clamp(maxRadius, 0, 2); // Hard 5-frame cap: [-2, -1, 0, +1, +2].
        int lo = Math.Max(0, anchorIdx - radius);
        int hi = Math.Min(pastScenes.Count - 1, anchorIdx + radius);
        if (lo > hi)
        {
            WipePast(pastScenes);
            return null;
        }

        WipePast(pastScenes, lo, hi);
        var labels = new List<string>(hi - lo + 1);
        var images = new List<byte[]>(hi - lo + 1);
        var offsets = new List<int>(hi - lo + 1);
        for (int i = lo; i <= hi; i++)
        {
            var sc = pastScenes[i];
            int rel = i - anchorIdx;
            string span = FormatRelativeSpan(sc.StartTicks, sc.EndTicks, onset);
            string label = rel switch
            {
                0 => $"【时间轴回溯 · ★ 偏移 0（用户开口瞬间，{span}）】",
                -1 => $"【时间轴回溯 · 偏移 -1（上一画面，{span}）】",
                1 => $"【时间轴回溯 · 偏移 +1（下一画面，{span}）】",
                _ => $"【时间轴回溯 · 偏移 {(rel > 0 ? "+" : string.Empty)}{rel}（{span}）】",
            };
            labels.Add(label);
            images.Add(sc.JpegCopy);
            offsets.Add(rel);
        }

        // Re-check generation before returning; wipe cloned JPEGs if a privacy purge or Reset occurred concurrently.
        lock (_lock)
        {
            if (_generation != capturedGen || _isScreenLocked() || _isSecureInput())
            {
                for (int i = 0; i < images.Count; i++)
                {
                    CryptographicOperations.ZeroMemory(images[i]);
                }
                return null;
            }
        }

        string safeUtterance = PromptSanitizer.SanitizeSingleLine(pending.Utterance, 160);
        var legendParts = offsets.Select(rel => rel switch
        {
            0 => "★0=开口瞬间",
            -1 => "-1=上一画面",
            1 => "+1=下一画面",
            _ => rel > 0 ? $"+{rel}" : rel.ToString(CultureInfo.InvariantCulture),
        }).ToList();
        if (onsetOnLive)
        {
            legendParts.Add("★0=当前最新画面");
        }
        string header = $"【开口瞬间时间轴关键帧回溯】针对用户语音「{safeUtterance}」，系统已按声学开口时刻对齐并去重附带 {images.Count} 张历史变化画面（{string.Join(" / ", legendParts)}）。若用户提及「这个/那个/刚才那个/上一个/下一个/前面第二个」等时序指代，请直接对照下方时间轴图片与当前最新画面精准匹配目标。";
        return new TemporalKeyframeWindow(header, labels, images, onsetOnLive ? -1 : anchorIdx - lo, offsets, pastScenes.Count);
    }

    private bool CommitPreEncoded(
        int pid,
        long windowId,
        string appId,
        string windowTitle,
        byte[] luma,
        byte[] jpegData,
        long ticks,
        bool isSecure,
        bool limitedSharing,
        ulong? expectedGeneration,
        Func<bool>? isCancelled)
    {
        var gate = CheckPrivacyGate(appId, windowTitle, isSecure, limitedSharing);
        if (gate.Blocked)
        {
            CryptographicOperations.ZeroMemory(jpegData);
            if (gate.PurgeAll) Reset();
            return false;
        }

        bool shouldPurge = false;
        bool committed = false;
        lock (_lock)
        {
            var innerGate = CheckPrivacyGate(appId, windowTitle, isSecure, limitedSharing);
            if (innerGate.Blocked)
            {
                CryptographicOperations.ZeroMemory(jpegData);
                shouldPurge = innerGate.PurgeAll;
            }
            else if (isCancelled?.Invoke() != true
                     && (!expectedGeneration.HasValue || _generation == expectedGeneration.Value))
            {
                int newSliceBytes = jpegData.Length + luma.Length * 2;
                if (newSliceBytes > MaxMemoryBytes)
                {
                    CryptographicOperations.ZeroMemory(jpegData);
                }
                else
                {
                    if (_scenes.Count > 0)
                    {
                        var last = _scenes[^1];
                        bool sameSurface = SameSurface(last.ProcessId, last.WindowId, last.AppId, pid, windowId, appId);
                        if (sameSurface && ticks < last.StartTicks)
                        {
                            CryptographicOperations.ZeroMemory(jpegData);
                            return false;
                        }
                        double delta = sameSurface ? CoreFfiClient.Delta(last.ReferenceLuma, luma) : 1.0;
                        if (sameSurface && delta < SceneChangeThreshold)
                        {
                            last.EndTicks = Math.Max(last.EndTicks, ticks);
                            CryptographicOperations.ZeroMemory(last.LastLuma);
                            last.LastLuma = (byte[])luma.Clone();
                            last.FrameCount++;
                            if (last.FrameCount == 2)
                            {
                                CryptographicOperations.ZeroMemory(last.JpegData);
                                CryptographicOperations.ZeroMemory(last.ReferenceLuma);
                                last.JpegData = jpegData;
                                last.ReferenceLuma = (byte[])luma.Clone();
                                EnforceCapsLocked();
                            }
                            else
                            {
                                CryptographicOperations.ZeroMemory(jpegData);
                            }
                            return false;
                        }
                        if (sameSurface)
                        {
                            last.EndTicks = Math.Max(last.EndTicks, ticks);
                        }
                    }

                    string cleanApp = SecretRedactor.Redact(TextRedaction.Trimmed(appId));
                    var slice = new SceneSlice(_nextId++, pid, windowId, cleanApp, ticks, ticks, (byte[])luma.Clone(), (byte[])luma.Clone(), jpegData, 1);
                    _scenes.Add(slice);
                    _lastSceneChangeTicks = ticks;
                    EnforceCapsLocked();
                    committed = true;
                }
            }
            else
            {
                CryptographicOperations.ZeroMemory(jpegData);
            }
        }

        if (shouldPurge)
        {
            Reset();
        }
        return committed;
    }

    private (bool Blocked, bool PurgeAll) CheckPrivacyGate(string appId, string windowTitle, bool isSecure, bool limitedSharing)
    {
        if (_isScreenLocked() || _isSecureInput() || IsSensitivePrivacySurface(appId, windowTitle))
        {
            return (true, true);
        }
        if (isSecure || limitedSharing || string.IsNullOrWhiteSpace(appId))
        {
            return (true, isSecure);
        }
        return (false, false);
    }

    private bool IsSensitivePrivacySurface(string appId, string windowTitle)
    {
        string cleanApp = DestructiveGuard.StripEvasionChars(appId ?? string.Empty);
        string cleanTitle = DestructiveGuard.StripEvasionChars(windowTitle ?? string.Empty);
        if (_platformPolicy is not null)
        {
            if (_platformPolicy.IsCredentialVaultApp(cleanApp)
                || _platformPolicy.IsProtectedApp(cleanApp)
                || _platformPolicy.ContainsSensitiveSubstring(cleanTitle))
            {
                return true;
            }
        }

        string lowerApp = TextRedaction.Trimmed(cleanApp).ToLowerInvariant();
        foreach (string token in SensitiveAppSubstrings)
        {
            if (lowerApp.Contains(token, StringComparison.Ordinal))
            {
                return true;
            }
        }

        string lowerTitle = TextRedaction.Trimmed(cleanTitle).ToLowerInvariant();
        foreach (string token in SensitiveTitleSubstrings)
        {
            if (lowerTitle.Contains(token, StringComparison.Ordinal))
            {
                return true;
            }
        }
        return false;
    }

    private void EnforceCapsLocked()
    {
        while (_scenes.Count > MaxScenes || (_scenes.Count > 0 && EstimatedMemoryBytesLocked() > MaxMemoryBytes))
        {
            WipeSlice(_scenes[0]);
            _scenes.RemoveAt(0);
        }
    }

    private int EstimatedMemoryBytesLocked()
    {
        int total = 0;
        for (int i = 0; i < _scenes.Count; i++)
        {
            var s = _scenes[i];
            total += s.JpegData.Length + s.ReferenceLuma.Length + s.LastLuma.Length;
        }
        return total;
    }

    private static void WipeSlice(SceneSlice slice)
    {
        CryptographicOperations.ZeroMemory(slice.JpegData);
        CryptographicOperations.ZeroMemory(slice.ReferenceLuma);
        CryptographicOperations.ZeroMemory(slice.LastLuma);
    }

    private static bool SameSurface(int pidA, long winA, string appA, int pidB, long winB, string appB) =>
        pidA > 0 && pidB > 0 && pidA == pidB
        && winA != 0 && winB != 0 && winA == winB
        && !string.IsNullOrEmpty(appA) && string.Equals(appA, appB, StringComparison.Ordinal);

    private static long SaturatingAdd(long a, long b)
    {
        if (b > 0 && a > long.MaxValue - b) return long.MaxValue;
        return a + b;
    }

    private static string FormatRelativeSpan(long startTicks, long endTicks, long onsetTicks)
    {
        static string SignedSec(long t, long onset)
        {
            double sec = (t >= onset ? (double)(t - onset) : -(double)(onset - t)) / 1_000_000_000.0;
            if (Math.Abs(sec) < 0.05) return "0.0s";
            return sec > 0
                ? string.Create(CultureInfo.InvariantCulture, $"+{sec:F1}s")
                : string.Create(CultureInfo.InvariantCulture, $"{sec:F1}s");
        }
        return $"{SignedSec(startTicks, onsetTicks)}..{SignedSec(endTicks, onsetTicks)}";
    }

    private enum SamplePlan { EncodeNew, RefreshSecond }

    private sealed class SceneSlice(
        ulong id,
        int pid,
        long windowId,
        string appId,
        long startTicks,
        long endTicks,
        byte[] referenceLuma,
        byte[] lastLuma,
        byte[] jpegData,
        int frameCount)
    {
        public ulong Id { get; } = id;
        public int ProcessId { get; } = pid;
        public long WindowId { get; } = windowId;
        public string AppId { get; } = appId;
        public long StartTicks { get; } = startTicks;
        public long EndTicks { get; set; } = endTicks;
        public byte[] ReferenceLuma { get; set; } = referenceLuma;
        public byte[] LastLuma { get; set; } = lastLuma;
        public byte[] JpegData { get; set; } = jpegData;
        public int FrameCount { get; set; } = frameCount;
    }
}
