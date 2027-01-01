import Foundation

// MARK: - Canonical 4-State Live Intent Architecture (Mechanism 6)

/// Unified 4-state intent taxonomy shared across OpenAI Live, Bailian Omni Realtime,
/// future duplex adapters, and non-Live fast text intent gating.
enum CanonicalUserIntent: String, Codable, Equatable, Sendable {
    case ignore
    case explainOrChat
    case annotateGuide
    case actOrHybrid
}

/// Execution lane for actionable or hybrid turns.
enum CanonicalExecutionMode: String, Codable, Equatable, Sendable {
    case directFast = "direct_fast"
    case deepThink = "deep_think"

    init?(liveMode: LiveExecutionMode) {
        switch liveMode {
        case .directFast: self = .directFast
        case .deepThink: self = .deepThink
        case .chatOnly: return nil
        }
    }

    var liveExecutionMode: LiveExecutionMode {
        switch self {
        case .directFast: return .directFast
        case .deepThink: return .deepThink
        }
    }
}

/// Source provenance recording which stage produced a resolved intent.
enum IntentProvenance: String, Codable, Equatable, Sendable {
    case localFirewall
    case openAILiveTrigger
    case bailianToolCall
    case bailianJSON
    case bailianProseFallback
    case fastTextGate
    case timeoutFallback
}

/// Normalized payload carried by `.actOrHybrid` (and optional `.annotateGuide`) outcomes.
struct ActIntentPayload: Equatable, Sendable {
    let goal: String
    let mode: CanonicalExecutionMode
    let restrainedTarget: Bool
    let annotateAfterward: Bool
    let relation: LiveDecision.Relation?
    let site: String?
    let query: String?
    let scope: ModelSearchScope?
    let detail: LiveDecision.Detail?
    let proposedCloseChord: MenuIntent?
    let needsIntentReview: Bool
    let directProposal: Action?

    init(
        goal: String,
        mode: CanonicalExecutionMode = .directFast,
        restrainedTarget: Bool = false,
        annotateAfterward: Bool = false,
        relation: LiveDecision.Relation? = nil,
        site: String? = nil,
        query: String? = nil,
        scope: ModelSearchScope? = nil,
        detail: LiveDecision.Detail? = nil,
        proposedCloseChord: MenuIntent? = nil,
        needsIntentReview: Bool = false,
        directProposal: Action? = nil
    ) {
        self.goal = goal
        self.mode = mode
        self.restrainedTarget = restrainedTarget
        self.annotateAfterward = annotateAfterward
        self.relation = relation
        self.site = site
        self.query = query
        self.scope = scope
        self.detail = detail
        self.proposedCloseChord = proposedCloseChord
        self.needsIntentReview = needsIntentReview
        self.directProposal = directProposal
    }
}

/// Single normalized terminal turn outcome emitted by any Live adapter.
struct UnifiedLiveTurnOutcome: Sendable {
    let id: UUID
    let epoch: Int
    let sequence: UInt64
    let utterance: String
    let intent: CanonicalUserIntent
    let anchor: Timeline.Anchor
    let delegationID: String?
    let timedOutFallback: Bool
    let payload: ActIntentPayload?
    let provenance: IntentProvenance
    let replyText: String?
    let reason: String?
    let liveRequest: LiveRequest?

    init(
        id: UUID = UUID(),
        epoch: Int,
        sequence: UInt64,
        utterance: String,
        intent: CanonicalUserIntent,
        anchor: Timeline.Anchor = Timeline.Anchor(),
        delegationID: String? = nil,
        timedOutFallback: Bool = false,
        payload: ActIntentPayload? = nil,
        provenance: IntentProvenance = .localFirewall,
        replyText: String? = nil,
        reason: String? = nil,
        liveRequest: LiveRequest? = nil
    ) {
        self.id = id
        self.epoch = epoch
        self.sequence = sequence
        self.utterance = utterance
        self.intent = intent
        self.anchor = anchor
        self.delegationID = delegationID
        self.timedOutFallback = timedOutFallback
        self.payload = payload
        self.provenance = provenance
        self.replyText = replyText
        self.reason = reason
        self.liveRequest = liveRequest
    }
}

/// Unified upward event stream emitted by `SkydiveRealtimeCoordinator` regardless of
/// underlying vendor protocol (OpenAI Live v1, Bailian Omni Realtime, or future duplex gateways).
enum UnifiedLiveCoordinatorEvent: Sendable {
    case routeChanged(WebRTCRoute?)
    case watchStateChanged(Bool)
    case speechBegan(epoch: Int, anchor: Timeline.Anchor)
    case speechEnded(epoch: Int)
    case prepareCapture(epoch: Int)
    case heardPartial(text: String, epoch: Int)
    case earlyPartial(epoch: Int, partial: String)
    case earlyClause(epoch: Int, clause: String, anchor: Timeline.Anchor)
    case silentLocalPrefetch(epoch: Int)
    case hardStop(phrase: String, epoch: Int)
    case reviewCardVerbalConfirmBlocked(utterance: String, hint: String, epoch: Int)
    case localReplyControl(control: ReplyControl?, utterance: String, epoch: Int, isOrphanAbsorbed: Bool)
    case localAssistantSurface(surface: AssistantSurface, utterance: String, epoch: Int)
    case softPauseReleased(epoch: Int)
    case turnSettled(epoch: Int)
    case intentResolved(UnifiedLiveTurnOutcome)
    case chatOutputDelta(delta: String, epoch: Int)
    case chatOutputDone(text: String, epoch: Int)
}

/// Shared host-context closure bundle consumed by `SkydiveRealtimeCoordinator` and both
/// thin protocol adapters so local pre-routing and safety guards operate identically.
struct LiveCoordinatorContextProvider {
    var isHostTaskBusy: (@MainActor () -> Bool)?
    var hasPendingReviewCard: (@MainActor () -> Bool)?
    var hasVisibleReply: (@MainActor () -> Bool)?
    var hasRecentReply: (@MainActor () -> Bool)?
    var hasPriorReplyStep: (@MainActor () -> Bool)?
    var canHandleAssistantSurface: (@MainActor (AssistantSurface) -> Bool)?
    var isReplyCorrection: (@MainActor (String) -> Bool)?
    var memorySummary: (@MainActor () -> String)?
    var answersDesktopChoice: (@MainActor (ReplyControl) -> Bool)?
    var isPTTInteraction: (@MainActor () -> Bool)?
    var hasActiveFollowUpContext: (@MainActor () -> Bool)?
    var hasActiveConfirmCapsule: (@MainActor () -> Bool)?

