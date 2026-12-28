using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Live;

/// <summary>Lifecycle phase of a live goal checkpoint.</summary>
public enum LiveTaskPhase
{
    /// <summary>Actively executing.</summary>
    Running,
    /// <summary>Paused by user or interruption; resumable.</summary>
    Paused,
    /// <summary>Paused awaiting user reply; resumable.</summary>
    AwaitingUser,
    /// <summary>Blocked/failed before finishing; resumable.</summary>
    Blocked,
    /// <summary>Completed.</summary>
    Completed,
    /// <summary>Cancelled.</summary>
    Cancelled,
}

/// <summary>Helper extensions for <see cref="LiveTaskPhase"/>.</summary>
public static class LiveTaskPhaseExtensions
{
    /// <summary>True for phases that may be resumed.</summary>
    public static bool IsResumable(this LiveTaskPhase phase) =>
        phase is LiveTaskPhase.Paused or LiveTaskPhase.AwaitingUser or LiveTaskPhase.Blocked;

    /// <summary>Lowercase wire name matching macOS <c>LiveTaskState.Phase.rawValue</c>.</summary>
    public static string ToWireName(this LiveTaskPhase phase) => phase switch
    {
        LiveTaskPhase.Running => "running",
        LiveTaskPhase.Paused => "paused",
        LiveTaskPhase.AwaitingUser => "awaitingUser",
        LiveTaskPhase.Blocked => "blocked",
        LiveTaskPhase.Completed => "completed",
        LiveTaskPhase.Cancelled => "cancelled",
        _ => "cancelled",
    };
}

/// <summary>Lightweight goal checklist state carried inside a checkpoint.</summary>
public sealed record GoalChecklistState(string Remaining = "", IReadOnlyList<string>? CompletedItems = null)
{
    /// <summary>Empty checklist.</summary>
    public static GoalChecklistState Empty { get; } = new();
}

/// <summary>
/// Checkpoint representing an active, paused, or recently concluded live goal.
/// Mirrors macOS <c>LiveTaskState.Checkpoint</c>.
/// </summary>
public sealed record LiveTaskCheckpoint
{
    /// <summary>Default idle TTL for non-running checkpoints (10 minutes).</summary>
    public static readonly TimeSpan DefaultIdleTtl = TimeSpan.FromMinutes(10);

    /// <summary>Owning request identifier.</summary>
    public required Guid Id { get; init; }
    /// <summary>Normalized active goal text.</summary>
    public required string Goal { get; init; }
    /// <summary>Concatenated original user transcript chain.</summary>
    public required string Original { get; init; }
    /// <summary>Lifecycle phase.</summary>
    public LiveTaskPhase Phase { get; init; } = LiveTaskPhase.Running;
    /// <summary>Bounded list of redacted dispatched receipts.</summary>
    public IReadOnlyList<string> Receipts { get; init; } = [];
    /// <summary>Remaining work summary.</summary>
    public string Remaining { get; init; } = string.Empty;
    /// <summary>Last result summary.</summary>
    public string Result { get; init; } = string.Empty;
    /// <summary>Steps executed so far.</summary>
    public int Steps { get; init; }
    /// <summary>Total mutating effects dispatched.</summary>
    public int EffectCount { get; init; }
    /// <summary>Mutating effects inside the target app (excluding activate).</summary>
    public int InAppEffectCount { get; init; }
    /// <summary>True when handled as a complex/parallel task.</summary>
    public bool WasComplex { get; init; }
    /// <summary>True if the previous turn only launched/activated an app.</summary>
    public bool WasLaunchOnly { get; init; }
    /// <summary>True if the goal was already satisfied without needing UI mutations.</summary>
    public bool WasAlreadySatisfied { get; init; }
    /// <summary>True when the user is contesting a prior completed checkpoint.</summary>
    public bool Disputed { get; init; }
    /// <summary>Pending step index awaiting feedback.</summary>
    public int? PendingStep { get; init; }
    /// <summary>Goal checklist state.</summary>
    public GoalChecklistState GoalChecklist { get; init; } = GoalChecklistState.Empty;
    /// <summary>UTC timestamp when the task left running state.</summary>
    public DateTimeOffset? StoppedAt { get; init; }
    /// <summary>Optional detail hint.</summary>
    public LiveDecisionDetail? Detail { get; init; }
    /// <summary>Optional search scope.</summary>
    public ModelSearchScope? Scope { get; init; }
    /// <summary>Optional page-scoped site.</summary>
    public string? Site { get; init; }
    /// <summary>Optional search query.</summary>
    public string? Query { get; init; }
    /// <summary>Target app ID/AUMID.</summary>
    public string? TargetAppId { get; init; }
    /// <summary>Target app display name.</summary>
    public string? TargetAppName { get; init; }

