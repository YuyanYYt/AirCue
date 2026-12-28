using System.Text.RegularExpressions;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;

namespace AirCue.Core.Memory;

/// <summary>
/// Single turn record stored in the RAM-only <see cref="WorkingMemory"/> sliding window,
/// mirroring macOS <c>SessionMemoryTurn</c> in <c>Sources/WorkingMemory.swift</c>.
/// </summary>
public sealed record SessionMemoryTurn(
    int Index,
    string Goal,
    string AppName,
    string AppId,
    IReadOnlyList<string> Receipts,
    RunState State,
    string Outcome,
    int? InAppEffects = null);

/// <summary>
/// Single-session, RAM-only persistent working memory with 3-tier pyramid compression
/// faithfully ported from macOS <c>ConversationWorkingMemory</c> in <c>Sources/WorkingMemory.swift</c>:
/// <list type="bullet">
/// <item>Tier 1: Pinned Session Anchor (<see cref="MacroObjective"/>, <see cref="Constraints"/>, <see cref="KeyEntities"/>).</item>
/// <item>Tier 2: Rolling Compressed Synopsis (&lt;= 360 chars, structural coalescing + optional async semantic refinement).</item>
/// <item>Tier 3: Verbatim Recent Sliding Window (last 4 turns across all apps).</item>
/// </list>
/// Zero disk persistence; cleared completely on expiry (10 min idle TTL), lock/sleep, or explicit reset.
/// </summary>
public sealed class WorkingMemory
{
    /// <summary>Maximum number of verbatim recent turns kept in Tier 3.</summary>
    public const int RecentWindowLimit = 4;

    /// <summary>Soft character budget for Tier 3 recent turns.</summary>
    public const int MaxRecentChars = 540;

    /// <summary>Maximum character length of Tier 2 rolling synopsis.</summary>
    public const int MaxSynopsisChars = 360;

    /// <summary>Maximum pinned user constraints in Tier 1.</summary>
    public const int MaxConstraints = 4;

    /// <summary>Maximum pinned entities in Tier 1.</summary>
    public const int MaxEntities = 8;

    /// <summary>Continuity window across brief mic toggles (10 minutes).</summary>
    public static readonly TimeSpan SessionIdleTtl = TimeSpan.FromMinutes(10);

    private static readonly Regex TopicPhraseRegex = new(
        @"([\p{IsCJKUnifiedIdeographs}A-Za-z0-9]{2,12}(?:手法|风格|节奏|模式|格式|模板|滤镜|特效|色调|布局))",
        RegexOptions.Compiled,
        TimeSpan.FromMilliseconds(50));

    private static readonly string[] TopicLeadMarkers =
    [
        "什么是", "什么叫", "了解一下", "了解", "知道", "用的是", "采用", "使用",
        "按照", "根据", "需要", "想要", "关于", "一下", "的", "用", "按", "把",
    ];

    private static readonly HashSet<string> GenericTopics = new(StringComparer.Ordinal)
    {
        "什么手法", "什么风格", "什么格式", "什么模式",
    };

    private static readonly string[] ConstraintMarkers =
    [
        "不要", "不能", "别", "必须", "一定要", "按照", "改成", "换成", "只要", "优先", "需要", "风格", "手法",
    ];

    private static readonly string[] TopicPivotMarkers =
    [
        "换个任务", "换一件事", "另外帮我", "现在不弄", "不看这个了", "改做",
    ];

    private readonly object _lock = new();
    private readonly INanoClock _clock;
    private readonly List<string> _constraints = [];
    private readonly List<string> _keyEntities = [];
    private readonly List<SessionMemoryTurn> _pendingSemanticTurns = [];
    private readonly List<SessionMemoryTurn> _recentTurns = [];
    private CancellationTokenSource? _semanticCts;
    private bool _semanticInFlight;
    private ulong _digestRevision;
    private bool _macroPinnedWithZeroInAppEffects;
    private bool _macroPinnedFromRawUtterance;

