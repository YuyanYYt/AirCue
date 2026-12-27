package com.aircue.android.telemetry

/**
 * End-to-end AirCue Android latency pipeline stages (T0 -> T10), aligned with RFC-v2 section 4.2.
 */
enum class LatencyStage(
    val wireName: String,
    val isHighFrequency: Boolean = false
) {
    T0_MIC_FRAME("t0.mic_frame", isHighFrequency = true),
    T1_AUDIO_GUARD("t1.audio_guard", isHighFrequency = true),
    T2_VAD_ONSET_JITTER("t2.vad_onset_jitter"),
    T2_VAD_CONFIRM("t2.vad_confirm"),
    T2_ASR_PARTIAL("t2.asr_partial"),
    T3_BARGE_IN_STOP("t3.barge_in_stop"),
    T4_CAPTURE_SCREEN("t4.capture_screen"),
    T4_A11Y_TREE("t4.a11y_tree"),
    T5_RESIZE_ANNOTATE_ENCODE("t5.resize_annotate_encode"),
    T6_MODEL_TTFT("t6.model_ttft"),
    T6_MODEL_TOTAL("t6.model_total"),
    T7_SAFETY_AND_MAP("t7.safety_and_map"),
    T8_ACTION_DISPATCH("t8.action_dispatch"),
    T9_IDLE_SETTLE("t9.idle_settle"),
    T10_FEEDBACK_RENDER("t10.feedback_render")
}

/**
 * Capture backend governing adaptive sampling interval and T4 latency budget.
 */
enum class CaptureSource(val wireName: String) {
    MEDIA_PROJECTION("media_projection"),
    A11Y_SCREENSHOT("a11y_screenshot"),
    A11Y_WINDOW("a11y_window");

    companion object {
        fun fromWireName(raw: String): CaptureSource =
            entries.firstOrNull { it.wireName == raw } ?: A11Y_SCREENSHOT
    }
}

/**
 * Aggregated percentile statistics for one [LatencyStage] over a fixed-size sliding window.
 */
data class StageLatencyStat(
    val stage: LatencyStage,
    val p50Ms: Double,
    val p90Ms: Double,
    val count: Int
)

/**
 * Redacted security intervention record exposed to the diagnostics UI.
 * Uses plain [String] fields so `telemetry/` stays a zero-dependency leaf package.
 */
data class RiskBlockRecord(
    val timestampMs: Long,
    val ruleName: String,
    val riskLevel: String,
    val redactedApp: String,
    val actionKind: String
)

/**
 * Immutable telemetry snapshot pushed to Compose diagnostics UI via a throttled StateFlow (<= 4Hz).
 *
 * Honesty contract: [cacheHitRate] is `null` whenever [usageAvailable] is `false` or total prompt
 * tokens are zero; missing provider usage is never reported as a fake `0%` hit rate.
 */
data class MetricsSnapshot(
    val stageStats: List<StageLatencyStat> = emptyList(),
    val visualTokens: Long = 0L,
    val voiceTokens: Long = 0L,
    val promptTokens: Long = 0L,
    val completionTokens: Long = 0L,
    val cachedTokens: Long = 0L,
    val cacheMissTokens: Long = 0L,
    val usageAvailable: Boolean = false,
    val cacheHitRate: Double? = null,
    val kvResetCount: Long = 0L,
    val frameDeltaIntervalMs: Int = FrameDeltaGate.MP_IDLE_MS,
    val lastExitReason: String = "",
    val droppedLogCount: Long = 0L,
    val recentLogs: List<String> = emptyList(),
    val recentRiskBlocks: List<RiskBlockRecord> = emptyList(),
    val snapshotAtNanos: Long = 0L
) {
    /** Alias matching RFC-v2 wording for callers reading adaptive interval directly. */
    val adaptiveSampleIntervalMs: Int
        get() = frameDeltaIntervalMs
}
