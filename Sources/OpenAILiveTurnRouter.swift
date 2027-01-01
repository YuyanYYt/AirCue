import Foundation

/// Execution lane selected by OpenAI Live Decisions (`how`) or timeout fallback.
enum LiveExecutionMode: String, Codable, Sendable {
    case directFast = "direct_fast"
    case deepThink = "deep_think"
    case chatOnly = "chat_only"
}

/// Structured verdict emitted by OpenAI Live Decisions triggers (`addressed`, `actionable`, `how`).
struct LiveTriggerVerdict: Equatable, Sendable {
    let delegationID: String?
    let addressed: Double?
    let actionable: Double?
    let mode: LiveExecutionMode
    let timedOutFallback: Bool

    init(
        delegationID: String? = nil,
        addressed: Double? = nil,
        actionable: Double? = nil,
        mode: LiveExecutionMode,
        timedOutFallback: Bool = false
    ) {
        self.delegationID = delegationID
        self.addressed = addressed
        self.actionable = actionable
        self.mode = mode
        self.timedOutFallback = timedOutFallback
    }
}

/// Screenshot resolution safety floor for Channel-2 visual grounding.
/// Guarantees `.high1568` whenever precision, safety, density, shallow AX, or site verification matters.
enum ResolutionTier: Equatable, Sendable {
    case fast1024
    case high1568

    var maxLongEdgePixels: Int {
        switch self {
        case .fast1024: return 1024
        case .high1568: return 1568
        }
    }

    private static let highRiskChineseCues = [
        "删除", "删掉", "移到废纸篓", "移至废纸篓", "清空", "卸载", "格式化",
        "发送", "发给", "发出去", "发消息", "回复", "提交", "发布",
        "支付", "付款", "转账", "汇款", "下单", "购买", "结算",
        "批准", "授权", "登录", "登陆", "密码", "验证码",
        "终端", "命令行", "执行命令", "运行脚本", "权限"
    ]

    private static let highRiskASCIICues = [
        "delete", "remove", "trash", "uninstall", "format",
        "send", "submit", "publish", "pay", "payment", "purchase", "checkout", "transfer",
        "approve", "authorize", "auth", "login", "sign in", "password", "otp", "2fa",
        "terminal", "shell", "bash", "zsh", "sudo", "chmod", "rm -", "exec"
    ]

    private static let messagingContactChineseCues = [
        "微信", "飞书", "钉钉", "企业微信", "私信", "群聊", "联系人", "好友",
        "发邮件", "邮件", "短信", "聊天", "消息", "转告", "通知"
    ]

    private static let messagingContactASCIICues = [
        "message", "email", "mail", "slack", "wechat", "telegram", "discord",
        "whatsapp", "imessage", "contact", "recipient", "dm"
    ]

    private static let urlSiteChineseCues = [
        "网址", "官网", "链接", "域名", "网站", "核实", "验证来源"
    ]

    private static let urlSiteASCIICues = [
        "http://", "https://", ".com", ".cn", ".org", ".net", ".io", ".gov", ".edu",
        "url", "domain", "website"
    ]

    private static let denseCompareChineseCues = [
        "对比", "比较", "哪个更", "区别", "差异", "表格", "电子表格", "财报",
        "代码", "报错", "日志", "明细", "清单", "小字", "细看", "仔细看", "核对", "参数"
    ]

    private static let denseCompareASCIICues = [
        "compare", "comparison", "diff", "table", "spreadsheet", "excel",
        "code", "stack trace", "fine print", "small text", "verify", "audit"
    ]

    /// Computes `.fast1024` vs `.high1568` safety floor.
    /// ALWAYS returns `.high1568` for:
    /// - `.deepThink`
    /// - high-risk / destructive / send / delete / pay / shell / auth cues
    /// - messaging / contact goals
    /// - shallow AX trees (`axElementCount <= 25`)
    /// - URL / site evidence requirements
    /// - dense / compare workloads
    static func select(
        mode: LiveExecutionMode,
        utterance: String,
        axElementCount: Int? = nil,
        requiresSiteEvidence: Bool = false,
        isHighRiskOrDestructive: Bool = false,
        isMessagingOrContact: Bool = false,
        isDenseOrCompare: Bool = false,
        speedProfile: SpeedProfile = SpeedProfile.current
    ) -> ResolutionTier {
        if speedProfile == .ultraFast && mode != .chatOnly { return .high1568 }
        if mode == .deepThink { return .high1568 }
        if isHighRiskOrDestructive || isMessagingOrContact || requiresSiteEvidence || isDenseOrCompare {
            return .high1568
        }
        if let axElementCount, axElementCount <= 25 {
            return .high1568
        }

        let clean = utterance.trimmed
        guard !clean.isEmpty else { return .fast1024 }
        let lower = clean.lowercased()

        if highRiskChineseCues.contains(where: clean.contains) ||
            containsASCIIKeyword(lower, keywords: highRiskASCIICues) {
            return .high1568
        }
        if messagingContactChineseCues.contains(where: clean.contains) ||
            containsASCIIKeyword(lower, keywords: messagingContactASCIICues) {
            return .high1568
        }
        if urlSiteChineseCues.contains(where: clean.contains) ||
            urlSiteASCIICues.contains(where: lower.contains) {
            return .high1568
        }
        if denseCompareChineseCues.contains(where: clean.contains) ||
            containsASCIIKeyword(lower, keywords: denseCompareASCIICues) {
            return .high1568
        }
        return .fast1024
    }

    private static func isASCIIWordChar(_ ch: Character) -> Bool {
        ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_")
    }

    private static func containsASCIIKeyword(_ lower: String, keywords: [String]) -> Bool {
        for kw in keywords {
            var searchStart = lower.startIndex
            while let range = lower[searchStart...].range(of: kw) {
                let startsWithWord = kw.first.map(isASCIIWordChar) ?? false
                let endsWithWord = kw.last.map(isASCIIWordChar) ?? false
                let beforeOK = !startsWithWord || range.lowerBound == lower.startIndex
                    || !isASCIIWordChar(lower[lower.index(before: range.lowerBound)])
                let afterOK = !endsWithWord || range.upperBound == lower.endIndex
                    || !isASCIIWordChar(lower[range.upperBound])
                if beforeOK && afterOK {
                    return true
                }
                searchStart = range.upperBound
            }
        }
        return false
    }
}

/// Decoupled single-winner turn router for OpenAI Live v1 (`gpt-live-*`) events.
/// Enforces local-first priority (stop/release -> Track-1 ReplyControl/AssistantSurface ->
/// filler/exclamation/ambient fail-closed), two-tier timeout (`500ms` silent capture warm ->
/// `850ms` CAS fallback), immediate silent delegation ACK, and a bounded 64-entry
/// `(turnEpoch, delegationID)` tombstone preventing any double-dispatch.
@MainActor
final class OpenAILiveTurnRouter {
    struct TimingConfig: Equatable, Sendable {
        var prefetchDelayMs: Int
        var fallbackDelayMs: Int
        var minFallbackDelayMs: Int
        var maxFallbackDelayMs: Int
        var addressedThreshold: Double
        var actionableThreshold: Double
        var tombstoneCapacity: Int

        init(
            prefetchDelayMs: Int? = nil,
            fallbackDelayMs: Int? = nil,
            minFallbackDelayMs: Int? = nil,
            maxFallbackDelayMs: Int? = nil,
            addressedThreshold: Double = 0.6,
            actionableThreshold: Double = 0.6,
            tombstoneCapacity: Int = 64,
            speedProfile: SpeedProfile = SpeedProfile.current
        ) {
            let defaultPrefetch = (speedProfile == .ultraFast) ? 0 : 500
            let defaultFallback = (speedProfile == .ultraFast) ? 220 : 850
            let safePrefetch = max(0, prefetchDelayMs ?? defaultPrefetch)
            let safeFallback = max(1, max(safePrefetch, fallbackDelayMs ?? defaultFallback))
            let defaultMin = min(speedProfile == .ultraFast ? 140 : 750, safeFallback)
            let defaultMax = max(speedProfile == .ultraFast ? 450 : 1800, safeFallback)
            self.prefetchDelayMs = safePrefetch
            self.fallbackDelayMs = safeFallback
            self.minFallbackDelayMs = max(1, min(safeFallback, minFallbackDelayMs ?? defaultMin))
            self.maxFallbackDelayMs = max(safeFallback, maxFallbackDelayMs ?? defaultMax)
            self.addressedThreshold = addressedThreshold
            self.actionableThreshold = actionableThreshold
            self.tombstoneCapacity = max(1, tombstoneCapacity)
        }
    }

