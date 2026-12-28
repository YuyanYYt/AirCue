using System.Text;
using System.Text.Json;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Core.Routing;
using AirCue.Core.Storage;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Live;

/// <summary>
/// Safe streaming early-clause classifier for Live mode ("边说边做").
/// Permits only complete, non-conditional, low-risk reversible leading clauses.
/// Mirrors macOS <c>LiveEarlyClauseGate</c> in <c>Sources/LiveTurnRouter.swift</c>.
/// </summary>
public static class LiveEarlyClauseGate
{
    private static readonly string[] ContinuationConnectors = ["然后", "接着", "并且", "同时", "之后"];
    private static readonly string[] ConditionalOrNegationMarkers =
    [
        "如果", "当", "等", "要是", "假如", "先别", "不要", "别", "除非", "或者", "还是",
        "不是", "不对", "错了", "算了", "取消", "停", "撤回", "一旦", "只要", "先不", "不行", "否则", "没登录",
    ];
    private static readonly string[] IrreversibleOrSideEffectMarkers =
    [
        "发送", "发给", "发出去", "发消息", "回复", "评论", "删", "删除", "移到废纸篓", "移到回收站", "清空",
        "提交", "发布", "支付", "付款", "结算", "下单", "购买", "转账", "转给", "转钱", "汇款",
        "确认", "批准", "点赞", "收藏", "关注", "拉黑", "举报",
        "关闭", "关掉", "退出", "卸载", "格式化", "输入", "打字", "写", "重命名", "改名",
        "send", "delete", "remove", "submit", "publish", "pay", "purchase", "close", "quit",
    ];
    private static readonly string[] ReversibleActionPrefixes =
    [
        "播放", "开始播放", "继续播放", "点播放", "帮我播放", "给我播放", "把视频播放", "把这个视频播放",
        "打开", "帮我打开", "切到", "切换到", "帮我切到", "帮我切换到",
        "往上滑", "往下滑", "向上滑", "向下滑", "往上滚", "往下滚", "向上滚", "向下滚",
        "翻到下一页", "翻下一页", "返回上一页",
    ];
    private static readonly string[] AdditivePrefixes =
    [
        "你在干嘛", "你在找什么", "做到哪了", "好了吗", "到哪了", "进度怎么样",
        "然后你帮我", "然后帮我盯", "然后盯着", "然后看到", "然后出现", "然后当出现",
        "接着帮我盯", "顺便看一下", "顺便帮我看",
    ];
    private static readonly string[] CorrectionMarkers =
    [
        "不对", "错了", "不是", "别", "不要", "换", "改", "停下", "停一下", "停止", "先停", "快停",
        "等一下", "等下", "重来", "撤销", "取消", "算了", "搞错了", "不行",
    ];
    private static readonly string[] UnsafeTailMarkers =
    [
        "如果", "要是", "假如", "除非", "算了", "不要", "先别", "别", "不对", "错了", "取消", "不行", "没登录", "否则", "停下", "停止",
    ];

    /// <summary>Extracts a safe reversible leading clause only when followed by a connector and ≥4 safe tail chars.</summary>
    public static string? SafeLeadingClause(string? partial)
    {
        string trimmed = TextRedaction.Trimmed(partial);
        if (trimmed.Length < 8)
        {
            return null;
        }

        int earliestIdx = -1;
        int earliestLen = 0;
        foreach (string connector in ContinuationConnectors)
        {
            int idx = trimmed.IndexOf(connector, StringComparison.Ordinal);
            if (idx >= 0 && (earliestIdx < 0 || idx < earliestIdx))
            {
                earliestIdx = idx;
                earliestLen = connector.Length;
            }
        }
        if (earliestIdx < 0)
        {
            return null;
        }

        string lead = trimmed[..earliestIdx].Trim(' ', '\t', '\r', '\n', '，', ',', '。', '；', ';', '、');
        string tail = trimmed[(earliestIdx + earliestLen)..].Trim(' ', '\t', '\r', '\n', '，', ',', '。', '；', ';', '、');
        if (lead.Length is < 3 or > 14 || tail.Length < 4)
        {
            return null;
        }

        string lowerTail = tail.ToLowerInvariant();
        if (UnsafeTailMarkers.Any(m => lowerTail.Contains(m, StringComparison.Ordinal)))
        {
            return null;
        }

        return IsSafeReversibleClause(lead) ? lead : null;
    }

    /// <summary>True when <paramref name="clause"/> is a single low-risk reversible action.</summary>
    public static bool IsSafeReversibleClause(string? clause)
    {
        string clean = TextRedaction.Trimmed(clause);
        if (clean.Length is < 3 or > 14)
        {
            return false;
        }
        string lower = clean.ToLowerInvariant();
        if (ConditionalOrNegationMarkers.Any(m => lower.Contains(m, StringComparison.Ordinal))
            || IrreversibleOrSideEffectMarkers.Any(m => lower.Contains(m, StringComparison.Ordinal)))
        {
            return false;
        }

        if (new[] { "把视频播放", "把这个视频播放", "点播放" }.Any(s => clean.EndsWith(s, StringComparison.Ordinal)))
        {
            return true;
        }

        string body = clean;
        foreach (string prefix in new[] { "请", "你", "帮我", "给我", "先", "现在", "先帮我", "你帮我", "请你", "麻烦" })
        {
            if (body.StartsWith(prefix, StringComparison.Ordinal))
            {
                body = TextRedaction.Trimmed(body[prefix.Length..]);
            }
        }

        if (new[] { "把", "给", "再", "并", "和", "搜", "买", "付", "转", "填", "写", "输", "发", "删", "关", "改", "点" }
            .Any(m => body.Contains(m, StringComparison.Ordinal)))
        {
            return false;
        }

        return ReversibleActionPrefixes.Any(p =>
            body.StartsWith(p, StringComparison.Ordinal) || clean.StartsWith(p, StringComparison.Ordinal));
    }

    /// <summary>True only for unmistakable multi-word additive or status partials.</summary>
    public static bool IsAdditiveOrStatusPartial(string? partial)
    {
        string clean = TextRedaction.Trimmed(partial).Trim('，', ',', '。', '；', ';', '、', '呃', '嗯', '啊');
        if (clean.Length < 3
            || SpeechBargeIn.IsStop(clean, partial: true)
            || CorrectionMarkers.Any(m => clean.Contains(m, StringComparison.Ordinal))
            || IrreversibleOrSideEffectMarkers.Any(m => clean.Contains(m, StringComparison.OrdinalIgnoreCase)))
        {
            return false;
        }
        return AdditivePrefixes.Any(p => clean.StartsWith(p, StringComparison.Ordinal));
    }
}

/// <summary>
/// Strict single-action event accumulator for streaming realtime responses
/// mirroring macOS <c>RealtimeEventAccumulator</c>.
/// </summary>
public sealed class RealtimeEventAccumulator
{
    private const int MaxStreamBytes = 384_000;

    private readonly StringBuilder _deltaArgs = new();
    private readonly StringBuilder _text = new();
    private string _doneArgs = string.Empty;
    private int _bytes;

    /// <summary>Output item ID.</summary>
    public string? ItemId { get; private set; }
    /// <summary>Function call ID.</summary>
    public string? CallId { get; private set; }
    /// <summary>Tool function name.</summary>
    public string Name { get; private set; } = string.Empty;
    /// <summary>Final arguments if committed, otherwise accumulated delta arguments.</summary>
    public string Arguments => _doneArgs.Length > 0 ? _doneArgs : _deltaArgs.ToString();
    /// <summary>Accumulated assistant text.</summary>
    public string Text => _text.ToString();
    /// <summary>True after a terminal response event.</summary>
    public bool Ended { get; private set; }

