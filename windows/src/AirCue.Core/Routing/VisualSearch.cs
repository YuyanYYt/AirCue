using System.Text;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Core.Interop;

namespace AirCue.Core.Routing;

/// <summary>
/// Recognized OCR line in virtual-screen coordinates mirroring <c>VisualSearch.Line</c>.
/// Recognition results stay strictly in-process and are never logged verbatim.
/// </summary>
public sealed record OcrLine(string Value, ScreenRect Rect, float Confidence);

/// <summary>
/// Local-only OCR fallback for opaque editors lacking UIA ValuePattern text,
/// backed by <see cref="IImageCodecAndOcr"/> (RapidOCR PP-OCRv4 or <c>Windows.Media.Ocr</c>).
/// </summary>
public static class VisualSearch
{
    /// <summary>Horizontal search band around <paramref name="point"/> clamped to <paramref name="bounds"/>.</summary>
    public static ScreenRect RegionAround(ScreenPoint point, ScreenRect bounds) =>
        new ScreenRect(point.X - 315, point.Y - 26, 630, 52).Intersect(bounds);

    /// <summary>Compares OCR text with expected query, collapsing spaces between CJK ideographs.</summary>
    public static bool Matches(string? value, string? query)
    {
        string expected = Normalize(query ?? string.Empty);
        return expected.Length > 0 && string.Equals(expected, Normalize(value ?? string.Empty), StringComparison.Ordinal);
    }

    /// <summary>Runs bounded local OCR inside <paramref name="region"/> with strict timeout cancellation.</summary>
    public static async Task<IReadOnlyList<OcrLine>> LinesAsync(
        IImageCodecAndOcr ocrEngine,
        PictureFrame frame,
        ScreenRect region,
        int timeoutMs = 650,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(ocrEngine);
        ArgumentNullException.ThrowIfNull(frame);
        if (ct.IsCancellationRequested || frame.AccessibilitySecureOrEmpty(region))
        {
            return [];
        }

        using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeoutCts.CancelAfter(Math.Max(50, timeoutMs));
        try
        {
            OcrResult result = await ocrEngine.RecognizeTextAsync(frame, region, timeoutCts.Token).ConfigureAwait(false);
            var lines = new List<OcrLine>(result.Boxes.Count);
            foreach (OcrTextBox box in result.Boxes)
            {
                if (box.Confidence >= 0.3 && !string.IsNullOrEmpty(box.Text))
                {
                    lines.Add(new OcrLine(box.Text, box.BoundsPx, (float)box.Confidence));
                }
            }
            return lines;
        }
        catch (OperationCanceledException)
        {
            return [];
        }
    }

    /// <summary>Counts recognized lines in <paramref name="frame"/> for diagnostics without returning raw text.</summary>
    public static async Task<int> LineCountAsync(
        IImageCodecAndOcr ocrEngine,
        Observation frame,
        int timeoutMs = 2200,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(frame);
        if (frame.Accessibility.Secure || frame.LimitedSharing)
        {
            return 0;
        }
        IReadOnlyList<OcrLine> lines = await LinesAsync(ocrEngine, frame.Picture, frame.Bounds, timeoutMs, ct).ConfigureAwait(false);
        return lines.Count;
    }

    /// <summary>Runs OCR scoped to <paramref name="region"/> within an <see cref="Observation"/> (returns empty when secure).</summary>
    public static Task<IReadOnlyList<OcrLine>> LinesAsync(
        IImageCodecAndOcr ocrEngine,
        Observation frame,
        ScreenRect region,
        int timeoutMs = 650,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(frame);
        if (frame.Accessibility.Secure || frame.LimitedSharing || region.IsEmpty)
        {
            return Task.FromResult<IReadOnlyList<OcrLine>>([]);
        }

        // Map virtual-screen region into frame pixel coordinates.
        if (frame.Bounds.Width <= 0 || frame.Bounds.Height <= 0 || frame.Picture.Width <= 0 || frame.Picture.Height <= 0)
        {
            return Task.FromResult<IReadOnlyList<OcrLine>>([]);
        }

        ScreenRect clamped = region.Intersect(frame.Bounds);
        if (clamped.IsEmpty)
        {
            return Task.FromResult<IReadOnlyList<OcrLine>>([]);
        }

        double sx = frame.Picture.Width / frame.Bounds.Width;
        double sy = frame.Picture.Height / frame.Bounds.Height;
        var roiPx = new ScreenRect(
            (clamped.MinX - frame.Bounds.MinX) * sx,
            (clamped.MinY - frame.Bounds.MinY) * sy,
            clamped.Width * sx,
            clamped.Height * sy).Integral();
        if (roiPx.Width <= 10 || roiPx.Height <= 8)
        {
            return Task.FromResult<IReadOnlyList<OcrLine>>([]);
        }

        return RecognizeAndMapBackAsync(ocrEngine, frame.Picture, clamped, roiPx, sx, sy, timeoutMs, ct);
    }

