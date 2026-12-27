package com.aircue.android.engine

import java.util.Base64

/**
 * Strict append-only Shared KV-Cache Memory Session.
 *
 * Adapted from AirCue macOS `SharedKVMemory.swift` + RFC-v2 invariants:
 * 1. Message 0 (`systemPrompt` + `toolsJson`) is locked immutably for the active [KvSignature];
 *    dynamic timestamps, frame IDs, and `captureW x captureH` MUST NEVER enter Message 0.
 * 2. Committed history is strictly append-only text-only (`user -> assistant` alternating pairs,
 *    zero image URLs retained in committed turns) so server-side KV prefixes stay 100% cacheable.
 * 3. Live image, previous comparison frame, and up to 5 temporal VoiceOnsetTimeline frames are
 *    attached ONLY to the ephemeral trailing [ProbeTurn] (never mutating committed history).
 * 4. Block hysteresis compaction evicts whole even pairs only when turns exceed [MAX_TURNS_BEFORE_COMPACTION]
 *    (36 -> keep tail 18 + compact summary pair), never sliding-window `removeAt(0)`.
 * 5. Monotonic [generation] guards against stale async commits after interrupts/resets;
 *    [kvResetCount] reports prefix invalidations to telemetry.
 */
class SharedVisionKVSession(
    private val maxTurnsBeforeCompaction: Int = DEFAULT_MAX_TURNS_BEFORE_COMPACTION,
    private val keepTailTurnsAfterCompaction: Int = DEFAULT_KEEP_TAIL_TURNS,
    private val maxArchivedSnippets: Int = DEFAULT_MAX_ARCHIVED_SNIPPETS,
    private val maxSnippetCodePoints: Int = DEFAULT_MAX_SNIPPET_CODE_POINTS
) {
    data class KvSignature(
        val endpoint: String,
        val model: String,
        val apiProtocol: String,
        val guideMode: Boolean,
        val useToolCalls: Boolean,
        val withElements: Boolean,
        val coordinateMode: String,
        val toolsJsonHash: String
    )

    enum class Role { USER, ASSISTANT }

    data class CommittedTextTurn(
        val role: Role,
        val text: String,
        val stepTag: String,
        val timestampNanos: Long
    )

    data class LabeledImage(
        val label: String,
        val jpegBytes: ByteArray
    ) {
        fun toDataUrl(): String = "data:image/jpeg;base64," + Base64.getEncoder().encodeToString(jpegBytes)
        override fun equals(other: Any?): Boolean {
            if (this === other) return true
            if (other !is LabeledImage) return false
            return label == other.label && jpegBytes.contentEquals(other.jpegBytes)
        }
        override fun hashCode(): Int = 31 * label.hashCode() + jpegBytes.contentHashCode()
    }

    data class ProbeTurn(
        val text: String,
        val latestImageJpeg: ByteArray? = null,
        val previousImageJpeg: ByteArray? = null,
        val extraImages: List<LabeledImage> = emptyList()
    ) {
        override fun equals(other: Any?): Boolean {
            if (this === other) return true
            if (other !is ProbeTurn) return false
            if (text != other.text) return false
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
            return r
        }
    }

    data class KvSnapshot(
        val generation: Long,
        val immutableSystemPrompt: String,
        val immutableToolsJson: String?,
        val committedTurns: List<CommittedTextTurn>,
        val probeTurn: ProbeTurn,
        val kvResetCount: Int
    )

    private val lock = Any()
    private var activeSignature: KvSignature? = null
    private var systemPrompt: String = ""
    private var toolsJson: String? = null
    private val turns = ArrayList<CommittedTextTurn>()
    private val archivedSnippets = ArrayList<String>()
    private var generation: Long = 0L
    private var kvResetCount: Int = 0

    val currentGeneration: Long get() = synchronized(lock) { generation }
    val turnCount: Int get() = synchronized(lock) { turns.size }
    val resetCount: Int get() = synchronized(lock) { kvResetCount }
    val archivedSnippetCount: Int get() = synchronized(lock) { archivedSnippets.size }
    val archivedEntries: List<String> get() = synchronized(lock) { archivedSnippets.toList() }

    fun reset() {
        synchronized(lock) {
            val hadState = activeSignature != null || turns.isNotEmpty()
            activeSignature = null
            systemPrompt = ""
            toolsJson = null
            turns.clear()
            archivedSnippets.clear()
            generation++
            if (hadState) kvResetCount++
        }
    }

    /**
     * Ensures Message 0 (`systemPrompt` + `toolsJson`) matches [signature].
     * If signature or tools differ (e.g., model escalation or CoordinateMode switch), starts a clean
     * KV prefix and increments [generation] & [kvResetCount].
     */
    fun buildProbeSnapshot(
        signature: KvSignature,
        immutableSystemPrompt: String,
        immutableToolsJson: String?,
        probe: ProbeTurn
    ): KvSnapshot {
        synchronized(lock) {
            val changed = activeSignature != signature || systemPrompt.isEmpty()
            if (changed) {
                val wasInitialized = activeSignature != null
                activeSignature = signature
                systemPrompt = immutableSystemPrompt
                toolsJson = immutableToolsJson
                turns.clear()
                archivedSnippets.clear()
                if (wasInitialized) {
                    generation++
                    kvResetCount++
                }
            }
            val copyTurns = ArrayList<CommittedTextTurn>(turns.size + 1)
            copyTurns.addAll(turns)
            if (copyTurns.lastOrNull()?.role == Role.USER) {
                copyTurns.add(
                    CommittedTextTurn(
                        role = Role.ASSISTANT,
                        text = "(interrupted before reply)",
                        stepTag = "interrupted",
                        timestampNanos = 0L
                    )
                )
            }
            return KvSnapshot(
                generation = generation,
                immutableSystemPrompt = systemPrompt,
                immutableToolsJson = toolsJson,
                committedTurns = copyTurns,
                probeTurn = probe,
                kvResetCount = kvResetCount
            )
        }
    }

    /**
     * Commits a completed text-only `(user, assistant)` exchange onto the append-only tail.
     * Drops silently and returns `false` if [expectedGeneration] does not match the live generation.
     * Note: images are NEVER stored in [turns] (RFC-v2 SharedKV invariant).
     */
    fun commitTurn(
        userText: String,
        assistantReply: String,
        stepTag: String = "",
        expectedGeneration: Long? = null,
        timestampNanos: Long = System.nanoTime()
    ): Boolean {
        synchronized(lock) {
            if (expectedGeneration != null && expectedGeneration != generation) {
                return false
            }
            if (turns.lastOrNull()?.role == Role.USER) {
                turns.add(
                    CommittedTextTurn(
                        role = Role.ASSISTANT,
                        text = "(interrupted before reply)",
                        stepTag = "interrupted",
                        timestampNanos = timestampNanos
                    )
                )
            }
            val cleanReply = CodePointUtil.stripThinkingBlocks(assistantReply).ifEmpty { "(no reply)" }
            turns.add(CommittedTextTurn(Role.USER, userText, stepTag, timestampNanos))
            turns.add(CommittedTextTurn(Role.ASSISTANT, cleanReply, stepTag, timestampNanos))
            compactIfNeededLocked(timestampNanos)
            return true
        }
    }

    /**
     * Records a lossless interruption note while preserving strict `user -> assistant` alternation.
     */
    fun recordLosslessInterrupt(
        note: String,
        expectedGeneration: Long? = null,
        timestampNanos: Long = System.nanoTime()
    ): Boolean {
        val clean = note.trim()
        if (clean.isEmpty()) return false
        synchronized(lock) {
            if (expectedGeneration != null && expectedGeneration != generation) {
                return false
            }
            if (turns.lastOrNull()?.role == Role.USER) {
                turns.add(
                    CommittedTextTurn(
                        role = Role.ASSISTANT,
                        text = "# interrupted: $clean",
                        stepTag = "interrupted",
                        timestampNanos = timestampNanos
                    )
                )
            } else {
                turns.add(
                    CommittedTextTurn(
                        role = Role.USER,
                        text = "[实时打断] $clean",
                        stepTag = "interrupted",
                        timestampNanos = timestampNanos
                    )
                )
                turns.add(
                    CommittedTextTurn(
                        role = Role.ASSISTANT,
                        text = "已收到打断，停止未派发动作，不重复已生效操作。",
                        stepTag = "interrupted_ack",
                        timestampNanos = timestampNanos
                    )
                )
            }
            return true
        }
    }

    private fun compactIfNeededLocked(nowNanos: Long) {
        if (turns.size <= maxTurnsBeforeCompaction) return
        val hasExistingSummary = turns.size >= 2 &&
            turns[0].stepTag == SUMMARY_USER_TAG &&
            turns[1].stepTag == SUMMARY_ASSISTANT_TAG
        val effectiveCount = turns.size - if (hasExistingSummary) 2 else 0
        val rawDrop = effectiveCount - keepTailTurnsAfterCompaction
        val actualDrop = (rawDrop / 2) * 2
        if (actualDrop < 2 || actualDrop >= effectiveCount) return

        if (hasExistingSummary) {
            turns.removeAt(0)
            turns.removeAt(0)
        }
        val evicted = turns.subList(0, actualDrop).toList()
        turns.subList(0, actualDrop).clear()

        for (t in evicted) {
            val prefix = "(${t.role.name.lowercase()}): "
            val body = CodePointUtil.stripThinkingBlocks(t.text).replace('\n', ' ').trim()
            val maxBody = maxOf(16, maxSnippetCodePoints - CodePointUtil.codePointCount(prefix))
            archivedSnippets.add(prefix + CodePointUtil.ellipsizeCodePoints(body, maxBody))
        }
        if (archivedSnippets.size > maxArchivedSnippets) {
            val dropCount = archivedSnippets.size - maxArchivedSnippets
            archivedSnippets.subList(0, dropCount).clear()
        }
        val summaryText = "[较早步骤压缩摘要]\n" + archivedSnippets.joinToString("\n")
        turns.add(0, CommittedTextTurn(Role.ASSISTANT, "已了解较早步骤摘要，继续基于最新画面推进。", SUMMARY_ASSISTANT_TAG, nowNanos))
        turns.add(0, CommittedTextTurn(Role.USER, summaryText, SUMMARY_USER_TAG, nowNanos))
        kvResetCount++
    }

    companion object {
        const val DEFAULT_MAX_TURNS_BEFORE_COMPACTION = 36
        const val DEFAULT_KEEP_TAIL_TURNS = 18
        const val DEFAULT_MAX_ARCHIVED_SNIPPETS = 60
        const val DEFAULT_MAX_SNIPPET_CODE_POINTS = 180
        const val SUMMARY_USER_TAG = "compaction_summary_user"
        const val SUMMARY_ASSISTANT_TAG = "compaction_summary_assistant"
    }
}
