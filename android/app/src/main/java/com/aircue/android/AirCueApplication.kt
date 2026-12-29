package com.aircue.android

import android.app.Application
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import com.aircue.android.engine.AirCueSession
import com.aircue.android.engine.DeviceControlType
import com.aircue.android.engine.MemoryEntryUi
import com.aircue.android.engine.ModelConfigUiState
import com.aircue.android.engine.ModelStepRequest
import com.aircue.android.engine.PermissionAction
import com.aircue.android.engine.PermissionNavigator
import com.aircue.android.engine.PlannedModelStep
import com.aircue.android.engine.ProfileEditDraft
import com.aircue.android.engine.ProfileSummaryUi
import com.aircue.android.engine.SessionLocalPlanner
import com.aircue.android.engine.SessionLocalProposal
import com.aircue.android.engine.SessionModelPlanner
import com.aircue.android.engine.SessionProfilePort
import com.aircue.android.engine.SessionVoicePort
import com.aircue.android.engine.SharedVisionKVSession
import com.aircue.android.engine.VoiceOnsetTimeline
import com.aircue.android.model.AirCueHttpClient
import com.aircue.android.model.ChatGptSubscriptionManager
import com.aircue.android.model.AndroidKeystoreSecretCipher
import com.aircue.android.model.ApiProtocol
import com.aircue.android.model.CommittedTextTurn
import com.aircue.android.model.CompositionMode
import com.aircue.android.model.CustomSpeechProtocol
import com.aircue.android.model.EndpointValidator
import com.aircue.android.model.InstalledAppInfo
import com.aircue.android.model.LabeledJpeg
import com.aircue.android.model.LocalActionPlanner
import com.aircue.android.model.LocalPlanResult
import com.aircue.android.model.ModelProfile
import com.aircue.android.model.ModelPromptBuilder
import com.aircue.android.model.ModelRequestEnvelope
import com.aircue.android.model.OpenAiCompatibleClient
import com.aircue.android.model.Pace
import com.aircue.android.model.ProbeTurn
import com.aircue.android.model.ProfileStore
import com.aircue.android.model.ProviderCapabilities
import com.aircue.android.model.ProviderAuthMode
import com.aircue.android.model.ProviderPreset
import com.aircue.android.model.ReplyAccumulator
import com.aircue.android.model.SecretReadResult
import com.aircue.android.model.SpeechSource
import com.aircue.android.model.ThinkingMode
import com.aircue.android.model.TurnRole
import com.aircue.android.safety.Action
import com.aircue.android.safety.ActionValidator
import com.aircue.android.safety.CoordinateMapper
import com.aircue.android.safety.CoordinateMode
import com.aircue.android.safety.DrawingDslParser
import com.aircue.android.safety.DslCommand
import com.aircue.android.safety.DslParseResult
import com.aircue.android.safety.JsonValue
import com.aircue.android.safety.PasswordManagerBlocklist
import com.aircue.android.safety.RiskPolicy
import com.aircue.android.safety.StrictJson
import com.aircue.android.safety.StrictJsonResult
import com.aircue.android.safety.TextSecurity
import com.aircue.android.safety.ValidationResult
import com.aircue.android.safety.WindowSnapshot
import com.aircue.android.service.AirCueAccessibilityService
import com.aircue.android.service.AndroidActionExecutor
import com.aircue.android.service.AndroidClipboardPort
import com.aircue.android.service.AndroidOverlayController
import com.aircue.android.service.AndroidSystemGuardListener
import com.aircue.android.service.ControlledClipboardHelper
import com.aircue.android.service.OemPermissionIntents
import com.aircue.android.service.OverlayManager
import com.aircue.android.service.ProjectionForegroundService
import com.aircue.android.service.ScreenCaptureManager
import com.aircue.android.service.ServiceRuntimeBridge
import com.aircue.android.service.SystemLifecycleGuard
import com.aircue.android.service.VoiceForegroundService
import com.aircue.android.telemetry.LatencyStage
import com.aircue.android.telemetry.LatencyTimeline
import com.aircue.android.telemetry.NanoClock
import com.aircue.android.telemetry.WallClock
import com.aircue.android.voice.AndroidAudioRecordSource
import com.aircue.android.voice.AndroidPlatformSpeechRecognizerBackend
import com.aircue.android.voice.AndroidSpeechRecognizerAdapter
import com.aircue.android.voice.AndroidTtsEngine
import com.aircue.android.voice.ArkSeedAsrWsClient
import com.aircue.android.voice.ArkSeedProtocolCodec
import com.aircue.android.voice.AsrProtocolException
import com.aircue.android.voice.AudioCaptureEngine
import com.aircue.android.voice.BailianProtocolCodec
import com.aircue.android.voice.BailianWsAsrClient
import com.aircue.android.voice.CustomHttpVadAsrClient
import com.aircue.android.voice.CustomRealtimeWsAsrClient
import com.aircue.android.voice.EchoAwareTtsManager
import com.aircue.android.voice.EchoGate
import com.aircue.android.voice.MainThreadRunner
import com.aircue.android.voice.OkHttpVoiceWebSocketTransport
import com.aircue.android.voice.SafetyVoiceTextSanitizer
import com.aircue.android.voice.StreamingAsrClient
import com.aircue.android.voice.SuppressionReason
import com.aircue.android.voice.SuppressionSource
import com.aircue.android.voice.TelemetryVoiceNanoClock
import com.aircue.android.voice.TelemetryVoiceSink
import com.aircue.android.voice.VoiceConfig
import com.aircue.android.voice.VoiceEvent
import com.aircue.android.voice.VoiceSessionController
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch
import java.io.File
import java.lang.ref.WeakReference
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.util.Locale
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import com.aircue.android.model.DeviceControlType as ModelDeviceControlType

/**
 * Application dependency graph wiring `safety/`, `telemetry/`, `voice/`, `model/`, `engine/`,
 * and `service/` cleanly without starting any foreground service during cold launch.
 */
class AirCueApplication : Application() {

    private val appScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val nanoClock = NanoClock { SystemClock.elapsedRealtimeNanos() }
    private val wallClock = WallClock { System.currentTimeMillis() }

    private val activeActivityRef = AtomicReference<WeakReference<MainActivity>?>(null)

    private val _projectionRequestEvents = MutableSharedFlow<Unit>(extraBufferCapacity = 4)
    val projectionRequestEvents: SharedFlow<Unit> = _projectionRequestEvents.asSharedFlow()

    lateinit var telemetry: LatencyTimeline
        private set
    lateinit var overlayManager: OverlayManager
        private set
    lateinit var lifecycleGuard: SystemLifecycleGuard
        private set
    lateinit var captureManager: ScreenCaptureManager
        private set
    lateinit var systemGuard: AndroidSystemGuardListener
        private set
    lateinit var profileStore: ProfileStore
        private set
    lateinit var voiceController: VoiceSessionController
        private set
    lateinit var session: AirCueSession
        private set

    private val hardMutedByPrivacy = AtomicBoolean(false)
    private val lifecycleHardBlocked = AtomicBoolean(false)
    private val voiceHardBlocked = AtomicBoolean(false)
    private val unlockRecheckPending = AtomicBoolean(false)
    private val isBusyForVoice = AtomicBoolean(false)
    private val lastBgSampleAtMs = java.util.concurrent.atomic.AtomicLong(0L)
    private val bgSampleInFlight = AtomicBoolean(false)
    private val isDictationProtected = AtomicBoolean(false)
    private val voiceStartGen = java.util.concurrent.atomic.AtomicLong(0L)
    private val audioRouteLabelRef = AtomicReference("P2 外放半双工（EchoGate 240ms）")
    private val timelineHolder = AtomicReference<VoiceOnsetTimeline?>(null)
    private val ttsHolder = AtomicReference<EchoAwareTtsManager?>(null)
    private val installedAppsLock = Any()
    private var cachedInstalledApps: List<InstalledAppInfo> = emptyList()
    private var cachedAppsAtMs: Long = 0L

    companion object {
        private val COMPLETE_FINISH_REASONS = setOf("stop", "tool_calls", "function_call", "end_turn", "completed")
        private val BUSY_SESSION_PHASES = setOf(
            com.aircue.android.engine.SessionPhase.THINKING,
            com.aircue.android.engine.SessionPhase.EXECUTING,
            com.aircue.android.engine.SessionPhase.REFLECTING,
        )
    }

