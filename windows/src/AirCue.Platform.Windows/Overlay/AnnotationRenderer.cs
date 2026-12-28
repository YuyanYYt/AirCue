using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AirCue.Core.Domain;
using AirCue.Platform.Windows.Capture;

namespace AirCue.Platform.Windows.Overlay;

/// <summary>
/// Thread-safe overlay scene state and Direct2D 1.1 / DirectWrite renderer supporting
/// <see cref="AnnotationItem"/> (<c>Box</c>, <c>Circle</c>, <c>Arrow</c>, label),
/// <see cref="DrawingPrimitive"/> (<c>Line</c>, <c>Polyline</c>, <c>Rectangle</c>, <c>Circle</c>,
/// <c>Arc</c>, <c>Arrow</c>, <c>Text1</c>), spotlight cutout, click ripples, and the rounded
/// dark-with-white-halo <c>AI</c> virtual cursor with 12-second auto-fade.
/// </summary>
[SupportedOSPlatform("windows10.0.19041.0")]
public sealed unsafe class AnnotationRenderer : IDisposable
{
    /// <summary>Default annotation lifetime before complete fade-out removal (12 seconds).</summary>
    public static readonly TimeSpan AnnotationLifetime = TimeSpan.FromSeconds(12);

    private static readonly TimeSpan FadeStart = TimeSpan.FromSeconds(10);

    private const uint FigureBeginHollow = 1;
    private const uint FigureBeginFilled = 0;
    private const uint FigureEndOpen = 0;
    private const uint FigureEndClosed = 1;
    private const uint SweepDirectionClockwise = 1;
    private const uint ArcSizeSmall = 0;
    private const uint ArcSizeLarge = 1;

    private const uint CapStyleRound = 2;
    private const uint LineJoinRound = 2;
    private const uint DashStyleSolid = 0;
    private const uint TextAlignmentCenter = 2;
    private const uint ParagraphAlignmentCenter = 2;
    private const uint DrawTextOptionsClip = 0x00000002;
    private const uint MeasuringModeNatural = 0;

    private static readonly Guid IidIDWriteTextFormat = new("9c906818-31d7-4fd3-a151-7c5e225db55a");

    private readonly object _sceneLock = new();
    private readonly List<TimedAnnotation> _annotations = [];
    private readonly List<TimedPrimitive> _primitives = [];
    private ScreenRect? _spotlightRectPx;
    private float _spotlightDimAlpha = 0.42f;
    private bool _dirty = true;

    // Device-dependent resources (confined to the overlay render thread).
    private nint _brush;
    private nint _strokeStyle;
    private nint _labelFormat;
    private nint _badgeFormat;
    private nint _d2dFactory;

    /// <summary>Cursor and click-ripple animator owned by this renderer.</summary>
    public VirtualCursorAnimator Cursor { get; } = new();

    /// <summary>Adds a domain <see cref="AnnotationItem"/> with 12-second auto-fade.</summary>
    public void AddAnnotation(AnnotationItem item, DateTimeOffset utcNow)
    {
        ArgumentNullException.ThrowIfNull(item);
        var created = item.CreatedAt == default ? utcNow : item.CreatedAt;
        lock (_sceneLock)
        {
            _annotations.Add(new TimedAnnotation(item, created));
            _dirty = true;
        }
    }

    /// <summary>Applies a parsed <see cref="DrawingPrimitive"/> to the overlay scene.</summary>
    public void ApplyPrimitive(DrawingPrimitive primitive, DateTimeOffset utcNow, ScreenRect overlayBoundsPx)
    {
        ArgumentNullException.ThrowIfNull(primitive);
        lock (_sceneLock)
        {
            switch (primitive)
            {
                case DrawingPrimitive.Clear:
                    _annotations.Clear();
                    _primitives.Clear();
                    _spotlightRectPx = null;
                    break;

                case DrawingPrimitive.Erase erase:
                    var pt = erase.Point.ToGlobal(overlayBoundsPx);
                    _annotations.RemoveAll(a => a.Item.Rect.InsetBy(-12, -12).Contains(pt));
                    break;

                case DrawingPrimitive.Background bg:
                    if (bg.Command is BackgroundCommand.Off)
                    {
                        _spotlightRectPx = null;
                    }
                    break;

                default:
                    _primitives.Add(new TimedPrimitive(primitive, utcNow));
                    break;
            }
            _dirty = true;
        }
    }

    /// <summary>Enables or clears the translucent spotlight cutout around <paramref name="targetRectPx"/>.</summary>
    public void SetSpotlight(ScreenRect? targetRectPx, float dimAlpha = 0.42f)
    {
        lock (_sceneLock)
        {
            _spotlightRectPx = targetRectPx is { IsEmpty: false } r ? r : null;
            _spotlightDimAlpha = Math.Clamp(dimAlpha, 0f, 0.85f);
            _dirty = true;
        }
    }

    /// <summary>Clears all annotations, primitives, and spotlight masks immediately.</summary>
    public void ClearAll()
    {
        lock (_sceneLock)
        {
            _annotations.Clear();
            _primitives.Clear();
            _spotlightRectPx = null;
            _dirty = true;
        }
    }

    /// <summary>Marks the scene dirty so the next frame is rendered (e.g. after cursor move or window resize).</summary>
    public void MarkDirty()
    {
        lock (_sceneLock)
        {
            _dirty = true;
        }
    }

