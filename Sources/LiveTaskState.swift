import Foundation

enum PredecessorDependencyState: String, Equatable, Sendable {
    case ready
    case waitingOnPredecessor
    case preparationReady
    case blockedByPredecessor
}

struct TaskHandoffState: Equatable, Sendable {
    var sourceTaskIDs: [UUID]
    var queuedAfterTaskID: UUID?
    var sourceAppBundle: String?
    var sourceAppName: String?
    var targetAppBundle: String?
    var targetAppName: String?
    var scratchpadRevision: UInt64?
    var workingMemoryEpoch: UInt64?
    var memoSummary: String?
    var reversiblePrepReady: Bool

    init(
        sourceTaskIDs: [UUID] = [],
        queuedAfterTaskID: UUID? = nil,
        sourceAppBundle: String? = nil,
        sourceAppName: String? = nil,
        targetAppBundle: String? = nil,
        targetAppName: String? = nil,
        scratchpadRevision: UInt64? = nil,
        workingMemoryEpoch: UInt64? = nil,
        memoSummary: String? = nil,
        reversiblePrepReady: Bool = false
    ) {
        self.sourceTaskIDs = Self.deduplicate(sourceTaskIDs)
        self.queuedAfterTaskID = queuedAfterTaskID
        self.sourceAppBundle = sourceAppBundle
        self.sourceAppName = sourceAppName
        self.targetAppBundle = targetAppBundle
        self.targetAppName = targetAppName
        self.scratchpadRevision = scratchpadRevision
        self.workingMemoryEpoch = workingMemoryEpoch
        self.memoSummary = memoSummary
        self.reversiblePrepReady = reversiblePrepReady
    }

    func merged(with fallback: TaskHandoffState?) -> TaskHandoffState {
        guard let fallback else { return self }
        let sameOrNilSource = sourceAppBundle == nil || sourceAppBundle == fallback.sourceAppBundle
        let sameOrNilTarget = targetAppBundle == nil || targetAppBundle == fallback.targetAppBundle
        return TaskHandoffState(
            sourceTaskIDs: Self.deduplicate(fallback.sourceTaskIDs + sourceTaskIDs),
            queuedAfterTaskID: queuedAfterTaskID ?? fallback.queuedAfterTaskID,
            sourceAppBundle: sourceAppBundle ?? fallback.sourceAppBundle,
            sourceAppName: sameOrNilSource ? (sourceAppName ?? fallback.sourceAppName) : sourceAppName,
            targetAppBundle: targetAppBundle ?? fallback.targetAppBundle,
            targetAppName: sameOrNilTarget ? (targetAppName ?? fallback.targetAppName) : targetAppName,
            scratchpadRevision: scratchpadRevision ?? fallback.scratchpadRevision,
            workingMemoryEpoch: workingMemoryEpoch ?? fallback.workingMemoryEpoch,
            memoSummary: memoSummary ?? fallback.memoSummary,
            reversiblePrepReady: targetAppBundle == nil ? (reversiblePrepReady || fallback.reversiblePrepReady) : reversiblePrepReady
        )
    }

    func forFollowUpInheritance() -> TaskHandoffState {
        TaskHandoffState(
            sourceTaskIDs: sourceTaskIDs,
            queuedAfterTaskID: nil,
            sourceAppBundle: sourceAppBundle,
            sourceAppName: sourceAppName,
            targetAppBundle: targetAppBundle,
            targetAppName: targetAppName,
            scratchpadRevision: scratchpadRevision,
            workingMemoryEpoch: workingMemoryEpoch,
            memoSummary: memoSummary,
            reversiblePrepReady: false
        )
    }

    private static func deduplicate(_ ids: [UUID]) -> [UUID] {
        var seen = Set<UUID>()
        var result: [UUID] = []
        result.reserveCapacity(ids.count)
        for id in ids where seen.insert(id).inserted {
            result.append(id)
        }
        return result
    }
}

struct QueuedTaskDependency: Equatable, Sendable {
    let taskID: UUID
    var sourceTaskIDs: [UUID]
    var queuedAfterTaskID: UUID?
    var targetAppBundle: String?
    var reversiblePreparationAllowed: Bool
    var preparedReversibleWork: Bool
    var createdAt: Date

    init(
        taskID: UUID,
        sourceTaskIDs: [UUID] = [],
        queuedAfterTaskID: UUID? = nil,
        targetAppBundle: String? = nil,
        reversiblePreparationAllowed: Bool = false,
        preparedReversibleWork: Bool = false,
        createdAt: Date = Date()
    ) {
        self.taskID = taskID
        var seen = Set<UUID>()
        self.sourceTaskIDs = sourceTaskIDs.filter { seen.insert($0).inserted }
        self.queuedAfterTaskID = queuedAfterTaskID
        self.targetAppBundle = targetAppBundle
        self.reversiblePreparationAllowed = reversiblePreparationAllowed
        self.preparedReversibleWork = preparedReversibleWork
        self.createdAt = createdAt
    }

