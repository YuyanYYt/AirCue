package com.aircue.android.voice

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.atomic.AtomicInteger

class TranscriptCursorAndBargeInTest {

    @Test
    fun timestampSentenceIdDriftDoesNotResetCommittedOrReplayClause() {
        val cursor = TranscriptCursor()
        val p1 = SpeechPacket("打开浏览器，然后搜索春天", sentenceId = 1000L, sentenceIdIsTimestamp = true)
        val r1 = cursor.update(p1)
        assertTrue(r1.clauses.isEmpty())
        val r2 = cursor.update(p1)
        assertEquals(listOf("打开浏览器"), r2.clauses.map { it.text })

        // Provider drifts begin_time by +180ms (within ±350ms tolerance relative to first estimate 1000).
        val pDrifted = SpeechPacket(
            "打开浏览器，然后搜索春天",
            sentenceId = 1180L,
            sentenceEnded = true,
            sentenceIdIsTimestamp = true,
        )
        val r3 = cursor.update(pDrifted)
        // Preserves leading sequential connector "然后" (matching macOS Sources/Voice.swift suffix()).
        assertEquals(listOf("然后搜索春天"), r3.clauses.map { it.text })
        assertTrue(r3.clauses.first().continuation)

        // Late duplicate within +250ms with identical normalized text must be dropped.
        val lateDup = SpeechPacket(
            "打开浏览器然后搜索春天",
            sentenceId = 1350L,
            sentenceEnded = true,
            sentenceIdIsTimestamp = true,
        )
        assertTrue(cursor.update(lateDup).clauses.isEmpty())
    }

    @Test
    fun timestampToleranceNeverFollowsDriftForever() {
        val cursor = TranscriptCursor()
        cursor.update(SpeechPacket("打开浏览器，然后搜索", sentenceId = 1000L, sentenceIdIsTimestamp = true))
        cursor.update(SpeechPacket("打开浏览器，然后搜索", sentenceId = 1250L, sentenceIdIsTimestamp = true))
        // Drift of +400ms from FIRST estimate 1000 (even though only +150ms from 1250) starts a new sentence.
        val r = cursor.update(SpeechPacket("新的句子", sentenceId = 1400L, sentenceEnded = true, sentenceIdIsTimestamp = true))
        assertEquals(listOf("新的句子"), r.clauses.map { it.text })
    }

    @Test
    fun stableNumericSentenceIdIgnoresTimestampToleranceAndNegativeIds() {
        val cursor = TranscriptCursor()
        assertTrue(cursor.update(SpeechPacket("忽略负编号", sentenceId = -1L, sentenceEnded = true)).clauses.isEmpty())
        val first = cursor.update(SpeechPacket("第一句", sentenceId = 5L, sentenceEnded = true))
        assertEquals(listOf("第一句"), first.clauses.map { it.text })
        // Duplicate or lower stable ID dropped even though |5 - 5| <= 350.
        assertTrue(cursor.update(SpeechPacket("旧句重发", sentenceId = 5L, sentenceEnded = true)).clauses.isEmpty())
        assertTrue(cursor.update(SpeechPacket("更旧", sentenceId = 3L, sentenceEnded = true)).clauses.isEmpty())
    }

    @Test
    fun secondPassAnchorRecoveryHandlesInsertedAndRewrittenPrefix() {
        val cursor = TranscriptCursor()
        val partial = SpeechPacket("打开谷歌浏览器，然后搜索音乐", sentenceId = 1L)
        cursor.update(partial)
        val early = cursor.update(partial)
        assertEquals(listOf("打开谷歌浏览器"), early.clauses.map { it.text })

        // Second-pass ASR rewrites "谷歌" -> "Google" on settled final.
        val settled = SpeechPacket("打开Google浏览器，然后搜索音乐", sentenceId = 1L, sentenceEnded = true)
        val finalResult = cursor.update(settled)
        assertEquals(listOf("然后搜索音乐"), finalResult.clauses.map { it.text })
    }

