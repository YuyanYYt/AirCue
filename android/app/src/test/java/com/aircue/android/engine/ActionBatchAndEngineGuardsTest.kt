package com.aircue.android.engine

import com.aircue.android.safety.Action
import com.aircue.android.safety.DestructiveGuard
import com.aircue.android.safety.IntRect
import com.aircue.android.safety.ReviewContext
import com.aircue.android.safety.ReviewResult
import com.aircue.android.safety.ReviewVerdict
import com.aircue.android.safety.RiskLevel
import com.aircue.android.safety.ScreenNode
import com.aircue.android.safety.WindowSnapshot
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

class ActionBatchAndEngineGuardsTest {

    private fun node(
        id: Int,
        label: String = "",
        cls: String = "android.widget.EditText",
        editable: Boolean = true,
        clickable: Boolean = true,
        focused: Boolean = false,
        isPassword: Boolean = false,
        bounds: IntRect = IntRect(10, 100 * id, 500, 100 * id + 60),
    ) = ScreenNode(
        id = id,
        className = cls,
        text = label,
        contentDescription = "",
        viewId = "id_$id",
        bounds = bounds,
        clickable = clickable,
        editable = editable,
        scrollable = false,
        focused = focused,
        isPassword = isPassword,
    )

    private fun snap(
        pkg: String = "com.example.form",
        windowId: Int = 10,
        title: String = "Search",
        sig: String = "sig-1",
        isSecure: Boolean = false,
        nodes: List<ScreenNode> = listOf(node(1, focused = true)),
    ) = WindowSnapshot(
        packageName = pkg,
        activityName = "FormActivity",
        className = "android.widget.FrameLayout",
        title = title,
        windowId = windowId,
        nodes = nodes,
        truncatedByBudget = false,
        timestampNanos = 1_000_000L,
        signature = sig,
        isSecureWindow = isSecure,
    )

    private fun baseCtx(pkg: String = "com.example.form", userConfirmed: Boolean = false) = ReviewContext(
        packageName = pkg,
        userConfirmed = userConfirmed,
    )

    @Test
    fun actionBatchAllowsValidShapesAndRejectsBannedShapes() {
        val s = snap()
        assertNotNull(
            ActionBatch.tryCreate(
                listOf(Action.Click(100, 200), Action.Text("hello"), Action.Key(listOf("RETURN"))),
                s,
                epoch = 1L,
            ),
        )
        assertNotNull(
            ActionBatch.tryCreate(
                listOf(Action.Text("alice"), Action.Key(listOf("TAB")), Action.Text("bob")),
                s,
                epoch = 1L,
            ),
        )
        assertNotNull(
            ActionBatch.tryCreate(
                listOf(Action.Click(100, 200), Action.Wait(300)),
                s,
                epoch = 1L,
            ),
        )
        // Banned: CTRL+V, TAB+RETURN, >4 steps, Wait > 600ms
        assertNull(ActionBatch.tryCreate(listOf(Action.Click(10, 10), Action.Key(listOf("CTRL", "V"))), s, 1L))
        assertNull(ActionBatch.tryCreate(listOf(Action.Text("a"), Action.Key(listOf("TAB")), Action.Key(listOf("RETURN"))), s, 1L))
        assertNull(ActionBatch.tryCreate(listOf(Action.Click(10, 10), Action.Wait(601)), s, 1L))
        assertNull(
            ActionBatch.tryCreate(
                listOf(Action.Click(10, 10), Action.Text("a"), Action.Text("b"), Action.Text("c"), Action.Text("d")),
                s,
                1L,
            ),
        )
    }