    /// <summary>
    /// Computes how many milliseconds the overlay render thread may sleep at 0% CPU before
    /// the next animation step or annotation fade transition (<c>0</c> = render immediately,
    /// <c>uint.MaxValue</c> = sleep indefinitely until woken).
    /// </summary>
    public uint GetWaitTimeoutMs(DateTimeOffset utcNow, double monoSeconds)
    {
        lock (_sceneLock)
        {
            int beforeCount = _annotations.Count + _primitives.Count;
            PruneExpiredLocked(utcNow);
            if (_annotations.Count + _primitives.Count != beforeCount)
            {
                _dirty = true;
            }

            if (_dirty || Cursor.HasActiveAnimation(monoSeconds))
            {
                return 0;
            }

            TimeSpan? nextWake = null;
            for (int i = 0; i < _annotations.Count; i++)
            {
                TimeSpan age = utcNow - _annotations[i].CreatedAt;
                if (age >= FadeStart)
                {
                    return 0;
                }
                TimeSpan untilFade = FadeStart - age;
                if (nextWake is null || untilFade < nextWake.Value)
                {
                    nextWake = untilFade;
                }
            }

            for (int i = 0; i < _primitives.Count; i++)
            {
                TimeSpan age = utcNow - _primitives[i].CreatedAt;
                if (age >= FadeStart)
                {
                    return 0;
                }
                TimeSpan untilFade = FadeStart - age;
                if (nextWake is null || untilFade < nextWake.Value)
                {
                    nextWake = untilFade;
                }
            }

            if (nextWake is null)
            {
                return uint.MaxValue;
            }

            return (uint)Math.Clamp(Math.Ceiling(nextWake.Value.TotalMilliseconds), 1.0, 60_000.0);
        }
    }

    /// <summary>Ensures Direct2D/DirectWrite device-dependent brushes, stroke styles, and text formats exist.</summary>
    public void EnsureDeviceResources(nint d2dFactory, nint d2dContext, nint dwriteFactory)
    {
        _d2dFactory = d2dFactory;

        if (_brush == 0 && d2dContext != 0)
        {
            var color = new D2D1_COLOR_F(1f, 1f, 1f, 1f);
            nint brush = 0;
            // ID2D1RenderTarget::CreateSolidColorBrush = slot 8
            if (((delegate* unmanaged[Stdcall]<nint, D2D1_COLOR_F*, nint, nint*, int>)(*(void***)d2dContext)[8])(
                    d2dContext, &color, 0, &brush) >= 0)
            {
                _brush = brush;
            }
        }

        if (_strokeStyle == 0 && d2dFactory != 0)
        {
            var props = new D2D1_STROKE_STYLE_PROPERTIES
            {
                StartCap = CapStyleRound,
                EndCap = CapStyleRound,
                DashCap = CapStyleRound,
                LineJoin = LineJoinRound,
                MiterLimit = 4f,
                DashStyle = DashStyleSolid,
                DashOffset = 0f,
            };
            nint stroke = 0;
            // ID2D1Factory::CreateStrokeStyle = slot 11
            if (((delegate* unmanaged[Stdcall]<nint, D2D1_STROKE_STYLE_PROPERTIES*, nint, uint, nint*, int>)(*(void***)d2dFactory)[11])(
                    d2dFactory, &props, 0, 0, &stroke) >= 0)
            {
                _strokeStyle = stroke;
            }
        }

        if (_labelFormat == 0 && dwriteFactory != 0)
        {
            _labelFormat = CreateTextFormat(dwriteFactory, "Microsoft YaHei UI", 400, 13f);
            if (_labelFormat != 0)
            {
                SetParagraphAlignment(_labelFormat, ParagraphAlignmentCenter);
            }
        }

        if (_badgeFormat == 0 && dwriteFactory != 0)
        {
            _badgeFormat = CreateTextFormat(dwriteFactory, "Segoe UI", 700, 11f);
            if (_badgeFormat != 0)
            {
                SetTextAlignment(_badgeFormat, TextAlignmentCenter);
                SetParagraphAlignment(_badgeFormat, ParagraphAlignmentCenter);
            }
        }
    }

    /// <summary>Releases device-dependent resources (called on device loss or disposal).</summary>
    public void ReleaseDeviceResources()
    {
        if (_brush != 0)
        {
            DxgiDesktopFallback.Release(_brush);
            _brush = 0;
        }
        if (_strokeStyle != 0)
        {
            DxgiDesktopFallback.Release(_strokeStyle);
            _strokeStyle = 0;
        }
        if (_labelFormat != 0)
        {
            DxgiDesktopFallback.Release(_labelFormat);
            _labelFormat = 0;
        }
        if (_badgeFormat != 0)
        {
            DxgiDesktopFallback.Release(_badgeFormat);
            _badgeFormat = 0;
        }
    }

