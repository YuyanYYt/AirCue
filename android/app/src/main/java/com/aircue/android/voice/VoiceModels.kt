package com.aircue.android.voice

import java.util.Locale

/**
 * Single finalized or partial utterance segment from a streaming ASR provider
 * (e.g. Volcano SeedASR `utterances[]`).
 */
data class SpeechPart(
    val text: String,
    val startMs: Int,
    val endMs: Int,
    val final: Boolean,
)

/**
 * Normalized ASR event emitted by any [StreamingAsrClient] implementation.
 *
 * [sentenceIdIsTimestamp] distinguishes providers that fall back to an estimated `begin_time`
 * instead of a stable monotonic `sentence_id`. Only estimated timestamps may tolerate ±350ms drift.
 */
data class SpeechPacket(
    val text: String,
    val parts: List<SpeechPart> = emptyList(),
    val last: Boolean = false,
    val sentenceId: Long? = null,
    val sentenceEnded: Boolean = false,
    val sentenceIdIsTimestamp: Boolean = false,
    val speechActivity: Boolean? = null,
    val settled: Boolean = false,
)

/**
 * Events delivered from `com.aircue.android.voice` to `com.aircue.android.engine`.
 *
 * Note: For [PartialStop], `TranscriptCursor.commitLivePartial(token)` and the synchronous
 * emergency-stop hook have ALREADY executed under the cursor's serial lock before this event
 * is emitted, eliminating async partial-vs-final double-trigger races.
 */
sealed interface VoiceEvent {
    data class PartialStop(
        val stopPhrase: String,
        val token: Long,
        val timestampNanos: Long,
    ) : VoiceEvent

    data class LivePartial(
        val tail: String,
        val token: Long,
        val timestampNanos: Long,
    ) : VoiceEvent

    data class FinalClause(
        val text: String,
        val continuation: Boolean,
        val onsetNanos: Long,
        val endNanos: Long,
    ) : VoiceEvent

    data class SpeechActivity(
        val active: Boolean,
        val onsetNanos: Long,
    ) : VoiceEvent

    data class SilencePrefetch(
        val timestampNanos: Long,
    ) : VoiceEvent

    data class ConnectionError(
        val recoverable: Boolean,
        val code: Int,
        val message: String,
    ) : VoiceEvent

    data class MicPreempted(
        val attempt: Int,
        val exhausted: Boolean,
        val message: String,
    ) : VoiceEvent
}

/**
 * Tiered Android audio route / echo mitigation strategy (RFC-v2 §4.3).
 *
 * Default baseline is [MediaRecorder.AudioSource.VOICE_RECOGNITION] + [AudioManager.MODE_NORMAL]
 * to avoid `MODE_IN_COMMUNICATION` side effects (call volume curve, earpiece routing, A2DP→SCO
 * 500ms–2s blackout, and OEM-broken hardware AEC).
 */
enum class AudioRouteMode(val label: String, val suppressesMicDuringTts: Boolean, val tailCooldownMs: Long) {
    P0_DIRECT_PASSTHROUGH("P0 直通（耳机/LE Audio/纯文字）", suppressesMicDuringTts = false, tailCooldownMs = 0L),
    P1_A2DP_BUILTIN_MIC_GATE("P1 A2DP 播放 + 机身麦（EchoGate 240ms）", suppressesMicDuringTts = true, tailCooldownMs = 240L),
    P2_SPEAKER_ECHO_GATE("P2 外放半双工（EchoGate 240ms）", suppressesMicDuringTts = true, tailCooldownMs = 240L),
    P3_SOFTWARE_AEC3("P3 软件 WebRTC AEC3（V2 预留）", suppressesMicDuringTts = false, tailCooldownMs = 80L),
    P4_HARDWARE_AEC_EXPERIMENTAL("P4 硬件 AEC（白名单实验）", suppressesMicDuringTts = false, tailCooldownMs = 120L),
}

/**
 * Microphone intake suppression classification.
 *
 * `HARD_MUTE_*` stops audio transmission, clears pre-roll, closes active speech state, and closes
 * the ASR socket cleanly (zero billed silence frames, zero room-audio leak).
 * `SOFT_MUTE_*` injects brief all-zero keepalive frames so streaming sockets stay warm.
 */
enum class SuppressionReason {
    NONE,
    HARD_MUTE_LOCKSCREEN,
    HARD_MUTE_SECURE_WINDOW,
    HARD_MUTE_PASSWORD_FIELD,
    HARD_MUTE_SENSITIVE_APP,
    SOFT_MUTE_TYPING,
    SOFT_MUTE_ECHO_GATE;

