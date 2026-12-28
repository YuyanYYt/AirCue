using AirCue.Core.Domain;
using AirCue.Core.Engine;
using AirCue.Core.Interfaces;
using AirCue.Core.Routing;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Live;

/// <summary>Classification returned by <see cref="SpeechSteering.Classify"/>.</summary>
public enum SpeechDecisionKind
{
    /// <summary>Emergency stop / cancel.</summary>
    Stop,
    /// <summary>Duplicate of active/queued/recently completed command.</summary>
    Duplicate,
    /// <summary>Append to execution queue.</summary>
    Queue,
    /// <summary>Replace/steer active goal.</summary>
    Steer,
}

/// <summary>Typed steering verdict mirroring macOS <c>SpeechDecision</c>.</summary>
public readonly record struct SpeechDecision(SpeechDecisionKind Kind, string? ReplacementGoal = null)
{
    /// <summary>Emergency stop verdict.</summary>
    public static SpeechDecision Stop => new(SpeechDecisionKind.Stop);
    /// <summary>Duplicate ignored verdict.</summary>
    public static SpeechDecision Duplicate => new(SpeechDecisionKind.Duplicate);
    /// <summary>Queue verdict.</summary>
    public static SpeechDecision Queue => new(SpeechDecisionKind.Queue);
    /// <summary>Steer/replace verdict.</summary>
    public static SpeechDecision Steer(string goal) => new(SpeechDecisionKind.Steer, goal);
}

/// <summary>Recent completed/interrupted turn summary held in steering memory (45s TTL).</summary>
public sealed record SpeechTurnContext(
    string Goal,
    string AppId,
    IReadOnlyList<string> Delivered,
    RunState State,
    DateTimeOffset EndedAt);

/// <summary>
/// Snapshot of interruption context produced during barge-in so downstream planners
/// understand what was halted without replaying already-delivered effects.
/// </summary>
public sealed record SpeechInterruptionContext(
    int Revision,
    string? InterruptedGoal,
    IReadOnlyList<string> DeliveredEffects,
    string TriggerUtterance,
    long OccurredUptimeNs);

/// <summary>Queued utterance item awaiting Push-To-Talk (PTT) or active session drain.</summary>
public sealed record SpeechBacklogItem(
    Guid Id,
    string Text,
    DateTimeOffset QueuedAt,
    int SteeringRevision,
    bool IsHighPriority = false);

/// <summary>
/// Bounded Push-To-Talk (PTT) backlog queue coordinating clean draining after user releases
/// the PTT key so queued utterances finish in FIFO order before ending listening.
/// Mirrors the <c>speechQueue</c> + <c>pttDraining</c> lifecycle in <c>Sources/Session.swift</c>.
/// </summary>
public sealed class SpeechBacklogQueue
{
    /// <summary>Maximum retained queued utterances.</summary>
    public const int MaxCapacity = 24;

    private readonly object _gate = new();
    private readonly List<SpeechBacklogItem> _items = [];
    private bool _pttDraining;

    /// <summary>Number of queued utterances waiting to run.</summary>
    public int Count
    {
        get { lock (_gate) return _items.Count; }
    }

    /// <summary>True when backlog is empty.</summary>
    public bool IsEmpty
    {
        get { lock (_gate) return _items.Count == 0; }
    }

    /// <summary>True while draining queued utterances after PTT release.</summary>
    public bool IsPttDraining
    {
        get { lock (_gate) return _pttDraining; }
    }

    /// <summary>Enqueues an utterance (drops oldest non-priority item if at capacity).</summary>
    public SpeechBacklogItem Enqueue(string text, int steeringRevision, DateTimeOffset now, bool isHighPriority = false)
    {
        string redacted = TextRedaction.Redact(text);
        var item = new SpeechBacklogItem(Guid.NewGuid(), redacted, now, steeringRevision, isHighPriority);
        lock (_gate)
        {
            if (_items.Count >= MaxCapacity)
            {
                int evictIdx = _items.FindIndex(static i => !i.IsHighPriority);
                _items.RemoveAt(evictIdx >= 0 ? evictIdx : 0);
            }
            if (isHighPriority)
            {
                _items.Insert(0, item);
            }
            else
            {
                _items.Add(item);
            }
        }
        return item;
    }

    /// <summary>Transitions the queue into PTT draining mode after the user releases PTT.</summary>
    /// <returns><c>true</c> if items remain to drain; <c>false</c> if listening can end immediately.</returns>
    public bool BeginPttDrain()
    {
        lock (_gate)
        {
            if (_items.Count == 0)
            {
                _pttDraining = false;
                return false;
            }
            _pttDraining = true;
            return true;
        }
    }

    /// <summary>Cancels PTT draining mode (e.g. user started a new PTT press or pressed Escape).</summary>
    public void CancelPttDrain()
    {
        lock (_gate)
        {
            _pttDraining = false;
        }
    }

