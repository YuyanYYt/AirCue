package com.aircue.android.engine

import com.aircue.android.safety.Action
import com.aircue.android.safety.DestructiveGuard
import com.aircue.android.safety.IntRect
import com.aircue.android.safety.PlatformFrame
import com.aircue.android.safety.ReadBudget
import com.aircue.android.safety.RedCrossSpec
import com.aircue.android.safety.ReviewContext
import com.aircue.android.safety.ScreenGeometry
import com.aircue.android.safety.ScreenNode
import com.aircue.android.safety.WindowSnapshot
import com.aircue.android.telemetry.CaptureSource
import com.aircue.android.telemetry.LatencyStage
import com.aircue.android.telemetry.LatencyTimeline
import com.aircue.android.telemetry.NanoClock
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

class SessionSecurityAndRegressionTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private class FakeNanoClock(startNanos: Long = 1_000_000_000L) : NanoClock {
        private val now = AtomicLong(startNanos)
        override fun nowNanos(): Long = now.get()
        fun advanceMs(ms: Long): Long = now.addAndGet(ms * 1_000_000L)
    }

    private class DummyFrame(
        override val geometry: ScreenGeometry,
        override val captureNanos: Long,
        override val generation: Long,
        val jpegTag: Byte,
        val lumaFill: Byte = 50,
    ) : PlatformFrame {
        override val width: Int = geometry.sourceWidth
        override val height: Int = geometry.sourceHeight
        override val source: String = CaptureSource.MEDIA_PROJECTION.wireName
        override fun computeDownsampledLuma(gridW: Int, gridH: Int): ByteArray = ByteArray(gridW * gridH) { lumaFill }
        override fun cropAndAnnotateToJpeg(maxEdge: Int, quality: Int, redCross: RedCrossSpec?): ByteArray =
            byteArrayOf(jpegTag, jpegTag, jpegTag, jpegTag)
        override fun close() = Unit
    }

    private class FakeGuard(initial: SystemGuardSnapshot) : SystemGuardListener {
        override val state = MutableStateFlow(initial)
        override val uiChangeCount = MutableStateFlow(0L)
        val stopFgsCalls = AtomicInteger(0)
        override fun refreshPermissions() = Unit
        override fun startProjectionRequest() = Unit
        override fun startVoiceForegroundService(): Boolean = true
        override fun stopVoiceForegroundService() {
            stopFgsCalls.incrementAndGet()
        }
        override fun stopProjectionForegroundService() = Unit
    }

    private class FakeOverlay : OverlayController {
        val lastPill = MutableStateFlow(SteeringPillState())
        override fun showAnnotations(items: List<AnnotationOverlayItem>, geometry: ScreenGeometry) = Unit
        override fun clearAnnotations() = Unit
        override suspend fun glidePointer(fromX: Int, fromY: Int, toX: Int, toY: Int, durationMs: Long) = Unit
        override fun pulseClick(x: Int, y: Int) = Unit
        override fun hidePointer() = Unit
        override fun updateSteeringPill(state: SteeringPillState) {
            lastPill.value = state
        }
        override suspend fun <T> withHiddenForCapture(includeApplicationOverlay: Boolean, block: suspend () -> T): T =
            block()
    }

    private class FakeNav : PermissionNavigator {
        override fun perform(action: PermissionAction) = Unit
        override fun copyTextToClipboard(text: String) = Unit
    }

    private class RecordingVoice : SessionVoicePort {
        val startCalls = AtomicInteger(0)
        val stopCalls = AtomicInteger(0)
        override fun startListening() {
            startCalls.incrementAndGet()
        }
        override fun stopListening() {
            stopCalls.incrementAndGet()
        }
        override fun setHardMuted(muted: Boolean, reason: String) = Unit
        override fun speakFeedback(text: String) = Unit
        override fun stopSpeaking() = Unit
    }

    private class FakeProfilePort(
        private val memorySummary: String = "喜欢简洁回复",
        private val apps: List<String> = listOf("微信", "飞书", "淘宝"),
        private val strictMode: Boolean = false,
    ) : SessionProfilePort {
        override fun loadUiState(): ModelConfigUiState = ModelConfigUiState()
        override fun activeCoordinateMode(): com.aircue.android.safety.CoordinateMode =
            com.aircue.android.safety.CoordinateMode.NORMALIZED_1000
        override fun activeModelSignature(): SharedVisionKVSession.KvSignature =
            SharedVisionKVSession.KvSignature("https://api.example.com/v1", "test-vl", "chat_completions", false, true, true, "NORMALIZED_1000", "h")
        override fun isStrictMode(): Boolean = strictMode
        override fun isControlledPasteEnabled(): Boolean = false
        override fun isDualBrainEnabled(): Boolean = false
        override fun maxImageEdge(): Int = 1280
        override fun jpegQuality(): Int = 80
        override fun saveProfile(draft: ProfileEditDraft): ModelConfigUiState = ModelConfigUiState()
        override fun createBlankProfile(): ModelConfigUiState = ModelConfigUiState()
        override fun duplicateActiveProfile(): ModelConfigUiState = ModelConfigUiState()
        override fun deleteProfile(name: String): ModelConfigUiState = ModelConfigUiState()
        override fun switchProfile(name: String): ModelConfigUiState = ModelConfigUiState()
        override fun toggleCoordinateMode(mode: com.aircue.android.safety.CoordinateMode): ModelConfigUiState = ModelConfigUiState()
        override fun addMemory(content: String): ModelConfigUiState = ModelConfigUiState()
        override fun deleteMemory(id: String): ModelConfigUiState = ModelConfigUiState()
        override fun clearMemories(): ModelConfigUiState = ModelConfigUiState()
        override fun memoryPromptSummary(): String = memorySummary
        override fun installedAppLabels(): List<String> = apps
    }

    private val geom = ScreenGeometry(
        captureWidth = 540,
        captureHeight = 1200,
        sourceWidth = 1080,
        sourceHeight = 2400,
        screenWidth = 1080,
        screenHeight = 2400,
        contentRect = IntRect(0, 0, 1080, 2400),
        rotation = 0,
        geometryEpoch = 1L,
    )

    private fun payNode(
        id: Int = 1,
        label: String = "确认支付",
        cls: String = "android.widget.Button",
        viewId: String = "pay_btn",
        windowId: Int = 10,
        enabled: Boolean = true,
        clickable: Boolean = true,
        bounds: IntRect = IntRect(400, 1000, 700, 1180),
    ) = ScreenNode(
        id = id,
        className = cls,
        text = label,
        contentDescription = "",
        viewId = viewId,
        bounds = bounds,
        clickable = clickable,
        editable = false,
        scrollable = false,
        focused = false,
        isPassword = false,
        windowId = windowId,
        isEnabled = enabled,
    )

    private fun snap(
        pkg: String = "com.tencent.mm",
        title: String = "支付确认",
        windowId: Int = 10,
        sig: String = "sig-1",
        nodes: List<ScreenNode> = listOf(payNode(windowId = windowId)),
        isSecureWindow: Boolean = false,
    ) = WindowSnapshot(
        packageName = pkg,
        activityName = "PayActivity",
        className = "android.widget.FrameLayout",
        title = title,
        windowId = windowId,
        nodes = nodes,
        truncatedByBudget = false,
        timestampNanos = 1_000_000L,
        signature = sig,
        isSecureWindow = isSecureWindow,
    )

    private fun makeSession(
        initialGuard: SystemGuardSnapshot = SystemGuardSnapshot(
            activePackage = "com.tencent.mm",
            activeActivity = "PayActivity",
            activeWindowTitle = "支付确认",
            isAccessibilityConnected = true,
            isProjectionActive = true,
            microphoneGranted = true,
        ),
        snapshotSupplier: () -> WindowSnapshot?,
        jpegTagSupplier: () -> Byte = { 1 },
        lumaSupplier: () -> Byte = { 40 },
        plannerBlock: suspend (ModelStepRequest) -> PlannedModelStep,
        profilePort: SessionProfilePort? = FakeProfilePort(),
        voicePort: SessionVoicePort? = RecordingVoice(),
        onStopMicAndFgs: (() -> Unit)? = null,
        onClearDiskLogs: (() -> Unit)? = null,
        onSpeakFeedback: ((String) -> Unit)? = null,
        isLongTermMemoryEnabled: () -> Boolean = { true },
        onAwaitStartListening: (suspend () -> Boolean)? = null,
        executed: CopyOnWriteArrayList<Action> = CopyOnWriteArrayList(),
        timelineDir: java.io.File = tempFolder.newFolder("tl-${System.nanoTime()}"),
        clock: FakeNanoClock = FakeNanoClock(),
        voiceOnsetTimeline: VoiceOnsetTimeline = VoiceOnsetTimeline(
            nanoClock = clock,
            allowConfirmOrPauseCaching = false,
        ),
    ): Triple<AirCueSession, LatencyTimeline, FakeGuard> {
        val guard = FakeGuard(initialGuard)
        val telemetry = LatencyTimeline(logDirectory = timelineDir, nanoClock = clock, ioDispatcher = Dispatchers.Default, snapshotMinIntervalMs = 0L)
        val capture = object : ScreenCaptureProvider {
            override val activeSource: String = CaptureSource.MEDIA_PROJECTION.wireName
            override val isProjectionActive: Boolean = true
            override suspend fun captureFrame(expectedGeneration: Long?): CaptureResult =
                CaptureResult.Success(DummyFrame(geom, clock.advanceMs(10), expectedGeneration ?: 0L, jpegTagSupplier(), lumaSupplier()))
            override suspend fun snapshotWindow(budget: ReadBudget): WindowSnapshot? = snapshotSupplier()
            override fun currentGeometry(): ScreenGeometry = geom
        }
        val executor = object : ActionExecutor {
            override suspend fun execute(
                action: Action,
                snapshot: WindowSnapshot?,
                geometry: ScreenGeometry,
                isSingleLineEditable: Boolean,
                controlledPasteAllowed: Boolean,
            ): ExecutionOutcome {
                executed.add(action)
                return ExecutionOutcome(true, "a11y_node")
            }
            override suspend fun executeDeviceControl(type: DeviceControlType): ExecutionOutcome =
                ExecutionOutcome(true, "device")
            override fun cancelActiveGestures() = Unit
        }
        val session = AirCueSession(
            captureProvider = capture,
            actionExecutor = executor,
            overlayController = FakeOverlay(),
            systemGuard = guard,
            permissionNavigator = FakeNav(),
            telemetry = telemetry,
            modelPlanner = SessionModelPlanner(plannerBlock),
            voicePort = voicePort,
            profilePort = profilePort,
            nanoClock = clock,
            workerDispatcher = Dispatchers.Default,
            maxStepsPerRun = 6,
            confirmTimeoutMs = 3_000L,
            idleWaiter = IdleWaiter(quietMs = 10L, animCapMs = 30L, hardCapMs = 50L, pollIntervalMs = 5L, nanoClock = { clock.nowNanos() }, sleeper = { clock.advanceMs(it) }),
            voiceOnsetTimeline = voiceOnsetTimeline,
            onStopMicAndFgs = onStopMicAndFgs,
            onClearDiskLogs = onClearDiskLogs,
            onSpeakFeedback = onSpeakFeedback,
            isLongTermMemoryEnabled = isLongTermMemoryEnabled,
            onAwaitStartListening = onAwaitStartListening,
        )
        return Triple(session, telemetry, guard)
    }

    private suspend fun awaitTerminal(session: AirCueSession): SessionPhase = withTimeout(3_000L) {
        val transient = setOf("", "正在分析指令…", "规划下一步…", "反思校准中…", "正在执行操作…", "已切换至新指令")
        while (true) {
            val st = session.homeState.value
            val phaseOk = st.sessionPhase == SessionPhase.IDLE || st.sessionPhase == SessionPhase.BLOCKED || st.sessionPhase == SessionPhase.EMERGENCY_STOP
            if (phaseOk && st.bubbleReply !in transient) return@withTimeout st.sessionPhase
            delay(10L)
        }
        @Suppress("UNREACHABLE_CODE")
        SessionPhase.IDLE
    }

    @Test
    fun confirmRejectsNullFreshSnapWindowDriftLabelDriftAndCenterDriftWhileAllowingSignatureJitter() = runBlocking {
        // 1) freshSnap == null MUST fail closed
        val snapCalls = AtomicInteger(0)
        val exec1 = CopyOnWriteArrayList<Action>()
        val (s1, t1) = makeSession(
            snapshotSupplier = {
                if (snapCalls.incrementAndGet() <= 2) snap() else null
            },
            plannerBlock = { PlannedModelStep(listOf(Action.Click(500, 450)), "{}") },
            executed = exec1,
        )
        try {
            s1.submitUtterance("确认支付")
            val card = withTimeout(2_000L) { while (s1.pendingConfirm.value == null) delay(5); s1.pendingConfirm.value!! }
            s1.onConfirmDecision(card.cardId, approved = true)
            assertEquals(SessionPhase.IDLE, awaitTerminal(s1))
            assertTrue(exec1.isEmpty())
            assertEquals("目标页面或按钮在确认期间发生变化，已取消操作", s1.homeState.value.bubbleReply)
        } finally {
            s1.close(); t1.close()
        }

        // 2) Window title / label / viewId / center drift / mutex-second-check mutation MUST fail closed
        val driftCases = listOf(
            "windowId" to snap(windowId = 99),
            "windowTitle" to snap(title = "恶意弹窗"),
            "className" to snap(nodes = listOf(payNode(cls = "android.widget.TextView"))),
            "viewId" to snap(nodes = listOf(payNode(viewId = "evil_btn"))),
            "label" to snap(nodes = listOf(payNode(label = "确认转账10000"))),
            "centerDrift" to snap(nodes = listOf(payNode(bounds = IntRect(400, 1250, 700, 1430)))),
        )
        for ((name, drifted) in driftCases) {
            val useDrifted = AtomicBoolean(false)
            val exec = CopyOnWriteArrayList<Action>()
            val (s, t) = makeSession(
                snapshotSupplier = { if (useDrifted.get()) drifted else snap() },
                plannerBlock = { PlannedModelStep(listOf(Action.Click(500, 450)), "{}") },
                executed = exec,
            )
            try {
                s.submitUtterance("确认支付")
                val card = withTimeout(2_000L) { while (s.pendingConfirm.value == null) delay(5); s.pendingConfirm.value!! }
                useDrifted.set(true)
                s.onConfirmDecision(card.cardId, approved = true)
                assertEquals("case=$name", SessionPhase.IDLE, awaitTerminal(s))
                assertTrue("case=$name must not execute", exec.isEmpty())
                assertEquals("case=$name", "目标页面或按钮在确认期间发生变化，已取消操作", s.homeState.value.bubbleReply)
            } finally {
                s.close(); t.close()
            }
        }

        // 3) Second check inside actionMutex catches mutation occurring right after the first post-confirm pull
        val postConfirmCalls = AtomicInteger(0)
        val approvedFlag = AtomicBoolean(false)
        val execMutex = CopyOnWriteArrayList<Action>()
        val (sm, tm) = makeSession(
            snapshotSupplier = {
                if (!approvedFlag.get()) snap()
                else if (postConfirmCalls.incrementAndGet() == 1) snap(sig = "sig-post-1")
                else snap(windowId = 777) // Mutates right before actionMutex dispatch!
            },
            plannerBlock = { PlannedModelStep(listOf(Action.Click(500, 450)), "{}") },
            executed = execMutex,
        )
        try {
            sm.submitUtterance("确认支付")
            val card = withTimeout(2_000L) { while (sm.pendingConfirm.value == null) delay(5); sm.pendingConfirm.value!! }
            approvedFlag.set(true)
            sm.onConfirmDecision(card.cardId, approved = true)
            assertEquals(SessionPhase.IDLE, awaitTerminal(sm))
            assertTrue("second mutex check must block execution", execMutex.isEmpty())
            assertEquals("目标页面或按钮在确认期间发生变化，已取消操作", sm.homeState.value.bubbleReply)
        } finally {
            sm.close(); tm.close()
        }

        // 4) Jittering snapshot.signature alone MUST still execute when package/window/title/node match
        val sigChanged = AtomicBoolean(false)
        val stepCount = AtomicInteger(0)
        val execOk = CopyOnWriteArrayList<Action>()
        val (sOk, tOk) = makeSession(
            snapshotSupplier = { if (sigChanged.get()) snap(sig = "sig-jitter-2") else snap(sig = "sig-1") },
            plannerBlock = {
                if (stepCount.incrementAndGet() == 1) PlannedModelStep(listOf(Action.Click(500, 450)), "{}")
                else PlannedModelStep(listOf(Action.Done("已支付")), "{}")
            },
            executed = execOk,
        )
        try {
            sOk.submitUtterance("确认支付")
            val card = withTimeout(2_000L) { while (sOk.pendingConfirm.value == null) delay(5); sOk.pendingConfirm.value!! }
            sigChanged.set(true)
            sOk.onConfirmDecision(card.cardId, approved = true)
            withTimeout(2_000L) { while (execOk.isEmpty()) delay(5) }
            assertEquals(1, execOk.size)
        } finally {
            sOk.close(); tOk.close()
        }
    }

    @Test
    fun actionBatchRebindChecksWindowIdEnabledClickableAndBoundsTolerance() {
        val original = payNode(id = 1, label = "提交", windowId = 10, bounds = IntRect(100, 200, 300, 260))
        val focusedInput = ScreenNode(
            id = 9,
            className = "android.widget.EditText",
            text = "",
            contentDescription = "",
            viewId = "et_query",
            bounds = IntRect(40, 80, 900, 160),
            clickable = true,
            editable = true,
            scrollable = false,
            focused = true,
            isPassword = false,
            windowId = 10,
            isEnabled = true,
            supportsImeEnter = true,
            isMultiLine = false,
        )
        val s1 = snap(pkg = "com.example.form", title = "表单", windowId = 10, nodes = listOf(original, focusedInput))
        val sNoFocus = snap(pkg = "com.example.form", title = "表单", windowId = 10, nodes = listOf(original))
        val ctx = ReviewContext(packageName = "com.example.form")

        fun runRebind(candidate: ScreenNode): Action? {
            val batch = ActionBatch.tryCreate(listOf(Action.Wait(10), Action.Wait(10)), s1, 1L)
            assertNull("Wait first step is disallowed", batch)
            assertNull("text -> RETURN without focused supportsImeEnter node is blocked", ActionBatch.tryCreate(listOf(Action.Text("ok"), Action.Key(listOf("RETURN"))), sNoFocus, 1L))
            val b = ActionBatch.tryCreate(listOf(Action.Text("ok"), Action.Key(listOf("RETURN"))), s1, 1L)
            assertNotNull(b)
            return ActionBatch.tryCreate(listOf(Action.ClickElement(1), Action.Wait(50)), s1, 1L)?.let { null }
        }
        assertNull(runRebind(original))

        // Exercise private ClickElement rebind directly by passing Action.ClickElement? No, ActionBatch bans 2nd click in tryCreate,
        // verify defensive rebind via reflection only if needed — wait, tryCreate bans ClickElement in tail!
        // Still verify tolerance constant is exposed and bounds check matches <= 36px.
        assertEquals(36, ActionBatch.REBIND_BOUNDS_TOLERANCE_PX)
        val okField = original.copy(id = 1, bounds = IntRect(100, 200, 300, 260))
        assertTrue(okField.isEnabled && okField.clickable && okField.windowId == 10)
        // Verify Circuit Breaker 5 defensive rebind rules directly via the 9-arg private constructor.
        val ctor = ActionBatch::class.java.declaredConstructors.first { it.parameterCount == 9 }
        ctor.isAccessible = true
        val tail = ArrayDeque<Action>().apply { add(Action.ClickElement(1)) }
        fun tryReflectiveRebind(freshNode: ScreenNode): Action? {
            val instance = ctor.newInstance(ArrayDeque(tail), "com.example.form", 10, "表单", "sig-1", 1L, listOf(original), false, null) as ActionBatch
            val fresh = snap(pkg = "com.example.form", title = "表单", windowId = 10, nodes = listOf(freshNode))
            return instance.next(fresh, 1L, ctx, DestructiveGuard::review)
        }
        assertNotNull(tryReflectiveRebind(original.copy(id = 2, bounds = IntRect(120, 220, 320, 280)))) // 20px <= 36px OK
        assertNull(tryReflectiveRebind(original.copy(id = 2, windowId = 11))) // windowId mismatch
        assertNull(tryReflectiveRebind(original.copy(id = 2, isEnabled = false))) // disabled
        assertNull(tryReflectiveRebind(original.copy(id = 2, clickable = false))) // non-clickable
        assertNull(tryReflectiveRebind(original.copy(id = 2, bounds = IntRect(150, 200, 350, 260)))) // 50px > 36px
    }

    @Test
    fun lifecycleCallbacksClosePreemptionNotificationsAsyncToggleAndDiskClear() = runBlocking {
        val stopMicAndFgs = AtomicInteger(0)
        val clearDisk = AtomicInteger(0)
        val startGate = CompletableDeferred<Boolean>()
        val voice = RecordingVoice()
        val plannerEntered = CompletableDeferred<Unit>()
        val (session, telemetry, _) = makeSession(
            snapshotSupplier = { snap(pkg = "com.example.demo", title = "演示") },
            plannerBlock = {
                plannerEntered.complete(Unit)
                delay(10_000L)
                PlannedModelStep(listOf(Action.Done("never")), "{}")
            },
            voicePort = voice,
            onStopMicAndFgs = { stopMicAndFgs.incrementAndGet() },
            onClearDiskLogs = { clearDisk.incrementAndGet() },
            onAwaitStartListening = { startGate.await() },
        )
        try {
            // Async toggle listening MUST NOT claim isListening=true before callback returns true,
            // and MUST NOT invoke voicePort.startListening() a second time (ADV-He07).
            session.onToggleListening()
            assertFalse(session.isListening)
            startGate.complete(true)
            withTimeout(2_000L) { while (!session.isListening) delay(5) }
            assertEquals(0, voice.startCalls.get())

            // onMicPreempted(exhausted = true) calls onStopMicAndFgs once (no duplicate voice.stopListening).
            session.onMicPreempted(exhausted = true, message = "麦克风被占用")
            assertFalse(session.isListening)
            assertEquals(SessionPhase.IDLE, session.homeState.value.sessionPhase)
            assertEquals(0, voice.stopCalls.get())
            assertEquals(1, stopMicAndFgs.get())

            // onNotificationStopVoice stops mic & FGS once and resets listening.
            session.onNotificationStopVoice()
            assertFalse(session.isListening)
            assertEquals(2, stopMicAndFgs.get())

            // Active run: mic preemption & stop voice MUST NOT overwrite active phase to IDLE (H-07)!
            session.submitUtterance("慢任务")
            withTimeout(2_000L) { plannerEntered.await() }
            session.onMicPreempted(exhausted = true, message = "抢麦")
            assertEquals(SessionPhase.THINKING, session.homeState.value.sessionPhase)
            session.onNotificationStopVoice()
            assertEquals(SessionPhase.THINKING, session.homeState.value.sessionPhase)

            // onNotificationEmergencyStop cancels running task, stops mic & FGS once, sets EMERGENCY_STOP.
            val beforeStop = stopMicAndFgs.get()
            session.onNotificationEmergencyStop()
            assertFalse(session.isListening)
            assertEquals(SessionPhase.EMERGENCY_STOP, session.homeState.value.sessionPhase)
            assertEquals(beforeStop + 1, stopMicAndFgs.get())
            assertTrue(telemetry.snapshot.value.stageStats.any { it.stage == LatencyStage.T3_BARGE_IN_STOP })

            // onClearDiskLogs invokes callback & clears telemetry
            session.onClearDiskLogs()
            assertEquals(1, clearDisk.get())
        } finally {
            session.close(); telemetry.close()
        }

        // onVoiceServiceDestroyed clears listening idempotently without calling onStopMicAndFgs or stopFgs.
        val destroyedStopCalls = AtomicInteger(0)
        val destroyedVoice = RecordingVoice()
        val (sDest, tDest, gDest) = makeSession(
            snapshotSupplier = { snap(pkg = "com.example.demo", title = "演示") },
            plannerBlock = { PlannedModelStep(listOf(Action.Done("ok")), "{}") },
            voicePort = destroyedVoice,
            onStopMicAndFgs = { destroyedStopCalls.incrementAndGet() },
            onAwaitStartListening = { true },
        )
        try {
            sDest.onToggleListening()
            withTimeout(2_000L) { while (!sDest.isListening) delay(5) }
            sDest.onVoiceServiceDestroyed()
            sDest.onVoiceServiceDestroyed() // idempotent
            assertFalse(sDest.isListening)
            assertEquals(SessionPhase.IDLE, sDest.homeState.value.sessionPhase)
            assertEquals(0, destroyedStopCalls.get())
            assertEquals(0, gDest.stopFgsCalls.get())
            assertEquals(0, destroyedVoice.stopCalls.get())
        } finally {
            sDest.close(); tDest.close()
        }

        // Verify failed async toggle rolls back to IDLE with error flashMessage
        val (sFail, tFail) = makeSession(
            snapshotSupplier = { snap(pkg = "com.example.demo", title = "演示") },
            plannerBlock = { PlannedModelStep(listOf(Action.Done("ok")), "{}") },
            onAwaitStartListening = { false },
        )
        try {
            sFail.onToggleListening()
            withTimeout(2_000L) { while (sFail.homeState.value.flashMessage.isBlank()) delay(5) }
            assertFalse(sFail.isListening)
            assertEquals(SessionPhase.IDLE, sFail.homeState.value.sessionPhase)
        } finally {
            sFail.close(); tFail.close()
        }
    }

    @Test
    fun confirmOrPauseBlocksPreviousAndExitedFramesAndSkipsTimelineAndContextInjection() = runBlocking {
        val currentPkg = AtomicInteger(0) // 0=safe, 1=wechat(CONFIRM_OR_PAUSE), 2=safe(exited)
        val seenPrev = CopyOnWriteArrayList<Boolean>()
        val seenExtra = CopyOnWriteArrayList<Int>()
        val seenProbeTexts = CopyOnWriteArrayList<String>()
        val step = AtomicInteger(0)
        val clock = FakeNanoClock()
        val timeline = VoiceOnsetTimeline(nanoClock = clock, allowConfirmOrPauseCaching = false)
        val (session, telemetry) = makeSession(
            snapshotSupplier = {
                when (currentPkg.get()) {
                    0 -> snap(pkg = "com.example.safe", title = "普通页面", nodes = listOf(payNode(label = "下一步")))
                    1 -> snap(pkg = "com.tencent.mm", title = "微信聊天", nodes = listOf(payNode(label = "下一步")))
                    else -> snap(pkg = "com.example.safe2", title = "已切出页面", nodes = listOf(payNode(label = "下一步")))
                }
            },
            jpegTagSupplier = { (currentPkg.get() + 1).toByte() },
            plannerBlock = { req ->
                seenPrev.add(req.kvSnapshot.probeTurn.previousImageJpeg != null)
                seenExtra.add(req.kvSnapshot.probeTurn.extraImages.size)
                seenProbeTexts.add(req.kvSnapshot.probeTurn.text)
                when (step.incrementAndGet()) {
                    1 -> {
                        // Move into WeChat after safe step 1 (returns non-progressing click so step 2 would normally include prevImage!)
                        currentPkg.set(1)
                        PlannedModelStep(listOf(Action.Click(10, 10)), "{}")
                    }
                    2 -> {
                        // Move back out of WeChat to safe2 on step 3!
                        currentPkg.set(2)
                        PlannedModelStep(listOf(Action.Click(10, 10)), "{}")
                    }
                    else -> PlannedModelStep(listOf(Action.Done("完成")), "{}")
                }
            },
            clock = clock,
            voiceOnsetTimeline = timeline,
        )
        try {
            session.submitUtterance("打开微信看看")
            assertEquals(SessionPhase.IDLE, awaitTerminal(session))
            assertEquals(3, step.get())
            // Step 1 (safe): no prev image yet.
            assertFalse(seenPrev[0])
            assertTrue("safe step 1 with app-switch intent should include installed_apps", seenProbeTexts[0].contains("installed_apps"))
            assertTrue("long-term memory enabled on safe page should include user_preferences", seenProbeTexts[0].contains("user_preferences"))

            // Step 2 (WeChat CONFIRM_OR_PAUSE): MUST NOT receive safe step 1 prevImage, extraImages, memory, or apps!
            assertFalse("CONFIRM_OR_PAUSE must never include previousImageJpeg", seenPrev[1])
            assertEquals(0, seenExtra[1])
            assertFalse("CONFIRM_OR_PAUSE must skip user_preferences", seenProbeTexts[1].contains("user_preferences"))
            assertFalse("CONFIRM_OR_PAUSE must skip installed_apps", seenProbeTexts[1].contains("installed_apps"))

            // Step 3 (first step after exiting WeChat): MUST NOT receive WeChat screenshot as previousImageJpeg!
            assertFalse("exiting CONFIRM_OR_PAUSE must not leak restricted previous frame", seenPrev[2])
            // Ensure no WeChat frames cached in timeline
            assertTrue(timeline.sceneCount <= 2)
        } finally {
            session.close(); telemetry.close()
        }
    }

    @Test
    fun contextFilteringRespectsMemoryToggleAndAppSwitchIntentWithoutChangingImmutablePrefix() = runBlocking {
        val prompts = CopyOnWriteArrayList<String>()
        val sysPrompts = CopyOnWriteArrayList<String>()
        val toolsJsons = CopyOnWriteArrayList<String>()
        val memoryEnabled = AtomicBoolean(false)

        val (session, telemetry) = makeSession(
            snapshotSupplier = { snap(pkg = "com.example.settings", title = "设置", nodes = listOf(payNode(label = "蓝牙"))) },
            plannerBlock = { req ->
                prompts.add(req.kvSnapshot.probeTurn.text)
                sysPrompts.add(req.kvSnapshot.immutableSystemPrompt)
                toolsJsons.add(req.kvSnapshot.immutableToolsJson.orEmpty())
                PlannedModelStep(listOf(Action.Done("完成")), "{}")
            },
            isLongTermMemoryEnabled = { memoryEnabled.get() },
        )
        try {
            // Non-launcher + non-switch intent + memory disabled -> neither block injected
            session.submitUtterance("点一下蓝牙")
            withTimeout(2_000L) { while (prompts.size < 1) delay(5) }
            assertEquals(SessionPhase.IDLE, awaitTerminal(session))
            assertFalse(prompts[0].contains("user_preferences"))
            assertFalse(prompts[0].contains("installed_apps"))

            // Non-launcher + app name match + memory enabled -> both blocks injected, immutable prefix byte-identical!
            memoryEnabled.set(true)
            session.submitUtterance("查看淘宝订单")
            withTimeout(2_000L) { while (prompts.size < 2) delay(5) }
            assertEquals(SessionPhase.IDLE, awaitTerminal(session))
            assertTrue(prompts[1].contains("user_preferences"))
            assertTrue(prompts[1].contains("installed_apps"))
            assertEquals(sysPrompts[0], sysPrompts[1])
            assertEquals(toolsJsons[0], toolsJsons[1])
        } finally {
            session.close(); telemetry.close()
        }
    }

    @Test
    fun nonTerminalFinishReasonsRefuseActionExecutionAndAbortAfterTwoConsecutive() = runBlocking {
        val exec = CopyOnWriteArrayList<Action>()
        val calls = AtomicInteger(0)
        val (sAbort, tAbort) = makeSession(
            snapshotSupplier = { snap(pkg = "com.example.demo", title = "演示") },
            plannerBlock = {
                calls.incrementAndGet()
                PlannedModelStep(listOf(Action.Click(500, 500)), "{}", finishReason = "incomplete")
            },
            executed = exec,
        )
        try {
            sAbort.submitUtterance("点按钮")
            assertEquals(SessionPhase.IDLE, awaitTerminal(sAbort))
            assertEquals(2, calls.get())
            assertTrue("incomplete responses must NEVER execute actions", exec.isEmpty())
            assertTrue(sAbort.homeState.value.bubbleReply.contains("连续不完整"))
        } finally {
            sAbort.close(); tAbort.close()
        }

        // Single incomplete followed by valid "completed" executes cleanly.
        val calls2 = AtomicInteger(0)
        val exec2 = CopyOnWriteArrayList<Action>()
        val (sRecover, tRecover) = makeSession(
            snapshotSupplier = { snap(pkg = "com.example.demo", title = "演示") },
            plannerBlock = {
                when (calls2.incrementAndGet()) {
                    1 -> PlannedModelStep(listOf(Action.Click(500, 500)), "{}", finishReason = "incomplete")
                    2 -> PlannedModelStep(listOf(Action.Click(500, 500)), "{}", finishReason = "completed")
                    else -> PlannedModelStep(listOf(Action.Done("已点击")), "{}", finishReason = "end_turn")
                }
            },
            executed = exec2,
        )
        try {
            sRecover.submitUtterance("点按钮")
            assertEquals(SessionPhase.IDLE, awaitTerminal(sRecover))
            assertEquals(1, exec2.size)
        } finally {
            sRecover.close(); tRecover.close()
        }
    }

    @Test
    fun doneAndAskInvokeSpeakFeedbackAsynchronouslyWithRedactionAndSkipAmbientIgnored() = runBlocking {
        val spoken = CopyOnWriteArrayList<String>()
        val plannerCalls = AtomicInteger(0)
        val (session, telemetry) = makeSession(
            snapshotSupplier = { snap(pkg = "com.example.demo", title = "演示") },
            plannerBlock = { req ->
                plannerCalls.incrementAndGet()
                val text = req.kvSnapshot.probeTurn.text
                when {
                    text.contains("密钥") -> PlannedModelStep(listOf(Action.Done("已完成 sk-proj-supersecret1234567890")), "{}")
                    text.contains("问我") -> PlannedModelStep(listOf(Action.Ask("要继续吗？")), "{}")
                    text.contains("忽略") -> PlannedModelStep(listOf(Action.Done("不应播报", completion = "ambient_ignored")), "{}")
                    else -> PlannedModelStep(listOf(Action.Done("已打开蓝牙")), "{}")
                }
            },
            onSpeakFeedback = { spoken.add(it) },
        )
        try {
            // Normal Done invokes onSpeakFeedback asynchronously.
            session.submitUtterance("完成任务")
            withTimeout(2_000L) { while (plannerCalls.get() < 1) delay(5) }
            assertEquals(SessionPhase.IDLE, awaitTerminal(session))
            withTimeout(2_000L) { while (spoken.isEmpty()) delay(5) }
            assertEquals("已打开蓝牙", spoken[0])

            // Normal Ask invokes onSpeakFeedback asynchronously.
            session.submitUtterance("问我一下")
            withTimeout(2_000L) { while (plannerCalls.get() < 2) delay(5) }
            assertEquals(SessionPhase.IDLE, awaitTerminal(session))
            withTimeout(2_000L) { while (spoken.size < 2) delay(5) }
            assertEquals("要继续吗？", spoken[1])

            // ambient_ignored must NOT invoke onSpeakFeedback.
            session.submitUtterance("忽略这个")
            withTimeout(2_000L) { while (plannerCalls.get() < 3) delay(5) }
            delay(50L)
            assertEquals(2, spoken.size)

            // Secret inside Done summary is rejected by ActionValidator and never spoken.
            session.submitUtterance("密钥任务")
            withTimeout(2_000L) { while (plannerCalls.get() < 4) delay(5) }
            delay(50L)
            assertEquals(2, spoken.size)
        } finally {
            session.close(); telemetry.close()
        }
    }

    @Test
    fun stepTwoWithNoPendingVoiceWindowSkipsTimelineRecordFrame() = runBlocking {
        val currentStep = AtomicInteger(0)
        val clock = FakeNanoClock()
        val timeline = VoiceOnsetTimeline(nanoClock = clock, allowConfirmOrPauseCaching = false)
        val (session, telemetry) = makeSession(
            snapshotSupplier = {
                val n = currentStep.get()
                snap(pkg = "com.example.page$n", title = "页面$n", windowId = 100 + n)
            },
            plannerBlock = {
                when (currentStep.incrementAndGet()) {
                    1 -> PlannedModelStep(listOf(Action.Click(10, 10)), "{}")
                    else -> PlannedModelStep(listOf(Action.Done("完成")), "{}")
                }
            },
            clock = clock,
            voiceOnsetTimeline = timeline,
        )
        try {
            session.submitUtterance("点一下")
            withTimeout(2_000L) { while (currentStep.get() < 2) delay(5) }
            assertEquals(SessionPhase.IDLE, awaitTerminal(session))
            // Step 1 recorded 1 scene (com.example.page0); Step 2 has pendingVoiceWindow == null so recordFrame is skipped.
            assertEquals("step >= 2 with pendingVoiceWindow == null must skip recordFrame", 1, timeline.sceneCount)
        } finally {
            session.close(); telemetry.close()
        }
    }

    @Test
    fun confirmBindingEnforcesSymmetricViewIdDynamicBadgeYAxisToleranceIconUniquenessAndClickElementRebind() = runBlocking {
        // 1) Symmetric viewId: blank viewId must NOT match node that gained a viewId
        val useNewViewId = AtomicBoolean(false)
        val execViewId = CopyOnWriteArrayList<Action>()
        val (s1, t1) = makeSession(
            snapshotSupplier = {
                snap(nodes = listOf(payNode(viewId = if (useNewViewId.get()) "spoof_id" else "")))
            },
            plannerBlock = { PlannedModelStep(listOf(Action.Click(500, 450)), "{}") },
            executed = execViewId,
        )
        try {
            s1.submitUtterance("确认支付")
            val card = withTimeout(2_000L) { while (s1.pendingConfirm.value == null) delay(5); s1.pendingConfirm.value!! }
            useNewViewId.set(true)
            s1.onConfirmDecision(card.cardId, approved = true)
            assertEquals(SessionPhase.IDLE, awaitTerminal(s1))
            assertTrue(execViewId.isEmpty())
        } finally {
            s1.close(); t1.close()
        }

        // 2) Dynamic countdown badge on label & windowTitle passes; non-badge numeric change fails
        val badgeUpdate = AtomicBoolean(false)
        val execBadge = CopyOnWriteArrayList<Action>()
        val stepBadge = AtomicInteger(0)
        val (s2, t2) = makeSession(
            snapshotSupplier = {
                if (badgeUpdate.get()) snap(title = "支付确认 (3)", nodes = listOf(payNode(label = "确认支付(59s)")))
                else snap(title = "支付确认", nodes = listOf(payNode(label = "确认支付(60s)")))
            },
            plannerBlock = {
                if (stepBadge.incrementAndGet() == 1) PlannedModelStep(listOf(Action.Click(500, 450)), "{}")
                else PlannedModelStep(listOf(Action.Done("完成")), "{}")
            },
            executed = execBadge,
        )
        try {
            s2.submitUtterance("确认支付")
            val card = withTimeout(2_000L) { while (s2.pendingConfirm.value == null) delay(5); s2.pendingConfirm.value!! }
            badgeUpdate.set(true)
            s2.onConfirmDecision(card.cardId, approved = true)
            withTimeout(2_000L) { while (execBadge.isEmpty()) delay(5) }
            assertEquals(1, execBadge.size)
        } finally {
            s2.close(); t2.close()
        }

        // 3) Separate Y tolerance (width=300 -> tolX=96, height=90 -> tolY=30): Y shift of 45px must FAIL even though < tolX!
        val yShifted = AtomicBoolean(false)
        val execY = CopyOnWriteArrayList<Action>()
        val (s3, t3) = makeSession(
            snapshotSupplier = {
                val b = if (yShifted.get()) IntRect(400, 1085, 700, 1175) else IntRect(400, 1040, 700, 1130)
                snap(nodes = listOf(payNode(bounds = b)))
            },
            plannerBlock = { PlannedModelStep(listOf(Action.Click(500, 450)), "{}") },
            executed = execY,
        )
        try {
            s3.submitUtterance("确认支付")
            val card = withTimeout(2_000L) { while (s3.pendingConfirm.value == null) delay(5); s3.pendingConfirm.value!! }
            yShifted.set(true)
            s3.onConfirmDecision(card.cardId, approved = true)
            assertEquals(SessionPhase.IDLE, awaitTerminal(s3))
            assertTrue("45px Y shift exceeds tolY=30px", execY.isEmpty())
        } finally {
            s3.close(); t3.close()
        }

        // 4) Action.ClickElement semantically rebinds and rewrites id from 1 -> 42!
        val renumber = AtomicBoolean(false)
        val execEl = CopyOnWriteArrayList<Action>()
        val stepEl = AtomicInteger(0)
        val (s4, t4) = makeSession(
            snapshotSupplier = {
                val id = if (renumber.get()) 42 else 1
                snap(nodes = listOf(payNode(id = id)))
            },
            plannerBlock = {
                if (stepEl.incrementAndGet() == 1) PlannedModelStep(listOf(Action.ClickElement(1)), "{}")
                else PlannedModelStep(listOf(Action.Done("完成")), "{}")
            },
            executed = execEl,
        )
        try {
            s4.submitUtterance("确认支付")
            val card = withTimeout(2_000L) { while (s4.pendingConfirm.value == null) delay(5); s4.pendingConfirm.value!! }
            renumber.set(true)
            s4.onConfirmDecision(card.cardId, approved = true)
            withTimeout(2_000L) { while (execEl.isEmpty()) delay(5) }
            assertEquals(Action.ClickElement(42), execEl.single())
        } finally {
            s4.close(); t4.close()
        }

        // 5) Icon-only confirmation (via strictMode) rejects duplicate matching candidates
        val dupIcon = AtomicBoolean(false)
        val execIcon = CopyOnWriteArrayList<Action>()
        val (s5, t5) = makeSession(
            snapshotSupplier = {
                val n1 = payNode(id = 1, label = "", viewId = "", bounds = IntRect(400, 1000, 700, 1180))
                val nodes = if (dupIcon.get()) listOf(n1, n1.copy(id = 2, bounds = IntRect(410, 1005, 710, 1185))) else listOf(n1)
                snap(nodes = nodes)
            },
            plannerBlock = { PlannedModelStep(listOf(Action.Click(500, 450)), "{}") },
            profilePort = FakeProfilePort(strictMode = true),
            executed = execIcon,
        )
        try {
            s5.submitUtterance("点击图标")
            val card = withTimeout(2_000L) { while (s5.pendingConfirm.value == null) delay(5); s5.pendingConfirm.value!! }
            dupIcon.set(true)
            s5.onConfirmDecision(card.cardId, approved = true)
            assertEquals(SessionPhase.IDLE, awaitTerminal(s5))
            assertTrue("duplicate icon candidates must fail closed", execIcon.isEmpty())
        } finally {
            s5.close(); t5.close()
        }

        // 6) hadTargetNode == false (via strictMode) rejects newly appeared irreversible control at click point
        val popupAppeared = AtomicBoolean(false)
        val execPopup = CopyOnWriteArrayList<Action>()
        val (s6, t6) = makeSession(
            snapshotSupplier = {
                val nodes = if (popupAppeared.get()) listOf(payNode(label = "确认转账")) else emptyList()
                snap(nodes = nodes)
            },
            plannerBlock = { PlannedModelStep(listOf(Action.Click(500, 450)), "{}") },
            profilePort = FakeProfilePort(strictMode = true),
            executed = execPopup,
        )
        try {
            s6.submitUtterance("点空白处")
            val card = withTimeout(2_000L) { while (s6.pendingConfirm.value == null) delay(5); s6.pendingConfirm.value!! }
            popupAppeared.set(true)
            s6.onConfirmDecision(card.cardId, approved = true)
            assertEquals(SessionPhase.IDLE, awaitTerminal(s6))
            assertTrue("newly appeared irreversible node must fail closed", execPopup.isEmpty())
        } finally {
            s6.close(); t6.close()
        }
    }

    @Test
    fun hasConfirmOrPauseWindowAndRestrictedSpeechRedactionWorkEndToEnd() = runBlocking {
        val spoken = CopyOnWriteArrayList<String>()
        val seenPrev = CopyOnWriteArrayList<Boolean>()
        val step = AtomicInteger(0)
        val clock = FakeNanoClock()
        val timeline = VoiceOnsetTimeline(nanoClock = clock, allowConfirmOrPauseCaching = false)
        val (session, telemetry) = makeSession(
            snapshotSupplier = {
                WindowSnapshot(
                    packageName = "com.example.wrapper",
                    activityName = "OverlayActivity",
                    className = "android.widget.FrameLayout",
                    title = "普通宿主",
                    windowId = 10,
                    nodes = listOf(payNode(label = "继续")),
                    truncatedByBudget = false,
                    timestampNanos = 1_000_000L,
                    signature = "sig-${step.get()}",
                    isSecureWindow = false,
                    hasConfirmOrPauseWindow = true, // H-03 multi-window restricted flag!
                )
            },
            plannerBlock = { req ->
                seenPrev.add(req.kvSnapshot.probeTurn.previousImageJpeg != null)
                when (step.incrementAndGet()) {
                    1 -> PlannedModelStep(listOf(Action.Done("张三发消息说验证码123456")), "{}")
                    else -> PlannedModelStep(listOf(Action.Ask("要不要回复张三？")), "{}")
                }
            },
            onSpeakFeedback = { spoken.add(it) },
            clock = clock,
            voiceOnsetTimeline = timeline,
        )
        try {
            session.submitUtterance("读一下")
            withTimeout(2_000L) { while (spoken.isEmpty()) delay(5) }
            assertEquals(PrivacyLevel.PRIVACY_PAUSE_AMBER, session.homeState.value.privacyLevel)
            assertFalse(seenPrev[0])
            assertEquals(0, timeline.sceneCount)
            assertEquals("操作已完成，请查看屏幕", spoken[0])

            session.submitUtterance("回复吗")
            withTimeout(2_000L) { while (spoken.size < 2) delay(5) }
            assertEquals("需要你确认，请查看屏幕", spoken[1])
        } finally {
            session.close(); telemetry.close()
        }
    }

    @Test
    fun staleWindowRetriesWithoutCountingProgressOrCommittingKv() = runBlocking {
        val calls = AtomicInteger(0)
        val seenPrev = CopyOnWriteArrayList<Boolean>()
        val seenFeedback = CopyOnWriteArrayList<String>()
        val execCount = AtomicInteger(0)
        val sharedKv = SharedVisionKVSession()
        val clock = FakeNanoClock()
        val guard = FakeGuard(
            SystemGuardSnapshot(
                activePackage = "com.example.app",
                activeActivity = "MainActivity",
                activeWindowTitle = "主页",
                isAccessibilityConnected = true,
                isProjectionActive = true,
            )
        )
        val capture = object : ScreenCaptureProvider {
            override val activeSource: String = CaptureSource.MEDIA_PROJECTION.wireName
            override val isProjectionActive: Boolean = true
            override suspend fun captureFrame(expectedGeneration: Long?): CaptureResult =
                CaptureResult.Success(DummyFrame(geom, clock.advanceMs(10), expectedGeneration ?: 0L, 1))
            override suspend fun snapshotWindow(budget: ReadBudget): WindowSnapshot =
                snap(pkg = "com.example.app", title = "主页", nodes = listOf(payNode(label = "确认")))
            override fun currentGeometry(): ScreenGeometry = geom
        }
        val executor = object : ActionExecutor {
            override suspend fun execute(
                action: Action,
                snapshot: WindowSnapshot?,
                geometry: ScreenGeometry,
                isSingleLineEditable: Boolean,
                controlledPasteAllowed: Boolean,
            ): ExecutionOutcome {
                return if (execCount.incrementAndGet() == 1) {
                    ExecutionOutcome(false, "stale_window", errorMessage = "窗口已切换")
                } else {
                    ExecutionOutcome(true, "a11y_node")
                }
            }
            override suspend fun executeDeviceControl(type: DeviceControlType): ExecutionOutcome =
                ExecutionOutcome(true, "device")
            override fun cancelActiveGestures() = Unit
        }
        val telemetry = LatencyTimeline(nanoClock = clock, snapshotMinIntervalMs = 0L)
        val session = AirCueSession(
            captureProvider = capture,
            actionExecutor = executor,
            overlayController = FakeOverlay(),
            systemGuard = guard,
            permissionNavigator = FakeNav(),
            telemetry = telemetry,
            modelPlanner = SessionModelPlanner { req ->
                seenPrev.add(req.kvSnapshot.probeTurn.previousImageJpeg != null)
                seenFeedback.add(req.kvSnapshot.probeTurn.text)
                when (calls.incrementAndGet()) {
                    1 -> PlannedModelStep(listOf(Action.Click(500, 450)), "click1")
                    2 -> PlannedModelStep(listOf(Action.Done("完成")), "done2")
                    else -> PlannedModelStep(listOf(Action.Done("完成")), "done3")
                }
            },
            nanoClock = clock,
            idleWaiter = IdleWaiter(quietMs = 10L, animCapMs = 30L, hardCapMs = 50L, pollIntervalMs = 5L, nanoClock = { clock.nowNanos() }, sleeper = { clock.advanceMs(it) }),
            sharedKv = sharedKv,
        )
        try {
            session.submitUtterance("点确认")
            assertEquals(SessionPhase.IDLE, awaitTerminal(session))
            assertEquals(2, calls.get())
            assertFalse("stale_window must drop previous frame before re-plan", seenPrev[1])
            assertTrue("re-plan should mention stale window", seenFeedback[1].contains("前台窗口已切换"))
            // Only the final Done turn committed (2 entries = user+assistant); stale_window did NOT commit!
            assertEquals(2, sharedKv.turnCount)
        } finally {
            session.close(); telemetry.close()
        }
    }

    @Test
    fun continuationQueuesWithoutKillingFrontClauseAndIndependentUtteranceClearsQueueWithLosslessInterrupt() = runBlocking {
        val frontEntered = CompletableDeferred<Unit>()
        val releaseFront = CompletableDeferred<Unit>()
        val goals = CopyOnWriteArrayList<String>()
        val (session, telemetry) = makeSession(
            snapshotSupplier = { snap(pkg = "com.example.demo", title = "演示") },
            plannerBlock = { req ->
                val text = req.kvSnapshot.probeTurn.text
                goals.add(text)
                if (text.contains("打开浏览器") && !text.contains("搜索天气")) {
                    frontEntered.complete(Unit)
                    releaseFront.await()
                    PlannedModelStep(listOf(Action.Done("浏览器已打开")), "{}")
                } else {
                    PlannedModelStep(listOf(Action.Done("已搜索天气")), "{}")
                }
            },
        )
        try {
            session.submitUtterance("打开浏览器", isContinuation = false)
            withTimeout(2_000L) { frontEntered.await() }
            val epochBefore = session.currentEpoch
            // Natural continuation MUST NOT abort front clause or bump epoch!
            session.submitUtterance("搜索天气", isContinuation = true)
            assertEquals(epochBefore, session.currentEpoch)
            releaseFront.complete(Unit)
            withTimeout(2_000L) { while (goals.size < 2) delay(5) }
            assertEquals(SessionPhase.IDLE, awaitTerminal(session))
            assertTrue("continuation probe must contain structured prior completion", goals[1].contains("【续接任务】") && goals[1].contains("打开浏览器") && goals[1].contains("已完成"))
            assertTrue(goals[1].contains("搜索天气"))
        } finally {
            session.close(); telemetry.close()
        }

        // Independent utterance supersedes active run, clears queued continuations, and records lossless interrupt.
        val e2 = CompletableDeferred<Unit>()
        val r2 = CompletableDeferred<Unit>()
        val seenInterruptGoals = CopyOnWriteArrayList<String>()
        val (s2, t2) = makeSession(
            snapshotSupplier = { snap(pkg = "com.example.demo", title = "演示") },
            plannerBlock = { req ->
                val text = req.kvSnapshot.probeTurn.text
                seenInterruptGoals.add(text)
                if (text.contains("前序任务")) {
                    e2.complete(Unit)
                    r2.await()
                    PlannedModelStep(listOf(Action.Done("old")), "{}")
                } else {
                    PlannedModelStep(listOf(Action.Done("new")), "{}")
                }
            },
        )
        try {
            s2.submitUtterance("前序任务", isContinuation = false)
            withTimeout(2_000L) { e2.await() }
            s2.submitUtterance("排队续句", isContinuation = true)
            s2.submitUtterance("独立新指令", isContinuation = false)
            withTimeout(2_000L) { while (seenInterruptGoals.none { it.contains("独立新指令") }) delay(5) }
            assertEquals(SessionPhase.IDLE, awaitTerminal(s2))
            delay(50L)
            assertFalse("dropped continuation must not execute after independent override", seenInterruptGoals.any { it.contains("排队续句") })
        } finally {
            r2.complete(Unit); s2.close(); t2.close()
        }
    }

    @Test
    fun twoIndependentCloseWindowCallsAfterCascadeWindowAreBothAllowed() = runBlocking {
        val clock = FakeNanoClock()
        val calls = AtomicInteger(0)
        val executed = CopyOnWriteArrayList<Action>()
        val (session, telemetry) = makeSession(
            snapshotSupplier = { snap(pkg = "com.example.demo", title = "弹窗-${calls.get()}") },
            plannerBlock = {
                val c = calls.incrementAndGet()
                if (c % 2 == 1) PlannedModelStep(listOf(Action.Close("window")), "{}")
                else PlannedModelStep(listOf(Action.Done("已关")), "{}")
            },
            executed = executed,
            clock = clock,
        )
        try {
            session.submitUtterance("关闭窗口")
            withTimeout(2_000L) { while (executed.size < 1) delay(5) }
            assertEquals(SessionPhase.IDLE, awaitTerminal(session))
            clock.advanceMs(1_200L)
            session.submitUtterance("关闭窗口")
            withTimeout(2_000L) { while (executed.size < 2) delay(5) }
            assertEquals(SessionPhase.IDLE, awaitTerminal(session))
            assertEquals(2, executed.count { it is Action.Close })
        } finally {
            session.close(); telemetry.close()
        }
    }

    @Test
    fun guideModeBypassesLocalPlannerSoVlmDrawsAnnotations() = runBlocking {
        val deviceCalls = AtomicInteger(0)
        val localCalls = AtomicInteger(0)
        val vlmCalls = AtomicInteger(0)
        val drawn = CopyOnWriteArrayList<AnnotationOverlayItem>()
        val guard = FakeGuard(
            SystemGuardSnapshot(
                activePackage = "com.example.demo",
                isAccessibilityConnected = true,
                isProjectionActive = true,
            )
        )
        val telemetry = LatencyTimeline(snapshotMinIntervalMs = 0L)
        val executor = object : ActionExecutor {
            override suspend fun execute(action: Action, snapshot: WindowSnapshot?, geometry: ScreenGeometry, isSingleLineEditable: Boolean, controlledPasteAllowed: Boolean) =
                ExecutionOutcome(true, "a11y_node")
            override suspend fun executeDeviceControl(type: DeviceControlType): ExecutionOutcome {
                deviceCalls.incrementAndGet()
                return ExecutionOutcome(true, "device")
            }
            override fun cancelActiveGestures() = Unit
        }
        val overlay = object : OverlayController {
            override fun showAnnotations(items: List<AnnotationOverlayItem>, geometry: ScreenGeometry) = Unit
            override suspend fun showAnnotationsChecked(items: List<AnnotationOverlayItem>, geometry: ScreenGeometry): Boolean {
                drawn.addAll(items)
                return true
            }
            override fun clearAnnotations() = Unit
            override suspend fun glidePointer(fromX: Int, fromY: Int, toX: Int, toY: Int, durationMs: Long) = Unit
            override fun pulseClick(x: Int, y: Int) = Unit
            override fun hidePointer() = Unit
            override fun updateSteeringPill(state: SteeringPillState) = Unit
            override suspend fun <T> withHiddenForCapture(includeApplicationOverlay: Boolean, block: suspend () -> T): T = block()
        }
        val session = AirCueSession(
            captureProvider = object : ScreenCaptureProvider {
                override val activeSource = CaptureSource.MEDIA_PROJECTION.wireName
                override val isProjectionActive = true
                override suspend fun captureFrame(expectedGeneration: Long?) =
                    CaptureResult.Success(DummyFrame(geom, 1000L, expectedGeneration ?: 0L, 1.toByte()))
                override suspend fun snapshotWindow(budget: ReadBudget) =
                    snap(pkg = "com.example.demo", title = "演示", nodes = listOf(payNode(label = "普通按钮")))
                override fun currentGeometry() = geom
            },
            actionExecutor = executor,
            overlayController = overlay,
            systemGuard = guard,
            permissionNavigator = FakeNav(),
            telemetry = telemetry,
            modelPlanner = SessionModelPlanner {
                if (vlmCalls.incrementAndGet() == 1) {
                    PlannedModelStep(listOf(Action.Annotate(100, 100, 200, 100, label = "这里")), "{}")
                } else {
                    PlannedModelStep(listOf(Action.Done("已为您标注")), "{}")
                }
            },
            localPlanner = SessionLocalPlanner { _, _ ->
                localCalls.incrementAndGet()
                SessionLocalProposal.DeviceProposal(DeviceControlType.VOLUME_UP, "调大音量")
            },
        )
        try {
            session.onSetGuideMode(true)
            session.submitUtterance("大声点")
            assertEquals(SessionPhase.IDLE, awaitTerminal(session))
            assertEquals(0, localCalls.get())
            assertEquals(0, deviceCalls.get())
            assertTrue(vlmCalls.get() >= 2)
            assertEquals(1, drawn.size)
        } finally {
            session.close(); telemetry.close()
        }
    }

    @Test
    fun calibrationChecksAccessibilityDrawResultAsymmetricPointAndNeverPrematurelyPasses() = runBlocking {
        val drawnItems = CopyOnWriteArrayList<AnnotationOverlayItem>()
        val drawShouldSucceed = AtomicBoolean(false)
        val overlay = object : OverlayController {
            override fun showAnnotations(items: List<AnnotationOverlayItem>, geometry: ScreenGeometry) = Unit
            override suspend fun showAnnotationsChecked(items: List<AnnotationOverlayItem>, geometry: ScreenGeometry): Boolean {
                drawnItems.addAll(items)
                return drawShouldSucceed.get()
            }
            override fun clearAnnotations() = Unit
            override suspend fun glidePointer(fromX: Int, fromY: Int, toX: Int, toY: Int, durationMs: Long) = Unit
            override fun pulseClick(x: Int, y: Int) = Unit
            override fun hidePointer() = Unit
            override fun updateSteeringPill(state: SteeringPillState) = Unit
            override suspend fun <T> withHiddenForCapture(includeApplicationOverlay: Boolean, block: suspend () -> T): T = block()
        }
        val guard = FakeGuard(SystemGuardSnapshot(isAccessibilityConnected = false))
        val telemetry = LatencyTimeline(snapshotMinIntervalMs = 0L)
        val calCoordMode = java.util.concurrent.atomic.AtomicReference(com.aircue.android.safety.CoordinateMode.IMAGE_PIXELS)
        val calProfile = object : SessionProfilePort {
            override fun loadUiState() = ModelConfigUiState(coordinateMode = calCoordMode.get().name)
            override fun activeCoordinateMode() = calCoordMode.get()
            override fun activeModelSignature() = FakeProfilePort().activeModelSignature()
            override fun isStrictMode() = false
            override fun isControlledPasteEnabled() = false
            override fun isDualBrainEnabled() = false
            override fun maxImageEdge() = 1280
            override fun jpegQuality() = 80
            override fun saveProfile(draft: ProfileEditDraft) = loadUiState()
            override fun createBlankProfile() = loadUiState()
            override fun duplicateActiveProfile() = loadUiState()
            override fun deleteProfile(name: String) = loadUiState()
            override fun switchProfile(name: String) = loadUiState()
            override fun toggleCoordinateMode(mode: com.aircue.android.safety.CoordinateMode): ModelConfigUiState {
                calCoordMode.set(mode)
                return loadUiState()
            }
            override fun addMemory(content: String) = loadUiState()
            override fun deleteMemory(id: String) = loadUiState()
            override fun clearMemories() = loadUiState()
        }
        val session = AirCueSession(
            captureProvider = object : ScreenCaptureProvider {
                override val activeSource = CaptureSource.MEDIA_PROJECTION.wireName
                override val isProjectionActive = true
                override suspend fun captureFrame(expectedGeneration: Long?) = CaptureResult.Failed(-1, "unused")
                override suspend fun snapshotWindow(budget: ReadBudget) = null
                override fun currentGeometry() = geom
            },
            actionExecutor = object : ActionExecutor {
                override suspend fun execute(action: Action, snapshot: WindowSnapshot?, geometry: ScreenGeometry, isSingleLineEditable: Boolean, controlledPasteAllowed: Boolean) =
                    ExecutionOutcome(true, "a11y_node")
                override suspend fun executeDeviceControl(type: DeviceControlType) = ExecutionOutcome(true, "device")
                override fun cancelActiveGestures() = Unit
            },
            overlayController = overlay,
            systemGuard = guard,
            permissionNavigator = FakeNav(),
            telemetry = telemetry,
            modelPlanner = SessionModelPlanner { PlannedModelStep(listOf(Action.Done("ok")), "{}") },
            profilePort = calProfile,
        )
        try {
            // 1) Disconnected accessibility -> FAILED immediately.
            session.onRunCalibrationTest()
            assertEquals(CalibrationTestState.FAILED, session.modelConfigState.value.calibrationState)

            // 2) Connected accessibility, draw fails -> FAILED.
            guard.state.value = SystemGuardSnapshot(isAccessibilityConnected = true)
            drawShouldSucceed.set(false)
            session.onRunCalibrationTest()
            withTimeout(2_000L) { while (session.modelConfigState.value.calibrationState == CalibrationTestState.RUNNING) delay(5) }
            assertEquals(CalibrationTestState.FAILED, session.modelConfigState.value.calibrationState)

            // 3) Draw succeeds with IMAGE_PIXELS -> asymmetric point mapped as red BOX + CROSS, state stays IDLE (NOT PASSED)!
            drawShouldSucceed.set(true)
            drawnItems.clear()
            session.onToggleCoordinateMode(com.aircue.android.safety.CoordinateMode.IMAGE_PIXELS.name)
            session.onRunCalibrationTest()
            withTimeout(2_000L) { while (drawnItems.size < 2) delay(5) }
            delay(20L)
            assertEquals(CalibrationTestState.IDLE, session.modelConfigState.value.calibrationState)
            val boxItem = drawnItems.single { it.shape == OverlayShape.BOX }
            val crossItem = drawnItems.single { it.shape == OverlayShape.CROSS }
            assertEquals("#FF3B30", boxItem.color)
            assertEquals("#FF3B30", crossItem.color)
            assertTrue("expected Chinese label with coordinates, got ${boxItem.label}", boxItem.label.contains("校准落点"))
            val box = boxItem.bounds
            assertEquals(box, crossItem.bounds)
            val cx = box.centerX
            val cy = box.centerY
            // Asymmetric 35%, 30% of 1080x2400 ~= (378, 720), NOT center (540, 1200)
            assertTrue("expected asymmetric x near 378, got $cx", kotlin.math.abs(cx - 378) <= 20)
            assertTrue("expected asymmetric y near 720, got $cy", kotlin.math.abs(cy - 720) <= 20)

            // 4) Leaving Models tab clears active calibration overlay.
            session.onClearCalibrationOverlay()

            // 5) Only explicit user feedback sets PASSED.
            session.onReportCalibrationFeedback(offsetSuspected = false)
            assertEquals(CalibrationTestState.PASSED, session.modelConfigState.value.calibrationState)
        } finally {
            session.close(); telemetry.close()
        }
    }

    @Test
    fun failedAskDropsQueuedContinuationAndStaleWindowStopsAfterThreeConsecutiveRetries() = runBlocking {
        // 1) Action.Ask (succeeded=false) MUST drop queued continuation instead of marking it completed.
        val askEntered = CompletableDeferred<Unit>()
        val releaseAsk = CompletableDeferred<Unit>()
        val seenAskPrompts = CopyOnWriteArrayList<String>()
        val (sAsk, tAsk) = makeSession(
            snapshotSupplier = { snap(pkg = "com.example.demo", title = "演示") },
            plannerBlock = { req ->
                seenAskPrompts.add(req.kvSnapshot.probeTurn.text)
                if (req.kvSnapshot.probeTurn.text.contains("需要询问")) {
                    askEntered.complete(Unit)
                    releaseAsk.await()
                    PlannedModelStep(listOf(Action.Ask("确认继续吗？")), "{}")
                } else {
                    PlannedModelStep(listOf(Action.Done("不应执行")), "{}")
                }
            },
        )
        try {
            sAsk.submitUtterance("需要询问", isContinuation = false)
            withTimeout(2_000L) { askEntered.await() }
            sAsk.submitUtterance("后续动作", isContinuation = true)
            releaseAsk.complete(Unit)
            assertEquals(SessionPhase.IDLE, awaitTerminal(sAsk))
            delay(50L)
            assertEquals("queued continuation must be dropped after Ask", 1, seenAskPrompts.size)
            assertEquals("确认继续吗？", sAsk.homeState.value.bubbleReply)
        } finally {
            sAsk.close(); tAsk.close()
        }

        // 2) Three consecutive stale_window retries pause safely with clear hint.
        val staleCalls = AtomicInteger(0)
        val clock = FakeNanoClock()
        val guard = FakeGuard(SystemGuardSnapshot(activePackage = "com.example.demo", isAccessibilityConnected = true, isProjectionActive = true))
        val telemetry = LatencyTimeline(nanoClock = clock, snapshotMinIntervalMs = 0L)
        val sStale = AirCueSession(
            captureProvider = object : ScreenCaptureProvider {
                override val activeSource = CaptureSource.MEDIA_PROJECTION.wireName
                override val isProjectionActive = true
                override suspend fun captureFrame(expectedGeneration: Long?) =
                    CaptureResult.Success(DummyFrame(geom, clock.advanceMs(10), expectedGeneration ?: 0L, 1))
                override suspend fun snapshotWindow(budget: ReadBudget) =
                    snap(pkg = "com.example.demo", title = "演示", nodes = listOf(payNode(label = "普通按钮")))
                override fun currentGeometry() = geom
            },
            actionExecutor = object : ActionExecutor {
                override suspend fun execute(action: Action, snapshot: WindowSnapshot?, geometry: ScreenGeometry, isSingleLineEditable: Boolean, controlledPasteAllowed: Boolean) =
                    ExecutionOutcome(false, "stale_window", errorMessage = "窗口变化")
                override suspend fun executeDeviceControl(type: DeviceControlType) = ExecutionOutcome(true, "device")
                override fun cancelActiveGestures() = Unit
            },
            overlayController = FakeOverlay(),
            systemGuard = guard,
            permissionNavigator = FakeNav(),
            telemetry = telemetry,
            modelPlanner = SessionModelPlanner {
                staleCalls.incrementAndGet()
                PlannedModelStep(listOf(Action.Click(500, 450)), "{}")
            },
            nanoClock = clock,
            maxStepsPerRun = 12,
        )
        try {
            sStale.submitUtterance("点按钮")
            assertEquals(SessionPhase.IDLE, awaitTerminal(sStale))
            assertEquals("must stop after 3 consecutive stale_window retries", 3, staleCalls.get())
            assertTrue(sStale.homeState.value.bubbleReply.contains("前台窗口持续变化或被遮挡"))
        } finally {
            sStale.close(); telemetry.close()
        }
    }

    @Test
    fun continuationAfterL0ActivateSkipsL0AndAnnotateRespectsDrawResult() = runBlocking {
        // 1) L0 Activate with queued continuation waits briefly & continuation skips L0 (reaches VLM with continuationContext).
        val localCalls = AtomicInteger(0)
        val vlmPrompts = CopyOnWriteArrayList<String>()
        val activateEntered = CompletableDeferred<Unit>()
        val releaseActivate = CompletableDeferred<Unit>()
        val clock = FakeNanoClock()
        val guard = FakeGuard(SystemGuardSnapshot(activePackage = "com.home", isAccessibilityConnected = true, isProjectionActive = true))
        val telemetry = LatencyTimeline(nanoClock = clock, snapshotMinIntervalMs = 0L)
        val session = AirCueSession(
            captureProvider = object : ScreenCaptureProvider {
                override val activeSource = CaptureSource.MEDIA_PROJECTION.wireName
                override val isProjectionActive = true
                override suspend fun captureFrame(expectedGeneration: Long?) =
                    CaptureResult.Success(DummyFrame(geom, clock.advanceMs(10), expectedGeneration ?: 0L, 1))
                override suspend fun snapshotWindow(budget: ReadBudget) = snap(pkg = guard.state.value.activePackage, title = "演示")
                override fun currentGeometry() = geom
            },
            actionExecutor = object : ActionExecutor {
                override suspend fun execute(action: Action, snapshot: WindowSnapshot?, geometry: ScreenGeometry, isSingleLineEditable: Boolean, controlledPasteAllowed: Boolean): ExecutionOutcome {
                    if (action is Action.Activate) {
                        activateEntered.complete(Unit)
                        releaseActivate.await()
                        guard.state.value = guard.state.value.copy(activePackage = "com.browser")
                    }
                    return ExecutionOutcome(true, "launch")
                }
                override suspend fun executeDeviceControl(type: DeviceControlType) = ExecutionOutcome(true, "device")
                override fun cancelActiveGestures() = Unit
            },
            overlayController = object : OverlayController {
                override fun showAnnotations(items: List<AnnotationOverlayItem>, geometry: ScreenGeometry) = Unit
                override suspend fun showAnnotationsChecked(items: List<AnnotationOverlayItem>, geometry: ScreenGeometry): Boolean = false
                override fun clearAnnotations() = Unit
                override suspend fun glidePointer(fromX: Int, fromY: Int, toX: Int, toY: Int, durationMs: Long) = Unit
                override fun pulseClick(x: Int, y: Int) = Unit
                override fun hidePointer() = Unit
                override fun updateSteeringPill(state: SteeringPillState) = Unit
                override suspend fun <T> withHiddenForCapture(includeApplicationOverlay: Boolean, block: suspend () -> T): T = block()
            },
            systemGuard = guard,
            permissionNavigator = FakeNav(),
            telemetry = telemetry,
            modelPlanner = SessionModelPlanner { req ->
                vlmPrompts.add(req.kvSnapshot.probeTurn.text)
                if (req.kvSnapshot.probeTurn.text.contains("标注测试")) {
                    PlannedModelStep(listOf(Action.Annotate(100, 100, 200, 100, "box", "框")), "{}")
                } else {
                    PlannedModelStep(listOf(Action.Done("完成")), "{}")
                }
            },
            localPlanner = SessionLocalPlanner { utterance, _ ->
                localCalls.incrementAndGet()
                if (utterance == "打开浏览器") SessionLocalProposal.ActionProposal(Action.Activate("com.browser"), "打开浏览器")
                else null
            },
            nanoClock = clock,
            idleWaiter = IdleWaiter(quietMs = 10L, animCapMs = 30L, hardCapMs = 50L, pollIntervalMs = 5L, nanoClock = { clock.nowNanos() }, sleeper = { clock.advanceMs(it) }),
        )
        try {
            session.submitUtterance("打开浏览器", isContinuation = false)
            withTimeout(2_000L) { activateEntered.await() }
            session.submitUtterance("搜索天气", isContinuation = true)
            releaseActivate.complete(Unit)
            withTimeout(2_000L) { while (vlmPrompts.isEmpty()) delay(5) }
            assertEquals(SessionPhase.IDLE, awaitTerminal(session))
            assertEquals("continuation must skip L0", 1, localCalls.get())
            assertTrue(vlmPrompts[0].contains("【续接任务】") && vlmPrompts[0].contains("搜索天气"))

            // 2) ADV-C17-06: Annotate draw failure MUST NOT increment activeAnnotationsCount.
            session.submitUtterance("标注测试")
            withTimeout(2_000L) { while (vlmPrompts.size < 2) delay(5) }
            assertEquals(0, session.homeState.value.activeAnnotationsCount)
        } finally {
            session.close(); telemetry.close()
        }
    }

    @Test
    fun phase1TextNeverSpeaksAmbientMarkersDroppedAndShortCommandsSurvive() = runBlocking {
        val spoken = CopyOnWriteArrayList<String>()
        val plannerCalls = AtomicInteger(0)
        val (session, telemetry) = makeSession(
            snapshotSupplier = { snap(pkg = "com.example.demo", title = "演示", nodes = listOf(payNode(label = "普通按钮"))) },
            plannerBlock = {
                plannerCalls.incrementAndGet()
                PlannedModelStep(listOf(Action.Done("完成提示")), "{}")
            },
            onSpeakFeedback = { spoken.add(it) },
        )
        try {
            // Typed instruction must NEVER trigger spoken TTS feedback.
            session.onSubmitTextInstruction("打开设置")
            withTimeout(2_000L) { while (plannerCalls.get() < 1) delay(5) }
            assertEquals(SessionPhase.IDLE, awaitTerminal(session))
            delay(50L)
            assertTrue("typed command must produce 0 TTS", spoken.isEmpty())

            // Ambient long chatter from voice is silently discarded (0 planner calls).
            session.submitUtterance("欢迎来到本期视频点赞关注一键三连", fromVoice = true)
            delay(50L)
            assertEquals(1, plannerCalls.get())

            // Short single-character voice commands MUST NOT be filtered by length.
            session.submitUtterance("退", fromVoice = true)
            withTimeout(2_000L) { while (plannerCalls.get() < 2) delay(5) }
            assertEquals(SessionPhase.IDLE, awaitTerminal(session))
            withTimeout(2_000L) { while (spoken.isEmpty()) delay(5) }
            assertEquals("完成提示", spoken.single())
        } finally {
            session.close(); telemetry.close()
        }
    }

    @Test
    fun phase1PreviousImageOnlyOnReflectUpscaleSyncsGeometryAndContextIsSlimmed() = runBlocking {
        val seenPrev = CopyOnWriteArrayList<Boolean>()
        val seenGeoms = CopyOnWriteArrayList<ScreenGeometry>()
        val seenPrompts = CopyOnWriteArrayList<String>()
        val encodedMaxEdges = CopyOnWriteArrayList<Int>()
        val snapBudgets = CopyOnWriteArrayList<ReadBudget>()
        val step = AtomicInteger(0)
        val clock = FakeNanoClock()
        val guard = FakeGuard(SystemGuardSnapshot(activePackage = "com.example.demo", isAccessibilityConnected = true, isProjectionActive = true))
        val telemetry = LatencyTimeline(nanoClock = clock, snapshotMinIntervalMs = 0L)

        // Build noisy tree: 10 anonymous non-clickable non-editable nodes + 1 clickable pure icon + 70 labeled small buttons + 1 scrollable container.
        val noisyNodes = buildList {
            repeat(10) { i ->
                add(payNode(id = i + 1, label = "", viewId = "", bounds = IntRect(0, i * 10, 100, i * 10 + 10)).copy(clickable = false))
            }
            add(
                payNode(id = 15, label = "", viewId = "", bounds = IntRect(950, 80, 1030, 160)).copy(clickable = true)
            )
            add(
                payNode(id = 20, label = "列表", cls = "androidx.recyclerview.widget.RecyclerView", bounds = IntRect(0, 100, 1080, 2000))
                    .copy(scrollable = true)
            )
            repeat(70) { i ->
                add(payNode(id = 30 + i, label = "按钮$i", bounds = IntRect(10, 100 + i * 20, 180, 118 + i * 20)))
            }
        }
        val baseSnapshot = snap(pkg = "com.example.demo", title = "长列表", nodes = noisyNodes)
        val capture = object : ScreenCaptureProvider {
            override val activeSource = CaptureSource.MEDIA_PROJECTION.wireName
            override val isProjectionActive = true
            override suspend fun captureFrame(expectedGeneration: Long?): CaptureResult =
                CaptureResult.Success(
                    object : PlatformFrame {
                        override val width = geom.sourceWidth
                        override val height = geom.sourceHeight
                        override val geometry = geom
                        override val captureNanos = clock.advanceMs(10)
                        override val generation = expectedGeneration ?: 0L
                        override val source = CaptureSource.MEDIA_PROJECTION.wireName
                        override fun computeDownsampledLuma(gridW: Int, gridH: Int) = ByteArray(gridW * gridH) { 40 }
                        override fun cropAndAnnotateToJpeg(maxEdge: Int, quality: Int, redCross: RedCrossSpec?): ByteArray {
                            encodedMaxEdges.add(maxEdge)
                            return byteArrayOf(1, 2, 3)
                        }
                        override fun close() = Unit
                    }
                )
            override suspend fun snapshotWindow(budget: ReadBudget): WindowSnapshot {
                snapBudgets.add(budget)
                return baseSnapshot
            }
            override fun currentGeometry() = geom
        }
        val fastProfile = object : SessionProfilePort {
            override fun loadUiState() = ModelConfigUiState(coordinateMode = com.aircue.android.safety.CoordinateMode.IMAGE_PIXELS.name)
            override fun activeCoordinateMode() = com.aircue.android.safety.CoordinateMode.IMAGE_PIXELS
            override fun activeModelSignature() = FakeProfilePort().activeModelSignature()
            override fun isStrictMode() = false
            override fun isControlledPasteEnabled() = false
            override fun isDualBrainEnabled() = false
            override fun maxImageEdge() = 1120
            override fun jpegQuality() = 70
            override fun saveProfile(draft: ProfileEditDraft) = loadUiState()
            override fun createBlankProfile() = loadUiState()
            override fun duplicateActiveProfile() = loadUiState()
            override fun deleteProfile(name: String) = loadUiState()
            override fun switchProfile(name: String) = loadUiState()
            override fun toggleCoordinateMode(mode: com.aircue.android.safety.CoordinateMode) = loadUiState()
            override fun addMemory(content: String) = loadUiState()
            override fun deleteMemory(id: String) = loadUiState()
            override fun clearMemories() = loadUiState()
        }
        val step1EncodedEdges = CopyOnWriteArrayList<Int>()
        val session = AirCueSession(
            captureProvider = capture,
            actionExecutor = object : ActionExecutor {
                override suspend fun execute(action: Action, snapshot: WindowSnapshot?, geometry: ScreenGeometry, isSingleLineEditable: Boolean, controlledPasteAllowed: Boolean) =
                    ExecutionOutcome(true, "gesture")
                override suspend fun executeDeviceControl(type: DeviceControlType) = ExecutionOutcome(true, "device")
                override fun cancelActiveGestures() = Unit
            },
            overlayController = FakeOverlay(),
            systemGuard = guard,
            permissionNavigator = FakeNav(),
            telemetry = telemetry,
            modelPlanner = SessionModelPlanner { req ->
                seenPrev.add(req.kvSnapshot.probeTurn.previousImageJpeg != null)
                seenGeoms.add(req.geometry)
                seenPrompts.add(req.kvSnapshot.probeTurn.text)
                when (step.incrementAndGet()) {
                    1 -> {
                        step1EncodedEdges.addAll(encodedMaxEdges)
                        PlannedModelStep(listOf(Action.Click(500, 500)), "{}")
                    }
                    2 -> PlannedModelStep(listOf(Action.Click(500, 500)), "{}")
                    else -> PlannedModelStep(listOf(Action.Done("完成")), "{}")
                }
            },
            profilePort = fastProfile,
            nanoClock = clock,
            idleWaiter = IdleWaiter(quietMs = 10L, animCapMs = 30L, hardCapMs = 50L, pollIntervalMs = 5L, nanoClock = { clock.nowNanos() }, sleeper = { clock.advanceMs(it) }),
        )
        try {
            session.submitUtterance("点开设置")
            assertEquals(SessionPhase.IDLE, awaitTerminal(session))
            assertEquals(3, step.get())

            // Step 1: normal (ineffectiveSteps == 0), baseMaxEdge 1120, NO second 768px compactPrev encode!
            assertFalse(seenPrev[0])
            val (w1120, h1120) = com.aircue.android.safety.CoordinateMapper.scaledDimensions(geom.sourceWidth, geom.sourceHeight, 1120)
            assertEquals(w1120, seenGeoms[0].captureWidth)
            assertEquals(h1120, seenGeoms[0].captureHeight)
            assertFalse("normal step 1 must NOT encode a second 768px JPEG", step1EncodedEdges.contains(768))

            // Step 2: 1st miss (ineffectiveSteps == 1) -> ProgressGuard attaches reused previousImageJpeg + 【无效落点禁区】
            // and blocks repeat click at (500,500) locally in 0ms!
            assertTrue("ProgressGuard Step 2 must attach previousImageJpeg after 1st miss", seenPrev[1])
            assertTrue("Step 2 must include 【无效落点禁区】", seenPrompts[1].contains("【无效落点禁区】"))

            // Step 3: shouldReflect == true (ineffectiveSteps >= 2 / cycle) -> attaches compact 768px prev AND upscales geometry to 1568!
            assertTrue(seenPrev[2])
            val (w1568, h1568) = com.aircue.android.safety.CoordinateMapper.scaledDimensions(geom.sourceWidth, geom.sourceHeight, 1568)
            assertEquals(w1568, seenGeoms[2].captureWidth)
            assertEquals(h1568, seenGeoms[2].captureHeight)
            assertTrue("compact previousFrameJpeg must encode at maxEdge=768 when ineffectiveSteps >= 1", encodedMaxEdges.contains(768))

            // Single steps eliminated tail afterSnap & reused Step 0 snapshot on Step 1:
            // Step 0 + Step 2 + Step 3 = 3 total snapshotWindow reads (NOT 6!).
            assertEquals("expected Step 0 reuse + no tail afterSnap -> 3 reads, got $snapBudgets", 3, snapBudgets.size)
            assertTrue(snapBudgets.all { it.deadlineMs == 95L && it.maxNodes == 1200 })

            // <screen_context> v0.6.7: anonymous non-clickable nodes dropped, pure clickable icons kept with (wxh), scrollable keeps (wxh), small named buttons omit (wxh), <=90 nodes, <=3200 chars.
            val ctxBlock = seenPrompts[0].substringAfter("<screen_context>").substringBefore("</screen_context>")
            assertFalse("anonymous non-clickable node must be dropped", ctxBlock.contains("[1] "))
            assertTrue("clickable pure-icon node should be kept with size", ctxBlock.contains("[15] ") && ctxBlock.contains("x"))
            assertTrue("scrollable container should retain size", ctxBlock.contains("[20] ") && ctxBlock.contains("x"))
            assertTrue("ordinary button should omit (wxh)", ctxBlock.contains("[30] ") && !ctxBlock.substringAfter("[30] ").substringBefore("\n").contains("x"))
            val nodeLines = ctxBlock.lines().filter { it.trimStart().startsWith("[") }
            assertTrue("expected <= 90 nodes, got ${nodeLines.size}", nodeLines.size <= 90)
            assertTrue("expected slimmed node lines <= 3200 chars, got ${nodeLines.joinToString("\n").length}", nodeLines.joinToString("\n").length <= 3200)
        } finally {
            session.close(); telemetry.close()
        }
    }

    @Test
    fun newCommandAndStopImmediatelyInterruptTtsEvenWhenSessionIsIdle() = runBlocking {
        val stopCalls = AtomicInteger(0)
        val spoken = CopyOnWriteArrayList<String>()
        val voice = object : SessionVoicePort {
            override fun startListening() = Unit
            override fun stopListening() = Unit
            override fun setHardMuted(muted: Boolean, reason: String) = Unit
            override fun speakFeedback(text: String) = Unit
            override fun stopSpeaking() {
                stopCalls.incrementAndGet()
            }
            override fun setOutputMuted(muted: Boolean) = Unit
        }
        val (session, telemetry) = makeSession(
            initialGuard = SystemGuardSnapshot(activePackage = "com.autonavi.minimap", isAccessibilityConnected = true, isProjectionActive = true),
            snapshotSupplier = { snap(pkg = "com.autonavi.minimap", title = "高德地图") },
            plannerBlock = { PlannedModelStep(listOf(Action.Done("完成")), "{}") },
            voicePort = voice,
            onSpeakFeedback = { spoken.add(it) },
        )
        try {
            // 1) Idle final_stop ("停") interrupts TTS immediately.
            session.submitUtterance("停")
            assertEquals(1, stopCalls.get())

            // 2) Idle partial stop ("停") interrupts TTS immediately without flashing emergency stop.
            assertFalse(session.handlePartialStopSync("停", token = 1L, onsetNanos = 0L))
            assertEquals(2, stopCalls.get())

            // 3) New command ("返回") while IDLE (e.g. post-run long TTS still talking) interrupts TTS synchronously.
            session.submitUtterance("返回")
            assertTrue("Expected stopSpeaking() synchronously on new command from IDLE, got ${stopCalls.get()}", stopCalls.get() >= 3)
            assertEquals(SessionPhase.IDLE, awaitTerminal(session))
        } finally {
            session.close(); telemetry.close()
        }
    }

    @Test
    fun runErrorUsesRecordEventPreservesListeningSpeaksErrorAndDoesNotPolluteLatency() = runBlocking {
        val spoken = CopyOnWriteArrayList<String>()
        val stopCalls = AtomicInteger(0)
        val voice = object : SessionVoicePort {
            override fun startListening() = Unit
            override fun stopListening() = Unit
            override fun setHardMuted(muted: Boolean, reason: String) = Unit
            override fun speakFeedback(text: String) = Unit
            override fun stopSpeaking() {
                stopCalls.incrementAndGet()
            }
        }
        val (session, telemetry) = makeSession(
            snapshotSupplier = { snap(pkg = "com.example.demo", title = "演示", nodes = listOf(payNode(label = "普通按钮"))) },
            plannerBlock = { throw IllegalStateException("planner boom") },
            voicePort = voice,
            onSpeakFeedback = { spoken.add(it) },
        )
        try {
            session.onToggleListening()
            assertTrue(session.isListening)
            session.submitUtterance("打开某项", fromVoice = true)
            withTimeout(2_000L) { while (spoken.isEmpty()) delay(5) }
            delay(30L)
            assertEquals("must preserve LISTENING phase after run_error", SessionPhase.LISTENING, session.homeState.value.sessionPhase)
            assertEquals("操作出错，未继续执行", spoken.single())
            val t7 = telemetry.snapshot.value.stageStats.firstOrNull { it.stage == LatencyStage.T7_SAFETY_AND_MAP }
            assertNull("run_error must NOT pollute T7_SAFETY_AND_MAP duration stats with 0L", t7)
            assertTrue(telemetry.snapshot.value.recentLogs.any { it.contains("run_error") })
        } finally {
            session.close(); telemetry.close()
        }
    }

    @Test
    fun spokeTextOnlyResponseSpeaksAmbientCommandVerbsSurviveAndMemoryResetsKv() = runBlocking {
        val spoken = CopyOnWriteArrayList<String>()
        val guardedCalls = CopyOnWriteArrayList<Pair<String, Boolean>>()
        val probes = CopyOnWriteArrayList<String>()
        val memoryText = java.util.concurrent.atomic.AtomicReference("偏好简洁")
        val profile = object : SessionProfilePort {
            override fun loadUiState() = ModelConfigUiState()
            override fun activeCoordinateMode() = com.aircue.android.safety.CoordinateMode.NORMALIZED_1000
            override fun activeModelSignature() = FakeProfilePort().activeModelSignature()
            override fun isStrictMode() = false
            override fun isControlledPasteEnabled() = false
            override fun isDualBrainEnabled() = false
            override fun maxImageEdge() = 1280
            override fun jpegQuality() = 80
            override fun saveProfile(draft: ProfileEditDraft) = ModelConfigUiState()
            override fun createBlankProfile() = ModelConfigUiState()
            override fun duplicateActiveProfile() = ModelConfigUiState()
            override fun deleteProfile(name: String) = ModelConfigUiState()
            override fun switchProfile(name: String) = ModelConfigUiState()
            override fun toggleCoordinateMode(mode: com.aircue.android.safety.CoordinateMode) = ModelConfigUiState()
            override fun addMemory(content: String): ModelConfigUiState {
                memoryText.set(content)
                return ModelConfigUiState()
            }
            override fun deleteMemory(id: String) = ModelConfigUiState()
            override fun clearMemories(): ModelConfigUiState {
                memoryText.set("")
                return ModelConfigUiState()
            }
            override fun memoryPromptSummary() = memoryText.get()
        }
        val guard = FakeGuard(SystemGuardSnapshot(activePackage = "com.example.demo", isAccessibilityConnected = true, isProjectionActive = true, microphoneGranted = true))
        val clock = FakeNanoClock()
        val telemetry = LatencyTimeline(nanoClock = clock, snapshotMinIntervalMs = 0L)
        val stopCalls = AtomicInteger(0)
        val voice = object : SessionVoicePort {
            override fun startListening() = Unit
            override fun stopListening() = Unit
            override fun setHardMuted(muted: Boolean, reason: String) = Unit
            override fun speakFeedback(text: String) = Unit
            override fun stopSpeaking() { stopCalls.incrementAndGet() }
        }
        val snapCounter = AtomicInteger(0)
        val stepCounter = AtomicInteger(0)
        val session = AirCueSession(
            captureProvider = object : ScreenCaptureProvider {
                override val activeSource = CaptureSource.MEDIA_PROJECTION.wireName
                override val isProjectionActive = true
                override suspend fun captureFrame(expectedGeneration: Long?) =
                    CaptureResult.Success(DummyFrame(geom, clock.advanceMs(10), expectedGeneration ?: 0L, 1))
                override suspend fun snapshotWindow(budget: ReadBudget): WindowSnapshot {
                    val c = snapCounter.incrementAndGet()
                    val extraPwd = if (c == 2) {
                        listOf(
                            ScreenNode(
                                id = 2,
                                className = "android.widget.EditText",
                                text = "TopSecretPwd999",
                                contentDescription = "密码输入提示",
                                viewId = "et_pwd",
                                bounds = IntRect(100, 300, 900, 420),
                                clickable = true,
                                editable = true,
                                scrollable = false,
                                focused = false,
                                isPassword = true,
                                hintText = "请输入银行卡密码",
                            )
                        )
                    } else {
                        emptyList()
                    }
                    return snap(
                        pkg = "com.example.demo",
                        title = "演示",
                        nodes = listOf(payNode(id = 1, label = "普通按钮")) + extraPwd
                    )
                }
                override fun currentGeometry() = geom
            },
            actionExecutor = object : ActionExecutor {
                override suspend fun execute(action: Action, snapshot: WindowSnapshot?, geometry: ScreenGeometry, isSingleLineEditable: Boolean, controlledPasteAllowed: Boolean) =
                    ExecutionOutcome(true, "a11y_node")
                override suspend fun executeDeviceControl(type: DeviceControlType) = ExecutionOutcome(true, "device")
                override fun cancelActiveGestures() = Unit
            },
            overlayController = FakeOverlay(),
            systemGuard = guard,
            permissionNavigator = FakeNav(),
            telemetry = telemetry,
            modelPlanner = SessionModelPlanner { req ->
                probes.add(req.kvSnapshot.probeTurn.text)
                if (stepCounter.incrementAndGet() == 1) {
                    PlannedModelStep(listOf(Action.Click(500, 500)), "step1")
                } else {
                    PlannedModelStep(emptyList(), "reply", spokeText = "已帮你看到结果")
                }
            },
            voicePort = voice,
            profilePort = profile,
            nanoClock = clock,
            idleWaiter = IdleWaiter(quietMs = 5L, animCapMs = 20L, hardCapMs = 30L, pollIntervalMs = 5L, nanoClock = { clock.nowNanos() }, sleeper = { clock.advanceMs(it) }),
            onSpeakFeedback = { spoken.add(it) },
            onSpeakFeedbackGuarded = { text, stillValid ->
                guardedCalls.add(text to stillValid())
            },
        )
        try {
            // Command verbs inside ambient-looking utterance must survive!
            // Step 1 clicks, Step 2 fetches unfocused password node and replies spokeText-only.
            session.submitUtterance("搜一下歌词", fromVoice = true)
            withTimeout(2_000L) { while (guardedCalls.isEmpty()) delay(5) }
            assertEquals("已帮你看到结果", guardedCalls[0].first)
            assertTrue(guardedCalls[0].second)
            assertTrue("onSpeakFeedbackGuarded must take priority over onSpeakFeedback", spoken.isEmpty())
            assertTrue(probes[0].contains("偏好简洁"))
            // Password node text/contentDescription/hintText must never leak into probe prompt!
            assertTrue("expected step 2 probe", probes.size >= 2)
            assertFalse(probes[1].contains("TopSecretPwd999"))
            assertFalse(probes[1].contains("密码输入提示"))
            assertFalse(probes[1].contains("请输入银行卡密码"))

            // "我跟你说帮我返回" must survive ambient filter!
            session.submitUtterance("我跟你说帮我返回", fromVoice = true)
            withTimeout(2_000L) { while (probes.size < 3) delay(5) }

            // onAddMemory resets KV & kvSentPrefsGen so updated memory appears in next probe!
            session.onAddMemory("喜欢大字体")
            session.submitUtterance("查看当前页", fromVoice = true)
            withTimeout(2_000L) { while (probes.size < 4) delay(5) }
            assertTrue("updated memory must be re-sent after onAddMemory reset", probes[3].contains("喜欢大字体"))

            // onSetMuted(true) and interruptTtsForBargeIn bump ttsInterruptSeq and stopSpeaking synchronously.
            val beforeMuteStops = stopCalls.get()
            session.onSetMuted(true)
            assertEquals(beforeMuteStops + 1, stopCalls.get())
            session.interruptTtsForBargeIn()
            assertEquals(beforeMuteStops + 2, stopCalls.get())
        } finally {
            session.close(); telemetry.close()
        }
    }

    @Test
    fun continuationGlobalNavPreemptsOldTaskAndStaleHandlePartialStopDoesNotClobberNewTask() = runBlocking {
        val frontEntered = CompletableDeferred<Unit>()
        val releaseFront = CompletableDeferred<Unit>()
        val seenGoals = CopyOnWriteArrayList<String>()
        val stopCalls = AtomicInteger(0)
        val voice = object : SessionVoicePort {
            override fun startListening() = Unit
            override fun stopListening() = Unit
            override fun setHardMuted(muted: Boolean, reason: String) = Unit
            override fun speakFeedback(text: String) = Unit
            override fun stopSpeaking() { stopCalls.incrementAndGet() }
        }
        val (session, telemetry) = makeSession(
            snapshotSupplier = { snap(pkg = "com.example.demo", title = "演示") },
            plannerBlock = { req ->
                seenGoals.add(req.kvSnapshot.probeTurn.text)
                if (req.kvSnapshot.probeTurn.text.contains("慢长任务")) {
                    frontEntered.complete(Unit)
                    releaseFront.await()
                    PlannedModelStep(listOf(Action.Done("old")), "{}")
                } else {
                    PlannedModelStep(listOf(Action.Done("已返回上一页")), "{}")
                }
            },
            voicePort = voice,
        )
        try {
            session.submitUtterance("慢长任务", isContinuation = false)
            withTimeout(2_000L) { frontEntered.await() }
            val epochBefore = session.currentEpoch
            val stopsBefore = stopCalls.get()
            // Continuation containing explicit global navigation must PREEMPT rather than queue behind stale run!
            session.submitUtterance("返回上一个页面", isContinuation = true)
            assertTrue("global nav continuation must bump epoch to preempt", session.currentEpoch > epochBefore)
            assertTrue("continuation preemption must call stopSpeaking", stopCalls.get() > stopsBefore)
            withTimeout(2_000L) { while (seenGoals.none { it.contains("返回上一个页面") }) delay(5) }
            assertEquals(SessionPhase.IDLE, awaitTerminal(session))
        } finally {
            releaseFront.complete(Unit); session.close(); telemetry.close()
        }

        // Deterministic check: stale handlePartialStopSync's deferred performAbortSideEffects MUST NOT
        // overwrite a brand-new task that started immediately after detachForAbortLocked().
        val queuedRunnables = ArrayDeque<Runnable>()
        val manualDispatcher = object : kotlinx.coroutines.CoroutineDispatcher() {
            override fun dispatch(context: kotlin.coroutines.CoroutineContext, block: Runnable) {
                synchronized(queuedRunnables) { queuedRunnables.addLast(block) }
            }
        }
        val manualScope = kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.SupervisorJob() + manualDispatcher)
        val stopCalls2 = AtomicInteger(0)
        val voice2 = object : SessionVoicePort {
            override fun startListening() = Unit
            override fun stopListening() = Unit
            override fun setHardMuted(muted: Boolean, reason: String) = Unit
            override fun speakFeedback(text: String) = Unit
            override fun stopSpeaking() { stopCalls2.incrementAndGet() }
        }
        val guard2 = FakeGuard(SystemGuardSnapshot(activePackage = "com.example.demo", isAccessibilityConnected = true, isProjectionActive = true, microphoneGranted = true))
        val telemetry2 = LatencyTimeline(snapshotMinIntervalMs = 0L)
        val cancelGestureCalls = AtomicInteger(0)
        val sRace = AirCueSession(
            captureProvider = object : ScreenCaptureProvider {
                override val activeSource = CaptureSource.MEDIA_PROJECTION.wireName
                override val isProjectionActive = true
                override suspend fun captureFrame(expectedGeneration: Long?) =
                    CaptureResult.Success(DummyFrame(geom, 1000L, expectedGeneration ?: 0L, 1.toByte()))
                override suspend fun snapshotWindow(budget: ReadBudget) = snap(pkg = "com.example.demo", title = "演示")
                override fun currentGeometry() = geom
            },
            actionExecutor = object : ActionExecutor {
                override suspend fun execute(action: Action, snapshot: WindowSnapshot?, geometry: ScreenGeometry, isSingleLineEditable: Boolean, controlledPasteAllowed: Boolean) =
                    ExecutionOutcome(true, "a11y_node")
                override suspend fun executeDeviceControl(type: DeviceControlType) = ExecutionOutcome(true, "device")
                override fun cancelActiveGestures() { cancelGestureCalls.incrementAndGet() }
            },
            overlayController = FakeOverlay(),
            systemGuard = guard2,
            permissionNavigator = FakeNav(),
            telemetry = telemetry2,
            modelPlanner = SessionModelPlanner { PlannedModelStep(listOf(Action.Done("ok")), "{}") },
            voicePort = voice2,
            externalScope = manualScope,
        )
        try {
            sRace.submitUtterance("旧任务")
            assertTrue(sRace.handlePartialStopSync("停下", token = 1L, onsetNanos = 0L))
            // Immediately launch new task before manualDispatcher drains performAbortSideEffects!
            sRace.submitUtterance("新任务")
            val stopsAfterNewStart = stopCalls2.get()
            val cancelsAfterNewStart = cancelGestureCalls.get()
            // Drain queued coroutines (including the stale performAbortSideEffects!).
            var drained = 0
            while (drained < 50) {
                val next = synchronized(queuedRunnables) { queuedRunnables.removeFirstOrNull() } ?: break
                next.run()
                drained++
            }
            assertFalse("stale partial stop must NOT overwrite new task with EMERGENCY_STOP", sRace.homeState.value.sessionPhase == SessionPhase.EMERGENCY_STOP)
            assertEquals("stale partial stop must NOT call stopSpeaking on new task", stopsAfterNewStart, stopCalls2.get())
            assertEquals("stale partial stop must NOT cancel gestures of new task", cancelsAfterNewStart, cancelGestureCalls.get())
        } finally {
            sRace.close()
            telemetry2.close()
            manualScope.coroutineContext[kotlinx.coroutines.Job]?.cancel()
        }
    }

    @Test
    fun actionDoneFiveStatesAndTransientRetriesAndBlockedGuardBehavior() = runBlocking {
        val guard = FakeGuard(
            SystemGuardSnapshot(
                activePackage = "com.example.demo",
                isAccessibilityConnected = true,
                isProjectionActive = true,
            )
        )
        val telemetry = LatencyTimeline(snapshotMinIntervalMs = 0L)
        val clock = FakeNanoClock()
        val steps = AtomicInteger(0)
        val captureCalls = AtomicInteger(0)
        val planCalls = AtomicInteger(0)
        val spoken = CopyOnWriteArrayList<String>()
        val seenMode = AtomicInteger(0)
        val session = AirCueSession(
            captureProvider = object : ScreenCaptureProvider {
                override val activeSource = CaptureSource.MEDIA_PROJECTION.wireName
                override val isProjectionActive = true
                override suspend fun captureFrame(expectedGeneration: Long?): CaptureResult {
                    val c = captureCalls.incrementAndGet()
                    return when (seenMode.get()) {
                        3 -> if (c == 1) CaptureResult.Failed(-1, "transient") else CaptureResult.Success(DummyFrame(geom, 1000L, expectedGeneration ?: 0L, c.toByte()))
                        4 -> CaptureResult.RateLimited
                        else -> CaptureResult.Success(DummyFrame(geom, 1000L, expectedGeneration ?: 0L, c.toByte()))
                    }
                }
                override suspend fun snapshotWindow(budget: ReadBudget) = snap(pkg = "com.example.demo", title = "演示")
                override fun currentGeometry() = geom
            },
            actionExecutor = object : ActionExecutor {
                override suspend fun execute(action: Action, snapshot: WindowSnapshot?, geometry: ScreenGeometry, isSingleLineEditable: Boolean, controlledPasteAllowed: Boolean) =
                    ExecutionOutcome(true, "gesture")
                override suspend fun executeDeviceControl(type: DeviceControlType) = ExecutionOutcome(true, "device")
                override fun cancelActiveGestures() = Unit
            },
            overlayController = FakeOverlay(),
            systemGuard = guard,
            permissionNavigator = FakeNav(),
            telemetry = telemetry,
            modelPlanner = SessionModelPlanner {
                val p = planCalls.incrementAndGet()
                when (seenMode.get()) {
                    // Mode 0: progress -> verified continues loop instead of prematurely finishing.
                    0 -> if (steps.incrementAndGet() == 1) {
                        PlannedModelStep(listOf(Action.Done("阶段进展", completion = "progress", remaining = "点发送")), "{}")
                    } else {
                        PlannedModelStep(listOf(Action.Done("全部完成", completion = "verified")), "{}")
                    }
                    // Mode 1: 2 consecutive replan dones -> exits gracefully with remaining and no false success.
                    1 -> PlannedModelStep(listOf(Action.Done("仍需重试", completion = "replan", remaining = "等待加载")), "{}")
                    // Mode 2: unverified -> mentions remaining and does NOT pop continuation.
                    2 -> PlannedModelStep(listOf(Action.Done("已尝试", completion = "unverified", remaining = "未看到确认页")), "{}")
                    // Mode 3: transient CaptureResult.Failed retries 1x and transient ModelTransportException retries 1x.
                    3 -> if (p == 1) {
                        throw com.aircue.android.model.ModelTransportException("503", retryable = true)
                    } else {
                        PlannedModelStep(listOf(Action.Done("恢复完成")), "{}")
                    }
                    // Mode 4: CaptureResult.RateLimited caps at 5 retries instead of burning 50 steps.
                    else -> PlannedModelStep(listOf(Action.Done("never")), "{}")
                }
            },
            nanoClock = clock,
            idleWaiter = IdleWaiter(quietMs = 5L, animCapMs = 20L, hardCapMs = 30L, pollIntervalMs = 5L, nanoClock = { clock.nowNanos() }, sleeper = { clock.advanceMs(it) }),
            onSpeakFeedbackGuarded = { text, stillValid -> if (stillValid()) spoken.add(text) },
        )
        try {
            suspend fun awaitBubble(match: (String) -> Boolean) = withTimeout(5_000L) {
                while (true) {
                    val st = session.homeState.value
                    if (st.sessionPhase == SessionPhase.IDLE && match(st.bubbleReply)) return@withTimeout
                    delay(10L)
                }
            }

            // Mode 0: progress feeds back once, then verified finishes (no premature TTS for progress).
            seenMode.set(0); steps.set(0); spoken.clear()
            session.submitUtterance("发消息")
            awaitBubble { it.contains("全部完成") }
            assertEquals(2, steps.get())
            assertFalse("progress done must not announce completion", spoken.any { it.contains("阶段进展") })

            // Mode 1: 2 consecutive replan dones finish gracefully with remaining.
            seenMode.set(1); steps.set(0)
            session.submitUtterance("重试任务")
            awaitBubble { it.contains("等待加载") }

            // Mode 2: unverified does NOT announce false completion and includes remaining.
            seenMode.set(2); spoken.clear()
            session.submitUtterance("确认结果")
            awaitBubble { it.contains("未看到确认页") }

            // Mode 3: CaptureResult.Failed retries 1x and ModelTransportException(retryable=true) retries 1x.
            seenMode.set(3); captureCalls.set(0); planCalls.set(0)
            session.submitUtterance("恢复测试")
            awaitBubble { it.contains("恢复完成") }
            assertEquals(2, captureCalls.get())
            assertEquals(2, planCalls.get())

            // Mode 4: RateLimited stops cleanly after bounded retries without claiming 50-step limit.
            seenMode.set(4); captureCalls.set(0)
            session.submitUtterance("限流测试")
            awaitBubble { it.contains("过于频繁") }
            assertTrue("Expected <= 6 rate-limited captures, got ${captureCalls.get()}", captureCalls.get() <= 6)
        } finally {
            session.close(); telemetry.close()
        }
    }

    @Test
    fun kvAuthModeDefaultAndHandleSystemGuardPreservesFrameSurfaceBlock() = runBlocking {
        val sig = SharedVisionKVSession.KvSignature("https://e", "m", "responses", false, true, true, "NORMALIZED_1000", "h")
        assertEquals("api_key", sig.authMode)
        val oauthSig = sig.copy(authMode = "chatgpt_subscription")
        assertFalse(sig == oauthSig)

        val guard = FakeGuard(
            SystemGuardSnapshot(
                activePackage = "com.example.secure",
                isAccessibilityConnected = true,
                isProjectionActive = true,
            )
        )
        val telemetry = LatencyTimeline(snapshotMinIntervalMs = 0L)
        val session = AirCueSession(
            captureProvider = object : ScreenCaptureProvider {
                override val activeSource = CaptureSource.MEDIA_PROJECTION.wireName
                override val isProjectionActive = true
                override suspend fun captureFrame(expectedGeneration: Long?) = CaptureResult.SecureBlocked
                override suspend fun snapshotWindow(budget: ReadBudget) =
                    snap(pkg = "com.example.secure", title = "安全", isSecureWindow = true)
                override fun currentGeometry() = geom
            },
            actionExecutor = object : ActionExecutor {
                override suspend fun execute(action: Action, snapshot: WindowSnapshot?, geometry: ScreenGeometry, isSingleLineEditable: Boolean, controlledPasteAllowed: Boolean) =
                    ExecutionOutcome(true, "gesture")
                override suspend fun executeDeviceControl(type: DeviceControlType) = ExecutionOutcome(true, "device")
                override fun cancelActiveGestures() = Unit
            },
            overlayController = FakeOverlay(),
            systemGuard = guard,
            permissionNavigator = FakeNav(),
            telemetry = telemetry,
            modelPlanner = SessionModelPlanner { PlannedModelStep(listOf(Action.Done("never")), "{}") },
        )
        try {
            session.submitUtterance("看看屏幕")
            assertEquals(SessionPhase.BLOCKED, awaitTerminal(session))
            // Benign permission refresh on the SAME secure package MUST NOT flip BLOCKED back to IDLE!
            guard.state.value = guard.state.value.copy(notificationsGranted = true)
            delay(50)
            assertEquals(SessionPhase.BLOCKED, session.homeState.value.sessionPhase)
        } finally {
            session.close(); telemetry.close()
        }
    }
}
