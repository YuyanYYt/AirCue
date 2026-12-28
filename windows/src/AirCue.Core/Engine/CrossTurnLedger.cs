using AirCue.Core.Domain;
using AirCue.Core.Interfaces;

namespace AirCue.Core.Engine;

/// <summary>
/// Persisted in-memory opaque-surface task context mirroring macOS <c>OpaqueTaskContext</c>
/// in <c>Sources/Session.swift</c>. Bound strictly to window bounds, header fingerprint, and
/// physical HID idle time so recipient switches or user input immediately invalidate stale replays.
/// </summary>
public sealed record OpaqueTaskContext(
    int ProcessId,
    long WindowId,
    ScreenRect WindowBounds,
    HeaderVisualFingerprint? HeaderFingerprint,
    ScreenRect EditorBand,
    string RecipientCue,
    string PendingDraft,
    string ExecutedSummary,
    DateTimeOffset SavedAt,
    Guid LogicalSendTaskId)
{
    /// <summary>Maximum lifetime of an opaque task continuation context (180 seconds).</summary>
    public static readonly TimeSpan MaxAge = TimeSpan.FromSeconds(180);

    private static readonly string[] RecipientSwapMarkers =
    [
        "换成", "改成", "换个", "改给", "发给别人", "不是这个", "不对", "算了", "取消", "别发", "不要发",
    ];

    private static readonly string[] ContinuationCues =
    [
        "直接发", "直接输", "已经点", "点好了", "焦点好了", "可以发了", "可以输了",
        "继续发", "继续输", "发吧", "发出去", "发送吧", "帮我发", "你发吧", "现在发",
        "already clicked", "go ahead", "just send", "send it", "type it",
    ];

    private static readonly string[] StopMarkers =
    [
        "停", "停止", "别动", "算了", "取消", "stop", "cancel", "abort",
    ];

    private static readonly string[] SearchTargetMarkers = ["搜索", "查找", "search", "find"];

    private static readonly string[] MessagingGoalCues =
    [
        "发消息", "发给", "发送给", "私信", "回复", "发一条", "发个消息", "聊天",
        "send message", "reply to", "message ",
    ];

    /// <summary>True when <paramref name="utterance"/> requires discarding the previous opaque context.</summary>
    public static bool ShouldDiscard(string utterance, string previousGoal = "")
    {
        string trimmed = TextRedaction.Trimmed(utterance);
        if (trimmed.Length == 0)
        {
            return false;
        }
        foreach (string swap in RecipientSwapMarkers)
        {
            if (trimmed.Contains(swap, StringComparison.Ordinal))
            {
                return true;
            }
        }
        string lower = trimmed.ToLowerInvariant();
        foreach (string stop in StopMarkers)
        {
            if (string.Equals(lower, stop, StringComparison.Ordinal) || lower.StartsWith(stop + " ", StringComparison.Ordinal))
            {
                return true;
            }
        }
        if (!string.IsNullOrEmpty(previousGoal)
            && (trimmed.StartsWith("改", StringComparison.Ordinal) || trimmed.StartsWith("换", StringComparison.Ordinal)))
        {
            return true;
        }
        return false;
    }

    /// <summary>True when <paramref name="utterance"/> continues typing/sending into the same verified opaque target.</summary>
    public static bool IsSameTargetContinuation(string utterance)
    {
        string trimmed = TextRedaction.Trimmed(utterance);
        if (trimmed.Length == 0 || ShouldDiscard(trimmed))
        {
            return false;
        }
        string lower = trimmed.ToLowerInvariant();
        foreach (string cue in ContinuationCues)
        {
            if (lower.Contains(cue, StringComparison.Ordinal))
            {
                return true;
            }
        }
        return false;
    }

    /// <summary>True when the goal describes sending a chat message rather than using a search bar.</summary>
    public static bool IsMessagingInputGoal(string goal, string? metadataTarget = null)
    {
        string target = TextRedaction.Trimmed(metadataTarget).ToLowerInvariant();
        foreach (string marker in SearchTargetMarkers)
        {
            if (target.Contains(marker, StringComparison.Ordinal))
            {
                return false;
            }
        }
        string lowerGoal = TextRedaction.Trimmed(goal).ToLowerInvariant();
        foreach (string cue in MessagingGoalCues)
        {
            if (lowerGoal.Contains(cue, StringComparison.Ordinal))
            {
                return true;
            }
        }
        return false;
    }

    /// <summary>True if hardware keyboard or pointer input occurred since <paramref name="savedAt"/>, failing closed when HID callbacks are unavailable.</summary>
    public static bool UserInteractedViaHardwareHid(
        DateTimeOffset savedAt,
        DateTimeOffset now,
        IInputInjector? input = null,
        Func<double>? secondsSinceKeyDown = null,
        Func<double>? secondsSincePointer = null)
    {
        double elapsed = Math.Max(0.0, (now - savedAt).TotalSeconds);
        if (elapsed <= 0.0)
        {
            return false;
        }
        bool hasKeySource = secondsSinceKeyDown is not null || input is not null;
        bool hasPtrSource = secondsSincePointer is not null || input is not null;
        if (!hasKeySource || !hasPtrSource)
        {
            return true;
        }
        double keySecs = secondsSinceKeyDown?.Invoke() ?? input!.SecondsSinceLastPhysicalKeyDown;
        double ptrSecs = secondsSincePointer?.Invoke() ?? input!.SecondsSinceLastPhysicalPointerEvent;
        if (!double.IsFinite(keySecs) || keySecs < 0.0 || !double.IsFinite(ptrSecs) || ptrSecs < 0.0)
        {
            return true;
        }
        return keySecs < elapsed || ptrSecs < elapsed;
    }

    /// <summary>Validates age, surface geometry, header visual fingerprint, and hardware HID idleness.</summary>
    public bool Matches(
        Observation frame,
        DateTimeOffset now,
        HeaderVisualFingerprint? currentHeaderFingerprint = null,
        IImageCodecAndOcr? codec = null,
        bool requireHidIdle = true,
        IInputInjector? input = null,
        Func<double>? secondsSinceKeyDown = null,
        Func<double>? secondsSincePointer = null)
    {
        ArgumentNullException.ThrowIfNull(frame);
        if ((now - SavedAt) > MaxAge)
        {
            return false;
        }
        if (frame.ProcessId != ProcessId
            || frame.WindowId != WindowId
            || !frame.EffectiveWindowBounds.CloseTo(WindowBounds, 4.0))
        {
            return false;
        }
        if (HeaderFingerprint is null)
        {
            return false;
        }
        var current = currentHeaderFingerprint
            ?? VisualCaretGate.ComputeHeaderFingerprint(frame.Picture, frame.EffectiveWindowBounds, frame.Bounds, codec);
        if (current is null || !HeaderFingerprint.Matches(current))
        {
            return false;
        }
        if (requireHidIdle && UserInteractedViaHardwareHid(SavedAt, now, input, secondsSinceKeyDown, secondsSincePointer))
        {
            return false;
        }
        return true;
    }
}

