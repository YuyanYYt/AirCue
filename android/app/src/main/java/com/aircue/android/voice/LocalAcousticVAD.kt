package com.aircue.android.voice

import kotlin.math.PI
import kotlin.math.sqrt

/**
 * Zero-allocation, pure-JVM adaptive acoustic VAD ported from AirCue `LocalAcousticVAD`.
 *
 * Applies a 1-pole DC blocker (~85Hz HPF) + 1-pole LPF (~3.4kHz) isolating the human voice band,
 * requires [Config.onsetConsecutiveFrames] (~96ms at 32ms/frame) above adaptive SNR floor to
 * reject single keystrokes/clicks, and preserves the **first candidate frame's** monotonic
 * timestamp (±32ms onset jitter) for zero-RTT `VoiceOnsetTimeline` alignment.
 */
class LocalAcousticVAD(private val config: Config = Config()) {
    sealed interface Event {
        data object None : Event
        data class SpeechStarted(val onsetNanos: Long) : Event
        data class SilencePrefetch(val timestampNanos: Long) : Event
        data class SpeechEnded(val timestampNanos: Long) : Event
    }

    data class Config(
        val onsetConsecutiveFrames: Int = 3,          // ~96ms @ 32ms/frame
        val snrLinearThreshold: Double = 2.82,        // +9 dB above rolling ambient floor
        val minVoiceRms: Double = 0.012,
        val minVoiceBandRatio: Double = 0.35,
        val silencePrefetchNanos: Long = 160_000_000L,
        val offsetSilenceNanos: Long = 300_000_000L,
        val noiseFloorEmaAlpha: Double = 0.06,
        val minNoiseFloor: Double = 0.0035,
        val maxNoiseFloor: Double = 0.09,
    ) {
        init {
            require(onsetConsecutiveFrames >= 1) { "onsetConsecutiveFrames must be >= 1" }
            require(snrLinearThreshold > 0.0) { "snrLinearThreshold must be positive" }
            require(noiseFloorEmaAlpha in 0.0..1.0) { "noiseFloorEmaAlpha must be in 0..1" }
        }
    }

    private val lock = Any()
    private var noiseFloor = 0.006
    private var prevSample = 0f
    private var lpState = 0f
    private var consecutiveVoiceFrames = 0
    private var speechActive = false
    private var silenceStartNanos = 0L
    private var hasSilenceStart = false
    private var prefetchFiredForUtterance = false
    private var onsetCandidateNanos = 0L
    private var hasOnsetCandidate = false

    val isSpeechActive: Boolean
        get() = synchronized(lock) { speechActive }

    fun reset() {
        synchronized(lock) {
            noiseFloor = 0.006
            prevSample = 0f
            lpState = 0f
            consecutiveVoiceFrames = 0
            speechActive = false
            silenceStartNanos = 0L
            hasSilenceStart = false
            prefetchFiredForUtterance = false
            onsetCandidateNanos = 0L
            hasOnsetCandidate = false
        }
    }

    /**
     * Processes a mono float frame in `[-1, 1]` on the capture thread with zero heap allocation.
     */
    fun process(samples: FloatArray, count: Int = samples.size, sampleRateHz: Double, uptimeNanos: Long): Event {
        if (count <= 0 || !sampleRateHz.isFinite() || sampleRateHz <= 0.0) return Event.None
        val n = minOf(count, samples.size)
        synchronized(lock) {
            val dt = 1.0 / sampleRateHz
            val rcLow = 1.0 / (2.0 * PI * 3400.0)
            val alphaLow = (dt / (rcLow + dt)).toFloat()

            var broadbandSq = 0.0
            var voiceBandSq = 0.0
            var prev = prevSample
            var lp = lpState
            val step = if (n > 2048) 2 else 1
            var sampled = 0
            var i = 0
            while (i < n) {
                val raw = samples[i]
                val x = if (raw.isFinite()) raw else 0f
                broadbandSq += x.toDouble() * x.toDouble()
                val hp = x - prev * 0.96f
                prev = x
                lp += alphaLow * (hp - lp)
                voiceBandSq += lp.toDouble() * lp.toDouble()
                sampled++
                i += step
            }
            prevSample = prev
            lpState = lp

            val denom = maxOf(sampled, 1).toDouble()
            val totalRms = sqrt(broadbandSq / denom)
            val voiceRms = sqrt(voiceBandSq / denom)
            val bandRatio = if (totalRms > 1e-6) minOf(1.0, voiceRms / totalRms) else 0.0
            return advanceLocked(voiceRms, bandRatio, uptimeNanos)
        }
    }