    /// <summary>Ingests one realtime JSON event, throwing on conflicting or oversized tool streams.</summary>
    public void Ingest(JsonElement evt)
    {
        if (evt.ValueKind != JsonValueKind.Object)
        {
            return;
        }
        string? type = TryGetString(evt, "type");
        if (type is null)
        {
            string? msg = TryGetString(evt, "message");
            if (!string.IsNullOrWhiteSpace(msg))
            {
                throw new DiveError($"实时流服务拒绝请求：{TextRedaction.Compact(TextRedaction.Redact(msg), 120)}");
            }
            return;
        }

        switch (type)
        {
            case "error":
            {
                string msg = evt.TryGetProperty("error", out JsonElement err) && err.ValueKind == JsonValueKind.Object
                    ? (TryGetString(err, "message") ?? "未知错误")
                    : (TryGetString(evt, "message") ?? "未知错误");
                throw new DiveError($"实时流返回错误：{TextRedaction.Compact(TextRedaction.Redact(msg), 120)}");
            }

            case "response.text.delta":
            case "response.output_text.delta":
            case "response.audio_transcript.delta":
            {
                string? delta = TryGetString(evt, "delta");
                if (delta is not null)
                {
                    AddBytes(delta);
                    _text.Append(delta);
                }
                break;
            }

            case "response.text.done":
            case "response.output_text.done":
            {
                if (_text.Length == 0 && TryGetString(evt, "text") is string full)
                {
                    AddBytes(full);
                    _text.Append(full);
                }
                break;
            }

            case "response.output_item.added":
                if (evt.TryGetProperty("item", out JsonElement added)
                    && added.ValueKind == JsonValueKind.Object
                    && TryGetString(added, "type") == "function_call")
                {
                    RecordCall(TryGetString(added, "id"), TryGetString(added, "call_id"), TryGetString(added, "name"), null, appendArgs: false, authoritativeDone: false);
                }
                break;

            case "response.output_item.done":
                if (evt.TryGetProperty("item", out JsonElement done)
                    && done.ValueKind == JsonValueKind.Object
                    && TryGetString(done, "type") == "function_call")
                {
                    string status = TryGetString(done, "status") ?? "completed";
                    if (status != "completed")
                    {
                        throw new ModelFormatError("实时工具调用未完成。");
                    }
                    RecordCall(TryGetString(done, "id"), TryGetString(done, "call_id"), TryGetString(done, "name"), TryGetString(done, "arguments"), appendArgs: false, authoritativeDone: true);
                }
                break;

            case "response.function_call_arguments.delta":
                RecordCall(TryGetString(evt, "item_id"), TryGetString(evt, "call_id"), TryGetString(evt, "name"), TryGetString(evt, "delta"), appendArgs: true, authoritativeDone: false);
                break;

            case "response.function_call_arguments.done":
                RecordCall(TryGetString(evt, "item_id"), TryGetString(evt, "call_id"), TryGetString(evt, "name"), TryGetString(evt, "arguments"), appendArgs: false, authoritativeDone: true);
                break;

            case "response.done":
                Ended = true;
                break;
        }
    }

    private void RecordCall(
        string? itemId,
        string? callId,
        string? fnName,
        string? args,
        bool appendArgs,
        bool authoritativeDone)
    {
        if (!string.IsNullOrEmpty(itemId))
        {
            if (ItemId is not null && !string.Equals(ItemId, itemId, StringComparison.Ordinal))
            {
                throw new DiveError("实时流检测到第二个动作，已停止。");
            }
            ItemId = itemId;
        }
        if (!string.IsNullOrEmpty(callId))
        {
            if (CallId is not null && !string.Equals(CallId, callId, StringComparison.Ordinal))
            {
                throw new DiveError("实时流检测到第二个动作，已停止。");
            }
            CallId = callId;
        }
        if (!string.IsNullOrEmpty(fnName))
        {
            if (Name.Length > 0 && !string.Equals(Name, fnName, StringComparison.Ordinal))
            {
                throw new DiveError("实时流检测到第二个动作，已停止。");
            }
            Name = fnName;
        }
        if (!string.IsNullOrEmpty(args))
        {
            AddBytes(args);
            if (appendArgs)
            {
                _deltaArgs.Append(args);
            }
            else if (authoritativeDone)
            {
                if (_doneArgs.Length > 0 && !string.Equals(TextRedaction.Trimmed(_doneArgs), TextRedaction.Trimmed(args), StringComparison.Ordinal))
                {
                    if (JsonDuplicateKeyScanner.HasDuplicateTopLevelKeys(_doneArgs)
                        || JsonDuplicateKeyScanner.HasDuplicateTopLevelKeys(args)
                        || !JsonTextEquals(_doneArgs, args))
                    {
                        throw new ModelFormatError("同一实时工具的最终参数冲突，未执行。");
                    }
                }
                _doneArgs = args;
            }
            else if (_deltaArgs.Length == 0 && _doneArgs.Length == 0)
            {
                _doneArgs = args;
            }
        }
    }

    private void AddBytes(string s)
    {
        _bytes += Encoding.UTF8.GetByteCount(s);
        if (_bytes >= MaxStreamBytes)
        {
            throw new DiveError("实时流返回数据过长。");
        }
    }

    private static bool JsonTextEquals(string a, string b)
    {
        try
        {
            using var da = JsonDocument.Parse(a);
            using var db = JsonDocument.Parse(b);
            return JsonElement.DeepEquals(da.RootElement, db.RootElement);
        }
        catch (JsonException)
        {
            return false;
        }
    }

    private static string? TryGetString(JsonElement obj, string name) =>
        obj.TryGetProperty(name, out JsonElement el) && el.ValueKind == JsonValueKind.String
            ? el.GetString()
            : null;
}

/// <summary>
/// Micro-pause safe realtime turn router guaranteeing at most one terminal response per
/// server-VAD item. Explicitly prevents <c>unassignedResponses</c> poisoning:
/// timed-out turns never quarantine future responses, and any cancelled pre-response turn
/// uses only a bounded 450ms overlap window that is pruned automatically and cleared once
/// a subsequent turn speaks for ≥400ms.
/// Mirrors macOS <c>LiveTurnRouter</c> in <c>Sources/LiveTurnRouter.swift</c>.
/// </summary>
public sealed class LiveTurnRouter : IDisposable
{
    /// <summary>Micro-stabilization delay (ms) applied ONLY to bare unterminated release verbs.</summary>
    public const int BareVerbStabilizationMs = 140;

    /// <summary>Cross-segment negation carryover window (seconds) suppressing partial releases after a negation.</summary>
    public const double NegationCarryoverSeconds = 1.5;

    private const long MicroPauseQuarantineNs = 450_000_000L;
    private const long SustainedSpeechClearNs = 400_000_000L;
    private const int MaxSeenIds = 128;

    private sealed class Turn
    {
        public required string Id { get; init; }
        public required int Epoch { get; init; }
        public required TimelineAnchor Start { get; init; }
        public required long StartedUptimeNs { get; init; }
        public TimelineAnchor? End { get; set; }
        public StringBuilder Partial { get; } = new();
        public string? Transcript { get; set; }
        public bool StopSent { get; set; }
        public bool ReleaseSent { get; set; }
        public bool NegationPoisoned { get; set; }
        public CancellationTokenSource? BareReleaseCts { get; set; }
        public string? BareReleaseCandidate { get; set; }
        public string? BareReleasePhrase { get; set; }
        public bool EarlyClauseDispatched { get; set; }
        public string? ResponseId { get; set; }
        public RealtimeEventAccumulator Stream { get; } = new();
        public bool InvalidStream { get; set; }
        public int? ToolIndex { get; set; }
        public int? MessageIndex { get; set; }
        public string? CommittedArguments { get; set; }
        public string? CommittedText { get; set; }
        public LiveRequest? Parent { get; set; }
        public TaskCompletionSource<LiveRequest?>? Reply { get; set; }
        public string? ResultJson { get; set; }
        public bool Failed { get; set; }
        public CancellationTokenSource? WatchdogCts { get; set; }
    }

