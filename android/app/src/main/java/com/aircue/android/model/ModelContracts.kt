package com.aircue.android.model

import com.aircue.android.safety.CoordinateMapper
import com.aircue.android.safety.CoordinateMode
import com.aircue.android.safety.PlatformFrame
import com.aircue.android.safety.RedCrossSpec

/**
 * Token usage and prompt-cache statistics parsed from OpenAI Chat Completions,
 * DeepSeek Chat Completions, and OpenAI Responses streams.
 *
 * [usageAvailable] MUST be `false` when the provider omitted usage stats so
 * telemetry never records a fabricated 0% cache-hit rate.
 */
data class TokenUsage(
    val promptTokens: Int = 0,
    val completionTokens: Int = 0,
    val totalTokens: Int = 0,
    val cachedPromptTokens: Int = 0,
    val cacheMissTokens: Int = 0,
    val usageAvailable: Boolean = false
) {
    val cacheHitRate: Double?
        get() = if (usageAvailable && promptTokens > 0) {
            (cachedPromptTokens.toDouble() / promptTokens.toDouble()).coerceIn(0.0, 1.0)
        } else {
            null
        }
}

enum class TurnRole { USER, ASSISTANT }

/**
 * Text-only committed turn for SharedKV-friendly multi-turn requests.
 * Deliberately carries NO image bytes or image URLs so server KV prefixes stay 100% cacheable.
 */
data class CommittedTextTurn(
    val role: TurnRole,
    val text: String
)

data class LabeledJpeg(
    val label: String,
    val jpegBytes: ByteArray
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is LabeledJpeg) return false
        return label == other.label && jpegBytes.contentEquals(other.jpegBytes)
    }

    override fun hashCode(): Int = 31 * label.hashCode() + jpegBytes.contentHashCode()
}

/**
 * Ephemeral tail turn carrying live/previous/recalled frames.
 * Never persisted into `committedTurns`.
 */
data class ProbeTurn(
    val text: String,
    val latestImageJpeg: ByteArray? = null,
    val previousImageJpeg: ByteArray? = null,
    val extraImages: List<LabeledJpeg> = emptyList(),
    val imageWidth: Int? = null,
    val imageHeight: Int? = null
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is ProbeTurn) return false
        if (text != other.text) return false
        if (imageWidth != other.imageWidth || imageHeight != other.imageHeight) return false
        if (latestImageJpeg == null != (other.latestImageJpeg == null)) return false
        if (latestImageJpeg != null && other.latestImageJpeg != null && !latestImageJpeg.contentEquals(other.latestImageJpeg)) return false
        if (previousImageJpeg == null != (other.previousImageJpeg == null)) return false
        if (previousImageJpeg != null && other.previousImageJpeg != null && !previousImageJpeg.contentEquals(other.previousImageJpeg)) return false
        return extraImages == other.extraImages
    }

    override fun hashCode(): Int {
        var r = text.hashCode()
        r = 31 * r + (latestImageJpeg?.contentHashCode() ?: 0)
        r = 31 * r + (previousImageJpeg?.contentHashCode() ?: 0)
        r = 31 * r + extraImages.hashCode()
        r = 31 * r + (imageWidth ?: 0)
        r = 31 * r + (imageHeight ?: 0)
        return r
    }
}

/**
 * Immutable-prefix request envelope sent to [OpenAiCompatibleClient].
 *
 * SharedKV invariants:
 * - [immutableSystemPrompt] and [immutableToolsJson] MUST NOT contain timestamps,
 *   frame IDs, random IDs, or dynamic `captureW x captureH`.
 * - Dynamic image dimensions (for [CoordinateMode.IMAGE_PIXELS]) go in [probeTurn.text] only.
 * - [committedTurns] is strictly append-only text-only history.
 */
data class ModelRequestEnvelope(
    val immutableSystemPrompt: String,
    val immutableToolsJson: String? = null,
    val committedTurns: List<CommittedTextTurn> = emptyList(),
    val probeTurn: ProbeTurn,
    val useTools: Boolean = true,
    val allowMicroBatch: Boolean = false,
    val isReflection: Boolean = false,
    val guideMode: Boolean = false,
    val siteEvidence: Boolean = false,
    val speakWhileExecuting: Boolean = false,
    val coordinateMode: CoordinateMode = CoordinateMode.NORMALIZED_1000,
    val maxOutputTokens: Int? = null,
    val requireStructuredJsonOutput: Boolean = false
)

data class EncodedFrame(
    val jpegBytes: ByteArray,
    val width: Int,
    val height: Int
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is EncodedFrame) return false
        return width == other.width && height == other.height && jpegBytes.contentEquals(other.jpegBytes)
    }

    override fun hashCode(): Int {
        var r = jpegBytes.contentHashCode()
        r = 31 * r + width
        r = 31 * r + height
        return r
    }
}

/**
 * Decouples single-pass bitmap resize/red-cross/JPEG encoding from `model/`
 * so the package stays 100% pure-JVM testable.
 */
fun interface FrameImageEncoder {
    fun encode(
        frame: PlatformFrame,
        redCross: RedCrossSpec?,
        maxEdge: Int,
        quality: Int,
        maxRawBytes: Int
    ): EncodedFrame
}

/**
 * Default encoder delegating directly to [PlatformFrame.cropAndAnnotateToJpeg]
 * (single-pass draw + JPEG encode, zero double-compression).
 */
val DefaultFrameImageEncoder = FrameImageEncoder { frame, redCross, maxEdge, quality, _ ->
    val (targetW, targetH) = CoordinateMapper.scaledDimensions(
        sourceWidth = frame.width,
        sourceHeight = frame.height,
        maxEdge = maxEdge.coerceAtLeast(14),
        alignment = 14,
    )
    val bytes = frame.cropAndAnnotateToJpeg(maxEdge = maxEdge, quality = quality, redCross = redCross)
    EncodedFrame(jpegBytes = bytes, width = targetW, height = targetH)
}

data class ToolCallPayload(
    val index: Int,
    val itemId: String? = null,
    val callId: String? = null,
    val name: String,
    val argumentsJson: String
)

sealed interface ModelStreamEvent {
    data class SpokenDelta(val text: String) : ModelStreamEvent

    /**
     * Read-only virtual pointer preview emitted before the stream completes.
     * Callers MUST NEVER dispatch real input events from this preview!
     */
    data class EarlyClickPreview(val x: Int, val y: Int) : ModelStreamEvent

    data class ThinkingMeta(
        val intent: String?,
        val thought: String?,
        val target: String?
    ) : ModelStreamEvent

    data class SiteStatus(val status: String) : ModelStreamEvent

    data class Usage(val usage: TokenUsage) : ModelStreamEvent

    data class Completed(
        val rawAssistantReply: String,
        val toolCalls: List<ToolCallPayload>,
        val text: String,
        val reasoningText: String,
        val finishReason: String,
        val usage: TokenUsage,
        val ttftMs: Long,
        val totalMs: Long
    ) : ModelStreamEvent
}