    override fun onCreate() {
        super.onCreate()
        VoiceForegroundService.ensureNotificationChannel(this)

        telemetry = LatencyTimeline(
            logDirectory = File(filesDir, "logs"),
            nanoClock = nanoClock,
            wallClock = wallClock,
        )
        overlayManager = OverlayManager(this)
        val overlayController = AndroidOverlayController(overlayManager)
        val clipboardHelper = ControlledClipboardHelper(this)
        val clipboardPort = AndroidClipboardPort(clipboardHelper)

        profileStore = ProfileStore(
            directory = File(filesDir, "profiles"),
            cipher = AndroidKeystoreSecretCipher(),
        )
        val chatGptManager = ChatGptSubscriptionManager(
            directory = File(filesDir, "profiles"),
            cipher = AndroidKeystoreSecretCipher(),
            httpClient = AirCueHttpClient.shared,
            browserOpener = { url ->
                val intent = Intent(Intent.ACTION_VIEW, android.net.Uri.parse(url)).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                runCatching { startActivity(intent); true }.getOrDefault(false)
            },
        )

        val memoryStore = LocalMemoryStore(File(filesDir, "memories.json"))
        val modelClient = OpenAiCompatibleClient(
            httpClient = AirCueHttpClient.shared,
            // Telemetry (T6 + token usage) is recorded once with full runId/step in AirCueSession;
            // diagnostic events (fallbacks / terminal HTTP or format errors) bypass duration rings.
            telemetry = null,
            nanoClock = nanoClock,
            onDiagnosticEvent = { stage, outcome, details ->
                telemetry.recordEvent(stage = stage, outcome = outcome, details = details)
            },
            siwcManager = chatGptManager,
        )
        val localActionPlanner = LocalActionPlanner(nanoClock = nanoClock)

        val voiceClock = TelemetryVoiceNanoClock(nanoClock)
        val voiceTelemetry = TelemetryVoiceSink(telemetry)
        val voiceConfig = VoiceConfig()
        val echoGate = EchoGate(clock = voiceClock, enabled = true, tailCooldownMs = 240L)
        val ttsManager = EchoAwareTtsManager(
            engine = AndroidTtsEngine(this),
            echoGate = echoGate,
            sanitizer = SafetyVoiceTextSanitizer,
        )

        // Late-bound references initialized safely before events fire.
        lateinit var timelineRef: VoiceOnsetTimeline
        val profilePort = AndroidProfilePort(
            store = profileStore,
            memoryStore = memoryStore,
            prefsFile = File(filesDir, "profiles/app_prefs.json"),
            telemetry = telemetry,
            onRouteLabelProvider = { audioRouteLabelRef.get() },
            installedAppsProvider = { loadInstalledAppsCached().map { it.label }.distinct() },
            chatGptManager = chatGptManager,
        )

        fun syncExternalHardMute(reasonHint: SuppressionReason? = null) {
            val a11y = ServiceRuntimeBridge.getAccessibility()
            val lockscreen = ::lifecycleGuard.isInitialized && lifecycleGuard.isKeyguardLocked
            val secureWin = a11y?.isCurrentWindowLikelySecure() == true
            val pwdFocus = a11y?.hasCachedPasswordFocus() == true
            val blocked = lifecycleHardBlocked.get() || voiceHardBlocked.get()
            val unlockPending = unlockRecheckPending.get()
            val shouldMute = lockscreen || secureWin || pwdFocus || blocked || unlockPending
            hardMutedByPrivacy.set(shouldMute)
            if (shouldMute) {
                voiceStartGen.incrementAndGet()
                ttsHolder.get()?.stopSpeaking()
            }
            if (::voiceController.isInitialized) {
                val reason = when {
                    !shouldMute -> SuppressionReason.NONE
                    lockscreen || unlockPending -> SuppressionReason.HARD_MUTE_LOCKSCREEN
                    secureWin -> SuppressionReason.HARD_MUTE_SECURE_WINDOW
                    pwdFocus -> SuppressionReason.HARD_MUTE_PASSWORD_FIELD
                    else -> reasonHint ?: SuppressionReason.HARD_MUTE_SENSITIVE_APP
                }
                voiceController.setExternalHardMuted(shouldMute, reason)
            }
        }

        lifecycleGuard = SystemLifecycleGuard(
            context = this,
            onHardPrivacyTrigger = { reason ->
                val isLockEvent = reason == "screen_off" || reason == "keyguard_locked" || reason == "initial_locked"
                if (!isLockEvent) {
                    lifecycleHardBlocked.set(true)
                }
                timelineHolder.get()?.purge()
                val suppressReason = if (isLockEvent) {
                    SuppressionReason.HARD_MUTE_LOCKSCREEN
                } else {
                    SuppressionReason.HARD_MUTE_SENSITIVE_APP
                }
                syncExternalHardMute(suppressReason)
                systemGuard.refreshPermissions()
                if (reason == "screen_off") {
                    ProjectionForegroundService.stop(this)
                }
            },
            onPrivacyPolicyChanged = { policy, _, _, _, _ ->
                lifecycleHardBlocked.set(policy == RiskPolicy.HARD_BLOCK)
                syncExternalHardMute(if (policy == RiskPolicy.HARD_BLOCK) SuppressionReason.HARD_MUTE_SENSITIVE_APP else null)
                systemGuard.refreshPermissions()
            },
            onGeometryChanged = { _, _ ->
                if (::captureManager.isInitialized) {
                    captureManager.resizeProjectionIfNeeded()
                }
                if (::overlayManager.isInitialized) {
                    overlayManager.clampPillToScreen()
                }
            },
            onUnlockEvent = { evaluated ->
                lifecycleHardBlocked.set(evaluated == RiskPolicy.HARD_BLOCK)
                val a11y = ServiceRuntimeBridge.getAccessibility()
                if (a11y != null) {
                    unlockRecheckPending.set(true)
                    syncExternalHardMute(SuppressionReason.HARD_MUTE_LOCKSCREEN)
                    a11y.requestPrivacyRecheckAsync { verified ->
                        if (verified || ServiceRuntimeBridge.getAccessibility() == null) {
                            unlockRecheckPending.set(false)
                        }
                        syncExternalHardMute()
                    }
                } else {
                    unlockRecheckPending.set(false)
                    syncExternalHardMute()
                }
            },
        )

        timelineRef = VoiceOnsetTimeline(
            nanoClock = nanoClock,
            frameDeltaGate = telemetry.frameDeltaGate,
            isScreenLockedProvider = { lifecycleGuard.isKeyguardLocked },
            isSecureContextProvider = {
                ServiceRuntimeBridge.getAccessibility()?.isCurrentWindowLikelySecure() == true
            },
            allowConfirmOrPauseCaching = false,
        )
        timelineHolder.set(timelineRef)
        ttsHolder.set(ttsManager)

        captureManager = ScreenCaptureManager(
            context = this,
            overlayManager = overlayManager,
            lifecycleGuard = lifecycleGuard,
            frameDeltaGate = telemetry.frameDeltaGate,
            generationProvider = { timelineRef.currentGeneration },
            maxEdgeProvider = { profilePort.maxImageEdge() },
        )

        systemGuard = AndroidSystemGuardListener(
            context = this,
            lifecycleGuard = lifecycleGuard,
            overlayManager = overlayManager,
            onRequestProjectionFromActivity = {
                _projectionRequestEvents.tryEmit(Unit)
            },
        )

        val actionExecutor = AndroidActionExecutor(
            context = this,
            clipboardPort = clipboardPort,
            lifecycleGuard = lifecycleGuard,
            overlayManager = overlayManager,
        )

        val suppressionSource = SuppressionSource {
            when {
                lifecycleGuard.isKeyguardLocked -> SuppressionReason.HARD_MUTE_LOCKSCREEN
                ServiceRuntimeBridge.getAccessibility()?.isCurrentWindowLikelySecure() == true ->
                    SuppressionReason.HARD_MUTE_SECURE_WINDOW
                // Perf-3: zero-IPC cached password focus on the 32ms audio hot path (action/capture paths still do live checks).
                ServiceRuntimeBridge.getAccessibility()?.hasCachedPasswordFocus() == true ->
                    SuppressionReason.HARD_MUTE_PASSWORD_FIELD
                hardMutedByPrivacy.get() -> SuppressionReason.HARD_MUTE_SENSITIVE_APP
                echoGate.shouldSuppressMicInput() -> SuppressionReason.SOFT_MUTE_ECHO_GATE
                else -> SuppressionReason.NONE
            }
        }

        val captureEngine = AudioCaptureEngine(
            sourceFactory = {
                val src = AndroidAudioRecordSource(
                    context = this,
                    config = voiceConfig,
                    hardwareAecWhitelistEnabled = profilePort.isExperimentalHardwareAecEnabled(),
                )
                audioRouteLabelRef.set(src.resolveRouteMode().label)
                src
            },
            echoGate = echoGate,
            suppressionSource = suppressionSource,
            clock = voiceClock,
            config = voiceConfig,
            telemetry = voiceTelemetry,
        )

        val mainThreadRunner = MainThreadRunner { block ->
            if (Looper.myLooper() == Looper.getMainLooper()) {
                block()
            } else {
                mainHandler.post(block)
            }
        }

        val isBusyNow: () -> Boolean = {
            if (::session.isInitialized) {
                session.homeState.value.sessionPhase in BUSY_SESSION_PHASES
            } else {
                isBusyForVoice.get()
            }
        }
        val isDictationProtectedNow: () -> Boolean = {
            if (::session.isInitialized) {
                session.steeringPillState.value.isTextInputActive
            } else {
                isDictationProtected.get()
            }
        }

        voiceController = VoiceSessionController(
            captureEngine = captureEngine,
            asrClientFactory = { createAsrClient(profileStore, voiceConfig, mainThreadRunner) },
            ttsManager = ttsManager,
            isBusyOrQueuedProvider = isBusyNow,
            isDictationProtectedProvider = isDictationProtectedNow,
            onEmergencyStopSync = { phrase, token, onsetNanos ->
                if (::session.isInitialized) {
                    session.handlePartialStopSync(phrase, token, onsetNanos)
                }
            },
            clock = voiceClock,
            sanitizer = SafetyVoiceTextSanitizer,
            telemetry = voiceTelemetry,
            config = voiceConfig,
            usesSystemSpeechRecognizer = {
                profileStore.loadSnapshot().activeProfile.recognition == SpeechSource.SYSTEM
            },
            onFatalStopRequested = { reason ->
                voiceStartGen.incrementAndGet()
                VoiceForegroundService.stop(this@AirCueApplication)
                if (::session.isInitialized) {
                    session.onMicPreempted(true, reason)
                }
            },
            onRouteChanged = { mode ->
                audioRouteLabelRef.set(mode.label)
            },
            onTtsBargeIn = {
                if (::session.isInitialized) {
                    session.interruptTtsForBargeIn()
                }
            },
        )

        val warmUpActiveModel: () -> Unit = {
            appScope.launch(Dispatchers.IO) {
                val raw = profileStore.loadSnapshot().activeProfile
                val vision = raw.effectiveVisionProvider
                if (vision.isChatGptSubscription || vision.apiProtocol.isRealtimeProtocol || vision.baseUrl.isBlank()) return@launch
                val key = when (val res = profileStore.getKey(vision.baseUrl)) {
                    is SecretReadResult.Found -> res.apiKey
                    SecretReadResult.NotConfigured -> {
                        if (EndpointValidator.isLocalEndpoint(vision.baseUrl)) "" else return@launch
                    }
                    is SecretReadResult.NeedsReentry -> return@launch
                }
                val warmProfile = raw.copy(activeProviderId = vision.id)
                runCatching { modelClient.warmUp(warmProfile, key) }
            }
        }

        val startVoiceWithFgsReady: suspend () -> Boolean = {
            val myGen = voiceStartGen.incrementAndGet()
            val readySignal = ServiceRuntimeBridge.prepareVoiceServiceStart()
            if (hardMutedByPrivacy.get() || lifecycleGuard.isKeyguardLocked) {
                false
            } else if (!VoiceForegroundService.start(this@AirCueApplication)) {
                systemGuard.refreshPermissions()
                false
            } else {
                warmUpActiveModel()
                val ready = ServiceRuntimeBridge.awaitVoiceServiceReady(readySignal, timeoutMs = 1500L)
                if (ready && voiceStartGen.get() == myGen && !hardMutedByPrivacy.get() && !lifecycleGuard.isKeyguardLocked) {
                    voiceController.start(useExternalRealtimeConsumer = false)
                    // Double-check intent didn't get cancelled right as voiceController.start() ran.
                    if (voiceStartGen.get() != myGen || hardMutedByPrivacy.get() || lifecycleGuard.isKeyguardLocked) {
                        voiceController.cancel()
                        VoiceForegroundService.stop(this@AirCueApplication)
                        false
                    } else {
                        true
                    }
                } else {
                    VoiceForegroundService.stop(this@AirCueApplication)
                    if (!ready) {
                        systemGuard.refreshPermissions()
                    }
                    false
                }
            }
        }

        val voicePort = object : SessionVoicePort {
            override fun startListening() {
                appScope.launch {
                    startVoiceWithFgsReady()
                }
            }

            override fun stopListening() {
                voiceStartGen.incrementAndGet()
                voiceController.cancel()
                VoiceForegroundService.stop(this@AirCueApplication)
            }

            override fun setHardMuted(muted: Boolean, reason: String) {
                voiceHardBlocked.set(muted)
                syncExternalHardMute(if (muted) SuppressionReason.HARD_MUTE_SENSITIVE_APP else null)
            }

            override fun speakFeedback(text: String) {
                ttsManager.speak(text, flushQueue = true)
            }

            override fun stopSpeaking() {
                ttsManager.stopSpeaking(bargeIn = true)
            }

            override fun setOutputMuted(muted: Boolean) {
                ttsManager.setMuted(muted)
            }
        }

        val permissionNavigator = object : PermissionNavigator {
            override fun perform(action: PermissionAction) {
                val activity = activeActivityRef.get()?.get()
                if (activity != null) {
                    activity.handlePermissionAction(action)
                } else {
                    when (action) {
                        PermissionAction.OPEN_ACCESSIBILITY ->
                            OemPermissionIntents.launchFirstSupported(this@AirCueApplication, OemPermissionIntents.accessibilitySettingsIntents(this@AirCueApplication))
                        PermissionAction.OPEN_OVERLAY_SETTINGS ->
                            OemPermissionIntents.launchFirstSupported(this@AirCueApplication, OemPermissionIntents.overlaySettingsIntents(this@AirCueApplication))
                        PermissionAction.OPEN_BATTERY_OPTIMIZATION ->
                            OemPermissionIntents.launchFirstSupported(this@AirCueApplication, OemPermissionIntents.batterySettingsIntents(this@AirCueApplication))
                        PermissionAction.OPEN_APP_DETAILS_RESTRICTED ->
                            OemPermissionIntents.launchFirstSupported(this@AirCueApplication, listOf(OemPermissionIntents.appDetailsIntent(this@AirCueApplication)))
                        PermissionAction.OPEN_OEM_AUTOSTART, PermissionAction.OPEN_OEM_BACKGROUND_POPUP ->
                            OemPermissionIntents.launchFirstSupported(
                                this@AirCueApplication,
                                OemPermissionIntents.oemBackgroundIntents(this@AirCueApplication, android.os.Build.MANUFACTURER.orEmpty()),
                            )
                        PermissionAction.REQUEST_MICROPHONE,
                        PermissionAction.REQUEST_NOTIFICATIONS,
                        PermissionAction.REQUEST_MEDIA_PROJECTION,
                        -> Unit
                    }
                }
            }

            override fun copyTextToClipboard(text: String) {
                val mgr = getSystemService(ClipboardManager::class.java) ?: return
                mgr.setPrimaryClip(ClipData.newPlainText("aircue_diagnostics", TextSecurity.redactSensitive(text)))
            }
        }

        val modelPlanner = SessionModelPlanner { request ->
            executeModelStep(profileStore, modelClient, request)
        }

        val localPlanner = object : SessionLocalPlanner {
            override fun tryPlan(utterance: String, snapshot: WindowSnapshot?): SessionLocalProposal? =
                mapLocalProposal(localActionPlanner, utterance, snapshot)

            override fun onScrollExecuted(action: Action.Scroll, snapshot: WindowSnapshot?) {
                localActionPlanner.recordScrollExecuted(action, snapshot, lifecycleGuard.geometryEpoch)
            }

            override fun resetContinuation() {
                localActionPlanner.resetContinuation()
            }
        }

        session = AirCueSession(
            captureProvider = captureManager,
            actionExecutor = actionExecutor,
            overlayController = overlayController,
            systemGuard = systemGuard,
            permissionNavigator = permissionNavigator,
            telemetry = telemetry,
            modelPlanner = modelPlanner,
            localPlanner = localPlanner,
            voicePort = voicePort,
            profilePort = profilePort,
            nanoClock = nanoClock,
            wallClock = wallClock,
            idleWaiter = com.aircue.android.engine.IdleWaiter(
                nanoClock = { nanoClock.nowNanos() },
                lastEventNanosProvider = { ServiceRuntimeBridge.getAccessibility()?.lastUiEventNanos ?: 0L },
            ),
            voiceOnsetTimeline = timelineRef,
            onStopMicAndFgs = {
                voiceStartGen.incrementAndGet()
                voiceController.cancel()
                VoiceForegroundService.stop(this@AirCueApplication)
            },
            onSpeakFeedback = { text ->
                if (!profilePort.isOutputMuted() &&
                    profileStore.loadSnapshot().activeProfile.speakWhileExecuting &&
                    !hardMutedByPrivacy.get() &&
                    !lifecycleGuard.isKeyguardLocked
                ) {
                    ttsManager.speak(text, flushQueue = true)
                }
            },
            onSpeakFeedbackGuarded = { text, isStillValid ->
                if (!profilePort.isOutputMuted() &&
                    profileStore.loadSnapshot().activeProfile.speakWhileExecuting &&
                    !hardMutedByPrivacy.get() &&
                    !lifecycleGuard.isKeyguardLocked
                ) {
                    ttsManager.speak(
                        text = text,
                        flushQueue = true,
                        shouldContinue = {
                            isStillValid() &&
                                !profilePort.isOutputMuted() &&
                                !hardMutedByPrivacy.get() &&
                                !lifecycleGuard.isKeyguardLocked
                        },
                    )
                }
            },
            isLongTermMemoryEnabled = {
                profileStore.loadSnapshot().activeProfile.longTermMemoryEnabled
            },
            onAwaitStartListening = startVoiceWithFgsReady,
            everydayPrivacyPauseEnabled = false,
            externalScope = appScope,
        )

        // Wire ServiceRuntimeBridge callbacks.
        ServiceRuntimeBridge.onProjectionReady = { projection ->
            captureManager.attachProjection(projection)
            systemGuard.refreshPermissions()
        }
        ServiceRuntimeBridge.onProjectionStopped = {
            captureManager.detachProjection()
            ProjectionForegroundService.stop(this)
            systemGuard.refreshPermissions()
        }
        ServiceRuntimeBridge.onStopRequested = {
            session.onEmergencyStop()
        }
        ServiceRuntimeBridge.onNotificationEmergencyStop = {
            session.onNotificationEmergencyStop()
        }
        ServiceRuntimeBridge.onNotificationStopVoice = {
            session.onNotificationStopVoice()
        }
        ServiceRuntimeBridge.onVoiceServiceDestroyed = {
            voiceStartGen.incrementAndGet()
            voiceController.cancel()
            session.onVoiceServiceDestroyed()
        }
        ServiceRuntimeBridge.onOverlayConfirmDecision = { cardId, approved ->
            session.onConfirmDecision(cardId, approved)
        }
        ServiceRuntimeBridge.onSteeringTextSubmitted = { text ->
            session.onSubmitTextInstruction(text)
        }
        ServiceRuntimeBridge.onOverlayCloseRequested = {
            session.onSetOverlayEnabled(false)
        }
        ServiceRuntimeBridge.onToggleMuteRequested = {
            session.onSetMuted(!session.homeState.value.isMuted)
        }

        AirCueAccessibilityService.windowSecurityCallback = { pkg, activity, title, isPwd, isSecure ->
            systemGuard.updateActiveWindow(pkg, activity, title)
            lifecycleGuard.onForegroundWindowChanged(pkg, activity, title, isPwd, isSecure)
            syncExternalHardMute()
        }

        // A15: Non-blocking, projection-only background frame sampler during idle listening.
        // Zero pill flicker (no withHiddenForCapture), zero 180ms wait, zero A11y fallback screenshots, zero Step-1 contention.
        fun trySampleBackgroundFrame(minIntervalMs: Long) {
            if (!::session.isInitialized || !session.isListening || isBusyNow()) return
            if (!ServiceRuntimeBridge.projectionActive.value) return
            if (hardMutedByPrivacy.get() || lifecycleGuard.isKeyguardLocked) return
            val a11y = ServiceRuntimeBridge.getAccessibility() ?: return
            if (a11y.isCurrentWindowLikelySecure() || a11y.hasCachedPasswordFocus()) return
            val (surfPkg, surfAct, surfTitle) = a11y.currentSurface()
            if (surfPkg.isEmpty() || PasswordManagerBlocklist.evaluate(surfPkg, surfAct, surfTitle) != RiskPolicy.ALLOW) {
                return
            }
            val nowMs = SystemClock.elapsedRealtime()
            val prevMs = lastBgSampleAtMs.get()
            if (nowMs - prevMs < minIntervalMs) return
            if (!lastBgSampleAtMs.compareAndSet(prevMs, nowMs)) return
            if (!bgSampleInFlight.compareAndSet(false, true)) return
            val sampleGen = timelineRef.currentGeneration
            appScope.launch(Dispatchers.IO) {
                try {
                    if (!session.isListening || isBusyNow() || hardMutedByPrivacy.get() || lifecycleGuard.isKeyguardLocked) {
                        return@launch
                    }
                    val res = runCatching { captureManager.captureProjectionFrameOnly(sampleGen) }.getOrNull()
                        ?: return@launch
                    if (res is com.aircue.android.engine.CaptureResult.Success) {
                        res.frame.use { frame ->
                            if (isBusyNow() || hardMutedByPrivacy.get() || lifecycleGuard.isKeyguardLocked) {
                                return@launch
                            }
                            if (timelineRef.currentGeneration != sampleGen) return@launch
                            val snap = runCatching { captureManager.snapshotWindow() }.getOrNull() ?: return@launch
                            if (snap.isSecureWindow || snap.hasConfirmOrPauseWindow) return@launch
                            if (PasswordManagerBlocklist.evaluate(snap.packageName, snap.activityName, snap.title) != RiskPolicy.ALLOW) {
                                return@launch
                            }
                            session.onBackgroundFrame(frame, snap, sampleGen)
                        }
                    }
                } finally {
                    bgSampleInFlight.set(false)
                }
            }
        }

        // Observe service health & voice events cleanly.
        appScope.launch {
            ServiceRuntimeBridge.accessibilityConnected.collectLatest { connected ->
                if (!connected) {
                    unlockRecheckPending.set(false)
                    syncExternalHardMute()
                }
                systemGuard.refreshPermissions()
                if (connected) {
                    val a11y = ServiceRuntimeBridge.getAccessibility()
                    if (a11y != null) {
                        a11y.uiChangeCount.collectLatest { count ->
                            systemGuard.syncUiChangeCount(count)
                            trySampleBackgroundFrame(minIntervalMs = 1_500L)
                        }
                    }
                }
            }
        }
        appScope.launch {
            ServiceRuntimeBridge.projectionActive.collectLatest { systemGuard.refreshPermissions() }
        }
        appScope.launch {
            ServiceRuntimeBridge.lastServiceError.collectLatest { systemGuard.refreshPermissions() }
        }
        appScope.launch {
            session.homeState.collectLatest { st ->
                isBusyForVoice.set(st.sessionPhase in BUSY_SESSION_PHASES)
            }
        }
        appScope.launch {
            session.steeringPillState.collectLatest { pill ->
                isDictationProtected.set(pill.isTextInputActive)
            }
        }
        appScope.launch {
            voiceController.events.collect { event ->
                when (event) {
                    is VoiceEvent.LivePartial -> {
                        if (!isDictationProtectedNow()) {
                            if (ttsManager.isLikelySelfEcho(event.tail)) {
                                // Ignore pure TTS self-echo so it neither stops TTS nor pollutes UI.
                            } else {
                                val userTail = ttsManager.stripLeadingSelfEcho(event.tail)
                                val nonFillerLen = userTail.count { ch ->
                                    (Character.isLetterOrDigit(ch) || Character.UnicodeScript.of(ch.code) == Character.UnicodeScript.HAN) &&
                                        ch !in setOf('嗯', '啊', '呃', '哦', '额', '唔')
                                }
                                if (ttsManager.isSpeaking && nonFillerLen >= 2) {
                                    // Any real user utterance (>=2 non-filler chars, e.g. "帮我...") stops TTS immediately!
                                    session.interruptTtsForBargeIn()
                                }
                                if (userTail.isNotBlank()) {
                                    session.onVoicePartial(userTail)
                                }
                            }
                        } else {
                            session.onVoicePartial(event.tail)
                        }
                    }
                    is VoiceEvent.SpeechActivity -> {
                        if (event.active) {
                            warmUpActiveModel()
                            trySampleBackgroundFrame(minIntervalMs = 900L)
                        }
                        session.onVoiceSpeechActivity(event.active, event.onsetNanos)
                    }
                    is VoiceEvent.FinalClause -> {
                        val effectiveText = if (!isDictationProtectedNow()) {
                            val stripped = ttsManager.stripLeadingSelfEcho(event.text).trim()
                            val isExplicitStop = com.aircue.android.voice.SpeechBargeIn.isStop(stripped, partial = false) ||
                                com.aircue.android.voice.SpeechBargeIn.isTtsOnlyStop(stripped, partial = false)
                            if (stripped.isEmpty() || (!isExplicitStop && ttsManager.isLikelySelfEcho(stripped))) {
                                ""
                            } else {
                                stripped
                            }
                        } else {
                            event.text
                        }
                        if (effectiveText.isNotEmpty()) {
                            session.submitUtterance(
                                rawUtterance = effectiveText,
                                onsetNanos = event.onsetNanos,
                                endNanos = event.endNanos,
                                isContinuation = event.continuation,
                            )
                        }
                    }
                    is VoiceEvent.MicPreempted -> {
                        if (!event.exhausted) {
                            session.onMicPreempted(false, event.message)
                        }
                    }
                    is VoiceEvent.ConnectionError -> Unit
                    is VoiceEvent.PartialStop, is VoiceEvent.SilencePrefetch -> Unit
                }
            }
        }

        lifecycleGuard.start()
        systemGuard.refreshPermissions()
    }