    val isHardMute: Boolean
        get() = when (this) {
            HARD_MUTE_LOCKSCREEN,
            HARD_MUTE_SECURE_WINDOW,
            HARD_MUTE_PASSWORD_FIELD,
            HARD_MUTE_SENSITIVE_APP,
            -> true
            NONE, SOFT_MUTE_TYPING, SOFT_MUTE_ECHO_GATE -> false
        }

    val isSoftMute: Boolean
        get() = this == SOFT_MUTE_TYPING || this == SOFT_MUTE_ECHO_GATE
}

/**
 * Injectable policy source replacing macOS `CGEventSource` / `DistributedNotificationCenter`.
 */
fun interface SuppressionSource {
    fun evaluate(speechActive: Boolean): SuppressionReason
}

/**
 * Four-state steering classification returned by [SpeechSteering.classify].
 */
sealed interface SpeechDecision {
    data object Stop : SpeechDecision
    data object Duplicate : SpeechDecision
    data object Queue : SpeechDecision
    data class Steer(val goal: String) : SpeechDecision
}

/**
 * DAG-clean value object supplied by `engine/` so `voice/` never depends on `engine/` or `model/`.
 */
data class SteeringContext(
    val activeGoal: String? = null,
    val queuedGoal: String? = null,
    val activeAppIsLaunchOnly: Boolean = false,
    val matchesActiveApp: Boolean = false,
    val targetsDifferentApp: Boolean = false,
    val activeGoalIsSearchOrOpen: Boolean = false,
    val nextGoalIsSearchInActiveBrowser: Boolean = false,
    val activeAndNextShareBrowserSite: Boolean = false,
    val lastTurnGoal: String? = null,
    val lastTurnCompleted: Boolean = false,
    val lastTurnAgeMs: Long = Long.MAX_VALUE,
    val dictationProtected: Boolean = false,
    val hasRecentContext: Boolean = false,
    val isCloseCommand: Boolean = false,
    val isScrollOrMediaCommand: Boolean = false,
    val isExplicitLaunch: Boolean = false,
)

/**
 * Monotonic nanosecond clock abstraction (`SystemClock.elapsedRealtimeNanos()` in production,
 * controllable fake clock in JVM unit tests).
 */
fun interface VoiceNanoClock {
    fun nowNanos(): Long
}

/**
 * Lightweight text-sanitization hooks allowing `voice/` to bind to `com.aircue.android.safety`
 * without duplicating security rules.
 */
interface VoiceTextSanitizer {
    fun stripInvisibleChars(text: String): String
    fun redactSensitive(text: String): String
}

/**
 * Default sanitizer delegating directly to `com.aircue.android.safety.TextSecurity`
 * so invisible-char stripping, dual-pass NFKC, `Character.FORMAT`, and secret redaction
 * stay 100% consistent with the safety kernel (zero duplication).
 */
object DefaultVoiceTextSanitizer : VoiceTextSanitizer {
    override fun stripInvisibleChars(text: String): String =
        com.aircue.android.safety.TextSecurity.stripInvisibleChars(text)

    override fun redactSensitive(text: String): String =
        com.aircue.android.safety.TextSecurity.redactSensitive(text)
}

/**
 * Telemetry sink interface allowing `voice/` to report T0/T1/T2/T3 timings without hard coupling.
 */
interface VoiceTelemetrySink {
    fun recordDurationNanos(stageName: String, durationNanos: Long, detail: String = "") {}
    fun recordEvent(stageName: String, detail: String = "") {}
    fun recordError(stageName: String, code: Int, message: String) {}
}

object NoOpVoiceTelemetrySink : VoiceTelemetrySink

/**
 * Unified RFC-v2 audio and streaming ASR constants.
 */
