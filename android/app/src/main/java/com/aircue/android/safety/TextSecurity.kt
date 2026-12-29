package com.aircue.android.safety

import java.text.Normalizer
import java.util.Locale

/**
 * Code-point-safe Unicode normalization, invisible/evasion stripping,
 * secret detection/redaction, and untrusted prompt-data sanitization.
 *
 * Hardens macOS `Core/src/lib.rs` by applying NFKC normalization both before
 * and after stripping zero-width, variation-selector, filler, and `Cf` format chars.
 */
object TextSecurity {

    private val SECRET_LITERAL_MARKERS = listOf(
        "sk-ws-",
        "sk-proj-",
        "bearer ",
        "-----begin private key",
        "-----begin rsa private key",
        "-----begin ec private key",
        "-----begin openssh private key",
        "ghp_",
        "gho_",
        "ghu_",
        "ghs_",
        "ghr_",
        "github_pat_",
        "xoxb-",
        "xoxp-",
        "xoxa-",
        "xoxr-",
        "xoxs-",
        "api_key=",
        "access_token=",
        "refresh_token=",
        "id_token=",
        "client_secret=",
        "password=",
        "secret=",
    )

    private val REDACT_REGEXES = listOf(
        Regex("(?i)-----begin [a-z0-9 ]*private key-----[\\s\\S]*?(?:-----end [a-z0-9 ]*private key-----|$)"),
        Regex("(?i)bearer\\s+[A-Za-z0-9._~+/=-]{4,}"),
        Regex("(?i)(?<![A-Za-z0-9_-])eyj[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{3,}\\.[A-Za-z0-9_-]{6,}"),
        Regex("(?i)(?:^|(?<![A-Za-z0-9_-]))(?:sk|ark)-[A-Za-z0-9_.-]{8,}"),
        Regex("(?i)(?:^|(?<![A-Za-z0-9_-]))gh[pousr]_[A-Za-z0-9]{8,}"),
        Regex("(?i)(?:^|(?<![A-Za-z0-9_-]))github_pat_[A-Za-z0-9_]{8,}"),
        Regex("(?i)(?:^|(?<![A-Za-z0-9_-]))xox[baprs]-[A-Za-z0-9-]{8,}"),
        Regex("(?<![A-Za-z0-9_-])AIza[0-9A-Za-z_-]{16,}"),
        Regex("(?i)([\"']?)(api[_-]?key|access[_-]?token|refresh[_-]?token|id[_-]?token|client[_-]?secret|password|secret|token)\\1\\s*[=:]\\s*(?:\"(?:\\\\.|[^\"\\\\])+\"|'(?:\\\\.|[^'\\\\])+'|[^\\s,;\"'&]+)"),
    )

    fun isEvasionChar(cp: Int): Boolean = when (cp) {
        0x00AD, 0x034F, 0x061C,
        in 0x115F..0x1160,
        in 0x17B4..0x17B5,
        in 0x180B..0x180F,
        in 0x200B..0x200F,
        in 0x202A..0x202E,
        in 0x2060..0x206F,
        0x3164,
        in 0xFE00..0xFE0F,
        0xFEFF,
        0xFFA0,
        in 0xE0100..0xE01EF,
        -> true
        else -> Character.getType(cp) == Character.FORMAT.toInt()
    }

    fun isBidiControl(cp: Int): Boolean = when (cp) {
        0x061C, 0x200E, 0x200F,
        in 0x202A..0x202E,
        in 0x2066..0x2069,
        -> true
        else -> false
    }

    fun isLineBreak(cp: Int): Boolean = when (cp) {
        '\r'.code, '\n'.code, 0x000B, 0x000C, 0x0085, 0x2028, 0x2029 -> true
        else -> false
    }

    fun isControlOrLineSep(cp: Int): Boolean {
        val type = Character.getType(cp)
        return type == Character.CONTROL.toInt() || cp in 0x2028..0x202E || cp in 0x2066..0x2069
    }

