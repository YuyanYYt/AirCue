package com.aircue.android.engine

import com.aircue.android.model.ApiProtocol
import com.aircue.android.model.ModelPromptBuilder
import com.aircue.android.model.ModelTransportException
import com.aircue.android.model.RateLimitException
import com.aircue.android.safety.Action
import com.aircue.android.safety.ActionValidator
import com.aircue.android.safety.CloseIdempotencyGuard
import com.aircue.android.safety.CloseSnapshot
import com.aircue.android.safety.CoordinateMapper
import com.aircue.android.safety.CoordinateMode
import com.aircue.android.safety.DestructiveGuard
import com.aircue.android.safety.GlobalActionType
import com.aircue.android.safety.IntRect
import com.aircue.android.safety.PasswordManagerBlocklist
import com.aircue.android.safety.PlatformFrame
import com.aircue.android.safety.PromptSanitizer
import com.aircue.android.safety.ReadBudget
import com.aircue.android.safety.RedCrossSpec
import com.aircue.android.safety.ReviewContext
import com.aircue.android.safety.ReviewResult
import com.aircue.android.safety.ReviewVerdict
import com.aircue.android.safety.RiskPolicy
import com.aircue.android.safety.ScreenGeometry
import com.aircue.android.safety.TextSecurity
import com.aircue.android.safety.ValidationResult
import com.aircue.android.safety.WindowSnapshot
import com.aircue.android.telemetry.CaptureSource
import com.aircue.android.telemetry.FrameDeltaGate
import com.aircue.android.telemetry.LatencyStage
import com.aircue.android.telemetry.LatencyTimeline
import com.aircue.android.telemetry.MetricsSnapshot
import com.aircue.android.telemetry.NanoClock
import com.aircue.android.telemetry.WallClock
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.flow.updateAndGet
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeoutOrNull
import java.io.Closeable
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.roundToInt

/**
 * Pure-Kotlin ports decouple `engine/` from concrete `model/` & `voice/` clients so
 * `AirCueSession` runs 100% deterministically in pure-JVM integration tests.
 */

data class PlannedModelStep(
    val actions: List<Action>,
    val rawAssistantReply: String,
    val spokeText: String? = null,
    val finishReason: String = "stop",
    val promptTokens: Long = 0L,
    val completionTokens: Long = 0L,
    val cachedPromptTokens: Long = 0L,
    val cacheMissTokens: Long? = null,
    val usageAvailable: Boolean = false,
    val ttftMs: Long = 0L,
    val isVoiceChannel: Boolean = false,
    val targetLabel: String? = null,
)

data class ModelStepRequest(
    val kvSnapshot: SharedVisionKVSession.KvSnapshot,
    val geometry: ScreenGeometry,
    val coordinateMode: CoordinateMode,
    val isReflection: Boolean,
    val guideMode: Boolean,
    val hasWindowElements: Boolean,
    val isFocusedMultiLine: Boolean = false,
    val allowMicroBatch: Boolean = false,
    val isFollowUpKV: Boolean = false,
)

fun interface SessionModelPlanner {
    suspend fun planStep(request: ModelStepRequest): PlannedModelStep
}

sealed interface SessionLocalProposal {
    data class ActionProposal(val action: Action, val reason: String) : SessionLocalProposal
    data class DeviceProposal(val control: DeviceControlType, val reason: String) : SessionLocalProposal
}

fun interface SessionLocalPlanner {
    fun tryPlan(utterance: String, snapshot: WindowSnapshot?): SessionLocalProposal?
    fun onScrollExecuted(action: Action.Scroll, snapshot: WindowSnapshot?) {}
    fun resetContinuation() {}
}

interface SessionVoicePort {
    fun startListening()
    fun stopListening()
    fun setHardMuted(muted: Boolean, reason: String)
    fun speakFeedback(text: String)
    fun stopSpeaking()
    fun setOutputMuted(muted: Boolean) {}
}

interface SessionProfilePort {
    fun loadUiState(): ModelConfigUiState
    fun activeCoordinateMode(): CoordinateMode
    fun activeModelSignature(): SharedVisionKVSession.KvSignature
    fun activeAuthMode(): String? = null
    fun isGuideModeSupported(): Boolean = true
    fun isStrictMode(): Boolean
    fun isControlledPasteEnabled(): Boolean
    fun isDualBrainEnabled(): Boolean
    fun isOutputMuted(): Boolean = false
    fun setOutputMutedPref(muted: Boolean) {}
    fun maxImageEdge(): Int
    fun jpegQuality(): Int
    fun saveProfile(draft: ProfileEditDraft): ModelConfigUiState
    fun createBlankProfile(): ModelConfigUiState
    fun duplicateActiveProfile(): ModelConfigUiState
    fun deleteProfile(name: String): ModelConfigUiState
    fun switchProfile(name: String): ModelConfigUiState
    fun toggleCoordinateMode(mode: CoordinateMode): ModelConfigUiState
    fun selectProvider(providerId: String): ModelConfigUiState = loadUiState()
    fun migrateArkSpeechToOfficial(): ModelConfigUiState = loadUiState()
    suspend fun loginChatGptSubscription(fresh: Boolean = false): ModelConfigUiState = loadUiState()
    fun cancelChatGptLogin(): ModelConfigUiState = loadUiState()
    suspend fun logoutChatGptSubscription(): ModelConfigUiState = loadUiState()
    suspend fun refreshChatGptModels(): ModelConfigUiState = loadUiState()
    fun addMemory(content: String): ModelConfigUiState
    fun deleteMemory(id: String): ModelConfigUiState
    fun clearMemories(): ModelConfigUiState
    fun memoryPromptSummary(): String = ""
    fun installedAppLabels(): List<String> = emptyList()
}

/**
 * Core orchestration engine for AirCue Android.
 *
 * Enforces RFC-v2 invariants:
 * - Single mutating [actionMutex] guarantees at most 1 action alters the screen at any instant.
 * - Monotonic [sessionEpoch] & [steeringRevision] bumped synchronously BEFORE cancelling jobs.
 * - `HARD_BLOCK` (lockscreen, `FLAG_SECURE`, `isPassword`, vaults/banks/2FA) hard-mutes audio,
 *   purges [VoiceOnsetTimeline], cancels active runs, and can NEVER be overridden by `userConfirmed`.
 * - `CONFIRM_OR_PAUSE` apps disable timeline caching by default and surface an amber privacy badge.
 * - [ActionBatch] re-runs [DestructiveGuard.review] on a fresh [WindowSnapshot] before every step.
 * - Never swallows [CancellationException].
 */