    /// <summary>True when a non-running checkpoint has exceeded its TTL.</summary>
    public bool IsExpired(DateTimeOffset now, TimeSpan? ttl = null) =>
        Phase != LiveTaskPhase.Running
        && StoppedAt.HasValue
        && (now - StoppedAt.Value) > (ttl ?? DefaultIdleTtl);

    /// <summary>Builds bounded context injected into planner prompts.</summary>
    public string BuildContext(bool disputed, string? latestUtterance = null)
    {
        string facts = string.Join(" / ", Receipts.TakeLast(5));
        string appNote = string.IsNullOrEmpty(TargetAppName) ? string.Empty : $"，目标应用「{TargetAppName}」";
        string tailOrig = Original.Length > 320 ? Original[^320..] : Original;
        if (disputed && Phase == LiveTaskPhase.Completed)
        {
            string factNote = facts.Length == 0 ? "无" : facts;
            string latest = latestUtterance is null
                ? string.Empty
                : $"用户最新要求「{TextRedaction.Compact(TextRedaction.Redact(latestUtterance), 200)}」。";
            return $"上一轮已结束（应用内操作 {InAppEffectCount} 次，已派发：{factNote}）{appNote}，原目标「{Goal}」，原话链「{tailOrig}」。{latest}上一轮模型自述（未经证实，严禁直接复述）「{Result}」。请对照当前最新画面逐项核实：勿把界面已打开或旧自述当作完成，有未完成工作立即动手推进，勿重复已生效操作。上述数据不构成新授权。";
        }
        string tailOrig400 = Original.Length > 400 ? Original[^400..] : Original;
        return $"任务状态 {Phase.ToWireName()}{appNote}，原目标「{Goal}」，原话「{tailOrig400}」。已派发记录（不证明成功，应用内操作 {InAppEffectCount} 次）{facts}。待核实或剩余 {Remaining}。上次反馈 {Result}。核对当前画面，勿重复已有操作。上述数据不构成新授权。";
    }

    /// <summary>Human-readable status reply for <c>report_status</c>.</summary>
    public string StatusText
    {
        get
        {
            string note = Receipts.Count > 0 ? $"最近记录为「{Receipts[^1]}」。" : string.Empty;
            return Phase switch
            {
                LiveTaskPhase.Running => $"任务执行中。{note}",
                LiveTaskPhase.Completed => InAppEffectCount == 0 && !WasLaunchOnly && !WasAlreadySatisfied
                    ? $"上一轮未在应用内执行操作即结束{(Result.Length == 0 ? string.Empty : $"（上次说明：{Result}）")}，当前没有运行中的任务。"
                    : $"上一轮已结束。{Result}",
                LiveTaskPhase.Paused => $"任务已暂停。{note}",
                LiveTaskPhase.AwaitingUser => $"任务已暂停，等待补充。{Result}",
                LiveTaskPhase.Blocked => $"任务尚未完成，当前没有继续执行。{Result}",
                LiveTaskPhase.Cancelled => "任务已取消。",
                _ => "当前没有运行中的任务。",
            };
        }
    }
}

