package com.aircue.android.engine

import com.aircue.android.safety.IntRect
import java.io.BufferedReader
import java.io.InputStreamReader
import java.nio.charset.StandardCharsets
import java.util.LinkedHashMap
import java.util.Locale

/**
 * Candidate text label visible on the current Android surface (from Accessibility or local OCR).
 */
data class VisibleCandidateInput(
    val label: String,
    val source: Source,
    val bounds: IntRect? = null,
    val nodeId: Int? = null,
    val clickable: Boolean = false,
) {
    enum class Source { AX, OCR }
}

/**
 * Ranked phonetic or literal match between a spoken query span and a visible screen label.
 */
data class PhoneticMatch(
    val querySpan: String,
    val label: String,
    val matchKind: MatchKind,
    val distance: Int,
    val source: VisibleCandidateInput.Source,
    val bounds: IntRect? = null,
    val nodeId: Int? = null,
    val clickable: Boolean = false,
    val hasLiteralMatchOnSurface: Boolean = false,
    val homophoneCount: Int = 1,
) {
    enum class MatchKind { EXACT_LITERAL, EXACT_HOMOPHONE, NEAR_HOMOPHONE }

    /**
     * True when the surface has no literal match for [querySpan] and exactly one
     * deduplicated visible homophone/near-homophone candidate.
     */
    val isUniqueHomophone: Boolean
        get() = matchKind != MatchKind.EXACT_LITERAL && !hasLiteralMatchOnSurface && homophoneCount == 1
}

/**
 * Zero-dependency Mandarin phonetic matcher for visual-first homophone grounding,
 * ported 1:1 from macOS `PhoneticMatcher.swift`.
 *
 * Loads `pinyin_cjk.txt` lazily from classpath resources so Android runtime and JVM unit tests
 * behave identically, with a bounded thread-safe 512-entry LRU syllable cache.
 */
object PhoneticMatcher {

    data class MatchResult(
        val matchKind: PhoneticMatch.MatchKind,
        val distance: Int,
    )

    private data class DetailedMatch(
        val matchKind: PhoneticMatch.MatchKind,
        val distance: Int,
        val isFullLabel: Boolean,
    )

    private const val SYLLABLE_CACHE_LIMIT = 512
    private const val PINYIN_RESOURCE_NAME = "pinyin_cjk.txt"

    private val pinyinTable: Map<Int, String> by lazy { loadPinyinTable() }

