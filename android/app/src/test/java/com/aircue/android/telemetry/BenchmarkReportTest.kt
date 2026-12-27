package com.aircue.android.telemetry

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class BenchmarkReportTest {

    @Test
    fun emptyReportHasNoStatsAndNullCacheHitRate() {
        val report = BenchmarkReport()
        assertTrue(report.stageStats().isEmpty())
        val tokens = report.tokenTotals()
        assertFalse(tokens.usageAvailable)
        assertNull(tokens.cacheHitRate)
        assertEquals(0L, tokens.kvResetCount)
    }

    @Test
    fun computesExactNearestRankP50AndP90AndEvictsBeyond256() {
        val report = BenchmarkReport(capacityPerStage = 256)
        // Push 100 samples: 1ms..100ms
        for (ms in 1..100) {
            report.recordDurationMs(LatencyStage.T6_MODEL_TOTAL, ms.toDouble())
        }
        val stat1 = report.stageStats().single()
        assertEquals(LatencyStage.T6_MODEL_TOTAL, stat1.stage)
        assertEquals(100, stat1.count)
        assertEquals(50.0, stat1.p50Ms, 0.001)
        assertEquals(90.0, stat1.p90Ms, 0.001)

        // Push 256 samples of 200ms -> completely evicts old 1..100ms window
        repeat(256) {
            report.recordDurationMs(LatencyStage.T6_MODEL_TOTAL, 200.0)
        }
        val stat2 = report.stageStats().single()
        assertEquals(256, stat2.count)
        assertEquals(200.0, stat2.p50Ms, 0.001)
        assertEquals(200.0, stat2.p90Ms, 0.001)
    }

    @Test
    fun missingUsageNeverFabricatesZeroPercentCacheHitRate() {
        val report = BenchmarkReport()
        report.recordTokenUsage(promptTokens = 500, completionTokens = 100, usageAvailable = false)
        val afterUnavailable = report.tokenTotals()
        assertFalse(afterUnavailable.usageAvailable)
        assertNull(afterUnavailable.cacheHitRate)
        assertEquals(0L, afterUnavailable.visualTokens)
        assertTrue(report.formatSummary().contains("unavailable"))

        // OpenAI-style visual usage (cached=250 of 1000) + DeepSeek-style voice usage (hit=100, miss=100)
        report.recordTokenUsage(promptTokens = 1000, completionTokens = 120, cachedTokens = 250, isVoiceChannel = false)
        report.recordTokenUsage(promptTokens = 200, completionTokens = 40, cachedTokens = 100, cacheMissTokens = 100, isVoiceChannel = true)
        report.recordKvReset()

        val totals = report.tokenTotals()
        assertTrue(totals.usageAvailable)
        assertEquals(1120L, totals.visualTokens)
        assertEquals(240L, totals.voiceTokens)
        assertEquals(1200L, totals.promptTokens)
        assertEquals(160L, totals.completionTokens)
        assertEquals(350L, totals.cachedTokens)
        assertEquals(850L, totals.cacheMissTokens)
        assertEquals(350.0 / 1200.0, totals.cacheHitRate!!, 1e-9)
        assertEquals(1L, totals.kvResetCount)
    }

    @Test
    fun negativeAndNaNDurationsAreSafelyHandled() {
        val report = BenchmarkReport()
        report.recordDurationNanos(LatencyStage.T7_SAFETY_AND_MAP, -500L)
        report.recordDurationMs(LatencyStage.T7_SAFETY_AND_MAP, Double.NaN)
        report.recordDurationMs(LatencyStage.T7_SAFETY_AND_MAP, Double.POSITIVE_INFINITY)
        val stat = report.stageStats().single()
        assertEquals(1, stat.count)
        assertEquals(0.0, stat.p50Ms, 0.0)
    }

    @Test
    fun mixedZeroPromptCachedTurnPreservesExactDenominatorAndTokens() {
        val report = BenchmarkReport()
        // Regression for BUG-002: promptTokens=0 with explicit cached+miss must contribute to denominator & totals.
        report.recordTokenUsage(promptTokens = 0L, completionTokens = 20L, cachedTokens = 100L, cacheMissTokens = 100L, isVoiceChannel = false)
        report.recordTokenUsage(promptTokens = 1000L, completionTokens = 50L, cachedTokens = 0L, isVoiceChannel = false)

        val totals = report.tokenTotals()
        assertEquals(1200L, totals.promptTokens)
        assertEquals(1270L, totals.visualTokens)
        assertEquals(100L, totals.cachedTokens)
        assertEquals(1100L, totals.cacheMissTokens)
        assertEquals(100.0 / 1200.0, totals.cacheHitRate!!, 1e-9)
    }
}
