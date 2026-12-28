using System.Runtime.CompilerServices;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Core.Live;

namespace AirCue.Core.Engine;

/// <summary>
/// Compact immutable tracker frame in virtual-screen coordinates.
/// Row 0 corresponds to <c>FrameBoundsPx.MinY</c>.
/// Stores normalized grayscale luminance in <see cref="Luma"/> and, when created via
/// <see cref="From(PictureFrame, ScreenRect)"/>, optional packed RGB bytes for color+edge matching.
/// </summary>
public readonly record struct TrackerFrame(
    int Width,
    int Height,
    byte[] Luma,
    ScreenRect FrameBoundsPx,
    long CapturedUptimeNs)
{
    /// <summary>Minimum supported tracker frame width or height in pixels.</summary>
    public const int MinDimension = 16;

    private readonly byte[]? _colorRgb = null;

    private TrackerFrame(
        int width,
        int height,
        byte[] luma,
        ScreenRect frameBoundsPx,
        long capturedUptimeNs,
        byte[]? colorRgb)
        : this(width, height, luma, frameBoundsPx, capturedUptimeNs)
    {
        _colorRgb = colorRgb;
    }

    /// <summary>True when dimensions, pixel buffers, and screen bounds are valid and finite.</summary>
    public bool IsValidBuffer =>
        Width >= MinDimension
        && Height >= MinDimension
        && Luma is not null
        && Luma.LongLength == (long)Width * Height
        && (_colorRgb is null || _colorRgb.LongLength == (long)Width * Height * 3L)
        && !FrameBoundsPx.IsEmpty
        && double.IsFinite(FrameBoundsPx.X)
        && double.IsFinite(FrameBoundsPx.Y)
        && double.IsFinite(FrameBoundsPx.Width)
        && double.IsFinite(FrameBoundsPx.Height);

    /// <summary>Total managed pixel bytes retained by this frame.</summary>
    internal long ByteCount =>
        (Luma?.LongLength ?? 0L) + (_colorRgb?.LongLength ?? 0L);

    /// <summary>True when full 3-channel RGB data is available.</summary>
    internal bool HasRgb => _colorRgb is not null;

    /// <summary>Returns the packed 3-channel RGB array when available, otherwise <c>null</c>.</summary>
    internal byte[]? ColorRgb => _colorRgb;

    /// <summary>Monotonic capture timestamp converted to seconds.</summary>
    internal double TimestampSeconds => CapturedUptimeNs / 1_000_000_000.0;

    /// <summary>
    /// Builds a <see cref="TrackerFrame"/> from a raw <see cref="PictureFrame"/> supporting
    /// both <c>"BGRA8"</c> (WGC) and <c>"RGBA8"</c> (synthetic/test) pixel orders.
    /// Returns <c>null</c> on blank/protected, undersized, invalid-bounds, truncated, or unsupported frames.
    /// </summary>
    public static TrackerFrame? From(PictureFrame frame, ScreenRect frameBoundsPx)
    {
        if (frame is null
            || frame.IsBlankOrProtected
            || frame.Width < MinDimension
            || frame.Height < MinDimension
            || frameBoundsPx.IsEmpty
            || !double.IsFinite(frameBoundsPx.X)
            || !double.IsFinite(frameBoundsPx.Y)
            || !double.IsFinite(frameBoundsPx.Width)
            || !double.IsFinite(frameBoundsPx.Height))
        {
            return null;
        }

        bool isBgra = string.Equals(frame.PixelFormat, "BGRA8", StringComparison.OrdinalIgnoreCase);
        bool isRgba = !isBgra && string.Equals(frame.PixelFormat, "RGBA8", StringComparison.OrdinalIgnoreCase);
        if (!isBgra && !isRgba)
        {
            return null;
        }

        long pixelCountLong = (long)frame.Width * frame.Height;
        if (pixelCountLong <= 0 || pixelCountLong > int.MaxValue / 4)
        {
            return null;
        }

        long expectedBytes = pixelCountLong * 4L;
        if (frame.PixelData.IsEmpty || frame.PixelData.Length < expectedBytes)
        {
            return null;
        }

        int pixelCount = (int)pixelCountLong;
        byte[] luma = new byte[pixelCount];
        byte[] rgb = new byte[pixelCount * 3];
        ReadOnlySpan<byte> src = frame.PixelData.Span;

        if (isBgra)
        {
            for (int p = 0; p < pixelCount; p++)
            {
                int si = p * 4;
                int ri = p * 3;
                byte b = src[si];
                byte g = src[si + 1];
                byte r = src[si + 2];
                luma[p] = (byte)((r * 77 + g * 150 + b * 29) >> 8);
                rgb[ri] = r;
                rgb[ri + 1] = g;
                rgb[ri + 2] = b;
            }
        }
        else
        {
            for (int p = 0; p < pixelCount; p++)
            {
                int si = p * 4;
                int ri = p * 3;
                byte r = src[si];
                byte g = src[si + 1];
                byte b = src[si + 2];
                luma[p] = (byte)((r * 77 + g * 150 + b * 29) >> 8);
                rgb[ri] = r;
                rgb[ri + 1] = g;
                rgb[ri + 2] = b;
            }
        }

        return new TrackerFrame(
            frame.Width,
            frame.Height,
            luma,
            frameBoundsPx,
            frame.CapturedUptimeNs,
            rgb);
    }

    internal static TrackerFrame CreateInternal(
        int width,
        int height,
        byte[] luma,
        ScreenRect frameBoundsPx,
        long capturedUptimeNs,
        byte[]? colorRgb) =>
        new(width, height, luma, frameBoundsPx, capturedUptimeNs, colorRgb);

    internal bool SameGeometry(TrackerFrame other) =>
        Width == other.Width
        && Height == other.Height
        && FrameBoundsPx.CloseTo(other.FrameBoundsPx, 1.0);

    internal ScreenPoint GlobalToTracker(ScreenPoint point)
    {
        double sx = Width / Math.Max(1.0, FrameBoundsPx.Width);
        double sy = Height / Math.Max(1.0, FrameBoundsPx.Height);
        return new ScreenPoint(
            (point.X - FrameBoundsPx.MinX) * sx,
            (point.Y - FrameBoundsPx.MinY) * sy);
    }

    internal ScreenPoint TrackerToGlobal(ScreenPoint point)
    {
        double sx = FrameBoundsPx.Width / Math.Max(1.0, Width);
        double sy = FrameBoundsPx.Height / Math.Max(1.0, Height);
        return new ScreenPoint(
            FrameBoundsPx.MinX + point.X * sx,
            FrameBoundsPx.MinY + point.Y * sy);
    }

    internal ScreenSize GlobalSizeToTracker(ScreenSize size)
    {
        double sx = Width / Math.Max(1.0, FrameBoundsPx.Width);
        double sy = Height / Math.Max(1.0, FrameBoundsPx.Height);
        return new ScreenSize(Math.Abs(size.Width) * sx, Math.Abs(size.Height) * sy);
    }

    internal ScreenPoint TrackerVelocityToGlobal(ScreenPoint velocity)
    {
        double sx = FrameBoundsPx.Width / Math.Max(1.0, Width);
        double sy = FrameBoundsPx.Height / Math.Max(1.0, Height);
        return new ScreenPoint(velocity.X * sx, velocity.Y * sy);
    }

    internal ScreenPoint GlobalVelocityToTracker(ScreenPoint velocity)
    {
        double sx = Width / Math.Max(1.0, FrameBoundsPx.Width);
        double sy = Height / Math.Max(1.0, FrameBoundsPx.Height);
        return new ScreenPoint(velocity.X * sx, velocity.Y * sy);
    }
}

/// <summary>
/// Thread-safe lazy frame ring buffer for temporal catch-up between a reference frame
/// and live video frames. Retains 0 bytes and rejects pushes whenever disarmed.
/// </summary>
public sealed class TargetFrameBuffer
{
    /// <summary>Maximum number of frames retained while armed.</summary>
    public const int MaxFrames = 60;

    /// <summary>Maximum retained memory in bytes while armed (64 MiB).</summary>
    public const long MaxBytes = 64L * 1024L * 1024L;

    /// <summary>Maximum frame age in seconds relative to the newest buffered frame.</summary>
    public const double MaxAgeSeconds = 4.0;

    private static readonly long MaxAgeNs = (long)(MaxAgeSeconds * 1_000_000_000.0);

    private readonly object _lock = new();
    private readonly List<TrackerFrame> _frames = [];
    private bool _armed;
    private long _totalBytes;

    /// <summary>True while the buffer is armed and accepting frames.</summary>
    public bool IsArmed
    {
        get { lock (_lock) return _armed; }
    }

    /// <summary>Number of currently buffered frames (always 0 while disarmed).</summary>
    public int Count
    {
        get { lock (_lock) return _frames.Count; }
    }

    /// <summary>Total pixel bytes currently retained (always 0 while disarmed).</summary>
    public long TotalBytes
    {
        get { lock (_lock) return _totalBytes; }
    }

    internal TrackerFrame? LatestFrame
    {
        get { lock (_lock) return _frames.Count > 0 ? _frames[^1] : null; }
    }

    /// <summary>Arms the buffer to accept incoming frames.</summary>
    public void Arm()
    {
        lock (_lock)
        {
            _armed = true;
        }
    }

    /// <summary>Disarms the buffer and immediately releases 100% of retained frame storage.</summary>
    public void Disarm()
    {
        lock (_lock)
        {
            _frames.Clear();
            _frames.TrimExcess();
            _totalBytes = 0;
            _armed = false;
        }
    }

    /// <summary>Pushes <paramref name="frame"/> if armed, valid, and strictly monotonic in time.</summary>
    public bool Push(TrackerFrame frame)
    {
        if (!frame.IsValidBuffer)
        {
            return false;
        }

        long frameBytes = frame.ByteCount;
        if (frameBytes > MaxBytes)
        {
            return false;
        }

        lock (_lock)
        {
            if (!_armed)
            {
                return false;
            }

            if (_frames.Count > 0)
            {
                TrackerFrame last = _frames[^1];
                if (frame.CapturedUptimeNs <= last.CapturedUptimeNs)
                {
                    return false;
                }
                if (!last.SameGeometry(frame))
                {
                    _frames.Clear();
                    _totalBytes = 0;
                }
            }

            _frames.Add(frame);
            _totalBytes += frameBytes;

            while (_frames.Count > MaxFrames
                || (_frames.Count > 1 && _totalBytes > MaxBytes)
                || (_frames.Count > 1 && frame.CapturedUptimeNs - _frames[0].CapturedUptimeNs > MaxAgeNs))
            {
                long removedBytes = _frames[0].ByteCount;
                _frames.RemoveAt(0);
                _totalBytes = Math.Max(0L, _totalBytes - removedBytes);
            }

            return true;
        }
    }

    /// <summary>Returns an immutable snapshot copy of buffered frames in chronological order.</summary>
    public IReadOnlyList<TrackerFrame> Snapshot()
    {
        lock (_lock)
        {
            return _frames.Count == 0 ? [] : [.. _frames];
        }
    }
}

/// <summary>Public outcome of a single <see cref="AdaptiveVisualTracker.Step"/> call.</summary>
public readonly record struct TrackStepResult(
    bool Tracked,
    ScreenPoint GlobalPoint,
    ScreenPoint VelocityPtPerSec,
    double Score,
    bool Ambiguous,
    string? RejectReason);

/// <summary>
/// General-purpose, bbox-adaptive sparse color+edge visual target tracker with stratified internal
/// feature quotas, dynamic self-occlusion calibration, immutable reference template, bounded 1-shot
/// recalibration, Layer B median-9 identity AND-veto, bootstrap re-acquisition, and co-moving rigid
/// carrier expansion.
/// </summary>
public sealed class AdaptiveVisualTracker
{
    /// <summary>Maximum number of template features retained.</summary>
    public const int MaxFeatures = 128;

    /// <summary>Minimum clamped target box width in tracker pixels.</summary>
    public const int MinBoxWidth = 16;

    /// <summary>Maximum clamped target box width in tracker pixels.</summary>
    public const int MaxBoxWidth = 260;

    /// <summary>Minimum clamped target box height in tracker pixels.</summary>
    public const int MinBoxHeight = 16;

    /// <summary>Maximum clamped target box height in tracker pixels.</summary>
    public const int MaxBoxHeight = 220;

    /// <summary>Primary strong-edge gradient threshold.</summary>
    public const double StrongGradientThreshold = 28.0;

    /// <summary>Secondary subtle-edge gradient threshold.</summary>
    public const double WeakGradientThreshold = 12.0;

    /// <summary>Aperture-safe background downweight multiplier for stationary border/corner points.</summary>
    public const double BackgroundWeight = 0.15;

    /// <summary>Maximum number of half-resolution pyramid features.</summary>
    public const double HalfResThreshold = 48.0;

    /// <summary>Chord velocity smoothing window in seconds.</summary>
    public const double VelocityWindowSeconds = 0.12;

    /// <summary>Maximum clamped target speed in global points/pixels per second.</summary>
    public const double MaxVelocityPtPerSec = 2400.0;

    /// <summary>Maximum forward velocity lead projection in seconds (85 ms).</summary>
    public const double LeadTimeSeconds = 0.085;

    /// <summary>Pre-alignment search radius (pixels) prior to occlusion mask differencing.</summary>
    public const int OcclusionPreAlignPx = 10;

    /// <summary>Minimum half-size of the occlusion calibration search grid in tracker pixels.</summary>
    public const int MinOcclusionHalfSearchPx = 24;

    /// <summary>Maximum half-size of the occlusion calibration search grid in tracker pixels.</summary>
    public const int MaxOcclusionHalfSearchPx = 112;

    /// <summary>Ratio of target box max dimension used for occlusion calibration search radius.</summary>
    public const double OcclusionHalfSearchRatio = 0.78;

    /// <summary>Minimum coarse bootstrap search radius in tracker pixels.</summary>
    public const int MinBootstrapRadiusPx = 140;

    /// <summary>Ratio of target box max dimension used for coarse bootstrap search radius.</summary>
    public const double BootstrapRadiusRatio = 2.5;

    /// <summary>Consecutive weak frames allowed before declaring target loss.</summary>
    public const int ConsecutiveWeakLimit = 2;

    private const double DefaultBoxGlobalWidth = 140.0;
    private const double DefaultBoxGlobalHeight = 80.0;
    private const int MinRequiredSamples = 6;
    private const int MinOccludedRequiredSamples = 8;
    private const double WeakScoreThreshold = 0.35;
    private const double AmbiguityMargin = 0.04;
    private const double AmbiguityMinSecondPeak = 0.25;
    private const double BootstrapWeakThreshold = 0.48;
    private const double BootstrapAmbiguityMargin = 0.06;
    private const double OuterCollarWeightFactor = 0.45;
    private const double OuterCollarRatio = 0.06;
    private const int MinCollarPx = 2;
    private const int MaxCollarPx = 6;
    private const double MinCarrierDisplacementPx = 6.0;

    private struct Feature
    {
        public int Ox;
        public int Oy;
        public double Weight;
        public bool IsOuterMargin;
        public bool IsInnerRim;
        public double RInf;
        public int LR, LG, LB;
        public int RR, RG, RB;
        public int UR, UG, UB;
        public int DR, DG, DB;
        public int GxR, GxG, GxB;
        public int GyR, GyG, GyB;
        public double GradNorm;
    }

    private readonly record struct TrailSample(double TimestampSeconds, ScreenPoint Point);
    private readonly record struct PostPressIdentitySample(double CoreSim, double CoreEdge);
    private readonly record struct CoarseCandidate(int X, int Y, double RawScore, double Objective);

    internal readonly record struct StepDetail(
        double TimestampSeconds,
        ScreenPoint TrackerPoint,
        ScreenPoint GlobalPoint,
        ScreenPoint VelocityPtPerSec,
        double Score,
        double SecondPeakScore,
        double Distinctiveness,
        int UnoccludedSamples,
        int TotalSamples,
        bool Ambiguous,
        bool Weak,
        bool Lost,
        bool GeometryChanged,
        string? FailureReason)
    {
        public TrackStepResult ToPublicResult() => new(
            Tracked: !Lost && !Weak && !Ambiguous && !GeometryChanged,
            GlobalPoint: GlobalPoint,
            VelocityPtPerSec: VelocityPtPerSec,
            Score: Score,
            Ambiguous: Ambiguous,
            RejectReason: FailureReason ?? (Weak ? "weak_target" : null));
    }

    internal readonly record struct CatchUpInternalResult(
        bool Succeeded,
        int StepsReplayed,
        StepDetail? LastStep,
        string? FailureReason,
        TrackerFrame? MaxMovedFrame,
        ScreenPoint? MaxMovedPoint,
        double MaxDisplacement,
        TrackerFrame? MidFrame,
        ScreenPoint? MidPoint);

    private TrackerFrame? _referenceFrame;
    private ScreenPoint _referenceAnchorTracker;
    private ScreenSize _targetBoxTracker;
    private int _samplingStride;
    private int _tapOffset = 2;

    private readonly List<Feature> _features = [];
    private readonly List<Feature> _halfFeatures = [];
    private readonly List<TrailSample> _trail = [];
    private bool _hasVelocitySample;
    private int _occlusionRecalibrationCount;
    private int _carrierFeatureCount;
    private int _postPressSettledFrames;
    private readonly List<Feature> _postPressCoreFeatures = [];
    private readonly List<PostPressIdentitySample> _postPressHistory = [];

    private ScreenRect? _occlusionOffsetRect;
    private ScreenPoint _currentTrackerPoint;
    private ScreenPoint _velocityTrackerPxPerSec;
    private double _lastTimestampSeconds;
    private double _lastScore = 1.0;
    private double _lastSecondPeakScore;
    private double _lastDistinctiveness = 1.0;
    private int _lastUnoccludedSamples;
    private int _consecutiveWeakFrames;
    private bool _isAmbiguous;
    private bool _isLost;
    private int _stepsProcessed;

    /// <summary>Immutable reference frame captured at initialization, or <c>null</c> when uninitialized.</summary>
    internal TrackerFrame? ReferenceFrame => _referenceFrame;

    internal ScreenPoint ReferenceAnchorTracker => _referenceAnchorTracker;
    internal ScreenPoint CurrentTrackerPoint => _currentTrackerPoint;
    internal ScreenPoint CurrentGlobalPoint => _referenceFrame is TrackerFrame rf ? rf.TrackerToGlobal(_currentTrackerPoint) : ScreenPoint.Zero;
    internal ScreenPoint VelocityPtPerSec => _referenceFrame is TrackerFrame rf ? rf.TrackerVelocityToGlobal(_velocityTrackerPxPerSec) : ScreenPoint.Zero;
    internal ScreenRect? OcclusionOffsetRect => _occlusionOffsetRect;
    internal int FeatureCount => _features.Count;
    internal int CarrierFeatureCount => _carrierFeatureCount;
    internal int ConsecutiveWeakFrames => _consecutiveWeakFrames;
    internal int OcclusionRecalibrationCount => _occlusionRecalibrationCount;
    internal double LastScore => _lastScore;
    internal double LastTimestampSeconds => _lastTimestampSeconds;
    internal int StepsProcessed => _stepsProcessed;
    internal bool IsValid => _referenceFrame is { IsValidBuffer: true } && _features.Count >= MinRequiredSamples;

    /// <summary>
    /// Computes the wider coarse-pyramid bootstrap search radius:
    /// <c>min(floor(frameMaxDim / 2), max(140, round(boxMaxDim * 2.5)))</c>.
    /// </summary>
    public static int ComputeBootstrapRadiusPx(double frameMaxDim, double boxMaxDim)
    {
        if (!double.IsFinite(frameMaxDim) || frameMaxDim <= 0.0)
        {
            return 0;
        }
        int halfFrame = (int)Math.Floor(frameMaxDim) / 2;
        double safeBox = double.IsFinite(boxMaxDim) && boxMaxDim > 0.0 ? boxMaxDim : 0.0;
        int scaled = Math.Max(MinBootstrapRadiusPx, (int)Math.Round(safeBox * BootstrapRadiusRatio, MidpointRounding.AwayFromZero));
        return Math.Min(halfFrame, scaled);
    }

    /// <summary>
    /// Computes the occlusion-calibration search grid half-size:
    /// <c>max(24, min(112, round(boxMaxDim * 0.78)))</c>.
    /// </summary>
    public static int ComputeOcclusionHalfSearchPx(double boxMaxDim)
    {
        if (!double.IsFinite(boxMaxDim) || boxMaxDim <= 0.0)
        {
            return MinOcclusionHalfSearchPx;
        }
        int scaled = (int)Math.Round(boxMaxDim * OcclusionHalfSearchRatio, MidpointRounding.AwayFromZero);
        return Math.Max(MinOcclusionHalfSearchPx, Math.Min(MaxOcclusionHalfSearchPx, scaled));
    }

