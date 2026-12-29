package com.aircue.android.model

import com.aircue.android.safety.CoordinateMode
import com.aircue.android.safety.JsonValue
import com.aircue.android.safety.StrictJson
import com.aircue.android.safety.StrictJsonResult
import com.aircue.android.safety.TextSecurity
import kotlin.math.roundToInt

/**
 * Dual-protocol SSE & JSON reply accumulator for OpenAI Chat Completions and Responses APIs.
 *
 * Security & correctness guarantees:
 * - Uses [StrictJson] exclusively (zero `org.json`; rejects duplicate keys, lone surrogates, overflow).
 * - Enforces single-action strictness by default; bounded micro-batch (`MAX_MICRO_BATCH_STEPS = 4`) when enabled.
 * - Rejects truncated outputs (`finish_reason == "length"` leaves [ended] = `false` for Think-Rescue).
 * - Extracts [TokenUsage] across OpenAI Chat, DeepSeek Chat, and OpenAI Responses schemas without
 *   fabricating 0% cache hits when usage is absent (`usageAvailable = false`).
 * - [peekEarlyClick] returns normalized `0..1000` preview coords ONLY for read-only pointer glide.
 */
class ReplyAccumulator(
    private val allowMicroBatch: Boolean = false,
    private val coordinateMode: CoordinateMode = CoordinateMode.NORMALIZED_1000,
    private val imageWidth: Int? = null,
    private val imageHeight: Int? = null,
    private val maxTotalBytes: Int = MAX_TOTAL_BYTES,
    private val allowPcNamespace: Boolean = false,
    private val allowRespondJson: Boolean = false
) {
    private class ToolSlot(
        val index: Int,
        var itemId: String? = null,
        var callId: String? = null,
        var outputIndex: Int? = null,
        val name: StringBuilder = StringBuilder(),
        val arguments: StringBuilder = StringBuilder()
    )

    private val toolSlots = mutableListOf<ToolSlot>()
    private val textBuf = StringBuilder()
    private val reasoningBuf = StringBuilder()
    private val thinkTagBuf = StringBuilder()
    private var inThinkBlock = false
    private var sawResponsesReasoningDelta = false
    private var sawOutputTextDelta = false
    private val spokenFilter = SpokenDeltaFilter()
    private var emittedEarlyClick = false
    private var totalBytes = 0

    var finishReason: String? = null
        private set
    var ended: Boolean = false
        private set
    var usage: TokenUsage = TokenUsage()
        private set

    val text: String get() = textBuf.toString()
    val reasoningText: String get() = reasoningBuf.toString()
    val hasVisibleActionOrText: Boolean
        get() = toolSlots.any { it.arguments.toString().isNotBlank() } || textBuf.toString().isNotBlank()

    private fun normalizedToolName(raw: String): String =
        if (allowPcNamespace && raw.startsWith("pc.")) raw.removePrefix("pc.") else raw

    private fun isAllowedToolName(raw: String): Boolean {
        val norm = normalizedToolName(raw)
        return norm == ModelPromptBuilder.TOOL_NAME ||
            (allowRespondJson && norm == ChatGptSubscriptionManager.RESPOND_JSON_TOOL_NAME)
    }

    private fun isAllowedToolNamePrefix(candidate: String): Boolean {
        if (ModelPromptBuilder.TOOL_NAME.startsWith(candidate)) return true
        if (allowPcNamespace && "pc.${ModelPromptBuilder.TOOL_NAME}".startsWith(candidate)) return true
        if (allowRespondJson) {
            if (ChatGptSubscriptionManager.RESPOND_JSON_TOOL_NAME.startsWith(candidate)) return true
            if (allowPcNamespace && "pc.${ChatGptSubscriptionManager.RESPOND_JSON_TOOL_NAME}".startsWith(candidate)) return true
        }
        return false
    }

    val rawAssistantReply: String
        get() {
            if (allowRespondJson) {
                val respondSlot = toolSlots.firstOrNull {
                    normalizedToolName(it.name.toString()) == ChatGptSubscriptionManager.RESPOND_JSON_TOOL_NAME
                }
                if (respondSlot != null) {
                    ChatGptSubscriptionManager.unwrapRespondJsonArguments(respondSlot.arguments.toString())
                        ?.let { return it }
                }
            }
            val nonEmptyArgs = toolSlots.map { it.arguments.toString().trim() }.filter { it.isNotEmpty() }
            if (nonEmptyArgs.isEmpty()) {
                return SpokenDeltaFilter.stripThinkingBlocks(textBuf.toString())
            }
            if (nonEmptyArgs.size == 1) return nonEmptyArgs[0]
            return "[" + nonEmptyArgs.joinToString(",") + "]"
        }

    fun toolCalls(): List<ToolCallPayload> = toolSlots.map {
        ToolCallPayload(
            index = it.index,
            itemId = it.itemId,
            callId = it.callId,
            name = normalizedToolName(it.name.toString()),
            argumentsJson = it.arguments.toString()
        )
    }

    fun drainSpokenDelta(): String? = spokenFilter.drain()

    fun consumeDrainedSpeakLine(line: String): Boolean = spokenFilter.consumeMatchingSpeakLine(line)

    /**
     * Finalizes an SSE stream when the server sent `[DONE]` with visible content/tool arguments
     * but omitted a terminal `finish_reason`.
     */
    fun markSseDone() {
        if (!ended) {
            assertFinalToolNamesValid()
            finishThinkStream()
            spokenFilter.finish()
            finishReason = "stop"
            ended = true
        }
    }

    fun addJsonChunk(rawJson: String) {
        val bytes = rawJson.toByteArray(Charsets.UTF_8).size
        totalBytes += bytes
        if (totalBytes > maxTotalBytes) {
            throw ModelFormatException("模型返回数据过长（>${maxTotalBytes}B）。")
        }
        val parsed = when (
            val res = StrictJson.parse(
                raw = rawJson,
                maxBytes = maxTotalBytes,
                maxDepth = 64,
                maxArrayElements = 256
            )
        ) {
            is StrictJsonResult.Success -> res.value.asObjOrNull()
                ?: throw ModelFormatException("模型返回 JSON 不是对象。")
            is StrictJsonResult.Failure -> throw ModelFormatException("模型返回 JSON 无效：${EndpointValidator.redactErrorSnippet(res.error)}")
        }
        // Usage-only trailing chunk (`stream_options.include_usage = true`) may omit choices or have empty choices.
        parseUsageIfPresent(parsed["usage"]?.asObjOrNull())

        val eventType = parsed["type"]?.asStringOrNull()
        if (eventType != null) {
            if (ended) return
            addResponsesEvent(eventType, parsed)
            return
        }
        val outputArr = parsed["output"]?.asArrOrNull()
        if (outputArr != null) {
            if (ended) return
            val status = parsed["status"]?.asStringOrNull()
            if (status == "in_progress" || status == "queued") return
            addResponsesObject(outputArr, status)
            return
        }
        val choicesVal = parsed["choices"]
        if (choicesVal == null) {
            // Standalone usage or heartbeat frame.
            return
        }
        val choices = choicesVal.asArrOrNull()
            ?: throw ModelFormatException("模型 choices 字段格式异常。")
        if (choices.items.size > 1) {
            throw ModelFormatException("模型返回多个候选分支，已拒绝。")
        }
        val first = choices.items.firstOrNull()?.asObjOrNull() ?: return
        if (ended) return
        val deltaObj = first["delta"]?.asObjOrNull()
        val messageObj = first["message"]?.asObjOrNull()
        val isFullMessage = deltaObj == null && messageObj != null
        val part = deltaObj ?: messageObj ?: throw ModelFormatException("缺少动作片段。")

        part["reasoning_content"]?.asStringOrNull()?.takeIf { it.isNotEmpty() }?.let { reasoningBuf.append(it) }
        part["reasoning"]?.asStringOrNull()?.takeIf { it.isNotEmpty() }?.let { reasoningBuf.append(it) }
        part["reasoning_text"]?.asStringOrNull()?.takeIf { it.isNotEmpty() }?.let { reasoningBuf.append(it) }
        part["content"]?.asStringOrNull()?.let(::appendContentChunk)
        part["tool_calls"]?.asArrOrNull()?.takeIf { it.items.isNotEmpty() }?.let {
            mergeChatToolCalls(it, isFullMessage = isFullMessage)
        }
        val finish = first["finish_reason"]?.asStringOrNull()?.takeIf { it.isNotEmpty() }
        if (finish != null) {
            finishReason = finish
            when (finish) {
                "stop", "tool_calls", "function_call", "end_turn" -> {
                    assertFinalToolNamesValid()
                    finishThinkStream()
                    spokenFilter.finish()
                    ended = true
                }
                "length" -> {
                    // Leave ended = false so callers MUST run Think-Rescue or abort (never execute truncated output).
                    finishThinkStream()
                    spokenFilter.finish()
                }
                else -> throw ModelFormatException("模型输出不完整（$finish），已阻止执行。")
            }
        }
    }

    /**
     * Read-only SSE early peek returning normalized `0..1000` click coordinates at most once.
     * NEVER use for real gesture dispatch.
     */
    fun peekEarlyClick(): Pair<Int, Int>? {
        if (ended || emittedEarlyClick) return null
        if (toolSlots.isNotEmpty()) {
            val slotName = toolSlots[0].name.toString().trim()
            if (slotName.isNotEmpty() &&
                slotName != ModelPromptBuilder.TOOL_NAME &&
                slotName != "pc.${ModelPromptBuilder.TOOL_NAME}"
            ) {
                return null
            }
        }
        val buf = if (toolSlots.isNotEmpty()) toolSlots[0].arguments.toString() else textBuf.toString()
        if (buf.length < 24 ||
            !KIND_CLICK_REGEX.containsMatchIn(buf) ||
            NON_CLICK_GEOMETRY_REGEX.containsMatchIn(buf)
        ) {
            return null
        }
        val rawX = delimitedInt("x", buf) ?: return null
        val rawY = delimitedInt("y", buf) ?: return null
        val (nx, ny) = if (coordinateMode == CoordinateMode.IMAGE_PIXELS) {
            val w = imageWidth?.takeIf { it > 0 } ?: return null
            val h = imageHeight?.takeIf { it > 0 } ?: return null
            if (rawX !in 0..(w + 40) || rawY !in 0..(h + 40)) return null
            val sx = ((rawX.toDouble() / w.toDouble()) * 1000.0).roundToInt().coerceIn(0, 1000)
            val sy = ((rawY.toDouble() / h.toDouble()) * 1000.0).roundToInt().coerceIn(0, 1000)
            sx to sy
        } else {
            if (rawX !in 0..1000 || rawY !in 0..1000) return null
            rawX to rawY
        }
        emittedEarlyClick = true
        return nx to ny
    }

    fun thinkingMetadata(): Triple<String?, String?, String?> {
        val raw = toolSlots.firstOrNull()?.arguments?.toString()?.trim()?.takeIf { it.isNotEmpty() }
            ?: stripCodeFence(textBuf.toString().trim())
        if (raw.isEmpty()) return Triple(null, null, null)
        val res = StrictJson.parse(raw, maxBytes = 65_536, repairCommas = true)
        val obj = (res as? StrictJsonResult.Success)?.value?.asObjOrNull() ?: return Triple(null, null, null)
        return Triple(
            obj["intent"]?.asStringOrNull()?.takeIf { it.isNotBlank() },
            obj["thought"]?.asStringOrNull()?.takeIf { it.isNotBlank() },
            obj["target"]?.asStringOrNull()?.takeIf { it.isNotBlank() }
        )
    }

    fun siteStatus(): String? {
        val raw = toolSlots.firstOrNull()?.arguments?.toString()?.trim()?.takeIf { it.isNotEmpty() }
            ?: stripCodeFence(textBuf.toString().trim())
        if (raw.isEmpty()) return null
        val res = StrictJson.parse(raw, maxBytes = 65_536, repairCommas = true)
        val obj = (res as? StrictJsonResult.Success)?.value?.asObjOrNull() ?: return null
        val status = obj["site_status"]?.asStringOrNull()
        return if (status in VALID_SITE_STATUSES) status else null
    }

    private fun parseUsageIfPresent(obj: JsonValue.Obj?) {
        if (obj == null) return
        val prompt = obj["prompt_tokens"]?.asExactIntOrNull()
            ?: obj["input_tokens"]?.asExactIntOrNull()
        val completion = obj["completion_tokens"]?.asExactIntOrNull()
            ?: obj["output_tokens"]?.asExactIntOrNull()
        val total = obj["total_tokens"]?.asExactIntOrNull()
            ?: if (prompt != null && completion != null) prompt + completion else null

        val deepSeekHit = obj["prompt_cache_hit_tokens"]?.asExactIntOrNull()
        val deepSeekMiss = obj["prompt_cache_miss_tokens"]?.asExactIntOrNull()
        val chatCached = obj["prompt_tokens_details"]?.asObjOrNull()?.get("cached_tokens")?.asExactIntOrNull()
        val respCached = obj["input_tokens_details"]?.asObjOrNull()?.get("cached_tokens")?.asExactIntOrNull()

        if (prompt == null && completion == null && total == null && deepSeekHit == null && chatCached == null && respCached == null) {
            return
        }
        val safePrompt = (prompt ?: 0).coerceAtLeast(0)
        val safeCompletion = (completion ?: 0).coerceAtLeast(0)
        val safeTotal = (total ?: (safePrompt + safeCompletion)).coerceAtLeast(0)
        val safeCached = (deepSeekHit ?: chatCached ?: respCached ?: 0).coerceAtLeast(0)
        val safeMiss = (deepSeekMiss ?: (safePrompt - safeCached).coerceAtLeast(0)).coerceAtLeast(0)
        usage = TokenUsage(
            promptTokens = safePrompt,
            completionTokens = safeCompletion,
            totalTokens = safeTotal,
            cachedPromptTokens = safeCached,
            cacheMissTokens = safeMiss,
            usageAvailable = true
        )
    }

    private fun mergeChatToolCalls(callsArr: JsonValue.Arr, isFullMessage: Boolean) {
        val maxCalls = if (allowMicroBatch) MAX_MICRO_BATCH_STEPS else 1
        if (callsArr.items.size > maxCalls) {
            throw ModelFormatException(
                if (allowMicroBatch) "模型单轮微批动作数超过上限（$MAX_MICRO_BATCH_STEPS），已拒绝。"
                else "模型试图在同一轮执行多个动作，已拒绝。"
            )
        }
        callsArr.items.forEachIndexed { offset, rawCall ->
            val c = rawCall.asObjOrNull() ?: throw ModelFormatException("tool_call 元素格式异常。")
            val cleanId = c["id"]?.asStringOrNull()?.takeIf { it.isNotEmpty() }
            val indexVal = c["index"]
            val idx: Int = when {
                indexVal != null -> {
                    val parsedIdx = indexVal.asExactIntOrNull()
                        ?: throw ModelFormatException("模型返回了非法的工具调用序号，已拒绝。")
                    if (parsedIdx !in 0 until maxCalls || parsedIdx > toolSlots.size) {
                        throw ModelFormatException("模型返回了越界或空洞的工具调用序号（$parsedIdx/$maxCalls），已拒绝。")
                    }
                    if (parsedIdx == toolSlots.size) toolSlots.add(ToolSlot(parsedIdx))
                    parsedIdx
                }
                !isFullMessage -> {
                    if (cleanId != null) {
                        val existing = toolSlots.indexOfFirst { it.callId == cleanId }
                        if (existing >= 0) {
                            existing
                        } else {
                            if (toolSlots.size >= maxCalls) {
                                throw ModelFormatException("模型单轮工具调用超过上限，已拒绝。")
                            }
                            toolSlots.add(ToolSlot(toolSlots.size))
                            toolSlots.lastIndex
                        }
                    } else {
                        if (toolSlots.size > 1 || callsArr.items.size > 1) {
                            throw ModelFormatException("流式多工具分片缺少 index/id，已拒绝。")
                        }
                        if (toolSlots.isEmpty()) toolSlots.add(ToolSlot(0))
                        0
                    }
                }
                else -> {
                    if (offset !in 0 until maxCalls || offset > toolSlots.size) {
                        throw ModelFormatException("模型工具调用序号异常，已拒绝。")
                    }
                    if (offset == toolSlots.size) toolSlots.add(ToolSlot(offset))
                    offset
                }
            }
            val slot = toolSlots[idx]
            if (cleanId != null) {
                if (slot.callId != null && slot.callId != cleanId) {
                    throw ModelFormatException("同一动作槽位 call_id 变更，已停止。")
                }
                if (toolSlots.indices.any { it != idx && toolSlots[it].callId == cleanId }) {
                    throw ModelFormatException("不同动作槽位复用相同 call_id，已停止。")
                }
                slot.callId = cleanId
            }
            val fn = c["function"]?.asObjOrNull()
            if (fn != null) {
                val rawName = fn["name"]?.asStringOrNull()
                val currentName = slot.name.toString()
                val trimmedWhole = rawName?.trim()
                val n = if (currentName.isEmpty()) trimmedWhole else rawName
                if (!n.isNullOrEmpty()) {
                    if (isAllowedToolName(trimmedWhole.orEmpty()) && isAllowedToolName(currentName) &&
                        normalizedToolName(trimmedWhole.orEmpty()) == normalizedToolName(currentName)
                    ) {
                        // Exact repeated full tool name is safe across deltas.
                    } else {
                        val candidate = currentName + n
                        val validName = if (isFullMessage) {
                            isAllowedToolName(candidate)
                        } else {
                            isAllowedToolNamePrefix(candidate)
                        }
                        if (!validName) {
                            throw ModelFormatException("模型返回了未声明的工具名（${sanitizeToolNameForError(candidate)}）。")
                        }
                        slot.name.append(n)
                    }
                } else if (isFullMessage && !isAllowedToolName(currentName)) {
                    throw ModelFormatException("模型未提供有效动作工具名。")
                }
                fn["arguments"]?.asStringOrNull()?.let { slot.arguments.append(it) }
            } else if (isFullMessage) {
                throw ModelFormatException("模型未提供动作工具名。")
            }
        }
    }

    private fun addResponsesEvent(type: String, root: JsonValue.Obj) {
        when (type) {
            "response.output_text.delta" -> {
                root["delta"]?.asStringOrNull()?.takeIf { it.isNotEmpty() }?.let {
                    sawOutputTextDelta = true
                    appendContentChunk(it)
                }
            }
            "response.output_text.done" -> {
                if (!sawOutputTextDelta && textBuf.isEmpty() && !inThinkBlock && thinkTagBuf.isEmpty()) {
                    root["text"]?.asStringOrNull()?.let {
                        sawOutputTextDelta = true
                        appendContentChunk(it)
                    }
                }
            }
            "response.reasoning_summary_text.delta", "response.reasoning_text.delta" -> {
                root["delta"]?.asStringOrNull()?.takeIf { it.isNotEmpty() }?.let {
                    sawResponsesReasoningDelta = true
                    reasoningBuf.append(it)
                }
            }
            "response.reasoning_summary_text.done", "response.reasoning_text.done" -> {
                if (!sawResponsesReasoningDelta) {
                    root["text"]?.asStringOrNull()?.takeIf { it.isNotEmpty() }?.let { reasoningBuf.append(it) }
                }
            }
            "response.output_item.added", "response.output_item.done" -> {
                val item = root["item"]?.asObjOrNull() ?: return
                val outIdx = parseOutputIndexOrThrow(root["output_index"])
                when (item["type"]?.asStringOrNull()) {
                    "function_call" -> recordResponsesCall(
                        itemId = item["id"]?.asStringOrNull(),
                        callId = item["call_id"]?.asStringOrNull(),
                        fnName = item["name"]?.asStringOrNull(),
                        args = item["arguments"]?.asStringOrNull(),
                        appendArgs = false,
                        outputIndex = outIdx
                    )
                    "reasoning" -> if (type == "response.output_item.done") extractReasoningFromItem(item)
                }
            }
            "response.function_call_arguments.delta" -> recordResponsesCall(
                itemId = root["item_id"]?.asStringOrNull(),
                callId = root["call_id"]?.asStringOrNull(),
                fnName = root["name"]?.asStringOrNull(),
                args = root["delta"]?.asStringOrNull(),
                appendArgs = true,
                outputIndex = parseOutputIndexOrThrow(root["output_index"])
            )
            "response.function_call_arguments.done" -> recordResponsesCall(
                itemId = root["item_id"]?.asStringOrNull(),
                callId = root["call_id"]?.asStringOrNull(),
                fnName = root["name"]?.asStringOrNull(),
                args = root["arguments"]?.asStringOrNull(),
                appendArgs = false,
                outputIndex = parseOutputIndexOrThrow(root["output_index"])
            )
            "response.completed" -> {
                val resp = root["response"]?.asObjOrNull()
                if (resp != null) {
                    parseUsageIfPresent(resp["usage"]?.asObjOrNull())
                    val status = resp["status"]?.asStringOrNull()
                    if (status != null && status != "completed") {
                        throw ModelFormatException("最终响应未完成（$status），未执行。")
                    }
                    val output = resp["output"]?.asArrOrNull()
                    if (output != null) {
                        addResponsesObject(output, status)
                        return
                    }
                }
                assertFinalToolNamesValid()
                finishReason = "stop"
                finishThinkStream()
                spokenFilter.finish()
                ended = true
            }
            "response.incomplete" -> {
                val resp = root["response"]?.asObjOrNull()
                if (resp != null) {
                    parseUsageIfPresent(resp["usage"]?.asObjOrNull())
                }
                val errObj = resp?.get("error")?.asObjOrNull() ?: root["error"]?.asObjOrNull()
                if (errObj != null) {
                    val detail = formatResponsesError(errObj, fallbackMessage = root["message"]?.asStringOrNull())
                    throw ModelTransportException(
                        if (detail.isNotEmpty()) "模型响应未完成：$detail" else "模型响应未完成或失败，已阻止执行。",
                        retryable = false
                    )
                }
                if (resp != null) {
                    resp["output"]?.asArrOrNull()?.items?.forEach {
                        val item = it.asObjOrNull()
                        if (item?.get("type")?.asStringOrNull() == "reasoning") extractReasoningFromItem(item)
                    }
                    val reason = resp["incomplete_details"]?.asObjOrNull()?.get("reason")?.asStringOrNull()
                    if (reason == "max_output_tokens" || reason == "max_tokens") {
                        finishReason = "length"
                        finishThinkStream()
                        spokenFilter.finish()
                        return
                    }
                    if (!reason.isNullOrBlank()) {
                        throw ModelFormatException("模型响应未完成（${EndpointValidator.redactErrorSnippet(reason, 64)}），已阻止执行。")
                    }
                }
                throw ModelFormatException("模型响应未完成或失败，已阻止执行。")
            }
            "response.failed", "error" -> {
                val errObj = root["response"]?.asObjOrNull()?.get("error")?.asObjOrNull()
                    ?: root["error"]?.asObjOrNull()
                val detail = formatResponsesError(errObj, fallbackMessage = root["message"]?.asStringOrNull())
                throw ModelTransportException(
                    if (detail.isNotEmpty()) "模型响应失败：$detail" else "模型响应失败，已阻止执行。",
                    retryable = false
                )
            }
        }
    }

    private fun addResponsesObject(output: JsonValue.Arr, status: String?) {
        if (status != null && status != "completed") {
            throw ModelFormatException("模型输出状态异常（$status），已阻止执行。")
        }
        val priorSlotCount = toolSlots.size
        var callCount = 0
        val seenSlots = mutableSetOf<Int>()
        var finalText: String? = null
        val maxCalls = if (allowMicroBatch) MAX_MICRO_BATCH_STEPS else 1

        output.items.forEachIndexed { rawIdx, raw ->
            val item = raw.asObjOrNull() ?: return@forEachIndexed
            val itemType = item["type"]?.asStringOrNull()
            val itemStatus = item["status"]?.asStringOrNull()
            if (itemStatus != null && itemStatus != "completed" && (itemType == "function_call" || itemType == "message")) {
                throw ModelFormatException("模型输出项未完成，未执行。")
            }
            when (itemType) {
                "function_call" -> {
                    val curIdx = callCount++
                    if (callCount > maxCalls) {
                        throw ModelFormatException(
                            if (allowMicroBatch) "模型单轮微批动作数超过上限（$MAX_MICRO_BATCH_STEPS），已拒绝。"
                            else "模型试图在同一轮执行多个动作，已拒绝。"
                        )
                    }
                    val matched = recordResponsesCall(
                        itemId = item["id"]?.asStringOrNull(),
                        callId = item["call_id"]?.asStringOrNull(),
                        fnName = item["name"]?.asStringOrNull(),
                        args = item["arguments"]?.asStringOrNull(),
                        appendArgs = false,
                        outputCallIndex = curIdx,
                        outputIndex = rawIdx
                    )
                    if (!seenSlots.add(matched)) {
                        throw ModelFormatException("终态输出存在重复动作槽位，已拒绝。")
                    }
                }
                "message" -> {
                    item["content"]?.asArrOrNull()?.items?.forEach { block ->
                        val bObj = block.asObjOrNull()
                        if (bObj?.get("type")?.asStringOrNull() == "output_text") {
                            bObj["text"]?.asStringOrNull()?.let { finalText = (finalText ?: "") + it }
                        }
                    }
                }
                "reasoning" -> extractReasoningFromItem(item)
            }
        }
        if (priorSlotCount > 0 && (seenSlots.size != priorSlotCount || toolSlots.size != priorSlotCount)) {
            throw ModelFormatException("流式动作列表与最终提交结果不一致，未执行。")
        }
        assertFinalToolNamesValid()
        finishThinkStream()
        if (finalText != null) {
            if (!sawOutputTextDelta && textBuf.isEmpty()) {
                appendContentChunk(finalText!!)
                finishThinkStream()
            } else {
                val cleanFinal = SpokenDeltaFilter.stripThinkingBlocks(finalText!!).trim()
                if (textBuf.toString().trim() != cleanFinal) {
                    throw ModelFormatException("流式文本与最终结果冲突，未执行。")
                }
            }
        }
        finishReason = status ?: "completed"
        spokenFilter.finish()
        ended = true
    }

    private fun parseOutputIndexOrThrow(value: JsonValue?): Int? {
        if (value == null || value is JsonValue.Null) return null
        val parsed = value.asExactIntOrNull()
            ?: throw ModelFormatException("模型返回了非法的输出序号，已拒绝。")
        if (parsed < 0) {
            throw ModelFormatException("模型返回了非法的输出序号（$parsed），已拒绝。")
        }
        return parsed
    }

    private fun assertFinalToolNamesValid() {
        for (slot in toolSlots) {
            val name = slot.name.toString()
            if (!isAllowedToolName(name)) {
                throw ModelFormatException("模型返回了未声明的工具名（${sanitizeToolNameForError(name)}）。")
            }
        }
    }

    private fun recordResponsesCall(
        itemId: String?,
        callId: String?,
        fnName: String?,
        args: String?,
        appendArgs: Boolean,
        outputCallIndex: Int? = null,
        outputIndex: Int? = null
    ): Int {
        if (outputIndex != null && outputIndex < 0) {
            throw ModelFormatException("模型返回了非法的输出序号（$outputIndex），已拒绝。")
        }
        val cleanItemId = itemId?.takeIf { it.isNotEmpty() }
        val cleanCallId = callId?.takeIf { it.isNotEmpty() }
        val cleanFnName = fnName?.trim()?.takeIf { it.isNotEmpty() }
        val slotIdx: Int
        if (!allowMicroBatch) {
            if (toolSlots.isEmpty()) toolSlots.add(ToolSlot(0, outputIndex = outputIndex))
            slotIdx = 0
            val slot = toolSlots[0]
            if (outputIndex != null) {
                if (slot.outputIndex != null && slot.outputIndex != outputIndex) {
                    throw ModelFormatException("检测到第二个动作，已停止。")
                }
                slot.outputIndex = outputIndex
            }
            if (cleanItemId != null) {
                if (slot.itemId != null && slot.itemId != cleanItemId) throw ModelFormatException("检测到第二个动作，已停止。")
                slot.itemId = cleanItemId
            }
            if (cleanCallId != null) {
                if (slot.callId != null && slot.callId != cleanCallId) throw ModelFormatException("检测到第二个动作，已停止。")
                slot.callId = cleanCallId
            }
            if (cleanFnName != null) {
                if (!isAllowedToolName(cleanFnName) ||
                    (slot.name.isNotEmpty() && normalizedToolName(slot.name.toString()) != normalizedToolName(cleanFnName))
                ) {
                    throw ModelFormatException("模型返回了未声明的工具名（${sanitizeToolNameForError(cleanFnName)}）。")
                }
                if (slot.name.isEmpty()) slot.name.append(cleanFnName)
            }
        } else {
            if (cleanFnName != null && !isAllowedToolName(cleanFnName)) {
                throw ModelFormatException("模型返回了未声明的工具名（${sanitizeToolNameForError(cleanFnName)}）。")
            }
            val itemMatch = cleanItemId?.let { id -> toolSlots.indexOfFirst { it.itemId == id }.takeIf { it >= 0 } }
            val callMatch = cleanCallId?.let { id -> toolSlots.indexOfFirst { it.callId == id }.takeIf { it >= 0 } }
            val outputIdxMatch = outputIndex?.let { oi -> toolSlots.indexOfFirst { it.outputIndex == oi }.takeIf { it >= 0 } }
            if (itemMatch != null && callMatch != null && itemMatch != callMatch) {
                throw ModelFormatException("动作槽位 call_id/item_id 冲突，已停止。")
            }
            if (outputIdxMatch != null && itemMatch != null && outputIdxMatch != itemMatch) {
                throw ModelFormatException("动作槽位 output_index/item_id 冲突，已停止。")
            }
            if (outputIdxMatch != null && callMatch != null && outputIdxMatch != callMatch) {
                throw ModelFormatException("动作槽位 output_index/call_id 冲突，已停止。")
            }
            slotIdx = when {
                itemMatch != null -> {
                    val slot = toolSlots[itemMatch]
                    if (cleanCallId != null) {
                        val old = slot.callId
                        if (old != null && old != cleanCallId) throw ModelFormatException("同一动作槽位 call_id 变更，已停止。")
                        slot.callId = cleanCallId
                    }
                    if (outputIndex != null) {
                        if (slot.outputIndex != null && slot.outputIndex != outputIndex) {
                            throw ModelFormatException("同一动作槽位 output_index 变更，已停止。")
                        }
                        slot.outputIndex = outputIndex
                    }
                    itemMatch
                }
                callMatch != null -> {
                    val slot = toolSlots[callMatch]
                    if (cleanItemId != null) {
                        val old = slot.itemId
                        if (old != null && old != cleanItemId) throw ModelFormatException("动作槽位复用相同 call_id，已停止。")
                        slot.itemId = cleanItemId
                    }
                    if (outputIndex != null) {
                        if (slot.outputIndex != null && slot.outputIndex != outputIndex) {
                            throw ModelFormatException("同一动作槽位 output_index 变更，已停止。")
                        }
                        slot.outputIndex = outputIndex
                    }
                    callMatch
                }
                cleanItemId == null && cleanCallId == null -> {
                    when {
                        outputIdxMatch != null -> outputIdxMatch
                        outputCallIndex != null && outputCallIndex < toolSlots.size &&
                            toolSlots[outputCallIndex].itemId == null &&
                            toolSlots[outputCallIndex].callId == null &&
                            (outputIndex == null || toolSlots[outputCallIndex].outputIndex == null ||
                                toolSlots[outputCallIndex].outputIndex == outputIndex) -> {
                            if (outputIndex != null) toolSlots[outputCallIndex].outputIndex = outputIndex
                            outputCallIndex
                        }
                        outputCallIndex == null && outputIndex == null && toolSlots.size == 1 &&
                            toolSlots[0].itemId == null && toolSlots[0].callId == null -> 0
                        toolSlots.isEmpty() || outputCallIndex == toolSlots.size -> {
                            if (toolSlots.size >= MAX_MICRO_BATCH_STEPS) {
                                throw ModelFormatException("模型单轮微批动作数超过上限（$MAX_MICRO_BATCH_STEPS），已拒绝。")
                            }
                            toolSlots.add(ToolSlot(toolSlots.size, outputIndex = outputIndex))
                            toolSlots.lastIndex
                        }
                        outputIndex != null && toolSlots.size < MAX_MICRO_BATCH_STEPS -> {
                            toolSlots.add(ToolSlot(toolSlots.size, outputIndex = outputIndex))
                            toolSlots.lastIndex
                        }
                        else -> throw ModelFormatException("多动作流式事件缺少标识，无法安全匹配槽位。")
                    }
                }
                else -> {
                    if (outputIdxMatch != null) {
                        val slot = toolSlots[outputIdxMatch]
                        if (cleanItemId != null && slot.itemId != null && slot.itemId != cleanItemId) {
                            throw ModelFormatException("同一 output_index 出现不同 item_id，已停止。")
                        }
                        if (cleanCallId != null && slot.callId != null && slot.callId != cleanCallId) {
                            throw ModelFormatException("同一 output_index 出现不同 call_id，已停止。")
                        }
                        if (cleanItemId != null) slot.itemId = cleanItemId
                        if (cleanCallId != null) slot.callId = cleanCallId
                        outputIdxMatch
                    } else {
                        if (toolSlots.size >= MAX_MICRO_BATCH_STEPS) {
                            throw ModelFormatException("模型单轮微批动作数超过上限（$MAX_MICRO_BATCH_STEPS），已拒绝。")
                        }
                        toolSlots.add(ToolSlot(toolSlots.size, itemId = cleanItemId, callId = cleanCallId, outputIndex = outputIndex))
                        toolSlots.lastIndex
                    }
                }
            }
            if (cleanFnName != null && toolSlots[slotIdx].name.isEmpty()) {
                toolSlots[slotIdx].name.append(cleanFnName)
            }
        }
        if (args != null) {
            val slot = toolSlots[slotIdx]
            if (appendArgs) {
                slot.arguments.append(args)
            } else if (slot.arguments.isEmpty()) {
                slot.arguments.append(args)
            } else if (args.isNotEmpty() && slot.arguments.toString() != args) {
                val oldCanon = canonicalJsonObject(slot.arguments.toString())
                val newCanon = canonicalJsonObject(args)
                if (oldCanon != newCanon) {
                    throw ModelFormatException("流式动作与提交的参数冲突，未执行。")
                }
            }
        }
        return slotIdx
    }

    private fun canonicalJsonObject(raw: String): String {
        val res = StrictJson.parse(raw, maxBytes = 65_536)
        val obj = (res as? StrictJsonResult.Success)?.value?.asObjOrNull()
            ?: throw ModelFormatException("流式动作与提交的参数冲突，未执行。")
        return StrictJson.stringify(obj, sortObjectKeys = true)
    }

    private fun extractReasoningFromItem(item: JsonValue.Obj) {
        if (sawResponsesReasoningDelta) return
        item["summary"]?.asArrOrNull()?.items?.forEach { block ->
            val obj = block.asObjOrNull()
            val t = obj?.get("text")?.asStringOrNull() ?: obj?.get("summary_text")?.asStringOrNull()
            if (!t.isNullOrEmpty()) reasoningBuf.append(t)
        }
        item["content"]?.asArrOrNull()?.items?.forEach { block ->
            val obj = block.asObjOrNull()
            val t = obj?.get("text")?.asStringOrNull() ?: obj?.get("reasoning_text")?.asStringOrNull()
            if (!t.isNullOrEmpty()) reasoningBuf.append(t)
        }
    }

    private fun appendContentChunk(chunk: String) {
        if (chunk.isEmpty()) return
        spokenFilter.push(chunk)
        for (ch in chunk) {
            if (!inThinkBlock) {
                if (thinkTagBuf.isEmpty()) {
                    if (ch == '<') thinkTagBuf.append('<') else textBuf.append(ch)
                } else {
                    thinkTagBuf.append(ch)
                    val lower = thinkTagBuf.toString().lowercase()
                    when {
                        lower == "<think>" -> {
                            inThinkBlock = true
                            thinkTagBuf.setLength(0)
                        }
                        !"<think>".startsWith(lower) -> {
                            if (ch == '<') {
                                textBuf.append(thinkTagBuf, 0, thinkTagBuf.length - 1)
                                thinkTagBuf.setLength(0)
                                thinkTagBuf.append('<')
                            } else {
                                textBuf.append(thinkTagBuf)
                                thinkTagBuf.setLength(0)
                            }
                        }
                    }
                }
            } else {
                if (thinkTagBuf.isEmpty()) {
                    if (ch == '<') thinkTagBuf.append('<') else reasoningBuf.append(ch)
                } else {
                    thinkTagBuf.append(ch)
                    val lower = thinkTagBuf.toString().lowercase()
                    when {
                        lower == "</think>" -> {
                            inThinkBlock = false
                            thinkTagBuf.setLength(0)
                        }
                        !"</think>".startsWith(lower) -> {
                            thinkTagBuf.setLength(0)
                            if (ch == '<') thinkTagBuf.append('<') else reasoningBuf.append(ch)
                        }
                    }
                }
            }
        }
    }

    private fun finishThinkStream() {
        if (thinkTagBuf.isEmpty()) return
        if (inThinkBlock) reasoningBuf.append(thinkTagBuf) else textBuf.append(thinkTagBuf)
        thinkTagBuf.setLength(0)
    }

    companion object {
        const val MAX_TOTAL_BYTES = 384_000
        const val MAX_MICRO_BATCH_STEPS = 4
        private val KIND_CLICK_REGEX = Regex("\"kind\"\\s*:\\s*\"click\"")
        private val NON_CLICK_GEOMETRY_REGEX = Regex("\"(?:from|to|points)\"\\s*:")
        private val VALID_SITE_STATUSES = setOf("matched", "different", "uncertain")

        private fun formatResponsesError(errObj: JsonValue.Obj?, fallbackMessage: String?): String {
            val code = errObj?.get("code")?.asStringOrNull()
                ?: errObj?.get("type")?.asStringOrNull()
            val param = errObj?.get("param")?.asStringOrNull()
            val msg = errObj?.get("message")?.asStringOrNull() ?: fallbackMessage
            val parts = mutableListOf<String>()
            if (!code.isNullOrBlank()) {
                parts.add("code=${EndpointValidator.redactErrorSnippet(code, 48)}")
            }
            if (!param.isNullOrBlank()) {
                parts.add("param=${EndpointValidator.redactErrorSnippet(param, 48)}")
            }
            if (!msg.isNullOrBlank()) {
                parts.add(EndpointValidator.redactErrorSnippet(msg, 120))
            }
            return parts.joinToString(" ")
        }

        private fun sanitizeToolNameForError(raw: String?): String {
            val input = raw.orEmpty().trim()
            if (input.isEmpty()) return "empty"
            val redacted = TextSecurity.redactSensitive(input)
            if (redacted != input || TextSecurity.containsSecret(input) || TextSecurity.containsSecret(redacted)) {
                return "redacted"
            }
            val cleaned = redacted.replace(Regex("[^A-Za-z0-9_.:-]"), "").take(32)
            return cleaned.ifEmpty { "empty" }
        }

        private fun delimitedInt(key: String, raw: String): Int? {
            val regex = Regex("\"$key\"\\s*:\\s*(\\d{1,5})\\s*[,}]")
            return regex.find(raw)?.groupValues?.getOrNull(1)?.toIntOrNull()
        }

        fun stripCodeFence(raw: String): String {
            if (!raw.startsWith("```")) return raw
            val lines = raw.split('\n').toMutableList()
            if (lines.firstOrNull()?.startsWith("```") == true) lines.removeAt(0)
            if (lines.lastOrNull()?.trim() == "```") lines.removeAt(lines.lastIndex)
            return lines.joinToString("\n").trim()
        }
    }
}
