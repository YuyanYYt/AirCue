package com.aircue.android.model

/**
 * RFC / WHATWG compliant incremental Server-Sent Events parser.
 * Handles:
 * - `\n`, `\r\n`, and bare `\r` line endings (including `\r\n` split across chunks)
 * - Comment lines starting with `:`
 * - `event:`, `id:`, `retry:`, and multi-line `data:` concatenation joined by `\n`
 * - Optional leading single space after `:` per SSE spec
 * - UTF-8 BOM stripped once at stream start
 * - Hard byte limit protecting against runaway streams / OOM
 * - Flush of trailing unterminated event on clean EOF
 */
data class SseEvent(
    val event: String?,
    val data: String,
    val id: String? = null
)

class SseParser(
    private val maxEventBytes: Int = MAX_EVENT_BYTES,
    private val maxLineBytes: Int = MAX_LINE_BYTES
) {
    private val lineBuf = StringBuilder()
    private var lastWasCR = false
    private var atStreamStart = true
    private var currentEvent: String? = null
    private var currentId: String? = null
    private val dataLines = mutableListOf<String>()
    private var currentEventBytes = 0

    fun feedLine(rawLine: String): SseEvent? {
        var line = rawLine
        if (atStreamStart) {
            atStreamStart = false
            if (line.startsWith("\uFEFF")) {
                line = line.substring(1)
            }
        }
        val byteLen = line.toByteArray(Charsets.UTF_8).size
        if (byteLen > maxLineBytes) {
            throw ModelTransportException("SSE 单行数据超过上限（${maxLineBytes}B）。", retryable = false)
        }
        if (line.isEmpty()) {
            return dispatchEvent()
        }
        if (line.startsWith(':')) {
            return null
        }
        val colonIdx = line.indexOf(':')
        val field: String
        val value: String
        if (colonIdx == -1) {
            field = line
            value = ""
        } else {
            field = line.substring(0, colonIdx)
            val afterColon = line.substring(colonIdx + 1)
            value = if (afterColon.startsWith(' ')) afterColon.substring(1) else afterColon
        }
        when (field) {
            "data" -> {
                val added = value.toByteArray(Charsets.UTF_8).size + (if (dataLines.isEmpty()) 0 else 1)
                currentEventBytes += added
                if (currentEventBytes > maxEventBytes) {
                    throw ModelTransportException("SSE 事件体超过上限（${maxEventBytes}B）。", retryable = false)
                }
                dataLines.add(value)
            }
            "event" -> currentEvent = value
            "id" -> {
                if (!value.contains('\u0000')) {
                    currentId = value
                }
            }
            // "retry" and unknown fields ignored for safety (never let server override client backoff policy).
        }
        return null
    }

    /**
     * Feeds an arbitrary chunk of decoded UTF-8 characters (supports `\r\n`, `\r`, `\n`).
     */
    fun feedChunk(chunk: String): List<SseEvent> {
        if (chunk.isEmpty()) return emptyList()
        val emitted = mutableListOf<SseEvent>()
        var i = 0
        while (i < chunk.length) {
            val ch = chunk[i]
            if (lastWasCR) {
                lastWasCR = false
                if (ch == '\n') {
                    i++
                    continue
                }
            }
            when (ch) {
                '\r' -> {
                    lastWasCR = true
                    val line = lineBuf.toString()
                    lineBuf.setLength(0)
                    feedLine(line)?.let { emitted.add(it) }
                }
                '\n' -> {
                    val line = lineBuf.toString()
                    lineBuf.setLength(0)
                    feedLine(line)?.let { emitted.add(it) }
                }
                else -> {
                    if (lineBuf.length + 1 > maxLineBytes) {
                        throw ModelTransportException("SSE 单行数据超过上限。", retryable = false)
                    }
                    lineBuf.append(ch)
                }
            }
            i++
        }
        return emitted
    }

    /**
     * Flushes any unterminated trailing line/event at EOF.
     */
    fun finish(): List<SseEvent> {
        val emitted = mutableListOf<SseEvent>()
        lastWasCR = false
        if (lineBuf.isNotEmpty()) {
            val line = lineBuf.toString()
            lineBuf.setLength(0)
            feedLine(line)?.let { emitted.add(it) }
        }
        dispatchEvent()?.let { emitted.add(it) }
        return emitted
    }

    private fun dispatchEvent(): SseEvent? {
        if (dataLines.isEmpty()) {
            currentEvent = null
            currentEventBytes = 0
            return null
        }
        val ev = SseEvent(
            event = currentEvent,
            data = dataLines.joinToString("\n"),
            id = currentId
        )
        dataLines.clear()
        currentEvent = null
        currentEventBytes = 0
        return ev
    }

    companion object {
        const val MAX_EVENT_BYTES = 384_000
        const val MAX_LINE_BYTES = 384_000
    }
}

/**
 * Structured transport error preserving HTTP status, retryability, and redacted message.
 */
open class ModelTransportException(
    message: String,
    val httpStatus: Int = 0,
    val retryable: Boolean = false,
    val retryAfterSeconds: Double? = null,
    cause: Throwable? = null,
    val rawErrorBody: ByteArray? = null
) : RuntimeException(message, cause)

class RateLimitException(
    val endpoint: String,
    retryAfterSeconds: Double? = null
) : ModelTransportException(
    message = "模型服务触发限流（HTTP 429）。",
    httpStatus = 429,
    retryable = true,
    retryAfterSeconds = retryAfterSeconds
)

class HttpStatusRejectedException(
    statusCode: Int,
    message: String,
    rawErrorBody: ByteArray? = null
) : ModelTransportException(
    message = message,
    httpStatus = statusCode,
    retryable = false,
    rawErrorBody = rawErrorBody
)

class ModelFormatException(
    message: String,
    cause: Throwable? = null
) : RuntimeException(message, cause)