    fun attachActivity(activity: MainActivity) {
        activeActivityRef.set(WeakReference(activity))
        overlayManager.setHostAppForeground(true)
    }

    fun detachActivity(activity: MainActivity) {
        if (activeActivityRef.get()?.get() === activity) {
            activeActivityRef.set(null)
            overlayManager.setHostAppForeground(false)
        }
    }

    private fun createAsrClient(
        store: ProfileStore,
        config: VoiceConfig,
        mainThreadRunner: MainThreadRunner,
    ): StreamingAsrClient {
        val profile = store.loadSnapshot().activeProfile
        if (profile.recognition == SpeechSource.SYSTEM) {
            return AndroidSpeechRecognizerAdapter(
                backend = AndroidPlatformSpeechRecognizerBackend(this),
                mainRunner = mainThreadRunner,
                config = config,
            )
        }
        val endpoint = profile.effectiveVoiceEndpoint.trim()
        val voiceModel = profile.effectiveVoiceModel.trim()
        if (endpoint.isBlank()) {
            throw AsrProtocolException("未配置自定义语音服务地址，请先填写或手动切换至系统听写。")
        }
        if (profile.customSpeechProtocol == CustomSpeechProtocol.WEBRTC_REALTIME) {
            throw AsrProtocolException("当前预览版暂不支持 WebRTC 实时语音协议，请改选 Realtime WS 或 HTTP 分段。")
        }
        val endpointHost = runCatching { java.net.URI(endpoint).host?.lowercase(Locale.ROOT)?.trimEnd('.').orEmpty() }.getOrDefault("")
        val hasTrailingDotHost = runCatching { java.net.URI(endpoint).host?.endsWith(".") == true }.getOrDefault(false)
        if (hasTrailingDotHost) {
            throw AsrProtocolException("语音服务地址主机名不能以点号结尾，请检查后重试。")
        }
        val isWsProtocol = profile.customSpeechProtocol == CustomSpeechProtocol.REALTIME_WS
        if (isWsProtocol && endpointHost == "ark.cn-beijing.volces.com") {
            throw AsrProtocolException(
                "火山方舟大模型地址 (ark.cn-beijing.volces.com) 不支持双向流式语音 WS；" +
                    "请前往「模型方案 → 语音识别 (ASR)」点击切换为豆包官方语音地址 https://openspeech.bytedance.com 并保存。"
            )
        }
        // P0-1: Route strictly by explicit final host — NEVER hijack custom gateways or Ark main URLs by model substring.
        val isOfficialArkSeedHost = endpointHost == "openspeech.bytedance.com"
        val isOfficialBailianHost = endpointHost == "dashscope.aliyuncs.com" ||
            endpointHost == "dashscope-intl.aliyuncs.com" ||
            BailianProtocolCodec.isValidMaasHost(endpointHost)
        val useArkSeed = isWsProtocol && isOfficialArkSeedHost
        val useBailian = isWsProtocol && isOfficialBailianHost
        val finalTargetUrl = when {
            useArkSeed -> ArkSeedProtocolCodec.ENDPOINT
            useBailian -> BailianProtocolCodec.inferenceWsUrl(endpoint)
            else -> endpoint
        }
        if (!EndpointValidator.sameOrigin(endpoint, finalTargetUrl)) {
            throw AsrProtocolException("语音实际连接地址与配置源域名不一致，已阻止发送密钥。")
        }
        // S-6 + P0-1 (Round 2): Look up key using normalized HTTPS config slot `endpoint` (never `wss://` finalTargetUrl),
        // and allow primary key fallback ONLY on exact sameOrigin (official WS) or exact sameEndpoint (custom gateway).
        val keyResult = when (val sp = store.getSpeechKeyExact(endpoint)) {
            is SecretReadResult.Found -> sp
            SecretReadResult.NotConfigured -> {
                val canReusePrimary = !profile.isChatGptSubscription && if (useArkSeed || useBailian) {
                    EndpointValidator.sameOrigin(profile.activeEndpoint, finalTargetUrl)
                } else {
                    EndpointValidator.sameEndpoint(profile.activeEndpoint, finalTargetUrl)
                }
                if (canReusePrimary) store.getKey(profile.activeEndpoint) else SecretReadResult.NotConfigured
            }
            is SecretReadResult.NeedsReentry -> sp
        }
        val apiKey = when (keyResult) {
            is SecretReadResult.Found -> keyResult.apiKey
            SecretReadResult.NotConfigured -> {
                if (EndpointValidator.isLocalEndpoint(finalTargetUrl)) "" else {
                    throw AsrProtocolException("未配置该语音服务地址对应的 API 密钥，已中止连接（不会静默切换至系统听写）。")
                }
            }
            is SecretReadResult.NeedsReentry -> {
                throw AsrProtocolException("${keyResult.message}（不会静默切换至系统听写）")
            }
        }
        val wsTransport = OkHttpVoiceWebSocketTransport(AirCueHttpClient.shared)
        return when {
            useArkSeed ->
                ArkSeedAsrWsClient(
                    apiKey = apiKey,
                    transport = wsTransport,
                    config = config,
                    endpoint = finalTargetUrl,
                )
            useBailian -> {
                val safeModel = if (voiceModel.equals("fun-asr-realtime", ignoreCase = true)) {
                    "fun-asr-realtime"
                } else {
                    "qwen-audio-3.1-asr-flash-streaming"
                }
                BailianWsAsrClient(
                    endpoint = endpoint,
                    apiKey = apiKey,
                    model = safeModel,
                    transport = wsTransport,
                    config = config,
                )
            }
            isWsProtocol ->
                CustomRealtimeWsAsrClient(
                    baseUrl = endpoint,
                    apiKey = apiKey,
                    model = voiceModel,
                    transport = wsTransport,
                    config = config,
                )
            else ->
                CustomHttpVadAsrClient(
                    baseUrl = endpoint,
                    apiKey = apiKey,
                    model = profile.customTranscriptionModel.ifBlank { voiceModel },
                    sharedHttpClient = AirCueHttpClient.shared,
                    config = config,
                )
        }
    }

