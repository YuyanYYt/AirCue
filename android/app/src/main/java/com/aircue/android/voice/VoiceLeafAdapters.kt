package com.aircue.android.voice

import com.aircue.android.safety.TextSecurity
import com.aircue.android.telemetry.LatencyStage
import com.aircue.android.telemetry.LatencyTimeline
import com.aircue.android.telemetry.NanoClock

/**
 * Production [VoiceTextSanitizer] delegating directly to `com.aircue.android.safety.TextSecurity`
 * (zero duplicated security rules).
 */
object SafetyVoiceTextSanitizer : VoiceTextSanitizer {
    override fun stripInvisibleChars(text: String): String = TextSecurity.stripInvisibleChars(text)
    override fun redactSensitive(text: String): String = TextSecurity.redactSensitive(text)
}

/**
 * Production [VoiceNanoClock] backed by `com.aircue.android.telemetry.NanoClock`.
 */
class TelemetryVoiceNanoClock(private val clock: NanoClock) : VoiceNanoClock {
    override fun nowNanos(): Long = clock.nowNanos()
}

/**
 * Production [VoiceTelemetrySink] forwarding voice timings to `com.aircue.android.telemetry.LatencyTimeline`.
 */
class TelemetryVoiceSink(
    private val timeline: LatencyTimeline,
) : VoiceTelemetrySink {
    override fun recordDurationNanos(stageName: String, durationNanos: Long, detail: String) {
        val stage = mapStage(stageName) ?: return
        timeline.recordDurationNanos(
            stage = stage,
            durationNanos = durationNanos,
            outcome = "ok",
            details = if (detail.isEmpty()) emptyMap() else mapOf("detail" to detail),
        )
    }

    override fun recordEvent(stageName: String, detail: String) {
        val stage = mapStage(stageName) ?: return
        timeline.recordDurationNanos(
            stage = stage,
            durationNanos = 0L,
            outcome = "event",
            details = if (detail.isEmpty()) emptyMap() else mapOf("detail" to detail),
        )
    }

    override fun recordError(stageName: String, code: Int, message: String) {
        val stage = mapStage(stageName) ?: LatencyStage.T2_ASR_PARTIAL
        val safeMsg = UnicodeCodePointUtils.takeCodePoints(TextSecurity.redactSensitive(message), 160)
        timeline.recordDurationNanos(
            stage = stage,
            durationNanos = 0L,
            outcome = "error_$code",
            details = mapOf("msg" to safeMsg),
        )
    }

    private fun mapStage(name: String): LatencyStage? = when (name) {
        "t0.mic_frame" -> LatencyStage.T0_MIC_FRAME
        "t1.audio_guard" -> LatencyStage.T1_AUDIO_GUARD
        "t2.vad_onset_jitter" -> LatencyStage.T2_VAD_ONSET_JITTER
        "t2.vad_confirm" -> LatencyStage.T2_VAD_CONFIRM
        "t2.asr_partial" -> LatencyStage.T2_ASR_PARTIAL
        "t3.barge_in_stop" -> LatencyStage.T3_BARGE_IN_STOP
        else -> null
    }
}
