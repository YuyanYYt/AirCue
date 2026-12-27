package com.aircue.android.telemetry

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong

class FrameDeltaGateTest {

    @Test
    fun deltaMatchesRustCptDeltaSemanticsIncludingUnsignedBytes() {
        // Exact port of Core/src/lib.rs::tests::changes
        val a = byteArrayOf(0, 1, 20, 22)
        val b = byteArrayOf(0, 19, 20, 255.toByte())
        assertEquals(0.25, FrameDeltaGate.delta(a, b), 1e-12)

        // Unsigned boundary: 0 vs 255 must be diff=255 (>20), NOT diff=1
        assertEquals(1.0, FrameDeltaGate.delta(byteArrayOf(0), byteArrayOf(255.toByte())), 0.0)
        // Threshold boundary: diff == 20 is NOT changed; diff == 21 IS changed
        assertEquals(0.0, FrameDeltaGate.delta(byteArrayOf(100), byteArrayOf(120)), 0.0)
        assertEquals(1.0, FrameDeltaGate.delta(byteArrayOf(100), byteArrayOf(121)), 0.0)

        // Malformed / mismatched inputs conservatively report 1.0
        assertEquals(1.0, FrameDeltaGate.delta(null, a), 0.0)
        assertEquals(1.0, FrameDeltaGate.delta(a, null), 0.0)
        assertEquals(1.0, FrameDeltaGate.delta(ByteArray(0), ByteArray(0)), 0.0)
        assertEquals(1.0, FrameDeltaGate.delta(byteArrayOf(1, 2), byteArrayOf(1)), 0.0)
    }

    @Test
    fun mediaProjectionAdaptiveIntervalsFollow110_280_650Schedule() {
        val now = AtomicLong(1_000_000_000L)
        val gate = FrameDeltaGate(clock = { now.get() })

        // Initially idle
        assertEquals(FrameDeltaGate.MP_IDLE_MS, gate.recommendedIntervalMs(CaptureSource.MEDIA_PROJECTION))

        // Scene change keeps active 110ms for <4s
        gate.noteSceneChange(now.get())
        assertEquals(FrameDeltaGate.MP_ACTIVE_MS, gate.recommendedIntervalMs(CaptureSource.MEDIA_PROJECTION))
        now.addAndGet(3_999_000_000L)
        assertEquals(FrameDeltaGate.MP_ACTIVE_MS, gate.recommendedIntervalMs(CaptureSource.MEDIA_PROJECTION))

        // Moderate 280ms between 4s and 15s
        now.addAndGet(2_000_000L) // +4.001s
        assertEquals(FrameDeltaGate.MP_MODERATE_MS, gate.recommendedIntervalMs(CaptureSource.MEDIA_PROJECTION))
        now.addAndGet(10_998_000_000L) // +14.999s
        assertEquals(FrameDeltaGate.MP_MODERATE_MS, gate.recommendedIntervalMs(CaptureSource.MEDIA_PROJECTION))

        // Idle 650ms at >=15s
        now.addAndGet(2_000_000L)
        assertEquals(FrameDeltaGate.MP_IDLE_MS, gate.recommendedIntervalMs(CaptureSource.MEDIA_PROJECTION))

        // Voice activity boosts to 110ms for <5s
        gate.noteVoiceActivity(now.get())
        assertEquals(FrameDeltaGate.MP_ACTIVE_MS, gate.recommendedIntervalMs(CaptureSource.MEDIA_PROJECTION))
        now.addAndGet(4_999_000_000L)
        assertEquals(FrameDeltaGate.MP_ACTIVE_MS, gate.recommendedIntervalMs(CaptureSource.MEDIA_PROJECTION))
        now.addAndGet(2_000_000L)
        assertEquals(FrameDeltaGate.MP_MODERATE_MS, gate.recommendedIntervalMs(CaptureSource.MEDIA_PROJECTION))
    }

    @Test
    fun a11yScreenshotEnforces380msFloorAndExponentialBackoff() {
        val now = AtomicLong(10_000_000_000L)
        val gate = FrameDeltaGate(clock = { now.get() })

        gate.noteSceneChange(now.get())
        assertEquals(FrameDeltaGate.A11Y_ACTIVE_MS, gate.recommendedIntervalMs(CaptureSource.A11Y_SCREENSHOT))
        gate.recordCaptureSuccess(CaptureSource.A11Y_SCREENSHOT, now.get())
        assertFalse(gate.shouldCaptureNow(CaptureSource.A11Y_SCREENSHOT, now.get() + 379_000_000L))
        assertTrue(gate.shouldCaptureNow(CaptureSource.A11Y_SCREENSHOT, now.get() + 380_000_000L))

        // First rate limit (code 3) -> 760ms
        val step1 = gate.recordRateLimited(now.get() + 380_000_000L)
        assertEquals(FrameDeltaGate.A11Y_BACKOFF_STEP_1_MS, step1)
        assertFalse(gate.shouldCaptureNow(CaptureSource.A11Y_SCREENSHOT, now.get() + 1_139_000_000L))
        assertTrue(gate.shouldCaptureNow(CaptureSource.A11Y_SCREENSHOT, now.get() + 1_140_000_000L))

        // Second rate limit -> capped at 1200ms
        val step2 = gate.recordRateLimited(now.get() + 1_140_000_000L)
        assertEquals(FrameDeltaGate.A11Y_BACKOFF_MAX_MS, step2)
        assertEquals(FrameDeltaGate.A11Y_BACKOFF_MAX_MS, gate.recordRateLimited(now.get() + 2_340_000_000L))

        // Smooth recovery after 2 consecutive successes per backoff step
        gate.recordCaptureSuccess(CaptureSource.A11Y_SCREENSHOT, now.get() + 3_540_000_000L)
        assertEquals(FrameDeltaGate.A11Y_BACKOFF_MAX_MS, gate.recommendedIntervalMs(CaptureSource.A11Y_SCREENSHOT, now.get() + 3_540_000_000L))
        gate.recordCaptureSuccess(CaptureSource.A11Y_SCREENSHOT, now.get() + 4_740_000_000L)
        assertEquals(FrameDeltaGate.A11Y_BACKOFF_STEP_1_MS, gate.recommendedIntervalMs(CaptureSource.A11Y_SCREENSHOT, now.get() + 4_740_000_000L))
        gate.recordCaptureSuccess(CaptureSource.A11Y_SCREENSHOT, now.get() + 5_500_000_000L)
        gate.recordCaptureSuccess(CaptureSource.A11Y_SCREENSHOT, now.get() + 6_260_000_000L)
        assertEquals(FrameDeltaGate.A11Y_MODERATE_MS, gate.recommendedIntervalMs(CaptureSource.A11Y_SCREENSHOT, now.get() + 6_260_000_000L))
    }

