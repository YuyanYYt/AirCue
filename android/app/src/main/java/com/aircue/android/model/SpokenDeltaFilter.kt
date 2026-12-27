package com.aircue.android.model

/**
 * Filters streaming model text into speakable Chinese/English prose chunks while suppressing
 * `<think>...</think>` blocks, JSON objects/arrays, fenced code blocks, and Action DSL lines.
 * Pure Kotlin port of AirCue `SpokenDeltaFilter`.
 */
class SpokenDeltaFilter {
    private val pendingLine = StringBuilder()
    private val emittedBuffer = StringBuilder()
    private var suppressing = false
    private var inThinkBlock = false
    private val thinkTagBuffer = StringBuilder()
    private var inSpeakLineContinuation = false
    private val currentSpeakLineBuffer = StringBuilder()
    private var currentSpeakLineDrained = false
    private val pendingSpeakTexts = mutableListOf<String>()
    private val _drainedSpeakTexts = mutableListOf<String>()

    val drainedSpeakTexts: List<String> get() = _drainedSpeakTexts

    fun push(delta: String) {
        if (delta.isEmpty() || suppressing) return
        val cleaned = stripThinkChunks(delta)
        if (cleaned.isEmpty()) return
        pendingLine.append(cleaned)
        processPending(flushTail = false)
    }

    fun finish() {
        if (!inThinkBlock && thinkTagBuffer.isNotEmpty() && !suppressing) {
            pendingLine.append(thinkTagBuffer)
        }
        thinkTagBuffer.setLength(0)
        if (suppressing) {
            pendingLine.setLength(0)
            return
        }
        processPending(flushTail = true)
    }

    fun drain(): String? {
        if (emittedBuffer.isEmpty()) return null
        val out = emittedBuffer.toString()
        emittedBuffer.setLength(0)
        if (inSpeakLineContinuation) {
            currentSpeakLineDrained = true
        }
        if (pendingSpeakTexts.isNotEmpty()) {
            _drainedSpeakTexts.addAll(pendingSpeakTexts)
            pendingSpeakTexts.clear()
        }
        return out
    }

    fun consumeMatchingSpeakLine(text: String): Boolean {
        val target = text.trim()
        if (target.isEmpty()) return false
        val idx = _drainedSpeakTexts.indexOf(target)
        if (idx >= 0) {
            _drainedSpeakTexts.removeAt(idx)
            return true
        }
        return false
    }

    private fun stripThinkChunks(input: String): String {
        val out = StringBuilder(input.length)
        for (ch in input) {
            if (!inThinkBlock) {
                if (thinkTagBuffer.isEmpty()) {
                    if (ch == '<') thinkTagBuffer.append('<') else out.append(ch)
                } else {
                    thinkTagBuffer.append(ch)
                    val lower = thinkTagBuffer.toString().lowercase()
                    when {
                        lower == "<think>" -> {
                            inThinkBlock = true
                            thinkTagBuffer.setLength(0)
                        }
                        !"<think>".startsWith(lower) -> {
                            if (ch == '<') {
                                out.append(thinkTagBuffer, 0, thinkTagBuffer.length - 1)
                                thinkTagBuffer.setLength(0)
                                thinkTagBuffer.append('<')
                            } else {
                                out.append(thinkTagBuffer)
                                thinkTagBuffer.setLength(0)
                            }
                        }
                    }
                }
            } else {
                if (thinkTagBuffer.isEmpty()) {
                    if (ch == '<') thinkTagBuffer.append('<')
                } else {
                    thinkTagBuffer.append(ch)
                    val lower = thinkTagBuffer.toString().lowercase()
                    when {
                        lower == "</think>" -> {
                            inThinkBlock = false
                            thinkTagBuffer.setLength(0)
                        }
                        !"</think>".startsWith(lower) -> {
                            thinkTagBuffer.setLength(0)
                            if (ch == '<') thinkTagBuffer.append('<')
                        }
                    }
                }
            }
        }
        return out.toString()
    }

    private fun processPending(flushTail: Boolean) {
        while (pendingLine.isNotEmpty()) {
            val nl = pendingLine.indexOf('\n')
            if (nl >= 0) {
                val line = pendingLine.substring(0, nl + 1)
                pendingLine.delete(0, nl + 1)
                if (!handleCompletedOrSegment(line)) return
                continue
            }
            val trimmedLeft = pendingLine.toString().trimStart()
            if (trimmedLeft.startsWith('{') || trimmedLeft.startsWith('[') || trimmedLeft.startsWith('`')) {
                suppressing = true
                pendingLine.setLength(0)
                return
            }
            if (!flushTail) {
                val last = pendingLine[pendingLine.length - 1]
                if (last in CLAUSE_PUNCTUATION) {
                    if (inSpeakLineContinuation) {
                        emittedBuffer.append(pendingLine)
                        currentSpeakLineBuffer.append(pendingLine)
                        pendingLine.setLength(0)
                    } else {
                        val lower = trimmedLeft.lowercase()
                        if (isSpeakLine(lower)) {
                            val stripped = stripSpeakPrefix(trimmedLeft)
                            inSpeakLineContinuation = true
                            currentSpeakLineDrained = false
                            currentSpeakLineBuffer.setLength(0)
                            currentSpeakLineBuffer.append(stripped)
                            emittedBuffer.append(stripped)
                            pendingLine.setLength(0)
                        } else if (!isDslPrefix(lower, completeLine = false) && !mightBeDslPrefix(lower)) {
                            emittedBuffer.append(pendingLine)
                            pendingLine.setLength(0)
                        }
                    }
                }
                return
            }
            val segment = pendingLine.toString()
            pendingLine.setLength(0)
            handleCompletedOrSegment(segment)
        }
    }

