import Foundation

// MARK: - User-Space Anti-Keystroke Adaptive Acoustic VAD

/// Zero-allocation user-space voice activity detector running on passive `AVAudioEngine`
/// tap buffers (~21.3ms / 1024 frames @ 48 kHz). Preserves Bluetooth A2DP fidelity by never
/// activating `VoiceProcessingIO`, filters short keystroke impulses via 4-frame (~85ms)
/// voice-band SNR gating (+9 dB over rolling EMA noise floor), and emits a zero-cost
/// `160ms` silence prefetch trigger for local capture/AX/OCR/HTTP-2 warm-up.
final class LocalAcousticVAD: @unchecked Sendable {
    enum Event: Equatable, Sendable {
        case none
        case speechStarted(UInt64)
        case silencePrefetch(UInt64)
        case speechEnded(UInt64)
    }

    struct Config: Sendable {
        var onsetConsecutiveFrames: Int = 4       // ~85ms at 21.3ms/frame (rejects single keystrokes)
        var snrLinearThreshold: Double = 2.82     // +9 dB above adaptive ambient floor
        var minVoiceRMS: Double = 0.012           // Rejects digital silence / mic self-noise
        var minVoiceBandRatio: Double = 0.35      // Speech energy ratio vs raw broadband impulse
        var silencePrefetchNs: UInt64 = 160_000_000
        var offsetSilenceNs: UInt64 = 300_000_000
        var noiseFloorEMAAlpha: Double = 0.06
        var minNoiseFloor: Double = 0.0035
        var maxNoiseFloor: Double = 0.09
    }

    private let lock = NSLock()
    private let config: Config
    private var noiseFloor: Double = 0.006
    private var prevSample: Float = 0
    private var lpState: Float = 0
    private var consecutiveVoiceFrames = 0
    private var speechActive = false
    private var silenceStartNs: UInt64 = 0
    private var prefetchFiredForUtterance = false
    private var onsetCandidateTicks: UInt64 = 0

    init(config: Config = Config()) {
        self.config = config
    }

    func reset() {
        lock.withLock {
            noiseFloor = 0.006
            prevSample = 0
            lpState = 0
            consecutiveVoiceFrames = 0
            speechActive = false
            silenceStartNs = 0
            prefetchFiredForUtterance = false
            onsetCandidateTicks = 0
        }
    }

    /// Process a raw mono float buffer on the audio tap thread.
    func process(samples: UnsafePointer<Float>, count: Int, sampleRate: Double, uptimeNs: UInt64) -> Event {
        guard count > 0, sampleRate > 0 else { return .none }
        return lock.withLock {
            // Simple 1-pole DC blocker (~85Hz HPF) + 1-pole LPF (~3.4kHz) isolating human voice band.
            let dt = 1.0 / sampleRate
            let rcLow = 1.0 / (2.0 * Double.pi * 3400.0)
            let alphaLow = Float(dt / (rcLow + dt))

            var broadbandSq: Double = 0
            var voiceBandSq: Double = 0
            var prev = prevSample
            var lp = lpState

            let strideStep = count > 2048 ? 2 : 1
            var sampled = 0
            var i = 0
            while i < count {
                let x = samples[i]
                broadbandSq += Double(x * x)
                let hp = x - prev * 0.96
                prev = x
                lp += alphaLow * (hp - lp)
                voiceBandSq += Double(lp * lp)
                sampled += 1
                i += strideStep
            }
            prevSample = prev
            lpState = lp

            let denom = Double(max(sampled, 1))
            let totalRMS = sqrt(broadbandSq / denom)
            let voiceRMS = sqrt(voiceBandSq / denom)
            let bandRatio = totalRMS > 1e-6 ? min(1.0, voiceRMS / totalRMS) : 0.0

            return advance(voiceRMS: voiceRMS, bandRatio: bandRatio, uptimeNs: uptimeNs)
        }
    }

    /// Deterministic testable entrypoint for synthetic frame sequences.
    func processMetrics(voiceRMS: Double, bandRatio: Double = 0.85, uptimeNs: UInt64) -> Event {
        lock.withLock {
            advance(voiceRMS: voiceRMS, bandRatio: bandRatio, uptimeNs: uptimeNs)
        }
    }

