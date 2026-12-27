package com.aircue.android.safety

import java.nio.charset.StandardCharsets
import java.util.TreeMap

/**
 * Strict, zero-dependency RFC 8259 JSON parser and deterministic escaping serializer.
 *
 * Guarantees:
 * - Rejects duplicate object keys at every nesting depth (after `\uXXXX` unescaping).
 * - Rejects lone UTF-16 surrogates, unescaped control chars, leading zeros, trailing junk,
 *   integer overflow, NaN/Infinity, and payloads exceeding DoS bounds.
 * - Preserves exact distinction between integer literals ([JsonInt]) and floats ([JsonDouble]).
 * - Optional string-aware comma repair ([sanitizeJsonCommas]) for streaming tool calls.
 * - Deterministic serializer (`sortObjectKeys = true`) to protect SharedKV prefix cache hits.
 */
sealed interface JsonValue {
    data object Null : JsonValue
    data class Bool(val value: Boolean) : JsonValue
    data class NumInt(val value: Long) : JsonValue
    data class NumDouble(val value: Double) : JsonValue {
        init {
            require(value.isFinite()) { "Non-finite JSON number rejected" }
        }
    }
    data class Str(val value: String) : JsonValue
    data class Arr(val items: List<JsonValue>) : JsonValue
    data class Obj(val fields: LinkedHashMap<String, JsonValue>) : JsonValue {
        operator fun get(key: String): JsonValue? = fields[key]
        fun containsKey(key: String): Boolean = fields.containsKey(key)
    }

    fun asStringOrNull(): String? = (this as? Str)?.value
    fun asBoolOrNull(): Boolean? = (this as? Bool)?.value
    fun asObjOrNull(): Obj? = this as? Obj
    fun asArrOrNull(): Arr? = this as? Arr

    fun asDoubleOrNull(): Double? = when (this) {
        is NumInt -> value.toDouble()
        is NumDouble -> value
        else -> null
    }

    fun asExactIntOrNull(): Int? = when (this) {
        is NumInt -> if (value in Int.MIN_VALUE..Int.MAX_VALUE) value.toInt() else null
        else -> null
    }

    fun asExactLongOrNull(): Long? = (this as? NumInt)?.value
}

sealed interface StrictJsonResult {
    data class Success(val value: JsonValue, val repaired: Boolean) : StrictJsonResult
    data class Failure(val error: String) : StrictJsonResult
}

object StrictJson {
    const val DEFAULT_MAX_BYTES = 65_536
    const val DEFAULT_MAX_DEPTH = 64
    const val DEFAULT_MAX_ARRAY_ELEMENTS = 64

    fun objOf(vararg pairs: Pair<String, JsonValue>): JsonValue.Obj {
        val map = LinkedHashMap<String, JsonValue>(pairs.size)
        for ((k, v) in pairs) {
            map[k] = v
        }
        return JsonValue.Obj(map)
    }

    fun arrOf(vararg items: JsonValue): JsonValue.Arr = JsonValue.Arr(items.toList())

    /**
     * String-aware repair for duplicated commas (`{"x":1,,"y":2}`) or trailing commas (`,}` / `,]`).
     * Never modifies characters inside string literals.
     */
    fun sanitizeJsonCommas(raw: String): Pair<String, Boolean> {
        val out = StringBuilder(raw.length)
        var inString = false
        var escaped = false
        var lastSig: Char? = null
        var changed = false

        var i = 0
        while (i < raw.length) {
            val c = raw[i]
            if (inString) {
                out.append(c)
                if (escaped) {
                    escaped = false
                } else if (c == '\\') {
                    escaped = true
                } else if (c == '"') {
                    inString = false
                    lastSig = '"'
                }
                i++
                continue
            }
            if (c == '"') {
                inString = true
                out.append(c)
                i++
                continue
            }
            if (c == ',') {
                val afterOpenOrComma = lastSig == '{' || lastSig == '[' || lastSig == ','
                var j = i + 1
                while (j < raw.length && isJsonWs(raw[j])) j++
                val beforeClose = j < raw.length && (raw[j] == '}' || raw[j] == ']')
                if (afterOpenOrComma || beforeClose) {
                    changed = true
                    i++
                    continue
                }
            }
            out.append(c)
            if (!isJsonWs(c)) {
                lastSig = c
            }
            i++
        }
        return if (changed) out.toString() to true else raw to false
    }