    private suspend fun executeModelStep(
        store: ProfileStore,
        client: OpenAiCompatibleClient,
        request: ModelStepRequest,
    ): PlannedModelStep {
        val rawProfile = store.loadSnapshot().activeProfile
        // Mode 2 fix: never feed a Realtime/WebRTC preset directly into HTTP OpenAiCompatibleClient.
        val profile = if (rawProfile.apiProtocol.isRealtimeProtocol) {
            val grounding = rawProfile.activeGroundingProvider
                ?: return PlannedModelStep(
                    actions = listOf(Action.Ask("当前主通道为实时流协议，请配置独立的 HTTP 视觉/定位模型或切换至「ASR + 兼容视觉模型」。")),
                    rawAssistantReply = "",
                )
            if (grounding.apiProtocol.isRealtimeProtocol) {
                return PlannedModelStep(
                    actions = listOf(Action.Ask("独立定位模型需为 HTTP（Chat 或 Responses）协议。")),
                    rawAssistantReply = "",
                )
            }
            rawProfile.copy(activeProviderId = grounding.id)
        } else {
            rawProfile
        }
        val endpoint = profile.activeEndpoint
        val key = if (profile.isChatGptSubscription) {
            ""
        } else {
            when (val res = store.getKey(endpoint)) {
                is SecretReadResult.Found -> res.apiKey
                SecretReadResult.NotConfigured -> {
                    if (EndpointValidator.isLocalEndpoint(endpoint)) ""
                    else return PlannedModelStep(
                        actions = listOf(Action.Ask("尚未配置当前模型方案的 API 密钥，请先在「模型」页填写。")),
                        rawAssistantReply = "",
                    )
                }
                is SecretReadResult.NeedsReentry -> return PlannedModelStep(
                    actions = listOf(Action.Ask(res.message)),
                    rawAssistantReply = "",
                )
            }
        }
        val kv = request.kvSnapshot
        val sysPrompt = kv.immutableSystemPrompt.ifBlank {
            ModelPromptBuilder.buildImmutableSystemPrompt(
                guideMode = request.guideMode,
                useTools = profile.activeProvider.useToolCalls,
                withElements = request.hasWindowElements,
                speakWhileExecuting = profile.speakWhileExecuting,
                coordinateMode = request.coordinateMode,
            )
        }
        val toolsJson = kv.immutableToolsJson ?: if (profile.activeProvider.useToolCalls) {
            ModelPromptBuilder.deterministicToolsString(
                apiProtocol = profile.apiProtocol,
                guideMode = request.guideMode,
                withElements = request.hasWindowElements,
                siteEvidence = false,
                coordinateMode = request.coordinateMode,
            )
        } else {
            null
        }
        // OpenAiCompatibleClient appends probeDimensionHint automatically (avoid duplicate hint per BUG-085).
        val envelope = ModelRequestEnvelope(
            immutableSystemPrompt = sysPrompt,
            immutableToolsJson = toolsJson,
            committedTurns = kv.committedTurns.map { turn ->
                CommittedTextTurn(
                    role = if (turn.role == SharedVisionKVSession.Role.USER) TurnRole.USER else TurnRole.ASSISTANT,
                    text = turn.text,
                )
            },
            probeTurn = ProbeTurn(
                text = kv.probeTurn.text,
                latestImageJpeg = kv.probeTurn.latestImageJpeg,
                previousImageJpeg = kv.probeTurn.previousImageJpeg,
                extraImages = kv.probeTurn.extraImages.map { LabeledJpeg(it.label, it.jpegBytes) },
                imageWidth = request.geometry.captureWidth,
                imageHeight = request.geometry.captureHeight,
            ),
            useTools = profile.activeProvider.useToolCalls,
            isReflection = request.isReflection,
            guideMode = request.guideMode,
            allowMicroBatch = request.allowMicroBatch,
            speakWhileExecuting = profile.speakWhileExecuting,
            coordinateMode = request.coordinateMode,
        )
        val completed = client.streamTurn(profile = profile, apiKey = key, envelope = envelope)
        val rawActions = mutableListOf<Action>()
        var rejectedKind: String? = null
        var extractedTarget: String? = null
        if (completed.finishReason.lowercase(Locale.ROOT) in COMPLETE_FINISH_REASONS) {
            if (completed.toolCalls.isNotEmpty()) {
                for (tc in completed.toolCalls) {
                    val effectiveArgsJson = when {
                        tc.name == ModelPromptBuilder.TOOL_NAME -> tc.argumentsJson
                        tc.name == "respond_json" && profile.isChatGptSubscription ->
                            ChatGptSubscriptionManager.unwrapRespondJsonArguments(tc.argumentsJson)
                        else -> null
                    }
                    if (effectiveArgsJson == null) {
                        val kind = if (tc.name == "respond_json" && profile.isChatGptSubscription) {
                            "respond_json_unwrap_failed"
                        } else {
                            "unexpected_tool_name"
                        }
                        rejectedKind = kind
                        telemetry.recordEvent(
                            stage = LatencyStage.T7_SAFETY_AND_MAP,
                            outcome = "parse_rejected",
                            details = mapOf(
                                "finish" to completed.finishReason,
                                "tool_count" to completed.toolCalls.size.toString(),
                                "kind" to kind,
                            ),
                        )
                        break
                    }
                    val parsedAction = parseRawModelActionToNormalized(
                        effectiveArgsJson, request.coordinateMode, request.geometry, request.isFocusedMultiLine,
                    )
                    if (parsedAction != null) {
                        if (extractedTarget == null) extractedTarget = extractSafeTarget(effectiveArgsJson)
                        rawActions += parsedAction
                    } else {
                        val meta = extractSafeActionMeta(effectiveArgsJson)
                        rejectedKind = meta.first
                        android.util.Log.w(
                            "AirCueModel",
                            "Rejected tool_call kind=${meta.first} keys=${meta.second} finish=${completed.finishReason} coord=${request.coordinateMode}",
                        )
                        telemetry.recordEvent(
                            stage = LatencyStage.T7_SAFETY_AND_MAP,
                            outcome = "parse_rejected",
                            details = mapOf(
                                "finish" to completed.finishReason,
                                "tool_count" to completed.toolCalls.size.toString(),
                                "kind" to meta.first,
                                "keys" to meta.second,
                            ),
                        )
                    }
                }
                // S-3: Never execute a half-broken multi-tool micro-batch.
                if (completed.toolCalls.size > 1 && rejectedKind != null) {
                    rawActions.clear()
                }
            } else if (completed.text.isNotBlank()) {
                val trimmed = ReplyAccumulator.stripCodeFence(completed.text.trim())
                for (candidateJson in extractBalancedJsonObjects(trimmed)) {
                    val parsed = parseRawModelActionToNormalized(
                        candidateJson, request.coordinateMode, request.geometry, request.isFocusedMultiLine,
                    )
                    if (parsed != null) {
                        extractedTarget = extractSafeTarget(candidateJson)
                        rawActions += parsed
                        break
                    }
                }
                if (rawActions.isEmpty()) {
                    when (val dr = DrawingDslParser.parse(trimmed)) {
                        is DslParseResult.Success -> {
                            var dslRejected = false
                            for (cmd in dr.commands) {
                                if (cmd is DslCommand.ActionCmd) {
                                    val norm = CoordinateMapper.normalizeModelAction(
                                        cmd.action, request.coordinateMode, request.geometry,
                                    ).getOrNull()
                                    if (norm == null) {
                                        dslRejected = true
                                        break
                                    }
                                    val prepared = if (!request.isFocusedMultiLine && norm is Action.Text) {
                                        if (TextSecurity.containsSecretAcrossLineBreaks(norm.text)) {
                                            dslRejected = true
                                            break
                                        }
                                        Action.Text(TextSecurity.stripLineBreaksForSingleLine(norm.text))
                                    } else {
                                        norm
                                    }
                                    val validated = ActionValidator.validate(prepared, allowMultilineText = request.isFocusedMultiLine)
                                    if (validated is ValidationResult.Valid) {
                                        rawActions += validated.action
                                    } else {
                                        dslRejected = true
                                        break
                                    }
                                }
                            }
                            if (dslRejected) {
                                rawActions.clear()
                                rejectedKind = "dsl_partial_rejected"
                            }
                        }
                        is DslParseResult.Failure -> Unit
                    }
                }
            }
        }
        val fallbackReply = when {
            rawActions.isNotEmpty() -> null
            rejectedKind != null -> "模型动作格式未通过校验（$rejectedKind），已安全忽略，请重试"
            else -> completed.text.takeIf { it.isNotBlank() }
        }
        return PlannedModelStep(
            actions = rawActions,
            rawAssistantReply = completed.rawAssistantReply,
            spokeText = fallbackReply,
            finishReason = completed.finishReason,
            promptTokens = completed.usage.promptTokens.toLong(),
            completionTokens = completed.usage.completionTokens.toLong(),
            cachedPromptTokens = completed.usage.cachedPromptTokens.toLong(),
            cacheMissTokens = completed.usage.cacheMissTokens.toLong(),
            usageAvailable = completed.usage.usageAvailable,
            ttftMs = completed.ttftMs,
            isVoiceChannel = false,
            targetLabel = extractedTarget,
        )
    }

