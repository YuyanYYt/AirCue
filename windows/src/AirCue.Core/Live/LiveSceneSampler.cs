using System.Text;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Core.Interop;
using AirCue.Core.Routing;
using AirCue.Core.Storage;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Live;

/// <summary>Capture backend classification driving adaptive sampling intervals.</summary>
public enum CaptureSourceKind
{
    /// <summary>Unknown backend (conservative interval).</summary>
    Unknown,
    /// <summary>Windows Graphics Capture (<c>CreateForMonitor</c>).</summary>
    WgcMonitor,
    /// <summary>DXGI Desktop Duplication.</summary>
    DxgiDesktopDuplication,
    /// <summary>Legacy GDI BitBlt fallback.</summary>
    GdiFallback,
    /// <summary>Remote Desktop / VDI virtual display.</summary>
    RemoteOrVdi,
    /// <summary>Software-rendered or low-bandwidth frame source.</summary>
    SoftwareRender,
    /// <summary>Background prefetch-only mode (no realtime video push).</summary>
    PrefetchOnly,
}

/// <summary>Trigger reason for a scene sample request.</summary>
public enum SceneSampleReason
{
    /// <summary>User speech started.</summary>
    Speech,
    /// <summary>User speech ended.</summary>
    SpeechEnd,
    /// <summary>Foreground window changed.</summary>
    Window,
    /// <summary>Post-action verification result.</summary>
    Result,
}

/// <summary>Operating mode for <see cref="LiveSceneSampler"/>.</summary>
public enum SceneSamplerMode
{
    /// <summary>Realtime video stream push mode.</summary>
    RealtimeStream,
    /// <summary>Prefetch-only background JPEG warming for WS/HTTP ASR.</summary>
    PrefetchOnly,
}

/// <summary>Foreground surface identity bound to a single sample.</summary>
public readonly record struct LiveSurface(int ProcessId, long WindowId, ScreenRect Bounds, ScreenRect Display)
{
    /// <summary>True when <paramref name="frame"/> matches this exact desktop surface.</summary>
    public bool Matches(Observation frame) =>
        ProcessId > 0
        && WindowId != 0
        && !Bounds.IsEmpty
        && !Display.IsEmpty
        && frame.IsDesktop
        && frame.ProcessId == ProcessId
        && frame.WindowId == WindowId
        && frame.EffectiveWindowBounds.CloseTo(Bounds, 0.5)
        && frame.Bounds.CloseTo(Display, 0.5);
}

/// <summary>
/// Negative-veto control label check mirroring macOS <c>LiveControlEvidence</c>.
/// Missing OCR/AX text carries no negative vote.
/// </summary>
public static class LiveControlEvidence
{
    /// <summary>True unless local AX or high-confidence OCR identifies a conflicting control.</summary>
    public static bool Supports(
        string label,
        ScreenPoint point,
        Observation frame,
        AccessibilityItem? hit = null,
        IReadOnlyList<OcrLine>? lines = null) =>
        Match(label, point, frame, hit, lines) != MatchKind.Conflict;

    /// <summary>Returns confirmed control bounds when local AX/OCR positively agrees.</summary>
    public static ScreenRect? ControlBounds(
        string label,
        ScreenPoint point,
        Observation frame,
        AccessibilityItem? hit = null,
        IReadOnlyList<OcrLine>? lines = null)
    {
        var (kind, rect) = MatchWithBounds(label, point, frame, hit, lines);
        return kind == MatchKind.Confirmed ? rect : null;
    }

    private enum MatchKind { Conflict, Neutral, Confirmed }

    private static MatchKind Match(string label, ScreenPoint point, Observation frame, AccessibilityItem? hit, IReadOnlyList<OcrLine>? lines) =>
        MatchWithBounds(label, point, frame, hit, lines).Kind;

