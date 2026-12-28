using AirCue.Core.Domain;
using AirCue.Core.Interop;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Engine;

/// <summary>
/// Loop-progress, stagnation, repeat-click, ping-pong, phase-boundary lock, and L1-to-L2 model
/// escalation/fallback guard faithfully ported from macOS <c>ProgressGuard</c> in
/// <c>Sources/Domain.swift</c> and planner routing in <c>Sources/Session.swift</c>.
/// </summary>
public sealed class ProgressGuard
{
    /// <summary>Maximum poll iterations allowed while waiting on a compound conditional goal.</summary>
    public const int ConditionalWaitMaxPolls = 15;

    /// <summary>Maximum wall-clock seconds allowed while waiting on a compound conditional goal.</summary>
    public const double ConditionalWaitMaxSeconds = 60.0;

    private const int MaxStagnantSpots = 6;
    private const int MaxPingPongPairs = 12;
    private const int MaxRecentBlocked = 12;
    private const int MaxConsecutiveSameRun = 12;

    private static readonly HashSet<string> RepeatableEditChords = new(StringComparer.Ordinal)
    {
        "LEFT", "RIGHT", "UP", "DOWN", "SPACE",
        "CMD+B", "CTRL+B",
        "CMD+Z", "CTRL+Z",
        "CMD+SHIFT+Z", "CTRL+SHIFT+Z", "CTRL+Y",
        "CMD+=", "CTRL+=",
        "CMD+-", "CTRL+-",
    };

    private static readonly string[] SendTerms =
    [
        "发送", "send", "提交", "发布", "回复", "submit", "publish",
        "支付", "付款", "结算", "下单", "确认订单", "pay", "checkout", "place order", "purchase",
        "确认", "confirm", "批准", "approve", "order", "购买", "buy", "转账", "transfer",
    ];

    private static readonly string[] IrreversibleCooldownTerms =
    [
        "确认", "confirm", "批准", "approve", "order", "购买", "buy", "转账", "transfer",
        "关闭", "关掉", "关上", "close", "退出", "quit",
        "删除", "删掉", "delete", "remove", "清空", "clear",
        "付款", "支付", "pay", "提交", "submit", "发送", "send", "发布", "publish",
    ];

    private static readonly string[] ToggleTerms =
    [
        "播放", "暂停", "静音", "取消静音", "play", "pause", "mute", "unmute", "toggle",
    ];

    private static readonly HashSet<string> ModifierOrderKeys = new(StringComparer.Ordinal)
    {
        "CMD", "CTRL", "ALT", "SHIFT",
    };

    private readonly object _lock = new();
    private CoreAction? _previous;
    private int? _previousPid;
    private int _same;
    private int _consecutiveSameRun;
    private int _ineffective;
    private int _actualClickCount;
    private int _blockedRepeatCount;
    private int _consecutiveBlockedRepeats;
    private int _interactionStateRevision;
    private int _currentModelStage;
    private int _progressVersion;
    private bool _phaseBoundaryPending;
    private bool _phaseBoundaryLocked;
    private ScreenPoint? _lastPoint;
    private ScreenPoint? _lastEndPoint;
    private (int Pid, long WindowId, ScreenPoint Point)? _lastEffectiveInteractionPoint;
    private bool _lastClickWasCooldownTransient;
    private bool _lastAdvanceWasNonClick;
    private (int Pid, long WindowId, ScreenPoint Point)? _lastBlockedPoint;
    private readonly List<StagnantSpot> _stagnantClicks = [];
    private readonly List<StagnantSpot> _protectedStagnantClicks = [];
    private readonly List<PingPongPair> _pingPongPairs = [];
    private readonly List<BlockedProposalEntry> _recentBlockedProposals = [];
    private readonly List<BlockedProposalEntry> _pingPongLockedPoints = [];

    /// <summary>True when the most recent ineffective click was granted a 1-shot disabled-control cooldown transition.</summary>
    public bool LastClickWasCooldownTransient
    {
        get
        {
            lock (_lock) return _lastClickWasCooldownTransient;
        }
    }

    /// <summary>Tracks bounded polling budget for compound conditional goals with dynamic elapsed-second messaging.</summary>
    public sealed class ConditionalWaitBudget
    {
        /// <summary>Maximum allowed wait polls before pausing.</summary>
        public int MaxPolls { get; init; } = ConditionalWaitMaxPolls;

        /// <summary>Maximum allowed elapsed wall-clock seconds before pausing.</summary>
        public double MaxWallSeconds { get; init; } = ConditionalWaitMaxSeconds;

        /// <summary>Number of polls recorded so far.</summary>
        public int Polls { get; private set; }

        /// <summary>Monotonic start timestamp in nanoseconds (null until first poll).</summary>
        public long? StartedUptimeNs { get; private set; }

        /// <summary>Records one conditional-wait poll and returns a dynamic timeout message if budget is exceeded.</summary>
        public string? RecordPoll(long nowUptimeNs)
        {
            StartedUptimeNs ??= nowUptimeNs;
            Polls++;
            double elapsedSeconds = ElapsedSeconds(nowUptimeNs);
            if (Polls > MaxPolls || elapsedSeconds > MaxWallSeconds)
            {
                int elapsedSec = Math.Max(1, (int)Math.Round(elapsedSeconds));
                return $"已持续等待观察 {Polls - 1} 次（约 {elapsedSec} 秒），目标条件仍未出现，已暂停等待。请告知是否继续或更换操作。";
            }
            return null;
        }

        /// <summary>Elapsed wall-clock seconds since the first recorded poll.</summary>
        public double ElapsedSeconds(long nowUptimeNs)
        {
            if (!StartedUptimeNs.HasValue || nowUptimeNs < StartedUptimeNs.Value)
            {
                return 0.0;
            }
            return (nowUptimeNs - StartedUptimeNs.Value) / 1_000_000_000.0;
        }

        /// <summary>Resets poll count and start timestamp.</summary>
        public void Reset()
        {
            Polls = 0;
            StartedUptimeNs = null;
        }
    }