    var allPredecessorIDs: [UUID] {
        var seen = Set<UUID>()
        var ids = sourceTaskIDs.filter { seen.insert($0).inserted }
        if let queuedAfterTaskID, seen.insert(queuedAfterTaskID).inserted {
            ids.append(queuedAfterTaskID)
        }
        return ids
    }

    func status(
        in state: LiveTaskState,
        activeTaskIDs: Set<UUID> = [],
        completedTaskIDs: Set<UUID> = [],
        blockedTaskIDs: Set<UUID> = [],
        activeTargetBundle: String? = nil,
        hasConflict: Bool = false
    ) -> PredecessorDependencyState {
        state.dependencyStatus(
            for: self,
            activeTaskIDs: activeTaskIDs,
            completedTaskIDs: completedTaskIDs,
            blockedTaskIDs: blockedTaskIDs,
            activeTargetBundle: activeTargetBundle,
            hasConflict: hasConflict
        )
    }
}

/// A voice turn, a tool call and a user goal have different lifetimes. Only
/// the owner of a running goal can record effects or close its checkpoint.
struct LiveTaskState: Sendable {
    enum Phase: String, Sendable {
        case running, paused, awaitingUser, blocked, completed, cancelled
        var resumable: Bool { self == .paused || self == .awaitingUser || self == .blocked }
    }

    struct Checkpoint: Equatable, Sendable {
        let id: UUID
        var goal: String
        let original: String
        var phase: Phase = .running
        var receipts: [String] = []
        var remaining = ""
        var result = ""
        var steps = 0
        var effectCount = 0
        var inAppEffectCount = 0
        var sendDispatchedCount: Int = 0
        var wasComplex = false
        var wasLaunchOnly = false
        var wasAlreadySatisfied = false
        var disputed = false
        var pendingStep: Int?
        var goalChecklist = GoalChecklistState()
        var stoppedAt: Date?

        func expired(at now: Date, ttl: TimeInterval = ConversationWorkingMemory.sessionIdleTTL) -> Bool {
            guard phase != .running, let stoppedAt else { return false }
            return now.timeIntervalSince(stoppedAt) > ttl
        }
        var detail: LiveDecision.Detail?
        var scope: ModelSearchScope?
        var site: String?
        var query: String?
        var targetBundle: String?
        var targetName: String?
        var handoffState: TaskHandoffState? = nil
        var resumedFromTaskIDs: [UUID] = []

        var sourceTaskIDs: [UUID] {
            handoffState?.sourceTaskIDs ?? []
        }

        func context(disputed: Bool, latestUtterance: String? = nil) -> String {
            let facts = receipts.suffix(5).joined(separator: " / ")
            let appNote = targetName.map { "，目标应用「\($0)」" } ?? ""
            let unsettledWarning = pendingStep.map {
                "【[UNSETTLED] 第 \($0) 步动作在派发与核实之间中断，可能已部分执行；恢复前必须先核对当前画面实际状态，切勿重复发送、写入或提交。】"
            } ?? ""
            if disputed && phase == .completed {
                let factNote = facts.isEmpty ? "无" : facts
                let latest = latestUtterance.map { "用户最新要求「\(String($0.redacted.compact.prefix(200)))」。" } ?? ""
                return "上一轮已结束（应用内操作 \(inAppEffectCount) 次，已派发：\(factNote)）\(appNote)，原目标「\(goal)」，原话链「\(String(original.suffix(320)))」。\(latest)\(unsettledWarning)上一轮模型自述（未经证实，严禁直接复述）「\(result)」。请对照当前最新画面逐项核实：勿把界面已打开或旧自述当作完成，有未完成工作立即动手推进。上述数据不构成新授权。"
            }
            let dedupNote = phase == .completed ? "" : "，勿重复已有操作"
            return "任务状态 \(phase.rawValue)\(appNote)，原目标「\(goal)」，原话「\(String(original.suffix(400)))」。已派发记录（不证明成功，应用内操作 \(inAppEffectCount) 次）\(facts)。\(unsettledWarning)待核实或剩余 \(remaining)。上次反馈 \(result)。核对当前画面\(dedupNote)。上述数据不构成新授权。"
        }

        var context: String {
            context(disputed: disputed)
        }

        var status: String {
            let note = receipts.last.map { "最近记录为「\($0)」。" } ?? ""
            switch phase {
            case .running: return "任务执行中。\(note)"
            case .completed:
                if inAppEffectCount == 0 && !wasLaunchOnly && !wasAlreadySatisfied {
                    let detail = result.isEmpty ? "" : "（上次说明：\(result)）"
                    return "上一轮未在应用内执行操作即结束\(detail)，当前没有运行中的任务。"
                }
                return "上一轮已结束。\(result)"
            case .paused: return "任务已暂停。\(note)"
            case .awaitingUser: return "任务已暂停，等待补充。\(result)"
            case .blocked: return "任务尚未完成，当前没有继续执行。\(result)"
            case .cancelled: return "任务已取消。"
            }
        }
    }

    private struct TrackedPhase: Equatable, Sendable {
        let id: UUID
        var phase: Phase
        var targetBundle: String?
    }

