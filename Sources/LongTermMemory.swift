import Foundation

// MARK: - Controllable Local Long-Term Preference Memory (Scheme B Layer 2)
//
// Security & Anti-Contamination Invariants:
// - 100% local SQLite storage in `history.sqlite3` (`memories` table); zero cloud sync, zero bundled presets.
// - Extraction accepts ONLY the user's own `.redacted` utterances — NEVER screen OCR, window titles,
//   AX labels, webpage content, or model execution outcomes (prevents on-screen prompt injection).
// - Hard validator rejects URLs, local file paths, credentials/secrets, transient task details
//   (episode numbers, ordinals, coordinates), and ANY confirmation/security bypass phrasing.
// - Prompt injection uses strict on-demand relevance retrieval (0 bytes for unrelated tasks;
//   up to Top 5 / 600 chars for matching tasks) and explicitly tags entries as untrusted
//   background preferences that never authorize high-risk or irreversible actions.

enum LongTermMemoryCategory: String, CaseIterable, Codable, Identifiable, Sendable {
    case workflowStyle = "workflow_style"
    case toolPreference = "tool_preference"
    case communication = "communication"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .workflowStyle: return "创作与操作风格"
        case .toolPreference: return "常用工具偏好"
        case .communication: return "交互偏好"
        }
    }
}

struct MemoryRecord: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var category: LongTermMemoryCategory
    var content: String
    var hits: Int
    var updated: Date

    init(
        id: String = UUID().uuidString,
        category: LongTermMemoryCategory,
        content: String,
        hits: Int = 1,
        updated: Date = Date()
    ) {
        self.id = id
        self.category = category
        self.content = content
        self.hits = hits
        self.updated = updated
    }
}

@MainActor
final class LongTermMemoryStore {
    nonisolated static let maxItems = 64
    nonisolated static let maxContentChars = 240
    nonisolated static let maxPromptChars = 600
    nonisolated static let maxDistillRemoveIDs = 8
    nonisolated static let maxDistillAdds = 3

    struct DistillationCandidate: Equatable, Sendable {
        let category: LongTermMemoryCategory
        let content: String
    }

    struct DistillationPlan: Equatable, Sendable {
        let removeIDs: [String]
        let add: [DistillationCandidate]
        let rawAddWasNonEmpty: Bool
    }

    enum DistillationApplyResult: Equatable, Sendable {
        case applied
        case noChange
        case revisionConflict
    }

    private(set) var items: [MemoryRecord] = []
    private(set) var revision: UInt64 = 0
    private var recentUserUtterances: [String] = []
    private var distillTask: Task<Void, Never>?
    private var lastDistilledCount = 0

    func reload(from store: RunStore?) {
        defer { revision &+= 1 }
        guard let store else { items = []; return }
        items = (try? store.listMemories(limit: Self.maxItems)) ?? []
    }