    /// <summary>Current active session identifier.</summary>
    public Guid SessionId { get; private set; } = Guid.NewGuid();

    /// <summary>True when a session is actively tracking turns.</summary>
    public bool IsSessionActive { get; private set; }

    /// <summary>Total recorded turns in the active session.</summary>
    public int TurnCounter { get; private set; }

    /// <summary>UTC timestamp of the last recorded turn.</summary>
    public DateTimeOffset LastActivityAt { get; private set; } = DateTimeOffset.MinValue;

    /// <summary>Tier 1 pinned macro objective.</summary>
    public string MacroObjective { get; private set; } = string.Empty;

    /// <summary>Tier 1 pinned user constraints snapshot.</summary>
    public IReadOnlyList<string> Constraints { get { lock (_lock) return _constraints.ToArray(); } }

    /// <summary>Tier 1 pinned entities snapshot.</summary>
    public IReadOnlyList<string> KeyEntities { get { lock (_lock) return _keyEntities.ToArray(); } }

    /// <summary>Tier 2 compressed rolling synopsis.</summary>
    public string CompressedSynopsis { get; private set; } = string.Empty;

    /// <summary>Tier 3 verbatim recent turns snapshot.</summary>
    public IReadOnlyList<SessionMemoryTurn> RecentTurns { get { lock (_lock) return _recentTurns.ToArray(); } }

    /// <summary>True when any tier contains memory.</summary>
    public bool HasMemory
    {
        get
        {
            lock (_lock)
            {
                return MacroObjective.Length > 0 || CompressedSynopsis.Length > 0 || _recentTurns.Count > 0;
            }
        }
    }

    /// <summary>True when enough evicted turns have accumulated for optional async LLM refinement.</summary>
    public bool NeedsSemanticRefinement
    {
        get
        {
            lock (_lock) return _pendingSemanticTurns.Count >= 3;
        }
    }

    /// <summary>Initializes a new <see cref="WorkingMemory"/> instance.</summary>
    public WorkingMemory(INanoClock? clock = null)
    {
        _clock = clock ?? SystemNanoClock.Shared;
    }

    /// <summary>Starts a fresh session, canceling any in-flight semantic refinement.</summary>
    public void StartNewSession(Guid? id = null)
    {
        CancellationTokenSource? oldCts;
        lock (_lock)
        {
            oldCts = _semanticCts;
            _semanticCts = null;
            _semanticInFlight = false;
            ResetFieldsLocked(id ?? Guid.NewGuid(), active: true);
        }
        oldCts?.Cancel();
        oldCts?.Dispose();
    }

    /// <summary>True when the session has exceeded <see cref="SessionIdleTtl"/>.</summary>
    public bool IsExpired(DateTimeOffset? now = null)
    {
        var ts = now ?? _clock.UtcNow;
        lock (_lock)
        {
            return IsExpiredLocked(ts);
        }
    }

    /// <summary>Re-attaches a voice session while preserving memory inside <see cref="SessionIdleTtl"/>.</summary>
    public void AttachVoiceSession(Guid? id = null, DateTimeOffset? now = null)
    {
        var ts = now ?? _clock.UtcNow;
        CancellationTokenSource? oldCts = null;
        lock (_lock)
        {
            if ((!HasMemoryLocked()) || IsExpiredLocked(ts))
            {
                oldCts = _semanticCts;
                _semanticCts = null;
                _semanticInFlight = false;
                ResetFieldsLocked(id ?? Guid.NewGuid(), active: true);
            }
            else
            {
                SessionId = id ?? Guid.NewGuid();
                IsSessionActive = true;
            }
        }
        oldCts?.Cancel();
        oldCts?.Dispose();
    }

    /// <summary>Wipes all RAM working memory so zero state leaks into subsequent sessions.</summary>
    public void ClearSession()
    {
        CancellationTokenSource? oldCts;
        lock (_lock)
        {
            oldCts = _semanticCts;
            _semanticCts = null;
            _semanticInFlight = false;
            ResetFieldsLocked(Guid.NewGuid(), active: false);
        }
        oldCts?.Cancel();
        oldCts?.Dispose();
    }

