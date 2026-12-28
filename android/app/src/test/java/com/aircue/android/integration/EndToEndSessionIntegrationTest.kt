package com.aircue.android.integration

import com.aircue.android.engine.ActionExecutor
import com.aircue.android.engine.AirCueSession
import com.aircue.android.engine.AnnotationOverlayItem
import com.aircue.android.engine.CaptureResult
import com.aircue.android.engine.DeviceControlType
import com.aircue.android.engine.ExecutionOutcome
import com.aircue.android.engine.IdleWaiter
import com.aircue.android.engine.ModelStepRequest
import com.aircue.android.engine.OverlayController
import com.aircue.android.engine.PermissionAction
import com.aircue.android.engine.PermissionNavigator
import com.aircue.android.engine.PlannedModelStep
import com.aircue.android.engine.ScreenCaptureProvider
import com.aircue.android.engine.SessionModelPlanner
import com.aircue.android.engine.SessionPhase
import com.aircue.android.engine.SessionVoicePort
import com.aircue.android.engine.SharedVisionKVSession
import com.aircue.android.engine.SteeringPillState
import com.aircue.android.engine.SystemGuardListener
import com.aircue.android.engine.SystemGuardSnapshot
import com.aircue.android.safety.Action
import com.aircue.android.safety.CoordinateMapper
import com.aircue.android.safety.IntRect
import com.aircue.android.safety.PlatformFrame
import com.aircue.android.safety.ReadBudget
import com.aircue.android.safety.RedCrossSpec
import com.aircue.android.safety.ScreenGeometry
import com.aircue.android.safety.ScreenNode
import com.aircue.android.safety.WindowSnapshot
import com.aircue.android.telemetry.CaptureSource
import com.aircue.android.telemetry.LatencyStage
import com.aircue.android.telemetry.LatencyTimeline
import com.aircue.android.telemetry.NanoClock
import com.aircue.android.ui.state.stageChineseLabel
import com.aircue.android.ui.state.stageShortCode
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.util.Collections
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

/**
 * Pure-JVM end-to-end closed-loop integration tests verifying:
 * AirCueSession -> DestructiveGuard/ActionValidator -> ActionExecutor -> IdleWaiter -> LatencyTimeline.
 */
class EndToEndSessionIntegrationTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private class FakeNanoClock(startNanos: Long = 1_000_000_000L) : NanoClock {
        private val now = AtomicLong(startNanos)
        override fun nowNanos(): Long = now.get()
        fun advanceMs(ms: Long): Long = now.addAndGet(ms * 1_000_000L)
    }

    private class TrackedFrame(
        val tracker: AtomicInteger,
        override val geometry: ScreenGeometry,
        override val captureNanos: Long,
        override val generation: Long,
        val lumaFill: Byte = 40,
        override val source: String = CaptureSource.MEDIA_PROJECTION.wireName,
    ) : PlatformFrame {
        override val width: Int = geometry.sourceWidth
        override val height: Int = geometry.sourceHeight
        val closeCount = AtomicInteger(0)
        val lastRedCross = CopyOnWriteArrayList<RedCrossSpec>()

        init {
            tracker.incrementAndGet()
        }

        override fun computeDownsampledLuma(gridW: Int, gridH: Int): ByteArray =
            ByteArray(gridW * gridH) { lumaFill }

        override fun cropAndAnnotateToJpeg(maxEdge: Int, quality: Int, redCross: RedCrossSpec?): ByteArray {
            if (redCross != null) lastRedCross.add(redCross)
            return ByteArray(64) { 1 }
        }

        override fun close() {
            if (closeCount.incrementAndGet() == 1) {
                tracker.decrementAndGet()
            }
        }
    }

    private class FakeSystemGuard(initial: SystemGuardSnapshot) : SystemGuardListener {
        override val state = MutableStateFlow(initial)
        override val uiChangeCount = MutableStateFlow(0L)
        override fun refreshPermissions() = Unit
        override fun startProjectionRequest() = Unit
        override fun startVoiceForegroundService(): Boolean = true
        override fun stopVoiceForegroundService() = Unit
        override fun stopProjectionForegroundService() = Unit
    }

    private class FakeOverlay : OverlayController {
        val annotations = CopyOnWriteArrayList<List<AnnotationOverlayItem>>()
        val clearedCount = AtomicInteger(0)
        val lastPill = MutableStateFlow(SteeringPillState())
        override fun showAnnotations(items: List<AnnotationOverlayItem>, geometry: ScreenGeometry) {
            annotations.add(items)
        }
        override fun clearAnnotations() {
            clearedCount.incrementAndGet()
        }
        override suspend fun glidePointer(fromX: Int, fromY: Int, toX: Int, toY: Int, durationMs: Long) = Unit
        override fun pulseClick(x: Int, y: Int) = Unit
        override fun hidePointer() = Unit
        override fun updateSteeringPill(state: SteeringPillState) {
            lastPill.value = state
        }
        override suspend fun <T> withHiddenForCapture(includeApplicationOverlay: Boolean, block: suspend () -> T): T =
            block()
    }

    private class FakePermissionNav : PermissionNavigator {
        override fun perform(action: PermissionAction) = Unit
        override fun copyTextToClipboard(text: String) = Unit
    }

    private class RecordingVoicePort : SessionVoicePort {
        val stopSpeakingCalls = AtomicInteger(0)
        val hardMuted = AtomicBoolean(false)
        override fun startListening() = Unit
        override fun stopListening() = Unit
        override fun setHardMuted(muted: Boolean, reason: String) {
            hardMuted.set(muted)
        }
        override fun speakFeedback(text: String) = Unit
        override fun stopSpeaking() {
            stopSpeakingCalls.incrementAndGet()
        }
    }

    private class TestFixture(
        logDir: java.io.File,
        initialGuard: SystemGuardSnapshot = SystemGuardSnapshot(
            activePackage = "com.example.demo",
            activeActivity = "MainActivity",
            activeWindowTitle = "演示应用",
            isAccessibilitySettingOn = true,
            isAccessibilityConnected = true,
            isProjectionActive = true,
            overlayGranted = true,
            microphoneGranted = true,
            notificationsGranted = true,
        ),
        val plannerBlock: suspend (ModelStepRequest) -> PlannedModelStep,
        val execBlock: suspend (Action, WindowSnapshot?, ScreenGeometry) -> ExecutionOutcome = { _, _, _ ->
            ExecutionOutcome(dispatched = true, path = "a11y_node")
        },
        val snapshotSupplier: () -> WindowSnapshot? = { defaultSettingsSnapshot() },
        val confirmTimeoutMs: Long = 5_000L,
        val maxStepsPerRun: Int = 6,
    ) {
        val clock = FakeNanoClock()
        val openFrames = AtomicInteger(0)
        val captureCalls = AtomicInteger(0)
        val activeExecs = AtomicInteger(0)
        val maxConcurrentExecs = AtomicInteger(0)
        val cancelGesturesCalls = AtomicInteger(0)
        val executedActions = CopyOnWriteArrayList<Pair<Action, WindowSnapshot?>>()
        val capturedFrames = CopyOnWriteArrayList<TrackedFrame>()
        val overlay = FakeOverlay()
        val guard = FakeSystemGuard(initialGuard)
        val voice = RecordingVoicePort()
        val geometry = ScreenGeometry(
            captureWidth = 574,
            captureHeight = 1274,
            sourceWidth = 1080,
            sourceHeight = 2400,
            screenWidth = 1080,
            screenHeight = 2400,
            contentRect = IntRect(0, 0, 1080, 2400),
            rotation = 0,
            geometryEpoch = 1L,
        )
        val telemetry = LatencyTimeline(
            logDirectory = logDir,
            nanoClock = clock,
            ioDispatcher = Dispatchers.Default,
            snapshotMinIntervalMs = 0L,
        )
        val sharedKv = SharedVisionKVSession()
        val captureProvider = object : ScreenCaptureProvider {
            override val activeSource: String = CaptureSource.MEDIA_PROJECTION.wireName
            override val isProjectionActive: Boolean = true
            override suspend fun captureFrame(expectedGeneration: Long?): CaptureResult {
                captureCalls.incrementAndGet()
                val f = TrackedFrame(
                    tracker = openFrames,
                    geometry = geometry,
                    captureNanos = clock.advanceMs(25L),
                    generation = expectedGeneration ?: 0L,
                )
                capturedFrames.add(f)
                return CaptureResult.Success(f)
            }
            override suspend fun snapshotWindow(budget: ReadBudget): WindowSnapshot? = snapshotSupplier()
            override fun currentGeometry(): ScreenGeometry = geometry
        }
        val executor = object : ActionExecutor {
            override suspend fun execute(
                action: Action,
                snapshot: WindowSnapshot?,
                geometry: ScreenGeometry,
                isSingleLineEditable: Boolean,
                controlledPasteAllowed: Boolean,
            ): ExecutionOutcome {
                val nowActive = activeExecs.incrementAndGet()
                maxConcurrentExecs.accumulateAndGet(nowActive, ::maxOf)
                executedActions.add(action to snapshot)
                return try {
                    execBlock(action, snapshot, geometry)
                } finally {
                    activeExecs.decrementAndGet()
                }
            }
            override suspend fun executeDeviceControl(type: DeviceControlType): ExecutionOutcome =
                ExecutionOutcome(true, "device")
            override fun cancelActiveGestures() {
                cancelGesturesCalls.incrementAndGet()
            }
        }
        val session = AirCueSession(
            captureProvider = captureProvider,
            actionExecutor = executor,
            overlayController = overlay,
            systemGuard = guard,
            permissionNavigator = FakePermissionNav(),
            telemetry = telemetry,
            modelPlanner = SessionModelPlanner { req ->
                clock.advanceMs(40L)
                plannerBlock(req)
            },
            voicePort = voice,
            nanoClock = clock,
            workerDispatcher = Dispatchers.Default,
            maxStepsPerRun = maxStepsPerRun,
            confirmTimeoutMs = confirmTimeoutMs,
            idleWaiter = IdleWaiter(
                quietMs = 40L,
                animCapMs = 120L,
                hardCapMs = 200L,
                pollIntervalMs = 20L,
                nanoClock = { clock.nowNanos() },
                sleeper = { ms -> clock.advanceMs(ms) },
            ),
            sharedKv = sharedKv,
        )

        fun close() {
            session.close()
            telemetry.close()
        }
    }

    private val inProgressMessages = setOf(
        "",
        "正在分析指令…",
        "规划下一步…",
        "反思校准中…",
        "正在执行操作…",
        "已切换至新指令",
    )

    private suspend fun awaitIdleOrBlocked(
        session: AirCueSession,
        timeoutMs: Long = 3_000L,
        requireTerminalReply: Boolean = true,
    ): SessionPhase = try {
        withTimeout(timeoutMs) {
            while (true) {
                val st = session.homeState.value
                val phaseDone = st.sessionPhase == SessionPhase.IDLE || st.sessionPhase == SessionPhase.BLOCKED
                val replyDone = !requireTerminalReply || st.bubbleReply !in inProgressMessages
                if (phaseDone && replyDone) {
                    return@withTimeout st.sessionPhase
                }
                delay(10L)
            }
            @Suppress("UNREACHABLE_CODE")
            SessionPhase.IDLE
        }
    } catch (e: kotlinx.coroutines.TimeoutCancellationException) {
        val st = session.homeState.value
        throw AssertionError("Timed out after ${timeoutMs}ms: phase=${st.sessionPhase}, bubbleReply='${st.bubbleReply}', flash='${st.flashMessage}'", e)
    }

    @Test
    fun normalClosedLoopRecordsTimelineStagesClosesFramesAndHonorsUsageContract() = runBlocking {
        val stepCount = AtomicInteger(0)
        val fixture = TestFixture(
            logDir = tempFolder.newFolder("normal_loop"),
            plannerBlock = {
                when (stepCount.incrementAndGet()) {
                    1 -> PlannedModelStep(
                        actions = listOf(Action.Click(x = 500, y = 400)),
                        rawAssistantReply = """{"kind":"click","x":500,"y":400}""",
                        promptTokens = 1000L,
                        completionTokens = 50L,
                        cachedPromptTokens = 500L,
                        usageAvailable = true,
                        ttftMs = 120L,
                    )
                    else -> PlannedModelStep(
                        actions = listOf(Action.Done("已打开蓝牙")),
                        rawAssistantReply = """{"kind":"done","summary":"已打开蓝牙"}""",
                        usageAvailable = false,
                    )
                }
            },
        )
        try {
            fixture.session.submitUtterance("打开蓝牙")
            val finalPhase = awaitIdleOrBlocked(fixture.session)
            assertEquals(SessionPhase.IDLE, finalPhase)
            assertEquals(1, fixture.executedActions.size)
            assertEquals(Action.Click(500, 400), fixture.executedActions.first().first)
            assertEquals("Every captured PlatformFrame must be closed", 0, fixture.openFrames.get())
            assertTrue(fixture.capturedFrames.all { it.closeCount.get() == 1 })

            val snap = fixture.telemetry.snapshot.value
            val recordedStages = snap.stageStats.map { it.stage }.toSet()
            assertTrue("Missing T4_CAPTURE_SCREEN in $recordedStages", LatencyStage.T4_CAPTURE_SCREEN in recordedStages)
            assertTrue("Missing T5_RESIZE_ANNOTATE_ENCODE in $recordedStages", LatencyStage.T5_RESIZE_ANNOTATE_ENCODE in recordedStages)
            assertTrue("Missing T6_MODEL_TTFT in $recordedStages", LatencyStage.T6_MODEL_TTFT in recordedStages)
            assertTrue("Missing T6_MODEL_TOTAL in $recordedStages", LatencyStage.T6_MODEL_TOTAL in recordedStages)
            assertTrue("Missing T7_SAFETY_AND_MAP in $recordedStages", LatencyStage.T7_SAFETY_AND_MAP in recordedStages)
            assertTrue("Missing T8_ACTION_DISPATCH in $recordedStages", LatencyStage.T8_ACTION_DISPATCH in recordedStages)
            assertTrue("Missing T9_IDLE_SETTLE in $recordedStages", LatencyStage.T9_IDLE_SETTLE in recordedStages)
            // Usage honesty: 500 cached / 1000 prompt = 0.5 ratio (BUG-022/BUG-031).
            assertTrue(snap.usageAvailable)
            assertEquals(0.5, snap.cacheHitRate!!, 0.001)
            assertEquals(2, fixture.sharedKv.turnCount / 2)
        } finally {
            fixture.close()
        }
    }

    @Test
    fun hardBlockPreventsCaptureAndSecretsAreNeverCommittedToSharedKv() = runBlocking {
        // 1) HARD_BLOCK app stops before captureFrame().
        val blockedFixture = TestFixture(
            logDir = tempFolder.newFolder("hard_block"),
            initialGuard = SystemGuardSnapshot(
                activePackage = "com.agilebits.onepassword",
                activeActivity = "VaultActivity",
                activeWindowTitle = "1Password",
                isAccessibilityConnected = true,
                isProjectionActive = true,
            ),
            snapshotSupplier = {
                defaultSettingsSnapshot(pkg = "com.agilebits.onepassword", title = "1Password")
            },
            plannerBlock = { error("Planner must never be called inside HARD_BLOCK") },
        )
        try {
            blockedFixture.session.submitUtterance("点击解锁")
            assertEquals(SessionPhase.BLOCKED, awaitIdleOrBlocked(blockedFixture.session))
            assertEquals(0, blockedFixture.captureCalls.get())
            assertEquals(0, blockedFixture.executedActions.size)
            assertEquals(0, blockedFixture.session.timelineCacheSize)
            assertEquals(0, blockedFixture.openFrames.get())
        } finally {
            blockedFixture.close()
        }

        // 2) Secret-containing reply rejected by ActionValidator must NOT commit to SharedKV (BUG-038).
        val seenCommittedTexts = Collections.synchronizedList(mutableListOf<String>())
        val secretFixture = TestFixture(
            logDir = tempFolder.newFolder("secret_kv"),
            plannerBlock = { req ->
                seenCommittedTexts.addAll(req.kvSnapshot.committedTurns.map { it.text })
                PlannedModelStep(
                    actions = listOf(Action.Text("sk-proj-supersecret1234567890")),
                    rawAssistantReply = """{"kind":"text","text":"sk-proj-supersecret1234567890"}""",
                )
            },
        )
        try {
            secretFixture.session.submitUtterance("输入密钥")
            assertEquals(SessionPhase.IDLE, awaitIdleOrBlocked(secretFixture.session))
            assertEquals(0, secretFixture.executedActions.size)
            assertEquals(0, secretFixture.sharedKv.turnCount)
            assertEquals(0, secretFixture.openFrames.get())
            assertFalse(seenCommittedTexts.any { it.contains("sk-proj-supersecret1234567890") })
        } finally {
            secretFixture.close()
        }
    }

    @Test
    fun confirmOrPauseDisablesTimelineCacheAndReverifiesFreshSnapshotAfterConfirm() = runBlocking {
        val currentSnapshot = MutableStateFlow(
            defaultSettingsSnapshot(
                pkg = "com.tencent.mm",
                activity = "LauncherUI",
                title = "聊天",
                nodes = listOf(
                    ScreenNode(
                        id = 1,
                        className = "android.widget.Button",
                        text = "确认支付",
                        contentDescription = "",
                        viewId = "pay_btn",
                        bounds = IntRect(400, 1000, 700, 1180),
                        clickable = true,
                        editable = false,
                        scrollable = false,
                        focused = false,
                        isPassword = false,
                    ),
                ),
            ),
        )
        val fixture = TestFixture(
            logDir = tempFolder.newFolder("confirm_pause"),
            initialGuard = SystemGuardSnapshot(
                activePackage = "com.tencent.mm",
                activeActivity = "LauncherUI",
                activeWindowTitle = "聊天",
                isAccessibilityConnected = true,
                isProjectionActive = true,
            ),
            snapshotSupplier = { currentSnapshot.value },
            plannerBlock = {
                PlannedModelStep(
                    actions = listOf(Action.Click(x = 500, y = 450)),
                    rawAssistantReply = """{"kind":"click","x":500,"y":450}""",
                )
            },
        )
        try {
            fixture.session.submitUtterance("点确认支付")
            val card = withTimeout(2_000L) {
                while (fixture.session.pendingConfirm.value == null) delay(10L)
                fixture.session.pendingConfirm.value!!
            }
            assertFalse("CONFIRM action must allow approval", card.isHardBlock)
            assertEquals("CONFIRM_OR_PAUSE app must not populate timeline cache", 0, fixture.session.timelineCacheSize)

            // Transition to a HARD_BLOCK password screen BEFORE user clicks Allow -> MUST still block!
            currentSnapshot.value = defaultSettingsSnapshot(
                pkg = "com.eg.android.AlipayGphone",
                activity = "PayPwdActivity",
                title = "输入支付密码",
                nodes = listOf(
                    ScreenNode(
                        id = 1,
                        className = "android.widget.EditText",
                        text = "",
                        contentDescription = "",
                        viewId = "pwd",
                        bounds = IntRect(100, 800, 900, 950),
                        clickable = true,
                        editable = true,
                        scrollable = false,
                        focused = true,
                        isPassword = true,
                    ),
                ),
            )
            fixture.session.onConfirmDecision(card.cardId, approved = true)
            assertEquals(SessionPhase.BLOCKED, awaitIdleOrBlocked(fixture.session))
            assertEquals("userConfirmed MUST NEVER override HARD_BLOCK", 0, fixture.executedActions.size)
            assertEquals(0, fixture.openFrames.get())
        } finally {
            fixture.close()
        }

        // Second check: when fresh snapshot keeps the same window title and target identity, executor receives freshSnap.
        val freshSnap = defaultSettingsSnapshot(
            pkg = "com.tencent.mm",
            activity = "LauncherUI",
            title = "聊天",
            sig = "sig-fresh",
            nodes = listOf(
                ScreenNode(
                    id = 2,
                    className = "android.widget.Button",
                    text = "确认支付",
                    contentDescription = "",
                    viewId = "pay_btn",
                    bounds = IntRect(400, 1000, 700, 1180),
                    clickable = true,
                    editable = false,
                    scrollable = false,
                    focused = false,
                    isPassword = false,
                ),
            ),
        )
        val useFreshSnap = AtomicBoolean(false)
        val staleSnap = defaultSettingsSnapshot(
            pkg = "com.tencent.mm",
            activity = "LauncherUI",
            title = "聊天",
            sig = "sig-stale",
            nodes = freshSnap.nodes,
        )
        val freshFixture = TestFixture(
            logDir = tempFolder.newFolder("confirm_fresh"),
            initialGuard = SystemGuardSnapshot(
                activePackage = "com.tencent.mm",
                activeActivity = "LauncherUI",
                activeWindowTitle = "聊天",
                isAccessibilityConnected = true,
                isProjectionActive = true,
            ),
            snapshotSupplier = {
                if (useFreshSnap.get()) freshSnap else staleSnap
            },
            plannerBlock = {
                PlannedModelStep(
                    actions = listOf(Action.Click(x = 500, y = 450)),
                    rawAssistantReply = """{"kind":"click","x":500,"y":450}""",
                )
            },
        )
        try {
            freshFixture.session.submitUtterance("确认支付")
            val card = withTimeout(2_000L) {
                while (freshFixture.session.pendingConfirm.value == null) delay(10L)
                freshFixture.session.pendingConfirm.value!!
            }
            useFreshSnap.set(true)
            freshFixture.session.onConfirmDecision(card.cardId, approved = true)
            withTimeout(2_000L) {
                while (freshFixture.executedActions.isEmpty()) delay(10L)
            }
            assertEquals("sig-fresh", freshFixture.executedActions.first().second?.signature)
            freshFixture.session.handlePartialStopSync("停下", 1L, freshFixture.clock.nowNanos())
            assertEquals(0, freshFixture.openFrames.get())
        } finally {
            freshFixture.close()
        }
    }

    @Test
    fun partialStopCancelsActiveRunAndConcurrentSubmissionsNeverOverlap() = runBlocking {
        val plannerEntered = CompletableDeferred<Unit>()
        val plannerCancelled = AtomicBoolean(false)
        val cancelFixture = TestFixture(
            logDir = tempFolder.newFolder("partial_stop"),
            plannerBlock = {
                plannerEntered.complete(Unit)
                try {
                    delay(10_000L)
                    PlannedModelStep(listOf(Action.Done("never")), "{}")
                } catch (ce: CancellationException) {
                    plannerCancelled.set(true)
                    throw ce
                }
            },
        )
        try {
            cancelFixture.session.submitUtterance("帮我慢慢查找")
            withTimeout(2_000L) { plannerEntered.await() }
            val epochBefore = cancelFixture.session.currentEpoch
            val accepted = cancelFixture.session.handlePartialStopSync("停下", 42L, cancelFixture.clock.nowNanos())
            assertTrue(accepted)
            assertTrue(cancelFixture.session.currentEpoch > epochBefore)
            withTimeout(2_000L) {
                while (!plannerCancelled.get()) delay(10L)
            }
            assertEquals(0, cancelFixture.openFrames.get())
            assertEquals(0, cancelFixture.executedActions.size)
            val snap = cancelFixture.telemetry.snapshot.value
            assertTrue(snap.stageStats.any { it.stage == LatencyStage.T3_BARGE_IN_STOP })
        } finally {
            cancelFixture.close()
        }

        // Concurrent submitUtterance stress test (including isContinuation=true): maxConcurrentExecs <= 1.
        val stressFixture = TestFixture(
            logDir = tempFolder.newFolder("stress"),
            plannerBlock = {
                delay(15L)
                PlannedModelStep(
                    actions = listOf(Action.Click(x = 500, y = 500)),
                    rawAssistantReply = """{"kind":"click","x":500,"y":500}""",
                )
            },
            execBlock = { _, _, _ ->
                delay(20L)
                ExecutionOutcome(dispatched = true, path = "gesture")
            },
            maxStepsPerRun = 1,
        )
        try {
            repeat(20) { i ->
                stressFixture.session.submitUtterance(
                    rawUtterance = "指令 $i",
                    isContinuation = (i % 2 == 0),
                )
                delay(5L)
            }
            assertEquals(SessionPhase.IDLE, awaitIdleOrBlocked(stressFixture.session, timeoutMs = 4_000L))
            // Confirm quiescence across a short settle window so no trailing coroutine holds a frame.
            delay(100L)
            assertEquals(SessionPhase.IDLE, awaitIdleOrBlocked(stressFixture.session, timeoutMs = 2_000L, requireTerminalReply = false))
            assertEquals(0, stressFixture.activeExecs.get())
            assertTrue(
                "Expected single-mutex execution (<=1), got ${stressFixture.maxConcurrentExecs.get()}",
                stressFixture.maxConcurrentExecs.get() <= 1,
            )
            assertEquals(0, stressFixture.openFrames.get())
        } finally {
            stressFixture.close()
        }
    }

    @Test
    fun annotateUsesPhysicalPixelsAndDiagnosticsLabelsMatchAllLatencyStageWireNames() = runBlocking {
        // Cross-module BUG-089 verification: every LatencyStage.wireName maps cleanly to Chinese label & Tx code.
        for (stage in LatencyStage.entries) {
            val label = stageChineseLabel(stage.wireName)
            val short = stageShortCode(stage.wireName)
            assertNotEquals("wireName ${stage.wireName} fell through untranslated", stage.wireName, label)
            assertTrue("Expected short code starting with T for ${stage.wireName}, got $short", short.startsWith("T"))
            assertFalse("Short code should not contain '.' or '_': $short", '.' in short || '_' in short)
        }

        // Action.Annotate emits physical pixels (not 0..1000) matching ScreenGeometry (BUG-077).
        val step = AtomicInteger(0)
        val fixture = TestFixture(
            logDir = tempFolder.newFolder("annotate_px"),
            plannerBlock = {
                if (step.incrementAndGet() == 1) {
                    PlannedModelStep(
                        actions = listOf(Action.Annotate(x = 500, y = 500, w = 200, h = 100, shape = "box", label = "目标")),
                        rawAssistantReply = "{}",
                    )
                } else {
                    PlannedModelStep(listOf(Action.Done("已标注")), "{}")
                }
            },
        )
        try {
            fixture.session.submitUtterance("标注按钮")
            assertEquals(SessionPhase.IDLE, awaitIdleOrBlocked(fixture.session))
            assertEquals(1, fixture.overlay.annotations.size)
            val box = fixture.overlay.annotations.first().first().bounds
            val expectedTopLeft = CoordinateMapper.toPhysicalPoint(500, 500, fixture.geometry)!!
            val expectedBottomRight = CoordinateMapper.toPhysicalPoint(700, 600, fixture.geometry)!!
            assertEquals(expectedTopLeft.x, box.left)
            assertEquals(expectedTopLeft.y, box.top)
            assertEquals(expectedBottomRight.x, box.right)
            assertEquals(expectedBottomRight.y, box.bottom)
            assertNull(fixture.telemetry.snapshot.value.cacheHitRate)
            assertFalse(fixture.telemetry.snapshot.value.usageAvailable)
            assertEquals(0, fixture.openFrames.get())
        } finally {
            fixture.close()
        }
    }

    private companion object {
        fun defaultSettingsSnapshot(
            pkg: String = "com.example.demo",
            activity: String = "MainActivity",
            title: String = "演示应用",
            sig: String = "sig-default",
            nodes: List<ScreenNode> = listOf(
                ScreenNode(
                    id = 1,
                    className = "android.widget.TextView",
                    text = "蓝牙",
                    contentDescription = "",
                    viewId = "bt",
                    bounds = IntRect(100, 900, 900, 1050),
                    clickable = true,
                    editable = false,
                    scrollable = false,
                    focused = false,
                    isPassword = false,
                ),
            ),
        ): WindowSnapshot = WindowSnapshot(
            packageName = pkg,
            activityName = activity,
            className = "android.widget.FrameLayout",
            title = title,
            windowId = 10,
            nodes = nodes,
            truncatedByBudget = false,
            timestampNanos = 1_000_000L,
            signature = sig,
            isSecureWindow = false,
        )
    }
}
