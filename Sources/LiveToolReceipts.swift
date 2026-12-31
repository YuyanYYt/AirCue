import Foundation

/// Scope tool results and acknowledgements to one WebRTC data channel. Raw provider IDs,
/// payloads and error messages never enter the on-disk diagnostics.
@MainActor final class LiveToolReceipts {
    typealias Event = [String: Any]
    typealias Report = (String, Timeline.Anchor, String, [String: String]) -> Void
    var report: Report?

    static let maxDowngradedResults = 3
    static let maxRecentCancelEventIDs = 8
    static let cancelEventTTLSeconds: TimeInterval = 5
    private static let downgradableTerminalStatuses: Set<String> = [
        "completed", "failed", "blocked", "stopped", "question", "needs_user"
    ]
    private static let blockedSecretExactSegments: Set<String> = [
        "sk", "ark", "ghp", "gho", "ghu", "ghs", "ghr", "github"
    ]
    private static let blockedIDFirstSegments: Set<String> = [
        "call", "event", "resp", "req", "item", "cancel", "sess", "conv", "msg", "chatcmpl"
    ]
    private static let nonSuppressibleErrorMarkers = [
        "subscription", "billing", "account", "payment", "quota", "auth",
        "rate_limit", "rate limit", "too_many_requests", "too many requests",
        "throttl", "limit_exceeded", "insufficient", "api_key", "api key", "apikey",
        "invalid_token", "token_expired", "expired", "unauthorized", "forbidden",
        "permission", "access_denied", "arrear", "balance", "credit",
        "server_error", "internal_error",
        "欠费", "余额", "配额", "限流", "频率", "鉴权", "未授权", "密钥", "令牌", "权限"
    ]
    private static let responseCancelNoopCodes: Set<String> = [
        "response_cancel_not_active", "no_active_response", "cancel_failed"
    ]
    private static let responseCancelNoopPhrases = [
        "no active response", "no in-progress response", "no response to cancel",
        "nothing to cancel", "response is not active", "response not active",
        "response already completed", "response already done",
        "cancellation failed", "cancel failed", "failed to cancel", "cannot cancel",
        "response.cancel", "response_cancel"
    ]

    private struct Pending {
        let event: String
        let call: String
        let job: UUID?
        let sent: Timeline.Anchor
        let tags: [String: String]
    }
    private struct Job {
        let id: UUID
        let epoch: Int
        let callID: String?
        let tags: [String: String]
        var confirmed = false
        var result: Event?
        var downgraded = false
    }
    private var pending = [Pending]()
    private var jobs = [Job]()
    private var numbers = [String: Int]()
    private var sequence = 0
    private var advertised = Set<String>()
    private var arguments = Set<String>()
    // Retain consumed IDs even after acknowledgement or delivery failure.
    // An acknowledgement arriving twice never reopens a function.
    private var consumed = Set<String>()
    private var recentCancelEventIDs = [(id: String, at: Date)]()

    func noteCancelSent(eventID: String, now: Date = Date()) {
        let trimmed = eventID.trimmed
        guard !trimmed.isEmpty else { return }
        pruneExpiredCancelEventIDs(now: now)
        recentCancelEventIDs.removeAll { $0.id == trimmed }
        while recentCancelEventIDs.count >= Self.maxRecentCancelEventIDs {
            recentCancelEventIDs.removeFirst()
        }
        recentCancelEventIDs.append((id: trimmed, at: now))
    }

    private func pruneExpiredCancelEventIDs(now: Date) {
        recentCancelEventIDs.removeAll { now.timeIntervalSince($0.at) > Self.cancelEventTTLSeconds }
    }

    private func consumeTrackedCancelEventID(_ id: String?, now: Date) -> Bool {
        pruneExpiredCancelEventIDs(now: now)
        guard let trimmed = id?.trimmed, !trimmed.isEmpty, trimmed.hasPrefix("cancel_") else { return false }
        guard let index = recentCancelEventIDs.firstIndex(where: { $0.id == trimmed }) else { return false }
        recentCancelEventIDs.remove(at: index)
        return true
    }

    var pendingDowngradedCount: Int {
        jobs.reduce(0) { $0 + ($1.downgraded ? 1 : 0) }
    }

    private func number(_ id: String) -> String {
        if let n = numbers[id] { return String(n) }
        sequence += 1
        if numbers.count >= 128, let oldest = numbers.min(by: { $0.value < $1.value })?.key {
            numbers.removeValue(forKey: oldest)
            advertised.remove(oldest)
            arguments.remove(oldest)
            consumed.remove(oldest)
        }
        numbers[id] = sequence
        return String(sequence)
    }