    /// <summary>Initializes the tracker against an immutable <paramref name="referenceFrame"/>.</summary>
    public bool Initialize(
        TrackerFrame referenceFrame,
        ScreenPoint targetGlobal,
        double? boxWidthPx = null,
        double? boxHeightPx = null) =>
        InitializeInternal(referenceFrame, targetGlobal, boxWidthPx, boxHeightPx, latestFrame: null);

    internal bool InitializeInternal(
        TrackerFrame referenceFrame,
        ScreenPoint targetGlobal,
        double? boxWidthPx,
        double? boxHeightPx,
        TrackerFrame? latestFrame)
    {
        Reset();
        if (!referenceFrame.IsValidBuffer || !targetGlobal.IsFinite)
        {
            return false;
        }

        _referenceFrame = referenceFrame;
        ScreenPoint anchorTracker = referenceFrame.GlobalToTracker(targetGlobal);
        var clampedAnchor = new ScreenPoint(
            Math.Clamp(anchorTracker.X, 0.0, Math.Max(0, referenceFrame.Width - 1)),
            Math.Clamp(anchorTracker.Y, 0.0, Math.Max(0, referenceFrame.Height - 1)));
        _referenceAnchorTracker = clampedAnchor;
        _currentTrackerPoint = clampedAnchor;
        _lastTimestampSeconds = referenceFrame.TimestampSeconds;

        double effGlobalW = boxWidthPx is double bw && double.IsFinite(bw) && bw > 1.0 ? bw : DefaultBoxGlobalWidth;
        double effGlobalH = boxHeightPx is double bh && double.IsFinite(bh) && bh > 1.0 ? bh : DefaultBoxGlobalHeight;
        ScreenSize rawBoxTracker = referenceFrame.GlobalSizeToTracker(new ScreenSize(effGlobalW, effGlobalH));
        double boxW = Math.Clamp(rawBoxTracker.Width, MinBoxWidth, MaxBoxWidth);
        double boxH = Math.Clamp(rawBoxTracker.Height, MinBoxHeight, MaxBoxHeight);
        _targetBoxTracker = new ScreenSize(boxW, boxH);

        _samplingStride = Math.Max(2, Math.Min(10, (int)(Math.Min(boxW, boxH) / 7.0)));
        _tapOffset = Math.Min(boxW, boxH) <= 28.0 ? 1 : 2;
        _trail.Add(new TrailSample(referenceFrame.TimestampSeconds, clampedAnchor));

        List<Feature> extracted = ExtractFeatures(
            referenceFrame,
            (int)Math.Round(clampedAnchor.X, MidpointRounding.AwayFromZero),
            (int)Math.Round(clampedAnchor.Y, MidpointRounding.AwayFromZero),
            boxW,
            boxH,
            _samplingStride,
            _tapOffset,
            latestFrame,
            MaxFeatures);
        _features.AddRange(extracted);

        if (Math.Min(boxW, boxH) >= 24.0 && referenceFrame.Width >= 64 && referenceFrame.Height >= 64)
        {
            TrackerFrame? halfRef = Downsample2x(referenceFrame);
            if (halfRef is TrackerFrame hr)
            {
                TrackerFrame? halfLatest = latestFrame is TrackerFrame lf ? Downsample2x(lf) : null;
                double halfBoxW = Math.Max(12.0, boxW * 0.5);
                double halfBoxH = Math.Max(12.0, boxH * 0.5);
                int halfStep = Math.Max(2, Math.Min(6, (int)(Math.Min(halfBoxW, halfBoxH) / 6.0)));
                List<Feature> halfExtracted = ExtractFeatures(
                    hr,
                    (int)Math.Round(clampedAnchor.X * 0.5, MidpointRounding.AwayFromZero),
                    (int)Math.Round(clampedAnchor.Y * 0.5, MidpointRounding.AwayFromZero),
                    halfBoxW,
                    halfBoxH,
                    halfStep,
                    tap: 1,
                    halfLatest,
                    maxCount: (int)HalfResThreshold);
                _halfFeatures.AddRange(halfExtracted);
            }
        }

        _lastUnoccludedSamples = _features.Count;
        return IsValid;
    }

    /// <summary>Clears all template, pyramid, occlusion, velocity, and identity state.</summary>
    public void Reset()
    {
        _referenceFrame = null;
        _referenceAnchorTracker = ScreenPoint.Zero;
        _targetBoxTracker = new ScreenSize(0, 0);
        _samplingStride = 0;
        _tapOffset = 2;
        _features.Clear();
        _halfFeatures.Clear();
        _trail.Clear();
        _hasVelocitySample = false;
        _occlusionRecalibrationCount = 0;
        _carrierFeatureCount = 0;
        _occlusionOffsetRect = null;
        _currentTrackerPoint = ScreenPoint.Zero;
        _velocityTrackerPxPerSec = ScreenPoint.Zero;
        _lastTimestampSeconds = 0.0;
        _lastScore = 1.0;
        _lastSecondPeakScore = 0.0;
        _lastDistinctiveness = 1.0;
        _lastUnoccludedSamples = 0;
        _consecutiveWeakFrames = 0;
        _isAmbiguous = false;
        _isLost = false;
        _stepsProcessed = 0;
        ResetPostPressIdentityState();
    }

    /// <summary>Tracks the initialized target into <paramref name="frame"/>.</summary>
    public TrackStepResult Step(TrackerFrame frame, ScreenPoint? pointerGlobal = null, bool isHolding = false) =>
        StepInternal(frame, pointerGlobal, isHolding).ToPublicResult();

    /// <summary>
    /// Replays buffered frames chronologically from the current timestamp to the latest frame.
    /// Fails closed on frame gaps (&gt;0.35s), geometry changes, loss, ambiguity, or trailing weak frame.
    /// </summary>
    public bool CatchUpWithCarrierAnchor(
        IReadOnlyList<TrackerFrame> bufferedFrames,
        out ScreenPoint latestGlobal,
        out int stepsProcessed)
    {
        CatchUpInternalResult res = CatchUpWithCarrierAnchorInternal(
            bufferedFrames,
            maxFrameGapSeconds: VisualFollowSession.StallTimeoutSeconds,
            pointerGlobal: null);
        latestGlobal = CurrentGlobalPoint;
        stepsProcessed = res.StepsReplayed;
        return res.Succeeded;
    }

    internal CatchUpInternalResult CatchUpWithCarrierAnchorInternal(
        IReadOnlyList<TrackerFrame> bufferedFrames,
        double maxFrameGapSeconds,
        ScreenPoint? pointerGlobal)
    {
        if (!IsValid)
        {
            return new CatchUpInternalResult(false, 0, null, "insufficient_texture", null, null, 0.0, null, null);
        }

        if (bufferedFrames is null || bufferedFrames.Count == 0)
        {
            return new CatchUpInternalResult(true, 0, null, null, null, null, 0.0, null, null);
        }

        var sorted = new List<TrackerFrame>(bufferedFrames.Count);
        for (int i = 0; i < bufferedFrames.Count; i++)
        {
            TrackerFrame f = bufferedFrames[i];
            if (f.TimestampSeconds > _lastTimestampSeconds)
            {
                sorted.Add(f);
            }
        }
        sorted.Sort(static (a, b) => a.CapturedUptimeNs.CompareTo(b.CapturedUptimeNs));

        int replayed = 0;
        StepDetail? lastResult = null;
        TrackerFrame? maxMovedFrame = null;
        ScreenPoint? maxMovedPoint = null;
        double maxDisp = 0.0;
        var replayedClean = new List<(TrackerFrame Frame, ScreenPoint Point)>(sorted.Count);

        (TrackerFrame? MidFrame, ScreenPoint? MidPoint) PickMid()
        {
            if (replayedClean.Count < 3)
            {
                return (null, null);
            }
            var mid = replayedClean[replayedClean.Count / 2];
            return (mid.Frame, mid.Point);
        }

        for (int i = 0; i < sorted.Count; i++)
        {
            TrackerFrame frame = sorted[i];
            if (frame.TimestampSeconds - _lastTimestampSeconds > maxFrameGapSeconds)
            {
                _isLost = true;
                var (mf, mp) = PickMid();
                return new CatchUpInternalResult(false, replayed, lastResult, "stall", maxMovedFrame, maxMovedPoint, maxDisp, mf, mp);
            }

            StepDetail result = StepInternal(frame, pointerGlobal, isHolding: false);
            replayed++;
            lastResult = result;

            if (result.GeometryChanged)
            {
                var (mf, mp) = PickMid();
                return new CatchUpInternalResult(false, replayed, result, "geometry_changed", maxMovedFrame, maxMovedPoint, maxDisp, mf, mp);
            }
            if (result.Lost)
            {
                var (mf, mp) = PickMid();
                return new CatchUpInternalResult(false, replayed, result, "lost", maxMovedFrame, maxMovedPoint, maxDisp, mf, mp);
            }
            if (result.Ambiguous)
            {
                var (mf, mp) = PickMid();
                return new CatchUpInternalResult(false, replayed, result, "ambiguous", maxMovedFrame, maxMovedPoint, maxDisp, mf, mp);
            }
            if (!result.Weak)
            {
                replayedClean.Add((frame, result.TrackerPoint));
                double d = Hypot(
                    result.TrackerPoint.X - _referenceAnchorTracker.X,
                    result.TrackerPoint.Y - _referenceAnchorTracker.Y);
                if (d > maxDisp)
                {
                    maxDisp = d;
                    maxMovedFrame = frame;
                    maxMovedPoint = result.TrackerPoint;
                }
            }
        }

        var (midFrame, midPoint) = PickMid();
        if (lastResult is { Weak: true } weakLast)
        {
            return new CatchUpInternalResult(false, replayed, weakLast, "weak_target", maxMovedFrame, maxMovedPoint, maxDisp, midFrame, midPoint);
        }

        return new CatchUpInternalResult(true, replayed, lastResult, null, maxMovedFrame, maxMovedPoint, maxDisp, midFrame, midPoint);
    }

    internal ScreenRect? CalibrateToolOcclusion(TrackerFrame before, TrackerFrame after, ScreenPoint pointerGlobal)
    {
        if (_referenceFrame is not TrackerFrame refFrame
            || !before.IsValidBuffer
            || !after.IsValidBuffer
            || !before.SameGeometry(after)
            || !before.SameGeometry(refFrame))
        {
            return _occlusionOffsetRect;
        }

        ScreenPoint ptrTracker = after.GlobalToTracker(pointerGlobal);
        double dt = Math.Clamp(after.TimestampSeconds - before.TimestampSeconds, 0.0, 0.35);
        var afterTarget = new ScreenPoint(
            _currentTrackerPoint.X + _velocityTrackerPxPerSec.X * dt,
            _currentTrackerPoint.Y + _velocityTrackerPxPerSec.Y * dt);

        var computed = ComputeToolOcclusion(before, after, ptrTracker, _currentTrackerPoint, afterTarget);
        _occlusionOffsetRect = computed?.Rect;
        _occlusionRecalibrationCount = 0;
        ResetPostPressIdentityState();
        return _occlusionOffsetRect;
    }

    internal void ResetVelocityAndTrail(double timestampSeconds)
    {
        _velocityTrackerPxPerSec = ScreenPoint.Zero;
        _hasVelocitySample = false;
        _trail.Clear();
        _trail.Add(new TrailSample(timestampSeconds, _currentTrackerPoint));
    }

    internal ScreenPoint UnclampedProjectedGlobalPoint(double nowSeconds, double maxLeadSeconds = LeadTimeSeconds)
    {
        double clampedLead = Math.Min(Math.Max(0.0, nowSeconds - _lastTimestampSeconds), Math.Max(0.0, maxLeadSeconds));
        ScreenPoint basePt = CurrentGlobalPoint;
        ScreenPoint vel = VelocityPtPerSec;
        return new ScreenPoint(basePt.X + vel.X * clampedLead, basePt.Y + vel.Y * clampedLead);
    }

    internal static ScreenPoint ClampPointToBounds(ScreenPoint point, ScreenRect bounds)
    {
        if (bounds.IsEmpty)
        {
            return ScreenPoint.Zero;
        }
        return new ScreenPoint(
            Math.Clamp(point.X, bounds.MinX, Math.Max(bounds.MinX, bounds.MaxX - 1.0)),
            Math.Clamp(point.Y, bounds.MinY, Math.Max(bounds.MinY, bounds.MaxY - 1.0)));
    }

