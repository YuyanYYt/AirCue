import Foundation

/// Safe streaming early-clause classifier for Live mode ("边说边做").
/// Allows ONLY linguistically complete, non-conditional, strictly low-risk & reversible
/// leading clauses (e.g. "帮我播放这个视频" followed by "，然后盯着画面...") to start
/// visual execution in parallel while the user finishes speaking, while blocking ALL
/// conditional, negated, ambiguous, or irreversible actions until the full turn settles.
enum LiveEarlyClauseGate {
    // Strictly sequential multi-character forward connectors (never conditional/deferred "如果"/"当"/"等下"
    // or bare single-char "再" which collides with "再见"/"再点赞").
    private static let continuationConnectors = [
        "然后", "接着", "并且", "同时", "之后"
    ]
    private static let conditionalOrNegationMarkers = [
        "如果", "当", "等", "要是", "假如", "先别", "不要", "别", "除非", "或者", "还是",
        "不是", "不对", "错了", "算了", "取消", "停", "撤回", "一旦", "只要", "先不", "不行", "否则", "没登录"
    ]
    private static let irreversibleOrSideEffectMarkers = [
        "发送", "发给", "发出去", "发消息", "回复", "评论", "删", "删除", "移到废纸篓", "清空",
        "提交", "发布", "支付", "付款", "结算", "下单", "购买", "转账", "转给", "转钱", "汇款",
        "确认", "批准", "点赞", "收藏", "关注", "拉黑", "举报",
        "关闭", "关掉", "退出", "卸载", "格式化", "输入", "打字", "写", "重命名", "改名",
        "send", "delete", "remove", "submit", "publish", "pay", "purchase", "close", "quit"
    ]
    private static let reversibleActionPrefixes = [
        "播放", "开始播放", "继续播放", "点播放", "帮我播放", "给我播放", "把视频播放", "把这个视频播放",
        "打开", "帮我打开", "切到", "切换到", "帮我切到", "帮我切换到",
        "往上滑", "往下滑", "向上滑", "向下滑", "往上滚", "往下滚", "向上滚", "向下滚",
        "翻到下一页", "翻下一页", "返回上一页"
    ]
    // Multi-word unambiguous additive/status prefixes ONLY (never bare 2-char "等下"/"然后" which could precede "别点了!").
    private static let additivePrefixes = [
        "你在干嘛", "你在找什么", "做到哪了", "好了吗", "到哪了", "进度怎么样",
        "然后你帮我", "然后帮我盯", "然后盯着", "然后看到", "然后出现", "然后当出现",
        "接着帮我盯", "顺便看一下", "顺便帮我看"
    ]
    private static let correctionMarkers = [
        "不对", "错了", "不是", "别", "不要", "换", "改", "停下", "停一下", "停止", "先停", "快停", "等一下", "等下", "重来", "撤销", "取消", "算了", "搞错了", "不行"
    ]

    /// Extracts a strictly safe, reversible, single-action completed leading clause from an open partial transcript
    /// ONLY when followed by the earliest sequential forward connector + >=4 non-negated trailing characters.
    static func safeLeadingClause(from partial: String) -> String? {
        let trimmed = partial.trimmed
        guard trimmed.count >= 8 else { return nil }
        // Pick the EARLIEST sequential connector occurrence in `partial` (not array order) to avoid multi-verb leads.
        var earliestRange: Range<String.Index>?
        for connector in continuationConnectors {
            if let range = trimmed.range(of: connector) {
                if earliestRange == nil || range.lowerBound < earliestRange!.lowerBound {
                    earliestRange = range
                }
            }
        }
        guard let range = earliestRange else { return nil }
        let lead = String(trimmed[..<range.lowerBound])
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。；;、")))
        let tail = String(trimmed[range.upperBound...])
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。；;、")))
        // Require enough non-negated tail (>=4 chars) so trailing corrections/conditions ("然后算了", "然后如果...") are caught.
        guard lead.count >= 3, lead.count <= 14, tail.count >= 4 else { return nil }
        let lowerTail = tail.lowercased()
        let unsafeTailMarkers = ["如果", "要是", "假如", "除非", "算了", "不要", "先别", "别", "不对", "错了", "取消", "不行", "没登录", "否则", "停下", "停止"]
        if unsafeTailMarkers.contains(where: { lowerTail.contains($0) }) { return nil }
        guard isSafeReversibleClause(lead) else { return nil }
        return lead
    }