    private static (MatchKind Kind, ScreenRect? Bounds) MatchWithBounds(
        string label,
        ScreenPoint point,
        Observation frame,
        AccessibilityItem? hit,
        IReadOnlyList<OcrLine>? lines)
    {
        ScreenRect viewport = frame.EffectiveWindowBounds.Intersect(frame.Bounds);
        if (frame.Accessibility.Secure
            || frame.LimitedSharing
            || !viewport.Contains(point)
            || hit?.WindowControl == true
            || hit?.IsProtectedInput == true
            || TextRedaction.Trimmed(label).Length == 0)
        {
            return (MatchKind.Conflict, null);
        }

        string expected = NormalizeKey(label);
        var items = new List<AccessibilityItem>(frame.Accessibility.Items.Count + 1);
        items.AddRange(frame.Accessibility.Items);
        if (hit is not null) items.Add(hit);

        List<AccessibilityItem> atPoint = items.Where(i => i.Frame.Contains(point)).ToList();
        if (atPoint.Any(static i => i.WindowControl || i.IsProtectedInput))
        {
            return (MatchKind.Conflict, null);
        }

        List<AccessibilityItem> controls = atPoint
            .Where(i => (i.CanPress || i.IsEditableInput)
                && i.Frame.Height <= viewport.Height / 3.0
                && viewport.Contains(i.Frame.Center))
            .ToList();
        if (controls.Count > 0)
        {
            AccessibilityItem inner = controls.MinBy(static c => c.Frame.Width * c.Frame.Height)!;
            double innerArea = inner.Frame.Width * inner.Frame.Height;
            bool confirmed = false;
            foreach (AccessibilityItem control in controls)
            {
                if (control.Frame.Contains(inner.Frame) && control.Frame.Width * control.Frame.Height > innerArea * 1.25)
                {
                    continue;
                }
                string actual = NormalizeKey(control.Label);
                if (actual.Length == 0) continue;
                if (!LabelsCompatible(actual, expected)) return (MatchKind.Conflict, null);
                confirmed = true;
            }
            if (confirmed) return (MatchKind.Confirmed, inner.Frame);
        }

        if (lines is null)
        {
            return (MatchKind.Neutral, null);
        }
        OcrLine[] direct = lines
            .Where(l => l.Confidence >= 0.85f && viewport.Contains(l.Rect.Center) && l.Rect.Contains(point) && NormalizeKey(l.Value).Length > 0)
            .ToArray();
        if (direct.Length != 1)
        {
            return (MatchKind.Neutral, null);
        }
        return LabelsCompatible(NormalizeKey(direct[0].Value), expected)
            ? (MatchKind.Confirmed, direct[0].Rect)
            : (MatchKind.Conflict, null);
    }

    private static string NormalizeKey(string text)
    {
        string form = text.Normalize(NormalizationForm.FormC).ToLowerInvariant();
        var sb = new StringBuilder(form.Length);
        bool hasAlnum = false;
        foreach (char c in form)
        {
            if (char.IsWhiteSpace(c)) continue;
            char folded = c is >= '\uFF01' and <= '\uFF5E' ? (char)(c - 0xFEE0) : c;
            if (char.IsLetterOrDigit(folded)) hasAlnum = true;
            sb.Append(folded);
        }
        return hasAlnum ? sb.ToString() : string.Empty;
    }

    private static bool LabelsCompatible(string actual, string expected)
    {
        if (string.Equals(actual, expected, StringComparison.Ordinal)) return true;
        if (actual.Length == 0 || expected.Length == 0) return false;
        static string Core(string s)
        {
            int paren = s.IndexOf('(');
            string output = paren > 0 ? s[..paren] : s;
            int end = output.Length;
            while (end > 0 && char.IsDigit(output[end - 1])) end--;
            string stripped = output[..end];
            return stripped.Length > 0 && stripped.Any(char.IsLetter) ? stripped : output;
        }
        string ca = Core(actual);
        string ce = Core(expected);
        if (ca.Length > 0 && string.Equals(ca, ce, StringComparison.Ordinal)) return true;
        return (ce.Length >= 2 && ca.Contains(ce, StringComparison.Ordinal))
            || (ca.Length >= 2 && ce.Contains(ca, StringComparison.Ordinal));
    }
}

/// <summary>Tracks a delivered action across handoffs to prevent duplicate toggles or submits.</summary>
public sealed record LiveTapRecord(
    int ProcessId,
    long WindowId,
    ScreenPoint Point,
    ScreenRect? ControlBounds = null,
    CoreAction? Action = null)
{
    /// <summary>True when <paramref name="frame"/> belongs to the same window.</summary>
    public bool SameWindow(Observation frame) => ProcessId == frame.ProcessId && WindowId == frame.WindowId;

    /// <summary>True when <paramref name="nextAction"/> duplicates this recorded delivery.</summary>
    public bool Repeats(CoreAction nextAction, Observation frame)
    {
        if (!SameWindow(frame)) return false;
        if (nextAction.Kind is ActionKind.Click or ActionKind.ClickElement or ActionKind.Confirm or ActionKind.MouseDown)
        {
            ScreenPoint? nextPt = null;
            try { nextPt = frame.ResolveTarget(nextAction); } catch (DiveError) { }
            if (nextPt is not ScreenPoint pt) return false;
            if (Action is not null && Action.Kind is not (ActionKind.Click or ActionKind.ClickElement or ActionKind.Confirm or ActionKind.MouseDown))
            {
                return false;
            }
            return ControlBounds?.Contains(pt) == true || Point.DistanceTo(pt) < 15.0;
        }

        if (Action is null || Action.Kind != nextAction.Kind) return false;
        return nextAction.Kind switch
        {
            ActionKind.Text => string.Equals(Action.Text, nextAction.Text, StringComparison.Ordinal),
            ActionKind.Activate => string.Equals(Action.App, nextAction.App, StringComparison.OrdinalIgnoreCase),
            ActionKind.Close => string.Equals(Action.CloseTargetRaw, nextAction.CloseTargetRaw, StringComparison.OrdinalIgnoreCase)
                && string.Equals(Action.App, nextAction.App, StringComparison.OrdinalIgnoreCase),
            ActionKind.Search => Action.Scope == nextAction.Scope && string.Equals(Action.Text, nextAction.Text, StringComparison.Ordinal),
            ActionKind.Drag => Equals(Action.From, nextAction.From) && Equals(Action.To, nextAction.To),
            ActionKind.Key => Action.Keys is ["RETURN"] && nextAction.Keys is ["RETURN"],
            _ => false,
        };
    }
}