/// <summary>
/// Cross-turn action, draft, and send deduplication ledger faithfully ported from macOS v0.6.4
/// <c>SendAttemptLedger</c> and <c>OpaqueTaskContext</c> in <c>Sources/Session.swift</c>.
/// Prevents duplicate sends and stale cross-turn replays using <see cref="TurnLedgerEntry"/>.
/// </summary>
public sealed class CrossTurnLedger
{
    /// <summary>Maximum number of retained ledger entries.</summary>
    public const int MaxEntries = 32;

    /// <summary>Default TTL for action replay suppression (45 seconds).</summary>
    public static readonly TimeSpan DefaultActionReplayTtl = TimeSpan.FromSeconds(45);

    private readonly object _lock = new();
    private readonly INanoClock _clock;
    private readonly List<TurnLedgerEntry> _entries = [];
    private readonly List<ActionReplayEntry> _actionReplays = [];
    private OpaqueTaskContext? _lastOpaqueContext;

    /// <summary>Initializes a new <see cref="CrossTurnLedger"/>.</summary>
    public CrossTurnLedger(INanoClock? clock = null)
    {
        _clock = clock ?? SystemNanoClock.Shared;
    }

    /// <summary>Immutable snapshot of active ledger entries.</summary>
    public IReadOnlyList<TurnLedgerEntry> Entries
    {
        get
        {
            lock (_lock)
            {
                PruneLocked(_clock.UtcNow);
                return _entries.ToArray();
            }
        }
    }

    /// <summary>Currently stored opaque task continuation context, if any.</summary>
    public OpaqueTaskContext? LastOpaqueContext
    {
        get
        {
            lock (_lock) return _lastOpaqueContext;
        }
    }

    /// <summary>Builds a deterministic scope key matching <see cref="TurnLedgerEntry.BuildScopeKey"/>.</summary>
    public static string BuildScopeKey(int pid, string windowTitle, string text) =>
        TurnLedgerEntry.BuildScopeKey(pid, windowTitle, text);

    /// <summary>True when an identical send already executed for <paramref name="logicalTaskId"/> within TTL.</summary>
    public bool HasDuplicateSend(string scopeKey, Guid logicalTaskId, DateTimeOffset? now = null)
    {
        if (string.IsNullOrEmpty(scopeKey))
        {
            return false;
        }
        var currentNow = now ?? _clock.UtcNow;
        lock (_lock)
        {
            PruneLocked(currentNow);
            return _entries.Any(e => e.Sent && e.LogicalTaskId == logicalTaskId && string.Equals(e.ScopeKey, scopeKey, StringComparison.Ordinal));
        }
    }

