using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Core.Interop;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Engine;

/// <summary>
/// Tracks click physical-release dwell timing and snapped target metadata so the first
/// post-action feedback probe reuses already-elapsed settle time.
/// </summary>
public sealed class ClickTiming
{
    private readonly object _lock = new();
    private int _pendingReleaseWaitMs;
    private ActionKind? _recordedKind;

    /// <summary>Final resolved click point (e.g. after magnetic UIA snapping).</summary>
    public ScreenPoint? ResolvedClickPoint { get; set; }

    /// <summary>Final resolved accessibility control hit at dispatch time.</summary>
    public AccessibilityItem? ResolvedClickHit { get; set; }

    /// <summary>Records post-release dwell already elapsed for <paramref name="kind"/>.</summary>
    public void RecordReleaseWait(ActionKind kind, int waitMs)
    {
        lock (_lock)
        {
            _recordedKind = kind;
            _pendingReleaseWaitMs = Math.Max(0, waitMs);
        }
    }

    /// <summary>Consumes and returns the recorded post-release wait in milliseconds for <paramref name="action"/>.</summary>
    public int TakeReleaseWaitMs(CoreAction action)
    {
        ArgumentNullException.ThrowIfNull(action);
        lock (_lock)
        {
            if (_recordedKind != action.Kind)
            {
                return 0;
            }
            int value = _pendingReleaseWaitMs;
            _pendingReleaseWaitMs = 0;
            _recordedKind = null;
            return value;
        }
    }
}

/// <summary>
/// Regional post-action evidence collector and false-stagnation verifier faithfully ported from
/// macOS <c>Sources/ActionFeedback.swift</c>. Isolates target, editor, viewport, and readout changes
/// from unrelated background video playback and live clocks.
/// </summary>
public static class ActionFeedback
{
    private static readonly HashSet<ControlRole> EditableRoles =
    [
        ControlRole.TextField, ControlRole.TextArea, ControlRole.SearchField, ControlRole.ComboBox,
    ];

    private static readonly HashSet<ControlRole> NonFieldContainerRoles =
    [
        ControlRole.Window, ControlRole.Dialog, ControlRole.Group, ControlRole.Pane,
        ControlRole.Unknown, ControlRole.Application, ControlRole.WebArea, ControlRole.Document,
    ];

    private static readonly HashSet<ControlRole> ExcludedControlRoles =
    [
        ControlRole.Link, ControlRole.Group, ControlRole.Pane,
        ControlRole.ScrollArea, ControlRole.WebArea, ControlRole.Document,
    ];

    private static readonly HashSet<ControlRole> DistantControlRoles =
    [
        ControlRole.Button, ControlRole.RadioButton, ControlRole.CheckBox,
        ControlRole.Switch, ControlRole.Tab, ControlRole.PopUpButton, ControlRole.MenuButton,
    ];

    private static readonly HashSet<ControlRole> ContentRowRoles =
    [
        ControlRole.Row, ControlRole.Cell, ControlRole.Link,
    ];

    /// <summary>Returns the active scroll pane or window content band for regional feedback checks.</summary>
    public static ScreenRect GetViewport(Observation frame, ScreenRect? subBand = null, ScreenPoint? point = null)
    {
        ArgumentNullException.ThrowIfNull(frame);
        var window = frame.EffectiveWindowBounds.Intersect(frame.Bounds);
        var visible = window.IsEmpty ? frame.Bounds : window;
        var band = subBand is { IsEmpty: false } s ? s.Intersect(visible) : visible;
        if (band.IsEmpty)
        {
            band = visible;
        }

        var scrollAreas = frame.Accessibility.ScrollAreas;
        if (scrollAreas is null || scrollAreas.Count == 0)
        {
            return band;
        }

        ScreenRect? best = null;
        double bestArea = point.HasValue ? double.MaxValue : -1.0;
        foreach (var raw in scrollAreas)
        {
            var pane = raw.Intersect(visible);
            if (pane.IsEmpty || !band.Contains(pane.Center))
            {
                continue;
            }
            if (point.HasValue && !pane.Contains(point.Value))
            {
                continue;
            }
            double area = pane.Width * pane.Height;
            if (point.HasValue ? area < bestArea : area > bestArea)
            {
                best = pane;
                bestArea = area;
            }
        }
        return best ?? band;
    }

    /// <summary>True when <paramref name="evidence"/> justifies ending adaptive settling immediately.</summary>
    public static bool CanAdvanceImmediately(ActionFeedbackEvidence evidence, ActionKind kind) => evidence switch
    {
        ActionFeedbackEvidence.Window or ActionFeedbackEvidence.Title => true,
        ActionFeedbackEvidence.Focus or ActionFeedbackEvidence.FocusReady or ActionFeedbackEvidence.Controls => kind != ActionKind.Scroll,
        ActionFeedbackEvidence.Editor => kind == ActionKind.Text,
        ActionFeedbackEvidence.Viewport => kind == ActionKind.Scroll,
        ActionFeedbackEvidence.Content => kind is ActionKind.Click or ActionKind.ClickElement,
        _ => false,
    };

    /// <summary>Localized user-facing feedback summary matching macOS <c>ActionFeedback.summary</c>.</summary>
    public static string GetSummary(ActionFeedbackEvidence evidence) => evidence switch
    {
        ActionFeedbackEvidence.Window => "前台应用或窗口已变化",
        ActionFeedbackEvidence.Title => "窗口标题已变化",
        ActionFeedbackEvidence.Focus => "输入焦点已变化",
        ActionFeedbackEvidence.FocusReady => "输入框已处于聚焦可输入状态",
        ActionFeedbackEvidence.Controls => "可见控件有变化",
        ActionFeedbackEvidence.Target => "操作位置的画面有变化",
        ActionFeedbackEvidence.Editor => "输入区域有变化",
        ActionFeedbackEvidence.Viewport => "滚动区域有变化",
        ActionFeedbackEvidence.Content => "正文列表已更新",
        ActionFeedbackEvidence.Screen => "画面内容有变化",
        ActionFeedbackEvidence.Output => "当前窗口的文本区域已稳定更新",
        ActionFeedbackEvidence.Loading => "画面仍在加载切换",
        ActionFeedbackEvidence.Background => "背景区域动态变化，操作目标区暂未变",
        _ => "暂未检测到变化",
    };