    struct TranscriptSegment: Equatable, Sendable {
        let delta: String
        let startMs: Int?
        let endMs: Int?
    }

    struct TurnTombstoneKey: Hashable, Sendable {
        let turnEpoch: Int
        let delegationID: String?
    }

    private enum TurnResolution: Equatable {
        case hardStop
        case localRelease
        case localReplyControl
        case localAssistantSurface
        case ignored
        case chatOnly
        case dispatched(mode: LiveExecutionMode, timedOutFallback: Bool)
    }

    private final class TurnState {
        let epoch: Int
        let anchor = Timeline.Anchor()
        let startedAt = ContinuousClock.now
        var armedAt: ContinuousClock.Instant?
        var itemID: String?
        var inputTranscript = ""
        var inputSegments: [TranscriptSegment] = []
        var outputTranscript = ""
        var delegationID: String?
        var speechStopped = false
        var sawTranscriptDone = false
        var transcriptSettled = false
        var sawSpeechStoppedAfterResolution = false
        var releaseSent = false
        var negationPoisoned = false
        var earlyClauseDispatched = false
        var committedAhead = false
        var prefetched = false
        var confirmCapsuleCeilingArmed = false
        var pendingAddressed: Double?
        var pendingActionable: Double?
        var pendingMode: LiveExecutionMode?
        var resolution: TurnResolution?
        var prefetchTask: Task<Void, Never>?
        var fallbackTask: Task<Void, Never>?

        init(epoch: Int, itemID: String? = nil) {
            self.epoch = epoch
            self.itemID = itemID
        }

        func cancelTimers() {
            prefetchTask?.cancel()
            prefetchTask = nil
            fallbackTask?.cancel()
            fallbackTask = nil
        }
    }

    // MARK: - Callbacks & Context Hooks

    var onSpeechBegan: ((_ epoch: Int, _ anchor: Timeline.Anchor) -> Void)?
    var onSpeechEnded: ((_ epoch: Int) -> Void)?
    var onPrepareCapture: ((_ epoch: Int) -> Void)?
    var onHeard: ((String) -> Void)?
    /// Model-driven mid-speech partial callback (`(turnEpoch, partialTranscript)`), zero regex filtering.
    var onMidSpeechPartial: ((Int, String) -> Void)?
    var onEarlyPartial: ((_ epoch: Int, _ partial: String) -> Void)?
    var onEarlyClause: ((_ epoch: Int, _ clause: String, _ anchor: Timeline.Anchor) -> Void)?
    /// Invoked under `SpeedProfile.ultraFast` when an actionable Decisions trigger verdict arrives before
    /// `transcriptSettled`, promoting an in-flight/staged speculative planner immediately (`commitAhead`).
    /// Return `true` when speculative promotion succeeded for `turnEpoch`.
    var onCommitAhead: ((_ turnEpoch: Int, _ partialUtterance: String, _ mode: LiveExecutionMode, _ delegationID: String?) -> Bool)?
    var onHardStop: ((String) -> Void)?
    /// Returns `true` ONLY when an active held mouse gesture was actually released.
    var onRelease: ((String, Bool) -> Bool)?
    var onLocalReplyControl: ((ReplyControl, String, Int) -> Void)?
    var onOrphanBubbleControlAbsorbed: ((_ control: ReplyControl?, _ utterance: String, _ turnEpoch: Int) -> Void)?
    var onLocalAssistantSurface: ((AssistantSurface, String, Int) -> Void)?
    /// Invoked immediately on `session.delegation.created` so caller sends `session.thinking.append(delegationID, "")`.
    var onSendSilentAck: ((String) -> Void)?
    /// Releases soft `PauseTicket` for `turnEpoch` when the turn is ignored or chat-only.
    var onReleaseSoftPause: ((Int) -> Void)?
    /// Emits conversational-only reply for silent rendering in `ScreenReplies` (zero Channel-2 VLM call).
    var onChatOnlyReply: ((_ utterance: String, _ replyText: String, _ turnEpoch: Int) -> Void)?
    /// Optional streaming updates if output transcript deltas continue after `.chatOnly` resolution.
    var onChatOnlyOutputDelta: ((_ delta: String, _ turnEpoch: Int) -> Void)?
    var onChatOnlyOutputDone: ((_ text: String, _ turnEpoch: Int) -> Void)?
    /// Tier-1 timeout (`500ms`): read-only local capture warm ONLY (zero LLM call, zero UI flash).
    var onSilentLocalPrefetch: ((Int) -> Void)?
    /// Single-winner CAS dispatch to Channel 2.
    var onDispatchToChannel2: ((_ utterance: String, _ mode: LiveExecutionMode, _ delegationID: String?, _ turnEpoch: Int, _ timedOutFallback: Bool) -> Void)?
    var onIgnored: ((_ utterance: String, _ reason: String, _ turnEpoch: Int) -> Void)?
    var onTurnSettled: ((_ turnEpoch: Int) -> Void)?
    var onUnifiedOutcome: ((UnifiedLiveTurnOutcome) -> Void)?

    var hasPendingReviewCard: (() -> Bool)?
    var hasActiveConfirmCapsule: (() -> Bool)?
    var onConfirmCapsuleSpeechBegan: ((UInt64) -> Void)?
    var onConfirmCapsuleSpeechUpdate: ((Bool, Bool) -> Void)?
    var onConfirmCapsuleVoiceInput: ((_ utterance: String, _ isFinal: Bool, _ speechStartedTicks: UInt64, _ negationPoisoned: Bool) -> ConfirmCapsuleVoiceAction?)?
    var hasRecentReply: (() -> Bool)?
    var hasPriorReplyStep: (() -> Bool)?
    var hasVisibleReply: (() -> Bool)?
    var canHandleAssistantSurface: ((AssistantSurface) -> Bool)?
    var answersDesktopChoice: ((ReplyControl) -> Bool)?
    var hasActiveFollowUpContext: (() -> Bool)?
    var hasInstalledAppMatch: ((String) -> Bool)?

    // MARK: - State

    let timing: TimingConfig
    private(set) var currentTurnEpoch: Int = 0
    private(set) var adaptiveFallbackDelayMs: Int
    private var activeTurn: TurnState?
    private var lastChatOnlyEpoch: Int?
    private var lastChatOnlyOutput = ""
    private var lastCommittedAheadEpoch: Int?
    private var cancelledTurnEpoch: Int?
    private var awaitingLateDoneForEpoch: Int?
    private var watermark: MonotonicTurnWatermark

    var tombstoneCount: Int { watermark.count }
    var forgottenEpochFloor: Int { watermark.forgottenEpochFloor }
    var appliedSequence: UInt64 { watermark.appliedSequence }
    var hasActiveTurn: Bool { activeTurn.map { $0.resolution == nil } ?? false }
    var activeTurnAgeSeconds: TimeInterval? {
        guard let turn = activeTurn, turn.resolution == nil else { return nil }
        let elapsed = turn.startedAt.duration(to: ContinuousClock.now)
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000_000.0
    }
    var isSpeechOpen: Bool { activeTurn.map { $0.resolution == nil && !$0.speechStopped } ?? false }
    var currentInputTranscript: String {
        guard let turn = activeTurn, turn.resolution == nil else { return "" }
        return turn.inputTranscript
    }
    var currentInputSegments: [TranscriptSegment] {
        guard let turn = activeTurn, turn.resolution == nil else { return [] }
        return turn.inputSegments
    }
    var currentOutputTranscript: String {
        if let turn = activeTurn, turn.resolution == nil {
            return turn.outputTranscript
        }
        return lastChatOnlyOutput
    }

    init(timing: TimingConfig = TimingConfig()) {
        self.timing = timing
        self.adaptiveFallbackDelayMs = timing.fallbackDelayMs
        self.watermark = MonotonicTurnWatermark(capacity: timing.tombstoneCapacity)
    }

    convenience init(
        prefetchDelayMs: Int? = nil,
        fallbackDelayMs: Int? = nil,
        minFallbackDelayMs: Int? = nil,
        maxFallbackDelayMs: Int? = nil,
        addressedThreshold: Double = 0.6,
        actionableThreshold: Double = 0.6,
        tombstoneCapacity: Int = 64,
        speedProfile: SpeedProfile = SpeedProfile.current
    ) {
        self.init(
            timing: TimingConfig(
                prefetchDelayMs: prefetchDelayMs,
                fallbackDelayMs: fallbackDelayMs,
                minFallbackDelayMs: minFallbackDelayMs,
                maxFallbackDelayMs: maxFallbackDelayMs,
                addressedThreshold: addressedThreshold,
                actionableThreshold: actionableThreshold,
                tombstoneCapacity: tombstoneCapacity,
                speedProfile: speedProfile
            )
        )
    }