    /// <summary>Records a typed draft pending echo verification and a post-draft observation frame.</summary>
    public TurnLedgerEntry RecordDraftTyped(
        Guid logicalTaskId,
        int pid,
        long windowId,
        string windowTitle,
        string draftText,
        bool echoVerified,
        int stepTyped,
        HeaderVisualFingerprint? headerFingerprint = null,
        string summary = "",
        DateTimeOffset? now = null,
        TimeSpan? ttl = null)
    {
        var ts = now ?? _clock.UtcNow;
        string redactedDraft = TextRedaction.Redact(draftText);
        var entry = new TurnLedgerEntry(
            LogicalTaskId: logicalTaskId,
            ProcessId: pid,
            WindowId: windowId,
            ScopeKey: BuildScopeKey(pid, windowTitle, draftText),
            Summary: TextRedaction.Compact(TextRedaction.Redact(summary), 160),
            PendingDraft: redactedDraft,
            EchoVerified: echoVerified,
            Sent: false,
            CreatedAt: ts,
            ExpiresAt: ts + (ttl ?? TurnLedgerEntry.DefaultTtl),
            StepTyped: stepTyped,
            ObservedPostDraftStep: null,
            HeaderFingerprint: headerFingerprint);

        lock (_lock)
        {
            PruneLocked(ts);
            _entries.RemoveAll(e => !e.Sent && e.LogicalTaskId == logicalTaskId && e.ProcessId == pid && e.WindowId == windowId);
            _entries.Add(entry);
            TrimEntriesLocked();
        }
        return entry;
    }

    /// <summary>
    /// Marks a verified draft as observed on a strictly later step in the same window/header surface,
    /// lifting its <see cref="TurnLedgerEntry.BlocksSend"/> hold.
    /// </summary>
    public bool MarkPostDraftObserved(
        Guid logicalTaskId,
        int pid,
        long windowId,
        int currentStep,
        HeaderVisualFingerprint? headerFingerprint = null,
        DateTimeOffset? now = null)
    {
        var ts = now ?? _clock.UtcNow;
        lock (_lock)
        {
            PruneLocked(ts);
            int idx = _entries.FindLastIndex(e => !e.Sent && e.LogicalTaskId == logicalTaskId && e.ProcessId == pid && e.WindowId == windowId);
            if (idx < 0)
            {
                return false;
            }
            var entry = _entries[idx];
            if (!entry.EchoVerified || currentStep <= entry.StepTyped)
            {
                return false;
            }
            if (entry.HeaderFingerprint is null || headerFingerprint is null || !entry.HeaderFingerprint.Matches(headerFingerprint))
            {
                return false;
            }
            _entries[idx] = entry with { ObservedPostDraftStep = entry.ObservedPostDraftStep ?? currentStep };
            return true;
        }
    }

    /// <summary>True if an unverified or unobserved draft blocks sending for this task/window.</summary>
    public bool HasBlockingDraft(Guid logicalTaskId, int pid, long windowId, DateTimeOffset? now = null)
    {
        var ts = now ?? _clock.UtcNow;
        lock (_lock)
        {
            PruneLocked(ts);
            return _entries.Any(e =>
                !e.Sent
                && e.LogicalTaskId == logicalTaskId
                && e.ProcessId == pid
                && e.WindowId == windowId
                && e.BlocksSend);
        }
    }

    /// <summary>Records a committed send attempt to prevent duplicate submissions across turns.</summary>
    public TurnLedgerEntry RecordSend(
        string scopeKey,
        Guid logicalTaskId,
        int pid = 0,
        long windowId = 0,
        string summary = "",
        HeaderVisualFingerprint? headerFingerprint = null,
        DateTimeOffset? now = null,
        TimeSpan? ttl = null)
    {
        var ts = now ?? _clock.UtcNow;
        var entry = new TurnLedgerEntry(
            LogicalTaskId: logicalTaskId,
            ProcessId: pid,
            WindowId: windowId,
            ScopeKey: scopeKey ?? string.Empty,
            Summary: TextRedaction.Compact(TextRedaction.Redact(summary), 160),
            PendingDraft: string.Empty,
            EchoVerified: true,
            Sent: true,
            CreatedAt: ts,
            ExpiresAt: ts + (ttl ?? TurnLedgerEntry.DefaultTtl),
            StepTyped: 0,
            ObservedPostDraftStep: null,
            HeaderFingerprint: headerFingerprint);

        if (string.IsNullOrEmpty(scopeKey))
        {
            return entry;
        }

        lock (_lock)
        {
            PruneLocked(ts);
            _entries.Add(entry);
            TrimEntriesLocked();
        }
        return entry;
    }

