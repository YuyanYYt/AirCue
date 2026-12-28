using System.Globalization;
using System.Text.Json;
using AirCue.Core.Domain;
using AirCue.Core.Storage;

namespace AirCue.Core.Live;

/// <summary>
/// Scopes tool results and server acknowledgements to a single realtime channel.
/// Raw provider call IDs, payloads, and unredacted error text never enter diagnostics.
/// Mirrors macOS <c>LiveToolReceipts</c> in <c>Sources/LiveToolReceipts.swift</c>.
/// </summary>
public sealed class LiveToolReceipts
{
    private const int MaxTrackedCalls = 128;
    private const int MaxPendingEntries = 64;

    private sealed record PendingEntry(
        string EventId,
        string CallId,
        Guid? JobId,
        TimelineAnchor SentAt,
        Dictionary<string, string> Tags);

    private sealed class JobEntry
    {
        public required Guid Id { get; init; }
        public required int Epoch { get; init; }
        public required string? CallId { get; init; }
        public required Dictionary<string, string> Tags { get; init; }
        public bool Confirmed { get; set; }
        public Dictionary<string, object?>? Result { get; set; }
    }

    private readonly List<PendingEntry> _pending = [];
    private readonly List<JobEntry> _jobs = [];
    private readonly Dictionary<string, int> _numbers = new(StringComparer.Ordinal);
    private readonly HashSet<string> _advertised = new(StringComparer.Ordinal);
    private readonly HashSet<string> _arguments = new(StringComparer.Ordinal);
    // Consumed call IDs stay retired even after delivery failure so duplicate acks never reopen a function.
    private readonly HashSet<string> _consumed = new(StringComparer.Ordinal);
    private int _sequence;

    /// <summary>Callback receiving redacted diagnostic telemetry.</summary>
    public Action<string, TimelineAnchor, string, IReadOnlyDictionary<string, string>>? Report { get; set; }

    /// <summary>Produces non-PII diagnostic tags for <paramref name="request"/>.</summary>
    public Dictionary<string, string> BuildTags(LiveRequest request)
    {
        ArgumentNullException.ThrowIfNull(request);
        var fields = new Dictionary<string, string>(StringComparer.Ordinal)
        {
            ["turn"] = request.Epoch.ToString(CultureInfo.InvariantCulture),
            ["decision"] = request.Decision.Kind.ToWireName(),
        };
        if (request.CallId is not null)
        {
            fields["call"] = AssignAliasNumber(request.CallId);
        }
        return fields;
    }

    /// <summary>Clears all session-scoped tracking and reports any unconfirmed receipts.</summary>
    public void Reset()
    {
        foreach (PendingEntry entry in _pending)
        {
            Report?.Invoke("live.receipt.unconfirmed", entry.SentAt, "连接结束时未收到服务端确认", entry.Tags);
        }
        _pending.Clear();
        _jobs.Clear();
        _numbers.Clear();
        _advertised.Clear();
        _arguments.Clear();
        _consumed.Clear();
        _sequence = 0;
    }

    /// <summary>Sends an early <c>accepted</c> acknowledgement for a queued background job.</summary>
    public void Accept(LiveRequest request, bool isCurrent, Action<string> transmitJson)
    {
        ArgumentNullException.ThrowIfNull(request);
        ArgumentNullException.ThrowIfNull(transmitJson);
        if (_jobs.Any(j => j.Id == request.Id))
        {
            return;
        }
        Dictionary<string, object?>? packet = request.BuildAcceptancePacket();
        if (packet is null)
        {
            return;
        }
        if (!Send(packet, request, status: "accepted", isCurrent, jobId: request.Id, transmitJson))
        {
            return;
        }
        RegisterJob(request, confirmed: false);
    }

    /// <summary>Registers a background job slot after a takeover without reclaiming a consumed call ID.</summary>
    public void RegisterTakeover(LiveRequest request)
    {
        ArgumentNullException.ThrowIfNull(request);
        if (request.CallId is not null
            || request.Decision.Kind != LiveDecisionKind.Delegate
            || _jobs.Any(j => j.Id == request.Id))
        {
            return;
        }
        RegisterJob(request, confirmed: true);
        Report?.Invoke("live.job.takeover", TimelineAnchor.Capture(), "转交执行器，最终结果将单独同步", BuildTags(request));
    }