    func didCommitAhead(forEpoch epoch: Int) -> Bool {
        if let turn = activeTurn, turn.epoch == epoch, turn.committedAhead {
            return true
        }
        return lastCommittedAheadEpoch == epoch
    }

    // MARK: - Public Lifecycle

    func isTombstoned(turnEpoch: Int, delegationID: String?) -> Bool {
        watermark.isRetired(turnEpoch: turnEpoch, delegationID: delegationID)
    }

    func cancelAll() {
        if let prior = activeTurn {
            let wasUnresolved = (prior.resolution == nil)
            prior.cancelTimers()
            if wasUnresolved {
                watermark.retireTurnEpoch(prior.epoch, delegationID: prior.delegationID, itemID: prior.itemID)
                onReleaseSoftPause?(prior.epoch)
                onTurnSettled?(prior.epoch)
            }
            activeTurn = nil
        }
        if currentTurnEpoch > 0 {
            watermark.retireTurnEpoch(currentTurnEpoch, delegationID: nil)
            cancelledTurnEpoch = currentTurnEpoch
        }
    }

    func reset() {
        activeTurn?.cancelTimers()
        activeTurn = nil
        currentTurnEpoch = 0
        adaptiveFallbackDelayMs = timing.fallbackDelayMs
        lastChatOnlyEpoch = nil
        lastChatOnlyOutput = ""
        lastCommittedAheadEpoch = nil
        cancelledTurnEpoch = nil
        awaitingLateDoneForEpoch = nil
        watermark.reset()
    }

    // MARK: - Event Ingestion

    func ingest(_ event: [String: Any]) {
        guard let type = event["type"] as? String else { return }

        switch type {
        case LiveWireDialect.OpenAILiveEventType.inputSpeechStarted,
             "input_audio_buffer.speech_started",
             "session.user_speech.started",
             "session.speech.started":
            beginNewTurn(itemID: normalizedNonEmpty(event["item_id"] as? String))

        case LiveWireDialect.OpenAILiveEventType.inputSpeechStopped,
             "input_audio_buffer.speech_stopped",
             "session.user_speech.stopped",
             "session.speech.stopped":
            if let existing = activeTurn, existing.resolution != nil {
                existing.sawSpeechStoppedAfterResolution = true
                return
            }
            guard let turn = activeTurn else { return }
            let wasStopped = turn.speechStopped
            turn.speechStopped = true
            if !wasStopped {
                onSpeechEnded?(turn.epoch)
            }
            if hasActiveConfirmCapsule?() == true {
                let hasPartialText = !turn.inputTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                onConfirmCapsuleSpeechUpdate?(!hasPartialText, hasPartialText)
                armTimeoutsIfNeeded(for: turn)
                return
            }
            if checkImmediateStopOrRelease(for: turn, final: false) == .resolved {
                return
            }
            armTimeoutsIfNeeded(for: turn)

        case LiveWireDialect.OpenAILiveEventType.inputTranscriptDelta:
            handleInputTranscriptDelta(event)

        case LiveWireDialect.OpenAILiveEventType.inputTranscriptDone,
             "session.input_transcript.completed":
            handleInputTranscriptDone(event)

        case LiveWireDialect.OpenAILiveEventType.outputTranscriptDelta,
             "response.output_text.delta",
             "response.text.delta":
            handleOutputTranscriptDelta(event)

        case LiveWireDialect.OpenAILiveEventType.outputTranscriptDone,
             "response.output_text.done",
             "response.text.done":
            handleOutputTranscriptDone(event)

        case LiveWireDialect.OpenAILiveEventType.delegationCreated:
            handleDelegationCreated(event)

        case LiveWireDialect.OpenAILiveEventType.triggerDecision,
             "session.decisions",
             "session.decision",
             "session.trigger.fired",
             "session.trigger.completed",
             "session.trigger",
             "trigger.decision",
             "decisions.result":
            handleTriggerEvent(event)

        default:
            break
        }
    }

    /// Direct typed verdict entry point (used both internally and by W5/tests).
    func ingestTriggerVerdict(_ verdict: LiveTriggerVerdict, turnEpoch: Int? = nil) {
        let targetEpoch = turnEpoch ?? activeTurn?.epoch ?? currentTurnEpoch
        guard targetEpoch > 0 else { return }

        let normalizedDelID = normalizedNonEmpty(verdict.delegationID)
        if isTombstoned(turnEpoch: targetEpoch, delegationID: normalizedDelID) {
            return
        }
        guard let turn = activeTurn, turn.epoch == targetEpoch, turn.resolution == nil else {
            return
        }
        if let delID = normalizedDelID {
            if let existing = turn.delegationID, existing != delID {
                return
            }
            turn.delegationID = delID
        }

        if let addressed = verdict.addressed {
            turn.pendingAddressed = addressed
        }
        if let actionable = verdict.actionable {
            turn.pendingActionable = actionable
        }
        turn.pendingMode = verdict.mode

        // Under `.ultraFast`, immediately promote an in-flight speculative planner (`commitAhead`)
        // instead of blocking on `transcriptSettled`, while keeping final dispatch guarded by settlement.
        if turn.transcriptSettled {
            evaluateCombinedVerdict(for: turn, explicitVerdict: verdict)
        } else {
            tryCommitAheadIfEligible(for: turn, explicitVerdict: verdict)
        }
    }

    // MARK: - Turn Construction & Input Transcript

    @discardableResult
    private func beginNewTurn(itemID: String? = nil) -> TurnState {
        if let prior = activeTurn {
            let wasUnresolved = (prior.resolution == nil)
            prior.cancelTimers()
            if wasUnresolved {
                watermark.retireTurnEpoch(prior.epoch, delegationID: prior.delegationID, itemID: prior.itemID)
                onReleaseSoftPause?(prior.epoch)
                onTurnSettled?(prior.epoch)
            }
            activeTurn = nil
        }
        cancelledTurnEpoch = nil
        awaitingLateDoneForEpoch = nil
        lastChatOnlyEpoch = nil
        lastChatOnlyOutput = ""
        lastCommittedAheadEpoch = nil
        currentTurnEpoch += 1
        let turn = TurnState(epoch: currentTurnEpoch, itemID: normalizedNonEmpty(itemID))
        activeTurn = turn
        onSpeechBegan?(turn.epoch, turn.anchor)
        if hasActiveConfirmCapsule?() == true {
            onConfirmCapsuleSpeechBegan?(turn.anchor.ticks)
            onConfirmCapsuleSpeechUpdate?(true, false)
        }
        if timing.prefetchDelayMs == 0 {
            onPrepareCapture?(turn.epoch)
        }
        return turn
    }

    private func ensureActiveTurnForInput(itemID: String? = nil) -> TurnState {
        let cleanItemID = normalizedNonEmpty(itemID)
        if let turn = activeTurn, turn.resolution == nil {
            if let cleanItemID, let existingID = turn.itemID, cleanItemID != existingID {
                return beginNewTurn(itemID: cleanItemID)
            }
            if turn.itemID == nil {
                turn.itemID = cleanItemID
            }
            return turn
        }
        return beginNewTurn(itemID: cleanItemID)
    }

