using System.Text.Json.Serialization;
using AirCue.Core.Interop;

namespace AirCue.Core.Domain;

/// <summary>
/// Model coordinate representation space mirroring <c>ProviderCapabilities.CoordinateSpace</c>.
/// </summary>
[JsonConverter(typeof(CoordinateSpaceJsonConverter))]
public enum CoordinateSpace
{
    /// <summary>Normalized 0..1000 coordinate grid spanning the captured frame.</summary>
    Norm1000,

    /// <summary>Image pixel coordinates spanning <c>0..width</c> and <c>0..height</c>.</summary>
    ImagePixels,
}

/// <summary>
/// Platform-neutral 2D point in virtual-screen coordinates (pixels on Windows, points on macOS).
/// </summary>
/// <param name="X">Horizontal coordinate.</param>
/// <param name="Y">Vertical coordinate.</param>
public readonly record struct ScreenPoint(double X, double Y)
{
    /// <summary>Origin point (0, 0).</summary>
    public static ScreenPoint Zero => new(0, 0);

    /// <summary>True when both coordinates are finite numbers.</summary>
    public bool IsFinite => double.IsFinite(X) && double.IsFinite(Y);

    /// <summary>Euclidean distance to <paramref name="other"/>.</summary>
    public double DistanceTo(ScreenPoint other) => Math.Sqrt(Math.Pow(X - other.X, 2) + Math.Pow(Y - other.Y, 2));
}

/// <summary>
/// Platform-neutral 2D size.
/// </summary>
/// <param name="Width">Width value.</param>
/// <param name="Height">Height value.</param>
public readonly record struct ScreenSize(double Width, double Height)
{
    /// <summary>True when both dimensions are finite and strictly positive.</summary>
    public bool IsValid => double.IsFinite(Width) && double.IsFinite(Height) && Width > 0 && Height > 0;
}