    fun parse(
        raw: String,
        maxBytes: Int = DEFAULT_MAX_BYTES,
        maxDepth: Int = DEFAULT_MAX_DEPTH,
        maxArrayElements: Int = DEFAULT_MAX_ARRAY_ELEMENTS,
        repairCommas: Boolean = false,
    ): StrictJsonResult {
        if (raw.isEmpty()) return StrictJsonResult.Failure("JSON 输入为空")
        // UTF-8 byte length is always >= UTF-16 char length; fail fast before scanning/allocating.
        if (raw.length > maxBytes) {
            return StrictJsonResult.Failure("JSON 体积超出限制 (${raw.length} > $maxBytes chars)")
        }
        if (hasLoneSurrogate(raw)) return StrictJsonResult.Failure("JSON 包含未配对 UTF-16 代理项")
        val byteLen = raw.toByteArray(StandardCharsets.UTF_8).size
        if (byteLen == 0 || byteLen > maxBytes) {
            return StrictJsonResult.Failure("JSON 体积超出限制 ($byteLen > $maxBytes bytes)")
        }

        val (effective, commaRepaired) = if (repairCommas) sanitizeJsonCommas(raw) else (raw to false)
        val effectiveBytes = if (commaRepaired) effective.toByteArray(StandardCharsets.UTF_8).size else byteLen
        if (effectiveBytes > maxBytes) {
            return StrictJsonResult.Failure("JSON 体积超出限制")
        }

        val scanner = Scanner(effective, maxDepth, maxArrayElements)
        val parsed = try {
            val v = scanner.parseValue(0)
            scanner.skipWs()
            if (scanner.pos != effective.length) {
                return StrictJsonResult.Failure("JSON 根节点后存在多余字符")
            }
            v
        } catch (e: ParseException) {
            return StrictJsonResult.Failure(e.message ?: "JSON 格式无效")
        }
        return StrictJsonResult.Success(parsed, commaRepaired)
    }

    fun stringify(value: JsonValue, sortObjectKeys: Boolean = false): String {
        val sb = StringBuilder(128)
        writeValue(value, sb, sortObjectKeys, 0)
        return sb.toString()
    }

    private fun writeValue(
        value: JsonValue,
        sb: StringBuilder,
        sortObjectKeys: Boolean,
        depth: Int,
    ) {
        if (depth > DEFAULT_MAX_DEPTH * 2) {
            throw IllegalArgumentException("JSON serialization depth exceeded")
        }
        when (value) {
            JsonValue.Null -> sb.append("null")
            is JsonValue.Bool -> sb.append(if (value.value) "true" else "false")
            is JsonValue.NumInt -> sb.append(value.value)
            is JsonValue.NumDouble -> {
                if (!value.value.isFinite()) throw IllegalArgumentException("Non-finite double")
                sb.append(value.value)
            }
            is JsonValue.Str -> writeEscapedString(value.value, sb)
            is JsonValue.Arr -> {
                sb.append('[')
                for (idx in value.items.indices) {
                    if (idx > 0) sb.append(',')
                    writeValue(value.items[idx], sb, sortObjectKeys, depth + 1)
                }
                sb.append(']')
            }
            is JsonValue.Obj -> {
                sb.append('{')
                val entries: Iterable<Map.Entry<String, JsonValue>> = if (sortObjectKeys) {
                    TreeMap(value.fields).entries
                } else {
                    value.fields.entries
                }
                var first = true
                for ((k, v) in entries) {
                    if (!first) sb.append(',')
                    first = false
                    writeEscapedString(k, sb)
                    sb.append(':')
                    writeValue(v, sb, sortObjectKeys, depth + 1)
                }
                sb.append('}')
            }
        }
    }

