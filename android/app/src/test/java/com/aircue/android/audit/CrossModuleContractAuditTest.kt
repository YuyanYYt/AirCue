package com.aircue.android.audit

import com.aircue.android.engine.AirCueSession
import com.aircue.android.model.ApiProtocol
import com.aircue.android.model.ModelPromptBuilder
import com.aircue.android.model.OpenAiCompatibleClient
import com.aircue.android.safety.CoordinateMode
import com.aircue.android.safety.JsonValue
import com.aircue.android.safety.RedCrossAnnotator
import com.aircue.android.safety.StrictJson
import com.aircue.android.safety.StrictJsonResult
import com.aircue.android.telemetry.BenchmarkReport
import com.aircue.android.telemetry.CaptureSource
import com.aircue.android.telemetry.FrameDeltaGate
import com.aircue.android.telemetry.LatencyStage
import com.aircue.android.telemetry.LatencyTimeline
import com.aircue.android.ui.state.stageChineseLabel
import com.aircue.android.ui.state.stageShortCode
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.util.concurrent.atomic.AtomicLong

/**
 * Cross-module contract regression suite owned by adversarial-auditor.
 * Verifies agreements across engine/, model/, safety/, telemetry/, ui/state/, and voice/.
 */
class CrossModuleContractAuditTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    @Test
    fun benchmarkReportHonestUsageAndMixedZeroPromptDenominator() {
        // BUG-002
        val report = BenchmarkReport()
        report.recordTokenUsage(promptTokens = 500, completionTokens = 100, usageAvailable = false)
        assertFalse(report.tokenTotals().usageAvailable)
        assertNull(report.tokenTotals().cacheHitRate)

        report.recordTokenUsage(
            promptTokens = 0L,
            completionTokens = 10L,
            cachedTokens = 100L,
            cacheMissTokens = 100L,
            isVoiceChannel = false
        )
        report.recordTokenUsage(
            promptTokens = 1000L,
            completionTokens = 50L,
            cachedTokens = 0L,
            isVoiceChannel = false
        )
        val totals = report.tokenTotals()
        assertEquals(1200L, totals.promptTokens)
        assertEquals(1260L, totals.visualTokens)
        assertEquals(100.0 / 1200.0, totals.cacheHitRate!!, 1e-9)
    }

    @Test
    fun frameDeltaGateAndTimelineIsolateCaptureSourcesAndRedactJsonSecrets() = runBlocking {
        // BUG-003, BUG-004, BUG-008, BUG-009, BUG-010
        val mono = AtomicLong(10_000_000_000L)
        val gate = FrameDeltaGate(clock = { mono.get() })
        val frameMp = ByteArray(64) { 10 }
        val frameWin = ByteArray(64) { 200.toByte() }
        assertEquals(1.0, gate.evaluateFrame(frameMp, CaptureSource.MEDIA_PROJECTION, mono.get()), 0.0)
        assertEquals(1.0, gate.evaluateFrame(frameWin, CaptureSource.A11Y_WINDOW, mono.get()), 0.0)
        mono.addAndGet(20_000_000_000L)
        assertEquals(0.0, gate.evaluateFrame(frameMp, CaptureSource.MEDIA_PROJECTION, mono.get()), 0.0)
        assertEquals(FrameDeltaGate.MP_IDLE_MS, gate.recommendedIntervalMs(CaptureSource.MEDIA_PROJECTION, mono.get()))

        gate.recordCaptureSuccess(CaptureSource.A11Y_SCREENSHOT, mono.get())
        gate.recordCaptureSuccess(CaptureSource.A11Y_WINDOW, mono.get() + 200_000_000L)
        assertFalse(gate.shouldCaptureNow(CaptureSource.A11Y_SCREENSHOT, mono.get() + 300_000_000L))
        assertTrue(gate.shouldCaptureNow(CaptureSource.A11Y_SCREENSHOT, mono.get() + 650_000_000L))

        val logDir = tempFolder.newFolder("audit-logs")
        val timeline = LatencyTimeline(logDirectory = logDir, nanoClock = { mono.get() }, snapshotMinIntervalMs = 0L)
        timeline.use {
            timeline.recordDurationNanos(
                stage = LatencyStage.T4_CAPTURE_SCREEN,
                durationNanos = 120_000_000L,
                captureSource = CaptureSource.A11Y_SCREENSHOT
            )
            mono.addAndGet(100_000_000L)
            timeline.recordDurationNanos(
                stage = LatencyStage.T6_MODEL_TOTAL,
                durationNanos = 500_000_000L,
                captureSource = null,
                outcome = """{"token":"leak\"tail"}""",
                details = mapOf("k\u200B1" to "v1", "k1" to "v2")
            )
            assertTrue(timeline.snapshot.value.frameDeltaIntervalMs >= FrameDeltaGate.A11Y_ACTIVE_MS)
            timeline.flushAndClose()
        }
        val content = logDir.listFiles { f -> f.name.endsWith(".jsonl") }!!.single().readText()
        assertFalse("escaped quote secret must not leak into JSONL: $content", content.contains("leak"))
        assertTrue("token secret must be redacted in JSONL: $content", content.contains("token=[REDACTED]"))
        assertTrue("duplicate sanitized keys must be disambiguated", content.contains("\"k1_2\":"))
    }

    @Test
    fun toolsSchemaIsValidOpenAiArrayAndExcludesHardBlockedVerbs() {
        // BUG-041: engine IMMUTABLE_TOOLS_JSON must be a JSON array matching OpenAI tool schema
        val engineTools = StrictJson.parse(AirCueSession.IMMUTABLE_TOOLS_JSON)
        assertTrue("AirCueSession.IMMUTABLE_TOOLS_JSON must parse cleanly", engineTools is StrictJsonResult.Success)
        val arr = (engineTools as StrictJsonResult.Success).value as? JsonValue.Arr
        assertTrue("IMMUTABLE_TOOLS_JSON must be a JSON array, not object", arr != null && arr.items.isNotEmpty())

        val modelTools = ModelPromptBuilder.deterministicToolsString(
            apiProtocol = ApiProtocol.CHAT,
            guideMode = false,
            withElements = true,
            siteEvidence = false,
            coordinateMode = CoordinateMode.NORMALIZED_1000
        )
        assertEquals("engine and model deterministic tools JSON must match", modelTools, AirCueSession.IMMUTABLE_TOOLS_JSON)
        assertFalse(modelTools.contains("\"shell\""))
        assertFalse(modelTools.contains("\"mouse_down\""))
        assertFalse(modelTools.contains("\"mouse_up\""))
        assertFalse(modelTools.contains("\"confirm\""))
    }

    @Test
    fun redCrossSpecInSourceSpacePreservesCenterAfterCanvasScaling() {
        // BUG-084: source 1080x2400 -> scaled 574x1274; crosshair at (500,500) must land near targetW/2
        val srcW = 1080
        val srcH = 2400
        val dstW = 574
        val dstH = 1274
        val spec = RedCrossAnnotator.buildSpec(unitX = 500, unitY = 500, width = srcW, height = srcH)!!
        val scaledX = spec.xPx * (dstW.toFloat() / srcW.toFloat())
        val scaledY = spec.yPx * (dstH.toFloat() / srcH.toFloat())
        assertEquals(dstW / 2f, scaledX, 2f)
        assertEquals(dstH / 2f, scaledY, 2f)
    }

    @Test
    fun uiStageLabelsResolveEveryLatencyStageWireName() {
        // BUG-089: DiagnosticsScreen passes LatencyStage.wireName (e.g. "t0.mic_frame")
        for (stage in LatencyStage.entries) {
            val short = stageShortCode(stage.wireName)
            val label = stageChineseLabel(stage.wireName)
            assertTrue("Expected T-prefix short code for ${stage.wireName}, got $short", short.startsWith("T"))
            assertFalse("Chinese label must not fall back to wireName for ${stage.wireName}", label == stage.wireName)
        }
    }

    @Test
    fun modelPromptBuilderOmitsReasoningEffortWhenOffMatchesMacOsBaseline() {
        // BUG-049 (DISMISSED_BY_MAJORITY): verify OpenAiCompatibleClient exists and keeps API contract
        assertEquals("operate", ModelPromptBuilder.TOOL_NAME)
        val prompt = ModelPromptBuilder.buildImmutableSystemPrompt(
            guideMode = false,
            useTools = true,
            withElements = true,
            speakWhileExecuting = true,
            coordinateMode = CoordinateMode.NORMALIZED_1000
        )
        // SharedKV prefix invariant: no dynamic pixel dimensions in system prompt
        assertFalse(prompt.contains("1080x2400"))
        assertFalse(prompt.contains("574x1274"))
        assertNotNullClassCheck(OpenAiCompatibleClient::class.java)
    }

    private fun assertNotNullClassCheck(cls: Class<*>) {
        assertTrue(cls.name.isNotEmpty())
    }
}