    /// <summary>Locates a unique search-box placeholder prompt near <paramref name="point"/>.</summary>
    public static async Task<ScreenRect?> FindPromptAsync(
        IImageCodecAndOcr ocrEngine,
        ScreenPoint point,
        Observation frame,
        CancellationToken ct = default)
    {
        IReadOnlyList<OcrLine> lines = await LinesAsync(ocrEngine, frame, RegionAround(point, frame.Bounds), ct: ct).ConfigureAwait(false);
        OcrLine[] matches = lines
            .Where(l => Math.Abs(l.Rect.MidY - point.Y) < 18
                && l.Rect.MinX < point.X + 24
                && SearchEvidence.MatchesPrompt(l.Value))
            .ToArray();
        return matches.Length == 1 ? matches[0].Rect : null;
    }

    /// <summary>Detects whether clicking a search prompt activated an empty editor region.</summary>
    public static async Task<ScreenPoint?> ActivatedPromptAsync(
        IImageCodecAndOcr ocrEngine,
        Observation before,
        Observation after,
        ScreenPoint? point = null,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(before);
        ArgumentNullException.ThrowIfNull(after);
        bool largeTextArea = after.Accessibility.FocusedRole == ControlRole.TextArea
            && (after.Accessibility.FocusedFrame?.Height ?? 999) > 120;
        if (before.ProcessId != after.ProcessId
            || before.WindowId != after.WindowId
            || !before.Bounds.CloseTo(after.Bounds, 1.0)
            || largeTextArea
            || after.Accessibility.FocusedRole == ControlRole.SecureTextField)
        {
            return null;
        }

        ScreenRect? prior;
        if (point.HasValue)
        {
            prior = await FindPromptAsync(ocrEngine, point.Value, before, ct).ConfigureAwait(false);
        }
        else
        {
            var band = new ScreenRect(before.Bounds.MinX, before.Bounds.MinY, before.Bounds.Width, Math.Min(before.Bounds.Height, 200));
            IReadOnlyList<OcrLine> bandLines = await LinesAsync(ocrEngine, before, band, ct: ct).ConfigureAwait(false);
            OcrLine[] prompts = bandLines.Where(l => SearchEvidence.MatchesPrompt(l.Value)).ToArray();
            prior = prompts.Length == 1 ? prompts[0].Rect : null;
        }

        if (!prior.HasValue)
        {
            return null;
        }

        ScreenRect rect = prior.Value;
        ScreenPoint focus = rect.Center;
        byte[] lhs = before.Picture.Patch(focus, before.Bounds);
        byte[] rhs = after.Picture.Patch(focus, after.Bounds);
        if (lhs.Length == 0 || lhs.Length != rhs.Length || CoreFfiClient.Delta(lhs, rhs) <= 0.012)
        {
            return null;
        }

        IReadOnlyList<OcrLine> vicinity = await LinesAsync(ocrEngine, after, RegionAround(focus, after.Bounds), ct: ct).ConfigureAwait(false);
        if (vicinity.Any(l => !l.Rect.Intersect(rect.InsetBy(-3, 0)).IsEmpty && l.Value.Length > 1))
        {
            return null;
        }

        if (after.Accessibility.FocusedFrame is ScreenRect input
            && after.Accessibility.FocusedRole.IsEditableInput()
            && !input.InsetBy(-3, -3).Contains(focus))
        {
            return null;
        }

        return focus;
    }