    /// <summary>Dequeues the next item, optionally dropping items superseded by an earlier steering revision.</summary>
    public SpeechBacklogItem? DequeueNext(int? minRevision = null)
    {
        lock (_gate)
        {
            if (minRevision.HasValue)
            {
                _items.RemoveAll(i => i.SteeringRevision < minRevision.Value);
            }
            if (_items.Count == 0)
            {
                _pttDraining = false;
                return null;
            }
            SpeechBacklogItem next = _items[0];
            _items.RemoveAt(0);
            return next;
        }
    }

    /// <summary>
    /// Evaluates whether the session should end listening after finishing the current task in PTT mode.
    /// Clears <see cref="IsPttDraining"/> once the queue is empty.
    /// </summary>
    public bool ShouldEndListeningAfterFinish()
    {
        lock (_gate)
        {
            if (_pttDraining && _items.Count == 0)
            {
                _pttDraining = false;
                return true;
            }
            return false;
        }
    }

    /// <summary>Removes and returns all queued utterances.</summary>
    public IReadOnlyList<SpeechBacklogItem> DrainAll()
    {
        lock (_gate)
        {
            if (_items.Count == 0)
            {
                _pttDraining = false;
                return [];
            }
            var copy = _items.ToArray();
            _items.Clear();
            _pttDraining = false;
            return copy;
        }
    }
}

/// <summary>
/// Manages spoken turn continuity, barge-in interruption context, duplicate folding,
/// dangling predicate merging, and PTT backlog draining.
/// Mirrors macOS <c>SpeechSteering</c> in <c>Sources/SpeechSteering.swift</c>.
/// </summary>
public sealed class SpeechSteering
{
    /// <summary>TTL for recent turn continuity context (45 seconds).</summary>
    public static readonly TimeSpan ContextTtl = TimeSpan.FromSeconds(45);

    private static readonly string[] Connectors =
    [
        "然后", "接着", "接下来", "之后", "完了", "下一步",
        "再打开", "再切换", "再搜索", "再点", "再输入", "再关闭", "再退出",
        "并且", "继续向", "再帮我",
    ];
    // Multi-char correction markers ONLY (17 items) — ZERO bare single-char "换", "改", "重".
    private static readonly string[] MultiCharCorrectionMarkers =
    [
        "换成", "改成", "换一个", "换个", "重来", "重新",
        "点别的", "点旁边", "点另一个", "不是这个", "不是那个",
        "别点", "不要点", "换人", "换对象", "发错了", "点错了",
    ];
    private static readonly string[] Corrections =
    [
        "不对", "不是", "说错了", "我说错了", "改成", "改为", "改搜", "换成", "纠正",
        "不要", "不用", "先别", "别再", "改一下", "重新", "重来",
        "换一个", "换个", "点别的", "点旁边", "点另一个", "不是这个", "不是那个",
        "别点", "不要点", "换人", "换对象", "发错了", "点错了",
    ];
    private static readonly string[] ClassificationCourtesyPrefixes =
    [
        "请你帮我", "请帮我", "麻烦你帮我", "麻烦帮我", "能不能帮我",
        "麻烦你", "请你", "帮我", "帮忙", "麻烦", "能不能", "请", "先",
    ];
    private static readonly HashSet<string> IncompleteCorrectionStubs = new(StringComparer.Ordinal)
    {
        "换成", "改成", "改为", "改搜", "换个", "换一个", "换人", "换对象",
        "不是这个", "不是那个", "不是它",
        "别点", "不要点", "先别点", "别发", "不要发", "先别发", "别发给", "不要发给", "先别发给",
        "别搜", "不要搜", "别打开", "不要打开", "别关", "不要关",
        "不对", "说错了", "我说错了", "点错了", "发错了",
    };
    private static readonly HashSet<string> IgnoredStages = new(StringComparer.Ordinal)
    {
        "input.skipped", "input.inspect", "input.wait",
    };
    private static readonly HashSet<string> DialogInputLeadIns = new(StringComparer.Ordinal)
    {
        "在对话框里面说", "在对话框里说", "在对话框中说", "在对话框说",
        "在对话框里面输入", "在对话框里输入", "在对话框中输入", "在对话框输入",
        "在对话框里面写", "在对话框里写", "在对话框中写",
        "在输入框里面说", "在输入框里说", "在输入框里面输入", "在输入框里输入", "在输入框中输入", "在输入框输入", "在输入框里写",
        "在聊天框里面说", "在聊天框里说", "在聊天框里输入", "在消息框里输入", "在编辑框里输入",
        "在里面说", "在里面输入", "在里面写", "往里面输入", "往对话框里输入", "往输入框里输入",
        "输入提示词", "写一段提示词", "输入内容", "输入文字",
        "跟他说", "跟它说", "对他说", "对它说", "向它提问", "问一下它", "问它",
    };
    private static readonly string[] DanglingDisposalPredicates =
    [
        "拖动到", "拖到", "拖进", "拖入", "拖出来", "拖出",
        "移动到", "移到", "移进", "移入", "移出",
        "放到", "放入", "放进", "复制到", "拷贝到", "发送到", "动到",
    ];
    private static readonly string[] SequentialStarters =
    [
        "点击", "点开", "点一下", "选择", "选第", "播放", "点播", "我想看", "我要看", "我需要看", "看第",
        "搜索", "搜一下", "查找", "找", "在", "向下", "往下", "向上", "往上", "新建",
        "拖动", "拖到", "拖进", "移动", "移到", "放到", "打开", "复制", "粘贴", "保存",
    ];

