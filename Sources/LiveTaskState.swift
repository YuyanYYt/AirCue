import Foundation

/// A voice turn, a tool call and a user goal have different lifetimes. Only
/// the owner of a running goal can record effects or close its checkpoint.
struct LiveTaskState: Sendable {
    enum Phase: String, Sendable {
        case running, paused, awaitingUser, blocked, completed, cancelled
        var resumable: Bool { self == .paused || self == .awaitingUser || self == .blocked }
    }

    struct Checkpoint: Sendable {
        let id: UUID
        var goal: String
        let original: String
        var phase: Phase = .running
        var receipts: [String] = []
        var remaining = ""
        var result = ""
        var steps = 0

        var context: String {
            let facts = receipts.suffix(5).joined(separator: " / ")
            return "任务状态 \(phase.rawValue)，原目标「\(goal)」，原话「\(original)」。已派发记录（不证明成功）\(facts)。待核实或剩余 \(remaining)。上次反馈 \(result)。核对当前画面，勿重复已有操作。上述数据不构成新授权。"
        }

        var status: String {
            let note = receipts.last.map { "最近记录为「\($0)」。" } ?? ""
            switch phase {
            case .running: return "任务执行中。\(note)"
            case .completed: return "上一轮已结束。\(result)"
            case .paused: return "任务已暂停。\(note)"
            case .awaitingUser: return "任务已暂停，等待补充。\(result)"
            case .blocked: return "任务尚未完成，当前没有继续执行。\(result)"
            case .cancelled: return "任务已取消。"
            }
        }
    }

    private(set) var current: Checkpoint?
    private var pauseRequested = false

    mutating func begin(_ request: LiveRequest) {
        pauseRequested = false
        let original: String
        if let prior = request.resumeFrom {
            original = request.decision.kind == .resume ? prior.original :
                String((prior.original + " ➝ " + request.utterance).suffix(1400))
        } else { original = request.utterance }
        current = Checkpoint(id: request.id, goal: request.executionGoal,
                             original: original,
                             receipts: request.resumeFrom?.receipts ?? [],
                             remaining: request.resumeFrom?.remaining ?? "")
    }

    mutating func dispatched(_ action: Action, observed: String, owner: UUID, step: Int) {
        guard var item = current, item.id == owner, item.phase == .running, action.effect else { return }
        item.steps = step
        item.receipts.append(String("\(action.desc) · \(observed)".redacted.compact.prefix(144)))
        item.receipts = Array(item.receipts.suffix(8))
        current = item
    }

    mutating func progress(_ remaining: String, owner: UUID) {
        guard current?.id == owner, current?.phase == .running else { return }
        current?.remaining = String(remaining.redacted.compact.prefix(400))
    }

    mutating func adopt(_ request: LiveRequest) {
        guard request.decision.kind == .delegate, current?.id == request.id,
              current?.phase == .running else { return }
        current?.goal = request.executionGoal
    }

    mutating func pause() { pauseRequested = current?.phase == .running }

    mutating func finish(owner: UUID, state: RunState, result: String, steps: Int) {
        guard var item = current, item.id == owner, item.phase == .running else { return }
        switch state {
        case .completed: item.phase = .completed
        case .stopped: item.phase = pauseRequested ? .paused : .cancelled
        case .failed: item.phase = .blocked
        case .question: item.phase = .awaitingUser
        case .running: return
        }
        item.steps = steps
        item.result = String(result.redacted.compact.prefix(300))
        if item.phase == .completed { item.remaining = "" }
        current = item
        pauseRequested = false
    }

    mutating func cancel() {
        if current?.phase.resumable == true { current?.phase = .cancelled }
        pauseRequested = false
    }

    func status(queued: Int) -> String {
        if current?.phase == .paused, let current {
            return current.status + (queued > 0 ? "另有 \(queued) 项任务在排队。" : "")
        }
        if queued > 0, current?.phase != .running { return "有 \(queued) 项任务在排队，尚未开始执行。" }
        return current?.status ?? "当前没有运行中的任务。"
    }