    func tags(_ request: LiveRequest) -> [String: String] {
        var fields = ["turn": String(request.epoch), "decision": request.decision.kind.rawValue]
        if let id = request.callID { fields["call"] = number(id) }
        return fields
    }

    func reset() {
        for entry in pending {
            report?("live.receipt.unconfirmed", entry.sent, "连接结束时未收到服务端确认", entry.tags)
        }
        pending.removeAll()
        jobs.removeAll()
        numbers.removeAll()
        advertised.removeAll()
        arguments.removeAll()
        consumed.removeAll()
        recentCancelEventIDs.removeAll()
        sequence = 0
    }

    /// An accepted task owns a job ID, never a second function output. The
    /// coordinator consumes its pending request even if this send fails.
    func accept(_ request: LiveRequest, current: Bool, via transmit: (Event) throws -> Void) throws {
        guard !jobs.contains(where: { $0.id == request.id }), let packet = request.acceptance() else { return }
        guard try send(packet, for: request, status: "accepted", current: current, job: request.id,
                       via: transmit) else { return }
        register(request, confirmed: false)
    }

    /// A direct tool can already have sent "observed" when follow-up expires.
    /// Give the continuing planner its own result slot without claiming the
    /// consumed tool a second time. Never synthesize speech or response.create.
    func registerTakeover(_ request: LiveRequest) {
        guard request.callID == nil, request.decision.kind == .delegate,
              !jobs.contains(where: { $0.id == request.id }) else { return }
        register(request, confirmed: true)
        report?("live.job.takeover", .init(), "转交执行器，最终结果将单独同步", tags(request))
    }

    private func register(_ request: LiveRequest, confirmed: Bool) {
        if jobs.count >= 64 {
            let oldest = jobs.removeFirst()
            report?("live.job.skipped", .init(), "超过待同步任务上限，结果仅保留在本机", oldest.tags)
        }
        jobs.append(Job(id: request.id, epoch: request.epoch, callID: request.callID,
                        tags: tags(request), confirmed: confirmed))
    }

    func stageResult(_ request: LiveRequest, state: RunState, outcome: String, steps: Int,
                     effects: Int? = nil, inAppEffects: Int? = nil, memoryDelta: String? = nil,
                     sendDispatchedCount: Int? = nil) {
        guard let i = jobs.firstIndex(where: {
            $0.id == request.id && $0.epoch == request.epoch && $0.callID == request.callID && !$0.downgraded
        }), jobs[i].result == nil,
              let result = request.receipt(state: state, outcome: outcome, steps: steps, background: true,
                                           effects: effects, inAppEffects: inAppEffects, memoryDelta: memoryDelta,
                                           sendDispatchedCount: sendDispatchedCount)
        else { return }
        jobs[i].result = result
        var fields = jobs[i].tags
        fields["status"] = state.rawValue
        report?("live.job.staged", .init(), "后台任务已结束，等待空闲时同步", fields)
    }

    /// Never hold up an action, interrupt a VAD turn, or issue response.create.
    /// The ordered channel must have confirmed the acceptance and settled any
    /// newer tool receipt first. A failed sync is local only and never retried.
    func flushJobSummaries(ifIdle idle: Bool, turn: Int, isSpeechOpen: Bool = false,
                           responseInFlight: Bool = false, via transmit: (Event) throws -> Void) {
        guard idle, !isSpeechOpen, !responseInFlight, !jobs.isEmpty,
              !pending.contains(where: { $0.tags["turn"] == String(turn) }) else { return }
        while let i = jobs.firstIndex(where: { $0.confirmed && $0.result != nil }) {
            let job = jobs.remove(at: i)
            guard var event = job.result else { continue }
            let start = Timeline.Anchor()
            event["event_id"] = "event_" + UUID().uuidString
            do {
                try transmit(event)
                report?("live.job.sent", start, "已发出后台结果摘要", job.tags)
            } catch {
                report?("live.job.failed", start, "后台结果未能同步，已保留在本机", job.tags)
            }
        }
    }

    private func settle(_ entry: Pending, accepted: Bool) {
        guard let id = entry.job, let index = jobs.firstIndex(where: { $0.id == id && !$0.downgraded }) else { return }
        if accepted { jobs[index].confirmed = true }
        else { jobs.remove(at: index) }
    }