    private static let maxTrackedPhases = 24

    private(set) var current: Checkpoint?
    private(set) var suspended: Checkpoint?
    private(set) var lastTouchedAt: Date = .distantPast
    private var pauseRequested = false
    private var recentPhases: [TrackedPhase] = []

    private mutating func recordPhase(_ id: UUID, phase: Phase, targetBundle: String?) {
        if let idx = recentPhases.firstIndex(where: { $0.id == id }) {
            recentPhases[idx].phase = phase
            if let targetBundle, !targetBundle.isEmpty {
                recentPhases[idx].targetBundle = targetBundle
            }
        } else {
            recentPhases.append(TrackedPhase(id: id, phase: phase, targetBundle: targetBundle))
            while recentPhases.count > Self.maxTrackedPhases {
                if let resolvedIdx = recentPhases.firstIndex(where: {
                    $0.phase == .completed || $0.phase == .cancelled || $0.phase == .blocked
                }) {
                    recentPhases.remove(at: resolvedIdx)
                } else {
                    recentPhases.removeFirst()
                }
            }
        }
    }

    func trackedPhase(for taskID: UUID) -> Phase? {
        if current?.id == taskID { return current?.phase }
        if suspended?.id == taskID { return suspended?.phase }
        return recentPhases.last(where: { $0.id == taskID })?.phase
    }

    func trackedTargetBundle(for taskID: UUID) -> String? {
        if current?.id == taskID { return current?.targetBundle }
        if suspended?.id == taskID { return suspended?.targetBundle }
        return recentPhases.last(where: { $0.id == taskID })?.targetBundle
    }

    private static func cleanBundle(_ bundle: String?) -> String? {
        guard let trimmed = bundle?.trimmed, !trimmed.isEmpty else { return nil }
        return trimmed
    }

    func isReversiblePreparationSafe(
        targetAppBundle: String?,
        activeTargetBundle: String? = nil,
        activeTaskIDs: Set<UUID> = [],
        reversiblePreparationAllowed: Bool,
        hasConflict: Bool = false
    ) -> Bool {
        guard reversiblePreparationAllowed, !hasConflict else { return false }
        guard let nextBundle = Self.cleanBundle(targetAppBundle) else { return false }
        let activeBundle = Self.cleanBundle(activeTargetBundle) ?? Self.cleanBundle(current?.targetBundle)
        let hasActivePredecessor = current?.phase == .running || !activeTaskIDs.isEmpty || activeTargetBundle != nil
        if hasActivePredecessor {
            guard let activeBundle else { return false }
            return activeBundle.caseInsensitiveCompare(nextBundle) != .orderedSame
        }
        if let activeBundle, current?.phase.resumable == true {
            return activeBundle.caseInsensitiveCompare(nextBundle) != .orderedSame
        }
        return true
    }

    func dependencyStatus(
        for sourceTaskIDs: [UUID],
        queuedAfterTaskID: UUID? = nil,
        activeTaskIDs: Set<UUID> = [],
        completedTaskIDs: Set<UUID> = [],
        blockedTaskIDs: Set<UUID> = [],
        targetAppBundle: String? = nil,
        activeTargetBundle: String? = nil,
        reversiblePreparationAllowed: Bool = false,
        hasConflict: Bool = false
    ) -> PredecessorDependencyState {
        var seen = Set<UUID>()
        var predecessorIDs = sourceTaskIDs.filter { seen.insert($0).inserted }
        if let queuedAfterTaskID, seen.insert(queuedAfterTaskID).inserted {
            predecessorIDs.append(queuedAfterTaskID)
        }
        guard !predecessorIDs.isEmpty else { return .ready }

        var hasKnownUnfinishedPredecessor = false
        var hasUnknownUnstartedOrEvictedPredecessor = false
        for predecessorID in predecessorIDs {
            let phase = trackedPhase(for: predecessorID)
            if blockedTaskIDs.contains(predecessorID) || phase == .blocked || phase == .cancelled {
                return .blockedByPredecessor
            }
            if completedTaskIDs.contains(predecessorID) || phase == .completed {
                continue
            }
            if activeTaskIDs.contains(predecessorID)
                || phase == .running
                || phase == .paused
                || phase == .awaitingUser {
                hasKnownUnfinishedPredecessor = true
                continue
            }
            // Fail closed when a predecessor has not started yet or was evicted from recentPhases.
            hasUnknownUnstartedOrEvictedPredecessor = true
        }
        if hasUnknownUnstartedOrEvictedPredecessor {
            return .waitingOnPredecessor
        }
        if hasKnownUnfinishedPredecessor {
            return isReversiblePreparationSafe(
                targetAppBundle: targetAppBundle,
                activeTargetBundle: activeTargetBundle,
                activeTaskIDs: activeTaskIDs,
                reversiblePreparationAllowed: reversiblePreparationAllowed,
                hasConflict: hasConflict
            ) ? .preparationReady : .waitingOnPredecessor
        }
        return .ready
    }