    static func isSafeReversibleClause(_ clause: String) -> Bool {
        let clean = clause.trimmed
        guard clean.count >= 3, clean.count <= 14 else { return false }
        let lower = clean.lowercased()
        if conditionalOrNegationMarkers.contains(where: { lower.contains($0) }) { return false }
        if irreversibleOrSideEffectMarkers.contains(where: { lower.contains($0) }) { return false }
        // Reject compound/multi-verb clauses inside the lead (only single-action reversible commands allowed).
        let exactPlayAllowed = ["把视频播放", "把这个视频播放", "点播放"]
        let isExactPlay = exactPlayAllowed.contains(where: { clean.hasSuffix($0) })
        if !isExactPlay {
            let compoundLeadMarkers = ["把", "给", "再", "并", "和", "搜", "买", "付", "转", "填", "写", "输", "发", "删", "关", "改", "点"]
            // Strip polite "帮我"/"给我" first so polite prefix "给我播放" isn't rejected for "给"
            var body = clean
            for prefix in ["请", "你", "帮我", "给我", "先", "现在", "先帮我", "你帮我", "请你", "麻烦"] {
                if body.hasPrefix(prefix) {
                    body = String(body.dropFirst(prefix.count)).trimmed
                }
            }
            if compoundLeadMarkers.contains(where: { body.contains($0) }) { return false }
            return reversibleActionPrefixes.contains(where: { body.hasPrefix($0) || clean.hasPrefix($0) })
        }
        return true
    }

    /// True ONLY when an incoming speech partial during an active low-risk task is an unmistakable
    /// multi-word additive continuation or status inquiry (never bare 2-char prefixes like "等下"/"然后").
    static func isAdditiveOrStatusPartial(_ partial: String) -> Bool {
        let clean = partial.trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "，,。；;、呃嗯啊那个"))
        guard clean.count >= 3 else { return false }
        if SpeechBargeIn.isStop(clean, partial: true) { return false }
        if correctionMarkers.contains(where: { clean.contains($0) }) { return false }
        if irreversibleOrSideEffectMarkers.contains(where: { clean.lowercased().contains($0) }) { return false }
        return additivePrefixes.contains(where: { clean.hasPrefix($0) })
    }
}

/// One server-VAD item owns at most one terminal model response. The response
/// and the final transcript may arrive in either order. Do not run deltas.
@MainActor final class LiveTurnRouter {
    var onHeard: ((String) -> Void)?
    var onSpeech: (() -> Void)?
    var onSpeechEnd: (() -> Void)?
    var onPrepare: (() -> Void)?
    var onSpeechPartial: ((Int, String) -> Void)?
    var onEarlyClause: ((Int, String, Timeline.Anchor) -> Void)?
    var onSettled: (() -> Void)?
    var onStop: (() -> Void)?
    /// 0ms semantic mouse-release hook (`(phrase, partial) -> Bool`).
    /// Return `true` ONLY when a held mouse button was actually released; when `false` or `nil`,
    /// normal Live routing proceeds completely untouched.
    var onRelease: ((String, Bool) -> Bool)?
    var onCancelResponse: (() -> Void)?
    var onMissingSpeech: ((String) -> Void)?
    var onRequest: ((LiveRequest) -> Void)?
    var onRejectedFollowUp: ((LiveRequest) -> Void)?
    var onMetric: ((String, Timeline.Anchor, String) -> Void)?

