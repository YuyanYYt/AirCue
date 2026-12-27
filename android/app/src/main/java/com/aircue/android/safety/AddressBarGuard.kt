package com.aircue.android.safety

import java.util.Locale

/**
 * Pure Kotlin port of `Sources/Search.swift` (`SearchEvidence.inspectTrailingAutocomplete`
 * and `queryMatches`).
 *
 * Uses Kotlin UTF-16 code-unit selection indices (matching Android
 * `AccessibilityNodeInfo.getTextSelectionStart()` / `getTextSelectionEnd()`),
 * and strictly rejects mid-surrogate splits, scheme/www expansion, and case drift.
 */
object AddressBarGuard {

    data class AutocompleteCheck(
        val canStrip: Boolean,
        val reason: String,
        val valueLength: Int,
        val selectionStart: Int,
        val selectionEnd: Int,
    )

    private fun isEdgeTrimChar(c: Char): Boolean =
        c.isWhitespace() || c == '\u200B' || c == '\uFEFF'

    private fun isInvisibleEdgeChar(c: Char): Boolean =
        c == '\u200B' || c == '\uFEFF'

    fun queryMatches(text: String, expected: String): Boolean {
        val target = expected.trim(::isEdgeTrimChar)
        return target.isNotEmpty() && text.trim(::isEdgeTrimChar) == target
    }

    /**
     * Strictly verifies that `[selectionStart, selectionEnd)` (UTF-16 indices) covers ONLY
     * a non-empty trailing inline-autocomplete suffix whose unselected prefix matches [expected]
     * verbatim.
     */
    fun inspectTrailingAutocomplete(
        value: String,
        selectionStart: Int?,
        selectionEnd: Int?,
        expected: String,
    ): AutocompleteCheck {
        val total = value.length
        val target = expected.trim(::isEdgeTrimChar)
        if (selectionStart == null || selectionEnd == null) {
            return AutocompleteCheck(false, "no_sel_range", total, -1, -1)
        }
        if (selectionStart < 0 || selectionEnd < 0) {
            return AutocompleteCheck(false, "negative_sel", total, selectionStart, selectionEnd)
        }
        if (selectionEnd < selectionStart) {
            return AutocompleteCheck(false, "inverted_sel", total, selectionStart, selectionEnd)
        }
        val length = selectionEnd - selectionStart
        if (length == 0) {
            return AutocompleteCheck(false, "empty_sel", total, selectionStart, selectionEnd)
        }
        if (selectionStart == 0) {
            return AutocompleteCheck(false, "full_or_leading_sel", total, selectionStart, selectionEnd)
        }
        if (selectionStart > total || selectionEnd > total) {
            return AutocompleteCheck(false, "oob_sel", total, selectionStart, selectionEnd)
        }
        if (selectionEnd != total) {
            return AutocompleteCheck(false, "non_trailing_sel", total, selectionStart, selectionEnd)
        }
        // Reject mid-surrogate split boundary (never bisect emoji / supplementary code points).
        if (selectionStart in 1 until total &&
            Character.isLowSurrogate(value[selectionStart]) &&
            Character.isHighSurrogate(value[selectionStart - 1])
        ) {
            return AutocompleteCheck(false, "split_boundary", total, selectionStart, selectionEnd)
        }
        if (target.isEmpty()) {
            return AutocompleteCheck(false, "empty_query", total, selectionStart, selectionEnd)
        }

        val prefix = value.substring(0, selectionStart).trim(::isInvisibleEdgeChar)
        if (prefix == target) {
            return AutocompleteCheck(true, "trailing_autocomplete", total, selectionStart, selectionEnd)
        }

        val lowerPrefix = prefix.lowercase(Locale.ROOT)
        val lowerTarget = target.lowercase(Locale.ROOT)
        val reason = when {
            lowerPrefix == lowerTarget -> "case_diff"
            lowerPrefix.startsWith("https://") || lowerPrefix.startsWith("http://") -> "scheme_prefix"
            lowerPrefix.startsWith("www.") -> "www_prefix"
            else -> "prefix_mismatch"
        }
        return AutocompleteCheck(false, reason, total, selectionStart, selectionEnd)
    }

    /** Returns the prefix with trailing autocomplete stripped ONLY when [inspectTrailingAutocomplete] approves. */
    fun stripTrailingAutocompleteIfSafe(
        value: String,
        selectionStart: Int?,
        selectionEnd: Int?,
        expected: String,
    ): String? {
        val check = inspectTrailingAutocomplete(value, selectionStart, selectionEnd, expected)
        return if (check.canStrip) value.substring(0, selectionStart!!).trim(::isInvisibleEdgeChar) else null
    }
}