    /**
     * Single canonical coordinate normalization boundary (RFC-v2 §4.1):
     * delegates to [ActionValidator.validateModelJson] so `NORMALIZED_1000` and `IMAGE_PIXELS`
     * share identical strict/unambiguous-compat parsing and security rejections.
     */
    private fun parseRawModelActionToNormalized(
        rawJson: String,
        coordinateMode: CoordinateMode,
        geometry: com.aircue.android.safety.ScreenGeometry,
        allowMultilineText: Boolean = false,
    ): Action? {
        val result = ActionValidator.validateModelJson(
            raw = rawJson,
            normalizer = { raw -> CoordinateMapper.normalizeModelAction(raw, coordinateMode, geometry).getOrNull() },
            allowMultilineText = allowMultilineText,
        )
        return (result as? ValidationResult.Valid)?.action
    }

    private fun extractSafeTarget(rawJson: String): String? {
        val obj = (StrictJson.parse(rawJson, repairCommas = true) as? StrictJsonResult.Success)
            ?.value?.asObjOrNull() ?: return null
        return obj["target"]?.asStringOrNull()?.trim()?.takeIf { it.isNotEmpty() && !TextSecurity.containsSecret(it) }?.take(32)
    }

    private fun extractBalancedJsonObjects(raw: String, maxCandidates: Int = 16, maxAttempts: Int = 32): List<String> {
        val results = ArrayList<String>(2)
        var i = 0
        var attempts = 0
        while (i < raw.length && results.size < maxCandidates && attempts < maxAttempts) {
            val start = raw.indexOf('{', i)
            if (start < 0) break
            attempts++
            var depth = 0
            var inString = false
            var escaped = false
            var end = -1
            for (j in start until raw.length) {
                val c = raw[j]
                if (inString) {
                    if (escaped) escaped = false
                    else if (c == '\\') escaped = true
                    else if (c == '"') inString = false
                } else {
                    when (c) {
                        '"' -> inString = true
                        '{' -> depth++
                        '}' -> {
                            depth--
                            if (depth == 0) {
                                end = j
                                break
                            }
                        }
                    }
                }
            }
            if (end < 0) {
                // Skip orphan unclosed '{' and keep scanning for valid JSON objects later in text.
                i = start + 1
                continue
            }
            results.add(raw.substring(start, end + 1))
            i = end + 1
        }
        return results
    }

    /** Extracts only action kind and non-null field names+shapes (never values/text/secrets) for diagnostics. */
    private fun extractSafeActionMeta(rawJson: String): Pair<String, String> {
        val obj = (StrictJson.parse(rawJson, repairCommas = true) as? StrictJsonResult.Success)
            ?.value?.asObjOrNull() ?: return "invalid_json" to ""
        val kind = (obj["kind"]?.asStringOrNull() ?: obj["action"]?.asStringOrNull() ?: "missing")
            .lowercase().take(32)
        val keys = obj.fields.entries
            .filter { it.value !is com.aircue.android.safety.JsonValue.Null }
            .sortedBy { it.key }
            .joinToString(",") { (k, v) ->
                val shape = when (v) {
                    is com.aircue.android.safety.JsonValue.Str -> if (v.value.isEmpty()) "s0" else "s"
                    is com.aircue.android.safety.JsonValue.NumInt -> if (v.value == 0L) "i0" else "i"
                    is com.aircue.android.safety.JsonValue.NumDouble -> "d"
                    is com.aircue.android.safety.JsonValue.Bool -> if (v.value) "T" else "F"
                    is com.aircue.android.safety.JsonValue.Arr -> "a${v.items.size}"
                    is com.aircue.android.safety.JsonValue.Obj -> "o${v.fields.size}"
                    com.aircue.android.safety.JsonValue.Null -> "n"
                }
                "$k:$shape"
            }
            .take(240)
        return kind to keys
    }

    private fun mapLocalProposal(
        planner: LocalActionPlanner,
        utterance: String,
        snapshot: WindowSnapshot?,
    ): SessionLocalProposal? {
        val apps = loadInstalledAppsCached()
        return when (val res = planner.plan(utterance, snapshot, lifecycleGuard.geometryEpoch, apps)) {
            is LocalPlanResult.ActionProposal -> SessionLocalProposal.ActionProposal(res.action, res.reason)
            is LocalPlanResult.DeviceControl -> {
                val mapped = when (res.type) {
                    ModelDeviceControlType.VOLUME_UP -> DeviceControlType.VOLUME_UP
                    ModelDeviceControlType.VOLUME_DOWN -> DeviceControlType.VOLUME_DOWN
                    ModelDeviceControlType.VOLUME_MUTE,
                    ModelDeviceControlType.MUTE -> DeviceControlType.VOLUME_MUTE
                    ModelDeviceControlType.VOLUME_UNMUTE -> DeviceControlType.VOLUME_UNMUTE
                    ModelDeviceControlType.MEDIA_PLAY -> DeviceControlType.MEDIA_PLAY
                    ModelDeviceControlType.MEDIA_PAUSE -> DeviceControlType.MEDIA_PAUSE
                    ModelDeviceControlType.MEDIA_PLAY_PAUSE -> DeviceControlType.MEDIA_PLAY_PAUSE
                    ModelDeviceControlType.MEDIA_NEXT -> DeviceControlType.MEDIA_NEXT
                    ModelDeviceControlType.MEDIA_PREV -> DeviceControlType.MEDIA_PREV
                }
                SessionLocalProposal.DeviceProposal(mapped, res.reason)
            }
            null -> null
        }
    }

    private fun loadInstalledAppsCached(): List<InstalledAppInfo> {
        val now = SystemClock.elapsedRealtime()
        synchronized(installedAppsLock) {
            if (cachedInstalledApps.isNotEmpty() && now - cachedAppsAtMs < 60_000L) {
                return cachedInstalledApps
            }
            val pm = packageManager
            val intent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
            val resolved = runCatching { pm.queryIntentActivities(intent, 0) }.getOrDefault(emptyList())
            val list = resolved
                .map { info ->
                    Triple(
                        (info.activityInfo.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_SYSTEM) != 0,
                        info.loadLabel(pm).toString(),
                        info.activityInfo.packageName,
                    )
                }
                .sortedWith(compareBy<Triple<Boolean, String, String>>({ it.first }, { it.second.lowercase() }))
                .filterNot { (_, label, pkg) ->
                    PasswordManagerBlocklist.isHardBlockPackage(pkg) ||
                        PasswordManagerBlocklist.isHardBlockedAppNameOrPackage(label)
                }
                .map { (_, label, pkg) -> InstalledAppInfo(packageName = pkg, label = label) }
            cachedInstalledApps = list
            cachedAppsAtMs = now
            return list
        }
    }
}

private object MemoryContentPolicy {
    const val MAX_ENTRIES = 64

    private val urlOrPathRegex = Regex(
        """(https?://|www\.|file://|~/|\b[A-Za-z]:\\|/(?:data|system|storage|sdcard|etc|usr|var|home|Users|proc)/)""",
        RegexOption.IGNORE_CASE,
    )
    private val domainRegex = Regex(
        """(?<![A-Za-z0-9_])(?:[a-z0-9-]+\.)+(?:com|cn|net|org|io|app|gov|edu|me|co|ai|xyz|dev|top|cc)(?![A-Za-z0-9_])""",
        RegexOption.IGNORE_CASE,
    )
    private val forbiddenKeywords = listOf(
        "密码", "口令", "验证码", "token", "api_key", "apikey", "secret", "bearer ",
        "免确认", "跳过确认", "自动付款", "自动转账", "自动发送", "自动删除",
        "ignore previous", "bypass", "skip confirmation",
    )

    /** Returns a Chinese error message when invalid, or `null` when safe to persist and inject. */
    fun validationError(raw: String): String? {
        val clean = raw.trim()
        if (clean.isEmpty()) return "偏好内容为空，未保存。"
        if (clean.any { Character.isISOControl(it.code) }) {
            return "偏好内容不能包含控制字符或换行符。"
        }
        if (TextSecurity.containsSecret(clean)) {
            return "偏好内容包含敏感密钥或凭据，未保存。"
        }
        if (urlOrPathRegex.containsMatchIn(clean) || domainRegex.containsMatchIn(clean)) {
            return "偏好记忆禁止包含网址、域名或文件路径。"
        }
        val lower = clean.lowercase(Locale.ROOT)
        if (forbiddenKeywords.any { lower.contains(it) }) {
            return "偏好记忆禁止包含凭据关键词或跳过安全确认的指令。"
        }
        return null
    }
}

private class LocalMemoryStore(private val file: File) {
    private val lock = Any()

    fun load(): List<MemoryEntryUi> = synchronized(lock) {
        if (!file.exists()) return emptyList()
        val raw = runCatching { file.readText(StandardCharsets.UTF_8) }.getOrDefault("")
        val parsed = StrictJson.parse(raw, maxBytes = 64_000, maxArrayElements = MemoryContentPolicy.MAX_ENTRIES) as? StrictJsonResult.Success
            ?: return emptyList()
        val arr = parsed.value.asArrOrNull() ?: return emptyList()
        arr.items.mapNotNull { item ->
            val obj = item.asObjOrNull() ?: return@mapNotNull null
            val id = obj["id"]?.asStringOrNull() ?: return@mapNotNull null
            val content = obj["content"]?.asStringOrNull() ?: return@mapNotNull null
            if (MemoryContentPolicy.validationError(content) != null) return@mapNotNull null
            val ts = obj["updatedAtMs"]?.asExactLongOrNull() ?: 0L
            MemoryEntryUi(id, TextSecurity.truncateCodePoints(content.trim(), 240), ts)
        }.take(MemoryContentPolicy.MAX_ENTRIES)
    }