    private readonly object _gate = new();
    private readonly INanoClock _clock;
    private readonly PlatformMode _platform;
    private readonly List<string> _seen = [];
    // Bounded micro-pause overlap window only (never an unbounded unassignedResponses poison set).
    private readonly List<(long CreatedNs, long ExpiresNs)> _overlapQuarantine = [];
    private Turn? _turn;
    private int _epoch;
    private int _responseBudgetMs = 950;
    private long _lastNegationUptimeNs;
    private int _disposed;

    /// <summary>True while voice listening is active (re-checked when bare-verb release timer fires).</summary>
    public bool IsListening { get; set; } = true;
    /// <summary>Optional predicate returning true while dictation protection is active.</summary>
    public Func<bool>? ProtectsDictation { get; set; }

    /// <summary>Raised with redacted partial/final speech heard.</summary>
    public System.Action<string>? OnHeard { get; set; }
    /// <summary>Raised when a new speech turn begins.</summary>
    public System.Action? OnSpeech { get; set; }
    /// <summary>Raised when server VAD marks speech ended.</summary>
    public System.Action? OnSpeechEnd { get; set; }
    /// <summary>Raised when early non-input preparation may begin.</summary>
    public System.Action? OnPrepare { get; set; }
    /// <summary>Raised with turn epoch and streaming partial transcript.</summary>
    public System.Action<int, string>? OnSpeechPartial { get; set; }
    /// <summary>Raised once per turn when a strictly safe reversible leading clause completes.</summary>
    public System.Action<int, string, TimelineAnchor>? OnEarlyClause { get; set; }
    /// <summary>Raised on confirmed semantic mouse-release speech (phrase, partial, hasTrailingSpeech).</summary>
    public System.Action<string, bool, bool>? OnLiveMouseRelease { get; set; }
    /// <summary>Raised when a turn settles without leaving a pending turn.</summary>
    public System.Action? OnSettled { get; set; }
    /// <summary>Raised on emergency local stop phrase detection.</summary>
    public System.Action? OnStop { get; set; }
    /// <summary>Raised when an orphaned response should be cancelled on the transport.</summary>
    public System.Action? OnCancelResponse { get; set; }
    /// <summary>Raised when ASR failed and no tool call ID is available.</summary>
    public System.Action<string>? OnMissingSpeech { get; set; }
    /// <summary>Raised when a validated <see cref="LiveRequest"/> is ready for routing.</summary>
    public System.Action<LiveRequest>? OnRequest { get; set; }
    /// <summary>Raised when a continuation follow-up response was malformed or invalid.</summary>
    public System.Action<LiveRequest>? OnRejectedFollowUp { get; set; }
    /// <summary>Telemetry callback receiving stage, start anchor, and detail.</summary>
    public System.Action<string, TimelineAnchor, string>? OnMetric { get; set; }

    /// <summary>Current monotonic turn epoch.</summary>
    public int Epoch { get { lock (_gate) return _epoch; } }
    /// <summary>True while awaiting transcript or terminal response for the active turn.</summary>
    public bool IsWaiting { get { lock (_gate) return _turn is not null; } }
    /// <summary>True while user speech is actively open.</summary>
    public bool IsSpeechOpen { get { lock (_gate) return _turn is { End: null, Parent: null }; } }

    /// <summary>Initializes a turn router using <paramref name="clock"/> and <paramref name="platform"/>.</summary>
    public LiveTurnRouter(INanoClock? clock = null, PlatformMode platform = PlatformMode.Windows)
    {
        _clock = clock ?? SystemNanoClock.Shared;
        _platform = platform;
    }

    /// <summary>True when <paramref name="request"/> belongs to the active epoch with no newer turn open.</summary>
    public bool IsCurrent(LiveRequest request)
    {
        ArgumentNullException.ThrowIfNull(request);
        lock (_gate)
        {
            return request.Epoch == _epoch && _turn is null;
        }
    }

    /// <summary>
    /// Opens a speech-free continuation turn bound to a real dispatched action outcome.
    /// Never synthesizes a user transcript.
    /// </summary>
    public async Task<LiveRequest?> NextAfterAsync(
        LiveRequest request,
        System.Action sendFollowUp,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(request);
        ArgumentNullException.ThrowIfNull(sendFollowUp);

        if (ct.IsCancellationRequested || request.CallId is null
            || !(request.Decision.IsDirect || request.Decision.Kind == LiveDecisionKind.Observe))
        {
            return null;
        }

        Turn follow;
        TaskCompletionSource<LiveRequest?> tcs;
        int budgetMs;
        lock (_gate)
        {
            if (request.Epoch != _epoch || _turn is not null)
            {
                return null;
            }
            tcs = new TaskCompletionSource<LiveRequest?>(TaskCreationOptions.RunContinuationsAsynchronously);
            follow = new Turn
            {
                Id = Guid.NewGuid().ToString(),
                Epoch = _epoch,
                Start = TimelineAnchor.Capture(_clock),
                StartedUptimeNs = _clock.NowUptimeNs,
                End = TimelineAnchor.Capture(_clock),
                Parent = request,
                Transcript = request.Utterance,
                Reply = tcs,
            };
            _turn = follow;
            budgetMs = Math.Max(_responseBudgetMs, 1400);
        }

        ArmWatchdog(follow, budgetMs);
        using CancellationTokenRegistration reg = ct.Register(() => Retire(follow, sendCancel: true, quarantine: true));

        try
        {
            sendFollowUp();
        }
        catch
        {
            Retire(follow, sendCancel: false, quarantine: false);
            return null;
        }

        return await tcs.Task.ConfigureAwait(false);
    }

    /// <summary>Supersedes any active turn, cancels any pending bare-verb timer, and advances the epoch.</summary>
    public void Supersede()
    {
        Turn? prior;
        CancellationTokenSource? bareCts = null;
        lock (_gate)
        {
            prior = _turn;
            if (prior is not null)
            {
                bareCts = DetachBareReleaseTimerLocked(prior);
            }
            _epoch++;
        }
        DisposeTimerCts(bareCts);
        if (prior is not null)
        {
            Retire(prior, sendCancel: true, quarantine: true);
        }
    }

    /// <summary>Resets router state completely (including seen IDs, negation carryover, timers, and overlap quarantine).</summary>
    public void Reset()
    {
        Turn? prior;
        CancellationTokenSource? bareCts = null;
        lock (_gate)
        {
            prior = _turn;
            if (prior is not null)
            {
                bareCts = DetachBareReleaseTimerLocked(prior);
            }
            _turn = null;
            _overlapQuarantine.Clear();
            _seen.Clear();
            _epoch = 0;
            _responseBudgetMs = 950;
            _lastNegationUptimeNs = 0;
        }
        DisposeTimerCts(bareCts);
        if (prior is not null)
        {
            DisposeTimerCts(prior.WatchdogCts);
            prior.Reply?.TrySetResult(null);
        }
    }