    private fun handleCompletedOrSegment(segment: String): Boolean {
        if (inSpeakLineContinuation) {
            inSpeakLineContinuation = false
            emittedBuffer.append(segment)
            currentSpeakLineBuffer.append(segment)
            val spoken = currentSpeakLineBuffer.toString().trim()
            val wasDrained = currentSpeakLineDrained
            currentSpeakLineBuffer.setLength(0)
            currentSpeakLineDrained = false
            if (spoken.isNotEmpty()) {
                if (wasDrained) _drainedSpeakTexts.add(spoken) else pendingSpeakTexts.add(spoken)
            }
            return true
        }
        val trimmedLeft = segment.trimStart()
        if (trimmedLeft.isEmpty()) return true
        if (trimmedLeft.startsWith('{') || trimmedLeft.startsWith('[') || trimmedLeft.startsWith('`')) {
            suppressing = true
            pendingLine.setLength(0)
            return false
        }
        val lower = trimmedLeft.lowercase()
        if (isSpeakLine(lower)) {
            val stripped = stripSpeakPrefix(trimmedLeft)
            val spoken = stripped.trim()
            if (spoken.isNotEmpty()) pendingSpeakTexts.add(spoken)
            emittedBuffer.append(stripped)
            return true
        }
        if (isDslPrefix(lower, completeLine = true)) return true
        emittedBuffer.append(segment)
        return true
    }

    companion object {
        private val DSL_VERBS = setOf(
            "move", "click", "click_element", "long_press", "double_click", "right_click",
            "triple_click", "middle_click", "mouse_down", "mousedown",
            "mouse_up", "mouseup", "confirm", "release", "drag", "stroke", "scroll",
            "type", "text", "key", "hotkey", "global_action", "sleep", "wait",
            "inspect", "open", "activate", "close", "search", "done", "ask",
            "draw", "line", "polyline", "circle", "rectangle", "rect", "box",
            "arc", "arrow", "text1", "label", "bg", "background",
            "erase", "selection", "clear", "clearannotations", "clear_annotations"
        )
        private val CLAUSE_PUNCTUATION = setOf('。', '！', '？', '；', '，', '\n', '.', '!', '?', ',')

        fun stripThinkingBlocks(raw: String): String {
            var text = raw
            while (true) {
                val start = text.indexOf("<think>", ignoreCase = true)
                if (start < 0) break
                val end = text.indexOf("</think>", startIndex = start + 7, ignoreCase = true)
                text = if (end >= 0) {
                    text.removeRange(start, end + 8)
                } else {
                    text.substring(0, start)
                }
            }
            return text.trim()
        }

        private fun isSpeakLine(lowerTrimmed: String): Boolean =
            lowerTrimmed.startsWith("speak ") || lowerTrimmed.startsWith("speak:") || lowerTrimmed.startsWith("speak：")

        private fun stripSpeakPrefix(s: String): String {
            val lower = s.lowercase()
            return when {
                lower.startsWith("speak ") -> s.substring(6)
                lower.startsWith("speak:") || lower.startsWith("speak：") -> s.substring(6).trim() + " "
                else -> s
            }
        }

        private fun isCompactScrollOrSleep(word: String): Boolean {
            if (word.startsWith("scroll") && word.length > 6) {
                val first = word[6]
                return first == '+' || first == '-' || first.isDigit()
            }
            if (word.startsWith("sleep") && word.length > 5) {
                return word[5].isDigit()
            }
            return false
        }

        private fun strippedCommandScope(lowerTrimmed: String): Pair<String, Boolean> {
            return when {
                lowerTrimmed.startsWith("computer.") -> lowerTrimmed.substring(9).trimStart() to true
                lowerTrimmed.startsWith("draw ") || lowerTrimmed.startsWith("draw\t") ->
                    lowerTrimmed.substring(4).trimStart() to true
                else -> lowerTrimmed to false
            }
        }

        private fun isDslPrefix(lowerTrimmed: String, completeLine: Boolean): Boolean {
            if (lowerTrimmed.startsWith("```") || lowerTrimmed.startsWith("computer.")) return true
            val (body, scoped) = strippedCommandScope(lowerTrimmed)
            if (body.isEmpty()) return scoped
            val wsIdx = body.indexOfFirst { it.isWhitespace() }
            val firstWord = if (wsIdx >= 0) body.substring(0, wsIdx) else body
            if (isCompactScrollOrSleep(firstWord)) return true
            if (wsIdx >= 0 || completeLine) return firstWord in DSL_VERBS
            return false
        }

        private fun mightBeDslPrefix(lowerTrimmed: String): Boolean {
            if ("```".startsWith(lowerTrimmed) || "computer.".startsWith(lowerTrimmed) || lowerTrimmed.startsWith("computer.")) {
                return true
            }
            val (body, scoped) = strippedCommandScope(lowerTrimmed)
            if (body.isEmpty()) return scoped
            if (body.any { it.isWhitespace() }) return isDslPrefix(lowerTrimmed, completeLine = false)
            if (isCompactScrollOrSleep(body)) return true
            return DSL_VERBS.any { it.startsWith(body) }
        }
    }
}
