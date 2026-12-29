package com.aircue.android.telemetry

import java.io.Closeable
import java.io.File
import java.io.FileOutputStream
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.Path
import java.nio.file.attribute.PosixFilePermission
import java.nio.file.attribute.PosixFilePermissions
import java.text.Normalizer
import java.util.EnumSet
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineExceptionHandler
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * End-to-end T0 -> T10 latency recorder, redacted JSONL rotating logger, and throttled
 * [MetricsSnapshot] publisher (`<= 4Hz`).
 *
 * Design invariants (RFC-v2 section 4.2):
 * - All duration measurements use injected monotonic [NanoClock] (`elapsedRealtimeNanos()` on Android).
 * - Never performs disk I/O on Main or audio threads. Uses a bounded `DROP_OLDEST` queue of capacity
 *   [queueCapacity] drained by a single coroutine on [ioDispatcher]. We maintain an explicit
 *   synchronized [ArrayDeque] plus a conflated wakeup [Channel] (instead of raw
 *   `Channel(DROP_OLDEST).trySend()`) so [droppedLogCount] is 100% exact without race or silent loss.
 * - Never swallows [CancellationException].
 * - Owner-only permissions (`0700` dir / `0600` segment files), symlink refusal, `4MB` segment cap,
 *   and `16MB` total budget.
 * - Built-in defense-in-depth redaction so raw secrets, bidi controls, audio, images, or AX trees
 *   are never persisted.
 */