    private func advance(voiceRMS: Double, bandRatio: Double, uptimeNs: UInt64) -> Event {
        let threshold = max(config.minVoiceRMS, noiseFloor * config.snrLinearThreshold)
        let isVoiceLike = voiceRMS >= threshold && bandRatio >= config.minVoiceBandRatio

        if !speechActive {
            if isVoiceLike {
                if consecutiveVoiceFrames == 0 { onsetCandidateTicks = uptimeNs }
                consecutiveVoiceFrames += 1
                if consecutiveVoiceFrames >= config.onsetConsecutiveFrames {
                    speechActive = true
                    silenceStartNs = 0
                    prefetchFiredForUtterance = false
                    let startedAt = onsetCandidateTicks > 0 ? onsetCandidateTicks : uptimeNs
                    return .speechStarted(startedAt)
                }
            } else {
                consecutiveVoiceFrames = 0
                onsetCandidateTicks = 0
                let clamped = min(config.maxNoiseFloor, max(config.minNoiseFloor, voiceRMS))
                noiseFloor = noiseFloor * (1.0 - config.noiseFloorEMAAlpha) + clamped * config.noiseFloorEMAAlpha
            }
            return .none
        }

        // Speech is active: track silence for 160ms zero-cost prefetch & 300ms speech end.
        let sustainThreshold = max(config.minVoiceRMS * 0.72, noiseFloor * (config.snrLinearThreshold * 0.70))
        if voiceRMS >= sustainThreshold && bandRatio >= config.minVoiceBandRatio * 0.8 {
            silenceStartNs = 0
            return .none
        }

        if silenceStartNs == 0 {
            silenceStartNs = uptimeNs
            return .none
        }
        let silentFor = uptimeNs >= silenceStartNs ? (uptimeNs - silenceStartNs) : 0
        if !prefetchFiredForUtterance && silentFor >= config.silencePrefetchNs {
            prefetchFiredForUtterance = true
            return .silencePrefetch(uptimeNs)
        }
        if silentFor >= config.offsetSilenceNs {
            speechActive = false
            consecutiveVoiceFrames = 0
            silenceStartNs = 0
            prefetchFiredForUtterance = false
            onsetCandidateTicks = 0
            return .speechEnded(uptimeNs)
        }
        return .none
    }
}

// MARK: - Soft-Freeze, Drag-Protection & 2-Strike Speaker Backoff State Machine

/// Governs L0 acoustic soft-freeze for non-WebRTC WS/HTTP ASR sessions:
/// 1. Never breaks an active drag/mouse-down (`hasHeldInput == true`); defers freeze until `mouseUp`.
/// 2. Auto-resumes after 380ms if no ASR partial appears (cough / keystroke / transient noise).
/// 3. After 2 false freezes in the same task, degrades to L1 partial-only freeze (prevents speaker starvation).
/// 4. Tracks accurate monotonic `speechStartedTicks` for `DestructiveGuard`'s 800ms causal window.
struct SoftFreezeController: Sendable {
    enum ActivityAction: Equatable, Sendable {
        case none
        case softFreeze
        case refreshSoftFreeze
        case deferAfterGesture
        case scheduleNoiseCheck
        case ignoreDegraded
    }

    static let maxFalseFreezesBeforeBackoff = 2
    static let noiseRecoveryDelayMs = 380

    private(set) var falseFreezeCount = 0
    private(set) var degradedToPartialOnly = false
    private(set) var softFrozenByAcoustic = false
    private(set) var deferredFreezeAfterGesture = false
    private(set) var sawPartialSinceFreeze = false
    private(set) var speechStartedTicks: UInt64?

    mutating func resetForNewTask() {
        falseFreezeCount = 0
        degradedToPartialOnly = false
        softFrozenByAcoustic = false
        deferredFreezeAfterGesture = false
        sawPartialSinceFreeze = false
    }

    mutating func resetSession() {
        resetForNewTask()
        speechStartedTicks = nil
    }

    /// Consumes the captured acoustic speech start ticks for the newly dispatched utterance.
    mutating func consumeSpeechStartTicks(continuingAt next: UInt64? = nil) -> UInt64? {
        defer { speechStartedTicks = next }
        return speechStartedTicks
    }

    mutating func handleSpeechActivity(
        active: Bool,
        ticks: UInt64,
        busy: Bool,
        hasHeldInput: Bool,
        protectsDictation: Bool
    ) -> ActivityAction {
        if active {
            if speechStartedTicks == nil {
                speechStartedTicks = ticks
            }
            guard busy, !protectsDictation else { return .none }
            if degradedToPartialOnly { return .ignoreDegraded }
            if hasHeldInput {
                deferredFreezeAfterGesture = true
                return .deferAfterGesture
            }
            if !softFrozenByAcoustic {
                softFrozenByAcoustic = true
                sawPartialSinceFreeze = false
                return .softFreeze
            }
            return .refreshSoftFreeze
        } else {
            deferredFreezeAfterGesture = false
            if softFrozenByAcoustic && !sawPartialSinceFreeze {
                return .scheduleNoiseCheck
            }
            return .none
        }
    }