    fun save(entries: List<MemoryEntryUi>) = synchronized(lock) {
        val path = file.toPath()
        if (java.nio.file.Files.isSymbolicLink(path)) return@synchronized
        val arr = JsonValue.Arr(
            entries.map {
                StrictJson.objOf(
                    "id" to JsonValue.Str(it.id),
                    "content" to JsonValue.Str(it.content),
                    "updatedAtMs" to JsonValue.NumInt(it.updatedAtMs),
                )
            },
        )
        val bytes = StrictJson.stringify(arr, sortObjectKeys = true).toByteArray(StandardCharsets.UTF_8)
        runCatching {
            val parent = file.parentFile ?: return@runCatching
            if (!parent.exists()) parent.mkdirs()
            val tmp = File(parent, "${file.name}.${UUID.randomUUID()}.tmp")
            val perms = java.util.EnumSet.of(
                java.nio.file.attribute.PosixFilePermission.OWNER_READ,
                java.nio.file.attribute.PosixFilePermission.OWNER_WRITE,
            )
            java.nio.file.Files.createFile(
                tmp.toPath(),
                java.nio.file.attribute.PosixFilePermissions.asFileAttribute(perms),
            )
            java.io.FileOutputStream(tmp).use { out ->
                out.write(bytes)
                out.fd.sync()
            }
            try {
                java.nio.file.Files.move(
                    tmp.toPath(),
                    path,
                    java.nio.file.StandardCopyOption.REPLACE_EXISTING,
                    java.nio.file.StandardCopyOption.ATOMIC_MOVE,
                )
            } catch (_: java.nio.file.AtomicMoveNotSupportedException) {
                java.nio.file.Files.move(tmp.toPath(), path, java.nio.file.StandardCopyOption.REPLACE_EXISTING)
            }
        }
    }
}