    private final class Turn {
        let id: String
        let epoch: Int
        let start = Timeline.Anchor()
        let startedAt = ContinuousClock.now
        var end: Timeline.Anchor?
        var partial = ""
        var transcript: String?
        var stopSent = false
        var releaseSent = false
        var negationPoisoned = false
        var earlyClauseDispatched = false
        var responseID: String?
        var stream = RealtimeEventAccumulator()
        var invalidStream = false
        var toolIndex: Int?
        var messageIndex: Int?
        var committedArguments: String?
        var committedText: String?
        var parent: LiveRequest?
        var reply: CheckedContinuation<LiveRequest?, Never>?
        var result: [String: Any]?
        var failed = false
        var timeout: Task<Void, Never>?
        init(_ id: String, epoch: Int) {
            self.id = id
            self.epoch = epoch
        }
    }
    private var turn: Turn?
    private(set) var epoch = 0
    // A late response.created carries no VAD item identifier. If an older
    // request was retired before receiving one, quarantine overlaps only within
    // a short window so a silently cancelled response never poisons a turn seconds later.
    private var unassignedExpiries = [(created: ContinuousClock.Instant, expires: ContinuousClock.Instant)]()
    private var seen = [String]()
    private var responseBudget = 950
    var waiting: Bool { turn != nil }
    var isSpeechOpen: Bool { turn != nil && turn?.end == nil && turn?.parent == nil }

    private func pruneUnassigned() {
        let now = ContinuousClock.now
        unassignedExpiries.removeAll { $0.expires <= now }
    }

    func isCurrent(_ request: LiveRequest) -> Bool {
        request.epoch == epoch && turn == nil
    }