    /// <summary>
    /// Draws one complete frame onto an active Direct2D <c>ID2D1DeviceContext</c> (between
    /// <c>BeginDraw</c>/<c>Clear</c> and <c>EndDraw</c>). Returns <c>true</c> if animations are still active.
    /// </summary>
    public bool RenderFrame(
        nint d2dContext,
        ScreenRect overlayBoundsPx,
        float dpiScale,
        DateTimeOffset utcNow,
        double monoSeconds,
        Func<ScreenPoint, float>? monitorDpiScaleAt = null)
    {
        if (d2dContext == 0 || _brush == 0)
        {
            return false;
        }

        float invDpi = dpiScale > 0 ? 1f / dpiScale : 1f;
        TimedAnnotation[] annSnapshot;
        TimedPrimitive[] primSnapshot;
        ScreenRect? spotlight;
        float dimAlpha;

        lock (_sceneLock)
        {
            PruneExpiredLocked(utcNow);
            _dirty = false;
            annSnapshot = _annotations.Count > 0 ? _annotations.ToArray() : [];
            primSnapshot = _primitives.Count > 0 ? _primitives.ToArray() : [];
            spotlight = _spotlightRectPx;
            dimAlpha = _spotlightDimAlpha;
        }

        Span<ClickRippleSnapshot> ripples = stackalloc ClickRippleSnapshot[6];
        var cursorState = Cursor.Advance(monoSeconds, ripples, out int rippleCount, out bool cursorAnimating);

        if (spotlight is ScreenRect spotPx && !spotPx.IsEmpty)
        {
            DrawSpotlight(d2dContext, overlayBoundsPx, spotPx, dimAlpha, invDpi);
        }

        for (int i = 0; i < annSnapshot.Length; i++)
        {
            float alpha = ComputeFadeAlpha(utcNow - annSnapshot[i].CreatedAt);
            if (alpha > 0.01f)
            {
                DrawAnnotationItem(d2dContext, annSnapshot[i].Item, overlayBoundsPx, invDpi, alpha);
            }
        }

        for (int i = 0; i < primSnapshot.Length; i++)
        {
            float alpha = ComputeFadeAlpha(utcNow - primSnapshot[i].CreatedAt);
            if (alpha > 0.01f)
            {
                DrawPrimitive(d2dContext, primSnapshot[i].Primitive, overlayBoundsPx, invDpi, alpha);
            }
        }

        for (int i = 0; i < rippleCount; i++)
        {
            var r = ripples[i];
            float itemScale = monitorDpiScaleAt?.Invoke(r.Center) ?? 1f;
            var local = ToLocalDip(r.Center, overlayBoundsPx, invDpi);
            float radius = r.RadiusDip * itemScale;
            SetBrushColor(0.22f, 0.72f, 1.0f, r.Alpha);
            DrawEllipse(ctx: d2dContext, new D2D1_ELLIPSE(local, radius, radius), 2.5f * itemScale);
            SetBrushColor(1f, 1f, 1f, r.Alpha * 0.65f);
            DrawEllipse(d2dContext, new D2D1_ELLIPSE(local, Math.Max(1f, radius - 2f * itemScale), Math.Max(1f, radius - 2f * itemScale)), 1.0f * itemScale);
        }

        if (cursorState.IsVisible)
        {
            float cursorScale = monitorDpiScaleAt?.Invoke(cursorState.Position) ?? 1f;
            var local = ToLocalDip(cursorState.Position, overlayBoundsPx, invDpi);
            DrawVirtualCursor(d2dContext, local, cursorState.Opacity, cursorState.IsPressed, cursorState.BadgeText, cursorScale);
        }

        return cursorAnimating || HasFadingItems(annSnapshot, primSnapshot, utcNow);
    }

    private static bool HasFadingItems(TimedAnnotation[] anns, TimedPrimitive[] prims, DateTimeOffset utcNow)
    {
        for (int i = 0; i < anns.Length; i++)
        {
            if (utcNow - anns[i].CreatedAt >= FadeStart) return true;
        }
        for (int i = 0; i < prims.Length; i++)
        {
            if (utcNow - prims[i].CreatedAt >= FadeStart) return true;
        }
        return false;
    }

    private void DrawSpotlight(nint ctx, ScreenRect overlayBoundsPx, ScreenRect spotPx, float dimAlpha, float invDpi)
    {
        float fullW = (float)(overlayBoundsPx.Width * invDpi);
        float fullH = (float)(overlayBoundsPx.Height * invDpi);
        var local = ToLocalRectDip(spotPx, overlayBoundsPx, invDpi);
        float l = Math.Clamp(local.Left, 0f, fullW);
        float t = Math.Clamp(local.Top, 0f, fullH);
        float r = Math.Clamp(local.Right, l, fullW);
        float b = Math.Clamp(local.Bottom, t, fullH);

        SetBrushColor(0.03f, 0.05f, 0.09f, dimAlpha);
        if (t > 0) FillRectangle(ctx, new D2D1_RECT_F(0, 0, fullW, t));
        if (b < fullH) FillRectangle(ctx, new D2D1_RECT_F(0, b, fullW, fullH));
        if (l > 0 && b > t) FillRectangle(ctx, new D2D1_RECT_F(0, t, l, b));
        if (r < fullW && b > t) FillRectangle(ctx, new D2D1_RECT_F(r, t, fullW, b));

        var highlight = new D2D1_ROUNDED_RECT(new D2D1_RECT_F(l, t, r, b), 6f, 6f);
        SetBrushColor(1f, 1f, 1f, 0.85f);
        DrawRoundedRectangle(ctx, highlight, 3.0f);
        SetBrushColor(0.22f, 0.72f, 1.0f, 0.95f);
        DrawRoundedRectangle(ctx, highlight, 1.6f);
    }