    /// <summary>Stages the final result summary of a background job for idle delivery.</summary>
    public void StageResult(
        LiveRequest request,
        RunState state,
        string outcome,
        int steps,
        int? effects = null,
        int? inAppEffects = null)
    {
        ArgumentNullException.ThrowIfNull(request);
        JobEntry? job = _jobs.FirstOrDefault(j =>
            j.Id == request.Id && j.Epoch == request.Epoch && string.Equals(j.CallId, request.CallId, StringComparison.Ordinal));
        if (job is null || job.Result is not null)
        {
            return;
        }

        Dictionary<string, object?>? result = request.BuildReceiptPacket(
            state, outcome, steps, background: true, effects, inAppEffects);
        if (result is null)
        {
            return;
        }
        job.Result = result;
        var fields = new Dictionary<string, string>(job.Tags, StringComparer.Ordinal)
        {
            ["status"] = state.ToString().ToLowerInvariant(),
        };
        Report?.Invoke("live.job.staged", TimelineAnchor.Capture(), "后台任务已结束，等待空闲时同步", fields);
    }

    /// <summary>Flushes confirmed staged background job summaries when the channel is idle.</summary>
    public void FlushJobSummaries(bool isIdle, int turnEpoch, Action<string> transmitJson)
    {
        ArgumentNullException.ThrowIfNull(transmitJson);
        string turnStr = turnEpoch.ToString(CultureInfo.InvariantCulture);
        if (!isIdle || _jobs.Count == 0 || _pending.Any(p => p.Tags.TryGetValue("turn", out string? t) && t == turnStr))
        {
            return;
        }

        while (true)
        {
            int idx = _jobs.FindIndex(static j => j.Confirmed && j.Result is not null);
            if (idx < 0)
            {
                break;
            }
            JobEntry job = _jobs[idx];
            _jobs.RemoveAt(idx);
            Dictionary<string, object?> packet = job.Result!;
            packet["event_id"] = $"event_{Guid.NewGuid():N}";
            TimelineAnchor start = TimelineAnchor.Capture();
            try
            {
                transmitJson(JsonSerializer.Serialize(packet));
                Report?.Invoke("live.job.sent", start, "已发出后台结果摘要", job.Tags);
            }
            catch (Exception ex) when (ex is IOException or InvalidOperationException or DiveError)
            {
                Report?.Invoke("live.job.failed", start, "后台结果未能同步，已保留在本机", job.Tags);
            }
        }
    }

    /// <summary>Sends a single receipt or assistant message packet; never retries a consumed call ID.</summary>
    public bool Send(
        Dictionary<string, object?> packet,
        LiveRequest request,
        string status,
        bool isCurrent,
        Guid? jobId,
        Action<string> transmitJson)
    {
        ArgumentNullException.ThrowIfNull(packet);
        ArgumentNullException.ThrowIfNull(request);
        ArgumentNullException.ThrowIfNull(transmitJson);

        TimelineAnchor start = TimelineAnchor.Capture();
        Dictionary<string, string> fields = BuildTags(request);
        fields["current"] = isCurrent ? "true" : "false";
        fields["status"] = status;

        if (!isCurrent)
        {
            fields["reason"] = "turn_changed";
            Report?.Invoke("live.receipt.skipped", start, "语音轮次已改变，旧结果仅保留在本机", fields);
            return false;
        }

        var item = packet.TryGetValue("item", out object? rawItem) ? rawItem as Dictionary<string, object?> : null;
        if (request.CallId is string callId)
        {
            string? itemType = item?.GetValueOrDefault("type") as string;
            string? itemCallId = item?.GetValueOrDefault("call_id") as string;
            if (string.IsNullOrWhiteSpace(callId)
                || itemType != "function_call_output"
                || !string.Equals(itemCallId, callId, StringComparison.Ordinal)
                || !_consumed.Add(callId))
            {
                fields["reason"] = "invalid_or_used_call";
                Report?.Invoke("live.receipt.skipped", start, "工具回执标识不匹配或已使用", fields);
                return false;
            }
        }
        else if (item?.GetValueOrDefault("type") as string != "message"
            || item?.GetValueOrDefault("role") as string != "assistant")
        {
            return false;
        }

        string eventId = $"event_{Guid.NewGuid():N}";
        packet["event_id"] = eventId;
        try
        {
            transmitJson(JsonSerializer.Serialize(packet));
        }
        catch
        {
            Report?.Invoke("live.receipt.failed", start, "本机未能发出回执", fields);
            throw;
        }

        if (request.CallId is not string trackedCallId)
        {
            Report?.Invoke("live.message.sent", start, "已发送会话消息", fields);
            return true;
        }

        fields["item_seen"] = _advertised.Contains(trackedCallId) ? "true" : "false";
        fields["args_seen"] = _arguments.Contains(trackedCallId) ? "true" : "false";
        if (_pending.Count >= MaxPendingEntries)
        {
            PendingEntry earliest = _pending[0];
            _pending.RemoveAt(0);
            SettleJob(earliest, accepted: false);
            Report?.Invoke("live.receipt.unconfirmed", earliest.SentAt, "超出回执跟踪范围，未确认", earliest.Tags);
        }
        _pending.Add(new PendingEntry(eventId, trackedCallId, jobId, start, fields));
        Report?.Invoke("live.receipt.sent", start, "已发出工具回执，等待服务端确认", fields);
        return true;
    }