    /// <summary>
    /// True when <paramref name="goal"/> expresses a compound conditional monitoring goal
    /// (e.g. "直到下载完成再打开", "如果画面变绿了就点暂停", "当出现提示时截图").
    /// </summary>
    public static bool IsCompoundConditionalGoal(string? goal)
    {
        string trimmed = TextRedaction.Trimmed(goal);
        if (trimmed.Length < 4)
        {
            return false;
        }
        if (trimmed.Contains("直到", StringComparison.Ordinal))
        {
            return true;
        }

        string[] visualStateTriggers =
        [
            "出现", "变成", "变为", "变绿", "变红", "变蓝", "变亮", "变暗", "变黑", "变白",
            "显示", "弹出", "跳出", "好了", "亮起", "消失", "完成", "结束", "出来",
            "刷出", "加载", "下载", "导出", "渲染", "编译", "安装", "到达",
            "倒计时", "进度", "画面", "屏幕", "看到",
        ];
        string[] actionTriggers =
        [
            "暂停", "点击", "点", "按", "停止", "停", "关闭", "关", "打开",
            "开", "截屏", "截图", "告诉", "提醒", "继续", "发送", "保存", "运行", "提交", "切换",
        ];

        if (trimmed.Contains("等到", StringComparison.Ordinal) || trimmed.Contains("一直等", StringComparison.Ordinal))
        {
            return true;
        }
        if (trimmed.Contains('等'))
        {
            string[] waitCompletions =
            [
                "完成后", "完后", "完再", "完就", "好了", "好后", "好再",
                "结束", "出现", "出来", "变绿", "变红", "变蓝", "变亮", "变暗", "变黑", "变白",
                "弹出", "跳出", "亮起", "消失",
                "加载完", "下载完", "导出完", "渲染完", "编译完", "运行完", "安装完",
            ];
            if (waitCompletions.Any(m => trimmed.Contains(m, StringComparison.Ordinal)))
            {
                return true;
            }
        }
        if (trimmed.Contains("的时候", StringComparison.Ordinal)
            && visualStateTriggers.Any(m => trimmed.Contains(m, StringComparison.Ordinal)))
        {
            return true;
        }
        if (trimmed.Contains('当')
            && visualStateTriggers.Any(m => trimmed.Contains(m, StringComparison.Ordinal))
            && new[] { "时", "后", "再", "就" }.Any(m => trimmed.Contains(m, StringComparison.Ordinal)))
        {
            return true;
        }
        if ((trimmed.Contains("一旦", StringComparison.Ordinal) || trimmed.Contains("只要", StringComparison.Ordinal))
            && visualStateTriggers.Any(m => trimmed.Contains(m, StringComparison.Ordinal)))
        {
            return true;
        }
        if (new[] { "如果", "要是", "假如", "倘若" }.Any(m => trimmed.Contains(m, StringComparison.Ordinal))
            && visualStateTriggers.Any(m => trimmed.Contains(m, StringComparison.Ordinal))
            && (actionTriggers.Any(m => trimmed.Contains(m, StringComparison.Ordinal))
                || new[] { "就", "再", "便", "立刻", "马上", "直接" }.Any(m => trimmed.Contains(m, StringComparison.Ordinal))))
        {
            return true;
        }
        string[] completionMarkers = ["完成后", "下载完后", "加载完后", "导出完后", "渲染完后", "编译完后", "结束后", "倒计时结束"];
        if (completionMarkers.Any(m => trimmed.Contains(m, StringComparison.Ordinal))
            && actionTriggers.Any(m => trimmed.Contains(m, StringComparison.Ordinal)))
        {
            return true;
        }
        return new[] { "出现", "看到", "显示", "变成", "变为", "变绿", "变红", "变蓝", "变亮", "变暗", "变黑", "变白", "弹出", "跳出", "好了", "亮起", "消失" }
                .Any(m => trimmed.Contains(m, StringComparison.Ordinal))
            && new[] { "时", "的时候", "之后", "以后", "就", "再" }.Any(m => trimmed.Contains(m, StringComparison.Ordinal))
            && actionTriggers.Any(m => trimmed.Contains(m, StringComparison.Ordinal));
    }

    /// <summary>Count of consecutive ineffective steps since the last verified progress or escalation.</summary>
    public int Ineffective
    {
        get
        {
            lock (_lock) return _ineffective;
        }
    }

    /// <summary>Count of consecutive similar or identical proposed actions.</summary>
    public int SameActionCount
    {
        get
        {
            lock (_lock) return _same;
        }
    }

    /// <summary>Count of consecutive identical-run actions regardless of reset rules.</summary>
    public int ConsecutiveSameRun
    {
        get
        {
            lock (_lock) return _consecutiveSameRun;
        }
    }

    /// <summary>Total physical/synthetic clicks dispatched during the current goal.</summary>
    public int ActualClickCount
    {
        get
        {
            lock (_lock) return _actualClickCount;
        }
    }

    /// <summary>Total blocked stagnant repeat clicks.</summary>
    public int BlockedRepeatCount
    {
        get
        {
            lock (_lock) return _blockedRepeatCount;
        }
    }

    /// <summary>Consecutive blocked repeat proposals on the same spot.</summary>
    public int ConsecutiveBlockedRepeats
    {
        get
        {
            lock (_lock) return _consecutiveBlockedRepeats;
        }
    }

    /// <summary>Monotonic revision incremented on substantive state changes.</summary>
    public int InteractionStateRevision
    {
        get
        {
            lock (_lock) return _interactionStateRevision;
        }
    }

    /// <summary>Current planner escalation stage (0 = L1 fast operator, 1+ = L2 escalated model).</summary>
    public int CurrentModelStage
    {
        get
        {
            lock (_lock) return _currentModelStage;
        }
    }

    /// <summary>Monotonic counter incremented whenever a major phase boundary occurs.</summary>
    public int ProgressVersion
    {
        get
        {
            lock (_lock) return _progressVersion;
        }
    }

    /// <summary>True if a major phase boundary was observed and has not yet been consumed by routing.</summary>
    public bool PhaseBoundaryPending
    {
        get
        {
            lock (_lock) return _phaseBoundaryPending;
        }
    }

    /// <summary>True when fallback from L2 back to L1 is locked until explicitly released or cleared.</summary>
    public bool IsPhaseBoundaryLocked
    {
        get
        {
            lock (_lock) return _phaseBoundaryLocked;
        }
    }

    /// <summary>Locks or unlocks phase-boundary fallback (preventing premature L2-to-L1 oscillation).</summary>
    public void SetPhaseBoundaryLock(bool locked)
    {
        lock (_lock)
        {
            _phaseBoundaryLocked = locked;
        }
    }

    /// <summary>
    /// Updates planner stage after a confirmed escalation or fallback and refreshes the per-model
    /// ineffective budget while keeping window-scoped stagnant-spot and ping-pong locks intact.
    /// </summary>
    public void ResetForModelEscalation(int? newModelStage = null)
    {
        lock (_lock)
        {
            if (newModelStage.HasValue && newModelStage.Value >= 0)
            {
                _currentModelStage = newModelStage.Value;
            }
            _ineffective = 0;
            _same = 0;
            _consecutiveSameRun = 0;
            _consecutiveBlockedRepeats = 0;
            _lastBlockedPoint = null;
            _lastClickWasCooldownTransient = false;
        }
    }

    /// <summary>
    /// Records whether the transition between <paramref name="before"/> and <paramref name="after"/>
    /// crossed a major phase boundary (PID/window switch or window/title/controls/content change).
    /// </summary>
    public bool RecordPhaseBoundary(Observation before, Observation after, ActionFeedbackEvidence evidence)
    {
        ArgumentNullException.ThrowIfNull(before);
        ArgumentNullException.ThrowIfNull(after);
        bool major = before.ProcessId != after.ProcessId
            || before.WindowId != after.WindowId
            || evidence is ActionFeedbackEvidence.Window
                or ActionFeedbackEvidence.Title
                or ActionFeedbackEvidence.Controls
                or ActionFeedbackEvidence.Content;
        lock (_lock)
        {
            _phaseBoundaryPending = major;
            if (major)
            {
                _progressVersion++;
            }
        }
        return major;
    }