    @Test
    fun partialStopCommitsSynchronouslyAndPreventsFinalDoubleTriggerAndPreservesNegation() {
        val epoch = AtomicInteger(0)
        val processor = VoiceTranscriptProcessor(
            shouldHandlePartialStop = { _, _, _ -> true },
            onEmergencyStop = { _, _, _ -> epoch.incrementAndGet() },
        )

        // Combined packet: stop word followed by next command.
        val r1 = processor.process(SpeechPacket("停下，打开备忘录", sentenceId = 10L))
        assertNotNull(r1.partialStop)
        assertEquals("停下", r1.partialStop!!.stopPhrase)
        assertEquals(1, epoch.get())

        // Final revision expands "停下" -> "停一下" and keeps trailing clause "打开备忘录".
        val r2 = processor.process(SpeechPacket("停一下，打开备忘录", sentenceId = 10L, sentenceEnded = true))
        assertNull(r2.partialStop)
        assertEquals(1, epoch.get())
        assertEquals(listOf("打开备忘录"), r2.clauses.map { it.text })

        // Negation revision: "停止" -> "停止播放" MUST preserve "停止播放" instead of emitting "播放"!
        val r3 = processor.process(SpeechPacket("停止", sentenceId = 11L))
        assertNotNull(r3.partialStop)
        val r4 = processor.process(SpeechPacket("停止播放", sentenceId = 11L, sentenceEnded = true))
        assertEquals(listOf("停止播放"), r4.clauses.map { it.text })
    }

    @Test
    fun earlyClauseDoesNotSplitCorrectionsQuotesOrStammers() {
        val cursor = TranscriptCursor()
        // Correction prefix must not split off "说错了"
        val corr = SpeechPacket("说错了，打开备忘录", sentenceId = 1L)
        assertTrue(cursor.update(corr).clauses.isEmpty())
        assertTrue(cursor.update(corr).clauses.isEmpty())

        // Stammer restart must not dispatch first fragment early
        val stammerCursor = TranscriptCursor()
        val stammer = SpeechPacket("打开浏览器，打开浏览器搜索春天", sentenceId = 2L)
        assertTrue(stammerCursor.update(stammer).clauses.isEmpty())
        assertTrue(stammerCursor.update(stammer).clauses.isEmpty())

        // Quoted content must not split inside quotes
        val quoteCursor = TranscriptCursor()
        val quoted = SpeechPacket("输入“你好，然后打开设置”", sentenceId = 3L)
        assertTrue(quoteCursor.update(quoted).clauses.isEmpty())
        assertTrue(quoteCursor.update(quoted).clauses.isEmpty())
    }

    @Test
    fun settledDoesNotFabricateLastAndFinishPendingDrainsOnce() {
        val cursor = TranscriptCursor()
        val p = SpeechPacket("打开相册", last = false)
        assertTrue(cursor.update(p, settled = false).clauses.isEmpty())

        // Silent settle commits pending without terminating stream.
        val settled = cursor.update(p, settled = true)
        assertEquals(listOf("打开相册"), settled.clauses.map { it.text })
        assertNull(cursor.finishPending())

        // Subsequent real isFinal with same text must not replay.
        assertTrue(cursor.update(SpeechPacket("打开相册", last = true)).clauses.isEmpty())

        // Pending partial drained cleanly on empty terminal ack.
        val cursor2 = TranscriptCursor()
        cursor2.update(SpeechPacket("搜索天气", last = false))
        assertEquals("搜索天气", cursor2.finishPending())
        assertNull(cursor2.finishPending())
    }

    @Test
    fun surrogatePairEmojiNeverSplitsAcrossNormalizationOrSlicing() {
        val emoji = "🚀" // 1 code point, 2 UTF-16 chars
        val text = "发送${emoji}${emoji}，然后打开设置"
        val cursor = TranscriptCursor()
        val p = SpeechPacket("打开${emoji}应用，然后搜索${emoji}新闻", sentenceId = 9L)
        cursor.update(p)
        val early = cursor.update(p)
        assertEquals(listOf("打开${emoji}应用"), early.clauses.map { it.text })
        val finalRes = cursor.update(p.copy(sentenceEnded = true))
        assertEquals(listOf("然后搜索${emoji}新闻"), finalRes.clauses.map { it.text })

        val sliced = UnicodeCodePointUtils.takeLastCodePoints(text, 4)
        assertEquals("打开设置", sliced)
        val emojiTail = UnicodeCodePointUtils.takeLastCodePoints("A${emoji}${emoji}", 2)
        assertEquals("${emoji}${emoji}", emojiTail)
        assertFalse(Character.isLowSurrogate(emojiTail.first()))
        assertFalse(Character.isHighSurrogate(emojiTail.last()))
    }