/// <summary>Visual stability and completion checks mirroring macOS <c>LiveClickReview</c>.</summary>
public static class LiveClickReview
{
    /// <summary>Strict stability check requiring content structure in both 88×48 patches.</summary>
    public static bool StablePoint(ReadOnlySpan<byte> oldPatch, ReadOnlySpan<byte> newPatch)
    {
        if (oldPatch.Length != 88 * 48 || oldPatch.Length != newPatch.Length
            || !PictureFrame.HasContent(oldPatch) || !PictureFrame.HasContent(newPatch))
        {
            return false;
        }
        if (PictureFrame.SamePatch(oldPatch, newPatch, strict: false))
        {
            return true;
        }

        var centerA = new byte[32 * 24];
        var centerB = new byte[32 * 24];
        for (int y = 0; y < 24; y++)
        {
            oldPatch.Slice((y + 12) * 88 + 28, 32).CopyTo(centerA.AsSpan(y * 32, 32));
            newPatch.Slice((y + 12) * 88 + 28, 32).CopyTo(centerB.AsSpan(y * 32, 32));
        }
        return PictureFrame.HasContent(centerA)
            && PictureFrame.HasContent(centerB)
            && CoreFfiClient.Delta(centerA, centerB) < 0.035;
    }

    /// <summary>Checks whether the window's surrounding controls remained stable across two 320×200 luma samples.</summary>
    public static bool StableResult(Observation before, Observation after)
    {
        const int width = 320;
        const int height = 200;
        byte[] oldLuma = before.Picture.SampleLuma;
        byte[] newLuma = after.Picture.SampleLuma;
        if (oldLuma.Length != width * height || oldLuma.Length != newLuma.Length)
        {
            return false;
        }
        ScreenRect window = before.EffectiveWindowBounds.Intersect(before.Bounds);
        if (window.IsEmpty || before.Bounds.Width <= 0 || before.Bounds.Height <= 0)
        {
            return false;
        }

        double sx = width / before.Bounds.Width;
        double sy = height / before.Bounds.Height;
        int x0 = Math.Max(0, (int)((window.MinX - before.Bounds.MinX) * sx));
        int y0 = Math.Max(0, (int)((window.MinY - before.Bounds.MinY) * sy));
        int x1 = Math.Min(width, (int)((window.MaxX - before.Bounds.MinX) * sx));
        int y1 = Math.Min(height, (int)((window.MaxY - before.Bounds.MinY) * sy));
        int area = (x1 - x0) * (y1 - y0);
        if (area <= 0) return false;

        int changed = 0;
        int busy = 0;
        int stableEdges = 0;
        int cells = 0;
        for (int y = y0; y < y1; y += 20)
        {
            for (int x = x0; x < x1; x += 20)
            {
                int right = Math.Min(x + 20, x1);
                int bottom = Math.Min(y + 20, y1);
                int delta = 0;
                byte low = 255;
                byte high = 0;
                for (int row = y; row < bottom; row++)
                {
                    int rowStart = row * width;
                    for (int i = rowStart + x; i < rowStart + right; i++)
                    {
                        if (Math.Abs(oldLuma[i] - newLuma[i]) > 20) delta++;
                        if (oldLuma[i] < low) low = oldLuma[i];
                        if (oldLuma[i] > high) high = oldLuma[i];
                    }
                }
                int pixels = (right - x) * (bottom - y);
                changed += delta;
                cells++;
                if (delta * 5 > pixels) busy++;
                if (delta * 20 < pixels && high - low > 32) stableEdges++;
            }
        }
        if (changed * 100 < area * 12) return true;
        return changed * 100 < area * 40 && busy * 2 < cells && stableEdges >= 3;
    }

    /// <summary>True when post-action evidence is strong enough to trigger model review.</summary>
    public static bool CanReview(ActionFeedbackEvidence evidence, ActionKind? kind = null) => kind switch
    {
        ActionKind.Activate => evidence is not (ActionFeedbackEvidence.Unchanged or ActionFeedbackEvidence.Background or ActionFeedbackEvidence.Focus or ActionFeedbackEvidence.FocusReady),
        ActionKind.Key or ActionKind.Text or ActionKind.Search => evidence is not (ActionFeedbackEvidence.Unchanged or ActionFeedbackEvidence.Background),
        _ => evidence is not (ActionFeedbackEvidence.Unchanged or ActionFeedbackEvidence.Background or ActionFeedbackEvidence.Focus or ActionFeedbackEvidence.FocusReady or ActionFeedbackEvidence.Window),
    };