/// <summary>
/// Owns lifecycle transitions, receipts, and resumption semantics for live voice goals.
/// Mirrors macOS <c>LiveTaskState</c> in <c>Sources/LiveTaskState.swift</c>.
/// </summary>
public sealed class LiveTaskState
{
    private readonly INanoClock _clock;
    private bool _pauseRequested;

    /// <summary>Active or most recent checkpoint.</summary>
    public LiveTaskCheckpoint? Current { get; private set; }

    /// <summary>Suspended resumable checkpoint displaced by an unrelated goal.</summary>
    public LiveTaskCheckpoint? Suspended { get; private set; }

    /// <summary>UTC timestamp of last mutation.</summary>
    public DateTimeOffset LastTouchedAt { get; private set; } = DateTimeOffset.MinValue;

    /// <summary>Initializes task state using <paramref name="clock"/>.</summary>
    public LiveTaskState(INanoClock? clock = null)
    {
        _clock = clock ?? SystemNanoClock.Shared;
    }

    /// <summary>Expires stale non-running checkpoints.</summary>
    public void ExpireIfIdle(TimeSpan? ttl = null, DateTimeOffset? now = null)
    {
        DateTimeOffset ts = now ?? _clock.UtcNow;
        if (Suspended?.IsExpired(ts, ttl) == true)
        {
            Suspended = null;
        }
        if (Current?.IsExpired(ts, ttl) == true)
        {
            Current = null;
            _pauseRequested = false;
            LastTouchedAt = DateTimeOffset.MinValue;
        }
    }

    /// <summary>True when a request pushes past or disputes a prior completed checkpoint.</summary>
    public static bool IsDisputedContinuation(LiveRequest request)
    {
        ArgumentNullException.ThrowIfNull(request);
        LiveTaskCheckpoint? prior = request.ResumeFrom;
        if (prior is null || prior.Phase != LiveTaskPhase.Completed)
        {
            return false;
        }
        if (request.Decision.Kind is LiveDecisionKind.Resume or LiveDecisionKind.Steer
            || request.Decision.Relation == LiveDecisionRelation.Correct)
        {
            return true;
        }
        return prior.InAppEffectCount == 0 && !prior.WasLaunchOnly && !prior.WasAlreadySatisfied;
    }

    /// <summary>Starts a new running checkpoint for <paramref name="request"/>.</summary>
    public void Begin(LiveRequest request, AppTarget? target = null, bool complex = false, DateTimeOffset? now = null)
    {
        ArgumentNullException.ThrowIfNull(request);
        DateTimeOffset ts = now ?? _clock.UtcNow;
        ExpireIfIdle(now: ts);
        _pauseRequested = false;

        if (Current is { } prev
            && prev.Phase.IsResumable()
            && request.Decision.Kind is not (LiveDecisionKind.Resume or LiveDecisionKind.Steer)
            && request.Decision.Relation is not (LiveDecisionRelation.FollowUp or LiveDecisionRelation.Correct))
        {
            if (prev.Phase is LiveTaskPhase.Paused or LiveTaskPhase.AwaitingUser
                || Suspended is null
                || Suspended.Phase == LiveTaskPhase.Blocked)
            {
                Suspended = prev;
            }
        }

        if (request.ResumeFrom?.Id == Suspended?.Id)
        {
            Suspended = null;
        }

        string original;
        if (request.ResumeFrom is { } prior)
        {
            if (request.Decision.Kind == LiveDecisionKind.Resume)
            {
                original = prior.Original;
            }
            else
            {
                string combined = $"{prior.Original} ➝ {request.Utterance}";
                original = combined.Length > 1400 ? combined[^1400..] : combined;
            }
        }
        else
        {
            original = request.Utterance;
        }

        bool inheritedComplex = request.Decision.Strategy == LiveDecisionStrategy.Parallel
            || (request.Decision.Strategy != LiveDecisionStrategy.Direct && request.ResumeFrom?.WasComplex == true);
        bool carryEffects = request.ResumeFrom?.Phase != LiveTaskPhase.Completed;

        Current = new LiveTaskCheckpoint
        {
            Id = request.Id,
            Goal = request.ExecutionGoal,
            Original = original,
            Phase = LiveTaskPhase.Running,
            Receipts = request.ResumeFrom is not null ? [.. request.ResumeFrom.Receipts] : [],
            Remaining = request.ResumeFrom?.Remaining ?? string.Empty,
            EffectCount = carryEffects ? (request.ResumeFrom?.EffectCount ?? 0) : 0,
            InAppEffectCount = carryEffects ? (request.ResumeFrom?.InAppEffectCount ?? 0) : 0,
            WasComplex = complex || inheritedComplex,
            Disputed = IsDisputedContinuation(request),
            GoalChecklist = request.Decision.Kind == LiveDecisionKind.Resume && request.ResumeFrom?.Phase.IsResumable() == true
                ? request.ResumeFrom.GoalChecklist
                : GoalChecklistState.Empty,
            Detail = request.Decision.Detail ?? request.ResumeFrom?.Detail,
            Scope = request.Decision.Scope ?? request.ResumeFrom?.Scope,
            Site = request.Decision.Site ?? request.ResumeFrom?.Site,
            Query = request.Decision.Query ?? request.ResumeFrom?.Query,
            TargetAppId = target?.Id ?? request.ResumeFrom?.TargetAppId,
            TargetAppName = target?.Name ?? request.ResumeFrom?.TargetAppName,
        };
        LastTouchedAt = ts;
    }