    @Test
    fun tokenGatedCommitLivePartialRejectsStaleToken() {
        val cursor = TranscriptCursor()
        val r1 = cursor.update(SpeechPacket("停一下", sentenceId = 1L))
        val token1 = r1.livePartialToken
        cursor.update(SpeechPacket("打开微信", sentenceId = 2L))
        assertFalse(cursor.commitLivePartial(expectedToken = token1))
        assertEquals("打开微信", cursor.currentLivePartial)
    }

    @Test
    fun bargeInAndSteeringRespectQuotesDictationAndDedup() {
        assertTrue(SpeechBargeIn.isStop("停一下", partial = true))
        assertFalse(SpeechBargeIn.isStop("停", partial = true))
        assertTrue(SpeechBargeIn.isStop("停", partial = false))
        assertFalse(SpeechBargeIn.isStop("“停一下”", partial = true))
        assertFalse(SpeechBargeIn.isStop("停一下", partial = true, dictationProtected = true))
        assertEquals(
            SpeechBargeIn.StopSplit("停一下", "打开微信"),
            SpeechBargeIn.splitStop("停一下，打开微信", partial = true),
        )

        val ctx = SteeringContext(activeGoal = "帮我打开微信")
        assertEquals(SpeechDecision.Duplicate, SpeechSteering.classify("打开微信吧", ctx))
        assertEquals(SpeechDecision.Stop, SpeechSteering.classify("算了", ctx))
        assertEquals(SpeechDecision.Queue, SpeechSteering.classify("然后搜索张三", ctx))
        assertEquals(SpeechDecision.Steer("加口字旁的嗯"), SpeechSteering.classify("加口字旁的嗯", ctx))
        assertEquals(
            SpeechDecision.Queue,
            SpeechSteering.classify("点击第一个", SteeringContext(activeGoal = "搜索猫", activeGoalIsSearchOrOpen = true)),
        )
        assertTrue(SpeechSteering.isVisualVerificationQuestion("左边那个按钮对吗？"))
        assertEquals("在当前对话框中输入并提交：你好", SpeechSteering.mergeDialogInput("你好。"))
        assertEquals(
            "帮我将文件，拖动到文件夹",
            SpeechSteering.mergeDanglingPredicateIfNeeded("帮我将文件", "拖动到文件夹"),
        )
    }

    @Test
    fun invisibleCharsDoNotBypassPartialStopOrSplitStop() {
        assertTrue(SpeechBargeIn.isStop("停\u200B下", partial = true))
        assertFalse(SpeechBargeIn.isStop("\u200B“停一下”", partial = true))
        assertEquals(
            SpeechBargeIn.StopSplit("停下", "打开微信"),
            SpeechBargeIn.splitStop("停\u200B下，打开微信", partial = true),
        )
        val triggered = AtomicInteger(0)
        val processor = VoiceTranscriptProcessor(
            shouldHandlePartialStop = { _, _, _ -> true },
            onEmergencyStop = { phrase, _, _ ->
                assertEquals("停下", phrase)
                triggered.incrementAndGet()
            },
        )
        val res = processor.process(SpeechPacket("停\u200B下", sentenceId = 20L))
        assertNotNull(res.partialStop)
        assertEquals(1, triggered.get())
    }

    @Test
    fun emergencyStopCallbackRunsOutsideCursorLock() {
        lateinit var processor: VoiceTranscriptProcessor
        val reenteredFromOtherThread = AtomicInteger(0)
        processor = VoiceTranscriptProcessor(
            shouldHandlePartialStop = { _, _, _ -> true },
            onEmergencyStop = { _, _, _ ->
                // A second thread acquires the cursor lock during onEmergencyStop; would deadlock if held.
                val t = Thread {
                    processor.reset()
                    reenteredFromOtherThread.set(1)
                }
                t.start()
                t.join(1_000L)
                assertFalse("Cursor lock must not be held while invoking onEmergencyStop", t.isAlive)
            },
        )
        val res = processor.process(SpeechPacket("停下", sentenceId = 30L))
        assertNotNull(res.partialStop)
        assertEquals(1, reenteredFromOtherThread.get())
    }
}