    fun codePointCount(s: String): Int = s.codePointCount(0, s.length)

    fun truncateCodePoints(s: String, maxCodePoints: Int): String {
        if (maxCodePoints <= 0) return ""
        val total = codePointCount(s)
        if (total <= maxCodePoints) return s
        val endIndex = s.offsetByCodePoints(0, maxCodePoints)
        return s.substring(0, endIndex)
    }

    /** Strips invisible, zero-width, variation-selector, Hangul-filler, and `Cf` format chars. */
    fun stripInvisibleChars(s: String): String {
        if (s.isEmpty()) return s
        val sb = StringBuilder(s.length)
        var i = 0
        while (i < s.length) {
            val cp = s.codePointAt(i)
            val charCount = Character.charCount(cp)
            if (!isEvasionChar(cp)) {
                sb.appendCodePoint(cp)
            }
            i += charCount
        }
        return sb.toString()
    }

    /**
     * Full security canonicalization:
     * strip evasion chars -> NFKC -> strip evasion chars -> lowercase(Locale.ROOT),
     * converting all line breaks to `\n` while preserving line boundaries.
     */
    fun normalizeForSecurity(s: String): String {
        if (s.isEmpty()) return ""
        val first = stripInvisibleChars(s)
        val nfkc = Normalizer.normalize(first, Normalizer.Form.NFKC)
        val second = stripInvisibleChars(nfkc)
        val sb = StringBuilder(second.length)
        var i = 0
        var prevWasCR = false
        while (i < second.length) {
            val cp = second.codePointAt(i)
            val charCount = Character.charCount(cp)
            if (cp == '\r'.code) {
                sb.append('\n')
                prevWasCR = true
            } else if (cp == '\n'.code) {
                if (!prevWasCR) sb.append('\n')
                prevWasCR = false
            } else if (isLineBreak(cp)) {
                sb.append('\n')
                prevWasCR = false
            } else {
                sb.appendCodePoint(cp)
                prevWasCR = false
            }
            i += charCount
        }
        return sb.toString().lowercase(Locale.ROOT)
    }

    /** Matches `Core/src/lib.rs` `clean(s, max)`: non-blank, code-point bounded, no control/bidi chars. */
    fun clean(s: String, maxCodePoints: Int): Boolean {
        if (s.isBlank()) return false
        if (codePointCount(s) > maxCodePoints) return false
        var i = 0
        while (i < s.length) {
            val cp = s.codePointAt(i)
            if (isControlOrLineSep(cp) || isBidiControl(cp)) return false
            // Also reject lone surrogates.
            if (Character.isSurrogate(s[i]) && Character.charCount(cp) == 1) return false
            i += Character.charCount(cp)
        }
        return true
    }

    /** Variant for multiline text inputs allowing `\n`/`\r`/`\t` while keeping secret/bidi/control/surrogate rejection. */
    fun cleanMultiline(s: String, maxCodePoints: Int): Boolean {
        if (s.isBlank()) return false
        if (codePointCount(s) > maxCodePoints) return false
        var i = 0
        while (i < s.length) {
            val cp = s.codePointAt(i)
            val isAllowedWhitespace = cp == '\n'.code || cp == '\r'.code || cp == '\t'.code
            if ((!isAllowedWhitespace && isControlOrLineSep(cp)) || isBidiControl(cp)) return false
            if (Character.isSurrogate(s[i]) && Character.charCount(cp) == 1) return false
            i += Character.charCount(cp)
        }
        return true
    }

    /** Folds line breaks/tabs into single spaces so multi-line summaries/questions pass strict validation. */
    fun foldLineBreaksToSpace(s: String): String {
        val sb = StringBuilder(s.length)
        var i = 0
        var lastWasSpace = false
        while (i < s.length) {
            val cp = s.codePointAt(i)
            if (isLineBreak(cp) || cp == '\t'.code) {
                if (!lastWasSpace) {
                    sb.append(' ')
                    lastWasSpace = true
                }
            } else {
                sb.appendCodePoint(cp)
                lastWasSpace = cp == ' '.code
            }
            i += Character.charCount(cp)
        }
        return sb.toString().trim()
    }