    /// <summary>
    /// Evaluates L1-to-L2 auto-escalation and safe L2-to-L1 fallback using macOS v0.6.4 routing rules
    /// plus the Windows phase-boundary lock.
    /// </summary>
    public int EvaluateModelStage(
        int maxStage,
        bool autoEscalate,
        bool needsEvidence,
        bool needsDetail,
        int rejectedCount,
        bool practiceMode,
        bool groundingHasPlanned,
        out string reason)
    {
        int clampedMax = Math.Max(0, maxStage);
        lock (_lock)
        {
            int current = Math.Clamp(_currentModelStage, 0, clampedMax);
            bool blocked = practiceMode
                ? _ineffective >= 2
                : (_ineffective >= 1 || rejectedCount >= 1);
            bool canEscalate = autoEscalate && current < clampedMax && (needsEvidence || needsDetail || blocked);
            if (canEscalate)
            {
                reason = needsEvidence ? "site_evidence" : blocked ? "blocked" : "detail";
                _phaseBoundaryPending = false;
                return current + 1;
            }

            bool canFallback = current > 0
                && !_phaseBoundaryLocked
                && !needsDetail
                && !needsEvidence
                && (practiceMode || _phaseBoundaryPending)
                && _ineffective == 0
                && rejectedCount == 0
                && groundingHasPlanned;
            if (canFallback)
            {
                reason = "progress";
                _phaseBoundaryPending = false;
                return 0;
            }

            reason = "stay";
            bool blockedOnlyByLock = current > 0
                && _phaseBoundaryLocked
                && !needsDetail
                && !needsEvidence
                && _phaseBoundaryPending
                && _ineffective == 0
                && rejectedCount == 0;
            if (!blockedOnlyByLock)
            {
                _phaseBoundaryPending = false;
            }
            return current;
        }
    }

    /// <summary>Builds an immutable telemetry snapshot of the current progress state.</summary>
    public ProgressState Snapshot(
        ProgressPhase phase,
        int step,
        Observation? frame = null,
        string? lastError = null,
        long updatedUptimeNs = 0)
    {
        lock (_lock)
        {
            string? deadZones = frame is not null ? DeadZoneSummaryLocked(frame, CoordinateSpace.Norm1000) : null;
            return new ProgressState(
                Phase: phase,
                Step: step,
                IneffectiveCount: _ineffective,
                SameActionCount: _same,
                ConsecutiveSameRun: _consecutiveSameRun,
                ActualClickCount: _actualClickCount,
                BlockedRepeatCount: _blockedRepeatCount,
                ConsecutiveBlockedRepeats: _consecutiveBlockedRepeats,
                InteractionStateRevision: _interactionStateRevision,
                DeadZoneSummary: deadZones,
                LastError: lastError,
                UpdatedUptimeNs: updatedUptimeNs);
        }
    }

    /// <summary>Returns the number of actual clicks already dispatched near <paramref name="point"/>.</summary>
    public int ActualClicksNear(ScreenPoint point, Observation frame)
    {
        ArgumentNullException.ThrowIfNull(frame);
        lock (_lock)
        {
            var prot = _protectedStagnantClicks.FirstOrDefault(s => MatchesSpot(s, point, frame));
            if (prot is not null)
            {
                return prot.ActualClicks;
            }
            return _stagnantClicks.FirstOrDefault(s => MatchesSpot(s, point, frame))?.ActualClicks ?? 1;
        }
    }

    /// <summary>True if <paramref name="action"/> targets a locked A&lt;-&gt;B ping-pong point.</summary>
    public bool IsBlockedPingPong(CoreAction action, Observation frame)
    {
        ArgumentNullException.ThrowIfNull(action);
        ArgumentNullException.ThrowIfNull(frame);
        if (action.Kind is not (ActionKind.Click or ActionKind.ClickElement))
        {
            return false;
        }
        ScreenPoint? pt = TryResolveTarget(action, frame);
        if (pt is not ScreenPoint point)
        {
            return false;
        }
        lock (_lock)
        {
            return IsBlockedPingPongLocked(point, frame);
        }
    }

    /// <summary>
    /// True when <paramref name="action"/> repeats a previously ineffective click without a
    /// qualifying substantive state change on a distinct target.
    /// Protected high-risk/send/delete/toggle spots NEVER auto-release and NEVER evict.
    /// </summary>
    public bool UselessRepeat(CoreAction action, Observation frame, AccessibilityItem? currentHit = null)
    {
        ArgumentNullException.ThrowIfNull(action);
        ArgumentNullException.ThrowIfNull(frame);
        if (action.Kind is not (ActionKind.Click or ActionKind.ClickElement))
        {
            return false;
        }
        ScreenPoint? pt = TryResolveTarget(action, frame);
        if (pt is not ScreenPoint point)
        {
            return false;
        }

        lock (_lock)
        {
            if (_protectedStagnantClicks.Any(s => MatchesSpot(s, point, frame)))
            {
                return true;
            }

            var spot = _stagnantClicks.FirstOrDefault(s => MatchesSpot(s, point, frame));
            if (spot is null)
            {
                return false;
            }

            string currentRole = currentHit?.CanonicalRoleName ?? spot.Role;
            string currentLabel = currentHit?.Label ?? spot.Label;
            bool isProtectedNow = spot.IsHighRiskOrToggle
                || spot.RiskLevel == RiskLevel.High
                || IsDeleteOrSendingClick(action, frame, currentLabel)
                || IsToggleOrProtectedControl(currentRole, currentLabel);
            if (isProtectedNow || IsBlockedPingPongLocked(point, frame))
            {
                return true;
            }

            if (_lastAdvanceWasNonClick && spot.FailedAfterNonClickContextCount >= 2)
            {
                return true;
            }

            if (_interactionStateRevision > spot.RecordedStateRevision)
            {
                if (_lastEffectiveInteractionPoint is { } lastEff
                    && lastEff.Pid == frame.ProcessId
                    && lastEff.WindowId == frame.WindowId)
                {
                    bool repeatsPingPong = _pingPongPairs.Any(pair =>
                        pair.Pid == frame.ProcessId
                        && pair.WindowId == frame.WindowId
                        && pair.TriggerPoint.DistanceTo(lastEff.Point) < 24.0
                        && pair.StagnantPoint.DistanceTo(point) < 15.0);
                    if (repeatsPingPong)
                    {
                        return true;
                    }
                }
                return false;
            }

            return true;
        }
    }