    @Test
    fun actionBatchCircuitBreakersAndMandatoryPerStepReReview() {
        val s1 = snap(nodes = listOf(node(1, focused = true)))
        val batch = ActionBatch.tryCreate(
            listOf(Action.Click(100, 200), Action.Text("hello"), Action.Key(listOf("RETURN"))),
            s1,
            epoch = 5L,
        )!!
        // Step 1 feedback received with focus move -> Step 2 allowed.
        batch.recordFeedback(Action.Click(100, 200), changed = true, focusMoved = true)
        val step2 = batch.next(s1, currentEpoch = 5L, baseReviewContext = baseCtx(), safetyReview = DestructiveGuard::review)
        assertEquals(Action.Text("hello"), step2)

        // Step 2 shifts focus into a password field -> Step 3 MUST return null and invalidate!
        val passwordSnap = snap(nodes = listOf(node(1, focused = true, isPassword = true)))
        batch.recordFeedback(Action.Text("hello"), changed = true, focusMoved = true)
        assertNull(batch.next(passwordSnap, currentEpoch = 5L, baseReviewContext = baseCtx(), safetyReview = DestructiveGuard::review))
        assertTrue(batch.isEmpty)

        // Even if caller passes baseReviewContext(userConfirmed=true), batch MUST strip it to false!
        val batch2 = ActionBatch.tryCreate(
            listOf(Action.Click(100, 200), Action.Text("pay")),
            s1,
            epoch = 5L,
        )!!
        batch2.recordFeedback(Action.Click(100, 200), changed = true, focusMoved = true)
        var capturedUserConfirmed: Boolean? = null
        val stepBlocked = batch2.next(
            s1,
            currentEpoch = 5L,
            baseReviewContext = baseCtx(userConfirmed = true),
            safetyReview = { _, ctx ->
                capturedUserConfirmed = ctx.userConfirmed
                ReviewResult(ReviewVerdict.CONFIRM, RiskLevel.HIGH, "confirm")
            },
        )
        assertEquals(false, capturedUserConfirmed)
        assertNull(stepBlocked)
        assertTrue(batch2.isEmpty)

        // Epoch jump immediately kills remaining steps.
        val batch3 = ActionBatch.tryCreate(listOf(Action.Click(100, 200), Action.Wait(100)), s1, epoch = 5L)!!
        batch3.recordFeedback(Action.Click(100, 200), changed = true, focusMoved = false)
        assertNull(batch3.next(s1, currentEpoch = 6L, baseReviewContext = baseCtx(), safetyReview = DestructiveGuard::review))
        assertTrue(batch3.isEmpty)
    }

    @Test
    fun actionBatchEnforcesPostTabFocusMove() {
        val f1 = node(1, focused = true, bounds = IntRect(10, 100, 400, 160))
        val f2 = node(2, focused = false, bounds = IntRect(10, 220, 400, 280))
        val s1 = snap(nodes = listOf(f1, f2))
        val batch = ActionBatch.tryCreate(
            listOf(Action.Text("u"), Action.Key(listOf("TAB")), Action.Text("p")),
            s1,
            epoch = 1L,
        )!!
        batch.recordFeedback(Action.Text("u"), changed = true, focusMoved = false)
        assertEquals(
            Action.Key(listOf("TAB")),
            batch.next(s1, 1L, baseCtx(), DestructiveGuard::review),
        )
        // TAB did NOT actually move focus out of f1 -> MUST abort before typing "p"!
        batch.recordFeedback(Action.Key(listOf("TAB")), changed = true, focusMoved = true)
        assertNull(batch.next(s1, 1L, baseCtx(), DestructiveGuard::review))
        assertTrue(batch.isEmpty)

        // When TAB genuinely moves focus to f2 -> typing "p" succeeds!
        val s2 = snap(nodes = listOf(f1.copy(focused = false), f2.copy(focused = true)))
        val batchOk = ActionBatch.tryCreate(
            listOf(Action.Text("u"), Action.Key(listOf("TAB")), Action.Text("p")),
            s1,
            epoch = 1L,
        )!!
        batchOk.recordFeedback(Action.Text("u"), changed = true, focusMoved = false)
        assertEquals(Action.Key(listOf("TAB")), batchOk.next(s1, 1L, baseCtx(), DestructiveGuard::review))
        batchOk.recordFeedback(Action.Key(listOf("TAB")), changed = true, focusMoved = true)
        assertEquals(Action.Text("p"), batchOk.next(s2, 1L, baseCtx(), DestructiveGuard::review))
    }

    @Test
    fun idleWaiterExitsQuietOnAnimCapAndCancelsImmediately() = runBlocking {
        val mono = AtomicLong(0L)
        val waiter = IdleWaiter(
            quietMs = 150L,
            animCapMs = 700L,
            hardCapMs = 1500L,
            pollIntervalMs = 40L,
            nanoClock = { mono.get() },
            sleeper = { ms -> mono.addAndGet(ms * 1_000_000L) },
        )
        val quiet = waiter.awaitSettle(uiChangeCount = MutableStateFlow(0L))
        assertEquals(SettleExitReason.QUIET, quiet.exitReason)
        assertTrue(quiet.elapsedMs in 150L..220L)

        // Continuous frame delta triggers ANIM_CAP instead of stalling to hardCap.
        val anim = waiter.awaitSettle(sampleDelta = { 0.05 })
        assertEquals(SettleExitReason.ANIM_CAP, anim.exitReason)

        // Mid-wait cancellation exits with CANCELLED within one slice.
        val cancelled = AtomicBoolean(false)
        val res = waiter.awaitSettle(
            minInitialWaitMs = 200L,
            isCancelled = {
                if (mono.get() >= 16_000_000L) cancelled.set(true)
                cancelled.get()
            },
        )
        assertEquals(SettleExitReason.CANCELLED, res.exitReason)
        assertTrue(res.elapsedMs <= 40L)
    }