    /// <summary>Planner recovery hint with false-stagnation protection for focused empty inputs.</summary>
    public static string? GetPlannerHint(ActionFeedbackResult result)
    {
        ArgumentNullException.ThrowIfNull(result);
        if (result.Evidence == ActionFeedbackEvidence.FocusReady)
        {
            return "当前输入框已确认持有键盘光标焦点（现代对话框在键入首个字前仍保留灰色占位提示词且无明显像素变化，属正常现象）！下一步请立即调用 {\"kind\":\"text\",\"text\":\"...\"} 输入文字，严禁再次点击该输入框。";
        }
        if (result.Changed)
        {
            return null;
        }
        if (result.EditingKey)
        {
            return "在已聚焦输入框中执行全选或删除后输入区内容未变化，框内文字极大概率是不可删除的占位提示（placeholder）或输入框实际已为空！下一步请直接调用 {\"kind\":\"text\",\"text\":\"...\"} 输入目标文字，严禁继续按 BACKSPACE 或 CTRL+A/CMD+A。";
        }
        if (result.Evidence == ActionFeedbackEvidence.Loading)
        {
            return "画面仍在切换，等内容显示后再定位。";
        }
        return result.Kind switch
        {
            ActionKind.Scroll => "滚动位置附近未见变化，请核对可滚动区域、列表边界或展开入口。",
            ActionKind.Click or ActionKind.ClickElement => "点击后未确认目标生效。请核对新画面、焦点和目标控件，不要在同一位置重复点击或沿一个方向试点。仅确认输入框已聚焦后才可输入。",
            ActionKind.Text => "输入已派发，请核对编辑区中的文字和焦点。",
            ActionKind.Wait => "等待后画面未变，请根据当前可见内容选择下一步。",
            _ => null,
        };
    }

    /// <summary>Upgrades an existing feedback result to <see cref="ActionFeedbackEvidence.FocusReady"/>.</summary>
    public static ActionFeedbackResult UpgradeToFocusReady(ActionFeedbackResult result)
    {
        ArgumentNullException.ThrowIfNull(result);
        return result with { Evidence = ActionFeedbackEvidence.FocusReady };
    }

    /// <summary>
    /// Collects post-action feedback with adaptive early-exit settling (up to 3 samples) and
    /// fused remote-readout verification for inconclusive clicks.
    /// </summary>
    public static async Task<ActionFeedbackResult> CollectAsync(
        Observation before,
        CoreAction action,
        int settleMs,
        bool practice,
        Func<CancellationToken, Task<Observation>> observeAsync,
        INanoClock? clock = null,
        ClickTiming? clickTiming = null,
        AccessibilityItem? hit = null,
        ScreenRect? editorBand = null,
        IImageCodecAndOcr? codec = null,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(before);
        ArgumentNullException.ThrowIfNull(action);
        ArgumentNullException.ThrowIfNull(observeAsync);

        var activeClock = clock ?? SystemNanoClock.Shared;
        long startMs = activeClock.NowUptimeNs / 1_000_000L;
        int nominal = Math.Clamp(settleMs, 100, 1200);
        bool single = practice || !action.HasEffect || action.Kind is ActionKind.MouseDown or ActionKind.MouseUp;
        bool canNavigate = action.Kind is ActionKind.Activate or ActionKind.Click or ActionKind.ClickElement
            || action.Keys?.Any(k => TextRedaction.Trimmed(k).ToUpperInvariant() is "RETURN" or "ENTER") == true;

        int first = action.Kind switch
        {
            ActionKind.Activate or ActionKind.Close => 0,
            ActionKind.Key or ActionKind.Text => 25,
            ActionKind.Scroll => 65,
            ActionKind.Click or ActionKind.ClickElement => 165,
            _ => 50,
        };

        int releaseWait = clickTiming?.TakeReleaseWaitMs(action) ?? 0;
        int due = single ? 0 : Math.Max(0, first - releaseWait);
        var region = FeedbackRegion.Create(action, before, editorBand);
        bool editingKey = IsEditorEditingKey(action, before);
        ActionFeedbackResult? prior = null;
        int samples = 0;

        while (true)
        {
            ct.ThrowIfCancellationRequested();
            long elapsedNow = (activeClock.NowUptimeNs / 1_000_000L) - startMs;
            int remaining = due - (int)elapsedNow;
            if (remaining > 0)
            {
                await activeClock.DelayAsync(TimeSpan.FromMilliseconds(remaining), ct).ConfigureAwait(false);
            }
            ct.ThrowIfCancellationRequested();

            var frame = await observeAsync(ct).ConfigureAwait(false);
            ct.ThrowIfCancellationRequested();
            samples++;

            var result = CompareInternal(before, frame, action.Kind, editingKey, region, samples, practice, codec);

            if (!single
                && prior is not null
                && region.Kind == RegionKind.Point
                && result.Evidence is ActionFeedbackEvidence.Background or ActionFeedbackEvidence.Unchanged
                && prior.Evidence is ActionFeedbackEvidence.Background or ActionFeedbackEvidence.Unchanged
                && action.Kind is ActionKind.Click or ActionKind.ClickElement
                && IsStableOutput(
                    before,
                    prior.Frame,
                    frame,
                    clickTiming?.ResolvedClickPoint ?? region.Point,
                    clickTiming?.ResolvedClickHit ?? hit,
                    codec))
            {
                return new ActionFeedbackResult(frame, ActionFeedbackEvidence.Output, samples, result.Change, action.Kind, editingKey);
            }

            if (single || samples == 3 || CanAdvanceImmediately(result.Evidence, action.Kind))
            {
                return result;
            }

            if (result.Changed && prior is not null && prior.Evidence == result.Evidence)
            {
                var movement = CompareInternal(prior.Frame, frame, action.Kind, editingKey, region, 1, practice, codec);
                if (!movement.Changed)
                {
                    return result;
                }
            }

            int elapsed = (int)((activeClock.NowUptimeNs / 1_000_000L) - startMs);
            bool late = canNavigate || result.Evidence == ActionFeedbackEvidence.Loading;
            int limit = nominal + (late ? Math.Min(260, nominal) : 0);
            if (elapsed >= limit)
            {
                return result;
            }

            if (result.Changed)
            {
                due = Math.Min(limit, Math.Max(first, elapsed + 45));
            }
            else
            {
                int retry = Math.Max(first, nominal);
                due = elapsed < retry ? retry : limit;
            }
            prior = result;
        }
    }