    /// <summary>Records an intercepted stagnant repeat click and returns the escalation verdict.</summary>
    public BlockedRepeatVerdict RecordBlockedRepeat(
        CoreAction action,
        Observation frame,
        AccessibilityItem? currentHit = null,
        int maxConsecutiveLimit = 3)
    {
        ArgumentNullException.ThrowIfNull(action);
        ArgumentNullException.ThrowIfNull(frame);
        _ = currentHit;
        ScreenPoint pt = TryResolveTarget(action, frame) ?? frame.Bounds.Center;

        lock (_lock)
        {
            _blockedRepeatCount++;
            bool sameAsLastBlocked = _lastBlockedPoint is { } last
                && last.Pid == frame.ProcessId
                && last.WindowId == frame.WindowId
                && last.Point.DistanceTo(pt) < 15.0;
            _consecutiveBlockedRepeats = sameAsLastBlocked ? _consecutiveBlockedRepeats + 1 : 1;
            _lastBlockedPoint = (frame.ProcessId, frame.WindowId, pt);

            int clicksAtSpot = ActualClicksNearLocked(pt, frame);
            _recentBlockedProposals.Add(new BlockedProposalEntry(frame.ProcessId, frame.WindowId, pt));
            if (_recentBlockedProposals.Count > MaxRecentBlocked)
            {
                _recentBlockedProposals.RemoveRange(0, _recentBlockedProposals.Count - MaxRecentBlocked);
            }

            if (_lastEffectiveInteractionPoint is { } lastEff
                && lastEff.Pid == frame.ProcessId
                && lastEff.WindowId == frame.WindowId)
            {
                bool matchesPair = _pingPongPairs.Any(pair =>
                    pair.Pid == frame.ProcessId
                    && pair.WindowId == frame.WindowId
                    && pair.TriggerPoint.DistanceTo(lastEff.Point) < 24.0
                    && pair.StagnantPoint.DistanceTo(pt) < 15.0);
                if (matchesPair)
                {
                    if (!_pingPongLockedPoints.Any(p =>
                            p.Pid == frame.ProcessId
                            && p.WindowId == frame.WindowId
                            && p.Point.DistanceTo(pt) < 15.0))
                    {
                        _pingPongLockedPoints.Add(new BlockedProposalEntry(frame.ProcessId, frame.WindowId, pt));
                    }

                    var kind = _consecutiveBlockedRepeats >= maxConsecutiveLimit
                        ? BlockedRepeatVerdictKind.Exhausted
                        : BlockedRepeatVerdictKind.PingPongDetected;
                    return new BlockedRepeatVerdict(kind, clicksAtSpot, _consecutiveBlockedRepeats);
                }
            }

            if (_consecutiveBlockedRepeats >= maxConsecutiveLimit)
            {
                return new BlockedRepeatVerdict(BlockedRepeatVerdictKind.Exhausted, clicksAtSpot, _consecutiveBlockedRepeats);
            }

            return new BlockedRepeatVerdict(
                _consecutiveBlockedRepeats == 1
                    ? BlockedRepeatVerdictKind.FirstIntercept
                    : BlockedRepeatVerdictKind.RepeatedIntercept,
                clicksAtSpot,
                _consecutiveBlockedRepeats);
        }
    }

    /// <summary>Resets consecutive blocked-repeat tracking when an action actually executes.</summary>
    public void ResetConsecutiveBlockedRepeats()
    {
        lock (_lock)
        {
            _consecutiveBlockedRepeats = 0;
            _lastBlockedPoint = null;
            _lastClickWasCooldownTransient = false;
        }
    }

    /// <summary>Builds a localized dead-zone summary for planner prompts.</summary>
    public string? DeadZoneSummary(Observation frame, CoordinateSpace coordinateSpace = CoordinateSpace.Norm1000)
    {
        ArgumentNullException.ThrowIfNull(frame);
        lock (_lock)
        {
            return DeadZoneSummaryLocked(frame, coordinateSpace);
        }
    }

    /// <summary>
    /// Validates repetition limits before dispatching <paramref name="action"/>.
    /// Throws <see cref="DiveError"/> if duplicate-input, duplicate-delete, or loop thresholds are hit.
    /// </summary>
    public void BeforeAction(CoreAction action, Observation frame)
    {
        ArgumentNullException.ThrowIfNull(action);
        ArgumentNullException.ThrowIfNull(frame);
        ScreenPoint? p = frame.ResolveTarget(action);
        ScreenPoint? endP = action.EndPoint?.ToGlobal(frame.Bounds);

        lock (_lock)
        {
            bool near = p is ScreenPoint np && _lastPoint is ScreenPoint lp && lp.DistanceTo(np) < 8.0;
            bool nearEnd = endP is ScreenPoint nep && _lastEndPoint is ScreenPoint lep && lep.DistanceTo(nep) < 8.0;
            bool isClick = action.Kind is ActionKind.Click or ActionKind.ClickElement;
            bool repeatClick = near && isClick && _previous is not null && _previous.Kind is ActionKind.Click or ActionKind.ClickElement;
            bool repeatDrag = IsRepeatDrag(action, _previous, frame.Bounds, near, nearEnd);

            if (_previousPid == frame.ProcessId && (Equals(action, _previous) || repeatClick || repeatDrag))
            {
                _same++;
                _consecutiveSameRun++;
            }
            else
            {
                _same = 1;
                _consecutiveSameRun = 1;
            }

            int repeatLimit = (action.Kind == ActionKind.Scroll || IsRepeatableEditShortcut(action)) ? 10 : 4;
            string targetLabel = HitLabel(action, frame);
            bool isItemDelete = DestructiveGuard.IsItemDeleteAction(action, frame.Accessibility.FocusedCanonicalRole, targetLabel);
            bool isReturnKey = action.Keys?.Any(k => IsReturnToken(k)) == true;

            if (_same >= repeatLimit
                || _consecutiveSameRun > MaxConsecutiveSameRun
                || (_same >= 2 && (action.Kind == ActionKind.Text || isReturnKey || isItemDelete)))
            {
                throw new DiveError(isItemDelete
                    ? "检测到重复删除操作，已停下，避免连续误删。"
                    : "检测到重复操作，已停下，避免重复输入或发送。");
            }

            _previous = action;
            _lastPoint = p;
            _lastEndPoint = endP;
            _previousPid = frame.ProcessId;
        }
    }

    /// <summary>Updates loop counters from a shell command exit code.</summary>
    public bool RecordShell(int exitCode)
    {
        bool succeeded = exitCode == 0;
        lock (_lock)
        {
            if (succeeded)
            {
                _stagnantClicks.Clear();
                _pingPongLockedPoints.Clear();
                _ineffective = 0;
                _consecutiveBlockedRepeats = 0;
                _lastBlockedPoint = null;
                _lastEffectiveInteractionPoint = null;
                _lastAdvanceWasNonClick = true;
                _interactionStateRevision++;
            }
            else
            {
                _ineffective++;
                if (_ineffective >= 5)
                {
                    throw new DiveError("连续多次命令执行失败，已暂停。请检查命令或环境。");
                }
            }
        }
        return succeeded;
    }