    private void DrawAnnotationItem(nint ctx, AnnotationItem item, ScreenRect overlayBoundsPx, float invDpi, float alpha)
    {
        var rect = ToLocalRectDip(item.Rect, overlayBoundsPx, invDpi);
        switch (item.Shape)
        {
            case AnnotationShape.Box:
            {
                var rr = new D2D1_ROUNDED_RECT(rect, 6f, 6f);
                SetBrushColor(1f, 1f, 1f, 0.70f * alpha);
                DrawRoundedRectangle(ctx, rr, 4.5f);
                SetBrushColor(0.98f, 0.32f, 0.24f, 0.95f * alpha);
                DrawRoundedRectangle(ctx, rr, 2.5f);
                break;
            }
            case AnnotationShape.Circle:
            {
                float cx = (rect.Left + rect.Right) * 0.5f;
                float cy = (rect.Top + rect.Bottom) * 0.5f;
                float rx = Math.Max(6f, (rect.Right - rect.Left) * 0.5f);
                float ry = Math.Max(6f, (rect.Bottom - rect.Top) * 0.5f);
                var el = new D2D1_ELLIPSE(new D2D1_POINT_2F(cx, cy), rx, ry);
                SetBrushColor(1f, 1f, 1f, 0.70f * alpha);
                DrawEllipse(ctx, el, 4.5f);
                SetBrushColor(0.98f, 0.32f, 0.24f, 0.95f * alpha);
                DrawEllipse(ctx, el, 2.5f);
                break;
            }
            case AnnotationShape.Arrow:
            {
                var end = new D2D1_POINT_2F((rect.Left + rect.Right) * 0.5f, (rect.Top + rect.Bottom) * 0.5f);
                var start = new D2D1_POINT_2F(end.X - 48f, end.Y - 48f);
                DrawArrowVector(ctx, start, end, 0.98f, 0.32f, 0.24f, alpha, 3.0f);
                break;
            }
        }

        if (!string.IsNullOrWhiteSpace(item.Label))
        {
            var anchor = new D2D1_POINT_2F(rect.Left, Math.Max(4f, rect.Top - 24f));
            DrawLabelPill(ctx, anchor, item.Label, 0.98f, 0.32f, 0.24f, alpha);
        }
    }

    private void DrawPrimitive(nint ctx, DrawingPrimitive primitive, ScreenRect overlayBoundsPx, float invDpi, float alpha)
    {
        switch (primitive)
        {
            case DrawingPrimitive.Line l:
            {
                var (r, g, b) = ParseColor(l.Color);
                var p0 = ToLocalDip(l.From.ToGlobal(overlayBoundsPx), overlayBoundsPx, invDpi);
                var p1 = ToLocalDip(l.To.ToGlobal(overlayBoundsPx), overlayBoundsPx, invDpi);
                float w = (float)Math.Clamp(l.Size, 1.0, 12.0);
                SetBrushColor(1f, 1f, 1f, 0.65f * alpha);
                DrawLine(ctx, p0, p1, w + 2f);
                SetBrushColor(r, g, b, alpha);
                DrawLine(ctx, p0, p1, w);
                break;
            }
            case DrawingPrimitive.Polyline poly when poly.Points.Count >= 2:
            {
                var (r, g, b) = ParseColor(poly.Color);
                float w = (float)Math.Clamp(poly.Size, 1.0, 12.0);
                DrawPolylineGeometry(ctx, poly.Points, overlayBoundsPx, invDpi, r, g, b, alpha, w);
                break;
            }
            case DrawingPrimitive.Rectangle rect:
            {
                var (r, g, b) = ParseColor(rect.Color);
                var globalRect = new ScreenRect(
                    overlayBoundsPx.MinX + overlayBoundsPx.Width * rect.Rect.MinX / 1000.0,
                    overlayBoundsPx.MinY + overlayBoundsPx.Height * rect.Rect.MinY / 1000.0,
                    overlayBoundsPx.Width * rect.Rect.Width / 1000.0,
                    overlayBoundsPx.Height * rect.Rect.Height / 1000.0);
                var rr = new D2D1_ROUNDED_RECT(ToLocalRectDip(globalRect, overlayBoundsPx, invDpi), 4f, 4f);
                float w = (float)Math.Clamp(rect.Size, 1.0, 12.0);
                SetBrushColor(1f, 1f, 1f, 0.65f * alpha);
                DrawRoundedRectangle(ctx, rr, w + 2f);
                SetBrushColor(r, g, b, alpha);
                DrawRoundedRectangle(ctx, rr, w);
                break;
            }
            case DrawingPrimitive.Circle circle:
            {
                var (r, g, b) = ParseColor(circle.Color);
                var center = ToLocalDip(circle.Center.ToGlobal(overlayBoundsPx), overlayBoundsPx, invDpi);
                float rad = (float)Math.Max(4.0, Math.Min(overlayBoundsPx.Width, overlayBoundsPx.Height) * circle.Radius / 1000.0 * invDpi);
                float w = (float)Math.Clamp(circle.Size, 1.0, 12.0);
                var el = new D2D1_ELLIPSE(center, rad, rad);
                SetBrushColor(1f, 1f, 1f, 0.65f * alpha);
                DrawEllipse(ctx, el, w + 2f);
                SetBrushColor(r, g, b, alpha);
                DrawEllipse(ctx, el, w);
                break;
            }
            case DrawingPrimitive.Arc arc:
            {
                var (r, g, b) = ParseColor(arc.Color);
                var center = ToLocalDip(arc.Center.ToGlobal(overlayBoundsPx), overlayBoundsPx, invDpi);
                float rad = (float)Math.Max(4.0, Math.Min(overlayBoundsPx.Width, overlayBoundsPx.Height) * arc.Radius / 1000.0 * invDpi);
                float w = (float)Math.Clamp(arc.Size, 1.0, 12.0);
                DrawArcGeometry(ctx, center, rad, arc.StartAngle, arc.EndAngle, r, g, b, alpha, w);
                break;
            }
            case DrawingPrimitive.Arrow arrow:
            {
                var (r, g, b) = ParseColor(arrow.Color);
                var p0 = ToLocalDip(arrow.From.ToGlobal(overlayBoundsPx), overlayBoundsPx, invDpi);
                var p1 = ToLocalDip(arrow.To.ToGlobal(overlayBoundsPx), overlayBoundsPx, invDpi);
                float w = (float)Math.Clamp(arrow.Size, 1.5, 12.0);
                DrawArrowVector(ctx, p0, p1, r, g, b, alpha, w);
                break;
            }
            case DrawingPrimitive.Text1 text:
            {
                var (r, g, b) = ParseColor(text.Color);
                var pt = ToLocalDip(text.Point.ToGlobal(overlayBoundsPx), overlayBoundsPx, invDpi);
                DrawLabelPill(ctx, pt, text.Text, r, g, b, alpha);
                break;
            }
        }
    }

