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
    private val maxSnippetCodePoints: Int = DEFAULT_MAX_SNIPPET_CODE_POINTS,
    private var compactionAnchorProvider: (() -> String?)? = null
) {
    data class KvSignature(
        val endpoint: String,
        val model: String,
        val apiProtocol: String,
        val guideMode: Boolean,
        val useToolCalls: Boolean,
        val withElements: Boolean,
        val coordinateMode: String,
        val toolsJsonHash: String,
        val speakWhileExecuting: Boolean = false,
        val siteEvidence: String = "",
        val authMode: String = "api_key"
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

    /** Installs a compaction anchor provider only if none was supplied at construction time. */
    fun setCompactionAnchorProviderIfUnset(provider: () -> String?) {
        synchronized(lock) {
            if (compactionAnchorProvider == null) {
                compactionAnchorProvider = provider
            }
        }
    }

    /** Returns `true` when [signature] matches the live prefix and at least one turn is committed. */
    fun willKeepExistingTurns(signature: KvSignature): Boolean = synchronized(lock) {
        activeSignature == signature && systemPrompt.isNotEmpty() && turns.isNotEmpty()
    }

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
            val cleanUserText = stripEphemeralObservations(userText).ifEmpty { "(observation)" }
            val cleanReply = CodePointUtil.stripThinkingBlocks(assistantReply).ifEmpty { "(no reply)" }
            turns.add(CommittedTextTurn(Role.USER, cleanUserText, stepTag, timestampNanos))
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
        val anchor = compactionAnchorProvider?.invoke()?.trim()?.takeIf { it.isNotEmpty() }
        val summaryText = buildString {
            if (anchor != null) {
                val safeAnchor = CodePointUtil.ellipsizeCodePoints(
                    CodePointUtil.stripThinkingBlocks(anchor).replace('\n', ' ').trim(),
                    MAX_ANCHOR_CODE_POINTS
                )
                if (safeAnchor.isNotEmpty()) {
                    append("[核心任务锚点] ").append(safeAnchor).append('\n')
                }
            }
            append("[较早步骤压缩摘要]\n")
            append(archivedSnippets.joinToString("\n"))
        }
        turns.add(0, CommittedTextTurn(Role.ASSISTANT, "已了解较早步骤摘要，继续基于最新画面推进。", SUMMARY_ASSISTANT_TAG, nowNanos))
        turns.add(0, CommittedTextTurn(Role.USER, summaryText, SUMMARY_USER_TAG, nowNanos))
        generation++
        kvResetCount++
    }

    companion object {
        const val DEFAULT_MAX_TURNS_BEFORE_COMPACTION = 36
        const val DEFAULT_KEEP_TAIL_TURNS = 18
        const val DEFAULT_MAX_ARCHIVED_SNIPPETS = 60
        const val DEFAULT_MAX_SNIPPET_CODE_POINTS = 180
        const val MAX_ANCHOR_CODE_POINTS = 240
        const val SUMMARY_USER_TAG = "compaction_summary_user"
        const val SUMMARY_ASSISTANT_TAG = "compaction_summary_assistant"

        /**
         * Strips ephemeral `[OBSERVATION_ONLY` lines and trailing observation blocks from user
         * probe text before committing to append-only SharedKV history, preserving real context.
         */
        fun stripEphemeralObservations(text: String): String {
            if (!text.contains("[OBSERVATION_ONLY")) return text.trim()
            val lines = text.lines()
            val kept = ArrayList<String>(lines.size)
            var inHeaderBlock = false
            var headerHasClosingTag = false
            var inBulletBlock = false
            for (idx in lines.indices) {
                val line = lines[idx]
                val trimmed = line.trimStart()
                if (trimmed.startsWith("[OBSERVATION_ONLY")) {
                    if (trimmed.contains("[/OBSERVATION_ONLY]")) {
                        inHeaderBlock = false
                        headerHasClosingTag = false
                        inBulletBlock = false
                    } else if (!trimmed.contains("]")) {
                        inHeaderBlock = true
                        headerHasClosingTag = hasMatchingCloseTag(lines, idx + 1)
                        inBulletBlock = false
                    } else {
                        val afterBracket = trimmed.substringAfter("]", "")
                        val isBlockHeader = afterBracket.isBlank() ||
                            afterBracket.trimEnd().endsWith(":") ||
                            afterBracket.trimEnd().endsWith("：")
                        inHeaderBlock = isBlockHeader
                        headerHasClosingTag = isBlockHeader && hasMatchingCloseTag(lines, idx + 1)
                        inBulletBlock = !isBlockHeader
                    }
                    continue
                }
                if (inHeaderBlock) {
                    if (trimmed.contains("[/OBSERVATION_ONLY]")) {
                        inHeaderBlock = false
                        headerHasClosingTag = false
                        continue
                    }
                    if (!headerHasClosingTag && (
                        trimmed.startsWith("<") ||
                        trimmed.startsWith("【") ||
                        trimmed.startsWith("当前目标")
                    )) {
                        inHeaderBlock = false
                        kept.add(line)
                    }
                    continue
                }
                if (inBulletBlock) {
                    if (trimmed.contains("[/OBSERVATION_ONLY]")) {
                        inBulletBlock = false
                        continue
                    }
                    val isBulletContinuation = trimmed.startsWith("- ") ||
                        trimmed.startsWith("• ") ||
                        trimmed.startsWith("* ")
                    if (isBulletContinuation) {
                        continue
                    }
                    inBulletBlock = false
                }
                kept.add(line)
            }
            return kept.joinToString("\n").trim()
        }

        private fun hasMatchingCloseTag(lines: List<String>, startIdx: Int): Boolean {
            for (j in startIdx until lines.size) {
                val t = lines[j].trimStart()
                if (t.contains("[/OBSERVATION_ONLY]")) return true
                if (t.startsWith("[OBSERVATION_ONLY")) return false
            }
            return false
        }
    }
}