    /// <summary>
    /// Applies verified post-action <see cref="ActionFeedbackResult"/> to stagnation, dead-zone,
    /// and escalation counters. Throws <see cref="DiveError"/> when stagnation limits are exceeded.
    /// </summary>
    public bool Accept(
        ActionFeedbackResult feedback,
        Observation before,
        CoreAction action,
        int? shellExitCode = null,
        RiskLevel riskLevel = RiskLevel.Low,
        string targetRole = "",
        string targetLabel = "",
        ScreenRect? hitFrame = null,
        bool isWindowControlHit = false,
        bool axTargetDisabled = false,
        bool isWindowChrome = false)
    {
        ArgumentNullException.ThrowIfNull(feedback);
        ArgumentNullException.ThrowIfNull(before);
        ArgumentNullException.ThrowIfNull(action);
        bool changed = (action.Kind == ActionKind.Shell && shellExitCode.HasValue)
            ? shellExitCode.Value == 0
            : feedback.Changed;
        return RecordOutcome(before, action, changed, feedback.Evidence, riskLevel, targetRole, targetLabel, hitFrame, isWindowControlHit, axTargetDisabled, isWindowChrome, clickLimitFive: true);
    }

    /// <summary>
    /// Direct observation-diff fallback mirroring macOS <c>ProgressGuard.observed(...)</c>.
    /// </summary>
    public bool AcceptObserved(
        Observation before,
        Observation after,
        CoreAction action,
        int? shellExitCode = null,
        RiskLevel riskLevel = RiskLevel.Low,
        string targetRole = "",
        string targetLabel = "",
        ScreenRect? hitFrame = null,
        bool isWindowControlHit = false,
        bool axTargetDisabled = false,
        bool isWindowChrome = false)
    {
        ArgumentNullException.ThrowIfNull(before);
        ArgumentNullException.ThrowIfNull(after);
        ArgumentNullException.ThrowIfNull(action);

        bool changed;
        if (action.Kind == ActionKind.Shell && shellExitCode.HasValue)
        {
            changed = shellExitCode.Value == 0;
        }
        else
        {
            changed = before.ProcessId != after.ProcessId
                || before.WindowId != after.WindowId
                || before.Accessibility.FocusedRole != after.Accessibility.FocusedRole
                || before.Accessibility.FocusedFrame != after.Accessibility.FocusedFrame
                || before.Accessibility.WindowTitle != after.Accessibility.WindowTitle;

            if (!changed && (before.LimitedSharing || after.LimitedSharing))
            {
                changed = !LabelsEqual(before.Accessibility.Items, after.Accessibility.Items);
            }
            else if (!changed
                     && TryResolveTarget(action, before) is ScreenPoint target
                     && action.Kind is ActionKind.Click or ActionKind.ClickElement or ActionKind.Scroll)
            {
                var p = before.Picture.Patch(target, before.Bounds);
                var n = after.Picture.Patch(target, after.Bounds);
                double total = CoreFfiClient.Delta(before.Picture.SampleLuma, after.Picture.SampleLuma);
                changed = !PictureFrame.SamePatch(p, n, strict: false)
                    || (total < 0.055 && total > 0.00012)
                    || !LabelsEqual(before.Accessibility.Items, after.Accessibility.Items);
            }
            else if (!changed)
            {
                changed = CoreFfiClient.Delta(before.Picture.SampleLuma, after.Picture.SampleLuma) > 0.00012;
            }
        }

        return RecordOutcome(before, action, changed, evidence: null, riskLevel, targetRole, targetLabel, hitFrame, isWindowControlHit, axTargetDisabled, isWindowChrome, clickLimitFive: false);
    }

    /// <summary>Resets all guard state for a brand-new goal execution.</summary>
    public void Reset()
    {
        lock (_lock)
        {
            _previous = null;
            _previousPid = null;
            _same = 0;
            _consecutiveSameRun = 0;
            _ineffective = 0;
            _actualClickCount = 0;
            _blockedRepeatCount = 0;
            _consecutiveBlockedRepeats = 0;
            _interactionStateRevision = 0;
            _currentModelStage = 0;
            _progressVersion = 0;
            _phaseBoundaryPending = false;
            _phaseBoundaryLocked = false;
            _lastPoint = null;
            _lastEndPoint = null;
            _lastEffectiveInteractionPoint = null;
            _lastClickWasCooldownTransient = false;
            _lastAdvanceWasNonClick = false;
            _lastBlockedPoint = null;
            _stagnantClicks.Clear();
            _protectedStagnantClicks.Clear();
            _pingPongPairs.Clear();
            _recentBlockedProposals.Clear();
            _pingPongLockedPoints.Clear();
        }
    }

    private bool RecordOutcome(
        Observation before,
        CoreAction action,
        bool changed,
        ActionFeedbackEvidence? evidence,
        RiskLevel riskLevel,
        string targetRole,
        string targetLabel,
        ScreenRect? hitFrame,
        bool isWindowControlHit,
        bool axTargetDisabled,
        bool isWindowChrome,
        bool clickLimitFive)
    {
        lock (_lock)
        {
            if (action.HasEffect)
            {
                _consecutiveBlockedRepeats = 0;
                _lastBlockedPoint = null;
                bool cooldownTransientMiss = false;
                bool isClick = action.Kind is ActionKind.Click or ActionKind.ClickElement;
                if (isClick)
                {
                    _actualClickCount++;
                }

                if (isClick && TryResolveTarget(action, before) is ScreenPoint point)
                {
                    if (changed)
                    {
                        _lastClickWasCooldownTransient = false;
                        ReleaseStagnantClicksLocked(point, before);
                        RecordSubstantiveStateAdvanceLocked(action, before, point, evidence, isWindowControlHit);
                    }
                    else
                    {
                        string resolvedRole = HitRole(action, before, targetRole);
                        string resolvedLabel = HitLabel(action, before, targetLabel);
                        bool resolvedWindowChrome = isWindowChrome
                            || isWindowControlHit
                            || before.Accessibility.Items.Any(i => i.WindowControl && i.Frame.Contains(point));
                        bool isHighRiskOrProtected = riskLevel == RiskLevel.High
                            || IsDeleteOrSendingClick(action, before, resolvedLabel)
                            || IsIrreversibleCooldownTerm(resolvedLabel)
                            || IsToggleOrProtectedControl(resolvedRole, resolvedLabel)
                            || resolvedWindowChrome;

                        // Strictly 1-shot axTargetDisabled cooldown transition for Click/ClickElement ONLY.
                        // Never applies to Key chords, Drag, Stroke, Text, Shell, Follow, or irreversible/high-risk controls.
                        if (!isHighRiskOrProtected && !_lastClickWasCooldownTransient && axTargetDisabled)
                        {
                            _lastClickWasCooldownTransient = true;
                            cooldownTransientMiss = true;
                        }
                        else
                        {
                            _lastClickWasCooldownTransient = false;
                            RecordStagnantClickLocked(point, before, action, riskLevel, targetRole, targetLabel, hitFrame);
                        }
                    }
                }
                else
                {
                    _lastClickWasCooldownTransient = false;
                    if (changed)
                    {
                        RecordSubstantiveStateAdvanceLocked(action, before, point: null, evidence, isWindowControlHit: false);
                    }
                }

                bool resetSameForClick = isClick
                    && (evidence is null
                        || evidence.Value is ActionFeedbackEvidence.Output
                            or ActionFeedbackEvidence.Content
                            or ActionFeedbackEvidence.Viewport
                            or ActionFeedbackEvidence.Editor
                            or ActionFeedbackEvidence.Title)
                    && !IsDeleteOrSendingClick(action, before, targetLabel);
                if (changed && (action.Kind is ActionKind.Scroll or ActionKind.Stroke || IsRepeatableEditShortcut(action) || resetSameForClick))
                {
                    _same = 0;
                }

                if (!cooldownTransientMiss)
                {
                    _ineffective = changed ? 0 : _ineffective + 1;
                }
                int stagnantLimit = action.Kind switch
                {
                    ActionKind.Scroll or ActionKind.Drag or ActionKind.Stroke or ActionKind.Follow or ActionKind.Key or ActionKind.Shell => 5,
                    ActionKind.Click or ActionKind.ClickElement => clickLimitFive ? 5 : 3,
                    _ => 3,
                };
                if (_ineffective >= stagnantLimit)
                {
                    throw new DiveError("连续多步没有可见变化，已暂停。请检查当前窗口。");
                }
            }
            else if (action.Kind is ActionKind.Wait or ActionKind.Inspect)
            {
                if (changed)
                {
                    _same = 0;
                    _ineffective = 0;
                }
                else
                {
                    _ineffective++;
                    if (_ineffective >= 3)
                    {
                        throw new DiveError("连续三步没有可见变化，已暂停。请检查当前窗口。");
                    }
                }
            }
        }
        return changed;
    }

