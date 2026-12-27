import Foundation

// MARK: - Single-Session Persistent Working Memory with 3-Tier Pyramid Compression
//
// Scope & Privacy Invariant:
// - Strictly scoped to ONE active conversation session (`sessionID`, RAM-only).
// - Zero cross-session / long-term disk persistence: wiped 100% clean (`clearSession()`)
//   when the user ends the conversation or starts a fresh voice session.
// - Three-Tier Pyramid Compression keeps total prompt budget tightly bounded (~350-820 chars)
//   even across 50+ turns and multi-app switches without 45-second amnesia:
//     Tier 1: Pinned Session Anchor (`macroObjective` + explicit user `constraints` + `keyEntities`)
//     Tier 2: Rolling Compressed Synopsis (`compressedSynopsis`, <= 360 chars, structural coalescing + async LLM semantic refinement)
//     Tier 3: Verbatim Sliding Window (`recentTurns`, last 4 turns across ALL apps)

struct SessionMemoryTurn: Equatable, Sendable {
    let index: Int
    let goal: String
    let appName: String
    let appBundle: String
    let receipts: [String]
    let state: RunState
    let outcome: String
    var inAppEffects: Int? = nil
}

@MainActor
final class ConversationWorkingMemory {
    nonisolated static let recentWindowLimit = 4
    nonisolated static let maxRecentChars = 540
    nonisolated static let maxSynopsisChars = 360
    nonisolated static let maxConstraints = 4
    nonisolated static let maxEntities = 8
    /// Continuity window across brief mic toggles (10 minutes); cleared on expiry, lock/sleep, or explicit reset.
    nonisolated static let sessionIdleTTL: TimeInterval = 600

    private(set) var sessionID: UUID = UUID()
    private(set) var isSessionActive: Bool = false
    private(set) var turnCounter: Int = 0
    private(set) var lastActivityAt: Date = .distantPast

    // Tier 1: Pinned Anchor
    private(set) var macroObjective: String = ""
    private var macroPinnedWithZeroInAppEffects: Bool = false
    private var macroPinnedFromRawUtterance: Bool = false
    private(set) var constraints: [String] = []
    private(set) var keyEntities: [String] = []

    // Tier 2: Rolling Compressed Digest
    private(set) var compressedSynopsis: String = ""
    private var pendingSemanticTurns: [SessionMemoryTurn] = []
    private var digestRevision: UInt64 = 0
    private var semanticTask: Task<Void, Never>?

    // Tier 3: Verbatim Recent Sliding Window (cross-app)
    private(set) var recentTurns: [SessionMemoryTurn] = []

    func startNewSession(id: UUID = UUID()) {
        semanticTask?.cancel()
        semanticTask = nil
        sessionID = id
        isSessionActive = true
        turnCounter = 0
        lastActivityAt = .distantPast
        macroObjective = ""
        macroPinnedWithZeroInAppEffects = false
        macroPinnedFromRawUtterance = false
        constraints.removeAll()
        keyEntities.removeAll()
        compressedSynopsis = ""
        pendingSemanticTurns.removeAll()
        digestRevision &+= 1
        recentTurns.removeAll()
    }

    func isExpired(now: Date = Date()) -> Bool {
        guard hasMemory, lastActivityAt != .distantPast else { return false }
        return now.timeIntervalSince(lastActivityAt) > Self.sessionIdleTTL
    }

    /// Re-attaches a fresh voice session while preserving recent working memory within `sessionIdleTTL`.
    func attachVoiceSession(id: UUID = UUID(), now: Date = Date()) {
        if !hasMemory || isExpired(now: now) {
            startNewSession(id: id)
            return
        }
        sessionID = id
        isSessionActive = true
    }

    /// Wipes all memory of the ended conversation session so zero state leaks into future sessions.
    func clearSession() {
        semanticTask?.cancel()
        semanticTask = nil
        sessionID = UUID()
        isSessionActive = false
        turnCounter = 0
        lastActivityAt = .distantPast
        macroObjective = ""
        macroPinnedWithZeroInAppEffects = false
        macroPinnedFromRawUtterance = false
        constraints.removeAll()
        keyEntities.removeAll()
        compressedSynopsis = ""
        pendingSemanticTurns.removeAll()
        digestRevision &+= 1
        recentTurns.removeAll()
    }