    /// <summary>Records a completed, paused, or failed task execution turn.</summary>
    public void RecordTurn(
        string rawGoal,
        string rawApp,
        string appId,
        IReadOnlyList<string> delivered,
        RunState state,
        string rawOutcome,
        string rawThought = "",
        int? inAppEffects = null,
        string? rawUtterance = null,
        bool isDisputed = false,
        DateTimeOffset? now = null)
    {
        ArgumentNullException.ThrowIfNull(delivered);
        var ts = now ?? _clock.UtcNow;
        string cleanGoal = TextRedaction.Trimmed(TextRedaction.Compact(TextRedaction.Redact(rawGoal), 140));
        string cleanRaw = rawUtterance is null ? string.Empty : TextRedaction.Trimmed(TextRedaction.Compact(TextRedaction.Redact(rawUtterance), 140));
        if (cleanGoal.Length == 0)
        {
            return;
        }
        if (state == RunState.Stopped && delivered.Count == 0 && (cleanGoal.Length <= 3 || IsUnfinishedClause(cleanGoal)))
        {
            return;
        }

        lock (_lock)
        {
            if (IsExpiredLocked(ts))
            {
                ResetFieldsLocked(SessionId, active: true);
            }
            IsSessionActive = true;
            LastActivityAt = ts;
            TurnCounter++;

            string appLabel = TextRedaction.Trimmed(rawApp);
            if (appLabel.Length == 0) appLabel = string.IsNullOrEmpty(appId) ? "桌面" : appId;

            var compactReceipts = delivered.TakeLast(3)
                .Select(d => TextRedaction.Compact(TextRedaction.Redact(d), 36))
                .Where(s => s.Length > 0)
                .ToList();
            string cleanThought = TextRedaction.Trimmed(TextRedaction.Compact(TextRedaction.Redact(rawThought), 48));
            if (cleanThought.Length > 0 && delivered.Count > 0)
            {
                compactReceipts.Add($"意图:{cleanThought}");
            }

            string cleanOutcome = CompactOutcome(rawOutcome, state);
            bool rawSubstantive = cleanRaw.Length >= 6;
            string pinCandidate = rawSubstantive ? cleanRaw : cleanGoal;

            UpdatePinnedAnchorsLocked(
                cleanGoal, pinCandidate, rawSubstantive, appLabel, state,
                hasReceipts: delivered.Count > 0, inAppEffects, isDisputed, cleanThought, cleanOutcome, allowObjectivePin: true);

            string displayGoal = (cleanRaw.Length > 0 && !string.Equals(cleanRaw, cleanGoal, StringComparison.OrdinalIgnoreCase) && (isDisputed || inAppEffects == 0))
                ? TextRedaction.TruncateCharacters($"{cleanRaw}（{cleanGoal}）", 140)
                : cleanGoal;

            var turn = new SessionMemoryTurn(TurnCounter, displayGoal, appLabel, appId ?? string.Empty, compactReceipts, state, cleanOutcome, inAppEffects);
            if (_recentTurns.Count > 0)
            {
                var last = _recentTurns[^1];
                bool sameApp = string.Equals(last.AppName, turn.AppName, StringComparison.Ordinal);
                bool eqGoal = string.Equals(NormalizeForEq(last.Goal), NormalizeForEq(turn.Goal), StringComparison.OrdinalIgnoreCase);
                bool bothZeroCompleted = last.State == RunState.Completed && turn.State == RunState.Completed
                    && last.InAppEffects == 0 && turn.InAppEffects == 0
                    && string.Equals(last.Outcome, turn.Outcome, StringComparison.Ordinal);
                if (sameApp && (eqGoal || bothZeroCompleted) && (last.State != RunState.Completed || (last.InAppEffects == 0 && turn.InAppEffects == 0)))
                {
                    _recentTurns[^1] = turn;
                }
                else
                {
                    _recentTurns.Add(turn);
                }
            }
            else
            {
                _recentTurns.Add(turn);
            }

            EvictAndCompactLocked();
        }
    }