    private void DrawVirtualCursor(nint ctx, D2D1_POINT_2F tip, float opacity, bool isPressed, string badgeText, float monitorScale = 1f)
    {
        float scale = (isPressed ? 0.90f : 1.0f) * Math.Clamp(monitorScale, 0.5f, 4.0f);

        // Pointer triangle beak anchored precisely at hotspot (tip.X, tip.Y).
        nint geom = 0;
        if (_d2dFactory != 0 && CreatePathGeometry(_d2dFactory, &geom) >= 0 && geom != 0)
        {
            try
            {
                nint sink = 0;
                if (OpenGeometry(geom, &sink) >= 0 && sink != 0)
                {
                    SinkBeginFigure(sink, tip, FigureBeginFilled);
                    SinkAddLine(sink, new D2D1_POINT_2F(tip.X + 4f * scale, tip.Y + 18f * scale));
                    SinkAddLine(sink, new D2D1_POINT_2F(tip.X + 10f * scale, tip.Y + 12f * scale));
                    SinkAddLine(sink, new D2D1_POINT_2F(tip.X + 18f * scale, tip.Y + 10f * scale));
                    SinkEndFigure(sink, FigureEndClosed);
                    _ = SinkClose(sink);
                    DxgiDesktopFallback.Release(sink);
                }

                SetBrushColor(1f, 1f, 1f, 0.95f * opacity);
                DrawGeometry(ctx, geom, 3.6f);
                SetBrushColor(0.08f, 0.09f, 0.13f, 0.96f * opacity);
                FillGeometry(ctx, geom);
            }
            finally
            {
                DxgiDesktopFallback.Release(geom);
            }
        }

        // Rounded dark capsule badge with crisp white outer halo ("AI").
        float badgeW = Math.Max(30f, 16f + badgeText.Length * 8f) * scale;
        float badgeH = 20f * scale;
        var pillRect = new D2D1_RECT_F(
            tip.X + 12f * scale,
            tip.Y + 14f * scale,
            tip.X + 12f * scale + badgeW,
            tip.Y + 14f * scale + badgeH);
        var pill = new D2D1_ROUNDED_RECT(pillRect, badgeH * 0.5f, badgeH * 0.5f);

        SetBrushColor(1f, 1f, 1f, 0.92f * opacity);
        DrawRoundedRectangle(ctx, pill, 3.2f);
        SetBrushColor(0.08f, 0.09f, 0.13f, 0.95f * opacity);
        FillRoundedRectangle(ctx, pill);
        SetBrushColor(0.28f, 0.76f, 1.0f, 0.55f * opacity);
        DrawRoundedRectangle(ctx, pill, 1.0f);

        if (_badgeFormat != 0)
        {
            SetBrushColor(1f, 1f, 1f, opacity);
            DrawText(ctx, badgeText, _badgeFormat, pillRect);
        }
    }

    private void DrawArrowVector(nint ctx, D2D1_POINT_2F start, D2D1_POINT_2F end, float r, float g, float b, float alpha, float width)
    {
        SetBrushColor(1f, 1f, 1f, 0.65f * alpha);
        DrawLine(ctx, start, end, width + 2f);
        SetBrushColor(r, g, b, alpha);
        DrawLine(ctx, start, end, width);

        float dx = end.X - start.X;
        float dy = end.Y - start.Y;
        float len = MathF.Sqrt(dx * dx + dy * dy);
        if (len < 2f)
        {
            return;
        }

        float ux = dx / len;
        float uy = dy / len;
        float headLen = MathF.Max(10f, width * 3.8f);
        float headHalf = headLen * 0.45f;
        var baseCenter = new D2D1_POINT_2F(end.X - ux * headLen, end.Y - uy * headLen);
        var left = new D2D1_POINT_2F(baseCenter.X - uy * headHalf, baseCenter.Y + ux * headHalf);
        var right = new D2D1_POINT_2F(baseCenter.X + uy * headHalf, baseCenter.Y - ux * headHalf);

        nint geom = 0;
        if (_d2dFactory != 0 && CreatePathGeometry(_d2dFactory, &geom) >= 0 && geom != 0)
        {
            try
            {
                nint sink = 0;
                if (OpenGeometry(geom, &sink) >= 0 && sink != 0)
                {
                    SinkBeginFigure(sink, end, FigureBeginFilled);
                    SinkAddLine(sink, left);
                    SinkAddLine(sink, right);
                    SinkEndFigure(sink, FigureEndClosed);
                    _ = SinkClose(sink);
                    DxgiDesktopFallback.Release(sink);
                }

                SetBrushColor(1f, 1f, 1f, 0.7f * alpha);
                DrawGeometry(ctx, geom, 2.0f);
                SetBrushColor(r, g, b, alpha);
                FillGeometry(ctx, geom);
            }
            finally
            {
                DxgiDesktopFallback.Release(geom);
            }
        }
    }

