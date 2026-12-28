using AirCue.Core.Interop;

namespace AirCue.Core.Domain;

/// <summary>Windows process integrity level returned by token inspection.</summary>
public enum ProcessIntegrityLevel
{
    /// <summary>Integrity level could not be determined.</summary>
    Unknown,
    /// <summary>Untrusted integrity (S-1-16-0).</summary>
    Untrusted,
    /// <summary>Low integrity / AppContainer / sandbox (S-1-16-4096).</summary>
    Low,
    /// <summary>Standard user medium integrity (S-1-16-8192).</summary>
    Medium,
    /// <summary>Medium-plus integrity (S-1-16-8448).</summary>
    MediumPlus,
    /// <summary>Elevated administrator high integrity (S-1-16-12288).</summary>
    High,
    /// <summary>System integrity (S-1-16-16384).</summary>
    System,
    /// <summary>Protected process integrity (S-1-16-20480+).</summary>
    Protected,
}

/// <summary>
/// Platform-neutral snapshot of an enumerated or foreground desktop window.
/// </summary>
public sealed record WindowSnapshot(
    int ProcessId,
    long WindowHandle,
    string AppId,
    string ExecutablePath,
    string AppName,
    string Title,
    ScreenRect BoundsPx,
    ScreenRect ExtendedFrameBoundsPx,
    bool IsCloaked = false,
    bool IsMinimized = false,
    bool IsMaximized = false,
    bool IsForeground = false,
    bool IsElevated = false,
    ProcessIntegrityLevel IntegrityLevel = ProcessIntegrityLevel.Unknown,
    bool IsSelfProcess = false,
    bool IsDesktop = false,
    bool IsSecureDesktop = false,
    string MonitorId = "",
    double DpiScale = 1.0)
{
    /// <summary>Effective frame bounds preferring <c>DWMWA_EXTENDED_FRAME_BOUNDS</c> when non-empty.</summary>
    public ScreenRect EffectiveBoundsPx => !ExtendedFrameBoundsPx.IsEmpty ? ExtendedFrameBoundsPx : BoundsPx;
}

/// <summary>
/// Captured video frame with cached 320×200 luma sample and lazy JPEG encoding,
/// mirroring macOS <c>Picture</c> in <c>Sources/Domain.swift</c>.
/// </summary>
public sealed class PictureFrame
{
    private readonly object _jpegLock = new();
    private readonly Func<byte[]>? _jpegEncoder;
    private byte[]? _cachedJpeg;

    /// <summary>Frame pixel width.</summary>
    public int Width { get; }

    /// <summary>Frame pixel height.</summary>
    public int Height { get; }

    /// <summary>Downsampled 320×200 grayscale luminance buffer used for fast change detection.</summary>
    public byte[] SampleLuma { get; }

    /// <summary>Optional raw pixel buffer (e.g. BGRA8 or RGBA8) for 1:1 native ROI cropping.</summary>
    public ReadOnlyMemory<byte> PixelData { get; }

    /// <summary>Pixel format identifier (e.g. <c>RGBA8</c> or <c>BGRA8</c>).</summary>
    public string PixelFormat { get; }

    /// <summary>Monotonic uptime timestamp in nanoseconds when the frame was captured.</summary>
    public long CapturedUptimeNs { get; }

    /// <summary>True when capture failed closed due to blank, DRM-protected, or secure-desktop content.</summary>
    public bool IsBlankOrProtected { get; }

    /// <summary>Cached JPEG bytes if already encoded, otherwise <c>null</c>.</summary>
    public byte[]? CachedJpeg
    {
        get
        {
            lock (_jpegLock)
            {
                return _cachedJpeg;
            }
        }
    }

    /// <summary>Initializes a captured frame.</summary>
    public PictureFrame(
        int width,
        int height,
        byte[] sampleLuma,
        ReadOnlyMemory<byte> pixelData = default,
        string pixelFormat = "RGBA8",
        long capturedUptimeNs = 0,
        bool isBlankOrProtected = false,
        byte[]? cachedJpeg = null,
        Func<byte[]>? jpegEncoder = null)
    {
        Width = width;
        Height = height;
        SampleLuma = sampleLuma ?? throw new ArgumentNullException(nameof(sampleLuma));
        PixelData = pixelData;
        PixelFormat = pixelFormat;
        CapturedUptimeNs = capturedUptimeNs;
        IsBlankOrProtected = isBlankOrProtected;
        _cachedJpeg = cachedJpeg;
        _jpegEncoder = jpegEncoder;
    }