    /// The only speech-free way to get another decision is the outcome of
    /// a real action from the same user turn. Never synthesize a transcript.
    func next(after request: LiveRequest, send: () throws -> Void) async -> LiveRequest? {
        guard !Task.isCancelled, isCurrent(request), request.callID != nil,
              request.decision.isDirect || request.decision.kind == .observe else { return nil }
        let follow = Turn(UUID().uuidString, epoch: epoch)
        follow.parent = request
        follow.transcript = request.utterance
        follow.end = .init()
        turn = follow
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                follow.reply = continuation
                guard !Task.isCancelled else { retire(follow, sent:false); return }
                arm(follow, ms: max(responseBudget, 1400))
                do { try send() } catch { retire(follow, sent:false) }
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                guard let self, self.turn === follow else { return }
                self.retire(follow)
            }
        }
    }

    func supersede() {
        if let current = turn { retire(current) }
        epoch += 1
    }

    func reset() {
        unassignedExpiries.removeAll()
        turn?.timeout?.cancel()
        turn?.reply?.resume(returning: nil)
        turn?.reply = nil
        turn = nil
        seen.removeAll()
        epoch = 0
        responseBudget = 950
    }

    private func remember(_ id: String) {
        seen.append(id)
        if seen.count > 128 { seen.removeFirst() }
    }

    private func end(_ active: Turn) {
        guard turn === active else { return }
        active.timeout?.cancel()
        if let id = active.responseID { remember(id) }
        remember(active.id)
        turn = nil
    }

    private func retire(_ active: Turn, sent: Bool = true, quarantine: Bool = true) {
        guard turn === active else { return }
        let cancel = sent && active.end != nil && active.result == nil
        if quarantine && cancel && active.responseID == nil && active.parent == nil {
            pruneUnassigned()
            let now = ContinuousClock.now
            unassignedExpiries.append((created: now, expires: now + .milliseconds(450)))
        }
        end(active)
        active.reply?.resume(returning: nil)
        active.reply = nil
        if cancel { onCancelResponse?() }
    }

    private func markSpeechEnded(_ active: Turn) {
        guard active.end == nil else { return }
        active.end = .init()
        // If this turn spoke continuously for >= 400ms, any orphaned pre-turn cancel is already past RTT.
        if ContinuousClock.now - active.startedAt >= .milliseconds(400) {
            unassignedExpiries.removeAll { $0.created <= active.startedAt }
        }
        onSpeechEnd?()
    }

    private func begin(_ id: String) {
        guard !id.isEmpty, id != turn?.id, !seen.contains(id) else { return }
        if let prior = turn { retire(prior) }
        epoch += 1
        turn = Turn(id, epoch: epoch)
        onSpeech?()
    }

    /// A watchdog is a ceiling for missing data, never a delay before a valid call.
    private func arm(_ active: Turn, ms: Int) {
        active.timeout?.cancel()
        active.timeout = Task { [weak self, weak active] in
            try? await Task.sleep(for: .milliseconds(ms))
            guard !Task.isCancelled, let self, let active, self.turn === active else { return }
            self.resolve(active, timedOut: true)
        }
    }

    func ingest(_ event: [String: Any]) {
        guard let type = event["type"] as? String else { return }
        let itemID = (event["item_id"] as? String)?.trimmed
        if type == "input_audio_buffer.speech_started" {
            begin(itemID ?? UUID().uuidString)
            return
        }
        if type == "response.created",
           let id = (event["response"] as? [String:Any])?["id"] as? String,
           !id.isEmpty, !seen.contains(id) {
            pruneUnassigned()
            if !unassignedExpiries.isEmpty {
                unassignedExpiries.removeFirst()
                remember(id)
                // If speech B also ended within the overlap window without a response yet, quarantine it.
                if let active = turn, active.end != nil, active.responseID == nil, active.parent == nil {
                    active.invalidStream = true
                    active.responseID = id
                }
                return
            }
        }
        guard let active = turn else { return }
        if type.hasPrefix("conversation.item.input_audio_transcription.") || type == "input_audio_buffer.speech_stopped" {
            guard active.parent == nil, itemID == nil || itemID == active.id else { return }
        }
        switch type {
        case "input_audio_buffer.speech_stopped":
            guard active.end == nil else { return }
            markSpeechEnded(active)
            arm(active, ms: 1800)
        case "conversation.item.input_audio_transcription.text", "conversation.item.input_audio_transcription.delta":
            guard active.transcript == nil, !active.failed else { return }
            if let delta = event["delta"] as? String, !delta.isEmpty {
                active.partial += delta
            } else {
                active.partial = (event["text"] as? String ?? "") + (event["stash"] as? String ?? "")
            }
            guard active.partial.count <= 4000 else {
                retire(active)
                onSettled?()
                return
            }
            onHeard?(active.partial.redacted)
            // 1. Emergency stop ALWAYS wins at 0ms.
            if !active.stopSent,
               (SpeechBargeIn.isStop(active.partial, partial: true) ||
                SpeechBargeIn.splitStop(active.partial, partial: true) != nil) {
                active.stopSent = true
                onStop?()
            } else if !active.stopSent,
                      let rel = SpeechBargeIn.splitRelease(active.partial, partial: true) {
                let remainderIsStop = !rel.remainder.isEmpty && (
                    SpeechBargeIn.isStop(rel.remainder, partial: true) ||
                    SpeechBargeIn.splitStop(rel.remainder, partial: true) != nil
                )
                let remainderNegatesRelease = !rel.remainder.isEmpty &&
                    !remainderIsStop &&
                    SpeechBargeIn.containsReleaseNegation(rel.remainder)
                if remainderNegatesRelease {
                    active.negationPoisoned = true
                }
                var handledRelease = active.releaseSent
                if !active.releaseSent, !active.negationPoisoned {
                    if onRelease?(rel.release, true) == true {
                        active.releaseSent = true
                        handledRelease = true
                    }
                }
                if remainderIsStop {
                    active.stopSent = true
                    onStop?()
                } else if !handledRelease, active.end == nil, !active.partial.trimmed.isEmpty {
                    onPrepare?()
                    if active.parent == nil, active.transcript == nil {
                        onSpeechPartial?(active.epoch, active.partial)
                        if !active.earlyClauseDispatched,
                           let safeClause = LiveEarlyClauseGate.safeLeadingClause(from: active.partial) {
                            active.earlyClauseDispatched = true
                            onEarlyClause?(active.epoch, safeClause, active.start)
                        }
                    }
                }
            } else if !active.stopSent {
                if !active.releaseSent && SpeechBargeIn.containsReleaseNegation(active.partial) {
                    active.negationPoisoned = true
                }
                if active.end == nil, !active.partial.trimmed.isEmpty {
                    // Keep cross-turn response isolation intact (`active.end != nil` on `response.created`).
                    // Safe non-input app pre-launch AND strictly verified reversible leading clauses may start early.
                    onPrepare?()
                    if active.parent == nil, active.transcript == nil {
                        onSpeechPartial?(active.epoch, active.partial)
                        if !active.earlyClauseDispatched,
                           let safeClause = LiveEarlyClauseGate.safeLeadingClause(from: active.partial) {
                            active.earlyClauseDispatched = true
                            onEarlyClause?(active.epoch, safeClause, active.start)
                        }
                    }
                }
            }
        case "conversation.item.input_audio_transcription.failed",
             "conversation.item.input_audio_transcription.completed":
            guard active.transcript == nil, !active.failed else { return }
            let text = (event["transcript"] as? String ?? "").trimmed
            if type.hasSuffix(".failed") || text.isEmpty || text.count > 4000 || text != text.redacted {
                active.failed = true
            } else {
                onHeard?(text)
                if SpeechBargeIn.isStop(text, partial: false) {
                    retire(active)
                    if !active.stopSent { onStop?() }
                    onSettled?()
                    return
                }
                if let rel = SpeechBargeIn.splitRelease(text, partial: false),
                   active.releaseSent || (!active.negationPoisoned && onRelease?(rel.release, false) == true) {
                    active.releaseSent = true
                    if rel.remainder.isEmpty {
                        retire(active)
                        onSettled?()
                        return
                    }
                    if SpeechBargeIn.isStop(rel.remainder, partial: false) ||
                       SpeechBargeIn.splitStop(rel.remainder, partial: false) != nil {
                        retire(active)
                        if !active.stopSent {
                            active.stopSent = true
                            onStop?()
                        }
                        onSettled?()
                        return
                    }
                    active.transcript = rel.remainder
                } else {
                    active.transcript = text
                }
            }
            if active.end == nil {
                markSpeechEnded(active)
            }
            arm(active, ms: active.responseID == nil ? responseBudget : max(responseBudget, 1800))
            resolve(active)
        case "response.created":
            guard let response = event["response"] as? [String: Any],
                  let id = response["id"] as? String, !id.isEmpty, !seen.contains(id),
                  active.responseID == nil, active.result == nil else { return }
            // Late replies during a new utterance must not become its decision.
            guard active.end != nil else { remember(id); return }
            active.responseID = id
            // Once a reply is streaming, allow it to finish. This timer only
            // handles missing terminal events, never a normal successful call.
            arm(active, ms: max(responseBudget, 1800))
        case "response.output_item.added", "response.output_item.done",
             "response.function_call_arguments.delta", "response.function_call_arguments.done",
             "response.text.delta", "response.output_text.delta", "response.text.done", "response.output_text.done":
            guard let id = event["response_id"] as? String, id == active.responseID, active.result == nil,
                  !active.invalidStream else { return }
            let item = event["item"] as? [String: Any]
            if let index = event["output_index"] as? Int {
                guard (0...3).contains(index) else { active.invalidStream = true; return }
                let isTool = type.contains("function_call_arguments") || item?["type"] as? String == "function_call"
                let other = isTool ? active.messageIndex : active.toolIndex
                let own = isTool ? active.toolIndex : active.messageIndex
                guard other != index, own == nil || own == index else { active.invalidStream = true; return }
                if isTool { active.toolIndex = index } else { active.messageIndex = index }
            }
            if type == "response.output_item.done", let status = item?["status"] as? String, status != "completed" {
                active.invalidStream = true
                return
            }
            if type == "response.function_call_arguments.done" || type == "response.output_item.done",
               let args = (event["arguments"] ?? item?["arguments"]) as? String, !args.trimmed.isEmpty {
                if let previous = active.committedArguments, previous.trimmed != args.trimmed {
                    active.invalidStream = true
                }
                active.committedArguments = args
            }
            if type == "response.text.done" || type == "response.output_text.done" {
                active.committedText = event["text"] as? String
            }
            do { try active.stream.ingest(event) }
            catch { active.invalidStream = true }
        case "response.done":
            guard let response = event["response"] as? [String: Any],
                  let id = response["id"] as? String, id == active.responseID, active.result == nil else { return }
            let status = response["status"] as? String
            if status == "cancelled" || status == "canceled" {
                active.result = response
                retire(active)
                if active.parent == nil { onSettled?() }
                return
            }
            active.result = response
            resolve(active)
        default: break
        }
    }

    private func resolve(_ active: Turn, timedOut: Bool = false) {
        guard turn === active, timedOut || ((active.failed || active.transcript != nil) && active.result != nil) else { return }
        let elapsed = active.end ?? active.start
        defer {
            if active.parent == nil, active.epoch == epoch, turn == nil { onSettled?() }
        }
        if timedOut {
            retire(active, sent: true, quarantine: false)
        } else {
            responseBudget = max(650, min(1800, (responseBudget * 3 + elapsed.ms * 2 + 160) / 4))
            end(active)
        }
        let response = active.result ?? [:]
        // A call must be complete, unique and bound to the response.
        // Partial arguments can recover an answer but never authorize input.
        defer {
            active.reply?.resume(returning: nil)
            active.reply = nil
        }
        let output = response["output"] as? [[String: Any]]
        let calls = output?.filter { $0["type"] as? String == "function_call" } ?? []
        let messages = output?.filter { $0["type"] as? String == "message" } ?? []
        let item = calls.first ?? messages.first
        let stream = active.stream
        // Accept one accompanying assistant message without interpreting
        // its prose as another command or concatenating it into arguments.
        let unique = output.map { values in
            guard values.count == calls.count + messages.count,
                  messages.count <= 1, calls.count <= 1,
                  values.allSatisfy({ ($0["status"] as? String ?? "completed") == "completed" }),
                  messages.allSatisfy({ ($0["role"] as? String ?? "assistant") == "assistant" }) else { return false }
            if let index = active.toolIndex, !calls.isEmpty {
                guard values.indices.contains(index), values[index]["type"] as? String == "function_call" else { return false }
            }
            return true
        } ?? true
        var decision: LiveDecision?
        var callID: String?
        if !active.invalidStream, response["status"] as? String == "completed",
           unique, (output == nil || output?.isEmpty == false),
           (item?["status"] as? String ?? "completed") == "completed" {
            if item?["type"] as? String == "function_call" || (item == nil && !stream.name.isEmpty) {
                let name = item?["name"] as? String ?? stream.name
                if let call = item?["call_id"] as? String ?? stream.callID, (1...256).contains(call.count),
                   stream.callID == nil || stream.callID == call, stream.name.isEmpty || stream.name == name,
                   item?["id"] as? String == nil || stream.itemID == nil || stream.itemID == item?["id"] as? String {
                    guard !seen.contains(call) else { return }
                    remember(call)
                    callID = call
                    let raw = item?["arguments"] is NSNull ? "null" : (item?["arguments"] as? String ?? "").trimmed
                    let committed = active.committedArguments?.trimmed ?? ""
                    let approved = raw.isEmpty ? committed : raw
                    if !approved.isEmpty {
                        let decoded = LiveDecision.decode(approved, function: name)
                        if committed.isEmpty || LiveDecision.decode(committed, function: name) == decoded {
                            decision = decoded
                        }
                    } else if let fallback = LiveDecision.decode(stream.arguments, function: name),
                              fallback.kind == .answer || fallback.kind == .ask {
                        decision = fallback
                    }
                }
            } else if (item == nil || item?["type"] as? String == "message"),
                      stream.callID == nil, stream.name.isEmpty {
                let content = item?["content"] as? [[String: Any]]
                if content == nil || content?.count == 1 {
                    if let raw = content?.first?["text"] as? String ?? active.committedText {
                        decision = LiveDecision.decode(raw)
                    }
                }
            }
        }

        if let parent = active.parent {
            guard !timedOut, let callID else { return }
            guard let decision, decision.kind != .steer,
                  ![.status, .resume].contains(decision.kind) else {
                onRejectedFollowUp?(LiveRequest(id: parent.id, epoch: parent.epoch,
                    utterance: parent.utterance, decision: .init(kind: .ask, text: "回看结果不明确"),
                    callID: callID, anchor: parent.anchor))
                return
            }
            onMetric?("live.next", elapsed, decision.kind.rawValue)
            active.reply?.resume(returning: LiveRequest(id:parent.id, epoch:parent.epoch,
                utterance:parent.utterance, decision:decision, callID:callID, anchor:parent.anchor))
            active.reply = nil
            return
        }
        guard !active.stopSent else { return }
        if decision?.kind == .finish || decision?.kind == .observe { decision = nil }
        guard let transcript = active.transcript else {
            if active.releaseSent { return }
            // When ASR fails, a native audio model can still ask for clarification.
            // It cannot authorize a desktop action without a usable user turn.
            let clarification = decision?.kind == .ask ? decision?.text : nil
            let message = clarification ?? "没有听清完整指令，请再说一次。"
            onMetric?("live.missing", elapsed, "无有效原话，未执行")
            if let callID {
                onRequest?(LiveRequest(epoch:active.epoch, utterance:"", decision:.init(kind:.ask, text:message),
                                       callID:callID, anchor:active.start))
            } else { onMissingSpeech?(message) }
            return
        }
        guard let decision else {
            // A complete, safe transcript can be assessed once by the
            // planner. Never reuse an ambiguous, partial or unknown tool,
            // and never recover malformed/unauthorized JSON payloads in message output.
            let name = item?["name"] as? String ?? stream.name
            let raw = (item?["arguments"] as? String ?? active.committedArguments ?? "").trimmed
            let missing = raw.isEmpty || (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) == nil
            let messageProse = ((item?["content"] as? [[String: Any]])?.first?["text"] as? String ?? active.committedText ?? "").trimmed
            let plainProseReply = calls.isEmpty && messages.count == 1 && callID == nil &&
                stream.callID == nil && stream.name.isEmpty &&
                !messageProse.isEmpty && !messageProse.hasPrefix("{") && !messageProse.hasPrefix("[")
            let recoverable = (timedOut && active.result == nil) ||
                (response["status"] as? String == "completed" &&
                    (output?.isEmpty == true || plainProseReply || (calls.count == 1 && callID != nil && missing)))
            let badPerform = name == LiveDecision.Kind.perform.rawValue &&
                response["status"] as? String == "completed" && calls.count == 1 && callID != nil &&
                !ReplyStream.hasDuplicateTopLevelKeys(raw) && raw == raw.redacted &&
                ((try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])?["approve"] == nil)
            if unique, (recoverable || badPerform), !active.invalidStream, !active.failed,
               name.isEmpty || name == LiveDecision.Kind.delegate.rawValue ||
               name == LiveDecision.Kind.steer.rawValue || name == LiveDecision.Kind.perform.rawValue {
                let closeChord = (name == LiveDecision.Kind.perform.rawValue) ? LiveOperation.proposedCloseChord(raw) : nil
                let note = closeChord != nil ? "模型提议了受限关闭快捷键，转交本机核验原话后受控处理"
                    : (timedOut ? "答复超时，使用完整原话重新判断"
                    : (plainProseReply ? "实时模型返回纯文本未调工具，使用完整原话重新判断"
                       : (name == LiveDecision.Kind.perform.rawValue ? "perform_action 参数不完整，使用完整原话重新判断"
                          : "工具参数缺失，使用完整原话重新判断")))
                onMetric?("live.recover", elapsed, note)
                var review = LiveDecision(kind:.delegate, text:transcript, needsIntentReview:true)
                review.proposedCloseChord = closeChord
                onRequest?(LiveRequest(epoch:active.epoch, utterance:transcript, decision:review,
                                       callID:callID, anchor:active.start))
                return
            }
            let message = timedOut ? "实时模型未及时回复，未操作。请再说一次。" : "没有收到完整答复，未操作。请再说一次。"
            let reason: String
            if timedOut { reason = "回复超时" }
            else if active.invalidStream { reason = "流式调用事件冲突" }
            else if response["status"] as? String != "completed" { reason = "模型未正常结束" }
            else if !unique { reason = "返回多项冲突的工具或消息" }
            else if callID == nil { reason = "缺少有效调用标识或消息" }
            else if active.committedArguments == nil && (item?["arguments"] as? String)?.trimmed.isEmpty != false {
                reason = "工具参数为空"
            } else {
                let diag = LiveDecision.diagnoseFailure(raw, function: name.isEmpty ? nil : name)
                reason = "参数或动作未通过校验(\(name.isEmpty ? "msg" : name):\(diag))"
            }
            onMetric?("live.incomplete", elapsed, reason)
            if let callID {
                onRequest?(LiveRequest(epoch:active.epoch, utterance:transcript, decision:.init(kind:.ask, text:message),
                                       callID:callID, anchor:active.start))
            } else { onMissingSpeech?(message) }
            return
        }
        onMetric?("live.route", elapsed, decision.kind.rawValue)
        onRequest?(LiveRequest(epoch:active.epoch, utterance:transcript, decision:decision,
                               callID:callID, anchor:active.start))
    }
}