    /// <summary>Validates whether a <see cref="LiveDecisionKind.Finish"/> decision is grounded in feedback.</summary>
    public static bool CanFinish(
        LiveDecision decision,
        ActionFeedbackEvidence evidence,
        bool refreshed,
        bool multiStep,
        CoreAction? action = null,
        PlatformMode platform = PlatformMode.Windows)
    {
        if (decision.Kind != LiveDecisionKind.Finish || TextRedaction.Trimmed(decision.Remaining).Length > 0)
        {
            return false;
        }
        bool isFocusShortcut = action?.Kind == ActionKind.Key
            && HotkeyMapping.NormalizedChordString(action.Keys, platform) is "TAB" or "SHIFT+TAB" or "CMD+L" or "CTRL+L" or "CMD+F" or "CTRL+F";
        bool blocked = isFocusShortcut
            ? evidence is ActionFeedbackEvidence.Unchanged or ActionFeedbackEvidence.Background or ActionFeedbackEvidence.Loading
            : evidence is ActionFeedbackEvidence.Unchanged or ActionFeedbackEvidence.Focus or ActionFeedbackEvidence.FocusReady or ActionFeedbackEvidence.Background or ActionFeedbackEvidence.Loading;
        if (blocked) return false;
        return !(multiStep || refreshed || evidence == ActionFeedbackEvidence.Output)
            || TextRedaction.Trimmed(decision.Evidence).Length > 0;
    }
}

/// <summary>
/// Read-only event-triggered scene sampler with adaptive sampling intervals tuned by
/// <see cref="CaptureSourceKind"/>.
/// Mirrors macOS <c>LiveSceneSampler</c> in <c>Sources/LiveSceneSampler.swift</c>.
/// </summary>
public sealed class LiveSceneSampler
{
    private const long MaxEvidenceLifetimeNs = 5_000_000_000L;
    private const long MaxRequestAgeMs = 700;

    /// <summary>Single-use visual evidence bound to the surface observed during speech.</summary>
    public sealed class Evidence
    {
        private readonly LiveSceneSampler _owner;
        private readonly ulong _revision;
        internal readonly long _expiresUptimeNs;
        private readonly ClickAlignment? _scan;

        /// <summary>Target window surface.</summary>
        public LiveSurface Surface { get; }
        /// <summary>Opening frame captured on speech start.</summary>
        public Observation Source { get; }
        /// <summary>Optional second frame captured on speech end.</summary>
        public Observation? Supplement { get; }

        internal Evidence(
            LiveSceneSampler owner,
            ulong revision,
            LiveSurface surface,
            Observation source,
            Observation? supplement,
            ClickAlignment? scan,
            long expiresUptimeNs)
        {
            _owner = owner;
            _revision = revision;
            Surface = surface;
            Source = source;
            Supplement = supplement;
            _scan = scan;
            _expiresUptimeNs = expiresUptimeNs;
        }

        /// <summary>True while this evidence remains un-superseded, unexpired, and matches foreground.</summary>
        public bool IsCurrent =>
            _owner.Revision == _revision
            && _owner.IsStarted
            && _owner._clock.NowUptimeNs < _expiresUptimeNs
            && _owner.CurrentSurface() == Surface;

        /// <summary>True when <paramref name="frame"/> matches this evidence surface and freshness bounds.</summary>
        public bool Matches(Observation frame)
        {
            double ageSec = (_owner._clock.UtcNow - frame.CapturedAt).TotalSeconds;
            return IsCurrent
                && Surface.Matches(frame)
                && string.Equals(frame.BundleOrAppId, Source.BundleOrAppId, StringComparison.Ordinal)
                && !frame.LimitedSharing
                && !frame.Accessibility.Secure
                && frame.HasStructure
                && ageSec is >= 0.0 and <= 0.7;
        }

        /// <summary>True when surrounding layout remains stable relative to the opening frame.</summary>
        public bool StillShowsResult(Observation frame) => Matches(frame) && LiveClickReview.StableResult(Source, frame);

        /// <summary>Checks local negative-veto control evidence.</summary>
        public bool Supports(string label, ScreenPoint point, Observation frame, AccessibilityItem? hit = null) =>
            LiveControlEvidence.Supports(label, point, frame, hit, _scan?.Lines);