    private string? DeadZoneSummaryLocked(Observation frame, CoordinateSpace coordinateSpace)
    {
        var matches = new List<StagnantSpot>();
        foreach (var spot in _protectedStagnantClicks)
        {
            if (spot.Pid == frame.ProcessId && spot.WindowId == frame.WindowId)
            {
                matches.Add(spot);
            }
        }
        foreach (var spot in _stagnantClicks)
        {
            if (spot.Pid != frame.ProcessId || spot.WindowId != frame.WindowId)
            {
                continue;
            }
            bool locked = spot.RecordedStateRevision >= _interactionStateRevision
                || (_lastAdvanceWasNonClick && spot.FailedAfterNonClickContextCount >= 2)
                || _pingPongLockedPoints.Any(p =>
                    p.Pid == spot.Pid && p.WindowId == spot.WindowId && p.Point.DistanceTo(spot.Point) < 15.0);
            if (locked)
            {
                matches.Add(spot);
            }
        }

        if (matches.Count == 0)
        {
            return null;
        }

        int pw = frame.Picture.Width;
        int ph = frame.Picture.Height;
        bool usePixels = coordinateSpace == CoordinateSpace.ImagePixels && pw > 0 && ph > 0;
        int start = Math.Max(0, matches.Count - MaxStagnantSpots);
        var formatted = new List<string>(matches.Count - start);
        for (int i = start; i < matches.Count; i++)
        {
            var spot = matches[i];
            if (usePixels)
            {
                int px = (int)Math.Round(spot.Unit.X / 1000.0 * pw, MidpointRounding.AwayFromZero);
                int py = (int)Math.Round(spot.Unit.Y / 1000.0 * ph, MidpointRounding.AwayFromZero);
                formatted.Add($"({px},{py})");
            }
            else
            {
                formatted.Add($"({spot.Unit.X},{spot.Unit.Y})");
            }
        }
        return $"【无效落点禁区】本窗口以下坐标在当前状态下已验证点击未生效，严禁重复点击：{string.Join('、', formatted)}";
    }

    private void RecordStagnantClickLocked(
        ScreenPoint point,
        Observation frame,
        CoreAction action,
        RiskLevel riskLevel,
        string targetRole,
        string targetLabel,
        ScreenRect? hitFrame)
    {
        string resolvedRole = HitRole(action, frame, targetRole);
        string resolvedLabel = HitLabel(action, frame, targetLabel);
        ScreenRect? resolvedFrame = hitFrame ?? FindHitFrame(action, frame, point);
        bool highRiskOrToggle = riskLevel == RiskLevel.High
            || IsDeleteOrSendingClick(action, frame, resolvedLabel)
            || IsToggleOrProtectedControl(resolvedRole, resolvedLabel);

        ScreenPoint? triggerPt = null;
        if (_lastEffectiveInteractionPoint is { } lastEff
            && lastEff.Pid == frame.ProcessId
            && lastEff.WindowId == frame.WindowId
            && lastEff.Point.DistanceTo(point) >= 24.0)
        {
            triggerPt = lastEff.Point;
            bool exists = _pingPongPairs.Any(pair =>
                pair.Pid == frame.ProcessId
                && pair.WindowId == frame.WindowId
                && pair.TriggerPoint.DistanceTo(triggerPt.Value) < 24.0
                && pair.StagnantPoint.DistanceTo(point) < 15.0);
            if (!exists)
            {
                _pingPongPairs.Add(new PingPongPair(frame.ProcessId, frame.WindowId, triggerPt.Value, point));
                if (_pingPongPairs.Count > MaxPingPongPairs)
                {
                    _pingPongPairs.RemoveRange(0, _pingPongPairs.Count - MaxPingPongPairs);
                }
            }
        }

        if (highRiskOrToggle)
        {
            int idx = _protectedStagnantClicks.FindIndex(s => MatchesSpot(s, point, frame));
            if (idx >= 0)
            {
                var prev = _protectedStagnantClicks[idx];
                _protectedStagnantClicks[idx] = prev with
                {
                    HitFrame = prev.HitFrame ?? resolvedFrame,
                    RiskLevel = RiskLevel.High,
                    IsHighRiskOrToggle = true,
                    Role = string.IsNullOrEmpty(resolvedRole) ? prev.Role : resolvedRole,
                    Label = string.IsNullOrEmpty(resolvedLabel) ? prev.Label : resolvedLabel,
                    RecordedStateRevision = _interactionStateRevision,
                    TriggerPoint = triggerPt ?? prev.TriggerPoint,
                    ActualClicks = prev.ActualClicks + 1,
                };
            }
            else
            {
                _protectedStagnantClicks.Add(new StagnantSpot(
                    frame.ProcessId,
                    frame.WindowId,
                    point,
                    UnitPoint.FromGlobal(point, frame.Bounds),
                    resolvedFrame,
                    riskLevel,
                    IsHighRiskOrToggle: true,
                    resolvedRole,
                    resolvedLabel,
                    _interactionStateRevision,
                    triggerPt,
                    ActualClicks: 1,
                    FailedAfterNonClickContextCount: 0));
            }
            return;
        }

        int existingIdx = _stagnantClicks.FindIndex(s =>
            s.Pid == frame.ProcessId && s.WindowId == frame.WindowId && s.Point.DistanceTo(point) < 15.0);
        if (existingIdx >= 0)
        {
            var prev = _stagnantClicks[existingIdx];
            _stagnantClicks[existingIdx] = prev with
            {
                HitFrame = prev.HitFrame ?? resolvedFrame,
                RiskLevel = riskLevel,
                Role = string.IsNullOrEmpty(resolvedRole) ? prev.Role : resolvedRole,
                Label = string.IsNullOrEmpty(resolvedLabel) ? prev.Label : resolvedLabel,
                RecordedStateRevision = _interactionStateRevision,
                TriggerPoint = triggerPt ?? prev.TriggerPoint,
                ActualClicks = prev.ActualClicks + 1,
                FailedAfterNonClickContextCount = prev.FailedAfterNonClickContextCount + (_lastAdvanceWasNonClick ? 1 : 0),
            };
            return;
        }

        _stagnantClicks.Add(new StagnantSpot(
            frame.ProcessId,
            frame.WindowId,
            point,
            UnitPoint.FromGlobal(point, frame.Bounds),
            resolvedFrame,
            riskLevel,
            IsHighRiskOrToggle: false,
            resolvedRole,
            resolvedLabel,
            _interactionStateRevision,
            triggerPt,
            ActualClicks: 1,
            FailedAfterNonClickContextCount: _lastAdvanceWasNonClick ? 1 : 0));

        if (_stagnantClicks.Count > MaxStagnantSpots)
        {
            int supersededIdx = _stagnantClicks.FindIndex(s => s.RecordedStateRevision < _interactionStateRevision);
            if (supersededIdx >= 0)
            {
                _stagnantClicks.RemoveAt(supersededIdx);
            }
            if (_stagnantClicks.Count > MaxStagnantSpots)
            {
                _stagnantClicks.RemoveRange(0, _stagnantClicks.Count - MaxStagnantSpots);
            }
        }
    }

