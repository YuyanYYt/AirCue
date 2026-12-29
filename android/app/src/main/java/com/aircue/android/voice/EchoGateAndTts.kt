package com.aircue.android.voice

import android.content.Context
import android.media.AudioAttributes
import android.os.Bundle
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import java.util.Locale
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.ceil

/**
 * Thread-safe echo gate suppressing microphone intake while TTS is speaking plus a configurable
 * post-utterance tail cooldown (default 240ms; 320ms in high-reverb environments; disabled in P0).
 */
class EchoGate(
    private val clock: VoiceNanoClock,
    @Volatile var enabled: Boolean = true,
    @Volatile var tailCooldownMs: Long = 240L,
) {
    private val lock = Any()
    private val speakingDeadlineNanos = AtomicLong(0L)
    private var speaking = false
    private var cooldownUntilNanos = 0L
    private var hasCooldown = false

    val isSpeaking: Boolean
        get() {
            val now = clock.nowNanos()
            synchronized(lock) {
                healExpiredDeadlineLocked(now)
                return speaking
            }
        }

    internal fun nowNanos(): Long = clock.nowNanos()

    internal fun setSpeakingDeadlineNanos(deadlineNanos: Long) {
        speakingDeadlineNanos.set(deadlineNanos.coerceAtLeast(0L))
    }

    fun setSpeaking(active: Boolean) {
        val now = clock.nowNanos()
        synchronized(lock) {
            if (active) {
                speaking = true
                hasCooldown = false
                cooldownUntilNanos = 0L
            } else {
                speakingDeadlineNanos.set(0L)
                if (speaking && enabled && tailCooldownMs > 0L) {
                    cooldownUntilNanos = now + tailCooldownMs * 1_000_000L
                    hasCooldown = true
                } else {
                    hasCooldown = false
                    cooldownUntilNanos = 0L
                }
                speaking = false
            }
        }
    }

    fun shouldSuppressMicInput(): Boolean {
        if (!enabled) return false
        val now = clock.nowNanos()
        synchronized(lock) {
            healExpiredDeadlineLocked(now)
            if (speaking) return true
            if (hasCooldown) {
                if (now < cooldownUntilNanos) return true
                hasCooldown = false
            }
            return false
        }
    }

    fun reset() {
        synchronized(lock) {
            speaking = false
            hasCooldown = false
            cooldownUntilNanos = 0L
            speakingDeadlineNanos.set(0L)
        }
    }

    private fun healExpiredDeadlineLocked(nowNanos: Long) {
        val deadline = speakingDeadlineNanos.get()
        if (speaking && deadline > 0L && nowNanos >= deadline) {
            speaking = false
            hasCooldown = false
            cooldownUntilNanos = 0L
            speakingDeadlineNanos.set(0L)
        }
    }
}

/**
 * Self-check monitor for experimental P4 hardware AEC mode.
 *
 * If the speaker is actively playing TTS and microphone RMS stays high for
 * [consecutiveLeakFrames] consecutive frames (indicating silent OEM HAL AEC bypass),
 * signals an immediate automatic fallback to P2 half-duplex [EchoGate].
 */
class EchoLeakMonitor(
    private val rmsLeakThreshold: Double = 0.045,
    private val consecutiveLeakFrames: Int = 50,
) {
    private val lock = Any()
    private var streak = 0

    fun observe(ttsSpeaking: Boolean, micRms: Double): Boolean {
        synchronized(lock) {
            if (!ttsSpeaking || !micRms.isFinite() || micRms < rmsLeakThreshold) {
                streak = 0
                return false
            }
            streak++
            if (streak >= consecutiveLeakFrames) {
                streak = 0
                return true
            }
            return false
        }
    }

    fun reset() {
        synchronized(lock) { streak = 0 }
    }
}

/**
 * Pure-JVM abstraction over a single platform TTS synthesizer engine.
 */
interface TtsEngine {
    interface Listener {
        fun onStart(utteranceId: String)
        fun onDone(utteranceId: String)
        fun onError(utteranceId: String)
    }

    fun setListener(listener: Listener?)
    fun speak(utteranceId: String, text: String, flushQueue: Boolean, volume: Float = 1.0f): Boolean
    fun stop()
    fun shutdown()
}

internal interface RawTtsHandle {
    fun configure(listener: TtsEngine.Listener?): Boolean
    fun speak(utteranceId: String, text: String, flushQueue: Boolean, volume: Float): Boolean
    fun stop()
    fun shutdown()
}