    fun containsSecretAcrossLineBreaks(s: String): Boolean {
        if (containsSecret(s)) return true
        var hasBreak = false
        for (i in s.indices) {
            if (isLineBreak(s[i].code)) {
                hasBreak = true
                break
            }
        }
        if (!hasBreak) return false
        val joined = buildString(s.length) {
            for (i in s.indices) {
                val c = s[i]
                if (!isLineBreak(c.code)) append(c)
            }
        }
        return containsSecret(joined)
    }

    /**
     * Normalizes line breaks for single-line inputs WITHOUT removing non-linebreak control chars or BiDi controls
     * (so `TextSecurity.clean()` still strictly rejects `\u0000`, `\u001B`, `\u202E`, etc.).
     * Leading/trailing line breaks are trimmed; internal line breaks/tabs fold to a single space `' '`
     * to preserve token boundaries for secret detection and avoid gluing words together.
     */
    fun stripLineBreaksForSingleLine(s: String): String {
        val sb = StringBuilder(s.length)
        var i = 0
        var pendingSpace = false
        while (i < s.length) {
            val cp = s.codePointAt(i)
            if (isLineBreak(cp) || cp == '\t'.code) {
                if (sb.isNotEmpty()) {
                    pendingSpace = true
                }
            } else {
                if (pendingSpace) {
                    if (cp != ' '.code && sb.last() != ' ') {
                        sb.append(' ')
                    }
                    pendingSpace = false
                }
                sb.appendCodePoint(cp)
            }
            i += Character.charCount(cp)
        }
        return sb.toString()
    }

    private fun hasPrefixedToken(s: String, prefix: String, minTailLen: Int): Boolean {
        val lower = s.lowercase(Locale.ROOT)
        fun isIdent(c: Char): Boolean = (c in 'a'..'z') || (c in '0'..'9') || c == '_' || c == '-'
        fun isBody(c: Char): Boolean = isIdent(c) || c == '.'
        var i = 0
        while (i + prefix.length <= lower.length) {
            val boundaryOk = i == 0 || !isIdent(lower[i - 1])
            if (boundaryOk && lower.regionMatches(i, prefix, 0, prefix.length)) {
                var j = i + prefix.length
                while (j < lower.length && isBody(lower[j])) {
                    j++
                }
                if (j - (i + prefix.length) >= minTailLen) {
                    return true
                }
            }
            i++
        }
        return false
    }

    /**
     * Detects API keys, bearer tokens, private keys, and credential assignments.
     * Strips evasion chars and applies NFKC first to defeat zero-width / fullwidth smuggling.
     */
    fun containsSecret(s: String): Boolean {
        if (s.isEmpty()) return false
        val norm = normalizeForSecurity(s)
        if (hasPrefixedToken(norm, "sk-", 8) || hasPrefixedToken(norm, "ark-", 8)) {
            return true
        }
        if (hasPrefixedToken(norm, "aiza", 16)) {
            return true
        }
        if (REDACT_REGEXES.any { it.containsMatchIn(norm) }) {
            return true
        }
        return SECRET_LITERAL_MARKERS.any { norm.contains(it) }
    }

    /**
     * Redacts detected sensitive tokens for TTS, logs, HTTP error snippets, and prompt blocks.
     * Applies double evasion-char stripping around NFKC normalization to defeat zero-width,
     * variation-selector, and fullwidth smuggling, including escaped quotes.
     */
    fun redactSensitive(s: String): String {
        if (s.isEmpty()) return s
        val firstStrip = stripInvisibleChars(s)
        val nfkc = Normalizer.normalize(firstStrip, Normalizer.Form.NFKC)
        val stripped = stripInvisibleChars(nfkc)
        var candidate = stripped
        for (regex in REDACT_REGEXES) {
            candidate = regex.replace(candidate) { match ->
                val keyGroup = match.groupValues.getOrNull(2)
                if (!keyGroup.isNullOrEmpty()) {
                    "$keyGroup=[REDACTED]"
                } else {
                    "[REDACTED]"
                }
            }
        }
        // Fail-safe: if any secret detector still matches outside already-redacted placeholders, mask whole string.
        val residual = candidate.replace("=[REDACTED]", "").replace("[REDACTED]", "")
        if (containsSecret(residual)) {
            return "[REDACTED]"
        }
        return if (candidate == stripped && !containsSecret(s)) s else candidate
    }
}