    private void ReleaseStagnantClicksLocked(ScreenPoint point, Observation frame)
    {
        _stagnantClicks.RemoveAll(s =>
            s.Pid == frame.ProcessId && s.WindowId == frame.WindowId && s.Point.DistanceTo(point) < 15.0);
        _protectedStagnantClicks.RemoveAll(s => MatchesSpot(s, point, frame));
        _pingPongLockedPoints.RemoveAll(p =>
            p.Pid == frame.ProcessId && p.WindowId == frame.WindowId && p.Point.DistanceTo(point) < 15.0);
    }

    private void RecordSubstantiveStateAdvanceLocked(
        CoreAction action,
        Observation before,
        ScreenPoint? point,
        ActionFeedbackEvidence? evidence,
        bool isWindowControlHit)
    {
        if (!action.HasEffect || action.Kind == ActionKind.Scroll)
        {
            return;
        }
        if (evidence is ActionFeedbackEvidence.Background or ActionFeedbackEvidence.Loading or ActionFeedbackEvidence.Unchanged)
        {
            return;
        }

        if (point is ScreenPoint pt && action.Kind is ActionKind.Click or ActionKind.ClickElement)
        {
            bool isChrome = isWindowControlHit || before.Accessibility.Items.Any(i => i.WindowControl && i.Frame.Contains(pt));
            if (isChrome)
            {
                return;
            }
            bool strongEvidence = evidence is null
                || evidence.Value is ActionFeedbackEvidence.Focus
                    or ActionFeedbackEvidence.FocusReady
                    or ActionFeedbackEvidence.Editor
                    or ActionFeedbackEvidence.Target
                    or ActionFeedbackEvidence.Content
                    or ActionFeedbackEvidence.Controls
                    or ActionFeedbackEvidence.Window
                    or ActionFeedbackEvidence.Title
                    or ActionFeedbackEvidence.Output;
            if (!strongEvidence)
            {
                return;
            }

            bool distinctFromStagnant = _stagnantClicks.All(s =>
                s.Pid != before.ProcessId || s.WindowId != before.WindowId || s.Point.DistanceTo(pt) >= 24.0);
            if (distinctFromStagnant)
            {
                _lastEffectiveInteractionPoint = (before.ProcessId, before.WindowId, pt);
                _lastAdvanceWasNonClick = false;
                _interactionStateRevision++;
            }
            return;
        }

        if (action.Kind is ActionKind.Text or ActionKind.Drag or ActionKind.Stroke or ActionKind.Key or ActionKind.Search or ActionKind.Activate or ActionKind.Shell)
        {
            if (evidence == ActionFeedbackEvidence.Screen && action.Kind is ActionKind.Key or ActionKind.Drag or ActionKind.Stroke)
            {
                if (action.Kind == ActionKind.Key && !TextInputGate.IsEditableFocus(before))
                {
                    return;
                }
                if (action.Kind is ActionKind.Drag or ActionKind.Stroke)
                {
                    return;
                }
            }
            _lastEffectiveInteractionPoint = null;
            _lastAdvanceWasNonClick = true;
            _interactionStateRevision++;
        }
    }

    private int ActualClicksNearLocked(ScreenPoint point, Observation frame)
    {
        var prot = _protectedStagnantClicks.FirstOrDefault(s => MatchesSpot(s, point, frame));
        if (prot is not null)
        {
            return prot.ActualClicks;
        }
        return _stagnantClicks.FirstOrDefault(s => MatchesSpot(s, point, frame))?.ActualClicks ?? 1;
    }

    private bool IsBlockedPingPongLocked(ScreenPoint point, Observation frame) =>
        _pingPongLockedPoints.Any(p =>
            p.Pid == frame.ProcessId && p.WindowId == frame.WindowId && p.Point.DistanceTo(point) < 15.0);

    private static bool MatchesSpot(StagnantSpot spot, ScreenPoint point, Observation frame)
    {
        if (spot.Pid != frame.ProcessId || spot.WindowId != frame.WindowId)
        {
            return false;
        }
        if (spot.Point.DistanceTo(point) < 15.0)
        {
            return true;
        }
        return (spot.IsHighRiskOrToggle || spot.RiskLevel == RiskLevel.High)
            && spot.HitFrame is { IsEmpty: false } rect
            && rect.Contains(point);
    }

    private static bool IsRepeatableEditShortcut(CoreAction action)
    {
        if (action.Kind != ActionKind.Key || action.Keys is null || action.Keys.Count == 0)
        {
            return false;
        }
        var normalized = NormalizeChordTokens(action.Keys);
        return RepeatableEditChords.Contains(string.Join('+', normalized));
    }

    internal static string[] NormalizeChordTokens(IReadOnlyList<string> keys)
    {
        var normalized = new string[keys.Count];
        for (int i = 0; i < keys.Count; i++)
        {
            string token = TextRedaction.Trimmed(keys[i]).ToUpperInvariant();
            normalized[i] = token == "FORWARD_DELETE" ? "DELETE" : token;
        }
        if (normalized.Length >= 2)
        {
            int modCount = normalized.Length - 1;
            bool allMods = !ModifierOrderKeys.Contains(normalized[^1]);
            for (int i = 0; i < modCount && allMods; i++)
            {
                if (!ModifierOrderKeys.Contains(normalized[i]))
                {
                    allMods = false;
                }
            }
            if (allMods)
            {
                Array.Sort(normalized, 0, modCount, Comparer<string>.Create((a, b) => ModRank(a).CompareTo(ModRank(b))));
            }
        }
        return normalized;
    }