        /// <summary>Validates a direct <see cref="ActionKind.Click"/> tap against opening and closing patches.</summary>
        public string? TapRejection(CoreAction action, Observation frame)
        {
            if (_owner._clock.NowUptimeNs >= _expiresUptimeNs) return "evidence_expired";
            double ageSec = (_owner._clock.UtcNow - frame.CapturedAt).TotalSeconds;
            if (ageSec is < 0.0 or > 0.7) return "frame_expired";
            if (!Matches(frame)) return "window_or_frame_changed";
            if (!action.IsVisualTap || action.Point is not { IsValid: true } unit || action.From is not null || action.To is not null)
            {
                return "outside_window";
            }
            ScreenPoint pt = unit.ToGlobal(frame.Bounds);
            if (!Surface.Bounds.Contains(pt) || !Surface.Display.Contains(pt) || !frame.EffectiveWindowBounds.Contains(pt))
            {
                return "outside_window";
            }
            if (!_owner._receivesPoint(Surface, pt))
            {
                return "window_obscured";
            }
            byte[] patch = frame.Picture.Patch(pt, frame.Bounds);
            if (!PictureFrame.HasContent(patch)) return "blank_patch";

            bool Stable(Observation prior)
            {
                if (!Surface.Matches(prior) || !string.Equals(prior.BundleOrAppId, frame.BundleOrAppId, StringComparison.Ordinal))
                {
                    return false;
                }
                return LiveClickReview.StablePoint(prior.Picture.Patch(pt, prior.Bounds), patch);
            }
            if (!Stable(Source)) return "speech_patch_changed";
            if (Supplement is not null && !Stable(Supplement)) return "speech_end_patch_changed";
            return null;
        }
    }

    private readonly object _gate = new();
    private readonly Func<int, int, double, CancellationToken, Task<Observation>> _capture;
    private readonly Func<LiveSurface?> _resolveSurface;
    private readonly Func<LiveSurface, ScreenPoint, bool> _receivesPoint;
    private readonly Func<int, CancellationToken, Task<bool>> _focusClear;
    private readonly IImageCodecAndOcr? _ocrEngine;
    private readonly INanoClock _clock;

    private bool _started;
    private SceneSamplerMode _mode = SceneSamplerMode.RealtimeStream;
    private CaptureSourceKind _captureSource = CaptureSourceKind.WgcMonitor;
    private bool _directClicksEnabled = true;
    private int _imageLimit = 1280;
    private double _jpegQuality = 0.72;
    private int _activeSamples;
    private ulong _revision;
    private long _nextCaptureNs;
    private bool _speechOpen;
    private LiveSurface? _deltaRetry;
    private LiveSurface? _openingSurface;
    private (SceneSampleReason Reason, LiveSurface Surface, TimelineAnchor Anchor, bool IncludesSpeechStart)? _pending;
    private (LiveSurface Surface, byte[] Sample)? _previous;
    private long? _lastFrameSubmittedNs;
    private Evidence? _evidence;
    private (LiveSurface Surface, Observation Frame, long UntilNs)? _cached;
    private bool _workerRunning;
    private CancellationTokenSource? _workerCts;

    /// <summary>True to suppress speech-start captures in dual-channel non-click modes.</summary>
    public bool SuppressSpeechCapture { get; set; }

    /// <summary>Callback receiving a frame for realtime transmission; returns <c>true</c> if accepted.</summary>
    public Func<PictureFrame, bool>? OnFrame { get; set; }
    /// <summary>Telemetry callback receiving stage, anchor, and message.</summary>
    public Action<string, TimelineAnchor, string>? OnMetric { get; set; }
    /// <summary>Raised when capture activity starts/stops so overlays can hide/show safely.</summary>
    public Action<bool>? OnSamplingChanged { get; set; }

    /// <summary>Active capture source kind governing adaptive sampling interval.</summary>
    public CaptureSourceKind CaptureSource
    {
        get { lock (_gate) return _captureSource; }
        set { lock (_gate) _captureSource = value; }
    }

    /// <summary>Current monotonic revision token.</summary>
    public ulong Revision { get { lock (_gate) return _revision; } }

    /// <summary>True when started and accepting sample requests.</summary>
    public bool IsStarted { get { lock (_gate) return _started; } }

    /// <summary>Initializes a scene sampler with injectable OS hooks.</summary>
    public LiveSceneSampler(
        Func<int, int, double, CancellationToken, Task<Observation>> capture,
        Func<LiveSurface?> resolveSurface,
        Func<LiveSurface, ScreenPoint, bool>? receivesPoint = null,
        Func<int, CancellationToken, Task<bool>>? focusClear = null,
        IImageCodecAndOcr? ocrEngine = null,
        INanoClock? clock = null)
    {
        _capture = capture ?? throw new ArgumentNullException(nameof(capture));
        _resolveSurface = resolveSurface ?? throw new ArgumentNullException(nameof(resolveSurface));
        _receivesPoint = receivesPoint ?? (static (_, _) => true);
        _focusClear = focusClear ?? (static (_, _) => Task.FromResult(true));
        _ocrEngine = ocrEngine;
        _clock = clock ?? SystemNanoClock.Shared;
    }