private class AndroidPlatformTtsHandle(private val engine: TextToSpeech) : RawTtsHandle {
    override fun configure(listener: TtsEngine.Listener?): Boolean = runCatching {
        engine.language = Locale.SIMPLIFIED_CHINESE
        engine.setSpeechRate(1.0f)
        engine.setAudioAttributes(
            AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                .build(),
        )
        engine.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
            override fun onStart(utteranceId: String?) {
                utteranceId?.let { listener?.onStart(it) }
            }

            override fun onDone(utteranceId: String?) {
                utteranceId?.let { listener?.onDone(it) }
            }

            // Xiaomi HyperOS / some OEM engines invoke onStop instead of onDone on QUEUE_FLUSH/stop().
            override fun onStop(utteranceId: String?, interrupted: Boolean) {
                utteranceId?.let { listener?.onDone(it) }
            }

            @Deprecated("Deprecated in Android API")
            override fun onError(utteranceId: String?) {
                utteranceId?.let { listener?.onError(it) }
            }

            override fun onError(utteranceId: String?, errorCode: Int) {
                utteranceId?.let { listener?.onError(it) }
            }
        })
    }.isSuccess

    override fun speak(utteranceId: String, text: String, flushQueue: Boolean, volume: Float): Boolean {
        val params = Bundle().apply {
            putFloat(TextToSpeech.Engine.KEY_PARAM_VOLUME, volume.coerceIn(0.0f, 1.0f))
        }
        val mode = if (flushQueue) TextToSpeech.QUEUE_FLUSH else TextToSpeech.QUEUE_ADD
        val code = runCatching { engine.speak(text, mode, params, utteranceId) }.getOrDefault(TextToSpeech.ERROR)
        return code == TextToSpeech.SUCCESS
    }

    override fun stop() {
        runCatching { engine.stop() }
    }

    override fun shutdown() {
        runCatching {
            engine.stop()
            engine.shutdown()
        }
    }
}

/**
 * Single Android `TextToSpeech` instance (fixing macOS `Voice.swift`'s duplicate speaker/speechOutput).
 */
class AndroidTtsEngine internal constructor(
    backendFactory: (onInit: (Int) -> Unit) -> RawTtsHandle?,
) : TtsEngine {
    constructor(context: Context) : this(
        backendFactory = { onInit ->
            val appContext = context.applicationContext
            AndroidPlatformTtsHandle(TextToSpeech(appContext) { status -> onInit(status) })
        },
    )

    private val engineLock = Any()
    private val pendingQueue = ArrayDeque<PendingSpeak>()
    private var ready = false
    private var initFailed = false
    private var shutdownRequested = false
    private var stopSeq = 0L
    @Volatile private var listener: TtsEngine.Listener? = null
    @Volatile private var tts: RawTtsHandle? = null

    private data class PendingSpeak(
        val utteranceId: String,
        val text: String,
        val flushQueue: Boolean,
        val volume: Float,
        val enqueuedAtStopSeq: Long,
    )

    init {
        synchronized(engineLock) {
            try {
                tts = backendFactory(::handleInit)
                if (tts == null) {
                    initFailed = true
                }
            } catch (_: Throwable) {
                initFailed = true
                tts = null
            }
        }
    }

    private fun handleInit(status: Int) {
        val failedIds = mutableListOf<String>()
        var engineToShutdown: RawTtsHandle? = null
        val forwardingListener = object : TtsEngine.Listener {
            override fun onStart(utteranceId: String) { listener?.onStart(utteranceId) }
            override fun onDone(utteranceId: String) { listener?.onDone(utteranceId) }
            override fun onError(utteranceId: String) { listener?.onError(utteranceId) }
        }
        synchronized(engineLock) {
            if (shutdownRequested) {
                drainAllPendingIdsLocked(failedIds)
                engineToShutdown = tts
                tts = null
                ready = false
            } else if (status != TextToSpeech.SUCCESS) {
                initFailed = true
                drainAllPendingIdsLocked(failedIds)
            } else {
                val engine = tts
                if (engine == null || !engine.configure(forwardingListener)) {
                    initFailed = true
                    drainAllPendingIdsLocked(failedIds)
                } else if (shutdownRequested) {
                    drainAllPendingIdsLocked(failedIds)
                    engineToShutdown = tts
                    tts = null
                    ready = false
                } else {
                    ready = true
                    val drainStopSeq = stopSeq
                    while (pendingQueue.isNotEmpty()) {
                        if (stopSeq != drainStopSeq || shutdownRequested) {
                            drainAllPendingIdsLocked(failedIds)
                            break
                        }
                        val item = pendingQueue.removeFirst()
                        if (item.enqueuedAtStopSeq != stopSeq) {
                            failedIds.add(item.utteranceId)
                            drainAllPendingIdsLocked(failedIds)
                            break
                        }
                        val accepted = runCatching {
                            engine.speak(item.utteranceId, item.text, item.flushQueue, item.volume)
                        }.getOrDefault(false)
                        if (!accepted) {
                            failedIds.add(item.utteranceId)
                        }
                    }
                }
            }
        }
        engineToShutdown?.let { runCatching { it.shutdown() } }
        notifyErrorsOutsideLock(failedIds)
    }

    private fun drainAllPendingIdsLocked(out: MutableList<String>) {
        while (pendingQueue.isNotEmpty()) {
            out.add(pendingQueue.removeFirst().utteranceId)
        }
    }

    private fun notifyErrorsOutsideLock(ids: List<String>) {
        if (ids.isEmpty()) return
        val l = listener ?: return
        for (id in ids) {
            l.onError(id)
        }
    }

    override fun setListener(listener: TtsEngine.Listener?) {
        this.listener = listener
    }

    override fun speak(utteranceId: String, text: String, flushQueue: Boolean, volume: Float): Boolean {
        val droppedIds: List<String>
        val accepted: Boolean
        synchronized(engineLock) {
            if (shutdownRequested || initFailed) return false
            val engine = tts ?: return false
            if (!ready) {
                droppedIds = if (flushQueue && pendingQueue.isNotEmpty()) {
                    pendingQueue.map { it.utteranceId }.also { pendingQueue.clear() }
                } else {
                    emptyList()
                }
                pendingQueue.addLast(
                    PendingSpeak(
                        utteranceId = utteranceId,
                        text = text,
                        flushQueue = flushQueue,
                        volume = volume,
                        enqueuedAtStopSeq = stopSeq,
                    ),
                )
                accepted = true
            } else {
                droppedIds = emptyList()
                accepted = runCatching { engine.speak(utteranceId, text, flushQueue, volume) }.getOrDefault(false)
            }
        }
        notifyErrorsOutsideLock(droppedIds)
        return accepted
    }

    override fun stop() {
        val droppedIds = mutableListOf<String>()
        synchronized(engineLock) {
            stopSeq++
            drainAllPendingIdsLocked(droppedIds)
            runCatching { tts?.stop() }
        }
        notifyErrorsOutsideLock(droppedIds)
    }

    override fun shutdown() {
        val droppedIds = mutableListOf<String>()
        synchronized(engineLock) {
            shutdownRequested = true
            ready = false
            stopSeq++
            drainAllPendingIdsLocked(droppedIds)
            val engine = tts
            tts = null
            runCatching { engine?.shutdown() }
        }
        notifyErrorsOutsideLock(droppedIds)
    }
}