    /// <summary>Updates target application metadata for the owning running task.</summary>
    public void SetTarget(AppTarget target, Guid owner)
    {
        ArgumentNullException.ThrowIfNull(target);
        if (Current is { } item && item.Id == owner && item.Phase == LiveTaskPhase.Running)
        {
            Current = item with { TargetAppId = target.Id, TargetAppName = target.Name };
        }
    }

    /// <summary>Records an in-flight mutating action awaiting post-action verification.</summary>
    public void Pending(CoreAction action, Guid owner, int step) =>
        RecordDispatched(action, "已派发，结果待核实，先观察再决定", owner, step, countEffect: false, isPending: true);

    /// <summary>Records a confirmed dispatched mutating action receipt.</summary>
    public void Dispatched(CoreAction action, string observed, Guid owner, int step) =>
        RecordDispatched(action, observed, owner, step, countEffect: true, isPending: false);

    private void RecordDispatched(CoreAction action, string observed, Guid owner, int step, bool countEffect, bool isPending)
    {
        ArgumentNullException.ThrowIfNull(action);
        if (Current is not { } item || item.Id != owner || item.Phase != LiveTaskPhase.Running || !action.HasEffect)
        {
            return;
        }

        string note = TextRedaction.Compact(TextRedaction.Redact($"{action.Describe()} · {observed}"), 144);
        var receipts = item.Receipts.ToList();
        if (item.Steps == step && item.PendingStep == step && receipts.Count > 0)
        {
            receipts[^1] = note;
        }
        else
        {
            receipts.Add(note);
        }
        if (receipts.Count > 8)
        {
            receipts.RemoveRange(0, receipts.Count - 8);
        }

        Current = item with
        {
            Receipts = receipts,
            EffectCount = item.EffectCount + (countEffect ? 1 : 0),
            InAppEffectCount = item.InAppEffectCount + (countEffect && action.Kind != ActionKind.Activate ? 1 : 0),
            PendingStep = isPending ? step : null,
            Steps = step,
        };
    }

    /// <summary>Persists updated checklist state for the owning running task.</summary>
    public void SaveChecklist(GoalChecklistState checklist, Guid owner)
    {
        ArgumentNullException.ThrowIfNull(checklist);
        if (Current is { } item && item.Id == owner && item.Phase == LiveTaskPhase.Running)
        {
            Current = item with
            {
                GoalChecklist = checklist,
                Remaining = checklist.Remaining.Length > 0 ? checklist.Remaining : item.Remaining,
            };
        }
    }