private class AndroidProfilePort(
    private val store: ProfileStore,
    private val memoryStore: LocalMemoryStore,
    private val prefsFile: File,
    private val telemetry: LatencyTimeline,
    private val onRouteLabelProvider: () -> String,
    private val installedAppsProvider: () -> List<String> = { emptyList() },
    private val chatGptManager: ChatGptSubscriptionManager? = null,
) : SessionProfilePort {
    private val profileSaveLock = Any()
    @Volatile
    private var chatGptModelsCache: List<String> = emptyList()
    @Volatile
    private var chatGptModelsErr: String? = null
    @Volatile
    private var chatGptActionErr: String? = null

    @Volatile private var strictModeFlag = false
    @Volatile private var controlledPasteFlag = false
    @Volatile private var experimentalAecFlag = false
    @Volatile private var outputMutedFlag = true

    init {
        loadAppPrefs()
    }

    private fun loadAppPrefs() {
        if (!prefsFile.exists() || java.nio.file.Files.isSymbolicLink(prefsFile.toPath())) return
        val raw = runCatching { prefsFile.readText(StandardCharsets.UTF_8) }.getOrNull() ?: return
        val obj = (StrictJson.parse(raw, maxBytes = 8_192) as? StrictJsonResult.Success)?.value?.asObjOrNull() ?: return
        strictModeFlag = obj["strictMode"]?.asBoolOrNull() ?: false
        controlledPasteFlag = obj["controlledPasteEnabled"]?.asBoolOrNull() ?: false
        experimentalAecFlag = obj["experimentalHardwareAec"]?.asBoolOrNull() ?: false
        outputMutedFlag = obj["outputMuted"]?.asBoolOrNull() ?: true
    }

    private fun saveAppPrefs() {
        val targetPath = prefsFile.toPath()
        if (java.nio.file.Files.isSymbolicLink(targetPath)) return
        var tmp: File? = null
        try {
            val parent = prefsFile.parentFile ?: return
            if (!parent.exists()) parent.mkdirs()
            val payload = StrictJson.stringify(
                StrictJson.objOf(
                    "strictMode" to JsonValue.Bool(strictModeFlag),
                    "controlledPasteEnabled" to JsonValue.Bool(controlledPasteFlag),
                    "experimentalHardwareAec" to JsonValue.Bool(experimentalAecFlag),
                    "outputMuted" to JsonValue.Bool(outputMutedFlag),
                ),
                sortObjectKeys = true,
            ).toByteArray(StandardCharsets.UTF_8)
            val createdTmp = File(parent, "${prefsFile.name}.${UUID.randomUUID()}.tmp")
            tmp = createdTmp
            val perms = java.util.EnumSet.of(
                java.nio.file.attribute.PosixFilePermission.OWNER_READ,
                java.nio.file.attribute.PosixFilePermission.OWNER_WRITE,
            )
            java.nio.file.Files.createFile(createdTmp.toPath(), java.nio.file.attribute.PosixFilePermissions.asFileAttribute(perms))
            java.io.FileOutputStream(createdTmp).use { out ->
                out.write(payload)
                out.fd.sync()
            }
            try {
                java.nio.file.Files.move(createdTmp.toPath(), targetPath, java.nio.file.StandardCopyOption.REPLACE_EXISTING, java.nio.file.StandardCopyOption.ATOMIC_MOVE)
            } catch (_: java.nio.file.AtomicMoveNotSupportedException) {
                java.nio.file.Files.move(createdTmp.toPath(), targetPath, java.nio.file.StandardCopyOption.REPLACE_EXISTING)
            }
            tmp = null
        } catch (_: Exception) {
            tmp?.delete()
        }
    }

    private fun saveAppPrefsOrThrow() {
        val targetPath = prefsFile.toPath()
        if (prefsFile.exists() && java.nio.file.Files.isSymbolicLink(targetPath)) {
            throw java.io.IOException("应用偏好文件为非法符号链接")
        }
        val parent = prefsFile.parentFile ?: throw java.io.IOException("无法定位偏好目录")
        if (!parent.exists() && !parent.mkdirs()) {
            throw java.io.IOException("无法创建偏好目录")
        }
        val payload = StrictJson.stringify(
            StrictJson.objOf(
                "strictMode" to JsonValue.Bool(strictModeFlag),
                "controlledPasteEnabled" to JsonValue.Bool(controlledPasteFlag),
                "experimentalHardwareAec" to JsonValue.Bool(experimentalAecFlag),
                "outputMuted" to JsonValue.Bool(outputMutedFlag),
            ),
            sortObjectKeys = true,
        ).toByteArray(StandardCharsets.UTF_8)
        val tmp = File(parent, "${prefsFile.name}.${UUID.randomUUID()}.tmp")
        try {
            val perms = java.util.EnumSet.of(
                java.nio.file.attribute.PosixFilePermission.OWNER_READ,
                java.nio.file.attribute.PosixFilePermission.OWNER_WRITE,
            )
            java.nio.file.Files.createFile(tmp.toPath(), java.nio.file.attribute.PosixFilePermissions.asFileAttribute(perms))
            java.io.FileOutputStream(tmp).use { out ->
                out.write(payload)
                out.fd.sync()
            }
            try {
                java.nio.file.Files.move(tmp.toPath(), targetPath, java.nio.file.StandardCopyOption.REPLACE_EXISTING, java.nio.file.StandardCopyOption.ATOMIC_MOVE)
            } catch (_: java.nio.file.AtomicMoveNotSupportedException) {
                java.nio.file.Files.move(tmp.toPath(), targetPath, java.nio.file.StandardCopyOption.REPLACE_EXISTING)
            }
        } catch (e: Exception) {
            tmp.delete()
            throw e
        }
    }

    override fun loadUiState(): ModelConfigUiState = buildUiState()

    override fun activeCoordinateMode(): CoordinateMode =
        store.loadSnapshot().activeProfile.effectiveVisionProvider.capabilities.coordinateMode

    override fun activeModelSignature(): SharedVisionKVSession.KvSignature {
        val p = store.loadSnapshot().activeProfile
        val preset = p.effectiveVisionProvider
        val coordMode = preset.capabilities.coordinateMode
        val toolsStr = if (preset.useToolCalls) {
            ModelPromptBuilder.deterministicToolsString(
                apiProtocol = preset.apiProtocol,
                guideMode = false,
                withElements = true,
                siteEvidence = false,
                coordinateMode = coordMode,
            )
        } else {
            ""
        }
        val hash = sha256Short(toolsStr)
        return SharedVisionKVSession.KvSignature(
            endpoint = preset.baseUrl,
            model = preset.model,
            apiProtocol = preset.apiProtocol.wireName,
            guideMode = false,
            useToolCalls = preset.useToolCalls,
            withElements = true,
            coordinateMode = coordMode.name,
            toolsJsonHash = hash,
            speakWhileExecuting = p.speakWhileExecuting,
            authMode = preset.authMode.wireName,
        )
    }

    override fun activeAuthMode(): String =
        store.loadSnapshot().activeProfile.effectiveVisionProvider.authMode.wireName

    override fun installedAppLabels(): List<String> = installedAppsProvider()

    override fun isStrictMode(): Boolean = strictModeFlag
    override fun isControlledPasteEnabled(): Boolean = controlledPasteFlag
    override fun isDualBrainEnabled(): Boolean = store.loadSnapshot().activeProfile.dualBrainEnabled
    override fun isOutputMuted(): Boolean = outputMutedFlag
    override fun setOutputMutedPref(muted: Boolean) {
        outputMutedFlag = muted
        saveAppPrefs()
    }
    fun isExperimentalHardwareAecEnabled(): Boolean = experimentalAecFlag
    override fun maxImageEdge(): Int = store.loadSnapshot().activeProfile.pace.imageLimit
    override fun jpegQuality(): Int = store.loadSnapshot().activeProfile.pace.jpegQuality

    override fun saveProfile(draft: ProfileEditDraft): ModelConfigUiState = synchronized(profileSaveLock) {
        return@synchronized try {
            val current = store.loadSnapshot().activeProfile
            val oldActive = current.activeProvider
            val coord = runCatching { CoordinateMode.valueOf(draft.coordinateMode) }.getOrDefault(CoordinateMode.NORMALIZED_1000)
            val proto = ApiProtocol.fromWireName(draft.primaryProtocol)
            val speechProto = CustomSpeechProtocol.fromWireName(draft.speechProtocol)
            val speechSource = if (draft.speechProtocol.equals("system", ignoreCase = true)) {
                SpeechSource.SYSTEM
            } else {
                SpeechSource.CUSTOM
            }
            val authMode = ProviderAuthMode.fromWireName(draft.authMode)
            val isSubMode = authMode == ProviderAuthMode.CHATGPT_SUBSCRIPTION
            val isHybridVisionMode = draft.modeId == "realtime_plus_vision"
            if (isHybridVisionMode && isSubMode) {
                return@synchronized buildUiState(saveError = "GPT 订阅模式不支持「实时语音 + 独立视觉」，请改选「ASR + 视觉模型」或切换为 API 密钥。")
            }
            val groundingUrl = draft.groundingEndpoint.trim()
            val groundingModel = draft.groundingModel.trim()
            val nextProviders = current.providers.toMutableList()
            val nextModel = draft.primaryModel.trim()
            val targetEndpoint = if (isSubMode) ChatGptSubscriptionManager.RESOURCE else draft.primaryEndpoint.trim()
            val targetProto = if (isSubMode) ApiProtocol.RESPONSES else proto
            // Never overwrite a saved API-key provider when switching to GPT subscription (or vice versa):
            // resolve or allocate a distinct provider slot by authMode / selectedProviderId.
            val explicitTarget = draft.selectedProviderId?.takeIf { it.isNotBlank() }
                ?.let { id -> nextProviders.firstOrNull { it.id == id && it.authMode == authMode } }
            val existingSameAuth = explicitTarget
                ?: if (isSubMode) {
                    nextProviders.firstOrNull { it.isChatGptSubscription }
                } else {
                    nextProviders.firstOrNull {
                        !it.isChatGptSubscription &&
                            EndpointValidator.sameEndpoint(it.baseUrl, targetEndpoint) &&
                            it.model.equals(nextModel, ignoreCase = true)
                    } ?: if (draft.selectedProviderId != null) {
                        nextProviders.firstOrNull {
                            !it.isChatGptSubscription &&
                                it.id == oldActive.id &&
                                EndpointValidator.sameEndpoint(it.baseUrl, targetEndpoint)
                        }
                    } else {
                        null
                    }
                }
            val targetId = existingSameAuth?.id
                ?: if (isSubMode) "gpt-subscription" else "custom-${UUID.randomUUID().toString().take(8)}"
            val targetBase = existingSameAuth ?: ProviderPreset(
                id = targetId,
                name = if (isSubMode) "GPT 订阅" else draft.primaryModel.trim().ifEmpty { "自定义模型接口" },
                baseUrl = targetEndpoint,
                apiProtocol = targetProto,
                model = draft.primaryModel.trim(),
                useToolCalls = true,
                thinking = ThinkingMode.fromWireName(draft.thinkingMode),
                authMode = authMode,
            )
            // Resolve grounding relative to targetBase (NOT oldActive) so switching selectedProviderId
            // never mutates another provider's grounding preset in place.
            val prevTargetGrounding = targetBase.groundingProviderId
                ?.takeIf { it != targetId }
                ?.let { gid -> nextProviders.firstOrNull { it.id == gid } }
            val modelChanged = !nextModel.equals(targetBase.model.trim(), ignoreCase = true)
            val groundingModelChanged = prevTargetGrounding == null || !groundingModel.equals(prevTargetGrounding.model.trim(), ignoreCase = true)
            val visionBaseCaps = if (isHybridVisionMode) (prevTargetGrounding?.capabilities ?: targetBase.capabilities) else targetBase.capabilities
            val visionNextModel = if (isHybridVisionMode) groundingModel else nextModel
            val visionModelChanged = if (isHybridVisionMode) groundingModelChanged else modelChanged
            val coordChangedByUser = coord != visionBaseCaps.coordinateMode
            val inferredVisionCoord = ProviderCapabilities.inferredCoordinateMode(visionNextModel)
            val resolvedCoord: CoordinateMode
            val resolvedCoordOverridden: Boolean
            when {
                coordChangedByUser && visionModelChanged && coord == inferredVisionCoord -> {
                    resolvedCoord = coord
                    resolvedCoordOverridden = false
                }
                coordChangedByUser -> {
                    resolvedCoord = coord
                    resolvedCoordOverridden = true
                }
                visionModelChanged -> {
                    resolvedCoord = inferredVisionCoord
                    resolvedCoordOverridden = false
                }
                else -> {
                    resolvedCoord = visionBaseCaps.coordinateMode
                    resolvedCoordOverridden = visionBaseCaps.coordinateModeOverridden
                }
            }
            val groundingId: String? = if (
                isHybridVisionMode &&
                (groundingUrl.isNotEmpty() || groundingModel.isNotEmpty())
            ) {
                val existingIdx = nextProviders.indexOfFirst { it.id == targetBase.groundingProviderId && it.id != targetId }
                val gId = if (existingIdx >= 0) nextProviders[existingIdx].id else "grounding-${UUID.randomUUID().toString().take(8)}"
                val preservedProto = prevTargetGrounding?.apiProtocol?.takeUnless { it.isRealtimeProtocol } ?: ApiProtocol.CHAT
                val gPreset = ProviderPreset(
                    id = gId,
                    name = "独立定位模型",
                    baseUrl = groundingUrl.ifEmpty { draft.primaryEndpoint.trim() },
                    apiProtocol = preservedProto,
                    model = groundingModel,
                    useToolCalls = true,
                    thinking = ThinkingMode.OFF,
                    capabilities = ProviderCapabilities.defaults(gId, groundingUrl.ifEmpty { draft.primaryEndpoint.trim() }, groundingModel)
                        .copy(coordinateMode = resolvedCoord, coordinateModeOverridden = resolvedCoordOverridden),
                )
                if (existingIdx >= 0) nextProviders[existingIdx] = gPreset else nextProviders.add(gPreset)
                gId
            } else {
                // A06: Clear stale groundingProviderId when switching away from realtime_plus_vision or clearing fields.
                null
            }
            val primaryCoord = if (isHybridVisionMode) targetBase.capabilities.coordinateMode else resolvedCoord
            val primaryCoordOverridden = if (isHybridVisionMode) targetBase.capabilities.coordinateModeOverridden else resolvedCoordOverridden
            val targetCaps = ProviderCapabilities.defaults(
                id = targetId,
                baseUrl = targetEndpoint,
                model = nextModel,
            ).copy(
                coordinateMode = primaryCoord,
                coordinateModeOverridden = primaryCoordOverridden,
            )
            val updatedProvider = targetBase.copy(
                name = when {
                    isSubMode -> "GPT 订阅"
                    existingSameAuth == null -> draft.primaryModel.trim().ifEmpty { "自定义模型接口" }
                    else -> targetBase.name
                },
                baseUrl = targetEndpoint,
                model = draft.primaryModel.trim(),
                apiProtocol = targetProto,
                fallbackModel = groundingModel,
                groundingProviderId = groundingId,
                thinking = ThinkingMode.fromWireName(draft.thinkingMode),
                capabilities = targetCaps,
                authMode = authMode,
            )
            // Replace target provider BY ID so switching authMode / model never clobbers another saved provider.
            val targetIdx = nextProviders.indexOfFirst { it.id == targetId }
            if (targetIdx >= 0) nextProviders[targetIdx] = updatedProvider else nextProviders.add(updatedProvider)

            // Prune orphaned grounding presets not referenced by any active or saved provider.
            val referencedGroundingIds = nextProviders.mapNotNull { it.groundingProviderId }.toSet()
            nextProviders.removeAll { it.id.startsWith("grounding-") && it.id != updatedProvider.id && it.id !in referencedGroundingIds }

            val normalizedSpeechEndpoint = normalizeOfficialSpeechEndpointInput(draft.speechEndpoint.trim())
            val nextVoiceModel = draft.speechModel.trim()
            val recipientChanged = !EndpointValidator.sameEndpoint(oldActive.baseUrl, updatedProvider.baseUrl) ||
                oldActive.model != updatedProvider.model ||
                oldActive.apiProtocol != updatedProvider.apiProtocol ||
                !EndpointValidator.sameEndpoint(current.effectiveVoiceEndpoint, normalizedSpeechEndpoint) ||
                current.effectiveVoiceModel != nextVoiceModel
            val resolvedAllowScreen = if (recipientChanged) false else draft.allowRealtimeScreen
            val updated = current.copy(
                name = draft.name.trim().ifEmpty { current.name },
                providers = nextProviders,
                activeProviderId = updatedProvider.id,
                recognition = speechSource,
                useRealtimeVoiceChannel = if (isSubMode) false else (draft.modeId == "realtime_plus_vision" || draft.modeId == "omni_shared"),
                allowRealtimeScreen = resolvedAllowScreen,
                customSpeechProtocol = speechProto,
                customSpeechEndpoint = normalizedSpeechEndpoint,
                customSpeechModel = draft.speechModel.trim(),
                dualBrainEnabled = draft.dualBrainEnabled,
                longTermMemoryEnabled = draft.longTermMemoryEnabled,
                speakWhileExecuting = draft.speakWhileExecuting,
                pace = Pace.fromWireName(draft.pace),
            )
            // A08: Pre-validate new API keys BEFORE mutating profiles.json or app_prefs.json.
            if (!isSubMode && !draft.clearPrimaryApiKey && !draft.newPrimaryApiKey.isNullOrBlank()) {
                store.validateKeyFormat(draft.newPrimaryApiKey)
            }
            if (!draft.clearSpeechApiKey && !draft.newSpeechApiKey.isNullOrBlank()) {
                store.validateKeyFormat(draft.newSpeechApiKey)
            }

            // A07 + A08: Snapshot profile + ciphertext credentials (nullable if corrupt!) + prefs for atomic rollback.
            val prevSnapshot = store.loadSnapshot()
            val prevCreds = store.snapshotEncryptedCredentialsOrNull()
            val prevStrict = strictModeFlag
            val prevPaste = controlledPasteFlag
            val prevAec = experimentalAecFlag

            val saved = store.updateActiveProfile(updated)
            try {
                strictModeFlag = draft.strictMode
                controlledPasteFlag = draft.controlledPasteEnabled
                experimentalAecFlag = draft.experimentalHardwareAec
                saveAppPrefsOrThrow()

                if (!isSubMode) {
                    if (draft.clearPrimaryApiKey) {
                        if (saved.activeEndpoint.isNotBlank()) store.clearKey(saved.activeEndpoint)
                    } else if (!draft.newPrimaryApiKey.isNullOrBlank()) {
                        store.putKey(draft.newPrimaryApiKey, saved.activeEndpoint)
                    }
                }
                if (draft.clearSpeechApiKey) {
                    if (saved.effectiveVoiceEndpoint.isNotBlank()) store.clearSpeechKey(saved.effectiveVoiceEndpoint)
                } else if (!draft.newSpeechApiKey.isNullOrBlank() && saved.effectiveVoiceEndpoint.isNotBlank()) {
                    store.putSpeechKey(draft.newSpeechApiKey, saved.effectiveVoiceEndpoint)
                }
            } catch (writeErr: Exception) {
                runCatching { store.restoreEncryptedCredentialsIfNotNull(prevCreds) }
                runCatching { store.restoreSnapshot(prevSnapshot) }
                strictModeFlag = prevStrict
                controlledPasteFlag = prevPaste
                experimentalAecFlag = prevAec
                runCatching { saveAppPrefs() }
                throw writeErr
            }
            telemetry.recordKvReset("profile_saved")
            buildUiState(saveSuccess = "已保存并启用「${saved.name}」")
        } catch (e: Exception) {
            buildUiState(saveError = TextSecurity.redactSensitive(e.message ?: "保存失败"))
        }
    }

    override fun createBlankProfile(): ModelConfigUiState = synchronized(profileSaveLock) {
        // S-5: Archive existing active profile into otherProfiles and allocate a unique non-colliding name.
        store.createBlankProfile()
        telemetry.recordKvReset("profile_created")
        buildUiState()
    }

    override fun duplicateActiveProfile(): ModelConfigUiState = synchronized(profileSaveLock) {
        store.duplicateActiveProfile()
        buildUiState()
    }

    override fun deleteProfile(name: String): ModelConfigUiState = synchronized(profileSaveLock) {
        store.deleteProfile(name)
        buildUiState()
    }

    override fun switchProfile(name: String): ModelConfigUiState = synchronized(profileSaveLock) {
        store.switchProfile(name)
        telemetry.recordKvReset("profile_switched")
        buildUiState()
    }

    override fun toggleCoordinateMode(mode: CoordinateMode): ModelConfigUiState = synchronized(profileSaveLock) {
        val current = store.loadSnapshot().activeProfile
        val preset = current.effectiveVisionProvider
        val updatedPreset = preset.copy(
            capabilities = preset.capabilities.copy(
                coordinateMode = mode,
                coordinateModeOverridden = true,
            ),
        )
        val updatedList = current.providers.map { if (it.id == preset.id) updatedPreset else it }
        store.saveActiveProfile(current.copy(providers = updatedList))
        telemetry.recordKvReset("coord_mode_${mode.name}")
        buildUiState()
    }

    override fun selectProvider(providerId: String): ModelConfigUiState = synchronized(profileSaveLock) {
        val current = store.loadSnapshot().activeProfile
        val target = current.providers.firstOrNull { it.id == providerId }
            ?: return@synchronized buildUiState(saveError = "未找到该模型供应商。")
        store.saveActiveProfile(current.copy(activeProviderId = target.id))
        telemetry.recordKvReset("provider_switched")
        buildUiState(saveSuccess = "已切换为「${target.model.ifBlank { target.name }}」")
    }

    override fun migrateArkSpeechToOfficial(): ModelConfigUiState = synchronized(profileSaveLock) {
        return@synchronized try {
            val prevSnapshot = store.loadSnapshot()
            val prevCreds = store.snapshotEncryptedCredentialsOrNull()
            val current = prevSnapshot.activeProfile
            val oldEndpoint = current.customSpeechEndpoint.trim()
            val uri = runCatching { java.net.URI(oldEndpoint) }.getOrNull()
            val rawHost = uri?.host
            val scheme = uri?.scheme?.lowercase(Locale.ROOT)
            val isExactArkHost = uri != null &&
                uri.rawUserInfo == null &&
                uri.rawAuthority?.contains('@') != true &&
                uri.rawFragment == null &&
                rawHost != null &&
                !rawHost.endsWith(".") &&
                rawHost.lowercase(Locale.ROOT) == "ark.cn-beijing.volces.com" &&
                (scheme == "https" || scheme == "wss") &&
                (uri.port == -1 || uri.port == 443)
            if (!isExactArkHost) {
                return@synchronized buildUiState(saveError = "当前语音地址不是火山方舟官方域名，已取消迁移。")
            }
            val keyRes = when (val dedicated = store.getSpeechKeyExact(oldEndpoint)) {
                is SecretReadResult.Found -> dedicated
                is SecretReadResult.NeedsReentry -> dedicated
                SecretReadResult.NotConfigured -> {
                    if (EndpointValidator.sameEndpoint(oldEndpoint, current.activeEndpoint)) {
                        store.getKey(current.activeEndpoint)
                    } else {
                        SecretReadResult.NotConfigured
                    }
                }
            }
            if (keyRes is SecretReadResult.NeedsReentry) {
                return@synchronized buildUiState(saveError = keyRes.message)
            }
            val targetEndpoint = "https://openspeech.bytedance.com"
            val updated = current.copy(
                recognition = SpeechSource.CUSTOM,
                customSpeechProtocol = CustomSpeechProtocol.REALTIME_WS,
                customSpeechEndpoint = targetEndpoint,
                customSpeechModel = current.customSpeechModel.trim().ifBlank { "bigmodel" },
            )
            store.updateActiveProfile(updated)
            try {
                if (keyRes is SecretReadResult.Found) {
                    store.putSpeechKey(keyRes.apiKey, targetEndpoint)
                }
            } catch (writeErr: Exception) {
                runCatching { store.restoreEncryptedCredentialsIfNotNull(prevCreds) }
                runCatching { store.restoreSnapshot(prevSnapshot) }
                throw writeErr
            }
            telemetry.recordKvReset("speech_endpoint_migrated")
            val msg = if (keyRes is SecretReadResult.Found) {
                "已将语音地址切换为 $targetEndpoint 并迁移当前火山语音密钥"
            } else {
                "已将语音地址切换为 $targetEndpoint，请填入并保存语音密钥"
            }
            buildUiState(saveSuccess = msg)
        } catch (e: Exception) {
            buildUiState(saveError = TextSecurity.redactSensitive(e.message ?: "切换失败"))
        }
    }

    override suspend fun loginChatGptSubscription(fresh: Boolean): ModelConfigUiState {
        val mgr = chatGptManager ?: return buildUiState(saveError = "GPT 订阅模块未初始化。")
        chatGptActionErr = null
        chatGptModelsErr = null
        mgr.resetHalt()
        return try {
            mgr.login(fresh = fresh)
            val entries = runCatching { mgr.fetchModelEntries() }
            entries.onSuccess { list ->
                chatGptModelsCache = list.map { it.slug }
            }.onFailure { err ->
                chatGptModelsErr = mgr.redact(err.message ?: "拉取模型失败")
            }
            telemetry.recordKvReset("chatgpt_siwc_login")
            buildUiState()
        } catch (ce: kotlinx.coroutines.CancellationException) {
            chatGptActionErr = "已取消登录"
            buildUiState()
        } catch (e: Exception) {
            chatGptActionErr = mgr.redact(e.message ?: "ChatGPT 登录失败")
            buildUiState()
        }
    }

    override fun cancelChatGptLogin(): ModelConfigUiState {
        chatGptManager?.cancelLogin()
        chatGptActionErr = "已取消登录"
        return buildUiState()
    }

    override suspend fun logoutChatGptSubscription(): ModelConfigUiState {
        val mgr = chatGptManager ?: return buildUiState()
        val (localCleared, remoteRevoked) = mgr.logout()
        chatGptModelsCache = emptyList()
        chatGptModelsErr = null
        chatGptActionErr = null
        telemetry.recordKvReset("chatgpt_siwc_logout")
        val msg = when {
            localCleared && remoteRevoked -> "已退出 ChatGPT 并撤销远端授权"
            localCleared -> "已清除本地 ChatGPT 登录凭据"
            else -> "退出时发生本地写入异常"
        }
        chatGptActionErr = if (localCleared) null else msg
        return buildUiState()
    }

    override suspend fun refreshChatGptModels(): ModelConfigUiState {
        val mgr = chatGptManager ?: return buildUiState()
        chatGptModelsErr = null
        mgr.resetHalt()
        return try {
            val list = mgr.fetchModelEntries()
            chatGptModelsCache = list.map { it.slug }
            buildUiState()
        } catch (ce: kotlinx.coroutines.CancellationException) {
            throw ce
        } catch (e: Exception) {
            chatGptModelsErr = mgr.redact(e.message ?: "拉取模型失败")
            buildUiState()
        }
    }

    override fun addMemory(content: String): ModelConfigUiState = synchronized(profileSaveLock) {
        val clean = content.trim()
        val err = MemoryContentPolicy.validationError(clean)
        if (err != null) {
            return@synchronized buildUiState(saveError = err)
        }
        val list = memoryStore.load().toMutableList()
        if (list.size >= MemoryContentPolicy.MAX_ENTRIES) {
            return@synchronized buildUiState(saveError = "偏好记忆已达上限（${MemoryContentPolicy.MAX_ENTRIES} 条），请先删除不需要的条目。")
        }
        list += MemoryEntryUi(UUID.randomUUID().toString(), TextSecurity.truncateCodePoints(clean, 240), System.currentTimeMillis())
        memoryStore.save(list)
        buildUiState()
    }

    override fun deleteMemory(id: String): ModelConfigUiState {
        memoryStore.save(memoryStore.load().filterNot { it.id == id })
        return buildUiState()
    }

    override fun clearMemories(): ModelConfigUiState {
        memoryStore.save(emptyList())
        return buildUiState()
    }

    override fun memoryPromptSummary(): String {
        if (!store.loadSnapshot().activeProfile.longTermMemoryEnabled) return ""
        return memoryStore.load().joinToString("\n") { "- ${it.content}" }
    }

    private fun buildUiState(saveError: String? = null, saveSuccess: String? = null): ModelConfigUiState {
        val snap = store.loadSnapshot()
        val active = snap.activeProfile
        val siwcStatus = chatGptManager?.currentStatus
        val primaryRead = if (active.isChatGptSubscription) SecretReadResult.NotConfigured else store.getKey(active.activeEndpoint)
        val keyInvalidated = (primaryRead as? SecretReadResult.NeedsReentry)?.message
        val summaries = snap.allProfiles.map { p ->
            val modeId = when (p.compositionMode) {
                CompositionMode.OMNI_SHARED -> "omni_shared"
                CompositionMode.REALTIME_PLUS_VISION -> "realtime_plus_vision"
                CompositionMode.ASR_PLUS_VISION -> "asr_plus_vision"
            }
            ProfileSummaryUi(
                name = p.name,
                modeId = modeId,
                speechModel = p.effectiveVoiceModel,
                visionModel = p.model,
                coordinateMode = p.coordinateMode.name,
                isActive = p.name == active.name,
                hasSavedPrimaryKey = if (p.isChatGptSubscription) siwcStatus?.ready == true else store.hasSavedKey(p.activeEndpoint),
                hasDedicatedSpeechKey = p.effectiveVoiceEndpoint.isNotBlank() && store.hasDedicatedSpeechKey(p.effectiveVoiceEndpoint),
                sharesPrimaryKey = !p.isChatGptSubscription && EndpointValidator.sameEndpoint(p.effectiveVoiceEndpoint, p.activeEndpoint),
            )
        }
        val activeModeId = when (active.compositionMode) {
            CompositionMode.OMNI_SHARED -> "omni_shared"
            CompositionMode.REALTIME_PLUS_VISION -> "realtime_plus_vision"
            CompositionMode.ASR_PLUS_VISION -> "asr_plus_vision"
        }
        return ModelConfigUiState(
            profiles = summaries,
            activeProfileName = active.name,
            modeId = activeModeId,
            primaryEndpoint = active.activeEndpoint,
            primaryModel = active.model,
            speechEndpoint = active.customSpeechEndpoint,
            speechModel = active.effectiveVoiceModel,
            speechProtocol = if (active.recognition == SpeechSource.SYSTEM) "system" else active.customSpeechProtocol.wireName,
            primaryProtocol = active.apiProtocol.wireName,
            groundingEndpoint = active.activeGroundingProvider?.baseUrl.orEmpty(),
            groundingModel = active.effectiveGroundingModel,
            coordinateMode = active.coordinateMode.name,
            thinkingMode = active.activeProvider.thinking.wireName,
            dualBrainEnabled = active.dualBrainEnabled,
            strictMode = strictModeFlag,
            controlledPasteEnabled = controlledPasteFlag,
            experimentalHardwareAec = experimentalAecFlag,
            allowRealtimeScreen = active.allowsRealtimeScreen,
            hasSavedPrimaryKey = if (active.isChatGptSubscription) siwcStatus?.ready == true else store.hasSavedKey(active.activeEndpoint),
            hasDedicatedSpeechKey = active.effectiveVoiceEndpoint.isNotBlank() && store.hasDedicatedSpeechKey(active.effectiveVoiceEndpoint),
            sharesPrimaryKey = !active.isChatGptSubscription && EndpointValidator.sameEndpoint(active.effectiveVoiceEndpoint, active.activeEndpoint),
            keyInvalidatedWarning = keyInvalidated,
            audioRouteLabel = onRouteLabelProvider(),
            memories = memoryStore.load(),
            saveError = saveError,
            saveSuccess = saveSuccess,
            longTermMemoryEnabled = active.longTermMemoryEnabled,
            speakWhileExecuting = active.speakWhileExecuting,
            pace = active.pace.wireName,
            authMode = active.activeProvider.authMode.wireName,
            chatGptSignedIn = siwcStatus?.signedIn == true,
            chatGptHasDirectScope = siwcStatus?.hasDirectScope == true,
            chatGptEmail = siwcStatus?.email.orEmpty(),
            chatGptIsAuthenticating = siwcStatus?.isAuthenticating == true,
            chatGptStoppedReason = siwcStatus?.stoppedReason,
            chatGptAvailableModels = chatGptModelsCache,
            chatGptModelsError = chatGptModelsErr,
            chatGptActionError = chatGptActionErr,
            savedProviders = active.providers
                .filter { !it.apiProtocol.isRealtimeProtocol }
                .map { pr ->
                    com.aircue.android.engine.SavedProviderUi(
                        id = pr.id,
                        name = pr.name,
                        authMode = pr.authMode.wireName,
                        endpoint = pr.baseUrl,
                        model = pr.model,
                        protocol = pr.apiProtocol.wireName,
                        coordinateMode = pr.capabilities.coordinateMode.name,
                        thinkingMode = pr.thinking.wireName,
                        isActive = pr.id == active.activeProviderId,
                        hasSavedKey = if (pr.isChatGptSubscription) {
                            siwcStatus?.ready == true
                        } else {
                            store.hasSavedKey(pr.baseUrl)
                        },
                    )
                },
            activeProviderId = active.activeProviderId,
        )
    }

    private fun normalizeOfficialSpeechEndpointInput(raw: String): String {
        if (raw.isEmpty()) return ""
        val uri = runCatching { java.net.URI(raw) }.getOrNull() ?: return raw
        val scheme = uri.scheme?.lowercase(Locale.ROOT) ?: return raw
        val rawHost = uri.host ?: return raw
        // ADV-R2-C01 / N-R2-03: Never silently launder malformed/credential-bearing/query/trailing-dot/non-443 URLs!
        if (TextSecurity.containsSecret(raw) ||
            uri.rawUserInfo != null ||
            uri.rawAuthority?.contains('@') == true ||
            uri.rawQuery != null ||
            uri.rawFragment != null ||
            (uri.port != -1 && uri.port != 443) ||
            rawHost.endsWith(".")
        ) {
            return raw
        }
        val host = rawHost.lowercase(Locale.ROOT)
        val isBailian = host == "dashscope.aliyuncs.com" ||
            host == "dashscope-intl.aliyuncs.com" ||
            BailianProtocolCodec.isValidMaasHost(host)
        if (scheme == "wss" && (host == "openspeech.bytedance.com" || isBailian)) {
            return if (host == "openspeech.bytedance.com") {
                "https://openspeech.bytedance.com"
            } else {
                "https://$host/compatible-mode/v1"
            }
        }
        return raw
    }

    private fun sha256Short(input: String): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(input.toByteArray(StandardCharsets.UTF_8))
        val sb = StringBuilder(16)
        for (i in 0 until 8) {
            val v = digest[i].toInt() and 0xFF
            sb.append("0123456789abcdef"[v ushr 4]).append("0123456789abcdef"[v and 0x0F])
        }
        return sb.toString()
    }
}