/**
 * Coordinates clause-buffered streaming TTS playback, sensitive-content redaction,
 * [EchoGate] microphone gating, watchdog self-healing, and self-echo text immunity.
 */
class EchoAwareTtsManager(
    private val engine: TtsEngine,
    val echoGate: EchoGate,
    private val sanitizer: VoiceTextSanitizer = DefaultVoiceTextSanitizer,
    private val onSpeakingChanged: ((Boolean) -> Unit)? = null,
) {
    private data class EchoEntry(
        val utteranceId: String,
        val normalized: String,
        var endedAtNanos: Long?,
    )

    private val lock = Any()
    private var lockDepth = 0
    private val pendingSpeakingNotifications = ArrayDeque<Boolean>()
    private val pendingBuffer = StringBuilder()
    private val activeUtterances = LinkedHashSet<String>()
    private val echoHistory = ArrayDeque<EchoEntry>()
    private val seq = AtomicLong(0L)
    private val ttsGen = AtomicLong(0L)
    private val speakingDeadlineNanos = AtomicLong(0L)
    @Volatile private var currentVolume = 1.0f
    @Volatile private var speaking = false
    @Volatile private var muted = false
    @Volatile private var routeMode: AudioRouteMode = AudioRouteMode.P2_SPEAKER_ECHO_GATE

    val isSpeaking: Boolean
        get() {
            val notifications = withLock {
                healWatchdogExpiredLocked(echoGate.nowNanos())
                speaking
            }
            dispatchPendingNotifications(notifications.second)
            return notifications.first
        }

    val isMuted: Boolean get() = muted

    fun setMuted(muted: Boolean) {
        this.muted = muted
        if (muted) {
            stopSpeaking(bargeIn = false)
        }
    }

    init {
        engine.setListener(object : TtsEngine.Listener {
            override fun onStart(utteranceId: String) {
                val (_, notifications) = withLock {
                    healWatchdogExpiredLocked(echoGate.nowNanos())
                    if (utteranceId !in activeUtterances) return@withLock Unit
                    setSpeakingLocked(true)
                }
                dispatchPendingNotifications(notifications)
            }

            override fun onDone(utteranceId: String) = handleFinished(utteranceId)

            override fun onError(utteranceId: String) = handleFinished(utteranceId)
        })
    }

    fun updateRouteMode(mode: AudioRouteMode, highReverb: Boolean = false) {
        routeMode = mode
        echoGate.enabled = mode.suppressesMicDuringTts
        echoGate.tailCooldownMs = if (!mode.suppressesMicDuringTts) {
            0L
        } else if (highReverb) {
            maxOf(mode.tailCooldownMs, 320L)
        } else {
            mode.tailCooldownMs
        }
        if (!mode.suppressesMicDuringTts) {
            echoGate.reset()
        }
    }

    fun appendDelta(delta: String) {
        if (delta.isEmpty() || muted) return
        val clauses = mutableListOf<String>()
        val (_, notifications) = withLock {
            healWatchdogExpiredLocked(echoGate.nowNanos())
            pendingBuffer.append(delta)
            drainCompletedClausesLocked(clauses)
        }
        dispatchPendingNotifications(notifications)
        for (clause in clauses) {
            speak(clause, flushQueue = false)
        }
    }

    fun flush() {
        if (muted) {
            val (_, notifications) = withLock { pendingBuffer.clear() }
            dispatchPendingNotifications(notifications)
            return
        }
        val (remainder, notifications) = withLock {
            healWatchdogExpiredLocked(echoGate.nowNanos())
            val s = pendingBuffer.toString().trim()
            pendingBuffer.clear()
            s
        }
        dispatchPendingNotifications(notifications)
        if (remainder.isNotEmpty()) {
            speak(remainder, flushQueue = false)
        }
    }

    fun speak(text: String, flushQueue: Boolean = false) {
        speak(text, flushQueue = flushQueue, shouldContinue = null)
    }

    fun speak(text: String, flushQueue: Boolean = false, shouldContinue: (() -> Boolean)?) {
        if (muted) return
        val clean = sanitizer.redactSensitive(text).trim()
        if (clean.isEmpty() || clean == "［已隐藏］" || clean == "[REDACTED]") return
        val clauses = splitIntoClauses(clean)
        if (clauses.isEmpty()) return

        var batchGen = 0L
        for (i in clauses.indices) {
            val clause = clauses[i]
            val clauseFlush = flushQueue && i == 0
            val clauseNorm = normalizeForEcho(clause)
            val (shouldBreak, notifications) = withLock {
                val now = echoGate.nowNanos()
                healWatchdogExpiredLocked(now)
                if (muted) return@withLock true
                if (i > 0 && ttsGen.get() != batchGen) return@withLock true
                if (shouldContinue != null && !shouldContinue()) {
                    if (i > 0 && ttsGen.get() == batchGen) {
                        cancelCurrentGenerationLocked(now, bargeIn = true)
                    }
                    return@withLock true
                }

                if (clauseFlush) {
                    batchGen = ttsGen.incrementAndGet()
                    pendingBuffer.clear()
                    markActiveEchoEndedLocked(now)
                    activeUtterances.clear()
                    speakingDeadlineNanos.set(0L)
                } else if (i == 0) {
                    batchGen = ttsGen.get()
                }

                val id = "aircue_tts_${seq.incrementAndGet()}"
                activeUtterances.add(id)
                val clauseDurationNanos = computeUtteranceTimeoutMs(clause) * 1_000_000L
                val deadlineBase = if (clauseFlush || speakingDeadlineNanos.get() <= now) {
                    now
                } else {
                    speakingDeadlineNanos.get()
                }
                val newDeadline = deadlineBase + clauseDurationNanos
                speakingDeadlineNanos.set(newDeadline)
                echoGate.setSpeakingDeadlineNanos(newDeadline)
                setSpeakingLocked(true)

                val addedEcho = if (clauseNorm.isNotEmpty()) {
                    appendEchoEntryLocked(EchoEntry(id, clauseNorm, endedAtNanos = null), now)
                    true
                } else {
                    false
                }

                val accepted = engine.speak(id, clause, clauseFlush, 1.0f)
                if (!accepted) {
                    if (addedEcho) removeEchoEntryLocked(id)
                    handleRejectedLocked(id)
                    return@withLock true
                }
                if (muted) {
                    cancelCurrentGenerationLocked(echoGate.nowNanos(), bargeIn = false)
                    return@withLock true
                }
                false
            }
            dispatchPendingNotifications(notifications)
            if (shouldBreak) return
        }
    }

    /**
     * Kept for API compatibility; never locks playback volume down to a whisper.
     */
    fun duck(duckVolume: Float = 0.15f) {
        currentVolume = 1.0f
    }

    fun restoreVolume() {
        currentVolume = 1.0f
    }

    /**
     * Immediately cancels all queued and in-flight speech playback.
     * Natural completion retains the EchoGate tail cooldown; pass [bargeIn] = `true` to clear
     * the cooldown immediately on user interruption.
     */
    fun stopSpeaking() {
        stopSpeaking(bargeIn = false)
    }

    fun stopSpeaking(bargeIn: Boolean) {
        val (_, notifications) = withLock {
            cancelCurrentGenerationLocked(echoGate.nowNanos(), bargeIn = bargeIn)
        }
        dispatchPendingNotifications(notifications)
    }

    fun shutdown() {
        stopSpeaking(bargeIn = true)
        echoGate.reset()
        engine.setListener(null)
        engine.shutdown()
    }

    /**
     * Returns `true` when [text] likely reflects our own active or recently played (within 2,500ms)
     * TTS output. Explicit stop / TTS-only stop phrases are never classified as self-echo.
     */
    fun isLikelySelfEcho(text: String): Boolean {
        if (text.isBlank()) return false
        if (isImmuneStopPhrase(text)) return false
        val normStr = normalizeForEcho(text)
        val normCps = UnicodeCodePointUtils.toCodePoints(normStr)
        if (normCps.size < 2) return false

        val (candidates, notifications) = withLock {
            val now = echoGate.nowNanos()
            healWatchdogExpiredLocked(now)
            collectActiveEchoCandidatesLocked(now)
        }
        dispatchPendingNotifications(notifications)
        if (candidates.isEmpty()) return false

        for (cand in candidates) {
            if (isShortCommandEchoProtected(normStr, normCps.size)) {
                if (cand.str == normStr) return true
            } else if (normCps.size >= 6) {
                if (cand.str.contains(normStr)) return true
            } else if (cand.str == normStr ||
                cand.str.startsWith(normStr) ||
                (cand.str.contains(normStr) && normCps.size.toDouble() / cand.cps.size.coerceAtLeast(1) >= 0.70)
            ) {
                return true
            }
        }
        if (normCps.size < 4) return false
        val shortActionable = isShortCommandEchoProtected(normStr, normCps.size)
        val requiredMatches = ceil(normCps.size * ECHO_SIMILARITY_THRESHOLD).toInt()
        for (cand in candidates) {
            if (shortActionable && cand.cps.size > normCps.size + 1) continue
            if (matchesSlidingWindowLcs(normCps, cand.cps, requiredMatches)) return true
        }
        return false
    }

    /**
     * Strips a leading TTS echo prefix glued onto a user command while leaving stop phrases and
     * unrelated commands intact.
     */
    fun stripLeadingSelfEcho(text: String): String {
        if (text.isBlank()) return text
        if (isImmuneStopPhrase(text)) return text
        val (candidates, notifications) = withLock {
            val now = echoGate.nowNanos()
            healWatchdogExpiredLocked(now)
            collectActiveEchoCandidatesLocked(now)
        }
        dispatchPendingNotifications(notifications)
        if (candidates.isEmpty()) return text

        val tokenized = normalizeWithRawEndIndices(text)
        val rawNorm = tokenized.normalized
        val normCps = UnicodeCodePointUtils.toCodePoints(rawNorm)
        if (normCps.size < 2) return text

        val normEndOffsets = tokenized.rawEndIndices
        var bestMatchLen = 0
        for (len in normCps.size downTo 2) {
            // Never split inside a converted Chinese numeral run.
            if (len < normCps.size && normEndOffsets[len - 1] == normEndOffsets[len]) continue
            val prefix = UnicodeCodePointUtils.fromCodePoints(normCps, 0, len)
            val isFullUtterance = (len == normCps.size)
            val rawEndIdx = normEndOffsets[len - 1]
            val followedBySeparator = rawEndIdx < text.length &&
                UnicodeCodePointUtils.isWhitespaceOrPunctuation(Character.codePointAt(text, rawEndIdx))

            val matched = candidates.any { cand ->
                when {
                    isFullUtterance && isShortCommandEchoProtected(prefix, len) -> cand.str == prefix
                    len >= 4 -> cand.str.contains(prefix)
                    isFullUtterance -> cand.str.contains(prefix)
                    len >= 3 && cand.str.endsWith(prefix) -> true
                    followedBySeparator && (cand.str.startsWith(prefix) || cand.str.endsWith(prefix)) -> true
                    else -> false
                }
            }
            if (matched) {
                bestMatchLen = len
                break
            }
        }
        if (bestMatchLen == 0) return text
        if (bestMatchLen == normCps.size) return ""
        val cutIndex = normEndOffsets[bestMatchLen - 1]
        val remainder = if (cutIndex < text.length) text.substring(cutIndex) else ""
        return UnicodeCodePointUtils.trimEdges(remainder)
    }

    private fun cancelCurrentGenerationLocked(now: Long, bargeIn: Boolean) {
        ttsGen.incrementAndGet()
        pendingBuffer.clear()
        markActiveEchoEndedLocked(now)
        activeUtterances.clear()
        speakingDeadlineNanos.set(0L)
        currentVolume = 1.0f
        if (bargeIn) {
            if (speaking) {
                speaking = false
                pendingSpeakingNotifications.addLast(false)
            }
            echoGate.reset()
        } else {
            setSpeakingLocked(false)
        }
        engine.stop()
    }

    private fun handleFinished(utteranceId: String) {
        val (_, notifications) = withLock {
            val now = echoGate.nowNanos()
            markEchoEntryEndedLocked(utteranceId, now)
            activeUtterances.remove(utteranceId)
            if (activeUtterances.isEmpty()) {
                speakingDeadlineNanos.set(0L)
                setSpeakingLocked(false)
            }
            healWatchdogExpiredLocked(now)
        }
        dispatchPendingNotifications(notifications)
    }

    private fun handleRejectedLocked(utteranceId: String) {
        activeUtterances.remove(utteranceId)
        if (activeUtterances.isEmpty()) {
            speakingDeadlineNanos.set(0L)
            if (speaking) {
                speaking = false
                pendingSpeakingNotifications.addLast(false)
            }
            // Engine rejected speak() before emitting any audio; do not impose echo tail cooldown.
            echoGate.reset()
        }
    }

    private fun healWatchdogExpiredLocked(nowNanos: Long) {
        val deadline = speakingDeadlineNanos.get()
        if (speaking && deadline > 0L && nowNanos >= deadline) {
            ttsGen.incrementAndGet()
            markActiveEchoEndedLocked(nowNanos)
            activeUtterances.clear()
            speakingDeadlineNanos.set(0L)
            speaking = false
            echoGate.reset()
            pendingSpeakingNotifications.addLast(false)
        }
    }

    private fun setSpeakingLocked(active: Boolean): Boolean {
        if (speaking == active) return false
        speaking = active
        echoGate.setSpeaking(active)
        pendingSpeakingNotifications.addLast(active)
        return true
    }

    private inline fun <T> withLock(block: () -> T): Pair<T, List<Boolean>> {
        synchronized(lock) {
            lockDepth++
            val result: T
            val notifications: List<Boolean>
            try {
                result = block()
            } finally {
                lockDepth--
                notifications = if (lockDepth == 0 && pendingSpeakingNotifications.isNotEmpty()) {
                    pendingSpeakingNotifications.toList().also { pendingSpeakingNotifications.clear() }
                } else {
                    emptyList()
                }
            }
            return result to notifications
        }
    }

    private fun dispatchPendingNotifications(notifications: List<Boolean>) {
        if (notifications.isEmpty()) return
        val cb = onSpeakingChanged ?: return
        for (state in notifications) {
            cb(state)
        }
    }

    private fun appendEchoEntryLocked(entry: EchoEntry, now: Long) {
        pruneEchoHistoryLocked(now)
        echoHistory.addLast(entry)
        while (echoHistory.size > MAX_ECHO_HISTORY_ENTRIES) {
            val idxEnded = echoHistory.indexOfFirst { it.endedAtNanos != null }
            if (idxEnded >= 0) {
                echoHistory.removeAt(idxEnded)
            } else {
                echoHistory.removeFirst()
            }
        }
    }

    private fun removeEchoEntryLocked(utteranceId: String) {
        val it = echoHistory.iterator()
        while (it.hasNext()) {
            if (it.next().utteranceId == utteranceId) {
                it.remove()
                break
            }
        }
    }

    private fun markEchoEntryEndedLocked(utteranceId: String, now: Long) {
        for (entry in echoHistory) {
            if (entry.utteranceId == utteranceId && entry.endedAtNanos == null) {
                entry.endedAtNanos = now
                break
            }
        }
        pruneEchoHistoryLocked(now)
    }

    private fun markActiveEchoEndedLocked(now: Long) {
        for (entry in echoHistory) {
            if (entry.endedAtNanos == null) {
                entry.endedAtNanos = now
            }
        }
        pruneEchoHistoryLocked(now)
    }

    private fun pruneEchoHistoryLocked(now: Long) {
        val it = echoHistory.iterator()
        while (it.hasNext()) {
            val ended = it.next().endedAtNanos
            if (ended != null && now - ended > ECHO_WINDOW_NANOS) {
                it.remove()
            }
        }
    }

    private data class EchoCandidate(val str: String, val cps: IntArray)

    private fun collectActiveEchoCandidatesLocked(now: Long): List<EchoCandidate> {
        pruneEchoHistoryLocked(now)
        if (echoHistory.isEmpty()) return emptyList()
        val out = ArrayList<EchoCandidate>(echoHistory.size + 1)
        val combined = StringBuilder()
        for (entry in echoHistory) {
            if (entry.normalized.isNotEmpty()) {
                out.add(EchoCandidate(entry.normalized, UnicodeCodePointUtils.toCodePoints(entry.normalized)))
                combined.append(entry.normalized)
            }
        }
        if (out.size >= 2) {
            val merged = combined.toString()
            out.add(EchoCandidate(merged, UnicodeCodePointUtils.toCodePoints(merged)))
        }
        return out
    }

    private fun drainCompletedClausesLocked(out: MutableList<String>) {
        while (true) {
            var idx = -1
            for (i in 0 until pendingBuffer.length) {
                if (pendingBuffer[i] in CLAUSE_BOUNDARIES) {
                    idx = i
                    break
                }
            }
            if (idx < 0) break
            val clause = pendingBuffer.substring(0, idx + 1).trim()
            pendingBuffer.delete(0, idx + 1)
            if (clause.isNotEmpty()) out.add(clause)
        }
    }

    private fun isImmuneStopPhrase(text: String): Boolean =
        SpeechBargeIn.isStop(text, partial = false) ||
            SpeechBargeIn.isStop(text, partial = true) ||
            SpeechBargeIn.isTtsOnlyStop(text, partial = false) ||
            SpeechBargeIn.isTtsOnlyStop(text, partial = true)

    private data class NormalizedWithOffsets(
        val normalized: String,
        val rawEndIndices: IntArray,
    )

    private fun normalizeForEcho(text: String): String =
        normalizeWithRawEndIndices(text).normalized

    private fun normalizeWithRawEndIndices(raw: String): NormalizedWithOffsets {
        if (raw.isEmpty()) return NormalizedWithOffsets("", IntArray(0))
        val sb = StringBuilder(raw.length)
        val endOffsets = ArrayList<Int>(raw.length)
        var i = 0
        while (i < raw.length) {
            val cp = raw.codePointAt(i)
            val charCount = Character.charCount(cp)
            val nextIdx = i + charCount
            if (UnicodeCodePointUtils.isInvisibleChar(cp) || UnicodeCodePointUtils.isWhitespaceOrPunctuation(cp)) {
                i = nextIdx
                continue
            }
            if (cp <= 0xFFFF && isChineseNumeral(cp.toChar())) {
                var j = nextIdx
                while (j < raw.length) {
                    val ncp = raw.codePointAt(j)
                    if (ncp <= 0xFFFF && isChineseNumeral(ncp.toChar())) {
                        j += Character.charCount(ncp)
                    } else {
                        break
                    }
                }
                val run = raw.substring(i, j)
                val nextChar = if (j < raw.length) raw[j] else '\u0000'
                val isLexicalCompound =
                    run == "万一" ||
                        (run == "千万" && (nextChar == '别' || nextChar == '不' || nextChar == '要' || nextChar == '记' || nextChar == '没')) ||
                        (run == "一" && (nextChar == '下' || nextChar == '起')) ||
                        (run == "十" && nextChar == '分')
                if (isLexicalCompound) {
                    var k = i
                    while (k < j) {
                        val lcp = raw.codePointAt(k)
                        val lNext = k + Character.charCount(lcp)
                        sb.appendCodePoint(Character.toLowerCase(lcp))
                        endOffsets.add(lNext)
                        k = lNext
                    }
                } else {
                    val digits = convertChineseNumeralRun(run)
                    for (k in digits.indices) {
                        sb.append(digits[k])
                        endOffsets.add(j)
                    }
                }
                i = j
                continue
            }
            val lower = Character.toLowerCase(cp)
            sb.appendCodePoint(lower)
            endOffsets.add(nextIdx)
            i = nextIdx
        }
        return NormalizedWithOffsets(sb.toString(), endOffsets.toIntArray())
    }

    companion object {
        private val CLAUSE_BOUNDARIES = setOf('。', '！', '？', '；', '\n', '.', '!', '?')
        private val NATURAL_SPLIT_PUNCT = setOf('。', '！', '？', '；', '\n', '!', '?')
        private const val LONG_CLAUSE_CODE_POINT_LIMIT = 36
        private const val MIN_WATCHDOG_MS = 8_000L
        private const val PER_CHAR_WATCHDOG_MS = 450L
        internal const val ECHO_WINDOW_NANOS = 2_500_000_000L
        private const val ECHO_SIMILARITY_THRESHOLD = 0.75
        private const val MAX_ECHO_HISTORY_ENTRIES = 16
        private const val MAX_SLIDING_CANDIDATE_CPS = 256

        internal fun computeUtteranceTimeoutMs(text: String): Long =
            maxOf(MIN_WATCHDOG_MS, text.length * PER_CHAR_WATCHDOG_MS)

        internal fun splitIntoClauses(text: String): List<String> {
            val trimmed = text.trim()
            if (trimmed.isEmpty()) return emptyList()
            val primary = mutableListOf<String>()
            val buf = StringBuilder()
            for (i in trimmed.indices) {
                val ch = trimmed[i]
                if (ch == '\n') {
                    val seg = buf.toString().trim()
                    if (seg.isNotEmpty()) primary.add(seg)
                    buf.setLength(0)
                    continue
                }
                buf.append(ch)
                val isAsciiSentenceDot = ch == '.' && (i == trimmed.lastIndex || trimmed[i + 1].isWhitespace())
                if (ch in NATURAL_SPLIT_PUNCT || isAsciiSentenceDot) {
                    val seg = buf.toString().trim()
                    if (seg.isNotEmpty()) primary.add(seg)
                    buf.setLength(0)
                }
            }
            val tail = buf.toString().trim()
            if (tail.isNotEmpty()) primary.add(tail)

            val result = mutableListOf<String>()
            for (segment in primary) {
                if (UnicodeCodePointUtils.codePointCount(segment) <= LONG_CLAUSE_CODE_POINT_LIMIT) {
                    result.add(segment)
                } else {
                    result.addAll(splitLongSegmentByComma(segment))
                }
            }
            return result
        }

        private fun splitLongSegmentByComma(segment: String): List<String> {
            val pieces = mutableListOf<String>()
            val buf = StringBuilder()
            for (i in segment.indices) {
                val ch = segment[i]
                buf.append(ch)
                val isAsciiComma = ch == ',' && (i == segment.lastIndex || !segment[i + 1].isDigit())
                if (ch == '，' || isAsciiComma) {
                    val part = buf.toString().trim()
                    if (part.isNotEmpty()) pieces.add(part)
                    buf.setLength(0)
                }
            }
            val rest = buf.toString().trim()
            if (rest.isNotEmpty()) pieces.add(rest)
            if (pieces.size <= 1) return listOf(segment)

            val merged = mutableListOf<String>()
            val acc = StringBuilder()
            var accCps = 0
            for (piece in pieces) {
                val pCps = UnicodeCodePointUtils.codePointCount(piece)
                if (acc.isNotEmpty() && accCps + pCps > LONG_CLAUSE_CODE_POINT_LIMIT) {
                    merged.add(acc.toString())
                    acc.setLength(0)
                    accCps = 0
                }
                acc.append(piece)
                accCps += pCps
            }
            if (acc.isNotEmpty()) merged.add(acc.toString())
            return merged
        }

        private val SHORT_ACTION_PREFIXES = listOf(
            "打开", "关闭", "关掉", "切到", "切换到", "回到", "返回", "搜索", "播放",
            "暂停", "继续", "点击", "点开", "发送", "删除", "删掉", "清空", "截图",
            "滑动", "下滑", "上滑", "搜", "点",
        )

        private fun isShortCommandEchoProtected(normStr: String, normCpCount: Int): Boolean =
            normCpCount in 2..5 && SHORT_ACTION_PREFIXES.any { normStr.startsWith(it) }

        private fun isChineseNumeral(ch: Char): Boolean = when (ch) {
            '零', '〇', '一', '二', '两', '三', '四', '五', '六', '七', '八', '九', '十', '百', '千', '万', '亿' -> true
            else -> false
        }

        private fun chineseDigitValue(ch: Char): Int = when (ch) {
            '零', '〇' -> 0
            '一' -> 1
            '二', '两' -> 2
            '三' -> 3
            '四' -> 4
            '五' -> 5
            '六' -> 6
            '七' -> 7
            '八' -> 8
            '九' -> 9
            else -> -1
        }

        internal fun convertChineseNumeralRun(run: String): String {
            if (run.isEmpty()) return run
            if (run == "万一" || run == "千万" || run == "一下" || run == "一起" || run == "十分") return run
            val hasUnit = run.any { it == '十' || it == '百' || it == '千' || it == '万' || it == '亿' }
            if (!hasUnit || run.length > 18) {
                val sb = StringBuilder(run.length)
                for (ch in run) {
                    val d = chineseDigitValue(ch)
                    if (d >= 0) sb.append(d) else sb.append(ch)
                }
                return sb.toString()
            }
            var total = 0L
            var section = 0L
            var digit = -1L
            var lastUnit = 0L
            var sawZeroAfterUnit = false
            for (ch in run) {
                val d = chineseDigitValue(ch)
                if (d >= 0) {
                    if (d == 0) {
                        sawZeroAfterUnit = true
                        digit = -1L
                    } else {
                        digit = d.toLong()
                    }
                } else {
                    sawZeroAfterUnit = false
                    when (ch) {
                        '十' -> {
                            section += (if (digit < 0L) 1L else digit) * 10L
                            digit = -1L
                            lastUnit = 10L
                        }
                        '百' -> {
                            section += (if (digit < 0L) 1L else digit) * 100L
                            digit = -1L
                            lastUnit = 100L
                        }
                        '千' -> {
                            section += (if (digit < 0L) 1L else digit) * 1_000L
                            digit = -1L
                            lastUnit = 1_000L
                        }
                        '万' -> {
                            if (digit >= 0L) section += digit
                            if (section == 0L) section = 1L
                            total += section * 10_000L
                            section = 0L
                            digit = -1L
                            lastUnit = 10_000L
                        }
                        '亿' -> {
                            if (digit >= 0L) section += digit
                            if (total > 0L) {
                                total = (total + section) * 100_000_000L
                            } else {
                                if (section == 0L) section = 1L
                                total = section * 100_000_000L
                            }
                            section = 0L
                            digit = -1L
                            lastUnit = 100_000_000L
                        }
                    }
                }
            }
            if (digit >= 0L) {
                // Spoken shorthand: "两万五" -> 25000, "三千五" -> 3500, "两百五" -> 250, "一千二" -> 1200.
                if (!sawZeroAfterUnit && lastUnit >= 100L) {
                    total += section + digit * (lastUnit / 10L)
                } else {
                    total += section + digit
                }
            } else {
                total += section
            }
            return total.toString()
        }

        private fun matchesSlidingWindowLcs(query: IntArray, candidate: IntArray, requiredMatches: Int): Boolean {
            if (query.isEmpty() || candidate.isEmpty() || candidate.size < requiredMatches) return false
            val q = query
            val qLen = q.size
            val limitCand = if (candidate.size > MAX_SLIDING_CANDIDATE_CPS) candidate.copyOfRange(candidate.size - MAX_SLIDING_CANDIDATE_CPS, candidate.size) else candidate
            val windowSize = minOf(limitCand.size, qLen + 1)
            val prev = IntArray(qLen + 1)
            val curr = IntArray(qLen + 1)
            val maxStart = (limitCand.size - windowSize).coerceAtLeast(0)
            for (start in 0..maxStart) {
                val end = start + windowSize
                prev.fill(0)
                for (ci in start until end) {
                    val ccp = limitCand[ci]
                    curr[0] = 0
                    var rowMax = 0
                    for (qi in 0 until qLen) {
                        val v = if (q[qi] == ccp) {
                            prev[qi] + 1
                        } else {
                            maxOf(prev[qi + 1], curr[qi])
                        }
                        curr[qi + 1] = v
                        if (v > rowMax) rowMax = v
                    }
                    if (rowMax >= requiredMatches) return true
                    System.arraycopy(curr, 0, prev, 0, qLen + 1)
                }
            }
            return false
        }
    }
}