    init(
        isHostTaskBusy: (@MainActor () -> Bool)? = nil,
        hasPendingReviewCard: (@MainActor () -> Bool)? = nil,
        hasVisibleReply: (@MainActor () -> Bool)? = nil,
        hasRecentReply: (@MainActor () -> Bool)? = nil,
        hasPriorReplyStep: (@MainActor () -> Bool)? = nil,
        canHandleAssistantSurface: (@MainActor (AssistantSurface) -> Bool)? = nil,
        isReplyCorrection: (@MainActor (String) -> Bool)? = nil,
        memorySummary: (@MainActor () -> String)? = nil,
        answersDesktopChoice: (@MainActor (ReplyControl) -> Bool)? = nil,
        isPTTInteraction: (@MainActor () -> Bool)? = nil,
        hasActiveFollowUpContext: (@MainActor () -> Bool)? = nil,
        hasActiveConfirmCapsule: (@MainActor () -> Bool)? = nil
    ) {
        self.isHostTaskBusy = isHostTaskBusy
        self.hasPendingReviewCard = hasPendingReviewCard
        self.hasVisibleReply = hasVisibleReply
        self.hasRecentReply = hasRecentReply
        self.hasPriorReplyStep = hasPriorReplyStep
        self.canHandleAssistantSurface = canHandleAssistantSurface
        self.isReplyCorrection = isReplyCorrection
        self.memorySummary = memorySummary
        self.answersDesktopChoice = answersDesktopChoice
        self.isPTTInteraction = isPTTInteraction
        self.hasActiveFollowUpContext = hasActiveFollowUpContext
        self.hasActiveConfirmCapsule = hasActiveConfirmCapsule
    }
}

// MARK: - Monotonic Resolved-Epoch Watermark (Closes 64-Entry LRU Eviction Hole)

/// Tracks resolved / superseded turn epochs with a monotonic `appliedSequence` and
/// `forgottenEpochFloor`.
///
/// **Invariant**: Apply `commitApplied` and `retireTurnEpoch` strictly to resolved or
/// superseded `turnEpoch`s — NEVER to raw out-of-order intra-turn wire events — and
/// call `reset()` on transport reconnect. When the bounded LRU evicts an old entry,
/// `forgottenEpochFloor` advances monotonically so ancient epochs can never resurrect.
struct MonotonicTurnWatermark: Sendable {
    struct EntryKey: Hashable, Sendable {
        let turnEpoch: Int
        let delegationID: String?
    }

    let capacity: Int
    private(set) var forgottenEpochFloor: Int = 0
    private(set) var appliedSequence: UInt64 = 0
    private var nextSequence: UInt64 = 0

    private var order: [EntryKey] = []
    private var keys: Set<EntryKey> = []
    private var retiredEpochs: Set<Int> = []
    private var retiredDelegations: Set<String> = []
    private var retiredItemOrder: [String] = []
    private var retiredItemIDs: Set<String> = []

    var count: Int { order.count }

    init(capacity: Int = 64) {
        self.capacity = max(1, capacity)
    }

    mutating func allocateSequence() -> UInt64 {
        nextSequence &+= 1
        if nextSequence <= appliedSequence {
            nextSequence = appliedSequence &+ 1
        }
        return nextSequence
    }

    /// Advances `appliedSequence` monotonically without immediately retiring `turnEpoch`
    /// (used by adapters like Bailian where the active epoch remains current until the next turn
    /// or `supersede()` while receipts / `next(after:)` follow-ups are delivered).
    @discardableResult
    mutating func advanceAppliedSequence(_ sequence: UInt64, itemID: String? = nil) -> Bool {
        guard sequence > appliedSequence else { return false }
        appliedSequence = sequence
        if nextSequence < sequence {
            nextSequence = sequence
        }
        if let cleanItemID = Self.normalizedNonEmpty(itemID) {
            recordRetiredItemID(cleanItemID)
        }
        return true
    }

    /// Commits a resolved turn outcome if and only if `sequence > appliedSequence` and the
    /// turn epoch / delegation / item has not already been retired.
    @discardableResult
    mutating func commitApplied(
        sequence: UInt64,
        turnEpoch: Int,
        delegationID: String? = nil,
        itemID: String? = nil
    ) -> Bool {
        guard sequence > appliedSequence else { return false }
        guard !isRetired(turnEpoch: turnEpoch, delegationID: delegationID, itemID: itemID) else {
            return false
        }
        appliedSequence = sequence
        if nextSequence < sequence {
            nextSequence = sequence
        }
        retireTurnEpoch(turnEpoch, delegationID: delegationID, itemID: itemID)
        return true
    }

    /// Permanently retires a resolved or superseded turn epoch (plus optional delegation/item IDs).
    /// Evicting an old LRU entry advances `forgottenEpochFloor` monotonically.
    mutating func retireTurnEpoch(
        _ turnEpoch: Int,
        delegationID: String? = nil,
        itemID: String? = nil
    ) {
        let cleanDelID = Self.normalizedNonEmpty(delegationID)
        if turnEpoch > 0 {
            let key = EntryKey(turnEpoch: turnEpoch, delegationID: cleanDelID)
            if !keys.contains(key) {
                order.append(key)
                keys.insert(key)
                retiredEpochs.insert(turnEpoch)
                if let cleanDelID {
                    retiredDelegations.insert(cleanDelID)
                }
                while order.count > capacity {
                    let evicted = order.removeFirst()
                    keys.remove(evicted)
                    if evicted.turnEpoch > forgottenEpochFloor {
                        forgottenEpochFloor = evicted.turnEpoch
                    }
                    if !order.contains(where: { $0.turnEpoch == evicted.turnEpoch }) {
                        retiredEpochs.remove(evicted.turnEpoch)
                    }
                    if let evictedID = evicted.delegationID,
                       !order.contains(where: { $0.delegationID == evictedID }) {
                        retiredDelegations.remove(evictedID)
                    }
                }
            }
        } else if let cleanDelID {
            retiredDelegations.insert(cleanDelID)
        }
        if let cleanItemID = Self.normalizedNonEmpty(itemID) {
            recordRetiredItemID(cleanItemID)
        }
    }

    mutating func recordRetiredItemID(_ itemID: String?) {
        guard let cleanID = Self.normalizedNonEmpty(itemID) else { return }
        guard retiredItemIDs.insert(cleanID).inserted else { return }
        retiredItemOrder.append(cleanID)
        while retiredItemOrder.count > capacity {
            let evicted = retiredItemOrder.removeFirst()
            retiredItemIDs.remove(evicted)
        }
    }

    func isRetired(
        turnEpoch: Int = 0,
        delegationID: String? = nil,
        itemID: String? = nil
    ) -> Bool {
        if turnEpoch > 0 {
            if turnEpoch <= forgottenEpochFloor || retiredEpochs.contains(turnEpoch) {
                return true
            }
            if keys.contains(EntryKey(turnEpoch: turnEpoch, delegationID: nil)) {
                return true
            }
        }
        if let cleanDelID = Self.normalizedNonEmpty(delegationID) {
            if retiredDelegations.contains(cleanDelID) {
                return true
            }
            if turnEpoch > 0 && keys.contains(EntryKey(turnEpoch: turnEpoch, delegationID: cleanDelID)) {
                return true
            }
        }
        if let cleanItemID = Self.normalizedNonEmpty(itemID), retiredItemIDs.contains(cleanItemID) {
            return true
        }
        return false
    }

    mutating func reset() {
        forgottenEpochFloor = 0
        appliedSequence = 0
        nextSequence = 0
        order.removeAll()
        keys.removeAll()
        retiredEpochs.removeAll()
        retiredDelegations.removeAll()
        retiredItemOrder.removeAll()
        retiredItemIDs.removeAll()
    }