    /// Downgrades a retired terminal receipt (`turn_changed`) into a `background: true`, `confirmed: true`
    /// assistant `job_result` summary (never a delayed `function_call_output`), capped strictly to the latest 3.
    @discardableResult
    private func stageDowngradedTurnChangedSummary(
        from packet: Event,
        for request: LiveRequest,
        status: String,
        memoryDelta: String?
    ) -> Bool {
        guard Self.downgradableTerminalStatuses.contains(status.lowercased()) else { return false }
        guard let item = packet["item"] as? Event else { return false }

        let rawJSON: String? = {
            if item["type"] as? String == "function_call_output" {
                return item["output"] as? String
            }
            if item["type"] as? String == "message",
               let content = item["content"] as? [Event] {
                return content.first?["text"] as? String
            }
            return nil
        }()
        guard let rawJSON,
              var record = (try? JSONSerialization.jsonObject(with: Data(rawJSON.utf8))) as? [String: Any] else {
            return false
        }

        // Convert to a background assistant job_result (never a delayed function_call_output).
        record["type"] = "job_result"
        if let rawDelta = memoryDelta {
            let cleanDelta = String(rawDelta.redacted.singleLine.prefix(240))
            if !cleanDelta.isEmpty {
                record["session_memory_delta"] = cleanDelta
            }
        }
        guard let bytes = try? JSONSerialization.data(withJSONObject: record) else { return false }
        let encoded = String(decoding: bytes, as: UTF8.self)
        let summaryEvent: Event = [
            "type": "conversation.item.create",
            "item": [
                "type": "message",
                "role": "assistant",
                "content": [["type": "text", "text": encoded]]
            ]
        ]

        // Deduplicate by (id, epoch) if already staged as a downgraded entry.
        if let existingIdx = jobs.firstIndex(where: { $0.downgraded && $0.id == request.id && $0.epoch == request.epoch }) {
            jobs[existingIdx].result = summaryEvent
            return true
        }

        // Enforce strict cap of latest 3 downgraded entries so rapid VAD bursts never flood idle flushes.
        while pendingDowngradedCount >= Self.maxDowngradedResults,
              let oldestDowngraded = jobs.firstIndex(where: { $0.downgraded }) {
            jobs.remove(at: oldestDowngraded)
        }
        if jobs.count >= 64 {
            let oldest = jobs.removeFirst()
            report?("live.job.skipped", .init(), "超过待同步任务上限，结果仅保留在本机", oldest.tags)
        }
        var jobTags = tags(request)
        jobTags["downgraded"] = "true"
        jobs.append(Job(
            id: request.id,
            epoch: request.epoch,
            callID: nil,
            tags: jobTags,
            confirmed: true,
            result: summaryEvent,
            downgraded: true
        ))
        return true
    }

    /// Queueing a packet does not imply acceptance by the server. Never add
    /// a round trip to the action path or retry an already delivered action.
    @discardableResult func send(_ packet: Event, for request: LiveRequest, status: String, current: Bool,
                                 job: UUID? = nil, memoryDelta: String? = nil,
                                 via transmit: (Event) throws -> Void) throws -> Bool {
        let start = Timeline.Anchor()
        var fields = tags(request)
        fields["current"] = String(current)
        fields["status"] = status
        // Server VAD can retire a call as soon as the next utterance starts,
        // even before a new transcript exists. Never transmit a delayed function_call_output;
        // downgrade terminal completions to a bounded (<=3) idle assistant job_result summary.
        guard current else {
            fields["reason"] = "turn_changed"
            let downgraded = (job == nil) && stageDowngradedTurnChangedSummary(
                from: packet,
                for: request,
                status: status,
                memoryDelta: memoryDelta
            )
            if downgraded {
                fields["downgraded"] = "true"
                report?("live.receipt.skipped", start, "语音轮次已改变，已降级为空闲摘要待同步", fields)
            } else {
                report?("live.receipt.skipped", start, "语音轮次已改变，旧结果仅保留在本机", fields)
            }
            return false
        }
        let item = packet["item"] as? Event
        if let id = request.callID {
            guard !id.trimmed.isEmpty, item?["type"] as? String == "function_call_output",
                  item?["call_id"] as? String == id, consumed.insert(id).inserted else {
                fields["reason"] = "invalid_or_used_call"
                report?("live.receipt.skipped", start, "工具回执标识不匹配或已使用", fields)
                return false
            }
        } else if item?["type"] as? String != "message" || item?["role"] as? String != "assistant" {
            return false
        }
        var event = packet
        let eventID = "event_" + UUID().uuidString
        event["event_id"] = eventID
        do { try transmit(event) }
        catch {
            report?("live.receipt.failed", start, "本机未能发出回执", fields)
            throw error
        }
        guard let id = request.callID else {
            report?("live.message.sent", start, "已发送会话消息", fields)
            return true
        }
        fields["item_seen"] = String(advertised.contains(id))
        fields["args_seen"] = String(arguments.contains(id))
        if pending.count >= 64 {
            let earliest = pending.removeFirst()
            settle(earliest, accepted: false)
            report?("live.receipt.unconfirmed", earliest.sent, "超出回执跟踪范围，未确认", earliest.tags)
        }
        pending.append(Pending(event:eventID, call:id, job:job, sent:start, tags:fields))
        report?("live.receipt.sent", start, "已发出工具回执，等待服务端确认", fields)
        return true
    }

