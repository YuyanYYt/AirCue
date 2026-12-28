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
import com.aircue.android.model.ProbeTurn
import com.aircue.android.model.ProfileStore
import com.aircue.android.model.ProviderCapabilities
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
import com.aircue.android.voice.AudioCaptureEngine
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
    private val isBusyForVoice = AtomicBoolean(false)
    private val isDictationProtected = AtomicBoolean(false)
    private val voiceStartGen = java.util.concurrent.atomic.AtomicLong(0L)
    private val audioRouteLabelRef = AtomicReference("P2 外放半双工（EchoGate 240ms）")
    private val timelineHolder = AtomicReference<VoiceOnsetTimeline?>(null)
    private val ttsHolder = AtomicReference<EchoAwareTtsManager?>(null)
    private val installedAppsLock = Any()
    private var cachedInstalledApps: List<InstalledAppInfo> = emptyList()
    private var cachedAppsAtMs: Long = 0L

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

        val memoryStore = LocalMemoryStore(File(filesDir, "memories.json"))
        val modelClient = OpenAiCompatibleClient(
            httpClient = AirCueHttpClient.shared,
            // Telemetry (T6 + token usage) is recorded once with full runId/step in AirCueSession.
            telemetry = null,
            nanoClock = nanoClock,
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
        )

        lifecycleGuard = SystemLifecycleGuard(
            context = this,
            onHardPrivacyTrigger = { reason ->
                voiceStartGen.incrementAndGet()
                timelineHolder.get()?.purge()
                hardMutedByPrivacy.set(true)
                ttsHolder.get()?.stopSpeaking()
                systemGuard.refreshPermissions()
                if (reason == "screen_off") {
                    ProjectionForegroundService.stop(this)
                }
            },
            onPrivacyPolicyChanged = { policy, _, _, _, _ ->
                if (policy != RiskPolicy.HARD_BLOCK) {
                    hardMutedByPrivacy.set(false)
                }
                systemGuard.refreshPermissions()
            },
            onGeometryChanged = { _, _ ->
                if (::captureManager.isInitialized) {
                    captureManager.resizeProjectionIfNeeded()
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
                ServiceRuntimeBridge.getAccessibility()?.hasPasswordFocus() == true ->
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

        voiceController = VoiceSessionController(
            captureEngine = captureEngine,
            asrClientFactory = { createAsrClient(profileStore, voiceConfig, mainThreadRunner) },
            ttsManager = ttsManager,
            isBusyOrQueuedProvider = { isBusyForVoice.get() },
            isDictationProtectedProvider = { isDictationProtected.get() },
            onEmergencyStopSync = { phrase, token, onsetNanos ->
                if (::session.isInitialized) {
                    session.handlePartialStopSync(phrase, token, onsetNanos)
                }
            },
            clock = voiceClock,
            sanitizer = SafetyVoiceTextSanitizer,
            telemetry = voiceTelemetry,
            config = voiceConfig,
        )

        val voicePort = object : SessionVoicePort {
            override fun startListening() {
                val myGen = voiceStartGen.incrementAndGet()
                // Ensure VoiceForegroundService finishes startForeground(MICROPHONE) before starting AudioRecord.
                val readySignal = ServiceRuntimeBridge.prepareVoiceServiceStart()
                if (!VoiceForegroundService.start(this@AirCueApplication)) {
                    systemGuard.refreshPermissions()
                    return
                }
                appScope.launch {
                    val ready = ServiceRuntimeBridge.awaitVoiceServiceReady(readySignal, timeoutMs = 1500L)
                    if (ready && voiceStartGen.get() == myGen && !hardMutedByPrivacy.get()) {
                        voiceController.start(useExternalRealtimeConsumer = false)
                    } else if (!ready) {
                        systemGuard.refreshPermissions()
                    }
                }
            }

            override fun stopListening() {
                voiceStartGen.incrementAndGet()
                voiceController.cancel()
                VoiceForegroundService.stop(this@AirCueApplication)
            }

            override fun setHardMuted(muted: Boolean, reason: String) {
                if (muted) {
                    voiceStartGen.incrementAndGet()
                }
                hardMutedByPrivacy.set(muted)
                if (muted) {
                    ttsManager.stopSpeaking()
                }
            }

            override fun speakFeedback(text: String) {
                ttsManager.speak(text)
            }

            override fun stopSpeaking() {
                ttsManager.stopSpeaking()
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

        val localPlanner = SessionLocalPlanner { utterance, snapshot ->
            mapLocalProposal(localActionPlanner, utterance, snapshot)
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
            voiceOnsetTimeline = timelineRef,
            externalScope = appScope,
        )

        // Wire ServiceRuntimeBridge callbacks.
        ServiceRuntimeBridge.onProjectionReady = { projection ->
            captureManager.attachProjection(projection)
            systemGuard.refreshPermissions()
        }
        ServiceRuntimeBridge.onProjectionStopped = {
            captureManager.detachProjection()
            systemGuard.refreshPermissions()
        }
        ServiceRuntimeBridge.onStopRequested = {
            session.onEmergencyStop()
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
        }

        // Observe service health & voice events cleanly.
        appScope.launch {
            ServiceRuntimeBridge.accessibilityConnected.collectLatest { connected ->
                systemGuard.refreshPermissions()
                if (connected) {
                    val a11y = ServiceRuntimeBridge.getAccessibility()
                    if (a11y != null) {
                        a11y.uiChangeCount.collectLatest { count ->
                            systemGuard.syncUiChangeCount(count)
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
                isBusyForVoice.set(
                    st.sessionPhase in setOf(
                        com.aircue.android.engine.SessionPhase.THINKING,
                        com.aircue.android.engine.SessionPhase.EXECUTING,
                        com.aircue.android.engine.SessionPhase.REFLECTING,
                    ),
                )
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
                    is VoiceEvent.LivePartial -> session.onVoicePartial(event.tail)
                    is VoiceEvent.SpeechActivity -> session.onVoiceSpeechActivity(event.active, event.onsetNanos)
                    is VoiceEvent.FinalClause -> session.submitUtterance(
                        rawUtterance = event.text,
                        onsetNanos = event.onsetNanos,
                        endNanos = event.endNanos,
                        isContinuation = event.continuation,
                    )
                    is VoiceEvent.MicPreempted -> session.onMicPreempted(event.exhausted, event.message)
                    is VoiceEvent.ConnectionError -> {
                        if (!event.recoverable) {
                            session.onMicPreempted(true, event.message)
                        }
                    }
                    is VoiceEvent.PartialStop, is VoiceEvent.SilencePrefetch -> Unit
                }
            }
        }

        lifecycleGuard.start()
        systemGuard.refreshPermissions()
    }

    fun attachActivity(activity: MainActivity) {
        activeActivityRef.set(WeakReference(activity))
    }

    fun detachActivity(activity: MainActivity) {
        if (activeActivityRef.get()?.get() === activity) {
            activeActivityRef.set(null)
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
        val endpointHost = runCatching { java.net.URI(endpoint).host?.lowercase().orEmpty() }.getOrDefault("")
        val wantsBailianByModel = voiceModel.equals("qwen-audio-3.1-asr-flash-streaming", ignoreCase = true) ||
            voiceModel.equals("fun-asr-realtime", ignoreCase = true) ||
            endpointHost == "dashscope.aliyuncs.com" ||
            endpointHost.endsWith(".dashscope.aliyuncs.com") ||
            endpointHost.endsWith(".aliyuncs.com")
        val wantsArkSeed = endpointHost == "openspeech.bytedance.com" ||
            endpointHost.endsWith(".bytedance.com") ||
            endpointHost.endsWith(".volcengine.com") ||
            endpointHost.endsWith(".volces.com") ||
            voiceModel.contains("seedasr", ignoreCase = true) ||
            voiceModel.contains("sauc", ignoreCase = true)

        if (endpoint.isBlank()) {
            return AndroidSpeechRecognizerAdapter(
                backend = AndroidPlatformSpeechRecognizerBackend(this),
                mainRunner = mainThreadRunner,
                config = config,
            )
        }
        val keyResult = when (val sp = store.getSpeechKey(endpoint)) {
            is SecretReadResult.Found -> sp
            SecretReadResult.NotConfigured -> {
                // BUG-093: ONLY fall back to the primary API key when the ASR endpoint is the EXACT same host/base!
                if (EndpointValidator.sameEndpoint(endpoint, profile.activeEndpoint)) {
                    store.getKey(profile.activeEndpoint)
                } else {
                    SecretReadResult.NotConfigured
                }
            }
            is SecretReadResult.NeedsReentry -> sp
        }
        val apiKey = when (keyResult) {
            is SecretReadResult.Found -> keyResult.apiKey
            SecretReadResult.NotConfigured -> {
                if (EndpointValidator.isLocalEndpoint(endpoint)) "" else {
                    session.onMicPreempted(false, "未配置语音服务密钥，已临时切换至系统听写")
                    return AndroidSpeechRecognizerAdapter(
                        backend = AndroidPlatformSpeechRecognizerBackend(this),
                        mainRunner = mainThreadRunner,
                        config = config,
                    )
                }
            }
            is SecretReadResult.NeedsReentry -> {
                session.onMicPreempted(false, keyResult.message)
                return AndroidSpeechRecognizerAdapter(
                    backend = AndroidPlatformSpeechRecognizerBackend(this),
                    mainRunner = mainThreadRunner,
                    config = config,
                )
            }
        }
        val wsTransport = OkHttpVoiceWebSocketTransport(AirCueHttpClient.shared)
        return when {
            wantsArkSeed && apiKey.isNotEmpty() ->
                ArkSeedAsrWsClient(
                    apiKey = apiKey,
                    transport = wsTransport,
                    config = config,
                )
            wantsBailianByModel && (profile.customSpeechProtocol == CustomSpeechProtocol.REALTIME_WS || profile.recognition == SpeechSource.SYSTEM) -> {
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
            profile.customSpeechProtocol == CustomSpeechProtocol.REALTIME_WS ->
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
        val key = when (val res = store.getKey(endpoint)) {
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
            coordinateMode = request.coordinateMode,
        )
        val completed = client.streamTurn(profile = profile, apiKey = key, envelope = envelope)
        val rawActions = mutableListOf<Action>()
        var rejectedKind: String? = null
        var extractedTarget: String? = null
        if (completed.finishReason != "length") {
            if (completed.toolCalls.isNotEmpty()) {
                for (tc in completed.toolCalls) {
                    val parsedAction = parseRawModelActionToNormalized(
                        tc.argumentsJson, request.coordinateMode, request.geometry, request.isFocusedMultiLine,
                    )
                    if (parsedAction != null) {
                        if (extractedTarget == null) extractedTarget = extractSafeTarget(tc.argumentsJson)
                        rawActions += parsedAction
                    } else {
                        val meta = extractSafeActionMeta(tc.argumentsJson)
                        rejectedKind = meta.first
                        android.util.Log.w(
                            "AirCueModel",
                            "Rejected tool_call kind=${meta.first} keys=${meta.second} finish=${completed.finishReason} coord=${request.coordinateMode}",
                        )
                        telemetry.record(
                            stage = LatencyStage.T7_SAFETY_AND_MAP,
                            anchor = telemetry.startAnchor(),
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
                            for (cmd in dr.commands) {
                                if (cmd is DslCommand.ActionCmd) {
                                    val norm = CoordinateMapper.normalizeModelAction(
                                        cmd.action, request.coordinateMode, request.geometry,
                                    ).getOrNull() ?: continue
                                    val prepared = if (!request.isFocusedMultiLine && norm is Action.Text) {
                                        if (TextSecurity.containsSecretAcrossLineBreaks(norm.text)) continue
                                        Action.Text(TextSecurity.stripLineBreaksForSingleLine(norm.text))
                                    } else {
                                        norm
                                    }
                                    val validated = ActionValidator.validate(prepared, allowMultilineText = request.isFocusedMultiLine)
                                    if (validated is ValidationResult.Valid) {
                                        rawActions += validated.action
                                    }
                                }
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

    /** Extracts only action kind and sorted field names (never values/text/secrets) for diagnostics. */
    private fun extractSafeActionMeta(rawJson: String): Pair<String, String> {
        val obj = (StrictJson.parse(rawJson, repairCommas = true) as? StrictJsonResult.Success)
            ?.value?.asObjOrNull() ?: return "invalid_json" to ""
        val kind = (obj["kind"]?.asStringOrNull() ?: obj["action"]?.asStringOrNull() ?: "missing")
            .lowercase().take(32)
        val keys = obj.fields.keys.sorted().joinToString(",").take(120)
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
                    ModelDeviceControlType.MUTE -> DeviceControlType.VOLUME_MUTE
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
                .map { (_, label, pkg) -> InstalledAppInfo(packageName = pkg, label = label) }
            cachedInstalledApps = list
            cachedAppsAtMs = now
            return list
        }
    }
}

private class LocalMemoryStore(private val file: File) {
    private val lock = Any()

    fun load(): List<MemoryEntryUi> = synchronized(lock) {
        if (!file.exists()) return emptyList()
        val raw = runCatching { file.readText(StandardCharsets.UTF_8) }.getOrDefault("")
        val parsed = StrictJson.parse(raw, maxBytes = 64_000, maxArrayElements = 64) as? StrictJsonResult.Success
            ?: return emptyList()
        val arr = parsed.value.asArrOrNull() ?: return emptyList()
        arr.items.mapNotNull { item ->
            val obj = item.asObjOrNull() ?: return@mapNotNull null
            val id = obj["id"]?.asStringOrNull() ?: return@mapNotNull null
            val content = obj["content"]?.asStringOrNull() ?: return@mapNotNull null
            val ts = obj["updatedAtMs"]?.asExactLongOrNull() ?: 0L
            MemoryEntryUi(id, content, ts)
        }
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
) : SessionProfilePort {

    @Volatile private var strictModeFlag = false
    @Volatile private var controlledPasteFlag = false
    @Volatile private var experimentalAecFlag = false
    @Volatile private var outputMutedFlag = false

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
        outputMutedFlag = obj["outputMuted"]?.asBoolOrNull() ?: false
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
        )
    }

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

    override fun saveProfile(draft: ProfileEditDraft): ModelConfigUiState {
        return try {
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
            val groundingUrl = draft.groundingEndpoint.trim()
            val groundingModel = draft.groundingModel.trim()
            val nextProviders = current.providers.toMutableList()
            val groundingId: String? = if (groundingUrl.isNotEmpty() || groundingModel.isNotEmpty()) {
                val existingIdx = nextProviders.indexOfFirst { it.id == oldActive.groundingProviderId && it.id != oldActive.id }
                val gId = if (existingIdx >= 0) nextProviders[existingIdx].id else "grounding-${UUID.randomUUID().toString().take(8)}"
                val gPreset = ProviderPreset(
                    id = gId,
                    name = "独立定位模型",
                    baseUrl = groundingUrl.ifEmpty { draft.primaryEndpoint.trim() },
                    apiProtocol = ApiProtocol.CHAT,
                    model = groundingModel,
                    useToolCalls = true,
                    thinking = ThinkingMode.OFF,
                    capabilities = ProviderCapabilities.defaults(gId, groundingUrl.ifEmpty { draft.primaryEndpoint.trim() }, groundingModel)
                        .copy(coordinateMode = coord),
                )
                if (existingIdx >= 0) nextProviders[existingIdx] = gPreset else nextProviders.add(gPreset)
                gId
            } else {
                oldActive.groundingProviderId
            }
            val caps = ProviderCapabilities.defaults(
                id = oldActive.id,
                baseUrl = draft.primaryEndpoint.trim(),
                model = draft.primaryModel.trim(),
            ).copy(coordinateMode = coord)
            val updatedProvider = oldActive.copy(
                baseUrl = draft.primaryEndpoint.trim(),
                model = draft.primaryModel.trim(),
                apiProtocol = proto,
                fallbackModel = groundingModel,
                groundingProviderId = groundingId,
                thinking = ThinkingMode.fromWireName(draft.thinkingMode),
                capabilities = caps,
            )
            // Replace active provider BY ID instead of assuming index 0!
            val activeIdx = nextProviders.indexOfFirst { it.id == oldActive.id }
            if (activeIdx >= 0) nextProviders[activeIdx] = updatedProvider else nextProviders.add(0, updatedProvider)

            val recipientChanged = !EndpointValidator.sameEndpoint(oldActive.baseUrl, updatedProvider.baseUrl) ||
                oldActive.model != updatedProvider.model ||
                oldActive.apiProtocol != updatedProvider.apiProtocol
            val resolvedAllowScreen = if (recipientChanged) false else draft.allowRealtimeScreen

            val updated = current.copy(
                name = draft.name.trim().ifEmpty { current.name },
                providers = nextProviders,
                activeProviderId = updatedProvider.id,
                recognition = speechSource,
                useRealtimeVoiceChannel = draft.modeId == "realtime_plus_vision" || draft.modeId == "omni_shared",
                allowRealtimeScreen = resolvedAllowScreen,
                customSpeechProtocol = speechProto,
                customSpeechEndpoint = draft.speechEndpoint.trim(),
                customSpeechModel = draft.speechModel.trim(),
                dualBrainEnabled = draft.dualBrainEnabled,
            )
            val saved = store.saveNewOrUpdateProfile(updated, setActive = true)
            strictModeFlag = draft.strictMode
            controlledPasteFlag = draft.controlledPasteEnabled
            experimentalAecFlag = draft.experimentalHardwareAec
            saveAppPrefs()

            if (draft.clearPrimaryApiKey) {
                store.clearKey(saved.activeEndpoint)
            } else if (!draft.newPrimaryApiKey.isNullOrBlank()) {
                store.putKey(draft.newPrimaryApiKey, saved.activeEndpoint)
            }
            if (draft.clearSpeechApiKey && saved.effectiveVoiceEndpoint.isNotBlank()) {
                store.clearSpeechKey(saved.effectiveVoiceEndpoint)
            } else if (!draft.newSpeechApiKey.isNullOrBlank() && saved.effectiveVoiceEndpoint.isNotBlank()) {
                store.putSpeechKey(draft.newSpeechApiKey, saved.effectiveVoiceEndpoint)
            }
            telemetry.recordKvReset("profile_saved")
            buildUiState(saveSuccess = "已保存并启用「${saved.name}」")
        } catch (e: Exception) {
            buildUiState(saveError = TextSecurity.redactSensitive(e.message ?: "保存失败"))
        }
    }

    override fun createBlankProfile(): ModelConfigUiState {
        // Use saveActiveProfile (allowIncomplete = true) so empty drafts never throw IllegalArgumentException.
        val snap = store.loadSnapshot()
        val blank = ModelProfile.blank("新方案 ${snap.allProfiles.size + 1}")
        store.saveActiveProfile(blank)
        return buildUiState()
    }

    override fun duplicateActiveProfile(): ModelConfigUiState {
        store.duplicateActiveProfile()
        return buildUiState()
    }

    override fun deleteProfile(name: String): ModelConfigUiState {
        store.deleteProfile(name)
        return buildUiState()
    }

    override fun switchProfile(name: String): ModelConfigUiState {
        store.switchProfile(name)
        telemetry.recordKvReset("profile_switched")
        return buildUiState()
    }

    override fun toggleCoordinateMode(mode: CoordinateMode): ModelConfigUiState {
        val current = store.loadSnapshot().activeProfile
        val preset = current.effectiveVisionProvider
        val updatedPreset = preset.copy(capabilities = preset.capabilities.copy(coordinateMode = mode))
        val updatedList = current.providers.map { if (it.id == preset.id) updatedPreset else it }
        store.saveActiveProfile(current.copy(providers = updatedList))
        telemetry.recordKvReset("coord_mode_${mode.name}")
        return buildUiState()
    }

    override fun addMemory(content: String): ModelConfigUiState {
        val clean = content.trim()
        if (clean.isEmpty() || TextSecurity.containsSecret(clean)) {
            return buildUiState(saveError = "偏好内容为空或包含敏感信息，未保存。")
        }
        val list = memoryStore.load().toMutableList()
        list += MemoryEntryUi(UUID.randomUUID().toString(), TextSecurity.truncateCodePoints(clean, 240), System.currentTimeMillis())
        memoryStore.save(list)
        return buildUiState()
    }

    override fun deleteMemory(id: String): ModelConfigUiState {
        memoryStore.save(memoryStore.load().filterNot { it.id == id })
        return buildUiState()
    }

    override fun clearMemories(): ModelConfigUiState {
        memoryStore.save(emptyList())
        return buildUiState()
    }

    override fun memoryPromptSummary(): String =
        memoryStore.load().joinToString("\n") { "- ${it.content}" }

    private fun buildUiState(saveError: String? = null, saveSuccess: String? = null): ModelConfigUiState {
        val snap = store.loadSnapshot()
        val active = snap.activeProfile
        val primaryRead = store.getKey(active.activeEndpoint)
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
                hasSavedPrimaryKey = store.hasSavedKey(p.activeEndpoint),
                hasDedicatedSpeechKey = p.effectiveVoiceEndpoint.isNotBlank() && store.hasDedicatedSpeechKey(p.effectiveVoiceEndpoint),
                sharesPrimaryKey = EndpointValidator.sameEndpoint(p.effectiveVoiceEndpoint, p.activeEndpoint),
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
            hasSavedPrimaryKey = store.hasSavedKey(active.activeEndpoint),
            hasDedicatedSpeechKey = active.effectiveVoiceEndpoint.isNotBlank() && store.hasDedicatedSpeechKey(active.effectiveVoiceEndpoint),
            sharesPrimaryKey = EndpointValidator.sameEndpoint(active.effectiveVoiceEndpoint, active.activeEndpoint),
            keyInvalidatedWarning = keyInvalidated,
            audioRouteLabel = onRouteLabelProvider(),
            memories = memoryStore.load(),
            saveError = saveError,
            saveSuccess = saveSuccess,
        )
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