    private func handleInputTranscriptDelta(_ event: [String: Any]) {
        let delta = (event["delta"] as? String) ?? (event["text"] as? String) ?? ""
        let startMs = intValue(event["start_ms"])
        let endMs = intValue(event["end_ms"])
        let isFinal = (event["is_final"] as? Bool) ?? (event["final"] as? Bool) ?? false
        let incomingItemID = normalizedNonEmpty(event["item_id"] as? String)

        // Check retired `item_id` BEFORE opening any new turn so a late delta for an already-retired item
        // never strands an open Turn 2 after `sawSpeechStoppedAfterResolution`.
        if let incomingItemID, watermark.isRetired(itemID: incomingItemID) {
            if isFinal, let existing = activeTurn, existing.resolution != nil, existing.itemID == incomingItemID {
                activeTurn = nil
                if awaitingLateDoneForEpoch == existing.epoch {
                    awaitingLateDoneForEpoch = nil
                }
            }
            return
        }

        // Tail-swallow after `.hardStop` or overflow so late trailing deltas never resurrect a stopped turn.
        if let existing = activeTurn, existing.resolution != nil {
            if existing.sawSpeechStoppedAfterResolution {
                // Previous stopped/overflow segment already ended; allow a delta-only Turn 2 cleanly.
                _ = beginNewTurn(itemID: incomingItemID)
            } else if let incomingItemID, let existingID = existing.itemID, incomingItemID != existingID {
                _ = beginNewTurn(itemID: incomingItemID)
            } else {
                if isFinal {
                    activeTurn = nil
                    if awaitingLateDoneForEpoch == existing.epoch {
                        awaitingLateDoneForEpoch = nil
                    }
                }
                return
            }
        }

        let turn = ensureActiveTurnForInput(itemID: incomingItemID)
        if isFinal {
            let wasStopped = turn.speechStopped
            turn.speechStopped = true
            turn.sawTranscriptDone = true
            turn.transcriptSettled = true
            if !wasStopped {
                onSpeechEnded?(turn.epoch)
            }
        }
        if !delta.isEmpty {
            let nextLength = turn.inputTranscript.count + delta.count
            guard nextLength <= 4000 else {
                if let seq = claimResolution(for: turn, resolution: .ignored, keepBoundForTailSwallow: !isFinal) {
                    onReleaseSoftPause?(turn.epoch)
                    onIgnored?(turn.inputTranscript, "transcript_overflow", turn.epoch)
                    emitIgnoredOutcome(
                        for: turn,
                        sequence: seq,
                        utterance: turn.inputTranscript,
                        reason: "transcript_overflow",
                        provenance: .localFirewall,
                        timedOutFallback: false
                    )
                    onTurnSettled?(turn.epoch)
                }
                return
            }
            turn.inputTranscript += delta
            turn.inputSegments.append(TranscriptSegment(delta: delta, startMs: startMs, endMs: endMs))
            onHeard?(turn.inputTranscript.redacted)
        }

        // Isolated ConfirmCapsule partial/final gate (strictly separate from ReviewCard verbal-confirm blocking).
        if hasActiveConfirmCapsule?() == true {
            if isFinal {
                if handleConfirmCapsuleFinalIfActive(for: turn) {
                    return
                }
            } else {
                let livePartial = turn.inputTranscript.trimmed
                if !livePartial.isEmpty {
                    onConfirmCapsuleSpeechUpdate?(true, true)
                    if SpeechBargeIn.containsReleaseNegation(livePartial) {
                        turn.negationPoisoned = true
                    }
                    if onConfirmCapsuleVoiceInput?(livePartial, false, turn.anchor.ticks, turn.negationPoisoned) == .cancel {
                        guard claimResolution(for: turn, resolution: .ignored, keepBoundForTailSwallow: true) != nil else { return }
                        onReleaseSoftPause?(turn.epoch)
                        onTurnSettled?(turn.epoch)
                        return
                    }
                }
                return
            }
        }

        // Priority 0 (0ms on every delta): hard stop & mouse release against full accumulated transcript.
        let immediateCheck = checkImmediateStopOrRelease(for: turn, final: isFinal)
        if immediateCheck == .resolved {
            return
        }
        if !isFinal && immediateCheck == .partialReleaseHandled {
            return
        }

        if isFinal {
            if evaluateLocalPreRouting(for: turn, final: true) {
                return
            }
            if turn.pendingAddressed != nil || turn.pendingActionable != nil || turn.pendingMode != nil {
                evaluateCombinedVerdict(for: turn, explicitVerdict: nil)
                if turn.resolution != nil { return }
            }
            armTimeoutsIfNeeded(for: turn)
            return
        }

        // Streaming L1 ("边说边做"): 100% model-driven mid-speech delta forwarding + safe reversible early-clause hooks.
        let livePartial = turn.inputTranscript.trimmed
        if !delta.isEmpty, !livePartial.isEmpty {
            onMidSpeechPartial?(turn.epoch, livePartial)
        }
        if timing.prefetchDelayMs == 0,
           turn.armedAt != nil,
           !turn.prefetched,
           !livePartial.isEmpty,
           Self.noiseIgnoreReason(for: livePartial) == nil {
            turn.prefetched = true
            onSilentLocalPrefetch?(turn.epoch)
        }
        if !turn.transcriptSettled,
           (turn.pendingAddressed != nil || turn.pendingActionable != nil || turn.pendingMode != nil) {
            tryCommitAheadIfEligible(for: turn, explicitVerdict: nil)
        }
        if !turn.speechStopped,
           !livePartial.isEmpty,
           !AssistantSurface.isLikelyBubbleOrSurfacePrefix(livePartial) {
            onPrepareCapture?(turn.epoch)
            onEarlyPartial?(turn.epoch, livePartial)
            if !turn.earlyClauseDispatched,
               !LiveLocalPreRouter.isRestrainedTargetIntent(livePartial),
               let safeClause = LiveEarlyClauseGate.safeLeadingClause(from: livePartial) {
                turn.earlyClauseDispatched = true
                onEarlyClause?(turn.epoch, safeClause, turn.anchor)
            }
        }
    }

    private func handleInputTranscriptDone(_ event: [String: Any]) {
        let finalText = ((event["transcript"] as? String) ?? (event["text"] as? String) ?? "").trimmed
        let incomingItemID = normalizedNonEmpty(event["item_id"] as? String)
        let incomingEpoch = intValue(event["turn_epoch"])

        // Clear any lingering resolved (`.hardStop` / overflow) turn unless a distinct new item started.
        if let existing = activeTurn, existing.resolution != nil {
            if let incomingItemID, let existingID = existing.itemID, incomingItemID != existingID {
                activeTurn = nil
            } else {
                activeTurn = nil
                if awaitingLateDoneForEpoch == existing.epoch {
                    awaitingLateDoneForEpoch = nil
                }
                return
            }
        }
        if let incomingItemID, watermark.isRetired(itemID: incomingItemID) {
            return
        }
        if let incomingEpoch, isTombstoned(turnEpoch: incomingEpoch, delegationID: nil) {
            return
        }

        let turn: TurnState
        if let existing = activeTurn, existing.resolution == nil {
            if let incomingItemID, let existingID = existing.itemID, incomingItemID != existingID {
                turn = beginNewTurn(itemID: incomingItemID)
            } else {
                if existing.itemID == nil {
                    existing.itemID = incomingItemID
                }
                turn = existing
            }
        } else if !finalText.isEmpty {
            // Swallow a single late `input_transcript.done` (with `item_id == nil`) arriving after
            // a turn already resolved before `transcriptSettled` (e.g. 850 ms fallback timeout).
            if incomingItemID == nil, awaitingLateDoneForEpoch == currentTurnEpoch {
                awaitingLateDoneForEpoch = nil
                return
            }
            // Do not block a fresh Turn 2 solely because Turn 1 was tombstoned; drop only if just cancelled
            // via `cancelAll()` without a new item identifier.
            if let cancelledEpoch = cancelledTurnEpoch,
               cancelledEpoch == currentTurnEpoch,
               incomingItemID == nil {
                return
            }
            turn = beginNewTurn(itemID: incomingItemID)
        } else {
            return
        }

        let wasStopped = turn.speechStopped
        turn.speechStopped = true
        turn.sawTranscriptDone = true
        turn.transcriptSettled = true
        if !wasStopped {
            onSpeechEnded?(turn.epoch)
        }
        if !finalText.isEmpty {
            guard finalText.count <= 4000 else {
                if let seq = claimResolution(for: turn, resolution: .ignored) {
                    onReleaseSoftPause?(turn.epoch)
                    onIgnored?(finalText, "transcript_overflow", turn.epoch)
                    emitIgnoredOutcome(
                        for: turn,
                        sequence: seq,
                        utterance: finalText,
                        reason: "transcript_overflow",
                        provenance: .localFirewall,
                        timedOutFallback: false
                    )
                    onTurnSettled?(turn.epoch)
                }
                return
            }
            turn.inputTranscript = finalText
            onHeard?(finalText.redacted)
        }
        if handleConfirmCapsuleFinalIfActive(for: turn) {
            return
        }
        if evaluateLocalPreRouting(for: turn, final: true) {
            return
        }
        if turn.pendingAddressed != nil || turn.pendingActionable != nil || turn.pendingMode != nil {
            evaluateCombinedVerdict(for: turn, explicitVerdict: nil)
            if turn.resolution != nil { return }
        }
        armTimeoutsIfNeeded(for: turn)
    }

    private func handleOutputTranscriptDelta(_ event: [String: Any]) {
        let delta = (event["delta"] as? String) ?? (event["text"] as? String) ?? ""
        guard !delta.isEmpty else { return }
        if let turn = activeTurn, turn.resolution == nil {
            if turn.outputTranscript.utf8.count + delta.utf8.count <= 65_536 {
                turn.outputTranscript += delta
            }
            return
        }
        if let chatEpoch = lastChatOnlyEpoch {
            if lastChatOnlyOutput.utf8.count + delta.utf8.count <= 65_536 {
                lastChatOnlyOutput += delta
            }
            onChatOnlyOutputDelta?(delta, chatEpoch)
        }
    }