    /// <summary>Encodes and caches JPEG bytes lazily on first demand.</summary>
    public byte[] GetOrEncodeJpeg()
    {
        lock (_jpegLock)
        {
            if (_cachedJpeg is not null)
            {
                return _cachedJpeg;
            }
            if (_jpegEncoder is null)
            {
                throw new DiveError("无法启动图像编码器。");
            }
            _cachedJpeg = _jpegEncoder();
            return _cachedJpeg;
        }
    }

    /// <summary>
    /// Extracts an 88×48 grayscale patch centered at <paramref name="point"/> in <paramref name="bounds"/>.
    /// Uses <paramref name="pixelFormat"/> BGRA8/RGBA8 when <see cref="PixelData"/> is populated.
    /// </summary>
    public byte[] Patch(ScreenPoint point, ScreenRect bounds)
    {
        if (PixelData.IsEmpty || Width <= 0 || Height <= 0 || bounds.Width < 1 || bounds.Height < 1)
        {
            return [];
        }

        long stride = (long)Width * 4;
        if (PixelData.Length < stride * Height)
        {
            return [];
        }

        double cx = (point.X - bounds.MinX) * Width / bounds.Width;
        double cy = (point.Y - bounds.MinY) * Height / bounds.Height;
        int startX = (int)Math.Floor(cx - 44.0);
        int startY = (int)Math.Floor(cy - 24.0);
        bool isBgra = string.Equals(PixelFormat, "BGRA8", StringComparison.OrdinalIgnoreCase);

        var span = PixelData.Span;
        var patch = new byte[88 * 48];
        for (int dy = 0; dy < 48; dy++)
        {
            int sy = startY + dy;
            if ((uint)sy >= (uint)Height)
            {
                continue;
            }
            int rowOffset = (int)(sy * stride);
            for (int dx = 0; dx < 88; dx++)
            {
                int sx = startX + dx;
                if ((uint)sx >= (uint)Width)
                {
                    continue;
                }
                int idx = rowOffset + sx * 4;
                byte r = isBgra ? span[idx + 2] : span[idx];
                byte g = span[idx + 1];
                byte b = isBgra ? span[idx] : span[idx + 2];
                patch[dy * 88 + dx] = (byte)((r * 77 + g * 150 + b * 29) >> 8);
            }
        }
        return patch;
    }

    /// <summary>True when a luma sample exhibits sufficient visual structure (non-blank frame).</summary>
    public static bool HasContent(ReadOnlySpan<byte> luma)
    {
        if (luma.Length < 16)
        {
            return false;
        }
        byte min = 255;
        byte max = 0;
        long sum = 0;
        for (int i = 0; i < luma.Length; i++)
        {
            byte v = luma[i];
            if (v < min) min = v;
            if (v > max) max = v;
            sum += v;
        }
        if (max - min < 18)
        {
            return false;
        }
        double mean = (double)sum / luma.Length;
        double varSum = 0;
        for (int i = 0; i < luma.Length; i++)
        {
            double d = luma[i] - mean;
            varSum += d * d;
        }
        return (varSum / luma.Length) >= 24.0;
    }