    @Test
    fun fastBurstCycleDetectorCatchesStuckAndOscillationWhileExemptingProgress() {
        val det = FastBurstCycleDetector()
        // 2 non-progressing repeats -> cycle 1.
        assertEquals(0, det.record(Action.Click(500, 500), progressed = false))
        assertEquals(1, det.record(Action.Click(502, 501), progressed = false))

        // Progressing scrolls exempted below ceiling (5).
        det.reset()
        repeat(4) {
            assertEquals(0, det.record(Action.Scroll(500, 500, dy = -300), progressed = true, windowKey = "list", axDigest = it + 1))
        }
        assertEquals(1, det.record(Action.Scroll(500, 500, dy = -300), progressed = true, windowKey = "list", axDigest = 5))

        // 2-step oscillation (open -> close -> open -> close) -> cycle 2.
        det.reset()
        assertEquals(0, det.record(Action.Click(100, 100), progressed = true, windowKey = "A", axDigest = 1))
        assertEquals(0, det.record(Action.GlobalAction(com.aircue.android.safety.GlobalActionType.BACK), progressed = true, windowKey = "B", axDigest = 2))
        assertEquals(0, det.record(Action.Click(100, 100), progressed = true, windowKey = "A", axDigest = 1))
        assertEquals(2, det.record(Action.GlobalAction(com.aircue.android.safety.GlobalActionType.BACK), progressed = true, windowKey = "B", axDigest = 2))
    }

    @Test
    fun packagePingPongClearsAfterStayingInTargetApp() {
        val det = FastBurstCycleDetector()
        assertEquals(0, det.record(Action.Click(100, 200), progressed = true, windowKey = "com.lark|1|Lark", axDigest = 1, packageName = "com.lark"))
        assertEquals(0, det.record(Action.GlobalAction(com.aircue.android.safety.GlobalActionType.BACK), progressed = true, windowKey = "com.home|1|Home", axDigest = 2, packageName = "com.home"))
        assertEquals(0, det.record(Action.Click(120, 210), progressed = true, windowKey = "com.lark|2|Lark", axDigest = 3, packageName = "com.lark"))
        // Bounced back to com.home -> ping-pong detected even with shifted coordinates & digest.
        assertEquals(2, det.record(Action.GlobalAction(com.aircue.android.safety.GlobalActionType.BACK), progressed = true, windowKey = "com.home|2|Home", axDigest = 4, packageName = "com.home"))
        // Staying in com.home and performing a distinct follow-up action MUST clear ping-pong immediately.
        assertEquals(0, det.record(Action.Scroll(500, 600, dy = -300), progressed = true, windowKey = "com.home|2|Home", axDigest = 5, packageName = "com.home"))
    }

    @Test
    fun packagePingPongExemptsFirstActivateRecoveryButCatchesOscillatingActivates() {
        val det = FastBurstCycleDetector()
        assertEquals(0, det.record(Action.Click(100, 200), progressed = true, windowKey = "com.lark|1|Lark", axDigest = 1, packageName = "com.lark"))
        assertEquals(0, det.record(Action.GlobalAction(com.aircue.android.safety.GlobalActionType.BACK), progressed = true, windowKey = "com.home|1|Home", axDigest = 2, packageName = "com.home"))
        assertEquals(0, det.record(Action.Click(120, 210), progressed = true, windowKey = "com.lark|2|Lark", axDigest = 3, packageName = "com.lark"))
        assertEquals(2, det.record(Action.GlobalAction(com.aircue.android.safety.GlobalActionType.BACK), progressed = true, windowKey = "com.home|2|Home", axDigest = 4, packageName = "com.home"))
        // First recommended activate("飞书") recovery MUST NOT kill the task.
        assertEquals(0, det.record(Action.Activate("飞书"), progressed = true, windowKey = "com.lark|3|Lark", axDigest = 5, packageName = "com.lark"))
        // Returning BACK again to com.home MUST re-trigger ping-pong.
        assertEquals(2, det.record(Action.GlobalAction(com.aircue.android.safety.GlobalActionType.BACK), progressed = true, windowKey = "com.home|3|Home", axDigest = 6, packageName = "com.home"))
        // Repeated activate oscillation within last 4 steps MUST NOT be exempted.
        assertEquals(2, det.record(Action.Activate("飞书"), progressed = true, windowKey = "com.lark|4|Lark", axDigest = 7, packageName = "com.lark"))
    }

