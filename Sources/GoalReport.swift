import Foundation

/// Deterministic item-by-item completion checklist metadata, embedded inside
/// `PostBurstReflection` (tool-free JSON over the locked KV-cache prefix) so
/// `operate`'s tool schema stays 100% immutable across turns.
struct GoalReport: Sendable, Equatable {
    let outcomes: [String]?
    let proofs: [String]?
    let remaining: String
    let malformed: Bool

    private static let invalid = Self(outcomes: nil, proofs: nil, remaining: "", malformed: true)

    private static let emptyDefectSentinels: Set<String> = [
        "无", "无。", "暂无", "暂无。", "无缺失", "无遗漏", "无问题", "无明显问题",
        "无明显缺失", "没有", "没有缺失", "没有问题", "已全部完成", "全部完成",
        "无需补充", "无需继续", "无需操作",
        "none", "null", "nil", "n/a", "na", "-"
    ]

    private static func normalizeDefectNote(_ raw: String) -> String {
        let cleaned = raw.redacted.trimmed
        guard !cleaned.isEmpty else { return "" }
        let lower = cleaned.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "。.,;；!！ "))
        if emptyDefectSentinels.contains(lower) { return "" }
        return String(cleaned.prefix(400))
    }

    /// Strips `<think>...</think>` blocks and Markdown code fences before strict JSON validation.
    static func read(_ raw: String, review: Bool = false) -> Self? {
        let strippedThink = SharedVisionKVSession.stripThinkingBlocks(raw)
        let source = ReplyStream.stripCodeFence(strippedThink).trimmed
        guard source.utf8.count <= 32_768, source.first == "{",
              let object = try? JSONSerialization.jsonObject(with: Data(source.utf8)) as? [String: Any],
              review || object["outcomes"] != nil || object["proofs"] != nil else { return nil }
        guard !ReplyStream.hasDuplicateTopLevelKeys(source) else { return invalid }
        if review {
            guard Set(object.keys) == ["outcomes", "proofs", "remaining"], object["remaining"] is String else { return invalid }
        }
        func list(_ key: String, limit: Int) -> [String]? {
            guard let fields = object[key] as? [String], (1...16).contains(fields.count),
                  fields.allSatisfy({ $0.count <= limit }) else { return nil }
            return fields.map { $0.redacted.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
        }
        let rawOutcomes = object["outcomes"]
        let rawProofs = object["proofs"]
        let outcomesEmptyArray = !review && (rawOutcomes as? [Any])?.isEmpty == true
        let proofsEmptyArray = !review && (rawProofs as? [Any])?.isEmpty == true
        let hasOutcomes = rawOutcomes != nil && !(rawOutcomes is NSNull) && !outcomesEmptyArray
        let hasProofs = rawProofs != nil && !(rawProofs is NSNull) && !proofsEmptyArray
        if !review && !hasOutcomes && !hasProofs { return nil }
        let goals = hasOutcomes ? list("outcomes", limit: 120) : nil
        let facts = hasProofs ? list("proofs", limit: 240) : nil
        let rawRemainingObj: Any? = (review || object["remaining"] != nil)
            ? object["remaining"]
            : (object["missing_or_defect"] ?? object["missingOrDefect"])
        let hasRemaining = rawRemainingObj != nil && !(rawRemainingObj is NSNull)
        let pending = review
            ? ((rawRemainingObj as? String) ?? "").redacted.trimmed
            : normalizeDefectNote((rawRemainingObj as? String) ?? "")
        guard (!hasOutcomes || goals != nil),
              (!hasProofs || facts != nil),
              (!hasRemaining || rawRemainingObj is String),
              pending.count <= 400 else { return invalid }
        if let goals, goals.contains("") || Set(goals).count != goals.count { return invalid }
        return Self(outcomes: goals, proofs: facts, remaining: pending, malformed: false)
    }

    enum Coverage: Equatable, Sendable {
        case complete
        case absent
        case missing(String)
    }

    static func coverage(_ report: Self?, against pinned: [String]) -> Coverage {
        guard let report else { return .absent }
        guard !report.malformed else { return .missing("逐项验收格式无效，请按原顺序重新核实。") }
        if !report.remaining.isEmpty { return .missing(report.remaining) }
        if let proposed = report.outcomes, !pinned.isEmpty && proposed != pinned {
            return .missing("验收项目被更换或遗漏，请核对原有全部要求。")
        }
        let goals = pinned.isEmpty ? report.outcomes ?? [] : pinned
        guard !goals.isEmpty, let facts = report.proofs else { return .absent }
        guard goals.count == facts.count else { return .missing("请分别核对全部 \(goals.count) 项要求，不能省略项目。") }
        let missing = zip(goals, facts).filter { $0.1.isEmpty || $0.0 == $0.1 }.map(\.0)
        if !missing.isEmpty { return .missing("缺少可核实结果「\(missing.joined(separator: "、"))」") }
        guard Set(facts).count == facts.count else { return .missing("多项要求使用了相同的证据，请分别核实。") }
        return .complete
    }
}

/// Pinned immutable checklist carried across a run and explicit `.resume` checkpoints.
/// Cleared on `.completed`, `.cancelled`, or a replacement `.steer`.
struct GoalChecklistState: Sendable, Equatable {
    private(set) var outcomes: [String] = []
    var remaining: String = ""

    init(outcomes: [String] = [], remaining: String = "") {
        self.outcomes = outcomes
        self.remaining = remaining
    }

    init(resuming prior: GoalChecklistState?) {
        self.outcomes = prior?.outcomes ?? []
        self.remaining = prior?.remaining ?? ""
    }

    mutating func pinIfEmpty(from report: GoalReport?) {
        guard outcomes.isEmpty, let report, !report.malformed,
              let proposed = report.outcomes, !proposed.isEmpty else { return }
        outcomes = proposed
    }

    mutating func updateRemaining(_ note: String) {
        remaining = String(note.redacted.trimmed.prefix(300))
    }

    func promptContext() -> String {
        var lines = [String]()
        if !remaining.isEmpty {
            lines.append("尚待核实「\(remaining)」")
        }
        if outcomes.isEmpty {
            lines.append("【逐项要求清单】本轮请在 JSON 的 outcomes 数组中按顺序列出用户要求的各项最终结果（每项一句，不可写操作步骤或网页指令）。")
        } else {
            let list = outcomes.enumerated().map { "\($0.offset + 1)·\($0.element)" }.joined(separator: "；")
            lines.append("【已锁定要求清单（必须原样原序核对，严禁删项或改写）】\(list)")
        }
        lines.append("若判定 task_completed=true，必须在 proofs 数组中按上述完全一致的顺序逐项填写最新画面上的直接可见依据（未证实项填空字符串，禁止复述目标或多项共用同一证据）。")
        return lines.joined(separator: "\n")
    }
}

/// Pair a prior HTTP image on non-KV paths only when it carries information the
/// current observation cannot supply. Explicit user comparisons always win.
enum VisualComparison {
    static func needed(after action: Action, evidence: ActionFeedback.Evidence, requested: Bool) -> Bool {
        guard action.effect else { return false }
        if requested { return true }
        guard [.click, .clickElement, .scroll, .drag, .stroke].contains(action.kind) else { return false }
        if action.kind == .drag || action.kind == .stroke { return true }
        switch evidence {
        case .title, .window, .controls, .content, .viewport: return false
        case .target, .focus, .background, .editor: return SpeedProfile.current != .ultraFast
        default: return true
        }
    }
}