    /// <summary>Records a pure conversational turn without overwriting <see cref="MacroObjective"/>.</summary>
    public void RecordConversationTurn(
        string rawUtterance,
        string rawReply,
        string rawApp,
        string appId,
        bool isQuestion,
        DateTimeOffset? now = null)
    {
        var ts = now ?? _clock.UtcNow;
        string cleanUtterance = TextRedaction.Trimmed(TextRedaction.Compact(TextRedaction.Redact(rawUtterance), 140));
        if (cleanUtterance.Length < 2)
        {
            return;
        }
        lock (_lock)
        {
            if (IsExpiredLocked(ts))
            {
                ResetFieldsLocked(SessionId, active: true);
            }
            IsSessionActive = true;
            LastActivityAt = ts;
            TurnCounter++;

            string appLabel = TextRedaction.Trimmed(rawApp);
            if (appLabel.Length == 0) appLabel = string.IsNullOrEmpty(appId) ? "对话" : appId;
            var state = isQuestion ? RunState.Question : RunState.Completed;
            string cleanReply = CompactOutcome(rawReply, state);

            UpdatePinnedAnchorsLocked(
                cleanUtterance, cleanUtterance, fromRawUtterance: true, appLabel, state,
                hasReceipts: false, inAppEffects: null, isDisputed: false, thought: string.Empty, outcome: cleanReply, allowObjectivePin: false);

            _recentTurns.Add(new SessionMemoryTurn(TurnCounter, cleanUtterance, appLabel, appId ?? string.Empty, [], state, cleanReply));
            EvictAndCompactLocked();
        }
    }

    /// <summary>Builds bounded 3-tier memory context lines for planner prompts.</summary>
    public IReadOnlyList<string> ContextLines(string currentGoal = "", DateTimeOffset? now = null)
    {
        var ts = now ?? _clock.UtcNow;
        lock (_lock)
        {
            if (!HasMemoryLocked() || IsExpiredLocked(ts))
            {
                return [];
            }
            var lines = new List<string>
            {
                "同一听写会话上下文（供消解“它/这个/刚才”指代与分句衔接；当前目标优先，对照最新画面核实，勿重复已生效操作）：",
            };

            var anchorParts = new List<string>(3);
            if (MacroObjective.Length > 0 && !string.Equals(MacroObjective, TextRedaction.Trimmed(currentGoal), StringComparison.Ordinal))
            {
                anchorParts.Add($"主线任务：{MacroObjective}");
            }
            if (_constraints.Count > 0)
            {
                anchorParts.Add($"用户约束：{string.Join('；', _constraints)}");
            }
            if (_keyEntities.Count > 0)
            {
                anchorParts.Add($"涉及对象：{string.Join('、', _keyEntities)}");
            }
            if (anchorParts.Count > 0)
            {
                lines.Add("【本轮对话记忆锚点】" + string.Join('｜', anchorParts));
            }
            if (CompressedSynopsis.Length > 0)
            {
                lines.Add("【本轮前情压缩摘要】" + CompressedSynopsis);
            }

            foreach (var t in _recentTurns)
            {
                string actPart = t.InAppEffects == 0
                    ? (t.Receipts.Count == 0 ? "（未执行桌面操作）" : $"（无应用内操作：{string.Join('→', t.Receipts)}）")
                    : (t.Receipts.Count == 0 ? string.Empty : $"（动作：{string.Join('→', t.Receipts)}）");
                string label = StateLabel(t.State);
                string outPart = t.Outcome.Length == 0 ? label : $"{label}：{t.Outcome}";
                lines.Add($"会话#{t.Index} [{t.AppName}] 用户「{t.Goal}」{actPart} → {outPart}");
            }
            return lines;
        }
    }