    private readonly INanoClock _clock;
    private readonly List<SpeechTurnContext> _turns = [];
    private readonly List<string> _delivered = [];

    /// <summary>Associated Push-To-Talk backlog queue.</summary>
    public SpeechBacklogQueue Backlog { get; } = new();

    /// <summary>Current monotonic steering revision counter.</summary>
    public int Revision { get; private set; }

    /// <summary>Total barge-in interruptions observed in this session.</summary>
    public int Interruptions { get; private set; }

    /// <summary>Most recent interruption context snapshot, if any.</summary>
    public SpeechInterruptionContext? LastInterruption { get; private set; }

    /// <summary>Recent turns retained within the 45-second window.</summary>
    public IReadOnlyList<SpeechTurnContext> Turns => _turns;

    /// <summary>Effects delivered during the current active turn.</summary>
    public IReadOnlyList<string> Delivered => _delivered;

    /// <summary>Initializes steering state with an optional monotonic clock.</summary>
    public SpeechSteering(INanoClock? clock = null)
    {
        _clock = clock ?? SystemNanoClock.Shared;
    }

    /// <summary>True when <paramref name="phrase"/> expresses a correction/replacement intent (never bare "换"/"改"/"重").</summary>
    public static bool IsCorrectionIntent(string? phrase)
    {
        if (string.IsNullOrWhiteSpace(phrase))
        {
            return false;
        }
        string stripped = StripCourtesyForClassification(phrase);
        if (stripped.Length == 0)
        {
            return false;
        }
        if (Corrections.Any(c => stripped.StartsWith(c, StringComparison.Ordinal)))
        {
            return true;
        }
        return MultiCharCorrectionMarkers.Any(m => stripped.Contains(m, StringComparison.Ordinal));
    }

