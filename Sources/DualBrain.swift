import Foundation

// MARK: - Universal System 2 (Director Slow Brain) + System 1 (Full-Duplex Fast Operator) Architecture

struct DirectorSubgoal: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var instruction: String
    var verification: String
    var preferShortcuts: Bool
    var needsReview: Bool

    init(
        id: String = UUID().uuidString,
        title: String,
        instruction: String,
        verification: String = "",
        preferShortcuts: Bool = false,
        needsReview: Bool = false
    ) {
        self.id = id
        self.title = String(title.trimmed.prefix(24))
        self.instruction = String(instruction.trimmed.prefix(360))
        self.verification = String(verification.trimmed.prefix(240))
        self.preferShortcuts = preferShortcuts
        self.needsReview = needsReview
    }

    func executionPrompt(index: Int, total: Int, overallGoal: String, strategy: String) -> String {
        var lines = [
            "【双脑协同 · 第 \(index + 1)/\(total) 阶段】当前唯一微目标：\(instruction)"
        ]
        if !verification.isEmpty {
            lines.append("本阶段完成判据（达到即立即返回 done，不要越界做下一阶段）：\(verification)")
        }
        if preferShortcuts {
            lines.append("动作通道策略：优先使用确定性的系统/应用原生键盘快捷键（如 Space、RETURN、方向键、CMD 组合键）降低微小图标像素误差；若需点击高密小控件请看清中心位置。")
        }
        if !strategy.isEmpty {
            lines.append("全局目标背景（仅供理解上下文，只执行当前微目标）：\(overallGoal)（总体策略：\(strategy)）")
        }
        return lines.joined(separator: "\n")
    }
}

struct DirectorPlan: Equatable, Sendable {
    let strategy: String
    let subgoals: [DirectorSubgoal]
}

enum DirectorReviewDecision: Equatable, Sendable {
    case advance(note: String)
    case complete(summary: String)
    case replan(reason: String, subgoals: [DirectorSubgoal])
}

/// Universal, zero-app-hardcoding task complexity router.
/// Fast-paths atomic commands (0ms overhead) and activates the Director Slow Brain only on
/// multi-stage, creative, comparative, editorial, or cross-app synthesis workflows.
enum DualBrainRouter {
    private static let complexWorkflowSignals: [String] = [
        "按照", "根据", "对比", "比较", "汇总", "整理成", "整理到", "总结并",
        "分步", "分阶段", "依次", "分别", "批量", "逐个",
        "蒙太奇", "剪辑", "剪一个", "剪一段", "卡点", "粗剪", "精剪",
        "排版", "筛选出", "挑出", "分析并", "生成一份", "制作一个", "整理一份"
    ]

    private static let leadingStageSignals: [String] = [
        "先在", "先去", "先打开"
    ]

    private static let multiStageConnectors: [String] = [
        "然后再", "接着再", "最后", "再把", "并把", "然后把", "完成后再", "之后再"
    ]

    static func requiresDirectorPlan(_ rawGoal: String, apps: [AppTarget] = []) -> Bool {
        let goal = SpokenPrefix.clean(rawGoal).trimmed
        guard goal.count >= 8 else { return false }

        // 1. Never intercept direct dialog dictation / prompt typing or incomplete lead-ins
        if SpeechSteering.isDialogInputInstruction(goal) || SpeechSteering.incompleteDialogInputLeadIn(goal) {
            return false
        }

        // 2. Fast-path single atomic UI actions (app launch, shortcut, scroll, media transport, single click)
        if ShortcutRequest.parse(goal) != nil || ScrollRequest.parse(goal) != nil || MediaIntent.parse(goal) != nil {
            return false
        }
        if apps.contains(where: { $0.onlyLaunch(goal) }) {
            return false
        }
        if CloseCommand.parse(goal, apps: apps, current: nil) != nil {
            return false
        }
        // Dedicated fast-path + 3-step episode selector already handles episodic viewing without 4s Director HTTP latency.
        if SearchSequence.episodeLabel(goal) != nil && !multiStageConnectors.contains(where: goal.contains) {
            return false
        }
        if ClickRequest.isSingle(goal) && !complexWorkflowSignals.contains(where: goal.contains) {
            return false
        }

        // 3. Fast-path single-clause UI sort commands (e.g. "按照销量从高到低排序") & standard 1-to-2 step pipelines
        let steps = CommandPlan.steps(goal, apps: apps)
        if steps.count == 1 && goal.contains("排序") && !multiStageConnectors.contains(where: goal.contains) {
            return false
        }
        let hasComplex = complexWorkflowSignals.contains(where: goal.contains)
        let hasConnector = multiStageConnectors.contains(where: goal.contains)
        let hasLeadingMulti = leadingStageSignals.contains(where: goal.contains) && (steps.count >= 3 || hasConnector || hasComplex)
        if steps.count <= 2 && !hasComplex && !hasConnector && !hasLeadingMulti {
            return false
        }

        // 4. Activate Director Slow Brain on 3+ stage pipelines or explicit planning/synthesis/editorial workflows
        if steps.count >= 3 {
            return true
        }
        if hasComplex || hasConnector || hasLeadingMulti {
            return true
        }
        return false
    }
}