    private static int ModRank(string key) => key switch
    {
        "CMD" => 0,
        "CTRL" => 1,
        "ALT" => 2,
        "SHIFT" => 3,
        _ => 4,
    };

    private static bool IsRepeatDrag(CoreAction action, CoreAction? previous, ScreenRect bounds, bool near, bool nearEnd)
    {
        if (action.Kind == ActionKind.Drag && previous?.Kind == ActionKind.Drag)
        {
            return near && nearEnd;
        }
        if (action.Kind == ActionKind.Stroke
            && previous?.Kind == ActionKind.Stroke
            && action.Points is { Count: > 0 } curPts
            && previous.Points is { Count: > 0 } prevPts
            && curPts.Count == prevPts.Count)
        {
            for (int i = 0; i < curPts.Count; i++)
            {
                if (curPts[i].ToGlobal(bounds).DistanceTo(prevPts[i].ToGlobal(bounds)) >= 8.0)
                {
                    return false;
                }
            }
            return true;
        }
        return false;
    }

    private static bool IsReturnToken(string key)
    {
        string upper = TextRedaction.Trimmed(key).ToUpperInvariant();
        return upper is "RETURN" or "ENTER";
    }

    private static ScreenPoint? TryResolveTarget(CoreAction action, Observation frame)
    {
        try
        {
            return frame.ResolveTarget(action);
        }
        catch (DiveError)
        {
            return null;
        }
    }

    private static string HitLabel(CoreAction action, Observation frame, string explicitLabel = "")
    {
        string trimmed = TextRedaction.Trimmed(explicitLabel);
        if (trimmed.Length > 0)
        {
            return trimmed;
        }
        if (action.Kind is not (ActionKind.Click or ActionKind.ClickElement))
        {
            return string.Empty;
        }
        if (action.Id is int id)
        {
            return frame.Accessibility.Items.FirstOrDefault(i => i.Id == id)?.Label ?? string.Empty;
        }
        if (TryResolveTarget(action, frame) is not ScreenPoint pt)
        {
            return string.Empty;
        }
        AccessibilityItem? best = null;
        double bestArea = double.MaxValue;
        foreach (var item in frame.Accessibility.Items)
        {
            if (!item.Frame.Contains(pt) || TextRedaction.Trimmed(item.Label).Length == 0)
            {
                continue;
            }
            double area = item.Frame.Width * item.Frame.Height;
            if (area < bestArea)
            {
                bestArea = area;
                best = item;
            }
        }
        return best?.Label ?? string.Empty;
    }

    private static string HitRole(CoreAction action, Observation frame, string explicitRole = "")
    {
        string trimmed = TextRedaction.Trimmed(explicitRole);
        if (trimmed.Length > 0)
        {
            return trimmed;
        }
        if (action.Kind is not (ActionKind.Click or ActionKind.ClickElement))
        {
            return string.Empty;
        }
        if (action.Id is int id)
        {
            return frame.Accessibility.Items.FirstOrDefault(i => i.Id == id)?.CanonicalRoleName ?? string.Empty;
        }
        if (TryResolveTarget(action, frame) is not ScreenPoint pt)
        {
            return string.Empty;
        }
        AccessibilityItem? best = null;
        double bestArea = double.MaxValue;
        foreach (var item in frame.Accessibility.Items)
        {
            if (!item.Frame.Contains(pt))
            {
                continue;
            }
            double area = item.Frame.Width * item.Frame.Height;
            if (area < bestArea)
            {
                bestArea = area;
                best = item;
            }
        }
        return best?.CanonicalRoleName ?? string.Empty;
    }

    private static ScreenRect? FindHitFrame(CoreAction action, Observation frame, ScreenPoint point)
    {
        if (action.Id is int id)
        {
            return frame.Accessibility.Items.FirstOrDefault(i => i.Id == id)?.Frame;
        }
        AccessibilityItem? best = null;
        double bestArea = double.MaxValue;
        foreach (var item in frame.Accessibility.Items)
        {
            if (item.WindowControl || !item.Frame.Contains(point))
            {
                continue;
            }
            double area = item.Frame.Width * item.Frame.Height;
            if (area < bestArea)
            {
                bestArea = area;
                best = item;
            }
        }
        return best?.Frame;
    }

    internal static bool IsDeleteOrSendingClick(CoreAction action, Observation frame, string explicitLabel = "")
    {
        if (action.Kind is not (ActionKind.Click or ActionKind.ClickElement))
        {
            return false;
        }
        string label = HitLabel(action, frame, explicitLabel);
        if (DestructiveGuard.IsItemDeleteAction(action, frame.Accessibility.FocusedCanonicalRole, label))
        {
            return true;
        }
        string lower = TextRedaction.Trimmed(label).ToLowerInvariant();
        if (lower.Length == 0 || lower.Length > 40)
        {
            return false;
        }
        foreach (string term in SendTerms)
        {
            if (lower.Contains(term, StringComparison.Ordinal))
            {
                return true;
            }
        }
        return false;
    }

    private static bool IsIrreversibleCooldownTerm(string label)
    {
        string lower = TextRedaction.Trimmed(label).ToLowerInvariant();
        if (lower.Length == 0 || lower.Length > 60)
        {
            return false;
        }
        foreach (string term in IrreversibleCooldownTerms)
        {
            if (lower.Contains(term, StringComparison.Ordinal))
            {
                return true;
            }
        }
        return false;
    }

    private static bool IsToggleOrProtectedControl(string role, string label)
    {
        if (string.Equals(role, "AXSwitch", StringComparison.Ordinal)
            || string.Equals(role, "AXCheckBox", StringComparison.Ordinal))
        {
            return true;
        }
        string lower = TextRedaction.Trimmed(label).ToLowerInvariant();
        if (lower.Length == 0 || lower.Length > 40)
        {
            return false;
        }
        foreach (string term in ToggleTerms)
        {
            if (lower.Contains(term, StringComparison.Ordinal))
            {
                return true;
            }
        }
        return false;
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

    private sealed record StagnantSpot(
        int Pid,
        long WindowId,
        ScreenPoint Point,
        UnitPoint Unit,
        ScreenRect? HitFrame,
        RiskLevel RiskLevel,
        bool IsHighRiskOrToggle,
        string Role,
        string Label,
        int RecordedStateRevision,
        ScreenPoint? TriggerPoint,
        int ActualClicks,
        int FailedAfterNonClickContextCount);

    private sealed record PingPongPair(int Pid, long WindowId, ScreenPoint TriggerPoint, ScreenPoint StagnantPoint);

    private sealed record BlockedProposalEntry(int Pid, long WindowId, ScreenPoint Point);
}
