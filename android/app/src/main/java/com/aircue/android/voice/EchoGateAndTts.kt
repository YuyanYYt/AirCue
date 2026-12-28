package com.aircue.android.voice

import android.content.Context
import android.media.AudioAttributes
import android.os.Bundle
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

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
    private var speaking = false
    private var cooldownUntilNanos = 0L
    private var hasCooldown = false

    val isSpeaking: Boolean
        get() = synchronized(lock) { speaking }

    fun setSpeaking(active: Boolean) {
        val now = clock.nowNanos()
        synchronized(lock) {
            if (active) {
                speaking = true
                hasCooldown = false
                cooldownUntilNanos = 0L
            } else {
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
    private val consecutiveLeakFrames: Int = 6,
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

/**
 * Single Android `TextToSpeech` instance (fixing macOS `Voice.swift`'s duplicate speaker/speechOutput).
 */
class AndroidTtsEngine(context: Context) : TtsEngine {
    private val appContext = context.applicationContext
    private val ready = AtomicBoolean(false)
    private val initFailed = AtomicBoolean(false)
    private val shutdownRequested = AtomicBoolean(false)
    private val pendingLock = Any()
    private val pendingQueue = ArrayDeque<PendingSpeak>()
    @Volatile private var listener: TtsEngine.Listener? = null
    private var tts: TextToSpeech? = null

    private data class PendingSpeak(
        val utteranceId: String,
        val text: String,
        val flushQueue: Boolean,
        val volume: Float,
    )

    init {
        try {
            tts = TextToSpeech(appContext) { status ->
                if (shutdownRequested.get()) {
                    failPendingOutsideLock()
                    runCatching { tts?.shutdown() }
                    tts = null
                    return@TextToSpeech
                }
                if (status != TextToSpeech.SUCCESS) {
                    initFailed.set(true)
                    failPendingOutsideLock()
                    return@TextToSpeech
                }
                val engine = tts ?: run {
                    initFailed.set(true)
                    failPendingOutsideLock()
                    return@TextToSpeech
                }
                val configured = runCatching {
                    engine.language = Locale.SIMPLIFIED_CHINESE
                    engine.setSpeechRate(1.0f)
                    engine.setAudioAttributes(
                        AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_ASSISTANCE_ACCESSIBILITY)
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

                        @Deprecated("Deprecated in Android API")
                        override fun onError(utteranceId: String?) {
                            utteranceId?.let { listener?.onError(it) }
                        }

                        override fun onError(utteranceId: String?, errorCode: Int) {
                            utteranceId?.let { listener?.onError(it) }
                        }
                    })
                }.isSuccess
                if (!configured) {
                    initFailed.set(true)
                    failPendingOutsideLock()
                    return@TextToSpeech
                }
                ready.set(true)
                val queued = synchronized(pendingLock) {
                    val copy = pendingQueue.toList()
                    pendingQueue.clear()
                    copy
                }
                for (item in queued) {
                    if (!speak(item.utteranceId, item.text, item.flushQueue, item.volume)) {
                        listener?.onError(item.utteranceId)
                    }
                }
            }
        } catch (_: Throwable) {
            initFailed.set(true)
            tts = null
        }
    }

    private fun failPendingOutsideLock() {
        val dropped = synchronized(pendingLock) {
            val copy = pendingQueue.toList()
            pendingQueue.clear()
            copy
        }
        val l = listener
        for (item in dropped) {
            l?.onError(item.utteranceId)
        }
    }

    override fun setListener(listener: TtsEngine.Listener?) {
        this.listener = listener
    }

    override fun speak(utteranceId: String, text: String, flushQueue: Boolean, volume: Float): Boolean {
        if (shutdownRequested.get() || initFailed.get()) return false
        val engine = tts ?: return false
        if (!ready.get()) {
            val dropped = synchronized(pendingLock) {
                if (ready.get() || initFailed.get() || shutdownRequested.get()) {
                    null
                } else {
                    val old = if (flushQueue && pendingQueue.isNotEmpty()) {
                        pendingQueue.toList().also { pendingQueue.clear() }
                    } else {
                        emptyList()
                    }
                    pendingQueue.addLast(PendingSpeak(utteranceId, text, flushQueue, volume))
                    old
                }
            }
            if (dropped != null) {
                val l = listener
                for (item in dropped) l?.onError(item.utteranceId)
                return true
            }
            if (initFailed.get() || shutdownRequested.get()) return false
        }
        val params = Bundle().apply {
            putFloat(TextToSpeech.Engine.KEY_PARAM_VOLUME, volume.coerceIn(0.0f, 1.0f))
        }
        val mode = if (flushQueue) TextToSpeech.QUEUE_FLUSH else TextToSpeech.QUEUE_ADD
        val code = runCatching { engine.speak(text, mode, params, utteranceId) }.getOrDefault(TextToSpeech.ERROR)
        return code == TextToSpeech.SUCCESS
    }

    override fun stop() {
        failPendingOutsideLock()
        runCatching { tts?.stop() }
    }

    override fun shutdown() {
        shutdownRequested.set(true)
        ready.set(false)
        failPendingOutsideLock()
        runCatching {
            tts?.stop()
            tts?.shutdown()
        }
        tts = null
    }
}

/**
 * Coordinates clause-buffered streaming TTS playback, sensitive-content redaction,
 * [EchoGate] microphone gating, and immediate barge-in duck/stop.
 */
class EchoAwareTtsManager(
    private val engine: TtsEngine,
    val echoGate: EchoGate,
    private val sanitizer: VoiceTextSanitizer = DefaultVoiceTextSanitizer,
    private val onSpeakingChanged: ((Boolean) -> Unit)? = null,
) {
    private val lock = Any()
    private val pendingBuffer = StringBuilder()
    private val activeUtterances = LinkedHashSet<String>()
    private val seq = AtomicLong(0L)
    @Volatile private var currentVolume = 1.0f
    @Volatile private var speaking = false
    @Volatile private var muted = false
    @Volatile private var routeMode: AudioRouteMode = AudioRouteMode.P2_SPEAKER_ECHO_GATE

    val isSpeaking: Boolean get() = speaking
    val isMuted: Boolean get() = muted

    fun setMuted(muted: Boolean) {
        this.muted = muted
        if (muted) {
            stopSpeaking()
        }
    }

    init {
        engine.setListener(object : TtsEngine.Listener {
            override fun onStart(utteranceId: String) {
                val changed: Boolean
                synchronized(lock) {
                    if (utteranceId !in activeUtterances) return
                    changed = setSpeakingLocked(true)
                }
                if (changed) onSpeakingChanged?.invoke(true)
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
        synchronized(lock) {
            pendingBuffer.append(delta)
            drainCompletedClausesLocked(clauses)
        }
        for (clause in clauses) {
            speak(clause, flushQueue = false)
        }
    }

    fun flush() {
        if (muted) {
            synchronized(lock) { pendingBuffer.clear() }
            return
        }
        val remainder = synchronized(lock) {
            val s = pendingBuffer.toString().trim()
            pendingBuffer.clear()
            s
        }
        if (remainder.isNotEmpty()) {
            speak(remainder, flushQueue = false)
        }
    }

    fun speak(text: String, flushQueue: Boolean = false) {
        if (muted) return
        val clean = sanitizer.redactSensitive(text).trim()
        if (clean.isEmpty() || clean == "［已隐藏］" || clean == "[REDACTED]") return
        val id = "aircue_tts_${seq.incrementAndGet()}"
        val changed = synchronized(lock) {
            if (muted) return
            if (flushQueue) {
                activeUtterances.clear()
            }
            activeUtterances.add(id)
            setSpeakingLocked(true)
        }
        if (changed) onSpeakingChanged?.invoke(true)

        val accepted = engine.speak(id, clean, flushQueue, currentVolume)
        if (!accepted) {
            handleRejected(id)
        } else if (muted) {
            stopSpeaking()
        }
    }

    /**
     * Reduces playback volume immediately on suspected user speech (barge-in soft duck).
     */
    fun duck(duckVolume: Float = 0.15f) {
        currentVolume = duckVolume.coerceIn(0.0f, 1.0f)
    }

    fun restoreVolume() {
        currentVolume = 1.0f
    }

    /**
     * Immediately cancels all queued and in-flight speech playback.
     */
    fun stopSpeaking() {
        val changed: Boolean
        synchronized(lock) {
            pendingBuffer.clear()
            activeUtterances.clear()
            changed = setSpeakingLocked(false)
        }
        currentVolume = 1.0f
        engine.stop()
        if (changed) onSpeakingChanged?.invoke(false)
    }

    fun shutdown() {
        stopSpeaking()
        echoGate.reset()
        engine.setListener(null)
        engine.shutdown()
    }

    private fun handleFinished(utteranceId: String) {
        val changed = synchronized(lock) {
            activeUtterances.remove(utteranceId)
            if (activeUtterances.isEmpty()) {
                setSpeakingLocked(false)
            } else {
                false
            }
        }
        if (changed) onSpeakingChanged?.invoke(false)
    }

    private fun handleRejected(utteranceId: String) {
        val changed = synchronized(lock) {
            activeUtterances.remove(utteranceId)
            if (activeUtterances.isEmpty() && speaking) {
                speaking = false
                // Engine rejected speak() before emitting any audio; do not impose echo tail cooldown.
                echoGate.reset()
                true
            } else {
                false
            }
        }
        if (changed) onSpeakingChanged?.invoke(false)
    }

    private fun setSpeakingLocked(active: Boolean): Boolean {
        if (speaking == active) return false
        speaking = active
        echoGate.setSpeaking(active)
        return true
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

    companion object {
        private val CLAUSE_BOUNDARIES = setOf('。', '！', '？', '；', '\n', '.', '!', '?')
    }
}