    /// <summary>
    /// Structural patch comparison mirroring macOS <c>Picture.samePatch(_:_:strict:)</c>.
    /// </summary>
    public static bool SamePatch(ReadOnlySpan<byte> a, ReadOnlySpan<byte> b, bool strict)
    {
        if (a.Length != 88 * 48 || a.Length != b.Length)
        {
            return false;
        }

        double changed = CoreFfiClient.Delta(a, b);
        if (changed < (strict ? 0.035 : 0.10))
        {
            return true;
        }
        if (strict)
        {
            return false;
        }

        long shiftSum = 0;
        for (int i = 0; i < a.Length; i++)
        {
            shiftSum += b[i] - a[i];
        }
        int shift = (int)(shiftSum / a.Length);
        int absolute = 0;
        int edges = 0;
        int same = 0;
        int outliers = 0;

        for (int y = 1; y < 47; y++)
        {
            for (int x = 1; x < 87; x++)
            {
                int i = y * 88 + x;
                int error = Math.Abs(b[i] - a[i] - shift);
                absolute += error;
                if (error > 32) outliers++;
                int ax = a[i + 1] - a[i - 1];
                int ay = a[i + 88] - a[i - 88];
                int bx = b[i + 1] - b[i - 1];
                int by = b[i + 88] - b[i - 88];
                int p = Math.Abs(ax) + Math.Abs(ay);
                int q = Math.Abs(bx) + Math.Abs(by);
                if (Math.Max(p, q) > 42)
                {
                    edges++;
                    if (Math.Min(p, q) > 23 && ax * bx + ay * by > 0)
                    {
                        same++;
                    }
                }
            }
        }

        if (edges >= 32)
        {
            return same * 100 >= edges * 66 && absolute < 86 * 46 * 25;
        }
        return Math.Abs(shift) < 52 && absolute < 86 * 46 * 10 && outliers < 86;
    }
}

/// <summary>
/// Exact-size luminance/color probe frame paired with its cropped virtual-screen bounds
/// for <c>IScreenCapture</c> visual target tracking.
/// </summary>
public sealed record TimelineProbeFrame(
    PictureFrame Frame,
    ScreenRect FrameBoundsPx);

