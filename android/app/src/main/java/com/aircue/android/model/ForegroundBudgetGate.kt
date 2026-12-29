package com.aircue.android.model

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.util.UUID

/**
 * Coordinates foreground vs background HTTP request budgets so warmups or slow reflections
 * yield immediately to active user steps and back off on HTTP 429 cooldowns.
 * Uses an injectable monotonic nanosecond clock for deterministic JVM unit tests.
 */
class ForegroundBudgetGate(
    private val clockNanos: () -> Long = { System.nanoTime() },
    private val quietWindowMs: Long = 1_500L,
    private val rateLimitCooldownMs: Long = 120_000L,
    private val normalizeKey: (String) -> String = { it.trim().lowercase() }
) {
    private data class BackgroundEntry(
        val endpointKey: String,
        val globalQuiet: Boolean,
        val cancel: () -> Unit
    )

    private val mutex = Mutex()
    private val foregroundByEndpoint = mutableMapOf<String, Int>()
    private val lastForegroundEndedNanos = mutableMapOf<String, Long>()
    private var lastAnyForegroundEndedNanos: Long? = null
    private val rateLimitedUntilNanos = mutableMapOf<String, Long>()
    private val backgroundCancels = mutableMapOf<String, BackgroundEntry>()

    private fun bucketKey(endpoint: String, authScope: String): String {
        val ep = normalizeKey(endpoint)
        val scope = authScope.trim().lowercase()
        return if (scope.isEmpty() || scope == DEFAULT_AUTH_SCOPE) ep else "$scope|$ep"
    }

    suspend fun <T> withForeground(
        endpoint: String,
        authScope: String = DEFAULT_AUTH_SCOPE,
        block: suspend () -> T
    ): T {
        beginForeground(endpoint, authScope)
        try {
            return block()
        } finally {
            endForeground(endpoint, authScope)
        }
    }

    suspend fun beginForeground(endpoint: String, authScope: String = DEFAULT_AUTH_SCOPE) {
        val ep = bucketKey(endpoint, authScope)
        val toCancel = mutex.withLock {
            foregroundByEndpoint[ep] = (foregroundByEndpoint[ep] ?: 0) + 1
            backgroundCancels.values
                .filter { it.endpointKey == ep || it.globalQuiet }
                .map { it.cancel }
        }
        toCancel.forEach { it() }
    }

    suspend fun endForeground(endpoint: String, authScope: String = DEFAULT_AUTH_SCOPE) {
        val ep = bucketKey(endpoint, authScope)
        mutex.withLock {
            val remaining = ((foregroundByEndpoint[ep] ?: 0) - 1).coerceAtLeast(0)
            if (remaining == 0) foregroundByEndpoint.remove(ep) else foregroundByEndpoint[ep] = remaining
            val now = clockNanos()
            lastForegroundEndedNanos[ep] = now
            lastAnyForegroundEndedNanos = now
        }
    }

    suspend fun recordRateLimit(endpoint: String, authScope: String = DEFAULT_AUTH_SCOPE) {
        val ep = bucketKey(endpoint, authScope)
        val toCancel = mutex.withLock {
            rateLimitedUntilNanos[ep] = clockNanos() + rateLimitCooldownMs * 1_000_000L
            backgroundCancels.values
                .filter { it.endpointKey == ep }
                .map { it.cancel }
        }
        toCancel.forEach { it() }
    }

    suspend fun isRateLimited(endpoint: String, authScope: String = DEFAULT_AUTH_SCOPE): Boolean {
        val ep = bucketKey(endpoint, authScope)
        return mutex.withLock {
            val until = rateLimitedUntilNanos[ep] ?: return@withLock false
            if (clockNanos() >= until) {
                rateLimitedUntilNanos.remove(ep)
                false
            } else {
                true
            }
        }
    }

    suspend fun canStartBackground(
        endpoint: String,
        globalQuiet: Boolean = true,
        authScope: String = DEFAULT_AUTH_SCOPE
    ): Boolean {
        val ep = bucketKey(endpoint, authScope)
        return mutex.withLock {
            val now = clockNanos()
            val until = rateLimitedUntilNanos[ep]
            if (until != null) {
                if (now < until) return@withLock false
                rateLimitedUntilNanos.remove(ep)
            }
            if ((foregroundByEndpoint[ep] ?: 0) > 0) return@withLock false
            if (globalQuiet && foregroundByEndpoint.isNotEmpty()) return@withLock false
            val quietNanos = quietWindowMs * 1_000_000L
            val epEnded = lastForegroundEndedNanos[ep]
            if (epEnded != null && now - epEnded < quietNanos) return@withLock false
            val anyEnded = lastAnyForegroundEndedNanos
            if (globalQuiet && anyEnded != null && now - anyEnded < quietNanos) return@withLock false
            true
        }
    }

    suspend fun <T> runBackground(
        endpoint: String,
        globalQuiet: Boolean = true,
        authScope: String = DEFAULT_AUTH_SCOPE,
        onPreempt: () -> Unit,
        block: suspend () -> T
    ): T? {
        val ep = bucketKey(endpoint, authScope)
        val id = UUID.randomUUID().toString()
        val registered = mutex.withLock {
            val now = clockNanos()
            val until = rateLimitedUntilNanos[ep]
            if (until != null && now < until) return@withLock false
            if ((foregroundByEndpoint[ep] ?: 0) > 0) return@withLock false
            if (globalQuiet && foregroundByEndpoint.isNotEmpty()) return@withLock false
            val quietNanos = quietWindowMs * 1_000_000L
            if ((lastForegroundEndedNanos[ep]?.let { now - it < quietNanos }) == true) return@withLock false
            if (globalQuiet && (lastAnyForegroundEndedNanos?.let { now - it < quietNanos }) == true) return@withLock false
            backgroundCancels[id] = BackgroundEntry(ep, globalQuiet, onPreempt)
            true
        }
        if (!registered) return null
        return try {
            block()
        } catch (e: CancellationException) {
            throw e
        } finally {
            mutex.withLock { backgroundCancels.remove(id) }
        }
    }

    /**
     * Bounded foreground retry for HTTP 429 honoring server `Retry-After` up to total [budgetMs].
     */
    suspend fun <T> withForeground429Retry(
        allowRetry: Boolean = true,
        maxRetries: Int = 2,
        budgetMs: Long = 4_000L,
        sleepFn: suspend (Long) -> Unit = { delay(it) },
        operation: suspend () -> T
    ): T {
        var remainingMs = budgetMs.coerceAtLeast(0L)
        val limit = if (allowRetry) maxRetries else 0
        var attempt = 0
        while (true) {
            try {
                return operation()
            } catch (e: RateLimitException) {
                if (attempt >= limit) throw e
                val defaultBackoffMs = if (attempt == 0) 1_200L else 2_200L
                val requestedMs = e.retryAfterSeconds
                    ?.takeIf { it.isFinite() && it >= 0.0 }
                    ?.let { (it * 1000.0).toLong() }
                    ?: defaultBackoffMs
                if (requestedMs > 0L && remainingMs <= 0L) throw e
                val waitMs = minOf(remainingMs, requestedMs)
                remainingMs = (remainingMs - waitMs).coerceAtLeast(0L)
                attempt++
                if (waitMs > 0L) sleepFn(waitMs)
            }
        }
    }

    companion object {
        const val DEFAULT_AUTH_SCOPE = "api_key"
    }
}
