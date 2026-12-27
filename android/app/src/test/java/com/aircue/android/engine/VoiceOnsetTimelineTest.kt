package com.aircue.android.engine

import com.aircue.android.safety.IntRect
import com.aircue.android.safety.PlatformFrame
import com.aircue.android.safety.RedCrossSpec
import com.aircue.android.safety.ScreenGeometry
import com.aircue.android.telemetry.FrameDeltaGate
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

class VoiceOnsetTimelineTest {

    private fun solidLuma(value: Int, size: Int = 64 * 64): ByteArray =
        ByteArray(size) { value.toByte() }

    private fun geo() = ScreenGeometry(
        captureWidth = 640,
        captureHeight = 1400,
        sourceWidth = 1080,
        sourceHeight = 2400,
        screenWidth = 1080,
        screenHeight = 2400,
        contentRect = IntRect(0, 0, 1080, 2400),
        rotation = 0,
        geometryEpoch = 1L,
    )

    private class FakePlatformFrame(
        private val luma: ByteArray,
        override val captureNanos: Long,
        override val generation: Long,
        private val encodeHook: () -> ByteArray = { ByteArray(128) { 7 } },
    ) : PlatformFrame {
        override val width: Int = 640
        override val height: Int = 1400
        override val geometry: ScreenGeometry = ScreenGeometry(
            640, 1400, 1080, 2400, 1080, 2400, IntRect(0, 0, 1080, 2400), 0, 1L,
        )
        override val source: String = "media_projection"
        override fun computeDownsampledLuma(gridW: Int, gridH: Int): ByteArray = luma
        override fun cropAndAnnotateToJpeg(maxEdge: Int, quality: Int, redCross: RedCrossSpec?): ByteArray =
            encodeHook()
        override fun close() = Unit
    }

    @Test
    fun staticSingleSceneReturnsNullForZeroOverhead() {
        val tl = VoiceOnsetTimeline()
        val l1 = solidLuma(20)
        val l2 = solidLuma(25) // diff = 5 <= 20 -> same scene
        assertTrue(tl.recordPreEncodedSample("com.example.app", 1, l1, ByteArray(100) { 1 }, 1_000_000_000L))
        assertFalse(tl.recordPreEncodedSample("com.example.app", 1, l2, ByteArray(100) { 2 }, 1_200_000_000L))
        assertEquals(1, tl.sceneCount)

        val pending = PendingVoiceWindow(
            onsetNanos = 1_100_000_000L,
            endNanos = 1_500_000_000L,
            utterance = "点击这个",
            createdNanos = 1_500_000_000L,
            packageName = "com.example.app",
            windowId = 1,
        )
        assertNull(tl.buildWindow(pending, "com.example.app", currentWindowId = 1, currentLuma = l2, nowNanos = 1_600_000_000L))
    }