    /// <summary>
    /// True when <paramref name="phrase"/> is a COMPLETE conditional follow-up containing BOTH condition and action
    /// (including "直到", "如果", "当", "等", "再", "直接"), never dangling conditions or query titles.
    /// </summary>
    public static bool IsConditionalFollowUp(string? phrase)
    {
        if (string.IsNullOrWhiteSpace(phrase))
        {
            return false;
        }
        char[] edgeSet = [' ', '\t', '\r', '\n', '，', ',', '。', '！', '？', '!', '?', '；', ';', '：', ':', '…'];
        string s = phrase.Trim(edgeSet);
        if (s.Length == 0
            || SpeechCommands.IsDanglingCondition(s)
            || phrase.Contains('?')
            || phrase.Contains('？')
            || s.Contains("什么时候", StringComparison.Ordinal))
        {
            return false;
        }

        string[] seqConnectors = ["然后", "接着", "接下来", "再", "而且", "并且"];
        for (int i = 0; i < 3; i++)
        {
            string? conn = seqConnectors.FirstOrDefault(c => s.StartsWith(c, StringComparison.Ordinal));
            if (conn is null) break;
            string next = s[conn.Length..].Trim(edgeSet);
            if (next.Length > 0) s = next;
            else break;
        }
        s = StripCourtesyForClassification(s);
        if (s.Length == 0)
        {
            return false;
        }

        string[] titleLeads = ["搜索一下", "搜一下", "搜一搜", "搜索", "查找", "查一下", "查询", "播放", "点播", "输入", "写入", "写下"];
        if (titleLeads.Any(l => s.StartsWith(l, StringComparison.Ordinal)))
        {
            return false;
        }

        string[] actionVerbs =
        [
            "暂停", "停止", "打开", "关闭", "关掉", "关上", "点击", "点一下", "点开", "点", "按", "截图",
            "告诉我", "提醒我", "通知我", "叫我", "继续", "播放", "返回", "保存", "发送", "输入",
            "滚动", "切换", "退出", "取消", "跳过", "确认", "选", "看", "写", "删", "复制", "粘贴",
        ];

        bool IsActionableConsequent(string part)
        {
            string clean = part.Trim(edgeSet);
            if (clean.Length == 0 || SpeechCommands.IsDanglingCondition(clean))
            {
                return false;
            }
            string strippedAct = StripCourtesyForClassification(clean);
            if (SpeechCommands.IsInstruction(clean) || SpeechCommands.IsInstruction(strippedAct))
            {
                return true;
            }
            return actionVerbs.Any(v => strippedAct.StartsWith(v, StringComparison.Ordinal) || strippedAct.Contains(v, StringComparison.Ordinal));
        }

        string? matchedOpener = SpeechBargeIn.MatchConditionalOpener(s);
        string[] boundaryTokens = ["的时候", "之时", "之后", "以后", "之前", "以前", "的话"];
        if (matchedOpener is null
            && s.StartsWith('在')
            && new[] { "的时候", "之时", "之后", "以后" }.Any(t => s.Contains(t, StringComparison.Ordinal)))
        {
            matchedOpener = "在";
        }

        string[] compoundShi = ["小时", "倒计时", "计时", "实时", "定时", "临时", "超时", "限时", "同时", "按时", "准时", "随时", "平时", "暂时", "即时", "及时"];
        string[] nonConseqJiu = ["就快", "就是", "就算", "就要", "就近", "成就", "早就", "就地", "就位", "就绪"];

        if (matchedOpener is not null)
        {
            string body = s[matchedOpener.Length..].Trim(edgeSet);
            if (body.Length == 0)
            {
                return false;
            }
            foreach (string token in boundaryTokens)
            {
                int idx = body.IndexOf(token, StringComparison.Ordinal);
                if (idx > 0 && IsActionableConsequent(body[(idx + token.Length)..]))
                {
                    return true;
                }
            }
            int shiIdx = 0;
            while (shiIdx < body.Length)
            {
                int pos = body.IndexOf('时', shiIdx);
                if (pos < 0) break;
                string beforeInc = body[..(pos + 1)];
                if (pos > 0
                    && !compoundShi.Any(c => beforeInc.EndsWith(c, StringComparison.Ordinal))
                    && IsActionableConsequent(body[(pos + 1)..]))
                {
                    return true;
                }
                shiIdx = pos + 1;
            }
            int comma = body.IndexOfAny(['，', ',', '；', ';']);
            if (comma >= 0 && comma + 1 < body.Length && IsActionableConsequent(body[(comma + 1)..]))
            {
                return true;
            }
            foreach (string linker in new[] { "就", "再", "立刻", "马上", "赶紧", "便", "帮我", "给我", "替我", "请你", "请", "麻烦", "直接" })
            {
                int search = 0;
                while (search < body.Length)
                {
                    int idx = body.IndexOf(linker, search, StringComparison.Ordinal);
                    if (idx < 0) break;
                    if (idx > 0)
                    {
                        if (linker == "就" && nonConseqJiu.Any(w => body[idx..].StartsWith(w, StringComparison.Ordinal)))
                        {
                            search = idx + linker.Length;
                            continue;
                        }
                        if (linker == "再"
                            && (body[idx - 1] is '不' or '别'
                                || new[] { "再见", "再次", "再度", "再生", "再三" }.Any(w => body[idx..].StartsWith(w, StringComparison.Ordinal))))
                        {
                            search = idx + linker.Length;
                            continue;
                        }
                        if (IsActionableConsequent(body[(idx + linker.Length)..]))
                        {
                            return true;
                        }
                    }
                    search = idx + linker.Length;
                }
            }
            return false;
        }

        string[] eventMarkers =
        [
            "画面", "屏幕", "页面", "视频", "进度", "弹窗", "提示", "下载", "加载", "安装", "更新",
            "出现", "看到", "显示", "弹出", "跳出", "变绿", "变红", "变黑", "变白", "变亮", "变暗", "完成", "结束",
        ];
        bool HasEventCondition(string cond) =>
            cond.Length >= 2 && eventMarkers.Any(m => cond.Contains(m, StringComparison.Ordinal));

        foreach (string token in boundaryTokens.Concat(["完成后", "完后"]))
        {
            int idx = s.IndexOf(token, StringComparison.Ordinal);
            if (idx >= 0)
            {
                string cond = s[..idx].Trim(edgeSet);
                if (HasEventCondition(cond) && IsActionableConsequent(s[(idx + token.Length)..]))
                {
                    return true;
                }
            }
        }
        foreach (string linker in new[] { "就", "立刻", "马上", "赶紧" })
        {
            int search = 0;
            while (search < s.Length)
            {
                int idx = s.IndexOf(linker, search, StringComparison.Ordinal);
                if (idx < 0) break;
                if (linker == "就" && nonConseqJiu.Any(w => s[idx..].StartsWith(w, StringComparison.Ordinal)))
                {
                    search = idx + linker.Length;
                    continue;
                }
                string cond = s[..idx].Trim(edgeSet);
                if (HasEventCondition(cond) && IsActionableConsequent(s[(idx + linker.Length)..]))
                {
                    return true;
                }
                search = idx + linker.Length;
            }
        }
        return false;
    }