    /// <summary>Performs a single synchronous comparison between two observations.</summary>
    public static ActionFeedbackResult Compare(
        Observation before,
        Observation after,
        CoreAction action,
        bool practice = false,
        ScreenRect? editorBand = null,
        IImageCodecAndOcr? codec = null)
    {
        ArgumentNullException.ThrowIfNull(before);
        ArgumentNullException.ThrowIfNull(after);
        ArgumentNullException.ThrowIfNull(action);
        var region = FeedbackRegion.Create(action, before, editorBand);
        bool editingKey = IsEditorEditingKey(action, before);
        return CompareInternal(before, after, action.Kind, editingKey, region, samples: 1, practice, codec);
    }

    private static ActionFeedbackResult CompareInternal(
        Observation before,
        Observation after,
        ActionKind kind,
        bool editingKey,
        FeedbackRegion region,
        int samples,
        bool practice,
        IImageCodecAndOcr? codec)
    {
        double total = CoreFfiClient.Delta(before.Picture.SampleLuma, after.Picture.SampleLuma);
        ActionFeedbackResult Make(ActionFeedbackEvidence ev) => new(after, ev, samples, total, kind, editingKey);

        bool visual = !before.LimitedSharing && !after.LimitedSharing && !before.Picture.IsBlankOrProtected && !after.Picture.IsBlankOrProtected;
        if (visual && after.ContentControlCount == 0 && !after.HasStructure && before.HasStructure)
        {
            return Make(ActionFeedbackEvidence.Loading);
        }
        if (before.ProcessId != after.ProcessId
            || !string.Equals(before.BundleOrAppId, after.BundleOrAppId, StringComparison.Ordinal)
            || before.WindowId != after.WindowId
            || !before.Bounds.CloseTo(after.Bounds))
        {
            return Make(ActionFeedbackEvidence.Window);
        }
        if (!string.Equals(before.Accessibility.WindowTitle, after.Accessibility.WindowTitle, StringComparison.Ordinal))
        {
            return Make(ActionFeedbackEvidence.Title);
        }

        // False-stagnation protection: deleting in an already-empty field (placeholder only) is unchanged.
        if (editingKey
            && before.Accessibility.FocusedIsEmpty == true
            && after.Accessibility.FocusedIsEmpty == true
            && before.Accessibility.FocusedRole == after.Accessibility.FocusedRole)
        {
            return Make(ActionFeedbackEvidence.Unchanged);
        }

        bool isTap = kind is ActionKind.Click or ActionKind.ClickElement;
        bool editorFocused = isTap
            && EditableRoles.Contains(after.Accessibility.FocusedRole)
            && region.MatchesFocusedEditor(after);
        if (!isTap || editorFocused)
        {
            if (before.Accessibility.FocusedRole != after.Accessibility.FocusedRole)
            {
                return Make(ActionFeedbackEvidence.Focus);
            }
            bool focusRectSame = (before.Accessibility.FocusedFrame, after.Accessibility.FocusedFrame) switch
            {
                (null, null) => true,
                (ScreenRect a, ScreenRect b) => a.CloseTo(b),
                _ => false,
            };
            if (!focusRectSame)
            {
                return Make(ActionFeedbackEvidence.Focus);
            }
        }

        if (!ControlsEqual(region.CollectControls(before), region.CollectControls(after)))
        {
            return Make(ActionFeedbackEvidence.Controls);
        }

        if (region.Kind == RegionKind.Point && isTap && ContentChanged(before, after))
        {
            return Make(ActionFeedbackEvidence.Content);
        }

        if (!visual)
        {
            return !LabelsEqual(before.Accessibility.Items, after.Accessibility.Items)
                ? Make(ActionFeedbackEvidence.Controls)
                : Make(ActionFeedbackEvidence.Unchanged);
        }

        if (region.Differs(before, after, total, editingKey, codec))
        {
            return Make(region.Evidence);
        }

        if (kind is ActionKind.Drag or ActionKind.Stroke && total > 0.0012)
        {
            return Make(ActionFeedbackEvidence.Screen);
        }

        if (!practice && editorFocused)
        {
            return Make(ActionFeedbackEvidence.FocusReady);
        }

        return Make(total > 0.00012 ? ActionFeedbackEvidence.Background : ActionFeedbackEvidence.Unchanged);
    }

    private static bool IsEditorEditingKey(CoreAction action, Observation frame)
    {
        if (!EditableRoles.Contains(frame.Accessibility.FocusedRole)
            || action.Kind != ActionKind.Key
            || action.Keys is null
            || action.Keys.Count == 0)
        {
            return false;
        }
        string chord = string.Join('+', ProgressGuard.NormalizeChordTokens(action.Keys));
        return chord is "BACKSPACE" or "FORWARD_DELETE" or "DELETE"
            or "CMD+A" or "CTRL+A"
            or "CMD+X" or "CTRL+X"
            or "CMD+BACKSPACE" or "CTRL+BACKSPACE";
    }