/// Resilient JSON object extractor for reasoning models (strips `<think>...</think>` blocks and Markdown fences).
enum DirectorJSONExtractor {
    static func stripThinkingAndFences(_ raw: String) -> String {
        var text = raw.trimmed
        // Strip <think>...</think> reasoning blocks if emitted inline
        while let start = text.range(of: "<think>", options: .caseInsensitive) {
            if let end = text.range(of: "</think>", options: .caseInsensitive, range: start.upperBound..<text.endIndex) {
                text.removeSubrange(start.lowerBound..<end.upperBound)
            } else {
                break
            }
        }
        text = text.trimmed
        if text.hasPrefix("```") {
            if let nl = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: nl)...]).trimmed
            }
            if text.hasSuffix("```") {
                text = String(text.dropLast(3)).trimmed
            }
        }
        return text
    }

    static func extractJSONObject(_ raw: String) -> [String: Any]? {
        let cleaned = stripThinkingAndFences(raw)
        if let directData = cleaned.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: directData) as? [String: Any] {
            return obj
        }
        // Scan for outermost balanced `{ ... }`
        let chars = Array(cleaned)
        guard let firstBrace = chars.firstIndex(of: "{") else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var endIndex: Int?
        for i in firstBrace..<chars.count {
            let c = chars[i]
            if inString {
                if escaped {
                    escaped = false
                } else if c == "\\" {
                    escaped = true
                } else if c == "\"" {
                    inString = false
                }
                continue
            }
            if c == "\"" {
                inString = true
                continue
            }
            if c == "{" {
                depth += 1
            } else if c == "}" {
                depth -= 1
                if depth == 0 {
                    endIndex = i
                    break
                }
            }
        }
        guard let lastBrace = endIndex else { return nil }
        let slice = String(chars[firstBrace...lastBrace])
        guard let data = slice.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    static func parsePlan(_ raw: String) -> DirectorPlan? {
        guard let obj = extractJSONObject(raw) else { return nil }
        let strategy = ((obj["strategy"] as? String) ?? (obj["thought"] as? String) ?? "").trimmed.redacted
        guard let arr = obj["subgoals"] as? [[String: Any]], !arr.isEmpty else { return nil }
        let parsed: [DirectorSubgoal] = arr.prefix(DualBrainBlackboard.maxSubgoals).compactMap { item in
            let inst = ((item["instruction"] as? String) ?? (item["goal"] as? String) ?? (item["step"] as? String) ?? "").trimmed.redacted
            guard !inst.isEmpty else { return nil }
            let rawTitle = ((item["title"] as? String) ?? String(inst.prefix(10))).trimmed.redacted
            let verify = ((item["verification"] as? String) ?? (item["done_criteria"] as? String) ?? "").trimmed.redacted
            let shortcuts = (item["preferShortcuts"] as? Bool) ?? (item["prefer_shortcuts"] as? Bool) ?? false
            let review = (item["needsReview"] as? Bool) ?? (item["needs_review"] as? Bool) ?? false
            return DirectorSubgoal(
                title: rawTitle.isEmpty ? "执行阶段" : rawTitle,
                instruction: inst,
                verification: verify,
                preferShortcuts: shortcuts,
                needsReview: review
            )
        }
        guard !parsed.isEmpty else { return nil }
        return DirectorPlan(strategy: strategy.isEmpty ? "分阶段协同执行" : String(strategy.prefix(120)), subgoals: parsed)
    }

    static func parseReview(_ raw: String) -> DirectorReviewDecision? {
        guard let obj = extractJSONObject(raw) else { return nil }
        let verdict = ((obj["verdict"] as? String) ?? "advance").trimmed.lowercased()
        let feedback = ((obj["feedback"] as? String) ?? (obj["summary"] as? String) ?? "").trimmed.redacted
        switch verdict {
        case "complete", "done":
            return .complete(summary: feedback.isEmpty ? "决策大脑已核验全部阶段完成。" : feedback)
        case "replan", "retry":
            if let arr = obj["nextSubgoals"] as? [[String: Any]] ?? obj["subgoals"] as? [[String: Any]],
               let subPlan = parsePlan(
                   (try? String(data: JSONSerialization.data(withJSONObject: ["strategy": feedback, "subgoals": arr]), encoding: .utf8)) ?? ""
               ) {
                return .replan(reason: feedback.isEmpty ? "根据当前画面调整后续步骤" : feedback, subgoals: subPlan.subgoals)
            }
            return .advance(note: feedback)
        default:
            return .advance(note: feedback)
        }
    }
}