    @Test
    fun alignsFiveFrameTemporalWindowAroundPastOnsetAndLiveOnset() {
        val tl = VoiceOnsetTimeline()
        val tBase = 10_000_000_000L
        val jpegBase = ByteArray(100)
        // 6 distinct scenes (0..5), each separated by 1s and luma jump > 20.
        for (i in 0..5) {
            val luma = solidLuma((i * 45).coerceAtMost(255))
            val jpg = jpegBase.copyOf().also { it[0] = i.toByte() }
            assertTrue(tl.recordPreEncodedSample("com.demo", 7, luma, jpg, tBase + i * 1_000_000_000L))
        }
        assertEquals(6, tl.sceneCount)

        // User spoke during scene 2 (tBase + 2.3s), while live frame matches scene 5.
        val pendingPast = PendingVoiceWindow(
            onsetNanos = tBase + 2_300_000_000L,
            endNanos = tBase + 3_000_000_000L,
            utterance = "刚才那个 sk-1234567890abcdef",
            createdNanos = tBase + 3_000_000_000L,
            packageName = "com.demo",
            windowId = 7,
        )
        val win = tl.buildWindow(
            pending = pendingPast,
            currentPackage = "com.demo",
            currentWindowId = 7,
            currentLuma = solidLuma(225), // matches scene 5 -> droppedTail
            nowNanos = tBase + 5_500_000_000L,
            maxRadius = 2,
        )
        assertNotNull(win)
        // Scenes 0,1,2,3,4 around anchor 2 -> offsets [-2, -1, 0, +1, +2].
        assertEquals(listOf(-2, -1, 0, 1, 2), win!!.sceneOffsets)
        assertEquals(2, win.anchorIndex)
        assertEquals(5, win.images.size)
        assertEquals(0, win.images[0][0].toInt())
        assertEquals(4, win.images[4][0].toInt())
        // Secret inside utterance MUST be redacted in promptHeader!
        assertFalse(win.promptHeader.contains("sk-1234567890abcdef"))
        assertTrue(win.promptHeader.contains("[REDACTED]"))

        // User spoke while ON live frame (scene 5): anchorIndex == -1, all attached slices negative.
        val pendingLive = pendingPast.copy(onsetNanos = tBase + 5_100_000_000L)
        val liveWin = tl.buildWindow(
            pending = pendingLive,
            currentPackage = "com.demo",
            currentWindowId = 7,
            currentLuma = solidLuma(225),
            nowNanos = tBase + 5_500_000_000L,
            maxRadius = 2,
        )
        assertNotNull(liveWin)
        assertEquals(-1, liveWin!!.anchorIndex)
        assertEquals(listOf(-2, -1), liveWin.sceneOffsets)
        assertEquals(3, liveWin.images[0][0].toInt())
        assertEquals(4, liveWin.images[1][0].toInt())
    }

    @Test
    fun enforcesMemoryBudgetAndSceneCountCaps() {
        val tl = VoiceOnsetTimeline(maxScenes = 28, maxMemoryBytes = 100_000)
        // Each slice ~ 25KB JPEG + 8KB luma = ~33KB -> caps at <= 3 scenes.
        for (i in 0..9) {
            val luma = solidLuma((i * 25) % 255)
            assertTrue(tl.recordPreEncodedSample("com.demo", 1, luma, ByteArray(25_000) { i.toByte() }, (i + 1) * 1_000_000_000L))
        }
        assertTrue("Expected memory <= 100KB, got ${tl.estimatedMemoryBytes}", tl.estimatedMemoryBytes <= 100_000)
        assertTrue(tl.sceneCount in 1..3)

        val tl2 = VoiceOnsetTimeline(maxScenes = 6, maxMemoryBytes = 4 * 1024 * 1024)
        for (i in 0..15) {
            tl2.recordPreEncodedSample("com.demo", 1, solidLuma((i * 30) % 255), ByteArray(100), (i + 1) * 1_000_000_000L)
        }
        assertEquals(6, tl2.sceneCount)
    }

    @Test
    fun lockScreenPasswordVaultAndConfirmOrPausePrivacyHardening() {
        val locked = AtomicBoolean(false)
        val secure = AtomicBoolean(false)
        val tl = VoiceOnsetTimeline(
            isScreenLockedProvider = { locked.get() },
            isSecureContextProvider = { secure.get() },
        )
        assertTrue(tl.recordPreEncodedSample("com.demo", 1, solidLuma(10), ByteArray(100), 1_000_000_000L))
        assertEquals(1, tl.sceneCount)
        val genBefore = tl.currentGeneration

        // Lock screen triggers immediate purge + generation bump.
        locked.set(true)
        assertFalse(tl.recordPreEncodedSample("com.demo", 1, solidLuma(90), ByteArray(100), 2_000_000_000L))
        assertEquals(0, tl.sceneCount)
        assertTrue(tl.currentGeneration > genBefore)

        // Unlock; enter normal app -> cache resumes; enter Alipay/1Password/2FAS -> instant purge!
        locked.set(false)
        assertTrue(tl.recordPreEncodedSample("com.demo", 1, solidLuma(10), ByteArray(100), 3_000_000_000L))
        assertFalse(tl.recordPreEncodedSample("com.eg.android.AlipayGphone", 2, solidLuma(90), ByteArray(100), 4_000_000_000L))
        assertEquals(0, tl.sceneCount)

        assertTrue(tl.recordPreEncodedSample("com.demo", 1, solidLuma(10), ByteArray(100), 5_000_000_000L))
        assertFalse(tl.recordPreEncodedSample("com.demo", 1, solidLuma(90), ByteArray(100), 6_000_000_000L, isPassword = true))
        assertEquals(0, tl.sceneCount)

        // CONFIRM_OR_PAUSE (WeChat / Taobao) disabled by default!
        assertFalse(tl.recordPreEncodedSample("com.tencent.mm", 3, solidLuma(100), ByteArray(100), 7_000_000_000L))
        assertFalse(tl.recordPreEncodedSample("com.taobao.taobao", 4, solidLuma(150), ByteArray(100), 8_000_000_000L))
        assertEquals(0, tl.sceneCount)
    }

