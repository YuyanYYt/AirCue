package com.aircue.android.engine

/**
 * Unicode code-point safe string helpers to avoid splitting UTF-16 surrogate pairs
 * (emojis, CJK Extension B+ characters) on Kotlin/JVM.
 */
internal object CodePointUtil {
    fun codePointCount(s: String): Int = s.codePointCount(0, s.length)

    fun takeCodePoints(s: String, maxCodePoints: Int): String {
        if (maxCodePoints <= 0 || s.isEmpty()) return ""
        val total = s.codePointCount(0, s.length)
        if (total <= maxCodePoints) return s
        val endOffset = s.offsetByCodePoints(0, maxCodePoints)
        return s.substring(0, endOffset)
    }

    fun ellipsizeCodePoints(s: String, maxCodePoints: Int): String {
        if (maxCodePoints <= 0) return ""
        val total = s.codePointCount(0, s.length)
        if (total <= maxCodePoints) return s
        if (maxCodePoints <= 3) return takeCodePoints(s, maxCodePoints)
        return takeCodePoints(s, maxCodePoints - 3) + "..."
    }

    fun stripThinkingBlocks(raw: String): String {
        var text = raw
        val openTag = "<think>"
        val closeTag = "</think>"
        while (true) {
            val start = text.indexOf(openTag, ignoreCase = true)
            if (start < 0) break
            val afterOpen = start + openTag.length
            val end = text.indexOf(closeTag, startIndex = afterOpen, ignoreCase = true)
            text = if (end >= 0) {
                text.removeRange(start, end + closeTag.length)
            } else {
                text.substring(0, start)
            }
        }
        return text.trim()
    }

    /**
     * Extracts the outermost balanced `{ ... }` JSON object from reasoning/fenced model replies.
     * String- and escape-aware so braces inside quoted text never break nesting depth.
     */
    fun extractBalancedJsonObject(raw: String): String? {
        var text = stripThinkingBlocks(raw).trim()
        if (text.startsWith("```")) {
            val nl = text.indexOf('\n')
            if (nl >= 0) text = text.substring(nl + 1).trim()
            if (text.endsWith("```")) text = text.dropLast(3).trim()
        }
        val firstBrace = text.indexOf('{')
        if (firstBrace < 0) return null
        var depth = 0
        var inString = false
        var escaped = false
        for (i in firstBrace until text.length) {
            val c = text[i]
            if (inString) {
                when {
                    escaped -> escaped = false
                    c == '\\' -> escaped = true
                    c == '"' -> inString = false
                }
                continue
            }
            when (c) {
                '"' -> inString = true
                '{' -> depth++
                '}' -> {
                    depth--
                    if (depth == 0) return text.substring(firstBrace, i + 1)
                }
            }
        }
        return null
    }
}