    /// <summary>
    /// Computes the adaptive minimum sampling interval (milliseconds) based on capture backend,
    /// direct-click mode, and whether speech is currently open.
    /// </summary>
    public static int ComputeAdaptiveIntervalMs(
        CaptureSourceKind source,
        bool directClicksEnabled,
        bool isSpeechOpen)
    {
        int baseMs = source switch
        {
            CaptureSourceKind.DxgiDesktopDuplication => 120,
            CaptureSourceKind.WgcMonitor => 160,
            CaptureSourceKind.PrefetchOnly => 240,
            CaptureSourceKind.GdiFallback => 340,
            CaptureSourceKind.RemoteOrVdi => 460,
            CaptureSourceKind.SoftwareRender => 520,
            _ => 220,
        };
        if (!directClicksEnabled)
        {
            baseMs = (int)(baseMs * 1.5);
        }
        if (!isSpeechOpen)
        {
            baseMs = (int)(baseMs * 1.25);
        }
        return Math.Clamp(baseMs, 100, 1000);
    }

    /// <summary>Starts sampling in realtime stream mode.</summary>
    public void Start(Preferences prefs, CaptureSourceKind source = CaptureSourceKind.WgcMonitor, bool allowDirectClicks = true)
    {
        ArgumentNullException.ThrowIfNull(prefs);
        Stop();
        lock (_gate)
        {
            if (!prefs.UsesWebRtcVoiceSession || prefs.AllowWebRtcScreen != true)
            {
                return;
            }
            _mode = SceneSamplerMode.RealtimeStream;
            _captureSource = source;
            _directClicksEnabled = allowDirectClicks;
            _imageLimit = prefs.Pace.GetImageLimit();
            _jpegQuality = prefs.Pace.GetJpegQuality();
            _started = true;
        }
    }

    /// <summary>Starts background frame prefetching without requiring a realtime video track.</summary>
    public void StartPrefetch(Preferences prefs, CaptureSourceKind source = CaptureSourceKind.PrefetchOnly)
    {
        ArgumentNullException.ThrowIfNull(prefs);
        Stop();
        lock (_gate)
        {
            _mode = SceneSamplerMode.PrefetchOnly;
            _captureSource = source;
            _directClicksEnabled = true;
            _imageLimit = prefs.Pace.GetImageLimit();
            _jpegQuality = prefs.Pace.GetJpegQuality();
            _started = true;
        }
    }

    /// <summary>Stops sampling and discards pending requests, caches, and evidence.</summary>
    public void Stop()
    {
        CancellationTokenSource? cts;
        lock (_gate)
        {
            _started = false;
            _directClicksEnabled = true;
            _speechOpen = false;
            _deltaRetry = null;
            _revision++;
            _evidence = null;
            _cached = null;
            _pending = null;
            _openingSurface = null;
            _previous = null;
            _lastFrameSubmittedNs = null;
            _nextCaptureNs = 0;
            cts = _workerCts;
            _workerCts = null;
            _workerRunning = false;
        }
        cts?.Cancel();
        cts?.Dispose();
    }

    /// <summary>Returns the current foreground surface if started and valid.</summary>
    public LiveSurface? CurrentSurface()
    {
        lock (_gate)
        {
            if (!_started) return null;
        }
        return _resolveSurface();
    }

    /// <summary>Requests a read-only capture burst for <paramref name="reason"/>.</summary>
    public void Request(SceneSampleReason reason)
    {
        lock (_gate)
        {
            if (!_started) return;
            if (!_directClicksEnabled && SuppressSpeechCapture && reason is SceneSampleReason.Speech or SceneSampleReason.SpeechEnd)
            {
                _speechOpen = false;
                _deltaRetry = null;
                return;
            }
            if (reason is SceneSampleReason.Speech or SceneSampleReason.SpeechEnd)
            {
                _speechOpen = reason == SceneSampleReason.Speech;
                _deltaRetry = null;
            }
        }

        TimelineAnchor anchor = TimelineAnchor.Capture(_clock);
        LiveSurface? surface = _resolveSurface();
        if (!surface.HasValue)
        {
            ResetState();
            OnMetric?.Invoke("live.frame", anchor, $"{reason} · unavailable");
            return;
        }

        Enqueue(reason, surface.Value, anchor);
    }

    /// <summary>Attempts to recover a missing opening frame during partial speech updates.</summary>
    public void PrepareSpeech()
    {
        LiveSurface? surface;
        lock (_gate)
        {
            if (!_started || !_speechOpen || _workerRunning) return;
            surface = _resolveSurface();
            if (!surface.HasValue || surface == _deltaRetry || surface == _evidence?.Surface) return;
            _deltaRetry = surface;
        }
        Enqueue(SceneSampleReason.Speech, surface.Value, TimelineAnchor.Capture(_clock));
    }