    fun writeEscapedString(s: String, sb: StringBuilder) {
        if (hasLoneSurrogate(s)) {
            throw IllegalArgumentException("Cannot serialize lone UTF-16 surrogate")
        }
        sb.append('"')
        var i = 0
        while (i < s.length) {
            val c = s[i]
            when (c) {
                '"' -> sb.append("\\\"")
                '\\' -> sb.append("\\\\")
                '\b' -> sb.append("\\b")
                '\u000C' -> sb.append("\\f")
                '\n' -> sb.append("\\n")
                '\r' -> sb.append("\\r")
                '\t' -> sb.append("\\t")
                else -> {
                    if (c.code in 0x00..0x1F) {
                        sb.append("\\u")
                        sb.append(HEX[(c.code ushr 12) and 0xF])
                        sb.append(HEX[(c.code ushr 8) and 0xF])
                        sb.append(HEX[(c.code ushr 4) and 0xF])
                        sb.append(HEX[c.code and 0xF])
                    } else {
                        sb.append(c)
                    }
                }
            }
            i++
        }
        sb.append('"')
    }

    fun hasLoneSurrogate(s: String): Boolean {
        var i = 0
        while (i < s.length) {
            val c = s[i]
            if (Character.isHighSurrogate(c)) {
                if (i + 1 >= s.length || !Character.isLowSurrogate(s[i + 1])) return true
                i += 2
            } else if (Character.isLowSurrogate(c)) {
                return true
            } else {
                i++
            }
        }
        return false
    }

    private fun isJsonWs(c: Char): Boolean = c == ' ' || c == '\t' || c == '\r' || c == '\n'