    var hasMemory: Bool {
        !macroObjective.isEmpty || !compressedSynopsis.isEmpty || !recentTurns.isEmpty
    }

    var needsSemanticRefinement: Bool {
        pendingSemanticTurns.count >= 3
    }

    func recordTurn(
        goal rawGoal: String,
        appName rawApp: String,
        appBundle: String,
        delivered: [String],
        state: RunState,
        outcome rawOutcome: String,
        lastThought rawThought: String = "",
        inAppEffects: Int? = nil,
        rawUtterance: String? = nil,
        isDisputed: Bool = false,
        now: Date = Date()
    ) {
        if isExpired(now: now) {
            startNewSession(id: sessionID)
        }
        let cleanGoal = String(rawGoal.redacted.compact.prefix(140)).trimmed
        let cleanRaw = rawUtterance.map { String($0.redacted.compact.prefix(140)).trimmed } ?? ""
        guard !cleanGoal.isEmpty else { return }

        // Ignore pure empty stop filler turns or incomplete verb stubs with zero action receipts
        if state == .stopped && delivered.isEmpty && (cleanGoal.count <= 3 || SpeechCommands.isUnfinishedClause(cleanGoal)) {
            return
        }

        if !isSessionActive {
            // Transient non-voice session until explicit reset or idle TTL
            isSessionActive = true
        }
        lastActivityAt = now

        turnCounter += 1
        let appLabel = rawApp.trimmed.isEmpty ? (appBundle.isEmpty ? "桌面" : appBundle) : rawApp.trimmed
        var compactReceipts = Array(delivered.map { String($0.redacted.compact.prefix(36)) }.suffix(3))
        let cleanThought = String(rawThought.redacted.compact.prefix(48)).trimmed
        if !cleanThought.isEmpty, !delivered.isEmpty {
            compactReceipts.append("意图:\(cleanThought)")
        }
        let cleanOutcome = Self.compactOutcome(rawOutcome, state: state)
        let rawSubstantive = !cleanRaw.isEmpty && TranscriptCursor.normalized(SpokenPrefix.clean(cleanRaw)).count >= 6
        let pinCandidate = rawSubstantive ? cleanRaw : cleanGoal

        updatePinnedAnchors(
            goal: cleanGoal,
            pinGoal: pinCandidate,
            fromRawUtterance: rawSubstantive,
            appName: appLabel,
            state: state,
            hasReceipts: !delivered.isEmpty,
            inAppEffects: inAppEffects,
            isDisputed: isDisputed,
            thought: cleanThought,
            outcome: cleanOutcome,
            allowObjectivePin: true
        )

        let displayGoal: String
        if !cleanRaw.isEmpty && !SpeechSteering.equivalent(cleanRaw, cleanGoal) && (isDisputed || inAppEffects == 0) {
            displayGoal = String("\(cleanRaw)（\(cleanGoal)）".prefix(140))
        } else {
            displayGoal = cleanGoal
        }

        let turn = SessionMemoryTurn(
            index: turnCounter,
            goal: displayGoal,
            appName: appLabel,
            appBundle: appBundle,
            receipts: compactReceipts,
            state: state,
            outcome: cleanOutcome,
            inAppEffects: inAppEffects
        )

        // Coalesce consecutive identical duplicate retries in the same app (including repeated 0-in-app-effect completed loops)
        if let last = recentTurns.last,
           last.appName == turn.appName,
           (SpeechSteering.equivalent(last.goal, turn.goal) ||
            (last.state == .completed && turn.state == .completed && last.inAppEffects == 0 && turn.inAppEffects == 0 && last.outcome == turn.outcome)),
           (last.state != .completed || (last.inAppEffects == 0 && turn.inAppEffects == 0)) {
            recentTurns[recentTurns.count - 1] = turn
        } else {
            recentTurns.append(turn)
        }

        evictAndCompactIfNeeded()
    }