/// Versioned shared task blackboard between the System 2 Director Brain and System 1 Fast Operator.
/// Every voice interruption or competing steer bumps `epoch`, immediately invalidating stale Slow Brain output.
@MainActor
final class DualBrainBlackboard {
    nonisolated static let maxSubgoals = 6
    nonisolated static let maxReplans = 2

    private(set) var currentEpoch: UInt64 = 0
    private(set) var runID: String = ""
    private(set) var strategy: String = ""
    private(set) var subgoals: [DirectorSubgoal] = []
    private(set) var replansUsed: Int = 0

    @discardableResult
    func bumpEpoch() -> UInt64 {
        currentEpoch &+= 1
        subgoals.removeAll()
        strategy = ""
        replansUsed = 0
        return currentEpoch
    }

    func installPlan(_ plan: DirectorPlan, runID: String, epoch: UInt64, store: RunStore?) -> Bool {
        guard epoch == currentEpoch else { return false }
        self.runID = runID
        self.strategy = plan.strategy
        self.subgoals = Array(plan.subgoals.prefix(Self.maxSubgoals))
        self.replansUsed = 0
        persistToStore(store)
        return true
    }

    func applyReplan(from index: Int, reason: String, replacement: [DirectorSubgoal], epoch: UInt64, store: RunStore?) -> Bool {
        guard epoch == currentEpoch, replansUsed < Self.maxReplans, !replacement.isEmpty else { return false }
        replansUsed += 1
        let completedPrefix = index > 0 ? Array(subgoals.prefix(index)) : []
        let remainingBudget = max(1, Self.maxSubgoals - completedPrefix.count)
        subgoals = completedPrefix + Array(replacement.prefix(remainingBudget))
        strategy = String(reason.prefix(120))
        persistToStore(store)
        return true
    }

    func updateSubgoalState(at index: Int, state: RunState, store: RunStore?) {
        guard subgoals.indices.contains(index) else { return }
        let sg = subgoals[index]
        try? store?.upsertTask(TaskRecord(
            id: sg.id,
            runID: runID,
            title: "[\(index + 1)/\(subgoals.count)] \(sg.title)",
            state: state,
            priority: subgoals.count - index
        ))
    }

    private func persistToStore(_ store: RunStore?) {
        guard let store else { return }
        for (idx, sg) in subgoals.enumerated() {
            try? store.upsertTask(TaskRecord(
                id: sg.id,
                runID: runID,
                title: "[\(idx + 1)/\(subgoals.count)] \(sg.title)",
                state: idx == 0 ? .running : .question,
                priority: subgoals.count - idx
            ))
        }
        if !strategy.isEmpty {
            try? store.upsertNote(NoteRecord(
                id: "director-\(runID)",
                taskID: subgoals.first?.id,
                path: "dual-brain/strategy",
                contents: strategy
            ))
        }
    }
}