    /// Invoked immediately after a drag / mouseUp gesture finishes.
    mutating func handleGestureReleased(busy: Bool) -> Bool {
        guard deferredFreezeAfterGesture else { return false }
        deferredFreezeAfterGesture = false
        guard busy, !degradedToPartialOnly, !softFrozenByAcoustic else { return false }
        softFrozenByAcoustic = true
        sawPartialSinceFreeze = false
        return true
    }

    /// Invoked on every non-empty `onPartial` / `onUncommittedPartial`.
    /// Returns `true` when the task was degraded to L1-only mode and this partial should now freeze the gate.
    /// Respects active drag/stroke gestures (`hasHeldInput == true`) by deferring freeze until mouseUp.
    mutating func handlePartialText(_ text: String, busy: Bool, hasHeldInput: Bool = false, protectsDictation: Bool) -> Bool {
        let trimmed = text.trimmed
        guard !trimmed.isEmpty else { return false }
        sawPartialSinceFreeze = true
        guard busy, !protectsDictation, degradedToPartialOnly, !softFrozenByAcoustic else { return false }
        if SpeechBargeIn.isStop(trimmed, partial: true) || SpokenEdit.begins(trimmed) || trimmed.count >= 2 {
            if hasHeldInput {
                deferredFreezeAfterGesture = true
                return false
            }
            softFrozenByAcoustic = true
            return true
        }
        return false
    }

    /// Invoked 380ms after speech offset if no valid ASR partial arrived.
    /// Returns `true` when `LiveDispatchGate.resume()` should be triggered.
    mutating func evaluateNoiseTimeout() -> Bool {
        guard softFrozenByAcoustic, !sawPartialSinceFreeze else { return false }
        softFrozenByAcoustic = false
        falseFreezeCount += 1
        if falseFreezeCount >= Self.maxFalseFreezesBeforeBackoff {
            degradedToPartialOnly = true
        }
        return true
    }

    /// Invoked when a finalized utterance turns out to be ambient noise / ignored narration while busy.
    mutating func recordAmbientIgnored(busy: Bool) {
        let wasSoftFrozen = softFrozenByAcoustic
        softFrozenByAcoustic = false
        deferredFreezeAfterGesture = false
        sawPartialSinceFreeze = false
        guard busy, wasSoftFrozen else { return }
        falseFreezeCount += 1
        if falseFreezeCount >= Self.maxFalseFreezesBeforeBackoff {
            degradedToPartialOnly = true
        }
    }

    /// Invoked when an utterance is settled as a genuine user command/interruption.
    mutating func clearFreezeOnCommand() {
        softFrozenByAcoustic = false
        deferredFreezeAfterGesture = false
        sawPartialSinceFreeze = false
    }
}

// MARK: - Phase-Split Busy Interruption Router & Single-Hop Parked Arbiter

/// Decides how to handle a finalized user utterance arriving while a non-WebRTC task is `busy`:
/// - `SpeechBargeIn` stop phrase -> 0ms hard stop
/// - `plannerInFlight == true` (no physical side effects yet for step N) -> Optimistic Preemptive Replan
///   (cancels in-flight VLM and merges `[activeGoal + checkpoint + utterance]` into ONE request)
/// - `plannerInFlight == false` (action parked at `LiveDispatchGate` or between steps) -> Single-hop
///   non-thinking fast-VL arbitration (`ignore_resume`, `answer_and_resume`, `queue_followup`, `steer`, `pause`, `cancel`).
enum BusyInterruptionRouter {
    enum Route: Equatable, Sendable {
        case hardStop
        case optimisticPreemptiveReplan(mergedGoal: String)
        case parkedArbitration
        case nonUrgentWhilePlanning
    }