    private static func normalizedNonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmed, !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

// MARK: - Shared <1ms Local Pre-Router

/// Shared deterministic `<1ms` local pre-router invoked by BOTH `OpenAILiveTurnRouter`
/// and `LiveTurnRouter`.
///
/// Strict priority chain:
/// - Priority 0: 0ms hard stop (`SpeechBargeIn.isStop`/`splitStop` + ReviewCard cancel words)
///   and semantic mouse release (`SpeechBargeIn.splitRelease` with `negationPoisoned`).
/// - Priority 1: Orphan bubble firewall (`!hasVisibleReply`), persistent tone preference,
///   `ReplyControl.local` (respecting `answersDesktopChoice`), and conversational `AssistantSurface`.
/// - Priority 2: Fail-closed noise / mic-test / standalone filler / pure exclamation /
///   ambient marker filter.
@MainActor
struct LiveLocalPreRouter {
    struct PartialOutcome: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case hardStop(phrase: String)
            case releaseHandled(release: String, remainder: String)
            case none
        }
        let kind: Kind
        let releaseSent: Bool
        let negationPoisoned: Bool
    }

    enum FinalOutcome: Equatable, Sendable {
        case hardStop(phrase: String)
        case localReleaseOnly(release: String)
        case localReplyControl(control: ReplyControl?, utterance: String, isOrphanAbsorbed: Bool, persistentTone: ReplyTone?)
        case localAssistantSurface(surface: AssistantSurface, utterance: String)
        case ignored(utterance: String, reason: String)
        case passThrough(utterance: String)
    }

    struct FinalOptions: Sendable {
        var filterStandaloneFiller: Bool = true
        var filterNoiseAndMicTest: Bool = true
        var enableBubbleAndSurfaceIntercept: Bool = true
        var hasExplicitVisibleReplyContext: Bool = true

        init(
            filterStandaloneFiller: Bool = true,
            filterNoiseAndMicTest: Bool = true,
            enableBubbleAndSurfaceIntercept: Bool = true,
            hasExplicitVisibleReplyContext: Bool = true
        ) {
            self.filterStandaloneFiller = filterStandaloneFiller
            self.filterNoiseAndMicTest = filterNoiseAndMicTest
            self.enableBubbleAndSurfaceIntercept = enableBubbleAndSurfaceIntercept
            self.hasExplicitVisibleReplyContext = hasExplicitVisibleReplyContext
        }
    }

    // MARK: - Priority 0: 0ms Partial Stop & Mouse Release

    static func evaluatePartial(
        text rawText: String,
        releaseSent: Bool,
        negationPoisoned: Bool,
        hasPendingReviewCard: Bool = false,
        onRelease: ((String, Bool) -> Bool)?
    ) -> PartialOutcome {
        let text = rawText.trimmed
        guard !text.isEmpty else {
            return PartialOutcome(kind: .none, releaseSent: releaseSent, negationPoisoned: negationPoisoned)
        }

        if SpeechBargeIn.isStop(text, partial: true)
            || SpeechBargeIn.splitStop(text, partial: true) != nil {
            return PartialOutcome(kind: .hardStop(phrase: text), releaseSent: releaseSent, negationPoisoned: negationPoisoned)
        }

        if hasPendingReviewCard && isReviewCardCancelPhrase(text, final: false) {
            return PartialOutcome(kind: .hardStop(phrase: text), releaseSent: releaseSent, negationPoisoned: negationPoisoned)
        }

        var nextReleaseSent = releaseSent
        var nextNegationPoisoned = negationPoisoned

        if let rel = SpeechBargeIn.splitRelease(text, partial: true) {
            let remainderIsStop = !rel.remainder.isEmpty && (
                SpeechBargeIn.isStop(rel.remainder, partial: true)
                || SpeechBargeIn.splitStop(rel.remainder, partial: true) != nil
            )
            if !rel.remainder.isEmpty && !remainderIsStop && SpeechBargeIn.containsReleaseNegation(rel.remainder) {
                nextNegationPoisoned = true
            }
            if !nextReleaseSent, !nextNegationPoisoned, onRelease?(rel.release, true) == true {
                nextReleaseSent = true
            }
            if remainderIsStop {
                return PartialOutcome(
                    kind: .hardStop(phrase: rel.remainder),
                    releaseSent: nextReleaseSent,
                    negationPoisoned: nextNegationPoisoned
                )
            }
            if nextReleaseSent {
                return PartialOutcome(
                    kind: .releaseHandled(release: rel.release, remainder: rel.remainder),
                    releaseSent: nextReleaseSent,
                    negationPoisoned: nextNegationPoisoned
                )
            }
        } else if !nextReleaseSent && SpeechBargeIn.containsReleaseNegation(text) {
            nextNegationPoisoned = true
        }

        return PartialOutcome(kind: .none, releaseSent: nextReleaseSent, negationPoisoned: nextNegationPoisoned)
    }

    // MARK: - Full Priority Chain (Final Transcript)

    static func evaluateFinal(
        text rawText: String,
        releaseSent: Bool,
        negationPoisoned: Bool,
        hasPendingReviewCard: Bool,
        hasVisibleReply: Bool,
        hasRecentReply: Bool,
        hasPriorReplyStep: Bool,
        canHandleAssistantSurface: ((AssistantSurface) -> Bool)?,
        answersDesktopChoice: ((ReplyControl) -> Bool)?,
        onRelease: ((String, Bool) -> Bool)?,
        options: FinalOptions = FinalOptions()
    ) -> (outcome: FinalOutcome, releaseSent: Bool, negationPoisoned: Bool) {
        var currentText = rawText.trimmed
        guard !currentText.isEmpty else {
            return (.ignored(utterance: "", reason: "empty"), releaseSent, negationPoisoned)
        }

        var nextReleaseSent = releaseSent
        var nextNegationPoisoned = negationPoisoned

        // Priority 0: Hard Stop (including ReviewCard verbal cancel) & Semantic Mouse Release
        if SpeechBargeIn.isStop(currentText, partial: false)
            || SpeechBargeIn.splitStop(currentText, partial: false) != nil {
            return (.hardStop(phrase: currentText), nextReleaseSent, nextNegationPoisoned)
        }
        if hasPendingReviewCard && isReviewCardCancelPhrase(currentText, final: true) {
            return (.hardStop(phrase: currentText), nextReleaseSent, nextNegationPoisoned)
        }

        if let rel = SpeechBargeIn.splitRelease(currentText, partial: false) {
            let remainderIsStop = !rel.remainder.isEmpty && (
                SpeechBargeIn.isStop(rel.remainder, partial: false)
                || SpeechBargeIn.splitStop(rel.remainder, partial: false) != nil
            )
            if !rel.remainder.isEmpty && !remainderIsStop && SpeechBargeIn.containsReleaseNegation(rel.remainder) {
                nextNegationPoisoned = true
            }
            if !nextReleaseSent, !nextNegationPoisoned, onRelease?(rel.release, false) == true {
                nextReleaseSent = true
            }
            if remainderIsStop {
                return (.hardStop(phrase: rel.remainder), nextReleaseSent, nextNegationPoisoned)
            }
            if nextReleaseSent {
                if rel.remainder.isEmpty {
                    return (.localReleaseOnly(release: rel.release), nextReleaseSent, nextNegationPoisoned)
                }
                currentText = rel.remainder
            }
        } else if !nextReleaseSent && SpeechBargeIn.containsReleaseNegation(currentText) {
            nextNegationPoisoned = true
        }

        // Priority 1: Orphan Bubble Firewall + ReplyControl.local + conversational AssistantSurface
        if options.enableBubbleAndSurfaceIntercept {
            // 1a. Explicit persistent tone preference (e.g. "以后都用自动配色") works with or without visible bubble.
            if let persistent = parsePersistentTonePreference(currentText) {
                let ctrl = ReplyControl(
                    action: persistent.action,
                    position: persistent.hasExplicitAssistantNoun ? .current : nil,
                    persistsPreference: true
                )
                if answersDesktopChoice?(ctrl) != true {
                    return (
                        .localReplyControl(
                            control: ctrl,
                            utterance: currentText,
                            isOrphanAbsorbed: !hasVisibleReply,
                            persistentTone: persistent.tone
                        ),
                        nextReleaseSent,
                        nextNegationPoisoned
                    )
                }
            }

            // 1b vs 1c: Strictly gate standard `ReplyControl.local` / `matchImplicitSelfBubbleControl`
            // inside the `else` branch so when `hasVisibleReply == false`, bare desktop phrases like
            // "放大一点", "放到左上角", "移到左边", "居中", "换成蓝色" are NEVER swallowed as orphan bubbles!
            if options.hasExplicitVisibleReplyContext && !hasVisibleReply {
                if let orphan = matchOrphanBubbleControl(currentText) {
                    let blockedByDesktopChoice = orphan.control.map { answersDesktopChoice?($0) == true } ?? false
                    if !blockedByDesktopChoice {
                        return (
                            .localReplyControl(
                                control: orphan.control,
                                utterance: currentText,
                                isOrphanAbsorbed: true,
                                persistentTone: orphan.persistentTone
                            ),
                            nextReleaseSent,
                            nextNegationPoisoned
                        )
                    }
                }
            } else {
                // 1c. Standard local ReplyControl (with answersDesktopChoice exemption)
                if let control = ReplyControl.local(
                    currentText,
                    hasRecentReply: hasRecentReply,
                    hasPriorStep: hasPriorReplyStep,
                    hasVisibleReply: hasVisibleReply
                ) {
                    if answersDesktopChoice?(control) != true {
                        let persistedTone: ReplyTone? = control.persistsPreference ? toneForAction(control.action) : nil
                        return (
                            .localReplyControl(
                                control: control,
                                utterance: currentText,
                                isOrphanAbsorbed: !hasVisibleReply,
                                persistentTone: persistedTone
                            ),
                            nextReleaseSent,
                            nextNegationPoisoned
                        )
                    }
                } else if let implicitControl = matchImplicitSelfBubbleControl(currentText, hasVisibleReply: hasVisibleReply) {
                    if answersDesktopChoice?(implicitControl) != true {
                        return (
                            .localReplyControl(
                                control: implicitControl,
                                utterance: currentText,
                                isOrphanAbsorbed: !hasVisibleReply,
                                persistentTone: nil
                            ),
                            nextReleaseSent,
                            nextNegationPoisoned
                        )
                    }
                }
            }

            // Conversational & circle requests flow directly to the Live model / visual planner
            // rather than triggering `live.surface` cancellation (`live.error reason=cancel`).
        }

        // Priority 2: Fail-Closed Noise / Mic-Test / Standalone Filler / Pure Exclamation / Ambient Filter
        if options.filterNoiseAndMicTest,
           let ignoreReason = noiseIgnoreReason(
               for: currentText,
               filterStandaloneFiller: options.filterStandaloneFiller
           ) {
            return (.ignored(utterance: currentText, reason: ignoreReason), nextReleaseSent, nextNegationPoisoned)
        }

        return (.passThrough(utterance: currentText), nextReleaseSent, nextNegationPoisoned)
    }

    // MARK: - ReviewCard Verbal Cancel Classifier

    private static let reviewCardCancelExactFinal: Set<String> = [
        "不要", "拒绝", "不同意", "不批准", "不执行", "别执行", "别点它", "取消", "停", "算了",
        "不行", "先不要", "不要点", "不要发", "不要删", "别删", "不要确认", "别确认",
        "no", "deny", "reject", "abort"
    ]
    private static let reviewCardCancelLive: Set<String> = [
        "不要执行", "取消操作", "取消确认", "拒绝执行", "不同意执行", "不批准", "别执行",
        "不要确认", "别确认", "不要点", "不要发", "不要删", "别删"
    ]

    static func isReviewCardCancelPhrase(_ raw: String, final: Bool) -> Bool {
        let edges = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。！？!?；;\n….~～"))
        let cleaned = SpokenPrefix.stripLeadingFillers(raw).trimmingCharacters(in: edges)
        guard !cleaned.isEmpty else { return false }

        func matchesCandidate(_ candidate: String) -> Bool {
            var norm = String(candidate.filter { !$0.isWhitespace })
                .trimmingCharacters(in: edges)
                .lowercased()
            guard !norm.isEmpty, norm.count <= 16 else { return false }
            while true {
                if reviewCardCancelLive.contains(norm) { return true }
                if final && reviewCardCancelExactFinal.contains(norm) { return true }
                guard norm.count > 1, let last = norm.last, "吧呀啊嘛呢哦了".contains(last) else {
                    return false
                }
                norm.removeLast()
            }
        }

        if matchesCandidate(cleaned) { return true }
        let clauses = cleaned.split(whereSeparator: { "，,。！？!?；;\n".contains($0) })
            .map { String($0).trimmingCharacters(in: edges) }
            .filter { !$0.isEmpty }
        if let leading = clauses.first, matchesCandidate(leading) {
            return true
        }
        return false
    }

    // MARK: - Priority 1 Helpers: Persistent Tone & Orphan Bubble Firewall

    private static let desktopObjectExclusionNouns = [
        "窗口", "页面", "网页", "浏览器", "应用", "软件", "标签页", "标签",
        "文件", "文件夹", "桌面", "图标", "按钮", "鼠标", "光标", "视频", "播放器", "输入框", "文本框"
    ]

    private static let orphanBarePalettePhrases: Set<String> = [
        "气泡字幕配色", "气泡配色", "字幕配色", "弹幕配色", "回复气泡配色",
        "自动配色", "自动颜色", "自动变色", "恢复自动配色", "恢复自动颜色",
        "恢复默认配色", "恢复默认颜色", "默认配色", "默认颜色", "恢复配色"
    ]

    private static let implicitSelfBubbleLeads = [
        "我想要的是让你", "我想要的是叫你", "我想说的是让你",
        "我是想让你", "我是说让你", "我是叫你", "我是让你",
        "我想要你", "我想让你", "我要让你", "我叫你", "我让你"
    ]

    private static func toneForAction(_ action: ReplyControl.Action?) -> ReplyTone? {
        switch action {
        case .white: return .white
        case .black: return .black
        case .blue: return .blue
        case .automatic, .resetTone: return .automatic
        default: return nil
        }
    }

    private static func isBlockedByDictationOrExternalObject(_ raw: String, hasVisibleReply: Bool) -> Bool {
        if raw.count > 96 { return true }
        let cleaned = SpokenPrefix.stripLeadingFillers(raw).trimmed
        guard !cleaned.isEmpty else { return true }
        if cleaned.contains(where: { "“”「」『』《》\"".contains($0) }) { return true }
        if SpeechSteering.beginsDialogInput(cleaned) { return true }
        if ReplyControl.isDictationOrDesktopVerb(cleaned) && !ReplyControl.isStrictNamedBubbleDelete(cleaned, hasVisibleReply: hasVisibleReply) {
            return true
        }
        if ReplyControl.hasSequentialDesktopOrDisposalAction(cleaned) {
            return true
        }
        if ReplyControl.mentionsExternalWindowModal(cleaned, hasVisibleReply: hasVisibleReply) {
            return true
        }
        if ReplyControl.isExplicitNegation(cleaned)
            || ReplyControl.isStateVerificationQuestion(cleaned)
            || ReplyControl.isAppearanceOrWhyQuestion(cleaned) {
            return true
        }
        return false
    }

    /// Parses explicit persistent bubble tone preferences (e.g. "以后都用自动配色", "以后气泡都用黑色").
    /// Aligned with `ReplyControl.parsePersistentTone`: requires an explicit assistant surface noun
    /// whenever the tone is NOT `.automatic`, preserves `persistsPreference: true`, and sets
    /// `position: hasExplicitAssistantNoun ? .current : nil` so `answersDesktopChoice` works cleanly.
    private static let persistentToneGateTokens = [
        "以后", "一直", "默认", "自动配色", "总是", "永远", "永久", "长期", "始终"
    ]
    private static let spatialNudgeGateChars: Set<Character> = Set("往向靠挪移左右上下中角边")

    static func parsePersistentTonePreference(_ raw: String) -> (tone: ReplyTone, action: ReplyControl.Action, hasExplicitAssistantNoun: Bool)? {
        guard raw.count <= 96,
              persistentToneGateTokens.contains(where: raw.contains) else {
            return nil
        }
        guard !isBlockedByDictationOrExternalObject(raw, hasVisibleReply: false) else { return nil }
        let edges = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。！？!?；;….~～"))
        var s = String(SpokenPrefix.stripLeadingFillers(raw).filter { !$0.isWhitespace }).trimmingCharacters(in: edges)
        guard !s.isEmpty, s.count <= 40 else { return nil }
        let hasExplicitAssistantNoun = ReplyControl.assistantNouns.contains(where: s.contains) || s.contains("回复")
        if !hasExplicitAssistantNoun && desktopObjectExclusionNouns.contains(where: s.contains) { return nil }

        let leadStrips = ["请问", "请你", "麻烦你", "帮我", "给我", "请", "麻烦", "你", "把", "将", "让"]
        for _ in 0..<4 {
            if let polite = leadStrips.first(where: { s.hasPrefix($0) }) {
                s.removeFirst(polite.count)
            } else {
                break
            }
        }
        if let leadNoun = ReplyControl.assistantNouns.first(where: { s.hasPrefix($0) }) {
            s.removeFirst(leadNoun.count)
            if s.hasPrefix("的") { s.removeFirst() }
            if s.hasPrefix("颜色") || s.hasPrefix("配色") { s.removeFirst(2) }
        }
        let persistentLeads = [
            "以后气泡都用", "以后字幕都用", "以后弹幕都用", "以后回复都用",
            "以后一直都用", "以后一直用", "以后默认用", "以后全部用", "以后全用", "以后统一用",
            "以后都用", "以后都换成", "以后都改成", "以后都设为", "以后就用",
            "以后用", "以后换成", "以后改成", "以后设为",
            "一直都用", "一直用", "总是用", "永远用", "永久用", "长期用", "始终用",
            "默认一直用", "默认都用", "默认就用", "默认用", "默认使用", "默认设为", "设为默认",
            "把气泡默认设为", "把字幕默认设为", "保持自动配色"
        ]
        guard let lead = persistentLeads.first(where: { s.hasPrefix($0) }) else { return nil }
        if lead == "保持自动配色" {
            let tail = String(s.dropFirst(lead.count)).trimmingCharacters(in: CharacterSet(charactersIn: "吧呀啊嘛呢哦了"))
            return tail.isEmpty ? (.automatic, .automatic, hasExplicitAssistantNoun) : nil
        }
        s.removeFirst(lead.count)
        while let last = s.last, "吧呀啊嘛呢哦了".contains(last), s.count > 1 {
            s.removeLast()
        }
        let parsed: (ReplyTone, ReplyControl.Action)?
        switch s {
        case "自动配色", "自动颜色", "自动模式", "自动变色", "自动", "默认配色", "默认颜色":
            parsed = (.automatic, .automatic)
        case "白色", "白底", "白色气泡", "白色字幕":
            parsed = (.white, .white)
        case "黑色", "黑底", "黑色气泡", "黑色字幕":
            parsed = (.black, .black)
        case "蓝色", "蓝底", "蓝色气泡", "蓝色字幕":
            parsed = (.blue, .blue)
        default:
            parsed = nil
        }
        guard let (tone, action) = parsed else { return nil }
        if tone != .automatic && !hasExplicitAssistantNoun {
            return nil
        }
        return (tone, action, hasExplicitAssistantNoun)
    }

    /// Mirrors `ReplyControl` handling for subjectless self-address nudges such as
    /// `"我想要的是让你往左边一点"` and `"气泡字幕配色"` when no desktop object is referenced.
    /// Constrained to require either explicit reflexive `"把自己"`/`"自己"` OR a bare objectless
    /// directional bubble nudge, and forbids `.dismiss` without explicit reflexive self-reference.
    static func matchImplicitSelfBubbleControl(_ raw: String, hasVisibleReply: Bool) -> ReplyControl? {
        guard raw.count <= 96,
              (raw.contains("我") || raw.contains("色")) else {
            return nil
        }
        guard !isBlockedByDictationOrExternalObject(raw, hasVisibleReply: hasVisibleReply) else { return nil }
        let edges = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。！？!?；;….~～"))
        let compact = String(SpokenPrefix.stripLeadingFillers(raw).filter { !$0.isWhitespace }).trimmingCharacters(in: edges)
        guard !compact.isEmpty, compact.count <= 40 else { return nil }
        if desktopObjectExclusionNouns.contains(where: compact.contains) { return nil }

        // "气泡字幕配色" / "恢复自动配色" etc.
        var paletteBody = compact
        for prefix in ["请你", "请", "帮我", "给我", "把", "用", "换成", "改成", "调成", "恢复成", "恢复"] where paletteBody.hasPrefix(prefix) {
            paletteBody.removeFirst(prefix.count)
        }
        while let last = paletteBody.last, "吧呀啊嘛呢哦了".contains(last), paletteBody.count > 1 {
            paletteBody.removeLast()
        }
        if orphanBarePalettePhrases.contains(paletteBody) {
            if paletteBody.contains("自动") || paletteBody.contains("默认") || paletteBody.hasPrefix("恢复") {
                return ReplyControl(action: .automatic, position: .current)
            }
            return nil
        }

        // "我想要的是让你往左边一点" (without explicit word "气泡")
        guard let lead = implicitSelfBubbleLeads.first(where: { compact.hasPrefix($0) }) else { return nil }
        var tail = String(compact.dropFirst(lead.count))
        var hasSelfRef = false
        for selfRef in ["把自己", "自己"] where tail.hasPrefix(selfRef) {
            tail.removeFirst(selfRef.count)
            hasSelfRef = true
            break
        }
        guard !tail.isEmpty else { return nil }
        guard hasSelfRef || ReplyControl.isBareObjectlessDirectionalBubbleNudge(tail) else {
            return nil
        }
        guard let parsed = ReplyControl.local("把气泡" + tail, hasRecentReply: true, hasPriorStep: true, hasVisibleReply: true) else {
            return nil
        }
        if parsed.action == .dismiss && !hasSelfRef {
            return nil
        }
        return parsed
    }

    /// Orphan bubble firewall invoked strictly when `hasVisibleReply == false`:
    /// absorbs named bubble commands, bare palette phrases (`"气泡字幕配色"`, `"自动配色"`,
    /// `"以后都用自动配色"`), implicit self-address nudges (`"我想要的是让你往左边一点"`),
    /// and bare objectless directional nudges (`"往右下角"`), while NEVER touching
    /// dictation (`"输入..."`) or desktop window commands (`"把窗口放到左边"`).
    static func matchOrphanBubbleControl(_ raw: String) -> (control: ReplyControl?, persistentTone: ReplyTone?)? {
        guard raw.count <= 96 else { return nil }
        let mayMatchOrphan = raw.contains("色")
            || raw.contains("我")
            || raw.contains(where: { spatialNudgeGateChars.contains($0) })
            || ReplyControl.assistantNouns.contains(where: raw.contains)
            || persistentToneGateTokens.contains(where: raw.contains)
        guard mayMatchOrphan else { return nil }
        guard !isBlockedByDictationOrExternalObject(raw, hasVisibleReply: false) else { return nil }
        let cleaned = SpokenPrefix.stripLeadingFillers(raw).trimmed
        guard !cleaned.isEmpty, cleaned.count <= 48 else { return nil }

        if let persistent = parsePersistentTonePreference(cleaned) {
            return (
                ReplyControl(
                    action: persistent.action,
                    position: persistent.hasExplicitAssistantNoun ? .current : nil,
                    persistsPreference: true
                ),
                persistent.tone
            )
        }

        let edges = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。！？!?；;….~～"))
        let compact = String(cleaned.filter { !$0.isWhitespace }).trimmingCharacters(in: edges)
        if desktopObjectExclusionNouns.contains(where: compact.contains) && !ReplyControl.hasNamedBubbleSubject(cleaned) {
            return nil
        }

        // 1. Bare / named bubble palette phrases ("气泡字幕配色", "自动配色", "恢复自动配色")
        var paletteBody = compact
        for prefix in ["请你", "请", "帮我", "给我", "把", "用", "换成", "改成", "调成", "恢复成", "恢复"] where paletteBody.hasPrefix(prefix) {
            paletteBody.removeFirst(prefix.count)
        }
        while let last = paletteBody.last, "吧呀啊嘛呢哦了".contains(last), paletteBody.count > 1 {
            paletteBody.removeLast()
        }
        if orphanBarePalettePhrases.contains(paletteBody) {
            let isExplicitAuto = paletteBody.contains("自动") || paletteBody.contains("默认") || paletteBody.hasPrefix("恢复")
            let hasExplicitNoun = ReplyControl.assistantNouns.contains(where: compact.contains)
            let ctrl: ReplyControl? = isExplicitAuto ? ReplyControl(action: .automatic, position: hasExplicitNoun ? .current : nil) : nil
            return (ctrl, nil)
        }

        // 2. Named bubble commands or references (e.g. "把气泡往左边一点", "把第一个气泡给删了", "关闭气泡")
        if ReplyControl.hasNamedBubbleSubject(cleaned) {
            if let parsed = ReplyControl.local(cleaned, hasRecentReply: true, hasPriorStep: true, hasVisibleReply: true) {
                return (parsed, nil)
            }
            if ReplyControl.isLikelyAssistantControl(cleaned)
                || ReplyControl.needsClarification(cleaned)
                || ReplyControl.isReference(cleaned) {
                return (nil, nil)
            }
        }

        // 3. Implicit self-address bubble control without "气泡" ("我想要的是让你往左边一点")
        if let implicit = matchImplicitSelfBubbleControl(cleaned, hasVisibleReply: false) {
            return (implicit, nil)
        }

        // 4. Bare objectless directional bubble nudge ("往右下角", "再往左边挪一点")
        if ReplyControl.isBareObjectlessDirectionalBubbleNudge(cleaned) {
            let parsed = ReplyControl.local(cleaned, hasRecentReply: true, hasPriorStep: true, hasVisibleReply: true)
            return (parsed, nil)
        }

        return nil
    }

    // MARK: - Priority 2: Fail-Closed Noise / Mic-Test / Filler / Exclamation / Ambient Filter

    static func noiseIgnoreReason(for text: String, filterStandaloneFiller: Bool = true) -> String? {
        let clean = text.trimmed
        guard !clean.isEmpty else { return "empty" }
        if filterStandaloneFiller && SpeechCommands.isStandaloneFiller(clean) {
            return "standalone_filler"
        }
        if SpeechCommands.isMicTestUtterance(clean) { return "mic_test" }
        if SpeechCommands.isPureExclamation(clean) { return "pure_exclamation" }
        if SpeechCommands.containsAmbientMarker(clean) { return "ambient_marker" }
        return nil
    }

    // MARK: - Intent Helpers

    /// Always `false` after removing regex target-restraint gating.
    static func isRestrainedTargetIntent(_ raw: String) -> Bool {
        false
    }

    /// Always `false` after removing regex annotation intent gating.
    static func isAnnotateAfterwardIntent(_ raw: String) -> Bool {
        false
    }

    /// Maps an OpenAI Live resolved dispatch into the unified `CanonicalUserIntent`.
    static func canonicalIntentForOpenAIDispatch(utterance: String) -> CanonicalUserIntent {
        .actOrHybrid
    }

    /// Maps a Bailian `LiveRequest` into a normalized `UnifiedLiveTurnOutcome`.
    static func unifiedOutcome(
        for request: LiveRequest,
        sequence: UInt64,
        provenance: IntentProvenance,
        timedOutFallback: Bool = false
    ) -> UnifiedLiveTurnOutcome {
        let decision = request.decision
        let utterance = request.utterance
        switch decision.kind {
        case .ignore:
            return UnifiedLiveTurnOutcome(
                id: request.id,
                epoch: request.epoch,
                sequence: sequence,
                utterance: utterance,
                intent: .ignore,
                anchor: request.anchor,
                delegationID: request.callID,
                timedOutFallback: timedOutFallback,
                payload: nil,
                provenance: provenance,
                reason: decision.text.trimmed.isEmpty ? "ignore_ambient" : decision.text.trimmed,
                liveRequest: request
            )

        case .answer, .ask, .status:
            return UnifiedLiveTurnOutcome(
                id: request.id,
                epoch: request.epoch,
                sequence: sequence,
                utterance: utterance,
                intent: .explainOrChat,
                anchor: request.anchor,
                delegationID: request.callID,
                timedOutFallback: timedOutFallback,
                payload: nil,
                provenance: provenance,
                replyText: decision.text,
                liveRequest: request
            )

        case .cancel, .pause:
            return UnifiedLiveTurnOutcome(
                id: request.id,
                epoch: request.epoch,
                sequence: sequence,
                utterance: utterance,
                intent: .ignore,
                anchor: request.anchor,
                delegationID: request.callID,
                timedOutFallback: timedOutFallback,
                payload: nil,
                provenance: provenance,
                reason: decision.kind.rawValue,
                liveRequest: request
            )

        case .delegate, .steer, .resume, .click, .perform, .finish, .observe:
            let intent: CanonicalUserIntent = .actOrHybrid
            let mode: CanonicalExecutionMode = (decision.strategy == .parallel || decision.detail != nil)
                ? .deepThink
                : .directFast
            let payload = ActIntentPayload(
                goal: request.executionGoal,
                mode: mode,
                restrainedTarget: isRestrainedTargetIntent(utterance),
                annotateAfterward: isAnnotateAfterwardIntent(utterance),
                relation: decision.relation,
                site: decision.site,
                query: decision.query,
                scope: decision.scope,
                detail: decision.detail,
                proposedCloseChord: decision.proposedCloseChord,
                needsIntentReview: decision.needsIntentReview,
                directProposal: decision.proposedTap ?? decision.operation
            )
            return UnifiedLiveTurnOutcome(
                id: request.id,
                epoch: request.epoch,
                sequence: sequence,
                utterance: utterance,
                intent: intent,
                anchor: request.anchor,
                delegationID: request.callID,
                timedOutFallback: timedOutFallback,
                payload: payload,
                provenance: provenance,
                liveRequest: request
            )
        }
    }
}