    @discardableResult
    func receive(_ event: Event, turn: Int, now: Date = Date()) -> Bool {
        guard let type = event["type"] as? String else { return false }
        switch type {
        case "response.function_call_arguments.done":
            guard let call = event["call_id"] as? String, !call.isEmpty else { return false }
            let name = (event["name"] as? String).flatMap(LiveDecision.Kind.init(rawValue:))
            let empty = (event["arguments"] as? String)?.trimmed.isEmpty != false
            let alias = number(call)
            arguments.insert(call)
            report?("live.tool.arguments", .init(), "已收到工具参数结束事件",
                    ["turn":String(turn), "call":alias, "tool":name?.rawValue ?? "unknown", "empty":String(empty)])
            return false
        case "conversation.item.created", "conversation.item.added", "conversation.item.done":
            guard let item = event["item"] as? Event, let call = item["call_id"] as? String, !call.isEmpty else { return false }
            if item["type"] as? String == "function_call" {
                let alias = number(call)
                if advertised.insert(call).inserted {
                    report?("live.tool.created", .init(), "服务端已创建工具调用", ["turn":String(turn), "call":alias])
                }
            } else if item["type"] as? String == "function_call_output", type != "conversation.item.added",
                      let i = pending.firstIndex(where: { $0.call == call }) {
                let status = item["status"] as? String
                guard status != "in_progress" && status != "queued" else { return false }
                let entry = pending.remove(at: i)
                let failed = status != nil && status != "completed"
                settle(entry, accepted: !failed)
                report?(failed ? "live.receipt.rejected" : "live.receipt.ack", entry.sent,
                        failed ? "服务端拒绝了工具回执" : "服务端已确认工具回执", entry.tags)
            }
            return false
        case "error":
            let error = event["error"] as? Event ?? [:]
            let eventID = error["event_id"] as? String
            let raw = error["message"] as? String ?? ""
            let message = raw.lowercased()
            let call = error["call_id"] as? String
            let rawCode = error["code"] as? String
            let rawErrorType = error["type"] as? String
            let matchedTrackedCancelEventID = (call == nil) && (
                consumeTrackedCancelEventID(eventID, now: now) ||
                consumeTrackedCancelEventID(event["event_id"] as? String, now: now)
            )
            let reason = Self.reason(message, code: rawCode)
            let exact = pending.firstIndex { $0.event == eventID }
            // Some providers report only the ID inside a human-readable
            // message. Never let a prefix or a foreign event delete a job.
            let tokens = Set(raw.split(whereSeparator: { !$0.isLetter && !$0.isNumber && !"-_.".contains($0) }).map(String.init))
            func mentions(_ id: String) -> Bool {
                if let call { return call == id }
                return id.count > 3 && tokens.contains(id)
            }
            let byCall = eventID == nil ? pending.filter { mentions($0.call) } : []
            let matched = exact ?? (byCall.count == 1 ? pending.firstIndex { $0.event == byCall[0].event } : nil)
            let entry = matched.map { pending.remove(at: $0) }
            if let entry { settle(entry, accepted: false) }
            var fields = entry?.tags ?? ["turn":String(turn)]
            fields["reason"] = reason
            fields["match"] = exact != nil ? "event" : entry != nil ? "call" : "none"
            fields["pending"] = String(pending.count)
            if let sanitizedCode = Self.sanitizeErrorCode(rawCode) {
                fields["code"] = sanitizedCode
            }
            let isNonSuppressible = Self.isNonSuppressibleError(message, code: rawCode, type: rawErrorType)
            if entry == nil && !isNonSuppressible && (matchedTrackedCancelEventID || Self.isResponseCancelNoop(message, code: rawCode, type: rawErrorType)) {
                if matchedTrackedCancelEventID {
                    fields["match"] = "cancel_event"
                    fields["reason"] = "cancel"
                } else if fields["reason"] == "other" {
                    fields["reason"] = "cancel"
                }
                report?("live.cancel.noop", .init(), "服务端当前无进行中响应，取消已空转忽略", fields)
                return true
            }
            report?(entry == nil ? "live.error" : "live.receipt.rejected", entry?.sent ?? .init(),
                    entry == nil ? "实时服务返回错误" : "服务端拒绝了工具回执", fields)
            let matchesConsumed = entry != nil || (eventID == nil && consumed.contains(where: mentions))
            return (reason == "unknown_function_id" || reason == "cancel") && matchesConsumed
        default: return false
        }
    }