    /// <summary>True when a partial transcript is one of the 31 incomplete mid-speech correction stubs or preamble+tail fragments.</summary>
    public static bool IsIncompleteCorrectionPartial(string? phrase)
    {
        if (string.IsNullOrWhiteSpace(phrase))
        {
            return false;
        }
        char[] trimSet = [' ', '\t', '\r', '\n', '，', ',', '。', '！', '？', '!', '?', '；', ';', '…'];
        string clean = phrase.Trim(trimSet);
        if (clean.Length == 0)
        {
            return false;
        }
        string stripped = StripCourtesyForClassification(clean);
        if (stripped.Length == 0)
        {
            return false;
        }
        if (IncompleteCorrectionStubs.Contains(stripped))
        {
            return true;
        }

        string[] pausePreambles = ["先等一下", "等一下", "停一下", "等等"];
        string[] correctionPreambles =
        [
            "我说错了", "说错了", "不是这个", "不是那个", "不是它", "点错了", "发错了",
            "不对", "不是", "换成", "改成", "改为", "改搜", "换一个", "换个",
            "先别", "不要", "别",
        ];
        string[] incompleteTails =
        [
            "发送给", "发给", "转发给", "转给", "传给", "寄给", "分享给", "回复给", "交给", "给",
            "换成", "改成", "改为", "改搜", "换一个", "换个", "换人", "换对象",
            "点击", "点一下", "点开", "点", "搜索", "搜一下", "搜", "打开", "选择", "选",
            "输入", "写入", "写", "把", "将", "我的",
        ];
        string[] tailSuffixes = ["发给", "发送给", "转发给", "转给", "传给", "换成", "改成", "改为", "换个", "换一个"];

        bool IsIncompleteTail(string tail)
        {
            string t = tail.Trim(trimSet);
            if (t.Length == 0)
            {
                return false;
            }
            string st = StripCourtesyForClassification(t);
            if (IncompleteCorrectionStubs.Contains(st) || SpeechCommands.IsUnfinishedClause(st))
            {
                return true;
            }
            return incompleteTails.Contains(st, StringComparer.Ordinal)
                || tailSuffixes.Any(sfx => st.EndsWith(sfx, StringComparison.Ordinal));
        }

        foreach (string pre in pausePreambles)
        {
            if (stripped.StartsWith(pre, StringComparison.Ordinal))
            {
                string tail = stripped[pre.Length..].Trim(trimSet);
                if (tail.Length > 0 && IsIncompleteTail(tail))
                {
                    return true;
                }
            }
        }
        foreach (string pre in correctionPreambles)
        {
            if (stripped.StartsWith(pre, StringComparison.Ordinal))
            {
                string tail = stripped[pre.Length..].Trim(trimSet);
                if (tail.Length == 0)
                {
                    return IncompleteCorrectionStubs.Contains(pre);
                }
                if (IsIncompleteTail(tail))
                {
                    return true;
                }
            }
        }
        return false;
    }

    private static string StripCourtesyForClassification(string text)
    {
        char[] trimSet = [' ', '\t', '\r', '\n', '，', ','];
        string current = text.Trim(trimSet);
        for (int iter = 0; iter < 4; iter++)
        {
            bool matched = false;
            foreach (string prefix in ClassificationCourtesyPrefixes)
            {
                if (!current.StartsWith(prefix, StringComparison.Ordinal))
                {
                    continue;
                }
                if (prefix == "先"
                    && (current.StartsWith("先别", StringComparison.Ordinal) || current.StartsWith("先不", StringComparison.Ordinal)))
                {
                    continue;
                }
                string next = current[prefix.Length..].Trim(trimSet);
                if (next.Length > 0)
                {
                    current = next;
                    matched = true;
                    break;
                }
            }
            if (!matched)
            {
                break;
            }
        }
        return current;
    }

    /// <summary>True when <paramref name="phrase"/> is an incomplete dialog/input lead-in waiting for dictation.</summary>
    public static bool IsIncompleteDialogInputLeadIn(string? phrase)
    {
        string s = TrimPunct(SpokenPrefix.Clean(phrase));
        string[] leadPrefixes = ["然后", "接着", "接下来", "之后", "再", "请你", "请", "麻烦你", "麻烦", "帮我", "替我", "给我"];
        for (int i = 0; i < 6; i++)
        {
            string? matched = leadPrefixes.FirstOrDefault(p => s.StartsWith(p, StringComparison.Ordinal));
            if (matched is null) break;
            s = TrimPunct(s[matched.Length..]);
        }
        return DialogInputLeadIns.Contains(s);
    }