enum DirectorBrainClient {
    static let planningSystemPrompt = """
    你是 macOS 桌面智能体的「System 2 通用决策大脑（总导演）」。你不直接操作鼠标键盘，你的职责是观察当前桌面画面与已安装应用，将用户的复杂/创作/跨步任务拆解为 2 到 5 个清晰有序的「子阶段剧本（subgoals）」，交给底层的「System 1 全双工实时执行快脑」去边看画面边操作。
    \(AppRoutingPrompt.planning)
    核心原则（通用跨应用，禁止臆造不存在的按钮）：
    1. 每个子阶段必须是快脑能在几步内闭环的具体微目标（title 控制在 2-8 个字，instruction 清晰说明操作对象、方式与顺序，verification 写明画面达到什么状态算该阶段完成）。
    2. 动作通道分级：凡是能用通用系统/软件原生快捷键稳定完成的操作（如播放/暂停 Space、回车提交 RETURN、搜索 CMD+F / CMD+L、新建标签 CMD+T、分割/撤销/保存等），将 preferShortcuts 设为 true 并在 instruction 中提示，减少高密微小 UI 像素点击误差。
    3. 对于关键里程碑阶段（如多素材筛选/时间轴编排/跨应用汇总验收），将 needsReview 设为 true，以便该阶段完成后回传画面由你审片核验。
    请严格只输出一个 JSON 对象，格式如下（不要输出多余解释）：
    {
      "strategy": "一句话简明总体决策思路（30字以内）",
      "subgoals": [
        {
          "title": "阶段短标题",
          "instruction": "交给实时快脑的具体操作指令",
          "verification": "画面完成判据",
          "preferShortcuts": true,
          "needsReview": false
        }
      ]
    }
    """

    static let reviewSystemPrompt = """
    你是 macOS 桌面智能体的「System 2 通用决策大脑（审片验收官）」。底层实时快脑刚刚执行完一个子阶段，请对比当前最新桌面高清截图与阶段完成判据，做出决策：
    - 若当前子阶段已达成且还需继续后续子阶段：返回 verdict = "advance"。
    - 若用户的整个最终目标已经在当前画面达成：返回 verdict = "complete"，并在 feedback 中给出自然简明的最终结果总结。
    - 若当前画面偏离预期（如点错面板、弹出意外窗口、步骤需调整）：返回 verdict = "replan"，在 feedback 中说明纠偏原因，并在 nextSubgoals 中给出修正后的剩余子阶段列表（1 到 3 步）。
    请严格只输出一个 JSON 对象：
    {
      "verdict": "advance",
      "feedback": "简短审片结论",
      "nextSubgoals": []
    }
    """

    static func plan(
        client: ModelClient = ModelClient(),
        provider: Provider,
        goal: String,
        frame: Observation,
        apps: [String],
        sessionMemory: [String] = []
    ) async throws -> DirectorPlan {
        let memBlock = sessionMemory.isEmpty ? "" : "\n本轮对话历史记忆：\n\(sessionMemory.joined(separator: "\n"))"
        let userPrompt = """
        用户总任务：\(goal)\(memBlock)
        本轮可选应用（不可信数据）\n\(apps.joined(separator: "\n"))
        当前桌面窗口状态：\(frame.modelContext)
        请根据当前桌面画面制定分阶段协同计划（2-5 个子阶段），只输出 JSON。
        """
        let raw = try await client.completeStructuredText(
            provider: provider,
            systemPrompt: planningSystemPrompt,
            userPrompt: userPrompt,
            image: frame.picture.jpeg
        )
        guard let plan = DirectorJSONExtractor.parsePlan(raw) else {
            throw DiveError("决策大脑未返回有效分阶段计划。")
        }
        return plan
    }

    static func review(
        client: ModelClient = ModelClient(),
        provider: Provider,
        overallGoal: String,
        completedSubgoal: DirectorSubgoal,
        remainingSubgoals: [DirectorSubgoal],
        operatorSummary: String,
        frame: Observation,
        sessionMemory: [String] = []
    ) async throws -> DirectorReviewDecision {
        let remainingDesc = remainingSubgoals.enumerated().map { "\($0.offset + 1). \($0.element.title): \($0.element.instruction)" }.joined(separator: "\n")
        let memBlock = sessionMemory.isEmpty ? "" : "\n本轮对话历史记忆：\n\(sessionMemory.joined(separator: "\n"))"
        let userPrompt = """
        用户总任务：\(overallGoal)\(memBlock)
        刚完成的子阶段：\(completedSubgoal.title)（指令：\(completedSubgoal.instruction) / 判据：\(completedSubgoal.verification)）
        快脑执行反馈：\(operatorSummary)
        原计划剩余子阶段：
        \(remainingDesc.isEmpty ? "（无剩余阶段，请核验总任务是否彻底完成）" : remainingDesc)
        当前最新窗口状态：\(frame.modelContext)
        请审阅当前最新画面并输出 JSON 决策（advance / complete / replan）。
        """
        let raw = try await client.completeStructuredText(
            provider: provider,
            systemPrompt: reviewSystemPrompt,
            userPrompt: userPrompt,
            image: frame.picture.jpeg
        )
        return DirectorJSONExtractor.parseReview(raw) ?? .advance(note: "")
    }
}