    /// <summary>Merges 3-tier working memory with immediate steering receipts without duplicates.</summary>
    public List<string> MergedHistory(IReadOnlyList<string> immediateContext, string currentGoal, DateTimeOffset? now = null)
    {
        ArgumentNullException.ThrowIfNull(immediateContext);
        var mem = ContextLines(currentGoal, now);
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var merged = new List<string>(mem.Count + immediateContext.Count);
        foreach (string line in mem)
        {
            if (seen.Add(line)) merged.Add(line);
        }
        foreach (string line in immediateContext)
        {
            if (seen.Add(line)) merged.Add(line);
        }
        return merged;
    }

    /// <summary>Compact single-paragraph summary (&lt;= <paramref name="maxChars"/>) for realtime voice channels.</summary>
    public string LiveMemorySummary(int maxChars = 340, DateTimeOffset? now = null)
    {
        var ts = now ?? _clock.UtcNow;
        lock (_lock)
        {
            if (!HasMemoryLocked() || IsExpiredLocked(ts))
            {
                return string.Empty;
            }
            var parts = new List<string>(5);
            if (MacroObjective.Length > 0) parts.Add($"主线：{TextRedaction.TruncateCharacters(MacroObjective, 64)}");
            if (_constraints.Count > 0) parts.Add($"要求：{string.Join('、', _constraints)}");
            if (_keyEntities.Count > 0) parts.Add($"主题：{string.Join('、', _keyEntities.TakeLast(5))}");
            if (CompressedSynopsis.Length > 0) parts.Add($"前情：{TextRedaction.TruncateCharacters(CompressedSynopsis, 96)}");
            if (_recentTurns.Count > 0)
            {
                var tail = _recentTurns.TakeLast(2).Select(t =>
                {
                    string outText = t.Outcome.Length == 0 ? StateLabel(t.State) : TextRedaction.TruncateCharacters(t.Outcome, 32);
                    return $"「{TextRedaction.TruncateCharacters(t.Goal, 36)}」→{outText}";
                });
                parts.Add($"最近：{string.Join('；', tail)}");
            }
            string joined = TextRedaction.Compact(TextRedaction.Redact(string.Join('｜', parts)), maxChars);
            return joined;
        }
    }

    /// <summary>Zero-latency deterministic structural coalescing for evicted turns.</summary>
    public static string DeterministicCoalesce(string existingSynopsis, IReadOnlyList<SessionMemoryTurn> newlyEvicted)
    {
        ArgumentNullException.ThrowIfNull(newlyEvicted);
        var segments = new List<string>();
        string existing = TextRedaction.Trimmed(existingSynopsis);
        if (existing.Length > 0)
        {
            segments.Add(existing);
        }

        string groupedApp = string.Empty;
        var groupedItems = new List<string>();
        void FlushGroup()
        {
            if (groupedItems.Count == 0) return;
            segments.Add($"[{groupedApp}] {string.Join(" → ", groupedItems)}");
            groupedItems.Clear();
        }

        foreach (var t in newlyEvicted)
        {
            if (t.State == RunState.Stopped && t.Receipts.Count == 0)
            {
                continue;
            }
            if (!string.Equals(t.AppName, groupedApp, StringComparison.Ordinal))
            {
                FlushGroup();
                groupedApp = t.AppName;
            }
            string shortGoal = TextRedaction.TruncateCharacters(t.Goal, 28);
            string badge = t.State switch
            {
                RunState.Completed => t.Outcome.Length == 0 ? "✓" : $"✓({TextRedaction.TruncateCharacters(t.Outcome, 22)})",
                RunState.Question => $"?(待确认:{TextRedaction.TruncateCharacters(t.Outcome, 20)})",
                RunState.Failed => $"×({TextRedaction.TruncateCharacters(t.Outcome, 18)})",
                _ => "↻",
            };
            groupedItems.Add(shortGoal + badge);
        }
        FlushGroup();

        string combined = string.Join('；', segments);
        if (combined.Length <= MaxSynopsisChars)
        {
            return combined;
        }

        var parts = combined.Split('；', StringSplitOptions.RemoveEmptyEntries).ToList();
        while (parts.Count > 1 && string.Join('；', parts).Length > MaxSynopsisChars)
        {
            parts.RemoveAt(0);
        }
        combined = string.Join('；', parts);
        if (combined.Length > MaxSynopsisChars)
        {
            combined = "…" + combined[^(MaxSynopsisChars - 1)..];
        }
        return combined;
    }

