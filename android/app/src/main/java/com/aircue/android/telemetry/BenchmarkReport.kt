package com.aircue.android.telemetry

import java.util.EnumMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.ceil
import kotlin.math.roundToLong

/**
 * Low-allocation latency and token/cache-hit aggregator backed by fixed-size `LongArray(256)`
 * circular buffers (one bucket per [LatencyStage]).
 *
 * Percentiles use the deterministic nearest-rank method (`rank = ceil(p * n)`).
 * Token usage strictly tracks [usageAvailable] so missing provider usage never produces a fake `0%`
 * cache-hit rate.
 */
class BenchmarkReport(
    val capacityPerStage: Int = DEFAULT_RING_CAPACITY
) {
    init {
        require(capacityPerStage > 0) { "capacityPerStage must be positive" }
    }

    private class StageRing(capacity: Int) {
        private val samples = LongArray(capacity)
        private var writeIndex = 0
        private var count = 0

        @Synchronized
        fun recordNanos(durationNanos: Long) {
            val safe = durationNanos.coerceAtLeast(0L)
            samples[writeIndex] = safe
            writeIndex = (writeIndex + 1) % samples.size
            if (count < samples.size) {
                count += 1
            }
        }

        @Synchronized
        fun snapshot(stage: LatencyStage): StageLatencyStat? {
            if (count == 0) return null
            val copy = LongArray(count)
            val start = if (count < samples.size) 0 else writeIndex
            for (i in 0 until count) {
                copy[i] = samples[(start + i) % samples.size]
            }
            copy.sort()
            val p50Ns = nearestRank(copy, 0.50)
            val p90Ns = nearestRank(copy, 0.90)
            return StageLatencyStat(
                stage = stage,
                p50Ms = roundMillis3(p50Ns / 1_000_000.0),
                p90Ms = roundMillis3(p90Ns / 1_000_000.0),
                count = count
            )
        }

        @Synchronized
        fun reset() {
            writeIndex = 0
            count = 0
        }
    }

    private val rings: EnumMap<LatencyStage, StageRing> = EnumMap<LatencyStage, StageRing>(LatencyStage::class.java).apply {
        for (stage in LatencyStage.entries) {
            put(stage, StageRing(capacityPerStage))
        }
    }

    private val usageLock = Any()
    private var visualTokensTotal = 0L
    private var voiceTokensTotal = 0L
    private var promptTokensTotal = 0L
    private var completionTokensTotal = 0L
    private var cachedTokensTotal = 0L
    private var cacheMissTokensTotal = 0L
    private val anyUsageAvailable = AtomicBoolean(false)
    private val kvResets = AtomicLong(0L)

    fun recordDurationNanos(stage: LatencyStage, durationNanos: Long) {
        rings.getValue(stage).recordNanos(durationNanos)
    }

    fun recordDurationMs(stage: LatencyStage, durationMs: Double) {
        if (!durationMs.isFinite() || durationMs < 0.0) return
        val nanos = (durationMs * 1_000_000.0).coerceAtMost(Long.MAX_VALUE.toDouble()).toLong()
        recordDurationNanos(stage, nanos)
    }

    /**
     * Accumulates one model/realtime usage payload.
     *
     * Pass [usageAvailable] = `false` when the upstream server omitted usage fields; counters will
     * not be polluted with fabricated zeros.
     */
    fun recordTokenUsage(
        promptTokens: Long,
        completionTokens: Long,
        cachedTokens: Long = 0L,
        cacheMissTokens: Long? = null,
        isVoiceChannel: Boolean = false,
        usageAvailable: Boolean = true
    ) {
        if (!usageAvailable) return
        val safePrompt = promptTokens.coerceAtLeast(0L)
        val safeCompletion = completionTokens.coerceAtLeast(0L)
        val safeCached = cachedTokens.coerceAtLeast(0L).let {
            if (safePrompt > 0L) it.coerceAtMost(safePrompt) else it
        }
        val safeMiss = (cacheMissTokens ?: (safePrompt - safeCached)).coerceAtLeast(0L)
        val effectivePrompt = if (safePrompt > 0L) safePrompt else (safeCached + safeMiss)
        val totalTurnTokens = effectivePrompt + safeCompletion

        synchronized(usageLock) {
            anyUsageAvailable.set(true)
            promptTokensTotal += effectivePrompt
            completionTokensTotal += safeCompletion
            cachedTokensTotal += safeCached
            cacheMissTokensTotal += safeMiss
            if (isVoiceChannel) {
                voiceTokensTotal += totalTurnTokens
            } else {
                visualTokensTotal += totalTurnTokens
            }
        }
    }

    fun recordKvReset() {
        kvResets.incrementAndGet()
    }

    fun stageStats(): List<StageLatencyStat> {
        val out = ArrayList<StageLatencyStat>(LatencyStage.entries.size)
        for (stage in LatencyStage.entries) {
            val stat = rings.getValue(stage).snapshot(stage)
            if (stat != null) {
                out.add(stat)
            }
        }
        return out
    }

    fun tokenTotals(): TokenTotals = synchronized(usageLock) {
        val available = anyUsageAvailable.get()
        val denominator = if (promptTokensTotal > 0L) {
            promptTokensTotal
        } else {
            cachedTokensTotal + cacheMissTokensTotal
        }
        val hitRate = if (available && denominator > 0L) {
            (cachedTokensTotal.toDouble() / denominator.toDouble()).coerceIn(0.0, 1.0)
        } else {
            null
        }
        TokenTotals(
            visualTokens = visualTokensTotal,
            voiceTokens = voiceTokensTotal,
            promptTokens = promptTokensTotal,
            completionTokens = completionTokensTotal,
            cachedTokens = cachedTokensTotal,
            cacheMissTokens = cacheMissTokensTotal,
            usageAvailable = available,
            cacheHitRate = hitRate,
            kvResetCount = kvResets.get()
        )
    }

    /** Formats a compact human-readable report suitable for diagnostics copy/export (zero secrets). */
    fun formatSummary(): String {
        val stats = stageStats()
        val tokens = tokenTotals()
        val sb = StringBuilder()
        sb.appendLine("AirCue Telemetry Summary")
        if (tokens.usageAvailable) {
            val hitText = tokens.cacheHitRate?.let { String.format(java.util.Locale.US, "%.1f%%", it * 100.0) } ?: "N/A"
            sb.appendLine(
                "Tokens: visual=${tokens.visualTokens} voice=${tokens.voiceTokens} " +
                    "prompt=${tokens.promptTokens} completion=${tokens.completionTokens} " +
                    "cached=${tokens.cachedTokens} miss=${tokens.cacheMissTokens} " +
                    "cacheHit=$hitText kvResets=${tokens.kvResetCount}"
            )
        } else {
            sb.appendLine("Tokens: unavailable (provider did not return usage) kvResets=${tokens.kvResetCount}")
        }
        for (stat in stats) {
            sb.appendLine(
                String.format(
                    java.util.Locale.US,
                    "%-28s P50=%8.2fms P90=%8.2fms (n=%d)",
                    stat.stage.wireName,
                    stat.p50Ms,
                    stat.p90Ms,
                    stat.count
                )
            )
        }
        return sb.toString().trimEnd()
    }

    fun reset() {
        for (ring in rings.values) {
            ring.reset()
        }
        synchronized(usageLock) {
            visualTokensTotal = 0L
            voiceTokensTotal = 0L
            promptTokensTotal = 0L
            completionTokensTotal = 0L
            cachedTokensTotal = 0L
            cacheMissTokensTotal = 0L
            anyUsageAvailable.set(false)
            kvResets.set(0L)
        }
    }

    data class TokenTotals(
        val visualTokens: Long,
        val voiceTokens: Long,
        val promptTokens: Long,
        val completionTokens: Long,
        val cachedTokens: Long,
        val cacheMissTokens: Long,
        val usageAvailable: Boolean,
        val cacheHitRate: Double?,
        val kvResetCount: Long
    )

    companion object {
        const val DEFAULT_RING_CAPACITY = 256

        private fun nearestRank(sorted: LongArray, percentile: Double): Long {
            val rank = ceil(percentile * sorted.size).toInt().coerceIn(1, sorted.size)
            return sorted[rank - 1]
        }

        private fun roundMillis3(ms: Double): Double = (ms * 1000.0).roundToLong() / 1000.0
    }
}
