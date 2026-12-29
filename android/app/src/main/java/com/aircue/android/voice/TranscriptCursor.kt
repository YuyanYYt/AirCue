package com.aircue.android.voice

import kotlin.math.abs

/**
 * Cumulative streaming ASR transcript cursor with full Unicode code-point (UTF-16 surrogate-pair)
 * safety and fixes for all 4 AirCue cursor defects (RFC-v2 §4.3):
 *
 * 1. **Timestamp jitter guard**: only estimated `begin_time` IDs (`sentenceIdIsTimestamp == true`)
 *    tolerate `±350ms` jitter against the **first** seen estimate (never drift-following forever),
 *    and post-end late packets within `+250ms` with identical normalized text are dropped.
 * 2. **Second-pass anchor recovery**: unique 3→2 code-point anchor within `[count-2, count+3]`,
 *    widened on `settled` finals to `[count-6, count+10]` with `trimTail in 0..2`, plus punctuation/
 *    connector fallback (`settledClauseFallback`). `consumedStopPrefix` preserves negations like
 *    `"停止"` → `"停止播放"` instead of dropping `"停止"` and emitting `"播放"`.
 * 3. **Early-dispatch protection**: respects nested quote stacks, protected/correction prefixes,
 *    courtesy lead-ins, incomplete clauses, and stammer/restarts; requires 2 identical partials.
 * 4. **`settled` vs `isFinal` separation**: `settled = true, last = false` commits pending text
 *    without fabricating `last = true` or terminating the sentence stream.
 */