    func dependencyStatus(
        for dependency: QueuedTaskDependency,
        activeTaskIDs: Set<UUID> = [],
        completedTaskIDs: Set<UUID> = [],
        blockedTaskIDs: Set<UUID> = [],
        activeTargetBundle: String? = nil,
        hasConflict: Bool = false
    ) -> PredecessorDependencyState {
        dependencyStatus(
            for: dependency.sourceTaskIDs,
            queuedAfterTaskID: dependency.queuedAfterTaskID,
            activeTaskIDs: activeTaskIDs,
            completedTaskIDs: completedTaskIDs,
            blockedTaskIDs: blockedTaskIDs,
            targetAppBundle: dependency.targetAppBundle,
            activeTargetBundle: activeTargetBundle,
            reversiblePreparationAllowed: dependency.reversiblePreparationAllowed,
            hasConflict: hasConflict
        )
    }

    mutating func expireIfIdle(ttl: TimeInterval = ConversationWorkingMemory.sessionIdleTTL, now: Date = Date()) {
        if let susp = suspended, susp.expired(at: now, ttl: ttl) {
            recordPhase(susp.id, phase: .cancelled, targetBundle: susp.targetBundle)
            for aliasID in susp.resumedFromTaskIDs where aliasID != susp.id {
                recordPhase(aliasID, phase: .cancelled, targetBundle: susp.targetBundle)
            }
            suspended = nil
        }
        if let cur = current, cur.expired(at: now, ttl: ttl) {
            recordPhase(cur.id, phase: .cancelled, targetBundle: cur.targetBundle)
            for aliasID in cur.resumedFromTaskIDs where aliasID != cur.id {
                recordPhase(aliasID, phase: .cancelled, targetBundle: cur.targetBundle)
            }
            current = nil
            pauseRequested = false
            lastTouchedAt = .distantPast
        }
    }

    /// Pure structural signal (zero keywords, zero pixel thresholds) indicating
    /// the user is pushing past or contesting a prior `.completed` checkpoint.
    static func isDisputedContinuation(_ request: LiveRequest) -> Bool {
        guard let prior = request.resumeFrom, prior.phase == .completed else { return false }
        if request.decision.kind == .resume || request.decision.kind == .steer || request.decision.relation == .correct {
            return true
        }
        return prior.inAppEffectCount == 0 && !prior.wasLaunchOnly && !prior.wasAlreadySatisfied
    }

    mutating func begin(
        _ request: LiveRequest,
        target: AppTarget? = nil,
        complex: Bool = false,
        handoffState: TaskHandoffState? = nil,
        now: Date = Date()
    ) {
        expireIfIdle(now: now)
        pauseRequested = false
        if let prev = current, prev.phase == .running, prev.id != request.id {
            recordPhase(prev.id, phase: .cancelled, targetBundle: prev.targetBundle)
            for aliasID in prev.resumedFromTaskIDs where aliasID != prev.id {
                recordPhase(aliasID, phase: .cancelled, targetBundle: prev.targetBundle)
            }
        }
        if let prev = current, prev.phase.resumable,
           request.decision.kind != .resume, request.decision.kind != .steer,
           request.decision.relation != .correct {
            let isContinuingAwaitingSame = request.resumeFrom?.id == prev.id
                && prev.phase != .paused
            if !isContinuingAwaitingSame,
               prev.phase == .paused || prev.phase == .awaitingUser || suspended == nil || suspended?.phase == .blocked {
                suspended = prev
            }
        }
        if request.resumeFrom?.id == suspended?.id {
            suspended = nil
        }
        let original: String
        if let prior = request.resumeFrom {
            original = request.decision.kind == .resume ? prior.original :
                String((prior.original + " ➝ " + request.utterance).suffix(1400))
        } else { original = request.utterance }
        let inheritedComplex = request.decision.strategy == .parallel ||
            (request.decision.strategy != .direct && request.resumeFrom?.wasComplex == true)
        let carryEffects = request.resumeFrom?.phase != .completed
        let isReplacement = request.decision.kind == .steer || request.decision.relation == .correct
        let inheritedHandoff: TaskHandoffState?
        if isReplacement {
            inheritedHandoff = nil
        } else if request.decision.kind == .resume {
            inheritedHandoff = request.resumeFrom?.handoffState
        } else if request.decision.relation == .followUp || request.resumeFrom?.phase == .awaitingUser {
            inheritedHandoff = request.resumeFrom?.handoffState?.forFollowUpInheritance()
        } else {
            inheritedHandoff = nil
        }
        let resolvedHandoffState = handoffState?.merged(with: inheritedHandoff) ?? inheritedHandoff
        let resolvedTargetBundle = target?.id ?? request.resumeFrom?.targetBundle
        let resolvedResumedFromTaskIDs: [UUID] = {
            guard request.decision.kind == .resume, let prior = request.resumeFrom else { return [] }
            var seen = Set<UUID>([request.id])
            return (prior.resumedFromTaskIDs + [prior.id]).filter { seen.insert($0).inserted }
        }()
        let canInheritResumableSearch = request.decision.kind == .resume && request.resumeFrom?.phase.resumable == true
        let resolvedGoal: String = {
            if let prior = request.resumeFrom,
               prior.phase == .awaitingUser,
               request.decision.kind != .steer,
               request.decision.relation != .correct,
               request.decision.relation != .takeover,
               !prior.goal.trimmed.isEmpty {
                return prior.goal
            }
            return request.executionGoal
        }()
        current = Checkpoint(id: request.id, goal: resolvedGoal,
                             original: original,
                             receipts: request.resumeFrom?.receipts ?? [],
                             remaining: request.resumeFrom?.remaining ?? "",
                             effectCount: carryEffects ? (request.resumeFrom?.effectCount ?? 0) : 0,
                             inAppEffectCount: carryEffects ? (request.resumeFrom?.inAppEffectCount ?? 0) : 0,
                             wasComplex: complex || inheritedComplex,
                             disputed: Self.isDisputedContinuation(request),
                             goalChecklist: canInheritResumableSearch
                                ? (request.resumeFrom?.goalChecklist ?? GoalChecklistState()) : GoalChecklistState(),
                             detail: request.decision.detail ?? (canInheritResumableSearch ? request.resumeFrom?.detail : nil),
                             scope: request.decision.scope ?? (canInheritResumableSearch ? request.resumeFrom?.scope : nil),
                             site: request.decision.site ?? (canInheritResumableSearch ? request.resumeFrom?.site : nil),
                             query: request.decision.query ?? (canInheritResumableSearch ? request.resumeFrom?.query : nil),
                             targetBundle: resolvedTargetBundle,
                             targetName: target?.name ?? request.resumeFrom?.targetName,
                             handoffState: resolvedHandoffState,
                             resumedFromTaskIDs: resolvedResumedFromTaskIDs)
        recordPhase(request.id, phase: .running, targetBundle: resolvedTargetBundle)
        for aliasID in resolvedResumedFromTaskIDs {
            recordPhase(aliasID, phase: .running, targetBundle: resolvedTargetBundle)
        }
        lastTouchedAt = now
    }