    private void ResetPostPressIdentityState()
    {
        _postPressSettledFrames = 0;
        _postPressCoreFeatures.Clear();
        _postPressHistory.Clear();
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static double Hypot(double dx, double dy) => Math.Sqrt(dx * dx + dy * dy);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static void GetPixelFormatLayout(TrackerFrame frame, out byte[] data, out int chStride, out int gOff, out int bOff)
    {
        if (frame.ColorRgb is byte[] rgb)
        {
            data = rgb;
            chStride = 3;
            gOff = 1;
            bOff = 2;
        }
        else
        {
            data = frame.Luma;
            chStride = 1;
            gOff = 0;
            bOff = 0;
        }
    }

    private static TrackerFrame? Downsample2x(TrackerFrame frame)
    {
        int hw = frame.Width / 2;
        int hh = frame.Height / 2;
        if (hw < TrackerFrame.MinDimension || hh < TrackerFrame.MinDimension || !frame.IsValidBuffer)
        {
            return null;
        }

        int sw = frame.Width;
        byte[] outLuma = new byte[hw * hh];

        if (frame.ColorRgb is byte[] srcRgb)
        {
            byte[] outRgb = new byte[hw * hh * 3];
            for (int hy = 0; hy < hh; hy++)
            {
                int sy0 = hy * 2 * sw;
                int sy1 = sy0 + sw;
                int dRow = hy * hw;
                for (int hx = 0; hx < hw; hx++)
                {
                    int sx = hx * 2;
                    int i00 = (sy0 + sx) * 3;
                    int i01 = i00 + 3;
                    int i10 = (sy1 + sx) * 3;
                    int i11 = i10 + 3;
                    byte r = (byte)((srcRgb[i00] + srcRgb[i01] + srcRgb[i10] + srcRgb[i11] + 2) >> 2);
                    byte g = (byte)((srcRgb[i00 + 1] + srcRgb[i01 + 1] + srcRgb[i10 + 1] + srcRgb[i11 + 1] + 2) >> 2);
                    byte b = (byte)((srcRgb[i00 + 2] + srcRgb[i01 + 2] + srcRgb[i10 + 2] + srcRgb[i11 + 2] + 2) >> 2);
                    int di = dRow + hx;
                    int ri = di * 3;
                    outRgb[ri] = r;
                    outRgb[ri + 1] = g;
                    outRgb[ri + 2] = b;
                    outLuma[di] = (byte)((r * 77 + g * 150 + b * 29) >> 8);
                }
            }
            return TrackerFrame.CreateInternal(hw, hh, outLuma, frame.FrameBoundsPx, frame.CapturedUptimeNs, outRgb);
        }

        byte[] srcLuma = frame.Luma;
        for (int hy = 0; hy < hh; hy++)
        {
            int sy0 = hy * 2 * sw;
            int sy1 = sy0 + sw;
            int dRow = hy * hw;
            for (int hx = 0; hx < hw; hx++)
            {
                int sx = hx * 2;
                outLuma[dRow + hx] = (byte)((srcLuma[sy0 + sx] + srcLuma[sy0 + sx + 1] + srcLuma[sy1 + sx] + srcLuma[sy1 + sx + 1] + 2) >> 2);
            }
        }
        return TrackerFrame.CreateInternal(hw, hh, outLuma, frame.FrameBoundsPx, frame.CapturedUptimeNs, null);
    }

    private static List<Feature> ExtractFeatures(
        TrackerFrame frame,
        int anchorX,
        int anchorY,
        double boxW,
        double boxH,
        int step,
        int tap,
        TrackerFrame? latestFrame,
        int maxCount)
    {
        int w = frame.Width;
        int h = frame.Height;
        int margin = tap + 1;
        GetPixelFormatLayout(frame, out byte[] data, out int chStride, out int gOff, out int bOff);
        int tapStep = tap * chStride;
        int rowTapStep = tap * w * chStride;

        int coreHalfW = Math.Max(6, (int)Math.Round(boxW * 0.5, MidpointRounding.AwayFromZero));
        int coreHalfH = Math.Max(6, (int)Math.Round(boxH * 0.5, MidpointRounding.AwayFromZero));
        int collarX = Math.Min(MaxCollarPx, Math.Max(MinCollarPx, (int)Math.Round(boxW * OuterCollarRatio, MidpointRounding.AwayFromZero)));
        int collarY = Math.Min(MaxCollarPx, Math.Max(MinCollarPx, (int)Math.Round(boxH * OuterCollarRatio, MidpointRounding.AwayFromZero)));
        int sampleHalfW = coreHalfW + collarX;
        int sampleHalfH = coreHalfH + collarY;
        double invNormX = 1.0 / Math.Max(1, sampleHalfW * sampleHalfW);
        double invNormY = 1.0 / Math.Max(1, sampleHalfH * sampleHalfH);
        int subStep = step <= 3 ? 1 : 2;

        var extracted = new List<Feature>(192);
        var occupiedKeys = new HashSet<int>();

        void ScanPass(int halfW, int halfH, int minGradient, bool allowOuter)
        {
            for (int dy = -halfH; dy <= halfH; dy += step)
            {
                for (int dx = -halfW; dx <= halfW; dx += step)
                {
                    int bestGrad = minGradient - 1;
                    int bestOx = 0;
                    int bestOy = 0;
                    bool found = false;

                    for (int j = 0; j < step; j += subStep)
                    {
                        int oy = dy + j;
                        if (Math.Abs(oy) > halfH) continue;
                        int py = anchorY + oy;
                        if (py < margin || py >= h - margin) continue;
                        int rowOffset = py * w;

                        for (int i = 0; i < step; i += subStep)
                        {
                            int ox = dx + i;
                            if (Math.Abs(ox) > halfW) continue;
                            int px = anchorX + ox;
                            if (px < margin || px >= w - margin) continue;

                            bool isOuter = Math.Abs(ox) > coreHalfW || Math.Abs(oy) > coreHalfH;
                            if (!allowOuter && isOuter) continue;

                            int baseIdx = (rowOffset + px) * chStride;
                            int iL = baseIdx - tapStep;
                            int iR = baseIdx + tapStep;
                            int iU = baseIdx - rowTapStep;
                            int iD = baseIdx + rowTapStep;
                            int g =
                                Math.Abs(data[iR] - data[iL]) +
                                Math.Abs(data[iR + gOff] - data[iL + gOff]) +
                                Math.Abs(data[iR + bOff] - data[iL + bOff]) +
                                Math.Abs(data[iD] - data[iU]) +
                                Math.Abs(data[iD + gOff] - data[iU + gOff]) +
                                Math.Abs(data[iD + bOff] - data[iU + bOff]);

                            if (g > bestGrad)
                            {
                                bestGrad = g;
                                bestOx = ox;
                                bestOy = oy;
                                found = true;
                            }
                        }
                    }

                    if (!found) continue;

                    int fpx = anchorX + bestOx;
                    int fpy = anchorY + bestOy;
                    int key = fpy * w + fpx;
                    if (!occupiedKeys.Add(key)) continue;

                    int fBase = key * chStride;
                    int fL = fBase - tapStep;
                    int fR = fBase + tapStep;
                    int fU = fBase - rowTapStep;
                    int fD = fBase + rowTapStep;

                    int lR = data[fL], lG = data[fL + gOff], lB = data[fL + bOff];
                    int rR = data[fR], rG = data[fR + gOff], rB = data[fR + bOff];
                    int uR = data[fU], uG = data[fU + gOff], uB = data[fU + bOff];
                    int dR = data[fD], dG = data[fD + gOff], dB = data[fD + bOff];

                    int gxR = rR - lR, gxG = rG - lG, gxB = rB - lB;
                    int gyR = dR - uR, gyG = dG - uG, gyB = dB - uB;
                    double gradNorm = Math.Sqrt(gxR * gxR + gxG * gxG + gxB * gxB + gyR * gyR + gyG * gyG + gyB * gyB);

                    double rInf = Math.Max(
                        (double)Math.Abs(bestOx) / Math.Max(1, coreHalfW),
                        (double)Math.Abs(bestOy) / Math.Max(1, coreHalfH));
                    bool isOuterFeat = Math.Abs(bestOx) > coreHalfW || Math.Abs(bestOy) > coreHalfH;
                    bool isInnerRim = !isOuterFeat && rInf >= 0.50;
                    double normDistSq = bestOx * bestOx * invNormX + bestOy * bestOy * invNormY;
                    double radial = 1.0 / (1.0 + 0.25 * normDistSq);
                    double outerFactor = isOuterFeat ? OuterCollarWeightFactor : 1.0;
                    double weight = Math.Min(1.0, bestGrad / 220.0) * radial * outerFactor;

                    extracted.Add(new Feature
                    {
                        Ox = bestOx,
                        Oy = bestOy,
                        Weight = weight,
                        IsOuterMargin = isOuterFeat,
                        IsInnerRim = isInnerRim,
                        RInf = rInf,
                        LR = lR, LG = lG, LB = lB,
                        RR = rR, RG = rG, RB = rB,
                        UR = uR, UG = uG, UB = uB,
                        DR = dR, DG = dG, DB = dB,
                        GxR = gxR, GxG = gxG, GxB = gxB,
                        GyR = gyR, GyG = gyG, GyB = gyB,
                        GradNorm = gradNorm,
                    });
                }
            }
        }

        // Primary high-gradient pass across core + tight external collar.
        ScanPass(sampleHalfW, sampleHalfH, (int)StrongGradientThreshold, allowOuter: true);
        // Secondary subtle-edge pass strictly inside core when soft gradients yield sparse features.
        int initialRimCount = 0;
        for (int i = 0; i < extracted.Count; i++)
        {
            if (extracted[i].IsInnerRim) initialRimCount++;
        }
        if (extracted.Count < 16 || initialRimCount < 8)
        {
            ScanPass(coreHalfW, coreHalfH, (int)WeakGradientThreshold, allowOuter: false);
        }

        // Stratified internal quotas before truncating to maxCount:
        // ~50% inner perimeter ring (0.50 <= rInf <= 1.0), ~38% inner core, <= 12% tight external collar.
        var rimFeatures = new List<Feature>();
        var coreFeatures = new List<Feature>();
        var outerFeatures = new List<Feature>();
        for (int i = 0; i < extracted.Count; i++)
        {
            Feature f = extracted[i];
            if (f.IsInnerRim) rimFeatures.Add(f);
            else if (f.IsOuterMargin) outerFeatures.Add(f);
            else coreFeatures.Add(f);
        }

        static int ByWeightDesc(Feature a, Feature b) => b.Weight.CompareTo(a.Weight);
        rimFeatures.Sort(ByWeightDesc);
        coreFeatures.Sort(ByWeightDesc);
        outerFeatures.Sort(ByWeightDesc);

        int rimQuota = maxCount / 2;
        int outerQuota = Math.Min(maxCount / 8, Math.Max(0, maxCount - rimQuota));
        int coreQuota = Math.Max(0, maxCount - rimQuota - outerQuota);

        var selected = new List<Feature>(Math.Min(extracted.Count, maxCount));
        int takeRim = Math.Min(rimFeatures.Count, rimQuota);
        int takeCore = Math.Min(coreFeatures.Count, coreQuota);
        int takeOuter = Math.Min(outerFeatures.Count, outerQuota);

        selected.AddRange(rimFeatures.GetRange(0, takeRim));
        selected.AddRange(coreFeatures.GetRange(0, takeCore));
        selected.AddRange(outerFeatures.GetRange(0, takeOuter));

        int remaining = maxCount - selected.Count;
        if (remaining > 0 && rimFeatures.Count > takeRim)
        {
            int extra = Math.Min(remaining, rimFeatures.Count - takeRim);
            selected.AddRange(rimFeatures.GetRange(takeRim, extra));
            remaining -= extra;
        }
        if (remaining > 0 && coreFeatures.Count > takeCore)
        {
            int extra = Math.Min(remaining, coreFeatures.Count - takeCore);
            selected.AddRange(coreFeatures.GetRange(takeCore, extra));
            remaining -= extra;
        }
        if (remaining > 0 && outerFeatures.Count > takeOuter)
        {
            int extra = Math.Min(remaining, outerFeatures.Count - takeOuter);
            selected.AddRange(outerFeatures.GetRange(takeOuter, extra));
        }

        selected.Sort(ByWeightDesc);

        // Aperture-safe background downweighting strictly restricted to outer margin / extreme corners (rInf > 0.90)
        // when the target core was already moving between referenceFrame and latestFrame.
        if (latestFrame is TrackerFrame latest
            && latest.TimestampSeconds - frame.TimestampSeconds > 0.08
            && latest.SameGeometry(frame)
            && latest.IsValidBuffer
            && selected.Count > 0)
        {
            GetPixelFormatLayout(latest, out byte[] lData, out int lChStride, out int lGOff, out int lBOff);
            int lTapStep = tap * lChStride;
            int lRowTapStep = tap * w * lChStride;

            int changedCore = 0;
            int insideCount = 0;
            bool[] featureChanged = new bool[selected.Count];
            for (int idx = 0; idx < selected.Count; idx++)
            {
                Feature f = selected[idx];
                if (!f.IsOuterMargin) insideCount++;
                int px = anchorX + f.Ox;
                int py = anchorY + f.Oy;
                if (px < margin || px >= w - margin || py < margin || py >= h - margin) continue;
                double sim = SingleFeatureSimilarity(in f, lData, chStride: lChStride, gOff: lGOff, bOff: lBOff, w, px, py, lTapStep, lRowTapStep);
                if (sim < 0.45)
                {
                    featureChanged[idx] = true;
                    if (!f.IsOuterMargin) changedCore++;
                }
            }

            if (changedCore >= Math.Max(6, insideCount / 4))
            {
                for (int idx = 0; idx < selected.Count; idx++)
                {
                    Feature f = selected[idx];
                    if ((f.IsOuterMargin || f.RInf > 0.90) && !featureChanged[idx])
                    {
                        f.Weight *= BackgroundWeight;
                        selected[idx] = f;
                    }
                }
            }
        }

        return selected;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static (double ColorSim, double EdgeSim) SingleFeatureComponents(
        in Feature f,
        byte[] data,
        int chStride,
        int gOff,
        int bOff,
        int width,
        int px,
        int py,
        int tapStep,
        int rowTapStep)
    {
        int baseIdx = (py * width + px) * chStride;
        int iL = baseIdx - tapStep;
        int iR = baseIdx + tapStep;
        int iU = baseIdx - rowTapStep;
        int iD = baseIdx + rowTapStep;

        int cLR = data[iL], cLG = data[iL + gOff], cLB = data[iL + bOff];
        int cRR = data[iR], cRG = data[iR + gOff], cRB = data[iR + bOff];
        int cUR = data[iU], cUG = data[iU + gOff], cUB = data[iU + bOff];
        int cDR = data[iD], cDG = data[iD + gOff], cDB = data[iD + bOff];

        int colorErr =
            Math.Abs(f.LR - cLR) + Math.Abs(f.LG - cLG) + Math.Abs(f.LB - cLB) +
            Math.Abs(f.RR - cRR) + Math.Abs(f.RG - cRG) + Math.Abs(f.RB - cRB) +
            Math.Abs(f.UR - cUR) + Math.Abs(f.UG - cUG) + Math.Abs(f.UB - cUB) +
            Math.Abs(f.DR - cDR) + Math.Abs(f.DG - cDG) + Math.Abs(f.DB - cDB);
        double colorSim = colorErr < 360 ? (1.0 - colorErr / 360.0) : 0.0;

        double edgeSim = 0.0;
        if (f.GradNorm > 1.0)
        {
            int cgxR = cRR - cLR, cgxG = cRG - cLG, cgxB = cRB - cLB;
            int cgyR = cDR - cUR, cgyG = cDG - cUG, cgyB = cDB - cUB;
            int dot =
                f.GxR * cgxR + f.GxG * cgxG + f.GxB * cgxB +
                f.GyR * cgyR + f.GyG * cgyG + f.GyB * cgyB;
            if (dot > 0)
            {
                int curNormSq =
                    cgxR * cgxR + cgxG * cgxG + cgxB * cgxB +
                    cgyR * cgyR + cgyG * cgyG + cgyB * cgyB;
                if (curNormSq > 0)
                {
                    double curNorm = Math.Sqrt(curNormSq);
                    double cosSim = dot / (f.GradNorm * curNorm);
                    double magRatio = Math.Min(curNorm / f.GradNorm, f.GradNorm / curNorm);
                    edgeSim = cosSim * magRatio;
                }
            }
        }
        return (colorSim, edgeSim);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static double SingleFeatureSimilarity(
        in Feature f,
        byte[] data,
        int chStride,
        int gOff,
        int bOff,
        int width,
        int px,
        int py,
        int tapStep,
        int rowTapStep)
    {
        var (colorSim, edgeSim) = SingleFeatureComponents(in f, data, chStride, gOff, bOff, width, px, py, tapStep, rowTapStep);
        return 0.65 * colorSim + 0.35 * edgeSim;
    }

    private static (double Score, int Unoccluded) EvaluateFeatures(
        List<Feature> featureList,
        int tapOffset,
        byte[] data,
        int chStride,
        int gOff,
        int bOff,
        int width,
        int height,
        int x,
        int y,
        int featureStride,
        ScreenRect? occlusionRect)
    {
        int margin = tapOffset + 1;
        int tapStep = tapOffset * chStride;
        int rowTapStep = tapOffset * width * chStride;

        bool hasOcc = occlusionRect.HasValue;
        ScreenRect expandedOcc = hasOcc ? occlusionRect!.Value.InsetBy(-tapOffset, -tapOffset) : ScreenRect.Empty;
        double occMinX = expandedOcc.MinX;
        double occMaxX = expandedOcc.MaxX;
        double occMinY = expandedOcc.MinY;
        double occMaxY = expandedOcc.MaxY;

        double scoreSum = 0.0;
        double activeWeight = 0.0;
        int unoccluded = 0;

        for (int idx = 0; idx < featureList.Count; idx += featureStride)
        {
            Feature f = featureList[idx];
            int px = x + f.Ox;
            int py = y + f.Oy;
            if (hasOcc && px >= occMinX && px <= occMaxX && py >= occMinY && py <= occMaxY)
            {
                continue;
            }
            activeWeight += f.Weight;
            if (px >= margin && px < width - margin && py >= margin && py < height - margin)
            {
                unoccluded++;
                scoreSum += f.Weight * SingleFeatureSimilarity(in f, data, chStride, gOff, bOff, width, px, py, tapStep, rowTapStep);
            }
        }

        return activeWeight > 1e-6 ? (scoreSum / activeWeight, unoccluded) : (0.0, unoccluded);
    }

    private (ScreenRect Rect, ScreenPoint AlignedTarget)? ComputeToolOcclusion(
        TrackerFrame before,
        TrackerFrame after,
        ScreenPoint pointerTrackerPt,
        ScreenPoint beforeTarget,
        ScreenPoint afterTarget)
    {
        if (_referenceFrame is not TrackerFrame refFrame
            || !before.IsValidBuffer
            || !after.IsValidBuffer
            || !before.SameGeometry(after)
            || !before.SameGeometry(refFrame)
            || _features.Count == 0)
        {
            return null;
        }

        int w = after.Width;
        int h = after.Height;
        int margin = _tapOffset + 1;
        GetPixelFormatLayout(after, out byte[] aData, out int aChStride, out int aGOff, out int aBOff);
        GetPixelFormatLayout(before, out byte[] bData, out int bChStride, out int bGOff, out int bBOff);
        int tapStep = _tapOffset * aChStride;
        int rowTapStep = _tapOffset * w * aChStride;

        int ptrX = (int)Math.Round(pointerTrackerPt.X, MidpointRounding.AwayFromZero);
        int ptrY = (int)Math.Round(pointerTrackerPt.Y, MidpointRounding.AwayFromZero);
        int rawAfterX = Math.Clamp((int)Math.Round(afterTarget.X, MidpointRounding.AwayFromZero), 0, w - 1);
        int rawAfterY = Math.Clamp((int)Math.Round(afterTarget.Y, MidpointRounding.AwayFromZero), 0, h - 1);

        const int probeRadiusSq = 14 * 14;
        int probeOutsideCount = 0;
        if (_features.Count > 24)
        {
            for (int i = 0; i < _features.Count; i++)
            {
                Feature f = _features[i];
                int dx = rawAfterX + f.Ox - ptrX;
                int dy = rawAfterY + f.Oy - ptrY;
                if (dx * dx + dy * dy > probeRadiusSq) probeOutsideCount++;
            }
        }
        bool excludeProbeDisk = _features.Count > 24 && probeOutsideCount >= 12;

        double AlignScore(int cx, int cy, int stride)
        {
            double sum = 0.0;
            double weightSum = 0.0;
            for (int idx = 0; idx < _features.Count; idx += stride)
            {
                Feature f = _features[idx];
                int px = cx + f.Ox;
                int py = cy + f.Oy;
                if (excludeProbeDisk)
                {
                    int dpx = px - ptrX;
                    int dpy = py - ptrY;
                    if (dpx * dpx + dpy * dpy <= probeRadiusSq) continue;
                }
                weightSum += f.Weight;
                if (px >= margin && px < w - margin && py >= margin && py < h - margin)
                {
                    sum += f.Weight * SingleFeatureSimilarity(in f, aData, aChStride, aGOff, aBOff, w, px, py, tapStep, rowTapStep);
                }
            }
            return weightSum > 1e-6 ? sum / weightSum : 0.0;
        }

        // Pre-align within ±OcclusionPreAlignPx (±10px) so slight bounce never floods the diff mask.
        int coarseStride = _features.Count > 64 ? 2 : 1;
        int bestCoarseX = rawAfterX;
        int bestCoarseY = rawAfterY;
        double bestCoarseObj = double.NegativeInfinity;
        for (int dy = -OcclusionPreAlignPx; dy <= OcclusionPreAlignPx; dy += 2)
        {
            int cy = rawAfterY + dy;
            if ((uint)cy >= (uint)h) continue;
            for (int dx = -OcclusionPreAlignPx; dx <= OcclusionPreAlignPx; dx += 2)
            {
                int cx = rawAfterX + dx;
                if ((uint)cx >= (uint)w) continue;
                double s = AlignScore(cx, cy, coarseStride);
                double obj = s - 0.004 * ((dx * dx + dy * dy) / 100.0);
                if (obj > bestCoarseObj)
                {
                    bestCoarseObj = obj;
                    bestCoarseX = cx;
                    bestCoarseY = cy;
                }
            }
        }

        int bestFineX = bestCoarseX;
        int bestFineY = bestCoarseY;
        double bestFineScore = double.NegativeInfinity;
        double bestFineObj = double.NegativeInfinity;
        for (int fy = Math.Max(0, bestCoarseY - 1); fy <= Math.Min(h - 1, bestCoarseY + 1); fy++)
        {
            for (int fx = Math.Max(0, bestCoarseX - 1); fx <= Math.Min(w - 1, bestCoarseX + 1); fx++)
            {
                double s = AlignScore(fx, fy, 1);
                int dx = fx - rawAfterX;
                int dy = fy - rawAfterY;
                double obj = s - 0.004 * ((dx * dx + dy * dy) / 100.0);
                if (obj > bestFineObj)
                {
                    bestFineObj = obj;
                    bestFineScore = s;
                    bestFineX = fx;
                    bestFineY = fy;
                }
            }
        }

        double rawScore = AlignScore(rawAfterX, rawAfterY, 1);
        if (rawScore >= bestFineObj)
        {
            bestFineScore = rawScore;
            bestFineX = rawAfterX;
            bestFineY = rawAfterY;
        }

        ScreenPoint alignedAfterTarget = bestFineScore >= 0.08 ? new ScreenPoint(bestFineX, bestFineY) : afterTarget;
        int shiftX = (int)Math.Round(alignedAfterTarget.X - beforeTarget.X, MidpointRounding.AwayFromZero);
        int shiftY = (int)Math.Round(alignedAfterTarget.Y - beforeTarget.Y, MidpointRounding.AwayFromZero);

        int halfSearch = ComputeOcclusionHalfSearchPx(Math.Max(_targetBoxTracker.Width, _targetBoxTracker.Height));
        int gridSide = halfSearch * 2 + 1;
        byte[] changedMask = new byte[gridSide * gridSide];

        for (int gy = 0; gy < gridSide; gy++)
        {
            int ay = ptrY - halfSearch + gy;
            int by = ay - shiftY;
            if ((uint)ay >= (uint)h || (uint)by >= (uint)h) continue;
            int aRow = ay * w;
            int gRow = gy * gridSide;
            for (int gx = 0; gx < gridSide; gx++)
            {
                int ax = ptrX - halfSearch + gx;
                int bx = ax - shiftX;
                if ((uint)ax >= (uint)w || (uint)bx >= (uint)w) continue;
                int ai = (aRow + ax) * aChStride;
                int aR = aData[ai], aG = aData[ai + aGOff], aB = aData[ai + aBOff];

                int minMaxDelta = int.MaxValue;
                int minSumDelta = int.MaxValue;
                int byMin = Math.Max(0, by - 1);
                int byMax = Math.Min(h - 1, by + 1);
                int bxMin = Math.Max(0, bx - 1);
                int bxMax = Math.Min(w - 1, bx + 1);
                for (int ny = byMin; ny <= byMax; ny++)
                {
                    int bRow = ny * w;
                    for (int nx = bxMin; nx <= bxMax; nx++)
                    {
                        int bi = (bRow + nx) * bChStride;
                        int dR = Math.Abs(aR - bData[bi]);
                        int dG = Math.Abs(aG - bData[bi + bGOff]);
                        int dB = Math.Abs(aB - bData[bi + bBOff]);
                        int mDelta = Math.Max(dR, Math.Max(dG, dB));
                        int sDelta = dR + dG + dB;
                        if (mDelta < minMaxDelta) minMaxDelta = mDelta;
                        if (sDelta < minSumDelta) minSumDelta = sDelta;
                    }
                }
                if (minMaxDelta > 32 && minSumDelta > 48)
                {
                    changedMask[gRow + gx] = 1;
                }
            }
        }

        // Flood-fill only changed pixels connected to a seed disk around pointer center.
        int seedRadius = Math.Min(8, halfSearch);
        byte[] visited = new byte[gridSide * gridSide];
        var queue = new List<int>(256);
        for (int dy = -seedRadius; dy <= seedRadius; dy++)
        {
            int gy = halfSearch + dy;
            for (int dx = -seedRadius; dx <= seedRadius; dx++)
            {
                if (dx * dx + dy * dy > seedRadius * seedRadius) continue;
                int gx = halfSearch + dx;
                int idx = gy * gridSide + gx;
                if (changedMask[idx] == 1 && visited[idx] == 0)
                {
                    visited[idx] = 1;
                    queue.Add(idx);
                }
            }
        }

        if (queue.Count == 0)
        {
            return null;
        }

        int head = 0;
        int minGX = gridSide, maxGX = -1, minGY = gridSide, maxGY = -1;
        int changedCount = 0;
        while (head < queue.Count)
        {
            int idx = queue[head++];
            int gx = idx % gridSide;
            int gy = idx / gridSide;
            changedCount++;
            if (gx < minGX) minGX = gx;
            if (gx > maxGX) maxGX = gx;
            if (gy < minGY) minGY = gy;
            if (gy > maxGY) maxGY = gy;

            for (int ny = Math.Max(0, gy - 1); ny <= Math.Min(gridSide - 1, gy + 1); ny++)
            {
                int nRow = ny * gridSide;
                for (int nx = Math.Max(0, gx - 1); nx <= Math.Min(gridSide - 1, gx + 1); nx++)
                {
                    int nIdx = nRow + nx;
                    if (changedMask[nIdx] == 1 && visited[nIdx] == 0)
                    {
                        visited[nIdx] = 1;
                        queue.Add(nIdx);
                    }
                }
            }
        }

        int bordersTouched =
            (minGX == 0 ? 1 : 0) +
            (maxGX == gridSide - 1 ? 1 : 0) +
            (minGY == 0 ? 1 : 0) +
            (maxGY == gridSide - 1 ? 1 : 0);
        if (changedCount < 4 || maxGX < minGX || maxGY < minGY || bordersTouched >= 3)
        {
            return null;
        }

        const int pad = 2;
        var rect = new ScreenRect(
            minGX - halfSearch - pad,
            minGY - halfSearch - pad,
            (maxGX - minGX + 1) + pad * 2,
            (maxGY - minGY + 1) + pad * 2);

        // Scale- and aspect-ratio-invariant Gate 1: surviving unoccluded features & weight.
        var worldOccRect = new ScreenRect(
            rect.X + pointerTrackerPt.X,
            rect.Y + pointerTrackerPt.Y,
            rect.Width,
            rect.Height);
        ScreenRect expandedOcc = worldOccRect.InsetBy(-_tapOffset, -_tapOffset);
        double occMinX = expandedOcc.MinX;
        double occMaxX = expandedOcc.MaxX;
        double occMinY = expandedOcc.MinY;
        double occMaxY = expandedOcc.MaxY;
        int afterTargetX = (int)Math.Round(alignedAfterTarget.X, MidpointRounding.AwayFromZero);
        int afterTargetY = (int)Math.Round(alignedAfterTarget.Y, MidpointRounding.AwayFromZero);

        double totalWeight = 0.0;
        int survivingCount = 0;
        int survivingInnerRimCount = 0;
        double survivingWeight = 0.0;
        var survivingInside = new List<Feature>(_features.Count);

        for (int i = 0; i < _features.Count; i++)
        {
            Feature f = _features[i];
            totalWeight += f.Weight;
            int px = afterTargetX + f.Ox;
            int py = afterTargetY + f.Oy;
            if (px < margin || px >= w - margin || py < margin || py >= h - margin) continue;
            if (px >= occMinX && px <= occMaxX && py >= occMinY && py <= occMaxY) continue;

            survivingCount++;
            if (f.IsInnerRim) survivingInnerRimCount++;
            survivingWeight += f.Weight;
            if (!f.IsOuterMargin) survivingInside.Add(f);
        }

        if (totalWeight <= 1e-6
            || survivingCount < Math.Max(10, _features.Count / 6)
            || survivingInnerRimCount < 4
            || survivingWeight < 0.15 * totalWeight
            || survivingInside.Count < 6)
        {
            return null;
        }

        // Gate 2: outer-ring consistency against immutable template (scene-cut veto).
        bool PassesAtOffset(int dx, int dy)
        {
            int validCount = 0;
            int matchedCount = 0;
            double simSum = 0.0;
            for (int i = 0; i < survivingInside.Count; i++)
            {
                Feature f = survivingInside[i];
                int px = afterTargetX + dx + f.Ox;
                int py = afterTargetY + dy + f.Oy;
                if (px < margin || px >= w - margin || py < margin || py >= h - margin) continue;
                if (px >= occMinX && px <= occMaxX && py >= occMinY && py <= occMaxY) continue;

                double sim = SingleFeatureSimilarity(in f, aData, aChStride, aGOff, aBOff, w, px, py, tapStep, rowTapStep);
                validCount++;
                simSum += sim;
                if (sim >= 0.40) matchedCount++;
            }
            if (validCount < 6) return false;
            double meanSim = simSum / validCount;
            if (survivingInside.Count >= MinOccludedRequiredSamples)
            {
                int minGood = Math.Min(
                    Math.Max(MinOccludedRequiredSamples, (int)Math.Round(validCount * 0.65, MidpointRounding.AwayFromZero)),
                    Math.Max(MinOccludedRequiredSamples, _features.Count / 5));
                return validCount >= MinOccludedRequiredSamples && meanSim >= 0.55 && matchedCount >= minGood;
            }
            int minValid = Math.Max(6, Math.Min(MinOccludedRequiredSamples, survivingInside.Count));
            int minSmallGood = Math.Max(5, (int)Math.Round(validCount * 0.75, MidpointRounding.AwayFromZero));
            return validCount >= minValid && meanSim >= 0.52 && matchedCount >= minSmallGood;
        }

        bool consistencyOk = PassesAtOffset(0, 0);
        if (!consistencyOk)
        {
            for (int dy = -2; dy <= 2 && !consistencyOk; dy++)
            {
                for (int dx = -2; dx <= 2; dx++)
                {
                    if (dx == 0 && dy == 0) continue;
                    if (PassesAtOffset(dx, dy))
                    {
                        consistencyOk = true;
                        break;
                    }
                }
            }
        }

        return consistencyOk ? (rect, alignedAfterTarget) : null;
    }

    private static double Median(List<double> values)
    {
        if (values.Count == 0) return 0.0;
        values.Sort();
        int mid = values.Count / 2;
        return (values.Count % 2 == 1) ? values[mid] : 0.5 * (values[mid - 1] + values[mid]);
    }

    private void CapturePostPressCoreFeatures(TrackerFrame frame, int centerX, int centerY)
    {
        int w = frame.Width;
        int h = frame.Height;
        int margin = _tapOffset + 1;
        GetPixelFormatLayout(frame, out byte[] data, out int chStride, out int gOff, out int bOff);
        int tapStep = _tapOffset * chStride;
        int rowTapStep = _tapOffset * w * chStride;

        var offsets = new List<(int Ox, int Oy)>(48);
        var seen = new HashSet<int>();
        for (int i = 0; i < _features.Count; i++)
        {
            Feature f = _features[i];
            if (!f.IsOuterMargin && !f.IsInnerRim)
            {
                int key = (f.Oy + 2048) * 4096 + (f.Ox + 2048);
                if (seen.Add(key)) offsets.Add((f.Ox, f.Oy));
            }
        }

        if (offsets.Count < 8)
        {
            int halfW = Math.Max(3, (int)Math.Round(_targetBoxTracker.Width * 0.25, MidpointRounding.AwayFromZero));
            int halfH = Math.Max(3, (int)Math.Round(_targetBoxTracker.Height * 0.25, MidpointRounding.AwayFromZero));
            int gridStep = Math.Max(2, Math.Min(_samplingStride, Math.Max(2, Math.Min(halfW, halfH) / 2)));
            for (int oy = -halfH; oy <= halfH; oy += gridStep)
            {
                for (int ox = -halfW; ox <= halfW; ox += gridStep)
                {
                    int key = (oy + 2048) * 4096 + (ox + 2048);
                    if (seen.Add(key)) offsets.Add((ox, oy));
                }
            }
        }

        _postPressCoreFeatures.Clear();
        int limit = Math.Min(48, offsets.Count);
        for (int i = 0; i < limit; i++)
        {
            var (ox, oy) = offsets[i];
            int px = centerX + ox;
            int py = centerY + oy;
            if (px < margin || px >= w - margin || py < margin || py >= h - margin) continue;

            int baseIdx = (py * w + px) * chStride;
            int iL = baseIdx - tapStep;
            int iR = baseIdx + tapStep;
            int iU = baseIdx - rowTapStep;
            int iD = baseIdx + rowTapStep;

            int lR = data[iL], lG = data[iL + gOff], lB = data[iL + bOff];
            int rR = data[iR], rG = data[iR + gOff], rB = data[iR + bOff];
            int uR = data[iU], uG = data[iU + gOff], uB = data[iU + bOff];
            int dR = data[iD], dG = data[iD + gOff], dB = data[iD + bOff];
            int gxR = rR - lR, gxG = rG - lG, gxB = rB - lB;
            int gyR = dR - uR, gyG = dG - uG, gyB = dB - uB;
            double gradNorm = Math.Sqrt(gxR * gxR + gxG * gxG + gxB * gxB + gyR * gyR + gyG * gyG + gyB * gyB);

            _postPressCoreFeatures.Add(new Feature
            {
                Ox = ox,
                Oy = oy,
                Weight = 1.0,
                LR = lR, LG = lG, LB = lB,
                RR = rR, RG = rG, RB = rB,
                UR = uR, UG = uG, UB = uB,
                DR = dR, DG = dG, DB = dB,
                GxR = gxR, GxG = gxG, GxB = gxB,
                GyR = gyR, GyG = gyG, GyB = gyB,
                GradNorm = gradNorm,
            });
        }
    }

    /// <summary>Layer B post-press held-state identity AND-veto (median of last 9 settled samples).</summary>
    private bool VerifyPostPressIdentity(TrackerFrame frame, int centerX, int centerY)
    {
        if (_postPressCoreFeatures.Count < 4) return true;

        int w = frame.Width;
        int h = frame.Height;
        int margin = _tapOffset + 1;
        GetPixelFormatLayout(frame, out byte[] data, out int chStride, out int gOff, out int bOff);
        int tapStep = _tapOffset * chStride;
        int rowTapStep = _tapOffset * w * chStride;

        double bestCore = 0.0;
        double bestEdge = 0.0;
        double bestCombined = -1.0;

        for (int dy = -1; dy <= 1; dy++)
        {
            for (int dx = -1; dx <= 1; dx++)
            {
                double colorSum = 0.0;
                int colorCount = 0;
                double edgeSum = 0.0;
                int edgeCount = 0;
                for (int i = 0; i < _postPressCoreFeatures.Count; i++)
                {
                    Feature f = _postPressCoreFeatures[i];
                    int px = centerX + dx + f.Ox;
                    int py = centerY + dy + f.Oy;
                    if (px < margin || px >= w - margin || py < margin || py >= h - margin) continue;
                    var (colorSim, edgeSim) = SingleFeatureComponents(in f, data, chStride, gOff, bOff, w, px, py, tapStep, rowTapStep);
                    colorSum += colorSim;
                    colorCount++;
                    if (f.GradNorm > WeakGradientThreshold)
                    {
                        edgeSum += edgeSim;
                        edgeCount++;
                    }
                }
                if (colorCount < 4) continue;
                double meanColor = colorSum / colorCount;
                double meanEdge = edgeCount >= 3 ? edgeSum / edgeCount : 0.0;
                double combined = 0.65 * meanColor + 0.35 * meanEdge;
                if (combined > bestCombined)
                {
                    bestCombined = combined;
                    bestCore = meanColor;
                    bestEdge = meanEdge;
                }
            }
        }

        double curCore = bestCombined >= 0.0 ? bestCore : 1.0;
        double curEdge = bestCombined >= 0.0 ? bestEdge : 1.0;

        if (_postPressHistory.Count >= 4)
        {
            var cores = new List<double>(_postPressHistory.Count);
            var edges = new List<double>(_postPressHistory.Count);
            for (int i = 0; i < _postPressHistory.Count; i++)
            {
                cores.Add(_postPressHistory[i].CoreSim);
                edges.Add(_postPressHistory[i].CoreEdge);
            }
            double baseCore = Median(cores);
            double baseEdge = Median(edges);
            bool coreCollapsed = baseCore > 0.32 && curCore < 0.48 * baseCore;
            bool edgeCollapsed = baseEdge > 0.28 && curEdge < 0.38 * baseEdge;
            bool jointCollapsed = baseCore > 0.32 && baseEdge > 0.28 && (curCore * curEdge) < (0.34 * baseCore * baseEdge);
            if (coreCollapsed || edgeCollapsed || jointCollapsed)
            {
                return false;
            }
        }

        _postPressHistory.Add(new PostPressIdentitySample(curCore, curEdge));
        if (_postPressHistory.Count > 9)
        {
            _postPressHistory.RemoveRange(0, _postPressHistory.Count - 9);
        }
        return true;
    }

    internal StepDetail StepInternal(TrackerFrame frame, ScreenPoint? pointerGlobal = null, bool isHolding = false)
    {
        if (!IsValid || _referenceFrame is not TrackerFrame refFrame)
        {
            _isLost = true;
            return new StepDetail(
                frame.TimestampSeconds, _currentTrackerPoint, CurrentGlobalPoint, VelocityPtPerSec,
                0.0, 0.0, 0.0, 0, _features.Count, false, true, true, false, "insufficient_texture");
        }

        if (!frame.IsValidBuffer || !frame.SameGeometry(refFrame))
        {
            _isLost = true;
            return new StepDetail(
                frame.TimestampSeconds, _currentTrackerPoint, CurrentGlobalPoint, VelocityPtPerSec,
                0.0, 0.0, 0.0, 0, _features.Count, false, true, true, true, "geometry_changed");
        }

        double frameTs = frame.TimestampSeconds;
        double dt = frameTs - _lastTimestampSeconds;
        if (dt <= 1e-6)
        {
            return new StepDetail(
                _lastTimestampSeconds, _currentTrackerPoint, CurrentGlobalPoint, VelocityPtPerSec,
                _lastScore, _lastSecondPeakScore, _lastDistinctiveness, _lastUnoccludedSamples, _features.Count,
                _isAmbiguous, _consecutiveWeakFrames > 0, _isLost, false,
                _isLost ? "lost" : (_isAmbiguous ? "ambiguous" : null));
        }

        int w = frame.Width;
        int h = frame.Height;
        double speedTracker = Hypot(_velocityTrackerPxPerSec.X, _velocityTrackerPxPerSec.Y);
        double predXf = _currentTrackerPoint.X + _velocityTrackerPxPerSec.X * dt;
        double predYf = _currentTrackerPoint.Y + _velocityTrackerPxPerSec.Y * dt;
        int predX = Math.Clamp((int)Math.Round(predXf, MidpointRounding.AwayFromZero), 0, w - 1);
        int predY = Math.Clamp((int)Math.Round(predYf, MidpointRounding.AwayFromZero), 0, h - 1);

        double boxMaxDim = Math.Max(_targetBoxTracker.Width, _targetBoxTracker.Height);
        int searchRadius = Math.Clamp((int)Math.Round(boxMaxDim * 0.65 + speedTracker * dt * 1.4, MidpointRounding.AwayFromZero), 16, 96);
        bool useHalfPyramid = searchRadius > 24 && _halfFeatures.Count >= 8 && w >= 64 && h >= 64;

        ScreenRect? activeOcclusionRect = null;
        if (_occlusionOffsetRect is ScreenRect offset)
        {
            ScreenPoint center = pointerGlobal is ScreenPoint pg ? frame.GlobalToTracker(pg) : new ScreenPoint(predXf, predYf);
            activeOcclusionRect = new ScreenRect(offset.X + center.X, offset.Y + center.Y, offset.Width, offset.Height);
        }

        int minReq = activeOcclusionRect.HasValue ? Math.Max(MinOccludedRequiredSamples, MinRequiredSamples) : MinRequiredSamples;
        int minX = Math.Max(0, predX - searchRadius);
        int maxX = Math.Min(w - 1, predX + searchRadius);
        int minY = Math.Max(0, predY - searchRadius);
        int maxY = Math.Min(h - 1, predY + searchRadius);
        double priorScaleSq = Math.Max(25.0, searchRadius * searchRadius * 0.6);

        var coarseCandidates = new List<CoarseCandidate>(512);
        int fineRadius;
        GetPixelFormatLayout(frame, out byte[] fData, out int fChStride, out int fGOff, out int fBOff);

        TrackerFrame? halfFrame = useHalfPyramid ? Downsample2x(frame) : null;
        if (halfFrame is TrackerFrame hf)
        {
            GetPixelFormatLayout(hf, out byte[] hData, out int hChStride, out int hGOff, out int hBOff);
            int hw = hf.Width;
            int hh = hf.Height;
            int hPredX = Math.Clamp(predX / 2, 0, hw - 1);
            int hPredY = Math.Clamp(predY / 2, 0, hh - 1);
            int hRadius = Math.Max(8, (searchRadius + 1) / 2);
            int hMinX = Math.Max(0, hPredX - hRadius);
            int hMaxX = Math.Min(hw - 1, hPredX + hRadius);
            int hMinY = Math.Max(0, hPredY - hRadius);
            int hMaxY = Math.Min(hh - 1, hPredY + hRadius);
            int hStep = hRadius > 32 ? 2 : 1;
            ScreenRect? halfOcc = activeOcclusionRect is ScreenRect ao
                ? new ScreenRect(ao.X * 0.5, ao.Y * 0.5, ao.Width * 0.5, ao.Height * 0.5)
                : null;
            int halfMinReq = halfOcc.HasValue ? Math.Max(4, Math.Min(6, _halfFeatures.Count / 4)) : 4;
            fineRadius = hStep == 1 ? 2 : 3;

            for (int hy = hMinY; hy <= hMaxY; hy += hStep)
            {
                for (int hx = hMinX; hx <= hMaxX; hx += hStep)
                {
                    var (score, unocc) = EvaluateFeatures(_halfFeatures, 1, hData, hChStride, hGOff, hBOff, hw, hh, hx, hy, 1, halfOcc);
                    double gated = unocc >= halfMinReq ? score : 0.0;
                    int fx = Math.Min(w - 1, hx * 2);
                    int fy = Math.Min(h - 1, hy * 2);
                    double dSq = (fx - predX) * (fx - predX) + (fy - predY) * (fy - predY);
                    coarseCandidates.Add(new CoarseCandidate(fx, fy, gated, gated - 0.03 * Math.Min(1.0, dSq / priorScaleSq)));
                }
            }
        }
        else
        {
            const int coarseStep = 2;
            int coarseFeatureStride = _features.Count > 64 ? 2 : 1;
            int coarseMinReq = Math.Max(4, minReq / coarseFeatureStride);
            fineRadius = 2;

            for (int cy = minY; cy <= maxY; cy += coarseStep)
            {
                for (int cx = minX; cx <= maxX; cx += coarseStep)
                {
                    var (score, unocc) = EvaluateFeatures(_features, _tapOffset, fData, fChStride, fGOff, fBOff, w, h, cx, cy, coarseFeatureStride, activeOcclusionRect);
                    double gated = unocc >= coarseMinReq ? score : 0.0;
                    double dSq = (cx - predX) * (cx - predX) + (cy - predY) * (cy - predY);
                    coarseCandidates.Add(new CoarseCandidate(cx, cy, gated, gated - 0.03 * Math.Min(1.0, dSq / priorScaleSq)));
                }
            }
        }

        double peakSepSq = Math.Pow(Math.Max(6, fineRadius * 2), 2);
        coarseCandidates.Sort(static (a, b) => b.Objective.CompareTo(a.Objective));
        var topCoarsePeaks = new List<CoarseCandidate>(3);
        for (int i = 0; i < coarseCandidates.Count && topCoarsePeaks.Count < 3; i++)
        {
            CoarseCandidate cand = coarseCandidates[i];
            bool tooClose = false;
            for (int j = 0; j < topCoarsePeaks.Count; j++)
            {
                double dx = cand.X - topCoarsePeaks[j].X;
                double dy = cand.Y - topCoarsePeaks[j].Y;
                if (dx * dx + dy * dy < peakSepSq)
                {
                    tooClose = true;
                    break;
                }
            }
            if (!tooClose) topCoarsePeaks.Add(cand);
        }

        double bestFineObjective = double.NegativeInfinity;
        double bestFineRawScore = 0.0;
        int bestFineUnoccluded = 0;
        int bestX = predX;
        int bestY = predY;
        double subX = 0.0;
        double subY = 0.0;
        double secondPeakScore = 0.0;

        var visitedFine = new HashSet<int>(160);
        var fineScoreMap = new Dictionary<int, double>(160);

        void RefineAround(int centerX, int centerY)
        {
            int fyMin = Math.Max(0, centerY - fineRadius);
            int fyMax = Math.Min(h - 1, centerY + fineRadius);
            int fxMin = Math.Max(0, centerX - fineRadius);
            int fxMax = Math.Min(w - 1, centerX + fineRadius);
            for (int fy = fyMin; fy <= fyMax; fy++)
            {
                for (int fx = fxMin; fx <= fxMax; fx++)
                {
                    int key = fy * w + fx;
                    if (!visitedFine.Add(key)) continue;
                    var (score, unocc) = EvaluateFeatures(_features, _tapOffset, fData, fChStride, fGOff, fBOff, w, h, fx, fy, 1, activeOcclusionRect);
                    double gated = unocc >= minReq ? score : 0.0;
                    fineScoreMap[key] = gated;
                    double dSq = (fx - predX) * (fx - predX) + (fy - predY) * (fy - predY);
                    double objective = gated - 0.03 * Math.Min(1.0, dSq / priorScaleSq);
                    if (objective > bestFineObjective)
                    {
                        bestFineObjective = objective;
                        bestFineRawScore = gated;
                        bestFineUnoccluded = unocc;
                        bestX = fx;
                        bestY = fy;
                    }
                }
            }
        }

        for (int i = 0; i < topCoarsePeaks.Count; i++)
        {
            RefineAround(topCoarsePeaks[i].X, topCoarsePeaks[i].Y);
        }
        RefineAround(predX, predY);

        double EvalAt(int x, int y)
        {
            if (fineScoreMap.TryGetValue(y * w + x, out double cached)) return cached;
            var (s, u) = EvaluateFeatures(_features, _tapOffset, fData, fChStride, fGOff, fBOff, w, h, x, y, 1, activeOcclusionRect);
            return u >= minReq ? s : 0.0;
        }

        if (bestX > 0 && bestX < w - 1)
        {
            double sL = EvalAt(bestX - 1, bestY);
            double sR = EvalAt(bestX + 1, bestY);
            double sC = bestFineRawScore;
            double denom = sL - 2.0 * sC + sR;
            if (sL < sC && sR < sC && Math.Abs(denom) > 1e-6)
            {
                subX = Math.Clamp(0.5 * (sL - sR) / denom, -0.5, 0.5);
            }
        }
        if (bestY > 0 && bestY < h - 1)
        {
            double sU = EvalAt(bestX, bestY - 1);
            double sD = EvalAt(bestX, bestY + 1);
            double sC = bestFineRawScore;
            double denom = sU - 2.0 * sC + sD;
            if (sU < sC && sD < sC && Math.Abs(denom) > 1e-6)
            {
                subY = Math.Clamp(0.5 * (sU - sD) / denom, -0.5, 0.5);
            }
        }

        double minSep = Math.Max(6.0, 0.20 * boxMaxDim);
        double minSepSq = minSep * minSep;
        var runnerUps = new List<CoarseCandidate>(4);
        for (int i = 0; i < coarseCandidates.Count; i++)
        {
            CoarseCandidate cand = coarseCandidates[i];
            double dx = cand.X - bestX;
            double dy = cand.Y - bestY;
            if (dx * dx + dy * dy < minSepSq) continue;
            if (runnerUps.Count < 4)
            {
                runnerUps.Add(cand);
                runnerUps.Sort(static (a, b) => b.RawScore.CompareTo(a.RawScore));
            }
            else if (cand.RawScore > runnerUps[^1].RawScore)
            {
                runnerUps[^1] = cand;
                runnerUps.Sort(static (a, b) => b.RawScore.CompareTo(a.RawScore));
            }
        }

        for (int i = 0; i < runnerUps.Count; i++)
        {
            CoarseCandidate cand = runnerUps[i];
            for (int ry = Math.Max(0, cand.Y - 2); ry <= Math.Min(h - 1, cand.Y + 2); ry++)
            {
                for (int rx = Math.Max(0, cand.X - 2); rx <= Math.Min(w - 1, cand.X + 2); rx++)
                {
                    double dx = rx - bestX;
                    double dy = ry - bestY;
                    if (dx * dx + dy * dy < minSepSq) continue;
                    var (s, u) = EvaluateFeatures(_features, _tapOffset, fData, fChStride, fGOff, fBOff, w, h, rx, ry, 1, activeOcclusionRect);
                    double gated = u >= minReq ? s : 0.0;
                    if (gated > secondPeakScore) secondPeakScore = gated;
                }
            }
        }

        bool weak = bestFineRawScore < WeakScoreThreshold || bestFineUnoccluded < minReq;

        // Bounded 1-shot late/growing-overlay recalibration against immutable _referenceFrame.
        if (isHolding && _occlusionRecalibrationCount == 0 && weak && pointerGlobal is ScreenPoint pgRecal)
        {
            ScreenPoint ptrTracker = frame.GlobalToTracker(pgRecal);
            Span<(int X, int Y)> recalCenters = stackalloc (int, int)[2];
            recalCenters[0] = (predX, predY);
            int centerCount = 1;
            if (bestX != predX || bestY != predY)
            {
                recalCenters[1] = (bestX, bestY);
                centerCount = 2;
            }

            for (int c = 0; c < centerCount; c++)
            {
                var computed = ComputeToolOcclusion(refFrame, frame, ptrTracker, _referenceAnchorTracker, new ScreenPoint(recalCenters[c].X, recalCenters[c].Y));
                if (computed is null) continue;

                ScreenRect candOffset = computed.Value.Rect;
                int alignedCX = Math.Clamp((int)Math.Round(computed.Value.AlignedTarget.X, MidpointRounding.AwayFromZero), 0, w - 1);
                int alignedCY = Math.Clamp((int)Math.Round(computed.Value.AlignedTarget.Y, MidpointRounding.AwayFromZero), 0, h - 1);
                var candWorld = new ScreenRect(candOffset.X + ptrTracker.X, candOffset.Y + ptrTracker.Y, candOffset.Width, candOffset.Height);

                double reBestScore = 0.0;
                int reBestUnocc = 0;
                int reBestX = alignedCX;
                int reBestY = alignedCY;
                for (int fy = Math.Max(0, alignedCY - 2); fy <= Math.Min(h - 1, alignedCY + 2); fy++)
                {
                    for (int fx = Math.Max(0, alignedCX - 2); fx <= Math.Min(w - 1, alignedCX + 2); fx++)
                    {
                        var (s, u) = EvaluateFeatures(_features, _tapOffset, fData, fChStride, fGOff, fBOff, w, h, fx, fy, 1, candWorld);
                        double gated = u >= MinOccludedRequiredSamples ? s : 0.0;
                        if (gated > reBestScore)
                        {
                            reBestScore = gated;
                            reBestUnocc = u;
                            reBestX = fx;
                            reBestY = fy;
                        }
                    }
                }

                if (reBestScore >= 0.55 && reBestUnocc >= MinOccludedRequiredSamples)
                {
                    _occlusionOffsetRect = candOffset;
                    _occlusionRecalibrationCount = 1;
                    activeOcclusionRect = candWorld;
                    bestX = reBestX;
                    bestY = reBestY;
                    subX = 0.0;
                    subY = 0.0;
                    bestFineRawScore = reBestScore;
                    bestFineUnoccluded = reBestUnocc;
                    weak = false;
                    ResetPostPressIdentityState();
                    break;
                }
            }
        }

        double distinctiveness = Math.Max(0.0, bestFineRawScore - secondPeakScore);
        bool ambiguous = !weak && secondPeakScore > AmbiguityMinSecondPeak && distinctiveness < AmbiguityMargin;

        // Layer B post-press held-state identity AND-veto (skipped while activeOcclusionRect != null).
        if (isHolding && !activeOcclusionRect.HasValue && !weak && !ambiguous)
        {
            _postPressSettledFrames++;
            if (_postPressSettledFrames == 2)
            {
                CapturePostPressCoreFeatures(frame, bestX, bestY);
            }
            else if (_postPressSettledFrames >= 3 && !VerifyPostPressIdentity(frame, bestX, bestY))
            {
                weak = true;
            }
        }

        _consecutiveWeakFrames = weak ? _consecutiveWeakFrames + 1 : 0;
        bool lost = _consecutiveWeakFrames >= ConsecutiveWeakLimit;

        ScreenPoint updatedPoint;
        if (weak)
        {
            updatedPoint = new ScreenPoint(predXf, predYf);
            _velocityTrackerPxPerSec = new ScreenPoint(_velocityTrackerPxPerSec.X * 0.7, _velocityTrackerPxPerSec.Y * 0.7);
        }
        else
        {
            updatedPoint = new ScreenPoint(bestX + subX, bestY + subY);
            _trail.Add(new TrailSample(frameTs, updatedPoint));
            while (_trail.Count > 2 && _trail[1].TimestampSeconds < frameTs - VelocityWindowSeconds)
            {
                _trail.RemoveAt(0);
            }
            if (_trail.Count > 0 && frameTs - _trail[0].TimestampSeconds > 0.001)
            {
                TrailSample baseSample = _trail[0];
                double chordDt = frameTs - baseSample.TimestampSeconds;
                double chordVx = (updatedPoint.X - baseSample.Point.X) / chordDt;
                double chordVy = (updatedPoint.Y - baseSample.Point.Y) / chordDt;
                double blendedVx = _hasVelocitySample ? 0.75 * chordVx + 0.25 * _velocityTrackerPxPerSec.X : chordVx;
                double blendedVy = _hasVelocitySample ? 0.75 * chordVy + 0.25 * _velocityTrackerPxPerSec.Y : chordVy;
                _hasVelocitySample = true;
                _velocityTrackerPxPerSec = ClampTrackerVelocity(new ScreenPoint(blendedVx, blendedVy));
            }
        }

        _currentTrackerPoint = updatedPoint;
        _lastTimestampSeconds = frameTs;
        _lastScore = bestFineRawScore;
        _lastSecondPeakScore = secondPeakScore;
        _lastDistinctiveness = distinctiveness;
        _lastUnoccludedSamples = bestFineUnoccluded;
        _isAmbiguous = ambiguous;
        _isLost = lost;
        _stepsProcessed++;

        string? failureReason = lost ? "lost" : (ambiguous ? "ambiguous" : null);
        return new StepDetail(
            frameTs, _currentTrackerPoint, CurrentGlobalPoint, VelocityPtPerSec,
            bestFineRawScore, secondPeakScore, distinctiveness, bestFineUnoccluded, _features.Count,
            ambiguous, weak, lost, false, failureReason);
    }

    internal StepDetail BootstrapStep(TrackerFrame frame)
    {
        if (!IsValid || _referenceFrame is not TrackerFrame refFrame)
        {
            _isLost = true;
            return new StepDetail(
                frame.TimestampSeconds, _currentTrackerPoint, CurrentGlobalPoint, ScreenPoint.Zero,
                0.0, 0.0, 0.0, 0, _features.Count, false, true, true, false, "insufficient_texture");
        }

        if (!frame.IsValidBuffer || !frame.SameGeometry(refFrame))
        {
            _isLost = true;
            return new StepDetail(
                frame.TimestampSeconds, _currentTrackerPoint, CurrentGlobalPoint, ScreenPoint.Zero,
                0.0, 0.0, 0.0, 0, _features.Count, false, true, true, true, "geometry_changed");
        }

        int w = frame.Width;
        int h = frame.Height;
        int predX = Math.Clamp((int)Math.Round(_currentTrackerPoint.X, MidpointRounding.AwayFromZero), 0, w - 1);
        int predY = Math.Clamp((int)Math.Round(_currentTrackerPoint.Y, MidpointRounding.AwayFromZero), 0, h - 1);
        double boxMaxDim = Math.Max(_targetBoxTracker.Width, _targetBoxTracker.Height);
        int bootstrapRadius = ComputeBootstrapRadiusPx(Math.Max(w, h), boxMaxDim);
        double priorScaleSq = Math.Max(100.0, (double)bootstrapRadius * bootstrapRadius);

        var coarseCandidates = new List<CoarseCandidate>(1024);
        int fineRadius;
        GetPixelFormatLayout(frame, out byte[] fData, out int fChStride, out int fGOff, out int fBOff);

        TrackerFrame? halfFrame = (_halfFeatures.Count >= 8 && w >= 64 && h >= 64) ? Downsample2x(frame) : null;
        if (halfFrame is TrackerFrame hf)
        {
            GetPixelFormatLayout(hf, out byte[] hData, out int hChStride, out int hGOff, out int hBOff);
            int hw = hf.Width;
            int hh = hf.Height;
            int hPredX = Math.Clamp(predX / 2, 0, hw - 1);
            int hPredY = Math.Clamp(predY / 2, 0, hh - 1);
            int hRadius = Math.Max(8, (bootstrapRadius + 1) / 2);
            int hMinX = Math.Max(0, hPredX - hRadius);
            int hMaxX = Math.Min(hw - 1, hPredX + hRadius);
            int hMinY = Math.Max(0, hPredY - hRadius);
            int hMaxY = Math.Min(hh - 1, hPredY + hRadius);
            int hStep = hRadius > 32 ? 2 : 1;
            fineRadius = hStep == 1 ? 2 : 3;

            for (int hy = hMinY; hy <= hMaxY; hy += hStep)
            {
                for (int hx = hMinX; hx <= hMaxX; hx += hStep)
                {
                    var (score, unocc) = EvaluateFeatures(_halfFeatures, 1, hData, hChStride, hGOff, hBOff, hw, hh, hx, hy, 1, null);
                    double gated = unocc >= 4 ? score : 0.0;
                    int fx = Math.Min(w - 1, hx * 2);
                    int fy = Math.Min(h - 1, hy * 2);
                    double dSq = (fx - predX) * (fx - predX) + (fy - predY) * (fy - predY);
                    coarseCandidates.Add(new CoarseCandidate(fx, fy, gated, gated - 0.015 * Math.Min(1.0, dSq / priorScaleSq)));
                }
            }
        }
        else
        {
            int coarseStep = bootstrapRadius > 64 ? 3 : 2;
            int coarseFeatureStride = _features.Count > 64 ? 2 : 1;
            int coarseMinReq = Math.Max(4, MinRequiredSamples / coarseFeatureStride);
            fineRadius = coarseStep;
            int minX = Math.Max(0, predX - bootstrapRadius);
            int maxX = Math.Min(w - 1, predX + bootstrapRadius);
            int minY = Math.Max(0, predY - bootstrapRadius);
            int maxY = Math.Min(h - 1, predY + bootstrapRadius);

            for (int cy = minY; cy <= maxY; cy += coarseStep)
            {
                for (int cx = minX; cx <= maxX; cx += coarseStep)
                {
                    var (score, unocc) = EvaluateFeatures(_features, _tapOffset, fData, fChStride, fGOff, fBOff, w, h, cx, cy, coarseFeatureStride, null);
                    double gated = unocc >= coarseMinReq ? score : 0.0;
                    double dSq = (cx - predX) * (cx - predX) + (cy - predY) * (cy - predY);
                    coarseCandidates.Add(new CoarseCandidate(cx, cy, gated, gated - 0.015 * Math.Min(1.0, dSq / priorScaleSq)));
                }
            }
        }

        double peakSepSq = Math.Pow(Math.Max(6, fineRadius * 2), 2);
        coarseCandidates.Sort(static (a, b) => b.Objective.CompareTo(a.Objective));
        var topCoarsePeaks = new List<CoarseCandidate>(5);
        for (int i = 0; i < coarseCandidates.Count && topCoarsePeaks.Count < 5; i++)
        {
            CoarseCandidate cand = coarseCandidates[i];
            bool tooClose = false;
            for (int j = 0; j < topCoarsePeaks.Count; j++)
            {
                double dx = cand.X - topCoarsePeaks[j].X;
                double dy = cand.Y - topCoarsePeaks[j].Y;
                if (dx * dx + dy * dy < peakSepSq)
                {
                    tooClose = true;
                    break;
                }
            }
            if (!tooClose) topCoarsePeaks.Add(cand);
        }

        double bestFineObjective = double.NegativeInfinity;
        double bestFineRawScore = 0.0;
        int bestFineUnoccluded = 0;
        int bestX = predX;
        int bestY = predY;
        double subX = 0.0;
        double subY = 0.0;
        double secondPeakScore = 0.0;

        var visitedFine = new HashSet<int>(256);
        var fineScoreMap = new Dictionary<int, double>(256);

        void RefineAround(int centerX, int centerY)
        {
            for (int fy = Math.Max(0, centerY - fineRadius); fy <= Math.Min(h - 1, centerY + fineRadius); fy++)
            {
                for (int fx = Math.Max(0, centerX - fineRadius); fx <= Math.Min(w - 1, centerX + fineRadius); fx++)
                {
                    int key = fy * w + fx;
                    if (!visitedFine.Add(key)) continue;
                    var (score, unocc) = EvaluateFeatures(_features, _tapOffset, fData, fChStride, fGOff, fBOff, w, h, fx, fy, 1, null);
                    double gated = unocc >= MinRequiredSamples ? score : 0.0;
                    fineScoreMap[key] = gated;
                    double dSq = (fx - predX) * (fx - predX) + (fy - predY) * (fy - predY);
                    double objective = gated - 0.015 * Math.Min(1.0, dSq / priorScaleSq);
                    if (objective > bestFineObjective)
                    {
                        bestFineObjective = objective;
                        bestFineRawScore = gated;
                        bestFineUnoccluded = unocc;
                        bestX = fx;
                        bestY = fy;
                    }
                }
            }
        }

        for (int i = 0; i < topCoarsePeaks.Count; i++)
        {
            RefineAround(topCoarsePeaks[i].X, topCoarsePeaks[i].Y);
        }
        RefineAround(predX, predY);

        double EvalAt(int x, int y)
        {
            if (fineScoreMap.TryGetValue(y * w + x, out double cached)) return cached;
            var (s, u) = EvaluateFeatures(_features, _tapOffset, fData, fChStride, fGOff, fBOff, w, h, x, y, 1, null);
            return u >= MinRequiredSamples ? s : 0.0;
        }

        if (bestX > 0 && bestX < w - 1)
        {
            double sL = EvalAt(bestX - 1, bestY);
            double sR = EvalAt(bestX + 1, bestY);
            double sC = bestFineRawScore;
            double denom = sL - 2.0 * sC + sR;
            if (sL < sC && sR < sC && Math.Abs(denom) > 1e-6)
            {
                subX = Math.Clamp(0.5 * (sL - sR) / denom, -0.5, 0.5);
            }
        }
        if (bestY > 0 && bestY < h - 1)
        {
            double sU = EvalAt(bestX, bestY - 1);
            double sD = EvalAt(bestX, bestY + 1);
            double sC = bestFineRawScore;
            double denom = sU - 2.0 * sC + sD;
            if (sU < sC && sD < sC && Math.Abs(denom) > 1e-6)
            {
                subY = Math.Clamp(0.5 * (sU - sD) / denom, -0.5, 0.5);
            }
        }

        double minSep = Math.Max(6.0, 0.20 * boxMaxDim);
        double minSepSq = minSep * minSep;
        var runnerUps = new List<CoarseCandidate>(4);
        for (int i = 0; i < coarseCandidates.Count; i++)
        {
            CoarseCandidate cand = coarseCandidates[i];
            double dx = cand.X - bestX;
            double dy = cand.Y - bestY;
            if (dx * dx + dy * dy < minSepSq) continue;
            if (runnerUps.Count < 4)
            {
                runnerUps.Add(cand);
                runnerUps.Sort(static (a, b) => b.RawScore.CompareTo(a.RawScore));
            }
            else if (cand.RawScore > runnerUps[^1].RawScore)
            {
                runnerUps[^1] = cand;
                runnerUps.Sort(static (a, b) => b.RawScore.CompareTo(a.RawScore));
            }
        }

        for (int i = 0; i < runnerUps.Count; i++)
        {
            CoarseCandidate cand = runnerUps[i];
            for (int ry = Math.Max(0, cand.Y - 2); ry <= Math.Min(h - 1, cand.Y + 2); ry++)
            {
                for (int rx = Math.Max(0, cand.X - 2); rx <= Math.Min(w - 1, cand.X + 2); rx++)
                {
                    double dx = rx - bestX;
                    double dy = ry - bestY;
                    if (dx * dx + dy * dy < minSepSq) continue;
                    var (s, u) = EvaluateFeatures(_features, _tapOffset, fData, fChStride, fGOff, fBOff, w, h, rx, ry, 1, null);
                    double gated = u >= MinRequiredSamples ? s : 0.0;
                    if (gated > secondPeakScore) secondPeakScore = gated;
                }
            }
        }

        double distinctiveness = Math.Max(0.0, bestFineRawScore - secondPeakScore);
        bool weak = bestFineRawScore < BootstrapWeakThreshold || bestFineUnoccluded < MinRequiredSamples;
        bool ambiguous = !weak && secondPeakScore > AmbiguityMinSecondPeak && distinctiveness < BootstrapAmbiguityMargin;
        bool lost = weak;

        if (!weak && !ambiguous)
        {
            _currentTrackerPoint = new ScreenPoint(bestX + subX, bestY + subY);
            _lastTimestampSeconds = frame.TimestampSeconds;
            _lastScore = bestFineRawScore;
            _lastSecondPeakScore = secondPeakScore;
            _lastDistinctiveness = distinctiveness;
            _lastUnoccludedSamples = bestFineUnoccluded;
            _consecutiveWeakFrames = 0;
            _isAmbiguous = false;
            _isLost = false;
            _stepsProcessed++;
            ResetVelocityAndTrail(frame.TimestampSeconds);
        }
        else
        {
            _lastScore = bestFineRawScore;
            _lastSecondPeakScore = secondPeakScore;
            _lastDistinctiveness = distinctiveness;
            _lastUnoccludedSamples = bestFineUnoccluded;
            _isAmbiguous = ambiguous;
            _isLost = lost;
        }

        string? failureReason = lost ? "lost" : (ambiguous ? "ambiguous" : null);
        return new StepDetail(
            frame.TimestampSeconds, _currentTrackerPoint, CurrentGlobalPoint, VelocityPtPerSec,
            bestFineRawScore, secondPeakScore, distinctiveness, bestFineUnoccluded, _features.Count,
            ambiguous, weak, lost, false, failureReason);
    }

    internal void ExpandCoMovingRigidCarrier(
        TrackerFrame referenceFrame,
        TrackerFrame movedFrame,
        ScreenPoint movedTrackerPoint,
        TrackerFrame? midFrame = null,
        ScreenPoint? midTrackerPoint = null)
    {
        if (!IsValid
            || _referenceFrame is not TrackerFrame selfRef
            || !referenceFrame.IsValidBuffer
            || !movedFrame.IsValidBuffer
            || !referenceFrame.SameGeometry(movedFrame)
            || !referenceFrame.SameGeometry(selfRef))
        {
            return;
        }

        double disp = Hypot(
            movedTrackerPoint.X - _referenceAnchorTracker.X,
            movedTrackerPoint.Y - _referenceAnchorTracker.Y);
        if (disp < MinCarrierDisplacementPx)
        {
            return;
        }

        bool hasMid = midFrame is TrackerFrame mfChk
            && midTrackerPoint is ScreenPoint mpChk
            && mfChk.IsValidBuffer
            && mfChk.SameGeometry(referenceFrame)
            && mfChk.CapturedUptimeNs > referenceFrame.CapturedUptimeNs
            && mfChk.CapturedUptimeNs < movedFrame.CapturedUptimeNs;
        byte[]? midData = null;
        int midChStride = 1, midGOff = 0, midBOff = 0, midX = 0, midY = 0;
        if (hasMid)
        {
            GetPixelFormatLayout(midFrame!.Value, out midData, out midChStride, out midGOff, out midBOff);
            midX = (int)Math.Round(midTrackerPoint!.Value.X, MidpointRounding.AwayFromZero);
            midY = (int)Math.Round(midTrackerPoint!.Value.Y, MidpointRounding.AwayFromZero);
        }

        int w = referenceFrame.Width;
        int h = referenceFrame.Height;
        int refX = (int)Math.Round(_referenceAnchorTracker.X, MidpointRounding.AwayFromZero);
        int refY = (int)Math.Round(_referenceAnchorTracker.Y, MidpointRounding.AwayFromZero);
        int movX = (int)Math.Round(movedTrackerPoint.X, MidpointRounding.AwayFromZero);
        int movY = (int)Math.Round(movedTrackerPoint.Y, MidpointRounding.AwayFromZero);

        int coreHalfW = Math.Max(6, (int)Math.Round(_targetBoxTracker.Width * 0.5, MidpointRounding.AwayFromZero));
        int coreHalfH = Math.Max(6, (int)Math.Round(_targetBoxTracker.Height * 0.5, MidpointRounding.AwayFromZero));
        int maxRadius = Math.Min(
            (int)(Math.Max(w, h) * 0.28),
            Math.Max(120, (int)Math.Round(Math.Max(_targetBoxTracker.Width, _targetBoxTracker.Height) * 2.5, MidpointRounding.AwayFromZero)));
        int scanHalfW = Math.Max(coreHalfW + 24, maxRadius);
        int scanHalfH = Math.Max(coreHalfH + 24, maxRadius);
        int carrierStep = Math.Max(6, Math.Min(10, maxRadius / 14));
        const int subStep = 2;
        int margin = _tapOffset + 1;

        GetPixelFormatLayout(referenceFrame, out byte[] refData, out int rChStride, out int rGOff, out int rBOff);
        GetPixelFormatLayout(movedFrame, out byte[] movData, out int mChStride, out int mGOff, out int mBOff);
        int rTapStep = _tapOffset * rChStride;
        int rRowTapStep = _tapOffset * w * rChStride;
        int mTapStep = _tapOffset * mChStride;
        int mRowTapStep = _tapOffset * w * mChStride;
        int midTapStep = _tapOffset * midChStride;
        int midRowTapStep = _tapOffset * w * midChStride;

        var occupiedKeys = new HashSet<int>(_features.Count + 256);
        for (int i = 0; i < _features.Count; i++)
        {
            int px = refX + _features[i].Ox;
            int py = refY + _features[i].Oy;
            if ((uint)px < (uint)w && (uint)py < (uint)h)
            {
                occupiedKeys.Add(py * w + px);
            }
        }

        var candidates = new List<Feature>(256);
        for (int dy = -scanHalfH; dy <= scanHalfH; dy += carrierStep)
        {
            for (int dx = -scanHalfW; dx <= scanHalfW; dx += carrierStep)
            {
                int bestGrad = (int)StrongGradientThreshold - 1;
                int bestOx = 0;
                int bestOy = 0;
                bool found = false;

                for (int j = 0; j < carrierStep; j += subStep)
                {
                    int oy = dy + j;
                    if (Math.Abs(oy) > scanHalfH) continue;
                    int refPy = refY + oy;
                    int movPy = movY + oy;
                    if (refPy < margin || refPy >= h - margin || movPy < margin || movPy >= h - margin) continue;
                    int refRow = refPy * w;

                    for (int i = 0; i < carrierStep; i += subStep)
                    {
                        int ox = dx + i;
                        if (Math.Abs(ox) > scanHalfW || (Math.Abs(ox) <= coreHalfW && Math.Abs(oy) <= coreHalfH)) continue;
                        int refPx = refX + ox;
                        int movPx = movX + ox;
                        if (refPx < margin || refPx >= w - margin || movPx < margin || movPx >= w - margin) continue;

                        int baseIdx = (refRow + refPx) * rChStride;
                        int iL = baseIdx - rTapStep;
                        int iR = baseIdx + rTapStep;
                        int iU = baseIdx - rRowTapStep;
                        int iD = baseIdx + rRowTapStep;
                        int g =
                            Math.Abs(refData[iR] - refData[iL]) +
                            Math.Abs(refData[iR + rGOff] - refData[iL + rGOff]) +
                            Math.Abs(refData[iR + rBOff] - refData[iL + rBOff]) +
                            Math.Abs(refData[iD] - refData[iU]) +
                            Math.Abs(refData[iD + rGOff] - refData[iU + rGOff]) +
                            Math.Abs(refData[iD + rBOff] - refData[iU + rBOff]);
                        if (g > bestGrad)
                        {
                            bestGrad = g;
                            bestOx = ox;
                            bestOy = oy;
                            found = true;
                        }
                    }
                }

                if (!found) continue;
                int fRefPx = refX + bestOx;
                int fRefPy = refY + bestOy;
                int key = fRefPy * w + fRefPx;
                if (!occupiedKeys.Add(key)) continue;

                int fBase = key * rChStride;
                int fL = fBase - rTapStep;
                int fR = fBase + rTapStep;
                int fU = fBase - rRowTapStep;
                int fD = fBase + rRowTapStep;

                int lR = refData[fL], lG = refData[fL + rGOff], lB = refData[fL + rBOff];
                int rR = refData[fR], rG = refData[fR + rGOff], rB = refData[fR + rBOff];
                int uR = refData[fU], uG = refData[fU + rGOff], uB = refData[fU + rBOff];
                int dR = refData[fD], dG = refData[fD + rGOff], dB = refData[fD + rBOff];
                int gxR = rR - lR, gxG = rG - lG, gxB = rB - lB;
                int gyR = dR - uR, gyG = dG - uG, gyB = dB - uB;
                double gradNorm = Math.Sqrt(gxR * gxR + gxG * gxG + gxB * gxB + gyR * gyR + gyG * gyG + gyB * gyB);

                var cand = new Feature
                {
                    Ox = bestOx,
                    Oy = bestOy,
                    Weight = 1.0,
                    IsOuterMargin = false,
                    IsInnerRim = true,
                    RInf = 1.0,
                    LR = lR, LG = lG, LB = lB,
                    RR = rR, RG = rG, RB = rB,
                    UR = uR, UG = uG, UB = uB,
                    DR = dR, DG = dG, DB = dB,
                    GxR = gxR, GxG = gxG, GxB = gxB,
                    GyR = gyR, GyG = gyG, GyB = gyB,
                    GradNorm = gradNorm,
                };

                double oldSim = SingleFeatureSimilarity(in cand, movData, mChStride, mGOff, mBOff, w, fRefPx, fRefPy, mTapStep, mRowTapStep);
                double refAtMovedSim = SingleFeatureSimilarity(in cand, refData, rChStride, rGOff, rBOff, w, movX + bestOx, movY + bestOy, rTapStep, rRowTapStep);
                if (oldSim >= 0.45 && refAtMovedSim >= 0.45) continue;

                double bestMovedSim = 0.0;
                int movBaseX = movX + bestOx;
                int movBaseY = movY + bestOy;
                for (int ndy = -1; ndy <= 1; ndy++)
                {
                    int mpy = movBaseY + ndy;
                    if (mpy < margin || mpy >= h - margin) continue;
                    for (int ndx = -1; ndx <= 1; ndx++)
                    {
                        int mpx = movBaseX + ndx;
                        if (mpx < margin || mpx >= w - margin) continue;
                        double sim = SingleFeatureSimilarity(in cand, movData, mChStride, mGOff, mBOff, w, mpx, mpy, mTapStep, mRowTapStep);
                        if (sim > bestMovedSim) bestMovedSim = sim;
                    }
                }
                if (bestMovedSim < 0.72) continue;

                if (midData is not null)
                {
                    double bestMidSim = 0.0;
                    int midBaseX = midX + bestOx;
                    int midBaseY = midY + bestOy;
                    for (int ndy = -1; ndy <= 1; ndy++)
                    {
                        int mpy = midBaseY + ndy;
                        if (mpy < margin || mpy >= h - margin) continue;
                        for (int ndx = -1; ndx <= 1; ndx++)
                        {
                            int mpx = midBaseX + ndx;
                            if (mpx < margin || mpx >= w - margin) continue;
                            double sim = SingleFeatureSimilarity(in cand, midData, midChStride, midGOff, midBOff, w, mpx, mpy, midTapStep, midRowTapStep);
                            if (sim > bestMidSim) bestMidSim = sim;
                        }
                    }
                    if (bestMidSim < 0.65) continue;
                }

                cand.Weight = Math.Min(1.0, bestGrad / 220.0) * bestMovedSim;
                candidates.Add(cand);
            }
        }

        if (candidates.Count == 0) return;

        // Spatial connectivity BFS seeded from target box.
        double connectDist = Math.Max(28, carrierStep * 4);
        double connectDistSq = connectDist * connectDist;
        bool[] isConnected = new bool[candidates.Count];
        var bfsQueue = new List<int>(candidates.Count);

        for (int idx = 0; idx < candidates.Count; idx++)
        {
            Feature c = candidates[idx];
            double boxDx = Math.Max(0.0, Math.Abs(c.Ox) - coreHalfW);
            double boxDy = Math.Max(0.0, Math.Abs(c.Oy) - coreHalfH);
            if (boxDx * boxDx + boxDy * boxDy <= connectDistSq)
            {
                isConnected[idx] = true;
                bfsQueue.Add(idx);
            }
        }

        for (int head = 0; head < bfsQueue.Count; head++)
        {
            Feature u = candidates[bfsQueue[head]];
            for (int vIdx = 0; vIdx < candidates.Count; vIdx++)
            {
                if (isConnected[vIdx]) continue;
                Feature v = candidates[vIdx];
                double ddx = v.Ox - u.Ox;
                double ddy = v.Oy - u.Oy;
                if (ddx * ddx + ddy * ddy <= connectDistSq)
                {
                    isConnected[vIdx] = true;
                    bfsQueue.Add(vIdx);
                }
            }
        }

        if (bfsQueue.Count == 0) return;

        var connected = new List<Feature>(bfsQueue.Count);
        for (int i = 0; i < bfsQueue.Count; i++) connected.Add(candidates[bfsQueue[i]]);

        // 4-quadrant radial-band stratified selection (up to 16 per quadrant, 10 outer + 6 inner, max 64 total).
        var q0 = new List<Feature>();
        var q1 = new List<Feature>();
        var q2 = new List<Feature>();
        var q3 = new List<Feature>();
        for (int i = 0; i < connected.Count; i++)
        {
            Feature f = connected[i];
            if (f.Ox >= 0 && f.Oy >= 0) q0.Add(f);
            else if (f.Ox < 0 && f.Oy >= 0) q1.Add(f);
            else if (f.Ox < 0 && f.Oy < 0) q2.Add(f);
            else q3.Add(f);
        }

        const int maxCarrierCount = 64;
        const int perQuadQuota = 16;
        const int outerBandQuota = 10;

        static int ByWeightThenRadiusDesc(Feature a, Feature b)
        {
            if (Math.Abs(a.Weight - b.Weight) > 0.05) return b.Weight.CompareTo(a.Weight);
            return (b.Ox * b.Ox + b.Oy * b.Oy).CompareTo(a.Ox * a.Ox + a.Oy * a.Oy);
        }

        var selectedCarrier = new List<Feature>(Math.Min(connected.Count, maxCarrierCount));
        var overflow = new List<Feature>();
        foreach (var quad in new[] { q0, q1, q2, q3 })
        {
            if (quad.Count == 0) continue;
            double minR = double.PositiveInfinity;
            double maxR = 0.0;
            for (int i = 0; i < quad.Count; i++)
            {
                double r = Hypot(quad[i].Ox, quad[i].Oy);
                if (r < minR) minR = r;
                if (r > maxR) maxR = r;
            }
            double midR = 0.5 * (minR + maxR);
            var outerBand = new List<Feature>();
            var innerBand = new List<Feature>();
            for (int i = 0; i < quad.Count; i++)
            {
                if (Hypot(quad[i].Ox, quad[i].Oy) >= midR) outerBand.Add(quad[i]);
                else innerBand.Add(quad[i]);
            }
            outerBand.Sort(ByWeightThenRadiusDesc);
            innerBand.Sort(static (a, b) => b.Weight.CompareTo(a.Weight));

            var quadPicked = new List<Feature>(Math.Min(quad.Count, perQuadQuota));
            int takeOuter = Math.Min(outerBand.Count, outerBandQuota);
            quadPicked.AddRange(outerBand.GetRange(0, takeOuter));
            int innerBudget = Math.Min(innerBand.Count, perQuadQuota - quadPicked.Count);
            quadPicked.AddRange(innerBand.GetRange(0, innerBudget));

            int remOuterStart = takeOuter;
            if (quadPicked.Count < perQuadQuota && outerBand.Count > remOuterStart)
            {
                int extra = Math.Min(perQuadQuota - quadPicked.Count, outerBand.Count - remOuterStart);
                quadPicked.AddRange(outerBand.GetRange(remOuterStart, extra));
                remOuterStart += extra;
            }

            selectedCarrier.AddRange(quadPicked);
            if (outerBand.Count > remOuterStart) overflow.AddRange(outerBand.GetRange(remOuterStart, outerBand.Count - remOuterStart));
            if (innerBand.Count > innerBudget) overflow.AddRange(innerBand.GetRange(innerBudget, innerBand.Count - innerBudget));
        }

        if (selectedCarrier.Count < maxCarrierCount && overflow.Count > 0)
        {
            overflow.Sort(ByWeightThenRadiusDesc);
            int extra = Math.Min(maxCarrierCount - selectedCarrier.Count, overflow.Count);
            selectedCarrier.AddRange(overflow.GetRange(0, extra));
        }

        if (selectedCarrier.Count == 0) return;

        int existingBudget = Math.Max(64, MaxFeatures - selectedCarrier.Count);
        var existingInside = new List<Feature>();
        var existingOuter = new List<Feature>();
        for (int i = 0; i < _features.Count; i++)
        {
            if (_features[i].IsOuterMargin) existingOuter.Add(_features[i]);
            else existingInside.Add(_features[i]);
        }
        existingInside.Sort(static (a, b) => b.Weight.CompareTo(a.Weight));
        existingOuter.Sort(static (a, b) => b.Weight.CompareTo(a.Weight));

        var keptExisting = new List<Feature>(Math.Min(_features.Count, existingBudget));
        int takeInside = Math.Min(existingInside.Count, existingBudget);
        keptExisting.AddRange(existingInside.GetRange(0, takeInside));
        if (keptExisting.Count < existingBudget && existingOuter.Count > 0)
        {
            int takeOuter = Math.Min(existingBudget - keptExisting.Count, existingOuter.Count);
            keptExisting.AddRange(existingOuter.GetRange(0, takeOuter));
        }

        double maxAbsOx = coreHalfW;
        double maxAbsOy = coreHalfH;
        for (int i = 0; i < selectedCarrier.Count; i++)
        {
            maxAbsOx = Math.Max(maxAbsOx, Math.Abs(selectedCarrier[i].Ox));
            maxAbsOy = Math.Max(maxAbsOy, Math.Abs(selectedCarrier[i].Oy));
        }
        _targetBoxTracker = new ScreenSize(
            Math.Min(MaxBoxWidth, Math.Max(_targetBoxTracker.Width, maxAbsOx * 2.0)),
            Math.Min(MaxBoxHeight, Math.Max(_targetBoxTracker.Height, maxAbsOy * 2.0)));

        _features.Clear();
        _features.AddRange(keptExisting);
        _features.AddRange(selectedCarrier);
        _features.Sort(static (a, b) => b.Weight.CompareTo(a.Weight));
        if (_features.Count > MaxFeatures)
        {
            _features.RemoveRange(MaxFeatures, _features.Count - MaxFeatures);
        }

        _carrierFeatureCount = selectedCarrier.Count;
        _lastUnoccludedSamples = _features.Count;
        RebuildHalfFeaturesFromVerified(keptExisting, selectedCarrier);
    }

    private void RebuildHalfFeaturesFromVerified(List<Feature> keptExisting, List<Feature> carrier)
    {
        if (_referenceFrame is not TrackerFrame refFrame
            || Math.Min(_targetBoxTracker.Width, _targetBoxTracker.Height) < 24.0
            || refFrame.Width < 64
            || refFrame.Height < 64)
        {
            return;
        }

        TrackerFrame? halfRefOpt = Downsample2x(refFrame);
        if (halfRefOpt is not TrackerFrame halfRef) return;

        int hw = halfRef.Width;
        int hh = halfRef.Height;
        int halfAnchorX = (int)Math.Round(_referenceAnchorTracker.X * 0.5, MidpointRounding.AwayFromZero);
        int halfAnchorY = (int)Math.Round(_referenceAnchorTracker.Y * 0.5, MidpointRounding.AwayFromZero);
        const int hMargin = 2;
        GetPixelFormatLayout(halfRef, out byte[] data, out int chStride, out int gOff, out int bOff);
        int tapStep = chStride;
        int rowTapStep = hw * chStride;

        var seen = new HashSet<int>(64);
        List<Feature> SampleList(List<Feature> source, int limit)
        {
            var sorted = new List<Feature>(source);
            sorted.Sort(static (a, b) => b.Weight.CompareTo(a.Weight));
            var outList = new List<Feature>(limit);
            for (int i = 0; i < sorted.Count && outList.Count < limit; i++)
            {
                Feature f = sorted[i];
                int hox = (int)Math.Round(f.Ox * 0.5, MidpointRounding.AwayFromZero);
                int hoy = (int)Math.Round(f.Oy * 0.5, MidpointRounding.AwayFromZero);
                int px = halfAnchorX + hox;
                int py = halfAnchorY + hoy;
                if (px < hMargin || px >= hw - hMargin || py < hMargin || py >= hh - hMargin) continue;
                int key = py * hw + px;
                if (!seen.Add(key)) continue;

                int baseIdx = key * chStride;
                int iL = baseIdx - tapStep;
                int iR = baseIdx + tapStep;
                int iU = baseIdx - rowTapStep;
                int iD = baseIdx + rowTapStep;
                int lR = data[iL], lG = data[iL + gOff], lB = data[iL + bOff];
                int rR = data[iR], rG = data[iR + gOff], rB = data[iR + bOff];
                int uR = data[iU], uG = data[iU + gOff], uB = data[iU + bOff];
                int dR = data[iD], dG = data[iD + gOff], dB = data[iD + bOff];
                int gxR = rR - lR, gxG = rG - lG, gxB = rB - lB;
                int gyR = dR - uR, gyG = dG - uG, gyB = dB - uB;
                double gradNorm = Math.Sqrt(gxR * gxR + gxG * gxG + gxB * gxB + gyR * gyR + gyG * gyG + gyB * gyB);

                outList.Add(new Feature
                {
                    Ox = hox,
                    Oy = hoy,
                    Weight = f.Weight,
                    IsOuterMargin = f.IsOuterMargin,
                    IsInnerRim = f.IsInnerRim,
                    RInf = f.RInf,
                    LR = lR, LG = lG, LB = lB,
                    RR = rR, RG = rG, RB = rB,
                    UR = uR, UG = uG, UB = uB,
                    DR = dR, DG = dG, DB = dB,
                    GxR = gxR, GxG = gxG, GxB = gxB,
                    GyR = gyR, GyG = gyG, GyB = gyB,
                    GradNorm = gradNorm,
                });
            }
            return outList;
        }

        int halfMax = (int)HalfResThreshold;
        var rebuilt = SampleList(carrier, halfMax / 2);
        rebuilt.AddRange(SampleList(keptExisting, Math.Max(0, halfMax - rebuilt.Count)));
        if (rebuilt.Count >= 8)
        {
            rebuilt.Sort(static (a, b) => b.Weight.CompareTo(a.Weight));
            _halfFeatures.Clear();
            _halfFeatures.AddRange(rebuilt);
        }
    }

    private ScreenPoint ClampTrackerVelocity(ScreenPoint trackerVel)
    {
        if (_referenceFrame is not TrackerFrame refFrame) return trackerVel;
        ScreenPoint globalVel = refFrame.TrackerVelocityToGlobal(trackerVel);
        double speed = Hypot(globalVel.X, globalVel.Y);
        if (!double.IsFinite(speed) || speed <= MaxVelocityPtPerSec)
        {
            return trackerVel;
        }
        double scale = MaxVelocityPtPerSec / speed;
        return new ScreenPoint(trackerVel.X * scale, trackerVel.Y * scale);
    }
}

/// <summary>Termination reason for <see cref="VisualFollowSession"/> and <see cref="VisualFollowController"/>.</summary>
public enum VisualFollowStopReason
{
    /// <summary>Target tracking lost after consecutive weak frames or failed catch-up.</summary>
    Lost,
    /// <summary>Multiple competing peaks prevented unambiguous tracking.</summary>
    Ambiguous,
    /// <summary>No fresh frames arrived within the stall timeout window.</summary>
    Stall,
    /// <summary>Target or lead-projected point left frame bounds.</summary>
    OutOfBounds,
    /// <summary>Session reached its maximum allowed duration.</summary>
    Timeout,
    /// <summary>Stopped explicitly by an external caller.</summary>
    ExternalStop,
    /// <summary>Stopped immediately by a semantic speech STOP command.</summary>
    SpeechStop,
    /// <summary>Stopped immediately by a semantic speech release command.</summary>
    SpeechRelease,
    /// <summary>Stopped due to physical Escape key press.</summary>
    EscapeKey,
    /// <summary>Stopped because <see cref="LiveDispatchGate"/> paused or cancelled.</summary>
    GateCancelled,
    /// <summary>Superseded by a newer visual follow session.</summary>
    Superseded,
    /// <summary>Frame dimensions or screen bounds changed mid-session.</summary>
    GeometryChanged,
    /// <summary>Input dispatch or ownership verification failed.</summary>
    DispatchError,
    /// <summary>Target region lacked sufficient visual texture or frame was invalid.</summary>
    InsufficientTexture,
    /// <summary>Reference frame was too old to bootstrap or catch up safely.</summary>
    StaleReference,
    /// <summary>Host session or controller closed/disposed.</summary>
    Closed,
}

/// <summary>Immutable point-in-time state snapshot of a <see cref="VisualFollowSession"/>.</summary>
public sealed record VisualFollowSnapshot(
    bool Active,
    Guid? Owner,
    ulong Epoch,
    string? Label,
    double StartedAtSeconds,
    double MaxDurationSeconds,
    bool Hold,
    PointerButton Button,
    ScreenPoint LastGlobalPoint,
    ScreenPoint VelocityPtPerSec,
    int SamplesTracked,
    double LastScore,
    VisualFollowStopReason? StopReason);

/// <summary>Result returned by <c>Start</c> / <c>StartAsync</c>.</summary>
public sealed record VisualFollowStartOutcome(
    bool Accepted,
    Guid? Owner,
    ulong Epoch,
    ScreenPoint? InitialGlobalPoint,
    int CatchUpSteps,
    double Score,
    string? RejectReason);

/// <summary>Result returned by <c>Observe</c> / <c>OnPictureFrameAsync</c>.</summary>
public sealed record VisualFollowObserveOutcome(
    bool Continued,
    ScreenPoint? NextGlobalPoint,
    double Score,
    VisualFollowStopReason? StopReason);

/// <summary>
/// Epoch- and owner-fenced visual follow state machine managing bootstrap re-acquisition,
/// catch-up replay, rigid-carrier expansion, stall watchdog (~80ms polling cadence),
/// duration limits, and fail-closed termination.
/// </summary>
public sealed class VisualFollowSession
{
    /// <summary>Minimum allowed session duration in seconds.</summary>
    public const double MinDurationSeconds = 0.250;

    /// <summary>Default session duration in seconds.</summary>
    public const double DefaultDurationSeconds = 15.0;

    /// <summary>Maximum allowed session duration in seconds.</summary>
    public const double MaxDurationSeconds = 30.0;

    /// <summary>Maximum allowed gap between consecutive live frames before stalling.</summary>
    public const double StallTimeoutSeconds = 0.350;

    /// <summary>Minimum gap triggering one-shot coarse-pyramid bootstrap re-acquisition.</summary>
    public const double MinBootstrapGapSeconds = 0.350;

    /// <summary>Maximum reference frame age eligible for bootstrap re-acquisition.</summary>
    public const double MaxBootstrapGapSeconds = 4.0;

    /// <summary>Recommended watchdog polling interval in seconds (~80ms).</summary>
    public const double WatchdogIntervalSeconds = 0.080;

    private readonly object _lock = new();
    private bool _active;
    private Guid? _owner;
    private ulong _epoch;
    private string? _label;
    private double _startedAtSeconds;
    private double _maxDurationSeconds = DefaultDurationSeconds;
    private bool _hold;
    private PointerButton _button = PointerButton.Left;
    private ScreenPoint _lastGlobalPoint = ScreenPoint.Zero;
    private ScreenPoint _velocityPtPerSec = ScreenPoint.Zero;
    private int _samplesTracked;
    private double _lastScore;
    private double _lastFrameTimestampSeconds;
    private VisualFollowStopReason? _stopReason;
    private AdaptiveVisualTracker? _tracker;

    internal bool IsActive
    {
        get { lock (_lock) return _active; }
    }

    internal Guid? ActiveOwner
    {
        get { lock (_lock) return _owner; }
    }

    /// <summary>Returns a thread-safe snapshot of the current session state.</summary>
    public VisualFollowSnapshot GetSnapshot()
    {
        lock (_lock)
        {
            return new VisualFollowSnapshot(
                _active,
                _owner,
                _epoch,
                _label,
                _startedAtSeconds,
                _maxDurationSeconds,
                _hold,
                _button,
                _lastGlobalPoint,
                _velocityPtPerSec,
                _samplesTracked,
                _lastScore,
                _stopReason);
        }
    }

    /// <summary>
    /// Starts an owner-fenced visual follow session from <paramref name="referenceFrame"/>,
    /// running optional bootstrap re-acquisition, catch-up replay, and rigid-carrier expansion.
    /// </summary>
    public VisualFollowStartOutcome Start(
        Guid owner,
        TrackerFrame referenceFrame,
        IReadOnlyList<TrackerFrame> bootstrapFrames,
        ScreenPoint targetGlobal,
        bool hold,
        PointerButton button,
        double maxDurationSeconds,
        double nowSeconds,
        string? label = null,
        double? boxWidthPx = null,
        double? boxHeightPx = null)
    {
        ulong initialEpoch;
        lock (_lock)
        {
            initialEpoch = _epoch;
        }

        VisualFollowStartOutcome Reject(VisualFollowStopReason reason) =>
            new(false, null, initialEpoch, null, 0, 0.0, ToReasonToken(reason));

        if (!referenceFrame.IsValidBuffer)
        {
            return Reject(VisualFollowStopReason.InsufficientTexture);
        }
        if (!targetGlobal.IsFinite || !referenceFrame.FrameBoundsPx.InsetBy(-1.0, -1.0).Contains(targetGlobal))
        {
            return Reject(VisualFollowStopReason.OutOfBounds);
        }

        double refTs = referenceFrame.TimestampSeconds;
        if (nowSeconds - refTs > MaxBootstrapGapSeconds)
        {
            return Reject(VisualFollowStopReason.StaleReference);
        }

        var bufferedAfter = new List<TrackerFrame>();
        if (bootstrapFrames is not null)
        {
            for (int i = 0; i < bootstrapFrames.Count; i++)
            {
                TrackerFrame f = bootstrapFrames[i];
                if (f.IsValidBuffer
                    && f.CapturedUptimeNs > referenceFrame.CapturedUptimeNs
                    && f.TimestampSeconds <= nowSeconds + 1e-6)
                {
                    bufferedAfter.Add(f);
                }
            }
            bufferedAfter.Sort(static (a, b) => a.CapturedUptimeNs.CompareTo(b.CapturedUptimeNs));
        }

        TrackerFrame latest = bufferedAfter.Count > 0 ? bufferedAfter[^1] : referenceFrame;
        if (nowSeconds - latest.TimestampSeconds > StallTimeoutSeconds)
        {
            return Reject(bufferedAfter.Count == 0 ? VisualFollowStopReason.StaleReference : VisualFollowStopReason.Stall);
        }

        var newTracker = new AdaptiveVisualTracker();
        TrackerFrame? latestOpt = bufferedAfter.Count > 0 ? bufferedAfter[^1] : null;
        if (!newTracker.InitializeInternal(referenceFrame, targetGlobal, boxWidthPx, boxHeightPx, latestOpt))
        {
            return Reject(VisualFollowStopReason.InsufficientTexture);
        }

        int catchUpSteps = 0;
        TrackerFrame? maxMovedFrame = null;
        ScreenPoint? maxMovedPoint = null;
        double maxMovedDisp = 0.0;
        TrackerFrame? latestMovedFrame = null;
        ScreenPoint? latestMovedPoint = null;
        TrackerFrame? midMovedFrame = null;
        ScreenPoint? midMovedPoint = null;

        if (bufferedAfter.Count > 0)
        {
            TrackerFrame first = bufferedAfter[0];
            double initialGap = first.TimestampSeconds - refTs;
            if (initialGap > MinBootstrapGapSeconds && initialGap <= MaxBootstrapGapSeconds)
            {
                AdaptiveVisualTracker.StepDetail boot = newTracker.BootstrapStep(first);
                catchUpSteps++;
                if (boot.GeometryChanged) return Reject(VisualFollowStopReason.GeometryChanged);
                if (boot.Ambiguous) return Reject(VisualFollowStopReason.Ambiguous);
                if (boot.Lost || boot.Weak) return Reject(VisualFollowStopReason.Lost);

                newTracker.ResetVelocityAndTrail(first.TimestampSeconds);
                double bootDisp = Math.Sqrt(
                    Math.Pow(boot.TrackerPoint.X - newTracker.ReferenceAnchorTracker.X, 2) +
                    Math.Pow(boot.TrackerPoint.Y - newTracker.ReferenceAnchorTracker.Y, 2));
                maxMovedFrame = first;
                maxMovedPoint = boot.TrackerPoint;
                maxMovedDisp = bootDisp;
                latestMovedFrame = first;
                latestMovedPoint = boot.TrackerPoint;

                if (bufferedAfter.Count > 1)
                {
                    var tail = bufferedAfter.GetRange(1, bufferedAfter.Count - 1);
                    AdaptiveVisualTracker.CatchUpInternalResult catchUp =
                        newTracker.CatchUpWithCarrierAnchorInternal(tail, StallTimeoutSeconds, null);
                    catchUpSteps += catchUp.StepsReplayed;
                    if (!catchUp.Succeeded)
                    {
                        return Reject(ParseReasonToken(catchUp.FailureReason));
                    }
                    if (catchUp.MaxMovedFrame is TrackerFrame mf && catchUp.MaxMovedPoint is ScreenPoint mp && catchUp.MaxDisplacement > maxMovedDisp)
                    {
                        maxMovedFrame = mf;
                        maxMovedPoint = mp;
                        maxMovedDisp = catchUp.MaxDisplacement;
                    }
                    if (catchUp.MidFrame is TrackerFrame midF && catchUp.MidPoint is ScreenPoint midP)
                    {
                        midMovedFrame = midF;
                        midMovedPoint = midP;
                    }
                    else
                    {
                        midMovedFrame = first;
                        midMovedPoint = boot.TrackerPoint;
                    }
                    latestMovedFrame = tail[^1];
                    latestMovedPoint = newTracker.CurrentTrackerPoint;
                }
            }
            else
            {
                AdaptiveVisualTracker.CatchUpInternalResult catchUp =
                    newTracker.CatchUpWithCarrierAnchorInternal(bufferedAfter, StallTimeoutSeconds, null);
                catchUpSteps = catchUp.StepsReplayed;
                if (!catchUp.Succeeded)
                {
                    return Reject(ParseReasonToken(catchUp.FailureReason));
                }
                maxMovedFrame = catchUp.MaxMovedFrame;
                maxMovedPoint = catchUp.MaxMovedPoint;
                maxMovedDisp = catchUp.MaxDisplacement;
                midMovedFrame = catchUp.MidFrame;
                midMovedPoint = catchUp.MidPoint;
                latestMovedFrame = bufferedAfter[^1];
                latestMovedPoint = newTracker.CurrentTrackerPoint;
            }
        }

        // General co-moving rigid-carrier expansion after catch-up (before press).
        if (latestMovedFrame is TrackerFrame lf && latestMovedPoint is ScreenPoint lp)
        {
            double lDisp = Math.Sqrt(
                Math.Pow(lp.X - newTracker.ReferenceAnchorTracker.X, 2) +
                Math.Pow(lp.Y - newTracker.ReferenceAnchorTracker.Y, 2));
            if (lDisp >= 6.0)
            {
                newTracker.ExpandCoMovingRigidCarrier(referenceFrame, lf, lp, midMovedFrame, midMovedPoint);
            }
            else if (maxMovedFrame is TrackerFrame mf && maxMovedPoint is ScreenPoint mp && maxMovedDisp >= 6.0)
            {
                newTracker.ExpandCoMovingRigidCarrier(referenceFrame, mf, mp, midMovedFrame, midMovedPoint);
            }
        }
        else if (maxMovedFrame is TrackerFrame mf && maxMovedPoint is ScreenPoint mp && maxMovedDisp >= 6.0)
        {
            newTracker.ExpandCoMovingRigidCarrier(referenceFrame, mf, mp, midMovedFrame, midMovedPoint);
        }

        ScreenPoint unclampedInitial = newTracker.UnclampedProjectedGlobalPoint(nowSeconds);
        if (!referenceFrame.FrameBoundsPx.InsetBy(-8.0, -8.0).Contains(unclampedInitial))
        {
            return Reject(VisualFollowStopReason.OutOfBounds);
        }

        ScreenPoint clampedInitial = AdaptiveVisualTracker.ClampPointToBounds(unclampedInitial, referenceFrame.FrameBoundsPx);
        double clampedDuration = (!double.IsFinite(maxDurationSeconds) || maxDurationSeconds <= 0.0)
            ? DefaultDurationSeconds
            : Math.Clamp(maxDurationSeconds, MinDurationSeconds, MaxDurationSeconds);

        lock (_lock)
        {
            _epoch++;
            _active = true;
            _owner = owner;
            _label = label;
            _startedAtSeconds = nowSeconds;
            _maxDurationSeconds = clampedDuration;
            _hold = hold;
            _button = button;
            _lastGlobalPoint = clampedInitial;
            _velocityPtPerSec = newTracker.VelocityPtPerSec;
            _samplesTracked = 0;
            _lastScore = newTracker.LastScore;
            _lastFrameTimestampSeconds = latest.TimestampSeconds;
            _stopReason = null;
            _tracker = newTracker;

            return new VisualFollowStartOutcome(
                Accepted: true,
                Owner: owner,
                Epoch: _epoch,
                InitialGlobalPoint: clampedInitial,
                CatchUpSteps: catchUpSteps,
                Score: newTracker.LastScore,
                RejectReason: null);
        }
    }

    internal ScreenRect? CalibrateToolOcclusion(
        TrackerFrame before,
        TrackerFrame after,
        ScreenPoint pointerGlobal,
        Guid expectedOwner)
    {
        lock (_lock)
        {
            if (!_active || _owner != expectedOwner || _tracker is null)
            {
                return null;
            }
            return _tracker.CalibrateToolOcclusion(before, after, pointerGlobal);
        }
    }

    /// <summary>Processes a single live frame for the active session owner.</summary>
    public VisualFollowObserveOutcome Observe(Guid owner, TrackerFrame frame, double nowSeconds)
    {
        lock (_lock)
        {
            if (!_active || _owner != owner || _tracker is null)
            {
                return new VisualFollowObserveOutcome(false, null, 0.0, null);
            }

            VisualFollowObserveOutcome Terminate(VisualFollowStopReason reason, double score)
            {
                _active = false;
                _owner = null;
                _epoch++;
                _stopReason = reason;
                _tracker = null;
                return new VisualFollowObserveOutcome(false, null, score, reason);
            }

            if (!LiveDispatchGate.MayCommit)
            {
                return Terminate(VisualFollowStopReason.GateCancelled, _lastScore);
            }

            if (nowSeconds - _startedAtSeconds >= _maxDurationSeconds)
            {
                return Terminate(VisualFollowStopReason.Timeout, _lastScore);
            }

            double frameTs = frame.TimestampSeconds;
            if (frameTs - _lastFrameTimestampSeconds > StallTimeoutSeconds
                || nowSeconds - frameTs > StallTimeoutSeconds)
            {
                return Terminate(VisualFollowStopReason.Stall, _lastScore);
            }

            if (frameTs <= _lastFrameTimestampSeconds)
            {
                return new VisualFollowObserveOutcome(true, null, _lastScore, null);
            }

            AdaptiveVisualTracker.StepDetail step = _tracker.StepInternal(frame, _lastGlobalPoint, _hold);
            _lastFrameTimestampSeconds = frameTs;
            _velocityPtPerSec = step.VelocityPtPerSec;
            _lastScore = step.Score;

            if (step.GeometryChanged) return Terminate(VisualFollowStopReason.GeometryChanged, step.Score);
            if (step.Lost) return Terminate(VisualFollowStopReason.Lost, step.Score);
            if (step.Ambiguous) return Terminate(VisualFollowStopReason.Ambiguous, step.Score);
            if (step.Weak)
            {
                return new VisualFollowObserveOutcome(true, null, step.Score, null);
            }

            ScreenPoint unclampedProjected = _tracker.UnclampedProjectedGlobalPoint(nowSeconds);
            if (!frame.FrameBoundsPx.Contains(step.GlobalPoint)
                || !frame.FrameBoundsPx.InsetBy(-8.0, -8.0).Contains(unclampedProjected))
            {
                return Terminate(VisualFollowStopReason.OutOfBounds, step.Score);
            }

            ScreenPoint projected = AdaptiveVisualTracker.ClampPointToBounds(unclampedProjected, frame.FrameBoundsPx);
            _lastGlobalPoint = projected;
            _samplesTracked++;
            return new VisualFollowObserveOutcome(true, projected, step.Score, null);
        }
    }

    /// <summary>Checks stream stall and duration limits when no frames arrive.</summary>
    public VisualFollowStopReason? CheckWatchdog(double nowSeconds, Guid expectedOwner)
    {
        lock (_lock)
        {
            if (!_active || _owner != expectedOwner)
            {
                return null;
            }

            VisualFollowStopReason? reason = null;
            if (nowSeconds - _startedAtSeconds >= _maxDurationSeconds)
            {
                reason = VisualFollowStopReason.Timeout;
            }
            else if (nowSeconds - _lastFrameTimestampSeconds > StallTimeoutSeconds)
            {
                reason = VisualFollowStopReason.Stall;
            }

            if (reason is not VisualFollowStopReason stopReason)
            {
                return null;
            }

            _active = false;
            _owner = null;
            _epoch++;
            _stopReason = stopReason;
            _tracker = null;
            return stopReason;
        }
    }

    /// <summary>Stops the active session with <paramref name="reason"/> when owned by <paramref name="expectedOwner"/> (or unconditionally if null).</summary>
    public VisualFollowStopReason? Stop(VisualFollowStopReason reason, Guid? expectedOwner = null, double nowSeconds = 0)
    {
        _ = nowSeconds;
        lock (_lock)
        {
            if (!_active)
            {
                return null;
            }
            if (expectedOwner is Guid exp && _owner != exp)
            {
                return null;
            }

            _active = false;
            _owner = null;
            _epoch++;
            _stopReason = reason;
            _tracker = null;
            return reason;
        }
    }

    internal static string ToReasonToken(VisualFollowStopReason reason) => reason switch
    {
        VisualFollowStopReason.Lost => "lost",
        VisualFollowStopReason.Ambiguous => "ambiguous",
        VisualFollowStopReason.Stall => "stall",
        VisualFollowStopReason.OutOfBounds => "out_of_bounds",
        VisualFollowStopReason.Timeout => "timeout",
        VisualFollowStopReason.ExternalStop => "external_stop",
        VisualFollowStopReason.SpeechStop => "speech_stop",
        VisualFollowStopReason.SpeechRelease => "speech_release",
        VisualFollowStopReason.EscapeKey => "escape_key",
        VisualFollowStopReason.GateCancelled => "gate_cancelled",
        VisualFollowStopReason.Superseded => "superseded",
        VisualFollowStopReason.GeometryChanged => "geometry_changed",
        VisualFollowStopReason.DispatchError => "dispatch_error",
        VisualFollowStopReason.InsufficientTexture => "insufficient_texture",
        VisualFollowStopReason.StaleReference => "stale_reference",
        VisualFollowStopReason.Closed => "closed",
        _ => "lost",
    };

    private static VisualFollowStopReason ParseReasonToken(string? token) => token switch
    {
        "ambiguous" => VisualFollowStopReason.Ambiguous,
        "stall" => VisualFollowStopReason.Stall,
        "out_of_bounds" => VisualFollowStopReason.OutOfBounds,
        "timeout" => VisualFollowStopReason.Timeout,
        "geometry_changed" => VisualFollowStopReason.GeometryChanged,
        "insufficient_texture" => VisualFollowStopReason.InsufficientTexture,
        "stale_reference" => VisualFollowStopReason.StaleReference,
        _ => VisualFollowStopReason.Lost,
    };
}

/// <summary>
/// Connects <see cref="VisualFollowSession"/> to <see cref="IInputInjector"/> with atomic
/// <c>startingOwner</c> reservation, rollback release on concurrent stop/error, held-button reuse,
/// post-press self-occlusion calibration, and 0 ms <see cref="VisualFollowStopReason.SpeechRelease"/> fencing.
/// </summary>
public sealed class VisualFollowController
{
    private sealed class ActiveBinding
    {
        public required Guid Owner { get; init; }
        public required Guid PressOwner { get; init; }
        public required bool Hold { get; init; }
        public required PointerButton Button { get; init; }
        public TrackerFrame? PrePressFrame { get; set; }
        public bool NeedsOcclusionCalibration { get; set; }
    }

    private readonly IInputInjector _inputInjector;
    private readonly INanoClock _clock;
    private readonly VisualFollowSession _session = new();
    private readonly object _lock = new();
    private Guid? _startingOwner;
    private ActiveBinding? _binding;
    private ulong _voiceReleaseGen;

    /// <summary>Initializes a controller bound to <paramref name="inputInjector"/> and optional <paramref name="clock"/>.</summary>
    public VisualFollowController(IInputInjector inputInjector, INanoClock? clock = null)
    {
        _inputInjector = inputInjector ?? throw new ArgumentNullException(nameof(inputInjector));
        _clock = clock ?? SystemNanoClock.Shared;
    }

    /// <summary>True when a visual follow session is currently active.</summary>
    public bool IsActive => _session.IsActive;

    /// <summary>Active session owner identifier, or <c>null</c> when idle.</summary>
    public Guid? ActiveOwner => _session.ActiveOwner;

    /// <summary>Returns a thread-safe snapshot of the underlying follow session.</summary>
    public VisualFollowSnapshot GetSnapshot() => _session.GetSnapshot();

    private double NowSeconds() => _clock.NowUptimeNs / 1_000_000_000.0;

    /// <summary>
    /// Starts an owner-fenced visual follow gesture, atomically reserving <c>startingOwner</c>
    /// under lock, reusing our own already-held button when applicable, and rolling back on
    /// concurrent cancellation, superseding, or dispatch failure.
    /// </summary>
    public async Task<VisualFollowStartOutcome> StartAsync(
        TrackerFrame referenceFrame,
        IReadOnlyList<TrackerFrame> bootstrapFrames,
        ScreenPoint targetGlobal,
        bool hold,
        PointerButton button,
        double maxDurationSeconds,
        PreDispatchSafetyCheck preDispatchCheck,
        string? label = null,
        double? boxWidthPx = null,
        double? boxHeightPx = null,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(preDispatchCheck);

        // Atomically claim our own already-held button under _lock so concurrent StartAsync calls
        // can never double-claim the same PressOwner, and track _voiceReleaseGen so a racing
        // voice release is never overwritten by Superseded.
        Guid startingOwner = Guid.NewGuid();
        Guid? reusedPressOwner = null;
        Guid? supersededSessionOwner = null;
        bool needStopPrior = false;
        bool startInFlight = false;
        ulong entryVoiceReleaseGen;

        lock (_lock)
        {
            entryVoiceReleaseGen = _voiceReleaseGen;
            if (hold
                && _binding is { Hold: true } pb
                && pb.Button == button
                && _inputInjector.HasHeldMouseButton
                && _inputInjector.PrimaryHeldButton == button
                && _inputInjector.OwnsPress(button, pb.PressOwner))
            {
                reusedPressOwner = pb.PressOwner;
                supersededSessionOwner = pb.Owner;
                _binding = null;
                _startingOwner = startingOwner;
            }
            else
            {
                startInFlight = _startingOwner is not null;
                if (!startInFlight)
                {
                    needStopPrior = _session.IsActive || _binding is not null;
                    if (!needStopPrior)
                    {
                        _startingOwner = startingOwner;
                    }
                }
            }
        }

        if (startInFlight)
        {
            return new VisualFollowStartOutcome(false, null, _session.GetSnapshot().Epoch, null, 0, 0.0, VisualFollowSession.ToReasonToken(VisualFollowStopReason.Superseded));
        }

        if (supersededSessionOwner is Guid prevOwner)
        {
            _session.Stop(VisualFollowStopReason.Superseded, prevOwner, NowSeconds());
        }
        else if (needStopPrior)
        {
            await StopAsync(VisualFollowStopReason.Superseded, null, CancellationToken.None).ConfigureAwait(false);
            bool voiceReleased;
            bool contested;
            lock (_lock)
            {
                voiceReleased = _voiceReleaseGen != entryVoiceReleaseGen;
                contested = _binding is not null || _session.IsActive || _startingOwner is not null;
                if (!voiceReleased && !contested)
                {
                    _startingOwner = startingOwner;
                }
            }
            if (voiceReleased)
            {
                return new VisualFollowStartOutcome(false, null, _session.GetSnapshot().Epoch, null, 0, 0.0, VisualFollowSession.ToReasonToken(VisualFollowStopReason.SpeechRelease));
            }
            if (contested)
            {
                return new VisualFollowStartOutcome(false, null, _session.GetSnapshot().Epoch, null, 0, 0.0, VisualFollowSession.ToReasonToken(VisualFollowStopReason.Superseded));
            }
        }

        bool preStartVoiceReleased;
        bool preStartAllowed;
        lock (_lock)
        {
            preStartVoiceReleased = _voiceReleaseGen != entryVoiceReleaseGen;
            preStartAllowed = !preStartVoiceReleased && _startingOwner == startingOwner;
            if (!preStartAllowed && _startingOwner == startingOwner)
            {
                _startingOwner = null;
            }
        }
        if (!preStartAllowed)
        {
            if (reusedPressOwner is Guid preStartOrphan)
            {
                await _inputInjector.ReleaseHeldMouseButtonsAsync(button, preStartOrphan, CancellationToken.None).ConfigureAwait(false);
            }
            VisualFollowStopReason rejectReason = preStartVoiceReleased
                ? VisualFollowStopReason.SpeechRelease
                : VisualFollowStopReason.Superseded;
            return new VisualFollowStartOutcome(false, null, _session.GetSnapshot().Epoch, null, 0, 0.0, VisualFollowSession.ToReasonToken(rejectReason));
        }

        double now = NowSeconds();
        TrackerFrame prePressFrame = bootstrapFrames is { Count: > 0 } ? bootstrapFrames[^1] : referenceFrame;
        VisualFollowStartOutcome outcome = _session.Start(
            startingOwner,
            referenceFrame,
            bootstrapFrames ?? [],
            targetGlobal,
            hold,
            button,
            maxDurationSeconds,
            now,
            label,
            boxWidthPx,
            boxHeightPx);

        if (!outcome.Accepted || outcome.InitialGlobalPoint is not ScreenPoint initialPt)
        {
            lock (_lock)
            {
                if (_startingOwner == startingOwner) _startingOwner = null;
            }
            if (reusedPressOwner is Guid orphanOwner)
            {
                await _inputInjector.ReleaseHeldMouseButtonsAsync(button, orphanOwner, CancellationToken.None).ConfigureAwait(false);
            }
            return outcome;
        }

        Guid pressOwner = reusedPressOwner ?? startingOwner;
        bool issuedMouseDown = false;
        try
        {
            bool stillStarting;
            bool stillStartVoiceReleased;
            lock (_lock)
            {
                stillStartVoiceReleased = _voiceReleaseGen != entryVoiceReleaseGen;
                stillStarting = !stillStartVoiceReleased && _startingOwner == startingOwner && _session.IsActive && _session.ActiveOwner == startingOwner;
                if (!stillStarting && _startingOwner == startingOwner)
                {
                    _startingOwner = null;
                }
            }
            if (!stillStarting)
            {
                if (reusedPressOwner is Guid orphanOwner)
                {
                    await _inputInjector.ReleaseHeldMouseButtonsAsync(button, orphanOwner, CancellationToken.None).ConfigureAwait(false);
                }
                VisualFollowStopReason stopReason = stillStartVoiceReleased
                    ? VisualFollowStopReason.SpeechRelease
                    : VisualFollowStopReason.Superseded;
                _session.Stop(stopReason, startingOwner, NowSeconds());
                return new VisualFollowStartOutcome(false, null, _session.GetSnapshot().Epoch, null, outcome.CatchUpSteps, outcome.Score, VisualFollowSession.ToReasonToken(stopReason));
            }

            if (hold)
            {
                if (reusedPressOwner.HasValue)
                {
                    await _inputInjector.PostHeldPointerUpdateAsync(initialPt, button, pressOwner, preDispatchCheck, ct).ConfigureAwait(false);
                }
                else
                {
                    if (_inputInjector.HasHeldMouseButton && _inputInjector.PrimaryHeldButton == button)
                    {
                        throw new DiveError("已有未归属本跟随会话的鼠标按键处于按下状态，已拒绝重复按下。");
                    }
                    bool safe = await preDispatchCheck(ct).ConfigureAwait(false);
                    if (!safe)
                    {
                        lock (_lock)
                        {
                            if (_startingOwner == startingOwner) _startingOwner = null;
                        }
                        _session.Stop(VisualFollowStopReason.GateCancelled, startingOwner, NowSeconds());
                        return new VisualFollowStartOutcome(false, null, _session.GetSnapshot().Epoch, null, outcome.CatchUpSteps, outcome.Score, VisualFollowSession.ToReasonToken(VisualFollowStopReason.GateCancelled));
                    }
                    await _inputInjector.DispatchMouseDownOwnedAsync(initialPt, button, pressOwner, preDispatchCheck, ct).ConfigureAwait(false);
                    issuedMouseDown = true;
                }
            }
            else
            {
                bool safe = await preDispatchCheck(ct).ConfigureAwait(false);
                if (!safe)
                {
                    lock (_lock)
                    {
                        if (_startingOwner == startingOwner) _startingOwner = null;
                    }
                    _session.Stop(VisualFollowStopReason.GateCancelled, startingOwner, NowSeconds());
                    return new VisualFollowStartOutcome(false, null, _session.GetSnapshot().Epoch, null, outcome.CatchUpSteps, outcome.Score, VisualFollowSession.ToReasonToken(VisualFollowStopReason.GateCancelled));
                }
                await _inputInjector.MovePointerAsync(initialPt, relative: false, dx: 0, dy: 0, speed: null, ct).ConfigureAwait(false);
            }

            bool committed;
            bool commitVoiceReleased;
            lock (_lock)
            {
                commitVoiceReleased = _voiceReleaseGen != entryVoiceReleaseGen;
                if (!commitVoiceReleased && _startingOwner == startingOwner && _session.IsActive && _session.ActiveOwner == startingOwner)
                {
                    _startingOwner = null;
                    _binding = new ActiveBinding
                    {
                        Owner = startingOwner,
                        PressOwner = pressOwner,
                        Hold = hold,
                        Button = button,
                        PrePressFrame = hold ? prePressFrame : null,
                        NeedsOcclusionCalibration = hold,
                    };
                    committed = true;
                }
                else
                {
                    if (_startingOwner == startingOwner) _startingOwner = null;
                    committed = false;
                }
            }

            if (!committed)
            {
                if (hold && (issuedMouseDown || reusedPressOwner.HasValue))
                {
                    await _inputInjector.ReleaseHeldMouseButtonsAsync(button, pressOwner, CancellationToken.None).ConfigureAwait(false);
                }
                VisualFollowStopReason commitStopReason = commitVoiceReleased
                    ? VisualFollowStopReason.SpeechRelease
                    : VisualFollowStopReason.Superseded;
                _session.Stop(commitStopReason, startingOwner, NowSeconds());
                return new VisualFollowStartOutcome(false, null, _session.GetSnapshot().Epoch, null, outcome.CatchUpSteps, outcome.Score, VisualFollowSession.ToReasonToken(commitStopReason));
            }

            return outcome;
        }
        catch
        {
            lock (_lock)
            {
                if (_startingOwner == startingOwner) _startingOwner = null;
            }
            if (hold && (issuedMouseDown || reusedPressOwner.HasValue))
            {
                await _inputInjector.ReleaseHeldMouseButtonsAsync(button, pressOwner, CancellationToken.None).ConfigureAwait(false);
            }
            _session.Stop(VisualFollowStopReason.DispatchError, startingOwner, NowSeconds());
            throw;
        }
    }

    /// <summary>
    /// Processes a live <see cref="PictureFrame"/> against the active follow session.
    /// Zero allocation and immediate return when idle.
    /// </summary>
    public async Task<VisualFollowObserveOutcome> OnPictureFrameAsync(
        PictureFrame frame,
        ScreenRect frameBoundsPx,
        PreDispatchSafetyCheck preDispatchCheck,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(preDispatchCheck);

        ActiveBinding? currentBinding;
        lock (_lock)
        {
            currentBinding = _binding;
        }
        if (currentBinding is null || !_session.IsActive || _session.ActiveOwner != currentBinding.Owner)
        {
            return new VisualFollowObserveOutcome(false, null, 0.0, null);
        }

        TrackerFrame? trackerFrameOpt = TrackerFrame.From(frame, frameBoundsPx);
        if (trackerFrameOpt is not TrackerFrame trackerFrame)
        {
            VisualFollowStopReason? stopped = await StopAsync(VisualFollowStopReason.InsufficientTexture, currentBinding.Owner, CancellationToken.None).ConfigureAwait(false);
            return new VisualFollowObserveOutcome(false, null, 0.0, stopped ?? VisualFollowStopReason.InsufficientTexture);
        }

        // One-shot post-press self-occlusion calibration using the first post-press frame.
        TrackerFrame? calPre = null;
        lock (_lock)
        {
            if (_binding == currentBinding
                && currentBinding.NeedsOcclusionCalibration
                && currentBinding.PrePressFrame is TrackerFrame pre
                && trackerFrame.CapturedUptimeNs > pre.CapturedUptimeNs)
            {
                currentBinding.NeedsOcclusionCalibration = false;
                currentBinding.PrePressFrame = null;
                calPre = pre;
            }
        }
        if (calPre is TrackerFrame preFrame)
        {
            VisualFollowSnapshot snap = _session.GetSnapshot();
            _session.CalibrateToolOcclusion(preFrame, trackerFrame, snap.LastGlobalPoint, currentBinding.Owner);
        }

        VisualFollowObserveOutcome outcome = _session.Observe(currentBinding.Owner, trackerFrame, NowSeconds());
        if (!outcome.Continued)
        {
            if (outcome.StopReason.HasValue)
            {
                await ReleaseBindingIfMatchesAsync(currentBinding).ConfigureAwait(false);
            }
            return outcome;
        }

        if (outcome.NextGlobalPoint is not ScreenPoint pt)
        {
            return outcome;
        }

        // 0 ms SpeechRelease fence: if our held press was already released externally, terminate cleanly.
        if (currentBinding.Hold && !_inputInjector.OwnsPress(currentBinding.Button, currentBinding.PressOwner))
        {
            await StopAsync(VisualFollowStopReason.SpeechRelease, currentBinding.Owner, CancellationToken.None).ConfigureAwait(false);
            return new VisualFollowObserveOutcome(false, null, outcome.Score, VisualFollowStopReason.SpeechRelease);
        }

        try
        {
            if (currentBinding.Hold)
            {
                await _inputInjector.PostHeldPointerUpdateAsync(pt, currentBinding.Button, currentBinding.PressOwner, preDispatchCheck, ct).ConfigureAwait(false);
            }
            else
            {
                bool safe = await preDispatchCheck(ct).ConfigureAwait(false);
                if (!safe)
                {
                    await StopAsync(VisualFollowStopReason.GateCancelled, currentBinding.Owner, CancellationToken.None).ConfigureAwait(false);
                    return new VisualFollowObserveOutcome(false, null, outcome.Score, VisualFollowStopReason.GateCancelled);
                }
                await _inputInjector.MovePointerAsync(pt, relative: false, dx: 0, dy: 0, speed: null, ct).ConfigureAwait(false);
            }
            return outcome;
        }
        catch (OperationCanceledException)
        {
            await StopAsync(VisualFollowStopReason.GateCancelled, currentBinding.Owner, CancellationToken.None).ConfigureAwait(false);
            return new VisualFollowObserveOutcome(false, null, outcome.Score, VisualFollowStopReason.GateCancelled);
        }
        catch
        {
            await StopAsync(VisualFollowStopReason.DispatchError, currentBinding.Owner, CancellationToken.None).ConfigureAwait(false);
            return new VisualFollowObserveOutcome(false, null, outcome.Score, VisualFollowStopReason.DispatchError);
        }
    }

    /// <summary>Evaluates stall and hard-timeout limits for <paramref name="expectedOwner"/> (~80ms watchdog).</summary>
    public async Task<VisualFollowStopReason?> CheckWatchdogAsync(Guid expectedOwner, CancellationToken ct = default)
    {
        _ = ct;
        ActiveBinding? matchedBinding = null;
        bool matches;
        lock (_lock)
        {
            if (_binding is not null && _binding.Owner == expectedOwner)
            {
                matchedBinding = _binding;
                matches = true;
            }
            else
            {
                matches = _startingOwner == expectedOwner || _session.ActiveOwner == expectedOwner;
            }
        }
        if (!matches)
        {
            return null;
        }

        VisualFollowStopReason? stopped = _session.CheckWatchdog(NowSeconds(), expectedOwner);
        if (!stopped.HasValue)
        {
            return null;
        }

        lock (_lock)
        {
            if (_startingOwner == expectedOwner) _startingOwner = null;
            if (matchedBinding is not null && _binding == matchedBinding) _binding = null;
        }
        if (matchedBinding is { Hold: true })
        {
            await _inputInjector.ReleaseHeldMouseButtonsAsync(matchedBinding.Button, matchedBinding.PressOwner, CancellationToken.None).ConfigureAwait(false);
        }
        return stopped;
    }

    /// <summary>Stops the active follow session and guarantees owner-fenced mouse release if held.</summary>
    public async Task<VisualFollowStopReason?> StopAsync(
        VisualFollowStopReason reason,
        Guid? expectedOwner = null,
        CancellationToken ct = default)
    {
        _ = ct;
        ActiveBinding? prev;
        lock (_lock)
        {
            if (reason == VisualFollowStopReason.SpeechRelease
                && (expectedOwner is null || _startingOwner == expectedOwner || _binding?.Owner == expectedOwner))
            {
                _voiceReleaseGen++;
            }
            if (expectedOwner is null || _startingOwner == expectedOwner)
            {
                _startingOwner = null;
            }

            if (_binding is not null && (expectedOwner is null || _binding.Owner == expectedOwner))
            {
                prev = _binding;
                _binding = null;
            }
            else
            {
                prev = null;
            }
        }

        VisualFollowStopReason? stopped = _session.Stop(reason, expectedOwner, NowSeconds());
        if (prev is { Hold: true })
        {
            await _inputInjector.ReleaseHeldMouseButtonsAsync(prev.Button, prev.PressOwner, CancellationToken.None).ConfigureAwait(false);
        }
        return stopped;
    }

    /// <summary>
    /// Immediately fences and terminates any active follow session with
    /// <see cref="VisualFollowStopReason.SpeechRelease"/> and releases held mouse buttons.
    /// Returns <c>true</c> only when a follow session was stopped or a mouse button was held.
    /// </summary>
    public async Task<bool> ReleaseByVoiceAsync(CancellationToken ct = default)
    {
        _ = ct;
        ActiveBinding? prev;
        bool hadStarting;
        lock (_lock)
        {
            _voiceReleaseGen++;
            hadStarting = _startingOwner.HasValue;
            _startingOwner = null;
            prev = _binding;
            _binding = null;
        }

        VisualFollowStopReason? stopped = _session.Stop(VisualFollowStopReason.SpeechRelease, null, NowSeconds());
        bool hadHeld = _inputInjector.HasHeldMouseButton;

        if (prev is { Hold: true })
        {
            await _inputInjector.ReleaseHeldMouseButtonsAsync(prev.Button, prev.PressOwner, CancellationToken.None).ConfigureAwait(false);
        }
        else if (hadHeld)
        {
            await _inputInjector.ReleaseHeldMouseButtonsAsync(null, null, CancellationToken.None).ConfigureAwait(false);
        }

        return stopped.HasValue || hadStarting || prev is not null || hadHeld;
    }

    private async Task ReleaseBindingIfMatchesAsync(ActiveBinding expected)
    {
        bool cleared;
        lock (_lock)
        {
            if (_binding == expected)
            {
                _binding = null;
                cleared = true;
            }
            else
            {
                cleared = false;
            }
        }
        if (cleared && expected.Hold)
        {
            await _inputInjector.ReleaseHeldMouseButtonsAsync(expected.Button, expected.PressOwner, CancellationToken.None).ConfigureAwait(false);
        }
    }
}