class TranscriptCursor(
    private val sanitizer: VoiceTextSanitizer = DefaultVoiceTextSanitizer,
) {
    data class Clause(
        val text: String,
        val continuation: Boolean,
    )

    data class UpdateResult(
        val clauses: List<Clause>,
        val livePartial: String?,
        val livePartialToken: Long,
    )

    private var committed: IntArray = IntArray(0)
    private var livePartial: String? = null
    private var livePartialToken: Long = 0L
    private var nextPartialToken: Long = 1L
    private var partialPrefix: IntArray = IntArray(0)
    private var consumedStopPrefix: IntArray? = null
    private var rawCommitted: String? = null
    private var pendingText: String? = null
    private var candidate: String = ""
    private var repeated: Int = 0
    private var lastTime: Int = -1
    private var currentSentence: Long? = null
    private var isTimestampId: Boolean = false
    private var completedId: Long? = null
    private var completedTimeStart: Long? = null
    private var completedTimeNorm: IntArray = IntArray(0)
    private var sentenceHasEmittedClause: Boolean = false
    private var sentenceChangedInBegin: Boolean = false
    private var lastEventEndedSentence: Boolean = false

    val currentLivePartial: String? get() = livePartial
    val currentLivePartialToken: Long get() = livePartialToken
    val lastPartEndTime: Int get() = lastTime
    val committedNormalized: String get() = UnicodeCodePointUtils.fromCodePoints(committed)

    fun reset() {
        committed = IntArray(0)
        livePartial = null
        livePartialToken = 0L
        partialPrefix = IntArray(0)
        consumedStopPrefix = null
        rawCommitted = null
        pendingText = null
        candidate = ""
        repeated = 0
        lastTime = -1
        currentSentence = null
        isTimestampId = false
        completedId = null
        completedTimeStart = null
        completedTimeNorm = IntArray(0)
        sentenceHasEmittedClause = false
        sentenceChangedInBegin = false
        lastEventEndedSentence = false
    }

    /**
     * Token-gated synchronous commit of the active live partial.
     * Passing [expectedToken] ensures a delayed call can never commit a newer, unrelated phrase.
     */
    fun commitLivePartial(expectedToken: Long? = null): Boolean {
        val active = livePartial ?: return false
        if (expectedToken != null && expectedToken != livePartialToken) return false
        val partialNorm = normCps(active)
        val combined = concat(partialPrefix, partialNorm)
        val savedPrefix = partialPrefix
        consume(combined, raw = null)
        if (SpeechBargeIn.isStop(active, partial = true)) {
            consumedStopPrefix = savedPrefix
        }
        return true
    }

    /**
     * Drains any un-dispatched pending partial when a stream closes with an empty terminal ACK,
     * keeping previously committed clauses / live stops from replaying.
     */
    fun finishPending(): String? {
        val text = pendingText ?: return null
        pendingText = null
        val tail = uncommitted(text, settled = false) ?: return null
        if (normCps(tail).isEmpty()) return null
        consume(normCps(text), raw = text)
        return tail.trim()
    }

    fun update(event: SpeechPacket, settled: Boolean = false): UpdateResult {
        sentenceChangedInBegin = false
        lastEventEndedSentence = false
        val lines = updateInternal(event, settled)
        if (sentenceChangedInBegin) {
            sentenceHasEmittedClause = false
        }
        val out = ArrayList<Clause>(lines.size)
        for (line in lines) {
            out.add(Clause(text = line, continuation = sentenceHasEmittedClause))
            sentenceHasEmittedClause = true
        }
        if (event.settled || event.sentenceEnded || event.last || lastEventEndedSentence) {
            sentenceHasEmittedClause = false
        }
        return UpdateResult(
            clauses = out,
            livePartial = livePartial,
            livePartialToken = livePartialToken,
        )
    }

    private fun updateInternal(event: SpeechPacket, settled: Boolean): List<String> {
        clearLivePartial()
        if (!begin(event)) return emptyList()

        val allPartsFinal = event.parts.isNotEmpty() && event.parts.all { it.final }
        val isSettled = settled || event.last || event.sentenceEnded
        pendingText = if (isSettled) null else event.text

        val output = mutableListOf<String>()
        val through = StringBuilder()
        val skippedCommittedPrefix = StringBuilder()
        var seededPrefixFromSkipped = false
        val activeSentenceId = event.sentenceId
        val canSeedSkippedFinalParts = committed.isEmpty() && (sentenceChangedInBegin || activeSentenceId == null)
        for (part in event.parts) {
            if (!part.final || part.endMs < 0) continue
            through.append(part.text)
            if (part.endMs <= lastTime) {
                val belongsToPriorSentence = activeSentenceId == null ||
                    (part.startMs >= 0 && part.startMs.toLong() < activeSentenceId)
                if (canSeedSkippedFinalParts && belongsToPriorSentence) {
                    skippedCommittedPrefix.append(part.text)
                }
                continue
            }
            if (skippedCommittedPrefix.isNotEmpty() && !seededPrefixFromSkipped) {
                val prefixStr = skippedCommittedPrefix.toString()
                consume(normCps(prefixStr), raw = prefixStr)
                seededPrefixFromSkipped = true
            }
            lastTime = part.endMs
            val throughStr = through.toString()
            val throughNorm = normCps(throughStr)
            if (consumedStopPrefix != null && throughNorm.contentEquals(committed)) {
                consume(committed, raw = throughStr)
            } else {
                val tail = uncommitted(throughStr, settled = false)
                if (tail != null && normCps(tail).isNotEmpty()) {
                    output.add(tail.trim())
                    consume(throughNorm, raw = throughStr)
                }
            }
        }
        if (skippedCommittedPrefix.isNotEmpty() && !seededPrefixFromSkipped && committed.isEmpty()) {
            val prefixStr = skippedCommittedPrefix.toString()
            consume(normCps(prefixStr), raw = prefixStr)
        }

        val tail = uncommitted(event.text, settled = isSettled)
        val hasUnfinalizedTail = tail != null && normCps(tail).isNotEmpty()
        val resetAfterNullSentence = event.sentenceId == null &&
            (event.sentenceEnded || event.last || (allPartsFinal && !hasUnfinalizedTail))
        if (resetAfterNullSentence) {
            lastEventEndedSentence = true
        }
        if (!hasUnfinalizedTail) {
            if (resetAfterNullSentence) {
                pendingText = null
                consume(IntArray(0), raw = null)
            }
            return output
        }
        val fullNorm = normCps(event.text)
        if (isSettled) {
            output.add(tail!!.trim())
            if (resetAfterNullSentence) {
                consume(IntArray(0), raw = null)
            } else {
                consume(fullNorm, raw = event.text)
            }
            return output
        }

        val tailNormLen = normCps(tail!!).size
        val prefixLen = maxOf(0, fullNorm.size - tailNormLen)
        partialPrefix = fullNorm.copyOf(prefixLen)

        val splitStop = SpeechBargeIn.splitStop(tail, partial = true)
        if (splitStop != null) {
            setLivePartial(splitStop.stop)
            candidate = ""
            repeated = 0
            return output
        }

        setLivePartial(tail.trim())
        val piece = earlyClause(tail)
        if (piece == null) {
            candidate = ""
            repeated = 0
            return output
        }
        if (candidate == piece) {
            repeated++
        } else {
            candidate = piece
            repeated = 1
        }
        if (repeated >= 2) {
            val pieceNorm = normCps(piece)
            val savedPrefix = concat(partialPrefix, pieceNorm)
            consume(savedPrefix, raw = null)
            output.add(piece)
            // Preserve uncommitted trailing text in livePartial instead of clearing it to null.
            val remaining = uncommitted(event.text, settled = false)
            if (!remaining.isNullOrBlank() && normCps(remaining).isNotEmpty()) {
                partialPrefix = savedPrefix
                setLivePartial(remaining.trim())
            }
        }
        return output
    }

    private fun begin(event: SpeechPacket): Boolean {
        val number = event.sentenceId ?: return true
        val estimated = event.sentenceIdIsTimestamp
        if (number < 0L) return false

        if (estimated) {
            val doneStart = completedTimeStart
            if (doneStart != null) {
                if (number <= doneStart) return false
                if (number - doneStart <= 250L && normCps(event.text).contentEquals(completedTimeNorm)) {
                    return false
                }
            }
        } else {
            val done = completedId
            if (done != null && number <= done) return false
        }

        val current = currentSentence
        val same = if (current != null && isTimestampId == estimated) {
            val withinDrift = estimated && absDiff(number, current) <= 350L
            val matched = (current == number) || withinDrift
            if (!matched && number < current) {
                // Guard backward start_time revision (>350ms) without dropping finalized utterances.
                if (estimated && event.sentenceEnded && !normCps(event.text).contentEquals(completedTimeNorm)) {
                    true
                } else {
                    return false
                }
            } else {
                matched
            }
        } else {
            false
        }

        if (!same) {
            if (current != null || completedId != null || completedTimeStart != null) {
                sentenceChangedInBegin = true
            }
            currentSentence = number
            isTimestampId = estimated
            consume(IntArray(0), raw = null)
        }
        if (event.sentenceEnded || event.last) {
            if (estimated) {
                completedTimeStart = number
                completedTimeNorm = normCps(event.text)
            } else {
                completedId = number
            }
            currentSentence = null
        }
        return true
    }

    private fun boundary(full: IntArray, settled: Boolean): Int? {
        val count = committed.size
        if (UnicodeCodePointUtils.startsWithCodePoints(full, committed)) return count
        if (UnicodeCodePointUtils.startsWithCodePoints(committed, full) || count < 2) return null

        val upper = minOf(full.size, count + 3)
        for (length in intArrayOf(3, 2)) {
            if (length > count) continue
            val lower = maxOf(length, count - 2)
            if (lower > upper) continue
            val anchorStart = count - length
            var foundEnd: Int? = null
            var ambiguous = false
            for (offset in lower..upper) {
                val start = offset - length
                if (!UnicodeCodePointUtils.sliceEquals(full, start, committed, anchorStart, length)) continue
                if (foundEnd != null) {
                    ambiguous = true
                    break
                }
                foundEnd = offset
            }
            if (ambiguous) return null
            if (foundEnd != null) return foundEnd
        }

        if (!settled) return null
        val wideUpper = minOf(full.size, count + 10)
        val maxTrim = minOf(2, count - 2)
        for (trimTail in 0..maxTrim) {
            val effectiveCount = count - trimTail
            for (length in intArrayOf(3, 2)) {
                if (length > effectiveCount) continue
                val lower = maxOf(length, effectiveCount - 6)
                if (lower > wideUpper) continue
                val anchorStart = effectiveCount - length
                var foundEnd: Int? = null
                var ambiguous = false
                for (offset in lower..wideUpper) {
                    val start = offset - length
                    if (!UnicodeCodePointUtils.sliceEquals(full, start, committed, anchorStart, length)) continue
                    if (foundEnd != null) {
                        ambiguous = true
                        break
                    }
                    foundEnd = offset
                }
                if (!ambiguous && foundEnd != null) {
                    val candidateEnd = minOf(full.size, foundEnd + trimTail)
                    // Avoid slicing mid-word when a CJK->ASCII rewrite expands length (e.g. "谷歌" -> "Google").
                    val cutsAsciiWord = trimTail > 0 &&
                        candidateEnd in 1 until full.size &&
                        isAsciiAlphaNum(full[candidateEnd - 1]) &&
                        isAsciiAlphaNum(full[candidateEnd])
                    if (!cutsAsciiWord) {
                        return candidateEnd
                    }
                }
            }
        }
        return null
    }

    private fun settledClauseFallback(full: String): String? {
        val targetLen = committed.size
        if (targetLen < 2) return null
        val cleaned = sanitizer.stripInvisibleChars(full)
        val cps = UnicodeCodePointUtils.toCodePoints(cleaned)
        var bestCut = -1
        var bestDist = Int.MAX_VALUE
        var normSoFar = 0
        for (idx in cps.indices) {
            val cp = cps[idx]
            if (UnicodeCodePointUtils.isClauseSeparator(cp)) {
                val dist = abs(normSoFar - targetLen)
                if (normSoFar >= 2 && dist <= 8 && dist < bestDist) {
                    bestDist = dist
                    bestCut = idx + 1
                }
            } else if ((cp == '然'.code || cp == '接'.code) && normSoFar >= 2 &&
                startsWithAny(cps, idx, JOINED_FALLBACK_CONNECTORS)
            ) {
                val dist = abs(normSoFar - targetLen)
                if (dist <= 8 && dist < bestDist) {
                    bestDist = dist
                    bestCut = idx
                }
            }
            if (!UnicodeCodePointUtils.isInvisibleChar(cp) && !UnicodeCodePointUtils.isWhitespaceOrPunctuation(cp)) {
                normSoFar++
            }
        }
        if (bestCut >= 0) {
            val tail = UnicodeCodePointUtils.trimEdges(UnicodeCodePointUtils.fromCodePoints(cps, bestCut, cps.size))
            if (normCps(tail).isNotEmpty()) return tail
        }
        return null
    }

    private fun uncommitted(full: String, settled: Boolean): String? {
        if (committed.isEmpty()) return full
        val raw = rawCommitted
        if (raw != null && full.startsWith(raw)) {
            return UnicodeCodePointUtils.trimEdges(full.substring(raw.length))
        }
        val normalized = normCps(full)
        val stopPrefix = consumedStopPrefix
        if (stopPrefix != null && UnicodeCodePointUtils.startsWithCodePoints(normalized, stopPrefix)) {
            val phrase = UnicodeCodePointUtils.sliceAfterNormalizedCount(full, stopPrefix.size, sanitizer::stripInvisibleChars)
            val split = SpeechBargeIn.splitStop(phrase, partial = false)
            if (split != null) return split.remainder
            if (UnicodeCodePointUtils.startsWithCodePoints(normalized, committed)) {
                val rest = UnicodeCodePointUtils.sliceAfterNormalizedCount(full, committed.size, sanitizer::stripInvisibleChars)
                if (JOINED_FALLBACK_STRINGS.any { rest.startsWith(it) }) return rest
                // Preserve negation revisions such as "停止" -> "停止播放".
                return phrase
            }
        }
        val count = boundary(normalized, settled)
        if (count != null) {
            return UnicodeCodePointUtils.sliceAfterNormalizedCount(full, count, sanitizer::stripInvisibleChars)
        }
        if (settled && normalized.size > committed.size) {
            val recovered = settledClauseFallback(full)
            if (recovered != null) return recovered
        }
        return null
    }

    private fun consume(prefix: IntArray, raw: String?) {
        committed = prefix
        rawCommitted = raw
        consumedStopPrefix = null
        candidate = ""
        repeated = 0
        clearLivePartial()
    }

    private fun setLivePartial(value: String) {
        livePartial = value
        livePartialToken = nextPartialToken++
    }

    private fun clearLivePartial() {
        livePartial = null
        livePartialToken = 0L
    }

    private fun normCps(s: String): IntArray =
        UnicodeCodePointUtils.normalizedCodePoints(s, sanitizer::stripInvisibleChars)

    private fun earlyClause(tail: String): String? {
        val cleaned = sanitizer.stripInvisibleChars(tail)
        val cps = UnicodeCodePointUtils.toCodePoints(cleaned)
        if (cps.size > 4000) return null

        val quoteStack = ArrayDeque<Int>()
        for (i in cps.indices) {
            val ch = cps[i]
            if (ch == '"'.code) {
                if (quoteStack.lastOrNull() == '"'.code) quoteStack.removeLast() else quoteStack.addLast('"'.code)
                continue
            }
            if (quoteStack.lastOrNull() == ch) {
                quoteStack.removeLast()
                continue
            }
            val expectedClose = QUOTE_PAIRS[ch]
            if (expectedClose != null) {
                quoteStack.addLast(expectedClose)
                continue
            }
            if (quoteStack.isNotEmpty()) continue

            val restStart: Int
            if (UnicodeCodePointUtils.isClauseSeparator(ch)) {
                var rs = i + 1
                while (rs < cps.size && Character.isWhitespace(cps[rs])) rs++
                if (!startsWithAny(cps, rs, EARLY_CONNECTORS)) continue
                restStart = rs
            } else if ((ch == '然'.code || ch == '接'.code) && i > 0) {
                if (!startsWithAny(cps, i, EARLY_JOINED)) continue
                restStart = i
            } else if ((ch == '播'.code || ch == '搜'.code || ch == '查'.code || ch == '点'.code) && i > 0) {
                if (!startsWithAny(cps, i, UNPUNCTUATED_POST_LAUNCH) ||
                    startsWithAny(cps, i, UNPUNCTUATED_NOUN_EXCLUSIONS)
                ) {
                    continue
                }
                val headText = UnicodeCodePointUtils.fromCodePoints(cps, 0, i).trim()
                val headNorm = UnicodeCodePointUtils.normalized(SpokenPrefixHelper.clean(headText), sanitizer::stripInvisibleChars)
                val matchedLead = EXPLICIT_LAUNCH_LEADS.firstOrNull { headNorm.startsWith(it) } ?: continue
                if (UnicodeCodePointUtils.codePointCount(headNorm) < UnicodeCodePointUtils.codePointCount(matchedLead) + 2) {
                    continue
                }
                val restNormLen = normCps(UnicodeCodePointUtils.fromCodePoints(cps, i, cps.size)).size
                if (restNormLen < 4) continue
                restStart = i
            } else {
                continue
            }

            val piece = UnicodeCodePointUtils.fromCodePoints(cps, 0, i).trim()
            val pieceLower = piece.lowercase(java.util.Locale.ROOT)
            if (PROTECTED_TOKENS.any { pieceLower.contains(it) }) return null
            val effectivePiece = UnicodeCodePointUtils.normalized(SpokenPrefixHelper.clean(piece), sanitizer::stripInvisibleChars)
            if (UnicodeCodePointUtils.codePointCount(piece) < 3 ||
                UnicodeCodePointUtils.codePointCount(effectivePiece) < 3 ||
                SpeechSteering.isUnfinishedClause(piece)
            ) {
                continue
            }

            val followingRaw = UnicodeCodePointUtils.fromCodePoints(cps, restStart, cps.size).trim()
            val followingRawStripped = stripLeadingRawConnectorsAndPolite(followingRaw)
            var following = UnicodeCodePointUtils.normalized(
                followingRaw,
                sanitizer::stripInvisibleChars,
            )
            for (word in FOLLOWING_CONNECTORS) {
                if (following.startsWith(word)) {
                    following = following.substring(word.length)
                    break
                }
            }
            if (following.isEmpty() || CORRECTION_PREFIXES.any { following.startsWith(it) }) continue

            val f1 = stripPolite(UnicodeCodePointUtils.normalized(piece, sanitizer::stripInvisibleChars))
            val f2 = stripPolite(following)
            // Never early-dispatch the first clause if the following clause contains a stop/cancel/correction.
            if (CORRECTION_PREFIXES.any { f2.startsWith(it) } ||
                SpeechBargeIn.isStop(f2, partial = false) ||
                SpeechBargeIn.isTtsOnlyStop(f2, partial = false) ||
                SpeechBargeIn.splitStop(followingRawStripped, partial = false) != null ||
                SpeechBargeIn.splitStop(followingRaw, partial = false) != null
            ) {
                return null
            }
            // A stammer or restart is not a second action.
            if (f2.isNotEmpty() && (f2.startsWith(f1) || f1.startsWith(f2))) return null
            return piece
        }
        return null
    }

    private fun stripPolite(s: String): String {
        var out = s
        var progressed = true
        while (progressed) {
            progressed = false
            for (p in POLITE_PREFIXES) {
                if (out.startsWith(p)) {
                    out = out.substring(p.length)
                    progressed = true
                }
            }
        }
        return out
    }

    private fun stripLeadingRawConnectorsAndPolite(s: String): String {
        var out = s.trim()
        var progressed = true
        val leads = FOLLOWING_CONNECTORS + POLITE_PREFIXES
        while (progressed && out.isNotEmpty()) {
            progressed = false
            for (p in leads) {
                if (out.startsWith(p)) {
                    out = out.substring(p.length).trimStart(' ', '\t', '，', ',', '、')
                    progressed = true
                    break
                }
            }
        }
        return out
    }

    companion object {
        private val QUOTE_PAIRS = mapOf(
            '“'.code to '”'.code,
            '「'.code to '」'.code,
            '『'.code to '』'.code,
            '《'.code to '》'.code,
            '‘'.code to '’'.code,
        )

        private val JOINED_FALLBACK_STRINGS = listOf("然后", "接着", "接下来")
        private val JOINED_FALLBACK_CONNECTORS = JOINED_FALLBACK_STRINGS.map { UnicodeCodePointUtils.toCodePoints(it) }
        private val FOLLOWING_CONNECTORS = listOf("然后", "接着", "接下来", "再")

        private val EARLY_CONNECTORS = listOf(
            "然后", "接着", "再帮我", "接下来", "继续", "打开", "切换到", "请帮我", "再", "并", "帮我",
            "在", "我要", "我想", "去", "用", "搜", "点", "播", "把", "给", "进入", "进", "选", "看", "找",
            "切", "关", "退", "新", "按", "滚", "往", "输",
        ).map { UnicodeCodePointUtils.toCodePoints(it) }

        private val EARLY_JOINED = listOf(
            "然后打开", "然后切换到", "然后输入", "接着打开", "然后帮", "然后播", "然后搜", "然后点",
            "接着播", "接着搜", "然后我", "然后去", "然后在", "然后用", "然后把",
            "接着我", "接着去", "接着在", "接着点",
        ).map { UnicodeCodePointUtils.toCodePoints(it) }

        private val UNPUNCTUATED_POST_LAUNCH = listOf("播放", "搜索", "搜一下", "查找", "点击", "点开")
            .map { UnicodeCodePointUtils.toCodePoints(it) }
        private val UNPUNCTUATED_NOUN_EXCLUSIONS = listOf("播放器", "播放列表", "搜索框", "搜索引擎", "搜索栏", "搜索器", "点击率", "点击量")
            .map { UnicodeCodePointUtils.toCodePoints(it) }
        private val EXPLICIT_LAUNCH_LEADS = listOf("打开一下", "帮我打开", "请打开", "给我打开", "替我打开", "切换到", "切换至", "启动", "打开")
        private val CORRECTION_PREFIXES = listOf("不对", "不是", "说错", "不要", "不用", "别", "取消", "算了", "停", "改成", "换成", "纠正")
        private val PROTECTED_TOKENS = listOf(
            "发送", "输入", "回复", "提交", "删除", "转发", "粘贴", "内容", "写下", "写入", "发给",
            // Payment / purchase / transfer
            "支付", "付款", "付钱", "结账", "结算", "下单", "购买", "买单", "充值",
            "转账", "转给", "转钱", "汇款", "打款", "提现",
            // Destructive / lifecycle
            "删掉", "删了", "清空", "移除", "废纸篓", "清理", "清除",
            "关闭", "关掉", "关上", "退出", "卸载", "格式化", "注销", "关机", "重启",
            // Messaging / publishing
            "发消息", "发微信", "发邮件", "发短信", "发出去", "直接发", "私信", "群发", "发布", "发表",
            // ASCII irreversible verbs (matched lowercase)
            "send", "delete", "remove", "submit", "publish", "pay", "purchase",
            "close", "quit", "uninstall", "transfer",
        ) + CORRECTION_PREFIXES
        private val POLITE_PREFIXES = listOf("你好呀", "你好啊", "您好", "你好", "嗨", "喂", "麻烦你", "请你", "帮我", "给我", "替我", "麻烦", "请")

        private fun startsWithAny(cps: IntArray, start: Int, prefixes: List<IntArray>): Boolean {
            for (prefix in prefixes) {
                if (start + prefix.size > cps.size) continue
                var matched = true
                for (j in prefix.indices) {
                    if (cps[start + j] != prefix[j]) {
                        matched = false
                        break
                    }
                }
                if (matched) return true
            }
            return false
        }

        private fun concat(a: IntArray, b: IntArray): IntArray {
            if (a.isEmpty()) return b
            if (b.isEmpty()) return a
            val out = IntArray(a.size + b.size)
            System.arraycopy(a, 0, out, 0, a.size)
            System.arraycopy(b, 0, out, a.size, b.size)
            return out
        }

        private fun absDiff(a: Long, b: Long): Long = if (a >= b) a - b else b - a
        private fun isAsciiAlphaNum(cp: Int): Boolean =
            cp in '0'.code..'9'.code || cp in 'a'.code..'z'.code || cp in 'A'.code..'Z'.code
    }
}