    private static bool IsStableOutput(
        Observation before,
        Observation prior,
        Observation after,
        ScreenPoint point,
        AccessibilityItem? hit,
        IImageCodecAndOcr? codec)
    {
        var window = before.EffectiveWindowBounds.Intersect(before.Bounds);
        if (window.IsEmpty || !window.Contains(point) || before.Accessibility.Secure)
        {
            return false;
        }

        Observation[] frames = [before, prior, after];
        foreach (var f in frames)
        {
            if (f.Accessibility.Secure
                || f.ProcessId != before.ProcessId
                || !string.Equals(f.BundleOrAppId, before.BundleOrAppId, StringComparison.Ordinal)
                || f.WindowId != before.WindowId
                || !f.Bounds.CloseTo(before.Bounds, 0.5)
                || (f.IsDesktop && !f.WindowBounds.HasValue && !f.Accessibility.WindowFrame.HasValue)
                || !f.EffectiveWindowBounds.CloseTo(before.EffectiveWindowBounds, 2.0))
            {
                return false;
            }
        }

        static bool IsPressedControl(AccessibilityItem item, ScreenPoint p) =>
            item.CanPress && !item.WindowControl && !item.IsProtectedInput
            && !ExcludedControlRoles.Contains(item.Role)
            && item.Frame.Contains(p);

        bool hasPressableInWindow = before.Accessibility.Items.Any(item =>
            item.CanPress && !item.WindowControl && !item.IsProtectedInput
            && !ExcludedControlRoles.Contains(item.Role)
            && window.Contains(item.Frame));

        bool controlHitVerified;
        if (hit is not null)
        {
            if (!IsPressedControl(hit, point))
            {
                return false;
            }
            controlHitVerified = true;
        }
        else if (hasPressableInWindow)
        {
            if (!before.Accessibility.Items.Any(i => IsPressedControl(i, point)))
            {
                return false;
            }
            controlHitVerified = true;
        }
        else
        {
            controlHitVerified = false;
        }

        const int w = 320;
        const int h = 200;
        bool visualAvailable = !before.LimitedSharing && !prior.LimitedSharing && !after.LimitedSharing
            && !before.Picture.IsBlankOrProtected && !prior.Picture.IsBlankOrProtected && !after.Picture.IsBlankOrProtected;
        byte[] oldS = before.Picture.SampleLuma;
        byte[] firstS = prior.Picture.SampleLuma;
        byte[] lastS = after.Picture.SampleLuma;
        bool validSamples = visualAvailable && oldS.Length == w * h && firstS.Length == oldS.Length && lastS.Length == oldS.Length;
        double sx = before.Bounds.Width > 0 ? (double)w / before.Bounds.Width : 0;
        double sy = before.Bounds.Height > 0 ? (double)h / before.Bounds.Height : 0;

        if (validSamples)
        {
            int wx0 = Math.Max(0, (int)((window.MinX - before.Bounds.MinX) * sx));
            int wx1 = Math.Min(w, (int)Math.Ceiling((window.MaxX - before.Bounds.MinX) * sx));
            int wy0 = Math.Max(0, (int)((window.MinY - before.Bounds.MinY) * sy));
            int wy1 = Math.Min(h, (int)Math.Ceiling((window.MaxY - before.Bounds.MinY) * sy));
            int winPixels = (wx1 - wx0) * (wy1 - wy0);
            if (winPixels <= 0)
            {
                return false;
            }
            int moving = 0;
            for (int y = wy0; y < wy1; y++)
            {
                int row = y * w;
                for (int x = wx0; x < wx1; x++)
                {
                    if (Math.Abs(firstS[row + x] - lastS[row + x]) > 20)
                    {
                        moving++;
                    }
                }
            }
            if ((double)moving / winPixels > 0.0012)
            {
                return false;
            }
        }

        // Layer 1 & 2: Non-timer AX readout digest change & distant stationary control label change.
        if (controlHitVerified)
        {
            var beforeReadouts = before.Accessibility.Readouts ?? [];
            var priorReadouts = prior.Accessibility.Readouts ?? [];
            var afterReadouts = after.Accessibility.Readouts ?? [];

            foreach (var item in afterReadouts)
            {
                if (item.IsTimerLike || !window.Contains(item.Frame) || item.Frame.Contains(point))
                {
                    continue;
                }
                static bool SameReadoutSlot(AccessibilityReadout a, AccessibilityReadout b) =>
                    a.Role == b.Role
                    && Math.Abs(a.Frame.MidY - b.Frame.MidY) <= 3.0
                    && Math.Abs(a.Frame.Height - b.Frame.Height) <= 4.0
                    && (Math.Abs(a.Frame.MinX - b.Frame.MinX) <= 3.0 || Math.Abs(a.Frame.MaxX - b.Frame.MaxX) <= 3.0);

                if (!priorReadouts.Any(r => SameReadoutSlot(r, item) && r.Digest == item.Digest))
                {
                    continue;
                }
                var oldMatches = beforeReadouts.Where(r => SameReadoutSlot(r, item)).ToList();
                if (oldMatches.Count == 1 && !oldMatches[0].IsTimerLike && oldMatches[0].Digest != item.Digest)
                {
                    return true;
                }
            }

            foreach (var item in after.Accessibility.Items)
            {
                if (item.WindowControl
                    || !DistantControlRoles.Contains(item.Role)
                    || string.IsNullOrEmpty(item.Label)
                    || !window.Contains(item.Frame)
                    || item.Frame.Contains(point))
                {
                    continue;
                }
                bool MatchesItem(AccessibilityItem other) =>
                    !other.WindowControl && other.Role == item.Role && other.Frame.CloseTo(item.Frame, 2.0);
                var oldItem = before.Accessibility.Items.FirstOrDefault(MatchesItem);
                if (oldItem is not null
                    && !string.IsNullOrEmpty(oldItem.Label)
                    && !string.Equals(oldItem.Label, item.Label, StringComparison.Ordinal)
                    && !AccessibilityReadout.LooksLikeTimer(oldItem.Label)
                    && !AccessibilityReadout.LooksLikeTimer(item.Label)
                    && prior.Accessibility.Items.Any(p => MatchesItem(p) && string.Equals(p.Label, item.Label, StringComparison.Ordinal)))
                {
                    return true;
                }
            }
        }

        // Layer 3: Anchored text regions (320x200 + 160x120 small-readout fallback).
        if (!validSamples)
        {
            return false;
        }

        var timerRects = new List<ScreenRect>();
        foreach (var f in frames)
        {
            if (f.Accessibility.Readouts is null) continue;
            foreach (var r in f.Accessibility.Readouts)
            {
                if (r.IsTimerLike)
                {
                    timerRects.Add(r.Frame.InsetBy(-4, -4));
                }
            }
        }

        var beforeText = before.Accessibility.TextRegions ?? [];
        var priorText = prior.Accessibility.TextRegions ?? [];
        var afterText = after.Accessibility.TextRegions ?? [];
        bool hasAnyTextRegions = beforeText.Count > 0 || priorText.Count > 0 || afterText.Count > 0;

        if (hasAnyTextRegions)
        {
            if (!controlHitVerified || beforeText.Count == 0 || afterText.Count == 0)
            {
                return false;
            }
            static bool SameReadoutBand(ScreenRect lhs, ScreenRect rhs) =>
                lhs.CloseTo(rhs)
                || (!lhs.Intersect(rhs).IsEmpty && Math.Abs(lhs.MidY - rhs.MidY) <= 8.0 && Math.Abs(lhs.Height - rhs.Height) <= 8.0);

            bool smallFallbackNeeded = false;
            foreach (var rect in afterText)
            {
                if (rect.IsEmpty
                    || !window.Contains(rect)
                    || rect.Contains(point)
                    || rect.Width * rect.Height > window.Width * window.Height * 0.25
                    || timerRects.Any(t => !t.Intersect(rect).IsEmpty)
                    || !beforeText.Any(b => SameReadoutBand(b, rect))
                    || !priorText.Any(p => p.CloseTo(rect)))
                {
                    continue;
                }
                int x0 = Math.Max(0, (int)((rect.MinX - before.Bounds.MinX) * sx));
                int x1 = Math.Min(w, (int)Math.Ceiling((rect.MaxX - before.Bounds.MinX) * sx));
                int y0 = Math.Max(0, (int)((rect.MinY - before.Bounds.MinY) * sy));
                int y1 = Math.Min(h, (int)Math.Ceiling((rect.MaxY - before.Bounds.MinY) * sy));
                if (x1 <= x0 || y1 <= y0) continue;
                int area = (x1 - x0) * (y1 - y0);
                if (area < 9)
                {
                    smallFallbackNeeded = true;
                    continue;
                }
                if (HasSettledTextChange(oldS, firstS, lastS, w, x0, x1, y0, y1, area))
                {
                    return true;
                }
            }

            if (smallFallbackNeeded && window.Width >= 60 && window.Height >= 60)
            {
                var g0 = SampleSubRectLuma(before, window, 160, 120, codec);
                var g1 = SampleSubRectLuma(prior, window, 160, 120, codec);
                var g2 = SampleSubRectLuma(after, window, 160, 120, codec);
                if (g0 is not null && g1 is not null && g2 is not null)
                {
                    double gsx = 160.0 / window.Width;
                    double gsy = 120.0 / window.Height;
                    foreach (var rect in afterText)
                    {
                        if (rect.IsEmpty
                            || !window.Contains(rect)
                            || rect.Contains(point)
                            || rect.Width * rect.Height > window.Width * window.Height * 0.25
                            || timerRects.Any(t => !t.Intersect(rect).IsEmpty)
                            || !beforeText.Any(b => SameReadoutBand(b, rect))
                            || !priorText.Any(p => p.CloseTo(rect)))
                        {
                            continue;
                        }
                        int x0 = Math.Max(0, (int)((rect.MinX - window.MinX) * gsx));
                        int x1 = Math.Min(160, (int)Math.Ceiling((rect.MaxX - window.MinX) * gsx));
                        int y0 = Math.Max(0, (int)((rect.MinY - window.MinY) * gsy));
                        int y1 = Math.Min(120, (int)Math.Ceiling((rect.MaxY - window.MinY) * gsy));
                        int area = (x1 - x0) * (y1 - y0);
                        if (x1 > x0 && y1 > y0 && area >= 9
                            && HasSettledTextChange(g0, g1, g2, 160, x0, x1, y0, y1, area))
                        {
                            return true;
                        }
                    }
                }
            }
            return false;
        }

        // Layer 4: Visual-only zero-AX fallback using 160x120 8x8 tile grid.
        if (window.Width < 60 || window.Height < 60)
        {
            return false;
        }
        return HasSettledWindowChange(before, prior, after, window, point, timerRects, codec);
    }

