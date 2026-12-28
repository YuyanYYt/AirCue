using System.Text;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Routing;

/// <summary>Outcome classification from <see cref="ClickAlignment.Resolve"/>.</summary>
public enum ClickAlignmentKind
{
    /// <summary>Keep the original model coordinates.</summary>
    Original,
    /// <summary>Snapped to a single unambiguous matching control or OCR box nearby.</summary>
    Corrected,
    /// <summary>Multiple matching controls sit nearby; refuse to guess.</summary>
    Ambiguous,
}

/// <summary>Result returned by <see cref="ClickAlignment.Resolve"/>.</summary>
public readonly record struct ClickAlignmentResult(ClickAlignmentKind Kind, CoreAction? Action = null)
{
    /// <summary>Keep the original coordinates.</summary>
    public static ClickAlignmentResult Original => new(ClickAlignmentKind.Original);

    /// <summary>Multiple matching controls found.</summary>
    public static ClickAlignmentResult Ambiguous => new(ClickAlignmentKind.Ambiguous);

    /// <summary>Corrected action with snapped normalized coordinates.</summary>
    public static ClickAlignmentResult Corrected(CoreAction action) => new(ClickAlignmentKind.Corrected, action);
}

/// <summary>
/// Per-frame, best-effort local geometry snapping mirroring macOS <c>ClickAlignment</c>.
/// Runs OCR asynchronously without ever blocking the click dispatch path.
/// </summary>
public sealed class ClickAlignment : IDisposable
{
    private readonly CancellationTokenSource _cts = new();
    private volatile IReadOnlyList<OcrLine>? _lines;

    /// <summary>Recognized OCR lines once the background scan completes, otherwise <c>null</c>.</summary>
    public IReadOnlyList<OcrLine>? Lines => _lines;

    /// <summary>Starts a non-blocking background OCR scan over <paramref name="frame"/>'s window bounds.</summary>
    public ClickAlignment(Observation frame, IImageCodecAndOcr? ocrEngine = null)
    {
        ArgumentNullException.ThrowIfNull(frame);
        ScreenRect region = frame.EffectiveWindowBounds.Intersect(frame.Bounds);
        if (ocrEngine is null || frame.LimitedSharing || frame.Accessibility.Secure || region.IsEmpty)
        {
            return;
        }

        _ = Task.Run(async () =>
        {
            IReadOnlyList<OcrLine> result = await VisualSearch
                .LinesAsync(ocrEngine, frame, region, timeoutMs: 1200, _cts.Token)
                .ConfigureAwait(false);
            if (!_cts.IsCancellationRequested)
            {
                _lines = result;
            }
        });
    }

    /// <summary>Cancels any in-flight background OCR scan.</summary>
    public void Stop()
    {
        if (!_cts.IsCancellationRequested)
        {
            _cts.Cancel();
        }
    }

    /// <inheritdoc />
    public void Dispose()
    {
        Stop();
        _cts.Dispose();
    }