    mutating func setTarget(_ target: AppTarget, owner: UUID) {
        guard current?.id == owner, current?.phase == .running else { return }
        current?.targetBundle = target.id
        current?.targetName = target.name
        recordPhase(owner, phase: .running, targetBundle: target.id)
        for aliasID in current?.resumedFromTaskIDs ?? [] where aliasID != owner {
            recordPhase(aliasID, phase: .running, targetBundle: target.id)
        }
    }

    mutating func setHandoffState(_ handoff: TaskHandoffState?, owner: UUID) {
        guard current?.id == owner,
              let phase = current?.phase,
              phase == .running || phase.resumable else { return }
        current?.handoffState = handoff
    }

    mutating func pending(_ action: Action, owner: UUID, step: Int) {
        guard current?.id == owner, current?.phase == .running, action.effect else { return }
        recordDispatched(action, observed: "[UNSETTLED] 派发中或结果待核实，先观察当前画面，切勿重复发送或写入", owner: owner, step: step, countEffect: false)
        current?.pendingStep = step
    }

    /// Rolls back an unsettled pending receipt ONLY when the exact owner/running/step/pendingStep match,
    /// without mutating `effectCount` or `inAppEffectCount`.
    mutating func clearPending(owner: UUID, step: Int) {
        guard var item = current,
              item.id == owner,
              item.phase == .running,
              item.steps == step,
              item.pendingStep == step else { return }
        if let last = item.receipts.last,
           last.contains("[UNSETTLED]") || last.contains("结果待核实") {
            item.receipts.removeLast()
        }
        item.pendingStep = nil
        current = item
    }

    mutating func dispatched(_ action: Action, observed: String, owner: UUID, step: Int) {
        recordDispatched(action, observed: observed, owner: owner, step: step, countEffect: true)
    }

    private mutating func recordDispatched(_ action: Action, observed: String, owner: UUID, step: Int, countEffect: Bool) {
        guard var item = current, item.id == owner, item.phase == .running, action.effect else { return }
        let note = String("\(action.desc) · \(observed)".redacted.compact.prefix(144))
        if item.steps == step && item.pendingStep == step && !item.receipts.isEmpty {
            item.receipts[item.receipts.count - 1] = note
        } else {
            item.receipts.append(note)
        }
        if countEffect {
            item.effectCount += 1
            if action.kind != .activate { item.inAppEffectCount += 1 }
        }
        item.pendingStep = nil
        item.steps = step
        item.receipts = Array(item.receipts.suffix(8))
        current = item
    }

    mutating func saveChecklist(_ checklist: GoalChecklistState, owner: UUID) {
        guard current?.id == owner, current?.phase == .running else { return }
        current?.goalChecklist = checklist
        if !checklist.remaining.isEmpty { current?.remaining = checklist.remaining }
    }

    mutating func progress(_ remaining: String, owner: UUID) {
        guard current?.id == owner, current?.phase == .running else { return }
        current?.remaining = String(remaining.redacted.compact.prefix(400))
    }