    /// Records pure Live conversational turns (`answer_user` / `ask_user`) so front-end discussion
    /// (e.g. style, technique, constraints) flows seamlessly to the background planner without hijacking `macroObjective`.
    func recordConversationTurn(
        utterance rawUtterance: String,
        reply rawReply: String,
        appName rawApp: String,
        appBundle: String,
        isQuestion: Bool,
        now: Date = Date()
    ) {
        if isExpired(now: now) {
            startNewSession(id: sessionID)
        }
        let cleanUtterance = String(rawUtterance.redacted.compact.prefix(140)).trimmed
        guard cleanUtterance.count >= 2 else { return }
        if !isSessionActive { isSessionActive = true }
        lastActivityAt = now
        turnCounter += 1
        let appLabel = rawApp.trimmed.isEmpty ? (appBundle.isEmpty ? "对话" : appBundle) : rawApp.trimmed
        let state: RunState = isQuestion ? .question : .completed
        let cleanReply = Self.compactOutcome(rawReply, state: state)

        updatePinnedAnchors(
            goal: cleanUtterance,
            pinGoal: cleanUtterance,
            fromRawUtterance: true,
            appName: appLabel,
            state: state,
            hasReceipts: false,
            inAppEffects: nil,
            isDisputed: false,
            thought: "",
            outcome: cleanReply,
            allowObjectivePin: false
        )

        let turn = SessionMemoryTurn(
            index: turnCounter,
            goal: cleanUtterance,
            appName: appLabel,
            appBundle: appBundle,
            receipts: [],
            state: state,
            outcome: cleanReply
        )
        recentTurns.append(turn)
        evictAndCompactIfNeeded()
    }

    /// Generates compact, high-signal 3-tier memory lines (~350-820 chars max) for LLM/VLM/Realtime prompts.
    func contextLines(currentGoal: String = "", now: Date = Date()) -> [String] {
        guard hasMemory, !isExpired(now: now) else { return [] }
        var lines = [
            "同一听写会话上下文（供消解“它/这个/刚才”指代与分句衔接；当前目标优先，对照最新画面核实，勿重复已生效操作）："
        ]

        // Tier 1: Pinned Objective & Constraints
        var anchorParts = [String]()
        if !macroObjective.isEmpty && macroObjective != currentGoal.trimmed {
            anchorParts.append("主线任务：\(macroObjective)")
        }
        if !constraints.isEmpty {
            anchorParts.append("用户约束：\(constraints.joined(separator: "；"))")
        }
        if !keyEntities.isEmpty {
            anchorParts.append("涉及对象：\(keyEntities.joined(separator: "、"))")
        }
        if !anchorParts.isEmpty {
            lines.append("【本轮对话记忆锚点】" + anchorParts.joined(separator: "｜"))
        }

        // Tier 2: Rolling Compressed Digest of older turns
        if !compressedSynopsis.isEmpty {
            lines.append("【本轮前情压缩摘要】" + compressedSynopsis)
        }

        // Tier 3: Verbatim Recent Sliding Window (cross-app!)
        for t in recentTurns {
            let actPart: String
            if t.inAppEffects == 0 {
                actPart = t.receipts.isEmpty
                    ? "（未执行桌面操作）"
                    : "（无应用内操作：\(t.receipts.joined(separator: "→"))）"
            } else {
                actPart = t.receipts.isEmpty ? "" : "（动作：\(t.receipts.joined(separator: "→"))）"
            }
            let outPart = t.outcome.isEmpty ? t.state.label : "\(t.state.label)：\(t.outcome)"
            lines.append("会话#\(t.index) [\(t.appName)] 用户「\(t.goal)」\(actPart) → \(outPart)")
        }

        return lines
    }

    /// Merges 3-tier cross-app working memory with any immediate same-app steering receipts without duplication.
    func mergedHistory(with immediateContext: [String], currentGoal: String, now: Date = Date()) -> [String] {
        let mem = contextLines(currentGoal: currentGoal, now: now)
        var seen = Set<String>()
        return (mem + immediateContext).filter { seen.insert($0).inserted }
    }