/**
 * Serialized owner combining [TranscriptCursor] and synchronous Partial-level barge-in handling.
 *
 * Guarantees RFC-v2 §4.3 race closure: when a partial stop phrase matches, `shouldHandlePartialStop`
 * is evaluated, `cursor.commitLivePartial(token)` advances `committed`, and `onEmergencyStop` bumps
 * `sessionEpoch` — **all under the same lock before the next ASR packet can enter**.
 */
class VoiceTranscriptProcessor(
    val cursor: TranscriptCursor = TranscriptCursor(),
    private val sanitizer: VoiceTextSanitizer = DefaultVoiceTextSanitizer,
    private val shouldHandlePartialStop: (stopPhrase: String, token: Long, onsetNanos: Long) -> Boolean = { _, _, _ -> false },
    private val onEmergencyStop: (stopPhrase: String, token: Long, onsetNanos: Long) -> Unit = { _, _, _ -> },
    private val shouldHandleTtsOnlyStop: (stopPhrase: String, partial: Boolean) -> Boolean = { _, _ -> false },
    private val onTtsOnlyStop: (stopPhrase: String, partial: Boolean) -> Unit = { _, _ -> },
) {
    data class ProcessedResult(
        val clauses: List<TranscriptCursor.Clause>,
        val partialStop: VoiceEvent.PartialStop?,
        val livePartial: VoiceEvent.LivePartial?,
    )

    private val lock = Any()

    fun process(
        packet: SpeechPacket,
        settled: Boolean = false,
        onsetNanos: Long = 0L,
        timestampNanos: Long = onsetNanos,
    ): ProcessedResult {
        var triggeredStop: VoiceEvent.PartialStop? = null
        var emittedPartial: VoiceEvent.LivePartial? = null
        val clauses: List<TranscriptCursor.Clause>
        // Evaluate stop eligibility outside cursor lock first to prevent re-entrant lock inversions.
        var candidateStopPhrase: String? = null
        var candidateStopToken = 0L
        var candidateTtsOnlyPartial: String? = null
        var candidateTtsOnlyToken = 0L
        synchronized(lock) {
            val update = cursor.update(packet, settled)
            clauses = update.clauses
            val live = update.livePartial
            val token = update.livePartialToken
            if (live != null) {
                val cleanedLive = sanitizer.stripInvisibleChars(live)
                if (SpeechBargeIn.isStop(cleanedLive, partial = true)) {
                    candidateStopPhrase = cleanedLive
                    candidateStopToken = token
                } else if (SpeechBargeIn.isTtsOnlyStop(cleanedLive, partial = true)) {
                    candidateTtsOnlyPartial = cleanedLive
                    candidateTtsOnlyToken = token
                } else {
                    emittedPartial = VoiceEvent.LivePartial(
                        tail = live,
                        token = token,
                        timestampNanos = timestampNanos,
                    )
                }
            }
        }

        val filteredClauses = if (clauses.isEmpty()) {
            clauses
        } else {
            val kept = ArrayList<TranscriptCursor.Clause>(clauses.size)
            for (clause in clauses) {
                val cleanedClause = sanitizer.stripInvisibleChars(clause.text)
                if (SpeechBargeIn.isTtsOnlyStop(cleanedClause, partial = false) &&
                    shouldHandleTtsOnlyStop(cleanedClause, false)
                ) {
                    onTtsOnlyStop(cleanedClause, false)
                } else {
                    kept.add(clause)
                }
            }
            kept
        }

        val stopPhrase = candidateStopPhrase
        if (stopPhrase != null) {
            val accepted = shouldHandlePartialStop(stopPhrase, candidateStopToken, onsetNanos)
            val committed = if (accepted) {
                synchronized(lock) {
                    cursor.commitLivePartial(candidateStopToken)
                }
            } else {
                false
            }
            if (committed) {
                // Invoke external emergency-stop callback strictly outside the cursor lock.
                onEmergencyStop(stopPhrase, candidateStopToken, onsetNanos)
                triggeredStop = VoiceEvent.PartialStop(
                    stopPhrase = stopPhrase,
                    token = candidateStopToken,
                    timestampNanos = timestampNanos,
                )
            } else {
                emittedPartial = VoiceEvent.LivePartial(
                    tail = stopPhrase,
                    token = candidateStopToken,
                    timestampNanos = timestampNanos,
                )
            }
        } else {
            val ttsStopPhrase = candidateTtsOnlyPartial
            if (ttsStopPhrase != null) {
                val accepted = shouldHandleTtsOnlyStop(ttsStopPhrase, true)
                val committed = if (accepted) {
                    synchronized(lock) {
                        cursor.commitLivePartial(candidateTtsOnlyToken)
                    }
                } else {
                    false
                }
                if (committed) {
                    // Invoke TTS-only stop strictly outside the cursor lock without triggering task abort.
                    onTtsOnlyStop(ttsStopPhrase, true)
                } else {
                    emittedPartial = VoiceEvent.LivePartial(
                        tail = ttsStopPhrase,
                        token = candidateTtsOnlyToken,
                        timestampNanos = timestampNanos,
                    )
                }
            }
        }
        return ProcessedResult(
            clauses = filteredClauses,
            partialStop = triggeredStop,
            livePartial = emittedPartial,
        )
    }

    fun finishPending(): String? = synchronized(lock) { cursor.finishPending() }

    fun commitLivePartial(expectedToken: Long? = null): Boolean = synchronized(lock) {
        cursor.commitLivePartial(expectedToken)
    }

    fun reset() = synchronized(lock) { cursor.reset() }
}
