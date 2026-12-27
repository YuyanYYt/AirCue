package com.aircue.android.telemetry

import java.util.EnumMap
import kotlin.math.abs

/**
 * Luma frame-difference gate and source-aware adaptive sampling controller.
 *
 * Ports `cpt_delta` from `Core/src/lib.rs`: counts the fraction of luminance sample bytes whose
 * unsigned absolute difference exceeds [LUMA_DIFF_THRESHOLD] (`20`). Empty, mismatched, or
 * oversized buffers conservatively return `1.0` (changed).
 *
 * Adaptive intervals are split by [CaptureSource] per RFC-v2 section 4.2 & 5:
 * - [CaptureSource.MEDIA_PROJECTION]: `110ms` (active) -> `280ms` (moderate) -> `650ms` (idle)
 * - [CaptureSource.A11Y_SCREENSHOT]: `380ms` (active, above AOSP ~333ms cap) -> `500ms` -> `650ms`,
 *   with exponential backoff up to `1200ms` when rate-limited (error code 3).
 * - [CaptureSource.A11Y_WINDOW]: `280ms` (active) -> `650ms` (idle)
 */
class FrameDeltaGate(
    private val clock: NanoClock = NanoClock.SYSTEM,
    val sceneChangeThreshold: Double = DEFAULT_SCENE_CHANGE_THRESHOLD
) {
    private val lock = Any()
    private var lastChangeNanos: Long? = null
    private var lastVoiceNanos: Long? = null
    private val lastCaptureNanosBySource = EnumMap<CaptureSource, Long>(CaptureSource::class.java)
    private val referenceLumaBySource = EnumMap<CaptureSource, ByteArray>(CaptureSource::class.java)
    private var rateLimitBackoffStep: Int = 0
    private var consecutiveSuccesses: Int = 0
    private var backoffUntilNanos: Long? = null

    init {
        require(sceneChangeThreshold.isFinite() && sceneChangeThreshold in 0.0..1.0) {
            "sceneChangeThreshold must be finite and in [0.0, 1.0]"
        }
    }

    /** Records speech onset or active voice to temporarily boost sampling cadence. */
    fun noteVoiceActivity(nowNanos: Long = clock.nowNanos()) {
        synchronized(lock) {
            val prev = lastVoiceNanos
            lastVoiceNanos = if (prev == null || nowNanos > prev) nowNanos else prev
        }
    }

    /** Records a scene transition detected externally (e.g. window switch or `VoiceOnsetTimeline`). */
    fun noteSceneChange(nowNanos: Long = clock.nowNanos()) {
        synchronized(lock) {
            val prev = lastChangeNanos
            lastChangeNanos = if (prev == null || nowNanos > prev) nowNanos else prev
        }
    }

    /**
     * Compares [lumaSample] against the frozen reference sample for [source] using `cpt_delta`.
     * Updates the reference sample only when changed (or on the first sample / source switch)
     * so slow crossfades cannot drift silently beneath [sceneChangeThreshold].
     *
     * Returns the measured changed ratio in `[0.0, 1.0]`.
     */
    fun evaluateFrame(
        lumaSample: ByteArray,
        source: CaptureSource,
        nowNanos: Long = clock.nowNanos()
    ): Double {
        synchronized(lock) {
            val reference = referenceLumaBySource[source]
            val ratio = if (reference == null) 1.0 else delta(reference, lumaSample)
            val changed = ratio >= sceneChangeThreshold
            if (changed) {
                if (lumaSample.isNotEmpty() && lumaSample.size <= MAX_SAMPLE_BYTES) {
                    referenceLumaBySource[source] = lumaSample.copyOf()
                } else {
                    referenceLumaBySource.remove(source)
                }
                val prevChange = lastChangeNanos
                lastChangeNanos = if (prevChange == null || nowNanos > prevChange) nowNanos else prevChange
            }
            return ratio
        }
    }

    /**
     * Returns the recommended sampling interval in milliseconds for [source] at [nowNanos].
     * Guarantees a hard minimum of [A11Y_ACTIVE_MS] (`380ms`) on [CaptureSource.A11Y_SCREENSHOT].
     */
    fun recommendedIntervalMs(
        source: CaptureSource,
        nowNanos: Long = clock.nowNanos()
    ): Int = synchronized(lock) {
        recommendedIntervalLocked(source, nowNanos)
    }

    private fun recommendedIntervalLocked(source: CaptureSource, nowNanos: Long): Int {
        val changeAgeNs = ageNanos(nowNanos, lastChangeNanos)
        val voiceAgeNs = ageNanos(nowNanos, lastVoiceNanos)
        val isActive = (changeAgeNs != null && changeAgeNs < ACTIVE_CHANGE_WINDOW_NS) ||
            (voiceAgeNs != null && voiceAgeNs < ACTIVE_VOICE_WINDOW_NS)
        val isModerate = (changeAgeNs != null && changeAgeNs < MODERATE_WINDOW_NS) ||
            (voiceAgeNs != null && voiceAgeNs < MODERATE_WINDOW_NS)

        return when (source) {
            CaptureSource.MEDIA_PROJECTION -> when {
                isActive -> MP_ACTIVE_MS
                isModerate -> MP_MODERATE_MS
                else -> MP_IDLE_MS
            }

            CaptureSource.A11Y_SCREENSHOT -> {
                val base = when {
                    isActive -> A11Y_ACTIVE_MS
                    isModerate -> A11Y_MODERATE_MS
                    else -> A11Y_IDLE_MS
                }
                val backoffMs = a11yBackoffIntervalMs(rateLimitBackoffStep)
                maxOf(A11Y_ACTIVE_MS, base, backoffMs)
            }

            CaptureSource.A11Y_WINDOW -> if (isActive || isModerate) WINDOW_ACTIVE_MS else WINDOW_IDLE_MS
        }
    }

    /** Returns `true` if a new capture for [source] is permitted at [nowNanos]. */
    fun shouldCaptureNow(
        source: CaptureSource,
        nowNanos: Long = clock.nowNanos()
    ): Boolean = synchronized(lock) {
        nextDelayMsLocked(source, nowNanos) <= 0L
    }

    /** Returns remaining wait time in milliseconds before the next capture is permitted (`>= 0`). */
    fun nextDelayMs(
        source: CaptureSource,
        nowNanos: Long = clock.nowNanos()
    ): Long = synchronized(lock) {
        nextDelayMsLocked(source, nowNanos)
    }

    private fun nextDelayMsLocked(source: CaptureSource, nowNanos: Long): Long {
        if (source == CaptureSource.A11Y_SCREENSHOT) {
            val until = backoffUntilNanos
            if (until != null && nowNanos < until) {
                return nanosToCeilMs(until - nowNanos)
            }
        }
        val prev = lastCaptureNanosBySource[source] ?: return 0L
        if (nowNanos < prev) {
            // Protect against anomalous backward clock jumps without stalling permanently.
            return 0L
        }
        val intervalNs = recommendedIntervalLocked(source, nowNanos).toLong() * NANOS_PER_MS
        val elapsedNs = nowNanos - prev
        val remainingNs = intervalNs - elapsedNs
        return if (remainingNs <= 0L) 0L else nanosToCeilMs(remainingNs)
    }

    /** Marks that a capture attempt finished successfully for [source]. */
    fun recordCaptureSuccess(
        source: CaptureSource,
        nowNanos: Long = clock.nowNanos()
    ) {
        synchronized(lock) {
            lastCaptureNanosBySource[source] = nowNanos
            if (source == CaptureSource.A11Y_SCREENSHOT && rateLimitBackoffStep > 0) {
                consecutiveSuccesses += 1
                if (consecutiveSuccesses >= SUCCESSES_TO_RECOVER_BACKOFF) {
                    rateLimitBackoffStep -= 1
                    consecutiveSuccesses = 0
                }
            }
            if (source == CaptureSource.A11Y_SCREENSHOT) {
                backoffUntilNanos = null
            }
        }
    }

    /**
     * Records `ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT` (code 3) on the `a11y_screenshot` path,
     * applying capped exponential backoff (`380 -> 760 -> 1200ms`).
     */
    fun recordRateLimited(nowNanos: Long = clock.nowNanos()): Int = synchronized(lock) {
        lastCaptureNanosBySource[CaptureSource.A11Y_SCREENSHOT] = nowNanos
        consecutiveSuccesses = 0
        rateLimitBackoffStep = (rateLimitBackoffStep + 1).coerceAtMost(MAX_BACKOFF_STEP)
        val backoffMs = a11yBackoffIntervalMs(rateLimitBackoffStep)
        backoffUntilNanos = saturatingAdd(nowNanos, backoffMs.toLong() * NANOS_PER_MS)
        backoffMs
    }

    /** Clears reference frame and timing state (e.g., on screen lock, vault focus, or reset). */
    fun reset() {
        synchronized(lock) {
            lastChangeNanos = null
            lastVoiceNanos = null
            lastCaptureNanosBySource.clear()
            referenceLumaBySource.clear()
            rateLimitBackoffStep = 0
            consecutiveSuccesses = 0
            backoffUntilNanos = null
        }
    }

    private fun a11yBackoffIntervalMs(step: Int): Int = when {
        step <= 0 -> A11Y_ACTIVE_MS
        step == 1 -> A11Y_BACKOFF_STEP_1_MS
        else -> A11Y_BACKOFF_MAX_MS
    }

    private fun ageNanos(nowNanos: Long, thenNanos: Long?): Long? {
        if (thenNanos == null || nowNanos < thenNanos) return null
        return nowNanos - thenNanos
    }

    private fun nanosToCeilMs(nanos: Long): Long {
        if (nanos <= 0L) return 0L
        return (nanos + NANOS_PER_MS - 1L) / NANOS_PER_MS
    }

    private fun saturatingAdd(a: Long, b: Long): Long {
        val sum = a + b
        return if (((a xor sum) and (b xor sum)) < 0L) Long.MAX_VALUE else sum
    }

    companion object {
        const val LUMA_DIFF_THRESHOLD = 20
        const val MAX_SAMPLE_BYTES = 16 * 1024 * 1024
        const val DEFAULT_SCENE_CHANGE_THRESHOLD = 0.065

        const val MP_ACTIVE_MS = 110
        const val MP_MODERATE_MS = 280
        const val MP_IDLE_MS = 650

        const val A11Y_ACTIVE_MS = 380
        const val A11Y_MODERATE_MS = 500
        const val A11Y_IDLE_MS = 650
        const val A11Y_BACKOFF_STEP_1_MS = 760
        const val A11Y_BACKOFF_MAX_MS = 1200

        const val WINDOW_ACTIVE_MS = 280
        const val WINDOW_IDLE_MS = 650

        private const val MAX_BACKOFF_STEP = 2
        private const val SUCCESSES_TO_RECOVER_BACKOFF = 2
        private const val NANOS_PER_MS = 1_000_000L
        private const val ACTIVE_CHANGE_WINDOW_NS = 4_000_000_000L
        private const val ACTIVE_VOICE_WINDOW_NS = 5_000_000_000L
        private const val MODERATE_WINDOW_NS = 15_000_000_000L

        /**
         * Kotlin port of Rust `cpt_delta(a, b, len)`.
         * Uses unsigned byte comparison (`and 0xFF`) so values `0` and `255` differ by `255`.
         */
        fun delta(a: ByteArray?, b: ByteArray?): Double {
            if (a == null || b == null || a.isEmpty() || b.isEmpty() || a.size != b.size) {
                return 1.0
            }
            val len = a.size
            if (len > MAX_SAMPLE_BYTES) {
                return 1.0
            }
            var changed = 0
            for (i in 0 until len) {
                val lhs = a[i].toInt() and 0xFF
                val rhs = b[i].toInt() and 0xFF
                if (abs(lhs - rhs) > LUMA_DIFF_THRESHOLD) {
                    changed += 1
                }
            }
            return changed.toDouble() / len.toDouble()
        }
    }
}