    private static func isASCIIHexByte(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (97...102).contains(byte) || (65...70).contains(byte)
    }

    private static func containsEmbeddedUUID(_ bytes: [UInt8]) -> Bool {
        guard bytes.count >= 36 else { return false }
        for start in 0...(bytes.count - 36) {
            guard bytes[start + 8] == 45, bytes[start + 13] == 45,
                  bytes[start + 18] == 45, bytes[start + 23] == 45 else {
                continue
            }
            var valid = true
            for offset in 0..<36 where offset != 8 && offset != 13 && offset != 18 && offset != 23 {
                if !isASCIIHexByte(bytes[start + offset]) {
                    valid = false
                    break
                }
            }
            if valid { return true }
        }
        return false
    }

    private static func sanitizeErrorCode(_ rawCode: String?) -> String? {
        guard let code = rawCode, !code.isEmpty, code.count <= 60 else { return nil }
        let bytes = Array(code.utf8)
        guard bytes.allSatisfy({
            (97...122).contains($0) || (65...90).contains($0) || (48...57).contains($0) || [95, 46, 45].contains($0)
        }) else {
            return nil
        }
        guard code == code.redacted,
              !SensitivePayloadFilter.containsSensitivePayload(code),
              !code.containsStructuredSecret else {
            return nil
        }
        guard UUID(uuidString: code) == nil, !containsEmbeddedUUID(bytes) else {
            return nil
        }
        var totalDigits = 0
        var hexRun = 0
        for byte in bytes {
            if (48...57).contains(byte) {
                totalDigits += 1
                if totalDigits > 6 { return nil }
            }
            if isASCIIHexByte(byte) {
                hexRun += 1
                if hexRun >= 12 { return nil }
            } else {
                hexRun = 0
            }
        }
        let segments = code.split(whereSeparator: { $0 == "_" || $0 == "." || $0 == "-" })
        if let first = segments.first, first.endIndex < code.endIndex {
            let sep = code[first.endIndex]
            if (sep == "_" || sep == "-") && blockedIDFirstSegments.contains(first.lowercased()) {
                return nil
            }
        }
        for segment in segments {
            if segment.hasPrefix("eyJ") { return nil }
            let lowerSeg = segment.lowercased()
            if blockedSecretExactSegments.contains(lowerSeg) || lowerSeg.hasPrefix("xox") {
                return nil
            }
            if segment.count >= 8 {
                var hasLetter = false
                var hasDigit = false
                for b in segment.utf8 {
                    if (97...122).contains(b) || (65...90).contains(b) { hasLetter = true }
                    else if (48...57).contains(b) { hasDigit = true }
                    if hasLetter && hasDigit { return nil }
                }
            }
        }
        return code
    }

    private static func isNonSuppressibleError(_ message: String, code: String? = nil, type: String? = nil) -> Bool {
        let lowerCode = (code ?? "").trimmed.lowercased()
        let lowerType = (type ?? "").trimmed.lowercased()
        let lowerMessage = message.lowercased()
        return nonSuppressibleErrorMarkers.contains {
            lowerCode.contains($0) || lowerType.contains($0) || lowerMessage.contains($0)
        }
    }

    static func isResponseCancelNoop(_ message: String, code: String? = nil, type: String? = nil) -> Bool {
        if isNonSuppressibleError(message, code: code, type: type) { return false }
        let lowerCode = (code ?? "").trimmed.lowercased()
        if responseCancelNoopCodes.contains(lowerCode) { return true }
        let lowerMessage = message.lowercased()
        return responseCancelNoopPhrases.contains(where: lowerMessage.contains)
    }

    private static func reason(_ message: String, code: String?) -> String {
        let text = (code ?? "").lowercased() + " " + message
        if (text.contains("function") || text.contains("call_id")) &&
            (text.contains("unknown") || text.contains("not found") || text.contains("not_found")) {
            return "unknown_function_id"
        }
        if text.contains("cancel") || text.contains("no active response") { return "cancel" }
        if text.contains("rate_limit") { return "rate_limit" }
        return "other"
    }
}