    /// <summary>Verifies via local OCR that <paramref name="query"/> appears verbatim near <paramref name="point"/>.</summary>
    public static async Task<bool> ContainsAsync(
        IImageCodecAndOcr ocrEngine,
        string query,
        ScreenPoint point,
        Observation frame,
        ScreenRect? area = null,
        CancellationToken ct = default)
    {
        ScreenRect scope = RegionAround(point, frame.Bounds).Intersect(area ?? frame.Bounds);
        IReadOnlyList<OcrLine> lines = await LinesAsync(ocrEngine, frame, scope, ct: ct).ConfigureAwait(false);
        double maxYDiff = area.HasValue ? 12.0 : 18.0;
        OcrLine[] candidates = lines
            .Where(l => Math.Abs(l.Rect.MidY - point.Y) < maxYDiff && l.Confidence >= 0.5f && Matches(l.Value, query))
            .ToArray();
        if (area.HasValue)
        {
            return candidates.Length == 1 && candidates[0].Rect.InsetBy(-24, -6).Contains(point);
        }
        return candidates.Length > 0;
    }

    private static async Task<IReadOnlyList<OcrLine>> RecognizeAndMapBackAsync(
        IImageCodecAndOcr ocrEngine,
        PictureFrame picture,
        ScreenRect regionGlobal,
        ScreenRect roiPx,
        double sx,
        double sy,
        int timeoutMs,
        CancellationToken ct)
    {
        using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeoutCts.CancelAfter(Math.Max(50, timeoutMs));
        try
        {
            OcrResult result = await ocrEngine.RecognizeTextAsync(picture, roiPx, timeoutCts.Token).ConfigureAwait(false);
            var mapped = new List<OcrLine>(result.Boxes.Count);
            foreach (OcrTextBox box in result.Boxes)
            {
                if (box.Confidence < 0.3 || string.IsNullOrEmpty(box.Text))
                {
                    continue;
                }
                var globalRect = new ScreenRect(
                    regionGlobal.MinX + (box.BoundsPx.MinX / sx),
                    regionGlobal.MinY + (box.BoundsPx.MinY / sy),
                    box.BoundsPx.Width / sx,
                    box.BoundsPx.Height / sy);
                mapped.Add(new OcrLine(box.Text, globalRect, (float)box.Confidence));
            }
            return mapped;
        }
        catch (OperationCanceledException)
        {
            return [];
        }
    }

    private static string Normalize(string raw)
    {
        string trimmed = raw.Trim(' ', '\t', '\r', '\n', '│', '｜', '|', '▏').Normalize(NormalizationForm.FormC);
        var sb = new StringBuilder(trimmed.Length);
        var pendingSpace = new StringBuilder();
        Rune? lastNonSpace = null;

        foreach (Rune rune in trimmed.EnumerateRunes())
        {
            if (Rune.IsWhiteSpace(rune))
            {
                pendingSpace.Append(rune.ToString());
                continue;
            }

            if (pendingSpace.Length > 0)
            {
                bool bothHan = lastNonSpace.HasValue && IsIdeograph(lastNonSpace.Value) && IsIdeograph(rune);
                if (!bothHan)
                {
                    sb.Append(pendingSpace);
                }
                pendingSpace.Clear();
            }

            sb.Append(rune.ToString());
            lastNonSpace = rune;
        }

        if (pendingSpace.Length > 0)
        {
            sb.Append(pendingSpace);
        }
        return sb.ToString();
    }

    private static bool IsIdeograph(Rune r)
    {
        int v = r.Value;
        return (v >= 0x4E00 && v <= 0x9FFF)
            || (v >= 0x3400 && v <= 0x4DBF)
            || (v >= 0x20000 && v <= 0x2A6DF)
            || (v >= 0xF900 && v <= 0xFAFF);
    }

    private static bool AccessibilitySecureOrEmpty(this PictureFrame frame, ScreenRect region) =>
        frame.IsBlankOrProtected || region.IsEmpty;
}