    /// <summary>Records a completed mutating action signature to prevent stale cross-turn replays.</summary>
    public void RecordActionReplayKey(
        string actionKey,
        Guid logicalTaskId,
        int pid,
        long windowId,
        DateTimeOffset? now = null,
        TimeSpan? ttl = null)
    {
        if (string.IsNullOrEmpty(actionKey))
        {
            return;
        }
        var ts = now ?? _clock.UtcNow;
        lock (_lock)
        {
            PruneLocked(ts);
            _actionReplays.Add(new ActionReplayEntry(actionKey, logicalTaskId, pid, windowId, ts + (ttl ?? DefaultActionReplayTtl)));
            if (_actionReplays.Count > MaxEntries)
            {
                _actionReplays.RemoveRange(0, _actionReplays.Count - MaxEntries);
            }
        }
    }

    /// <summary>True when <paramref name="actionKey"/> was already executed on this window within TTL.</summary>
    public bool IsStaleActionReplay(string actionKey, int pid, long windowId, DateTimeOffset? now = null)
    {
        if (string.IsNullOrEmpty(actionKey))
        {
            return false;
        }
        var ts = now ?? _clock.UtcNow;
        lock (_lock)
        {
            PruneLocked(ts);
            return _actionReplays.Any(a =>
                a.Pid == pid && a.WindowId == windowId && string.Equals(a.ActionKey, actionKey, StringComparison.Ordinal));
        }
    }

    /// <summary>Stores a validated opaque task continuation context.</summary>
    public void SaveOpaqueContext(OpaqueTaskContext context)
    {
        ArgumentNullException.ThrowIfNull(context);
        lock (_lock)
        {
            _lastOpaqueContext = context;
        }
    }

    /// <summary>Returns the opaque continuation context only if it still matches surface, header, age, and HID idle checks.</summary>
    public OpaqueTaskContext? TryGetValidOpaqueContext(
        Observation frame,
        IImageCodecAndOcr? codec = null,
        IInputInjector? input = null,
        HeaderVisualFingerprint? currentHeader = null,
        bool requireHidIdle = true,
        DateTimeOffset? now = null)
    {
        ArgumentNullException.ThrowIfNull(frame);
        OpaqueTaskContext? ctx;
        lock (_lock)
        {
            ctx = _lastOpaqueContext;
        }
        if (ctx is null)
        {
            return null;
        }
        bool valid = ctx.Matches(frame, now ?? _clock.UtcNow, currentHeader, codec, requireHidIdle, input);
        if (!valid)
        {
            lock (_lock)
            {
                if (ReferenceEquals(_lastOpaqueContext, ctx))
                {
                    _lastOpaqueContext = null;
                }
            }
            return null;
        }
        return ctx;
    }

    /// <summary>Clears any stored opaque continuation context.</summary>
    public void ClearOpaqueContext()
    {
        lock (_lock)
        {
            _lastOpaqueContext = null;
        }
    }

    /// <summary>Removes expired entries and replay guards.</summary>
    public void Prune(DateTimeOffset? now = null)
    {
        var ts = now ?? _clock.UtcNow;
        lock (_lock)
        {
            PruneLocked(ts);
        }
    }

    /// <summary>Clears all send records, draft holds, replay guards, and opaque context.</summary>
    public void Reset()
    {
        lock (_lock)
        {
            _entries.Clear();
            _actionReplays.Clear();
            _lastOpaqueContext = null;
        }
    }

    private void PruneLocked(DateTimeOffset now)
    {
        _entries.RemoveAll(e => e.IsExpired(now));
        _actionReplays.RemoveAll(a => now >= a.ExpiresAt);
    }

    private void TrimEntriesLocked()
    {
        if (_entries.Count <= MaxEntries)
        {
            return;
        }
        int overflow = _entries.Count - MaxEntries;
        // Evict Sent / non-blocking entries first so active !Sent && BlocksSend holds survive trimming.
        for (int i = 0; i < _entries.Count && overflow > 0;)
        {
            TurnLedgerEntry entry = _entries[i];
            if (entry.Sent || !entry.BlocksSend)
            {
                _entries.RemoveAt(i);
                overflow--;
            }
            else
            {
                i++;
            }
        }
        if (overflow > 0 && _entries.Count > MaxEntries)
        {
            _entries.RemoveRange(0, _entries.Count - MaxEntries);
        }
    }

    private sealed record ActionReplayEntry(
        string ActionKey,
        Guid LogicalTaskId,
        int Pid,
        long WindowId,
        DateTimeOffset ExpiresAt);
}