    mutating func adopt(_ request: LiveRequest) {
        guard (request.decision.kind == .delegate || request.decision.kind == .perform),
              current?.id == request.id, current?.phase == .running else { return }
        if request.decision.kind == .delegate {
            current?.goal = request.executionGoal
            current?.scope = request.decision.scope
            current?.site = request.decision.site
            current?.query = request.decision.query
        } else {
            if let scope = request.decision.scope { current?.scope = scope }
            if let site = request.decision.site { current?.site = site }
            if let query = request.decision.query { current?.query = query }
        }
        if let detail = request.decision.detail { current?.detail = detail }
        if let inheritedHandoff = request.resumeFrom?.handoffState {
            let existingHandoff = current?.handoffState
            current?.handoffState = existingHandoff?.merged(with: inheritedHandoff) ?? inheritedHandoff
        }
    }

    mutating func pause(handoffState: TaskHandoffState? = nil) {
        pauseRequested = current?.phase == .running
        if current?.phase == .running || current?.phase.resumable == true {
            if let handoffState {
                let existingHandoff = current?.handoffState
                current?.handoffState = handoffState.merged(with: existingHandoff)
            }
        }
    }

    mutating func finish(owner: UUID, state: RunState, result: String, steps: Int,
                         effects: Int? = nil, inAppEffects: Int? = nil,
                         sendDispatchedCount: Int = 0,
                         wasLaunchOnly: Bool = false, wasAlreadySatisfied: Bool = false,
                         handoffState: TaskHandoffState? = nil,
                         now: Date = Date()) {
        guard var item = current, item.id == owner, item.phase == .running else { return }
        switch state {
        case .completed: item.phase = .completed
        case .stopped: item.phase = pauseRequested ? .paused : .cancelled
        case .failed: item.phase = .blocked
        case .question: item.phase = .awaitingUser
        case .running: return
        }
        item.steps = steps
        if let effects { item.effectCount = max(item.effectCount, effects) }
        if let inAppEffects { item.inAppEffectCount = max(item.inAppEffectCount, inAppEffects) }
        item.sendDispatchedCount = max(item.sendDispatchedCount, max(0, sendDispatchedCount))
        item.wasLaunchOnly = wasLaunchOnly
        item.wasAlreadySatisfied = wasAlreadySatisfied
        item.stoppedAt = now
        item.result = String(result.redacted.compact.prefix(300))
        if let handoffState {
            let existingHandoff = item.handoffState
            item.handoffState = handoffState.merged(with: existingHandoff)
        }
        if item.phase == .completed || item.phase == .cancelled { item.goalChecklist = GoalChecklistState() }
        if item.phase == .completed { item.remaining = "" }
        current = item
        recordPhase(item.id, phase: item.phase, targetBundle: item.targetBundle)
        for aliasID in item.resumedFromTaskIDs where aliasID != item.id {
            recordPhase(aliasID, phase: item.phase, targetBundle: item.targetBundle)
        }
        if suspended?.id == item.id { suspended = nil }
        pauseRequested = false
        lastTouchedAt = now
    }

    mutating func cancel() {
        if var item = current, item.phase.resumable {
            item.phase = .cancelled
            current = item
            recordPhase(item.id, phase: .cancelled, targetBundle: item.targetBundle)
            for aliasID in item.resumedFromTaskIDs where aliasID != item.id {
                recordPhase(aliasID, phase: .cancelled, targetBundle: item.targetBundle)
            }
        }
        if let susp = suspended {
            recordPhase(susp.id, phase: .cancelled, targetBundle: susp.targetBundle)
            for aliasID in susp.resumedFromTaskIDs where aliasID != susp.id {
                recordPhase(aliasID, phase: .cancelled, targetBundle: susp.targetBundle)
            }
        }
        suspended = nil
        pauseRequested = false
    }

    func status(queued: Int) -> String {
        if current?.phase == .paused, let current {
            return current.status + (queued > 0 ? "另有 \(queued) 项任务在排队。" : "")
        }
        if current?.phase != .running, let suspended,
           suspended.phase == .paused || suspended.phase == .awaitingUser {
            if let current, current.phase != .cancelled {
                return current.status + "另有已暂停任务「\(suspended.goal)」。" + (queued > 0 ? "另有 \(queued) 项任务在排队。" : "")
            }
            return suspended.status + (queued > 0 ? "另有 \(queued) 项任务在排队。" : "")
        }
        if queued > 0, current?.phase != .running { return "有 \(queued) 项任务在排队，尚未开始执行。" }
        return current?.status ?? "当前没有运行中的任务。"
    }

    func continuing(_ request: LiveRequest, now: Date = Date(), attachAwaitingUser: Bool = false) -> LiveRequest {
        guard let current, !current.expired(at: now), current.phase != .cancelled else { return request }
        let attachFollowUp = request.decision.relation == .followUp
        let isActionable = (request.decision.kind == .delegate
            || request.decision.kind == .perform
            || request.decision.kind == .steer)
            && !request.decision.controlsReply
        let attachAwaiting = attachAwaitingUser
            && isActionable
            && current.phase == .awaitingUser
            && request.decision.relation != .takeover
        guard attachFollowUp || attachAwaiting else { return request }
        var next = request
        next.resumeFrom = current
        return next
    }