data class VoiceConfig(
    val sampleRateHz: Int = 16_000,
    val channels: Int = 1,
    val bytesPerSample: Int = 2,
    val captureFrameMs: Int = 32,              // 512 samples / 1024B (Silero v5 aligned)
    val wsChunkMs: Int = 40,                   // 640 samples / 1280B
    val preRollFrames: Int = 12,               // 12 * 32ms = 384ms (12,288B)
    val maxBackpressureChunks: Int = 64,       // 64 * 40ms = 2.56s
    val zeroFrameHijackThreshold: Int = 120,   // ~3.84s @ 32ms
    val zeroFrameReopenBackoffMs: List<Long> = listOf(500L, 1_500L, 4_000L),
    val maxZeroFrameReopens: Int = 3,
    val echoTailCooldownMs: Long = 240L,
    val highReverbTailCooldownMs: Long = 320L,
    val maxSentenceSilenceMs: Int = 320,
    val realtimePrefixPaddingMs: Int = 140,
    val realtimeSilenceDurationMs: Int = 240,
    val reconnectBackoffMs: List<Long> = listOf(400L, 900L, 1_800L),
    val maxReconnectAttempts: Int = 3,
    val bailianSilentRotateMs: Long = 1_200_000L,  // 20 min
    val arkSilentRotateMs: Long = 130_000L,        // 130s
    val systemSilentRotateMs: Long = 47_000L,
    val finishTimeoutMs: Long = 2_000L,
    val speechRecognizerRestartDebounceMs: Long = 300L,
    val speechRecognizerSettleMs: Long = 900L,
    val maxWsMessageBytes: Int = 1_048_576,        // 1MB
    val maxArkGunzipBytes: Int = 2_097_152,        // 2MB
    val enableHardwareAecExperimental: Boolean = false,
) {
    init {
        require(sampleRateHz > 0) { "sampleRateHz must be positive" }
        require(captureFrameMs > 0) { "captureFrameMs must be positive" }
        require(wsChunkMs > 0) { "wsChunkMs must be positive" }
        require(preRollFrames > 0) { "preRollFrames must be positive" }
        require(maxBackpressureChunks > 0) { "maxBackpressureChunks must be positive" }
        require(zeroFrameHijackThreshold > 0) { "zeroFrameHijackThreshold must be positive" }
    }

    val captureFrameSamples: Int get() = (sampleRateHz * captureFrameMs) / 1000
    val captureFrameBytes: Int get() = captureFrameSamples * channels * bytesPerSample
    val wsChunkSamples: Int get() = (sampleRateHz * wsChunkMs) / 1000
    val wsChunkBytes: Int get() = wsChunkSamples * channels * bytesPerSample
    val preRollBytes: Int get() = captureFrameBytes * preRollFrames
    val minAudioRecordBufferBytes: Int get() = maxOf(captureFrameBytes * 4, 6_400)
}

/**
 * UTF-16 surrogate-pair-safe Unicode code-point helpers used across `TranscriptCursor`,
 * `SpeechSteering`, and `SpeechBargeIn`.
 */
object UnicodeCodePointUtils {
    private val defaultEdgePunct: Set<Int> = setOf(
        '，'.code, ','.code, '。'.code, '.'.code, '!'.code, '?'.code,
        '！'.code, '？'.code, '；'.code, ';'.code, ' '.code, '\t'.code, '\n'.code, '\r'.code,
    )

    private val clauseSeparators: Set<Int> = setOf(
        '，'.code, ','.code, '。'.code, '！'.code, '？'.code, '!'.code, '?'.code, '；'.code, ';'.code,
    )

    private val closingQuotes: Set<Int> = setOf(
        '》'.code, '”'.code, '」'.code, '』'.code, '’'.code,
    )

    fun isInvisibleChar(cp: Int): Boolean =
        cp == 0x00AD ||
            cp == 0x034F ||
            cp == 0x061C ||
            cp in 0x115F..0x1160 ||
            cp in 0x17B4..0x17B5 ||
            cp in 0x180B..0x180F ||
            cp in 0x200B..0x200F ||
            cp in 0x202A..0x202E ||
            cp in 0x2060..0x206F ||
            cp == 0x3164 ||
            cp in 0xFE00..0xFE0F ||
            cp == 0xFEFF ||
            cp == 0xFFA0 ||
            cp in 0xE0100..0xE01EF

    fun isWhitespaceOrPunctuation(cp: Int): Boolean {
        if (Character.isWhitespace(cp)) return true
        return when (Character.getType(cp).toByte()) {
            Character.SPACE_SEPARATOR,
            Character.LINE_SEPARATOR,
            Character.PARAGRAPH_SEPARATOR,
            Character.CONNECTOR_PUNCTUATION,
            Character.DASH_PUNCTUATION,
            Character.START_PUNCTUATION,
            Character.END_PUNCTUATION,
            Character.INITIAL_QUOTE_PUNCTUATION,
            Character.FINAL_QUOTE_PUNCTUATION,
            Character.OTHER_PUNCTUATION,
            -> true
            else -> false
        }
    }

    fun isClauseSeparator(cp: Int): Boolean = cp in clauseSeparators
    fun isClosingQuote(cp: Int): Boolean = cp in closingQuotes
    fun isDigit(cp: Int): Boolean = Character.isDigit(cp)
    fun isAscii(cp: Int): Boolean = cp in 0..0x7F