    /**
     * Convenience wrapper decoding little-endian PCM16 using a caller-owned [scratch] buffer
     * to keep the capture loop allocation-free.
     */
    fun processPcm16(
        pcm16: ByteArray,
        scratch: FloatArray,
        sampleRateHz: Double,
        uptimeNanos: Long,
        offset: Int = 0,
        length: Int = pcm16.size - offset,
    ): Event {
        val sampleCount = Pcm16Utils.decodeToFloats(pcm16, scratch, offset, length)
        return process(scratch, sampleCount, sampleRateHz, uptimeNanos)
    }

    /**
     * Deterministic JVM test entrypoint bypassing band-filter state.
     */
    fun processMetrics(voiceRms: Double, bandRatio: Double = 0.85, uptimeNanos: Long): Event {
        if (!voiceRms.isFinite() || !bandRatio.isFinite()) return Event.None
        return synchronized(lock) { advanceLocked(voiceRms, bandRatio, uptimeNanos) }
    }

    private fun advanceLocked(voiceRms: Double, bandRatio: Double, uptimeNanos: Long): Event {
        val threshold = maxOf(config.minVoiceRms, noiseFloor * config.snrLinearThreshold)
        val isVoiceLike = voiceRms >= threshold && bandRatio >= config.minVoiceBandRatio

        if (!speechActive) {
            if (isVoiceLike) {
                if (consecutiveVoiceFrames == 0) {
                    onsetCandidateNanos = uptimeNanos
                    hasOnsetCandidate = true
                }
                consecutiveVoiceFrames++
                if (consecutiveVoiceFrames >= config.onsetConsecutiveFrames) {
                    speechActive = true
                    silenceStartNanos = 0L
                    hasSilenceStart = false
                    prefetchFiredForUtterance = false
                    val startedAt = if (hasOnsetCandidate) onsetCandidateNanos else uptimeNanos
                    return Event.SpeechStarted(startedAt)
                }
            } else {
                consecutiveVoiceFrames = 0
                onsetCandidateNanos = 0L
                hasOnsetCandidate = false
                val clamped = voiceRms.coerceIn(config.minNoiseFloor, config.maxNoiseFloor)
                noiseFloor = noiseFloor * (1.0 - config.noiseFloorEmaAlpha) + clamped * config.noiseFloorEmaAlpha
            }
            return Event.None
        }

        val sustainThreshold = maxOf(
            config.minVoiceRms * 0.72,
            noiseFloor * (config.snrLinearThreshold * 0.70),
        )
        if (voiceRms >= sustainThreshold && bandRatio >= config.minVoiceBandRatio * 0.8) {
            silenceStartNanos = 0L
            hasSilenceStart = false
            return Event.None
        }

        if (!hasSilenceStart) {
            silenceStartNanos = uptimeNanos
            hasSilenceStart = true
            return Event.None
        }
        val silentFor = if (uptimeNanos >= silenceStartNanos) uptimeNanos - silenceStartNanos else 0L
        if (!prefetchFiredForUtterance && silentFor >= config.silencePrefetchNanos) {
            prefetchFiredForUtterance = true
            return Event.SilencePrefetch(uptimeNanos)
        }
        if (silentFor >= config.offsetSilenceNanos) {
            speechActive = false
            consecutiveVoiceFrames = 0
            silenceStartNanos = 0L
            hasSilenceStart = false
            prefetchFiredForUtterance = false
            onsetCandidateNanos = 0L
            hasOnsetCandidate = false
            return Event.SpeechEnded(uptimeNanos)
        }
        return Event.None
    }
}