    private func handleOutputTranscriptDone(_ event: [String: Any]) {
        let text = ((event["transcript"] as? String) ?? (event["text"] as? String) ?? "").trimmed
        if let turn = activeTurn, turn.resolution == nil {
            if !text.isEmpty {
                turn.outputTranscript = text
            }
            return
        }
        if let chatEpoch = lastChatOnlyEpoch {
            let resolved = text.isEmpty ? lastChatOnlyOutput : text
            lastChatOnlyOutput = resolved
            onChatOnlyOutputDone?(resolved, chatEpoch)
        }
    }

    // MARK: - Delegation & Trigger Handling

    private func handleDelegationCreated(_ event: [String: Any]) {
        let delegationObj = event["delegation"] as? [String: Any]
        let rawID = (delegationObj?["id"] as? String)
            ?? (event["delegation_id"] as? String)
            ?? (event["id"] as? String)
        guard let delegationID = rawID?.trimmed, !delegationID.isEmpty else { return }

        // Always send silent thinking ACK immediately so server delegation never stalls.
        onSendSilentAck?(delegationID)

        // Check tombstone for already-resolved turn or duplicate delegation ID.
        if watermark.isRetired(delegationID: delegationID) {
            return
        }
        if activeTurn == nil {
            if currentTurnEpoch > 0 && isTombstoned(turnEpoch: currentTurnEpoch, delegationID: delegationID) {
                watermark.retireTurnEpoch(currentTurnEpoch, delegationID: delegationID)
                return
            }
            // Delegation arrived before transcript; open turn, capture any inline triggers,
            // and wait boundedly without dispatching empty text.
            let turn = beginNewTurn()
            turn.delegationID = delegationID
            _ = parseTriggerDecisions(from: event, into: turn)
            armTimeoutsIfNeeded(for: turn)
            return
        }

        guard let turn = activeTurn else { return }
        if isTombstoned(turnEpoch: turn.epoch, delegationID: delegationID) || turn.resolution != nil {
            watermark.retireTurnEpoch(turn.epoch, delegationID: delegationID)
            return
        }

        turn.delegationID = delegationID
        let wasStopped = turn.speechStopped
        turn.speechStopped = true
        if !wasStopped {
            onSpeechEnded?(turn.epoch)
        }

        // Parse inline `triggers` / `decisions` / `result` / `trigger` directly inside `session.delegation.created`.
        _ = parseTriggerDecisions(from: event, into: turn)

        // Never force `transcriptSettled = true` from partial text before `input_transcript.done` / final delta;
        // evaluate immediately ONLY when transcript has already settled, otherwise arm bounded timeouts.
        if turn.transcriptSettled {
            // Local-first priority check BEFORE remote delegation routing.
            if evaluateLocalPreRouting(for: turn, final: true) {
                return
            }

            // Evaluate immediately if inline or out-of-order trigger verdicts are present.
            if turn.pendingAddressed != nil || turn.pendingActionable != nil || turn.pendingMode != nil {
                evaluateCombinedVerdict(for: turn, explicitVerdict: nil)
                if turn.resolution != nil { return }
            }
        } else if turn.pendingAddressed != nil || turn.pendingActionable != nil || turn.pendingMode != nil {
            tryCommitAheadIfEligible(for: turn, explicitVerdict: nil)
        }

        armTimeoutsIfNeeded(for: turn)
    }

    private func handleTriggerEvent(_ event: [String: Any]) {
        let delegationID = normalizedNonEmpty(
            ((event["delegation"] as? [String: Any])?["id"] as? String)
                ?? (event["delegation_id"] as? String)
        )
        let targetEpoch = intValue(event["turn_epoch"]) ?? activeTurn?.epoch ?? currentTurnEpoch
        guard targetEpoch > 0 else { return }

        if isTombstoned(turnEpoch: targetEpoch, delegationID: delegationID) {
            return
        }
        guard let turn = activeTurn, turn.epoch == targetEpoch, turn.resolution == nil else {
            return
        }
        if let delegationID {
            if let existing = turn.delegationID, existing != delegationID {
                return
            }
            turn.delegationID = delegationID
        }

        guard parseTriggerDecisions(from: event, into: turn) else { return }
        if turn.transcriptSettled {
            evaluateCombinedVerdict(for: turn, explicitVerdict: nil)
        } else {
            tryCommitAheadIfEligible(for: turn, explicitVerdict: nil)
        }
    }

    @discardableResult
    private func parseTriggerDecisions(from event: [String: Any], into turn: TurnState) -> Bool {
        var parsedAny = false

        func applyDecision(name rawName: String, rawValue: Any) {
            let name = rawName.trimmed.lowercased()
            // Permanently ignore any unsupported decision keys (including forbidden app-launch decisions).
            guard LiveWireDialect.allowedDecisionNames.contains(name) else { return }
            switch name {
            case "addressed":
                if let score = extractProbability(rawValue) {
                    turn.pendingAddressed = score
                    parsedAny = true
                }
            case "actionable":
                if let score = extractProbability(rawValue) {
                    turn.pendingActionable = score
                    parsedAny = true
                }
            case "how":
                if let mode = extractExecutionMode(rawValue) {
                    turn.pendingMode = mode
                    parsedAny = true
                }
            default:
                break
            }
        }

        func ingestDecisionContainer(_ dict: [String: Any], depth: Int) {
            guard depth <= 3 else { return }
            if let singleName = dict["name"] as? String {
                applyDecision(name: singleName, rawValue: dict)
            }
            for (k, v) in dict {
                if LiveWireDialect.allowedDecisionNames.contains(k.trimmed.lowercased()) {
                    applyDecision(name: k, rawValue: v)
                }
            }
            for nestedMapKey in ["triggers", "decisions", "result", "trigger", "delegation"] {
                if let nestedMap = dict[nestedMapKey] as? [String: Any] {
                    ingestDecisionContainer(nestedMap, depth: depth + 1)
                } else if let nestedList = dict[nestedMapKey] as? [[String: Any]] {
                    ingestDecisionList(nestedList, depth: depth + 1)
                }
            }
        }

        func ingestDecisionList(_ list: [[String: Any]], depth: Int) {
            guard depth <= 3 else { return }
            for entry in list {
                ingestDecisionContainer(entry, depth: depth + 1)
            }
        }

        ingestDecisionContainer(event, depth: 0)
        return parsedAny
    }

    // MARK: - Local-First Priority & Single-Winner CAS Resolution

    private enum ImmediateCheckResult: Equatable {
        case none
        case partialReleaseHandled
        case resolved
    }

    /// Priority 0 on partial & final deltas: hard stop and mouse release at 0ms.
    /// Evaluates strictly against the full accumulated transcript so mid-sentence substrings
    /// (e.g. "帮我点一下停止按钮") never trigger a false hard stop.
    private func checkImmediateStopOrRelease(
        for turn: TurnState,
        final: Bool
    ) -> ImmediateCheckResult {
        let text = turn.inputTranscript.trimmed
        guard !text.isEmpty else { return .none }

        if !final {
            let partialRes = LiveLocalPreRouter.evaluatePartial(
                text: text,
                releaseSent: turn.releaseSent,
                negationPoisoned: turn.negationPoisoned,
                hasPendingReviewCard: hasPendingReviewCard?() ?? false,
                onRelease: onRelease
            )
            turn.releaseSent = partialRes.releaseSent
            turn.negationPoisoned = partialRes.negationPoisoned
            switch partialRes.kind {
            case .hardStop(let phrase):
                guard claimResolution(for: turn, resolution: .hardStop, keepBoundForTailSwallow: true) != nil else { return .resolved }
                onHardStop?(phrase)
                onTurnSettled?(turn.epoch)
                return .resolved
            case .releaseHandled:
                return .partialReleaseHandled
            case .none:
                return .none
            }
        }

        if SpeechBargeIn.isStop(text, partial: false)
            || SpeechBargeIn.splitStop(text, partial: false) != nil
            || ((hasPendingReviewCard?() ?? false) && LiveLocalPreRouter.isReviewCardCancelPhrase(text, final: true)) {
            guard claimResolution(for: turn, resolution: .hardStop, keepBoundForTailSwallow: false) != nil else { return .resolved }
            onHardStop?(text)
            onTurnSettled?(turn.epoch)
            return .resolved
        }

        if let rel = SpeechBargeIn.splitRelease(text, partial: false) {
            let remainderIsStop = !rel.remainder.isEmpty && (
                SpeechBargeIn.isStop(rel.remainder, partial: false)
                || SpeechBargeIn.splitStop(rel.remainder, partial: false) != nil
            )
            if !rel.remainder.isEmpty && !remainderIsStop && SpeechBargeIn.containsReleaseNegation(rel.remainder) {
                turn.negationPoisoned = true
            }
            if !turn.releaseSent, !turn.negationPoisoned, onRelease?(rel.release, false) == true {
                turn.releaseSent = true
            }
            if remainderIsStop {
                guard claimResolution(for: turn, resolution: .hardStop, keepBoundForTailSwallow: false) != nil else { return .resolved }
                onHardStop?(rel.remainder)
                onTurnSettled?(turn.epoch)
                return .resolved
            }
            if turn.releaseSent {
                if rel.remainder.isEmpty {
                    guard claimResolution(for: turn, resolution: .localRelease) != nil else { return .resolved }
                    onReleaseSoftPause?(turn.epoch)
                    onTurnSettled?(turn.epoch)
                    return .resolved
                }
                turn.inputTranscript = rel.remainder
            }
        } else if !turn.releaseSent && SpeechBargeIn.containsReleaseNegation(text) {
            turn.negationPoisoned = true
        }

        return .none
    }