// MARK: - Isolated Confirm-Capsule Voice Evaluator

/// Voice outcome for an active countdown capsule. Strictly isolated from
/// `ReviewCard` verbal-confirm blocking so `reviewCardVerbalConfirmBlocked`
/// semantics remain 100% unchanged.
enum ConfirmCapsuleVoiceAction: Equatable, Sendable {
    case confirm
    case cancel
    case steer(String)
    case ignore
}

/// Evaluates partial and final transcripts against an active countdown capsule
/// under 6 guardrails:
/// 1. Partials (`isFinal == false`) may ONLY trigger `.cancel`, never `.confirm`.
/// 2. Negation/question tokens or poisoned negation state forbid `.confirm`.
/// 3. Closed whole-clause confirm whitelist with action-verb consistency.
/// 4. 180ms causal onset fence blocks pre-visual-reaction `.confirm`.
/// 5. 650ms speaker echo quarantine blocks assistant-echo `.confirm` (non-headphones).
/// 6. Substantive non-confirm/non-cancel/non-filler final utterances return `.steer`.
struct ConfirmCapsuleVoiceEvaluator {
    static let causalOnsetFenceNs: UInt64 = 180_000_000
    static let speakerEchoQuarantineMs: Double = 650.0

    private static let edges = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "，,。！？!?；;….~～"))
    private static let confirmEdges = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "，,。！!；;….~～"))

    private static let cancelLiveExact: Set<String> = [
        "不要执行", "取消操作", "取消确认", "拒绝执行", "不同意执行", "不批准", "别执行",
        "不要确认", "别确认", "不要点", "不要发", "别发", "不要删", "别删", "不发了", "别发了",
        "不要提交", "别提交", "不提交了", "不要发布", "别发布", "不发布了",
        "不要批准", "不删了", "先别发", "先别点", "先别删", "先别提交", "先取消",
        "先别点发送", "别点发送", "不要点发送",
        "先别点提交", "别点提交", "不要点提交",
        "先别点发布", "别点发布", "不要点发布",
        "先别点删除", "别点删除", "不要点删除",
        "先别点批准", "别点批准", "不要点批准",
        "wait", "hold on", "stop", "cancel", "abort"
    ]

    private static let cancelFinalExact: Set<String> = [
        "不要", "拒绝", "不同意", "不批准", "不执行", "别执行", "别点它", "取消", "停", "算了",
        "不行", "先不要", "不要点", "不要发", "不要删", "别删",
        "no", "deny", "reject", "abort"
    ]

    private static let vetoCJK: [String] = [
        "不", "别", "勿", "没", "等", "慢", "停", "算了", "取消", "错", "改",
        "吗", "呢", "？", "?", "为什么", "怎么"
    ]

    private static let vetoASCII: [String] = [
        "no", "not", "don't", "dont", "wait", "stop", "cancel"
    ]

    private static let leadingFillers: [String] = ["那个", "这个", "嗯", "呃", "啊"]

    /// Whole-clause confirm phrases mapped to an optional required capsule verb.
    /// `nil` means verb-agnostic (matches any active capsule verb).
    private static let confirmPhrases: [String: String?] = [
        // Verb-agnostic
        "确认": nil,
        "确定": nil,
        "确认执行": nil,
        "立即执行": nil,
        "点吧": nil,
        "好的": nil,
        "可以": nil,
        "行": nil,
        "confirm": nil,
        "yes": nil,
        // Send
        "确认发送": "发送",
        "立即发送": "发送",
        "可以发送": "发送",
        "发送": "发送",
        "发吧": "发送",
        "send": "发送",
        "confirm send": "发送",
        // Submit
        "确认提交": "提交",
        "立即提交": "提交",
        "可以提交": "提交",
        "提交": "提交",
        "submit": "提交",
        "confirm submit": "提交",
        // Publish
        "确认发布": "发布",
        "立即发布": "发布",
        "可以发布": "发布",
        "发布": "发布",
        "publish": "发布",
        "confirm publish": "发布",
        // Delete
        "确认删除": "删除",
        "立即删除": "删除",
        "可以删除": "删除",
        "删除": "删除",
        "delete": "删除",
        "confirm delete": "删除",
        // Approve
        "确认批准": "批准",
        "立即批准": "批准",
        "可以批准": "批准",
        "批准": "批准",
        "approve": "批准",
        "confirm approve": "批准"
    ]

    static func evaluate(
        utterance raw: String,
        isFinal: Bool,
        capsuleVerb: String,
        capsulePresentedTicks: UInt64,
        speechStartedTicks: UInt64,
        isHeadphoneOutput: Bool,
        msSinceAssistantAudio: Double,
        hasRecentNegation: Bool = false,
        negationPoisoned: Bool = false
    ) -> ConfirmCapsuleVoiceAction {
        let trimmed = raw.trimmed
        guard !trimmed.isEmpty else { return .ignore }

        // 0ms cancel runs on both partial and final transcripts and bypasses onset/echo fences.
        if isCancelPhrase(trimmed, isFinal: isFinal) {
            return .cancel
        }

        // Guardrail 1: Partials may NEVER confirm or prematurely steer.
        guard isFinal else {
            return .ignore
        }

        // Ignore empty-after-punctuation, standalone fillers, exclamations, mic-test, and ambient markers.
        let strippedPunct = trimmed.trimmingCharacters(in: edges)
        guard !strippedPunct.isEmpty else { return .ignore }
        if SpeechCommands.isStandaloneFiller(trimmed)
            || SpeechCommands.isPureExclamation(trimmed)
            || SpeechCommands.isMicTestUtterance(trimmed)
            || SpeechCommands.containsAmbientMarker(trimmed) {
            return .ignore
        }

        let lower = trimmed
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "‘", with: "'")
            .lowercased()
        let hasTextVeto = containsVeto(lower)
        let confirmVetoed = hasTextVeto || hasRecentNegation || negationPoisoned

        if let match = matchWholeClauseConfirm(trimmed) {
            // Guardrail 2: Negation / question / poisoned negation forbids confirm.
            if confirmVetoed {
                return hasTextVeto ? .steer(trimmed) : .ignore
            }
            // Guardrail 4: Causal onset fence (180ms after capsule reveal).
            let withinOnsetFence: Bool
            if capsulePresentedTicks > UInt64.max - causalOnsetFenceNs {
                withinOnsetFence = true
            } else {
                withinOnsetFence = speechStartedTicks < capsulePresentedTicks + causalOnsetFenceNs
            }
            if withinOnsetFence {
                return .ignore
            }
            // Guardrail 5: Speaker echo quarantine (650ms for non-headphones; permits +.infinity when no TTS played).
            if !isHeadphoneOutput && !(msSinceAssistantAudio >= speakerEchoQuarantineMs) {
                return .ignore
            }
            // Guardrail 3: Action-verb consistency check.
            let targetVerb = capsuleVerb.trimmed
            if let requiredVerb = match.requiredVerb, requiredVerb != targetVerb {
                return .steer(trimmed)
            }
            return .confirm
        }

        // Guardrail 6: Substantive final utterances steer (cancel capsule in 1 frame and route to session).
        return .steer(trimmed)
    }

    private static func isCancelPhrase(_ raw: String, isFinal: Bool) -> Bool {
        if SpeechBargeIn.isStop(raw, partial: !isFinal)
            || SpeechBargeIn.splitStop(raw, partial: !isFinal) != nil {
            return true
        }
        let strippedVocal = SpokenPrefix.stripLeadingFillers(raw)
        let cleaned = stripOneLeadingFiller(strippedVocal).trimmingCharacters(in: edges)
        guard !cleaned.isEmpty else { return false }
        if SpeechBargeIn.isStop(cleaned, partial: !isFinal)
            || SpeechBargeIn.splitStop(cleaned, partial: !isFinal) != nil {
            return true
        }

        func matchesCandidate(_ candidate: String) -> Bool {
            var norm = candidate
                .replacingOccurrences(of: "’", with: "'")
                .replacingOccurrences(of: "‘", with: "'")
                .trimmingCharacters(in: edges)
                .lowercased()
            if !norm.contains(" ") {
                norm = String(norm.filter { !$0.isWhitespace })
            }
            guard !norm.isEmpty, norm.count <= 20 else { return false }
            while true {
                if cancelLiveExact.contains(norm) { return true }
                if isFinal && cancelFinalExact.contains(norm) { return true }
                let compact = String(norm.filter { !$0.isWhitespace })
                if cancelLiveExact.contains(compact) { return true }
                if isFinal && cancelFinalExact.contains(compact) { return true }
                guard norm.count > 1, let last = norm.last, "吧呀啊嘛呢哦了".contains(last) else {
                    return false
                }
                norm.removeLast()
            }
        }

        if matchesCandidate(cleaned) { return true }
        let clauses = cleaned.split(whereSeparator: { "，,。！？!?；;\n".contains($0) })
            .map { String($0).trimmingCharacters(in: edges) }
            .filter { !$0.isEmpty }
        if let leading = clauses.first, matchesCandidate(leading) {
            return true
        }
        return false
    }

    private static func matchWholeClauseConfirm(_ raw: String) -> (requiredVerb: String?, matched: Bool)? {
        if raw.contains("？") || raw.contains("?") || raw.contains("吗") || raw.contains("呢") {
            return nil
        }
        var candidate = stripOneLeadingFiller(raw).trimmingCharacters(in: confirmEdges)
        guard !candidate.isEmpty, candidate.count <= 24 else { return nil }
        let lowered = candidate
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "‘", with: "'")
            .lowercased()

        // Collapse whitespace only for CJK clauses; collapse runs to single space for ASCII phrases.
        let isASCIIOnly = lowered.unicodeScalars.allSatisfy { $0.isASCII }
        if isASCIIOnly {
            let parts = lowered.split(whereSeparator: { $0.isWhitespace })
            candidate = parts.joined(separator: " ")
        } else {
            candidate = String(lowered.filter { !$0.isWhitespace })
        }

        if let requiredVerb = confirmPhrases[candidate] {
            return (requiredVerb, true)
        }
        // Allow stripping trailing soft particle (never questions or bare "发吧" -> "发").
        if candidate.count > 1, let last = candidate.last, "吧啊呀哦啦".contains(last) {
            let trimmedParticle = String(candidate.dropLast())
            if trimmedParticle.count >= 2, let requiredVerb = confirmPhrases[trimmedParticle] {
                return (requiredVerb, true)
            }
        }
        return nil
    }

    private static func stripOneLeadingFiller(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for filler in leadingFillers where trimmed.hasPrefix(filler) {
            let rest = trimmed.dropFirst(filler.count)
            guard let first = rest.first else { continue }
            if "，,、。；; \t".contains(first) {
                return String(rest).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,、。；;")))
            }
        }
        return trimmed
    }

    private static func containsVeto(_ lower: String) -> Bool {
        if vetoCJK.contains(where: lower.contains) {
            return true
        }
        for token in vetoASCII {
            var searchStart = lower.startIndex
            while searchStart < lower.endIndex,
                  let range = lower.range(of: token, range: searchStart..<lower.endIndex) {
                let leftOK = range.lowerBound == lower.startIndex || !isASCIIAlphaNum(lower[lower.index(before: range.lowerBound)])
                let rightOK = range.upperBound == lower.endIndex || !isASCIIAlphaNum(lower[range.upperBound])
                if leftOK && rightOK {
                    return true
                }
                searchStart = range.upperBound
            }
        }
        return false
    }

    private static func isASCIIAlphaNum(_ ch: Character) -> Bool {
        guard ch.isASCII, let v = ch.asciiValue else { return false }
        return (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
    }
}