    private static bool HasSettledTextChange(
        byte[] oldG, byte[] firstG, byte[] lastG, int stride, int x0, int x1, int y0, int y1, int area)
    {
        int settled = 0;
        int moving = 0;
        for (int y = y0; y < y1; y++)
        {
            int row = y * stride;
            for (int x = x0; x < x1; x++)
            {
                int i = row + x;
                if (Math.Abs(firstG[i] - lastG[i]) > 20)
                {
                    moving++;
                }
                else if (Math.Abs(oldG[i] - lastG[i]) > 20 && Math.Abs(oldG[i] - firstG[i]) > 20)
                {
                    settled++;
                }
            }
        }
        return settled >= 4 && settled >= moving * 5 && settled * 2 < area;
    }

    private static bool HasSettledWindowChange(
        Observation before,
        Observation mid,
        Observation after,
        ScreenRect scope,
        ScreenPoint clickPoint,
        List<ScreenRect> timerRects,
        IImageCodecAndOcr? codec)
    {
        const int gridW = 160;
        const int gridH = 120;
        const int tileSize = 8;
        const int cols = gridW / tileSize;
        const int rows = gridH / tileSize;
        const int tileCount = cols * rows;

        var g0 = SampleSubRectLuma(before, scope, gridW, gridH, codec);
        var g1 = SampleSubRectLuma(mid, scope, gridW, gridH, codec);
        var g2 = SampleSubRectLuma(after, scope, gridW, gridH, codec);
        if (g0 is null || g1 is null || g2 is null)
        {
            return false;
        }

        ScreenRect? unrelatedEditor = null;
        if (EditableRoles.Contains(before.Accessibility.FocusedRole)
            && before.Accessibility.FocusedRole == after.Accessibility.FocusedRole
            && before.Accessibility.FocusedIsEmpty == after.Accessibility.FocusedIsEmpty
            && before.Accessibility.FocusedFrame is ScreenRect f0
            && after.Accessibility.FocusedFrame is ScreenRect f2
            && f0.CloseTo(f2, 2.0)
            && !f0.InsetBy(-24, -24).Contains(clickPoint))
        {
            unrelatedEditor = f0;
        }

        var moving12 = new bool[tileCount];
        var settledMetrics = new TileMetrics?[tileCount];
        int bgMovingCount = 0;
        int totalChangedTiles = 0;

        for (int row = 0; row < rows; row++)
        {
            for (int col = 0; col < cols; col++)
            {
                int idx = row * cols + col;
                var m01 = MeasureTile(g0, g1, gridW, col, row, tileSize, 22);
                var m02 = MeasureTile(g0, g2, gridW, col, row, tileSize, 22);
                var m12 = MeasureTile(g1, g2, gridW, col, row, tileSize, 16);

                double tw = scope.Width / cols;
                double th = scope.Height / rows;
                var rect = new ScreenRect(scope.MinX + col * tw, scope.MinY + row * th, tw, th);
                bool nearClick = Math.Abs(rect.MidX - clickPoint.X) <= 48.0 && Math.Abs(rect.MidY - clickPoint.Y) <= 48.0;

                bool isMoving = m12.Sharp >= 2 || m12.MeanDiff >= 0.012;
                moving12[idx] = isMoving;
                if (isMoving && !nearClick) bgMovingCount++;
                if (m02.Sharp >= 4 && m02.MeanDiff >= 0.022) totalChangedTiles++;

                bool c01 = m01.Sharp >= 4 && m01.MeanDiff >= 0.022 && m01.MaxContrast >= 28;
                bool c02 = m02.Sharp >= 4 && m02.MeanDiff >= 0.022 && m02.MaxContrast >= 28;
                if (!nearClick && c01 && c02 && !isMoving && m12.MeanDiff <= 0.008)
                {
                    if (timerRects.Any(t => !t.Intersect(rect).IsEmpty)) continue;
                    if (unrelatedEditor is ScreenRect ed && !ed.Intersect(rect).IsEmpty) continue;
                    settledMetrics[idx] = m02;
                }
            }
        }

        if (bgMovingCount >= 3 || totalChangedTiles < 1 || totalChangedTiles * 100 > tileCount * 35)
        {
            return false;
        }

        int settledCount = 0;
        bool strongSingleTile = false;
        for (int row = 0; row < rows; row++)
        {
            for (int col = 0; col < cols; col++)
            {
                if (settledMetrics[row * cols + col] is not TileMetrics m) continue;
                bool adjMotion = false;
                for (int dy = -1; dy <= 1 && !adjMotion; dy++)
                {
                    int nr = row + dy;
                    if ((uint)nr >= rows) continue;
                    for (int dx = -1; dx <= 1; dx++)
                    {
                        int nc = col + dx;
                        if ((uint)nc < cols && moving12[nr * cols + nc])
                        {
                            adjMotion = true;
                            break;
                        }
                    }
                }
                if (adjMotion) continue;
                settledCount++;
                if (m.Sharp >= 6 && m.MeanDiff >= 0.032 && m.MaxContrast >= 48)
                {
                    strongSingleTile = true;
                }
            }
        }

        return settledCount >= 1 && settledCount * 2 >= totalChangedTiles && (settledCount >= 2 || strongSingleTile);
    }

