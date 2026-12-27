package com.aircue.android.engine

import com.aircue.android.voice.BargeInDetector
import com.aircue.android.voice.SpeechBargeIn
import com.aircue.android.voice.SpeechDecision
import com.aircue.android.voice.SpeechPacket
import com.aircue.android.voice.SpeechSteering
import com.aircue.android.voice.SteeringContext
import com.aircue.android.voice.TranscriptCursor
import com.aircue.android.voice.VoiceTranscriptProcessor
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

class TranscriptCursorAndSteeringTest {

    @Test
    fun timestampJitterWithin350msPreservesCommittedWithoutDriftFollowing() {
        val cursor = TranscriptCursor()
        // First estimate 1000ms, emit an early clause after 2 repeated partials.
        val p1 = SpeechPacket(text = "打开微信，然后搜索张三", sentenceId = 1000L, sentenceIdIsTimestamp = true)
        cursor.update(p1)
        val r2 = cursor.update(p1)
        assertEquals(listOf("打开微信"), r2.clauses.map { it.text })

        // Provider jitters begin_time by +200ms (1200ms) -> SAME sentence! Must NOT clear committed!
        val pJitter = SpeechPacket(
            text = "打开微信，然后搜索张三",
            sentenceId = 1200L,
            sentenceIdIsTimestamp = true,
            sentenceEnded = true,
        )
        val r3 = cursor.update(pJitter)
        assertEquals(listOf("然后搜索张三"), r3.clauses.map { it.text })

        // Late replay within +250ms of completed start (1200) with identical text -> dropped!
        val pLate = SpeechPacket(
            text = "打开微信，然后搜索张三",
            sentenceId = 1350L,
            sentenceIdIsTimestamp = true,
        )
        assertTrue(cursor.update(pLate).clauses.isEmpty())
    }

    @Test
    fun secondPassAnchorRecoveryAndNegationPreservingStopPrefix() {
        val cursor = TranscriptCursor()
        // Commit "打开谷歌" early via repeated partials.
        val first = SpeechPacket(text = "打开谷歌，然后搜一下天气", sentenceId = 1L)
        cursor.update(first)
        val emitted = cursor.update(first)
        assertEquals(listOf("打开谷歌"), emitted.clauses.map { it.text })

        // Second-pass ASR rewrites "打开谷歌" -> "打开Google，然后搜一下天气" (settled final).
        val rewritten = SpeechPacket(
            text = "打开Google，然后搜一下天气",
            sentenceId = 1L,
            sentenceEnded = true,
        )
        val recovered = cursor.update(rewritten, settled = true)
        assertEquals(listOf("然后搜一下天气"), recovered.clauses.map { it.text })

        // Negation preservation: partial stop "停止" expanded to "停止播放" MUST NOT drop "停止" and emit "播放".
        val stopCursor = TranscriptCursor()
        val partialStop = stopCursor.update(SpeechPacket(text = "停止", sentenceId = 2L))
        assertEquals("停止", partialStop.livePartial)
        assertTrue(stopCursor.commitLivePartial(partialStop.livePartialToken))

        val expanded = stopCursor.update(SpeechPacket(text = "停止播放", sentenceId = 2L, sentenceEnded = true))
        assertEquals(listOf("停止播放"), expanded.clauses.map { it.text })
    }

    @Test
    fun settledTrueLastFalseCommitsWithoutEndingSentenceOrFakingLast() {
        val cursor = TranscriptCursor()
        val res = cursor.update(
            SpeechPacket(text = "打开设置", sentenceId = 5L, last = false, sentenceEnded = false),
            settled = true,
        )
        assertEquals(listOf("打开设置"), res.clauses.map { it.text })
        // Subsequent packet with SAME sentenceId=5 is NOT rejected as completedId<=done!
        val next = cursor.update(
            SpeechPacket(text = "打开设置，然后点击蓝牙", sentenceId = 5L, last = false, sentenceEnded = false),
            settled = true,
        )
        assertEquals(listOf("然后点击蓝牙"), next.clauses.map { it.text })
    }

    @Test
    fun partialStopCommitsSynchronouslyAndBlocksDuplicateFinalTrigger() {
        val busy = AtomicBoolean(true)
        val stopCount = AtomicInteger(0)
        val proc = VoiceTranscriptProcessor(
            shouldHandlePartialStop = { _, _, _ -> busy.get() },
            onEmergencyStop = { _, _, _ ->
                stopCount.incrementAndGet()
                busy.set(false)
            },
        )
        // Partial stop fires synchronously under serial lock.
        val r1 = proc.process(SpeechPacket(text = "停下", sentenceId = 10L), onsetNanos = 100L)
        assertNotNull(r1.partialStop)
        assertEquals(1, stopCount.get())

        // Final packet with exact same stop word MUST NOT emit a duplicate stop clause!
        val r2 = proc.process(SpeechPacket(text = "停下。", sentenceId = 10L, sentenceEnded = true), settled = true)
        assertNull(r2.partialStop)
        assertTrue("Final replay after committed partial stop must be empty: ${r2.clauses}", r2.clauses.isEmpty())
    }

    @Test
    fun quotedAndDictationStopWordsDoNotTriggerBargeIn() {
        val detector = BargeInDetector(isBusyOrQueuedProvider = { true }, isDictationProtectedProvider = { false })
        assertTrue(detector.shouldTriggerPartialStop("停下"))
        assertFalse(SpeechBargeIn.isStop("“停下”", partial = true))
        assertFalse(SpeechBargeIn.isStop("「stop」", partial = true))
        assertFalse(SpeechBargeIn.isStop("停下", partial = true, dictationProtected = true))

        // Token mismatch on commitLivePartial does not commit a newer unrelated partial.
        val cursor = TranscriptCursor()
        val u1 = cursor.update(SpeechPacket(text = "停下", sentenceId = 20L))
        val u2 = cursor.update(SpeechPacket(text = "打开相机", sentenceId = 20L))
        assertFalse(cursor.commitLivePartial(expectedToken = u1.livePartialToken))
        assertEquals("打开相机", u2.livePartial)
    }

    @Test
    fun speechSteeringHandlesCorrectionQueueDuplicateAndSurrogates() {
        val ctx = SteeringContext(activeGoal = "搜索苹果", activeGoalIsSearchOrOpen = true)
        assertEquals(SpeechDecision.Stop, SpeechSteering.classify("停一下", ctx))
        assertEquals(SpeechDecision.Duplicate, SpeechSteering.classify("帮我搜一下苹果", ctx))
        assertEquals(SpeechDecision.Queue, SpeechSteering.classify("然后点击第一个", ctx))
        val steer = SpeechSteering.classify("不对，改成搜索香蕉", ctx)
        assertTrue(steer is SpeechDecision.Steer && (steer as SpeechDecision.Steer).goal.contains("香蕉"))

        // Code-point safety: emoji inside ASR rewrite must never produce lone surrogates.
        val cursor = TranscriptCursor()
        val emojiRes = cursor.update(SpeechPacket(text = "输入😀开心", sentenceId = 30L, sentenceEnded = true), settled = true)
        assertEquals(listOf("输入😀开心"), emojiRes.clauses.map { it.text })
    }
}