    fun toCodePoints(text: String): IntArray {
        val count = text.codePointCount(0, text.length)
        val out = IntArray(count)
        var i = 0
        var outIdx = 0
        while (i < text.length) {
            val cp = Character.codePointAt(text, i)
            out[outIdx++] = cp
            i += Character.charCount(cp)
        }
        return out
    }

    fun fromCodePoints(cps: IntArray, start: Int = 0, end: Int = cps.size): String {
        if (start >= end) return ""
        val sb = StringBuilder(end - start)
        for (i in start until end) {
            sb.appendCodePoint(cps[i])
        }
        return sb.toString()
    }

    fun codePointCount(text: String): Int = text.codePointCount(0, text.length)

    fun takeLastCodePoints(text: String, maxCount: Int): String {
        if (maxCount <= 0 || text.isEmpty()) return ""
        val total = text.codePointCount(0, text.length)
        if (total <= maxCount) return text
        val startOffset = text.offsetByCodePoints(0, total - maxCount)
        return text.substring(startOffset)
    }

    fun takeCodePoints(text: String, maxCount: Int): String {
        if (maxCount <= 0 || text.isEmpty()) return ""
        val total = text.codePointCount(0, text.length)
        if (total <= maxCount) return text
        val endOffset = text.offsetByCodePoints(0, maxCount)
        return text.substring(0, endOffset)
    }

    fun trimEdges(text: String, edgeCodePoints: Set<Int> = defaultEdgePunct): String {
        if (text.isEmpty()) return ""
        val cps = toCodePoints(text)
        var start = 0
        var end = cps.size
        while (start < end && (cps[start] in edgeCodePoints || Character.isWhitespace(cps[start]))) start++
        while (end > start && (cps[end - 1] in edgeCodePoints || Character.isWhitespace(cps[end - 1]))) end--
        return fromCodePoints(cps, start, end)
    }

    /**
     * Produces normalized code points 1-to-1 with non-whitespace/non-punctuation/non-invisible
     * code points in [text], guaranteeing exact alignment with [sliceAfterNormalizedCount].
     */
    fun normalizedCodePoints(
        text: String,
        stripInvisible: (String) -> String = DefaultVoiceTextSanitizer::stripInvisibleChars,
    ): IntArray {
        val cleaned = stripInvisible(text)
        if (cleaned.isEmpty()) return IntArray(0)
        val cps = toCodePoints(cleaned)
        val out = IntArray(cps.size)
        var n = 0
        for (cp in cps) {
            if (!isInvisibleChar(cp) && !isWhitespaceOrPunctuation(cp)) {
                out[n++] = Character.toLowerCase(cp)
            }
        }
        return if (n == out.size) out else out.copyOf(n)
    }

    fun normalized(
        text: String,
        stripInvisible: (String) -> String = DefaultVoiceTextSanitizer::stripInvisibleChars,
    ): String {
        val cps = normalizedCodePoints(text, stripInvisible)
        return fromCodePoints(cps)
    }

    /**
     * Advances past [normCount] non-whitespace, non-punctuation, non-invisible code points
     * in [full], skips trailing closing quotes belonging to that clause, and trims edge separators.
     */
    fun sliceAfterNormalizedCount(
        full: String,
        normCount: Int,
        stripInvisible: (String) -> String = DefaultVoiceTextSanitizer::stripInvisibleChars,
    ): String {
        val cleaned = stripInvisible(full)
        val cps = toCodePoints(cleaned)
        var need = normCount
        var i = 0
        while (need > 0 && i < cps.size) {
            val cp = cps[i]
            if (!isInvisibleChar(cp) && !isWhitespaceOrPunctuation(cp)) {
                need--
            }
            i++
        }
        while (i < cps.size && isClosingQuote(cps[i])) {
            i++
        }
        return trimEdges(fromCodePoints(cps, i, cps.size))
    }

    fun startsWithCodePoints(haystack: IntArray, prefix: IntArray): Boolean {
        if (prefix.size > haystack.size) return false
        for (i in prefix.indices) {
            if (haystack[i] != prefix[i]) return false
        }
        return true
    }

    fun sliceEquals(haystack: IntArray, start: Int, needle: IntArray, needleStart: Int, length: Int): Boolean {
        if (start < 0 || needleStart < 0 || length < 0) return false
        if (start + length > haystack.size || needleStart + length > needle.size) return false
        for (i in 0 until length) {
            if (haystack[start + i] != needle[needleStart + i]) return false
        }
        return true
    }

    fun stripLeadingAndTrailingWhitespace(text: String): String = text.trim { it.isWhitespace() }

    fun lowercaseRoot(text: String): String = text.lowercase(Locale.ROOT)
}
