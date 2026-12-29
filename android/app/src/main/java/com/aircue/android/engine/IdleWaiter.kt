package com.aircue.android.engine

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.firstOrNull
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Exit reason reported by [IdleWaiter] to telemetry so settle latency can be diagnosed accurately
 * instead of relying on blind sleeps.
 */
enum class SettleExitReason(val code: String) {
    QUIET("quiet"),
    ANIM_CAP("anim_cap"),
    HARD_CAP("hard_cap"),
    EARLY_CHANGE("early_change"),
    CANCELLED("cancelled")
}

data class SettleOutcome(
    val exitReason: SettleExitReason,
    val elapsedMs: Long,
    val samples: Int,
    val changed: Boolean,
    val finalDelta: Double
)

/**
 * Event-driven post-action UI settle waiter replacing blind `delay(...)` calls.
 *
 * Adapted from OpenPhoneUse's IdleWaiter design + AirCue's ActionFeedback early-exit strategy:
 * - Waits until UI events and sampled frame deltas stay below [changeThreshold] for [quietMs].
 * - Caps continuous animations at [animCapMs] so ticking clocks / videos never stall the turn.
 * - Enforces an absolute [hardCapMs] ceiling and polls epoch cancellation so a barge-in releases
 *   [SingleActionDispatcher]'s mutex within <10ms.
 *
 * Pure Kotlin (no `android.*` imports); clock and delay are injectable for deterministic JVM tests.
 */