    /// Runs the shared `<1ms` local pre-router before any remote delegation wait or Channel-2 dispatch:
    /// P0 stop/release -> P1 orphan bubble firewall / ReplyControl / conversational AssistantSurface ->
    /// P2 noise/mic-test/filler/exclamation/ambient.
    @discardableResult
    private func evaluateLocalPreRouting(for turn: TurnState, final: Bool) -> Bool {
        guard turn.resolution == nil else { return true }
        let text = turn.inputTranscript.trimmed
        guard !text.isEmpty else { return false }
        if !final {
            return checkImmediateStopOrRelease(for: turn, final: false) == .resolved
        }

        let recentReply = hasRecentReply?() ?? false
        let priorStep = hasPriorReplyStep?() ?? false
        let visibleReply = hasVisibleReply?() ?? false
        let pendingReview = hasPendingReviewCard?() ?? false

        let eval = LiveLocalPreRouter.evaluateFinal(
            text: text,
            releaseSent: turn.releaseSent,
            negationPoisoned: turn.negationPoisoned,
            hasPendingReviewCard: pendingReview,
            hasVisibleReply: visibleReply,
            hasRecentReply: recentReply,
            hasPriorReplyStep: priorStep,
            canHandleAssistantSurface: canHandleAssistantSurface,
            answersDesktopChoice: answersDesktopChoice,
            onRelease: onRelease,
            options: LiveLocalPreRouter.FinalOptions(
                filterStandaloneFiller: true,
                filterNoiseAndMicTest: true,
                enableBubbleAndSurfaceIntercept: true,
                hasExplicitVisibleReplyContext: true
            )
        )
        turn.releaseSent = eval.releaseSent
        turn.negationPoisoned = eval.negationPoisoned

        switch eval.outcome {
        case .hardStop(let phrase):
            guard claimResolution(for: turn, resolution: .hardStop, keepBoundForTailSwallow: false) != nil else { return true }
            onHardStop?(phrase)
            onTurnSettled?(turn.epoch)
            return true

        case .localReleaseOnly:
            guard claimResolution(for: turn, resolution: .localRelease) != nil else { return true }
            onReleaseSoftPause?(turn.epoch)
            onTurnSettled?(turn.epoch)
            return true

        case .localReplyControl(let control, let utterance, let isOrphanAbsorbed, _):
            guard claimResolution(for: turn, resolution: .localReplyControl) != nil else { return true }
            onReleaseSoftPause?(turn.epoch)
            if isOrphanAbsorbed {
                if let orphanHandler = onOrphanBubbleControlAbsorbed {
                    orphanHandler(control, utterance, turn.epoch)
                } else if let control {
                    onLocalReplyControl?(control, utterance, turn.epoch)
                }
            } else if let control {
                onLocalReplyControl?(control, utterance, turn.epoch)
            }
            onTurnSettled?(turn.epoch)
            return true

        case .localAssistantSurface(let surface, let utterance):
            guard surface == .conversation else {
                turn.inputTranscript = utterance
                return false
            }
            guard claimResolution(for: turn, resolution: .localAssistantSurface) != nil else { return true }
            onReleaseSoftPause?(turn.epoch)
            onLocalAssistantSurface?(surface, utterance, turn.epoch)
            onTurnSettled?(turn.epoch)
            return true

        case .ignored(let utterance, let reason):
            guard let seq = claimResolution(for: turn, resolution: .ignored) else { return true }
            onReleaseSoftPause?(turn.epoch)
            onIgnored?(utterance, reason, turn.epoch)
            emitIgnoredOutcome(
                for: turn,
                sequence: seq,
                utterance: utterance,
                reason: reason,
                provenance: .localFirewall,
                timedOutFallback: false
            )
            onTurnSettled?(turn.epoch)
            return true

        case .passThrough(let utterance):
            turn.inputTranscript = utterance
            return false
        }
    }

    static func noiseIgnoreReason(for text: String) -> String? {
        LiveLocalPreRouter.noiseIgnoreReason(for: text, filterStandaloneFiller: true)
    }

    /// Evaluates a completed transcript against an active ConfirmCapsule.
    /// Returns `true` when the turn was consumed (`.confirm`, `.cancel`, `.ignore`),
    /// or `false` when no capsule is active or `.steer(text)` should continue routing.
    private func handleConfirmCapsuleFinalIfActive(for turn: TurnState) -> Bool {
        guard turn.resolution == nil, turn.transcriptSettled, hasActiveConfirmCapsule?() == true else { return false }
        let text = turn.inputTranscript.trimmed
        guard !text.isEmpty else {
            onConfirmCapsuleSpeechUpdate?(false, false)
            return false
        }
        guard let action = onConfirmCapsuleVoiceInput?(text, true, turn.anchor.ticks, turn.negationPoisoned) else {
            return false
        }
        switch action {
        case .confirm, .cancel:
            guard claimResolution(for: turn, resolution: .ignored, keepBoundForTailSwallow: false) != nil else { return true }
            onReleaseSoftPause?(turn.epoch)
            onTurnSettled?(turn.epoch)
            return true
        case .ignore:
            onConfirmCapsuleSpeechUpdate?(false, false)
            guard claimResolution(for: turn, resolution: .ignored, keepBoundForTailSwallow: false) != nil else { return true }
            onReleaseSoftPause?(turn.epoch)
            onTurnSettled?(turn.epoch)
            return true
        case .steer(let steerText):
            turn.inputTranscript = steerText
            return false
        }
    }

    private func tryCommitAheadIfEligible(for turn: TurnState, explicitVerdict: LiveTriggerVerdict?) {
        guard SpeedProfile.current == .ultraFast,
              turn.resolution == nil,
              !turn.committedAhead,
              hasActiveConfirmCapsule?() != true,
              let commitAheadHandler = onCommitAhead else {
            return
        }
        if checkImmediateStopOrRelease(for: turn, final: false) != .none {
            return
        }
        let partial = turn.inputTranscript.trimmed
        guard !partial.isEmpty,
              Self.noiseIgnoreReason(for: partial) == nil,
              !AssistantSurface.isLikelyBubbleOrSurfacePrefix(partial) else {
            return
        }
        let addressed = explicitVerdict?.addressed ?? turn.pendingAddressed
        let actionable = explicitVerdict?.actionable ?? turn.pendingActionable
        let mode = explicitVerdict?.mode ?? turn.pendingMode
        guard let addressed, addressed >= timing.addressedThreshold,
              let actionable, actionable >= timing.actionableThreshold,
              let mode, (mode == .directFast || mode == .deepThink) else {
            return
        }
        if commitAheadHandler(turn.epoch, partial, mode, turn.delegationID) {
            turn.committedAhead = true
            lastCommittedAheadEpoch = turn.epoch
        }
    }