    /// <inheritdoc />
    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
        {
            return;
        }
        Reset();
    }

    /// <summary>Ingests a raw JSON realtime server event.</summary>
    public void IngestJson(string json)
    {
        if (string.IsNullOrEmpty(json))
        {
            return;
        }
        try
        {
            using var doc = JsonDocument.Parse(json, new JsonDocumentOptions { MaxDepth = 24 });
            Ingest(doc.RootElement);
        }
        catch (JsonException)
        {
        }
    }

    /// <summary>Ingests a parsed realtime server event.</summary>
    public void Ingest(JsonElement evt)
    {
        if (evt.ValueKind != JsonValueKind.Object)
        {
            return;
        }
        string? type = TryGetString(evt, "type");
        if (string.IsNullOrEmpty(type))
        {
            return;
        }

        string? itemId = TextRedaction.Trimmed(TryGetString(evt, "item_id"));
        if (itemId.Length == 0) itemId = null;

        if (type == "input_audio_buffer.speech_started")
        {
            Begin(itemId ?? Guid.NewGuid().ToString());
            return;
        }

        // Micro-pause safe late response.created check:
        // Only quarantine within the short 450ms overlap window for a retired pre-response turn.
        // Never allow stale cancelled responses from seconds ago to poison subsequent turns.
        if (type == "response.created"
            && evt.TryGetProperty("response", out JsonElement respObj)
            && respObj.ValueKind == JsonValueKind.Object
            && TryGetString(respObj, "id") is string createdRespId
            && createdRespId.Length > 0)
        {
            bool quarantined = false;
            lock (_gate)
            {
                if (!_seen.Contains(createdRespId))
                {
                    PruneQuarantineLocked(_clock.NowUptimeNs);
                    if (_overlapQuarantine.Count > 0)
                    {
                        _overlapQuarantine.RemoveAt(0);
                        RememberLocked(createdRespId);
                        if (_turn is { End: not null, ResponseId: null, Parent: null } overlapped)
                        {
                            overlapped.InvalidStream = true;
                            overlapped.ResponseId = createdRespId;
                        }
                        quarantined = true;
                    }
                }
            }
            if (quarantined)
            {
                return;
            }
        }

        Turn? active;
        lock (_gate)
        {
            active = _turn;
        }
        if (active is null)
        {
            return;
        }

        if (type.StartsWith("conversation.item.input_audio_transcription.", StringComparison.Ordinal)
            || type == "input_audio_buffer.speech_stopped")
        {
            if (active.Parent is not null || (itemId is not null && !string.Equals(itemId, active.Id, StringComparison.Ordinal)))
            {
                return;
            }
        }

        switch (type)
        {
            case "input_audio_buffer.speech_stopped":
            {
                bool marked = MarkSpeechEnded(active);
                if (marked)
                {
                    ArmWatchdog(active, 1800);
                }
                break;
            }

            case "conversation.item.input_audio_transcription.text":
            case "conversation.item.input_audio_transcription.delta":
            {
                string partialSnapshot;
                bool triggerStop = false;
                bool triggerImmediateRelease = false;
                string? releasePhrase = null;
                bool releaseHasTrailingSpeech = false;
                bool armBareRelease = false;
                string? bareReleasePhrase = null;
                bool triggerPrepare = false;
                string? earlyClause = null;
                bool tooLong = false;
                int turnEpoch;
                TimelineAnchor startAnchor;
                CancellationTokenSource? cancelBareCts = null;
                CancellationTokenSource? newBareCts = null;
                long nowNs = _clock.NowUptimeNs;

                lock (_gate)
                {
                    if (_turn != active || active.Transcript is not null || active.Failed) return;
                    string? delta = TryGetString(evt, "delta");
                    if (!string.IsNullOrEmpty(delta))
                    {
                        active.Partial.Append(delta);
                    }
                    else
                    {
                        active.Partial.Clear();
                        active.Partial.Append(TryGetString(evt, "text") ?? string.Empty);
                        active.Partial.Append(TryGetString(evt, "stash") ?? string.Empty);
                    }
                    if (active.Partial.Length > 4000)
                    {
                        tooLong = true;
                        partialSnapshot = string.Empty;
                        turnEpoch = active.Epoch;
                        startAnchor = active.Start;
                        cancelBareCts = DetachBareReleaseTimerLocked(active);
                    }
                    else
                    {
                        partialSnapshot = active.Partial.ToString();
                        turnEpoch = active.Epoch;
                        startAnchor = active.Start;
                        bool recentNegation = SpeechBargeIn.HasRecentNegation(_lastNegationUptimeNs, nowNs, NegationCarryoverSeconds);
                        if (recentNegation && !active.ReleaseSent)
                        {
                            active.NegationPoisoned = true;
                        }

                        // Layer 0: Emergency STOP ALWAYS wins at 0ms.
                        if (!active.StopSent
                            && (SpeechBargeIn.IsStop(partialSnapshot, partial: true)
                                || SpeechBargeIn.SplitStop(partialSnapshot, partial: true) is not null))
                        {
                            active.StopSent = true;
                            triggerStop = true;
                            cancelBareCts = DetachBareReleaseTimerLocked(active);
                        }
                        else if (!active.StopSent
                                 && SpeechBargeIn.SplitRelease(partialSnapshot, partial: true) is { } rel)
                        {
                            bool remainderIsStop = rel.Remainder.Length > 0
                                && (SpeechBargeIn.IsStop(rel.Remainder, partial: true)
                                    || SpeechBargeIn.SplitStop(rel.Remainder, partial: true) is not null);
                            bool remainderNegatesRelease = rel.Remainder.Length > 0
                                && !remainderIsStop
                                && (SpeechBargeIn.ContainsReleaseNegation(rel.Remainder)
                                    || SpeechBargeIn.EndsWithDanglingNegation(rel.Remainder));
                            bool hasTrailingNonRelease = rel.Remainder.Length > 0 && !remainderIsStop;

                            if (remainderNegatesRelease)
                            {
                                active.NegationPoisoned = true;
                                _lastNegationUptimeNs = nowNs;
                                cancelBareCts = DetachBareReleaseTimerLocked(active);
                            }

                            if (!active.ReleaseSent && !active.NegationPoisoned && !(ProtectsDictation?.Invoke() ?? false) && IsListening)
                            {
                                bool selfContained = SpeechBargeIn.IsSelfContainedRelease(rel.Release);
                                bool bareUnterminated = !selfContained && SpeechBargeIn.IsBareUnterminatedRelease(partialSnapshot);
                                if (selfContained || !bareUnterminated)
                                {
                                    // Unambiguous self-contained release or punctuated/multi-clause release:
                                    // fire immediately at 0ms (unless remainder is negation, which already poisoned above).
                                    if (!hasTrailingNonRelease || selfContained)
                                    {
                                        cancelBareCts = DetachBareReleaseTimerLocked(active);
                                        active.ReleaseSent = true;
                                        triggerImmediateRelease = true;
                                        releasePhrase = rel.Release;
                                        releaseHasTrailingSpeech = hasTrailingNonRelease;
                                    }
                                    else
                                    {
                                        // Trailing non-release word after bare verb: cancel timer and wait for final.
                                        cancelBareCts = DetachBareReleaseTimerLocked(active);
                                    }
                                }
                                else if (!hasTrailingNonRelease)
                                {
                                    // Bare unterminated verb ("松手"/"松开"/"let go"/"release"): 140ms stabilization window.
                                    if (active.BareReleaseCts is null
                                        || !string.Equals(active.BareReleaseCandidate, partialSnapshot, StringComparison.Ordinal))
                                    {
                                        cancelBareCts = DetachBareReleaseTimerLocked(active);
                                        newBareCts = new CancellationTokenSource();
                                        active.BareReleaseCts = newBareCts;
                                        active.BareReleaseCandidate = partialSnapshot;
                                        active.BareReleasePhrase = rel.Release;
                                        armBareRelease = true;
                                        bareReleasePhrase = rel.Release;
                                    }
                                }
                                else
                                {
                                    cancelBareCts = DetachBareReleaseTimerLocked(active);
                                }
                            }
                            else if (active.NegationPoisoned || hasTrailingNonRelease)
                            {
                                cancelBareCts = DetachBareReleaseTimerLocked(active);
                            }

                            // Mandatory release.Remainder STOP check (0ms priority).
                            if (remainderIsStop)
                            {
                                active.StopSent = true;
                                triggerStop = true;
                                cancelBareCts ??= DetachBareReleaseTimerLocked(active);
                            }
                            else if (!triggerImmediateRelease && !active.ReleaseSent && active.End is null && TextRedaction.Trimmed(partialSnapshot).Length > 0)
                            {
                                triggerPrepare = true;
                                if (!active.EarlyClauseDispatched && active.Parent is null && active.Transcript is null)
                                {
                                    earlyClause = LiveEarlyClauseGate.SafeLeadingClause(partialSnapshot);
                                    if (earlyClause is not null)
                                    {
                                        active.EarlyClauseDispatched = true;
                                    }
                                }
                            }
                        }
                        else if (!active.StopSent)
                        {
                            // Any partial update no longer matching bare unterminated release cancels the 140ms timer immediately.
                            if (active.BareReleaseCts is not null)
                            {
                                cancelBareCts = DetachBareReleaseTimerLocked(active);
                            }
                            if (!active.ReleaseSent
                                && (SpeechBargeIn.ContainsReleaseNegation(partialSnapshot)
                                    || SpeechBargeIn.EndsWithDanglingNegation(partialSnapshot)))
                            {
                                active.NegationPoisoned = true;
                                _lastNegationUptimeNs = nowNs;
                            }
                            if (active.End is null && TextRedaction.Trimmed(partialSnapshot).Length > 0)
                            {
                                triggerPrepare = true;
                                if (!active.EarlyClauseDispatched && active.Parent is null && active.Transcript is null)
                                {
                                    earlyClause = LiveEarlyClauseGate.SafeLeadingClause(partialSnapshot);
                                    if (earlyClause is not null)
                                    {
                                        active.EarlyClauseDispatched = true;
                                    }
                                }
                            }
                        }
                    }
                }

                DisposeTimerCts(cancelBareCts);
                if (tooLong)
                {
                    Retire(active, sendCancel: true, quarantine: true);
                    OnSettled?.Invoke();
                    return;
                }

                OnHeard?.Invoke(TextRedaction.Redact(partialSnapshot));
                if (triggerImmediateRelease && releasePhrase is not null)
                {
                    OnLiveMouseRelease?.Invoke(releasePhrase, true, releaseHasTrailingSpeech);
                }
                if (armBareRelease && newBareCts is not null && bareReleasePhrase is not null)
                {
                    StartBareReleaseTimer(active, newBareCts, bareReleasePhrase);
                }
                if (triggerStop)
                {
                    OnStop?.Invoke();
                }
                else if (triggerPrepare)
                {
                    OnPrepare?.Invoke();
                    OnSpeechPartial?.Invoke(turnEpoch, partialSnapshot);
                    if (earlyClause is not null)
                    {
                        OnEarlyClause?.Invoke(turnEpoch, earlyClause, startAnchor);
                    }
                }
                break;
            }

            case "conversation.item.input_audio_transcription.failed":
            case "conversation.item.input_audio_transcription.completed":
            {
                bool failed = type.EndsWith(".failed", StringComparison.Ordinal);
                string transcript = TextRedaction.Trimmed(TryGetString(evt, "transcript"));
                bool invalidText = failed || transcript.Length is 0 or > 4000
                    || !string.Equals(transcript, TextRedaction.Redact(transcript), StringComparison.Ordinal);
                bool isStop = !invalidText && (SpeechBargeIn.IsStop(transcript, partial: false)
                    || SpeechBargeIn.SplitStop(transcript, partial: false) is not null);
                bool stopNotYetSent = false;
                bool triggerFinalRelease = false;
                string? finalReleasePhrase = null;
                bool finalReleaseHasTrailing = false;
                bool settleAfterReleaseOnly = false;
                bool remainderIsStop = false;
                bool hasRespId = false;
                int budgetMs;
                CancellationTokenSource? cancelBareCts = null;
                long nowNs = _clock.NowUptimeNs;

                lock (_gate)
                {
                    if (_turn != active || active.Transcript is not null || active.Failed) return;
                    cancelBareCts = DetachBareReleaseTimerLocked(active);
                    if (invalidText)
                    {
                        active.Failed = true;
                    }
                    else if (isStop)
                    {
                        stopNotYetSent = !active.StopSent;
                    }
                    else
                    {
                        if (SpeechBargeIn.HasRecentNegation(_lastNegationUptimeNs, nowNs, NegationCarryoverSeconds) && !active.ReleaseSent)
                        {
                            active.NegationPoisoned = true;
                        }
                        if (SpeechBargeIn.ContainsReleaseNegation(transcript) || SpeechBargeIn.EndsWithDanglingNegation(transcript))
                        {
                            _lastNegationUptimeNs = nowNs;
                            if (!active.ReleaseSent)
                            {
                                active.NegationPoisoned = true;
                            }
                        }

                        if (SpeechBargeIn.SplitRelease(transcript, partial: false) is { } rel)
                        {
                            remainderIsStop = rel.Remainder.Length > 0
                                && (SpeechBargeIn.IsStop(rel.Remainder, partial: false)
                                    || SpeechBargeIn.SplitStop(rel.Remainder, partial: false) is not null);
                            finalReleaseHasTrailing = rel.Remainder.Length > 0 && !remainderIsStop;

                            bool canReleaseNow = !active.ReleaseSent && !active.NegationPoisoned && !(ProtectsDictation?.Invoke() ?? false) && IsListening;
                            if (canReleaseNow)
                            {
                                active.ReleaseSent = true;
                                triggerFinalRelease = true;
                                finalReleasePhrase = rel.Release;
                            }

                            if (active.ReleaseSent && rel.Remainder.Length == 0)
                            {
                                settleAfterReleaseOnly = true;
                            }
                            else if (active.ReleaseSent && remainderIsStop)
                            {
                                stopNotYetSent = !active.StopSent;
                                active.StopSent = true;
                            }
                            else if (active.ReleaseSent)
                            {
                                active.Transcript = rel.Remainder;
                            }
                            else
                            {
                                active.Transcript = transcript;
                            }
                        }
                        else
                        {
                            active.Transcript = transcript;
                        }
                    }
                    hasRespId = active.ResponseId is not null;
                    budgetMs = hasRespId ? Math.Max(_responseBudgetMs, 1800) : _responseBudgetMs;
                }

                DisposeTimerCts(cancelBareCts);
                if (!invalidText)
                {
                    OnHeard?.Invoke(transcript);
                }
                if (triggerFinalRelease && finalReleasePhrase is not null)
                {
                    OnLiveMouseRelease?.Invoke(finalReleasePhrase, false, finalReleaseHasTrailing);
                }
                if (isStop || remainderIsStop)
                {
                    Retire(active, sendCancel: true, quarantine: true);
                    if (stopNotYetSent) OnStop?.Invoke();
                    OnSettled?.Invoke();
                    return;
                }
                if (settleAfterReleaseOnly)
                {
                    Retire(active, sendCancel: true, quarantine: true);
                    OnSettled?.Invoke();
                    return;
                }
                if (active.End is null)
                {
                    MarkSpeechEnded(active);
                }
                ArmWatchdog(active, budgetMs);
                Resolve(active, timedOut: false);
                break;
            }

            case "response.created":
            {
                if (!evt.TryGetProperty("response", out JsonElement resp) || resp.ValueKind != JsonValueKind.Object) return;
                string? id = TryGetString(resp, "id");
                if (string.IsNullOrEmpty(id)) return;
                bool accepted = false;
                int budgetMs;
                lock (_gate)
                {
                    if (_turn != active || _seen.Contains(id) || active.ResponseId is not null || active.ResultJson is not null)
                    {
                        return;
                    }
                    if (active.End is null)
                    {
                        // Late reply from an earlier response arriving while new speech is open must be ignored.
                        RememberLocked(id);
                        return;
                    }
                    active.ResponseId = id;
                    accepted = true;
                    budgetMs = Math.Max(_responseBudgetMs, 1800);
                }
                if (accepted)
                {
                    ArmWatchdog(active, budgetMs);
                }
                break;
            }

            case "response.output_item.added":
            case "response.output_item.done":
            case "response.function_call_arguments.delta":
            case "response.function_call_arguments.done":
            case "response.text.delta":
            case "response.output_text.delta":
            case "response.text.done":
            case "response.output_text.done":
            {
                lock (_gate)
                {
                    if (_turn != active
                        || TryGetString(evt, "response_id") != active.ResponseId
                        || active.ResultJson is not null
                        || active.InvalidStream)
                    {
                        return;
                    }

                    JsonElement item = evt.TryGetProperty("item", out JsonElement itemEl) && itemEl.ValueKind == JsonValueKind.Object
                        ? itemEl
                        : default;
                    if (evt.TryGetProperty("output_index", out JsonElement idxEl) && idxEl.TryGetInt32(out int idx))
                    {
                        if (idx is < 0 or > 3) { active.InvalidStream = true; return; }
                        bool isTool = type.Contains("function_call_arguments", StringComparison.Ordinal)
                            || (item.ValueKind == JsonValueKind.Object && TryGetString(item, "type") == "function_call");
                        int? other = isTool ? active.MessageIndex : active.ToolIndex;
                        int? own = isTool ? active.ToolIndex : active.MessageIndex;
                        if (other == idx || (own.HasValue && own != idx)) { active.InvalidStream = true; return; }
                        if (isTool) active.ToolIndex = idx;
                        else active.MessageIndex = idx;
                    }
                    if (type == "response.output_item.done"
                        && item.ValueKind == JsonValueKind.Object
                        && TryGetString(item, "status") is string st && st != "completed")
                    {
                        active.InvalidStream = true;
                        return;
                    }
                    if (type is "response.function_call_arguments.done" or "response.output_item.done")
                    {
                        string? args = TryGetString(evt, "arguments")
                            ?? (item.ValueKind == JsonValueKind.Object ? TryGetString(item, "arguments") : null);
                        if (!string.IsNullOrWhiteSpace(args))
                        {
                            if (active.CommittedArguments is not null
                                && !string.Equals(TextRedaction.Trimmed(active.CommittedArguments), TextRedaction.Trimmed(args), StringComparison.Ordinal))
                            {
                                active.InvalidStream = true;
                            }
                            active.CommittedArguments = args;
                        }
                    }
                    if (type is "response.text.done" or "response.output_text.done")
                    {
                        active.CommittedText = TryGetString(evt, "text");
                    }
                    try
                    {
                        active.Stream.Ingest(evt);
                    }
                    catch (Exception ex) when (ex is DiveError or ModelFormatError)
                    {
                        active.InvalidStream = true;
                    }
                }
                break;
            }

            case "response.done":
            {
                if (!evt.TryGetProperty("response", out JsonElement resp) || resp.ValueKind != JsonValueKind.Object) return;
                string? id = TryGetString(resp, "id");
                if (string.IsNullOrEmpty(id)) return;
                string? status = TryGetString(resp, "status");
                bool cancelled = status is "cancelled" or "canceled";
                bool isParentNull;
                lock (_gate)
                {
                    if (_turn != active || !string.Equals(id, active.ResponseId, StringComparison.Ordinal) || active.ResultJson is not null)
                    {
                        return;
                    }
                    active.ResultJson = resp.GetRawText();
                    isParentNull = active.Parent is null;
                }
                if (cancelled)
                {
                    Retire(active, sendCancel: false, quarantine: false);
                    if (isParentNull) OnSettled?.Invoke();
                    return;
                }
                Resolve(active, timedOut: false);
                break;
            }
        }
    }

    private void Begin(string id)
    {
        Turn? prior;
        CancellationTokenSource? priorBareCts = null;
        lock (_gate)
        {
            if (string.IsNullOrEmpty(id) || string.Equals(id, _turn?.Id, StringComparison.Ordinal) || _seen.Contains(id))
            {
                return;
            }
            PruneQuarantineLocked(_clock.NowUptimeNs);
            prior = _turn;
            if (prior is not null)
            {
                priorBareCts = DetachBareReleaseTimerLocked(prior);
            }
            _epoch++;
            _turn = new Turn
            {
                Id = id,
                Epoch = _epoch,
                Start = TimelineAnchor.Capture(_clock),
                StartedUptimeNs = _clock.NowUptimeNs,
            };
        }

        DisposeTimerCts(priorBareCts);
        if (prior is not null)
        {
            // Retire detached prior turn cleanly outside the lock.
            DisposeTimerCts(prior.WatchdogCts);
            bool shouldCancel = prior.End is not null && prior.ResultJson is null;
            if (shouldCancel && prior.ResponseId is null && prior.Parent is null)
            {
                long nowNs = _clock.NowUptimeNs;
                lock (_gate)
                {
                    _overlapQuarantine.Add((nowNs, nowNs + MicroPauseQuarantineNs));
                }
            }
            lock (_gate)
            {
                if (prior.ResponseId is not null) RememberLocked(prior.ResponseId);
                RememberLocked(prior.Id);
            }
            prior.Reply?.TrySetResult(null);
            prior.Reply = null;
            if (shouldCancel) OnCancelResponse?.Invoke();
        }
        OnSpeech?.Invoke();
    }

    private bool MarkSpeechEnded(Turn active)
    {
        long nowNs = _clock.NowUptimeNs;
        bool newlyEnded = false;
        lock (_gate)
        {
            if (_turn != active || active.End is not null)
            {
                return false;
            }
            active.End = TimelineAnchor.Capture(_clock);
            // If speech lasted >= 400ms, any pre-turn orphaned cancel is already past RTT.
            if (nowNs - active.StartedUptimeNs >= SustainedSpeechClearNs)
            {
                _overlapQuarantine.RemoveAll(q => q.CreatedNs <= active.StartedUptimeNs);
            }
            newlyEnded = true;
        }
        if (newlyEnded)
        {
            OnSpeechEnd?.Invoke();
        }
        return newlyEnded;
    }

    private void Retire(Turn active, bool sendCancel, bool quarantine)
    {
        bool wasActive;
        bool emitCancel = false;
        CancellationTokenSource? bareCts = null;
        lock (_gate)
        {
            if (_turn != active)
            {
                return;
            }
            wasActive = true;
            bareCts = DetachBareReleaseTimerLocked(active);
            emitCancel = sendCancel && active.End is not null && active.ResultJson is null;
            if (quarantine && emitCancel && active.ResponseId is null && active.Parent is null)
            {
                long nowNs = _clock.NowUptimeNs;
                PruneQuarantineLocked(nowNs);
                _overlapQuarantine.Add((nowNs, nowNs + MicroPauseQuarantineNs));
            }
            if (active.ResponseId is not null) RememberLocked(active.ResponseId);
            RememberLocked(active.Id);
            _turn = null;
        }

        DisposeTimerCts(bareCts);
        if (!wasActive)
        {
            return;
        }
        DisposeTimerCts(active.WatchdogCts);
        active.WatchdogCts = null;
        active.Reply?.TrySetResult(null);
        active.Reply = null;
        if (emitCancel)
        {
            OnCancelResponse?.Invoke();
        }
    }

    private CancellationTokenSource? DetachBareReleaseTimerLocked(Turn turn)
    {
        CancellationTokenSource? cts = turn.BareReleaseCts;
        turn.BareReleaseCts = null;
        turn.BareReleaseCandidate = null;
        turn.BareReleasePhrase = null;
        return cts;
    }

    private static void DisposeTimerCts(CancellationTokenSource? cts)
    {
        if (cts is null)
        {
            return;
        }
        try { cts.Cancel(); } catch (ObjectDisposedException) { }
        try { cts.Dispose(); } catch (ObjectDisposedException) { }
    }

    private void StartBareReleaseTimer(Turn active, CancellationTokenSource cts, string phrase)
    {
        CancellationToken token = cts.Token;
        _ = Task.Run(async () =>
        {
            try
            {
                await _clock.DelayAsync(TimeSpan.FromMilliseconds(BareVerbStabilizationMs), token).ConfigureAwait(false);
                bool shouldFire = false;
                CancellationTokenSource? detach = null;
                long nowNs = _clock.NowUptimeNs;
                lock (_gate)
                {
                    if (!ReferenceEquals(active.BareReleaseCts, cts))
                    {
                        return;
                    }
                    detach = DetachBareReleaseTimerLocked(active);
                    string latestPartial = active.Partial.ToString();
                    // Re-check ALL 7 conditions on fire:
                    // 1) active/listening & not disposed
                    // 2) turnEpoch == _epoch && itemId == activeItemId
                    // 3) !ProtectsDictation
                    // 4) !negationPoisoned
                    // 5) !HasRecentNegation(1.5s)
                    // 6) no trailing non-release words
                    // 7) phrase still bare unterminated release (and not stopped/released/finalized)
                    bool cond1ActiveListening = Volatile.Read(ref _disposed) == 0 && IsListening && ReferenceEquals(_turn, active);
                    bool cond2EpochAndItem = active.Epoch == _epoch && string.Equals(active.Id, _turn?.Id, StringComparison.Ordinal);
                    bool cond3NotDictating = !(ProtectsDictation?.Invoke() ?? false);
                    bool cond4NotPoisoned = !active.NegationPoisoned && !active.StopSent && !active.ReleaseSent && !active.Failed && active.Transcript is null;
                    bool cond5NoRecentNeg = !SpeechBargeIn.HasRecentNegation(_lastNegationUptimeNs, nowNs, NegationCarryoverSeconds);
                    var split = SpeechBargeIn.SplitRelease(latestPartial, partial: true);
                    bool cond6NoTrailing = split is { } s && s.Remainder.Length == 0;
                    bool cond7StillBare = SpeechBargeIn.IsBareUnterminatedRelease(latestPartial);
                    if (cond1ActiveListening && cond2EpochAndItem && cond3NotDictating && cond4NotPoisoned && cond5NoRecentNeg && cond6NoTrailing && cond7StillBare)
                    {
                        active.ReleaseSent = true;
                        shouldFire = true;
                    }
                }
                DisposeTimerCts(detach);
                if (shouldFire)
                {
                    OnLiveMouseRelease?.Invoke(phrase, true, false);
                }
            }
            catch (OperationCanceledException)
            {
            }
            catch (ObjectDisposedException)
            {
            }
        });
    }

    private void ArmWatchdog(Turn active, int ms)
    {
        CancellationTokenSource? oldCts;
        var cts = new CancellationTokenSource();
        CancellationToken token = cts.Token;
        lock (_gate)
        {
            if (_turn != active)
            {
                cts.Dispose();
                return;
            }
            oldCts = active.WatchdogCts;
            active.WatchdogCts = cts;
        }
        if (oldCts is not null)
        {
            try { oldCts.Cancel(); } catch (ObjectDisposedException) { }
            try { oldCts.Dispose(); } catch (ObjectDisposedException) { }
        }

        _ = Task.Run(async () =>
        {
            try
            {
                await _clock.DelayAsync(TimeSpan.FromMilliseconds(Math.Max(50, ms)), token).ConfigureAwait(false);
                if (!token.IsCancellationRequested)
                {
                    Resolve(active, timedOut: true);
                }
            }
            catch (OperationCanceledException)
            {
            }
            catch (ObjectDisposedException)
            {
            }
        });
    }

    private void Resolve(Turn active, bool timedOut)
    {
        TimelineAnchor elapsed;
        bool shouldNotifySettled;
        lock (_gate)
        {
            if (_turn != active || (!timedOut && !((active.Failed || active.Transcript is not null) && active.ResultJson is not null)))
            {
                return;
            }
            elapsed = active.End ?? active.Start;
            shouldNotifySettled = active.Parent is null;
        }

        if (timedOut)
        {
            // CRITICAL: timed-out turns NEVER push into _overlapQuarantine (no unassignedResponses poisoning!).
            Retire(active, sendCancel: true, quarantine: false);
        }
        else
        {
            CancellationTokenSource? watchdogCts;
            lock (_gate)
            {
                int elapsedMs = elapsed.ElapsedMs(_clock);
                _responseBudgetMs = Math.Clamp((_responseBudgetMs * 3 + elapsedMs * 2 + 160) / 4, 650, 1800);
                if (active.ResponseId is not null) RememberLocked(active.ResponseId);
                RememberLocked(active.Id);
                watchdogCts = active.WatchdogCts;
                active.WatchdogCts = null;
                _turn = null;
            }
            DisposeTimerCts(watchdogCts);
        }

        try
        {
            ResolvePayload(active, timedOut, elapsed);
        }
        finally
        {
            active.Reply?.TrySetResult(null);
            active.Reply = null;
            if (shouldNotifySettled)
            {
                int currentEpoch;
                bool idle;
                lock (_gate)
                {
                    currentEpoch = _epoch;
                    idle = _turn is null;
                }
                if (active.Epoch == currentEpoch && idle)
                {
                    OnSettled?.Invoke();
                }
            }
        }
    }

    private void ResolvePayload(Turn active, bool timedOut, TimelineAnchor elapsed)
    {
        using JsonDocument? respDoc = string.IsNullOrEmpty(active.ResultJson) ? null : TryParseDoc(active.ResultJson);
        JsonElement response = respDoc?.RootElement ?? default;
        string? respStatus = response.ValueKind == JsonValueKind.Object ? TryGetString(response, "status") : null;

        var calls = new List<JsonElement>();
        var messages = new List<JsonElement>();
        bool hasOutputArray = response.ValueKind == JsonValueKind.Object
            && response.TryGetProperty("output", out JsonElement outputEl)
            && outputEl.ValueKind == JsonValueKind.Array;
        int outputCount = 0;
        bool unique = true;

        if (hasOutputArray)
        {
            JsonElement outputArr = response.GetProperty("output");
            foreach (JsonElement elem in outputArr.EnumerateArray())
            {
                outputCount++;
                string? itemType = elem.ValueKind == JsonValueKind.Object ? TryGetString(elem, "type") : null;
                string itemStatus = elem.ValueKind == JsonValueKind.Object ? (TryGetString(elem, "status") ?? "completed") : string.Empty;
                if (itemStatus != "completed") unique = false;
                if (itemType == "function_call") calls.Add(elem);
                else if (itemType == "message")
                {
                    string role = TryGetString(elem, "role") ?? "assistant";
                    if (role != "assistant") unique = false;
                    messages.Add(elem);
                }
                else unique = false;
            }
            if (outputCount != calls.Count + messages.Count || messages.Count > 1 || calls.Count > 1)
            {
                unique = false;
            }
            if (active.ToolIndex.HasValue && calls.Count > 0)
            {
                int ti = active.ToolIndex.Value;
                if (ti < 0 || ti >= outputCount) unique = false;
                else if (TryGetString(outputArr[ti], "type") != "function_call") unique = false;
            }
        }

        JsonElement primaryItem = calls.Count > 0 ? calls[0] : (messages.Count > 0 ? messages[0] : default);
        LiveDecision? decision = null;
        string? callId = null;

        if (!active.InvalidStream && respStatus == "completed" && unique && (!hasOutputArray || outputCount > 0))
        {
            string? primaryType = primaryItem.ValueKind == JsonValueKind.Object ? TryGetString(primaryItem, "type") : null;
            if (primaryType == "function_call" || (primaryItem.ValueKind == JsonValueKind.Undefined && active.Stream.Name.Length > 0))
            {
                string fnName = (primaryItem.ValueKind == JsonValueKind.Object ? TryGetString(primaryItem, "name") : null) ?? active.Stream.Name;
                string? cid = (primaryItem.ValueKind == JsonValueKind.Object ? TryGetString(primaryItem, "call_id") : null) ?? active.Stream.CallId;
                if (cid is { Length: >= 1 and <= 256 }
                    && (active.Stream.CallId is null || string.Equals(active.Stream.CallId, cid, StringComparison.Ordinal))
                    && (active.Stream.Name.Length == 0 || string.Equals(active.Stream.Name, fnName, StringComparison.Ordinal)))
                {
                    bool alreadySeen;
                    lock (_gate)
                    {
                        alreadySeen = _seen.Contains(cid);
                        if (!alreadySeen) RememberLocked(cid);
                    }
                    if (!alreadySeen)
                    {
                        callId = cid;
                        string rawArgs = primaryItem.ValueKind == JsonValueKind.Object
                            ? (primaryItem.TryGetProperty("arguments", out JsonElement aEl) && aEl.ValueKind == JsonValueKind.Null ? "null" : TextRedaction.Trimmed(TryGetString(primaryItem, "arguments")))
                            : string.Empty;
                        string committed = TextRedaction.Trimmed(active.CommittedArguments);
                        string approved = rawArgs.Length > 0 ? rawArgs : committed;
                        if (approved.Length > 0)
                        {
                            LiveDecision? decoded = LiveDecision.Decode(approved, fnName, _platform);
                            if (committed.Length == 0 || Equals(LiveDecision.Decode(committed, fnName, _platform), decoded))
                            {
                                decision = decoded;
                            }
                        }
                        else
                        {
                            LiveDecision? fallback = LiveDecision.Decode(active.Stream.Arguments, fnName, _platform);
                            if (fallback?.Kind is LiveDecisionKind.Answer or LiveDecisionKind.Ask)
                            {
                                decision = fallback;
                            }
                        }
                    }
                }
            }
            else if ((primaryItem.ValueKind == JsonValueKind.Undefined || primaryType == "message")
                && active.Stream.CallId is null && active.Stream.Name.Length == 0)
            {
                string? rawText = null;
                if (primaryItem.ValueKind == JsonValueKind.Object
                    && primaryItem.TryGetProperty("content", out JsonElement contentArr)
                    && contentArr.ValueKind == JsonValueKind.Array
                    && contentArr.GetArrayLength() == 1)
                {
                    rawText = TryGetString(contentArr[0], "text");
                }
                rawText ??= active.CommittedText;
                if (!string.IsNullOrEmpty(rawText))
                {
                    decision = LiveDecision.Decode(rawText, null, _platform);
                }
            }
        }

        if (active.Parent is LiveRequest parent)
        {
            if (timedOut || callId is null) return;
            if (decision is null || decision.Kind is LiveDecisionKind.Steer or LiveDecisionKind.Status or LiveDecisionKind.Resume)
            {
                OnRejectedFollowUp?.Invoke(parent with
                {
                    Decision = new LiveDecision { Kind = LiveDecisionKind.Ask, Text = "回看结果不明确" },
                    CallId = callId,
                });
                return;
            }
            OnMetric?.Invoke("live.next", elapsed, decision.Kind.ToWireName());
            active.Reply?.TrySetResult(parent with { Decision = decision, CallId = callId });
            return;
        }

        if (active.StopSent)
        {
            return;
        }
        if (decision?.Kind is LiveDecisionKind.Finish or LiveDecisionKind.Observe)
        {
            decision = null;
        }

        if (active.Transcript is not string transcript)
        {
            string message = decision?.Kind == LiveDecisionKind.Ask && decision.Text.Length > 0
                ? decision.Text
                : "没有听清完整指令，请再说一次。";
            OnMetric?.Invoke("live.missing", elapsed, "无有效原话，未执行");
            if (callId is not null)
            {
                OnRequest?.Invoke(new LiveRequest
                {
                    Epoch = active.Epoch,
                    Utterance = string.Empty,
                    Decision = new LiveDecision { Kind = LiveDecisionKind.Ask, Text = message },
                    CallId = callId,
                    Anchor = active.Start,
                });
            }
            else
            {
                OnMissingSpeech?.Invoke(message);
            }
            return;
        }

        if (decision is null)
        {
            string fnName = (primaryItem.ValueKind == JsonValueKind.Object ? TryGetString(primaryItem, "name") : null) ?? active.Stream.Name;
            string rawArgs = TextRedaction.Trimmed((primaryItem.ValueKind == JsonValueKind.Object ? TryGetString(primaryItem, "arguments") : null) ?? active.CommittedArguments);
            bool argsMissing = rawArgs.Length == 0 || TryParseDoc(rawArgs) is null;
            string msgProse = TextRedaction.Trimmed(active.CommittedText);
            bool plainProse = calls.Count == 0 && messages.Count == 1 && callId is null
                && active.Stream.CallId is null && active.Stream.Name.Length == 0
                && msgProse.Length > 0 && !msgProse.StartsWith('{') && !msgProse.StartsWith('[');
            bool recoverable = (timedOut && active.ResultJson is null)
                || (respStatus == "completed" && ((hasOutputArray && outputCount == 0) || plainProse || (calls.Count == 1 && callId is not null && argsMissing)));
            bool badPerform = fnName == LiveDecisionKind.Perform.ToWireName()
                && respStatus == "completed" && calls.Count == 1 && callId is not null
                && !JsonDuplicateKeyScanner.HasDuplicateTopLevelKeys(rawArgs)
                && string.Equals(rawArgs, TextRedaction.Redact(rawArgs), StringComparison.Ordinal);

            if (unique && (recoverable || badPerform) && !active.InvalidStream && !active.Failed
                && (fnName.Length == 0
                    || fnName == LiveDecisionKind.Delegate.ToWireName()
                    || fnName == LiveDecisionKind.Steer.ToWireName()
                    || fnName == LiveDecisionKind.Perform.ToWireName()))
            {
                MenuIntent? closeChord = fnName == LiveDecisionKind.Perform.ToWireName()
                    ? LiveOperation.ProposedCloseChord(rawArgs)
                    : null;
                string note = closeChord.HasValue ? "模型提议了受限关闭快捷键，转交本机核验原话后受控处理"
                    : timedOut ? "答复超时，使用完整原话重新判断"
                    : plainProse ? "实时模型返回纯文本未调工具，使用完整原话重新判断"
                    : "工具参数不完整，使用完整原话重新判断";
                OnMetric?.Invoke("live.recover", elapsed, note);
                OnRequest?.Invoke(new LiveRequest
                {
                    Epoch = active.Epoch,
                    Utterance = transcript,
                    Decision = new LiveDecision
                    {
                        Kind = LiveDecisionKind.Delegate,
                        Text = transcript,
                        NeedsIntentReview = true,
                        ProposedCloseChord = closeChord,
                    },
                    CallId = callId,
                    Anchor = active.Start,
                });
                return;
            }

            string message = timedOut ? "实时模型未及时回复，未操作。请再说一次。" : "没有收到完整答复，未操作。请再说一次。";
            string reason = timedOut ? "回复超时"
                : active.InvalidStream ? "流式调用事件冲突"
                : respStatus != "completed" ? "模型未正常结束"
                : !unique ? "返回多项冲突的工具或消息"
                : callId is null ? "缺少有效调用标识或消息"
                : $"参数未通过校验({(fnName.Length == 0 ? "msg" : fnName)}:{LiveDecision.DiagnoseFailure(rawArgs, fnName.Length == 0 ? null : fnName)})";
            OnMetric?.Invoke("live.incomplete", elapsed, reason);
            if (callId is not null)
            {
                OnRequest?.Invoke(new LiveRequest
                {
                    Epoch = active.Epoch,
                    Utterance = transcript,
                    Decision = new LiveDecision { Kind = LiveDecisionKind.Ask, Text = message },
                    CallId = callId,
                    Anchor = active.Start,
                });
            }
            else
            {
                OnMissingSpeech?.Invoke(message);
            }
            return;
        }

        OnMetric?.Invoke("live.route", elapsed, decision.Kind.ToWireName());
        OnRequest?.Invoke(new LiveRequest
        {
            Epoch = active.Epoch,
            Utterance = transcript,
            Decision = decision,
            CallId = callId,
            Anchor = active.Start,
        });
    }

    private void PruneQuarantineLocked(long nowNs) =>
        _overlapQuarantine.RemoveAll(q => q.ExpiresNs <= nowNs);

    private void RememberLocked(string id)
    {
        if (_seen.Contains(id))
        {
            return;
        }
        _seen.Add(id);
        if (_seen.Count > MaxSeenIds)
        {
            _seen.RemoveAt(0);
        }
    }

    private static JsonDocument? TryParseDoc(string json)
    {
        try
        {
            return JsonDocument.Parse(json, new JsonDocumentOptions { MaxDepth = 24 });
        }
        catch (JsonException)
        {
            return null;
        }
    }

    private static string? TryGetString(JsonElement obj, string name) =>
        obj.TryGetProperty(name, out JsonElement el) && el.ValueKind == JsonValueKind.String
            ? el.GetString()
            : null;
}