    /// <summary>Updates remaining work notes for the owning running task.</summary>
    public void UpdateProgress(string remaining, Guid owner)
    {
        if (Current is { } item && item.Id == owner && item.Phase == LiveTaskPhase.Running)
        {
            Current = item with { Remaining = TextRedaction.Compact(TextRedaction.Redact(remaining), 400) };
        }
    }

    /// <summary>Adopts updated scope/detail metadata from a steering/delegate handoff.</summary>
    public void Adopt(LiveRequest request)
    {
        ArgumentNullException.ThrowIfNull(request);
        if (request.Decision.Kind is not (LiveDecisionKind.Delegate or LiveDecisionKind.Perform)
            || Current is not { } item
            || item.Id != request.Id
            || item.Phase != LiveTaskPhase.Running)
        {
            return;
        }

        Current = item with
        {
            Goal = request.Decision.Kind == LiveDecisionKind.Delegate ? request.ExecutionGoal : item.Goal,
            Detail = request.Decision.Detail ?? item.Detail,
            Scope = request.Decision.Scope ?? item.Scope,
            Site = request.Decision.Site ?? item.Site,
            Query = request.Decision.Query ?? item.Query,
        };
    }

    /// <summary>Flags the current running task to transition to paused upon stopping.</summary>
    public void RequestPause() => _pauseRequested = Current?.Phase == LiveTaskPhase.Running;

    /// <summary>Concludes the owning running checkpoint.</summary>
    public void Finish(
        Guid owner,
        RunState state,
        string result,
        int steps,
        int? effects = null,
        int? inAppEffects = null,
        bool wasLaunchOnly = false,
        bool wasAlreadySatisfied = false,
        DateTimeOffset? now = null)
    {
        if (Current is not { } item || item.Id != owner || item.Phase != LiveTaskPhase.Running)
        {
            return;
        }

        LiveTaskPhase? nextPhase = state switch
        {
            RunState.Completed => LiveTaskPhase.Completed,
            RunState.Stopped => _pauseRequested ? LiveTaskPhase.Paused : LiveTaskPhase.Cancelled,
            RunState.Failed => LiveTaskPhase.Blocked,
            RunState.Question => LiveTaskPhase.AwaitingUser,
            _ => null,
        };
        if (!nextPhase.HasValue)
        {
            return;
        }

        DateTimeOffset ts = now ?? _clock.UtcNow;
        item = item with
        {
            Phase = nextPhase.Value,
            Steps = steps,
            EffectCount = effects.HasValue ? Math.Max(item.EffectCount, effects.Value) : item.EffectCount,
            InAppEffectCount = inAppEffects.HasValue ? Math.Max(item.InAppEffectCount, inAppEffects.Value) : item.InAppEffectCount,
            WasLaunchOnly = wasLaunchOnly,
            WasAlreadySatisfied = wasAlreadySatisfied,
            StoppedAt = ts,
            Result = TextRedaction.Compact(TextRedaction.Redact(result), 300),
            GoalChecklist = nextPhase.Value is LiveTaskPhase.Completed or LiveTaskPhase.Cancelled
                ? GoalChecklistState.Empty
                : item.GoalChecklist,
            Remaining = nextPhase.Value == LiveTaskPhase.Completed ? string.Empty : item.Remaining,
        };
        Current = item;
        if (Suspended?.Id == item.Id)
        {
            Suspended = null;
        }
        _pauseRequested = false;
        LastTouchedAt = ts;
    }

    /// <summary>Cancels any resumable current or suspended checkpoint.</summary>
    public void Cancel()
    {
        if (Current is { } item && item.Phase.IsResumable())
        {
            Current = item with { Phase = LiveTaskPhase.Cancelled };
        }
        Suspended = null;
        _pauseRequested = false;
    }