class IdleWaiter(
    private val quietMs: Long = DEFAULT_QUIET_MS,
    private val animCapMs: Long = DEFAULT_ANIM_CAP_MS,
    private val hardCapMs: Long = DEFAULT_HARD_CAP_MS,
    private val pollIntervalMs: Long = DEFAULT_POLL_INTERVAL_MS,
    private val changeThreshold: Double = DEFAULT_CHANGE_THRESHOLD,
    private val nanoClock: () -> Long = System::nanoTime,
    private val sleeper: suspend (Long) -> Unit = { delay(it) },
    private val lastEventNanosProvider: (() -> Long)? = null,
) {
    init {
        require(quietMs >= 0) { "quietMs must be >= 0" }
        require(animCapMs >= quietMs) { "animCapMs must be >= quietMs" }
        require(hardCapMs >= animCapMs) { "hardCapMs must be >= animCapMs" }
        require(pollIntervalMs > 0) { "pollIntervalMs must be > 0" }
    }

    /**
     * Suspends until the screen settles, hits [animCapMs]/[hardCapMs], or [isCancelled] turns true.
     *
     * @param uiChangeCount Monotonically incrementing counter bumped on every AccessibilityEvent.
     * @param minInitialWaitMs Minimal dwell before first probe (e.g., 25ms after key/text, 165ms after click).
     * @param sampleDelta Optional delta sampler returning change against previous frame in `[0.0, 1.0]`.
     * @param isCancelled Epoch / steering cancellation predicate; checked in small slices so mutex
     *        release happens in <10ms on barge-in.
     * @param earlyExitPredicate Optional deterministic early-exit check (e.g., window/title/focus changed).
     */
    suspend fun awaitSettle(
        uiChangeCount: Flow<Long> = MutableStateFlow(0L),
        minInitialWaitMs: Long = 0L,
        sampleDelta: (suspend () -> Double)? = null,
        isCancelled: () -> Boolean = { false },
        earlyExitPredicate: (suspend () -> Boolean)? = null,
        animCapOverrideMs: Long? = null,
        quietMsOverrideMs: Long? = null,
        hardCapOverrideMs: Long? = null,
    ): SettleOutcome {
        val effectiveHardCapMs = (hardCapOverrideMs ?: hardCapMs).coerceAtLeast(0L)
        val effectiveQuietMs = (quietMsOverrideMs ?: quietMs).coerceIn(0L, effectiveHardCapMs)
        val effectiveAnimCapMs = (animCapOverrideMs ?: animCapMs).coerceIn(effectiveQuietMs, effectiveHardCapMs)
        val startNs = nanoClock()
        var lastActivityNs = startNs
        var sawChange = false
        var lastDelta = 0.0
        var samples = 0
        var lastSeenEvent = (uiChangeCount as? StateFlow<Long>)?.value ?: (uiChangeCount.firstOrNull() ?: 0L)
        var animatingSinceNs: Long? = null

        fun elapsedMsNow(): Long {
            val now = nanoClock()
            return if (now >= startNs) (now - startNs) / 1_000_000L else 0L
        }

        fun resolveEventNanos(discoveryNs: Long): Long {
            val provided = lastEventNanosProvider?.invoke()
            if (provided != null && provided >= startNs) {
                return maxOf(lastActivityNs, provided.coerceAtMost(discoveryNs))
            }
            return maxOf(lastActivityNs, discoveryNs)
        }

        try {
            // Observe uiChangeCount during initial dwell so early events stamp their arrival time
            // instead of resetting lastActivityNs to initialWaitDoneNs (double-sleep bug).
            val initialWaitDoneNs = startNs + minInitialWaitMs.coerceIn(0L, effectiveHardCapMs) * 1_000_000L
            while (true) {
                if (isCancelled()) {
                    return SettleOutcome(SettleExitReason.CANCELLED, elapsedMsNow(), samples, sawChange, lastDelta)
                }
                val nowInitNs = nanoClock()
                if (nowInitNs >= initialWaitDoneNs) break
                val curEvent = readEventCount(uiChangeCount, lastSeenEvent)
                if (curEvent != lastSeenEvent) {
                    lastSeenEvent = curEvent
                    sawChange = true
                    val evNs = resolveEventNanos(nowInitNs)
                    lastActivityNs = evNs
                    if (animatingSinceNs == null) animatingSinceNs = evNs
                }
                val remainingInitMs = ((initialWaitDoneNs - nowInitNs) + 999_999L) / 1_000_000L
                val slice = minOf(remainingInitMs.coerceAtLeast(1L), CANCEL_SLICE_MS)
                sleeper(slice)
            }

            while (true) {
                if (isCancelled()) {
                    return SettleOutcome(SettleExitReason.CANCELLED, elapsedMsNow(), samples, sawChange, lastDelta)
                }

                if (earlyExitPredicate != null && earlyExitPredicate()) {
                    return SettleOutcome(SettleExitReason.EARLY_CHANGE, elapsedMsNow(), samples, true, maxOf(lastDelta, changeThreshold))
                }

                val nowEvent = readEventCount(uiChangeCount, lastSeenEvent)
                val eventMoved = nowEvent != lastSeenEvent
                if (eventMoved) {
                    lastSeenEvent = nowEvent
                    sawChange = true
                    val evNs = resolveEventNanos(nanoClock())
                    lastActivityNs = evNs
                    if (animatingSinceNs == null) animatingSinceNs = evNs
                }

                var deltaMoved = false
                if (sampleDelta != null) {
                    lastDelta = sampleDelta()
                    samples++
                    if (isCancelled()) {
                        return SettleOutcome(SettleExitReason.CANCELLED, elapsedMsNow(), samples, sawChange, lastDelta)
                    }
                    if (lastDelta >= changeThreshold) {
                        deltaMoved = true
                        sawChange = true
                        val nowNs = nanoClock()
                        lastActivityNs = nowNs
                        if (animatingSinceNs == null) animatingSinceNs = nowNs
                    } else if (!eventMoved) {
                        val quietSoFar = (nanoClock() - lastActivityNs) / 1_000_000L
                        if (quietSoFar >= effectiveQuietMs) {
                            animatingSinceNs = null
                        }
                    }
                } else if (!eventMoved) {
                    val quietSoFar = (nanoClock() - lastActivityNs) / 1_000_000L
                    if (quietSoFar >= effectiveQuietMs) {
                        animatingSinceNs = null
                    }
                }

                val nowNs = nanoClock()
                val elapsedMs = if (nowNs >= startNs) (nowNs - startNs) / 1_000_000L else 0L
                val quietElapsedMs = if (nowNs >= lastActivityNs) (nowNs - lastActivityNs) / 1_000_000L else 0L

                if (quietElapsedMs >= effectiveQuietMs && !eventMoved && !deltaMoved) {
                    return SettleOutcome(SettleExitReason.QUIET, elapsedMs, samples, sawChange, lastDelta)
                }

                // Total animCap measured from startNs (action completion), not after initial dwell.
                if (animatingSinceNs != null && elapsedMs >= effectiveAnimCapMs) {
                    return SettleOutcome(SettleExitReason.ANIM_CAP, elapsedMs, samples, sawChange, lastDelta)
                }

                if (elapsedMs >= effectiveHardCapMs) {
                    return SettleOutcome(SettleExitReason.HARD_CAP, elapsedMs, samples, sawChange, lastDelta)
                }

                val remainingToHard = (effectiveHardCapMs - elapsedMs).coerceAtLeast(1L)
                var waitLeft = minOf(pollIntervalMs, remainingToHard)
                while (waitLeft > 0L) {
                    if (isCancelled()) {
                        return SettleOutcome(SettleExitReason.CANCELLED, elapsedMsNow(), samples, sawChange, lastDelta)
                    }
                    val slice = minOf(waitLeft, CANCEL_SLICE_MS)
                    sleeper(slice)
                    waitLeft -= slice
                }
            }
        } catch (ce: CancellationException) {
            throw ce
        }
    }

    private suspend fun readEventCount(uiChangeCount: Flow<Long>, fallback: Long): Long {
        if (uiChangeCount is StateFlow<Long>) return uiChangeCount.value
        return withTimeoutOrNull(1L) { uiChangeCount.firstOrNull() } ?: fallback
    }

    companion object {
        const val DEFAULT_QUIET_MS = 150L
        const val DEFAULT_ANIM_CAP_MS = 700L
        const val DEFAULT_HARD_CAP_MS = 1500L
        const val DEFAULT_POLL_INTERVAL_MS = 20L
        const val DEFAULT_CHANGE_THRESHOLD = 0.004
        const val CANCEL_SLICE_MS = 8L
    }
}