    /// Compact single-paragraph summary (<= maxChars) for injecting into the frontend Live WebRTC session.
    func liveMemorySummary(maxChars: Int = 340, now: Date = Date()) -> String {
        guard hasMemory, !isExpired(now: now) else { return "" }
        var parts = [String]()
        if !macroObjective.isEmpty { parts.append("主线：\(String(macroObjective.prefix(64)))") }
        if !constraints.isEmpty { parts.append("要求：\(constraints.joined(separator: "、"))") }
        if !keyEntities.isEmpty { parts.append("主题：\(keyEntities.suffix(5).joined(separator: "、"))") }
        if !compressedSynopsis.isEmpty { parts.append("前情：\(String(compressedSynopsis.prefix(96)))") }
        let tail = recentTurns.suffix(2).map { t in
            let out = t.outcome.isEmpty ? t.state.label : String(t.outcome.prefix(32))
            return "「\(String(t.goal.prefix(36)))」→\(out)"
        }
        if !tail.isEmpty { parts.append("最近：\(tail.joined(separator: "；"))") }
        let joined = parts.joined(separator: "｜").redacted.compact
        return joined.count <= maxChars ? joined : String(joined.prefix(maxChars - 1)) + "…"
    }

    // MARK: - Tier 1 Pinned Anchor Extraction

    private func updatePinnedAnchors(
        goal: String,
        pinGoal: String,
        fromRawUtterance: Bool,
        appName: String,
        state: RunState,
        hasReceipts: Bool,
        inAppEffects: Int?,
        isDisputed: Bool,
        thought: String,
        outcome: String,
        allowObjectivePin: Bool
    ) {
        if !appName.isEmpty && appName != "桌面" && appName != "对话" {
            insertBoundedUnique(appName, into: &keyEntities, limit: Self.maxEntities)
        }
        // Extract quoted titles / book-title marks 《...》 or 「...」 across goal, step thought, and outcome as pinned entities
        for source in [goal, thought, outcome] where !source.isEmpty {
            var cursor = source.startIndex
            while cursor < source.endIndex {
                var matchedNext: String.Index?
                for pair in [("《", "》"), ("「", "」"), ("\"", "\"")] {
                    if let r1 = source.range(of: pair.0, range: cursor..<source.endIndex),
                       let r2 = source.range(of: pair.1, range: r1.upperBound..<source.endIndex) {
                        let entity = String(source[r1.upperBound..<r2.lowerBound]).trimmed
                        if (2...24).contains(entity.count) {
                            insertBoundedUnique(entity, into: &keyEntities, limit: Self.maxEntities)
                        }
                        if matchedNext == nil || r2.upperBound < matchedNext! {
                            matchedNext = r2.upperBound
                        }
                    }
                }
                guard let next = matchedNext, next > cursor else { break }
                cursor = next
            }
        }

        // Extract unquoted technique/style/format topic phrases from user voice ASR (which rarely adds 《》 quotes),
        // e.g. "你知道什么是蒙太奇剪辑手法吗" -> pins "蒙太奇剪辑手法" in Tier 1.
        let topicPattern = #"([\p{Han}A-Za-z0-9]{2,12}(?:手法|风格|节奏|模式|格式|模板|滤镜|特效|色调|布局))"#
        if let regex = try? NSRegularExpression(pattern: topicPattern) {
            let nsGoal = goal as NSString
            let matches = regex.matches(in: goal, range: NSRange(location: 0, length: nsGoal.length))
            let leadMarkers = ["什么是","什么叫","了解一下","了解","知道","用的是","采用","使用","按照","根据","需要","想要","关于","一下","的","用","按","把"]
            for m in matches.prefix(2) {
                var token = nsGoal.substring(with: m.range(at: 1)).trimmed
                for _ in 0..<3 {
                    var bestCut: String.Index?
                    for lead in leadMarkers {
                        if let r = token.range(of: lead, options: .backwards),
                           token.distance(from: r.upperBound, to: token.endIndex) >= 3 {
                            if bestCut == nil || r.upperBound > bestCut! {
                                bestCut = r.upperBound
                            }
                        }
                    }
                    guard let cut = bestCut else { break }
                    token = String(token[cut...]).trimmed
                }
                if (3...16).contains(token.count) && !["什么手法","什么风格","什么格式","什么模式"].contains(token) {
                    insertBoundedUnique(token, into: &keyEntities, limit: Self.maxEntities)
                }
            }
        }

        // Detect explicit user constraints / preferences / corrections (skip bare questions)
        let isQuestionUtterance = goal.contains("？") || goal.contains("?") || goal.hasSuffix("吗")
        let constraintMarkers = ["不要", "不能", "别", "必须", "一定要", "按照", "改成", "换成", "只要", "优先", "需要", "风格", "手法"]
        if !isQuestionUtterance, constraintMarkers.contains(where: goal.contains), goal.count <= 60, !SpeechCommands.isUnfinishedClause(goal) {
            insertBoundedUnique(goal, into: &constraints, limit: Self.maxConstraints)
        }

        guard allowObjectivePin else { return }

        // Pin the conversation's opening substantive objective so intermediate steps never overwrite
        // what the user originally asked for; never pin incomplete verb stubs (e.g. "帮我，将") or zero-action clarifications.
        let normLen = TranscriptCursor.normalized(SpokenPrefix.clean(pinGoal)).count
        let isSubstantiveGoal = normLen >= 4
            && !SpeechCommands.isUnfinishedClause(pinGoal)
            && !((state == .question || state == .stopped) && !hasReceipts)
        let explicitTopicPivot = ["换个任务", "换一件事", "另外帮我", "现在不弄", "不看这个了", "改做"].contains(where: goal.contains)
        if macroObjective.isEmpty && isSubstantiveGoal {
            macroObjective = String(pinGoal.prefix(96))
            macroPinnedWithZeroInAppEffects = (inAppEffects == 0)
            macroPinnedFromRawUtterance = fromRawUtterance
        } else if explicitTopicPivot && isSubstantiveGoal && normLen >= 6 {
            macroObjective = String(pinGoal.prefix(96))
            macroPinnedWithZeroInAppEffects = (inAppEffects == 0)
            macroPinnedFromRawUtterance = fromRawUtterance
        } else if isDisputed && macroPinnedWithZeroInAppEffects && fromRawUtterance && !macroPinnedFromRawUtterance && isSubstantiveGoal && normLen >= 6 {
            macroObjective = String(pinGoal.prefix(96))
            macroPinnedWithZeroInAppEffects = (inAppEffects == 0)
            macroPinnedFromRawUtterance = true
        } else if (inAppEffects ?? 0) > 0 {
            macroPinnedWithZeroInAppEffects = false
        }
    }