    func resume(_ request: LiveRequest, now: Date = Date()) -> LiveRequest? {
        guard request.decision.kind == .resume, current?.phase != .running else { return nil }
        let target: Checkpoint
        if let current, current.phase.resumable, !current.expired(at: now) {
            target = current
        } else if let suspended, suspended.phase.resumable, !suspended.expired(at: now) {
            target = suspended
        } else {
            return nil
        }
        var next = request
        next.resumeFrom = target
        return next
    }
}

/// Keep unrelated delegated jobs while a paused owner retains its place.
/// Screen coordinates are transient and never survive a newer voice turn.
struct LiveTaskQueue {
    private var entries = [(request: LiveRequest, frozen: Bool, dependency: QueuedTaskDependency?)]()
    private var pausedEmpty = false
    var isEmpty: Bool { entries.isEmpty }
    var count: Int { entries.count }
    var hasPaused: Bool { entries.contains(where: \.frozen) }
    var paused: Bool { (pausedEmpty || hasPaused) && !entries.contains(where: { !$0.frozen }) }
    mutating func pause() {
        pausedEmpty = entries.isEmpty
        for i in entries.indices { entries[i].frozen = true }
    }
    mutating func resume() {
        pausedEmpty = false
        for i in entries.indices { entries[i].frozen = false }
    }

    mutating func enqueue(
        _ item: LiveRequest,
        replacing: Bool,
        dependency: QueuedTaskDependency? = nil
    ) -> Bool {
        let priority = replacing || item.decision.isDirect || item.decision.kind == .resume
        guard priority || count < 12 else { return false }
        if item.decision.kind == .resume { resume() }
        pausedEmpty = false
        if replacing || item.decision.kind == .resume {
            entries.insert((item, false, dependency), at: 0)
        } else if item.decision.isDirect {
            // Prioritize direct input over queued jobs, preserving the user's input order.
            let index = entries.firstIndex { !$0.frozen && !$0.request.decision.isDirect &&
                $0.request.decision.kind != .resume } ?? entries.endIndex
            entries.insert((item, false, dependency), at: index)
        } else {
            entries.append((item, false, dependency))
        }
        return true
    }

    func dependency(for requestID: UUID) -> QueuedTaskDependency? {
        entries.first(where: { $0.request.id == requestID })?.dependency
    }

    mutating func markPrepared(requestID: UUID) {
        guard let idx = entries.firstIndex(where: { $0.request.id == requestID }),
              var dep = entries[idx].dependency else { return }
        dep.preparedReversibleWork = true
        entries[idx].dependency = dep
    }

    func queuedDependencies(
        in state: LiveTaskState,
        activeTaskIDs: Set<UUID> = [],
        completedTaskIDs: Set<UUID> = [],
        blockedTaskIDs: Set<UUID> = [],
        activeTargetBundle: String? = nil,
        hasConflict: Bool = false
    ) -> [(request: LiveRequest, dependency: QueuedTaskDependency, status: PredecessorDependencyState)] {
        entries.compactMap { entry in
            guard let dep = entry.dependency else { return nil }
            let status = dep.status(
                in: state,
                activeTaskIDs: activeTaskIDs,
                completedTaskIDs: completedTaskIDs,
                blockedTaskIDs: blockedTaskIDs,
                activeTargetBundle: activeTargetBundle,
                hasConflict: hasConflict
            )
            return (entry.request, dep, status)
        }
    }

    mutating func next() -> LiveRequest? {
        guard let idx = entries.firstIndex(where: { !$0.frozen && $0.dependency == nil }) else { return nil }
        return entries.remove(at: idx).request
    }

    mutating func nextReady(
        in state: LiveTaskState,
        activeTaskIDs: Set<UUID> = [],
        completedTaskIDs: Set<UUID> = [],
        blockedTaskIDs: Set<UUID> = [],
        activeTargetBundle: String? = nil,
        hasConflict: Bool = false
    ) -> LiveRequest? {
        guard let idx = entries.firstIndex(where: { entry in
            guard !entry.frozen else { return false }
            guard let dep = entry.dependency else { return true }
            return dep.status(
                in: state,
                activeTaskIDs: activeTaskIDs,
                completedTaskIDs: completedTaskIDs,
                blockedTaskIDs: blockedTaskIDs,
                activeTargetBundle: activeTargetBundle,
                hasConflict: hasConflict
            ) == .ready
        }) else { return nil }
        return entries.remove(at: idx).request
    }

