package com.aircue.android.engine

import com.aircue.android.safety.PasswordManagerBlocklist
import com.aircue.android.safety.PlatformFrame
import com.aircue.android.safety.TextSecurity
import com.aircue.android.telemetry.CaptureSource
import com.aircue.android.telemetry.FrameDeltaGate
import com.aircue.android.telemetry.NanoClock
import java.util.Locale

/**
 * Captures the exact acoustic onset and active Android surface of an utterance so visual grounding
 * can attach deduplicated historical scenes around [onsetNanos].
 */
data class PendingVoiceWindow(
    val onsetNanos: Long,
    val endNanos: Long,
    val utterance: String,
    val createdNanos: Long,
    val packageName: String,
    val windowId: Int
) {
    fun isExpired(nowNanos: Long, ttlNanos: Long = DEFAULT_TTL_NANOS): Boolean =
        nowNanos >= createdNanos && (nowNanos - createdNanos) > ttlNanos

    companion object {
        const val DEFAULT_TTL_NANOS = 22_000_000_000L // 22s
    }
}

/**
 * Pure-RAM, privacy-hardened visual scene timeline aligned with local acoustic voice onset.
 *
 * Adapted from AirCue macOS `VoiceOnsetTimeline.swift` + RFC-v2 hardened invariants:
 * 1. Scene-change deduplication against a frozen `referenceLuma` (refreshed once on settled frame 2)
 *    using `FrameDeltaGate.delta` (`abs_diff > 20` fraction >= `0.065`).
 * 2. Hard memory caps: [maxScenes] = `28` AND [maxMemoryBytes] = `4MB` (never holds live Bitmaps /
 *    `PlatformFrame` instances; stores only compact `<=640px, Q=55` JPEG `ByteArray`s).
 * 3. JPEG encoding happens strictly OUTSIDE the lock.
 * 4. Monotonic [generation] checked before AND after encoding to drop stale/dirty writes on race.
 * 5. Strict privacy policy:
 *    - Screen lock, `isPassword`, `FLAG_SECURE`, or `HARD_BLOCK` package -> immediate [purge] (`generation++`).
 *    - `CONFIRM_OR_PAUSE` packages (WeChat, Taobao, JD, etc.) -> timeline caching DISABLED by default
 *      per RFC-v2 4/7 privacy consensus (returns `false` / `null` on recall).
 */
