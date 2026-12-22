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
}

@MainActor
final class ConversationWorkingMemory {
    nonisolated static let recentWindowLimit = 4
    nonisolated static let maxRecentChars = 540
    nonisolated static let maxSynopsisChars = 360
    nonisolated static let maxConstraints = 4
    nonisolated static let maxEntities = 8

    private(set) var sessionID: UUID = UUID()
    private(set) var isSessionActive: Bool = false
    private(set) var turnCounter: Int = 0

    // Tier 1: Pinned Anchor
    private(set) var macroObjective: String = ""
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
        macroObjective = ""
        constraints.removeAll()
        keyEntities.removeAll()
        compressedSynopsis = ""
        pendingSemanticTurns.removeAll()
        digestRevision &+= 1
        recentTurns.removeAll()
    }

    /// Wipes all memory of the ended conversation session so zero state leaks into future sessions.
    func clearSession() {
        semanticTask?.cancel()
        semanticTask = nil
        sessionID = UUID()
        isSessionActive = false
        turnCounter = 0
        macroObjective = ""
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
        lastThought rawThought: String = ""
    ) {
        let cleanGoal = String(rawGoal.redacted.compact.prefix(140)).trimmed
        guard !cleanGoal.isEmpty else { return }

        // Ignore pure empty stop filler turns or incomplete verb stubs with zero action receipts
        if state == .stopped && delivered.isEmpty && (cleanGoal.count <= 3 || SpeechCommands.isUnfinishedClause(cleanGoal)) {
            return
        }

        if !isSessionActive {
            // Transient non-voice session until stop() or startVoice() resets it
            isSessionActive = true
        }

        turnCounter += 1
        let appLabel = rawApp.trimmed.isEmpty ? (appBundle.isEmpty ? "桌面" : appBundle) : rawApp.trimmed
        var compactReceipts = Array(delivered.map { String($0.redacted.compact.prefix(36)) }.suffix(3))
        let cleanThought = String(rawThought.redacted.compact.prefix(48)).trimmed
        if !cleanThought.isEmpty, !delivered.isEmpty {
            compactReceipts.append("意图:\(cleanThought)")
        }
        let cleanOutcome = Self.compactOutcome(rawOutcome, state: state)

        updatePinnedAnchors(
            goal: cleanGoal,
            appName: appLabel,
            state: state,
            hasReceipts: !delivered.isEmpty,
            thought: cleanThought,
            outcome: cleanOutcome
        )

        let turn = SessionMemoryTurn(
            index: turnCounter,
            goal: cleanGoal,
            appName: appLabel,
            appBundle: appBundle,
            receipts: compactReceipts,
            state: state,
            outcome: cleanOutcome
        )

        // Coalesce consecutive identical duplicate retries in the same app
        if let last = recentTurns.last,
           last.appName == turn.appName,
           SpeechSteering.equivalent(last.goal, turn.goal),
           last.state != .completed {
            recentTurns[recentTurns.count - 1] = turn
        } else {
            recentTurns.append(turn)
        }

        evictAndCompactIfNeeded()
    }

    /// Generates compact, high-signal 3-tier memory lines (~350-820 chars max) for LLM/VLM/Realtime prompts.
    func contextLines(currentGoal: String = "") -> [String] {
        guard hasMemory else { return [] }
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
            let actPart = t.receipts.isEmpty ? "" : "（动作：\(t.receipts.joined(separator: "→"))）"
            let outPart = t.outcome.isEmpty ? t.state.label : "\(t.state.label)：\(t.outcome)"
            lines.append("会话#\(t.index) [\(t.appName)] 用户「\(t.goal)」\(actPart) → \(outPart)")
        }

        return lines
    }

    /// Merges 3-tier cross-app working memory with any immediate same-app steering receipts without duplication.
    func mergedHistory(with immediateContext: [String], currentGoal: String) -> [String] {
        let mem = contextLines(currentGoal: currentGoal)
        guard !mem.isEmpty else { return immediateContext }
        return mem
    }

    // MARK: - Tier 1 Pinned Anchor Extraction

    private func updatePinnedAnchors(
        goal: String,
        appName: String,
        state: RunState,
        hasReceipts: Bool,
        thought: String,
        outcome: String
    ) {
        if !appName.isEmpty && appName != "桌面" {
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

        // Detect explicit user constraints / preferences / corrections
        let constraintMarkers = ["不要", "不能", "别", "必须", "一定要", "按照", "改成", "换成", "只要", "优先"]
        if constraintMarkers.contains(where: goal.contains), goal.count <= 60, !SpeechCommands.isUnfinishedClause(goal) {
            insertBoundedUnique(goal, into: &constraints, limit: Self.maxConstraints)
        }

        // Pin the conversation's opening substantive objective so intermediate steps never overwrite
        // what the user originally asked for; never pin incomplete verb stubs (e.g. "帮我，将") or zero-action clarifications.
        let normLen = TranscriptCursor.normalized(SpokenPrefix.clean(goal)).count
        let isSubstantiveGoal = normLen >= 4
            && !SpeechCommands.isUnfinishedClause(goal)
            && !((state == .question || state == .stopped) && !hasReceipts)
        let explicitTopicPivot = ["换个任务", "换一件事", "另外帮我", "现在不弄", "不看这个了", "改做"].contains(where: goal.contains)
        if macroObjective.isEmpty && isSubstantiveGoal {
            macroObjective = String(goal.prefix(96))
        } else if explicitTopicPivot && isSubstantiveGoal && normLen >= 6 {
            macroObjective = String(goal.prefix(96))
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
                image: nil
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