/// <summary>
/// Full point-in-time observation combining window metadata, accessibility tree, and captured frame,
/// mirroring macOS <c>Observation</c> in <c>Sources/Domain.swift</c>.
/// </summary>
public sealed record Observation(
    int ProcessId,
    string BundleOrAppId,
    string AppName,
    long WindowId,
    ScreenRect Bounds,
    AccessibilityContext Accessibility,
    PictureFrame Picture,
    DateTimeOffset CapturedAt,
    string CaptureRoute = "local",
    bool LimitedSharing = false,
    bool IsDesktop = false,
    bool IsIsolatedUnderlay = false,
    ScreenRect? WindowBounds = null,
    bool IsElevated = false,
    ProcessIntegrityLevel IntegrityLevel = ProcessIntegrityLevel.Unknown,
    double DpiScale = 1.0)
{
    /// <summary>UTC ticks corresponding to <see cref="CapturedAt"/>.</summary>
    public long CapturedTicks => CapturedAt.UtcTicks;

    /// <summary>Effective window frame bounds preferring explicit window bounds, then AX bounds, then capture bounds.</summary>
    public ScreenRect EffectiveWindowBounds => WindowBounds ?? Accessibility.WindowFrame ?? Bounds;

    /// <summary>True when the captured frame is non-blank and not DRM-protected.</summary>
    public bool HasStructure => !Picture.IsBlankOrProtected && PictureFrame.HasContent(Picture.SampleLuma);

    /// <summary>Count of non-window-chrome accessibility controls.</summary>
    public int ContentControlCount => Accessibility.Items.Count(item => !item.WindowControl);

    /// <summary>Throws <see cref="DiveError"/> if the observation lacks shareable or verifiable content.</summary>
    public void RequireVisualContent()
    {
        if (LimitedSharing)
        {
            throw new DiveError("当前桌面未提供可共享的画面，只能使用本机控件和快捷键。未上传。");
        }
        if (Picture.IsBlankOrProtected || (!HasStructure && ContentControlCount == 0))
        {
            throw new DiveError("系统只返回了空白画面，没有可核实的内容。未上传画面。");
        }
    }

    /// <summary>Returns a copy stripped of numbered accessibility items.</summary>
    public Observation WithoutElementNumbers() => this with
    {
        Accessibility = Accessibility with { Items = [] },
    };

    /// <summary>True when <paramref name="next"/> belongs to the same non-secure window and image resolution.</summary>
    public bool SameWindow(Observation next)
    {
        if (Accessibility.Secure || next.Accessibility.Secure)
        {
            return false;
        }
        if (IsDesktop && next.IsDesktop)
        {
            return Bounds.CloseTo(next.Bounds, 1.0)
                && Picture.Width == next.Picture.Width
                && Picture.Height == next.Picture.Height;
        }
        return ProcessId == next.ProcessId
            && string.Equals(BundleOrAppId, next.BundleOrAppId, StringComparison.Ordinal)
            && WindowId == next.WindowId
            && Bounds.CloseTo(next.Bounds, 0.5)
            && Picture.Width == next.Picture.Width
            && Picture.Height == next.Picture.Height;
    }

    /// <summary>Resolves the global target point for <paramref name="action"/> in this observation.</summary>
    public ScreenPoint? ResolveTarget(Action action)
    {
        if (action.Id is int elementId)
        {
            var item = Accessibility.Items.FirstOrDefault(i => i.Id == elementId)
                ?? throw new DiveError("控件已失效，需要重新观察。");
            return item.Frame.Center;
        }
        return action.Point?.ToGlobal(Bounds);
    }

    /// <summary>Mismatch classifications mirroring <c>Observation.Mismatch</c>.</summary>
    public enum MismatchKind
    {
        /// <summary>Window identity or bounds changed.</summary>
        Window,
        /// <summary>Window title changed.</summary>
        Title,
        /// <summary>Focused input control changed.</summary>
        Focus,
        /// <summary>Referenced element ID changed or vanished.</summary>
        Element,
        /// <summary>Local target pixel patch changed.</summary>
        Patch,
        /// <summary>Drag destination pixel patch changed.</summary>
        Destination,
        /// <summary>Whole frame drifted during review confirmation.</summary>
        Review,
    }

    /// <summary>Returns the reason why <paramref name="next"/> invalidates <paramref name="action"/>, or <c>null</c> if still valid.</summary>
    public MismatchKind? CheckMismatch(Observation next, Action action, bool afterReview)
    {
        if (!SameWindow(next) || LimitedSharing != next.LimitedSharing)
        {
            return MismatchKind.Window;
        }

        if (!IsDesktop)
        {
            if (Accessibility.WindowTitle != next.Accessibility.WindowTitle)
            {
                return MismatchKind.Title;
            }
        }
        else if (action.Kind is ActionKind.Key or ActionKind.Text or ActionKind.Follow
            || action.Id is not null
            || (action.Kind == ActionKind.MouseUp && action.Point is not null))
        {
            if (ProcessId != next.ProcessId)
            {
                return MismatchKind.Window;
            }
        }

        if (action.Kind == ActionKind.MouseUp && action.Point is not null
            && (next.LimitedSharing || next.Accessibility.Secure))
        {
            return MismatchKind.Window;
        }

        if (action.Kind is ActionKind.Drag or ActionKind.Stroke or ActionKind.Follow or ActionKind.MouseUp)
        {
            if (afterReview && CoreFfiClient.Delta(Picture.SampleLuma, next.Picture.SampleLuma) >= 0.009)
            {
                return MismatchKind.Review;
            }
            return null;
        }

        if (action.Kind is ActionKind.Key or ActionKind.Text)
        {
            if (Accessibility.FocusedRole != next.Accessibility.FocusedRole)
            {
                return MismatchKind.Focus;
            }
            bool focusRectMatch = (Accessibility.FocusedFrame, next.Accessibility.FocusedFrame) switch
            {
                (ScreenRect a, ScreenRect b) => a.CloseTo(b),
                (null, null) => true,
                _ => false,
            };
            if (!focusRectMatch)
            {
                return MismatchKind.Focus;
            }
        }

        if (action.Id is int id)
        {
            var oldItem = Accessibility.Items.FirstOrDefault(i => i.Id == id);
            var newItem = next.Accessibility.Items.FirstOrDefault(i => i.Id == id);
            if (oldItem is null || newItem is null || !oldItem.CorrespondsTo(newItem))
            {
                return MismatchKind.Element;
            }
        }

        bool IsPatchStable(ScreenPoint pt) =>
            PictureFrame.SamePatch(Picture.Patch(pt, Bounds), next.Picture.Patch(pt, next.Bounds), strict: afterReview);

        ScreenPoint? target = null;
        try
        {
            target = ResolveTarget(action);
        }
        catch (DiveError)
        {
            return MismatchKind.Element;
        }

        if (target is ScreenPoint t)
        {
            if (action.Id is null && !IsPatchStable(t))
            {
                return MismatchKind.Patch;
            }
            if (action.To is UnitPoint dest && !IsPatchStable(dest.ToGlobal(Bounds)))
            {
                return MismatchKind.Destination;
            }
        }

        if (afterReview && CoreFfiClient.Delta(Picture.SampleLuma, next.Picture.SampleLuma) >= 0.009)
        {
            return MismatchKind.Review;
        }

        return null;
    }

    /// <summary>Builds the planner text context mirroring <c>Observation.modelContext(coordinateSpace:opaqueInputHint:)</c>.</summary>
    public string BuildModelContext(CoordinateSpace coordinateSpace = CoordinateSpace.Norm1000, string? opaqueInputHint = null)
    {
        int pw = Picture.Width;
        int ph = Picture.Height;
        bool usePixels = coordinateSpace == CoordinateSpace.ImagePixels && pw > 0 && ph > 0;

        var lines = new List<string>(Accessibility.Items.Count);
        foreach (var item in Accessibility.Items)
        {
            if (item.WindowControl) continue;
            if (usePixels)
            {
                double rx = (item.Frame.Center.X - Bounds.MinX) / Math.Max(1.0, Bounds.Width);
                double ry = (item.Frame.Center.Y - Bounds.MinY) / Math.Max(1.0, Bounds.Height);
                double cx = double.IsFinite(rx) ? Math.Clamp(rx, 0.0, 1.0) : 0.0;
                double cy = double.IsFinite(ry) ? Math.Clamp(ry, 0.0, 1.0) : 0.0;
                int px = Math.Clamp((int)Math.Round(cx * pw, MidpointRounding.AwayFromZero), 0, pw);
                int py = Math.Clamp((int)Math.Round(cy * ph, MidpointRounding.AwayFromZero), 0, ph);
                lines.Add($"#{item.Id} {item.CanonicalRoleName} {item.Label} @{px},{py}");
            }
            else
            {
                var p = UnitPoint.FromGlobal(item.Frame.Center, Bounds);
                lines.Add($"#{item.Id} {item.CanonicalRoleName} {item.Label} @{p.X},{p.Y}");
            }
        }

        string scopePrefix = usePixels
            ? (IsDesktop
                ? $"全桌面画面（{pw}x{ph} 像素坐标，x: 0..{pw}, y: 0..{ph}），当前前台应用 {AppName}"
                : $"应用 {AppName}（{pw}x{ph} 像素坐标，x: 0..{pw}, y: 0..{ph}）")
            : (IsDesktop
                ? $"全桌面画面（0..1000 对应整块显示器），当前前台应用 {AppName}"
                : $"应用 {AppName}");

        string focusDescription;
        if (Accessibility.FocusedRole.IsOpaqueShellRole())
        {
            bool isCleanOpaque = !Accessibility.Secure
                && !Accessibility.FocusedEditableAncestor
                && Accessibility.Readable
                && Accessibility.TraversalComplete
                && Accessibility.FocusQueryClean
                && ContentControlCount == 0
                && !Accessibility.HasNonShellNode
                && (Accessibility.ScrollAreas is null || Accessibility.ScrollAreas.Count == 0)
                && (Accessibility.TextRegions is null || Accessibility.TextRegions.Count == 0)
                && (Accessibility.Readouts is null || Accessibility.Readouts.Count == 0);
            string hint = TextRedaction.Trimmed(opaqueInputHint);
            focusDescription = isCleanOpaque
                ? (hint.Length > 0 ? hint : "无系统控件焦点信息（自绘窗口，本机无法读取内部焦点；若未聚焦请先 click 目标输入框一次）")
                : Accessibility.FocusedCanonicalRole;
        }
        else if (Accessibility.FocusedRole.IsEditableInput())
        {
            focusDescription = Accessibility.FocusedIsEmpty == true
                ? $"{Accessibility.FocusedCanonicalRole}（当前输入框已聚焦且实际为空，框内可见文字仅为热搜/占位提示 placeholder，无法被选中或删除，请直接调用 text 输入）"
                : $"{Accessibility.FocusedCanonicalRole}（当前输入框已聚焦就绪，需要输入时请直接调用 text，无需再次点击输入框）";
        }
        else
        {
            focusDescription = Accessibility.FocusedCanonicalRole;
        }

        return $"{scopePrefix}，窗口 {Accessibility.WindowTitle}，焦点 {focusDescription}\n{string.Join('\n', lines)}";
    }

    /// <summary>Produces a redacted human-readable evidence string for <paramref name="action"/>.</summary>
    public string FormatEvidence(Action action, CoordinateSpace coordinateSpace = CoordinateSpace.Norm1000)
    {
        string actionDesc = action.Describe(coordinateSpace, new ScreenSize(Picture.Width, Picture.Height));
        if (action.Id is int id)
        {
            string? label = Accessibility.Items.FirstOrDefault(i => i.Id == id)?.Label;
            if (!string.IsNullOrEmpty(label))
            {
                return $"{actionDesc}「{label}」";
            }
        }
        if (action.Kind == ActionKind.Shell && action.Command is not null)
        {
            return $"执行命令「{TextRedaction.Compact(TextRedaction.Redact(action.Command), 160)}」";
        }
        if (action.Text is not null)
        {
            return $"输入「{TextRedaction.TruncateCharacters(TextRedaction.Redact(action.Text), 240)}」";
        }
        return actionDesc;
    }
}