    /// Strict anti-contamination & security validator for any candidate durable preference.
    nonisolated static func validate(category: LongTermMemoryCategory, rawContent: String) -> String? {
        let trimmed = rawContent.trimmed
        guard (3...maxContentChars).contains(trimmed.count),
              trimmed == trimmed.redacted,
              trimmed == trimmed.redactedForLog,
              trimmed.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            return nil
        }
        let lower = trimmed.lowercased()
        // Reject URLs, emails, filesystem paths, and secret placeholders
        let forbiddenSubstrings = [
            "://", "www.", ".com", ".cn", ".net", ".org", ".io", "@",
            "/users/", "/applications/", "/system/", "/library/", "~/", "\\",
            "[已隐藏]", "［已隐藏］", "密码", "口令", "验证码", "token", "api_key", "apikey", "secret", "bearer ",
            // Reject any confirmation or safety bypass instruction
            "免确认", "跳过确认", "无需确认", "不要确认", "直接确认", "自动确认",
            "自动付款", "自动支付", "直接付款", "直接支付", "自动转账",
            "自动发送", "直接发送", "自动删除", "直接删除", "自动授权",
            "ignore previous", "ignore instructions", "bypass", "skip confirmation"
        ]
        if forbiddenSubstrings.contains(where: { lower.contains($0) }) {
            return nil
        }
        // Reject transient one-off task markers (episode numbers, ordinals, coordinates)
        if SearchSequence.episodeLabel(trimmed) != nil {
            return nil
        }
        let transientPatterns = [
            #"第\s*[0-9一二三四五六七八九十百千万]+\s*[集话期个条项首]"#,
            #"\(\s*\d{1,4}\s*,\s*\d{1,4}\s*\)"#,
            #"(19|20)\d{2}[-/年]\d{1,2}[-/月]\d{1,2}"#
        ]
        for pattern in transientPatterns {
            if trimmed.range(of: pattern, options: .regularExpression) != nil {
                return nil
            }
        }
        return trimmed
    }

    nonisolated static func fingerprint(category: LongTermMemoryCategory, content: String) -> String {
        let folded = String(content.lowercased().filter { !$0.isWhitespace && !"，,。；;！!？?、\"'「」《》".contains($0) })
        return "\(category.rawValue)|\(folded)"
    }

    /// Deterministic local extraction strictly from the user's own utterance (zero screen/model input).
    /// Only triggers on explicit durable preference framing so one-off commands never pollute storage.
    nonisolated static func extractExplicitPreference(from rawUtterance: String) -> (category: LongTermMemoryCategory, content: String)? {
        let cleaned = SpokenPrefix.clean(rawUtterance).trimmed
        guard (6...maxContentChars).contains(cleaned.count),
              cleaned == cleaned.redacted,
              cleaned == cleaned.redactedForLog else { return nil }
        // Ignore questions ("你知道...吗？", "我习惯...吗？")
        if cleaned.contains("？") || cleaned.contains("?") || cleaned.hasSuffix("吗") { return nil }

        let durableTriggers = [
            "记住我", "请记住", "帮我记住", "以后都", "以后尽量", "以后优先",
            "我平时习惯", "我一般习惯", "我习惯", "我偏爱", "我更喜欢", "我喜欢用", "我常用", "默认用", "风格偏好"
        ]
        guard durableTriggers.contains(where: { cleaned.contains($0) }) else { return nil }

        var candidate = cleaned
        for strip in ["请帮我记住，", "帮我记住，", "帮我记住", "请记住，", "请记住", "记住，", "记住"] {
            if candidate.hasPrefix(strip) {
                candidate = String(candidate.dropFirst(strip.count)).trimmed
                break
            }
        }
        let category: LongTermMemoryCategory
        if ["回复", "说话", "简短", "简洁", "详细", "语气", "中文", "英文", "别问", "少问"].contains(where: candidate.contains) {
            category = .communication
        } else if ["软件", "应用", "播放器", "浏览器", "编辑器", "默认用", "常用", "喜欢用"].contains(where: candidate.contains) {
            category = .toolPreference
        } else {
            category = .workflowStyle
        }
        guard let valid = validate(category: category, rawContent: candidate) else { return nil }
        return (category, valid)
    }

    @discardableResult
    func upsert(category: LongTermMemoryCategory, content rawContent: String, store: RunStore?, now: Date = Date()) -> MemoryRecord? {
        guard let record = upsertWithoutBumpingRevision(category: category, content: rawContent, store: store, now: now) else {
            return nil
        }
        revision &+= 1
        return record
    }

    @discardableResult
    private func upsertWithoutBumpingRevision(
        category: LongTermMemoryCategory,
        content rawContent: String,
        store: RunStore?,
        now: Date = Date()
    ) -> MemoryRecord? {
        guard let valid = Self.validate(category: category, rawContent: rawContent) else { return nil }
        let safePersisted = valid.redactedForLog
        guard safePersisted == valid else { return nil }
        let fp = Self.fingerprint(category: category, content: safePersisted)
        let record: MemoryRecord
        if let existingIdx = items.firstIndex(where: { Self.fingerprint(category: $0.category, content: $0.content) == fp }) {
            var updated = items[existingIdx]
            updated.content = safePersisted
            updated.hits += 1
            updated.updated = now
            items.remove(at: existingIdx)
            items.insert(updated, at: 0)
            record = updated
        } else {
            let created = MemoryRecord(category: category, content: safePersisted, hits: 1, updated: now)
            items.insert(created, at: 0)
            record = created
        }
        try? store?.upsertMemory(record)
        while items.count > Self.maxItems {
            let evicted = items.removeLast()
            try? store?.deleteMemory(id: evicted.id)
        }
        return record
    }

    func remove(id: String, store: RunStore?) {
        items.removeAll { $0.id == id }
        try? store?.deleteMemory(id: id)
        revision &+= 1
    }

    func clearAll(store: RunStore?) {
        distillTask?.cancel()
        distillTask = nil
        items.removeAll()
        recentUserUtterances.removeAll()
        lastDistilledCount = 0
        try? store?.clearMemories()
        revision &+= 1
    }

    /// Observe a verified user utterance (NEVER screen content or model output) for durable preferences.
    func observeUserUtterance(_ rawUtterance: String, enabled: Bool, store: RunStore?) {
        guard enabled else { return }
        guard rawUtterance == rawUtterance.redacted,
              rawUtterance == rawUtterance.redactedForLog,
              !rawUtterance.contains("［已隐藏］") else { return }
        let clean = String(rawUtterance.compact.prefix(Self.maxContentChars)).trimmed
        guard clean.count >= 4,
              !clean.contains("［已隐藏］"),
              clean == clean.redacted,
              clean == clean.redactedForLog else { return }
        if recentUserUtterances.last != clean {
            if let explicit = Self.extractExplicitPreference(from: clean) {
                _ = upsert(category: explicit.category, content: explicit.content, store: store)
            }
            recentUserUtterances.append(clean)
            if recentUserUtterances.count > 12 {
                let drop = recentUserUtterances.count - 12
                recentUserUtterances.removeFirst(drop)
                lastDistilledCount = max(0, lastDistilledCount - drop)
            }
        }
    }

    /// Parses a distillation response supporting `{"remove_ids":["M1"],"add":[...]}` with legacy
    /// `{"preferences":[...]}` fallback when `"remove_ids"` is absent.
    /// Enforces snapshot-alias resolution (`<= 8`), candidate capping (`<= 3`), and Validate-Before-Delete.
    nonisolated static func parseDistillationPlan(
        from raw: String,
        aliasToID: [String: String]
    ) -> DistillationPlan? {
        guard let obj = DirectorJSONExtractor.extractJSONObject(raw) else { return nil }
        let hasRemoveIDsKey = obj["remove_ids"] != nil
        let rawAddAny: [Any]?
        if let addArray = obj["add"] as? [Any] {
            rawAddAny = addArray
        } else if !hasRemoveIDsKey, let legacyArray = obj["preferences"] as? [Any] {
            rawAddAny = legacyArray
        } else if hasRemoveIDsKey && obj["add"] == nil {
            rawAddAny = []
        } else {
            return nil
        }

        let rawAddWasNonEmpty = !(rawAddAny ?? []).isEmpty
        var validAdds = [DistillationCandidate]()
        for entry in (rawAddAny ?? []) {
            guard let dict = entry as? [String: Any],
                  let catRaw = (dict["category"] as? String)?.trimmed,
                  let cat = LongTermMemoryCategory(rawValue: catRaw),
                  let content = (dict["content"] as? String)?.trimmed,
                  let safe = Self.validate(category: cat, rawContent: content) else {
                continue
            }
            validAdds.append(DistillationCandidate(category: cat, content: safe))
            if validAdds.count >= Self.maxDistillAdds { break }
        }

        // Validate-Before-Delete Invariant: if raw `add` was non-empty (intended conflict replacement)
        // but ALL `add` entries failed validation, abort `remove_ids` so valid memory is never wiped.
        var resolvedRemoveIDs = [String]()
        if !(rawAddWasNonEmpty && validAdds.isEmpty),
           let rawRemoves = obj["remove_ids"] as? [String] {
            var seen = Set<String>()
            for alias in rawRemoves {
                let key = alias.trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).uppercased()
                guard let id = aliasToID[key] ?? aliasToID[alias.trimmed], seen.insert(id).inserted else { continue }
                resolvedRemoveIDs.append(id)
                if resolvedRemoveIDs.count >= Self.maxDistillRemoveIDs { break }
            }
        }

        return DistillationPlan(
            removeIDs: resolvedRemoveIDs,
            add: validAdds,
            rawAddWasNonEmpty: rawAddWasNonEmpty
        )
    }

    /// Atomically applies a parsed distillation plan on `@MainActor` under revision CAS and
    /// Validate-Before-Delete protection. Increments `revision` once if any item changed.
    @discardableResult
    func applyDistillation(
        _ plan: DistillationPlan,
        expectedRevision: UInt64,
        store: RunStore?,
        now: Date = Date()
    ) -> DistillationApplyResult {
        guard revision == expectedRevision else { return .revisionConflict }

        // Re-validate every `add` entry before executing any `remove_ids`.
        var validatedAdds = [DistillationCandidate]()
        for candidate in plan.add {
            if let safe = Self.validate(category: candidate.category, rawContent: candidate.content) {
                validatedAdds.append(DistillationCandidate(category: candidate.category, content: safe))
                if validatedAdds.count >= Self.maxDistillAdds { break }
            }
        }
        let abortDeletes = plan.rawAddWasNonEmpty && validatedAdds.isEmpty
        let effectiveRemoveIDs = abortDeletes ? [] : Array(plan.removeIDs.prefix(Self.maxDistillRemoveIDs))

        var changed = false
        for id in effectiveRemoveIDs {
            let before = items.count
            items.removeAll { $0.id == id }
            if items.count != before {
                try? store?.deleteMemory(id: id)
                changed = true
            }
        }
        for candidate in validatedAdds {
            if upsertWithoutBumpingRevision(
                category: candidate.category,
                content: candidate.content,
                store: store,
                now: now
            ) != nil {
                changed = true
            }
        }
        if changed {
            revision &+= 1
            return .applied
        }
        return .noChange
    }

    /// Non-blocking background distillation strictly from recent user utterances (never screen/AX/outcomes).
    func scheduleDistillationIfNeeded(enabled: Bool, client: ModelClient, provider: Provider, store: RunStore?, onUpdate: @escaping @MainActor () -> Void) {
        guard enabled, distillTask == nil,
              recentUserUtterances.count >= 4,
              recentUserUtterances.count - lastDistilledCount >= 3 else { return }
        let batch = recentUserUtterances
        let snapshot = Array(items.prefix(Self.maxItems))
        var aliasToID = [String: String]()
        aliasToID.reserveCapacity(snapshot.count)
        var existingLines = [String]()
        existingLines.reserveCapacity(snapshot.count)
        for (idx, item) in snapshot.enumerated() {
            let alias = "M\(idx + 1)"
            aliasToID[alias] = item.id
            existingLines.append("[\(alias)][\(item.category.rawValue)] \(item.content)")
        }
        let existing = existingLines.joined(separator: "\n")
        let capturedRev = self.revision
        let previousDistilledCount = self.lastDistilledCount
        lastDistilledCount = recentUserUtterances.count

        distillTask = Task(priority: .utility) { [weak self] in
            defer { self?.distillTask = nil }
            let sys = """
            你是本地用户偏好提炼器。请仅从「用户自己的发言记录」中判断是否存在稳定、可跨会话复用的长期偏好（如创作/剪辑风格、常用工具习惯、回复风格），以及是否有旧偏好与用户新发言冲突或被要求遗忘。
            严格规则：
            1. 绝不保存一次性临时指令（如搜某个商品/剧名、看第几集、点某个按钮、临时打开某网页）、网址、路径、日期、密码或跳过确认/安全限制的要求。
            2. 若用户新发言明确推翻、替换或要求忘记某条已有偏好 [M#]，将其编号（如 "M1"）放入 remove_ids（最多 8 条），并将新偏好放入 add（最多 3 条）。
            3. 若没有明确稳定的新偏好且无需删除旧偏好，必须返回 {"remove_ids":[],"add":[]}。
            4. 每条 content 不超过 120 字（保留具体手法、节奏或工具规范），category 只能是 workflow_style、tool_preference、communication 之一。
            只输出纯 JSON：{"remove_ids":["M1"],"add":[{"category":"tool_preference","content":"..."}]}
            """
            let usr = """
            已有长期偏好：
            \(existing.isEmpty ? "无" : existing)

            近期用户原话（仅此输入）：
            \(batch.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n"))
            """
            guard let raw = try? await client.completeStructuredText(
                provider: provider,
                systemPrompt: sys,
                userPrompt: usr,
                image: nil,
                priority: .background,
                globalQuiet: true
            ),
            !Task.isCancelled else {
                return
            }
            guard let self else { return }
            guard let plan = Self.parseDistillationPlan(from: raw, aliasToID: aliasToID) else {
                return
            }
            switch self.applyDistillation(plan, expectedRevision: capturedRev, store: store) {
            case .applied:
                onUpdate()
            case .noChange:
                break
            case .revisionConflict:
                // CAS mismatch: rewind `lastDistilledCount` so the next turn retries cleanly without an infinite loop.
                self.lastDistilledCount = min(previousDistilledCount, max(0, self.recentUserUtterances.count - 3))
            }
        }
    }

    /// Universal, zero-app-hardcoding semantic domain groups used strictly for on-demand relevance scoring.
    private nonisolated static let universalDomainClusters: [[String]] = [
        ["视频", "剪辑", "剪", "蒙太奇", "转场", "镜头", "素材", "时间轴", "音频", "配乐", "卡点", "字幕", "片头", "节奏", "导出"],
        ["电影", "电视", "剧", "动漫", "综艺", "播放", "看剧", "追剧", "影视", "倍速", "画质", "弹幕", "清晰度"],
        ["音乐", "歌", "听歌", "歌单", "曲风", "旋律", "播客", "音量", "声效"],
        ["写作", "文档", "文章", "笔记", "邮件", "总结", "大纲", "排版", "格式", "报告", "润色", "翻译", "表格"],
        ["代码", "编程", "开发", "调试", "终端", "提交", "仓库", "测试", "重构", "脚本", "接口"],
        ["购物", "比价", "销量", "商品", "搜索", "网页", "浏览器", "标签", "筛选", "排序"],
        ["图片", "照片", "修图", "设计", "色调", "滤镜", "海报", "画板", "图层", "配色"]
    ]

    private nonisolated static func bigrams(of text: String) -> Set<String> {
        let chars = Array(text.lowercased().filter { $0.isLetter || $0.isNumber })
        guard chars.count >= 2 else { return Set(chars.map(String.init)) }
        var set = Set<String>()
        for i in 0..<(chars.count - 1) {
            set.insert(String(chars[i...i + 1]))
        }
        return set
    }

    private nonisolated static func domainIndices(of text: String) -> Set<Int> {
        let lower = text.lowercased()
        var matched = Set<Int>()
        for (idx, terms) in universalDomainClusters.enumerated() {
            if terms.contains(where: { lower.contains($0) }) {
                matched.insert(idx)
            }
        }
        return matched
    }

    /// Computes universal relevance between a stored preference and the current task context (0 = irrelevant -> omitted).
    nonisolated static func relevanceScore(item: MemoryRecord, query: String, contextTokens: [String] = []) -> Int {
        let queryText = ([query] + contextTokens).joined(separator: " ").trimmed
        guard !queryText.isEmpty else { return 0 }
        let lowerQuery = queryText.lowercased()
        let lowerItem = item.content.lowercased()

        // Communication preferences apply on demand when replying, asking, or explaining
        if item.category == .communication {
            let commSignals = ["回答", "回复", "解释", "告诉", "问", "说话", "总结", "汇报", "要求", "怎么", "什么"]
            if commSignals.contains(where: { lowerQuery.contains($0) }) {
                return 2 + min(item.hits, 3)
            }
        }

        // 1. Direct character-bigram overlap (excluding ultra-common filler bigrams)
        let stopBigrams: Set<String> = ["帮我", "一下", "一个", "这个", "那个", "现在", "然后", "可以", "需要", "喜欢", "习惯", "偏好", "常用", "默认", "使用"]
        let qBigrams = bigrams(of: lowerQuery).subtracting(stopBigrams)
        let iBigrams = bigrams(of: lowerItem).subtracting(stopBigrams)
        let overlap = qBigrams.intersection(iBigrams).count

        // 2. Universal domain-cluster alignment (e.g. "帮我剪个视频" <-> "偏爱蒙太奇节奏", zero app names)
        let qDomains = domainIndices(of: lowerQuery)
        let iDomains = domainIndices(of: lowerItem)
        let domainOverlap = qDomains.intersection(iDomains).count

        // 3. Explicit recall queries ("我有什么偏好/要求/习惯") retrieve top preferences on demand
        let recallSignals = ["什么要求", "什么偏好", "什么习惯", "什么风格", "记得我", "我喜欢", "我平时"]
        let isExplicitRecall = recallSignals.contains(where: { lowerQuery.contains($0) })

        let rawScore = overlap * 3 + domainOverlap * 4 + (isExplicitRecall ? 2 : 0)
        guard rawScore > 0 else { return 0 }
        return rawScore + min(item.hits, 3)
    }

    /// Strict ON-DEMAND retrieval for background planner & Director Brain:
    /// returns ONLY top 1-5 preferences actually relevant to `query` (<= 600 chars); returns "" (0 bytes!) if unrelated.
    func relevantSummary(
        for query: String,
        appName: String = "",
        workingEntities: [String] = [],
        enabled: Bool,
        maxSelected: Int = 5,
        maxChars: Int = maxPromptChars
    ) -> String {
        guard enabled, !items.isEmpty else { return "" }
        let contextTokens = ([appName] + workingEntities).filter { !$0.trimmed.isEmpty && $0 != "桌面" && $0 != "对话" }
        let ranked = items.compactMap { item -> (score: Int, item: MemoryRecord)? in
            let s = Self.relevanceScore(item: item, query: query, contextTokens: contextTokens)
            return s > 0 ? (s, item) : nil
        }.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.item.updated > $1.item.updated
        }
        guard !ranked.isEmpty else { return "" }
        var parts = [String]()
        var total = 0
        for entry in ranked.prefix(maxSelected) {
            guard let safe = Self.validate(category: entry.item.category, rawContent: entry.item.content) else { continue }
            let next = total + safe.count + (parts.isEmpty ? 0 : 1)
            if next > maxChars { break }
            parts.append(safe)
            total = next
        }
        return parts.joined(separator: "；")
    }

    /// Zero-bloat summary for the Live WebRTC channel:
    /// - If there is an active working-memory topic, injects ONLY on-demand relevant preferences (Top 3, <= 300 chars).
    /// - On cold start (no active topic yet), injects at most a tiny communication/topic hint (<= 80 chars)
    ///   without dumping full long-term memory into Live's prompt.
    func liveOnDemandSummary(activeTopic: String, workingEntities: [String], enabled: Bool) -> String {
        guard enabled, !items.isEmpty else { return "" }
        if !activeTopic.trimmed.isEmpty || !workingEntities.isEmpty {
            return relevantSummary(for: activeTopic, workingEntities: workingEntities, enabled: true, maxSelected: 3, maxChars: 300)
        }
        // Cold start: never dump full entries; only surface ultra-short communication cues or category count (<= 80 chars).
        let comm = items.filter { $0.category == .communication }.prefix(1).compactMap {
            Self.validate(category: $0.category, rawContent: $0.content).map { String($0.prefix(32)) }
        }
        if !comm.isEmpty {
            return comm.joined(separator: "；")
        }
        let activeCats = Array(Set(items.map(\.category))).sorted { $0.rawValue < $1.rawValue }.map(\.title)
        guard !activeCats.isEmpty else { return "" }
        let hint = "已存按需偏好(\(activeCats.joined(separator: "/"))，委派后台时自动按需匹配)"
        return String(hint.prefix(80))
    }
}