    private func evaluateCombinedVerdict(for turn: TurnState, explicitVerdict: LiveTriggerVerdict?) {
        guard turn.resolution == nil, turn.transcriptSettled else { return }

        if handleConfirmCapsuleFinalIfActive(for: turn) {
            return
        }

        // Enforce local-first priority even when remote verdict arrives before input_transcript.done.
        if evaluateLocalPreRouting(for: turn, final: true) {
            return
        }

        let addressed = explicitVerdict?.addressed ?? turn.pendingAddressed
        let actionable = explicitVerdict?.actionable ?? turn.pendingActionable
        let mode = explicitVerdict?.mode ?? turn.pendingMode
        let isTimedOutFallback = explicitVerdict?.timedOutFallback ?? false
        let utterance = turn.inputTranscript.trimmed

        // 1. Not addressed -> fail closed `.ignore` + release soft PauseTicket.
        if let addressed, addressed < timing.addressedThreshold {
            guard let seq = claimResolution(for: turn, resolution: .ignored) else { return }
            onReleaseSoftPause?(turn.epoch)
            onIgnored?(utterance, "not_addressed", turn.epoch)
            emitIgnoredOutcome(
                for: turn,
                sequence: seq,
                utterance: utterance,
                reason: "not_addressed",
                provenance: isTimedOutFallback ? .timeoutFallback : .openAILiveTrigger,
                timedOutFallback: isTimedOutFallback
            )
            onTurnSettled?(turn.epoch)
            return
        }

        // 2. Chat-only (`actionable < 0.6` or `how == .chatOnly`) -> silent ScreenReplies, zero Channel-2 call.
        // Require confirmed `addressed >= threshold` when `!isTimedOutFallback` so unaddressed ambient
        // speech cannot pop ScreenReplies if `actionable`/`how` arrives before `addressed`.
        if (actionable != nil && actionable! < timing.actionableThreshold) || mode == .chatOnly {
            if !isTimedOutFallback {
                guard let addressed, addressed >= timing.addressedThreshold else {
                    return
                }
            }
            guard let seq = claimResolution(for: turn, resolution: .chatOnly) else { return }
            lastChatOnlyEpoch = turn.epoch
            lastChatOnlyOutput = turn.outputTranscript
            onReleaseSoftPause?(turn.epoch)
            onChatOnlyReply?(utterance, turn.outputTranscript, turn.epoch)
            emitChatOutcome(
                for: turn,
                sequence: seq,
                utterance: utterance,
                replyText: turn.outputTranscript,
                provenance: isTimedOutFallback ? .timeoutFallback : .openAILiveTrigger,
                timedOutFallback: isTimedOutFallback
            )
            onTurnSettled?(turn.epoch)
            return
        }

        // 3. Actionable dispatch (`addressed >= 0.6 && actionable >= 0.6 && (directFast || deepThink)`).
        guard let addressed, addressed >= timing.addressedThreshold,
              let actionable, actionable >= timing.actionableThreshold,
              let mode, (mode == .directFast || mode == .deepThink) else {
            return
        }

        guard !utterance.isEmpty else {
            guard let seq = claimResolution(for: turn, resolution: .ignored) else { return }
            onReleaseSoftPause?(turn.epoch)
            onIgnored?("", "empty_utterance", turn.epoch)
            emitIgnoredOutcome(
                for: turn,
                sequence: seq,
                utterance: "",
                reason: "empty_utterance",
                provenance: isTimedOutFallback ? .timeoutFallback : .openAILiveTrigger,
                timedOutFallback: isTimedOutFallback
            )
            onTurnSettled?(turn.epoch)
            return
        }

        updateAdaptiveFallbackBudget(for: turn)
        let delegationID = turn.delegationID
        let epoch = turn.epoch
        guard let seq = claimResolution(for: turn, resolution: .dispatched(mode: mode, timedOutFallback: false)) else {
            return
        }
        onDispatchToChannel2?(utterance, mode, delegationID, epoch, false)
        emitDispatchedOutcome(
            for: turn,
            sequence: seq,
            utterance: utterance,
            mode: mode,
            delegationID: delegationID,
            provenance: .openAILiveTrigger,
            timedOutFallback: false
        )
        onTurnSettled?(epoch)
    }

    // MARK: - Two-Tier Timeout (500ms Silent Prefetch -> 850ms CAS Fallback)

    private func armTimeoutsIfNeeded(for turn: TurnState) {
        guard activeTurn === turn, turn.resolution == nil else { return }
        let prefetchMs = timing.prefetchDelayMs
        if prefetchMs <= 0, !turn.prefetched, hasActiveConfirmCapsule?() != true {
            let utterance = turn.inputTranscript.trimmed
            if !utterance.isEmpty, Self.noiseIgnoreReason(for: utterance) == nil {
                turn.prefetched = true
                onSilentLocalPrefetch?(turn.epoch)
            }
        }
        // Refinement A: if the 1800ms capsule ceiling was armed while unsettled and the transcript
        // has now settled & closed the capsule (e.g. `.steer`), re-arm normal fallbackMs immediately.
        if turn.confirmCapsuleCeilingArmed && turn.transcriptSettled && hasActiveConfirmCapsule?() != true {
            turn.confirmCapsuleCeilingArmed = false
            turn.fallbackTask?.cancel()
            let normalFallbackMs = max(1, max(prefetchMs, adaptiveFallbackDelayMs))
            turn.fallbackTask = Task { [weak self, weak turn] in
                try? await Task.sleep(for: .milliseconds(normalFallbackMs))
                guard !Task.isCancelled, let self, let turn,
                      self.activeTurn === turn, turn.resolution == nil else { return }
                self.handleFallbackTimeout(for: turn)
            }
            return
        }
        guard turn.armedAt == nil else { return }
        turn.armedAt = ContinuousClock.now
        let capsuleWaitingTranscript = hasActiveConfirmCapsule?() == true && !turn.transcriptSettled
        if capsuleWaitingTranscript {
            turn.confirmCapsuleCeilingArmed = true
        }
        let fallbackMs = capsuleWaitingTranscript
            ? max(1800, max(prefetchMs, adaptiveFallbackDelayMs))
            : max(1, max(prefetchMs, adaptiveFallbackDelayMs))

        if prefetchMs > 0 {
            turn.prefetchTask = Task { [weak self, weak turn] in
                try? await Task.sleep(for: .milliseconds(prefetchMs))
                guard !Task.isCancelled, let self, let turn,
                      self.activeTurn === turn, turn.resolution == nil, !turn.prefetched,
                      self.hasActiveConfirmCapsule?() != true else { return }
                let utterance = turn.inputTranscript.trimmed
                guard !utterance.isEmpty,
                      Self.noiseIgnoreReason(for: utterance) == nil else { return }
                turn.prefetched = true
                self.onSilentLocalPrefetch?(turn.epoch)
            }
        }

        turn.fallbackTask = Task { [weak self, weak turn] in
            try? await Task.sleep(for: .milliseconds(fallbackMs))
            guard !Task.isCancelled, let self, let turn,
                  self.activeTurn === turn, turn.resolution == nil else { return }
            self.handleFallbackTimeout(for: turn)
        }
    }