class LatencyTimeline(
    logDirectory: File? = null,
    private val nanoClock: NanoClock = NanoClock.SYSTEM,
    private val wallClock: WallClock = WallClock.SYSTEM,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    val maxSegmentBytes: Long = DEFAULT_SEGMENT_BYTES,
    val maxTotalBytes: Long = DEFAULT_TOTAL_BYTES,
    val queueCapacity: Int = DEFAULT_QUEUE_CAPACITY,
    val snapshotMinIntervalMs: Long = DEFAULT_SNAPSHOT_INTERVAL_MS,
    val maxRecentLogs: Int = DEFAULT_MAX_RECENT_LOGS,
    val maxRecentRiskBlocks: Int = DEFAULT_MAX_RISK_BLOCKS,
    val report: BenchmarkReport = BenchmarkReport(),
    val frameDeltaGate: FrameDeltaGate = FrameDeltaGate(clock = nanoClock)
) : Closeable {

    init {
        require(maxSegmentBytes > 0L) { "maxSegmentBytes must be positive" }
        require(maxTotalBytes >= maxSegmentBytes) { "maxTotalBytes must be >= maxSegmentBytes" }
        require(queueCapacity > 0) { "queueCapacity must be positive" }
        require(snapshotMinIntervalMs >= 0L) { "snapshotMinIntervalMs must be >= 0" }
        require(maxRecentLogs > 0) { "maxRecentLogs must be positive" }
        require(maxRecentRiskBlocks > 0) { "maxRecentRiskBlocks must be positive" }
    }

    /** Monotonic start anchor captured before a stage begins. */
    data class Anchor(
        val startNanos: Long,
        val wallStartMs: Long
    )

    private val ordinal = AtomicLong(0L)
    private val droppedCount = AtomicLong(0L)
    private val lastExitReasonRef = AtomicReference("")
    private val lastActiveSource = AtomicReference(CaptureSource.A11Y_SCREENSHOT)
    private val lastFrameDeltaIntervalMs = AtomicInteger(FrameDeltaGate.A11Y_IDLE_MS)
    private val lastSnapshotNanos = AtomicLong(Long.MIN_VALUE)
    private val snapshotEmitLock = Any()
    private var hasEmittedSnapshot = false
    private val closed = AtomicBoolean(false)

    private val recentLock = Any()
    private val recentLogs = ArrayDeque<String>(maxRecentLogs)
    private val recentRiskBlocks = ArrayDeque<RiskBlockRecord>(maxRecentRiskBlocks)

    // Exact bounded DROP_OLDEST queue drained by one dedicated IO coroutine.
    private data class QueuedEntry(val seq: Long, val line: String)

    private val queueLock = Any()
    private val logQueue = ArrayDeque<QueuedEntry>(queueCapacity.coerceAtMost(512))
    private val wakeup = Channel<Unit>(capacity = Channel.CONFLATED)
    private val flushedSeq = AtomicLong(0L)
    private val lastEnqueuedSeq = AtomicLong(0L)
    private val clearFloorSeq = AtomicLong(0L)
    private val pendingDiskClearCount = AtomicLong(0L)
    private val processedDiskClearCount = AtomicLong(0L)
    private val logDirectoryRef: File? = logDirectory

    private val writerRef = AtomicReference<RotatingJsonlWriter?>(null)
    private val writerExceptionHandler = CoroutineExceptionHandler { _, _ ->
        // Never crash the app process due to diagnostic log disk/SELinux errors.
        writerRef.set(null)
        val pending = synchronized(queueLock) {
            val count = logQueue.size.toLong()
            logQueue.clear()
            count
        }
        droppedCount.addAndGet(if (pending > 0L) pending else 1L)
    }
    private val writerScope = CoroutineScope(SupervisorJob() + ioDispatcher + writerExceptionHandler)
    private val writerJob: Job?

    private val _snapshot = MutableStateFlow(
        MetricsSnapshot(frameDeltaIntervalMs = lastFrameDeltaIntervalMs.get())
    )
    val snapshot: StateFlow<MetricsSnapshot> = _snapshot.asStateFlow()

    val droppedLogCount: Long
        get() = droppedCount.get()

    val currentLogFile: File?
        get() = writerRef.get()?.currentFile

    init {
        if (logDirectory != null) {
            writerRef.set(RotatingJsonlWriter(logDirectory, maxSegmentBytes, maxTotalBytes, wallClock))
            writerJob = writerScope.launchWriter()
        } else {
            writerJob = null
        }
    }

    private fun CoroutineScope.launchWriter(): Job = launch {
        try {
            writerRef.get()?.prepare()
            while (true) {
                processPendingDiskClearIfNeeded()
                drainQueueOnce()
                if (closed.get() && isQueueEmpty() && processedDiskClearCount.get() >= pendingDiskClearCount.get()) {
                    break
                }
                val signal = wakeup.receiveCatching()
                if (signal.isClosed && isQueueEmpty() && processedDiskClearCount.get() >= pendingDiskClearCount.get()) {
                    break
                }
            }
            processPendingDiskClearIfNeeded()
            drainQueueOnce()
        } catch (ce: CancellationException) {
            throw ce
        } finally {
            writerRef.get()?.flushAndClose()
        }
    }

    fun startAnchor(): Anchor = Anchor(
        startNanos = nanoClock.nowNanos(),
        wallStartMs = wallClock.nowMillis()
    )

    /**
     * Records a completed stage starting from [anchor] using the monotonic [nanoClock].
     * Never writes to disk on the calling thread.
     */
    fun record(
        stage: LatencyStage,
        anchor: Anchor,
        runId: String = "",
        step: Int = 0,
        app: String = "",
        outcome: String = "ok",
        captureSource: CaptureSource? = null,
        changedRatio: Double? = null,
        exitReason: String? = null,
        details: Map<String, String> = emptyMap()
    ): Double {
        val endNanos = nanoClock.nowNanos()
        val durationNanos = if (endNanos >= anchor.startNanos) endNanos - anchor.startNanos else 0L
        return recordInternal(
            stage = stage,
            durationNanos = durationNanos,
            wallStartMs = anchor.wallStartMs,
            endNanos = endNanos,
            runId = runId,
            step = step,
            app = app,
            outcome = outcome,
            captureSource = captureSource,
            changedRatio = changedRatio,
            exitReason = exitReason,
            details = details
        )
    }

    /** Records an already-measured stage duration in nanoseconds (clamped `>= 0`). */
    fun recordDurationNanos(
        stage: LatencyStage,
        durationNanos: Long,
        runId: String = "",
        step: Int = 0,
        app: String = "",
        outcome: String = "ok",
        captureSource: CaptureSource? = null,
        changedRatio: Double? = null,
        exitReason: String? = null,
        details: Map<String, String> = emptyMap()
    ): Double {
        val nowNanos = nanoClock.nowNanos()
        val safeNanos = durationNanos.coerceAtLeast(0L)
        return recordInternal(
            stage = stage,
            durationNanos = safeNanos,
            wallStartMs = wallClock.nowMillis(),
            endNanos = nowNanos,
            runId = runId,
            step = step,
            app = app,
            outcome = outcome,
            captureSource = captureSource,
            changedRatio = changedRatio,
            exitReason = exitReason,
            details = details
        )
    }

    /**
     * Records a non-timing event (e.g. `run_error`, retry, drop) into `recentLogs` and the
     * redacted JSONL log WITHOUT recording a duration sample in [report], preventing `0L`
     * entries from skewing latency percentiles.
     */
    fun recordEvent(
        stage: LatencyStage,
        outcome: String,
        runId: String = "",
        step: Int = 0,
        app: String = "",
        details: Map<String, String> = emptyMap()
    ) {
        val nowNanos = nanoClock.nowNanos()
        val wallMs = wallClock.nowMillis()
        val seq = ordinal.incrementAndGet()
        val safeRun = sanitizeText(runId, 64)
        val safeApp = sanitizeText(app, 96)
        val safeOutcome = sanitizeText(outcome, 160)
        appendRecentLog(formatRecentEventLog(stage, safeApp, safeOutcome))
        if (writerRef.get() != null) {
            val jsonLine = buildEventJsonLine(
                seq = seq,
                stage = stage,
                wallStartMs = wallMs,
                runId = safeRun,
                step = step,
                app = safeApp,
                outcome = safeOutcome,
                details = details
            )
            enqueueLine(seq, jsonLine)
        }
        maybeEmitSnapshot(nowNanos = nowNanos, force = false)
    }

    private fun recordInternal(
        stage: LatencyStage,
        durationNanos: Long,
        wallStartMs: Long,
        endNanos: Long,
        runId: String,
        step: Int,
        app: String,
        outcome: String,
        captureSource: CaptureSource?,
        changedRatio: Double?,
        exitReason: String?,
        details: Map<String, String>
    ): Double {
        report.recordDurationNanos(stage, durationNanos)
        val durationMs = roundMillis3(durationNanos / 1_000_000.0)
        if (!exitReason.isNullOrBlank()) {
            lastExitReasonRef.set(sanitizeText(exitReason, maxCodePoints = 64))
        }
        val activeSource = if (captureSource != null) {
            lastActiveSource.set(captureSource)
            captureSource
        } else {
            lastActiveSource.get()
        }
        val intervalMs = frameDeltaGate.recommendedIntervalMs(activeSource, endNanos)
        lastFrameDeltaIntervalMs.set(intervalMs)

        val seq = ordinal.incrementAndGet()
        val safeRun = sanitizeText(runId, 64)
        val safeApp = sanitizeText(app, 96)
        val safeOutcome = sanitizeText(outcome, 160)
        val safeExit = exitReason?.let { sanitizeText(it, 64) }

        val shouldBuildLine = writerRef.get() != null || !stage.isHighFrequency
        if (shouldBuildLine) {
            val jsonLine = buildJsonLine(
                seq = seq,
                stage = stage,
                durationMs = durationMs,
                wallStartMs = wallStartMs,
                runId = safeRun,
                step = step,
                app = safeApp,
                outcome = safeOutcome,
                captureSource = captureSource,
                changedRatio = changedRatio,
                exitReason = safeExit,
                details = details
            )
            if (!stage.isHighFrequency) {
                appendRecentLog(formatRecentLog(stage, durationMs, safeApp, safeOutcome, safeExit))
            }
            if (writerRef.get() != null) {
                enqueueLine(seq, jsonLine)
            }
        }

        maybeEmitSnapshot(
            nowNanos = endNanos,
            force = (stage == LatencyStage.T10_FEEDBACK_RENDER || stage == LatencyStage.T3_BARGE_IN_STOP)
        )
        return durationMs
    }

    /** Records upstream model/realtime token usage and updates snapshot if throttle allows. */
    fun recordTokenUsage(
        promptTokens: Long,
        completionTokens: Long,
        cachedTokens: Long = 0L,
        cacheMissTokens: Long? = null,
        isVoiceChannel: Boolean = false,
        usageAvailable: Boolean = true
    ) {
        report.recordTokenUsage(
            promptTokens = promptTokens,
            completionTokens = completionTokens,
            cachedTokens = cachedTokens,
            cacheMissTokens = cacheMissTokens,
            isVoiceChannel = isVoiceChannel,
            usageAvailable = usageAvailable
        )
        maybeEmitSnapshot(nowNanos = nanoClock.nowNanos(), force = false)
    }

    /** Records a SharedKV prefix invalidation/reset (e.g., `CoordinateMode` or `tools` change). */
    fun recordKvReset(reason: String = "") {
        report.recordKvReset()
        if (reason.isNotBlank()) {
            appendRecentLog("kv.reset · ${sanitizeText(reason, 80)}")
        }
        maybeEmitSnapshot(nowNanos = nanoClock.nowNanos(), force = false)
    }

    /** Records a redacted security block/confirm decision for the diagnostics panel. */
    fun recordRiskBlock(
        ruleName: String,
        riskLevel: String,
        redactedApp: String,
        actionKind: String,
        timestampMs: Long = wallClock.nowMillis()
    ) {
        val record = RiskBlockRecord(
            timestampMs = timestampMs,
            ruleName = sanitizeText(ruleName, 80),
            riskLevel = sanitizeText(riskLevel, 24),
            redactedApp = sanitizeText(redactedApp, 96),
            actionKind = sanitizeText(actionKind, 40)
        )
        synchronized(recentLock) {
            if (recentRiskBlocks.size >= maxRecentRiskBlocks) {
                recentRiskBlocks.removeFirst()
            }
            recentRiskBlocks.addLast(record)
        }
        if (writerRef.get() != null) {
            val seq = ordinal.incrementAndGet()
            val line = buildRiskJsonLine(seq, record)
            enqueueLine(seq, line)
        }
        maybeEmitSnapshot(nowNanos = nanoClock.nowNanos(), force = true)
    }

    /** Updates the currently observed adaptive frame sampling interval without recording a stage. */
    fun updateFrameDeltaInterval(source: CaptureSource, nowNanos: Long = nanoClock.nowNanos()): Int {
        lastActiveSource.set(source)
        val interval = frameDeltaGate.recommendedIntervalMs(source, nowNanos)
        lastFrameDeltaIntervalMs.set(interval)
        maybeEmitSnapshot(nowNanos = nowNanos, force = false)
        return interval
    }

    /** Forces an immediate [MetricsSnapshot] emission bypassing the `<= 4Hz` throttle. */
    fun publishSnapshotNow(): MetricsSnapshot = buildAndEmitSnapshot(nanoClock.nowNanos())

    /** Suspends until all lines currently enqueued and any pending disk clears are processed (or writer closes). */
    suspend fun flush() {
        val job = writerJob ?: return
        if (!job.isActive) return
        val (targetSeq, targetClear) = synchronized(queueLock) {
            lastEnqueuedSeq.get() to pendingDiskClearCount.get()
        }
        wakeup.trySend(Unit)
        withContext(ioDispatcher) {
            while (job.isActive && (flushedSeq.get() < targetSeq || processedDiskClearCount.get() < targetClear)) {
                wakeup.trySend(Unit)
                delay(5L)
            }
        }
    }

    /**
     * Drains queued JSONL entries and closes the writer cleanly.
     * Safe to call multiple times (idempotent). Prefer this over [close] inside coroutines/tests
     * that need to await disk flush deterministically.
     */
    suspend fun flushAndClose() {
        if (!closed.compareAndSet(false, true)) {
            writerJob?.join()
            writerScope.cancel()
            return
        }
        wakeup.trySend(Unit)
        wakeup.close()
        writerJob?.join()
        writerScope.cancel()
    }

    /**
     * Non-blocking, idempotent close: never runs `runBlocking` so it cannot ANR Main or deadlock
     * a single-threaded `ioDispatcher`. Signals the writer coroutine to drain and release FD.
     */
    override fun close() {
        if (closed.compareAndSet(false, true)) {
            wakeup.trySend(Unit)
            wakeup.close()
            val job = writerJob
            if (job == null) {
                writerScope.cancel()
            } else {
                job.invokeOnCompletion { writerScope.cancel() }
            }
        }
    }

    /** Clears in-memory counters, logs, and risk history (does not delete rotated disk segments). */
    fun resetInMemory() {
        report.reset()
        frameDeltaGate.reset()
        lastExitReasonRef.set("")
        lastActiveSource.set(CaptureSource.A11Y_SCREENSHOT)
        lastFrameDeltaIntervalMs.set(FrameDeltaGate.A11Y_IDLE_MS)
        synchronized(recentLock) {
            recentLogs.clear()
            recentRiskBlocks.clear()
        }
        buildAndEmitSnapshot(nanoClock.nowNanos())
    }

    /**
     * Clears in-memory metrics, pending queue, dropped count, and schedules symlink-safe deletion
     * of all `aircue-*.jsonl` segments on the single background writer coroutine.
     * Performs ZERO disk I/O on the calling thread and advances [clearFloorSeq] so stale in-flight
     * entries can never resurrect after deletion.
     */
    fun clearAllLogsIncludingDisk() {
        report.reset()
        frameDeltaGate.reset()
        lastExitReasonRef.set("")
        lastActiveSource.set(CaptureSource.A11Y_SCREENSHOT)
        lastFrameDeltaIntervalMs.set(FrameDeltaGate.A11Y_IDLE_MS)
        synchronized(recentLock) {
            recentLogs.clear()
            recentRiskBlocks.clear()
        }
        synchronized(queueLock) {
            val floor = ordinal.get()
            clearFloorSeq.updateAndGet { prev -> maxOf(prev, floor) }
            lastEnqueuedSeq.updateAndGet { prev -> maxOf(prev, floor) }
            logQueue.clear()
            droppedCount.set(0L)
            if (logDirectoryRef != null && writerJob != null && !closed.get()) {
                pendingDiskClearCount.incrementAndGet()
            }
        }
        wakeup.trySend(Unit)
        buildAndEmitSnapshot(nanoClock.nowNanos())
    }

    private fun processPendingDiskClearIfNeeded() {
        while (true) {
            val targetClear = pendingDiskClearCount.get()
            if (processedDiskClearCount.get() >= targetClear) return
            val floor = clearFloorSeq.get()
            val dir = logDirectoryRef
            if (dir != null) {
                writerRef.get()?.clearAllSegments()
                if (!closed.get()) {
                    val fresh = RotatingJsonlWriter(dir, maxSegmentBytes, maxTotalBytes, wallClock)
                    fresh.prepare()
                    writerRef.set(fresh)
                }
            }
            flushedSeq.accumulateAndGet(floor, ::maxOf)
            processedDiskClearCount.set(targetClear)
        }
    }

    private fun enqueueLine(seq: Long, line: String) {
        if (closed.get()) {
            droppedCount.incrementAndGet()
            return
        }
        val bytes = line.toByteArray(StandardCharsets.UTF_8)
        // +1 for trailing newline byte
        if (bytes.size.toLong() + 1L > maxTotalBytes) {
            droppedCount.incrementAndGet()
            return
        }
        synchronized(queueLock) {
            if (closed.get()) {
                droppedCount.incrementAndGet()
                return
            }
            if (seq <= clearFloorSeq.get()) {
                flushedSeq.accumulateAndGet(seq, ::maxOf)
                return
            }
            if (logQueue.size >= queueCapacity) {
                logQueue.removeFirst()
                droppedCount.incrementAndGet()
            }
            logQueue.addLast(QueuedEntry(seq, line))
            if (seq > lastEnqueuedSeq.get()) {
                lastEnqueuedSeq.set(seq)
            }
        }
        wakeup.trySend(Unit)
    }

    private fun isQueueEmpty(): Boolean = synchronized(queueLock) { logQueue.isEmpty() }

    private fun drainQueueOnce() {
        if (writerRef.get() == null) return
        while (true) {
            val batch = synchronized(queueLock) {
                if (logQueue.isEmpty()) {
                    null
                } else {
                    val out = ArrayList<QueuedEntry>(logQueue.size.coerceAtMost(64))
                    var count = 0
                    while (logQueue.isNotEmpty() && count < 64) {
                        out.add(logQueue.removeFirst())
                        count += 1
                    }
                    out
                }
            } ?: break

            for (entry in batch) {
                if (pendingDiskClearCount.get() > processedDiskClearCount.get()) {
                    processPendingDiskClearIfNeeded()
                }
                if (entry.seq <= clearFloorSeq.get()) {
                    flushedSeq.accumulateAndGet(entry.seq, ::maxOf)
                    continue
                }
                val writer = writerRef.get() ?: break
                val written = writer.appendLine(entry.line)
                if (!written) {
                    droppedCount.incrementAndGet()
                }
                flushedSeq.accumulateAndGet(entry.seq, ::maxOf)
            }
            writerRef.get()?.flush()
        }
    }

    private fun appendRecentLog(entry: String) {
        synchronized(recentLock) {
            if (recentLogs.size >= maxRecentLogs) {
                recentLogs.removeFirst()
            }
            recentLogs.addLast(entry)
        }
    }

    private fun maybeEmitSnapshot(nowNanos: Long, force: Boolean) {
        if (!force) {
            val minIntervalNs = snapshotMinIntervalMs * 1_000_000L
            while (true) {
                val prev = lastSnapshotNanos.get()
                if (prev != Long.MIN_VALUE && (nowNanos < prev || (nowNanos - prev) < minIntervalNs)) {
                    return
                }
                if (lastSnapshotNanos.compareAndSet(prev, nowNanos)) {
                    break
                }
            }
        } else {
            lastSnapshotNanos.accumulateAndGet(nowNanos, ::maxOf)
        }
        emitSnapshotWithTimestamp(nowNanos)
    }

    private fun buildAndEmitSnapshot(nowNanos: Long): MetricsSnapshot {
        lastSnapshotNanos.accumulateAndGet(nowNanos, ::maxOf)
        return emitSnapshotWithTimestamp(nowNanos)
    }

    private fun emitSnapshotWithTimestamp(nowNanos: Long): MetricsSnapshot {
        synchronized(snapshotEmitLock) {
            val tokens = report.tokenTotals()
            val (logsCopy, risksCopy) = synchronized(recentLock) {
                recentLogs.toList() to recentRiskBlocks.toList()
            }
            val current = _snapshot.value
            val safeNowNanos = if (hasEmittedSnapshot) maxOf(nowNanos, current.snapshotAtNanos) else nowNanos
            val snap = MetricsSnapshot(
                stageStats = report.stageStats(),
                visualTokens = tokens.visualTokens,
                voiceTokens = tokens.voiceTokens,
                promptTokens = tokens.promptTokens,
                completionTokens = tokens.completionTokens,
                cachedTokens = tokens.cachedTokens,
                cacheMissTokens = tokens.cacheMissTokens,
                usageAvailable = tokens.usageAvailable,
                cacheHitRate = tokens.cacheHitRate,
                kvResetCount = tokens.kvResetCount,
                frameDeltaIntervalMs = lastFrameDeltaIntervalMs.get(),
                lastExitReason = lastExitReasonRef.get(),
                droppedLogCount = droppedCount.get(),
                recentLogs = logsCopy,
                recentRiskBlocks = risksCopy,
                snapshotAtNanos = safeNowNanos
            )
            hasEmittedSnapshot = true
            _snapshot.value = snap
            return snap
        }
    }

    private fun formatRecentEventLog(
        stage: LatencyStage,
        app: String,
        outcome: String
    ): String {
        val sb = StringBuilder()
        sb.append(stage.wireName).append(" event")
        if (app.isNotEmpty()) {
            sb.append(" [").append(app).append(']')
        }
        if (outcome.isNotEmpty()) {
            sb.append(" · ").append(outcome)
        }
        return sb.toString()
    }

    private fun buildEventJsonLine(
        seq: Long,
        stage: LatencyStage,
        wallStartMs: Long,
        runId: String,
        step: Int,
        app: String,
        outcome: String,
        details: Map<String, String>
    ): String {
        val sb = StringBuilder(224)
        sb.append('{')
        sb.append("\"app\":").append(jsonString(app))
        if (details.isNotEmpty()) {
            sb.append(",\"details\":{")
            val sortedKeys = details.keys.sorted()
            val usedKeys = LinkedHashSet<String>(sortedKeys.size)
            for (i in sortedKeys.indices) {
                if (i > 0) sb.append(',')
                val origKey = sortedKeys[i]
                val baseKey = sanitizeText(origKey, 48).ifEmpty { "k" }
                val uniqueKey = makeUniqueKey(baseKey, usedKeys, maxCodePoints = 48)
                sb.append(jsonString(uniqueKey))
                    .append(':')
                    .append(jsonString(sanitizeText(details[origKey].orEmpty(), 160)))
            }
            sb.append('}')
        }
        sb.append(",\"event\":true")
        sb.append(",\"outcome\":").append(jsonString(outcome))
        sb.append(",\"run\":").append(jsonString(runId))
        sb.append(",\"seq\":").append(seq)
        sb.append(",\"stage\":").append(jsonString(stage.wireName))
        sb.append(",\"step\":").append(step)
        sb.append(",\"ts_ms\":").append(wallStartMs)
        sb.append('}')
        return sb.toString()
    }

    private fun formatRecentLog(
        stage: LatencyStage,
        durationMs: Double,
        app: String,
        outcome: String,
        exitReason: String?
    ): String {
        val sb = StringBuilder()
        sb.append(stage.wireName)
        sb.append(" ")
        sb.append(String.format(Locale.US, "%.1fms", durationMs))
        if (app.isNotEmpty()) {
            sb.append(" [").append(app).append(']')
        }
        if (!exitReason.isNullOrEmpty()) {
            sb.append(" exit=").append(exitReason)
        }
        if (outcome.isNotEmpty()) {
            sb.append(" · ").append(outcome)
        }
        return sb.toString()
    }

    private fun buildJsonLine(
        seq: Long,
        stage: LatencyStage,
        durationMs: Double,
        wallStartMs: Long,
        runId: String,
        step: Int,
        app: String,
        outcome: String,
        captureSource: CaptureSource?,
        changedRatio: Double?,
        exitReason: String?,
        details: Map<String, String>
    ): String {
        val sb = StringBuilder(256)
        sb.append('{')
        sb.append("\"app\":").append(jsonString(app))
        if (captureSource != null) {
            sb.append(",\"capture_source\":").append(jsonString(captureSource.wireName))
        }
        if (changedRatio != null && changedRatio.isFinite()) {
            sb.append(",\"changed_ratio\":").append(String.format(Locale.US, "%.4f", changedRatio.coerceIn(0.0, 1.0)))
        }
        if (details.isNotEmpty()) {
            sb.append(",\"details\":{")
            val sortedKeys = details.keys.sorted()
            val usedKeys = LinkedHashSet<String>(sortedKeys.size)
            for (i in sortedKeys.indices) {
                if (i > 0) sb.append(',')
                val origKey = sortedKeys[i]
                val baseKey = sanitizeText(origKey, 48).ifEmpty { "k" }
                val uniqueKey = makeUniqueKey(baseKey, usedKeys, maxCodePoints = 48)
                sb.append(jsonString(uniqueKey))
                    .append(':')
                    .append(jsonString(sanitizeText(details[origKey].orEmpty(), 160)))
            }
            sb.append('}')
        }
        sb.append(",\"duration_ms\":").append(String.format(Locale.US, "%.3f", durationMs))
        if (!exitReason.isNullOrEmpty()) {
            sb.append(",\"exit_reason\":").append(jsonString(exitReason))
        }
        sb.append(",\"outcome\":").append(jsonString(outcome))
        sb.append(",\"run\":").append(jsonString(runId))
        sb.append(",\"seq\":").append(seq)
        sb.append(",\"stage\":").append(jsonString(stage.wireName))
        sb.append(",\"step\":").append(step)
        sb.append(",\"ts_ms\":").append(wallStartMs)
        sb.append('}')
        return sb.toString()
    }

    private fun buildRiskJsonLine(seq: Long, record: RiskBlockRecord): String {
        val sb = StringBuilder(192)
        sb.append('{')
        sb.append("\"action_kind\":").append(jsonString(record.actionKind))
        sb.append(",\"app\":").append(jsonString(record.redactedApp))
        sb.append(",\"risk_level\":").append(jsonString(record.riskLevel))
        sb.append(",\"rule\":").append(jsonString(record.ruleName))
        sb.append(",\"seq\":").append(seq)
        sb.append(",\"stage\":\"safety.risk_block\"")
        sb.append(",\"ts_ms\":").append(record.timestampMs)
        sb.append('}')
        return sb.toString()
    }

    /**
     * Owner-only rotating JSONL writer (`4MB` segment cap, `16MB` total budget, symlink-safe).
     */
    private class RotatingJsonlWriter(
        private val directory: File,
        private val maxSegmentBytes: Long,
        private val maxTotalBytes: Long,
        private val wallClock: WallClock
    ) {
        private var realDirPath: Path? = null
        private var output: FileOutputStream? = null
        private var activeFile: File? = null
        private var activeSize = 0L
        private var availableBytes = 0L
        private var segmentSeq = 0L
        private var lastStampMs = 0L
        private var ready = false

        val currentFile: File?
            get() = activeFile

        @Synchronized
        fun prepare() {
            if (ready) return
            val dirPath = directory.toPath()
            if (Files.isSymbolicLink(dirPath)) {
                return
            }
            if (!directory.exists() && !directory.mkdirs()) {
                return
            }
            if (!directory.isDirectory || Files.isSymbolicLink(dirPath)) {
                return
            }
            setPosixPermissionsSafe(dirPath, OWNER_DIR_PERMS)
            realDirPath = try {
                dirPath.toRealPath(LinkOption.NOFOLLOW_LINKS)
            } catch (_: Exception) {
                dirPath.toAbsolutePath().normalize()
            }
            if (rotateLocked()) {
                pruneLocked(reservingBytes = 0L)
                ready = true
            }
        }

        @Synchronized
        fun appendLine(line: String): Boolean {
            if (!ready) {
                prepare()
                if (!ready) return false
            }
            val data = (line + "\n").toByteArray(StandardCharsets.UTF_8)
            val byteLen = data.size.toLong()
            if (byteLen > maxTotalBytes) {
                return false
            }
            if (activeSize > 0L && activeSize + byteLen > maxSegmentBytes) {
                if (!rotateLocked()) {
                    return false
                }
                pruneLocked(reservingBytes = byteLen)
            } else if (availableBytes < byteLen) {
                pruneLocked(reservingBytes = byteLen)
            }
            if (availableBytes < byteLen) {
                return false
            }
            val stream = output ?: return false
            return try {
                stream.write(data)
                activeSize += byteLen
                availableBytes -= byteLen
                true
            } catch (_: Exception) {
                availableBytes = 0L
                false
            }
        }

        @Synchronized
        fun flush() {
            try {
                output?.flush()
            } catch (_: Exception) {
                // Best effort flush on diagnostic stream.
            }
        }

        @Synchronized
        fun flushAndClose() {
            try {
                output?.flush()
            } catch (_: Exception) {
                // Ignore close-time flush errors.
            }
            try {
                output?.close()
            } catch (_: Exception) {
                // Ignore close errors.
            } finally {
                output = null
                ready = false
            }
        }

        /**
         * Deletes all regular `aircue-*.jsonl` segment files in [directory], strictly refusing
         * symlinks for both the directory and individual files.
         */
        @Synchronized
        fun clearAllSegments(): Boolean {
            flushAndClose()
            activeFile = null
            activeSize = 0L
            availableBytes = maxTotalBytes
            val dirPath = directory.toPath()
            if (Files.isSymbolicLink(dirPath)) {
                return false
            }
            if (!directory.exists() || !directory.isDirectory) {
                return true
            }
            val baseDir = try {
                dirPath.toRealPath(LinkOption.NOFOLLOW_LINKS)
            } catch (_: Exception) {
                dirPath.toAbsolutePath().normalize()
            }
            val children = try {
                Files.newDirectoryStream(baseDir).use { stream -> stream.toList() }
            } catch (_: Exception) {
                return false
            }
            for (child in children) {
                val fileName = child.fileName?.toString() ?: continue
                if (!fileName.startsWith(FILE_PREFIX) || !fileName.endsWith(FILE_SUFFIX)) continue
                if (Files.isSymbolicLink(child) || !Files.isRegularFile(child, LinkOption.NOFOLLOW_LINKS)) {
                    continue
                }
                try {
                    Files.deleteIfExists(child)
                } catch (_: Exception) {
                    // Best-effort cleanup; keep removing other segments.
                }
            }
            return true
        }

        private fun rotateLocked(): Boolean {
            val baseDir = realDirPath ?: return false
            val nowMs = wallClock.nowMillis().coerceAtLeast(1L)
            val stamp = maxOf(nowMs, lastStampMs)
            lastStampMs = stamp
            var attempts = 0
            while (attempts < 1000) {
                segmentSeq += 1L
                val name = "$FILE_PREFIX$stamp-$segmentSeq$FILE_SUFFIX"
                val candidate = baseDir.resolve(name)
                if (Files.exists(candidate, LinkOption.NOFOLLOW_LINKS) || Files.isSymbolicLink(candidate)) {
                    attempts += 1
                    continue
                }
                return try {
                    try {
                        Files.createFile(candidate, PosixFilePermissions.asFileAttribute(OWNER_FILE_PERMS))
                    } catch (_: UnsupportedOperationException) {
                        Files.createFile(candidate)
                        setPosixPermissionsSafe(candidate, OWNER_FILE_PERMS)
                    }
                    val newStream = FileOutputStream(candidate.toFile(), true)
                    try {
                        output?.flush()
                        output?.close()
                    } catch (_: Exception) {
                        // Ignore old stream errors when rotating.
                    }
                    output = newStream
                    activeFile = candidate.toFile()
                    activeSize = 0L
                    true
                } catch (_: Exception) {
                    false
                }
            }
            return false
        }

        private fun pruneLocked(reservingBytes: Long) {
            val baseDir = realDirPath ?: return
            val children = try {
                Files.newDirectoryStream(baseDir).use { stream -> stream.toList() }
            } catch (_: Exception) {
                return
            }
            data class SegmentEntry(val stampMs: Long, val seq: Long, val path: Path, val size: Long)

            var remaining = maxTotalBytes
            val closedSegments = ArrayList<SegmentEntry>()
            val activePath = activeFile?.toPath()

            for (child in children) {
                val fileName = child.fileName?.toString() ?: continue
                val parsed = parseSegmentName(fileName) ?: continue
                if (Files.isSymbolicLink(child) || !Files.isRegularFile(child, LinkOption.NOFOLLOW_LINKS)) {
                    continue
                }
                val size = try {
                    Files.size(child)
                } catch (_: Exception) {
                    continue
                }
                remaining -= size
                if (activePath == null || child != activePath) {
                    closedSegments.add(SegmentEntry(parsed.first, parsed.second, child, size))
                }
            }

            if (remaining < reservingBytes) {
                closedSegments.sortWith(compareBy<SegmentEntry> { it.stampMs }.thenBy { it.seq })
                for (entry in closedSegments) {
                    if (Files.isSymbolicLink(entry.path)) continue
                    val deleted = try {
                        Files.deleteIfExists(entry.path)
                    } catch (_: Exception) {
                        false
                    }
                    if (deleted) {
                        remaining += entry.size
                        if (remaining >= reservingBytes) break
                    }
                }
            }
            availableBytes = remaining.coerceAtLeast(0L)
        }

        private fun parseSegmentName(name: String): Pair<Long, Long>? {
            if (!name.startsWith(FILE_PREFIX) || !name.endsWith(FILE_SUFFIX)) return null
            val core = name.removePrefix(FILE_PREFIX).removeSuffix(FILE_SUFFIX)
            val dash = core.indexOf('-')
            if (dash <= 0 || dash >= core.length - 1) return null
            val stamp = core.substring(0, dash).toLongOrNull() ?: return null
            val seq = core.substring(dash + 1).toLongOrNull() ?: return null
            if (stamp <= 0L || seq <= 0L) return null
            if (name != "$FILE_PREFIX$stamp-$seq$FILE_SUFFIX") return null
            return stamp to seq
        }

        private fun setPosixPermissionsSafe(path: Path, perms: Set<PosixFilePermission>) {
            try {
                Files.setPosixFilePermissions(path, perms)
            } catch (_: UnsupportedOperationException) {
                // Non-POSIX filesystem fallback (rare on Android/macOS).
                val file = path.toFile()
                file.setReadable(false, false)
                file.setWritable(false, false)
                file.setExecutable(false, false)
                file.setReadable(true, true)
                file.setWritable(true, true)
                if (file.isDirectory) file.setExecutable(true, true)
            } catch (_: Exception) {
                // Keep writer functional if chmod is restricted in sandboxed test FS.
            }
        }
    }

    companion object {
        const val DEFAULT_SEGMENT_BYTES = 4L * 1024L * 1024L
        const val DEFAULT_TOTAL_BYTES = 16L * 1024L * 1024L
        const val DEFAULT_QUEUE_CAPACITY = 512
        const val DEFAULT_SNAPSHOT_INTERVAL_MS = 250L // <= 4Hz UI updates
        const val DEFAULT_MAX_RECENT_LOGS = 80
        const val DEFAULT_MAX_RISK_BLOCKS = 40

        private const val FILE_PREFIX = "aircue-"
        private const val FILE_SUFFIX = ".jsonl"

        private val OWNER_DIR_PERMS = EnumSet.of(
            PosixFilePermission.OWNER_READ,
            PosixFilePermission.OWNER_WRITE,
            PosixFilePermission.OWNER_EXECUTE
        )
        private val OWNER_FILE_PERMS = EnumSet.of(
            PosixFilePermission.OWNER_READ,
            PosixFilePermission.OWNER_WRITE
        )

        private val SECRET_VALUE_PATTERN = Regex(
            pattern = """(?i)(sk-(?:ws-|proj-|ant-)?[A-Za-z0-9._-]{8,}|ark-[A-Za-z0-9._-]{8,}|AIza[0-9A-Za-z_-]{16,}|ghp_[A-Za-z0-9_]{8,}|github_pat_[A-Za-z0-9_]{8,}|xox[bp]-[A-Za-z0-9-]{8,}|bearer\s+[A-Za-z0-9._~+/=-]{6,}|basic\s+[A-Za-z0-9+/=]{8,}|(?-i:eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}(?:\.[A-Za-z0-9_-]*)?)|(["']?)(api[_-]?key|access[_-]?token|id[_-]?token|refresh[_-]?token|client[_-]?secret|set[-_]cookie|cookie|token|password|secret)\2\s*[=:]\s*(?:"(?:\\.|[^"\\])+"|'(?:\\.|[^'\\])+'|[^\s,;"'&]+))"""
        )

        private val PRIVATE_KEY_PATTERN = Regex(
            pattern = """(?is)-----BEGIN\s+[A-Z0-9 ]*PRIVATE KEY-----(?:.*?-----END\s+[A-Z0-9 ]*PRIVATE KEY-----|.*)"""
        )

        private const val MAX_SANITIZE_SCAN_CHARS = 4096

        /**
         * Defense-in-depth text sanitizer for telemetry fields (zero dependency on `safety/`).
         * Applies double invisible/control/`Cf` stripping around NFKC normalization to defeat
         * fullwidth and zero-width secret smuggling, handles quoted/JSON credentials (including
         * escaped quotes), and truncates cleanly on Unicode code-point boundaries.
         */
        internal fun sanitizeText(raw: String, maxCodePoints: Int): String {
            if (raw.isEmpty() || maxCodePoints <= 0) return ""
            val bounded = truncateCodePoints(raw, MAX_SANITIZE_SCAN_CHARS)
            val firstStrip = stripInvisibleAndControl(bounded)
            val nfkc = Normalizer.normalize(firstStrip, Normalizer.Form.NFKC)
            val stripped = stripInvisibleAndControl(nfkc)
            val noPrivateKey = if (stripped.contains("PRIVATE KEY", ignoreCase = true)) {
                PRIVATE_KEY_PATTERN.replace(stripped, "[REDACTED_KEY]")
            } else {
                stripped
            }
            val redacted = SECRET_VALUE_PATTERN.replace(noPrivateKey) { match ->
                val keyGroup = match.groupValues.getOrNull(3).orEmpty()
                if (keyGroup.isNotEmpty()) "$keyGroup=[REDACTED]" else "[REDACTED]"
            }
            return truncateCodePoints(redacted.trim(), maxCodePoints)
        }

        private fun makeUniqueKey(base: String, used: MutableSet<String>, maxCodePoints: Int): String {
            if (used.add(base)) return base
            var suffixNum = 2
            while (true) {
                val suffix = "_$suffixNum"
                val candidate = truncateCodePoints(base, (maxCodePoints - suffix.length).coerceAtLeast(1)) + suffix
                if (used.add(candidate)) return candidate
                suffixNum += 1
            }
        }

        private fun stripInvisibleAndControl(input: String): String {
            val sb = StringBuilder(input.length)
            var i = 0
            while (i < input.length) {
                val cp = input.codePointAt(i)
                val step = Character.charCount(cp)
                if (!isEvasionOrControl(cp)) {
                    sb.appendCodePoint(cp)
                } else if (cp == '\n'.code || cp == '\r'.code || cp == '\t'.code) {
                    sb.append(' ')
                }
                i += step
            }
            return sb.toString()
        }

        private fun isEvasionOrControl(cp: Int): Boolean {
            if (cp < 0x20 || cp == 0x7F || cp in 0x80..0x9F) return true
            if (Character.getType(cp) == Character.FORMAT.toInt()) return true
            return when (cp) {
                0x00AD, 0x034F, 0x061C, 0x3164, 0xFEFF, 0xFFA0 -> true
                in 0x115F..0x1160,
                in 0x17B4..0x17B5,
                in 0x180B..0x180F,
                in 0x200B..0x200F,
                in 0x2028..0x202E,
                in 0x2060..0x206F,
                in 0xFE00..0xFE0F,
                in 0xE0100..0xE01EF -> true
                else -> false
            }
        }

        private fun truncateCodePoints(s: String, maxCodePoints: Int): String {
            if (s.length <= maxCodePoints) return s
            var count = 0
            var idx = 0
            while (idx < s.length && count < maxCodePoints) {
                idx += Character.charCount(s.codePointAt(idx))
                count += 1
            }
            return s.substring(0, idx)
        }

        internal fun jsonString(value: String): String {
            val sb = StringBuilder(value.length + 2)
            sb.append('"')
            for (ch in value) {
                when (ch) {
                    '"' -> sb.append("\\\"")
                    '\\' -> sb.append("\\\\")
                    '\b' -> sb.append("\\b")
                    '\u000C' -> sb.append("\\f")
                    '\n' -> sb.append("\\n")
                    '\r' -> sb.append("\\r")
                    '\t' -> sb.append("\\t")
                    else -> {
                        if (ch.code < 0x20) {
                            sb.append(String.format(Locale.US, "\\u%04x", ch.code))
                        } else {
                            sb.append(ch)
                        }
                    }
                }
            }
            sb.append('"')
            return sb.toString()
        }

        private fun roundMillis3(ms: Double): Double = kotlin.math.round(ms * 1000.0) / 1000.0
    }
}