    /// <summary>Consumes and returns current visual evidence if still fresh and valid.</summary>
    public Evidence? TakeEvidence()
    {
        lock (_gate)
        {
            Evidence? ev = _evidence;
            _evidence = null;
            return ev is not null && ev.IsCurrent ? ev : null;
        }
    }

    /// <summary>Peeks the fresh prefetched frame without consuming it.</summary>
    public Observation? PeekFreshFrame(int processId, double maxAgeSeconds = 0.65)
    {
        (LiveSurface Surface, Observation Frame, long UntilNs) cached;
        lock (_gate)
        {
            if (_cached is not { } existing) return null;
            cached = existing;
        }
        double age = (_clock.UtcNow - cached.Frame.CapturedAt).TotalSeconds;
        if ((processId != 0 && processId != cached.Surface.ProcessId)
            || _clock.NowUptimeNs >= cached.UntilNs
            || cached.Frame.Accessibility.Secure
            || age < 0.0
            || age > maxAgeSeconds)
        {
            return null;
        }
        return _resolveSurface() == cached.Surface ? cached.Frame : null;
    }

    /// <summary>Consumes and returns a fresh cached frame if valid.</summary>
    public Observation? TakeFreshFrame(int processId, double maxAgeSeconds = 0.3)
    {
        Observation? frame = PeekFreshFrame(processId, maxAgeSeconds);
        lock (_gate) { _cached = null; }
        return frame;
    }

    private void ResetState()
    {
        CancellationTokenSource? cts;
        lock (_gate)
        {
            _revision++;
            _evidence = null;
            _cached = null;
            _pending = null;
            _openingSurface = null;
            _previous = null;
            _lastFrameSubmittedNs = null;
            _nextCaptureNs = 0;
            cts = _workerCts;
            _workerCts = null;
            _workerRunning = false;
        }
        cts?.Cancel();
        cts?.Dispose();
    }

    private void Enqueue(SceneSampleReason reason, LiveSurface surface, TimelineAnchor anchor)
    {
        CancellationTokenSource? ctsToStart = null;
        lock (_gate)
        {
            _revision++;
            if (reason != SceneSampleReason.SpeechEnd) _evidence = null;
            _cached = null;
            bool includesStart = reason == SceneSampleReason.Speech
                || (reason == SceneSampleReason.SpeechEnd && _openingSurface == surface);
            _openingSurface = reason == SceneSampleReason.Speech ? surface : null;
            _pending = (reason, surface, anchor, includesStart);
            if (!_workerRunning)
            {
                _workerRunning = true;
                ctsToStart = new CancellationTokenSource();
                _workerCts = ctsToStart;
            }
        }
        if (ctsToStart is not null)
        {
            _ = Task.Run(() => DrainAsync(ctsToStart.Token));
        }
    }