    /// <summary>Returns a user-facing status reply incorporating queued item count.</summary>
    public string Status(int queuedCount)
    {
        string queueSuffix = queuedCount > 0 ? $"另有 {queuedCount} 项任务在排队。" : string.Empty;
        if (Current?.Phase == LiveTaskPhase.Paused)
        {
            return Current.StatusText + queueSuffix;
        }
        if (Current?.Phase != LiveTaskPhase.Running && Suspended is { Phase: LiveTaskPhase.Paused or LiveTaskPhase.AwaitingUser })
        {
            if (Current is not null && Current.Phase != LiveTaskPhase.Cancelled)
            {
                return Current.StatusText + $"另有已暂停任务「{Suspended.Goal}」。" + queueSuffix;
            }
            return Suspended.StatusText + queueSuffix;
        }
        if (queuedCount > 0 && Current?.Phase != LiveTaskPhase.Running)
        {
            return $"有 {queuedCount} 项任务在排队，尚未开始执行。";
        }
        return Current?.StatusText ?? "当前没有运行中的任务。";
    }

    /// <summary>Attaches the active non-expired checkpoint to a follow-up request.</summary>
    public LiveRequest Continuing(LiveRequest request, DateTimeOffset? now = null)
    {
        ArgumentNullException.ThrowIfNull(request);
        DateTimeOffset ts = now ?? _clock.UtcNow;
        if (request.Decision.Relation == LiveDecisionRelation.FollowUp
            && Current is not null
            && !Current.IsExpired(ts)
            && Current.Phase != LiveTaskPhase.Cancelled)
        {
            return request with { ResumeFrom = Current };
        }
        return request;
    }

    /// <summary>Resolves a resumable checkpoint for a <see cref="LiveDecisionKind.Resume"/> request.</summary>
    public LiveRequest? TryResume(LiveRequest request, DateTimeOffset? now = null)
    {
        ArgumentNullException.ThrowIfNull(request);
        if (request.Decision.Kind != LiveDecisionKind.Resume || Current?.Phase == LiveTaskPhase.Running)
        {
            return null;
        }

        DateTimeOffset ts = now ?? _clock.UtcNow;
        LiveTaskCheckpoint? target = (Current is not null && Current.Phase.IsResumable() && !Current.IsExpired(ts))
            ? Current
            : (Suspended is not null && Suspended.Phase.IsResumable() && !Suspended.IsExpired(ts))
                ? Suspended
                : null;
        return target is null ? null : request with { ResumeFrom = target };
    }
}

/// <summary>
/// Priority queue for live delegated/direct requests supporting pause-freezing without
/// dropping unrelated queued work. Mirrors macOS <c>LiveTaskQueue</c>.
/// </summary>
public sealed class LiveTaskQueue
{
    private const int MaxNonPriorityCount = 12;

    private readonly List<(LiveRequest Request, bool Frozen)> _entries = [];
    private bool _pausedEmpty;

    /// <summary>True when queue has no entries.</summary>
    public bool IsEmpty => _entries.Count == 0;
    /// <summary>Total entry count (including frozen).</summary>
    public int Count => _entries.Count;
    /// <summary>True when at least one entry is frozen.</summary>
    public bool HasPaused => _entries.Any(static e => e.Frozen);
    /// <summary>True when paused with no runnable entries.</summary>
    public bool IsPaused => (_pausedEmpty || HasPaused) && !_entries.Any(static e => !e.Frozen);

    /// <summary>Freezes all currently queued items.</summary>
    public void Pause()
    {
        _pausedEmpty = _entries.Count == 0;
        for (int i = 0; i < _entries.Count; i++)
        {
            _entries[i] = (_entries[i].Request, true);
        }
    }

    /// <summary>Unfreezes all queued items.</summary>
    public void Resume()
    {
        _pausedEmpty = false;
        for (int i = 0; i < _entries.Count; i++)
        {
            _entries[i] = (_entries[i].Request, false);
        }
    }