    @Test
    fun actionBatchSurvivesNodeTextChangeOnStepOne() {
        val field = node(1, label = "", focused = true)
        val s1 = snap(nodes = listOf(field))
        val batch = ActionBatch.tryCreate(
            listOf(Action.Click(100, 200), Action.Text("咖啡"), Action.Key(listOf("RETURN"))),
            s1,
            epoch = 3L,
        )!!
        // Step 1 clicked field; text changed slightly inside same window & package.
        val s2 = snap(sig = "sig-2", nodes = listOf(field.copy(text = "咖")))
        batch.recordFeedback(Action.Click(100, 200), changed = true, focusMoved = true)
        assertEquals(Action.Text("咖啡"), batch.next(s2, currentEpoch = 3L, baseReviewContext = baseCtx(), safetyReview = DestructiveGuard::review))
    }

    @Test
    fun idleWaiterEventMovedTriggersAnimCap() = runBlocking {
        val mono = AtomicLong(0L)
        val uiCount = MutableStateFlow(0L)
        val waiter = IdleWaiter(
            quietMs = 150L,
            animCapMs = 500L,
            hardCapMs = 1500L,
            pollIntervalMs = 40L,
            nanoClock = { mono.get() },
            sleeper = { ms ->
                mono.addAndGet(ms * 1_000_000L)
                uiCount.value = uiCount.value + 1L
            },
        )
        val outcome = waiter.awaitSettle(uiChangeCount = uiCount)
        assertEquals(SettleExitReason.ANIM_CAP, outcome.exitReason)

        val mono2 = AtomicLong(0L)
        val uiCount2 = MutableStateFlow(0L)
        val waiter2 = IdleWaiter(
            quietMs = 150L,
            animCapMs = 700L,
            hardCapMs = 1500L,
            pollIntervalMs = 40L,
            nanoClock = { mono2.get() },
            sleeper = { ms ->
                mono2.addAndGet(ms * 1_000_000L)
                uiCount2.value = uiCount2.value + 1L
            },
        )
        val shortCap = waiter2.awaitSettle(uiChangeCount = uiCount2, animCapOverrideMs = 450L)
        assertEquals(SettleExitReason.ANIM_CAP, shortCap.exitReason)
        assertTrue("animCapOverrideMs should cap near 450ms, got ${shortCap.elapsedMs}", shortCap.elapsedMs <= 520L)

        // Phase 1: total animCap is measured from startNs (not after minInitialWaitMs), plus quietMsOverrideMs.
        val mono3 = AtomicLong(0L)
        val uiCount3 = MutableStateFlow(0L)
        val waiter3 = IdleWaiter(
            quietMs = 150L,
            animCapMs = 700L,
            hardCapMs = 1500L,
            pollIntervalMs = 20L,
            nanoClock = { mono3.get() },
            sleeper = { ms ->
                mono3.addAndGet(ms * 1_000_000L)
                uiCount3.value = uiCount3.value + 1L
            },
        )
        val totalCap = waiter3.awaitSettle(
            uiChangeCount = uiCount3,
            minInitialWaitMs = 120L,
            quietMsOverrideMs = 80L,
            animCapOverrideMs = 200L,
        )
        assertEquals(SettleExitReason.ANIM_CAP, totalCap.exitReason)
        assertTrue("total animCap from startNs must stop near 200ms, got ${totalCap.elapsedMs}", totalCap.elapsedMs <= 240L)

        val mono4 = AtomicLong(0L)
        val waiter4 = IdleWaiter(
            quietMs = 150L,
            animCapMs = 700L,
            hardCapMs = 1500L,
            pollIntervalMs = 20L,
            nanoClock = { mono4.get() },
            sleeper = { ms -> mono4.addAndGet(ms * 1_000_000L) },
        )
        val customQuiet = waiter4.awaitSettle(quietMsOverrideMs = 80L)
        assertEquals(SettleExitReason.QUIET, customQuiet.exitReason)
        assertTrue("quietMsOverrideMs=80 should settle before default 150ms, got ${customQuiet.elapsedMs}", customQuiet.elapsedMs <= 120L)
    }

    @Test
    fun alternatingScrollAndVerticalDragShareCycleSignature() {
        val det = FastBurstCycleDetector()
        assertEquals(0, det.record(Action.Scroll(500, 600, dy = -400), progressed = false, windowKey = "settings", axDigest = 1))
        assertEquals(
            1,
            det.record(
                Action.Drag(com.aircue.android.safety.ActionPoint(540, 750), com.aircue.android.safety.ActionPoint(540, 300)),
                progressed = false,
                windowKey = "settings",
                axDigest = 1,
            ),
        )
    }
}