    /// <summary>
    /// Processes an inbound realtime event to confirm or reject pending receipts.
    /// Returns <c>true</c> if the server rejected a consumed call due to unknown ID or cancellation.
    /// </summary>
    public bool Receive(JsonElement eventRoot, int turnEpoch)
    {
        if (eventRoot.ValueKind != JsonValueKind.Object
            || !eventRoot.TryGetProperty("type", out JsonElement typeEl)
            || typeEl.ValueKind != JsonValueKind.String)
        {
            return false;
        }

        string type = typeEl.GetString() ?? string.Empty;
        string turnStr = turnEpoch.ToString(CultureInfo.InvariantCulture);

        switch (type)
        {
            case "response.function_call_arguments.done":
            {
                string? callId = TryGetString(eventRoot, "call_id");
                if (string.IsNullOrEmpty(callId)) return false;
                string toolName = TryGetString(eventRoot, "name") ?? "unknown";
                string args = TryGetString(eventRoot, "arguments") ?? string.Empty;
                bool empty = TextRedaction.Trimmed(args).Length == 0;
                string alias = AssignAliasNumber(callId);
                _arguments.Add(callId);
                Report?.Invoke(
                    "live.tool.arguments",
                    TimelineAnchor.Capture(),
                    "已收到工具参数结束事件",
                    new Dictionary<string, string>(StringComparer.Ordinal)
                    {
                        ["turn"] = turnStr,
                        ["call"] = alias,
                        ["tool"] = LiveDecision.TryParseKind(toolName)?.ToWireName() ?? "unknown",
                        ["empty"] = empty ? "true" : "false",
                    });
                return false;
            }

            case "conversation.item.created":
            case "conversation.item.added":
            case "conversation.item.done":
            {
                if (!eventRoot.TryGetProperty("item", out JsonElement item) || item.ValueKind != JsonValueKind.Object)
                {
                    return false;
                }
                string? callId = TryGetString(item, "call_id");
                if (string.IsNullOrEmpty(callId)) return false;
                string? itemType = TryGetString(item, "type");
                if (itemType == "function_call")
                {
                    string alias = AssignAliasNumber(callId);
                    if (_advertised.Add(callId))
                    {
                        Report?.Invoke(
                            "live.tool.created",
                            TimelineAnchor.Capture(),
                            "服务端已创建工具调用",
                            new Dictionary<string, string>(StringComparer.Ordinal)
                            {
                                ["turn"] = turnStr,
                                ["call"] = alias,
                            });
                    }
                }
                else if (itemType == "function_call_output" && type != "conversation.item.added")
                {
                    int idx = _pending.FindIndex(p => string.Equals(p.CallId, callId, StringComparison.Ordinal));
                    if (idx < 0) return false;
                    string? status = TryGetString(item, "status");
                    if (status is "in_progress" or "queued") return false;
                    PendingEntry entry = _pending[idx];
                    _pending.RemoveAt(idx);
                    bool failed = status is not null && status != "completed";
                    SettleJob(entry, accepted: !failed);
                    Report?.Invoke(
                        failed ? "live.receipt.rejected" : "live.receipt.ack",
                        entry.SentAt,
                        failed ? "服务端拒绝了工具回执" : "服务端已确认工具回执",
                        entry.Tags);
                }
                return false;
            }

            case "error":
            {
                JsonElement err = eventRoot.TryGetProperty("error", out JsonElement e) && e.ValueKind == JsonValueKind.Object
                    ? e
                    : default;
                string? eventId = err.ValueKind == JsonValueKind.Object ? TryGetString(err, "event_id") : null;
                string rawMsg = err.ValueKind == JsonValueKind.Object ? (TryGetString(err, "message") ?? string.Empty) : string.Empty;
                string? callId = err.ValueKind == JsonValueKind.Object ? TryGetString(err, "call_id") : null;
                string? code = err.ValueKind == JsonValueKind.Object ? TryGetString(err, "code") : null;
                string reason = ClassifyErrorReason(rawMsg.ToLowerInvariant(), code);

                var tokens = new HashSet<string>(
                    rawMsg.Split([' ', '\t', '\r', '\n', ',', ';', ':', '(', ')', '[', ']', '"', '\''], StringSplitOptions.RemoveEmptyEntries),
                    StringComparer.Ordinal);
                bool Mentions(string id) => callId is not null
                    ? string.Equals(callId, id, StringComparison.Ordinal)
                    : (id.Length > 3 && tokens.Contains(id));

                int exactIdx = eventId is not null
                    ? _pending.FindIndex(p => string.Equals(p.EventId, eventId, StringComparison.Ordinal))
                    : -1;
                int matchedIdx = exactIdx;
                if (matchedIdx < 0 && eventId is null)
                {
                    List<int> byCall = [];
                    for (int i = 0; i < _pending.Count; i++)
                    {
                        if (Mentions(_pending[i].CallId))
                        {
                            byCall.Add(i);
                        }
                    }
                    if (byCall.Count == 1)
                    {
                        matchedIdx = byCall[0];
                    }
                }

                PendingEntry? entry = null;
                if (matchedIdx >= 0)
                {
                    entry = _pending[matchedIdx];
                    _pending.RemoveAt(matchedIdx);
                    SettleJob(entry, accepted: false);
                }

                Dictionary<string, string> fields = entry is not null
                    ? new Dictionary<string, string>(entry.Tags, StringComparer.Ordinal)
                    : new Dictionary<string, string>(StringComparer.Ordinal) { ["turn"] = turnStr };
                fields["reason"] = reason;
                fields["match"] = exactIdx >= 0 ? "event" : entry is not null ? "call" : "none";
                fields["pending"] = _pending.Count.ToString(CultureInfo.InvariantCulture);
                if (IsSafeCodeToken(code))
                {
                    fields["code"] = code!;
                }

                Report?.Invoke(
                    entry is null ? "live.error" : "live.receipt.rejected",
                    entry?.SentAt ?? TimelineAnchor.Capture(),
                    entry is null ? "实时服务返回错误" : "服务端拒绝了工具回执",
                    fields);

                bool matchesConsumed = entry is not null || (eventId is null && _consumed.Any(Mentions));
                return reason is "unknown_function_id" or "cancel" && matchesConsumed;
            }

            default:
                return false;
        }
    }