    @Test
    fun purgeDuringOffLockEncodeDiscardsStaleDirtyFrame() {
        val tl = VoiceOnsetTimeline()
        val staleGen = tl.currentGeneration
        val frame = FakePlatformFrame(solidLuma(50), captureNanos = 1_000_000_000L, generation = staleGen) {
            // Simulate user locking screen or switching to 1Password mid-encode!
            tl.purge()
            ByteArray(200) { 9 }
        }
        assertFalse(
            tl.recordFrame(frame, packageName = "com.demo", windowId = 1, expectedGeneration = staleGen),
        )
        assertEquals(0, tl.sceneCount)
        assertEquals(0, tl.estimatedMemoryBytes)
    }

    @Test
    fun recordFrameRejectsStaleFrameGenerationEvenWhenExpectedGenerationIsNull() {
        val tl = VoiceOnsetTimeline()
        val staleGen = tl.currentGeneration
        tl.purge()
        val staleFrame = FakePlatformFrame(solidLuma(60), captureNanos = 2_000_000_000L, generation = staleGen)
        assertFalse(
            tl.recordFrame(staleFrame, packageName = "com.demo", windowId = 1, expectedGeneration = null),
        )
        assertEquals(0, tl.sceneCount)
    }

    @Test
    fun ttlExpiryAndPostActionGraceFilter() {
        val tl = VoiceOnsetTimeline()
        val t0 = 1_000_000_000L
        tl.recordPreEncodedSample("com.demo", 1, solidLuma(10), ByteArray(100) { 1 }, t0)
        tl.recordPreEncodedSample("com.demo", 1, solidLuma(80), ByteArray(100) { 2 }, t0 + 1_000_000_000L)
        tl.recordPreEncodedSample("com.demo", 1, solidLuma(160), ByteArray(100) { 3 }, t0 + 2_000_000_000L)

        // Expired PendingVoiceWindow (>22s TTL) returns null.
        val expired = PendingVoiceWindow(t0 + 1_000_000_000L, t0 + 1_500_000_000L, "刚才", t0, "com.demo", 1)
        assertNull(tl.buildWindow(expired, "com.demo", currentWindowId = 1, currentLuma = solidLuma(160), nowNanos = t0 + 23_000_000_000L))

        // Post-action grace filters out slices ending within 400ms of lastNonWaitActionNanos.
        val fresh = PendingVoiceWindow(t0 + 1_000_000_000L, t0 + 1_500_000_000L, "刚才", t0 + 1_500_000_000L, "com.demo", 1)
        assertNull(
            tl.buildWindow(
                fresh, "com.demo", currentWindowId = 1, currentLuma = solidLuma(160),
                lastNonWaitActionNanos = t0 + 1_200_000_000L, nowNanos = t0 + 2_500_000_000L,
            ),
        )
    }

    @Test
    fun noteVoiceActivityAndClockIntegration() {
        val mono = AtomicLong(1_000_000_000L)
        val gate = FrameDeltaGate(clock = { mono.get() })
        val tl = VoiceOnsetTimeline(nanoClock = { mono.get() }, frameDeltaGate = gate)
        assertEquals(110, run {
            tl.noteVoiceActivity(mono.get())
            tl.recommendedSampleIntervalMs(com.aircue.android.telemetry.CaptureSource.MEDIA_PROJECTION, mono.get())
        })
        assertTrue(tl.recommendedSampleIntervalMs(com.aircue.android.telemetry.CaptureSource.A11Y_SCREENSHOT, mono.get()) >= 380)
    }
}