    private val cacheLock = Any()
    private val syllableCache = object : LinkedHashMap<String, List<String>>(64, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, List<String>>?): Boolean =
            size > SYLLABLE_CACHE_LIMIT
    }

    /** Pure Chinese syntax wrappers stripped when extracting query spans (zero app/domain names). */
    private val multiCharWrappers: List<String> = listOf(
        "帮我", "请你", "给我", "里面", "搜索", "搜一下", "查找",
        "发给", "发送给", "发送", "发消息", "发一条", "发个",
        "打开", "点开", "点击", "播放", "进入", "切换", "选择",
        "一下", "一个", "这个", "那个",
    )

    private val singleCharWrappers: Set<Char> = setOf(
        '给', '请', '在', '里', '找', '搜', '发', '点', '看', '把',
        '去', '到', '的', '了', '吗', '吧', '啊', '呢',
    )

    private val syntaxStopwords: Set<String> = buildSet {
        addAll(multiCharWrappers)
        addAll(
            listOf(
                "给", "帮我", "请", "在", "里", "里面", "打开", "找", "搜", "搜索",
                "发", "发给", "点击", "点", "点开", "播放", "看", "进入", "切换", "选择", "把",
                "一下", "一个", "这个", "那个", "消息", "内容",
            )
        )
    }

    /** Classic Mandarin Pinyin initials (longest first for unambiguous splitting). */
    private val pinyinInitials: List<String> = listOf(
        "zh", "ch", "sh",
        "b", "p", "m", "f", "d", "t", "n", "l",
        "g", "k", "h", "j", "q", "x",
        "r", "z", "c", "s", "y", "w",
    )

    private val fuzzyOnsetPairs: Set<String> = setOf(
        "zh|z", "z|zh",
        "ch|c", "c|ch",
        "sh|s", "s|sh",
        "n|l", "l|n",
        "f|h", "h|f",
        "r|l", "l|r",
    )

    private val fuzzyCodaPairs: Set<String> = setOf(
        "in|ing", "ing|in",
        "en|eng", "eng|en",
        "an|ang", "ang|an",
        "ian|iang", "iang|ian",
    )

    private val explicitOverrideTokens: List<String> = listOf(
        "不是", "字旁", "偏旁", "部首", "去搜", "搜索框", "帮我搜", "搜一下", "帮我搜索", "搜索一下",
    )

    private val polyphonicOverrides: Map<Int, List<String>> = mapOf(
        '曾'.code to listOf("ceng", "zeng"),
        '解'.code to listOf("jie", "xie"),
        '单'.code to listOf("dan", "shan"),
        '区'.code to listOf("qu", "ou"),
        '仇'.code to listOf("chou", "qiu"),
        '查'.code to listOf("cha", "zha"),
        '朴'.code to listOf("pu", "piao"),
        '缪'.code to listOf("mou", "miao"),
        '长'.code to listOf("zhang", "chang"),
        '乐'.code to listOf("le", "yue"),
        '重'.code to listOf("zhong", "chong"),
        '任'.code to listOf("ren"),
        '沈'.code to listOf("shen"),
    )

    private val ordinalUnitRegex =
        Regex("""^第[零〇一二两三四五六七八九十百千万亿\d]+[集章回话页行个周年月日号时分秒]$""")
    private val numeralUnitRegex =
        Regex("""^[零〇一二两三四五六七八九十百千万亿\d]+(年|月|日|号|时|分|秒|周|集|章|回|话|页|行|个)$""")
    private val weekdayRegex =
        Regex("""^星期[一二三四五六七日天]$""")
    private val numericDateTimeRegex =
        Regex("""^(?:\d+[年月日号时分秒:\-/.]+)+\d*[年月日号时分秒]?$""")

    private val labelDelimiterChars: Set<Char> =
        "，,。！？!?；;：:、()[]（）【】“”\"'《》<>·•—-|/\\".toSet()

    private val trailingBracketBadgeRegex =
        Regex("""(?:\s*[\(\[（【]\s*\d+\+?\s*[\)\]）】])+\s*$""")

    private val trailingPlusBadgeRegex =
        Regex("""(?:\s*\d+\+)\s*$""")

    /**
     * Detects explicit literal-search or radical/glyph override phrasing so soft guards yield
     * immediately when the user intentionally wants a literal lookup or specifies a glyph.
     */
    fun isExplicitSearchOrGlyphOverride(utterance: String): Boolean {
        val clean = utterance.trim()
        if (clean.isEmpty()) return false
        return explicitOverrideTokens.any { clean.contains(it) }
    }

    /**
     * Normalizes a visible UI label for exact/comparison display:
     * converts fullwidth digits, strips common trailing unread badges such as `(12)`, `（3）`,
     * `[99+]`, and `99+`, removes whitespace/punctuation, and lowercases while preserving core
     * CJK characters and alphanumerics.
     */
    fun normalizeForLabelMatch(raw: String): String {
        if (raw.isEmpty()) return ""
        var work = normalizeDigits(raw).trim()
        while (true) {
            val next = work
                .replace(trailingBracketBadgeRegex, "")
                .replace(trailingPlusBadgeRegex, "")
                .trim()
            if (next == work) break
            work = next
        }
        val sb = StringBuilder(work.length)
        var i = 0
        while (i < work.length) {
            val cp = work.codePointAt(i)
            val charCount = Character.charCount(cp)
            if (isHanCodePoint(cp) || Character.isLetterOrDigit(cp)) {
                sb.append(String(Character.toChars(cp)).lowercase(Locale.ROOT))
            }
            i += charCount
        }
        return sb.toString()
    }

    /**
     * Converts text into tone-stripped lowercase Pinyin syllables backed by a 512-entry LRU cache.
     * Characters absent from `pinyin_cjk.txt` are preserved as lowercased characters without throwing.
     */
    fun pinyinSyllables(text: String): List<String> {
        val clean = text.trim()
        if (clean.isEmpty()) return emptyList()
        synchronized(cacheLock) {
            syllableCache[clean]?.let { return it }
        }
        val out = ArrayList<String>(clean.length)
        var i = 0
        while (i < clean.length) {
            val cp = clean.codePointAt(i)
            val charCount = Character.charCount(cp)
            if (!Character.isWhitespace(cp)) {
                val mapped = pinyinTable[cp]
                if (mapped != null) {
                    out.add(mapped)
                } else {
                    out.add(String(Character.toChars(cp)).lowercase(Locale.ROOT))
                }
            }
            i += charCount
        }
        val immutable = out.toList()
        synchronized(cacheLock) {
            syllableCache[clean] = immutable
        }
        return immutable
    }

    /** Splits a tone-stripped lowercase Pinyin syllable into `(onset, rime)`. */
    fun splitSyllable(syllable: String): Pair<String, String> {
        val lower = syllable.lowercase(Locale.ROOT)
        for (onset in pinyinInitials) {
            if (lower.startsWith(onset)) {
                return onset to lower.substring(onset.length)
            }
        }
        return "" to lower
    }

    /**
     * Classic Mandarin fuzzy onset/coda equivalence:
     * `zh|z, ch|c, sh|s, n|l, f|h, r|l` and `in|ing, en|eng, an|ang, ian|iang`.
     */
    fun isClassicFuzzySyllablePair(a: String, b: String): Boolean {
        if (a == b) return true
        val (lhsOnset, lhsRime) = splitSyllable(a)
        val (rhsOnset, rhsRime) = splitSyllable(b)
        val onsetMatch = lhsOnset == rhsOnset || "$lhsOnset|$rhsOnset" in fuzzyOnsetPairs
        val rimeMatch = lhsRime == rhsRime || "$lhsRime|$rhsRime" in fuzzyCodaPairs
        return onsetMatch && rimeMatch
    }

    /** True when two syllables share the exact same rime vowel nucleus (e.g. `qiu` & `xiu`). */
    fun sharesRimeNucleus(a: String, b: String): Boolean {
        val (_, lhsRime) = splitSyllable(a)
        val (_, rhsRime) = splitSyllable(b)
        return lhsRime.isNotEmpty() && lhsRime == rhsRime
    }

    /**
     * Extracts deduplicated 2..8-code-point candidate query spans from a spoken utterance after
     * stripping generic Chinese syntax wrappers (zero app/domain hardcoding).
     */
    fun extractQuerySpans(utterance: String): List<String> {
        val cleanedGoal = normalizeDigits(utterance).trim()
        if (cleanedGoal.isEmpty()) return emptyList()

        val spans = ArrayList<String>()
        val seen = HashSet<String>()

        fun consider(raw: String) {
            val trimmed = raw.trim()
            val len = codePointCount(trimmed)
            if (len !in 2..8) return
            if (trimmed in syntaxStopwords) return
            if (isPureNumericDateOrSymbol(trimmed)) return
            val key = trimmed.lowercase(Locale.ROOT)
            if (seen.add(key)) {
                spans.add(trimmed)
            }
        }

        val chunks = splitByDelimiters(cleanedGoal)
        for (chunk in chunks) {
            // Pass 1: preserve intact boundaries (protects names containing wrapper chars like "马里奥").
            val stripped = stripBoundaryWrappers(chunk)
            consider(stripped)
            if (stripped != chunk) {
                consider(chunk)
            }

            // Pass 2: split embedded clause wrappers (handles "给陈涛发个消息", "把文件发给陈涛").
            for (piece in splitOnSyntaxWrappers(chunk)) {
                val cleanPiece = stripBoundaryWrappers(piece)
                consider(cleanPiece)
                // Pass 3: trailing 2..4 Han object spans for long unpunctuated Han tails.
                if (codePointCount(cleanPiece) > 8 && isAllHan(cleanPiece)) {
                    val cps = codePointsOf(cleanPiece)
                    for (len in listOf(4, 3, 2)) {
                        consider(substringFromCodePoints(cps, cps.size - len, cps.size))
                    }
                }
            }
        }
        return spans
    }

    /**
     * Compares a single query span against a single visible candidate label.
     * Returns `null` if excluded (length out of range, numeric/date noise, or digit mismatch).
     */
    fun compare(query: String, candidate: String): MatchResult? {
        val detailed = compareDetailed(query, candidate) ?: return null
        return MatchResult(detailed.matchKind, detailed.distance)
    }

    private fun compareDetailed(query: String, candidate: String): DetailedMatch? {
        val q = normalizeDigits(query).trim()
        val l = normalizeDigits(candidate).trim()
        val qLen = codePointCount(q)
        val lLen = codePointCount(l)
        if (qLen !in 2..8 || lLen !in 2..20) return null

        // 1. Strict exclusion for pure numeric / date / symbol tokens (before literal shortcut).
        if (isPureNumericDateOrSymbol(q) || isPureNumericDateOrSymbol(l)) return null

        // 2. Exact literal match (full label, delimiter-separated token, or >=3-char substring).
        val qLower = q.lowercase(Locale.ROOT)
        val lLower = l.lowercase(Locale.ROOT)
        if (qLower == lLower) {
            return DetailedMatch(PhoneticMatch.MatchKind.EXACT_LITERAL, 0, isFullLabel = true)
        }
        val tokens = splitByDelimiters(l)
        if (tokens.any { it.lowercase(Locale.ROOT) == qLower }) {
            return DetailedMatch(PhoneticMatch.MatchKind.EXACT_LITERAL, 0, isFullLabel = false)
        }
        val qDigits = extractDigits(q)
        val lDigits = extractDigits(l)
        if (qLen >= 3 && lLower.contains(qLower) && (qDigits == lDigits || qDigits.isEmpty())) {
            return DetailedMatch(PhoneticMatch.MatchKind.EXACT_LITERAL, 0, isFullLabel = false)
        }

        // 3. Digit mismatches must be excluded.
        if (qDigits.isNotEmpty()) {
            // When query contains digits, digits and non-Han skeleton must match identically with distance == 0.
            if (qDigits != lDigits) return null
            if (nonHanSkeleton(q) != nonHanSkeleton(l)) return null
            val qHan = hanOnly(q)
            val lHan = hanOnly(l)
            val qHanLen = codePointCount(qHan)
            if (qHanLen < 2 || qHanLen != codePointCount(lHan)) return null
            val hit = comparePureHan(qHan, lHan) ?: return null
            return if (hit.distance == 0) {
                DetailedMatch(hit.matchKind, 0, isFullLabel = true)
            } else {
                null
            }
        }

        // 3. Pure Han phonetic matching (full label, delimiter tokens, and bounded Han windows).
        if (!isAllHan(q)) return null

        // 3a. Direct full-label match when candidate is pure Han of equal length.
        if (isAllHan(l) && lLen == qLen) {
            val hit = comparePureHan(q, l) ?: return null
            return DetailedMatch(hit.matchKind, hit.distance, isFullLabel = true)
        }

        var best: DetailedMatch? = null

        fun record(next: DetailedMatch) {
            val current = best
            if (current == null) {
                best = next
                return
            }
            val nextRank = matchKindRank(next.matchKind)
            val curRank = matchKindRank(current.matchKind)
            if (nextRank < curRank ||
                (nextRank == curRank && next.distance < current.distance) ||
                (nextRank == curRank && next.distance == current.distance && next.isFullLabel && !current.isFullLabel)
            ) {
                best = next
            }
        }

        // 3b. Evaluate delimiter-separated tokens independently (timestamps like "陈韬 18:30" never poison "陈韬").
        for (token in tokens) {
            if (extractDigits(token).isNotEmpty() || isPureNumericDateOrSymbol(token)) continue
            for (run in extractHanRuns(token)) {
                val cps = codePointsOf(run)
                if (cps.size !in qLen..20) continue
                if (cps.size == qLen) {
                    val hit = comparePureHan(q, run) ?: continue
                    record(DetailedMatch(hit.matchKind, hit.distance, isFullLabel = (token == l && run == l)))
                    continue
                }
                // For 2-char names inside long runs (>6 chars), restrict to prefix window to avoid prose false hits.
                val maxStart = if (qLen == 2 && cps.size > 6) 0 else cps.size - qLen
                for (start in 0..maxStart) {
                    val window = substringFromCodePoints(cps, start, start + qLen)
                    val hit = comparePureHan(q, window) ?: continue
                    record(DetailedMatch(hit.matchKind, hit.distance, isFullLabel = false))
                }
            }
        }
        return best
    }

    /**
     * Matches extracted query spans from [utterance] against deduplicated [candidates],
     * returning up to [maxResults] ranked matches with surface-level literal & homophone counts.
     */
    fun findBestMatches(
        utterance: String,
        candidates: List<VisibleCandidateInput>,
        maxResults: Int = 6,
    ): List<PhoneticMatch> {
        val clean = normalizeDigits(utterance).trim()
        if (clean.isEmpty() || candidates.isEmpty() || maxResults <= 0) return emptyList()

        val spans = ArrayList<String>()
        val seenSpans = HashSet<String>()
        val cleanLen = codePointCount(clean)
        if (cleanLen in 2..8 && !isPureNumericDateOrSymbol(clean)) {
            if (seenSpans.add(clean.lowercase(Locale.ROOT))) {
                spans.add(clean)
            }
        }
        for (extracted in extractQuerySpans(clean)) {
            if (seenSpans.add(extracted.lowercase(Locale.ROOT))) {
                spans.add(extracted)
            }
        }
        if (spans.isEmpty()) return emptyList()

        val deduped = deduplicateCandidates(candidates)
        if (deduped.isEmpty()) return emptyList()

        data class RawHit(
            val querySpan: String,
            val candidate: VisibleCandidateInput,
            val kind: PhoneticMatch.MatchKind,
            val distance: Int,
            val isFullLabel: Boolean,
            val hasLiteralMatchOnSurface: Boolean,
            val homophoneCount: Int,
        )

        val allHits = ArrayList<RawHit>()

        for (span in spans) {
            val spanMatches = ArrayList<Triple<VisibleCandidateInput, DetailedMatch, String>>()
            var hasLiteral = false
            val homophoneLabels = HashSet<String>()

            for (candidate in deduped) {
                val result = compareDetailed(span, candidate.label) ?: continue
                val key = candidate.label.lowercase(Locale.ROOT)
                if (result.matchKind == PhoneticMatch.MatchKind.EXACT_LITERAL) {
                    hasLiteral = true
                } else {
                    homophoneLabels.add(key)
                }
                spanMatches.add(Triple(candidate, result, key))
            }

            val homophoneCount = homophoneLabels.size
            for ((candidate, result, _) in spanMatches) {
                val countForHit = if (result.matchKind == PhoneticMatch.MatchKind.EXACT_LITERAL) {
                    homophoneCount
                } else {
                    maxOf(1, homophoneCount)
                }
                allHits.add(
                    RawHit(
                        querySpan = span,
                        candidate = candidate,
                        kind = result.matchKind,
                        distance = result.distance,
                        isFullLabel = result.isFullLabel,
                        hasLiteralMatchOnSurface = hasLiteral,
                        homophoneCount = countForHit,
                    )
                )
            }
        }

        if (allHits.isEmpty()) return emptyList()

        fun priorityTier(hit: RawHit): Int = when (hit.kind) {
            PhoneticMatch.MatchKind.EXACT_HOMOPHONE -> if (hit.hasLiteralMatchOnSurface) 2 else 0
            PhoneticMatch.MatchKind.EXACT_LITERAL -> 1
            PhoneticMatch.MatchKind.NEAR_HOMOPHONE -> if (hit.hasLiteralMatchOnSurface) 4 else 3
        }

        val sorted = allHits.sortedWith { a, b ->
            val tierCmp = priorityTier(a).compareTo(priorityTier(b))
            if (tierCmp != 0) return@sortedWith tierCmp
            if (a.isFullLabel != b.isFullLabel) return@sortedWith if (a.isFullLabel) -1 else 1
            val spanLenCmp = codePointCount(b.querySpan).compareTo(codePointCount(a.querySpan))
            if (spanLenCmp != 0) return@sortedWith spanLenCmp
            val distCmp = a.distance.compareTo(b.distance)
            if (distCmp != 0) return@sortedWith distCmp
            if (a.candidate.source != b.candidate.source) {
                return@sortedWith if (a.candidate.source == VisibleCandidateInput.Source.AX) -1 else 1
            }
            val labelLenCmp = codePointCount(a.candidate.label).compareTo(codePointCount(b.candidate.label))
            if (labelLenCmp != 0) return@sortedWith labelLenCmp
            a.candidate.label.compareTo(b.candidate.label)
        }

        val results = ArrayList<PhoneticMatch>(minOf(maxResults, sorted.size))
        val emittedLabels = HashSet<String>()
        for (hit in sorted) {
            val labelKey = hit.candidate.label.lowercase(Locale.ROOT)
            if (!emittedLabels.add(labelKey)) continue
            results.add(
                PhoneticMatch(
                    querySpan = hit.querySpan,
                    label = hit.candidate.label,
                    matchKind = hit.kind,
                    distance = hit.distance,
                    source = hit.candidate.source,
                    bounds = hit.candidate.bounds,
                    nodeId = hit.candidate.nodeId,
                    clickable = hit.candidate.clickable,
                    hasLiteralMatchOnSurface = hit.hasLiteralMatchOnSurface,
                    homophoneCount = hit.homophoneCount,
                )
            )
            if (results.size >= maxResults) break
        }
        return results
    }

    // MARK: - Core Han Phonetic Rules

    private fun comparePureHan(query: String, target: String): MatchResult? {
        val qLen = codePointCount(query)
        val tLen = codePointCount(target)
        if (qLen != tLen || qLen < 2) return null
        if (query == target) {
            return MatchResult(PhoneticMatch.MatchKind.EXACT_LITERAL, 0)
        }
        val qOpts = syllableOptionsFor(query)
        val tOpts = syllableOptionsFor(target)
        if (qOpts.size != qLen || tOpts.size != qLen) return null

        val mismatchIndices = ArrayList<Int>(qLen)
        for (idx in 0 until qLen) {
            if (!anySyllablePairMatches(qOpts[idx], tOpts[idx]) { a, b -> a == b }) {
                mismatchIndices.add(idx)
            }
        }
        if (mismatchIndices.isEmpty()) {
            return MatchResult(PhoneticMatch.MatchKind.EXACT_HOMOPHONE, 0)
        }

        // 2-char Han span: ONLY EXACT_HOMOPHONE (distance == 0). No 1-char edit noise.
        if (qLen == 2) return null

        // 3-char Han span: at most 1 syllable differing in classic fuzzy onset/coda table.
        if (qLen == 3) {
            if (mismatchIndices.size != 1) return null
            val idx = mismatchIndices[0]
            return if (anySyllablePairMatches(qOpts[idx], tOpts[idx], ::isClassicFuzzySyllablePair)) {
                MatchResult(PhoneticMatch.MatchKind.NEAR_HOMOPHONE, 1)
            } else {
                null
            }
        }

        // >= 4-char Han span: >= 75% exact syllables + at most 1 differing syllable matching
        // either classic fuzzy onset/coda OR exact same rime vowel nucleus.
        val exactCount = qLen - mismatchIndices.size
        if (mismatchIndices.size != 1 || exactCount * 4 < qLen * 3) return null
        val idx = mismatchIndices[0]
        return if (anySyllablePairMatches(qOpts[idx], tOpts[idx]) { a, b ->
                isClassicFuzzySyllablePair(a, b) || sharesRimeNucleus(a, b)
            }
        ) {
            MatchResult(PhoneticMatch.MatchKind.NEAR_HOMOPHONE, 1)
        } else {
            null
        }
    }

    private fun syllableOptionsFor(text: String): List<List<String>> {
        val out = ArrayList<List<String>>(text.length)
        var i = 0
        while (i < text.length) {
            val cp = text.codePointAt(i)
            val charCount = Character.charCount(cp)
            if (!Character.isWhitespace(cp)) {
                val override = polyphonicOverrides[cp]
                if (override != null) {
                    out.add(override)
                } else {
                    val mapped = pinyinTable[cp]
                    out.add(listOf(mapped ?: String(Character.toChars(cp)).lowercase(Locale.ROOT)))
                }
            }
            i += charCount
        }
        return out
    }

    private inline fun anySyllablePairMatches(
        lhs: List<String>,
        rhs: List<String>,
        predicate: (String, String) -> Boolean,
    ): Boolean {
        for (a in lhs) {
            for (b in rhs) {
                if (predicate(a, b)) return true
            }
        }
        return false
    }

    // MARK: - Candidate & Text Helpers

    private fun deduplicateCandidates(raw: List<VisibleCandidateInput>): List<VisibleCandidateInput> {
        val indexByKey = HashMap<String, Int>(raw.size)
        val out = ArrayList<VisibleCandidateInput>(raw.size)
        for (item in raw) {
            val label = item.label.trim()
            if (codePointCount(label) !in 2..20) continue
            val key = label.lowercase(Locale.ROOT)
            val normalizedItem = item.copy(label = label)
            val existingIdx = indexByKey[key]
            if (existingIdx != null) {
                val existing = out[existingIdx]
                val preferNew =
                    (existing.bounds == null && normalizedItem.bounds != null) ||
                        (existing.source == VisibleCandidateInput.Source.OCR &&
                            normalizedItem.source == VisibleCandidateInput.Source.AX &&
                            normalizedItem.bounds != null) ||
                        (existing.nodeId == null && normalizedItem.nodeId != null) ||
                        (!existing.clickable && normalizedItem.clickable &&
                            normalizedItem.bounds != null &&
                            normalizedItem.source == existing.source)
                if (preferNew) {
                    out[existingIdx] = normalizedItem
                }
            } else {
                indexByKey[key] = out.size
                out.add(normalizedItem)
            }
        }
        return out
    }

    private fun matchKindRank(kind: PhoneticMatch.MatchKind): Int = when (kind) {
        PhoneticMatch.MatchKind.EXACT_LITERAL -> 0
        PhoneticMatch.MatchKind.EXACT_HOMOPHONE -> 1
        PhoneticMatch.MatchKind.NEAR_HOMOPHONE -> 2
    }

    private fun stripBoundaryWrappers(input: String): String {
        var current = input.trim()
        var changed = true
        while (changed && current.isNotEmpty()) {
            changed = false
            for (wrapper in multiCharWrappers) {
                if (current.startsWith(wrapper) && current.length > wrapper.length) {
                    current = current.substring(wrapper.length).trim()
                    changed = true
                }
                if (current.endsWith(wrapper) && current.length > wrapper.length) {
                    current = current.substring(0, current.length - wrapper.length).trim()
                    changed = true
                }
            }
            if (current.length > 1 && current.first() in singleCharWrappers) {
                current = current.substring(1).trim()
                changed = true
            }
            if (current.length > 1 && current.last() in singleCharWrappers) {
                current = current.substring(0, current.length - 1).trim()
                changed = true
            }
        }
        return current
    }

    private fun splitOnSyntaxWrappers(input: String): List<String> {
        var work = input
        for (wrapper in multiCharWrappers) {
            work = work.replace(wrapper, " ")
        }
        val out = ArrayList<String>()
        val buffer = StringBuilder()

        fun flushPrimary(piece: String) {
            val trimmed = piece.trim()
            if (trimmed.isEmpty()) return
            val boundaryClean = stripBoundaryWrappers(trimmed)
            if (boundaryClean.isNotEmpty()) out.add(boundaryClean)
            // Only split interior '里' when the span is longer than a typical 2..4 char name
            // so names like "马里奥" stay intact while phrases like "微信里陈涛" still yield both parts.
            if (codePointCount(boundaryClean) > 4 && boundaryClean.contains('里')) {
                for (sub in boundaryClean.split('里')) {
                    val subTrimmed = sub.trim()
                    if (subTrimmed.isNotEmpty()) out.add(subTrimmed)
                }
            }
        }

        for (ch in work) {
            if (ch.isWhitespace() || (ch in singleCharWrappers && ch != '里')) {
                flushPrimary(buffer.toString())
                buffer.setLength(0)
            } else {
                buffer.append(ch)
            }
        }
        flushPrimary(buffer.toString())
        return out
    }

    private fun splitByDelimiters(input: String): List<String> {
        val out = ArrayList<String>()
        val buffer = StringBuilder()
        for (ch in input) {
            if (ch.isWhitespace() || ch in labelDelimiterChars) {
                val trimmed = buffer.toString().trim()
                if (trimmed.isNotEmpty()) out.add(trimmed)
                buffer.setLength(0)
            } else {
                buffer.append(ch)
            }
        }
        val tail = buffer.toString().trim()
        if (tail.isNotEmpty()) out.add(tail)
        return out
    }

    private fun isHanCodePoint(cp: Int): Boolean =
        cp in 0x4E00..0x9FFF ||
            cp in 0x3400..0x4DBF ||
            cp in 0x20000..0x2A6DF ||
            cp in 0xF900..0xFAFF

    private fun isAllHan(text: String): Boolean {
        if (text.isEmpty()) return false
        var i = 0
        while (i < text.length) {
            val cp = text.codePointAt(i)
            if (!isHanCodePoint(cp)) return false
            i += Character.charCount(cp)
        }
        return true
    }

    private fun hanOnly(text: String): String {
        val sb = StringBuilder(text.length)
        var i = 0
        while (i < text.length) {
            val cp = text.codePointAt(i)
            if (isHanCodePoint(cp)) sb.appendCodePoint(cp)
            i += Character.charCount(cp)
        }
        return sb.toString()
    }

    private fun nonHanSkeleton(text: String): String {
        val sb = StringBuilder(text.length)
        var i = 0
        while (i < text.length) {
            val cp = text.codePointAt(i)
            if (!isHanCodePoint(cp)) sb.appendCodePoint(cp)
            i += Character.charCount(cp)
        }
        return sb.toString().lowercase(Locale.ROOT)
    }

    private fun extractHanRuns(text: String): List<String> {
        val runs = ArrayList<String>()
        val current = StringBuilder()
        var i = 0
        while (i < text.length) {
            val cp = text.codePointAt(i)
            if (isHanCodePoint(cp)) {
                current.appendCodePoint(cp)
            } else if (current.isNotEmpty()) {
                runs.add(current.toString())
                current.setLength(0)
            }
            i += Character.charCount(cp)
        }
        if (current.isNotEmpty()) runs.add(current.toString())
        return runs
    }

    private fun normalizeDigits(text: String): String {
        val sb = StringBuilder(text.length)
        var i = 0
        while (i < text.length) {
            val cp = text.codePointAt(i)
            if (cp in 0xFF10..0xFF19) {
                sb.appendCodePoint(cp - 0xFF10 + '0'.code)
            } else {
                sb.appendCodePoint(cp)
            }
            i += Character.charCount(cp)
        }
        return sb.toString()
    }

    private fun extractDigits(text: String): String {
        val sb = StringBuilder()
        for (ch in text) {
            if (ch in '0'..'9') sb.append(ch)
        }
        return sb.toString()
    }

    private fun isPureNumericDateOrSymbol(text: String): Boolean {
        if (text.isEmpty()) return true
        var hasLetterOrHan = false
        var i = 0
        while (i < text.length) {
            val cp = text.codePointAt(i)
            if (isHanCodePoint(cp) || cp in 'A'.code..'Z'.code || cp in 'a'.code..'z'.code) {
                hasLetterOrHan = true
                break
            }
            i += Character.charCount(cp)
        }
        if (!hasLetterOrHan) return true
        val compact = text.trim()
        return ordinalUnitRegex.matches(compact) ||
            numeralUnitRegex.matches(compact) ||
            weekdayRegex.matches(compact) ||
            numericDateTimeRegex.matches(compact)
    }

    private fun codePointCount(text: String): Int = text.codePointCount(0, text.length)

    private fun codePointsOf(text: String): IntArray {
        val count = codePointCount(text)
        val out = IntArray(count)
        var idx = 0
        var i = 0
        while (i < text.length) {
            val cp = text.codePointAt(i)
            out[idx++] = cp
            i += Character.charCount(cp)
        }
        return out
    }

    private fun substringFromCodePoints(cps: IntArray, start: Int, end: Int): String {
        val sb = StringBuilder(end - start)
        for (i in start until end) {
            sb.appendCodePoint(cps[i])
        }
        return sb.toString()
    }

    private fun loadPinyinTable(): Map<Int, String> {
        val stream = PhoneticMatcher::class.java.classLoader?.getResourceAsStream(PINYIN_RESOURCE_NAME)
            ?: PhoneticMatcher::class.java.getResourceAsStream("/$PINYIN_RESOURCE_NAME")
            ?: return emptyMap()
        val table = HashMap<Int, String>(22_000)
        stream.use { input ->
            BufferedReader(InputStreamReader(input, StandardCharsets.UTF_8)).useLines { lines ->
                for (rawLine in lines) {
                    val line = rawLine.trim()
                    if (line.isEmpty()) continue
                    val colon = line.indexOf(':')
                    if (colon <= 0 || colon >= line.lastIndex) continue
                    val syllable = line.substring(0, colon).trim().lowercase(Locale.ROOT)
                    if (syllable.isEmpty()) continue
                    val chars = line.substring(colon + 1)
                    var i = 0
                    while (i < chars.length) {
                        val cp = chars.codePointAt(i)
                        table.putIfAbsent(cp, syllable)
                        i += Character.charCount(cp)
                    }
                }
            }
        }
        return table
    }
}