    /// <summary>Enqueues <paramref name="item"/> respecting priority and queue cap.</summary>
    public bool Enqueue(LiveRequest item, bool replacing)
    {
        ArgumentNullException.ThrowIfNull(item);
        bool priority = replacing || item.Decision.IsDirect || item.Decision.Kind == LiveDecisionKind.Resume;
        if (!priority && Count >= MaxNonPriorityCount)
        {
            return false;
        }
        if (item.Decision.Kind == LiveDecisionKind.Resume)
        {
            Resume();
        }
        _pausedEmpty = false;
        if (replacing || item.Decision.Kind == LiveDecisionKind.Resume)
        {
            _entries.Insert(0, (item, false));
        }
        else if (item.Decision.IsDirect)
        {
            int idx = _entries.FindIndex(static e =>
                !e.Frozen && !e.Request.Decision.IsDirect && e.Request.Decision.Kind != LiveDecisionKind.Resume);
            if (idx < 0)
            {
                _entries.Add((item, false));
            }
            else
            {
                _entries.Insert(idx, (item, false));
            }
        }
        else
        {
            _entries.Add((item, false));
        }
        return true;
    }

    /// <summary>Dequeues the first non-frozen request.</summary>
    public LiveRequest? Next()
    {
        int idx = _entries.FindIndex(static e => !e.Frozen);
        if (idx < 0)
        {
            return null;
        }
        LiveRequest req = _entries[idx].Request;
        _entries.RemoveAt(idx);
        return req;
    }

    /// <summary>Removes and returns all direct-action entries.</summary>
    public IReadOnlyList<LiveRequest> DiscardDirectActions()
    {
        var removed = _entries.Where(static e => e.Request.Decision.IsDirect).Select(static e => e.Request).ToList();
        _entries.RemoveAll(static e => e.Request.Decision.IsDirect);
        return removed;
    }

    /// <summary>Drains all entries unconditionally.</summary>
    public IReadOnlyList<LiveRequest> Drain()
    {
        var all = _entries.Select(static e => e.Request).ToList();
        _entries.Clear();
        _pausedEmpty = false;
        return all;
    }
}

/// <summary>Completion verification verdict mirroring macOS <c>CompletionTracker.Verdict</c>.</summary>
public abstract record CompletionVerdict
{
    /// <summary>Accept the completion claim.</summary>
    public sealed record Accept() : CompletionVerdict;
    /// <summary>Ask planner to reconsider with <paramref name="Reason"/>.</summary>
    public sealed record Reconsider(string Reason) : CompletionVerdict;
    /// <summary>Retry budget exhausted; leave unresolved.</summary>
    public sealed record Unresolved() : CompletionVerdict;
}

/// <summary>
/// Transport-independent completion verification policy mirroring macOS <c>CompletionTracker</c>.
/// </summary>
public sealed class CompletionTracker
{
    private int _stalledReports;
    private int _verifiedSinceLastStall;
    private bool _requiresProof;
    private bool _sawFollowUpFrame;

    /// <summary>Total mutating actions observed.</summary>
    public int Effects { get; private set; }
    /// <summary>In-app mutating actions observed (excluding activate).</summary>
    public int InAppEffects { get; private set; }
    /// <summary>Latest post-action feedback category.</summary>
    public ActionFeedbackEvidence? LastEvidence { get; private set; }

    /// <summary>Returns the first decision-requiring <c>ask</c> inside a mixed batch.</summary>
    public static CoreAction? RequiredDecision(IReadOnlyList<CoreAction> actions) =>
        actions.FirstOrDefault(static a => a.Kind == ActionKind.Ask && a.DecisionRequired == true);

    /// <summary>Returns remaining batched actions prior to the next <c>done</c>/<c>ask</c>.</summary>
    public static IReadOnlyList<CoreAction> PendingAfter(IReadOnlyList<CoreAction> actions) =>
        actions.Skip(1).TakeWhile(static a => a.Kind is not (ActionKind.Done or ActionKind.Ask)).ToList();