    private static TileMetrics MeasureTile(byte[] a, byte[] b, int gridW, int col, int row, int tileSize, int threshold)
    {
        int x0 = col * tileSize;
        int y0 = row * tileSize;
        int sharp = 0;
        int diffSum = 0;
        int minA = 255, maxA = 0, minB = 255, maxB = 0;
        for (int y = y0; y < y0 + tileSize; y++)
        {
            int rowStart = y * gridW + x0;
            for (int x = 0; x < tileSize; x++)
            {
                int va = a[rowStart + x];
                int vb = b[rowStart + x];
                int d = Math.Abs(vb - va);
                if (d >= threshold) sharp++;
                diffSum += d;
                if (va < minA) minA = va;
                if (va > maxA) maxA = va;
                if (vb < minB) minB = vb;
                if (vb > maxB) maxB = vb;
            }
        }
        return new TileMetrics(sharp, (double)diffSum / (tileSize * tileSize * 255.0), Math.Max(maxA - minA, maxB - minB));
    }

    private static bool ContentChanged(Observation before, Observation after)
    {
        static HashSet<string> RowLabels(Observation frame)
        {
            var pane = GetViewport(frame);
            var set = new HashSet<string>(StringComparer.Ordinal);
            foreach (var item in frame.Accessibility.Items)
            {
                if (ContentRowRoles.Contains(item.Role) && !string.IsNullOrEmpty(item.Label) && pane.Contains(item.Frame.Center))
                {
                    set.Add(item.Label);
                }
            }
            return set;
        }

        var oldRows = RowLabels(before);
        var newRows = RowLabels(after);
        int size = Math.Max(oldRows.Count, newRows.Count);
        if (Math.Min(oldRows.Count, newRows.Count) < 2)
        {
            return false;
        }
        int common = oldRows.Intersect(newRows, StringComparer.Ordinal).Count();
        int changed = size - common;
        return changed >= 2 && changed * 2 >= size;
    }