    /// <summary>True when <paramref name="phrase"/> instructs typing into a dialog/input box.</summary>
    public static bool IsDialogInputInstruction(string? phrase)
    {
        string s = TextRedaction.Trimmed(SpokenPrefix.Clean(phrase));
        return s.StartsWith("在当前对话框中输入并提交：", StringComparison.Ordinal)
            || s.StartsWith("在对话框里面输入", StringComparison.Ordinal)
            || s.StartsWith("在对话框里输入", StringComparison.Ordinal)
            || s.StartsWith("在对话框里面说", StringComparison.Ordinal)
            || s.StartsWith("在对话框里说", StringComparison.Ordinal)
            || s.StartsWith("在输入框里输入", StringComparison.Ordinal)
            || s.StartsWith("原样输入：", StringComparison.Ordinal);
    }

    /// <summary>Merges a dialog lead-in with the immediately following dictated payload.</summary>
    public static string MergeDialogInput(string content) =>
        $"在当前对话框中输入并提交：{content.Trim(' ', '\t', '\r', '\n', '。', '，', ',', '；', ';')}";

    /// <summary>Merges an incomplete object-introduction stub with a dangling disposal predicate.</summary>
    public static string? MergeDanglingPredicateIfNeeded(string? previous, string? continuation)
    {
        string cleanPrev = TrimPunct(previous);
        string cleanCont = TrimPunct(SpokenPrefix.Clean(continuation));
        if (cleanPrev.Length == 0 || cleanCont.Length == 0
            || !DanglingDisposalPredicates.Any(p => cleanCont.StartsWith(p, StringComparison.Ordinal))
            || DanglingDisposalPredicates.Any(p => cleanPrev.Contains(p, StringComparison.Ordinal))
            || cleanPrev.Contains("拖动", StringComparison.Ordinal)
            || cleanPrev.Contains("移动", StringComparison.Ordinal))
        {
            return null;
        }
        return $"{cleanPrev}，{cleanCont}";
    }

    /// <summary>True when <paramref name="phrase"/> begins with a non-correcting continuation connector.</summary>
    public static bool IsContinuation(string? phrase)
    {
        string raw = TextRedaction.Trimmed(phrase);
        foreach (string prefix in Connectors)
        {
            if (raw.StartsWith(prefix, StringComparison.Ordinal))
            {
                string rest = raw[prefix.Length..].TrimStart(' ', '\t', '，', ',', '。', '；', ';', '！', '？');
                return !Corrections.Any(c => rest.StartsWith(c, StringComparison.Ordinal))
                    && !MultiCharCorrectionMarkers.Any(m => rest.Contains(m, StringComparison.Ordinal));
            }
        }
        return false;
    }

    /// <summary>True when two spoken phrases represent the same non-dictation command.</summary>
    public static bool AreEquivalent(string? x, string? y)
    {
        static string Key(string? value)
        {
            string s = TextRedaction.Trimmed(value);
            string[] prefixes = ["然后", "接着", "接下来", "请你", "请", "麻烦你", "麻烦", "帮我", "替我", "给我"];
            for (int i = 0; i < 6; i++)
            {
                string? word = prefixes.FirstOrDefault(p => s.StartsWith(p, StringComparison.Ordinal));
                if (word is null) break;
                s = s[word.Length..].TrimStart(' ', '\t', '，', ',', '。', '；', ';');
            }
            if (new[] { "输入", "听写", "写下", "写入", "回复", "发送", "粘贴", "发给" }
                .Any(w => s.Contains(w, StringComparison.Ordinal)))
            {
                return s;
            }
            string body = DestructiveGuard.CollapseStutteredVerbs(TrimPunct(s));
            foreach (string v in new[] { "搜索一下", "搜一下", "搜一搜", "搜索", "搜" })
            {
                if (body.StartsWith(v, StringComparison.Ordinal))
                {
                    body = "搜索" + TextRedaction.Trimmed(body[v.Length..]);
                    break;
                }
            }
            foreach (string v in new[] { "关掉", "关了", "关上", "关一下" })
            {
                if (body.StartsWith(v, StringComparison.Ordinal))
                {
                    body = "关闭" + TextRedaction.Trimmed(body[v.Length..]);
                    break;
                }
            }
            foreach (string v in new[] { "删掉", "删了", "删一下" })
            {
                if (body.StartsWith(v, StringComparison.Ordinal))
                {
                    body = "删除" + TextRedaction.Trimmed(body[v.Length..]);
                    break;
                }
            }
            if (new[] { "搜索", "点击", "打开", "关闭", "删除", "播放", "选择", "切换" }
                .Any(v => body.StartsWith(v, StringComparison.Ordinal)))
            {
                foreach (string suffix in new[] { "吧", "一下" })
                {
                    if (body.EndsWith(suffix, StringComparison.Ordinal) && body.Length > suffix.Length + 2)
                    {
                        body = TextRedaction.Trimmed(body[..^suffix.Length]);
                        break;
                    }
                }
            }
            return body;
        }

        string a = Key(x);
        string b = Key(y);
        return a.Length > 0 && (string.Equals(a, b, StringComparison.Ordinal) || (PlaybackIntent.IsFirst(a) && PlaybackIntent.IsFirst(b)));
    }