class AirCueSession(
    private val captureProvider: ScreenCaptureProvider,
    private val actionExecutor: ActionExecutor,
    private val overlayController: OverlayController,
    private val systemGuard: SystemGuardListener,
    private val permissionNavigator: PermissionNavigator,
    private val telemetry: LatencyTimeline,
    private val modelPlanner: SessionModelPlanner,
    private val localPlanner: SessionLocalPlanner = SessionLocalPlanner { _, _ -> null },
    private val voicePort: SessionVoicePort? = null,
    private val profilePort: SessionProfilePort? = null,
    private val nanoClock: NanoClock = NanoClock.SYSTEM,
    private val wallClock: WallClock = WallClock.SYSTEM,
    private val workerDispatcher: CoroutineDispatcher = Dispatchers.Default,
    private val maxStepsPerRun: Int = DEFAULT_MAX_STEPS,
    private val confirmTimeoutMs: Long = DEFAULT_CONFIRM_TIMEOUT_MS,
    private val idleWaiter: IdleWaiter = IdleWaiter(nanoClock = { nanoClock.nowNanos() }),
    private val customHardBlockPackages: Set<String> = emptySet(),
    private val voiceOnsetTimeline: VoiceOnsetTimeline = VoiceOnsetTimeline(
        nanoClock = nanoClock,
        frameDeltaGate = telemetry.frameDeltaGate,
        isScreenLockedProvider = { systemGuard.state.value.isScreenLocked || systemGuard.state.value.isScreenOff },
        isSecureContextProvider = { false },
        allowConfirmOrPauseCaching = false,
        customHardBlockPackages = customHardBlockPackages
    ),
    private val sharedKv: SharedVisionKVSession = SharedVisionKVSession(),
    private val dualBrain: DualBrainCoordinator = DualBrainCoordinator(),
    private val onStopMicAndFgs: (() -> Unit)? = null,
    private val onClearDiskLogs: (() -> Unit)? = null,
    private val onSpeakFeedback: ((String) -> Unit)? = null,
    private val isLongTermMemoryEnabled: () -> Boolean = { true },
    private val onAwaitStartListening: (suspend () -> Boolean)? = null,
    private val everydayPrivacyPauseEnabled: Boolean = true,
    externalScope: CoroutineScope? = null,
    private val onSpeakFeedbackGuarded: ((String, () -> Boolean) -> Unit)? = null,
) : EngineUiController, Closeable {

    private val ownsScope = externalScope == null
    private val scope: CoroutineScope = externalScope ?: CoroutineScope(SupervisorJob() + workerDispatcher)

    private val actionMutex = Mutex()
    private val sessionEpoch = AtomicLong(0L)
    private val steeringRevision = AtomicLong(0L)
    private val abortRevision = AtomicLong(0L)
    private val ttsInterruptSeq = AtomicLong(0L)
    private val isBusyOrQueued = AtomicBoolean(false)
    private val dictationProtected = AtomicBoolean(false)
    private val runLock = Any()
    private val pillLock = Any()
    private var activeRunJob: Job? = null
    private var listeningStartJob: Job? = null
    private var calibrationClearJob: Job? = null
    private var calibrationOverlayActive: Boolean = false
    private val calibrationSeq = AtomicLong(0L)
    private val listeningToggleSeq = AtomicLong(0L)
    private var pendingConfirmDeferred: CompletableDeferred<Boolean>? = null
    private val continuationQueue = ArrayDeque<QueuedContinuation>(MAX_CONTINUATION_QUEUE)
    private val completedSubgoals = mutableListOf<String>()
    private val utteranceSeq = AtomicLong(0L)
    @Volatile private var activeTurnId: Long = 0L
    @Volatile private var activeGoalText: String? = null
    @Volatile private var lastNonWaitActionNanos: Long? = null
    @Volatile private var lastObservedGeometry: ScreenGeometry? = null
    @Volatile private var lastActionRedCross: com.aircue.android.safety.RedCrossAnchor? = null
    @Volatile private var lastStepProgressed: Boolean = true
    @Volatile private var previousFrameJpeg: ByteArray? = null
    @Volatile private var previousFrameSize: Pair<Int, Int>? = null
    @Volatile private var lastActionUnitPoint: Pair<Int, Int>? = null
    @Volatile private var lastActionTargetLabel: String = ""
    @Volatile private var lastActionWasAlreadyFocusedEditable: Boolean = false
    @Volatile private var lastActionBeforeToggleDigest: Int = 0
    @Volatile private var kvSentPrefsGen: Long = -1L
    @Volatile private var kvSentAppsGen: Long = -1L
    @Volatile private var pendingVoiceWindow: PendingVoiceWindow? = null
    @Volatile private var hardMutedByPrivacy: Boolean = false
    @Volatile private var blockedBySystemGuard: Boolean = false
    @Volatile private var blockedByFrameSurface: Boolean = false
    @Volatile private var lastGuardActivePackage: String = ""
    @Volatile private var lastRecordedKvResets: Int = 0
    @Volatile private var lastKvSignature: SharedVisionKVSession.KvSignature? = null
    private val closeGuard = CloseIdempotencyGuard()
    private val cycleDetector = FastBurstCycleDetector()
    private val deadPointGuard = DeadPointGuard()
    private val visibleTextCache = VisibleTextCache()

    private val _homeState = MutableStateFlow(HomeUiState(isMuted = profilePort?.isOutputMuted() == true))
    override val homeState: StateFlow<HomeUiState> = _homeState.asStateFlow()

    private val _permissionsState = MutableStateFlow(PermissionHealthState())
    override val permissionsState: StateFlow<PermissionHealthState> = _permissionsState.asStateFlow()

    private val _modelConfigState = MutableStateFlow(profilePort?.loadUiState() ?: ModelConfigUiState())
    override val modelConfigState: StateFlow<ModelConfigUiState> = _modelConfigState.asStateFlow()

    private val _diagnosticsState = MutableStateFlow(DiagnosticsUiState())
    override val diagnosticsState: StateFlow<DiagnosticsUiState> = _diagnosticsState.asStateFlow()

    private val _steeringPillState = MutableStateFlow(SteeringPillState(isMuted = profilePort?.isOutputMuted() == true))
    override val steeringPillState: StateFlow<SteeringPillState> = _steeringPillState.asStateFlow()

    private val _pendingConfirm = MutableStateFlow<SafetyConfirmCardUi?>(null)
    override val pendingConfirm: StateFlow<SafetyConfirmCardUi?> = _pendingConfirm.asStateFlow()

    val currentEpoch: Long get() = sessionEpoch.get()
    val currentSteeringRevision: Long get() = steeringRevision.get()
    val timelineCacheSize: Int get() = voiceOnsetTimeline.sceneCount
    val isListening: Boolean get() = _homeState.value.isListening

    private val observerJob: Job
    private val metricsJob: Job

    init {
        sharedKv.setCompactionAnchorProviderIfUnset { activeGoalText }
        voicePort?.setOutputMuted(_homeState.value.isMuted)
        syncProfileState(_modelConfigState.value)
        observerJob = scope.launch {
            systemGuard.state.collect { snap ->
                handleSystemGuardUpdate(snap)
            }
        }
        metricsJob = scope.launch {
            telemetry.snapshot.collect { snap ->
                val ui = mapMetricsToUi(snap)
                _diagnosticsState.value = ui
            }
        }
    }

    override fun close() {
        cancelPendingListeningStart()
        onClearCalibrationOverlay()
        bumpEpochAndAbortLocked(SessionPhase.IDLE, "会话已关闭", keepListening = false)
        voiceOnsetTimeline.purge()
        sharedKv.reset()
        observerJob.cancel()
        metricsJob.cancel()
        if (ownsScope) {
            scope.cancel()
        }
    }

    /**
     * Synchronously interrupts any active or queued TTS playback (e.g. non-echo
     * `LivePartial >= 2` chars) without aborting the active automation task.
     */
    fun interruptTtsForBargeIn() {
        ttsInterruptSeq.incrementAndGet()
        voicePort?.stopSpeaking()
    }

    /**
     * Synchronous partial-stop hook wired directly inside `VoiceTranscriptProcessor`'s serial lock
     * so `sessionEpoch` advances BEFORE the next ASR packet can arrive (RFC-v2 §4.3).
     */
    fun handlePartialStopSync(stopPhrase: String, token: Long, onsetNanos: Long): Boolean {
        if (dictationProtected.get()) return false
        val stopAnchorStart = nanoClock.nowNanos()
        ttsInterruptSeq.incrementAndGet()
        voicePort?.stopSpeaking()
        val handles: AbortHandles
        val abortEpoch: Long
        val expectedAbortRev: Long
        synchronized(runLock) {
            if (!isBusyOrQueued.get()) return false
            handles = detachForAbortLocked()
            abortEpoch = sessionEpoch.get()
            expectedAbortRev = abortRevision.get()
        }
        handles.confirmToCancel?.complete(false)
        handles.jobToCancel?.cancel()
        val keepListening = _homeState.value.isListening
        val msg = "已急停（$stopPhrase），继续聆听"
        scope.launch {
            performAbortSideEffects(
                nextPhase = SessionPhase.EMERGENCY_STOP,
                message = msg,
                keepListening = keepListening,
                expectedEpoch = abortEpoch,
                expectedAbortRev = expectedAbortRev,
            )
        }
        val stopDuration = (nanoClock.nowNanos() - stopAnchorStart).coerceAtLeast(0L)
        telemetry.recordDurationNanos(
            stage = LatencyStage.T3_BARGE_IN_STOP,
            durationNanos = stopDuration,
            outcome = "partial_stop",
            details = mapOf("token" to token.toString(), "onset_delta_ms" to ((stopAnchorStart - onsetNanos) / 1_000_000L).toString())
        )
        return true
    }

    fun onVoicePartial(tail: String) {
        val redacted = TextSecurity.redactSensitive(tail)
        _homeState.update { it.copy(heardPartial = redacted) }
        pushSteeringPill { it.copy(heardPartial = redacted) }
    }

    fun onVoiceSpeechActivity(active: Boolean, onsetNanos: Long) {
        if (active) {
            voiceOnsetTimeline.noteVoiceActivity(onsetNanos)
            val snap = systemGuard.state.value
            if (!snap.isScreenLocked && !snap.isScreenOff &&
                !PasswordManagerBlocklist.shouldDisableTimelineCache(snap.activePackage, snap.activeActivity, snap.activeWindowTitle, customHardBlockPackages)
            ) {
                telemetry.frameDeltaGate.noteVoiceActivity(onsetNanos)
            }
        }
    }

    fun onVoiceMicLevel(level: Float) {
        val clamped = level.coerceIn(0f, 1f)
        pushSteeringPill { it.copy(micLevel = clamped) }
    }

    fun onMicPreempted(exhausted: Boolean, message: String) {
        val safe = TextSecurity.redactSensitive(message)
        _permissionsState.update { it.copy(micPreemptedWarning = true) }
        if (exhausted) {
            cancelPendingListeningStart()
            stopMicAndFgs()
            val nextPhase = synchronized(runLock) {
                val phase = if (isBusyOrQueued.get()) _homeState.value.sessionPhase else SessionPhase.IDLE
                _homeState.update { it.copy(flashMessage = safe, isListening = false, sessionPhase = phase) }
                phase
            }
            pushSteeringPill { it.copy(micPreemptedWarning = true, bubbleReply = safe, phase = nextPhase) }
        } else {
            pushSteeringPill { it.copy(micPreemptedWarning = true, bubbleReply = safe) }
        }
    }

    /** Notification action: abort active task, stop mic & FGS, mark listening off and EMERGENCY_STOP. */
    fun onNotificationEmergencyStop(onsetNanos: Long = nanoClock.nowNanos()) {
        val anchor = telemetry.startAnchor()
        cancelPendingListeningStart()
        bumpEpochAndAbortLocked(
            SessionPhase.EMERGENCY_STOP,
            "已急停，所有动作已冻结",
            keepListening = false,
            stopVoiceInAbort = false,
        )
        stopMicAndFgs()
        val stopDuration = (nanoClock.nowNanos() - anchor.startNanos).coerceAtLeast(0L)
        telemetry.recordDurationNanos(
            stage = LatencyStage.T3_BARGE_IN_STOP,
            durationNanos = stopDuration,
            outcome = "notification_stop",
            details = mapOf("onset_delta_ms" to ((anchor.startNanos - onsetNanos).coerceAtLeast(0L) / 1_000_000L).toString())
        )
    }

    /** Notification action: stop mic & FGS and clear listening state without cancelling an unrelated task. */
    fun onNotificationStopVoice() {
        cancelPendingListeningStart()
        stopMicAndFgs()
        val nextPhase = synchronized(runLock) {
            val phase = if (isBusyOrQueued.get()) _homeState.value.sessionPhase else SessionPhase.IDLE
            _homeState.update { it.copy(isListening = false, sessionPhase = phase) }
            phase
        }
        pushSteeringPill { it.copy(phase = nextPhase) }
    }

    /**
     * Idempotent cleanup invoked when the foreground voice service is destroyed externally.
     * Only clears listening state if listening or start-pending, and NEVER calls `stopService`.
     */
    fun onVoiceServiceDestroyed() {
        val jobToCancel: Job?
        val phaseAfter: SessionPhase?
        synchronized(runLock) {
            val pending = listeningStartJob?.isActive == true
            val listening = _homeState.value.isListening
            if (!pending && !listening) {
                jobToCancel = null
                phaseAfter = null
            } else {
                listeningToggleSeq.incrementAndGet()
                jobToCancel = listeningStartJob
                listeningStartJob = null
                val nextPhase = if (isBusyOrQueued.get()) _homeState.value.sessionPhase else SessionPhase.IDLE
                _homeState.update { it.copy(isListening = false, sessionPhase = nextPhase) }
                phaseAfter = nextPhase
            }
        }
        jobToCancel?.cancel()
        if (phaseAfter != null) {
            pushSteeringPill { it.copy(phase = phaseAfter) }
        }
    }

    /**
     * Entry point for finalized voice clauses or text instructions (steering supersedes active run).
     */
    fun submitUtterance(
        rawUtterance: String,
        onsetNanos: Long = nanoClock.nowNanos(),
        endNanos: Long = onsetNanos,
        isContinuation: Boolean = false,
        fromVoice: Boolean = true
    ) {
        val clean = rawUtterance.trim()
        if (clean.isEmpty()) return

        // Intercept TTS-only stop phrases ("别说了", "闭嘴", "安静") without flashing emergency stop or killing tasks.
        if (!dictationProtected.get() && com.aircue.android.voice.SpeechBargeIn.isTtsOnlyStop(clean, partial = false)) {
            interruptTtsForBargeIn()
            return
        }

        // Intercept final-only stop utterances ("停", "取消", "等等", "先别") before launching a VLM turn.
        if (!dictationProtected.get() && com.aircue.android.voice.SpeechBargeIn.isStop(clean, partial = false)) {
            ttsInterruptSeq.incrementAndGet()
            voicePort?.stopSpeaking()
            if (isBusyOrQueued.get()) {
                val anchor = telemetry.startAnchor()
                bumpEpochAndAbortLocked(SessionPhase.EMERGENCY_STOP, "已急停（$clean），继续聆听", keepListening = _homeState.value.isListening)
                telemetry.record(LatencyStage.T3_BARGE_IN_STOP, anchor, outcome = "final_stop")
            }
            return
        }

        // Silent drop of obvious long background/playback chatter on voice input only.
        // NEVER filter by character length (<2 chars) so short commands/stops ("停/上/下/好/退/别") always survive.
        if (fromVoice && !dictationProtected.get() && isAmbientVoiceChatter(clean)) {
            return
        }

        val snap = systemGuard.state.value
        val userAskedHome = isExplicitHomeEscape(clean)
        val isGlobalNavPreempt = isExplicitGlobalNavigation(clean)
        if (snap.isScreenLocked || snap.isScreenOff) {
            voiceOnsetTimeline.purge()
            bumpEpochAndAbortLocked(SessionPhase.BLOCKED, "设备已锁屏，已拦截操作并清空缓存", keepListening = false)
            telemetry.recordRiskBlock("screen_locked", "HIGH", snap.activePackage, "utterance")
            return
        }

        // Atomically check busy state: natural continuations queue behind the active run without aborting it
        // (unless the user issued an explicit global navigation escape such as "返回上一个页面" / "回到桌面");
        // explicit new utterances supersede & clear queued continuations with lossless interrupt recording.
        val myEpoch: Long
        val myAbortRev: Long
        val myTurnId: Long
        val priorHandles: AbortHandles?
        val priorGoalToRecord: String?
        synchronized(runLock) {
            val hadActive = isBusyOrQueued.get() || activeRunJob?.isActive == true
            if (isContinuation && hadActive && !isGlobalNavPreempt) {
                ttsInterruptSeq.incrementAndGet()
                voicePort?.stopSpeaking()
                if (continuationQueue.size >= MAX_CONTINUATION_QUEUE) {
                    continuationQueue.removeFirst()
                }
                val curTurn = if (activeTurnId > 0L) activeTurnId else utteranceSeq.incrementAndGet().also { activeTurnId = it }
                continuationQueue.addLast(
                    QueuedContinuation(
                        text = clean,
                        onsetNanos = onsetNanos,
                        endNanos = endNanos,
                        turnId = curTurn,
                        priorGoal = activeGoalText.orEmpty(),
                        completedSummary = completedSubgoals.joinToString("；").takeLast(200),
                        fromVoice = fromVoice,
                    )
                )
                return
            }
            if (hadActive) {
                val droppedConts = continuationQueue.map { it.text }
                priorGoalToRecord = buildString {
                    activeGoalText?.takeIf { it.isNotBlank() }?.let { append(it) }
                    if (droppedConts.isNotEmpty()) {
                        if (isNotEmpty()) append("；待续接：")
                        append(droppedConts.joinToString("、"))
                    }
                }.takeIf { it.isNotBlank() }
                priorHandles = detachForAbortLocked()
                steeringRevision.incrementAndGet()
            } else {
                priorGoalToRecord = null
                priorHandles = null
                abortRevision.incrementAndGet()
                continuationQueue.clear()
                completedSubgoals.clear()
            }
            myTurnId = utteranceSeq.incrementAndGet()
            activeTurnId = myTurnId
            myEpoch = sessionEpoch.get()
            myAbortRev = abortRevision.get()
            isBusyOrQueued.set(true)
            // Interrupt any lingering long TTS summary immediately on any new non-continuation command (even from IDLE).
            ttsInterruptSeq.incrementAndGet()
            voicePort?.stopSpeaking()
            activeGoalText = clean
            pendingVoiceWindow = makePendingWindow(clean, onsetNanos, endNanos, snap)
            dualBrain.bumpEpoch()
            cycleDetector.reset()
            deadPointGuard.reset()
            lastStepProgressed = true
            lastActionRedCross = null
            previousFrameJpeg = null
            previousFrameSize = null
            lastActionUnitPoint = null
            lastActionTargetLabel = ""
            lastActionWasAlreadyFocusedEditable = false
        }

        if (priorHandles != null) {
            priorHandles.confirmToCancel?.complete(false)
            priorHandles.jobToCancel?.cancel()
            val note = if (!priorGoalToRecord.isNullOrEmpty()) {
                "前序中断：${CodePointUtil.takeCodePoints(TextSecurity.redactSensitive(priorGoalToRecord), 80)}；新指令接管：${CodePointUtil.takeCodePoints(TextSecurity.redactSensitive(clean), 100)}"
            } else {
                "新指令接管：${CodePointUtil.takeCodePoints(TextSecurity.redactSensitive(clean), 100)}"
            }
            sharedKv.recordLosslessInterrupt(
                note = note,
                expectedGeneration = sharedKv.currentGeneration,
                timestampNanos = nanoClock.nowNanos()
            )
            performAbortSideEffects(
                nextPhase = SessionPhase.THINKING,
                message = "已切换至新指令",
                keepListening = _homeState.value.isListening,
                expectedEpoch = myEpoch,
                expectedAbortRev = myAbortRev,
            )
        }

        val completedAtomically = AtomicBoolean(false)
        val job = scope.launch {
            var currentFromVoice = fromVoice
            try {
                var currentGoal = clean
                var currentOnset = onsetNanos
                var currentTurnId = myTurnId
                var currentUserHome = userAskedHome
                var continuationCtx: String? = null
                while (true) {
                    val loopResult = executeGoalLoop(
                        goal = currentGoal,
                        runEpoch = myEpoch,
                        runTurnId = currentTurnId,
                        speechStartedNanos = currentOnset,
                        userRequestedHomeEscape = currentUserHome,
                        continuationContext = continuationCtx,
                        allowSpokenFeedback = currentFromVoice,
                    )
                    val nextCont = synchronized(runLock) {
                        if (sessionEpoch.get() != myEpoch ||
                            !loopResult.succeeded ||
                            loopResult.terminalPhase == SessionPhase.BLOCKED ||
                            loopResult.terminalPhase == SessionPhase.EMERGENCY_STOP ||
                            continuationQueue.isEmpty()
                        ) {
                            if (sessionEpoch.get() == myEpoch) {
                                isBusyOrQueued.set(false)
                                activeRunJob = null
                                activeTurnId = 0L
                                activeGoalText = null
                                continuationQueue.clear()
                                completedSubgoals.clear()
                                completedAtomically.set(true)
                            }
                            null
                        } else {
                            val finished = CodePointUtil.takeCodePoints(TextSecurity.redactSensitive(currentGoal), 40)
                            val summary = CodePointUtil.takeCodePoints(
                                TextSecurity.redactSensitive(loopResult.summary.ifBlank { "已完成" }),
                                40
                            )
                            completedSubgoals.add("$finished [已完成：$summary]")
                            val next = continuationQueue.removeFirst()
                            ttsInterruptSeq.incrementAndGet()
                            voicePort?.stopSpeaking()
                            activeGoalText = next.text
                            activeTurnId = next.turnId
                            val ctx = buildString {
                                append("【续接任务】前序目标：").append(finished)
                                append(" [已完成：").append(summary).append("]")
                                if (completedSubgoals.size > 1) {
                                    append("；此前已完成：")
                                    append(completedSubgoals.dropLast(1).joinToString("；").takeLast(120))
                                }
                                append("；当前待执行续句：")
                                append(CodePointUtil.takeCodePoints(TextSecurity.redactSensitive(next.text), 120))
                            }
                            next to ctx
                        }
                    }
                    if (nextCont == null) {
                        finishRun(loopResult.terminalPhase, loopResult.summary, expectedEpoch = myEpoch)
                        break
                    }
                    val (next, ctxText) = nextCont
                    cycleDetector.reset()
                    deadPointGuard.reset()
                    lastStepProgressed = true
                    lastActionRedCross = null
                    previousFrameJpeg = null
                    previousFrameSize = null
                    lastActionUnitPoint = null
                    lastActionTargetLabel = ""
                    lastActionWasAlreadyFocusedEditable = false
                    pendingVoiceWindow = makePendingWindow(next.text, next.onsetNanos, next.endNanos, systemGuard.state.value)
                    currentGoal = next.text
                    currentOnset = next.onsetNanos
                    currentTurnId = next.turnId
                    currentUserHome = isExplicitHomeEscape(next.text)
                    currentFromVoice = next.fromVoice
                    continuationCtx = ctxText
                    updatePhase(SessionPhase.THINKING, "继续执行续句…", expectedEpoch = myEpoch)
                }
            } catch (ce: CancellationException) {
                throw ce
            } catch (t: Throwable) {
                val safeMsg = CodePointUtil.takeCodePoints(
                    TextSecurity.redactSensitive(t.message ?: "执行出错"),
                    160
                )
                val shouldSpeakError: Boolean
                val shouldLogError = synchronized(runLock) {
                    if (sessionEpoch.get() == myEpoch) {
                        isBusyOrQueued.set(false)
                        activeRunJob = null
                        activeTurnId = 0L
                        activeGoalText = null
                        continuationQueue.clear()
                        completedSubgoals.clear()
                        completedAtomically.set(true)
                        ttsInterruptSeq.incrementAndGet()
                        voicePort?.stopSpeaking()
                        val errorPhase = if (_homeState.value.isListening) SessionPhase.LISTENING else SessionPhase.IDLE
                        _homeState.update { it.copy(sessionPhase = errorPhase, bubbleReply = safeMsg) }
                        pushSteeringPill { it.copy(phase = errorPhase, bubbleReply = safeMsg, heardPartial = "") }
                        shouldSpeakError = currentFromVoice
                        true
                    } else {
                        shouldSpeakError = false
                        false
                    }
                }
                if (shouldLogError) {
                    telemetry.recordEvent(
                        stage = LatencyStage.T7_SAFETY_AND_MAP,
                        outcome = "run_error",
                        details = mapOf(
                            "type" to (t::class.simpleName ?: "Throwable"),
                            "msg" to safeMsg,
                        )
                    )
                    if (shouldSpeakError) {
                        speakFeedbackAsync("操作出错，未继续执行", myEpoch)
                    }
                }
            } finally {
                if (!completedAtomically.get()) {
                    synchronized(runLock) {
                        if (sessionEpoch.get() == myEpoch) {
                            isBusyOrQueued.set(false)
                            activeRunJob = null
                            activeTurnId = 0L
                            activeGoalText = null
                            continuationQueue.clear()
                            completedSubgoals.clear()
                        }
                    }
                }
            }
        }
        synchronized(runLock) {
            if (sessionEpoch.get() == myEpoch) {
                activeRunJob = job
            } else {
                job.cancel()
            }
        }
    }

    /**
     * Checks whether a newly received [PlatformFrame] is eligible for [VoiceOnsetTimeline]
     * storage and records it (used by background frame samplers in `service/`).
     */
    fun onBackgroundFrame(
        frame: PlatformFrame,
        snapshot: WindowSnapshot?,
        expectedGeneration: Long? = null
    ): Boolean {
        val guard = systemGuard.state.value
        if (guard.isScreenLocked || guard.isScreenOff) {
            voiceOnsetTimeline.purge()
            return false
        }
        val pkg = snapshot?.packageName ?: guard.activePackage
        val act = snapshot?.activityName ?: guard.activeActivity
        val title = snapshot?.title ?: guard.activeWindowTitle
        val winId = snapshot?.windowId ?: 0
        val hasPwd = snapshot?.nodes?.any { it.isPassword } == true
        val isSecure = snapshot?.isSecureWindow == true
        return voiceOnsetTimeline.recordFrame(
            frame = frame,
            packageName = pkg,
            activityName = act,
            windowTitle = title,
            windowId = winId,
            isPassword = hasPwd,
            isSecureWindow = isSecure,
            expectedGeneration = expectedGeneration
        )
    }

    val timelineGeneration: Long get() = voiceOnsetTimeline.currentGeneration

    // -----------------------------------------------------------------------
    // Core Goal Loop (L0 -> L1 -> L2 / Reflection -> Safety -> Execute -> Settle)
    // -----------------------------------------------------------------------

    private data class QueuedContinuation(
        val text: String,
        val onsetNanos: Long,
        val endNanos: Long,
        val turnId: Long,
        val priorGoal: String,
        val completedSummary: String,
        val fromVoice: Boolean = true,
    )

    private data class GoalLoopResult(
        val terminalPhase: SessionPhase,
        val summary: String,
        val succeeded: Boolean = true,
    )

    private suspend fun executeGoalLoop(
        goal: String,
        runEpoch: Long,
        runTurnId: Long,
        speechStartedNanos: Long,
        userRequestedHomeEscape: Boolean,
        continuationContext: String? = null,
        allowSpokenFeedback: Boolean = true,
    ): GoalLoopResult {
        val runId = "run-${UUID.randomUUID().toString().take(8)}"
        ensureEpoch(runEpoch)
        updatePhase(SessionPhase.THINKING, "正在分析指令…", expectedEpoch = runEpoch)

        var ineffectiveSteps = 0
        var lastSnapshot = captureProvider.snapshotWindow(NORMAL_READ_BUDGET)
        var reusableStep1Snap: WindowSnapshot? = lastSnapshot
        var lastWindowSig = lastSnapshot?.signature ?: ""

        val guideMode = _homeState.value.guideMode
        // Step 0: L0 local fast-path (<50ms, 0 tokens). Bypass completely when continuing a prior subgoal
        // or in guideMode so the VLM draws guidance annotations instead of returning an error.
        val l0Proposal = if (continuationContext == null && !guideMode) localPlanner.tryPlan(goal, lastSnapshot) else null
        if (l0Proposal != null) {
            ensureEpoch(runEpoch)
            val l0Result = executeL0Proposal(
                proposal = l0Proposal,
                goal = goal,
                snapshot = lastSnapshot,
                runId = runId,
                runEpoch = runEpoch,
                runTurnId = runTurnId,
                speechStartedNanos = speechStartedNanos,
                userRequestedHomeEscape = userRequestedHomeEscape,
                allowSpokenFeedback = allowSpokenFeedback,
            )
            if (l0Result != null) return l0Result
        }

        deadPointGuard.reset()
        var activeBatch: ActionBatch? = null
        var lastFrameLuma = ByteArray(0)
        var lastFrameWasRestricted = false
        var consecutiveIncompleteSteps = 0
        var consecutiveIncompleteDoneCount = 0
        var consecutiveFocusReadyResets = 0
        var consecutiveStaleWindowRetries = 0
        var captureFailedRetries = 0
        var captureRateLimitRetries = 0
        var lastStepFeedback: String? = null
        var lastStepWasMutating = false
        var lastStepHadDomOrFocusChange = false
        var lastStepWasScrollLike = false
        var lastStepBeforeAxDigest = 0
        var lastStepBeforeSnap: WindowSnapshot? = null
        var consecutiveCycleHits = 0
        var lastDispatchedAction: Action? = null
        var lastActionWasHighRisk = false
        var lastActionBeforePkg = ""
        val homophoneSoftInterceptedQueries = mutableSetOf<String>()
        var currentHomophoneMatches: List<PhoneticMatch> = emptyList()
        var pendingHomophoneTarget: PhoneticMatch? = null
        var pendingHomophoneSourcePkg: String? = null
        var pendingHomophoneSourceTitle: String? = null
        var homophoneTargetConfirmed = false
        var alreadyInUniqueHomophoneChat = lastSnapshot?.let { snap ->
            !snap.isSecureWindow && isTitleUniqueExactHomophone(goal, snap, ByteArray(0))
        } == true

        for (step in 1..maxStepsPerRun) {
            ensureEpoch(runEpoch)
            val loopCoordMode = profilePort?.activeCoordinateMode() ?: CoordinateMode.NORMALIZED_1000

            // 0. Pre-capture HARD_BLOCK gate (never screenshot lockscreen / FLAG_SECURE / password / vaults / payment apps).
            val guardNow = systemGuard.state.value
            val prePkg = lastSnapshot?.packageName?.ifBlank { guardNow.activePackage } ?: guardNow.activePackage
            val preAct = lastSnapshot?.activityName?.ifBlank { guardNow.activeActivity } ?: guardNow.activeActivity
            val preTitle = lastSnapshot?.title?.ifBlank { guardNow.activeWindowTitle } ?: guardNow.activeWindowTitle
            val preHasPwd = lastSnapshot?.nodes?.any { it.isPassword } == true
            val preIsSecure = lastSnapshot?.isSecureWindow == true
            val prePolicy = PasswordManagerBlocklist.evaluate(prePkg, preAct, preTitle, customHardBlockPackages)
            if (guardNow.isScreenLocked || guardNow.isScreenOff || preHasPwd || preIsSecure || prePolicy == RiskPolicy.HARD_BLOCK) {
                activeBatch?.abortBatch("检测到敏感页面")
                voiceOnsetTimeline.purge()
                updatePrivacyUi(PrivacyLevel.HARD_BLOCK_RED, "敏感页面 · 已静音并清空缓存")
                telemetry.recordRiskBlock("pre_capture_hard_block", "HIGH", prePkg, "capture_gate")
                if (userRequestedHomeEscape && !guardNow.isScreenLocked && !guardNow.isScreenOff) {
                    val homeOutcome = dispatchHomeEscape(runId, step, runEpoch)
                    return GoalLoopResult(SessionPhase.IDLE, if (homeOutcome.dispatched) "已返回桌面" else "敏感页面已拦截", succeeded = false)
                } else {
                    blockedByFrameSurface = preHasPwd || preIsSecure
                    interruptTtsOnHardBlock()
                    return GoalLoopResult(SessionPhase.BLOCKED, "检测到锁屏/密码/敏感界面，已阻止截帧并清空时间轴", succeeded = false)
                }
            }

            // 1. If a bounded micro-batch is queued, pop ONLY after full fresh snapshot & per-step safety re-review!
            val batchedAction = activeBatch?.let { batch ->
                val freshSnap = captureProvider.snapshotWindow(ReadBudget()) ?: run {
                    val dropped = batch.abortBatch("无法获取最新窗口快照")
                    if (dropped.isNotEmpty()) {
                        val receipt = formatDroppedBatchReceipt(dropped, batch.lastAbortReason, loopCoordMode, lastObservedGeometry)
                        lastStepFeedback = appendFeedback(lastStepFeedback, receipt)
                    }
                    activeBatch = null
                    return@let null
                }
                val reviewCtx = buildReviewContext(
                    snapshot = freshSnap,
                    targetNode = null,
                    utterance = goal,
                    userRequestedHomeEscape = userRequestedHomeEscape
                )
                val prevDroppedCount = batch.droppedRemaining.size
                val nextAct = batch.next(
                    freshSnapshot = freshSnap,
                    currentEpoch = sessionEpoch.get(),
                    baseReviewContext = reviewCtx,
                    safetyReview = { act, ctx -> DestructiveGuard.review(act, ctx, customHardBlockPackages) }
                )
                if (nextAct == null) {
                    val newlyDropped = batch.droppedRemaining.drop(prevDroppedCount)
                    if (newlyDropped.isNotEmpty()) {
                        val receipt = formatDroppedBatchReceipt(newlyDropped, batch.lastAbortReason, loopCoordMode, lastObservedGeometry)
                        lastStepFeedback = appendFeedback(lastStepFeedback, receipt)
                    }
                    if (batch.isEmpty) activeBatch = null
                    null
                } else {
                    lastSnapshot = freshSnap
                    nextAct
                }
            }

            if (batchedAction != null) {
                val geom = captureProvider.currentGeometry() ?: lastObservedGeometry
                if (geom != null) {
                    // Enforce 4.5a one-shot homophone search soft intercept inside micro-batches too.
                    if (!lastFrameWasRestricted && lastSnapshot != null &&
                        !PhoneticMatcher.isExplicitSearchOrGlyphOverride(goal)
                    ) {
                        val batchMatches = if (batchedAction is Action.Search || batchedAction is Action.Text) {
                            visibleTextCache.surfacePhoneticMatches(
                                query = goal,
                                snapshot = lastSnapshot!!,
                                lumaSample = lastFrameLuma,
                            ).also { currentHomophoneMatches = it }
                        } else {
                            currentHomophoneMatches
                        }
                        val batchSoftIntercept = findOneShotHomophoneSearchIntercept(
                            action = batchedAction,
                            snapshot = lastSnapshot!!,
                            matches = batchMatches,
                            alreadyIntercepted = homophoneSoftInterceptedQueries,
                        )
                        if (batchSoftIntercept != null) {
                            val interceptKey = "${batchSoftIntercept.querySpan}|${batchSoftIntercept.label}"
                            homophoneSoftInterceptedQueries.add(interceptKey)
                            val coordDesc = formatHomophoneLocation(batchSoftIntercept, loopCoordMode, geom)
                            val dropped = activeBatch?.abortBatch("命中同音直点软拦截") ?: emptyList()
                            activeBatch = null
                            val dropReceipt = formatDroppedBatchReceipt(dropped, "命中同音直点软拦截", loopCoordMode, geom)
                            lastStepFeedback = appendFeedback(
                                "[未执行 · 同音直点提示] 当前画面已有唯一精确同音候选「${batchSoftIntercept.label}」$coordDesc，已跳过一次搜索。请核对是否直接点击「${batchSoftIntercept.label}」；若确认需按原字词搜索，请再次发起。",
                                dropReceipt
                            )
                            continue
                        }
                    }
                    val batchHomophoneConfirm = if (pendingHomophoneTarget != null &&
                        !homophoneTargetConfirmed &&
                        !alreadyInUniqueHomophoneChat &&
                        isHighRiskHomophoneFollowUp(batchedAction, lastSnapshot, geom)
                    ) pendingHomophoneTarget else null
                    val focusedEditableBeforeBatch = lastSnapshot?.nodes?.firstOrNull { it.focused && it.editable && !it.isPassword }
                    val batchTargetNode = resolveTargetNode(batchedAction, lastSnapshot, geom)
                    val batchWasAlreadyFocusedEditable = isAlreadyFocusedEditableTap(batchedAction, batchTargetNode, focusedEditableBeforeBatch, geom)
                    val outcome = dispatchWithSafetyAndConfirm(
                        action = batchedAction,
                        snapshot = lastSnapshot,
                        geometry = geom,
                        goal = goal,
                        runId = runId,
                        step = step,
                        runEpoch = runEpoch,
                        runTurnId = runTurnId,
                        speechStartedNanos = speechStartedNanos,
                        userRequestedHomeEscape = userRequestedHomeEscape,
                        alreadyApprovedInBatch = true,
                        isRestrictedSurface = lastFrameWasRestricted,
                        allowSpokenFeedback = allowSpokenFeedback,
                        coordMode = loopCoordMode,
                        homophoneConfirmTarget = batchHomophoneConfirm,
                    )
                    if (outcome.homophoneConfirmed && !outcome.retryWithoutProgress) {
                        homophoneTargetConfirmed = true
                    }
                    if (outcome.retryWithoutProgress) {
                        val dropped = activeBatch?.abortBatch("前台窗口已切换") ?: emptyList()
                        activeBatch = null
                        val dropReceipt = formatDroppedBatchReceipt(dropped, "前台窗口已切换", loopCoordMode, geom)
                        consecutiveStaleWindowRetries++
                        if (consecutiveStaleWindowRetries >= MAX_CONSECUTIVE_STALE_WINDOW_RETRIES) {
                            return GoalLoopResult(
                                SessionPhase.IDLE,
                                "前台窗口持续变化或被遮挡，已暂停执行，请重试",
                                succeeded = false,
                            )
                        }
                        lastStepWasMutating = false
                        lastStepHadDomOrFocusChange = false
                        lastStepWasScrollLike = false
                        lastActionRedCross = null
                        previousFrameJpeg = null
                        previousFrameSize = null
                        lastStepFeedback = appendFeedback("上一轮思考期间前台窗口已切换，未执行旧动作，已按最新画面重新规划", dropReceipt)
                        continue
                    }
                    consecutiveStaleWindowRetries = 0
                    if (!outcome.executed) {
                        val dropped = activeBatch?.abortBatch(outcome.feedbackNote ?: outcome.terminalMessage ?: "批执行失败") ?: emptyList()
                        activeBatch = null
                        val dropReceipt = formatDroppedBatchReceipt(dropped, outcome.feedbackNote ?: outcome.terminalMessage ?: "批执行失败", loopCoordMode, geom)
                        if (outcome.terminalMessage != null) {
                            return GoalLoopResult(
                                outcome.terminalPhase ?: SessionPhase.IDLE,
                                outcome.terminalMessage,
                                succeeded = outcome.terminalSucceeded,
                            )
                        }
                        ineffectiveSteps++
                        lastStepProgressed = false
                        lastStepWasMutating = false
                        lastActionRedCross = null
                        lastStepFeedback = appendFeedback(
                            "第${step}步「${describeAction(batchedAction, loopCoordMode, geom)}」批执行失败：${outcome.feedbackNote ?: "未生效"}",
                            dropReceipt
                        )
                        continue
                    }
                    // Wait for UI/IME/focus settlement between batched steps before re-snapshotting.
                    val batchPolicy = settlePolicyFor(batchedAction, isScrollLike = false)
                    val batchSettleAnchor = telemetry.startAnchor()
                    val batchSettle = idleWaiter.awaitSettle(
                        uiChangeCount = systemGuard.uiChangeCount,
                        minInitialWaitMs = batchPolicy.initMs,
                        isCancelled = { sessionEpoch.get() != runEpoch },
                        animCapOverrideMs = batchPolicy.animCapMs,
                        quietMsOverrideMs = batchPolicy.quietMs,
                    )
                    telemetry.record(
                        stage = LatencyStage.T9_IDLE_SETTLE,
                        anchor = batchSettleAnchor,
                        runId = runId,
                        step = step,
                        exitReason = batchSettle.exitReason.code
                    )
                    if (batchSettle.exitReason == SettleExitReason.CANCELLED) {
                        throw CancellationException("Epoch changed during batch settle")
                    }
                    val afterSnap = captureProvider.snapshotWindow(NORMAL_READ_BUDGET)
                    val moved = afterSnap != null && afterSnap.signature != lastWindowSig
                    val focusMoved = focusChanged(lastSnapshot, afterSnap)
                    val toggleChanged = toggleStateChanged(lastSnapshot, afterSnap)
                    val batchFocusReady = batchWasAlreadyFocusedEditable &&
                        !moved && !focusMoved && !toggleChanged &&
                        afterSnap?.nodes?.firstOrNull { it.focused && it.editable && !it.isPassword }?.bounds ==
                        focusedEditableBeforeBatch?.bounds
                    val batchProgressed = outcome.changed || batchSettle.changed || moved || focusMoved || toggleChanged
                    val abortReasonBeforeFeedback = activeBatch?.lastAbortReason
                    val droppedAfter = activeBatch?.recordFeedback(
                        batchedAction,
                        changed = batchProgressed,
                        focusMoved = focusMoved,
                        focusReady = batchFocusReady,
                        clickedEditable = batchTargetNode?.editable == true,
                    ) ?: emptyList()
                    val abortReasonForReceipt = activeBatch?.lastAbortReason ?: abortReasonBeforeFeedback
                    if (droppedAfter.isNotEmpty() || activeBatch?.isEmpty == true) {
                        activeBatch = null
                    }
                    lastStepWasMutating = false
                    lastStepProgressed = batchProgressed || batchFocusReady
                    if (batchProgressed || batchFocusReady) {
                        ineffectiveSteps = 0
                        consecutiveCycleHits = 0
                    }
                    if (batchedAction !is Action.Click && batchedAction !is Action.LongPress && batchedAction !is Action.ClickElement) {
                        lastActionRedCross = null
                    }
                    val baseBatchFb = buildString {
                        append("第").append(step).append("步「").append(describeAction(batchedAction, loopCoordMode, geom)).append("」已批执行")
                        if (!outcome.feedbackNote.isNullOrBlank()) {
                            append("（").append(TextSecurity.redactSensitive(outcome.feedbackNote)).append("）")
                        }
                        if (batchFocusReady) {
                            append("；输入框已聚焦可输入，请直接调用 text 输入文字，勿重复点击")
                        }
                    }
                    val dropReceipt = formatDroppedBatchReceipt(droppedAfter, abortReasonForReceipt, loopCoordMode, geom)
                    lastStepFeedback = appendFeedback(baseBatchFb, dropReceipt)
                    lastSnapshot = afterSnap ?: lastSnapshot
                    lastWindowSig = afterSnap?.signature ?: lastWindowSig
                    continue
                } else {
                    val dropped = activeBatch?.abortBatch("屏幕几何信息无效") ?: emptyList()
                    activeBatch = null
                    if (dropped.isNotEmpty()) {
                        lastStepFeedback = appendFeedback(lastStepFeedback, formatDroppedBatchReceipt(dropped, "屏幕几何信息无效", loopCoordMode, null))
                    }
                }
            }

            // 2. Parallel capture frame (ref-counted hide) + A11y snapshot (reuse Step 0 snapshot when unchanged)
            val activeReadBudget = if (lastStepWasScrollLike) SCROLL_READ_BUDGET else NORMAL_READ_BUDGET
            val guardPkgForReuse = systemGuard.state.value.activePackage
            val reuseSnap = if (step == 1 && reusableStep1Snap != null &&
                (guardPkgForReuse.isBlank() || reusableStep1Snap!!.packageName == guardPkgForReuse)
            ) {
                reusableStep1Snap.also { reusableStep1Snap = null }
            } else {
                reusableStep1Snap = null
                null
            }
            val src = CaptureSource.fromWireName(captureProvider.activeSource)
            val frameOwnershipRef = AtomicReference<PlatformFrame?>(null)
            val (frameResult, parallelSnap) = try {
                coroutineScope {
                    val frameDeferred = async(Dispatchers.IO) {
                        val captureStart = telemetry.startAnchor()
                        val res = overlayController.withHiddenForCapture(
                            includeApplicationOverlay = captureProvider.activeSource != CaptureSource.A11Y_WINDOW.wireName
                        ) {
                            captureProvider.captureFrame(expectedGeneration = voiceOnsetTimeline.currentGeneration)
                        }
                        if (res is CaptureResult.Success) {
                            frameOwnershipRef.set(res.frame)
                        }
                        telemetry.record(
                            stage = LatencyStage.T4_CAPTURE_SCREEN,
                            anchor = captureStart,
                            runId = runId,
                            step = step,
                            captureSource = src
                        )
                        res
                    }
                    val snapDeferred = if (reuseSnap != null) {
                        null
                    } else {
                        async(Dispatchers.IO) {
                            val a11yStart = telemetry.startAnchor()
                            val snap = captureProvider.snapshotWindow(activeReadBudget)
                            telemetry.record(
                                stage = LatencyStage.T4_A11Y_TREE,
                                anchor = a11yStart,
                                runId = runId,
                                step = step,
                                app = snap?.packageName.orEmpty()
                            )
                            snap
                        }
                    }
                    val captured = frameDeferred.await()
                    val snap = if (reuseSnap != null) reuseSnap else snapDeferred!!.await()
                    captured to snap
                }
            } catch (t: Throwable) {
                frameOwnershipRef.getAndSet(null)?.close()
                throw t
            }

            if (frameResult !is CaptureResult.Success) {
                frameOwnershipRef.getAndSet(null)?.close()
            }
            ensureEpoch(runEpoch)

            when (frameResult) {
                CaptureResult.SecureBlocked -> {
                    voiceOnsetTimeline.purge()
                    blockedByFrameSurface = true
                    updatePrivacyUi(PrivacyLevel.HARD_BLOCK_RED, "安全窗口（FLAG_SECURE）· 已暂停并清空缓存")
                    telemetry.recordRiskBlock("flag_secure_capture", "HIGH", systemGuard.state.value.activePackage, "capture")
                    // Only explicit home escape can bypass screen-content blocking.
                    if (userRequestedHomeEscape) {
                        val homeOutcome = dispatchHomeEscape(runId, step, runEpoch)
                        return GoalLoopResult(SessionPhase.IDLE, if (homeOutcome.dispatched) "已返回桌面" else "安全窗口已拦截", succeeded = false)
                    } else {
                        interruptTtsOnHardBlock()
                        return GoalLoopResult(SessionPhase.BLOCKED, "当前为系统安全窗口（FLAG_SECURE），已停止自动化操作", succeeded = false)
                    }
                }
                CaptureResult.RateLimited -> {
                    captureRateLimitRetries++
                    if (captureRateLimitRetries > MAX_CAPTURE_RATE_LIMIT_RETRIES) {
                        return GoalLoopResult(
                            SessionPhase.IDLE,
                            "屏幕采集过于频繁（已重试 $captureRateLimitRetries 次），请稍后重试",
                            succeeded = false,
                        )
                    }
                    val waitMs = telemetry.frameDeltaGate.recordRateLimited(nanoClock.nowNanos())
                    val outcome = idleWaiter.awaitSettle(
                        uiChangeCount = systemGuard.uiChangeCount,
                        minInitialWaitMs = waitMs.toLong(),
                        isCancelled = { sessionEpoch.get() != runEpoch }
                    )
                    if (outcome.exitReason == SettleExitReason.CANCELLED) throw CancellationException("Epoch changed")
                    continue
                }
                is CaptureResult.Failed -> {
                    if (captureFailedRetries < MAX_CAPTURE_FAILED_RETRIES) {
                        captureFailedRetries++
                        delayWithEpochCheck(CAPTURE_FAILED_RETRY_DELAY_MS, runEpoch)
                        continue
                    }
                    return GoalLoopResult(SessionPhase.IDLE, "屏幕采集失败：${TextSecurity.redactSensitive(frameResult.message)}", succeeded = false)
                }
                is CaptureResult.Success -> {
                    captureFailedRetries = 0
                    captureRateLimitRetries = 0
                }
            }

            val windowSnapshot: WindowSnapshot?
            val geometry: ScreenGeometry
            val latestJpeg: ByteArray
            val prevCandidateJpeg: ByteArray?
            val prevCandidateSize: Pair<Int, Int>?
            val currentLuma: ByteArray
            var redCrossForFrame: RedCrossSpec? = null
            var encodeDurationNanos = 0L
            var currentFrameRestricted = false
            var shouldReflectForStep = false
            val ownedFrame = frameOwnershipRef.getAndSet(null) ?: frameResult.frame
            val frameData = ownedFrame.use { frame ->
                ensureEpoch(runEpoch)
                val snap = parallelSnap
                lastSnapshot = snap

                telemetry.frameDeltaGate.recordCaptureSuccess(src, nanoClock.nowNanos())
                val geom = frame.geometry

                val guardSnap = systemGuard.state.value
                val pkg = snap?.packageName?.ifBlank { guardSnap.activePackage } ?: guardSnap.activePackage
                val act = snap?.activityName?.ifBlank { guardSnap.activeActivity } ?: guardSnap.activeActivity
                val title = snap?.title?.ifBlank { guardSnap.activeWindowTitle } ?: guardSnap.activeWindowTitle
                val hasPwd = snap?.nodes?.any { it.isPassword && it.focused } == true
                val hasUnfocusedPwd = !hasPwd && snap?.nodes?.any { it.isPassword } == true
                val isSecure = snap?.isSecureWindow == true
                val pkgPolicy = PasswordManagerBlocklist.evaluate(pkg, act, title, customHardBlockPackages)
                val pauseForApp = everydayPrivacyPauseEnabled && (pkgPolicy == RiskPolicy.CONFIRM_OR_PAUSE || snap?.hasConfirmOrPauseWindow == true)
                val isRestrictedFrame = hasPwd || isSecure || pkgPolicy == RiskPolicy.HARD_BLOCK || pauseForApp
                currentFrameRestricted = isRestrictedFrame

                if (isRestrictedFrame) {
                    previousFrameJpeg = null
                    previousFrameSize = null
                    pendingVoiceWindow = null
                }

                if (hasPwd || isSecure || pkgPolicy == RiskPolicy.HARD_BLOCK) {
                    voiceOnsetTimeline.purge()
                    lastFrameWasRestricted = true
                    if (hasPwd || isSecure) {
                        blockedByFrameSurface = true
                    }
                    updatePrivacyUi(PrivacyLevel.HARD_BLOCK_RED, "敏感页面 · 已静音并清空缓存")
                    telemetry.recordRiskBlock("hard_block_surface", "HIGH", pkg, "frame_gate")
                    return@use null
                }
                blockedByFrameSurface = false
                if (pauseForApp) {
                    updatePrivacyUi(PrivacyLevel.PRIVACY_PAUSE_AMBER, "隐私保护 · 仅实时帧")
                } else if (hasUnfocusedPwd) {
                    updatePrivacyUi(PrivacyLevel.PRIVACY_PAUSE_AMBER, "提示：页面含密码框，涉及输入密码请手动接管")
                } else if (pkgPolicy == RiskPolicy.CONFIRM_OR_PAUSE || snap?.hasConfirmOrPauseWindow == true) {
                    updatePrivacyUi(PrivacyLevel.PRIVACY_PAUSE_AMBER, "提示：当前在社交/购物应用，涉及密码或支付请手动接管")
                } else {
                    updatePrivacyUi(PrivacyLevel.NONE, "")
                }

                val luma = frame.computeDownsampledLuma(64, 64)

                // Reconcile previous step's actual progress using this step's parallel snap + luma/ROI delta (zero extra tree read!).
                if (lastStepWasMutating) {
                    val delta = if (lastFrameLuma.isNotEmpty() && luma.size == lastFrameLuma.size) {
                        computeMeanAbsLumaDelta(lastFrameLuma, luma)
                    } else {
                        0.0
                    }
                    val prevAct = lastDispatchedAction
                    val isPointerAct = prevAct is Action.Click || prevAct is Action.LongPress || prevAct is Action.ClickElement
                    val roiPoint = lastActionUnitPoint
                    val roiDelta = if (isPointerAct && roiPoint != null && lastFrameLuma.isNotEmpty() && luma.size == lastFrameLuma.size) {
                        computeLocalRoiLumaDelta(lastFrameLuma, luma, 64, 64, roiPoint.first, roiPoint.second)
                    } else {
                        delta
                    }
                    val axChanged = snap != null && (
                        snap.packageName != lastActionBeforePkg ||
                            FastBurstCycleDetector.axDigest(snap) != lastStepBeforeAxDigest
                        )
                    val windowChangedNow = snap != null && snap.signature != lastWindowSig
                    val focusMovedNow = focusChanged(lastStepBeforeSnap, snap)
                    val toggleChangedNow = snap != null &&
                        lastStepBeforeSnap?.packageName == snap.packageName &&
                        lastStepBeforeSnap?.windowId == snap.windowId &&
                        toggleStateDigest(snap) != lastActionBeforeToggleDigest
                    val pkgChangedNow = snap != null && lastActionBeforePkg.isNotEmpty() && snap.packageName != lastActionBeforePkg
                    val domOrFocusChangedNow = if (lastStepWasScrollLike) {
                        axChanged || focusMovedNow || pkgChangedNow || toggleChangedNow
                    } else {
                        lastStepHadDomOrFocusChange || windowChangedNow || focusMovedNow || toggleChangedNow ||
                            (prevAct is Action.Activate && pkgChangedNow)
                    }
                    val beforeFocusedEditable = lastStepBeforeSnap?.nodes?.firstOrNull { it.focused && it.editable && !it.isPassword }
                    val afterFocusedEditable = snap?.nodes?.firstOrNull { it.focused && it.editable && !it.isPassword }
                    val isFocusReady = lastActionWasAlreadyFocusedEditable &&
                        (prevAct is Action.Click || prevAct is Action.ClickElement) &&
                        !domOrFocusChangedNow &&
                        beforeFocusedEditable != null &&
                        afterFocusedEditable != null &&
                        beforeFocusedEditable.bounds == afterFocusedEditable.bounds
                    val backgroundNoiseSuspected = !lastStepWasScrollLike &&
                        isPointerAct &&
                        roiPoint != null &&
                        !domOrFocusChangedNow &&
                        delta >= PROGRESS_LUMA_DELTA_THRESHOLD &&
                        roiDelta < LOCAL_ROI_LUMA_DELTA_THRESHOLD
                    val visualProgressed = when {
                        lastStepWasScrollLike -> delta >= SCROLL_PROGRESS_LUMA_DELTA_THRESHOLD
                        isPointerAct && roiPoint != null -> roiDelta >= LOCAL_ROI_LUMA_DELTA_THRESHOLD
                        else -> delta >= PROGRESS_LUMA_DELTA_THRESHOLD
                    }
                    val trulyProgressed = if (isFocusReady) true else (domOrFocusChangedNow || visualProgressed)
                    lastStepProgressed = trulyProgressed
                    if (isFocusReady && consecutiveFocusReadyResets < MAX_CONSECUTIVE_FOCUS_READY_RESETS) {
                        consecutiveFocusReadyResets++
                        ineffectiveSteps = 0
                        val readyHint = "；输入框已聚焦可输入，请直接调用 text 输入文字，勿重复点击该输入框"
                        if (!lastStepFeedback.orEmpty().contains("已聚焦可输入")) {
                            lastStepFeedback = lastStepFeedback.orEmpty() + readyHint
                        }
                    } else if (isFocusReady) {
                        ineffectiveSteps++
                        val readyHint = "；输入框已处于聚焦状态，连续重复点击无进展，请直接调用 text 输入文字"
                        if (!lastStepFeedback.orEmpty().contains("连续重复点击无进展")) {
                            lastStepFeedback = lastStepFeedback.orEmpty() + readyHint
                        }
                    } else if (trulyProgressed) {
                        consecutiveFocusReadyResets = 0
                        ineffectiveSteps = 0
                        val changeSuffix = when {
                            pkgChangedNow -> "，页面切换至 ${snap.packageName}"
                            focusMovedNow -> "，焦点已移动"
                            toggleChangedNow -> "，开关或选中状态已更新"
                            if (lastStepWasScrollLike) axChanged else windowChangedNow -> "，控件树已更新"
                            else -> ""
                        }
                        if (changeSuffix.isNotEmpty() && !lastStepFeedback.orEmpty().contains(changeSuffix)) {
                            lastStepFeedback = lastStepFeedback.orEmpty() + changeSuffix
                        }
                    } else {
                        ineffectiveSteps++
                        if (prevAct != null && snap != null && (prevAct is Action.ClickElement || (prevAct is Action.Click && prevAct.count == 1))) {
                            deadPointGuard.recordDeadPoint(
                                action = prevAct,
                                beforeSnap = lastStepBeforeSnap ?: snap,
                                currentSnap = snap,
                                geometry = geom,
                                targetLabel = lastActionTargetLabel,
                            )
                        }
                        val missHint = when {
                            lastStepWasScrollLike ->
                                "；滚动后列表内容无变化，可能已到达顶部或底部边界，请勿继续同向空滚；如任务已完成请直接调用 done"
                            backgroundNoiseSuspected ->
                                "；背景区域动态变化，但点击位置附近与控件树均无明显变化，疑似未点中"
                            else ->
                                "；画面与控件无明显变化，疑似未点中或未生效"
                        }
                        lastStepFeedback = (lastStepFeedback.orEmpty() + missHint).trimStart('；')
                    }
                    if (prevAct != null && snap != null) {
                        val cycleLen = cycleDetector.record(
                            action = prevAct,
                            progressed = trulyProgressed,
                            windowKey = FastBurstCycleDetector.windowKey(snap),
                            axDigest = FastBurstCycleDetector.axDigest(snap),
                            packageName = pkg,
                            highRisk = lastActionWasHighRisk,
                        )
                        if (cycleLen > 0) {
                            consecutiveCycleHits++
                            ineffectiveSteps = maxOf(ineffectiveSteps, 2)
                        } else {
                            consecutiveCycleHits = 0
                        }
                    }
                    lastStepWasMutating = false
                    lastActionWasAlreadyFocusedEditable = false
                }
                if (snap != null) {
                    lastWindowSig = snap.signature
                }
                lastStepBeforeSnap = snap

                // Only draw red crosshair when last action had NO progress AND window/geometry still match.
                val anchor = lastActionRedCross
                redCrossForFrame = if (!lastStepProgressed && anchor != null &&
                    anchor.packageName == pkg &&
                    anchor.windowId == (snap?.windowId ?: -1) &&
                    anchor.geometryEpoch == geom.geometryEpoch &&
                    anchor.sourceWidth == frame.width &&
                    anchor.sourceHeight == frame.height
                ) {
                    anchor.spec
                } else {
                    null
                }

                if (!isRestrictedFrame && !(step >= 2 && pendingVoiceWindow == null)) {
                    voiceOnsetTimeline.recordFrame(
                        frame = frame,
                        packageName = pkg,
                        activityName = act,
                        windowTitle = title,
                        windowId = snap?.windowId ?: 0,
                        isPassword = false,
                        isSecureWindow = false,
                        expectedGeneration = frame.generation,
                        isCancelled = { sessionEpoch.get() != runEpoch }
                    )
                }

                shouldReflectForStep = ineffectiveSteps >= 2 || cycleDetector.detectCycleLength() > 0
                val baseMaxEdge = profilePort?.maxImageEdge() ?: DEFAULT_MAX_IMAGE_EDGE
                val maxEdge = if (shouldReflectForStep) maxOf(baseMaxEdge, REFLECTION_MIN_MAX_EDGE) else baseMaxEdge
                val quality = profilePort?.jpegQuality() ?: DEFAULT_JPEG_QUALITY
                val (scaledW, scaledH) = CoordinateMapper.scaledDimensions(
                    sourceWidth = geom.sourceWidth,
                    sourceHeight = geom.sourceHeight,
                    maxEdge = maxEdge,
                )
                val effectiveGeom = geom.copy(captureWidth = scaledW, captureHeight = scaledH)
                lastObservedGeometry = effectiveGeom

                val encodeStartNs = nanoClock.nowNanos()
                val jpeg = frame.cropAndAnnotateToJpeg(maxEdge = maxEdge, quality = quality, redCross = redCrossForFrame)
                // Encode a separate 768px compactPrev ONLY when ineffectiveSteps >= 1 (or reflection needed).
                // On normal steps (ineffectiveSteps == 0), reuse clean `jpeg` directly (saves 25-50ms/step!).
                val (compactPrev, compactPrevSize) = if (isRestrictedFrame) {
                    null to null
                } else if (ineffectiveSteps >= 1 || shouldReflectForStep) {
                    if (redCrossForFrame == null && maxEdge <= PREV_FRAME_MAX_EDGE && quality <= PREV_FRAME_JPEG_QUALITY) {
                        jpeg to (scaledW to scaledH)
                    } else {
                        val (pw, ph) = CoordinateMapper.scaledDimensions(
                            sourceWidth = geom.sourceWidth,
                            sourceHeight = geom.sourceHeight,
                            maxEdge = PREV_FRAME_MAX_EDGE,
                        )
                        frame.cropAndAnnotateToJpeg(
                            maxEdge = PREV_FRAME_MAX_EDGE,
                            quality = PREV_FRAME_JPEG_QUALITY,
                            redCross = null,
                        ) to (pw to ph)
                    }
                } else {
                    if (redCrossForFrame == null) {
                        jpeg to (scaledW to scaledH)
                    } else {
                        null to null
                    }
                }
                encodeDurationNanos = (nanoClock.nowNanos() - encodeStartNs).coerceAtLeast(0L)
                Triple(snap, effectiveGeom, FrameEncodeBundle(luma, jpeg, compactPrev, compactPrevSize))
            }
            if (frameData == null) {
                if (userRequestedHomeEscape) {
                    val homeOutcome = dispatchHomeEscape(runId, step, runEpoch)
                    return GoalLoopResult(SessionPhase.IDLE, if (homeOutcome.dispatched) "已返回桌面" else "敏感页面已拦截", succeeded = false)
                } else {
                    interruptTtsOnHardBlock()
                    return GoalLoopResult(SessionPhase.BLOCKED, "检测到密码/银行/支付敏感界面，已暂停自动化并清空时间轴", succeeded = false)
                }
            }
            windowSnapshot = frameData.first
            geometry = frameData.second
            currentLuma = frameData.third.luma
            latestJpeg = frameData.third.latestJpeg
            prevCandidateJpeg = frameData.third.prevJpeg
            prevCandidateSize = frameData.third.prevSize
            telemetry.recordDurationNanos(
                stage = LatencyStage.T5_RESIZE_ANNOTATE_ENCODE,
                durationNanos = encodeDurationNanos,
                runId = runId,
                step = step,
                captureSource = src
            )

            // Bail out gracefully after repeated unresolved cycles instead of looping forever.
            if (consecutiveCycleHits >= MAX_CONSECUTIVE_CYCLES) {
                return GoalLoopResult(SessionPhase.IDLE, "检测到反复循环卡顿（已尝试纠偏），请告诉我下一步或手动协助一下。", succeeded = false)
            }

            ensureEpoch(runEpoch)

            // 3. Build SharedKV ephemeral probe (NO dynamic fields in Message 0!)
            val temporalWindow = if (goalHasTemporalReference(goal)) {
                pendingVoiceWindow?.let { pending ->
                    voiceOnsetTimeline.buildWindow(
                        pending = pending,
                        currentPackage = windowSnapshot?.packageName ?: systemGuard.state.value.activePackage,
                        currentActivity = windowSnapshot?.activityName ?: systemGuard.state.value.activeActivity,
                        currentTitle = windowSnapshot?.title ?: systemGuard.state.value.activeWindowTitle,
                        currentWindowId = windowSnapshot?.windowId ?: 0,
                        currentLuma = currentLuma,
                        lastNonWaitActionNanos = lastNonWaitActionNanos,
                        nowNanos = nanoClock.nowNanos(),
                        maxRadius = 1,
                    )
                }
            } else {
                null
            }
            val coordMode = profilePort?.activeCoordinateMode() ?: CoordinateMode.NORMALIZED_1000
            val shouldReflect = shouldReflectForStep
            updatePhase(if (shouldReflect) SessionPhase.REFLECTING else SessionPhase.THINKING, if (shouldReflect) "反思校准中…" else "规划下一步…", expectedEpoch = runEpoch)

            // Clear stale pendingHomophoneTarget once we navigate to a different app or non-homophone titled page.
            val staleTarget = pendingHomophoneTarget
            if (staleTarget != null && windowSnapshot != null) {
                val normCurTitle = PhoneticMatcher.normalizeForLabelMatch(windowSnapshot.title)
                val normTarget = PhoneticMatcher.normalizeForLabelMatch(staleTarget.label)
                val normSourceTitle = PhoneticMatcher.normalizeForLabelMatch(pendingHomophoneSourceTitle.orEmpty())
                val pkgChanged = !pendingHomophoneSourcePkg.isNullOrEmpty() &&
                    windowSnapshot.packageName != pendingHomophoneSourcePkg
                val enteredDifferentTitledPage = normCurTitle.isNotEmpty() &&
                    normCurTitle != normSourceTitle &&
                    !normCurTitle.contains(normTarget) &&
                    !normTarget.contains(normCurTitle)
                if (pkgChanged || enteredDifferentTitledPage) {
                    pendingHomophoneTarget = null
                    pendingHomophoneSourcePkg = null
                    pendingHomophoneSourceTitle = null
                    homophoneTargetConfirmed = false
                }
            }

            // 0ms non-blocking homophone candidate lookup on current surface (never stored in KV history!).
            currentHomophoneMatches = if (!currentFrameRestricted && windowSnapshot != null) {
                visibleTextCache.surfacePhoneticMatches(
                    query = goal,
                    snapshot = windowSnapshot,
                    lumaSample = currentLuma,
                )
            } else {
                emptyList()
            }
            val rawHomophoneHint = if (!currentFrameRestricted) {
                visibleTextCache.formatEphemeralHomophoneHint(
                    matches = currentHomophoneMatches,
                    coordinateMode = coordMode,
                    geometry = geometry,
                )
            } else {
                null
            }
            val homophoneHint = rawHomophoneHint?.let {
                if (it.trimStart().startsWith("[OBSERVATION_ONLY")) it else "[OBSERVATION_ONLY]\n$it"
            }

            val lockedWithElements = !guideMode
            val speakWhileExec = _modelConfigState.value.speakWhileExecuting
            val kvSig = buildKvSignature(
                coordMode = coordMode,
                guideMode = guideMode,
                withElements = lockedWithElements,
                speakWhileExecuting = speakWhileExec,
            )
            lastKvSignature = kvSig
            val apiProto = ApiProtocol.fromWireName(kvSig.apiProtocol)
            if (sharedKv.resetCount > lastRecordedKvResets) {
                kvSentPrefsGen = -1L
                kvSentAppsGen = -1L
            }
            val kvKeepsExisting = sharedKv.willKeepExistingTurns(kvSig)
            val expectedGenBeforeProbe = if (kvKeepsExisting) sharedKv.currentGeneration else -1L
            val allowStaticPrefs = expectedGenBeforeProbe == -1L || kvSentPrefsGen != expectedGenBeforeProbe
            val allowStaticApps = expectedGenBeforeProbe == -1L || kvSentAppsGen != expectedGenBeforeProbe

            val includePrevImage = (shouldReflect || ineffectiveSteps >= 1) &&
                !currentFrameRestricted &&
                !lastFrameWasRestricted &&
                previousFrameJpeg != null
            val prevSize = previousFrameSize
            val prevSizeNote = if (includePrevImage &&
                prevSize != null &&
                prevSize != (geometry.captureWidth to geometry.captureHeight)
            ) {
                val (pw, ph) = prevSize
                "【上一帧尺寸提示】previousFrame 缩放尺寸为 ${pw}x${ph}，仅用于对比画面变化；当前最新帧为 ${geometry.captureWidth}x${geometry.captureHeight}，输出坐标请一律以当前最新帧为准。"
            } else {
                null
            }
            val deadPointHint = if (windowSnapshot != null) {
                deadPointGuard.formatHint(windowSnapshot, coordMode, geometry)
            } else {
                null
            }
            val cycleHint = cycleDetector.lastForbiddenHint(coordMode = coordMode, geometry = geometry)
            val probeBuild = buildProbeUserTextWithFlags(
                goal = goal,
                step = step,
                windowSnapshot = windowSnapshot,
                geometry = geometry,
                coordinateMode = coordMode,
                temporalHeader = if (currentFrameRestricted) null else temporalWindow?.promptHeader,
                hasRedCross = redCrossForFrame != null,
                isReflection = shouldReflect,
                lastStepFeedback = lastStepFeedback,
                cycleHint = cycleHint,
                deadPointHint = deadPointHint,
                prevFrameSizeNote = prevSizeNote,
                ephemeralHomophoneHint = homophoneHint,
                isRestrictedSurface = currentFrameRestricted,
                continuationContext = continuationContext,
                allowUserPreferences = allowStaticPrefs,
                allowInstalledApps = allowStaticApps,
            )
            val probeText = probeBuild.text
            val immutableSysPrompt = ModelPromptBuilder.buildImmutableSystemPrompt(
                guideMode = guideMode,
                useTools = kvSig.useToolCalls,
                withElements = lockedWithElements,
                speakWhileExecuting = speakWhileExec,
                coordinateMode = coordMode
            )
            val immutableTools = if (kvSig.useToolCalls) {
                ModelPromptBuilder.deterministicToolsString(
                    apiProtocol = apiProto,
                    guideMode = guideMode,
                    withElements = lockedWithElements,
                    siteEvidence = false,
                    coordinateMode = coordMode
                )
            } else {
                null
            }
            val kvSnapshot = sharedKv.buildProbeSnapshot(
                signature = kvSig,
                immutableSystemPrompt = immutableSysPrompt,
                immutableToolsJson = immutableTools,
                probe = SharedVisionKVSession.ProbeTurn(
                    text = probeText,
                    latestImageJpeg = latestJpeg,
                    previousImageJpeg = if (includePrevImage) previousFrameJpeg else null,
                    extraImages = if (currentFrameRestricted) emptyList() else temporalWindow?.toLabeledImages().orEmpty()
                )
            )
            if (kvSnapshot.kvResetCount > lastRecordedKvResets) {
                lastRecordedKvResets = kvSnapshot.kvResetCount
                kvSentPrefsGen = -1L
                kvSentAppsGen = -1L
                telemetry.recordKvReset("kv_compacted_or_reset")
            }

            fun stampKvProbeMetadataIfCommitted(committed: Boolean) {
                if (!committed) return
                if (probeBuild.includedUserPreferences) {
                    kvSentPrefsGen = kvSnapshot.generation
                }
                if (probeBuild.includedInstalledApps) {
                    kvSentAppsGen = kvSnapshot.generation
                }
            }

            // 4. Call planner (L1 fast or reflection with tools enabled!) with 1x bounded transient retry.
            val focusedMultiLine = windowSnapshot?.nodes?.firstOrNull { it.focused }?.isMultiLine == true
            val thinkingModeRaw = _modelConfigState.value.thinkingMode.trim().lowercase()
            val isStrictForRun = profilePort?.isStrictMode() == true
            val allowMicroBatch = !guideMode &&
                !shouldReflect &&
                !isStrictForRun &&
                _pendingConfirm.value == null &&
                kvSig.useToolCalls &&
                thinkingModeRaw == "off"
            val isFollowUpKV = kvSnapshot.committedTurns.isNotEmpty()
            val modelReq = ModelStepRequest(
                kvSnapshot = kvSnapshot,
                geometry = geometry,
                coordinateMode = coordMode,
                isReflection = shouldReflect,
                guideMode = guideMode,
                hasWindowElements = lockedWithElements,
                isFocusedMultiLine = focusedMultiLine,
                allowMicroBatch = allowMicroBatch,
                isFollowUpKV = isFollowUpKV,
            )
            val modelAnchor = telemetry.startAnchor()
            var plannedResult: PlannedModelStep? = null
            var attempt = 0
            while (plannedResult == null) {
                ensureEpoch(runEpoch)
                try {
                    plannedResult = modelPlanner.planStep(modelReq)
                } catch (ce: CancellationException) {
                    throw ce
                } catch (e: RateLimitException) {
                    if (attempt == 0) {
                        attempt++
                        val backoffMs = e.retryAfterSeconds
                            ?.let { (it * 1000.0).toLong().coerceIn(100L, MAX_MODEL_RATE_LIMIT_BACKOFF_MS) }
                            ?: MODEL_RETRY_BACKOFF_MS
                        delayWithEpochCheck(backoffMs, runEpoch)
                        continue
                    }
                    val safeMsg = TextSecurity.redactSensitive(e.message ?: "请求过于频繁")
                    return GoalLoopResult(SessionPhase.IDLE, "模型服务限流，请稍后重试（$safeMsg）", succeeded = false)
                } catch (e: ModelTransportException) {
                    if (e.retryable && attempt == 0) {
                        attempt++
                        delayWithEpochCheck(MODEL_RETRY_BACKOFF_MS, runEpoch)
                        continue
                    }
                    val safeMsg = TextSecurity.redactSensitive(e.message ?: "网络异常")
                    return GoalLoopResult(SessionPhase.IDLE, "模型请求失败：$safeMsg", succeeded = false)
                }
            }
            val planned = plannedResult
            if (planned.ttftMs > 0L) {
                telemetry.recordDurationNanos(LatencyStage.T6_MODEL_TTFT, planned.ttftMs * 1_000_000L, runId = runId, step = step)
            }
            telemetry.record(LatencyStage.T6_MODEL_TOTAL, modelAnchor, runId = runId, step = step)
            telemetry.recordTokenUsage(
                promptTokens = planned.promptTokens,
                completionTokens = planned.completionTokens,
                cachedTokens = planned.cachedPromptTokens,
                cacheMissTokens = planned.cacheMissTokens,
                isVoiceChannel = planned.isVoiceChannel,
                usageAvailable = planned.usageAvailable
            )

            ensureEpoch(runEpoch)

            val normalizedFinish = planned.finishReason.trim().lowercase()
            if (normalizedFinish !in TERMINAL_FINISH_REASONS) {
                consecutiveIncompleteSteps++
                ineffectiveSteps++
                previousFrameJpeg = if (currentFrameRestricted) null else prevCandidateJpeg
                previousFrameSize = if (currentFrameRestricted) null else prevCandidateSize
                lastFrameWasRestricted = currentFrameRestricted
                lastFrameLuma = currentLuma
                if (consecutiveIncompleteSteps >= 2) {
                    return GoalLoopResult(
                        SessionPhase.IDLE,
                        "模型响应连续不完整（${TextSecurity.redactSensitive(normalizedFinish.ifEmpty { "unknown" })}），已中止执行，请重试",
                        succeeded = false,
                    )
                }
                lastStepFeedback = "第${step}步模型响应未完整结束（${normalizedFinish.ifEmpty { "unknown" }}），未执行动作"
                continue
            }
            consecutiveIncompleteSteps = 0

            if (planned.actions.isEmpty()) {
                val msg = planned.spokeText?.trim().orEmpty()
                if (allowSpokenFeedback && msg.isNotEmpty()) {
                    val spokenMsg = when {
                        msg.startsWith("模型动作格式未通过校验") -> "动作格式有误，未执行"
                        currentFrameRestricted -> "已收到回复，请查看屏幕"
                        else -> msg
                    }
                    speakFeedbackAsync(spokenMsg, runEpoch)
                }
                return GoalLoopResult(SessionPhase.IDLE, msg.ifEmpty { "未收到可执行动作" }, succeeded = false)
            }

            val firstActionRaw = planned.actions.first()
            // Ambient ignored probe MUST NOT mutate committed KV history!
            if (firstActionRaw is Action.Done && firstActionRaw.completion == "ambient_ignored") {
                return GoalLoopResult(SessionPhase.IDLE, "", succeeded = false)
            }

            val cleanCommittedProbe = SharedVisionKVSession.stripEphemeralObservations(
                TextSecurity.redactSensitive(probeText)
            )
            val pureSafeReply = TextSecurity.redactSensitive(planned.rawAssistantReply)

            // 4.5a Android-adapted One-Shot Homophone Search Soft Intercept:
            // If current surface has a UNIQUE EXACT_HOMOPHONE (no literal match, not explicit search/glyph override),
            // skip Search or typing that homophone query into a search bar ONCE and guide direct click;
            // allow through immediately on model's second insistence.
            if (!currentFrameRestricted && windowSnapshot != null &&
                !PhoneticMatcher.isExplicitSearchOrGlyphOverride(goal)
            ) {
                val softInterceptMatch = findOneShotHomophoneSearchIntercept(
                    action = firstActionRaw,
                    snapshot = windowSnapshot,
                    matches = currentHomophoneMatches,
                    alreadyIntercepted = homophoneSoftInterceptedQueries,
                )
                if (softInterceptMatch != null) {
                    val interceptKey = "${softInterceptMatch.querySpan}|${softInterceptMatch.label}"
                    homophoneSoftInterceptedQueries.add(interceptKey)
                    val coordDesc = formatHomophoneLocation(softInterceptMatch, coordMode, geometry)
                    lastStepFeedback = "[未执行 · 同音直点提示] 当前画面已有唯一精确同音候选「${softInterceptMatch.label}」$coordDesc，已跳过一次搜索。请核对是否直接点击「${softInterceptMatch.label}」；若确认需按原字词搜索，请再次发起。"
                    val committed = sharedKv.commitTurn(
                        userText = cleanCommittedProbe,
                        assistantReply = pureSafeReply,
                        stepTag = "step_$step",
                        expectedGeneration = kvSnapshot.generation,
                        timestampNanos = nanoClock.nowNanos()
                    )
                    stampKvProbeMetadataIfCommitted(committed)
                    previousFrameJpeg = if (currentFrameRestricted) null else prevCandidateJpeg
                    previousFrameSize = if (currentFrameRestricted) null else prevCandidateSize
                    lastFrameWasRestricted = currentFrameRestricted
                    lastFrameLuma = currentLuma
                    continue
                }
            }

            // 4.5b ProgressGuard 0ms dead-point local intercept (zero execute / zero idle sleep!).
            if (windowSnapshot != null && (firstActionRaw is Action.ClickElement || (firstActionRaw is Action.Click && firstActionRaw.count == 1))) {
                val alignedPreview = alignClickToUniqueTarget(firstActionRaw, planned.targetLabel, windowSnapshot, geometry)
                val deadHit = deadPointGuard.findMatch(alignedPreview, windowSnapshot, geometry)
                if (deadHit != null) {
                    deadPointGuard.recordBlockedHit(deadHit)
                    ineffectiveSteps = maxOf(ineffectiveSteps + 1, 2)
                    lastStepProgressed = false
                    val blockedCoord = formatDeadPointCoord(deadHit, coordMode, geometry)
                    lastStepFeedback = "[BLOCKED · 未执行] 该落点（$blockedCoord）此前点击已无进展，已被无效落点禁区拦截；请换用其他控件、图标或滚动查找，严禁重复点击同一位置。"
                    val cycleLen = cycleDetector.record(
                        action = alignedPreview,
                        progressed = false,
                        windowKey = FastBurstCycleDetector.windowKey(windowSnapshot),
                        axDigest = FastBurstCycleDetector.axDigest(windowSnapshot),
                        packageName = windowSnapshot.packageName,
                    )
                    if (cycleLen > 0) consecutiveCycleHits++
                    val committed = sharedKv.commitTurn(
                        userText = cleanCommittedProbe,
                        assistantReply = pureSafeReply,
                        stepTag = "step_$step",
                        expectedGeneration = kvSnapshot.generation,
                        timestampNanos = nanoClock.nowNanos()
                    )
                    stampKvProbeMetadataIfCommitted(committed)
                    if (consecutiveCycleHits >= MAX_CONSECUTIVE_CYCLES) {
                        return GoalLoopResult(SessionPhase.IDLE, "检测到反复循环卡顿（已拦截重复无效落点），请告诉我下一步或手动协助一下。", succeeded = false)
                    }
                    previousFrameJpeg = if (currentFrameRestricted) null else prevCandidateJpeg
                    previousFrameSize = if (currentFrameRestricted) null else prevCandidateSize
                    lastFrameWasRestricted = currentFrameRestricted
                    lastFrameLuma = currentLuma
                    continue
                }
            }

            // 5. Coordinate normalization + validation + safety + dispatch
            lastActionBeforePkg = windowSnapshot?.packageName ?: systemGuard.state.value.activePackage
            val homophoneConfirmForStep = if (pendingHomophoneTarget != null &&
                !homophoneTargetConfirmed &&
                !alreadyInUniqueHomophoneChat &&
                isHighRiskHomophoneFollowUp(firstActionRaw, windowSnapshot, geometry)
            ) pendingHomophoneTarget else null
            val focusedEditableBeforeStep = windowSnapshot?.nodes?.firstOrNull { it.focused && it.editable && !it.isPassword }
            val stepResult = dispatchWithSafetyAndConfirm(
                action = firstActionRaw,
                snapshot = windowSnapshot,
                geometry = geometry,
                goal = goal,
                runId = runId,
                step = step,
                runEpoch = runEpoch,
                runTurnId = runTurnId,
                speechStartedNanos = speechStartedNanos,
                userRequestedHomeEscape = userRequestedHomeEscape,
                alreadyApprovedInBatch = false,
                targetLabelHint = planned.targetLabel,
                isRestrictedSurface = currentFrameRestricted,
                allowSpokenFeedback = allowSpokenFeedback,
                coordMode = coordMode,
                homophoneConfirmTarget = homophoneConfirmForStep,
            )
            if (stepResult.homophoneConfirmed && !stepResult.retryWithoutProgress) {
                homophoneTargetConfirmed = true
            }

            if (stepResult.retryWithoutProgress) {
                consecutiveStaleWindowRetries++
                if (consecutiveStaleWindowRetries >= MAX_CONSECUTIVE_STALE_WINDOW_RETRIES) {
                    return GoalLoopResult(
                        SessionPhase.IDLE,
                        "前台窗口持续变化或被遮挡，已暂停执行，请重试",
                        succeeded = false,
                    )
                }
                // Window/focus changed mid-thought: do NOT count as progress or ineffective, do NOT commit KV!
                lastStepWasMutating = false
                lastStepHadDomOrFocusChange = false
                lastStepWasScrollLike = false
                lastActionRedCross = null
                previousFrameJpeg = null
                previousFrameSize = null
                lastFrameWasRestricted = currentFrameRestricted
                lastFrameLuma = currentLuma
                lastStepFeedback = "上一轮思考期间前台窗口已切换，未执行旧动作，已按最新画面重新规划"
                continue
            }
            consecutiveStaleWindowRetries = 0

            if (stepResult.continueLoopFromDone) {
                consecutiveIncompleteDoneCount++
                if (!stepResult.skipKvCommit) {
                    val committed = sharedKv.commitTurn(
                        userText = cleanCommittedProbe,
                        assistantReply = pureSafeReply,
                        stepTag = "step_$step",
                        expectedGeneration = kvSnapshot.generation,
                        timestampNanos = nanoClock.nowNanos()
                    )
                    stampKvProbeMetadataIfCommitted(committed)
                }
                if (consecutiveIncompleteDoneCount >= MAX_CONSECUTIVE_INCOMPLETE_DONES) {
                    val finalMsg = stepResult.terminalMessage ?: "任务未完成验证，请确认当前进度"
                    if (allowSpokenFeedback && finalMsg.isNotBlank()) {
                        val spokenMsg = if (currentFrameRestricted) "任务尚未完全完成，请查看屏幕" else finalMsg
                        speakFeedbackAsync(spokenMsg, runEpoch)
                    }
                    return GoalLoopResult(SessionPhase.IDLE, finalMsg, succeeded = false)
                }
                lastStepFeedback = stepResult.feedbackNote ?: "上一步仅上报阶段性进展，请继续完成剩余步骤并在确认完成后调用 done(completion=verified)"
                previousFrameJpeg = if (currentFrameRestricted) null else prevCandidateJpeg
                previousFrameSize = if (currentFrameRestricted) null else prevCandidateSize
                lastFrameWasRestricted = currentFrameRestricted
                lastFrameLuma = currentLuma
                continue
            }
            consecutiveIncompleteDoneCount = 0

            if (stepResult.terminalMessage != null) {
                // Never persist raw/unredacted replies from blocked or secret-containing turns onto SharedKV.
                if (!stepResult.skipKvCommit) {
                    val committed = sharedKv.commitTurn(
                        userText = cleanCommittedProbe,
                        assistantReply = pureSafeReply,
                        stepTag = "step_$step",
                        expectedGeneration = kvSnapshot.generation,
                        timestampNanos = nanoClock.nowNanos()
                    )
                    stampKvProbeMetadataIfCommitted(committed)
                }
                return GoalLoopResult(
                    stepResult.terminalPhase ?: SessionPhase.IDLE,
                    stepResult.terminalMessage,
                    succeeded = stepResult.terminalSucceeded,
                )
            }

            if (!stepResult.executed) {
                ineffectiveSteps++
                lastStepProgressed = false
                lastActionRedCross = null
                lastStepFeedback = "第${step}步「${describeAction(firstActionRaw, coordMode, geometry)}」执行失败：${stepResult.feedbackNote ?: "未生效"}"
                if (FastBurstCycleDetector.hasSideEffect(firstActionRaw) && windowSnapshot != null) {
                    val failCycleLen = cycleDetector.record(
                        action = firstActionRaw,
                        progressed = false,
                        windowKey = FastBurstCycleDetector.windowKey(windowSnapshot),
                        axDigest = FastBurstCycleDetector.axDigest(windowSnapshot),
                        packageName = lastActionBeforePkg,
                    )
                    if (failCycleLen > 0) {
                        consecutiveCycleHits++
                        ineffectiveSteps = maxOf(ineffectiveSteps, 2)
                    } else {
                        consecutiveCycleHits = 0
                    }
                }
                // Commit pure probe + pure reply (feedback goes in NEXT turn's probeText header, never polluting assistantReply!).
                if (!stepResult.skipKvCommit) {
                    val committed = sharedKv.commitTurn(
                        userText = cleanCommittedProbe,
                        assistantReply = pureSafeReply,
                        stepTag = "step_$step",
                        expectedGeneration = kvSnapshot.generation,
                        timestampNanos = nanoClock.nowNanos()
                    )
                    stampKvProbeMetadataIfCommitted(committed)
                }
                previousFrameJpeg = if (currentFrameRestricted) null else prevCandidateJpeg
                previousFrameSize = if (currentFrameRestricted) null else prevCandidateSize
                lastFrameWasRestricted = currentFrameRestricted
                lastFrameLuma = currentLuma
                continue
            }

            val dispatchedAction = stepResult.normalizedAction ?: firstActionRaw
            val dispatchedTargetNode = resolveTargetNode(dispatchedAction, windowSnapshot, geometry)
            // Track non-literal homophone contact click WITHOUT popping redundant confirmation on open/browse!
            val clickedHomophone = findClickedNonLiteralHomophone(
                action = dispatchedAction,
                snapshot = windowSnapshot,
                geometry = geometry,
                matches = currentHomophoneMatches,
            )
            if (clickedHomophone != null) {
                pendingHomophoneTarget = clickedHomophone
                pendingHomophoneSourcePkg = windowSnapshot?.packageName
                pendingHomophoneSourceTitle = windowSnapshot?.title
                homophoneTargetConfirmed = false
                alreadyInUniqueHomophoneChat = false
            } else if (pendingHomophoneTarget != null) {
                val clickedLiteral = findClickedLiteralMatch(
                    action = dispatchedAction,
                    snapshot = windowSnapshot,
                    geometry = geometry,
                    matches = currentHomophoneMatches,
                )
                val onSourceList = windowSnapshot != null &&
                    windowSnapshot.packageName == pendingHomophoneSourcePkg &&
                    PhoneticMatcher.normalizeForLabelMatch(windowSnapshot.title) ==
                    PhoneticMatcher.normalizeForLabelMatch(pendingHomophoneSourceTitle.orEmpty())
                val clickedLabel = dispatchedTargetNode?.let(::extractNodeLabel).orEmpty()
                val normClicked = PhoneticMatcher.normalizeForLabelMatch(clickedLabel)
                val normTarget = PhoneticMatcher.normalizeForLabelMatch(pendingHomophoneTarget!!.label)
                val isHighRisk = HOMOPHONE_HIGH_RISK_LABELS.any { clickedLabel.lowercase().contains(it) }
                val isOtherListContact = onSourceList &&
                    (dispatchedAction is Action.Click || dispatchedAction is Action.ClickElement) &&
                    dispatchedTargetNode?.editable != true &&
                    !isHighRisk &&
                    normClicked.isNotEmpty() &&
                    !normClicked.contains(normTarget) &&
                    !normTarget.contains(normClicked) &&
                    !SEARCH_FIELD_KEYWORDS.any { clickedLabel.lowercase().contains(it) }
                if (clickedLiteral != null || isOtherListContact) {
                    pendingHomophoneTarget = null
                    pendingHomophoneSourcePkg = null
                    pendingHomophoneSourceTitle = null
                    homophoneTargetConfirmed = false
                }
            }

            val isWaitAction = dispatchedAction is Action.Wait
            val isMutatingAction = FastBurstCycleDetector.hasSideEffect(dispatchedAction)
            val isScrollLikeAction = dispatchedAction is Action.Scroll || (
                dispatchedAction is Action.Drag &&
                    kotlin.math.abs(dispatchedAction.to.y - dispatchedAction.from.y) >= 150 &&
                    kotlin.math.abs(dispatchedAction.to.x - dispatchedAction.from.x) * 2 <=
                    kotlin.math.abs(dispatchedAction.to.y - dispatchedAction.from.y)
                )
            val beforeAxDigest = windowSnapshot?.let { FastBurstCycleDetector.axDigest(it) } ?: 0
            val beforeToggleDigest = windowSnapshot?.let(::toggleStateDigest) ?: 0

            // Wait already performed its own bounded awaitSettle inside dispatchWithSafetyAndConfirm!
            if (isWaitAction) {
                SettleOutcome(SettleExitReason.QUIET, dispatchedAction.let { (it as Action.Wait).ms.toLong() }, 0, false, 0.0)
            } else {
                val policy = settlePolicyFor(dispatchedAction, isScrollLikeAction)
                val settleAnchor = telemetry.startAnchor()
                var switchedPkgAtNs: Long? = null
                val earlyPred: (suspend () -> Boolean)? = if (dispatchedAction is Action.Activate) {
                    {
                        val curPkg = systemGuard.state.value.activePackage
                        if (curPkg.isNotEmpty() && curPkg != lastActionBeforePkg) {
                            val nowNs = nanoClock.nowNanos()
                            val firstSeen = switchedPkgAtNs ?: nowNs.also { switchedPkgAtNs = it }
                            if ((nowNs - firstSeen) / 1_000_000L >= 60L) {
                                true
                            } else {
                                val probeSnap = captureProvider.snapshotWindow(SCROLL_READ_BUDGET)
                                probeSnap != null && probeSnap.packageName == curPkg && probeSnap.nodes.isNotEmpty()
                            }
                        } else {
                            switchedPkgAtNs = null
                            false
                        }
                    }
                } else null
                idleWaiter.awaitSettle(
                    uiChangeCount = systemGuard.uiChangeCount,
                    minInitialWaitMs = policy.initMs,
                    isCancelled = { sessionEpoch.get() != runEpoch },
                    earlyExitPredicate = earlyPred,
                    animCapOverrideMs = policy.animCapMs,
                    quietMsOverrideMs = policy.quietMs,
                ).also { outcome ->
                    telemetry.record(
                        stage = LatencyStage.T9_IDLE_SETTLE,
                        anchor = settleAnchor,
                        runId = runId,
                        step = step,
                        exitReason = outcome.exitReason.code
                    )
                    if (outcome.exitReason == SettleExitReason.CANCELLED) {
                        throw CancellationException("Epoch changed during settle")
                    }
                }
            }

            // Only pull an immediate post-action snapshot when feeding a micro-batch;
            // single steps reconcile progress on the next turn's parallel t4 snapshot (zero extra tree read!).
            val needImmediateAfterSnap = planned.actions.size >= 2 || activeBatch != null
            val afterSnap = if (needImmediateAfterSnap) {
                captureProvider.snapshotWindow(if (isScrollLikeAction) SCROLL_READ_BUDGET else NORMAL_READ_BUDGET)
            } else {
                null
            }
            val afterAxDigest = afterSnap?.let { FastBurstCycleDetector.axDigest(it) } ?: beforeAxDigest
            val scrollContentChanged = afterSnap != null && afterAxDigest != beforeAxDigest
            val windowChanged = afterSnap != null && afterSnap.signature != lastWindowSig
            val focusMoved = afterSnap != null && focusChanged(windowSnapshot, afterSnap)
            val toggleChangedNow = afterSnap != null && toggleStateChanged(windowSnapshot, afterSnap)
            val wasAlreadyFocusedEditable = isAlreadyFocusedEditableTap(dispatchedAction, dispatchedTargetNode, focusedEditableBeforeStep, geometry)
            val focusReadyNow = needImmediateAfterSnap && wasAlreadyFocusedEditable &&
                !windowChanged && !focusMoved && !toggleChangedNow &&
                afterSnap?.nodes?.firstOrNull { it.focused && it.editable && !it.isPassword }?.bounds ==
                focusedEditableBeforeStep?.bounds
            val domOrFocusChanged = if (needImmediateAfterSnap) {
                if (isScrollLikeAction) {
                    scrollContentChanged || focusMoved || toggleChangedNow ||
                        (afterSnap != null && afterSnap.packageName != lastActionBeforePkg)
                } else {
                    stepResult.changed || windowChanged || focusMoved || toggleChangedNow ||
                        (dispatchedAction is Action.Activate && afterSnap?.packageName != lastActionBeforePkg)
                }
            } else {
                stepResult.changed
            }
            val feedbackNote = buildString {
                append("第").append(step).append("步「").append(describeAction(dispatchedAction, coordMode, geometry)).append("」已派发")
                if (!stepResult.feedbackNote.isNullOrBlank()) {
                    append("（").append(TextSecurity.redactSensitive(stepResult.feedbackNote)).append("）")
                }
                if (afterSnap != null && afterSnap.packageName != lastActionBeforePkg) {
                    append("，页面切换至 ").append(afterSnap.packageName)
                } else if (focusMoved) {
                    append("，焦点已移动")
                } else if (toggleChangedNow) {
                    append("，开关或选中状态已更新")
                } else if (if (isScrollLikeAction) scrollContentChanged else windowChanged) {
                    append("，控件树已更新")
                } else if (focusReadyNow) {
                    append("；输入框已聚焦可输入，请直接调用 text 输入文字，勿重复点击")
                }
            }
            lastStepFeedback = feedbackNote
            // Commit EXACT sent probe (stripped of [OBSERVATION_ONLY]) + PURE assistantReply (zero feedback suffix!).
            val committed = sharedKv.commitTurn(
                userText = cleanCommittedProbe,
                assistantReply = pureSafeReply,
                stepTag = "step_$step",
                expectedGeneration = kvSnapshot.generation,
                timestampNanos = nanoClock.nowNanos()
            )
            stampKvProbeMetadataIfCommitted(committed)

            if (isMutatingAction) {
                lastNonWaitActionNanos = nanoClock.nowNanos()
                pendingVoiceWindow = null
                lastActionRedCross = redCrossPointFor(dispatchedAction, geometry, windowSnapshot)?.let { spec ->
                    com.aircue.android.safety.RedCrossAnchor(
                        spec = spec,
                        packageName = windowSnapshot?.packageName ?: systemGuard.state.value.activePackage,
                        windowId = windowSnapshot?.windowId ?: -1,
                        geometryEpoch = geometry.geometryEpoch,
                        sourceWidth = geometry.sourceWidth,
                        sourceHeight = geometry.sourceHeight,
                    )
                }
                lastActionUnitPoint = actionUnitPointFor(dispatchedAction, windowSnapshot, geometry)
                lastActionTargetLabel = planned.targetLabel?.trim().orEmpty()
                    .ifEmpty { dispatchedTargetNode?.let(::extractNodeLabel).orEmpty() }
                lastActionWasAlreadyFocusedEditable = wasAlreadyFocusedEditable
                lastActionBeforeToggleDigest = beforeToggleDigest
                lastStepWasMutating = true
                lastStepHadDomOrFocusChange = domOrFocusChanged
                lastStepWasScrollLike = isScrollLikeAction
                lastStepBeforeAxDigest = beforeAxDigest
                lastStepBeforeSnap = windowSnapshot
                lastDispatchedAction = dispatchedAction
                lastActionWasHighRisk = dispatchedAction is Action.Close ||
                    DestructiveGuard.isIrreversibleLabel(lastActionTargetLabel)
            } else {
                // Non-mutating Wait/Annotate must NOT reset ineffectiveSteps; repeated Wait increments it safely.
                if (isWaitAction) {
                    ineffectiveSteps++
                }
                lastStepWasMutating = false
                lastStepHadDomOrFocusChange = false
                lastStepWasScrollLike = false
                lastActionUnitPoint = null
                lastActionWasAlreadyFocusedEditable = false
                lastActionWasHighRisk = false
                if (domOrFocusChanged) {
                    lastActionRedCross = null
                }
            }

            // 6. Queue remaining actions ONLY as a strict bounded ActionBatch (re-reviewed per step!).
            if (planned.actions.size >= 2 && windowSnapshot != null) {
                val created = ActionBatch.tryCreate(planned.actions, windowSnapshot, runEpoch)
                if (created != null) {
                    activeBatch = created
                } else {
                    val droppedTail = planned.actions.drop(1)
                    val rejectReason = batchRejectReasonFor(planned.actions, windowSnapshot)
                    lastStepFeedback = appendFeedback(
                        lastStepFeedback,
                        formatDroppedBatchReceipt(droppedTail, rejectReason, coordMode, geometry)
                    )
                }
            }

            if (afterSnap != null) {
                lastWindowSig = afterSnap.signature
            }
            if (isMutatingAction && afterSnap != null) {
                val droppedByFeedback = activeBatch?.recordFeedback(
                    dispatchedAction,
                    changed = domOrFocusChanged,
                    focusMoved = focusMoved,
                    focusReady = focusReadyNow,
                    clickedEditable = dispatchedTargetNode?.editable == true,
                ) ?: emptyList()
                if (droppedByFeedback.isNotEmpty()) {
                    val abortReason = activeBatch?.lastAbortReason
                    activeBatch = null
                    lastStepFeedback = appendFeedback(
                        lastStepFeedback,
                        formatDroppedBatchReceipt(droppedByFeedback, abortReason, coordMode, geometry)
                    )
                } else if (activeBatch?.isEmpty == true) {
                    activeBatch = null
                }
            }
            lastStepProgressed = if (isMutatingAction) (domOrFocusChanged || focusReadyNow) else lastStepProgressed
            previousFrameJpeg = if (currentFrameRestricted) null else prevCandidateJpeg
            previousFrameSize = if (currentFrameRestricted) null else prevCandidateSize
            lastFrameWasRestricted = currentFrameRestricted
            lastFrameLuma = currentLuma
        }

        return GoalLoopResult(SessionPhase.IDLE, "已达到单次任务步数上限（$maxStepsPerRun 步），请确认当前进度。", succeeded = false)
    }

    private suspend fun executeL0Proposal(
        proposal: SessionLocalProposal,
        goal: String,
        snapshot: WindowSnapshot?,
        runId: String,
        runEpoch: Long,
        runTurnId: Long,
        speechStartedNanos: Long,
        userRequestedHomeEscape: Boolean,
        allowSpokenFeedback: Boolean = true,
    ): GoalLoopResult? {
        val geom = captureProvider.currentGeometry() ?: lastObservedGeometry ?: defaultFallbackGeometry()
        return when (proposal) {
            is SessionLocalProposal.ActionProposal -> {
                val res = dispatchWithSafetyAndConfirm(
                    action = proposal.action,
                    snapshot = snapshot,
                    geometry = geom,
                    goal = goal,
                    runId = runId,
                    step = 0,
                    runEpoch = runEpoch,
                    runTurnId = runTurnId,
                    speechStartedNanos = speechStartedNanos,
                    userRequestedHomeEscape = userRequestedHomeEscape,
                    alreadyApprovedInBatch = false,
                    allowSpokenFeedback = allowSpokenFeedback,
                )
                if (res.executed) {
                    if (proposal.action is Action.Scroll) {
                        localPlanner.onScrollExecuted(proposal.action, snapshot)
                    }
                    val ga = (proposal.action as? Action.GlobalAction)?.action
                    if (allowSpokenFeedback && !_homeState.value.isMuted) {
                        when (ga) {
                            GlobalActionType.BACK -> speakFeedbackAsync("已返回", runEpoch)
                            GlobalActionType.HOME -> speakFeedbackAsync("已回桌面", runEpoch)
                            else -> Unit
                        }
                    }
                    if (proposal.action is Action.Activate) {
                        localPlanner.resetContinuation()
                        val hasQueued = synchronized(runLock) { continuationQueue.isNotEmpty() }
                        if (hasQueued) {
                            val beforePkg = snapshot?.packageName ?: systemGuard.state.value.activePackage
                            val settle = idleWaiter.awaitSettle(
                                uiChangeCount = systemGuard.uiChangeCount,
                                minInitialWaitMs = 260L,
                                isCancelled = { sessionEpoch.get() != runEpoch },
                                earlyExitPredicate = {
                                    val curPkg = systemGuard.state.value.activePackage
                                    curPkg.isNotEmpty() && curPkg != beforePkg
                                },
                            )
                            if (settle.exitReason == SettleExitReason.CANCELLED) {
                                throw CancellationException("Epoch changed during L0 activate settle")
                            }
                        }
                    }
                    GoalLoopResult(res.terminalPhase ?: SessionPhase.IDLE, res.terminalMessage ?: proposal.reason, succeeded = true)
                } else if (res.terminalMessage != null) {
                    localPlanner.resetContinuation()
                    GoalLoopResult(res.terminalPhase ?: SessionPhase.IDLE, res.terminalMessage, succeeded = res.terminalSucceeded)
                } else {
                    localPlanner.resetContinuation()
                    null
                }
            }
            is SessionLocalProposal.DeviceProposal -> {
                if (_homeState.value.guideMode) {
                    telemetry.recordRiskBlock(
                        ruleName = "guide_mode_device_control",
                        riskLevel = "LOW",
                        redactedApp = systemGuard.state.value.activePackage,
                        actionKind = "device_control",
                    )
                    return GoalLoopResult(SessionPhase.IDLE, "引导标注模式下仅绘制标注，不调节音量或媒体控制", succeeded = false)
                }
                val guard = systemGuard.state.value
                val pkg = snapshot?.packageName?.ifBlank { guard.activePackage } ?: guard.activePackage
                val act = snapshot?.activityName?.ifBlank { guard.activeActivity } ?: guard.activeActivity
                val title = snapshot?.title?.ifBlank { guard.activeWindowTitle } ?: guard.activeWindowTitle
                val hasPwd = snapshot?.nodes?.any { it.isPassword && it.focused } == true
                val isSecure = snapshot?.isSecureWindow == true
                val pkgPolicy = PasswordManagerBlocklist.evaluate(pkg, act, title, customHardBlockPackages)
                if (guard.isScreenLocked || guard.isScreenOff || hasPwd || isSecure || pkgPolicy == RiskPolicy.HARD_BLOCK) {
                    voiceOnsetTimeline.purge()
                    if (hasPwd || isSecure) {
                        blockedByFrameSurface = true
                    }
                    interruptTtsOnHardBlock()
                    updatePrivacyUi(PrivacyLevel.HARD_BLOCK_RED, "敏感页面 · 已静音并清空缓存")
                    telemetry.recordRiskBlock("l0_device_hard_block", "HIGH", pkg, "device_control")
                    return GoalLoopResult(SessionPhase.BLOCKED, "检测到锁屏/密码/敏感界面，已拦截设备控制", succeeded = false)
                }
                val deviceReview = DestructiveGuard.review(
                    Action.GlobalAction(GlobalActionType.BACK),
                    buildReviewContext(snapshot, null, goal, userRequestedHomeEscape),
                    customHardBlockPackages,
                )
                if (deviceReview.verdict == ReviewVerdict.BLOCK) {
                    telemetry.recordRiskBlock(deviceReview.ruleName.ifEmpty { "l0_device_block" }, deviceReview.risk.name, pkg, "device_control")
                    return GoalLoopResult(SessionPhase.BLOCKED, deviceReview.reason, succeeded = false)
                }
                val execAnchor = telemetry.startAnchor()
                val outcome = actionMutex.withLock {
                    ensureEpoch(runEpoch)
                    actionExecutor.executeDeviceControl(proposal.control)
                }
                telemetry.record(LatencyStage.T8_ACTION_DISPATCH, execAnchor, runId = runId, step = 0, outcome = outcome.path)
                updateLastAction(proposal.reason, outcome)
                GoalLoopResult(
                    SessionPhase.IDLE,
                    if (outcome.dispatched) proposal.reason else (outcome.errorMessage ?: "控制失败"),
                    succeeded = outcome.dispatched,
                )
            }
        }
    }

    private data class FrameEncodeBundle(
        val luma: ByteArray,
        val latestJpeg: ByteArray,
        val prevJpeg: ByteArray?,
        val prevSize: Pair<Int, Int>?,
    )

    private data class DispatchStepResult(
        val executed: Boolean,
        val changed: Boolean = false,
        val normalizedAction: Action? = null,
        val terminalPhase: SessionPhase? = null,
        val terminalMessage: String? = null,
        val terminalSucceeded: Boolean = false,
        val skipKvCommit: Boolean = false,
        val retryWithoutProgress: Boolean = false,
        val feedbackNote: String? = null,
        val homophoneConfirmed: Boolean = false,
        val continueLoopFromDone: Boolean = false,
    )

    private suspend fun dispatchWithSafetyAndConfirm(
        action: Action,
        snapshot: WindowSnapshot?,
        geometry: ScreenGeometry,
        goal: String,
        runId: String,
        step: Int,
        runEpoch: Long,
        runTurnId: Long = runEpoch,
        speechStartedNanos: Long,
        userRequestedHomeEscape: Boolean,
        alreadyApprovedInBatch: Boolean,
        targetLabelHint: String? = null,
        isRestrictedSurface: Boolean = false,
        allowSpokenFeedback: Boolean = true,
        coordMode: CoordinateMode = CoordinateMode.NORMALIZED_1000,
        homophoneConfirmTarget: PhoneticMatch? = null,
    ): DispatchStepResult {
        val safetyAnchor = telemetry.startAnchor()

        // Single-line text sanitization MUST run before ActionValidator.validate (which rejects raw \r/\n).
        // Coordinate normalization is performed strictly once at the model/planner boundary (RFC-v2 §4.1).
        val focusedNode = snapshot?.nodes?.firstOrNull { it.focused && it.isPassword }
            ?: snapshot?.nodes?.firstOrNull { it.focused }
        val isSingleLine = focusedNode != null && focusedNode.editable && !focusedNode.isMultiLine
        val preSanitizedAction = if (action is Action.Text && isSingleLine) {
            if (TextSecurity.containsSecretAcrossLineBreaks(action.text)) {
                return DispatchStepResult(false, feedbackNote = "检测到疑似密钥或令牌，已拦截输入", skipKvCommit = true)
            }
            val stripped = TextSecurity.stripLineBreaksForSingleLine(action.text)
            if (stripped.isBlank()) {
                return DispatchStepResult(false, feedbackNote = "单行输入内容为空", skipKvCommit = true)
            }
            Action.Text(stripped)
        } else {
            action
        }

        val validated = when (val vr = ActionValidator.validate(preSanitizedAction, allowMultilineText = !isSingleLine)) {
            is ValidationResult.Valid -> vr.action
            is ValidationResult.Invalid -> {
                telemetry.record(LatencyStage.T7_SAFETY_AND_MAP, safetyAnchor, runId = runId, step = step, outcome = "invalid")
                return DispatchStepResult(false, feedbackNote = vr.error, skipKvCommit = true)
            }
        }

        // Terminal pure actions (5-state Action.Done contract)
        if (validated is Action.Done) {
            val comp = validated.completion?.trim()?.lowercase().orEmpty()
            val rem = validated.remaining?.trim()?.takeIf { it.isNotEmpty() }
            telemetry.record(LatencyStage.T7_SAFETY_AND_MAP, safetyAnchor, runId = runId, step = step, outcome = "done_${comp.ifEmpty { "verified" }}")
            return when (comp) {
                "ambient_ignored" -> {
                    DispatchStepResult(
                        executed = false,
                        terminalPhase = SessionPhase.IDLE,
                        terminalMessage = "",
                        terminalSucceeded = false,
                        skipKvCommit = true,
                    )
                }
                "progress", "replan" -> {
                    val base = validated.summary.ifEmpty { "尚未完成" }
                    val remSuffix = if (rem != null) "（待完成：$rem）" else ""
                    val msg = "$base$remSuffix"
                    DispatchStepResult(
                        executed = false,
                        terminalMessage = msg,
                        terminalSucceeded = false,
                        feedbackNote = "第${step}步模型返回了未最终完成的 done($comp)：$msg；请继续执行剩余步骤，全部完成后再调用 done(completion=verified)",
                        continueLoopFromDone = true,
                    )
                }
                "unverified" -> {
                    val base = validated.summary.ifEmpty { "操作结果待确认" }
                    val msg = if (rem != null) "$base（待确认：$rem）" else base
                    if (allowSpokenFeedback && msg.isNotBlank()) {
                        val spokenMsg = if (isRestrictedSurface) "操作结果待确认，请查看屏幕" else msg
                        speakFeedbackAsync(spokenMsg, runEpoch)
                    }
                    DispatchStepResult(
                        executed = false,
                        terminalPhase = SessionPhase.IDLE,
                        terminalMessage = msg,
                        terminalSucceeded = false,
                    )
                }
                else -> {
                    // "verified" or blank/omitted
                    val msg = validated.summary.ifEmpty { "已完成" }
                    if (allowSpokenFeedback && msg.isNotBlank()) {
                        val spokenMsg = if (isRestrictedSurface) "操作已完成，请查看屏幕" else msg
                        speakFeedbackAsync(spokenMsg, runEpoch)
                    }
                    DispatchStepResult(
                        executed = false,
                        terminalPhase = SessionPhase.IDLE,
                        terminalMessage = msg,
                        terminalSucceeded = true,
                    )
                }
            }
        }
        if (validated is Action.Ask) {
            telemetry.record(LatencyStage.T7_SAFETY_AND_MAP, safetyAnchor, runId = runId, step = step, outcome = "ask")
            if (allowSpokenFeedback && validated.question.isNotBlank()) {
                val spokenMsg = if (isRestrictedSurface) "需要你确认，请查看屏幕" else validated.question
                speakFeedbackAsync(spokenMsg, runEpoch)
            }
            return DispatchStepResult(false, terminalPhase = SessionPhase.IDLE, terminalMessage = validated.question)
        }
        if (validated is Action.Release) {
            telemetry.record(LatencyStage.T7_SAFETY_AND_MAP, safetyAnchor, runId = runId, step = step, outcome = "release")
            actionExecutor.cancelActiveGestures()
            return DispatchStepResult(true, changed = false, normalizedAction = validated)
        }
        if (validated is Action.Wait) {
            telemetry.record(LatencyStage.T7_SAFETY_AND_MAP, safetyAnchor, runId = runId, step = step, outcome = "wait")
            val waitMs = validated.ms.toLong().coerceIn(0L, 10_000L)
            val outcome = idleWaiter.awaitSettle(
                uiChangeCount = systemGuard.uiChangeCount,
                minInitialWaitMs = waitMs,
                isCancelled = { sessionEpoch.get() != runEpoch },
                animCapOverrideMs = waitMs,
                quietMsOverrideMs = 0L,
                hardCapOverrideMs = waitMs.coerceIn(1_500L, 10_000L),
            )
            if (outcome.exitReason == SettleExitReason.CANCELLED) throw CancellationException("Epoch changed")
            return DispatchStepResult(true, changed = false, normalizedAction = validated, feedbackNote = "等待 ${validated.ms}ms")
        }

        // Conservative zero-OCR local ClickAlignment using model-supplied `target` label.
        val safeAction = alignClickToUniqueTarget(validated, targetLabelHint, snapshot, geometry)
        val targetNode = resolveTargetNode(safeAction, snapshot, geometry)
        var reviewCtx = buildReviewContext(
            snapshot = snapshot,
            targetNode = targetNode,
            utterance = goal,
            userRequestedHomeEscape = userRequestedHomeEscape
        )
        var review = DestructiveGuard.review(safeAction, reviewCtx, customHardBlockPackages)
        telemetry.record(LatencyStage.T7_SAFETY_AND_MAP, safetyAnchor, runId = runId, step = step, outcome = review.verdict.name.lowercase())

        // Causal close idempotency guard (1 close/turn + 800ms reaction cascade)
        if (safeAction is Action.Close && safeAction.closeTarget.equals("window", ignoreCase = true) && snapshot != null) {
            val closeSnap = CloseSnapshot(snapshot.packageName, snapshot.windowId, snapshot.title)
            when (val cd = closeGuard.evaluateClose(closeSnap, safeAction.app != null, goal, runTurnId, speechStartedNanos)) {
                is com.aircue.android.safety.CloseGuardDecision.BlockDuplicateTurn -> {
                    telemetry.recordRiskBlock("close_duplicate_turn", "HIGH", snapshot.packageName, "close")
                    return DispatchStepResult(false, terminalMessage = cd.reason, skipKvCommit = true)
                }
                is com.aircue.android.safety.CloseGuardDecision.BlockCausalCascade -> {
                    telemetry.recordRiskBlock("close_causal_cascade", "HIGH", snapshot.packageName, "close")
                    return DispatchStepResult(false, terminalMessage = cd.reason, skipKvCommit = true)
                }
                com.aircue.android.safety.CloseGuardDecision.Allow -> Unit
            }
        }

        if (review.verdict == ReviewVerdict.BLOCK) {
            telemetry.recordRiskBlock(
                ruleName = review.ruleName.ifEmpty { "safety_block" },
                riskLevel = review.risk.name,
                redactedApp = reviewCtx.packageName,
                actionKind = safeAction::class.simpleName ?: "action"
            )
            val blockedPhase = if (review.ruleName == "hard_block_context") SessionPhase.BLOCKED else SessionPhase.IDLE
            return DispatchStepResult(false, terminalPhase = blockedPhase, terminalMessage = review.reason, skipKvCommit = true)
        }

        // Overlay annotations are allowed ONLY after passing DestructiveGuard HARD_BLOCK checks.
        if (safeAction is Action.Annotate) {
            val topLeft = CoordinateMapper.toPhysicalPoint(safeAction.x, safeAction.y, geometry)
                ?: return DispatchStepResult(false, terminalMessage = "标注坐标无效", skipKvCommit = true)
            val bottomRight = CoordinateMapper.toPhysicalPoint(
                (safeAction.x + safeAction.w).coerceIn(0, 1000),
                (safeAction.y + safeAction.h).coerceIn(0, 1000),
                geometry
            ) ?: topLeft
            val item = AnnotationOverlayItem(
                shape = parseOverlayShape(safeAction.shape),
                bounds = IntRect(topLeft.x, topLeft.y, maxOf(topLeft.x + 1, bottomRight.x), maxOf(topLeft.y + 1, bottomRight.y)),
                label = TextSecurity.redactSensitive(safeAction.label),
                color = safeAction.color ?: "#007AFF"
            )
            val drawn = try {
                cancelCalibrationTimerOnly()
                overlayController.showAnnotationsChecked(listOf(item), geometry)
            } catch (ce: CancellationException) {
                throw ce
            } catch (_: Throwable) {
                false
            }
            if (!drawn) {
                telemetry.record(LatencyStage.T7_SAFETY_AND_MAP, safetyAnchor, runId = runId, step = step, outcome = "annotate_failed")
                return DispatchStepResult(false, changed = false, normalizedAction = safeAction, feedbackNote = "标注绘制失败")
            }
            _homeState.update { it.copy(activeAnnotationsCount = 1) }
            telemetry.record(LatencyStage.T7_SAFETY_AND_MAP, safetyAnchor, runId = runId, step = step, outcome = "annotate")
            return DispatchStepResult(true, changed = true, normalizedAction = safeAction)
        }
        if (safeAction is Action.ClearAnnotations) {
            cancelCalibrationTimerOnly()
            overlayController.clearAnnotations()
            _homeState.update { it.copy(activeAnnotationsCount = 0) }
            return DispatchStepResult(true, changed = true, normalizedAction = safeAction)
        }

        var execSnapshot: WindowSnapshot? = snapshot
        var execGeometry: ScreenGeometry = geometry
        var execAction: Action = safeAction
        var confirmBinding: ConfirmTargetBinding? = null
        var confirmedHomophone = false
        val needHomophoneConfirm = review.verdict == ReviewVerdict.ALLOW && homophoneConfirmTarget != null
        if (review.verdict == ReviewVerdict.CONFIRM || needHomophoneConfirm) {
            if (alreadyApprovedInBatch) {
                return DispatchStepResult(false, terminalMessage = "微批中检测到需确认操作，已中止批执行", skipKvCommit = true)
            }
            val effectiveReview = if (needHomophoneConfirm) {
                ReviewResult(
                    verdict = ReviewVerdict.CONFIRM,
                    risk = com.aircue.android.safety.RiskLevel.MEDIUM,
                    reason = "即将向与「${homophoneConfirmTarget!!.querySpan}」同音的「${homophoneConfirmTarget.label}」执行${describeAction(safeAction, coordMode, geometry)}，请确认对象是否正确。",
                    ruleName = "homophone_followup_confirm",
                )
            } else {
                review
            }
            val binding = buildConfirmTargetBinding(safeAction, snapshot, targetNode, reviewCtx)
            confirmBinding = binding
            val approved = awaitUserConfirmation(
                action = safeAction,
                review = effectiveReview,
                ctx = reviewCtx,
                runEpoch = runEpoch,
                coordMode = coordMode,
                geometry = geometry,
                titleOverride = if (needHomophoneConfirm) "确认对象：${homophoneConfirmTarget!!.label}" else null,
            )
            if (!approved) {
                telemetry.recordRiskBlock(
                    ruleName = effectiveReview.ruleName.ifEmpty { "user_denied" },
                    riskLevel = effectiveReview.risk.name,
                    redactedApp = reviewCtx.packageName,
                    actionKind = safeAction::class.simpleName ?: "action"
                )
                return DispatchStepResult(false, terminalPhase = SessionPhase.IDLE, terminalMessage = "已取消敏感操作", skipKvCommit = true)
            }
            if (needHomophoneConfirm) confirmedHomophone = true
            // P0-2 First post-confirm check: strong-pull freshSnap; NULL MUST fail closed (never reuse stale snapshot!).
            val freshSnap = captureProvider.snapshotWindow(ReadBudget())
            if (freshSnap == null) {
                telemetry.recordRiskBlock("confirm_fresh_snapshot_null", "HIGH", reviewCtx.packageName, safeAction::class.simpleName ?: "action")
                return DispatchStepResult(false, terminalPhase = SessionPhase.IDLE, terminalMessage = CONFIRM_TARGET_CHANGED_MSG, skipKvCommit = true)
            }
            val freshGeomRaw = captureProvider.currentGeometry()
            if (freshGeomRaw != null && !freshGeomRaw.matchesGeometry(geometry)) {
                telemetry.recordRiskBlock("confirm_geometry_changed", "HIGH", freshSnap.packageName, safeAction::class.simpleName ?: "action")
                return DispatchStepResult(false, terminalPhase = SessionPhase.IDLE, terminalMessage = CONFIRM_TARGET_CHANGED_MSG, skipKvCommit = true)
            }
            val freshGeom = freshGeomRaw ?: geometry
            execSnapshot = freshSnap
            execGeometry = freshGeom
            // Check HARD_BLOCK first so switching into a password/vault page surfaces BLOCKED even if target shifted.
            val rawFreshCtx = buildReviewContext(
                snapshot = freshSnap,
                targetNode = resolveTargetNode(safeAction, freshSnap, freshGeom),
                utterance = goal,
                userRequestedHomeEscape = userRequestedHomeEscape
            ).copy(userConfirmed = true)
            val rawFreshReview = DestructiveGuard.review(safeAction, rawFreshCtx, customHardBlockPackages)
            if (rawFreshReview.verdict != ReviewVerdict.ALLOW) {
                telemetry.recordRiskBlock(rawFreshReview.ruleName.ifEmpty { "post_confirm_block" }, "HIGH", rawFreshCtx.packageName, safeAction::class.simpleName ?: "action")
                return DispatchStepResult(false, terminalPhase = SessionPhase.BLOCKED, terminalMessage = rawFreshReview.reason, skipKvCommit = true)
            }
            val reboundAction = rebindConfirmedAction(binding, safeAction, freshSnap, freshGeom)
            if (reboundAction == null) {
                telemetry.recordRiskBlock("confirm_target_changed", "HIGH", freshSnap.packageName, safeAction::class.simpleName ?: "action")
                return DispatchStepResult(false, terminalPhase = SessionPhase.IDLE, terminalMessage = CONFIRM_TARGET_CHANGED_MSG, skipKvCommit = true)
            }
            execAction = reboundAction
            reviewCtx = buildReviewContext(
                snapshot = freshSnap,
                targetNode = resolveTargetNode(execAction, freshSnap, freshGeom),
                utterance = goal,
                userRequestedHomeEscape = userRequestedHomeEscape
            ).copy(userConfirmed = true)
            review = DestructiveGuard.review(execAction, reviewCtx, customHardBlockPackages)
            if (review.verdict != ReviewVerdict.ALLOW) {
                telemetry.recordRiskBlock(review.ruleName.ifEmpty { "post_confirm_block" }, "HIGH", reviewCtx.packageName, execAction::class.simpleName ?: "action")
                return DispatchStepResult(false, terminalPhase = SessionPhase.BLOCKED, terminalMessage = review.reason, skipKvCommit = true)
            }
        }

        // Dispatch strictly inside the single-executor Mutex.
        updatePhase(SessionPhase.EXECUTING, "正在执行操作…", expectedEpoch = runEpoch)
        val execAnchor = telemetry.startAnchor()
        val outcome = actionMutex.withLock {
            ensureEpoch(runEpoch)
            val freshGeom = captureProvider.currentGeometry()
            if (freshGeom != null && !freshGeom.matchesGeometry(execGeometry)) {
                return@withLock ExecutionOutcome(false, "stale_geometry", errorMessage = "屏幕方向或尺寸已变化，已取消本次动作")
            }
            val activeBinding = confirmBinding
            if (activeBinding != null) {
                // P0-2 Second check immediately before dispatch inside actionMutex.
                val lockSnap = captureProvider.snapshotWindow(ReadBudget())
                if (lockSnap == null) {
                    return@withLock ExecutionOutcome(false, "confirm_target_changed", errorMessage = CONFIRM_TARGET_CHANGED_MSG)
                }
                val lockGeom = freshGeom ?: execGeometry
                val rawLockCtx = buildReviewContext(
                    snapshot = lockSnap,
                    targetNode = resolveTargetNode(execAction, lockSnap, lockGeom),
                    utterance = goal,
                    userRequestedHomeEscape = userRequestedHomeEscape
                ).copy(userConfirmed = true)
                val rawLockReview = DestructiveGuard.review(execAction, rawLockCtx, customHardBlockPackages)
                if (rawLockReview.verdict != ReviewVerdict.ALLOW) {
                    return@withLock ExecutionOutcome(false, "confirm_hard_block", errorMessage = rawLockReview.reason)
                }
                val reboundLockAction = rebindConfirmedAction(activeBinding, execAction, lockSnap, lockGeom)
                if (reboundLockAction == null) {
                    return@withLock ExecutionOutcome(false, "confirm_target_changed", errorMessage = CONFIRM_TARGET_CHANGED_MSG)
                }
                execAction = reboundLockAction
                val lockReviewCtx = buildReviewContext(
                    snapshot = lockSnap,
                    targetNode = resolveTargetNode(execAction, lockSnap, lockGeom),
                    utterance = goal,
                    userRequestedHomeEscape = userRequestedHomeEscape
                ).copy(userConfirmed = true)
                val lockReview = DestructiveGuard.review(execAction, lockReviewCtx, customHardBlockPackages)
                if (lockReview.verdict != ReviewVerdict.ALLOW) {
                    return@withLock ExecutionOutcome(false, "confirm_hard_block", errorMessage = lockReview.reason)
                }
                execSnapshot = lockSnap
                reviewCtx = lockReviewCtx
            }
            val pasteAllowed = (profilePort?.isControlledPasteEnabled() == true) &&
                !reviewCtx.isPasswordField &&
                !reviewCtx.isSecureWindow &&
                !reviewCtx.isKeyguardLocked &&
                PasswordManagerBlocklist.evaluate(
                    reviewCtx.packageName, reviewCtx.activityName, reviewCtx.windowTitle, customHardBlockPackages
                ) != RiskPolicy.HARD_BLOCK
            actionExecutor.execute(
                action = execAction,
                snapshot = execSnapshot,
                geometry = execGeometry,
                isSingleLineEditable = isSingleLine,
                controlledPasteAllowed = pasteAllowed
            )
        }
        telemetry.record(LatencyStage.T8_ACTION_DISPATCH, execAnchor, runId = runId, step = step, app = reviewCtx.packageName, outcome = outcome.path)

        if (outcome.path == "stale_window") {
            return DispatchStepResult(
                executed = false,
                changed = false,
                normalizedAction = execAction,
                skipKvCommit = true,
                retryWithoutProgress = true,
                feedbackNote = outcome.errorMessage ?: "前台窗口已变化，正在重新识屏规划",
            )
        }
        if (outcome.path == "confirm_target_changed") {
            telemetry.recordRiskBlock("confirm_target_changed", "HIGH", reviewCtx.packageName, execAction::class.simpleName ?: "action")
            return DispatchStepResult(false, terminalPhase = SessionPhase.IDLE, terminalMessage = outcome.errorMessage ?: CONFIRM_TARGET_CHANGED_MSG, skipKvCommit = true)
        }
        if (outcome.path == "confirm_hard_block") {
            telemetry.recordRiskBlock("post_confirm_block", "HIGH", reviewCtx.packageName, execAction::class.simpleName ?: "action")
            return DispatchStepResult(false, terminalPhase = SessionPhase.BLOCKED, terminalMessage = outcome.errorMessage ?: "已拦截敏感操作", skipKvCommit = true)
        }

        if (execAction is Action.Close && execAction.closeTarget.equals("window", ignoreCase = true) && execSnapshot != null && outcome.dispatched) {
            closeGuard.recordClose(
                closeTarget = "window",
                before = CloseSnapshot(execSnapshot.packageName, execSnapshot.windowId, execSnapshot.title),
                verified = true,
                voiceEpoch = runTurnId,
                speechStartedNanos = speechStartedNanos,
                completedNanos = nanoClock.nowNanos()
            )
        }

        updateLastAction(describeAction(execAction, coordMode, execGeometry), outcome)
        val feedbackAnchor = telemetry.startAnchor()
        val feedbackText = if (outcome.dispatched) describeAction(execAction, coordMode, execGeometry) else (outcome.errorMessage ?: "操作未执行")
        pushSteeringPill { it.copy(bubbleReply = feedbackText, lastLatencyMs = outcome.latencyMs) }
        telemetry.record(LatencyStage.T10_FEEDBACK_RENDER, feedbackAnchor, runId = runId, step = step)

        // NEVER treat gesture `dispatched == true` as proof that the UI actually changed!
        val verifiedLocalChange = when (execAction) {
            is Action.Text -> outcome.dispatched && !outcome.readbackText.isNullOrEmpty()
            is Action.Annotate, is Action.ClearAnnotations -> outcome.dispatched
            else -> false
        }
        return DispatchStepResult(
            executed = outcome.dispatched,
            changed = verifiedLocalChange,
            normalizedAction = execAction,
            terminalMessage = null,
            feedbackNote = outcome.errorMessage ?: outcome.readbackText?.take(80),
            homophoneConfirmed = confirmedHomophone,
        )
    }

    private suspend fun dispatchHomeEscape(runId: String, step: Int, runEpoch: Long): ExecutionOutcome {
        val geom = captureProvider.currentGeometry() ?: defaultFallbackGeometry()
        val execAnchor = telemetry.startAnchor()
        val outcome = actionMutex.withLock {
            ensureEpoch(runEpoch)
            actionExecutor.execute(Action.GlobalAction(GlobalActionType.HOME), null, geom)
        }
        telemetry.record(LatencyStage.T8_ACTION_DISPATCH, execAnchor, runId = runId, step = step, outcome = outcome.path)
        return outcome
    }

    private suspend fun awaitUserConfirmation(
        action: Action,
        review: ReviewResult,
        ctx: ReviewContext,
        runEpoch: Long,
        coordMode: CoordinateMode = CoordinateMode.NORMALIZED_1000,
        geometry: ScreenGeometry? = null,
        titleOverride: String? = null,
    ): Boolean {
        val actionDetail = buildString {
            append("目标应用：").append(TextSecurity.redactSensitive(ctx.packageName))
            if (ctx.targetLabel.isNotBlank()) {
                append("\n目标控件：").append(CodePointUtil.takeCodePoints(TextSecurity.redactSensitive(ctx.targetLabel), 80))
            }
            if (action is Action.Text) {
                append("\n输入内容：").append(CodePointUtil.takeCodePoints(TextSecurity.redactSensitive(action.text), 80))
            } else if (action is Action.Activate) {
                append("\n启动对象：").append(CodePointUtil.takeCodePoints(TextSecurity.redactSensitive(action.app), 80))
            }
        }
        val card = SafetyConfirmCardUi(
            cardId = UUID.randomUUID().toString(),
            title = titleOverride ?: "需要确认：${describeAction(action, coordMode, geometry)}",
            detail = actionDetail,
            reason = review.reason,
            appName = ctx.packageName,
            riskLevel = review.risk.name,
            actionKind = action::class.simpleName ?: "action",
            isHardBlock = review.verdict == ReviewVerdict.BLOCK,
            coordinateHint = when (action) {
                is Action.Click -> formatActionPoint(action.x, action.y, coordMode, geometry)
                is Action.LongPress -> formatActionPoint(action.x, action.y, coordMode, geometry)
                is Action.Drag -> "${formatActionPoint(action.from.x, action.from.y, coordMode, geometry)}→${formatActionPoint(action.to.x, action.to.y, coordMode, geometry)}"
                else -> null
            }
        )
        val deferred = CompletableDeferred<Boolean>()
        synchronized(runLock) {
            if (sessionEpoch.get() != runEpoch) return false
            pendingConfirmDeferred?.complete(false)
            pendingConfirmDeferred = deferred
        }
        _pendingConfirm.value = card
        // Mirror inline into SteeringPillState to survive MIUI 10021 background popup rejections!
        pushSteeringPill { it.copy(visible = true, pendingConfirm = card) }
        return try {
            withTimeoutOrNull(confirmTimeoutMs) { deferred.await() } ?: false
        } finally {
            synchronized(runLock) {
                if (pendingConfirmDeferred === deferred) pendingConfirmDeferred = null
            }
            if (_pendingConfirm.value?.cardId == card.cardId) {
                _pendingConfirm.value = null
            }
            // Only clear pill confirm from worker finally if this epoch is still active;
            // aborted epochs are atomically updated to EMERGENCY_STOP/IDLE before waking confirmToCancel.
            if (sessionEpoch.get() == runEpoch) {
                pushSteeringPill {
                    if (it.pendingConfirm?.cardId == card.cardId) {
                        it.copy(pendingConfirm = null, visible = _homeState.value.overlayEnabled)
                    } else it
                }
            }
        }
    }

    private fun handleSystemGuardUpdate(snap: SystemGuardSnapshot) {
        val zombie = snap.isAccessibilitySettingOn && !snap.isAccessibilityConnected
        _permissionsState.update {
            it.copy(
                accessibilitySettingOn = snap.isAccessibilitySettingOn,
                accessibilityConnected = snap.isAccessibilityConnected,
                accessibilityZombie = zombie,
                microphoneGranted = snap.microphoneGranted,
                notificationsGranted = snap.notificationsGranted,
                overlayGranted = snap.overlayGranted,
                overlayUsingFallback = snap.overlayUsingFallback,
                mediaProjectionActive = snap.isProjectionActive,
                batteryOptimizationIgnored = snap.batteryOptimizationIgnored,
                showRestrictedSettingsGuide = snap.showRestrictedSettingsGuide,
                deviceBrand = snap.deviceBrand,
                harmonyNextUnsupported = snap.harmonyNextUnsupported,
                fgsStartFailureReason = snap.fgsStartFailureReason
            )
        }
        _homeState.update { it.copy(permissions = _permissionsState.value) }

        if (snap.activePackage.isNotBlank()) {
            if (lastGuardActivePackage.isNotEmpty() && lastGuardActivePackage != snap.activePackage) {
                localPlanner.resetContinuation()
                blockedByFrameSurface = false
            }
            lastGuardActivePackage = snap.activePackage
        }
        val pkgPolicy = PasswordManagerBlocklist.evaluate(
            snap.activePackage, snap.activeActivity, snap.activeWindowTitle, customHardBlockPackages
        )
        val hardBlock = snap.isScreenLocked || snap.isScreenOff || pkgPolicy == RiskPolicy.HARD_BLOCK
        if (hardBlock) {
            blockedBySystemGuard = true
            interruptTtsOnHardBlock()
            voiceOnsetTimeline.purge()
            localPlanner.resetContinuation()
            previousFrameJpeg = null
            previousFrameSize = null
            pendingVoiceWindow = null
            if (!hardMutedByPrivacy) {
                hardMutedByPrivacy = true
                voicePort?.setHardMuted(true, if (snap.isScreenLocked || snap.isScreenOff) "screen_locked" else "sensitive_app")
            }
            val msg = if (snap.isScreenLocked || snap.isScreenOff) "已锁屏 · 已静音并清空缓存" else "敏感页面 · 已静音并清空缓存"
            updatePrivacyUi(PrivacyLevel.HARD_BLOCK_RED, msg)
            if (isBusyOrQueued.get()) {
                bumpEpochAndAbortLocked(SessionPhase.BLOCKED, msg, keepListening = _homeState.value.isListening)
            } else if (_homeState.value.sessionPhase != SessionPhase.BLOCKED) {
                _homeState.update { it.copy(sessionPhase = SessionPhase.BLOCKED, bubbleReply = msg) }
                pushSteeringPill { it.copy(phase = SessionPhase.BLOCKED, bubbleReply = msg) }
            }
        } else {
            if (hardMutedByPrivacy) {
                hardMutedByPrivacy = false
                voicePort?.setHardMuted(false, "safe_surface")
            }
            if (pkgPolicy == RiskPolicy.CONFIRM_OR_PAUSE) {
                val hint = if (everydayPrivacyPauseEnabled) {
                    "隐私保护 · 仅实时帧"
                } else {
                    "提示：当前在社交/购物应用，涉及密码或支付请手动接管"
                }
                updatePrivacyUi(PrivacyLevel.PRIVACY_PAUSE_AMBER, hint)
            } else if (!blockedByFrameSurface) {
                updatePrivacyUi(PrivacyLevel.NONE, "")
            }
            if (blockedBySystemGuard) {
                blockedBySystemGuard = false
                if (_homeState.value.sessionPhase == SessionPhase.BLOCKED && !blockedByFrameSurface) {
                    val restored = if (_homeState.value.isListening) SessionPhase.LISTENING else SessionPhase.IDLE
                    _homeState.update { it.copy(sessionPhase = restored) }
                    pushSteeringPill { it.copy(phase = restored) }
                }
            }
        }
    }

    private data class AbortHandles(
        val jobToCancel: Job?,
        val confirmToCancel: CompletableDeferred<Boolean>?
    )

    private fun detachForAbortLocked(): AbortHandles {
        sessionEpoch.incrementAndGet()
        abortRevision.incrementAndGet()
        dualBrain.bumpEpoch()
        val job = activeRunJob
        activeRunJob = null
        val confirm = pendingConfirmDeferred
        pendingConfirmDeferred = null
        isBusyOrQueued.set(false)
        activeGoalText = null
        localPlanner.resetContinuation()
        continuationQueue.clear()
        completedSubgoals.clear()
        return AbortHandles(job, confirm)
    }

    private fun performAbortSideEffects(
        nextPhase: SessionPhase,
        message: String,
        keepListening: Boolean,
        expectedEpoch: Long? = null,
        expectedAbortRev: Long? = null,
        stopVoiceInAbort: Boolean = true
    ) {
        val isStillCurrent = synchronized(runLock) {
            (expectedEpoch == null || sessionEpoch.get() == expectedEpoch) &&
                (expectedAbortRev == null || abortRevision.get() == expectedAbortRev)
        }
        if (!isStillCurrent) return
        actionExecutor.cancelActiveGestures()
        ttsInterruptSeq.incrementAndGet()
        voicePort?.stopSpeaking()
        if (!keepListening && stopVoiceInAbort) {
            voicePort?.stopListening()
        }
        val shouldApplyUi = synchronized(runLock) {
            if ((expectedEpoch != null && sessionEpoch.get() != expectedEpoch) ||
                (expectedAbortRev != null && abortRevision.get() != expectedAbortRev)
            ) {
                false
            } else {
                _pendingConfirm.value = null
                _homeState.update {
                    it.copy(
                        sessionPhase = nextPhase,
                        isListening = keepListening,
                        bubbleReply = message,
                        flashMessage = message
                    )
                }
                true
            }
        }
        if (shouldApplyUi) {
            pushSteeringPill {
                it.copy(
                    phase = nextPhase,
                    bubbleReply = message,
                    heardPartial = "",
                    pendingConfirm = null,
                    visible = it.visible
                )
            }
        }
    }

    private fun bumpEpochAndAbortLocked(
        nextPhase: SessionPhase,
        message: String,
        keepListening: Boolean,
        stopVoiceInAbort: Boolean = true
    ) {
        val abortEpoch: Long
        val handles = synchronized(runLock) {
            detachForAbortLocked().also { abortEpoch = sessionEpoch.get() }
        }
        // Publish EMERGENCY_STOP/abort UI state BEFORE waking confirmToCancel/job cancellation so
        // no worker finally can ever race ahead and post a stale THINKING state over EMERGENCY_STOP.
        performAbortSideEffects(nextPhase, message, keepListening, expectedEpoch = abortEpoch, stopVoiceInAbort = stopVoiceInAbort)
        handles.confirmToCancel?.complete(false)
        handles.jobToCancel?.cancel()
    }

    // -----------------------------------------------------------------------
    // EngineUiController Implementation
    // -----------------------------------------------------------------------

    override fun onToggleListening() {
        val snap = systemGuard.state.value
        val currentlyListening = _homeState.value.isListening
        val hasPendingStart = synchronized(runLock) { listeningStartJob?.isActive == true }
        if (currentlyListening || hasPendingStart) {
            cancelPendingListeningStart()
            stopMicAndFgs()
            val nextPhase = synchronized(runLock) {
                val phase = if (isBusyOrQueued.get()) _homeState.value.sessionPhase else SessionPhase.IDLE
                _homeState.update { it.copy(isListening = false, sessionPhase = phase) }
                phase
            }
            pushSteeringPill { it.copy(phase = nextPhase) }
            return
        }
        if (snap.isScreenLocked || snap.isScreenOff) {
            _homeState.update { it.copy(flashMessage = "请先解锁屏幕再开启语音监听") }
            return
        }
        if (!snap.microphoneGranted) {
            _homeState.update { it.copy(flashMessage = "请先授予麦克风权限") }
            return
        }
        val awaitStart = onAwaitStartListening
        if (awaitStart != null) {
            val seq = listeningToggleSeq.incrementAndGet()
            val job = scope.launch {
                val ok = try {
                    awaitStart.invoke()
                } catch (ce: CancellationException) {
                    throw ce
                } catch (_: Throwable) {
                    false
                }
                val stillCurrent = synchronized(runLock) {
                    if (listeningToggleSeq.get() != seq) {
                        false
                    } else {
                        listeningStartJob = null
                        true
                    }
                }
                if (!stillCurrent) {
                    if (ok) stopMicAndFgs()
                    return@launch
                }
                val guardNow = systemGuard.state.value
                if (ok && !guardNow.isScreenLocked && !guardNow.isScreenOff && guardNow.microphoneGranted) {
                    // `awaitStart` is responsible for starting voice capture once the FGS is ready;
                    // do NOT invoke `voicePort.startListening()` a second time here.
                    val nextPhase = synchronized(runLock) {
                        val phase = if (isBusyOrQueued.get()) _homeState.value.sessionPhase else SessionPhase.LISTENING
                        _homeState.update { it.copy(isListening = true, sessionPhase = phase) }
                        phase
                    }
                    pushSteeringPill { it.copy(visible = _homeState.value.overlayEnabled, phase = nextPhase) }
                } else {
                    stopMicAndFgs()
                    val reason = guardNow.fgsStartFailureReason ?: "无法启动前台语音服务，请回到前台重试"
                    val nextPhase = synchronized(runLock) {
                        val phase = if (isBusyOrQueued.get()) _homeState.value.sessionPhase else SessionPhase.IDLE
                        _homeState.update { it.copy(isListening = false, sessionPhase = phase, flashMessage = reason) }
                        phase
                    }
                    pushSteeringPill { it.copy(phase = nextPhase) }
                }
            }
            synchronized(runLock) {
                if (listeningToggleSeq.get() == seq) {
                    listeningStartJob = job
                } else {
                    job.cancel()
                }
            }
            return
        }
        val fgsOk = systemGuard.startVoiceForegroundService()
        if (!fgsOk) {
            _homeState.update { it.copy(flashMessage = snap.fgsStartFailureReason ?: "无法启动前台语音服务，请回到前台重试") }
            return
        }
        voicePort?.startListening()
        val nextPhase = synchronized(runLock) {
            val phase = if (isBusyOrQueued.get()) _homeState.value.sessionPhase else SessionPhase.LISTENING
            _homeState.update { it.copy(isListening = true, sessionPhase = phase) }
            phase
        }
        pushSteeringPill { it.copy(visible = _homeState.value.overlayEnabled, phase = nextPhase) }
    }

    override fun onEmergencyStop() {
        val anchor = telemetry.startAnchor()
        onClearCalibrationOverlay()
        bumpEpochAndAbortLocked(SessionPhase.EMERGENCY_STOP, "已急停，所有动作已冻结", keepListening = _homeState.value.isListening)
        telemetry.record(LatencyStage.T3_BARGE_IN_STOP, anchor, outcome = "manual_stop")
    }

    override fun onSubmitTextInstruction(text: String) {
        onClearCalibrationOverlay()
        submitUtterance(text, fromVoice = false)
    }

    override fun onSetGuideMode(enabled: Boolean) {
        _homeState.update { it.copy(guideMode = enabled) }
        pushSteeringPill { it.copy(guideMode = enabled) }
    }

    override fun onSetOverlayEnabled(enabled: Boolean) {
        _homeState.update { it.copy(overlayEnabled = enabled) }
        if (!enabled) {
            dictationProtected.set(false)
            pushSteeringPill { it.copy(visible = false, isTextInputActive = false) }
        } else {
            pushSteeringPill { it.copy(visible = true) }
        }
    }

    override fun onSetMuted(muted: Boolean) {
        if (muted) {
            ttsInterruptSeq.incrementAndGet()
            voicePort?.stopSpeaking()
        }
        profilePort?.setOutputMutedPref(muted)
        voicePort?.setOutputMuted(muted)
        val msg = if (muted) "已静音（仅关闭语音播报）" else "已恢复语音播报"
        _homeState.update { it.copy(isMuted = muted, flashMessage = msg) }
        pushSteeringPill { it.copy(isMuted = muted) }
    }

    override fun onClearAnnotations() {
        cancelCalibrationTimerOnly()
        overlayController.clearAnnotations()
        _homeState.update { it.copy(activeAnnotationsCount = 0) }
    }

    private fun syncProfileState(updated: ModelConfigUiState) {
        _modelConfigState.value = updated
        _homeState.update {
            it.copy(
                profiles = updated.profiles,
                activeProfileSummary = updated.profiles.firstOrNull { p -> p.isActive }
            )
        }
    }

    override fun onSwitchProfile(name: String) {
        profilePort?.let { port ->
            val updated = port.switchProfile(name)
            syncProfileState(updated)
            sharedKv.reset()
            telemetry.recordKvReset("profile_switched")
        }
    }

    override fun onSetPillTextInputActive(active: Boolean) {
        dictationProtected.set(active)
        pushSteeringPill { it.copy(isTextInputActive = active) }
    }

    override fun onDismissFlash() {
        _homeState.update { it.copy(flashMessage = "") }
    }

    override fun onConfirmDecision(cardId: String, approved: Boolean) {
        val current = _pendingConfirm.value ?: return
        if (current.cardId != cardId) return
        if (approved && current.isHardBlock) return
        val deferred = synchronized(runLock) { pendingConfirmDeferred }
        deferred?.complete(approved)
    }

    override fun onPermissionAction(action: PermissionAction) {
        if (action == PermissionAction.REQUEST_MEDIA_PROJECTION) {
            systemGuard.startProjectionRequest()
            return
        }
        permissionNavigator.perform(action)
    }

    override fun onRefreshPermissions() {
        systemGuard.refreshPermissions()
    }

    override fun onSaveProfile(draft: ProfileEditDraft) {
        profilePort?.let {
            syncProfileState(it.saveProfile(draft))
            sharedKv.reset()
            telemetry.recordKvReset("profile_saved")
        }
    }

    override fun onCreateBlankProfile() {
        profilePort?.let { syncProfileState(it.createBlankProfile()) }
    }

    override fun onDuplicateActiveProfile() {
        profilePort?.let { syncProfileState(it.duplicateActiveProfile()) }
    }

    override fun onDeleteProfile(name: String) {
        profilePort?.let { syncProfileState(it.deleteProfile(name)) }
    }

    override fun onToggleCoordinateMode(coordinateMode: String) {
        onClearCalibrationOverlay()
        val mode = if (coordinateMode == CoordinateMode.IMAGE_PIXELS.name) {
            CoordinateMode.IMAGE_PIXELS
        } else {
            CoordinateMode.NORMALIZED_1000
        }
        profilePort?.let {
            syncProfileState(it.toggleCoordinateMode(mode))
            sharedKv.reset()
            telemetry.recordKvReset("coordinate_mode_changed")
        }
    }

    override fun onSelectProvider(providerId: String) {
        profilePort?.let {
            syncProfileState(it.selectProvider(providerId))
            sharedKv.reset()
            telemetry.recordKvReset("provider_switched")
        }
    }

    override fun onMigrateArkSpeechToOfficial() {
        profilePort?.let {
            syncProfileState(it.migrateArkSpeechToOfficial())
            sharedKv.reset()
        }
    }

    override fun onLoginChatGptSubscription(fresh: Boolean) {
        val port = profilePort ?: return
        _modelConfigState.update { it.copy(chatGptIsAuthenticating = true, chatGptActionError = null) }
        scope.launch {
            val updated = try {
                port.loginChatGptSubscription(fresh)
            } catch (ce: CancellationException) {
                throw ce
            } catch (e: Exception) {
                port.loadUiState().copy(chatGptActionError = e.message ?: "ChatGPT 登录失败")
            }
            syncProfileState(updated)
            sharedKv.reset()
        }
    }

    override fun onCancelChatGptLogin() {
        profilePort?.let {
            syncProfileState(it.cancelChatGptLogin())
        }
    }

    override fun onLogoutChatGptSubscription() {
        val port = profilePort ?: return
        scope.launch {
            val updated = try {
                port.logoutChatGptSubscription()
            } catch (ce: CancellationException) {
                throw ce
            } catch (e: Exception) {
                port.loadUiState().copy(chatGptActionError = e.message ?: "退出登录失败")
            }
            syncProfileState(updated)
            sharedKv.reset()
        }
    }

    override fun onRefreshChatGptModels() {
        val port = profilePort ?: return
        scope.launch {
            val updated = try {
                port.refreshChatGptModels()
            } catch (ce: CancellationException) {
                throw ce
            } catch (e: Exception) {
                port.loadUiState().copy(chatGptModelsError = e.message ?: "拉取模型失败")
            }
            syncProfileState(updated)
        }
    }

    private fun cancelCalibrationTimerOnly() {
        calibrationSeq.incrementAndGet()
        synchronized(runLock) {
            calibrationClearJob?.cancel()
            calibrationClearJob = null
            calibrationOverlayActive = false
        }
    }

    private fun clearCalibrationOverlayIfExpected(expectedSeq: Long) {
        val shouldClear = synchronized(runLock) {
            if (calibrationSeq.get() == expectedSeq && calibrationOverlayActive) {
                calibrationOverlayActive = false
                calibrationClearJob = null
                true
            } else {
                false
            }
        }
        if (shouldClear) {
            overlayController.clearAnnotations()
        }
    }

    override fun onClearCalibrationOverlay() {
        calibrationSeq.incrementAndGet()
        val shouldClear = synchronized(runLock) {
            calibrationClearJob?.cancel()
            calibrationClearJob = null
            val wasActive = calibrationOverlayActive
            calibrationOverlayActive = false
            wasActive
        }
        if (shouldClear) {
            overlayController.clearAnnotations()
        }
    }

    override fun onRunCalibrationTest() {
        onClearCalibrationOverlay()
        if (!systemGuard.state.value.isAccessibilityConnected) {
            _modelConfigState.update {
                it.copy(
                    calibrationState = CalibrationTestState.FAILED,
                    calibrationMessage = "无障碍服务未连接，无法执行坐标校准。"
                )
            }
            return
        }
        val geom = captureProvider.currentGeometry() ?: lastObservedGeometry
        if (geom == null || !geom.isValid()) {
            _modelConfigState.update {
                it.copy(
                    calibrationState = CalibrationTestState.FAILED,
                    calibrationMessage = "当前无有效屏幕尺寸，请先连接无障碍服务或授权屏幕采集。"
                )
            }
            return
        }
        _modelConfigState.update { it.copy(calibrationState = CalibrationTestState.RUNNING, calibrationMessage = "正在标注屏幕参考框…") }
        val coordMode = profilePort?.activeCoordinateMode()
            ?: if (_modelConfigState.value.coordinateMode == CoordinateMode.IMAGE_PIXELS.name) {
                CoordinateMode.IMAGE_PIXELS
            } else {
                CoordinateMode.NORMALIZED_1000
            }
        val (expectedScaledW, expectedScaledH) = CoordinateMapper.scaledDimensions(
            sourceWidth = geom.sourceWidth,
            sourceHeight = geom.sourceHeight,
            maxEdge = profilePort?.maxImageEdge() ?: DEFAULT_MAX_IMAGE_EDGE,
        )
        val sizeCheckNote = if (coordMode == CoordinateMode.IMAGE_PIXELS) {
            val matches = geom.captureWidth == expectedScaledW && geom.captureHeight == expectedScaledH
            "坐标系：IMAGE_PIXELS，抓帧尺寸校验：实际 ${geom.captureWidth}×${geom.captureHeight} / 预期缩放 ${expectedScaledW}×${expectedScaledH}（${if (matches) "一致" else "存在偏差，请重新截帧复核"}）"
        } else {
            "坐标系：NORMALIZED_1000，物理屏 ${geom.screenWidth}×${geom.screenHeight}，抓帧 ${geom.captureWidth}×${geom.captureHeight}"
        }
        // Asymmetric test point (35%, 30%) genuinely exercises both X/Y scaling and coordinate modes.
        val normalizedAction: Action.Click = if (coordMode == CoordinateMode.IMAGE_PIXELS) {
            val calGeom = geom.copy(captureWidth = expectedScaledW, captureHeight = expectedScaledH)
            val modelPxX = (expectedScaledW * 350.0 / 1000.0).toInt().coerceIn(0, (expectedScaledW - 1).coerceAtLeast(0))
            val modelPxY = (expectedScaledH * 300.0 / 1000.0).toInt().coerceIn(0, (expectedScaledH - 1).coerceAtLeast(0))
            CoordinateMapper.normalizeModelAction(
                action = Action.Click(modelPxX, modelPxY),
                mode = CoordinateMode.IMAGE_PIXELS,
                geometry = calGeom,
            ).getOrNull() as? Action.Click
        } else {
            CoordinateMapper.normalizeModelAction(
                action = Action.Click(350, 300),
                mode = CoordinateMode.NORMALIZED_1000,
                geometry = geom,
            ).getOrNull() as? Action.Click
        } ?: run {
            _modelConfigState.update { it.copy(calibrationState = CalibrationTestState.FAILED, calibrationMessage = "坐标映射失败") }
            return
        }
        val pt = CoordinateMapper.toPhysicalPoint(normalizedAction.x, normalizedAction.y, geom)
        if (pt == null) {
            _modelConfigState.update { it.copy(calibrationState = CalibrationTestState.FAILED, calibrationMessage = "坐标映射失败") }
            return
        }
        val box = IntRect(
            left = (pt.x - 60).coerceAtLeast(0),
            top = (pt.y - 60).coerceAtLeast(0),
            right = (pt.x + 60).coerceAtMost(geom.screenWidth),
            bottom = (pt.y + 60).coerceAtMost(geom.screenHeight)
        )
        val calSeq = calibrationSeq.incrementAndGet()
        scope.launch {
            val items = listOf(
                AnnotationOverlayItem(
                    shape = OverlayShape.BOX,
                    bounds = box,
                    label = "校准落点 (${pt.x}, ${pt.y})",
                    color = CALIBRATION_MARKER_COLOR
                ),
                AnnotationOverlayItem(
                    shape = OverlayShape.CROSS,
                    bounds = box,
                    label = "",
                    color = CALIBRATION_MARKER_COLOR
                )
            )
            val drawn = try {
                overlayController.showAnnotationsChecked(items, geom)
            } catch (ce: CancellationException) {
                throw ce
            } catch (_: Throwable) {
                false
            }
            if (calibrationSeq.get() != calSeq) {
                if (drawn && _homeState.value.activeAnnotationsCount == 0) {
                    overlayController.clearAnnotations()
                }
                return@launch
            }
            if (!drawn) {
                _modelConfigState.update {
                    it.copy(
                        calibrationState = CalibrationTestState.FAILED,
                        calibrationMessage = "校准框绘制失败，请检查悬浮窗与无障碍覆盖层权限。"
                    )
                }
            } else {
                synchronized(runLock) {
                    if (calibrationSeq.get() != calSeq) return@launch
                    calibrationOverlayActive = true
                    calibrationClearJob?.cancel()
                    calibrationClearJob = scope.launch {
                        delay(CALIBRATION_AUTO_CLEAR_MS)
                        clearCalibrationOverlayIfExpected(calSeq)
                    }
                }
                _modelConfigState.update {
                    it.copy(
                        calibrationState = CalibrationTestState.IDLE,
                        calibrationMessage = "已在物理 (${pt.x}, ${pt.y}) 绘制红框与十字准星（4 秒后自动隐藏；$sizeCheckNote），请核对后点击「标注准确」或「偏移了，换坐标系」"
                    )
                }
            }
        }
    }

    override fun onReportCalibrationFeedback(offsetSuspected: Boolean) {
        cancelCalibrationTimerOnly()
        overlayController.clearAnnotations()
        if (offsetSuspected) {
            _modelConfigState.update {
                it.copy(
                    calibrationState = CalibrationTestState.OFFSET_SUSPECTED,
                    calibrationMessage = "已记录偏移反馈，建议切换 0..1000 / 原图像素 模式后复测。"
                )
            }
        } else {
            _modelConfigState.update {
                it.copy(calibrationState = CalibrationTestState.PASSED, calibrationMessage = "落点校准正常。")
            }
        }
    }

    override fun onAddMemory(content: String) {
        profilePort?.let {
            _modelConfigState.value = it.addMemory(content)
            kvSentPrefsGen = -1L
            kvSentAppsGen = -1L
            sharedKv.reset()
        }
    }

    override fun onDeleteMemory(id: String) {
        profilePort?.let {
            _modelConfigState.value = it.deleteMemory(id)
            kvSentPrefsGen = -1L
            kvSentAppsGen = -1L
            sharedKv.reset()
        }
    }

    override fun onClearMemories() {
        profilePort?.let {
            _modelConfigState.value = it.clearMemories()
            kvSentPrefsGen = -1L
            kvSentAppsGen = -1L
            sharedKv.reset()
        }
    }

    override fun onCopyDiagnosticsLogs() {
        val text = _diagnosticsState.value.recentLogs.joinToString("\n")
        permissionNavigator.copyTextToClipboard(text)
    }

    override fun onClearDiagnosticsLogs() {
        telemetry.resetInMemory()
    }

    /** Clears in-memory diagnostics and schedules disk log deletion (non-blocking on Main). */
    override fun onClearDiskLogs() {
        telemetry.clearAllLogsIncludingDisk()
        onClearDiskLogs?.invoke()
    }

    // -----------------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------------

    private data class ConfirmTargetBinding(
        val packageName: String,
        val activityName: String,
        val windowId: Int,
        val windowTitle: String,
        val actionKind: String,
        val clickElementId: Int?,
        val nodeClassName: String,
        val nodeViewId: String,
        val nodeLabel: String,
        val nodeCenterX: Int,
        val nodeCenterY: Int,
        val nodeWidth: Int,
        val nodeHeight: Int,
        val hadTargetNode: Boolean,
    )

    private fun extractNodeLabel(node: com.aircue.android.safety.ScreenNode): String =
        node.text.ifBlank { node.contentDescription }.ifBlank { node.hintText }.trim()

    private fun normalizeDynamicBadge(raw: String): String {
        var s = raw.trim()
        while (true) {
            val next = TRAILING_BADGE_REGEX.replace(s, "").trim()
            if (next == s) return s
            s = next
        }
    }

    private fun actionPhysicalPoint(
        action: Action,
        geometry: ScreenGeometry,
    ): com.aircue.android.safety.PhysicalPoint? = when (action) {
        is Action.Click -> CoordinateMapper.toPhysicalPoint(action.x, action.y, geometry)
        is Action.LongPress -> CoordinateMapper.toPhysicalPoint(action.x, action.y, geometry)
        is Action.Drag -> CoordinateMapper.toPhysicalPoint(action.from.x, action.from.y, geometry)
        is Action.Stroke -> action.points.firstOrNull()?.let { CoordinateMapper.toPhysicalPoint(it.x, it.y, geometry) }
        else -> null
    }

    private fun buildConfirmTargetBinding(
        action: Action,
        snapshot: WindowSnapshot?,
        targetNode: com.aircue.android.safety.ScreenNode?,
        ctx: ReviewContext,
    ): ConfirmTargetBinding = ConfirmTargetBinding(
        packageName = ctx.packageName,
        activityName = snapshot?.activityName ?: ctx.activityName,
        windowId = snapshot?.windowId ?: -1,
        windowTitle = normalizeDynamicBadge(ctx.windowTitle),
        actionKind = action::class.simpleName ?: "action",
        clickElementId = (action as? Action.ClickElement)?.id,
        nodeClassName = targetNode?.className.orEmpty(),
        nodeViewId = targetNode?.viewId?.trim().orEmpty(),
        nodeLabel = targetNode?.let { normalizeDynamicBadge(extractNodeLabel(it)) }.orEmpty(),
        nodeCenterX = targetNode?.bounds?.centerX ?: 0,
        nodeCenterY = targetNode?.bounds?.centerY ?: 0,
        nodeWidth = targetNode?.bounds?.width ?: 0,
        nodeHeight = targetNode?.bounds?.height ?: 0,
        hadTargetNode = targetNode != null,
    )

    private fun rebindConfirmedAction(
        binding: ConfirmTargetBinding,
        action: Action,
        freshSnap: WindowSnapshot,
        freshGeometry: ScreenGeometry,
    ): Action? {
        if (freshSnap.packageName != binding.packageName) return null
        if (binding.windowId != -1 && freshSnap.windowId != binding.windowId) return null
        if (normalizeDynamicBadge(freshSnap.title) != binding.windowTitle) return null

        if (!binding.hadTargetNode) {
            if (binding.clickElementId != null) return null
            if (freshSnap.activityName != binding.activityName) return null
            val pt = actionPhysicalPoint(action, freshGeometry)
            if (pt != null) {
                val appearedRisky = freshSnap.nodes.any { n ->
                    n.bounds.contains(pt.x, pt.y) &&
                        (n.isPassword || DestructiveGuard.isIrreversibleLabel(extractNodeLabel(n)))
                }
                if (appearedRisky) return null
            }
            return action
        }

        val tolX = (binding.nodeWidth / 3).coerceIn(24, 96)
        val tolY = (binding.nodeHeight / 3).coerceIn(24, 72)
        fun matchesSemantic(node: com.aircue.android.safety.ScreenNode): Boolean {
            if (!node.isEnabled || node.isPassword) return false
            if (node.className != binding.nodeClassName) return false
            if (node.viewId.trim() != binding.nodeViewId) return false
            if (normalizeDynamicBadge(extractNodeLabel(node)) != binding.nodeLabel) return false
            return kotlin.math.abs(node.bounds.centerX - binding.nodeCenterX) <= tolX &&
                kotlin.math.abs(node.bounds.centerY - binding.nodeCenterY) <= tolY
        }

        if (binding.clickElementId != null) {
            val matches = freshSnap.nodes.filter(::matchesSemantic)
            if (matches.size != 1) return null
            return Action.ClickElement(matches[0].id)
        }

        val isIconOnly = binding.nodeViewId.isEmpty() && binding.nodeLabel.isEmpty()
        if (isIconOnly && freshSnap.nodes.count(::matchesSemantic) != 1) {
            return null
        }
        val currentNode = resolveTargetNode(action, freshSnap, freshGeometry) ?: return null
        if (!matchesSemantic(currentNode)) return null
        val pt = actionPhysicalPoint(action, freshGeometry)
        if (pt != null && !currentNode.bounds.contains(pt.x, pt.y)) return null
        return action
    }

    private fun stopMicAndFgs() {
        if (onStopMicAndFgs != null) {
            onStopMicAndFgs.invoke()
        } else {
            voicePort?.stopListening()
            systemGuard.stopVoiceForegroundService()
        }
    }

    private fun cancelPendingListeningStart() {
        listeningToggleSeq.incrementAndGet()
        val job = synchronized(runLock) {
            listeningStartJob.also { listeningStartJob = null }
        }
        job?.cancel()
    }

    private fun interruptTtsOnHardBlock() {
        ttsInterruptSeq.incrementAndGet()
        voicePort?.stopSpeaking()
    }

    private fun speakFeedbackAsync(text: String, expectedEpoch: Long) {
        val guarded = onSpeakFeedbackGuarded
        val callback = onSpeakFeedback
        if (guarded == null && callback == null) return
        if (_homeState.value.isMuted) return
        val safeText = TextSecurity.redactSensitive(text).trim()
        if (safeText.isEmpty()) return
        val expectedTtsSeq = ttsInterruptSeq.get()
        val isStillValid: () -> Boolean = {
            sessionEpoch.get() == expectedEpoch &&
                ttsInterruptSeq.get() == expectedTtsSeq &&
                !_homeState.value.isMuted
        }
        scope.launch {
            if (!isStillValid()) return@launch
            if (guarded != null) {
                guarded.invoke(safeText, isStillValid)
            } else {
                callback?.invoke(safeText)
            }
        }
    }

    private fun goalMatchesAppSwitchIntent(goal: String, installedApps: List<String>): Boolean {
        val norm = goal.trim().lowercase()
        if (norm.isEmpty()) return false
        if (APP_SWITCH_KEYWORDS_CJK.any { norm.contains(it) }) return true
        if (APP_SWITCH_KEYWORDS_EN_REGEX.containsMatchIn(norm)) return true
        return installedApps.any { app ->
            val clean = app.trim().lowercase()
            clean.length >= 2 && norm.contains(clean)
        }
    }

    /**
     * Ranks installed app labels so exact name matches and task-category candidates (e.g. map apps
     * for navigation goals, music apps for playback goals) always appear before truncation, even on
     * devices with 100+ apps sorted ASCII-before-CJK.
     */
    private fun prioritizeInstalledAppsForGoal(goal: String, installedApps: List<String>): List<String> {
        val norm = goal.trim().lowercase()
        if (norm.isEmpty()) return installedApps
        val categoryHints = ArrayList<String>(8)
        for ((triggers, appTokens) in TASK_CATEGORY_APP_HINTS) {
            if (triggers.any { norm.contains(it) }) {
                categoryHints.addAll(appTokens)
            }
        }
        return installedApps.withIndex()
            .sortedBy { (idx, rawLabel) ->
                val label = rawLabel.trim().lowercase()
                val tier = when {
                    label.length >= 2 && norm.contains(label) -> 0
                    categoryHints.isNotEmpty() && categoryHints.any { label.contains(it) } -> 1
                    else -> 2
                }
                tier * 100_000 + idx
            }
            .map { it.value }
    }

    private suspend fun delayWithEpochCheck(totalMs: Long, expectedEpoch: Long) {
        var remaining = totalMs.coerceAtLeast(0L)
        while (remaining > 0L) {
            ensureEpoch(expectedEpoch)
            val slice = minOf(remaining, 50L)
            delay(slice)
            remaining -= slice
        }
        ensureEpoch(expectedEpoch)
    }

    private fun ensureEpoch(expected: Long) {
        if (sessionEpoch.get() != expected) {
            throw CancellationException("Session epoch superseded ($expected != ${sessionEpoch.get()})")
        }
    }

    private fun updatePhase(phase: SessionPhase, status: String, expectedEpoch: Long? = null) {
        synchronized(runLock) {
            if (expectedEpoch != null && sessionEpoch.get() != expectedEpoch) return
            _homeState.update { it.copy(sessionPhase = phase, bubbleReply = status) }
            pushSteeringPill { it.copy(phase = phase, bubbleReply = status, heardPartial = "") }
        }
    }

    private fun updatePrivacyUi(level: PrivacyLevel, badge: String) {
        _homeState.update { it.copy(privacyLevel = level, privacyBadge = badge) }
        pushSteeringPill { it.copy(privacyLevel = level, privacyBadge = badge) }
    }

    private fun updateLastAction(desc: String, outcome: ExecutionOutcome) {
        val summary = LastActionSummaryUi(
            description = desc,
            path = outcome.path,
            succeeded = outcome.dispatched,
            latencyMs = outcome.latencyMs,
            timestampMs = wallClock.nowMillis()
        )
        _homeState.update { it.copy(lastActionSummary = summary) }
    }

    private fun finishRun(phase: SessionPhase, message: String, expectedEpoch: Long? = null) {
        if (phase == SessionPhase.BLOCKED) {
            interruptTtsOnHardBlock()
        }
        localPlanner.resetContinuation()
        synchronized(runLock) {
            if (expectedEpoch != null && sessionEpoch.get() != expectedEpoch) return
            val resolved = if (phase == SessionPhase.IDLE && _homeState.value.isListening) SessionPhase.LISTENING else phase
            _homeState.update { it.copy(sessionPhase = resolved, bubbleReply = message) }
            pushSteeringPill { it.copy(phase = resolved, bubbleReply = message, heardPartial = "") }
        }
    }

    private fun pushSteeringPill(transform: (SteeringPillState) -> SteeringPillState) {
        synchronized(pillLock) {
            val updated = _steeringPillState.updateAndGet(transform)
            overlayController.updateSteeringPill(updated)
        }
    }

    private fun makePendingWindow(utterance: String, onsetNanos: Long, endNanos: Long, snap: SystemGuardSnapshot): PendingVoiceWindow? {
        if (_homeState.value.guideMode) return null
        val surface = voiceOnsetTimeline.surfaceAt(onsetNanos) ?: return null
        if (PasswordManagerBlocklist.shouldDisableTimelineCache(snap.activePackage, snap.activeActivity, snap.activeWindowTitle, customHardBlockPackages)) {
            return null
        }
        return PendingVoiceWindow(
            onsetNanos = onsetNanos,
            endNanos = endNanos,
            utterance = utterance,
            createdNanos = nanoClock.nowNanos(),
            packageName = surface.first,
            windowId = surface.second
        )
    }

    private fun buildReviewContext(
        snapshot: WindowSnapshot?,
        targetNode: com.aircue.android.safety.ScreenNode?,
        utterance: String,
        userRequestedHomeEscape: Boolean
    ): ReviewContext {
        val guard = systemGuard.state.value
        val hasFocusedPassword = snapshot?.nodes?.any { it.isPassword && it.focused } == true
        val focused = snapshot?.nodes?.firstOrNull { it.focused && it.isPassword }
            ?: snapshot?.nodes?.firstOrNull { it.focused }
        return ReviewContext(
            packageName = snapshot?.packageName ?: guard.activePackage,
            activityName = snapshot?.activityName ?: guard.activeActivity,
            windowTitle = snapshot?.title ?: guard.activeWindowTitle,
            focusedClassName = focused?.className.orEmpty(),
            targetClassName = targetNode?.className.orEmpty(),
            targetIsEditable = targetNode?.editable ?: focused?.editable ?: false,
            targetIsClickable = targetNode?.clickable ?: false,
            targetLabel = targetNode?.let { it.text.ifBlank { it.contentDescription } }.orEmpty(),
            utterance = utterance,
            isPasswordField = hasFocusedPassword || targetNode?.isPassword == true,
            isSecureWindow = snapshot?.isSecureWindow == true,
            isKeyguardLocked = guard.isScreenLocked || guard.isScreenOff,
            strictMode = profilePort?.isStrictMode() == true,
            guideMode = _homeState.value.guideMode,
            userConfirmed = false,
            userRequestedHomeEscape = userRequestedHomeEscape
        )
    }

    private fun resolveTargetNode(
        action: Action,
        snapshot: WindowSnapshot?,
        geometry: ScreenGeometry
    ): com.aircue.android.safety.ScreenNode? =
        if (snapshot == null) null
        else when (action) {
            is Action.ClickElement -> snapshot.nodes.firstOrNull { it.id == action.id }
            is Action.Click -> {
                val pt = CoordinateMapper.toPhysicalPoint(action.x, action.y, geometry)
                pt?.let { p -> pickSmallestNodeAt(snapshot, p.x, p.y) }
            }
            is Action.LongPress -> {
                val pt = CoordinateMapper.toPhysicalPoint(action.x, action.y, geometry)
                pt?.let { p -> pickSmallestNodeAt(snapshot, p.x, p.y) }
            }
            is Action.Drag -> {
                val pt = CoordinateMapper.toPhysicalPoint(action.from.x, action.from.y, geometry)
                pt?.let { p -> pickSmallestNodeAt(snapshot, p.x, p.y) }
            }
            is Action.Stroke -> {
                val firstPt = action.points.firstOrNull()
                val pt = firstPt?.let { CoordinateMapper.toPhysicalPoint(it.x, it.y, geometry) }
                pt?.let { p -> pickSmallestNodeAt(snapshot, p.x, p.y) }
            }
            is Action.Text, is Action.Key ->
                snapshot.nodes.firstOrNull { it.focused && it.isPassword }
                    ?: snapshot.nodes.firstOrNull { it.focused }
            else -> null
        }

    private fun pickSmallestNodeAt(
        snapshot: WindowSnapshot,
        x: Int,
        y: Int,
    ): com.aircue.android.safety.ScreenNode? {
        val containing = snapshot.nodes.filter { !it.bounds.isEmpty && it.bounds.contains(x, y) }
        if (containing.isEmpty()) return null
        val interactive = containing.filter {
            it.clickable || it.editable || it.hasClickableAncestor || it.isPassword
        }
        val pool = interactive.ifEmpty { containing }
        return pool.minByOrNull { it.bounds.width.toLong() * it.bounds.height.toLong() }
    }

    private fun buildKvSignature(
        coordMode: CoordinateMode,
        guideMode: Boolean,
        withElements: Boolean,
        speakWhileExecuting: Boolean = _modelConfigState.value.speakWhileExecuting,
    ): SharedVisionKVSession.KvSignature {
        val base = profilePort?.activeModelSignature()
        val authMode = profilePort?.activeAuthMode()?.takeIf { it.isNotBlank() } ?: base?.authMode ?: "api_key"
        return base?.copy(
            guideMode = guideMode,
            withElements = withElements,
            coordinateMode = coordMode.name,
            speakWhileExecuting = speakWhileExecuting,
            authMode = authMode,
        ) ?: SharedVisionKVSession.KvSignature(
            endpoint = "",
            model = "",
            apiProtocol = "chat_completions",
            guideMode = guideMode,
            useToolCalls = true,
            withElements = withElements,
            coordinateMode = coordMode.name,
            toolsJsonHash = IMMUTABLE_TOOLS_HASH,
            speakWhileExecuting = speakWhileExecuting,
            authMode = authMode,
        )
    }

    private data class ProbeBuildResult(
        val text: String,
        val includedUserPreferences: Boolean,
        val includedInstalledApps: Boolean,
    )

    private fun buildProbeUserTextWithFlags(
        goal: String,
        step: Int,
        windowSnapshot: WindowSnapshot?,
        geometry: ScreenGeometry,
        coordinateMode: CoordinateMode,
        temporalHeader: String?,
        hasRedCross: Boolean,
        isReflection: Boolean,
        lastStepFeedback: String? = null,
        cycleHint: String? = null,
        deadPointHint: String? = null,
        prevFrameSizeNote: String? = null,
        ephemeralHomophoneHint: String? = null,
        isRestrictedSurface: Boolean = false,
        continuationContext: String? = null,
        allowUserPreferences: Boolean = true,
        allowInstalledApps: Boolean = true,
    ): ProbeBuildResult {
        var includedPrefs = false
        var includedApps = false
        val sb = StringBuilder()
        if (!continuationContext.isNullOrBlank()) {
            sb.appendLine(continuationContext)
        }
        if (isReflection) {
            sb.appendLine("【反思校准】连续步骤无明显进展或出现重复循环，请结合红十字与上一帧修正操作，不要重复无效动作，请直接调用 operate 工具。")
        }
        if (!cycleHint.isNullOrBlank()) {
            sb.appendLine("【禁止重复动作】$cycleHint")
        }
        if (!deadPointHint.isNullOrBlank()) {
            sb.appendLine(deadPointHint)
        }
        if (hasRedCross) {
            sb.appendLine("【落点标定】当前图片已用红十字空心环标出上一步未生效点击位置，若偏离目标请修正坐标或改用 click_element。")
        }
        if (!prevFrameSizeNote.isNullOrBlank()) {
            sb.appendLine(prevFrameSizeNote)
        }
        if (!lastStepFeedback.isNullOrBlank()) {
            sb.appendLine("【上一步回执】${PromptSanitizer.sanitizeInline(lastStepFeedback, 280)}")
        }
        if (!temporalHeader.isNullOrBlank()) {
            sb.appendLine(temporalHeader)
        }
        sb.appendLine("当前目标：${PromptSanitizer.sanitizeInline(goal, 300)}（第 $step 步）")
        if (coordinateMode == CoordinateMode.NORMALIZED_1000) {
            sb.appendLine("当前坐标系：0..1000 归一化整数坐标（以下节点坐标已统一换算为 0..1000）。")
        } else {
            sb.appendLine("当前坐标系：输入截图真实像素整数坐标（以下节点坐标已统一换算至当前输入图片尺寸）。")
        }
        if (!isRestrictedSurface && allowUserPreferences && isLongTermMemoryEnabled()) {
            val mem = profilePort?.memoryPromptSummary().orEmpty()
            if (mem.isNotBlank()) {
                sb.appendLine(PromptSanitizer.sanitizeUntrustedBlock("user_preferences", mem, 500))
                includedPrefs = true
            }
        }
        val pkg = windowSnapshot?.packageName.orEmpty()
        val isLauncher = pkg.contains("home", ignoreCase = true) ||
            pkg.contains("launcher", ignoreCase = true) ||
            pkg == "com.aircue.android"
        if (!isRestrictedSurface && allowInstalledApps) {
            val allApps = profilePort?.installedAppLabels().orEmpty()
            if (allApps.isNotEmpty() && (isLauncher || goalMatchesAppSwitchIntent(goal, allApps))) {
                val ranked = prioritizeInstalledAppsForGoal(goal, allApps).take(MAX_INSTALLED_APPS_IN_PROMPT)
                sb.appendLine(
                    PromptSanitizer.sanitizeUntrustedBlock(
                        "installed_apps",
                        "打开或主动切换匹配应用优先使用 activate(app)：" + ranked.joinToString("、"),
                        MAX_INSTALLED_APPS_CHARS,
                    ),
                )
                includedApps = true
            }
        }
        if (windowSnapshot != null) {
            val focusedEditable = windowSnapshot.nodes.firstOrNull { it.focused && it.editable && !it.isPassword }
            if (focusedEditable != null) {
                val ft = if (focusedEditable.isPassword) {
                    ""
                } else {
                    PromptSanitizer.sanitizeInline(focusedEditable.text.ifBlank { focusedEditable.hintText }, 60)
                }
                val imeHint = if (focusedEditable.supportsImeEnter && !focusedEditable.isMultiLine) "支持回车" else "提交请点按钮"
                sb.appendLine("【当前已聚焦输入框】[#${focusedEditable.id}] \"$ft\"（已聚焦，需输入请直接调用 text；$imeHint）")
            }
            val nodesSummary = windowSnapshot.nodes.asSequence()
                .filter { n ->
                    if (!n.isEnabled && !n.editable && !n.focused) return@filter false
                    val rawLabel = if (n.isPassword) "" else n.text.ifBlank { n.contentDescription }.ifBlank { n.hintText }
                    val isPureIconClickable = rawLabel.isBlank() && n.clickable && !n.isPassword && !n.bounds.isEmpty
                    rawLabel.isNotBlank() || n.editable || n.focused || isPureIconClickable
                }
                .take(MAX_CONTEXT_NODES)
                .mapNotNull { n ->
                    val rawLabel = if (n.isPassword) "" else n.text.ifBlank { n.contentDescription }.ifBlank { n.hintText }
                    val isPureIconClickable = rawLabel.isBlank() && n.clickable && !n.isPassword && !n.bounds.isEmpty
                    val label = PromptSanitizer.sanitizeInline(rawLabel, 48)
                    val mr = CoordinateMapper.physicalRectToModelRect(n.bounds, coordinateMode, geometry)
                        ?: return@mapNotNull null
                    val cx = mr.centerX
                    val cy = mr.centerY
                    val shortCls = n.className.substringAfterLast('.').take(16)
                    val flags = buildString {
                        if (n.clickable) append(" clk")
                        else if (n.hasClickableAncestor) append(" pclk")
                        if (n.editable) append(" edt")
                        if (n.scrollable) append(" scr")
                        if (n.focused) append(" foc")
                        if (n.checked) append(" chk")
                        if (n.selected) append(" sel")
                        if (n.isMultiLine) append(" ml")
                        if (n.supportsImeEnter) append(" enter")
                    }
                    val includeSize = n.editable || n.scrollable || isPureIconClickable ||
                        n.bounds.width > geometry.screenWidth / 3 ||
                        n.bounds.height > geometry.screenHeight / 3
                    if (includeSize) {
                        "[${n.id}] $shortCls \"$label\" @$cx,$cy (${mr.width}x${mr.height})$flags"
                    } else {
                        "[${n.id}] $shortCls \"$label\" @$cx,$cy$flags"
                    }
                }
                .joinToString("\n")
            sb.appendLine(PromptSanitizer.sanitizeUntrustedBlock("screen_context", "${windowSnapshot.packageName} / ${windowSnapshot.title}\n$nodesSummary", MAX_SCREEN_CONTEXT_CHARS))
        }
        if (!ephemeralHomophoneHint.isNullOrBlank()) {
            sb.append('\n').append(ephemeralHomophoneHint.trim())
        }
        return ProbeBuildResult(
            text = sb.toString().trim(),
            includedUserPreferences = includedPrefs,
            includedInstalledApps = includedApps,
        )
    }

    private fun alignClickToUniqueTarget(
        action: Action,
        targetHint: String?,
        snapshot: WindowSnapshot?,
        geometry: ScreenGeometry,
    ): Action {
        if (action !is Action.Click || action.count != 1 || snapshot == null) {
            return action
        }
        val pt = CoordinateMapper.toPhysicalPoint(action.x, action.y, geometry) ?: return action
        val pxPerDp = approxPxPerDp(geometry)
        val maxNodeH = (geometry.screenHeight / 4).coerceAtLeast(120)

        // When model gave NO target label, gently magnet-snap to a unique small icon button within 14dp.
        if (targetHint.isNullOrBlank()) {
            val insideAnyInteractive = snapshot.nodes.any { n ->
                if (n.isPassword || !n.isEnabled) return@any false
                if (!n.clickable && !n.editable && !n.hasClickableAncestor) return@any false
                val b = effectiveInteractiveBounds(n)
                b.height in 1..maxNodeH && b.contains(pt.x, pt.y)
            }
            if (insideAnyInteractive) return action
            val snapRadius = (14.0 * pxPerDp).roundToInt().coerceAtLeast(32)
            val maxIconEdge = (72.0 * pxPerDp).roundToInt().coerceAtLeast(160)
            val nearbyIcons = snapshot.nodes.filter { n ->
                !n.isPassword && n.isEnabled && n.clickable &&
                    n.bounds.width in 1..maxIconEdge &&
                    n.bounds.height in 1..maxIconEdge &&
                    kotlin.math.hypot((n.bounds.centerX - pt.x).toDouble(), (n.bounds.centerY - pt.y).toDouble()) <= snapRadius
            }
            if (nearbyIcons.size != 1) return action
            val center = safeVisibleCenter(nearbyIcons[0].bounds, geometry) ?: return action
            val snapped = CoordinateMapper.physicalToUnit(center, geometry) ?: return action
            return action.copy(x = snapped.x, y = snapped.y)
        }

        val normHint = PhoneticMatcher.normalizeForLabelMatch(targetHint)
        if (normHint.isEmpty() || targetHint.trim().length > 32) return action
        val radiusX = (geometry.screenWidth / 8).coerceAtLeast(80)
        val radiusY = (geometry.screenHeight / 8).coerceAtLeast(100)
        val maxSmallIconEdge = (72.0 * pxPerDp).roundToInt().coerceAtLeast(160)

        // Keep exact point ONLY if it sits inside a label-compatible interactive control OR a small button/icon;
        // do NOT let a giant card container with an unrelated label swallow an off-target click!
        val alreadyInsideCompatible = snapshot.nodes.any { n ->
            if (n.isPassword || !n.isEnabled) return@any false
            if (!n.clickable && !n.editable && !n.hasClickableAncestor) return@any false
            val b = effectiveInteractiveBounds(n)
            if (b.height !in 1..maxNodeH || !b.contains(pt.x, pt.y)) return@any false
            val isSmallControl = b.width in 1..maxSmallIconEdge && b.height in 1..maxSmallIconEdge
            nodeLabelCompatible(n, normHint) || (isSmallControl && extractNodeLabel(n).isBlank())
        }
        if (alreadyInsideCompatible) return action

        // Support full-width list rows (no maxNodeW = 3/4 cap!) and child TextViews with hasClickableAncestor.
        val rawCandidates = snapshot.nodes.filter { n ->
            if (n.isPassword || !n.isEnabled) return@filter false
            if (!n.clickable && !n.editable && !n.hasClickableAncestor) return@filter false
            val b = effectiveInteractiveBounds(n)
            if (b.isEmpty || b.height !in 1..maxNodeH) return@filter false
            val refBounds = if (!n.bounds.isEmpty && kotlin.math.abs(n.bounds.centerY - pt.y) <= radiusY) n.bounds else b
            kotlin.math.abs(refBounds.centerX - pt.x) <= radiusX &&
                kotlin.math.abs(refBounds.centerY - pt.y) <= radiusY &&
                nodeLabelCompatible(n, normHint)
        }
        // Collapse child TextViews sharing the same clickableAncestorBounds as a matched clickable parent.
        val clickableBoundsSet = rawCandidates.filter { it.clickable || it.editable }.map { it.bounds }.toSet()
        val candidates = rawCandidates.filter { n ->
            n.clickable || n.editable || n.clickableAncestorBounds == null || n.clickableAncestorBounds !in clickableBoundsSet
        }
        if (candidates.size != 1) return action
        val target = candidates[0]
        val snapBounds = if (!target.clickable && !target.editable && target.hasClickableAncestor) {
            target.clickableAncestorBounds?.takeIf { !it.isEmpty && it.height <= maxNodeH } ?: target.bounds
        } else {
            target.bounds
        }
        val center = safeVisibleCenter(snapBounds, geometry) ?: return action
        val snapped = CoordinateMapper.physicalToUnit(center, geometry) ?: return action
        return action.copy(x = snapped.x, y = snapped.y)
    }

    private fun nodeLabelCompatible(n: com.aircue.android.safety.ScreenNode, normHint: String): Boolean {
        if (normHint.isEmpty()) return false
        for (raw in listOf(n.text, n.contentDescription, n.hintText)) {
            if (raw.isBlank()) continue
            val normLabel = PhoneticMatcher.normalizeForLabelMatch(raw)
            if (normLabel.isEmpty()) continue
            if (normLabel == normHint) return true
            if (normLabel.length >= 2 && normHint.length >= 2 &&
                (normLabel.contains(normHint) || normHint.contains(normLabel))
            ) {
                return true
            }
        }
        return false
    }

    private fun computeMeanAbsLumaDelta(a: ByteArray, b: ByteArray): Double {
        val len = minOf(a.size, b.size)
        if (len == 0) return 0.0
        var sum = 0L
        for (i in 0 until len) {
            sum += kotlin.math.abs((a[i].toInt() and 0xFF) - (b[i].toInt() and 0xFF))
        }
        return sum.toDouble() / (len.toDouble() * 255.0)
    }

    private fun computeLocalRoiLumaDelta(
        a: ByteArray,
        b: ByteArray,
        gridW: Int,
        gridH: Int,
        unitX: Int,
        unitY: Int,
        halfRadius: Int = 5,
    ): Double {
        val expected = gridW * gridH
        if (a.size < expected || b.size < expected || gridW <= 0 || gridH <= 0) {
            return computeMeanAbsLumaDelta(a, b)
        }
        val cx = ((unitX.coerceIn(0, 1000) * (gridW - 1)) / 1000)
        val cy = ((unitY.coerceIn(0, 1000) * (gridH - 1)) / 1000)
        val x0 = (cx - halfRadius).coerceIn(0, gridW - 1)
        val x1 = (cx + halfRadius).coerceIn(0, gridW - 1)
        val y0 = (cy - halfRadius).coerceIn(0, gridH - 1)
        val y1 = (cy + halfRadius).coerceIn(0, gridH - 1)
        var sum = 0L
        var count = 0
        for (y in y0..y1) {
            val rowOff = y * gridW
            for (x in x0..x1) {
                val idx = rowOff + x
                sum += kotlin.math.abs((a[idx].toInt() and 0xFF) - (b[idx].toInt() and 0xFF))
                count++
            }
        }
        return if (count == 0) 0.0 else sum.toDouble() / (count.toDouble() * 255.0)
    }

    private fun redCrossPointFor(
        action: Action,
        geometry: ScreenGeometry,
        snapshot: WindowSnapshot? = null,
    ): RedCrossSpec? {
        val (ux, uy) = actionUnitPointFor(action, snapshot, geometry) ?: return null
        if (action !is Action.Click && action !is Action.LongPress && action !is Action.ClickElement) {
            return null
        }
        // BitmapPlatformFrame.cropAndAnnotateToJpeg expects RedCrossSpec in original source bitmap coordinates.
        val srcW = geometry.sourceWidth.coerceAtLeast(1)
        val srcH = geometry.sourceHeight.coerceAtLeast(1)
        val px = (srcW * ux.toDouble() / 1000.0).toInt().coerceIn(0, (srcW - 1).coerceAtLeast(0))
        val py = (srcH * uy.toDouble() / 1000.0).toInt().coerceIn(0, (srcH - 1).coerceAtLeast(0))
        return RedCrossSpec(xPx = px, yPx = py)
    }

    private fun actionUnitPointFor(
        action: Action,
        snapshot: WindowSnapshot?,
        geometry: ScreenGeometry,
    ): Pair<Int, Int>? = when (action) {
        is Action.Click -> action.x to action.y
        is Action.LongPress -> action.x to action.y
        is Action.ClickElement -> {
            val node = snapshot?.nodes?.firstOrNull { it.id == action.id } ?: return null
            val center = safeVisibleCenter(effectiveInteractiveBounds(node), geometry) ?: return null
            CoordinateMapper.physicalToUnit(center, geometry)?.let { it.x to it.y }
        }
        else -> null
    }

    private data class SettlePolicy(val initMs: Long, val quietMs: Long, val animCapMs: Long)

    private fun settlePolicyFor(action: Action, isScrollLike: Boolean): SettlePolicy = when {
        action is Action.GlobalAction -> SettlePolicy(initMs = 40L, quietMs = 90L, animCapMs = 300L)
        action is Action.Text || action is Action.Key -> SettlePolicy(initMs = 25L, quietMs = 80L, animCapMs = 200L)
        isScrollLike -> SettlePolicy(initMs = 90L, quietMs = 100L, animCapMs = 360L)
        action is Action.Click || action is Action.ClickElement || action is Action.LongPress ->
            SettlePolicy(initMs = 165L, quietMs = 110L, animCapMs = 420L)
        action is Action.Activate -> SettlePolicy(initMs = 110L, quietMs = 120L, animCapMs = 650L)
        else -> SettlePolicy(initMs = 50L, quietMs = 100L, animCapMs = 360L)
    }

    private fun goalHasTemporalReference(goal: String): Boolean =
        TEMPORAL_REF_REGEX.containsMatchIn(goal)

    private fun isAmbientVoiceChatter(utterance: String): Boolean {
        val trimmed = utterance.trim()
        if (trimmed.isEmpty()) return false
        if (CodePointUtil.codePointCount(trimmed) < 6) return false
        if (containsAmbientCommandVerb(trimmed)) return false
        return AMBIENT_MARKERS.any { trimmed.contains(it) }
    }

    private fun containsAmbientCommandVerb(text: String): Boolean {
        if (AMBIENT_COMMAND_VERBS.any { text.contains(it) }) return true
        return AMBIENT_GUAN_COMMAND_REGEX.containsMatchIn(text)
    }

    private fun focusChanged(before: WindowSnapshot?, after: WindowSnapshot?): Boolean {
        val bf = before?.nodes?.firstOrNull { it.focused }
        val af = after?.nodes?.firstOrNull { it.focused }
        return bf?.bounds != af?.bounds || bf?.className != af?.className
    }

    private fun toggleStateDigest(snapshot: WindowSnapshot): Int {
        var h = 17
        for (n in snapshot.nodes) {
            if (!n.checked && !n.selected) continue
            h = 31 * h + n.className.hashCode()
            h = 31 * h + n.viewId.hashCode()
            h = 31 * h + (n.bounds.centerX / 16)
            h = 31 * h + (n.bounds.centerY / 16)
            h = 31 * h + if (n.checked) 1 else 0
            h = 31 * h + if (n.selected) 2 else 0
        }
        return h
    }

    private fun toggleStateChanged(before: WindowSnapshot?, after: WindowSnapshot?): Boolean {
        if (before == null || after == null) return false
        if (before.packageName != after.packageName || before.windowId != after.windowId) return false
        return toggleStateDigest(before) != toggleStateDigest(after)
    }

    private fun isAlreadyFocusedEditableTap(
        action: Action,
        targetNode: com.aircue.android.safety.ScreenNode?,
        focusedEditableBefore: com.aircue.android.safety.ScreenNode?,
        geometry: ScreenGeometry,
    ): Boolean {
        if (focusedEditableBefore == null) return false
        return when (action) {
            is Action.ClickElement -> targetNode?.id == focusedEditableBefore.id ||
                (targetNode?.editable == true && targetNode.focused && !targetNode.isPassword)
            is Action.Click -> {
                if (action.count != 1) return false
                val pt = CoordinateMapper.toPhysicalPoint(action.x, action.y, geometry) ?: return false
                focusedEditableBefore.bounds.contains(pt.x, pt.y)
            }
            else -> false
        }
    }

    private fun effectiveInteractiveBounds(node: com.aircue.android.safety.ScreenNode): IntRect =
        if (!node.clickable && !node.editable && node.hasClickableAncestor) {
            node.clickableAncestorBounds?.takeIf { !it.isEmpty } ?: node.bounds
        } else {
            node.bounds
        }

    private fun safeVisibleCenter(bounds: IntRect, geometry: ScreenGeometry): com.aircue.android.safety.PhysicalPoint? {
        if (bounds.isEmpty || !geometry.isValid()) return null
        val left = bounds.left.coerceIn(geometry.contentRect.left, geometry.contentRect.right)
        val right = bounds.right.coerceIn(geometry.contentRect.left, geometry.contentRect.right)
        val top = bounds.top.coerceIn(geometry.contentRect.top, geometry.contentRect.bottom)
        val bottom = bounds.bottom.coerceIn(geometry.contentRect.top, geometry.contentRect.bottom)
        if (right <= left || bottom <= top) return null
        return com.aircue.android.safety.PhysicalPoint((left + right) / 2, (top + bottom) / 2)
    }

    private fun approxPxPerDp(geometry: ScreenGeometry): Double =
        (minOf(geometry.screenWidth, geometry.screenHeight).toDouble() / 390.0).coerceIn(1.5, 4.0)

    private fun formatActionPoint(
        ux: Int,
        uy: Int,
        coordMode: CoordinateMode,
        geometry: ScreenGeometry?,
    ): String {
        if (coordMode == CoordinateMode.IMAGE_PIXELS && geometry != null && geometry.isValid()) {
            val phys = CoordinateMapper.toPhysicalPoint(ux, uy, geometry)
            if (phys != null) {
                val cw = geometry.captureWidth
                val ch = geometry.captureHeight
                val relX = (phys.x - geometry.contentRect.left).coerceIn(0, geometry.contentRect.width)
                val relY = (phys.y - geometry.contentRect.top).coerceIn(0, geometry.contentRect.height)
                val mx = kotlin.math.round(relX.toDouble() * cw.toDouble() / geometry.contentRect.width.toDouble())
                    .toInt().coerceIn(0, (cw - 1).coerceAtLeast(0))
                val my = kotlin.math.round(relY.toDouble() * ch.toDouble() / geometry.contentRect.height.toDouble())
                    .toInt().coerceIn(0, (ch - 1).coerceAtLeast(0))
                return "($mx, $my)"
            }
        }
        return "($ux, $uy)"
    }

    private fun formatDeadPointCoord(
        dp: DeadPoint,
        coordMode: CoordinateMode,
        geometry: ScreenGeometry,
    ): String = formatActionPoint(dp.unitX, dp.unitY, coordMode, geometry)

    private fun formatHomophoneLocation(
        match: PhoneticMatch,
        coordMode: CoordinateMode,
        geometry: ScreenGeometry,
    ): String {
        val coordPart = match.bounds
            ?.takeUnless { it.isEmpty }
            ?.let { CoordinateMapper.physicalRectToModelRect(it, coordMode, geometry) }
            ?.let { "(${it.centerX}, ${it.centerY})" }
            .orEmpty()
        val idPart = if (match.nodeId != null && match.clickable) " [id=${match.nodeId}]" else ""
        return (coordPart + idPart).trim()
    }

    private fun isSearchLikeFocusedInput(snapshot: WindowSnapshot): Boolean {
        val focused = snapshot.nodes.firstOrNull { it.focused && it.editable && !it.isPassword } ?: return false
        val meta = (focused.viewId + " " + focused.hintText + " " + focused.contentDescription + " " + focused.className).lowercase()
        if (SEARCH_FIELD_KEYWORDS.any { meta.contains(it) }) return true
        val titleLower = snapshot.title.lowercase()
        return titleLower.contains("搜索") || titleLower.contains("search")
    }

    private fun queryTextMatchesHomophoneSpan(rawInput: String, match: PhoneticMatch): Boolean {
        val normInput = PhoneticMatcher.normalizeForLabelMatch(rawInput)
        val normSpan = PhoneticMatcher.normalizeForLabelMatch(match.querySpan)
        if (normInput.isEmpty() || normSpan.isEmpty()) return false
        if (normInput == normSpan) return true
        val cmp = PhoneticMatcher.compare(normInput, match.label)
        return cmp?.matchKind == PhoneticMatch.MatchKind.EXACT_HOMOPHONE
    }

    private fun findOneShotHomophoneSearchIntercept(
        action: Action,
        snapshot: WindowSnapshot,
        matches: List<PhoneticMatch>,
        alreadyIntercepted: Set<String>,
    ): PhoneticMatch? {
        val uniqueHomophones = matches.filter {
            it.isUniqueHomophone && it.matchKind == PhoneticMatch.MatchKind.EXACT_HOMOPHONE
        }
        if (uniqueHomophones.isEmpty()) return null
        val queryText = when (action) {
            is Action.Search -> action.text
            is Action.Text -> if (isSearchLikeFocusedInput(snapshot)) action.text else return null
            else -> return null
        }
        return uniqueHomophones.firstOrNull { m ->
            "${m.querySpan}|${m.label}" !in alreadyIntercepted &&
                queryTextMatchesHomophoneSpan(queryText, m)
        }
    }

    private fun findClickedNonLiteralHomophone(
        action: Action,
        snapshot: WindowSnapshot?,
        geometry: ScreenGeometry,
        matches: List<PhoneticMatch>,
    ): PhoneticMatch? {
        if (snapshot == null || matches.isEmpty()) return null
        val nonLiteral = matches.filter { it.matchKind != PhoneticMatch.MatchKind.EXACT_LITERAL }
        if (nonLiteral.isEmpty()) return null
        return when (action) {
            is Action.ClickElement -> nonLiteral.firstOrNull { it.nodeId == action.id }
            is Action.Click -> {
                val pt = CoordinateMapper.toPhysicalPoint(action.x, action.y, geometry) ?: return null
                nonLiteral.firstOrNull { it.bounds?.contains(pt.x, pt.y) == true }
            }
            else -> null
        }
    }

    private fun findClickedLiteralMatch(
        action: Action,
        snapshot: WindowSnapshot?,
        geometry: ScreenGeometry,
        matches: List<PhoneticMatch>,
    ): PhoneticMatch? {
        if (snapshot == null || matches.isEmpty()) return null
        val literal = matches.filter { it.matchKind == PhoneticMatch.MatchKind.EXACT_LITERAL }
        if (literal.isEmpty()) return null
        return when (action) {
            is Action.ClickElement -> literal.firstOrNull { it.nodeId == action.id }
            is Action.Click -> {
                val pt = CoordinateMapper.toPhysicalPoint(action.x, action.y, geometry) ?: return null
                literal.firstOrNull { it.bounds?.contains(pt.x, pt.y) == true }
            }
            else -> null
        }
    }

    private fun isHighRiskHomophoneFollowUp(
        action: Action,
        snapshot: WindowSnapshot?,
        geometry: ScreenGeometry,
    ): Boolean {
        val targetNode = resolveTargetNode(action, snapshot, geometry)
        val label = targetNode?.let(::extractNodeLabel)?.lowercase().orEmpty()
        if (action is Action.Key && action.keys.any { it.equals("RETURN", true) || it.equals("ENTER", true) }) {
            val focused = snapshot?.nodes?.firstOrNull { it.focused && it.editable && !it.isPassword }
            if (focused != null && !isSearchLikeFocusedInput(snapshot) && focused.text.isNotBlank()) {
                return true
            }
        }
        if (label.isNotEmpty() && HOMOPHONE_HIGH_RISK_LABELS.any { label.contains(it) }) {
            return true
        }
        return false
    }

    private fun isTitleUniqueExactHomophone(
        goal: String,
        snapshot: WindowSnapshot,
        lumaSample: ByteArray,
    ): Boolean {
        val title = snapshot.title.trim()
        if (title.isEmpty()) return false
        val matches = visibleTextCache.surfacePhoneticMatches(goal, snapshot, lumaSample)
        if (matches.any { it.matchKind == PhoneticMatch.MatchKind.EXACT_LITERAL }) return false
        val unique = matches.filter {
            it.isUniqueHomophone && it.matchKind == PhoneticMatch.MatchKind.EXACT_HOMOPHONE
        }
        val normTitle = PhoneticMatcher.normalizeForLabelMatch(title)
        return unique.any { m ->
            PhoneticMatcher.normalizeForLabelMatch(m.label) == normTitle ||
                PhoneticMatcher.compare(m.querySpan, title)?.matchKind == PhoneticMatch.MatchKind.EXACT_HOMOPHONE
        }
    }

    private fun appendFeedback(existing: String?, extra: String): String {
        if (extra.isBlank()) return existing.orEmpty()
        if (existing.isNullOrBlank()) return extra
        return "$existing；$extra"
    }

    private fun formatDroppedBatchReceipt(
        dropped: List<Action>,
        reason: String?,
        coordMode: CoordinateMode,
        geometry: ScreenGeometry?,
    ): String {
        if (dropped.isEmpty()) return ""
        val listStr = dropped.joinToString(" -> ") { describeAction(it, coordMode, geometry) }
        val why = reason?.takeIf { it.isNotBlank() }?.let { "（原因：${TextSecurity.redactSensitive(it)}）" } ?: ""
        return "[NOT_EXECUTED] 后续批动作未执行：$listStr$why"
    }

    private fun batchRejectReasonFor(actions: List<Action>, snapshot: WindowSnapshot): String {
        val hasReturn = actions.drop(1).any {
            it is Action.Key && it.keys.any { k -> k.equals("RETURN", true) || k.equals("ENTER", true) }
        }
        if (hasReturn) {
            val focused = snapshot.nodes.firstOrNull { it.focused }
            if (focused == null || !focused.editable) {
                return "当前无已聚焦可编辑输入框，禁止无前置点击的 text -> RETURN 微批"
            }
            if (!focused.supportsImeEnter || focused.isMultiLine) {
                return "当前输入框不支持回车提交或为多行框，请改点界面搜索/发送按钮"
            }
        }
        return "微批形状或安全规则未通过，未排队后续动作"
    }

    private data class DeadPoint(
        val packageName: String,
        val windowId: Int,
        var axDigest: Int,
        val physX: Int,
        val physY: Int,
        val unitX: Int,
        val unitY: Int,
        val radiusPx: Int,
        val targetLabel: String,
        val isToggleOrProtected: Boolean,
        var hits: Int = 1,
    )

    private class DeadPointGuard {
        private val lock = Any()
        private val points = ArrayList<DeadPoint>()

        fun reset() {
            synchronized(lock) {
                points.clear()
            }
        }

        fun recordDeadPoint(
            action: Action,
            beforeSnap: WindowSnapshot,
            currentSnap: WindowSnapshot,
            geometry: ScreenGeometry,
            targetLabel: String,
        ) {
            val unit = when (action) {
                is Action.Click -> if (action.count == 1) action.x to action.y else return
                is Action.ClickElement -> {
                    val node = beforeSnap.nodes.firstOrNull { it.id == action.id } ?: return
                    val b = if (!node.clickable && !node.editable && node.hasClickableAncestor) {
                        node.clickableAncestorBounds?.takeIf { !it.isEmpty } ?: node.bounds
                    } else node.bounds
                    val cx = b.centerX.coerceIn(geometry.contentRect.left, (geometry.contentRect.right - 1).coerceAtLeast(geometry.contentRect.left))
                    val cy = b.centerY.coerceIn(geometry.contentRect.top, (geometry.contentRect.bottom - 1).coerceAtLeast(geometry.contentRect.top))
                    CoordinateMapper.physicalToUnit(com.aircue.android.safety.PhysicalPoint(cx, cy), geometry)
                        ?.let { it.x to it.y } ?: return
                }
                else -> return
            }
            val phys = CoordinateMapper.toPhysicalPoint(unit.first, unit.second, geometry) ?: return
            val pxPerDp = (minOf(geometry.screenWidth, geometry.screenHeight).toDouble() / 390.0).coerceIn(1.5, 4.0)
            val radiusPx = (15.0 * pxPerDp).roundToInt().coerceAtLeast(24)
            val digest = FastBurstCycleDetector.axDigest(currentSnap)
            val lowerLabel = targetLabel.trim().lowercase()
            val protected = lowerLabel.isNotEmpty() && PROTECTED_DEAD_POINT_TERMS.any { lowerLabel.contains(it) }
            synchronized(lock) {
                val existing = points.firstOrNull {
                    it.packageName == currentSnap.packageName &&
                        it.windowId == currentSnap.windowId &&
                        kotlin.math.hypot((it.physX - phys.x).toDouble(), (it.physY - phys.y).toDouble()) <= it.radiusPx
                }
                if (existing != null) {
                    existing.hits++
                    existing.axDigest = digest
                    return
                }
                points.add(
                    DeadPoint(
                        packageName = currentSnap.packageName,
                        windowId = currentSnap.windowId,
                        axDigest = digest,
                        physX = phys.x,
                        physY = phys.y,
                        unitX = unit.first,
                        unitY = unit.second,
                        radiusPx = radiusPx,
                        targetLabel = targetLabel,
                        isToggleOrProtected = protected,
                    )
                )
                if (points.size > MAX_DEAD_POINTS) {
                    val evictIdx = points.indexOfFirst { !it.isToggleOrProtected }
                    if (evictIdx >= 0) points.removeAt(evictIdx) else points.removeAt(0)
                }
            }
        }

        fun findMatch(
            action: Action,
            snapshot: WindowSnapshot,
            geometry: ScreenGeometry,
        ): DeadPoint? {
            val unit = when (action) {
                is Action.Click -> if (action.count == 1) action.x to action.y else return null
                is Action.ClickElement -> {
                    val node = snapshot.nodes.firstOrNull { it.id == action.id } ?: return null
                    val b = if (!node.clickable && !node.editable && node.hasClickableAncestor) {
                        node.clickableAncestorBounds?.takeIf { !it.isEmpty } ?: node.bounds
                    } else node.bounds
                    val cx = b.centerX.coerceIn(geometry.contentRect.left, (geometry.contentRect.right - 1).coerceAtLeast(geometry.contentRect.left))
                    val cy = b.centerY.coerceIn(geometry.contentRect.top, (geometry.contentRect.bottom - 1).coerceAtLeast(geometry.contentRect.top))
                    CoordinateMapper.physicalToUnit(com.aircue.android.safety.PhysicalPoint(cx, cy), geometry)
                        ?.let { it.x to it.y } ?: return null
                }
                else -> return null
            }
            val phys = CoordinateMapper.toPhysicalPoint(unit.first, unit.second, geometry) ?: return null
            val currentDigest = FastBurstCycleDetector.axDigest(snapshot)
            return synchronized(lock) {
                points.firstOrNull { dp ->
                    // Exempt protected/toggle controls (send/submit/pay/delete/play) from hard blocking.
                    !dp.isToggleOrProtected &&
                        dp.packageName == snapshot.packageName &&
                        dp.windowId == snapshot.windowId &&
                        dp.axDigest == currentDigest &&
                        kotlin.math.hypot((dp.physX - phys.x).toDouble(), (dp.physY - phys.y).toDouble()) <= dp.radiusPx
                }
            }
        }

        fun recordBlockedHit(dp: DeadPoint) {
            synchronized(lock) {
                dp.hits++
            }
        }

        fun formatHint(
            snapshot: WindowSnapshot,
            coordMode: CoordinateMode,
            geometry: ScreenGeometry,
        ): String? {
            val currentDigest = FastBurstCycleDetector.axDigest(snapshot)
            val active = synchronized(lock) {
                points.filter { dp ->
                    dp.packageName == snapshot.packageName &&
                        dp.windowId == snapshot.windowId &&
                        dp.axDigest == currentDigest
                }
            }
            if (active.isEmpty()) return null
            val coords = active.joinToString("、") { dp ->
                val p = if (coordMode == CoordinateMode.IMAGE_PIXELS && geometry.isValid()) {
                    val phys = CoordinateMapper.toPhysicalPoint(dp.unitX, dp.unitY, geometry)
                    if (phys != null) {
                        val relX = (phys.x - geometry.contentRect.left).coerceIn(0, geometry.contentRect.width)
                        val relY = (phys.y - geometry.contentRect.top).coerceIn(0, geometry.contentRect.height)
                        val mx = kotlin.math.round(relX.toDouble() * geometry.captureWidth.toDouble() / geometry.contentRect.width.toDouble())
                            .toInt().coerceIn(0, (geometry.captureWidth - 1).coerceAtLeast(0))
                        val my = kotlin.math.round(relY.toDouble() * geometry.captureHeight.toDouble() / geometry.contentRect.height.toDouble())
                            .toInt().coerceIn(0, (geometry.captureHeight - 1).coerceAtLeast(0))
                        "($mx, $my)"
                    } else "(${dp.unitX}, ${dp.unitY})"
                } else "(${dp.unitX}, ${dp.unitY})"
                if (dp.targetLabel.isNotBlank()) "$p「${dp.targetLabel.take(12)}」" else p
            }
            return "【无效落点禁区】以下位置刚才点击无反应，禁止重复点击（半径约 15dp），请改用其他控件或入口：$coords"
        }

        private companion object {
            const val MAX_DEAD_POINTS = 6
            val PROTECTED_DEAD_POINT_TERMS = listOf("发送", "send", "提交", "submit", "支付", "付款", "pay", "删除", "delete", "播放", "暂停")
        }
    }

    private fun parseOverlayShape(raw: String): OverlayShape = when (raw.lowercase()) {
        "circle" -> OverlayShape.CIRCLE
        "arc" -> OverlayShape.ARC
        "line" -> OverlayShape.LINE
        "polyline" -> OverlayShape.POLYLINE
        "arrow" -> OverlayShape.ARROW
        "label", "text1" -> OverlayShape.LABEL
        "rectangle" -> OverlayShape.RECTANGLE
        else -> OverlayShape.BOX
    }

    private fun describeAction(
        action: Action,
        coordMode: CoordinateMode = CoordinateMode.NORMALIZED_1000,
        geometry: ScreenGeometry? = null,
    ): String = when (action) {
        is Action.Click -> "点击 ${formatActionPoint(action.x, action.y, coordMode, geometry)}"
        is Action.LongPress -> "长按 ${formatActionPoint(action.x, action.y, coordMode, geometry)}"
        is Action.ClickElement -> "点击控件 #${action.id}"
        is Action.Scroll -> if (action.dy < 0) "向下滚动" else "向上滚动"
        is Action.Text -> "输入文字（${CodePointUtil.codePointCount(action.text)} 字）"
        is Action.Search -> "搜索：${CodePointUtil.takeCodePoints(action.text, 20)}"
        is Action.Key -> "按键 ${action.keys.joinToString("+")}"
        is Action.GlobalAction -> "全局动作 ${action.action.name}"
        is Action.Activate -> "打开 ${action.app}"
        is Action.Close -> "关闭 ${action.closeTarget}"
        is Action.Drag -> "拖动 ${formatActionPoint(action.from.x, action.from.y, coordMode, geometry)}→${formatActionPoint(action.to.x, action.to.y, coordMode, geometry)}"
        is Action.Stroke -> "滑动轨迹"
        is Action.Wait -> "等待 ${action.ms}ms"
        else -> action::class.simpleName ?: "操作"
    }

    private fun isExplicitHomeEscape(utterance: String): Boolean {
        val norm = TextSecurity.normalizeForSecurity(utterance).trim()
        return norm in setOf("返回桌面", "回到桌面", "回桌面", "home", "go home", "回到主页")
    }

    private fun isExplicitGlobalNavigation(utterance: String): Boolean {
        var stripped = TextSecurity.normalizeForSecurity(utterance)
            .trim()
            .trimEnd { it.isWhitespace() || it in "。！？!?.，,；;" }
        for (prefix in listOf("请帮我", "帮我", "请你", "麻烦你", "麻烦", "请")) {
            if (stripped.startsWith(prefix)) {
                stripped = stripped.substring(prefix.length).trim()
                break
            }
        }
        var changed = true
        while (changed && stripped.isNotEmpty()) {
            changed = false
            for (p in listOf("一下", "吧", "啊", "呢", "呀")) {
                if (stripped.endsWith(p) && stripped.length > p.length) {
                    stripped = stripped.dropLast(p.length).trimEnd { it.isWhitespace() || it in "。！？!?.，,；;" }
                    changed = true
                    break
                }
            }
        }
        return stripped in EXPLICIT_GLOBAL_NAV_PHRASES
    }

    private fun mapMetricsToUi(snap: MetricsSnapshot): DiagnosticsUiState = DiagnosticsUiState(
        stageStats = snap.stageStats.map { StageLatencyUi(it.stage.wireName, it.p50Ms.toLong(), it.p90Ms.toLong(), it.count) },
        visualTokens = snap.visualTokens,
        voiceTokens = snap.voiceTokens,
        cachedTokens = snap.cachedTokens,
        usageAvailable = snap.usageAvailable && snap.cacheHitRate != null,
        cacheHitRate = snap.cacheHitRate ?: 0.0,
        kvResetCount = snap.kvResetCount.toInt(),
        frameDeltaIntervalMs = snap.frameDeltaIntervalMs.toLong(),
        activeCaptureSource = captureProvider.activeSource,
        lastExitReason = snap.lastExitReason,
        droppedLogCount = snap.droppedLogCount,
        recentLogs = snap.recentLogs,
        recentRiskBlocks = snap.recentRiskBlocks.map {
            RiskBlockUi(it.timestampMs, it.ruleName, it.riskLevel, it.redactedApp, it.actionKind)
        }
    )

    private fun defaultFallbackGeometry(): ScreenGeometry = ScreenGeometry(
        captureWidth = 1080, captureHeight = 2400,
        sourceWidth = 1080, sourceHeight = 2400,
        screenWidth = 1080, screenHeight = 2400,
        contentRect = IntRect(0, 0, 1080, 2400),
        rotation = 0, geometryEpoch = 0L
    )

    companion object {
        const val DEFAULT_MAX_STEPS = 50
        const val DEFAULT_CONFIRM_TIMEOUT_MS = 30_000L
        const val DEFAULT_MAX_IMAGE_EDGE = 1280
        const val DEFAULT_JPEG_QUALITY = 72
        private const val PREV_FRAME_MAX_EDGE = 768
        private const val PREV_FRAME_JPEG_QUALITY = 60
        private const val REFLECTION_MIN_MAX_EDGE = 1568
        private const val MAX_CONTEXT_NODES = 90
        private const val MAX_SCREEN_CONTEXT_CHARS = 3200
        private const val PROGRESS_LUMA_DELTA_THRESHOLD = 0.012
        private const val LOCAL_ROI_LUMA_DELTA_THRESHOLD = 0.008
        private const val SCROLL_PROGRESS_LUMA_DELTA_THRESHOLD = 0.025
        private const val MAX_CONSECUTIVE_CYCLES = 2
        private const val MAX_CONSECUTIVE_INCOMPLETE_DONES = 2
        private const val MAX_CONSECUTIVE_FOCUS_READY_RESETS = 1
        private const val MAX_CAPTURE_FAILED_RETRIES = 1
        private const val CAPTURE_FAILED_RETRY_DELAY_MS = 120L
        private const val MAX_CAPTURE_RATE_LIMIT_RETRIES = 5
        private const val MODEL_RETRY_BACKOFF_MS = 600L
        private const val MAX_MODEL_RATE_LIMIT_BACKOFF_MS = 2_000L
        private const val MAX_CONTINUATION_QUEUE = 3
        private const val MAX_CONSECUTIVE_STALE_WINDOW_RETRIES = 3
        private const val CALIBRATION_AUTO_CLEAR_MS = 4_000L
        private const val CALIBRATION_MARKER_COLOR = "#FF3B30"
        private const val CONFIRM_TARGET_CHANGED_MSG = "目标页面或按钮在确认期间发生变化，已取消操作"

        private val NORMAL_READ_BUDGET = ReadBudget(deadlineMs = 95L, maxNodes = 1200, maxDepth = 60)
        private val SCROLL_READ_BUDGET = ReadBudget(deadlineMs = 25L, maxNodes = 220, maxDepth = 40)

        private val SEARCH_FIELD_KEYWORDS = listOf("search", "query", "搜索", "查找", "找人", "et_search")
        private val HOMOPHONE_HIGH_RISK_LABELS = listOf(
            "发送", "send", "呼叫", "拨打", "通话", "转账", "红包", "付款", "支付",
            "提交", "发布", "回复", "submit", "publish", "付款码", "语音通话", "视频通话", "发红包",
        )

        private val TEMPORAL_REF_REGEX = Regex(
            """刚才|刚刚|上一个|上一条|那个|闪过|之前|\b(just now|previous|earlier|last one)\b""",
            RegexOption.IGNORE_CASE,
        )

        private val AMBIENT_MARKERS = listOf(
            "大家", "各位", "观众", "小伙伴", "看过了", "欢迎来到", "本期视频",
            "点赞关注", "一键三连", "我跟你说", "跟你讲", "作词", "作曲", "编曲", "歌词",
        )

        private val AMBIENT_COMMAND_VERBS = listOf(
            "搜", "找", "返回", "打开", "点击", "滑", "停",
            "后退", "退回", "上一页", "下一页", "点开", "点一下", "播放", "暂停", "切换",
            "关闭", "关掉", "关了", "关上", "关一下",
        )

        private val AMBIENT_GUAN_COMMAND_REGEX = Regex("""关(?!(?:注|于|系|键|卡|怀|联|税|节))""")

        private val EXPLICIT_GLOBAL_NAV_PHRASES = setOf(
            "返回", "后退", "退回", "back", "go back", "goback",
            "返回上一个页面", "返回上一页", "返回上个页面",
            "回到上一页", "回到上一个页面",
            "退回上一页", "退回上一个页面",
            "返回上一级", "上一级",
            "桌面", "回桌面", "返回桌面", "主屏幕", "回到主屏幕", "回到桌面", "回到主页", "home", "go home", "gohome",
            "最近任务", "多任务", "任务列表", "后台任务", "recents", "recent apps", "recentapps",
        )

        private val TRAILING_BADGE_REGEX = Regex(
            """(?:\s*[(\[（【]\s*\d{1,4}\s*(?:s|sec|秒)?\s*[)\]）】]|\s+\d{1,4}\s*(?:s|sec|秒)|\s*\d{1,4}\s*(?:s|秒))\s*$""",
            RegexOption.IGNORE_CASE,
        )

        private val TERMINAL_FINISH_REASONS = setOf(
            "stop",
            "tool_calls",
            "function_call",
            "end_turn",
            "completed",
        )

        private const val MAX_INSTALLED_APPS_IN_PROMPT = 80
        private const val MAX_INSTALLED_APPS_CHARS = 900
        private val APP_SWITCH_KEYWORDS_CJK = listOf(
            // Explicit launch / switch verbs
            "打开", "启动", "切换", "切到", "去", "进入", "跳转到", "回到", "换到",
            // Implicit cross-app task intents (let the model pick the best app from <installed_apps>)
            "导航", "路线", "怎么走", "开车", "驾车", "步行", "骑行", "公交", "地铁", "地图", "附近",
            "打车", "叫车", "外卖", "点餐", "点杯", "听歌", "放歌", "音乐", "视频", "电影",
            "发消息", "发微信", "联系", "打电话", "拨打", "闹钟", "定个", "提醒", "日程", "备忘",
            "天气", "翻译", "扫一扫", "付款码", "收款码", "拍照", "相册", "买", "下单", "查一下", "搜索",
        )
        private val APP_SWITCH_KEYWORDS_EN_REGEX = Regex(
            """\b(open|launch|switch|navigate|route|directions?|map|music|song|taxi|ride|uber|call|message|alarm|timer|weather|camera|translate|search)\b""",
        )
        private val TASK_CATEGORY_APP_HINTS: List<Pair<List<String>, List<String>>> = listOf(
            listOf("导航", "路线", "怎么走", "开车", "驾车", "步行", "骑行", "公交", "地铁", "地图", "附近", "navigate", "route", "direction", "map") to
                listOf("高德", "百度地图", "腾讯地图", "地图", "导航", "map", "amap"),
            listOf("打车", "叫车", "taxi", "ride", "uber") to
                listOf("滴滴", "高德", "花小猪", "享道", "t3", "曹操", "打车", "出行"),
            listOf("听歌", "放歌", "音乐", "music", "song") to
                listOf("网易云", "qq音乐", "酷狗", "酷我", "汽水音乐", "音乐", "spotify", "music"),
            listOf("外卖", "点餐", "点杯") to
                listOf("美团", "饿了么", "淘宝", "京东", "外卖", "瑞幸", "星巴克"),
            listOf("天气", "weather") to
                listOf("天气", "墨迹", "weather"),
            listOf("闹钟", "定个", "提醒", "日程", "alarm", "timer") to
                listOf("时钟", "闹钟", "日历", "提醒", "clock", "calendar"),
            listOf("拍照", "相册", "camera") to
                listOf("相机", "相册", "图库", "camera", "gallery"),
            listOf("翻译", "translate") to
                listOf("翻译", "有道", "translate"),
            listOf("打电话", "拨打", "call") to
                listOf("电话", "拨号", "phone"),
        )

        /**
         * Strictly immutable Message 0 prefix (RFC-v2 SharedKV invariant).
         * ZERO dynamic timestamps, frame counters, random IDs, or screen dimensions allowed here!
         */
        val IMMUTABLE_SYSTEM_PROMPT: String = ModelPromptBuilder.buildImmutableSystemPrompt(
            guideMode = false,
            useTools = true,
            withElements = true,
            speakWhileExecuting = false,
            coordinateMode = CoordinateMode.NORMALIZED_1000
        )

        val IMMUTABLE_TOOLS_JSON: String = ModelPromptBuilder.deterministicToolsString(
            apiProtocol = ApiProtocol.CHAT,
            guideMode = false,
            withElements = true,
            siteEvidence = false,
            coordinateMode = CoordinateMode.NORMALIZED_1000
        )

        private val IMMUTABLE_TOOLS_HASH: String = IMMUTABLE_TOOLS_JSON.hashCode().toString(16)
    }
}
