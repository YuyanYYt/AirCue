import Foundation

/// Scope tool results and acknowledgements to one WebRTC data channel. Raw provider IDs,
/// payloads and error messages never enter the on-disk diagnostics.
@MainActor final class LiveToolReceipts {
    typealias Event = [String: Any]
    typealias Report = (String, Timeline.Anchor, String, [String: String]) -> Void
    var report: Report?

    private struct Pending {
        let event: String
        let call: String
        let sent: Timeline.Anchor
        let tags: [String: String]
    }
    private var pending = [Pending]()
    private var numbers = [String: Int]()
    private var sequence = 0
    private var advertised = Set<String>()
    private var arguments = Set<String>()

    private func number(_ id: String) -> String {
        if let n = numbers[id] { return String(n) }
        sequence += 1
        if numbers.count >= 128, let oldest = numbers.min(by: { $0.value < $1.value })?.key {
            numbers.removeValue(forKey: oldest)
            advertised.remove(oldest)
            arguments.remove(oldest)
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
        numbers.removeAll()
        advertised.removeAll()
        arguments.removeAll()
        sequence = 0
    }

    /// Queueing a packet does not imply acceptance by the server. Never add
    /// a round trip to the action path or retry an already delivered action.
    func send(_ packet: Event, for request: LiveRequest, status: String, current: Bool,
              via transmit: (Event) throws -> Void) throws {
        let start = Timeline.Anchor()
        var fields = tags(request)
        fields["current"] = String(current)
        fields["status"] = status
        // Server VAD can retire a call as soon as the next utterance starts,
        // even before a new transcript exists. A late completion is local only.
        guard current else {
            fields["reason"] = "turn_changed"
            report?("live.receipt.skipped", start, "语音轮次已改变，旧结果仅保留在本机", fields)
            return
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
            return
        }
        fields["item_seen"] = String(advertised.contains(id))
        fields["args_seen"] = String(arguments.contains(id))
        if pending.count >= 64 {
            let earliest = pending.removeFirst()
            report?("live.receipt.unconfirmed", earliest.sent, "超出回执跟踪范围，未确认", earliest.tags)
        }
        pending.append(Pending(event:eventID, call:id, sent:start, tags:fields))
        report?("live.receipt.sent", start, "已发出工具回执，等待服务端确认", fields)
    }

    func receive(_ event: Event, turn: Int) {
        guard let type = event["type"] as? String else { return }
        switch type {
        case "response.function_call_arguments.done":
            guard let call = event["call_id"] as? String, !call.isEmpty else { return }
            let name = (event["name"] as? String).flatMap(LiveDecision.Kind.init(rawValue:))
            let empty = (event["arguments"] as? String)?.trimmed.isEmpty != false
            let alias = number(call)
            arguments.insert(call)
            report?("live.tool.arguments", .init(), "已收到工具参数结束事件",
                    ["turn":String(turn), "call":alias, "tool":name?.rawValue ?? "unknown", "empty":String(empty)])
        case "conversation.item.created", "conversation.item.added", "conversation.item.done":
            guard let item = event["item"] as? Event, let call = item["call_id"] as? String, !call.isEmpty else { return }
            if item["type"] as? String == "function_call" {
                let alias = number(call)
                if advertised.insert(call).inserted {
                    report?("live.tool.created", .init(), "服务端已创建工具调用", ["turn":String(turn), "call":alias])
                }
            } else if item["type"] as? String == "function_call_output", type != "conversation.item.added",
                      let i = pending.firstIndex(where: { $0.call == call }) {
                let entry = pending.remove(at: i)
                let failed = item["status"] as? String == "failed"
                report?(failed ? "live.receipt.rejected" : "live.receipt.ack", entry.sent,
                        failed ? "服务端拒绝了工具回执" : "服务端已确认工具回执", entry.tags)
            }
        case "error":
            let error = event["error"] as? Event ?? [:]
            let eventID = error["event_id"] as? String
            let raw = error["message"] as? String ?? ""
            let message = raw.lowercased()
            let call = error["call_id"] as? String
            let reason = Self.reason(message, code: error["code"] as? String)
            let exact = pending.firstIndex { $0.event == eventID }
            let byCall = pending.filter { $0.call == call || ($0.call.count > 3 && raw.contains($0.call)) }
            let matched = exact ?? (byCall.count == 1 ? pending.firstIndex { $0.event == byCall[0].event } : nil)
            let entry = matched.map { pending.remove(at: $0) }
            var fields = entry?.tags ?? ["turn":String(turn)]
            fields["reason"] = reason
            fields["match"] = exact != nil ? "event" : entry != nil ? "call" : "none"
            fields["pending"] = String(pending.count)
            if let code = error["code"] as? String, !code.isEmpty, code.count <= 60,
               code.utf8.allSatisfy({ (97...122).contains($0) || (65...90).contains($0) || [95,46,45].contains($0) }) {
                fields["code"] = code
            }
            report?(entry == nil ? "live.error" : "live.receipt.rejected", entry?.sent ?? .init(),
                    entry == nil ? "实时服务返回错误" : "服务端拒绝了工具回执", fields)
        default: break
        }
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