    private async Task DrainAsync(CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            (SceneSampleReason Reason, LiveSurface Surface, TimelineAnchor Anchor, bool IncludesSpeechStart) item;
            ulong reqRev;
            int limit;
            double quality;
            SceneSamplerMode mode;
            bool directClicks;
            long waitMs;
            int intervalMs;

            lock (_gate)
            {
                if (!_started || !_pending.HasValue)
                {
                    _workerRunning = false;
                    return;
                }
                item = _pending.Value;
                _pending = null;
                reqRev = _revision;
                limit = _imageLimit;
                quality = _jpegQuality;
                mode = _mode;
                directClicks = _directClicksEnabled;
                intervalMs = ComputeAdaptiveIntervalMs(_captureSource, directClicks, _speechOpen);
                waitMs = Math.Max(0L, (_nextCaptureNs - _clock.NowUptimeNs) / 1_000_000L);
            }

            if (waitMs > 0)
            {
                try
                {
                    await _clock.DelayAsync(TimeSpan.FromMilliseconds(waitMs), ct).ConfigureAwait(false);
                }
                catch (OperationCanceledException)
                {
                    return;
                }
            }

            if (item.Anchor.ElapsedMs(_clock) >= MaxRequestAgeMs)
            {
                lock (_gate)
                {
                    if (reqRev == _revision) { _evidence = null; _openingSurface = null; }
                }
                OnMetric?.Invoke("live.frame", item.Anchor, $"{item.Reason} · 请求已过期");
                continue;
            }

            long startNs = _clock.NowUptimeNs;
            lock (_gate) { _nextCaptureNs = startNs + intervalMs * 1_000_000L; }

            BeginSampling();
            Observation frame;
            try
            {
                frame = await _capture(item.Surface.ProcessId, limit, quality, ct).ConfigureAwait(false);
                if (!item.Surface.Matches(frame) || frame.Accessibility.Secure || frame.LimitedSharing || !frame.HasStructure)
                {
                    throw new DiveError("capture_invalid");
                }
                if (!await _focusClear(item.Surface.ProcessId, ct).ConfigureAwait(false))
                {
                    throw new DiveError("focus_protected");
                }
            }
            catch (OperationCanceledException)
            {
                EndSampling();
                return;
            }
            catch (Exception ex) when (ex is DiveError or IOException or InvalidOperationException)
            {
                EndSampling();
                lock (_gate)
                {
                    if (reqRev == _revision) { _evidence = null; _previous = null; _openingSurface = null; }
                }
                OnMetric?.Invoke(mode == SceneSamplerMode.PrefetchOnly ? "prefetch.frame" : "live.frame", item.Anchor, $"{item.Reason} · {ex.Message}");
                continue;
            }
            EndSampling();

            if (ct.IsCancellationRequested) return;
            lock (_gate)
            {
                if (reqRev != _revision) continue;
                _openingSurface = null;
            }

            if (_resolveSurface() != item.Surface)
            {
                lock (_gate) { _evidence = null; _previous = null; }
                continue;
            }

            if (item.Reason != SceneSampleReason.Result)
            {
                long cacheMs = mode == SceneSamplerMode.PrefetchOnly ? 650 : 300;
                lock (_gate) { _cached = (item.Surface, frame, _clock.NowUptimeNs + cacheMs * 1_000_000L); }
            }

            if (mode == SceneSamplerMode.PrefetchOnly)
            {
                lock (_gate)
                {
                    _previous = (item.Surface, frame.Picture.SampleLuma);
                    if (item.IncludesSpeechStart)
                    {
                        var scan = new ClickAlignment(frame, _ocrEngine);
                        _evidence = new Evidence(this, _revision, item.Surface, frame, null, scan, startNs + MaxEvidenceLifetimeNs);
                    }
                }
                OnMetric?.Invoke("prefetch.frame", item.Anchor, $"{item.Reason} · {frame.Picture.Width}×{frame.Picture.Height}");
                continue;
            }

            bool duplicate;
            bool recentSpeechDuplicate;
            lock (_gate)
            {
                duplicate = item.Reason != SceneSampleReason.Speech
                    && _previous.HasValue
                    && _previous.Value.Surface == item.Surface
                    && CoreFfiClient.Delta(_previous.Value.Sample, frame.Picture.SampleLuma) < 0.002;
                recentSpeechDuplicate = !directClicks
                    && item.Reason == SceneSampleReason.Speech
                    && _previous.HasValue
                    && _previous.Value.Surface == item.Surface
                    && _lastFrameSubmittedNs.HasValue
                    && (startNs - _lastFrameSubmittedNs.Value) < 2_500_000_000L;
            }

            bool shouldSubmit = directClicks
                ? (!duplicate || item.Reason == SceneSampleReason.SpeechEnd)
                : (!duplicate && !recentSpeechDuplicate);
            bool accepted = !shouldSubmit || (OnFrame?.Invoke(frame.Picture) == true);
            lock (_gate)
            {
                if (reqRev != _revision) continue;
                if (!accepted)
                {
                    _previous = null;
                    _lastFrameSubmittedNs = null;
                    _evidence = null;
                    _cached = null;
                    continue;
                }
                if (shouldSubmit)
                {
                    _previous = (item.Surface, frame.Picture.SampleLuma);
                    _lastFrameSubmittedNs = startNs;
                }
                if (item.IncludesSpeechStart)
                {
                    ClickAlignment? scan = directClicks && _ocrEngine is not null ? new ClickAlignment(frame, _ocrEngine) : null;
                    _evidence = new Evidence(this, _revision, item.Surface, frame, null, scan, startNs + MaxEvidenceLifetimeNs);
                }
                else if (item.Reason == SceneSampleReason.SpeechEnd && _evidence is { } first)
                {
                    if (first.Surface == item.Surface && string.Equals(first.Source.BundleOrAppId, frame.BundleOrAppId, StringComparison.Ordinal))
                    {
                        _evidence = new Evidence(this, _revision, item.Surface, first.Source, duplicate ? null : frame, null, first._expiresUptimeNs);
                    }
                    else
                    {
                        _evidence = null;
                    }
                }
            }
            string detail = !shouldSubmit ? (recentSpeechDuplicate ? "复用近期画面" : "画面无明显变化") : $"{frame.Picture.Width}×{frame.Picture.Height}";
            OnMetric?.Invoke("live.frame", item.Anchor, $"{item.Reason} · {detail}");
        }
    }

    private void BeginSampling()
    {
        bool notify;
        lock (_gate) { _activeSamples++; notify = _activeSamples == 1; }
        if (notify) OnSamplingChanged?.Invoke(true);
    }

    private void EndSampling()
    {
        bool notify;
        lock (_gate) { _activeSamples = Math.Max(0, _activeSamples - 1); notify = _activeSamples == 0; }
        if (notify) OnSamplingChanged?.Invoke(false);
    }
}