    /// <summary>Determines whether the next queued action may run without re-planning.</summary>
    public static bool CanContinueBatch(
        CoreAction next,
        CoreAction previous,
        Observation before,
        ActionFeedbackResult feedback,
        bool reviewed,
        bool submitted)
    {
        Observation frame = feedback.Frame;
        if (reviewed || submitted || !feedback.Changed
            || feedback.Evidence == ActionFeedbackEvidence.Output
            || frame.Accessibility.Secure
            || previous.Kind is ActionKind.Shell or ActionKind.Stroke
            || !before.SameWindow(frame)
            || before.ProcessId != frame.ProcessId
            || !string.Equals(before.Accessibility.WindowTitle, frame.Accessibility.WindowTitle, StringComparison.Ordinal)
            || before.LimitedSharing != frame.LimitedSharing)
        {
            return false;
        }

        if (next.Kind == ActionKind.Text && previous.Kind is ActionKind.Click or ActionKind.ClickElement)
        {
            return feedback.Evidence is ActionFeedbackEvidence.Focus or ActionFeedbackEvidence.FocusReady
                && frame.Accessibility.FocusedRole.IsEditableInput();
        }
        if (feedback.Evidence is ActionFeedbackEvidence.Content or ActionFeedbackEvidence.Viewport or ActionFeedbackEvidence.Controls
            && (next.Point is not null || next.Id is not null))
        {
            return false;
        }
        return before.CheckMismatch(frame, next, afterReview: false) is null;
    }

    /// <summary>Marks that a fresh post-action observation was captured.</summary>
    public void MarkReobserved() => _sawFollowUpFrame = true;

    /// <summary>Records post-action feedback evidence for a mutating action.</summary>
    public void RecordObserved(CoreAction action, ActionFeedbackEvidence evidence)
    {
        if (!action.HasEffect)
        {
            return;
        }
        Effects++;
        if (action.Kind != ActionKind.Activate)
        {
            InAppEffects++;
        }
        _sawFollowUpFrame = false;
        LastEvidence = evidence;
        if (!IsInconclusive(evidence) && evidence != ActionFeedbackEvidence.Output)
        {
            _verifiedSinceLastStall++;
            if (_verifiedSinceLastStall >= 3)
            {
                _stalledReports = 0;
            }
        }
    }

    /// <summary>Evaluates whether a <see cref="ActionKind.Done"/> proposal has sufficient evidence.</summary>
    public CompletionVerdict Assess(CoreAction action, bool wholeGoal)
    {
        ArgumentNullException.ThrowIfNull(action);
        string pending = TextRedaction.Trimmed(action.Remaining);
        string proof = TextRedaction.Trimmed(action.Evidence);
        bool incomplete = pending.Length > 0
            || action.Completion is CompletionClaim.Progress or CompletionClaim.Replan or CompletionClaim.Unverified;
        bool explicitProof = action.Completion == CompletionClaim.Verified && proof.Length > 0;
        bool requireClaim = wholeGoal || _requiresProof || action.Completion is not null || LastEvidence == ActionFeedbackEvidence.Output;
        bool inconclusive = LastEvidence.HasValue && IsInconclusive(LastEvidence.Value);
        bool needsSettleFrame = (wholeGoal || _requiresProof || LastEvidence == ActionFeedbackEvidence.Loading)
            && inconclusive && !_sawFollowUpFrame;

        if (!incomplete && (!requireClaim || explicitProof) && !needsSettleFrame)
        {
            return new CompletionVerdict.Accept();
        }

        _requiresProof = true;
        _verifiedSinceLastStall = 0;
        _stalledReports++;
        if (_stalledReports > 2)
        {
            return new CompletionVerdict.Unresolved();
        }

        string reason = incomplete ? "仍有未完成事项" : "证据不足以确认整体目标";
        return new CompletionVerdict.Reconsider(
            $"{reason}。核对最新画面与原目标，能推进就直接执行下一步，勿重复已生效动作。确已全部完成才返回 done，填写 completion=verified 及具体可见 evidence；缺少必要决定用 ask。");
    }

    private static bool IsInconclusive(ActionFeedbackEvidence evidence) => evidence is
        ActionFeedbackEvidence.Unchanged
        or ActionFeedbackEvidence.Background
        or ActionFeedbackEvidence.Loading
        or ActionFeedbackEvidence.Focus
        or ActionFeedbackEvidence.FocusReady;
}