    private func insertBoundedUnique(_ item: String, into list: inout [String], limit: Int) {
        let cleanItem = item.trimmed
        guard !cleanItem.isEmpty else { return }
        list.removeAll { $0.localizedCaseInsensitiveCompare(cleanItem) == .orderedSame }
        list.append(cleanItem)
        if list.count > limit {
            list.removeFirst(list.count - limit)
        }
    }

    // MARK: - Tier 2 Structural & Semantic Compression

    private func evictAndCompactIfNeeded() {
        var evicted = [SessionMemoryTurn]()
        while recentTurns.count > Self.recentWindowLimit ||
              (recentTurns.count > 2 && recentTurnsCharCount > Self.maxRecentChars) {
            evicted.append(recentTurns.removeFirst())
        }
        guard !evicted.isEmpty else { return }
        pendingSemanticTurns.append(contentsOf: evicted)
        if pendingSemanticTurns.count > 12 {
            pendingSemanticTurns.removeFirst(pendingSemanticTurns.count - 12)
        }
        compressedSynopsis = Self.deterministicCoalesce(existingSynopsis: compressedSynopsis, newlyEvicted: evicted)
        digestRevision &+= 1
    }

    private var recentTurnsCharCount: Int {
        recentTurns.reduce(0) { $0 + $1.goal.count + $1.outcome.count + $1.appName.count + 16 }
    }