    private val HEX = charArrayOf('0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'a', 'b', 'c', 'd', 'e', 'f')

    private class ParseException(message: String) : RuntimeException(message)

    private class Scanner(
        private val s: String,
        private val maxDepth: Int,
        private val maxArrayElements: Int,
    ) {
        var pos = 0

        fun skipWs() {
            while (pos < s.length && isJsonWs(s[pos])) pos++
        }

        private fun peek(): Char? = if (pos < s.length) s[pos] else null

        private fun fail(msg: String): Nothing = throw ParseException(msg)

        fun parseValue(depth: Int): JsonValue {
            if (depth > maxDepth) fail("JSON 嵌套深度超出限制 ($maxDepth)")
            skipWs()
            return when (peek() ?: fail("JSON 意外结束")) {
                '{' -> parseObject(depth + 1)
                '[' -> parseArray(depth + 1)
                '"' -> JsonValue.Str(parseString())
                't' -> parseLiteral("true", JsonValue.Bool(true))
                'f' -> parseLiteral("false", JsonValue.Bool(false))
                'n' -> parseLiteral("null", JsonValue.Null)
                '-', in '0'..'9' -> parseNumber()
                else -> fail("JSON 非法字符: '${s[pos]}'")
            }
        }

        private fun parseLiteral(expected: String, value: JsonValue): JsonValue {
            if (!s.regionMatches(pos, expected, 0, expected.length)) {
                fail("JSON 非法字面量")
            }
            pos += expected.length
            return value
        }

        private fun parseObject(depth: Int): JsonValue.Obj {
            pos++ // '{'
            skipWs()
            val fields = LinkedHashMap<String, JsonValue>()
            if (peek() == '}') {
                pos++
                return JsonValue.Obj(fields)
            }
            while (true) {
                skipWs()
                if (peek() != '"') fail("JSON 对象键必须是字符串")
                val key = parseString()
                if (fields.containsKey(key)) fail("JSON 存在重复键: $key")
                skipWs()
                if (peek() != ':') fail("JSON 缺少 ':'")
                pos++
                val v = parseValue(depth)
                fields[key] = v
                skipWs()
                when (peek()) {
                    ',' -> pos++
                    '}' -> {
                        pos++
                        return JsonValue.Obj(fields)
                    }
                    else -> fail("JSON 对象缺少 ',' 或 '}'")
                }
            }
        }

        private fun parseArray(depth: Int): JsonValue.Arr {
            pos++ // '['
            skipWs()
            val items = ArrayList<JsonValue>()
            if (peek() == ']') {
                pos++
                return JsonValue.Arr(items)
            }
            while (true) {
                if (items.size >= maxArrayElements) fail("JSON 数组元素超出上限 ($maxArrayElements)")
                items.add(parseValue(depth))
                skipWs()
                when (peek()) {
                    ',' -> pos++
                    ']' -> {
                        pos++
                        return JsonValue.Arr(items)
                    }
                    else -> fail("JSON 数组缺少 ',' 或 ']'")
                }
            }
        }

        private fun parseHex4(): Int {
            if (pos + 4 > s.length) fail("JSON \\u 转义不完整")
            var v = 0
            for (k in 0 until 4) {
                val c = s[pos + k]
                val d = when (c) {
                    in '0'..'9' -> c - '0'
                    in 'a'..'f' -> c - 'a' + 10
                    in 'A'..'F' -> c - 'A' + 10
                    else -> fail("JSON \\u 非法十六进制字符")
                }
                v = (v shl 4) or d
            }
            pos += 4
            return v
        }

        private fun parseString(): String {
            pos++ // '"'
            val sb = StringBuilder()
            while (pos < s.length) {
                val c = s[pos]
                if (c == '"') {
                    pos++
                    return sb.toString()
                }
                if (c.code < 0x20) fail("JSON 字符串含未转义控制字符")
                if (c == '\\') {
                    pos++
                    val esc = peek() ?: fail("JSON 转义未结束")
                    pos++
                    when (esc) {
                        '"' -> sb.append('"')
                        '\\' -> sb.append('\\')
                        '/' -> sb.append('/')
                        'b' -> sb.append('\b')
                        'f' -> sb.append('\u000C')
                        'n' -> sb.append('\n')
                        'r' -> sb.append('\r')
                        't' -> sb.append('\t')
                        'u' -> {
                            val cp1 = parseHex4()
                            if (cp1 in 0xD800..0xDBFF) {
                                if (pos + 2 > s.length || s[pos] != '\\' || s[pos + 1] != 'u') {
                                    fail("JSON 包含孤立高代理项")
                                }
                                pos += 2
                                val cp2 = parseHex4()
                                if (cp2 !in 0xDC00..0xDFFF) {
                                    fail("JSON 包含无效低代理项")
                                }
                                val scalar = 0x10000 + ((cp1 - 0xD800) shl 10) + (cp2 - 0xDC00)
                                sb.appendCodePoint(scalar)
                            } else if (cp1 in 0xDC00..0xDFFF) {
                                fail("JSON 包含孤立低代理项")
                            } else {
                                sb.append(cp1.toChar())
                            }
                        }
                        else -> fail("JSON 非法转义符: \\$esc")
                    }
                    continue
                }
                sb.append(c)
                pos++
            }
            fail("JSON 字符串未闭合")
        }

        private fun parseNumber(): JsonValue {
            val start = pos
            if (peek() == '-') pos++
            when (peek() ?: fail("JSON 数值不完整")) {
                '0' -> pos++
                in '1'..'9' -> {
                    pos++
                    while (peek() in '0'..'9') pos++
                }
                else -> fail("JSON 数值格式无效")
            }
            var isFloat = false
            if (peek() == '.') {
                isFloat = true
                pos++
                if (peek() !in '0'..'9') fail("JSON 小数点后缺少数字")
                while (peek() in '0'..'9') pos++
            }
            if (peek() == 'e' || peek() == 'E') {
                isFloat = true
                pos++
                if (peek() == '+' || peek() == '-') pos++
                if (peek() !in '0'..'9') fail("JSON 指数缺少数字")
                while (peek() in '0'..'9') pos++
            }
            val token = s.substring(start, pos)
            return if (isFloat) {
                val d = token.toDoubleOrNull() ?: fail("JSON 浮点解析失败")
                if (!d.isFinite()) fail("JSON 浮点溢出")
                JsonValue.NumDouble(d)
            } else {
                val l = token.toLongOrNull() ?: fail("JSON 整数溢出")
                JsonValue.NumInt(l)
            }
        }
    }
}