    /// <summary>
    /// Starts optional non-blocking LLM semantic refinement when &gt;=3 evicted turns accumulate.
    /// Commits only if <see cref="SessionId"/> and digest revision still match.
    /// </summary>
    public void ScheduleSemanticRefinement(Func<string, string, CancellationToken, Task<string?>> summarizeAsync)
    {
        ArgumentNullException.ThrowIfNull(summarizeAsync);
        Guid capturedSession;
        ulong capturedRev;
        string oldSynopsis;
        string objective;
        SessionMemoryTurn[] batch;
        CancellationTokenSource cts;

        lock (_lock)
        {
            if (!IsSessionActive || _pendingSemanticTurns.Count < 3 || _semanticInFlight)
            {
                return;
            }
            capturedSession = SessionId;
            capturedRev = _digestRevision;
            oldSynopsis = CompressedSynopsis;
            objective = MacroObjective;
            batch = _pendingSemanticTurns.ToArray();
            _semanticInFlight = true;
            _semanticCts?.Dispose();
            _semanticCts = new CancellationTokenSource();
            cts = _semanticCts;
        }

        _ = Task.Run(async () =>
        {
            try
            {
                const string sys = "你是桌面操作会话记忆压缩器。请将「已有摘要」与「新增历史步骤」合并压缩为一段不超过 140 字的高密度中文单行摘要，保留：核心目的、已完成的关键结果（应用名/搜索词/具体条目）、以及尚未完成的待续状态；剔除重复点击和寒暄。只输出纯 JSON：{\"synopsis\":\"压缩后的单行摘要\"}";
                string batchText = string.Join('\n', batch.Select(t => $"#{t.Index} [{t.AppName}] {t.Goal} -> {StateLabel(t.State)}: {t.Outcome}"));
                string usr = $"主线目标：{objective}\n已有摘要：{(oldSynopsis.Length == 0 ? "无" : oldSynopsis)}\n新增步骤：\n{batchText}";
                string? raw = await summarizeAsync(sys, usr, cts.Token).ConfigureAwait(false);
                if (string.IsNullOrWhiteSpace(raw) || cts.IsCancellationRequested)
                {
                    return;
                }
                string? refined = DirectorJsonExtractor.ExtractStringField(raw, "synopsis");
                if (string.IsNullOrWhiteSpace(refined))
                {
                    return;
                }
                string safe = TextRedaction.TruncateCharacters(TextRedaction.Trimmed(TextRedaction.Redact(refined)), MaxSynopsisChars);
                lock (_lock)
                {
                    if (IsSessionActive && SessionId == capturedSession && _digestRevision == capturedRev)
                    {
                        CompressedSynopsis = safe;
                        _pendingSemanticTurns.Clear();
                    }
                }
            }
            catch (OperationCanceledException)
            {
            }
            finally
            {
                lock (_lock)
                {
                    _semanticInFlight = false;
                }
            }
        });
    }

    private void ResetFieldsLocked(Guid id, bool active)
    {
        SessionId = id;
        IsSessionActive = active;
        TurnCounter = 0;
        LastActivityAt = DateTimeOffset.MinValue;
        MacroObjective = string.Empty;
        _macroPinnedWithZeroInAppEffects = false;
        _macroPinnedFromRawUtterance = false;
        _constraints.Clear();
        _keyEntities.Clear();
        CompressedSynopsis = string.Empty;
        _pendingSemanticTurns.Clear();
        _digestRevision++;
        _recentTurns.Clear();
    }

