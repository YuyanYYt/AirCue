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

        // Multi-focused snapshot where the FIRST focused node is non-password and a LATER focused node is password MUST abort!
        val multiFocusPwdSnap = snap(
            nodes = listOf(
                node(1, focused = true, isPassword = false),
                node(2, focused = true, isPassword = true),
            ),
        )
        val batch4 = ActionBatch.tryCreate(
            listOf(Action.Click(100, 200), Action.Text("secret")),
            s1,
            epoch = 5L,
        )!!
        batch4.recordFeedback(Action.Click(100, 200), changed = true, focusMoved = true)
        assertNull(batch4.next(multiFocusPwdSnap, currentEpoch = 5L, baseReviewContext = baseCtx(), safetyReview = DestructiveGuard::review))
        assertTrue(batch4.isEmpty)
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

        // Progressing non-high-risk scrolls exempted below ceiling (12).
        det.reset()
        repeat(11) {
            assertEquals(0, det.record(Action.Scroll(500, 500, dy = -300), progressed = true, windowKey = "list", axDigest = it + 1))
        }
        assertEquals(1, det.record(Action.Scroll(500, 500, dy = -300), progressed = true, windowKey = "list", axDigest = 12))

        // High-risk repeats still cap at 5.
        det.reset()
        repeat(4) {
            assertEquals(0, det.record(Action.Click(500, 500), progressed = true, windowKey = "list", axDigest = it + 1, highRisk = true))
        }
        assertEquals(1, det.record(Action.Click(500, 500), progressed = true, windowKey = "list", axDigest = 5, highRisk = true))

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

    @Test
    fun idleWaiterAvoidsDoubleSleepAndNeverExitsEarlyForLateEvents() = runBlocking {
        assertEquals(20L, IdleWaiter.DEFAULT_POLL_INTERVAL_MS)

        // Case 1: No provider, early event fires at t=15ms during minInitialWaitMs=110ms.
        // Initial dwell observes uiChangeCount and stamps arrival near 16ms instead of 110ms.
        val mono1 = AtomicLong(0L)
        val ui1 = MutableStateFlow(0L)
        val waiter1 = IdleWaiter(
            quietMs = 150L,
            animCapMs = 700L,
            hardCapMs = 1500L,
            nanoClock = { mono1.get() },
            sleeper = { ms ->
                mono1.addAndGet(ms * 1_000_000L)
                if (mono1.get() >= 15_000_000L && ui1.value == 0L) ui1.value = 1L
            },
        )
        val earlyNoProvider = waiter1.awaitSettle(uiChangeCount = ui1, minInitialWaitMs = 110L)
        assertEquals(SettleExitReason.QUIET, earlyNoProvider.exitReason)
        assertTrue(earlyNoProvider.changed)
        assertTrue(
            "Early event must not double-sleep (expected <= 210ms, got ${earlyNoProvider.elapsedMs}ms)",
            earlyNoProvider.elapsedMs in 160L..210L,
        )

        // Case 2: No provider, late event fires at t=105ms during minInitialWaitMs=110ms.
        // Must still wait full quietMs=150ms after event (exiting >= 255ms, never early at 150ms).
        val mono2 = AtomicLong(0L)
        val ui2 = MutableStateFlow(0L)
        val waiter2 = IdleWaiter(
            quietMs = 150L,
            animCapMs = 700L,
            hardCapMs = 1500L,
            nanoClock = { mono2.get() },
            sleeper = { ms ->
                mono2.addAndGet(ms * 1_000_000L)
                if (mono2.get() >= 105_000_000L && ui2.value == 0L) ui2.value = 1L
            },
        )
        val lateNoProvider = waiter2.awaitSettle(uiChangeCount = ui2, minInitialWaitMs = 110L)
        assertEquals(SettleExitReason.QUIET, lateNoProvider.exitReason)
        assertTrue(lateNoProvider.changed)
        assertTrue(
            "Late event must wait full quiet window (expected >= 255ms, got ${lateNoProvider.elapsedMs}ms)",
            lateNoProvider.elapsedMs in 255L..290L,
        )

        // Case 3: With lastEventNanosProvider reporting exact t=15ms even when discovered at t=110ms.
        val mono3 = AtomicLong(0L)
        val ui3 = MutableStateFlow(0L)
        val lastEvNs3 = AtomicLong(0L)
        val waiter3 = IdleWaiter(
            quietMs = 150L,
            animCapMs = 700L,
            hardCapMs = 1500L,
            nanoClock = { mono3.get() },
            sleeper = { ms ->
                // Simulate delayed wakeup straight to t=110ms while event occurred at t=15ms.
                val next = if (mono3.get() == 0L) 110_000_000L else mono3.get() + ms * 1_000_000L
                mono3.set(next)
                if (ui3.value == 0L) {
                    lastEvNs3.set(15_000_000L)
                    ui3.value = 1L
                }
            },
            lastEventNanosProvider = { lastEvNs3.get() },
        )
        val earlyWithProvider = waiter3.awaitSettle(uiChangeCount = ui3, minInitialWaitMs = 110L)
        assertEquals(SettleExitReason.QUIET, earlyWithProvider.exitReason)
        assertTrue(earlyWithProvider.changed)
        assertTrue(
            "Provider timestamp must prevent double-sleep (expected 165..195ms, got ${earlyWithProvider.elapsedMs}ms)",
            earlyWithProvider.elapsedMs in 165L..195L,
        )

        // Case 4: With lastEventNanosProvider reporting late t=105ms discovered at t=110ms.
        val mono4 = AtomicLong(0L)
        val ui4 = MutableStateFlow(0L)
        val lastEvNs4 = AtomicLong(0L)
        val waiter4 = IdleWaiter(
            quietMs = 150L,
            animCapMs = 700L,
            hardCapMs = 1500L,
            nanoClock = { mono4.get() },
            sleeper = { ms ->
                val next = if (mono4.get() == 0L) 110_000_000L else mono4.get() + ms * 1_000_000L
                mono4.set(next)
                if (ui4.value == 0L) {
                    lastEvNs4.set(105_000_000L)
                    ui4.value = 1L
                }
            },
            lastEventNanosProvider = { lastEvNs4.get() },
        )
        val lateWithProvider = waiter4.awaitSettle(uiChangeCount = ui4, minInitialWaitMs = 110L)
        assertEquals(SettleExitReason.QUIET, lateWithProvider.exitReason)
        assertTrue(lateWithProvider.changed)
        assertTrue(
            "Provider late event must wait full quietMs (expected 255..285ms, got ${lateWithProvider.elapsedMs}ms)",
            lateWithProvider.elapsedMs in 255L..285L,
        )
    }

    @Test
    fun actionBatchTightensFocusConfirmedAndIdleWaiterHandlesQuietSampleDuringAnimation() = runBlocking {
        val f1 = node(1, focused = true, bounds = IntRect(10, 100, 400, 160))
        val s1 = snap(nodes = listOf(f1))
        // Unrelated changed=true after clicking a NON-editable region must NOT pass focusConfirmed for Text.
        val batch = ActionBatch.tryCreate(listOf(Action.Click(900, 900), Action.Text("hi")), s1, epoch = 1L)!!
        batch.recordFeedback(Action.Click(900, 900), changed = true, focusMoved = false, focusReady = false, clickedEditable = false)
        assertNull(batch.next(s1, currentEpoch = 1L, baseReviewContext = baseCtx(), safetyReview = DestructiveGuard::review))
        assertTrue(batch.isEmpty)

        // Clicking an editable box with changed=true OR focusReady=true passes cleanly.
        val batchEditable = ActionBatch.tryCreate(listOf(Action.Click(100, 120), Action.Text("hi")), s1, epoch = 1L)!!
        batchEditable.recordFeedback(Action.Click(100, 120), changed = true, focusMoved = false, focusReady = false, clickedEditable = true)
        assertEquals(Action.Text("hi"), batchEditable.next(s1, currentEpoch = 1L, baseReviewContext = baseCtx(), safetyReview = DestructiveGuard::review))

        // IdleWaiter: single quiet delta sample between animation frames MUST NOT reset animatingSinceNs.
        val mono = AtomicLong(0L)
        var calls = 0
        val waiter = IdleWaiter(
            quietMs = 150L,
            animCapMs = 300L,
            hardCapMs = 1500L,
            pollIntervalMs = 20L,
            nanoClock = { mono.get() },
            sleeper = { ms -> mono.addAndGet(ms * 1_000_000L) },
        )
        val outcome = waiter.awaitSettle(
            sampleDelta = {
                calls++
                // Alternate high delta and single quiet sample so quietSoFar never reaches 150ms.
                if (calls % 2 == 1) 0.05 else 0.0
            },
        )
        assertEquals(SettleExitReason.ANIM_CAP, outcome.exitReason)
        assertTrue("Expected exit near animCap 300ms, got ${outcome.elapsedMs}", outcome.elapsedMs <= 360L)

        // IdleWaiter hardCapOverrideMs allows Wait(3000) to dwell accurately past default 1500ms.
        val monoWait = AtomicLong(0L)
        val longWaiter = IdleWaiter(
            quietMs = 150L,
            animCapMs = 700L,
            hardCapMs = 1500L,
            pollIntervalMs = 20L,
            nanoClock = { monoWait.get() },
            sleeper = { ms -> monoWait.addAndGet(ms * 1_000_000L) },
        )
        val waited = longWaiter.awaitSettle(
            minInitialWaitMs = 3000L,
            quietMsOverrideMs = 0L,
            animCapOverrideMs = 3000L,
            hardCapOverrideMs = 3000L,
        )
        assertEquals(SettleExitReason.QUIET, waited.exitReason)
        assertTrue("Expected >= 3000ms wait, got ${waited.elapsedMs}", waited.elapsedMs >= 3000L)

        // FastBurstCycleDetector bin20 distinguishes coordinates >=20 apart.
        val det = FastBurstCycleDetector()
        assertEquals(0, det.record(Action.Click(100, 100), progressed = false))
        assertEquals(0, det.record(Action.Click(125, 100), progressed = false))
    }
}