/// <summary>
/// Platform-neutral axis-aligned rectangle mirroring <c>CGRect</c> helpers in <c>Sources/Domain.swift</c>.
/// </summary>
/// <param name="X">Left edge coordinate.</param>
/// <param name="Y">Top edge coordinate.</param>
/// <param name="Width">Rectangle width.</param>
/// <param name="Height">Rectangle height.</param>
public readonly record struct ScreenRect(double X, double Y, double Width, double Height)
{
    /// <summary>Empty rectangle at the origin.</summary>
    public static ScreenRect Empty => new(0, 0, 0, 0);

    /// <summary>Minimum X coordinate (left edge).</summary>
    public double MinX => X;

    /// <summary>Minimum Y coordinate (top edge).</summary>
    public double MinY => Y;

    /// <summary>Maximum X coordinate (right edge).</summary>
    public double MaxX => X + Width;

    /// <summary>Maximum Y coordinate (bottom edge).</summary>
    public double MaxY => Y + Height;

    /// <summary>Horizontal center coordinate.</summary>
    public double MidX => X + Width * 0.5;

    /// <summary>Vertical center coordinate.</summary>
    public double MidY => Y + Height * 0.5;

    /// <summary>Center point of the rectangle.</summary>
    public ScreenPoint Center => new(MidX, MidY);

    /// <summary>True when width or height is non-positive or any component is non-finite.</summary>
    public bool IsEmpty => !double.IsFinite(X) || !double.IsFinite(Y)
        || !double.IsFinite(Width) || !double.IsFinite(Height)
        || Width <= 0 || Height <= 0;

    /// <summary>True when <paramref name="point"/> lies within this rectangle.</summary>
    public bool Contains(ScreenPoint point) =>
        !IsEmpty && point.IsFinite
        && point.X >= MinX && point.X <= MaxX
        && point.Y >= MinY && point.Y <= MaxY;

    /// <summary>True when <paramref name="other"/> lies completely within this rectangle.</summary>
    public bool Contains(ScreenRect other) =>
        !IsEmpty && !other.IsEmpty
        && other.MinX >= MinX && other.MaxX <= MaxX
        && other.MinY >= MinY && other.MaxY <= MaxY;

    /// <summary>Returns a rectangle inset by <paramref name="dx"/> and <paramref name="dy"/> on each side.</summary>
    public ScreenRect InsetBy(double dx, double dy) => new(X + dx, Y + dy, Width - dx * 2, Height - dy * 2);

    /// <summary>Returns the intersection rectangle, or <see cref="Empty"/> when disjoint.</summary>
    public ScreenRect Intersect(ScreenRect other)
    {
        if (IsEmpty || other.IsEmpty)
        {
            return Empty;
        }
        double left = Math.Max(MinX, other.MinX);
        double top = Math.Max(MinY, other.MinY);
        double right = Math.Min(MaxX, other.MaxX);
        double bottom = Math.Min(MaxY, other.MaxY);
        return (right <= left || bottom <= top) ? Empty : new ScreenRect(left, top, right - left, bottom - top);
    }

    /// <summary>Returns the smallest rectangle containing both operands.</summary>
    public ScreenRect Union(ScreenRect other)
    {
        if (IsEmpty) return other;
        if (other.IsEmpty) return this;
        double left = Math.Min(MinX, other.MinX);
        double top = Math.Min(MinY, other.MinY);
        double right = Math.Max(MaxX, other.MaxX);
        double bottom = Math.Max(MaxY, other.MaxY);
        return new ScreenRect(left, top, right - left, bottom - top);
    }

    /// <summary>Mirrors <c>CGRect.close(to:tolerance:)</c>.</summary>
    public bool CloseTo(ScreenRect other, double tolerance = 2.0) =>
        Math.Abs(MinX - other.MinX) <= tolerance
        && Math.Abs(MinY - other.MinY) <= tolerance
        && Math.Abs(Width - other.Width) <= tolerance
        && Math.Abs(Height - other.Height) <= tolerance;

    /// <summary>Expands bounds outward to integer pixel boundaries (mirrors <c>CGRect.integral</c>).</summary>
    public ScreenRect Integral()
    {
        if (IsEmpty) return Empty;
        double left = Math.Floor(MinX);
        double top = Math.Floor(MinY);
        double right = Math.Ceiling(MaxX);
        double bottom = Math.Ceiling(MaxY);
        return new ScreenRect(left, top, right - left, bottom - top);
    }
}

/// <summary>
/// Normalized 0..1000 coordinate mirroring macOS <c>UnitPoint</c> and Rust <c>Point</c>.
/// </summary>
public readonly record struct UnitPoint
{
    /// <summary>Normalized horizontal coordinate in <c>0..1000</c>.</summary>
    [JsonPropertyName("x")]
    public ushort X { get; init; }

    /// <summary>Normalized vertical coordinate in <c>0..1000</c>.</summary>
    [JsonPropertyName("y")]
    public ushort Y { get; init; }

    /// <summary>Initializes a new normalized point.</summary>
    [JsonConstructor]
    public UnitPoint(ushort x, ushort y)
    {
        X = x;
        Y = y;
    }

    /// <summary>True when both coordinates are inside the canonical <c>0..1000</c> range.</summary>
    [JsonIgnore]
    public bool IsValid => X <= 1000 && Y <= 1000;

    /// <summary>
    /// Maps this normalized point into <paramref name="bounds"/> using the approved Rust <c>cpt_map</c> FFI function.
    /// </summary>
    public ScreenPoint ToGlobal(ScreenRect bounds) =>
        new(CoreFfiClient.Map(X, bounds.MinX, bounds.Width),
            CoreFfiClient.Map(Y, bounds.MinY, bounds.Height));

    /// <summary>
    /// Converts a virtual-screen point inside <paramref name="bounds"/> into a clamped 0..1000 <see cref="UnitPoint"/>.
    /// </summary>
    public static UnitPoint FromGlobal(ScreenPoint point, ScreenRect bounds)
    {
        static ushort ToUnit(double ratio)
        {
            if (!double.IsFinite(ratio)) return 0;
            double rounded = Math.Round(1000.0 * ratio, MidpointRounding.AwayFromZero);
            return (ushort)Math.Clamp(rounded, 0.0, 1000.0);
        }

        return new UnitPoint(
            ToUnit((point.X - bounds.MinX) / Math.Max(1.0, bounds.Width)),
            ToUnit((point.Y - bounds.MinY) / Math.Max(1.0, bounds.Height)));
    }
}