    static func isUrgentSteerIntent(_ raw: String) -> Bool {
        let trimmed = raw.trimmed
        guard !trimmed.isEmpty else { return false }
        if trimmed.contains("?") || trimmed.contains("？") { return false }
        let stripped = trimmed.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard !stripped.isEmpty else { return false }
        let questionSuffixes = ["吗", "呢", "么"]
        if questionSuffixes.contains(where: { stripped.hasSuffix($0) }) || stripped.contains("吗") {
            return false
        }
        let questionMarkers = [
            "什么", "怎么", "为什么", "第几", "是不是", "有没有",
            "能不能", "可以吗", "看到了吗", "多少", "在干嘛", "好了吗", "卡住了吗"
        ]
        if questionMarkers.contains(where: { stripped.contains($0) }) {
            return false
        }
        let nonUrgentExclusions = [
            "不是因为", "不是那个意思", "不是这个意思", "不是这个问题", "不是那个问题",
            "不是这样", "不对劲", "不对吧", "不要太", "不用谢", "不用管",
            "它自己", "真好", "太棒", "不错", "厉害", "哈哈", "哎呀"
        ]
        if nonUrgentExclusions.contains(where: { stripped.contains($0) }) {
            return false
        }
        let urgentMarkers = [
            "说错", "我说错", "纠正", "点错了", "发错了", "点别的", "点另一个",
            "不对，", "不对,", "不对 ", "不对。", "不是这个", "不是那个", "不是它",
            "别点", "别再", "别发", "别删", "别关", "先别",
            "不要点", "不要发", "不要关", "不要删", "不要改", "不要搜", "不要打开",
            "不用点", "不用搜", "不用打开",
            "换成", "换个", "换一个", "换人", "换对象", "换掉", "换第", "换一下", "换用",
            "改成", "改为", "改搜", "改点", "改用", "改第", "改一下", "改做",
            "重新", "重来", "重做", "重搜", "跳过",
            "点旁边", "点那个", "点右边", "点左边", "点上面", "点下面",
            "直接开始", "现在按"
        ]
        return urgentMarkers.contains(where: { trimmed.contains($0) })
    }

    static func route(utterance: String, plannerInFlight: Bool, activeGoal: String, executedSteps: Int) -> Route {
        let clean = utterance.trimmed
        if SpeechBargeIn.isStop(clean, partial: false) {
            return .hardStop
        }
        if plannerInFlight {
            guard isUrgentSteerIntent(clean) else {
                return .nonUrgentWhilePlanning
            }
            let progressNote = executedSteps > 0
                ? "（当前任务已执行 \(executedSteps) 步，切勿重复已生效动作）"
                : ""
            let merged = """
            原目标：\(activeGoal)\(progressNote)
            用户刚刚实时插话（最高优先级）：\(clean)
            请结合最新画面一次性判断：若用户在改口或下达新目标则按新目标推进；若只是看屏提问或状态询问则直接回答；若属于无关视频台词或杂音则按原目标继续。
            """
            return .optimisticPreemptiveReplan(mergedGoal: merged)
        }
        return .parkedArbitration
    }
}

/// Structured result of single-hop non-thinking arbitration when an action is parked at `LiveDispatchGate`.
struct ParkedArbiterDecision: Equatable, Sendable {
    enum Kind: String, Sendable {
        case ignoreResume = "ignore_resume"
        case answerAndResume = "answer_and_resume"
        case queueFollowup = "queue_followup"
        case steer = "steer"
        case pause = "pause"
        case cancel = "cancel"
    }

    let kind: Kind
    let reply: String
    let newGoal: String?
    let firstAction: Action?

    static let systemPrompt = """
    你是 macOS 桌面助手的实时插话仲裁器。后台任务刚算好下一步操作并暂时冻结在派发门前，用户刚刚插了一句话。
    你必须结合最新屏幕截图、原任务进度和用户新话语，仅输出一个纯 JSON 对象（不要 Markdown 代码块、不要多余文字）：
    {"decision":"ignore_resume|answer_and_resume|queue_followup|steer|pause|cancel","reply":"可选简短中文答复","new_goal":"仅 queue_followup 或 steer 填写合并后的清晰目标","first_action":null}
    判定准则：
    1) ignore_resume：视频外放台词、广告旁白、自言自语或无冲突感叹 → 恢复放行原动作；
    2) answer_and_resume：纯看屏提问或询问进度（如「现在第几集了」「卡住了吗」），填简短 reply → 气泡回复并恢复放行原动作；
    3) queue_followup：顺承追加的下一步（如「然后把声音调大」），填 new_goal → 放行当前步并排队新目标；
    4) steer：改口、纠偏、换目标（如「不对点旁边灰色那个」「换第1100集」），填合并后的 new_goal；若最新画面清晰可见改口后的第一步操作，可在 first_action 中直接给出单个标准 operate JSON（如 {"kind":"click","x":500,"y":500,"button":"left","count":1}），否则填 null；
    5) pause / cancel：明确要求暂停或取消当前任务。
    """