    private bool HasMemoryLocked() => MacroObjective.Length > 0 || CompressedSynopsis.Length > 0 || _recentTurns.Count > 0;

    private bool IsExpiredLocked(DateTimeOffset now) =>
        HasMemoryLocked() && LastActivityAt != DateTimeOffset.MinValue && (now - LastActivityAt) > SessionIdleTtl;

    private void UpdatePinnedAnchorsLocked(
        string goal,
        string pinGoal,
        bool fromRawUtterance,
        string appName,
        RunState state,
        bool hasReceipts,
        int? inAppEffects,
        bool isDisputed,
        string thought,
        string outcome,
        bool allowObjectivePin)
    {
        if (appName.Length > 0 && appName is not ("桌面" or "对话"))
        {
            InsertBoundedUnique(appName, _keyEntities, MaxEntities);
        }

        string[] sources = [goal, thought, outcome];
        foreach (string source in sources)
        {
            if (source.Length == 0) continue;
            ExtractQuotedEntities(source, "《", "》");
            ExtractQuotedEntities(source, "「", "」");
            ExtractQuotedEntities(source, "\"", "\"");
        }

        try
        {
            var matches = TopicPhraseRegex.Matches(goal);
            int taken = 0;
            foreach (Match m in matches)
            {
                if (taken >= 2) break;
                taken++;
                string token = TextRedaction.Trimmed(m.Groups[1].Value);
                for (int pass = 0; pass < 3; pass++)
                {
                    int bestCut = -1;
                    foreach (string lead in TopicLeadMarkers)
                    {
                        int idx = token.LastIndexOf(lead, StringComparison.Ordinal);
                        if (idx >= 0)
                        {
                            int after = idx + lead.Length;
                            if (token.Length - after >= 3 && after > bestCut)
                            {
                                bestCut = after;
                            }
                        }
                    }
                    if (bestCut < 0) break;
                    token = TextRedaction.Trimmed(token[bestCut..]);
                }
                if (token.Length is >= 3 and <= 16 && !GenericTopics.Contains(token))
                {
                    InsertBoundedUnique(token, _keyEntities, MaxEntities);
                }
            }
        }
        catch (RegexMatchTimeoutException)
        {
        }

        bool isQuestion = goal.Contains('？') || goal.Contains('?') || goal.EndsWith('吗');
        if (!isQuestion && goal.Length <= 60 && !IsUnfinishedClause(goal)
            && ConstraintMarkers.Any(m => goal.Contains(m, StringComparison.Ordinal)))
        {
            InsertBoundedUnique(goal, _constraints, MaxConstraints);
        }

        if (!allowObjectivePin)
        {
            return;
        }

        bool substantive = NormalizeForEq(pinGoal).Length >= 4
            && !IsUnfinishedClause(pinGoal)
            && !((state is RunState.Question or RunState.Stopped) && !hasReceipts);
        bool explicitPivot = TopicPivotMarkers.Any(m => goal.Contains(m, StringComparison.Ordinal));
        if (MacroObjective.Length == 0 && substantive)
        {
            MacroObjective = TextRedaction.TruncateCharacters(pinGoal, 96);
            _macroPinnedWithZeroInAppEffects = inAppEffects == 0;
            _macroPinnedFromRawUtterance = fromRawUtterance;
        }
        else if (explicitPivot && substantive && NormalizeForEq(pinGoal).Length >= 6)
        {
            MacroObjective = TextRedaction.TruncateCharacters(pinGoal, 96);
            _macroPinnedWithZeroInAppEffects = inAppEffects == 0;
            _macroPinnedFromRawUtterance = fromRawUtterance;
        }
        else if (isDisputed && _macroPinnedWithZeroInAppEffects && fromRawUtterance && !_macroPinnedFromRawUtterance && substantive && NormalizeForEq(pinGoal).Length >= 6)
        {
            MacroObjective = TextRedaction.TruncateCharacters(pinGoal, 96);
            _macroPinnedWithZeroInAppEffects = inAppEffects == 0;
            _macroPinnedFromRawUtterance = true;
        }
        else if ((inAppEffects ?? 0) > 0)
        {
            _macroPinnedWithZeroInAppEffects = false;
        }
    }