    internal static byte[]? SampleSubRectLuma(
        Observation frame,
        ScreenRect scopeGlobal,
        int targetW,
        int targetH,
        IImageCodecAndOcr? codec)
    {
        var pic = frame.Picture;
        if (pic.PixelData.IsEmpty || pic.Width <= 0 || pic.Height <= 0 || frame.Bounds.Width <= 0 || frame.Bounds.Height <= 0)
        {
            return null;
        }
        double scaleX = (double)pic.Width / frame.Bounds.Width;
        double scaleY = (double)pic.Height / frame.Bounds.Height;
        var imgRect = new ScreenRect(0, 0, pic.Width, pic.Height);
        var roiPx = new ScreenRect(
            (scopeGlobal.MinX - frame.Bounds.MinX) * scaleX,
            (scopeGlobal.MinY - frame.Bounds.MinY) * scaleY,
            scopeGlobal.Width * scaleX,
            scopeGlobal.Height * scaleY).Integral().Intersect(imgRect);
        if (roiPx.Width < 4 || roiPx.Height < 4)
        {
            return null;
        }

        bool isBgra = string.Equals(pic.PixelFormat, "BGRA8", StringComparison.OrdinalIgnoreCase);
        var span = pic.PixelData.Span;
        if (span.Length < (long)pic.Width * pic.Height * 4)
        {
            return null;
        }

        if (codec is not null)
        {
            byte[] crop = codec.CropRgbaRoi(span, pic.Width, pic.Height, roiPx, out int cw, out int ch, isBgra);
            if (cw >= 4 && ch >= 4 && crop.Length >= cw * ch * 4)
            {
                byte[] res = codec.ComputeLuma(crop, cw, ch, targetW, targetH, isBgra: false);
                if (res.Length == targetW * targetH)
                {
                    return res;
                }
            }
        }

        // Pure managed nearest-neighbor fallback when codec is not provided (e.g. unit tests).
        var output = new byte[targetW * targetH];
        int rx0 = (int)roiPx.MinX;
        int ry0 = (int)roiPx.MinY;
        int rw = Math.Max(1, (int)roiPx.Width);
        int rh = Math.Max(1, (int)roiPx.Height);
        int stride = pic.Width * 4;
        for (int ty = 0; ty < targetH; ty++)
        {
            int sy = Math.Clamp(ry0 + (int)((ty + 0.5) * rh / targetH), 0, pic.Height - 1);
            int rowOff = sy * stride;
            for (int tx = 0; tx < targetW; tx++)
            {
                int sx = Math.Clamp(rx0 + (int)((tx + 0.5) * rw / targetW), 0, pic.Width - 1);
                int idx = rowOff + sx * 4;
                int r = isBgra ? span[idx + 2] : span[idx];
                int g = span[idx + 1];
                int b = isBgra ? span[idx] : span[idx + 2];
                output[ty * targetW + tx] = (byte)((77 * r + 150 * g + 29 * b + 128) >> 8);
            }
        }
        return output;
    }

    private static bool ControlsEqual(Dictionary<ControlKey, int> a, Dictionary<ControlKey, int> b)
    {
        if (a.Count != b.Count)
        {
            return false;
        }
        foreach (var (k, v) in a)
        {
            if (!b.TryGetValue(k, out int bv) || bv != v)
            {
                return false;
            }
        }
        return true;
    }

    private static bool LabelsEqual(IReadOnlyList<AccessibilityItem> a, IReadOnlyList<AccessibilityItem> b)
    {
        if (a.Count != b.Count)
        {
            return false;
        }
        for (int i = 0; i < a.Count; i++)
        {
            if (!string.Equals(a[i].Label, b[i].Label, StringComparison.Ordinal))
            {
                return false;
            }
        }
        return true;
    }

    private enum RegionKind { Point, Area, Workspace, Screen }

    private readonly record struct TileMetrics(int Sharp, double MeanDiff, int MaxContrast);

    private readonly record struct ControlKey(ControlRole Role, string? Label, bool CanPress);