    private void RegisterJob(LiveRequest request, bool confirmed)
    {
        if (_jobs.Count >= MaxPendingEntries)
        {
            JobEntry oldest = _jobs[0];
            _jobs.RemoveAt(0);
            Report?.Invoke("live.job.skipped", TimelineAnchor.Capture(), "超过待同步任务上限，结果仅保留在本机", oldest.Tags);
        }
        _jobs.Add(new JobEntry
        {
            Id = request.Id,
            Epoch = request.Epoch,
            CallId = request.CallId,
            Tags = BuildTags(request),
            Confirmed = confirmed,
        });
    }

    private void SettleJob(PendingEntry entry, bool accepted)
    {
        if (!entry.JobId.HasValue)
        {
            return;
        }
        int idx = _jobs.FindIndex(j => j.Id == entry.JobId.Value);
        if (idx < 0)
        {
            return;
        }
        if (accepted)
        {
            _jobs[idx].Confirmed = true;
        }
        else
        {
            _jobs.RemoveAt(idx);
        }
    }

    private string AssignAliasNumber(string id)
    {
        if (_numbers.TryGetValue(id, out int existing))
        {
            return existing.ToString(CultureInfo.InvariantCulture);
        }
        _sequence++;
        if (_numbers.Count >= MaxTrackedCalls)
        {
            string oldestKey = _numbers.MinBy(static kv => kv.Value).Key;
            _numbers.Remove(oldestKey);
            _advertised.Remove(oldestKey);
            _arguments.Remove(oldestKey);
            _consumed.Remove(oldestKey);
        }
        _numbers[id] = _sequence;
        return _sequence.ToString(CultureInfo.InvariantCulture);
    }

    private static string ClassifyErrorReason(string messageLower, string? code)
    {
        string text = $"{(code ?? string.Empty).ToLowerInvariant()} {messageLower}";
        if ((text.Contains("function", StringComparison.Ordinal) || text.Contains("call_id", StringComparison.Ordinal))
            && (text.Contains("unknown", StringComparison.Ordinal)
                || text.Contains("not found", StringComparison.Ordinal)
                || text.Contains("not_found", StringComparison.Ordinal)))
        {
            return "unknown_function_id";
        }
        if (text.Contains("cancel", StringComparison.Ordinal) || text.Contains("no active response", StringComparison.Ordinal))
        {
            return "cancel";
        }
        if (text.Contains("rate_limit", StringComparison.Ordinal))
        {
            return "rate_limit";
        }
        return "other";
    }

    private static bool IsSafeCodeToken(string? code)
    {
        if (string.IsNullOrEmpty(code) || code.Length > 60)
        {
            return false;
        }
        foreach (char c in code)
        {
            if (!(c is (>= 'a' and <= 'z') or (>= 'A' and <= 'Z') or '_' or '.' or '-'))
            {
                return false;
            }
        }
        return true;
    }

    private static string? TryGetString(JsonElement obj, string propName) =>
        obj.TryGetProperty(propName, out JsonElement el) && el.ValueKind == JsonValueKind.String
            ? el.GetString()
            : null;
}