    /// <summary>
    /// Refines a visual tap coordinate only when a single nearby control or OCR line
    /// matches <paramref name="label"/> unambiguously and misses the proposed point.
    /// </summary>
    public static ClickAlignmentResult Resolve(
        CoreAction action,
        string? label,
        Observation frame,
        IReadOnlyList<OcrLine>? lines)
    {
        ArgumentNullException.ThrowIfNull(action);
        ArgumentNullException.ThrowIfNull(frame);

        if (!action.IsVisualTap
            || frame.Accessibility.Secure
            || frame.LimitedSharing
            || string.IsNullOrWhiteSpace(label)
            || action.Point is not UnitPoint unitPoint)
        {
            return ClickAlignmentResult.Original;
        }

        ScreenPoint point = unitPoint.ToGlobal(frame.Bounds);
        ScreenRect viewport = frame.EffectiveWindowBounds.Intersect(frame.Bounds);
        if (!viewport.Contains(point))
        {
            return ClickAlignmentResult.Original;
        }

        List<AccessibilityItem> controls = frame.Accessibility.Items
            .Where(static i => !i.WindowControl && (i.CanPress || i.IsEditableInput))
            .ToList();
        if (controls.Any(c => c.Frame.Contains(point) && (c.IsEditableInput || c.Frame.Height <= viewport.Height / 4.0)))
        {
            return ClickAlignmentResult.Original;
        }

        string wanted = NormalizeKey(label);
        if (wanted.Length == 0)
        {
            return ClickAlignmentResult.Original;
        }

        bool Nearby(ScreenRect rect) =>
            viewport.Contains(rect.Center)
            && rect.Height <= viewport.Height / 4.0
            && Math.Abs(rect.MidX - point.X) <= viewport.Width / 6.0
            && Math.Abs(rect.MidY - point.Y) <= viewport.Height / 6.0;

        List<ScreenRect> nativeMatches = controls
            .Where(c => Nearby(c.Frame) && string.Equals(NormalizeKey(c.Label), wanted, StringComparison.Ordinal))
            .Select(static c => c.Frame)
            .ToList();

        float threshold = wanted.Length >= 4 ? 0.3f : 0.5f;
        List<ScreenRect> matches = nativeMatches.Count > 0
            ? nativeMatches
            : (lines ?? [])
                .Where(l => l.Confidence >= threshold && Nearby(l.Rect) && string.Equals(NormalizeKey(l.Value), wanted, StringComparison.Ordinal))
                .Select(static l => l.Rect)
                .ToList();

        if (matches.Any(r => r.InsetBy(-3, -3).Contains(point)))
        {
            return ClickAlignmentResult.Original;
        }
        if (matches.Count > 1)
        {
            return ClickAlignmentResult.Ambiguous;
        }
        if (matches.Count == 0)
        {
            return ClickAlignmentResult.Original;
        }

        ScreenRect targetRect = matches[0];
        UnitPoint snappedUnit = UnitPoint.FromGlobal(targetRect.Center, frame.Bounds);
        ScreenPoint finalPoint = snappedUnit.ToGlobal(frame.Bounds);
        if (!targetRect.Contains(finalPoint)
            || !viewport.Contains(finalPoint)
            || frame.Accessibility.Items.Any(i => i.WindowControl && i.Frame.Contains(finalPoint)))
        {
            return ClickAlignmentResult.Original;
        }

        return ClickAlignmentResult.Corrected(action with { X = snappedUnit.X, Y = snappedUnit.Y });
    }

    /// <summary>Checks whether a click point remained stable across <paramref name="before"/> and <paramref name="after"/>.</summary>
    public static bool SameTarget(Observation before, Observation after, CoreAction action)
    {
        ArgumentNullException.ThrowIfNull(before);
        ArgumentNullException.ThrowIfNull(after);
        ArgumentNullException.ThrowIfNull(action);

        if (before.ProcessId != after.ProcessId
            || before.WindowId != after.WindowId
            || !string.Equals(before.BundleOrAppId, after.BundleOrAppId, StringComparison.Ordinal)
            || !string.Equals(before.Accessibility.WindowTitle, after.Accessibility.WindowTitle, StringComparison.Ordinal)
            || !before.EffectiveWindowBounds.CloseTo(after.EffectiveWindowBounds, 1.0)
            || action.Point is not UnitPoint unit)
        {
            return false;
        }

        ScreenPoint pt = unit.ToGlobal(before.Bounds);
        return PictureFrame.SamePatch(before.Picture.Patch(pt, before.Bounds), after.Picture.Patch(pt, after.Bounds), strict: false);
    }

    private static string NormalizeKey(string text)
    {
        string form = text.Normalize(NormalizationForm.FormC).ToLowerInvariant();
        var sb = new StringBuilder(form.Length);
        foreach (char c in form)
        {
            if (char.IsWhiteSpace(c) || char.IsSymbol(c))
            {
                continue;
            }
            // Fold full-width ASCII variants to narrow ASCII.
            if (c is >= '\uFF01' and <= '\uFF5E')
            {
                sb.Append((char)(c - 0xFEE0));
            }
            else
            {
                sb.Append(c);
            }
        }
        return sb.ToString();
    }
}