    /// <summary>Classifies an incoming utterance as stop, duplicate, queue, or steer.</summary>
    public SpeechDecision Classify(
        string phrase,
        string? active,
        string? queued,
        AppTarget? target,
        IReadOnlyList<AppTarget> apps,
        DateTimeOffset? now = null,
        bool dictating = false)
    {
        DateTimeOffset ts = now ?? _clock.UtcNow;
        string? current = queued ?? active;
        SpeechTurnContext? last = _turns.Count > 0 && (ts - _turns[^1].EndedAt) < ContextTtl ? _turns[^1] : null;

        if (!dictating)
        {
            if (SpeechBargeIn.IsStop(phrase, partial: false))
            {
                return SpeechDecision.Stop;
            }
            SpeechRevision? change = SpeechRevision.Parse(phrase, current ?? last?.Goal ?? string.Empty, target, apps);
            if (change is SpeechRevision.Cancel)
            {
                return SpeechDecision.Stop;
            }
            if (change is SpeechRevision.Replace r)
            {
                return SpeechDecision.Steer(r.Goal);
            }
        }

        bool retry = phrase.StartsWith('再') || phrase.StartsWith("继续", StringComparison.Ordinal) || phrase.StartsWith("重新", StringComparison.Ordinal);
        if (!dictating && !retry && ScrollRequest.Parse(phrase) is null && MediaIntent.Parse(phrase) is null)
        {
            if ((active is not null && AreEquivalent(phrase, active))
                || (queued is not null && AreEquivalent(phrase, queued)))
            {
                return SpeechDecision.Duplicate;
            }
            if (current is null && last is not null && last.State == RunState.Completed
                && (ts - last.EndedAt) < TimeSpan.FromSeconds(4.5)
                && !IsCloseCommand(phrase)
                && AreEquivalent(phrase, last.Goal))
            {
                return SpeechDecision.Duplicate;
            }
        }

        if (current is null)
        {
            return SpeechDecision.Queue;
        }
        if (IsIncompleteDialogInputLeadIn(phrase) || IsContinuation(phrase))
        {
            return SpeechDecision.Queue;
        }

        bool correcting = IsCorrectionIntent(phrase);
        if (!correcting && IsConditionalFollowUp(phrase))
        {
            return SpeechDecision.Queue;
        }
        AppTarget? launching = AppTargetExtensions.RequestedStart(current, apps) ?? target;
        AppTarget? next = AppTargetExtensions.RequestedStart(phrase, apps);
        if (!correcting && launching is not null && launching.OnlyLaunch(current)
            && (next is null || string.Equals(next.Id, launching.Id, StringComparison.Ordinal)))
        {
            return SpeechDecision.Queue;
        }

        if (!correcting)
        {
            AppTarget? webTarget = target?.WebCapable == true ? target : apps.FirstOrDefault(static a => a.DefaultBrowser);
            AppTarget? app = target ?? webTarget;
            if (app is not null)
            {
                bool currentIsSearch = SearchCommand.Parse(current, app) is not null
                    || SearchSequence.Parse(current, app) is not null;
                if (currentIsSearch && UsesResults(phrase))
                {
                    return SpeechDecision.Queue;
                }
            }

            bool explicitClarification = new[] { "字旁", "偏旁", "部首", "同音", "写成", "打成", "不对", "不是", "说错", "改成", "换成", "重新" }
                .Any(m => phrase.Contains(m, StringComparison.Ordinal));
            if (!explicitClarification && (next is null || (launching is not null && string.Equals(next.Id, launching.Id, StringComparison.Ordinal))))
            {
                string cleanNext = TextRedaction.Trimmed(SpokenPrefix.Clean(phrase));
                if (SequentialStarters.Any(s => cleanNext.StartsWith(s, StringComparison.Ordinal)) || UsesResults(phrase))
                {
                    return SpeechDecision.Queue;
                }
            }
        }

        return SpeechDecision.Steer(phrase);
    }

    /// <summary>True when a queued rank/pronoun refers to search results from an uncompleted search.</summary>
    public bool MissingResults(string phrase, AppTarget? target, DateTimeOffset queuedAt, DateTimeOffset? now = null)
    {
        DateTimeOffset ts = now ?? _clock.UtcNow;
        if (target is null || _turns.Count == 0)
        {
            return false;
        }
        SpeechTurnContext previous = _turns[^1];
        if (!string.Equals(previous.AppId, target.Id, StringComparison.Ordinal)
            || previous.State == RunState.Completed
            || (ts - previous.EndedAt) >= ContextTtl
            || !(queuedAt <= previous.EndedAt || IsContinuation(phrase))
            || SearchSequence.Parse(previous.Goal, target) is null)
        {
            return false;
        }
        return UsesResults(phrase);
    }