    static func parse(_ raw: String) -> ParkedArbiterDecision? {
        var text = raw.trimmed
        if text.hasPrefix("```") {
            var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if lines.first?.hasPrefix("```") == true { lines.removeFirst() }
            if lines.last?.trimmed == "```" { lines.removeLast() }
            text = lines.joined(separator: "\n").trimmed
        }
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}") else { return nil }
        let jsonSlice = String(text[start...end])
        guard let data = jsonSlice.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rawDecision = (obj["decision"] as? String)?.trimmed.lowercased(),
              let kind = Kind(rawValue: rawDecision) else { return nil }

        let reply = ((obj["reply"] as? String) ?? "").redacted.trimmed
        let newGoal = ((obj["new_goal"] as? String) ?? "").redacted.trimmed
        var parsedAction: Action? = nil
        if kind == .steer, let actionObj = obj["first_action"] as? [String: Any],
           let actionData = try? JSONSerialization.data(withJSONObject: actionObj, options: [.withoutEscapingSlashes]),
           let actionText = String(data: actionData, encoding: .utf8) {
            parsedAction = try? Core.parse(actionText)
        }
        return ParkedArbiterDecision(
            kind: kind,
            reply: reply,
            newGoal: newGoal.isEmpty ? nil : newGoal,
            firstAction: parsedAction
        )
    }
}

// MARK: - Hot vs Cold Attention Gate (Zero Verb-Whitelist Filtering in Hot Context)

/// Replaces hardcoded verb-whitelist rejection in hot conversational context while protecting
/// cold-start idle listening from ambient TV/video narration hallucinations on third-party VLMs.
enum VoiceAttentionGate {
    static let hotContextWindowSeconds: TimeInterval = 30

    static func isHotContext(
        busy: Bool,
        hasPendingApproval: Bool,
        awaitingQuestionReply: Bool,
        secondsSinceLastInteraction: TimeInterval,
        isPTT: Bool
    ) -> Bool {
        busy || hasPendingApproval || awaitingQuestionReply || isPTT || secondsSinceLastInteraction < hotContextWindowSeconds
    }

    /// True when the foreground or active app metadata suggests ambient media playback
    /// (purely derived from generic macOS LaunchServices category metadata, zero app hardcoding).
    static func ambientMediaLikely(frontApp: AppTarget?, runningApps: [AppTarget]) -> Bool {
        let mediaTokens = ["video", "music", "entertainment", "movie", "audio"]
        func isMediaApp(_ app: AppTarget) -> Bool {
            app.capabilities.hints.contains { hint in
                let lower = hint.lowercased()
                return mediaTokens.contains { lower.contains($0) }
            }
        }
        if let frontApp, isMediaApp(frontApp) { return true }
        return runningApps.contains(where: isMediaApp)
    }

    /// Cold-start ambiguity guard: only triggers when NOT in hot context, ambient media is active,
    /// the utterance is short/ambiguous without explicit assistant/action reference, and the model
    /// proposes a side-effect desktop click/text whose target bears zero overlap with the utterance.
    static func shouldConfirmColdStartSideEffect(
        isHotContext: Bool,
        ambientMediaActive: Bool,
        utterance: String,
        action: Action,
        targetLabel: String?
    ) -> Bool {
        guard !isHotContext, ambientMediaActive, action.effect else { return false }
        let normUtterance = TranscriptCursor.normalized(utterance)
        guard normUtterance.count <= 14 else { return false }
        // Explicit assistant address or unambiguous desktop command passes immediately.
        let explicitSignals = ["帮我", "请你", "麻烦", "打开", "关闭", "关掉", "搜索", "搜一下", "点击", "点开", "输入", "播放", "暂停", "切换", "返回", "刷新", "滚动", "放大", "缩小"]
        if explicitSignals.contains(where: { normUtterance.contains($0) }) { return false }
        if let targetLabel, !targetLabel.trimmed.isEmpty {
            let normTarget = TranscriptCursor.normalized(targetLabel)
            if !normTarget.isEmpty && (normUtterance.contains(normTarget) || normTarget.contains(normUtterance)) {
                return false
            }
        }
        return [.click, .clickElement, .text, .drag, .stroke, .shell].contains(action.kind)
    }
}