/// <summary>
/// Per-monitor physical display geometry under PerMonitorV2 DPI awareness.
/// </summary>
/// <param name="MonitorId">Stable platform display identifier (e.g. GDI device name or DXGI output ID).</param>
/// <param name="BoundsPx">Full monitor bounds in virtual-screen physical pixels (may have negative origin).</param>
/// <param name="WorkAreaPx">Monitor work area excluding taskbar/appbars in virtual-screen physical pixels.</param>
/// <param name="DpiScale">Effective scale factor relative to 96 DPI (e.g. 1.0, 1.25, 1.5, 2.0).</param>
/// <param name="IsPrimary">True if this is the primary desktop display.</param>
/// <param name="RawDpiX">Horizontal effective DPI (default 96).</param>
/// <param name="RawDpiY">Vertical effective DPI (default 96).</param>
/// <param name="IsProtectedOrBlank">True when DRM/protected-content or failed capture flagged this display.</param>
public sealed record ScreenGeometry(
    string MonitorId,
    ScreenRect BoundsPx,
    ScreenRect WorkAreaPx,
    double DpiScale,
    bool IsPrimary,
    uint RawDpiX = 96,
    uint RawDpiY = 96,
    bool IsProtectedOrBlank = false)
{
    /// <summary>Clamps a global virtual-screen point to this monitor's bounds.</summary>
    public ScreenPoint ClampToBounds(ScreenPoint point) =>
        BoundsPx.IsEmpty
            ? ScreenPoint.Zero
            : new ScreenPoint(
                Math.Clamp(point.X, BoundsPx.MinX, Math.Max(BoundsPx.MinX, BoundsPx.MaxX - 1.0)),
                Math.Clamp(point.Y, BoundsPx.MinY, Math.Max(BoundsPx.MinY, BoundsPx.MaxY - 1.0)));

    /// <summary>Converts logical DIP units to physical pixels using <see cref="DpiScale"/>.</summary>
    public double DipToPx(double dip) => dip * (double.IsFinite(DpiScale) && DpiScale > 0 ? DpiScale : 1.0);

    /// <summary>Converts physical pixels to logical DIP units using <see cref="DpiScale"/>.</summary>
    public double PxToDip(double px) => px / (double.IsFinite(DpiScale) && DpiScale > 0 ? DpiScale : 1.0);
}

/// <summary>
/// Aggregate virtual desktop layout spanning all active monitors.
/// </summary>
/// <param name="Monitors">All active monitors in enumeration order.</param>
/// <param name="VirtualBoundsPx">Union bounding box covering every monitor in virtual-screen pixels.</param>
public sealed record VirtualDesktopGeometry(
    IReadOnlyList<ScreenGeometry> Monitors,
    ScreenRect VirtualBoundsPx)
{
    /// <summary>Returns the primary monitor if present, otherwise the first enumerated monitor.</summary>
    public ScreenGeometry? Primary =>
        Monitors.FirstOrDefault(m => m.IsPrimary) ?? (Monitors.Count > 0 ? Monitors[0] : null);

    /// <summary>Finds the monitor containing <paramref name="point"/>, or null if outside virtual bounds.</summary>
    public ScreenGeometry? MonitorAt(ScreenPoint point) =>
        Monitors.FirstOrDefault(m => m.BoundsPx.Contains(point));
}