    private void DrawPolylineGeometry(
        nint ctx,
        IReadOnlyList<UnitPoint> points,
        ScreenRect overlayBoundsPx,
        float invDpi,
        float r,
        float g,
        float b,
        float alpha,
        float width)
    {
        if (_d2dFactory == 0 || points.Count < 2)
        {
            return;
        }

        nint geom = 0;
        if (CreatePathGeometry(_d2dFactory, &geom) < 0 || geom == 0)
        {
            return;
        }

        try
        {
            nint sink = 0;
            if (OpenGeometry(geom, &sink) >= 0 && sink != 0)
            {
                var p0 = ToLocalDip(points[0].ToGlobal(overlayBoundsPx), overlayBoundsPx, invDpi);
                SinkBeginFigure(sink, p0, FigureBeginHollow);
                for (int i = 1; i < points.Count; i++)
                {
                    var pi = ToLocalDip(points[i].ToGlobal(overlayBoundsPx), overlayBoundsPx, invDpi);
                    SinkAddLine(sink, pi);
                }
                SinkEndFigure(sink, FigureEndOpen);
                _ = SinkClose(sink);
                DxgiDesktopFallback.Release(sink);
            }

            SetBrushColor(1f, 1f, 1f, 0.6f * alpha);
            DrawGeometry(ctx, geom, width + 2f);
            SetBrushColor(r, g, b, alpha);
            DrawGeometry(ctx, geom, width);
        }
        finally
        {
            DxgiDesktopFallback.Release(geom);
        }
    }

    private void DrawArcGeometry(
        nint ctx,
        D2D1_POINT_2F center,
        float radius,
        double startDeg,
        double endDeg,
        float r,
        float g,
        float b,
        float alpha,
        float width)
    {
        if (_d2dFactory == 0)
        {
            return;
        }

        double sweep = endDeg - startDeg;
        if (Math.Abs(sweep) >= 359.5)
        {
            var el = new D2D1_ELLIPSE(center, radius, radius);
            SetBrushColor(r, g, b, alpha);
            DrawEllipse(ctx, el, width);
            return;
        }

        double sRad = startDeg * Math.PI / 180.0;
        double eRad = endDeg * Math.PI / 180.0;
        var startPt = new D2D1_POINT_2F(center.X + (float)(Math.Cos(sRad) * radius), center.Y + (float)(Math.Sin(sRad) * radius));
        var endPt = new D2D1_POINT_2F(center.X + (float)(Math.Cos(eRad) * radius), center.Y + (float)(Math.Sin(eRad) * radius));

        nint geom = 0;
        if (CreatePathGeometry(_d2dFactory, &geom) < 0 || geom == 0)
        {
            return;
        }

        try
        {
            nint sink = 0;
            if (OpenGeometry(geom, &sink) >= 0 && sink != 0)
            {
                var arc = new D2D1_ARC_SEGMENT
                {
                    Point = endPt,
                    Size = new D2D1_SIZE_F(radius, radius),
                    RotationAngle = 0f,
                    SweepDirection = sweep >= 0 ? SweepDirectionClockwise : 0u,
                    ArcSize = Math.Abs(sweep) > 180.0 ? ArcSizeLarge : ArcSizeSmall,
                };
                SinkBeginFigure(sink, startPt, FigureBeginHollow);
                SinkAddArc(sink, &arc);
                SinkEndFigure(sink, FigureEndOpen);
                _ = SinkClose(sink);
                DxgiDesktopFallback.Release(sink);
            }

            SetBrushColor(1f, 1f, 1f, 0.6f * alpha);
            DrawGeometry(ctx, geom, width + 2f);
            SetBrushColor(r, g, b, alpha);
            DrawGeometry(ctx, geom, width);
        }
        finally
        {
            DxgiDesktopFallback.Release(geom);
        }
    }

    private void DrawLabelPill(nint ctx, D2D1_POINT_2F anchor, string label, float r, float g, float b, float alpha)
    {
        if (_labelFormat == 0 || string.IsNullOrWhiteSpace(label))
        {
            return;
        }

        float estW = Math.Clamp(label.Length * 11f + 20f, 44f, 360f);
        var rect = new D2D1_RECT_F(anchor.X, anchor.Y, anchor.X + estW, anchor.Y + 24f);
        var pill = new D2D1_ROUNDED_RECT(rect, 8f, 8f);

        SetBrushColor(0.08f, 0.09f, 0.13f, 0.88f * alpha);
        FillRoundedRectangle(ctx, pill);
        SetBrushColor(r, g, b, 0.90f * alpha);
        DrawRoundedRectangle(ctx, pill, 1.4f);
        SetBrushColor(1f, 1f, 1f, alpha);
        DrawText(ctx, label, _labelFormat, new D2D1_RECT_F(rect.Left + 8f, rect.Top, rect.Right - 8f, rect.Bottom));
    }

