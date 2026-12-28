using AirCue.Core.Domain;

namespace AirCue.Core.Interfaces;

/// <summary>Reason why microphone audio intake is currently suppressed.</summary>
public enum AudioIntakeSuppressionReason
{
    /// <summary>Audio intake is permitted.</summary>
    None,
    /// <summary>Suppressed because the screen is locked or a secure desktop is active.</summary>
    ScreenLocked,
    /// <summary>Suppressed during the 1.25s idle physical-typing holdoff window.</summary>
    PhysicalTyping,
}

/// <summary>
/// Callback receiving even-byte mono PCM16 audio frames and monotonic capture uptime.
/// </summary>
/// <param name="pcm16Bytes">PCM16 little-endian audio bytes (always guaranteed even length).</param>
/// <param name="sampleRateHz">Sample rate in Hertz (typically 16000).</param>
/// <param name="uptimeNs">Monotonic capture timestamp in nanoseconds.</param>
public delegate void Pcm16FrameCallback(ReadOnlySpan<byte> pcm16Bytes, int sampleRateHz, long uptimeNs);

/// <summary>
/// OS abstraction #7: WASAPI shared-mode microphone capture with an even-byte PCM16 resampler,
/// mic privacy status, Bluetooth HFP degradation warning, cloud WS ASR / optional Sherpa-ONNX
/// (SHA-256 weight-pinned) hook, 1.25s physical-tap &amp; secure-desktop intake guard,
/// and synchronous buffer purge hook called by <c>VoiceOnsetTimeline.reset()</c>.
/// </summary>
public interface IAudioCaptureAndGuard
{
    /// <summary>Default physical typing holdoff window (1.25 seconds).</summary>
    public const double DefaultTypingHoldoffSeconds = 1.25;

    /// <summary>True when microphone capture is actively running.</summary>
    bool IsCapturing { get; }

    /// <summary>Active output PCM16 sample rate in Hertz.</summary>
    int SampleRateHz { get; }

    /// <summary>Raised when suppression state changes (e.g. lock screen or typing guard).</summary>
    event Action<AudioIntakeSuppressionReason>? SuppressionChanged;

    /// <summary>Queries microphone permission, mute status, and Bluetooth HFP degradation warnings.</summary>
    Task<MicPrivacyStatus> GetMicPrivacyStatusAsync(CancellationToken ct = default);

    /// <summary>
    /// Evaluates whether incoming audio should be suppressed right now.
    /// Never suppresses active speech solely for physical typing so urgent barge-in works.
    /// </summary>
    AudioIntakeSuppressionReason EvaluateSuppression(bool speechActive);

    /// <summary>Starts shared-mode capture delivering guaranteed even-byte PCM16 frames.</summary>
    Task StartCaptureAsync(
        int targetSampleRateHz,
        Pcm16FrameCallback onFrame,
        CancellationToken ct = default);

    /// <summary>Stops microphone capture cleanly.</summary>
    Task StopCaptureAsync(CancellationToken ct = default);

    /// <summary>
    /// Synchronously purges all buffered PCM16 samples and resampler tail bytes.
    /// Invoked by <c>VoiceOnsetTimeline.reset()</c> and on screen lock transitions.
    /// </summary>
    void PurgeBufferedAudio();

    /// <summary>
    /// Optional metadata for locally pinned ASR model weights (e.g. Sherpa-ONNX) with expected SHA-256 digest.
    /// </summary>
    bool TryGetPinnedLocalAsrModel(out string? modelPath, out string? expectedSha256Hex);
}