    private readonly struct FeedbackRegion
    {
        public RegionKind Kind { get; init; }
        public ScreenPoint Point { get; init; }
        public ScreenRect Rect { get; init; }
        public ActionFeedbackEvidence Evidence { get; init; }

        public static FeedbackRegion Create(CoreAction action, Observation frame, ScreenRect? editorBand)
        {
            if (action.Kind is ActionKind.Drag or ActionKind.Stroke)
            {
                var anchors = new List<ScreenPoint>();
                if (action.Kind == ActionKind.Stroke && action.Points is not null)
                {
                    foreach (var p in action.Points) anchors.Add(p.ToGlobal(frame.Bounds));
                }
                else
                {
                    if (action.From is UnitPoint f) anchors.Add(f.ToGlobal(frame.Bounds));
                    if (action.To is UnitPoint t) anchors.Add(t.ToGlobal(frame.Bounds));
                }
                if (anchors.Count > 0)
                {
                    double minX = anchors.Min(a => a.X);
                    double maxX = anchors.Max(a => a.X);
                    double minY = anchors.Min(a => a.Y);
                    double maxY = anchors.Max(a => a.Y);
                    var expanded = new ScreenRect(minX - 80, minY - 80, (maxX - minX) + 160, (maxY - minY) + 160).Intersect(frame.Bounds);
                    if (!expanded.IsEmpty)
                    {
                        return new FeedbackRegion { Kind = RegionKind.Area, Rect = expanded, Evidence = ActionFeedbackEvidence.Target };
                    }
                }
                return new FeedbackRegion { Kind = RegionKind.Screen, Evidence = ActionFeedbackEvidence.Screen };
            }

            if (action.Kind == ActionKind.Text && editorBand is { IsEmpty: false } eb)
            {
                var clipped = eb.Intersect(frame.Bounds);
                if (clipped.Width >= 8 && clipped.Height >= 8)
                {
                    return new FeedbackRegion { Kind = RegionKind.Area, Rect = clipped, Evidence = ActionFeedbackEvidence.Editor };
                }
            }

            if ((action.Kind == ActionKind.Text || IsEditorEditingKey(action, frame))
                && !NonFieldContainerRoles.Contains(frame.Accessibility.FocusedRole)
                && TextInputGate.IsEditableFocus(frame)
                && frame.Accessibility.FocusedFrame is ScreenRect field
                && !field.Intersect(frame.Bounds).IsEmpty)
            {
                return new FeedbackRegion { Kind = RegionKind.Area, Rect = field, Evidence = ActionFeedbackEvidence.Editor };
            }

            if (action.Kind == ActionKind.Key && !EditableRoles.Contains(frame.Accessibility.FocusedRole))
            {
                var win = frame.EffectiveWindowBounds.Intersect(frame.Bounds);
                var scope = win.IsEmpty ? frame.Bounds : win;
                return new FeedbackRegion { Kind = RegionKind.Workspace, Rect = scope, Evidence = ActionFeedbackEvidence.Screen };
            }

            ScreenPoint? target = null;
            try
            {
                target = frame.ResolveTarget(action);
            }
            catch (DiveError)
            {
            }

            if (target is ScreenPoint tp)
            {
                if (action.Kind == ActionKind.Scroll)
                {
                    var win = GetViewport(frame, point: tp);
                    var viewport = win.Contains(tp) ? win : frame.Bounds;
                    double w = viewport.Width * 0.5;
                    double h = viewport.Height * 0.5;
                    var box = new ScreenRect(tp.X - w * 0.5, tp.Y - h * 0.5, w, h).Intersect(viewport);
                    return new FeedbackRegion { Kind = RegionKind.Area, Rect = box, Evidence = ActionFeedbackEvidence.Viewport };
                }
                return new FeedbackRegion
                {
                    Kind = RegionKind.Point,
                    Point = action.To?.ToGlobal(frame.Bounds) ?? tp,
                    Evidence = ActionFeedbackEvidence.Target,
                };
            }

            return new FeedbackRegion { Kind = RegionKind.Screen, Evidence = ActionFeedbackEvidence.Screen };
        }

        public bool MatchesFocusedEditor(Observation frame)
        {
            if (frame.Accessibility.FocusedFrame is not { IsEmpty: false } focusRect)
            {
                return true;
            }
            var expanded = focusRect.InsetBy(-40, -40);
            return Kind switch
            {
                RegionKind.Point => expanded.Contains(Point),
                RegionKind.Area or RegionKind.Workspace => !expanded.Intersect(Rect).IsEmpty,
                _ => true,
            };
        }

        public Dictionary<ControlKey, int> CollectControls(Observation frame)
        {
            var counts = new Dictionary<ControlKey, int>();
            foreach (var item in frame.Accessibility.Items)
            {
                if (item.WindowControl) continue;
                string? label = item.Label;
                switch (Kind)
                {
                    case RegionKind.Point when !item.Frame.Contains(Point):
                        if (!item.Frame.InsetBy(-64, -80).Contains(Point)) continue;
                        label = null;
                        break;
                    case RegionKind.Area or RegionKind.Workspace when item.Frame.Intersect(Rect).IsEmpty:
                        continue;
                }
                var key = new ControlKey(item.Role, label, item.CanPress);
                counts[key] = counts.TryGetValue(key, out int c) ? c + 1 : 1;
            }
            return counts;
        }

        public bool Differs(Observation before, Observation after, double total, bool editingKey, IImageCodecAndOcr? codec)
        {
            switch (Kind)
            {
                case RegionKind.Point:
                {
                    var a = before.Picture.Patch(Point, before.Bounds);
                    var b = after.Picture.Patch(Point, after.Bounds);
                    if (a.Length > 0 && b.Length > 0 && !PictureFrame.SamePatch(a, b, strict: true))
                    {
                        return true;
                    }
                    var scope = before.EffectiveWindowBounds.Intersect(before.Bounds);
                    if (scope.IsEmpty) scope = before.Bounds;
                    var box = new ScreenRect(Point.X - 115, Point.Y - 85, 230, 260).Intersect(scope);
                    if (box.Width >= 50 && box.Height >= 40)
                    {
                        var na = SampleSubRectLuma(before, box, 144, 96, codec);
                        var nb = SampleSubRectLuma(after, box, 144, 96, codec);
                        if (na is not null && nb is not null && na.Length == nb.Length && na.Length > 0)
                        {
                            long shiftSum = 0;
                            for (int i = 0; i < na.Length; i++) shiftSum += nb[i] - na[i];
                            int shift = (int)(shiftSum / na.Length);
                            long diffSum = 0;
                            for (int i = 0; i < na.Length; i++) diffSum += Math.Abs(nb[i] - na[i] - shift);
                            if ((double)diffSum / (na.Length * 255.0) > 0.0032)
                            {
                                return true;
                            }
                        }
                    }
                    return false;
                }
                case RegionKind.Area:
                {
                    var a = SampleSubRectLuma(before, Rect.Intersect(before.Bounds), 160, 64, codec);
                    var b = SampleSubRectLuma(after, Rect.Intersect(after.Bounds), 160, 64, codec);
                    if (a is null || b is null) return false;
                    double editorThreshold = editingKey ? 0.016 : 0.001;
                    return CoreFfiClient.Delta(a, b) > (Evidence == ActionFeedbackEvidence.Editor ? editorThreshold : 0.003);
                }
                case RegionKind.Workspace:
                {
                    if (Rect.CloseTo(before.Bounds, 2.0))
                    {
                        return total > 0.00012;
                    }
                    var a = SampleSubRectLuma(before, Rect, 320, 200, codec);
                    var b = SampleSubRectLuma(after, Rect, 320, 200, codec);
                    if (a is not null && b is not null)
                    {
                        return CoreFfiClient.Delta(a, b) > 0.00012;
                    }
                    return total > 0.0012;
                }
                default:
                    return total > 0.00012;
            }
        }
    }
}