    private void ExtractQuotedEntities(string source, string open, string close)
    {
        int cursor = 0;
        while (cursor < source.Length)
        {
            int start = source.IndexOf(open, cursor, StringComparison.Ordinal);
            if (start < 0) break;
            int contentStart = start + open.Length;
            int end = source.IndexOf(close, contentStart, StringComparison.Ordinal);
            if (end < 0) break;
            string entity = TextRedaction.Trimmed(source[contentStart..end]);
            if (entity.Length is >= 2 and <= 24)
            {
                InsertBoundedUnique(entity, _keyEntities, MaxEntities);
            }
            cursor = end + close.Length;
        }
    }

    private void EvictAndCompactLocked()
    {
        var evicted = new List<SessionMemoryTurn>();
        while (_recentTurns.Count > RecentWindowLimit || (_recentTurns.Count > 2 && RecentCharCountLocked() > MaxRecentChars))
        {
            evicted.Add(_recentTurns[0]);
            _recentTurns.RemoveAt(0);
        }
        if (evicted.Count == 0)
        {
            return;
        }
        _pendingSemanticTurns.AddRange(evicted);
        if (_pendingSemanticTurns.Count > 12)
        {
            _pendingSemanticTurns.RemoveRange(0, _pendingSemanticTurns.Count - 12);
        }
        CompressedSynopsis = DeterministicCoalesce(CompressedSynopsis, evicted);
        _digestRevision++;
    }

    private int RecentCharCountLocked()
    {
        int total = 0;
        for (int i = 0; i < _recentTurns.Count; i++)
        {
            var t = _recentTurns[i];
            total += t.Goal.Length + t.Outcome.Length + t.AppName.Length + 16;
        }
        return total;
    }

    private static void InsertBoundedUnique(string item, List<string> list, int limit)
    {
        string clean = TextRedaction.Trimmed(item);
        if (clean.Length == 0) return;
        list.RemoveAll(existing => string.Equals(existing, clean, StringComparison.OrdinalIgnoreCase));
        list.Add(clean);
        if (list.Count > limit)
        {
            list.RemoveRange(0, list.Count - limit);
        }
    }

    private static string CompactOutcome(string raw, RunState state)
    {
        string s = TextRedaction.Trimmed(TextRedaction.Compact(TextRedaction.Redact(raw), 120));
        if (s.Length == 0 || s is "WebRTC 会话已结束。" or "已按新指令调整。")
        {
            return string.Empty;
        }
        int maxLen = state is RunState.Question or RunState.Completed ? 56 : 36;
        return s.Length <= maxLen ? s : TextRedaction.TruncateCharacters(s, maxLen) + "…";
    }

    private static string NormalizeForEq(string value) =>
        new(value.Where(c => !char.IsWhiteSpace(c) && !char.IsPunctuation(c)).ToArray());

    private static bool IsUnfinishedClause(string text)
    {
        string trimmed = TextRedaction.Trimmed(text).TrimEnd('，', ',', '、', '…');
        return trimmed.EndsWith("帮我", StringComparison.Ordinal)
            || trimmed.EndsWith("把", StringComparison.Ordinal)
            || trimmed.EndsWith("将", StringComparison.Ordinal)
            || trimmed.EndsWith("给我", StringComparison.Ordinal)
            || trimmed.EndsWith("然后", StringComparison.Ordinal);
    }

    private static string StateLabel(RunState state) => state switch
    {
        RunState.Running => "进行中",
        RunState.Completed => "已完成",
        RunState.Stopped => "已停止",
        RunState.Failed => "失败",
        RunState.Question => "待确认",
        _ => state.ToString(),
    };
}