    private func handleFallbackTimeout(for turn: TurnState) {
        guard activeTurn === turn, turn.resolution == nil else { return }

        if hasActiveConfirmCapsule?() == true && !turn.transcriptSettled {
            // Refinement B: if the capsule appeared after a short timer armed, upgrade to the 1800ms ceiling once.
            if !turn.confirmCapsuleCeilingArmed {
                turn.confirmCapsuleCeilingArmed = true
                let ceilingMs = max(1800, max(timing.prefetchDelayMs, adaptiveFallbackDelayMs))
                turn.fallbackTask?.cancel()
                turn.fallbackTask = Task { [weak self, weak turn] in
                    try? await Task.sleep(for: .milliseconds(ceilingMs))
                    guard !Task.isCancelled, let self, let turn,
                          self.activeTurn === turn, turn.resolution == nil else { return }
                    self.handleFallbackTimeout(for: turn)
                }
                return
            }
            let partialText = turn.inputTranscript.trimmed
            if !partialText.isEmpty,
               onConfirmCapsuleVoiceInput?(partialText, false, turn.anchor.ticks, turn.negationPoisoned) == .cancel {
                guard claimResolution(for: turn, resolution: .ignored, keepBoundForTailSwallow: true) != nil else { return }
                onReleaseSoftPause?(turn.epoch)
                onTurnSettled?(turn.epoch)
                return
            }
            onConfirmCapsuleSpeechUpdate?(false, false)
            guard let seq = claimResolution(for: turn, resolution: .ignored) else { return }
            onReleaseSoftPause?(turn.epoch)
            onIgnored?(partialText, "confirm_capsule_missing_transcript_timeout", turn.epoch)
            emitIgnoredOutcome(
                for: turn,
                sequence: seq,
                utterance: partialText,
                reason: "confirm_capsule_missing_transcript_timeout",
                provenance: .timeoutFallback,
                timedOutFallback: true
            )
            onTurnSettled?(turn.epoch)
            return
        }

        if handleConfirmCapsuleFinalIfActive(for: turn) {
            return
        }

        // Run full local-first + ReviewCard + orphan bubble + filler/mic-test/exclamation/ambient guard BEFORE CAS fallback.
        if evaluateLocalPreRouting(for: turn, final: true) {
            return
        }

        let utterance = turn.inputTranscript.trimmed
        guard !utterance.isEmpty else {
            guard let seq = claimResolution(for: turn, resolution: .ignored) else { return }
            onReleaseSoftPause?(turn.epoch)
            onIgnored?("", "timeout_empty_utterance", turn.epoch)
            emitIgnoredOutcome(
                for: turn,
                sequence: seq,
                utterance: "",
                reason: "timeout_empty_utterance",
                provenance: .timeoutFallback,
                timedOutFallback: true
            )
            onTurnSettled?(turn.epoch)
            return
        }

        // Honor any partial Decisions triggers already cached before fallback timeout.
        if let pendingAddressed = turn.pendingAddressed, pendingAddressed < timing.addressedThreshold {
            guard let seq = claimResolution(for: turn, resolution: .ignored) else { return }
            onReleaseSoftPause?(turn.epoch)
            onIgnored?(utterance, "timeout_not_addressed", turn.epoch)
            emitIgnoredOutcome(
                for: turn,
                sequence: seq,
                utterance: utterance,
                reason: "timeout_not_addressed",
                provenance: .timeoutFallback,
                timedOutFallback: true
            )
            onTurnSettled?(turn.epoch)
            return
        }
        if turn.pendingMode == .chatOnly || (turn.pendingActionable.map { $0 < timing.actionableThreshold } == true) {
            if turn.pendingAddressed == nil {
                guard let seq = claimResolution(for: turn, resolution: .ignored) else { return }
                onReleaseSoftPause?(turn.epoch)
                onIgnored?(utterance, "timeout_unaddressed_chat", turn.epoch)
                emitIgnoredOutcome(
                    for: turn,
                    sequence: seq,
                    utterance: utterance,
                    reason: "timeout_unaddressed_chat",
                    provenance: .timeoutFallback,
                    timedOutFallback: true
                )
                onTurnSettled?(turn.epoch)
                return
            }
            guard let seq = claimResolution(for: turn, resolution: .chatOnly) else { return }
            lastChatOnlyEpoch = turn.epoch
            lastChatOnlyOutput = turn.outputTranscript
            onReleaseSoftPause?(turn.epoch)
            onChatOnlyReply?(utterance, turn.outputTranscript, turn.epoch)
            emitChatOutcome(
                for: turn,
                sequence: seq,
                utterance: utterance,
                replyText: turn.outputTranscript,
                provenance: .timeoutFallback,
                timedOutFallback: true
            )
            onTurnSettled?(turn.epoch)
            return
        }

        let fallbackMode: LiveExecutionMode = (turn.pendingMode == .deepThink) ? .deepThink : .directFast
        let delegationID = turn.delegationID
        let epoch = turn.epoch
        guard let seq = claimResolution(for: turn, resolution: .dispatched(mode: fallbackMode, timedOutFallback: true)) else {
            return
        }
        onDispatchToChannel2?(utterance, fallbackMode, delegationID, epoch, true)
        emitDispatchedOutcome(
            for: turn,
            sequence: seq,
            utterance: utterance,
            mode: fallbackMode,
            delegationID: delegationID,
            provenance: .timeoutFallback,
            timedOutFallback: true
        )
        onTurnSettled?(epoch)
    }

    private func emitIgnoredOutcome(
        for turn: TurnState,
        sequence: UInt64,
        utterance: String,
        reason: String,
        provenance: IntentProvenance,
        timedOutFallback: Bool
    ) {
        onUnifiedOutcome?(UnifiedLiveTurnOutcome(
            epoch: turn.epoch,
            sequence: sequence,
            utterance: utterance,
            intent: .ignore,
            anchor: turn.anchor,
            delegationID: turn.delegationID,
            timedOutFallback: timedOutFallback,
            payload: nil,
            provenance: provenance,
            reason: reason
        ))
    }

    private func emitChatOutcome(
        for turn: TurnState,
        sequence: UInt64,
        utterance: String,
        replyText: String,
        provenance: IntentProvenance,
        timedOutFallback: Bool
    ) {
        onUnifiedOutcome?(UnifiedLiveTurnOutcome(
            epoch: turn.epoch,
            sequence: sequence,
            utterance: utterance,
            intent: .explainOrChat,
            anchor: turn.anchor,
            delegationID: turn.delegationID,
            timedOutFallback: timedOutFallback,
            payload: nil,
            provenance: provenance,
            replyText: replyText
        ))
    }

    private func emitDispatchedOutcome(
        for turn: TurnState,
        sequence: UInt64,
        utterance: String,
        mode: LiveExecutionMode,
        delegationID: String?,
        provenance: IntentProvenance,
        timedOutFallback: Bool
    ) {
        let canonicalIntent = LiveLocalPreRouter.canonicalIntentForOpenAIDispatch(utterance: utterance)
        let canonicalMode = CanonicalExecutionMode(liveMode: mode) ?? .directFast
        let payload = ActIntentPayload(
            goal: utterance,
            mode: canonicalMode,
            restrainedTarget: LiveLocalPreRouter.isRestrainedTargetIntent(utterance),
            annotateAfterward: LiveLocalPreRouter.isAnnotateAfterwardIntent(utterance),
            relation: .new,
            needsIntentReview: false
        )
        onUnifiedOutcome?(UnifiedLiveTurnOutcome(
            epoch: turn.epoch,
            sequence: sequence,
            utterance: utterance,
            intent: canonicalIntent,
            anchor: turn.anchor,
            delegationID: delegationID,
            timedOutFallback: timedOutFallback,
            payload: payload,
            provenance: provenance
        ))
    }

    private func updateAdaptiveFallbackBudget(for turn: TurnState) {
        guard let armedAt = turn.armedAt else { return }
        let elapsed = armedAt.duration(to: ContinuousClock.now)
        let elapsedMs = max(
            0,
            Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
        )
        let blended = (adaptiveFallbackDelayMs * 3 + elapsedMs * 2 + 160) / 4
        adaptiveFallbackDelayMs = max(timing.minFallbackDelayMs, min(timing.maxFallbackDelayMs, blended))
    }

    // MARK: - Single-Winner CAS & Monotonic Resolved-Epoch Watermark

    private func claimResolution(
        for turn: TurnState,
        resolution: TurnResolution,
        keepBoundForTailSwallow: Bool = false
    ) -> UInt64? {
        guard activeTurn === turn, turn.resolution == nil else { return nil }
        if isTombstoned(turnEpoch: turn.epoch, delegationID: turn.delegationID) {
            turn.cancelTimers()
            activeTurn = nil
            return nil
        }
        let seq = watermark.allocateSequence()
        guard watermark.commitApplied(
            sequence: seq,
            turnEpoch: turn.epoch,
            delegationID: turn.delegationID,
            itemID: turn.itemID
        ) else {
            turn.cancelTimers()
            activeTurn = nil
            return nil
        }
        turn.resolution = resolution
        turn.cancelTimers()
        if !keepBoundForTailSwallow {
            activeTurn = nil
        }
        if !turn.sawTranscriptDone {
            awaitingLateDoneForEpoch = turn.epoch
        } else if awaitingLateDoneForEpoch == turn.epoch {
            awaitingLateDoneForEpoch = nil
        }
        return seq
    }

    private func normalizedNonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmed, !trimmed.isEmpty else { return nil }
        return trimmed
    }

    // MARK: - Parsing Helpers

    private func intValue(_ raw: Any?) -> Int? {
        if let v = raw as? Int { return v }
        if let v = raw as? NSNumber { return v.intValue }
        if let s = raw as? String, let v = Int(s.trimmed) { return v }
        return nil
    }

    private func extractProbability(_ raw: Any) -> Double? {
        if let b = raw as? Bool { return b ? 1.0 : 0.0 }
        if let d = raw as? Double { return d }
        if let n = raw as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return n.boolValue ? 1.0 : 0.0
            }
            return n.doubleValue
        }
        if let dict = raw as? [String: Any] {
            for key in ["probability", "score", "confidence", "value", "result"] {
                if let nested = dict[key], let prob = extractProbability(nested) {
                    return prob
                }
            }
        }
        if let s = raw as? String {
            switch s.trimmed.lowercased() {
            case "true", "yes": return 1.0
            case "false", "no": return 0.0
            default: return Double(s.trimmed)
            }
        }
        return nil
    }

    private func extractExecutionMode(_ raw: Any) -> LiveExecutionMode? {
        if let s = raw as? String {
            return LiveExecutionMode(rawValue: s.trimmed.lowercased())
        }
        if let dict = raw as? [String: Any] {
            for key in ["choice", "value", "selected", "mode", "label", "result"] {
                if let nested = dict[key] as? String,
                   let mode = LiveExecutionMode(rawValue: nested.trimmed.lowercased()) {
                    return mode
                }
            }
        }
        return nil
    }
}