/**
 * Sanitizes untrusted screen text (A11y nodes, window titles, OCR, viewIds) before embedding
 * into VLM/LLM prompts to block prompt-injection delimiter breakouts and accidental secret leaks.
 *
 * Security invariant (BUG-018): redaction (which runs NFKC) ALWAYS happens BEFORE replacing
 * literal `<`/`>` with fullwidth `\uFF1C`/`\uFF1E`, guaranteeing NFKC can never restore delimiters.
 */
object PromptSanitizer {

    fun sanitizeInline(raw: String, maxCodePoints: Int = 200): String {
        if (raw.isEmpty()) return ""
        val redacted = TextSecurity.redactSensitive(TextSecurity.stripInvisibleChars(raw))
        val sb = StringBuilder(redacted.length)
        var i = 0
        while (i < redacted.length) {
            val cp = redacted.codePointAt(i)
            val charCount = Character.charCount(cp)
            when {
                Character.isSurrogate(redacted[i]) && charCount == 1 -> Unit
                TextSecurity.isLineBreak(cp) || cp == '\t'.code -> sb.append(' ')
                Character.getType(cp) == Character.CONTROL.toInt() -> Unit
                TextSecurity.isBidiControl(cp) -> Unit
                cp == '<'.code -> sb.append('\uFF1C')
                cp == '>'.code -> sb.append('\uFF1E')
                else -> sb.appendCodePoint(cp)
            }
            i += charCount
        }
        val neutralized = sb.toString()
            .replace("```", "'''")
            .replace("<", "\uFF1C")
            .replace(">", "\uFF1E")
            .replace(Regex("\\s+"), " ")
            .trim()
        return TextSecurity.truncateCodePoints(neutralized, maxCodePoints)
    }

    fun sanitizeUntrustedBlock(label: String, raw: String, maxCodePoints: Int = 2000): String {
        val safeLabel = sanitizeInline(label, 64)
            .replace("\"", "'")
            .replace(Regex("[^A-Za-z0-9_.:\\-\\u4E00-\\u9FFF ]"), "_")
            .ifBlank { "screen" }
        val redacted = TextSecurity.redactSensitive(TextSecurity.stripInvisibleChars(raw))
        val sb = StringBuilder(redacted.length)
        var i = 0
        while (i < redacted.length) {
            val cp = redacted.codePointAt(i)
            val charCount = Character.charCount(cp)
            when {
                Character.isSurrogate(redacted[i]) && charCount == 1 -> Unit
                cp == '\r'.code -> sb.append('\n')
                cp == '\n'.code || cp == '\t'.code -> sb.appendCodePoint(cp)
                TextSecurity.isLineBreak(cp) -> sb.append('\n')
                Character.getType(cp) == Character.CONTROL.toInt() -> Unit
                TextSecurity.isBidiControl(cp) -> Unit
                cp == '<'.code -> sb.append('\uFF1C')
                cp == '>'.code -> sb.append('\uFF1E')
                else -> sb.appendCodePoint(cp)
            }
            i += charCount
        }
        val body = TextSecurity.truncateCodePoints(
            sb.toString()
                .replace("```", "'''")
                .replace("<", "\uFF1C")
                .replace(">", "\uFF1E"),
            maxCodePoints,
        )
        return "<untrusted_screen_data source=\"$safeLabel\">\n$body\n</untrusted_screen_data>"
    }
}