    /// <summary>True when <paramref name="phrase"/> depends on prior search/list results.</summary>
    public static bool UsesResults(string? phrase) =>
        ClickRequest.IsOrdinal(phrase)
        || PlaybackIntent.RefersToResult(phrase)
        || PlaybackIntent.IsFirst(phrase)
        || SearchSequence.ParseEpisodeLabel(phrase) is not null;

    /// <summary>Clears delivered effect receipts at the start of a new turn.</summary>
    public void Begin() => _delivered.Clear();

    /// <summary>Records one delivered side-effect receipt (excluding skipped/inspect/wait/practice).</summary>
    public void Record(string stage, string summary, string? route)
    {
        if (!stage.StartsWith("input.", StringComparison.Ordinal)
            || stage.EndsWith(".failed", StringComparison.Ordinal)
            || IgnoredStages.Contains(stage)
            || string.Equals(route, "practice", StringComparison.Ordinal)
            || (string.Equals(stage, "input.search", StringComparison.Ordinal) && string.Equals(route, "AX", StringComparison.Ordinal)))
        {
            return;
        }

        _delivered.Add(TextRedaction.Compact(TextRedaction.Redact(summary), 160));
        if (_delivered.Count > 8)
        {
            _delivered.RemoveAt(0);
        }
    }

    /// <summary>Archives a finished or interrupted turn into the 45-second continuity ring.</summary>
    public void Remember(string goal, string appId, RunState state, DateTimeOffset? now = null)
    {
        DateTimeOffset ts = now ?? _clock.UtcNow;
        _turns.RemoveAll(t => (ts - t.EndedAt) >= ContextTtl);
        _turns.Add(new SpeechTurnContext(
            TextRedaction.Compact(TextRedaction.Redact(goal), 110),
            appId,
            [.. _delivered],
            state,
            ts));
        if (_turns.Count > 5)
        {
            _turns.RemoveRange(0, _turns.Count - 5);
        }
        _delivered.Clear();
    }

    /// <summary>Records a barge-in interruption, advances revision, and snapshots delivered effects.</summary>
    public SpeechInterruptionContext Interrupt(string? interruptedGoal = null, string triggerUtterance = "")
    {
        Revision++;
        Interruptions++;
        Backlog.CancelPttDrain();
        var ctx = new SpeechInterruptionContext(
            Revision,
            interruptedGoal is null ? null : TextRedaction.Compact(TextRedaction.Redact(interruptedGoal), 160),
            [.. _delivered],
            TextRedaction.Compact(TextRedaction.Redact(triggerUtterance), 160),
            _clock.NowUptimeNs);
        LastInterruption = ctx;
        return ctx;
    }

    /// <summary>True if recent turn context exists within the 45-second TTL.</summary>
    public bool HasContext(DateTimeOffset? now = null) =>
        _turns.Count > 0 && ((now ?? _clock.UtcNow) - _turns[^1].EndedAt) < ContextTtl;

    /// <summary>Builds bounded redacted continuity lines scoped to <paramref name="appId"/>.</summary>
    public IReadOnlyList<string> GetContext(string appId, DateTimeOffset? now = null)
    {
        if (string.IsNullOrEmpty(appId))
        {
            return [];
        }
        DateTimeOffset ts = now ?? _clock.UtcNow;
        var lines = new List<string>();
        foreach (SpeechTurnContext turn in _turns)
        {
            if (!string.Equals(turn.AppId, appId, StringComparison.Ordinal) || (ts - turn.EndedAt) >= ContextTtl)
            {
                continue;
            }
            string receipt = turn.Delivered.Count == 0
                ? "没有已记录的派发"
                : string.Join('、', turn.Delivered.TakeLast(4));
            string stateLabel = turn.State switch
            {
                RunState.Running => "进行中",
                RunState.Completed => "已完成",
                RunState.Stopped => "已停止",
                RunState.Failed => "未完成",
                RunState.Question => "待补充",
                _ => turn.State.ToString(),
            };
            lines.Add($"前一指令「{turn.Goal}」· {stateLabel} · {receipt}");
        }
        if (lines.Count == 0)
        {
            return [];
        }
        lines.Insert(0, "同一听写会话中的历史，仅供理解指代和纠正。当前目标优先。对照最新画面检查已发生的操作，勿重放旧指令或再次发送。");
        return lines;
    }

    private static bool IsCloseCommand(string phrase) =>
        phrase.StartsWith("关闭", StringComparison.Ordinal)
        || phrase.StartsWith("关掉", StringComparison.Ordinal)
        || phrase.StartsWith("关了", StringComparison.Ordinal)
        || phrase.StartsWith("退出", StringComparison.Ordinal);

    private static string TrimPunct(string? value) =>
        string.IsNullOrEmpty(value) ? string.Empty : value.Trim(' ', '\t', '\r', '\n', '。', '，', ',', '；', ';', '！', '？', '!', '?', '…', '：', ':');
}