    /// Zero-latency (<0.1ms) structural compaction: groups consecutive turns by app,
    /// strips intermediate noise, and enforces `maxSynopsisChars` with salience-preserving boundary pruning.
    nonisolated static func deterministicCoalesce(existingSynopsis: String, newlyEvicted: [SessionMemoryTurn]) -> String {
        var segments = [String]()
        if !existingSynopsis.trimmed.isEmpty {
            segments.append(existingSynopsis.trimmed)
        }

        var groupedApp = ""
        var groupedItems = [String]()
        func flushGroup() {
            guard !groupedItems.isEmpty else { return }
            let joined = groupedItems.joined(separator: " → ")
            segments.append("[\(groupedApp)] \(joined)")
            groupedItems.removeAll()
        }

        for t in newlyEvicted {
            // Skip superseded/stopped empty intermediate clauses when compacting older history
            if t.state == .stopped && t.receipts.isEmpty { continue }
            if t.appName != groupedApp {
                flushGroup()
                groupedApp = t.appName
            }
            let shortGoal = String(t.goal.prefix(28))
            let statusBadge: String
            switch t.state {
            case .completed:
                statusBadge = t.outcome.isEmpty ? "✓" : "✓(\(String(t.outcome.prefix(22))))"
            case .question:
                statusBadge = "?(待确认:\(String(t.outcome.prefix(20))))"
            case .failed:
                statusBadge = "×(\(String(t.outcome.prefix(18))))"
            case .stopped, .running:
                statusBadge = "↻"
            }
            groupedItems.append("\(shortGoal)\(statusBadge)")
        }
        flushGroup()

        var combined = segments.joined(separator: "；")
        if combined.count <= maxSynopsisChars {
            return combined
        }
        // Salience-aware tail retention on clause boundaries (`；`) so the synopsis never cuts mid-thought
        var parts = combined.split(separator: "；").map(String.init)
        while parts.count > 1 && parts.joined(separator: "；").count > maxSynopsisChars {
            parts.removeFirst()
        }
        combined = parts.joined(separator: "；")
        if combined.count > maxSynopsisChars {
            combined = "…" + String(combined.suffix(maxSynopsisChars - 1))
        }
        return combined
    }

    /// Optional non-blocking background LLM semantic summarization when >= 3 evicted turns accumulate.
    /// Never blocks UI/operator steps and verifies `sessionID` + `digestRevision` before committing.
    func scheduleSemanticRefinement(client: ModelClient, provider: Provider) {
        guard isSessionActive, needsSemanticRefinement, semanticTask == nil else { return }
        let capturedSession = sessionID
        let capturedRev = digestRevision
        let oldSynopsis = compressedSynopsis
        let batch = pendingSemanticTurns
        let objective = macroObjective

        let batchText = batch.map { t in
            "#\(t.index) [\(t.appName)] \(t.goal) -> \(t.state.label): \(t.outcome)"
        }.joined(separator: "\n")

        semanticTask = Task(priority: .utility) { [weak self] in
            defer { self?.semanticTask = nil }
            let sys = """
            你是桌面操作会话记忆压缩器。请将「已有摘要」与「新增历史步骤」合并压缩为一段不超过 140 字的高密度中文单行摘要，保留：核心目的、已完成的关键结果（应用名/搜索词/具体条目）、以及尚未完成的待续状态；剔除重复点击和寒暄。只输出纯 JSON：{"synopsis":"压缩后的单行摘要"}
            """
            let usr = """
            主线目标：\(objective)
            已有摘要：\(oldSynopsis.isEmpty ? "无" : oldSynopsis)
            新增步骤：
            \(batchText)
            """
            guard let raw = try? await client.completeStructuredText(
                provider: provider,
                systemPrompt: sys,
                userPrompt: usr,
                image: nil,
                priority: .background,
                globalQuiet: true
            ),
            !Task.isCancelled,
            let obj = DirectorJSONExtractor.extractJSONObject(raw),
            let syn = (obj["synopsis"] as? String)?.trimmed.redacted,
            !syn.isEmpty else {
                return
            }
            guard let self, self.isSessionActive, self.sessionID == capturedSession else { return }
            if self.digestRevision == capturedRev {
                self.compressedSynopsis = String(syn.prefix(Self.maxSynopsisChars))
                self.pendingSemanticTurns.removeAll()
            }
        }
    }

    private static func compactOutcome(_ raw: String, state: RunState) -> String {
        let s = raw.redacted.compact.trimmed
        if s.isEmpty || s == "WebRTC 会话已结束。" || s == "已按新指令调整。" {
            return ""
        }
        let maxLen = (state == .question || state == .completed) ? 56 : 36
        return s.count <= maxLen ? s : String(s.prefix(maxLen)) + "…"
    }
}