    @Test
    fun referenceLumaPreventsSlowCrossfadeDrift() {
        val now = AtomicLong(1_000_000_000L)
        val gate = FrameDeltaGate(clock = { now.get() }, sceneChangeThreshold = 0.065)

        val base = ByteArray(100) { 10 }
        // First frame initializes reference and reports 1.0
        assertEquals(1.0, gate.evaluateFrame(base, CaptureSource.MEDIA_PROJECTION, now.get()), 0.0)

        // Sub-threshold drift of +12 does not move reference frame
        val drift1 = ByteArray(100) { 22 }
        assertEquals(0.0, gate.evaluateFrame(drift1, CaptureSource.MEDIA_PROJECTION, now.get() + 100_000_000L), 0.0)

        // Cumulative drift of +24 relative to frozen reference (10 -> 34) MUST trigger change
        val drift2 = ByteArray(100) { 34 }
        assertEquals(1.0, gate.evaluateFrame(drift2, CaptureSource.MEDIA_PROJECTION, now.get() + 200_000_000L), 0.0)
    }

    @Test
    fun backwardClockJumpDoesNotDeadlockCaptureGate() {
        val gate = FrameDeltaGate(clock = { 100L })
        gate.recordCaptureSuccess(CaptureSource.A11Y_SCREENSHOT, 5_000_000_000L)
        assertTrue(gate.shouldCaptureNow(CaptureSource.A11Y_SCREENSHOT, 1_000_000_000L))
        assertEquals(0L, gate.nextDelayMs(CaptureSource.A11Y_SCREENSHOT, 1_000_000_000L))
    }

    @Test
    fun concurrentAccessStaysThreadSafe() {
        val gate = FrameDeltaGate()
        val pool = Executors.newFixedThreadPool(4)
        val done = CountDownLatch(4)
        val frameA = ByteArray(64 * 64) { 10 }
        val frameB = ByteArray(64 * 64) { 220.toByte() }
        repeat(4) { idx ->
            pool.execute {
                try {
                    repeat(500) { i ->
                        val t = (i + 1) * 100_000_000L
                        gate.evaluateFrame(if ((i + idx) % 2 == 0) frameA else frameB, CaptureSource.MEDIA_PROJECTION, t)
                        gate.noteVoiceActivity(t)
                        val interval = gate.recommendedIntervalMs(CaptureSource.A11Y_SCREENSHOT, t)
                        assertTrue(interval >= FrameDeltaGate.A11Y_ACTIVE_MS)
                        if (i % 50 == 0) gate.recordRateLimited(t)
                        else gate.recordCaptureSuccess(CaptureSource.A11Y_SCREENSHOT, t)
                    }
                } finally {
                    done.countDown()
                }
            }
        }
        assertTrue(done.await(10, TimeUnit.SECONDS))
        pool.shutdownNow()
    }

    @Test
    fun captureTimestampsAndReferenceLumaAreIsolatedPerSource() {
        // Regression for BUG-003 & BUG-010
        val now = AtomicLong(1_000_000_000L)
        val gate = FrameDeltaGate(clock = { now.get() })
        val frameMp = ByteArray(64) { 10 }
        val frameWin = ByteArray(64) { 200.toByte() }

        // First sample on each source initializes its own reference
        assertEquals(1.0, gate.evaluateFrame(frameMp, CaptureSource.MEDIA_PROJECTION, now.get()), 0.0)
        assertEquals(1.0, gate.evaluateFrame(frameWin, CaptureSource.A11Y_WINDOW, now.get()), 0.0)

        // Interleaving static frames must return 0.0 (not thrash to 1.0)
        now.addAndGet(20_000_000_000L)
        assertEquals(0.0, gate.evaluateFrame(frameMp, CaptureSource.MEDIA_PROJECTION, now.get()), 0.0)
        assertEquals(0.0, gate.evaluateFrame(frameWin, CaptureSource.A11Y_WINDOW, now.get()), 0.0)
        assertEquals(FrameDeltaGate.MP_IDLE_MS, gate.recommendedIntervalMs(CaptureSource.MEDIA_PROJECTION, now.get()))

        // A11Y_WINDOW success must not overwrite A11Y_SCREENSHOT's 380ms throttle slot
        gate.recordCaptureSuccess(CaptureSource.A11Y_SCREENSHOT, now.get())
        gate.recordCaptureSuccess(CaptureSource.A11Y_WINDOW, now.get() + 200_000_000L)
        assertTrue(gate.shouldCaptureNow(CaptureSource.A11Y_SCREENSHOT, now.get() + 650_000_000L))
        assertFalse(gate.shouldCaptureNow(CaptureSource.A11Y_SCREENSHOT, now.get() + 300_000_000L))
    }
}