class VoiceOnsetTimeline(
    private val maxScenes: Int = DEFAULT_MAX_SCENES,
    private val maxMemoryBytes: Int = DEFAULT_MAX_MEMORY_BYTES,
    private val sceneChangeThreshold: Double = DEFAULT_SCENE_CHANGE_THRESHOLD,
    private val compactMaxEdge: Int = DEFAULT_COMPACT_MAX_EDGE,
    private val compactQuality: Int = DEFAULT_COMPACT_QUALITY,
    private val lookbackNanos: Long = DEFAULT_LOOKBACK_NANOS,
    private val postActionGraceNanos: Long = DEFAULT_POST_ACTION_GRACE_NANOS,
    private val nanoClock: NanoClock = NanoClock.SYSTEM,
    private val frameDeltaGate: FrameDeltaGate = FrameDeltaGate(clock = nanoClock),
    private val isScreenLockedProvider: () -> Boolean = { false },
    private val isSecureContextProvider: () -> Boolean = { false },
    private val allowConfirmOrPauseCaching: Boolean = false,
    private val customHardBlockPackages: Set<String> = emptySet()
) {
    data class SceneSlice(
        val id: Long,
        val packageName: String,
        val windowId: Int,
        val tStartNanos: Long,
        var tEndNanos: Long,
        var referenceLuma: ByteArray,
        var lastLuma: ByteArray,
        var jpegData: ByteArray,
        var frameCount: Int
    ) {
        val estimatedBytes: Int
            get() = jpegData.size + referenceLuma.size + lastLuma.size
    }

    data class TemporalWindow(
        val promptHeader: String,
        val labels: List<String>,
        val images: List<ByteArray>,
        /** Index inside [images] matching offset 0 (exact onset), or `-1` when onset was on live frame. */
        val anchorIndex: Int,
        val sceneOffsets: List<Int>,
        val matchedSceneCount: Int
    ) {
        fun toLabeledImages(): List<SharedVisionKVSession.LabeledImage> =
            labels.zip(images).map { (label, bytes) -> SharedVisionKVSession.LabeledImage(label, bytes) }
    }

    private sealed interface SamplePlan {
        data object ExtendOnly : SamplePlan
        data object RejectStale : SamplePlan
        data class EncodeNew(val expectedGeneration: Long) : SamplePlan
        data class EncodeRefreshSecondFrame(val expectedGeneration: Long, val sliceId: Long) : SamplePlan
    }

    private val lock = Any()
    private val scenes = ArrayList<SceneSlice>()
    private var nextId: Long = 1L
    private var generation: Long = 0L
    private var totalBytes: Int = 0
    private var lastSceneChangeNanos: Long? = null
    private var lastVoiceActivityNanos: Long? = null

    val sceneCount: Int get() = synchronized(lock) { scenes.size }
    val currentGeneration: Long get() = synchronized(lock) { generation }
    val estimatedMemoryBytes: Int get() = synchronized(lock) { totalBytes }

    fun noteVoiceActivity(nowNanos: Long = nanoClock.nowNanos()) {
        frameDeltaGate.noteVoiceActivity(nowNanos)
        synchronized(lock) {
            val prev = lastVoiceActivityNanos
            lastVoiceActivityNanos = if (prev == null || nowNanos > prev) nowNanos else prev
        }
    }

    fun recommendedSampleIntervalMs(source: CaptureSource, nowNanos: Long = nanoClock.nowNanos()): Int =
        frameDeltaGate.recommendedIntervalMs(source, nowNanos)

    /**
     * Immediately drops all cached slices and bumps [generation] so any in-flight off-lock JPEG
     * encode discards its result instead of repopulating RAM.
     */
    fun purge() {
        synchronized(lock) {
            scenes.clear()
            totalBytes = 0
            generation++
            lastSceneChangeNanos = null
            lastVoiceActivityNanos = null
        }
        frameDeltaGate.reset()
    }

    fun surfaceAt(ticksNanos: Long): Pair<String, Int>? {
        val snapshot = synchronized(lock) { scenes.toList() }
        if (snapshot.isEmpty()) return null
        val tol = ONSET_TOLERANCE_NANOS
        for (i in snapshot.indices.reversed()) {
            val s = snapshot[i]
            val startOk = s.tStartNanos <= saturatingAdd(ticksNanos, tol)
            val endOk = ticksNanos <= saturatingAdd(s.tEndNanos, tol)
            if (startOk && endOk && s.packageName.isNotEmpty() && s.windowId != 0) {
                return s.packageName to s.windowId
            }
        }
        val fallbackLimit = saturatingAdd(ticksNanos, FALLBACK_TOLERANCE_NANOS)
        val prior = snapshot.lastOrNull {
            it.tStartNanos <= fallbackLimit && it.packageName.isNotEmpty() && it.windowId != 0
        }
        return prior?.let { it.packageName to it.windowId }
    }

    private enum class GateDecision { ALLOW, BLOCK_NO_PURGE, BLOCK_AND_PURGE }

    private fun evaluatePrivacyGate(
        packageName: String,
        activityName: String,
        windowTitle: String,
        isPassword: Boolean,
        isSecureWindow: Boolean
    ): GateDecision {
        if (isScreenLockedProvider()) return GateDecision.BLOCK_AND_PURGE
        if (isSecureContextProvider() || isSecureWindow || isPassword) return GateDecision.BLOCK_AND_PURGE
        if (packageName.isBlank()) return GateDecision.BLOCK_NO_PURGE
        if (PasswordManagerBlocklist.isHardBlockPackage(packageName, activityName, windowTitle, customHardBlockPackages)) {
            return GateDecision.BLOCK_AND_PURGE
        }
        if (!allowConfirmOrPauseCaching &&
            PasswordManagerBlocklist.shouldDisableTimelineCache(packageName, activityName, windowTitle, customHardBlockPackages)
        ) {
            return GateDecision.BLOCK_NO_PURGE
        }
        return GateDecision.ALLOW
    }

    /**
     * Evaluates a live [PlatformFrame] and encodes a compact JPEG strictly outside the lock only
     * on scene transitions or the settled 2nd frame of a new scene. Never retains [frame].
     */
    fun recordFrame(
        frame: PlatformFrame,
        packageName: String,
        activityName: String = "",
        windowTitle: String = "",
        windowId: Int,
        isPassword: Boolean = false,
        isSecureWindow: Boolean = false,
        expectedGeneration: Long? = null,
        isCancelled: () -> Boolean = { false }
    ): Boolean {
        if (isCancelled()) return false
        when (evaluatePrivacyGate(packageName, activityName, windowTitle, isPassword, isSecureWindow)) {
            GateDecision.BLOCK_AND_PURGE -> {
                purge()
                return false
            }
            GateDecision.BLOCK_NO_PURGE -> return false
            GateDecision.ALLOW -> Unit
        }
        if (windowId == 0) return false

        val luma = frame.computeDownsampledLuma(64, 64)
        if (luma.isEmpty()) return false
        val ticks = frame.captureNanos
        val effectiveExpectedGen = expectedGeneration ?: frame.generation

        val plan = synchronized(lock) {
            if (isCancelled()) return@synchronized SamplePlan.RejectStale
            if (generation != effectiveExpectedGen || generation != frame.generation) {
                return@synchronized SamplePlan.RejectStale
            }
            val last = scenes.lastOrNull()
            if (last == null) {
                return@synchronized SamplePlan.EncodeNew(generation)
            }
            val sameSurface = last.packageName == packageName && last.windowId == windowId
            if (sameSurface && ticks < last.tStartNanos) {
                return@synchronized SamplePlan.RejectStale
            }
            val delta = if (sameSurface) FrameDeltaGate.delta(last.referenceLuma, luma) else 1.0
            if (!sameSurface || delta >= sceneChangeThreshold) {
                return@synchronized SamplePlan.EncodeNew(generation)
            }
            if (last.frameCount == 1) {
                return@synchronized SamplePlan.EncodeRefreshSecondFrame(generation, last.id)
            }
            last.tEndNanos = maxOf(last.tEndNanos, ticks)
            last.lastLuma = luma
            last.frameCount += 1
            SamplePlan.ExtendOnly
        }

        return when (plan) {
            SamplePlan.ExtendOnly, SamplePlan.RejectStale -> false
            is SamplePlan.EncodeNew -> {
                if (isCancelled()) return false
                val jpeg = frame.cropAndAnnotateToJpeg(compactMaxEdge, compactQuality, null)
                if (jpeg.isEmpty()) return false
                commitEncodedSlice(
                    packageName = packageName,
                    activityName = activityName,
                    windowTitle = windowTitle,
                    windowId = windowId,
                    luma = luma,
                    jpegData = jpeg,
                    ticksNanos = ticks,
                    isPassword = isPassword,
                    isSecureWindow = isSecureWindow,
                    expectedGeneration = plan.expectedGeneration,
                    isCancelled = isCancelled
                )
            }
            is SamplePlan.EncodeRefreshSecondFrame -> {
                if (isCancelled()) return false
                val jpeg = frame.cropAndAnnotateToJpeg(compactMaxEdge, compactQuality, null)
                if (jpeg.isEmpty()) return false
                when (evaluatePrivacyGate(packageName, activityName, windowTitle, isPassword, isSecureWindow)) {
                    GateDecision.BLOCK_AND_PURGE -> {
                        purge()
                        return false
                    }
                    GateDecision.BLOCK_NO_PURGE -> return false
                    GateDecision.ALLOW -> Unit
                }
                synchronized(lock) {
                    if (isCancelled() || generation != plan.expectedGeneration) return@synchronized false
                    val last = scenes.lastOrNull() ?: return@synchronized false
                    if (last.id != plan.sliceId || last.frameCount != 1 || ticks < last.tStartNanos) {
                        return@synchronized false
                    }
                    totalBytes -= last.estimatedBytes
                    last.tEndNanos = maxOf(last.tEndNanos, ticks)
                    last.referenceLuma = luma
                    last.lastLuma = luma
                    last.jpegData = jpeg
                    last.frameCount = 2
                    totalBytes += last.estimatedBytes
                    evictToBudgetLocked()
                    false
                }
            }
        }
    }

    /**
     * Pre-encoded ingestion path for deterministic pure-JVM unit tests.
     */
    fun recordPreEncodedSample(
        packageName: String,
        windowId: Int,
        luma: ByteArray,
        jpegData: ByteArray,
        ticksNanos: Long,
        activityName: String = "",
        windowTitle: String = "",
        isPassword: Boolean = false,
        isSecureWindow: Boolean = false,
        expectedGeneration: Long? = null
    ): Boolean {
        return commitEncodedSlice(
            packageName = packageName,
            activityName = activityName,
            windowTitle = windowTitle,
            windowId = windowId,
            luma = luma,
            jpegData = jpegData,
            ticksNanos = ticksNanos,
            isPassword = isPassword,
            isSecureWindow = isSecureWindow,
            expectedGeneration = expectedGeneration,
            isCancelled = { false }
        )
    }

    private fun commitEncodedSlice(
        packageName: String,
        activityName: String,
        windowTitle: String,
        windowId: Int,
        luma: ByteArray,
        jpegData: ByteArray,
        ticksNanos: Long,
        isPassword: Boolean,
        isSecureWindow: Boolean,
        expectedGeneration: Long?,
        isCancelled: () -> Boolean
    ): Boolean {
        if (windowId == 0 || luma.isEmpty() || jpegData.isEmpty()) return false
        when (evaluatePrivacyGate(packageName, activityName, windowTitle, isPassword, isSecureWindow)) {
            GateDecision.BLOCK_AND_PURGE -> {
                purge()
                return false
            }
            GateDecision.BLOCK_NO_PURGE -> return false
            GateDecision.ALLOW -> Unit
        }
        if (jpegData.size + luma.size * 2 > maxMemoryBytes) {
            return false
        }

        var shouldPurge = false
        val committed = synchronized(lock) {
            if (isScreenLockedProvider() || isSecureContextProvider() || isPassword || isSecureWindow ||
                PasswordManagerBlocklist.isHardBlockPackage(packageName, activityName, windowTitle, customHardBlockPackages)
            ) {
                shouldPurge = true
                return@synchronized false
            }
            if (isCancelled()) return@synchronized false
            if (expectedGeneration != null && generation != expectedGeneration) return@synchronized false

            val last = scenes.lastOrNull()
            if (last != null) {
                val sameSurface = last.packageName == packageName && last.windowId == windowId
                if (sameSurface && ticksNanos < last.tStartNanos) return@synchronized false
                val delta = if (sameSurface) FrameDeltaGate.delta(last.referenceLuma, luma) else 1.0
                if (sameSurface && delta < sceneChangeThreshold) {
                    last.tEndNanos = maxOf(last.tEndNanos, ticksNanos)
                    last.lastLuma = luma
                    last.frameCount += 1
                    if (last.frameCount == 2) {
                        totalBytes -= last.estimatedBytes
                        last.referenceLuma = luma
                        last.jpegData = jpegData
                        totalBytes += last.estimatedBytes
                        evictToBudgetLocked()
                    }
                    return@synchronized false
                }
                if (sameSurface) {
                    last.tEndNanos = maxOf(last.tEndNanos, ticksNanos)
                }
            }
            val slice = SceneSlice(
                id = nextId++,
                packageName = packageName,
                windowId = windowId,
                tStartNanos = ticksNanos,
                tEndNanos = ticksNanos,
                referenceLuma = luma,
                lastLuma = luma,
                jpegData = jpegData,
                frameCount = 1
            )
            scenes.add(slice)
            totalBytes += slice.estimatedBytes
            evictToBudgetLocked()
            lastSceneChangeNanos = ticksNanos
            true
        }
        if (shouldPurge) {
            purge()
        } else if (committed) {
            frameDeltaGate.noteSceneChange(ticksNanos)
        }
        return committed
    }

    private fun evictToBudgetLocked() {
        while (scenes.size > maxScenes || (totalBytes > maxMemoryBytes && scenes.isNotEmpty())) {
            val evicted = scenes.removeAt(0)
            totalBytes = (totalBytes - evicted.estimatedBytes).coerceAtLeast(0)
        }
    }

    /**
     * Builds an ephemeral temporal keyframe window (`[-2, -1, ★0, +1, +2]`) centered on
     * [pending.onsetNanos]. Returns `null` on static screens, privacy-blocked contexts, expired
     * windows, or app/window switches so static tasks incur zero extra image tokens.
     */
    fun buildWindow(
        pending: PendingVoiceWindow,
        currentPackage: String,
        currentActivity: String = "",
        currentTitle: String = "",
        currentWindowId: Int,
        currentLuma: ByteArray,
        isPassword: Boolean = false,
        isSecureWindow: Boolean = false,
        lastNonWaitActionNanos: Long? = null,
        nowNanos: Long = nanoClock.nowNanos(),
        maxRadius: Int = 2
    ): TemporalWindow? {
        when (evaluatePrivacyGate(currentPackage, currentActivity, currentTitle, isPassword, isSecureWindow)) {
            GateDecision.BLOCK_AND_PURGE -> {
                purge()
                return null
            }
            GateDecision.BLOCK_NO_PURGE -> return null
            GateDecision.ALLOW -> Unit
        }
        if (pending.isExpired(nowNanos)) return null
        if (pending.windowId == 0 || currentWindowId == 0) return null
        if (pending.packageName != currentPackage || pending.windowId != currentWindowId) return null

        val snapshot = synchronized(lock) { scenes.toList() }
        if (snapshot.isEmpty()) return null

        val surfaceScenes = snapshot.filterTo(ArrayList()) {
            it.packageName == currentPackage && it.windowId == currentWindowId
        }
        if (surfaceScenes.isEmpty()) return null

        // Exclude trailing slice only when it visually duplicates the live frame.
        var droppedTail: SceneSlice? = null
        val tail = surfaceScenes.last()
        if (currentLuma.isNotEmpty() && FrameDeltaGate.delta(tail.referenceLuma, currentLuma) < sceneChangeThreshold) {
            droppedTail = surfaceScenes.removeAt(surfaceScenes.lastIndex)
        }
        if (surfaceScenes.isEmpty()) return null

        val lookbackFloor = if (pending.onsetNanos > lookbackNanos) pending.onsetNanos - lookbackNanos else 0L
        val postActionGraceEnd = lastNonWaitActionNanos?.let { saturatingAdd(it, postActionGraceNanos) }

        val pastScenes = surfaceScenes.filter { slice ->
            if (slice.tEndNanos < lookbackFloor) return@filter false
            if (lastNonWaitActionNanos != null && postActionGraceEnd != null) {
                if (slice.tStartNanos <= lastNonWaitActionNanos || slice.tEndNanos <= postActionGraceEnd) {
                    return@filter false
                }
            }
            true
        }
        if (pastScenes.isEmpty()) return null

        val onset = pending.onsetNanos
        val anchorIdx: Int
        val onsetOnLiveFrame: Boolean

        if (droppedTail != null && onset >= droppedTail.tStartNanos) {
            anchorIdx = pastScenes.size
            onsetOnLiveFrame = true
        } else {
            onsetOnLiveFrame = false
            var found = -1
            // Pass 1: exact containment
            for (i in pastScenes.indices) {
                val s = pastScenes[i]
                val upperOk = if (i == pastScenes.lastIndex) onset <= s.tEndNanos else onset < s.tEndNanos
                if (s.tStartNanos <= onset && upperOk) {
                    found = i
                    break
                }
            }
            // Pass 2: ±80ms tolerance match
            if (found < 0) {
                var bestDist = Long.MAX_VALUE
                for (i in pastScenes.indices) {
                    val s = pastScenes[i]
                    val dist = when {
                        onset < s.tStartNanos -> s.tStartNanos - onset
                        onset > s.tEndNanos -> onset - s.tEndNanos
                        else -> 0L
                    }
                    if (dist <= ONSET_TOLERANCE_NANOS && dist <= bestDist) {
                        bestDist = dist
                        found = i
                    }
                }
            }
            // Pass 3: nearest-prior fallback (tStart <= onset + 120ms)
            if (found < 0) {
                val limit = saturatingAdd(onset, FALLBACK_TOLERANCE_NANOS)
                for (i in pastScenes.indices.reversed()) {
                    if (pastScenes[i].tStartNanos <= limit) {
                        found = i
                        break
                    }
                }
            }
            if (found < 0) return null
            anchorIdx = found
        }

        val radius = maxRadius.coerceIn(0, 3)
        val lo = maxOf(0, anchorIdx - radius)
        val hi = minOf(pastScenes.lastIndex, anchorIdx + radius)
        if (lo > hi) return null

        val labels = ArrayList<String>(hi - lo + 1)
        val images = ArrayList<ByteArray>(hi - lo + 1)
        val offsets = ArrayList<Int>(hi - lo + 1)
        for (i in lo..hi) {
            val sc = pastScenes[i]
            val rel = i - anchorIdx
            val span = formatRelativeSpan(sc.tStartNanos, sc.tEndNanos, onset)
            val label = when (rel) {
                0 -> "【时间轴回溯 · ★ 偏移 0（用户开口瞬间，$span）】"
                -1 -> "【时间轴回溯 · 偏移 -1（上一画面，$span）】"
                1 -> "【时间轴回溯 · 偏移 +1（下一画面，$span）】"
                else -> "【时间轴回溯 · 偏移 ${if (rel > 0) "+$rel" else "$rel"}（$span）】"
            }
            labels.add(label)
            images.add(sc.jpegData)
            offsets.add(rel)
        }

        val safeUtterance = TextSecurity.truncateCodePoints(
            TextSecurity.redactSensitive(pending.utterance).replace('\n', ' ').trim(),
            160
        )
        val legendParts = offsets.mapTo(ArrayList()) { rel ->
            when (rel) {
                0 -> "★0=开口瞬间"
                -1 -> "-1=上一画面"
                1 -> "+1=下一画面"
                else -> if (rel > 0) "+$rel" else "$rel"
            }
        }
        if (onsetOnLiveFrame) legendParts.add("★0=当前最新画面")
        val header = "【开口瞬间时间轴关键帧回溯】针对用户语音「$safeUtterance」，" +
            "已按声学开口时刻对齐附带 ${images.size} 张去重历史画面（${legendParts.joinToString(" / ")}）。" +
            "若提及「刚才那个/上一个/下一个」等时序指代，请结合下方历史画面与当前最新画面判断。"

        return TemporalWindow(
            promptHeader = header,
            labels = labels,
            images = images,
            anchorIndex = if (onsetOnLiveFrame) -1 else (anchorIdx - lo),
            sceneOffsets = offsets,
            matchedSceneCount = pastScenes.size
        )
    }

    private fun saturatingAdd(a: Long, b: Long): Long {
        val sum = a + b
        return if (((a xor sum) and (b xor sum)) < 0L) Long.MAX_VALUE else sum
    }

    private fun formatRelativeSpan(startNanos: Long, endNanos: Long, onsetNanos: Long): String {
        fun fmt(ticks: Long): String {
            val sec = (ticks - onsetNanos).toDouble() / 1_000_000_000.0
            if (kotlin.math.abs(sec) < 0.05) return "0.0s"
            return if (sec > 0) String.format(Locale.US, "+%.1fs", sec) else String.format(Locale.US, "%.1fs", sec)
        }
        return "${fmt(startNanos)}..${fmt(endNanos)}"
    }

    companion object {
        const val DEFAULT_MAX_SCENES = 28
        const val DEFAULT_MAX_MEMORY_BYTES = 4 * 1024 * 1024 // 4MB hard RAM cap
        const val DEFAULT_SCENE_CHANGE_THRESHOLD = 0.065
        const val DEFAULT_COMPACT_MAX_EDGE = 640
        const val DEFAULT_COMPACT_QUALITY = 55
        const val DEFAULT_LOOKBACK_NANOS = 10_000_000_000L
        const val DEFAULT_POST_ACTION_GRACE_NANOS = 400_000_000L
        const val ONSET_TOLERANCE_NANOS = 80_000_000L
        const val FALLBACK_TOLERANCE_NANOS = 120_000_000L
    }
}