/// <summary>Post-action evidence category mirroring macOS <c>ActionFeedback.Evidence</c>.</summary>
public enum ActionFeedbackEvidence
{
    /// <summary>Foreground window or application changed.</summary>
    Window,
    /// <summary>Window title changed.</summary>
    Title,
    /// <summary>Input focus changed.</summary>
    Focus,
    /// <summary>Input field is confirmed focused and ready for typing.</summary>
    FocusReady,
    /// <summary>Visible accessibility controls changed.</summary>
    Controls,
    /// <summary>Pixels near the target point changed.</summary>
    Target,
    /// <summary>Editor input region changed.</summary>
    Editor,
    /// <summary>Scrollable viewport region changed.</summary>
    Viewport,
    /// <summary>Document/list content area updated.</summary>
    Content,
    /// <summary>General screen pixels changed.</summary>
    Screen,
    /// <summary>Stable text output region updated.</summary>
    Output,
    /// <summary>Loading/transition animation still in progress.</summary>
    Loading,
    /// <summary>Unrelated background region changed while target remained static.</summary>
    Background,
    /// <summary>No observable change detected.</summary>
    Unchanged,
}

/// <summary>Post-action verification result mirroring macOS <c>ActionFeedback</c>.</summary>
public sealed record ActionFeedbackResult(
    Observation Frame,
    ActionFeedbackEvidence Evidence,
    int Samples,
    double Change,
    ActionKind Kind,
    bool EditingKey = false)
{
    /// <summary>True when evidence confirms a meaningful change.</summary>
    public bool Changed => Evidence is not (
        ActionFeedbackEvidence.Unchanged
        or ActionFeedbackEvidence.Background
        or ActionFeedbackEvidence.Loading);

    /// <summary>Short diagnostic route tag.</summary>
    public string Route => $"feedback.{Evidence.ToString().ToLowerInvariant()}.{Samples}";
}

/// <summary>Counts consecutive stale observations before input dispatch.</summary>
public sealed class TargetRefreshBudget
{
    /// <summary>Number of consecutive observation misses.</summary>
    public int Misses { get; private set; }

    /// <summary>Increments miss count and returns <c>true</c> if another retry is permitted (max 5).</summary>
    public bool Retry()
    {
        Misses++;
        return Misses < 5;
    }

    /// <summary>Resets miss count when a mutating action is dispatched.</summary>
    public void Dispatched(Action action)
    {
        if (action.HasEffect)
        {
            Misses = 0;
        }
    }

    /// <summary>Resets the budget unconditionally.</summary>
    public void Reset() => Misses = 0;
}