    private void PruneExpiredLocked(DateTimeOffset utcNow)
    {
        for (int i = _annotations.Count - 1; i >= 0; i--)
        {
            if (utcNow - _annotations[i].CreatedAt >= AnnotationLifetime)
            {
                _annotations.RemoveAt(i);
            }
        }
        for (int i = _primitives.Count - 1; i >= 0; i--)
        {
            if (utcNow - _primitives[i].CreatedAt >= AnnotationLifetime)
            {
                _primitives.RemoveAt(i);
            }
        }
    }

    private static float ComputeFadeAlpha(TimeSpan age)
    {
        if (age <= TimeSpan.Zero || age < FadeStart)
        {
            return 1f;
        }
        if (age >= AnnotationLifetime)
        {
            return 0f;
        }
        double t = (age - FadeStart).TotalSeconds / (AnnotationLifetime - FadeStart).TotalSeconds;
        return (float)Math.Clamp(1.0 - t * t, 0.0, 1.0);
    }

    private static D2D1_POINT_2F ToLocalDip(ScreenPoint globalPx, ScreenRect overlayBoundsPx, float invDpi) =>
        new((float)((globalPx.X - overlayBoundsPx.MinX) * invDpi), (float)((globalPx.Y - overlayBoundsPx.MinY) * invDpi));

    private static D2D1_RECT_F ToLocalRectDip(ScreenRect globalPx, ScreenRect overlayBoundsPx, float invDpi) =>
        new(
            (float)((globalPx.MinX - overlayBoundsPx.MinX) * invDpi),
            (float)((globalPx.MinY - overlayBoundsPx.MinY) * invDpi),
            (float)((globalPx.MaxX - overlayBoundsPx.MinX) * invDpi),
            (float)((globalPx.MaxY - overlayBoundsPx.MinY) * invDpi));

    private static (float R, float G, float B) ParseColor(string? color)
    {
        if (string.IsNullOrWhiteSpace(color))
        {
            return (0.98f, 0.32f, 0.24f);
        }

        string c = color.Trim();
        if (c.StartsWith('#') && (c.Length == 7 || c.Length == 9))
        {
            try
            {
                int r = Convert.ToInt32(c.Substring(1, 2), 16);
                int g = Convert.ToInt32(c.Substring(3, 2), 16);
                int b = Convert.ToInt32(c.Substring(5, 2), 16);
                return (r / 255f, g / 255f, b / 255f);
            }
            catch (FormatException)
            {
                // Fall through to named colors.
            }
        }

        return c.ToUpperInvariant() switch
        {
            "BLUE" or "CYAN" => (0.22f, 0.72f, 1.0f),
            "GREEN" => (0.18f, 0.80f, 0.44f),
            "YELLOW" or "ORANGE" => (1.0f, 0.72f, 0.16f),
            "PURPLE" or "MAGENTA" => (0.74f, 0.42f, 0.98f),
            "WHITE" => (1.0f, 1.0f, 1.0f),
            "BLACK" => (0.08f, 0.09f, 0.13f),
            _ => (0.98f, 0.32f, 0.24f),
        };
    }

    // ---- Direct2D / DirectWrite vtable helpers ----

    private void SetBrushColor(float r, float g, float b, float a)
    {
        var color = new D2D1_COLOR_F(r, g, b, a);
        // ID2D1SolidColorBrush::SetColor = slot 8
        ((delegate* unmanaged[Stdcall]<nint, D2D1_COLOR_F*, void>)(*(void***)_brush)[8])(_brush, &color);
    }

    private void DrawLine(nint ctx, D2D1_POINT_2F p0, D2D1_POINT_2F p1, float width) =>
        ((delegate* unmanaged[Stdcall]<nint, D2D1_POINT_2F, D2D1_POINT_2F, nint, float, nint, void>)(*(void***)ctx)[15])(
            ctx, p0, p1, _brush, width, _strokeStyle);

    private void FillRectangle(nint ctx, D2D1_RECT_F rect) =>
        ((delegate* unmanaged[Stdcall]<nint, D2D1_RECT_F*, nint, void>)(*(void***)ctx)[17])(ctx, &rect, _brush);

    private void DrawRoundedRectangle(nint ctx, D2D1_ROUNDED_RECT rrect, float width) =>
        ((delegate* unmanaged[Stdcall]<nint, D2D1_ROUNDED_RECT*, nint, float, nint, void>)(*(void***)ctx)[18])(
            ctx, &rrect, _brush, width, _strokeStyle);

    private void FillRoundedRectangle(nint ctx, D2D1_ROUNDED_RECT rrect) =>
        ((delegate* unmanaged[Stdcall]<nint, D2D1_ROUNDED_RECT*, nint, void>)(*(void***)ctx)[19])(ctx, &rrect, _brush);

    private void DrawEllipse(nint ctx, D2D1_ELLIPSE ellipse, float width) =>
        ((delegate* unmanaged[Stdcall]<nint, D2D1_ELLIPSE*, nint, float, nint, void>)(*(void***)ctx)[20])(
            ctx, &ellipse, _brush, width, _strokeStyle);

    private void DrawGeometry(nint ctx, nint geometry, float width) =>
        ((delegate* unmanaged[Stdcall]<nint, nint, nint, float, nint, void>)(*(void***)ctx)[22])(
            ctx, geometry, _brush, width, _strokeStyle);

    private void FillGeometry(nint ctx, nint geometry) =>
        ((delegate* unmanaged[Stdcall]<nint, nint, nint, nint, void>)(*(void***)ctx)[23])(ctx, geometry, _brush, 0);