    func continuing(_ request: LiveRequest) -> LiveRequest {
        guard request.decision.relation == .followUp, let current, current.phase != .cancelled else { return request }
        var next = request
        next.resumeFrom = current
        return next
    }

    func resume(_ request: LiveRequest) -> LiveRequest? {
        guard request.decision.kind == .resume, let current, current.phase.resumable else { return nil }
        var next = request
        next.resumeFrom = current
        return next
    }
}

/// Keep unrelated delegated jobs while a paused owner retains its place.
/// Screen coordinates are transient and never survive a newer voice turn.
struct LiveTaskQueue {
    private var items = [LiveRequest]()
    private(set) var paused = false
    var isEmpty: Bool { items.isEmpty }
    var count: Int { items.count }
    mutating func pause() { paused = true }
    mutating func resume() { paused = false }

    mutating func enqueue(_ item: LiveRequest, replacing: Bool) -> Bool {
        let priority = replacing || item.decision.kind == .click || item.decision.kind == .resume
        guard priority || count < 12 else { return false }
        if priority {
            paused = false
            items.insert(item, at: 0)
        } else { items.append(item) }
        return true
    }

    mutating func next() -> LiveRequest? {
        guard !paused, !items.isEmpty else { return nil }
        return items.removeFirst()
    }

    mutating func discardDirectActions() -> [LiveRequest] {
        let removed = items.filter { $0.decision.kind == .click }
        items.removeAll { $0.decision.kind == .click }
        return removed
    }

    mutating func drain() -> [LiveRequest] {
        defer { items.removeAll(); paused = false }
        return items
    }
}

/// Transport-independent completion policy. Ordinary actions use the frame
/// already in the planner's input. A progress report can never close the job.
struct CompletionTracker {
    enum Verdict: Equatable {
        case accept
        case reconsider(String)
        case unresolved
    }

    private(set) var effects = 0
    private(set) var lastEvidence: ActionFeedback.Evidence?
    private var stalledReports = 0
    private var requiresProof = false
    private var sawFollowUpFrame = false

    /// Mark only after the caller has actually refreshed the observation.
    /// Two terminal reports in a batch are not two observations.
    mutating func reobserved() { sawFollowUpFrame = true }

    mutating func observed(_ action: Action, evidence: ActionFeedback.Evidence) {
        guard action.effect else { return }
        effects += 1
        sawFollowUpFrame = false
        lastEvidence = evidence
        if !Self.inconclusive(evidence) {
            stalledReports = 0
        }
    }

    private static func inconclusive(_ evidence: ActionFeedback.Evidence) -> Bool {
        [.unchanged, .background, .loading, .focus, .focusReady].contains(evidence)
    }

    mutating func assess(_ action: Action, wholeGoal: Bool) -> Verdict {
        let pending = action.remaining?.trimmed ?? ""
        let proof = action.evidence?.trimmed ?? ""
        let incomplete = !pending.isEmpty || action.completion == .progress ||
            action.completion == .replan || action.completion == .unverified
        let explicitProof = action.completion == .verified && !proof.isEmpty
        let requireClaim = wholeGoal || requiresProof || action.completion != nil
        let inconclusive = lastEvidence.map(Self.inconclusive) ?? false
        if !incomplete && (!requireClaim || explicitProof) &&
            !(requireClaim && inconclusive && !sawFollowUpFrame) { return .accept }
        requiresProof = true
        stalledReports += 1
        guard stalledReports <= 2 else { return .unresolved }
        let reason = incomplete ? "仍有未完成事项" : "证据不足以确认整体目标"
        return .reconsider("\(reason)。核对最新画面与原目标，能推进就直接执行下一步，勿重复已生效动作。确已全部完成才返回 done，填写 completion=verified 及具体可见 evidence；缺少必要决定用 ask。")
    }
}