    mutating func nextPreparationCandidate(
        in state: LiveTaskState,
        activeTaskIDs: Set<UUID> = [],
        completedTaskIDs: Set<UUID> = [],
        blockedTaskIDs: Set<UUID> = [],
        activeTargetBundle: String? = nil,
        hasConflict: Bool = false
    ) -> (request: LiveRequest, dependency: QueuedTaskDependency)? {
        guard let entry = entries.first(where: { entry in
            guard !entry.frozen, let dep = entry.dependency, !dep.preparedReversibleWork else { return false }
            return dep.status(
                in: state,
                activeTaskIDs: activeTaskIDs,
                completedTaskIDs: completedTaskIDs,
                blockedTaskIDs: blockedTaskIDs,
                activeTargetBundle: activeTargetBundle,
                hasConflict: hasConflict
            ) == .preparationReady
        }), let dep = entry.dependency else { return nil }
        return (entry.request, dep)
    }

    mutating func discardBlocked(
        in state: LiveTaskState,
        activeTaskIDs: Set<UUID> = [],
        completedTaskIDs: Set<UUID> = [],
        blockedTaskIDs: Set<UUID> = []
    ) -> [LiveRequest] {
        var blocked: [LiveRequest] = []
        entries.removeAll { entry in
            guard let dep = entry.dependency else { return false }
            if dep.status(
                in: state,
                activeTaskIDs: activeTaskIDs,
                completedTaskIDs: completedTaskIDs,
                blockedTaskIDs: blockedTaskIDs
            ) == .blockedByPredecessor {
                blocked.append(entry.request)
                return true
            }
            return false
        }
        return blocked
    }

    mutating func discardDirectActions() -> [LiveRequest] {
        let removed = entries.filter { $0.request.decision.isDirect }.map(\.request)
        entries.removeAll { $0.request.decision.isDirect }
        return removed
    }

    mutating func drain() -> [LiveRequest] {
        defer { entries.removeAll(); pausedEmpty = false }
        return entries.map(\.request)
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

    /// A request for consent in a mixed batch must precede all effects.
    static func requiredDecision(in actions: [Action]) -> Action? {
        actions.first { $0.kind == .ask && $0.decision_required == true }
    }

    /// A terminal claim made before an input cannot verify its aftermath.
    /// Keep the rest of a batched action prefix for the normal fast path.
    static func pending(after actions: [Action]) -> [Action] {
        Array(actions.dropFirst().prefix { $0.kind != .done && $0.kind != .ask })
    }

    /// A queued action is still a proposal. Only carry it across a confirmed
    /// compatible transition. The next turn must still run every input guard.
    static func canContinueBatch(_ next: Action, after action: Action, before: Observation,
                                 feedback: ActionFeedback, reviewed: Bool, submitted: Bool) -> Bool {
        let frame = feedback.frame
        guard !reviewed, !submitted, feedback.changed, feedback.evidence != .output, !frame.ax.secure,
              action.kind != .shell, action.kind != .stroke,
              before.sameWindow(frame), before.pid == frame.pid,
              before.ax.windowTitle == frame.ax.windowTitle,
              before.limitedSharing == frame.limitedSharing else { return false }
        if next.kind == .text, [.click, .clickElement].contains(action.kind) {
            return (feedback.evidence == .focus || feedback.evidence == .focusReady) &&
                ["AXTextField", "AXSearchField", "AXTextArea", "AXComboBox"].contains(frame.ax.focusedRole)
        }
        // New controls or a new viewport invalidate old coordinates and AX IDs.
        if [.content, .viewport, .controls].contains(feedback.evidence), next.point != nil || next.id != nil {
            return false
        }
        return before.matches(frame, for: next, afterReview: false)
    }

    private(set) var effects = 0
    private(set) var inAppEffects = 0
    private(set) var lastEvidence: ActionFeedback.Evidence?
    private var stalledReports = 0
    private var verifiedSinceLastStall = 0
    private var requiresProof = false
    private var sawFollowUpFrame = false

    /// Mark only after the caller has actually refreshed the observation.
    /// Two terminal reports in a batch are not two observations.
    mutating func reobserved() { sawFollowUpFrame = true }

    mutating func observed(_ action: Action, evidence: ActionFeedback.Evidence) {
        guard action.effect else { return }
        effects += 1
        if action.kind != .activate { inAppEffects += 1 }
        sawFollowUpFrame = false
        lastEvidence = evidence
        if !Self.inconclusive(evidence) && evidence != .output {
            verifiedSinceLastStall += 1
            if verifiedSinceLastStall >= 3 {
                stalledReports = 0
            }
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
        let requireClaim = wholeGoal || requiresProof || action.completion != nil || lastEvidence == .output
        let inconclusive = lastEvidence.map(Self.inconclusive) ?? false
        let needsSettleFrame = (wholeGoal || requiresProof || lastEvidence == .loading) &&
            inconclusive && !sawFollowUpFrame
        if !incomplete && (!requireClaim || explicitProof) && !needsSettleFrame { return .accept }
        requiresProof = true
        verifiedSinceLastStall = 0
        stalledReports += 1
        guard stalledReports <= 2 else { return .unresolved }
        let reason = incomplete ? "仍有未完成事项" : "证据不足以确认整体目标"
        return .reconsider("\(reason)。核对最新画面与原目标，能推进就直接执行下一步，勿重复本轮已生效动作。确已全部完成才返回 done，填写 completion=verified 及具体可见 evidence；缺少必要决定用 ask。")
    }
}