    private void DrawText(nint ctx, string text, nint format, D2D1_RECT_F rect)
    {
        fixed (char* ptr = text)
        {
            ((delegate* unmanaged[Stdcall]<nint, char*, uint, nint, D2D1_RECT_F*, nint, uint, uint, void>)(*(void***)ctx)[27])(
                ctx, ptr, (uint)text.Length, format, &rect, _brush, DrawTextOptionsClip, MeasuringModeNatural);
        }
    }

    private static int CreatePathGeometry(nint factory, nint* geom) =>
        ((delegate* unmanaged[Stdcall]<nint, nint*, int>)(*(void***)factory)[10])(factory, geom);

    private static int OpenGeometry(nint geom, nint* sink) =>
        ((delegate* unmanaged[Stdcall]<nint, nint*, int>)(*(void***)geom)[17])(geom, sink);

    private static void SinkBeginFigure(nint sink, D2D1_POINT_2F start, uint begin) =>
        ((delegate* unmanaged[Stdcall]<nint, D2D1_POINT_2F, uint, void>)(*(void***)sink)[5])(sink, start, begin);

    private static void SinkEndFigure(nint sink, uint end) =>
        ((delegate* unmanaged[Stdcall]<nint, uint, void>)(*(void***)sink)[8])(sink, end);

    private static int SinkClose(nint sink) =>
        ((delegate* unmanaged[Stdcall]<nint, int>)(*(void***)sink)[9])(sink);

    private static void SinkAddLine(nint sink, D2D1_POINT_2F pt) =>
        ((delegate* unmanaged[Stdcall]<nint, D2D1_POINT_2F, void>)(*(void***)sink)[10])(sink, pt);

    private static void SinkAddArc(nint sink, D2D1_ARC_SEGMENT* arc) =>
        ((delegate* unmanaged[Stdcall]<nint, D2D1_ARC_SEGMENT*, void>)(*(void***)sink)[14])(sink, arc);

    private static nint CreateTextFormat(nint dwriteFactory, string fontFamily, uint weight, float fontSizeDip)
    {
        nint format = 0;
        fixed (char* familyPtr = fontFamily)
        fixed (char* localePtr = "en-US")
        {
            // IDWriteFactory::CreateTextFormat = slot 15
            int hr = ((delegate* unmanaged[Stdcall]<nint, char*, nint, uint, uint, uint, float, char*, nint*, int>)(*(void***)dwriteFactory)[15])(
                dwriteFactory,
                familyPtr,
                0,
                weight,
                0, // DWRITE_FONT_STYLE_NORMAL
                5, // DWRITE_FONT_STRETCH_NORMAL
                fontSizeDip,
                localePtr,
                &format);
            return hr >= 0 ? format : 0;
        }
    }

    private static void SetTextAlignment(nint format, uint alignment) =>
        ((delegate* unmanaged[Stdcall]<nint, uint, int>)(*(void***)format)[3])(format, alignment);

    private static void SetParagraphAlignment(nint format, uint alignment) =>
        ((delegate* unmanaged[Stdcall]<nint, uint, int>)(*(void***)format)[4])(format, alignment);

    /// <inheritdoc />
    public void Dispose()
    {
        ReleaseDeviceResources();
        GC.SuppressFinalize(this);
    }

    private readonly record struct TimedAnnotation(AnnotationItem Item, DateTimeOffset CreatedAt);
    private readonly record struct TimedPrimitive(DrawingPrimitive Primitive, DateTimeOffset CreatedAt);

    [StructLayout(LayoutKind.Sequential)]
    internal readonly struct D2D1_COLOR_F(float r, float g, float b, float a)
    {
        public readonly float R = r;
        public readonly float G = g;
        public readonly float B = b;
        public readonly float A = a;
    }

    [StructLayout(LayoutKind.Sequential)]
    private readonly struct D2D1_POINT_2F(float x, float y)
    {
        public readonly float X = x;
        public readonly float Y = y;
    }

    [StructLayout(LayoutKind.Sequential)]
    private readonly struct D2D1_SIZE_F(float width, float height)
    {
        public readonly float Width = width;
        public readonly float Height = height;
    }

    [StructLayout(LayoutKind.Sequential)]
    private readonly struct D2D1_RECT_F(float left, float top, float right, float bottom)
    {
        public readonly float Left = left;
        public readonly float Top = top;
        public readonly float Right = right;
        public readonly float Bottom = bottom;
    }

    [StructLayout(LayoutKind.Sequential)]
    private readonly struct D2D1_ROUNDED_RECT(D2D1_RECT_F rect, float radiusX, float radiusY)
    {
        public readonly D2D1_RECT_F Rect = rect;
        public readonly float RadiusX = radiusX;
        public readonly float RadiusY = radiusY;
    }

    [StructLayout(LayoutKind.Sequential)]
    private readonly struct D2D1_ELLIPSE(D2D1_POINT_2F point, float radiusX, float radiusY)
    {
        public readonly D2D1_POINT_2F Point = point;
        public readonly float RadiusX = radiusX;
        public readonly float RadiusY = radiusY;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct D2D1_STROKE_STYLE_PROPERTIES
    {
        public uint StartCap;
        public uint EndCap;
        public uint DashCap;
        public uint LineJoin;
        public float MiterLimit;
        public uint DashStyle;
        public float DashOffset;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct D2D1_ARC_SEGMENT
    {
        public D2D1_POINT_2F Point;
        public D2D1_SIZE_F Size;
        public float RotationAngle;
        public uint SweepDirection;
        public uint ArcSize;
    }
}
