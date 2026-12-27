package com.aircue.android.engine

import com.aircue.android.safety.JsonValue
import com.aircue.android.safety.StrictJson
import com.aircue.android.safety.StrictJsonResult
import com.aircue.android.safety.TextSecurity
import com.aircue.android.telemetry.NanoClock
import com.aircue.android.voice.SpeechBargeIn
import java.util.UUID

/**
 * Full-duplex server-VAD turn router adapted from AirCue macOS `LiveTurnRouter.swift`.
 *
 * Invariants:
 * - One server-VAD item owns at most ONE terminal model response.
 * - Transcript completion and `response.done` may arrive in either order.
 * - Deltas never execute desktop/mobile actions; only emergency stop runs on partial text.
 * - Late `response.created` arriving after an unassigned cancellation is quarantined for [QUARANTINE_NANOS]
 *   so an orphaned reply can never poison the next user utterance.
 */
class LiveTurnRouter(
    private val nanoClock: NanoClock = NanoClock.SYSTEM,
    private val onHeard: (String) -> Unit = {},
    private val onSpeech: () -> Unit = {},
    private val onSpeechEnd: () -> Unit = {},
    private val onStop: () -> Unit = {},
    private val onCancelResponse: () -> Unit = {},
    private val onRequest: (LiveTurnRequest) -> Unit = {},
    private val onMissingSpeech: (String) -> Unit = {},
    private val onSettled: () -> Unit = {},
    private val isDictationProtectedProvider: () -> Boolean = { false }
) {
    data class LiveTurnRequest(
        val id: String = UUID.randomUUID().toString(),
        val epoch: Long,
        val utterance: String,
        val toolName: String?,
        val argumentsJson: String?,
        val messageText: String?,
        val callId: String?,
        val needsIntentReview: Boolean,
        val startNanos: Long
    )

    private class Turn(
        val id: String,
        val epoch: Long,
        val startNanos: Long
    ) {
        var endNanos: Long? = null
        var partial: String = ""
        var transcript: String? = null
        var stopSent: Boolean = false
        var responseId: String? = null
        var callId: String? = null
        var toolName: String? = null
        var committedArgs: String? = null
        var committedText: String? = null
        var invalidStream: Boolean = false
        var resultObj: JsonValue.Obj? = null
        var failed: Boolean = false
    }

    private data class QuarantineWindow(val createdNanos: Long, val expiresNanos: Long)

    private val lock = Any()
    private var activeTurn: Turn? = null
    private var epoch: Long = 0L
    private val seenIds = ArrayDeque<String>()
    private val unassignedExpiries = ArrayDeque<QuarantineWindow>()

    val currentEpoch: Long get() = synchronized(lock) { epoch }
    val isWaiting: Boolean get() = synchronized(lock) { activeTurn != null }
    val isSpeechOpen: Boolean get() = synchronized(lock) { activeTurn != null && activeTurn?.endNanos == null }

    fun supersede() {
        var cancel = false
        synchronized(lock) {
            activeTurn?.let { t ->
                cancel = retireLocked(t, sendCancel = true, quarantine = true)
            }
            epoch++
        }
        if (cancel) onCancelResponse()
    }

    fun reset() {
        synchronized(lock) {
            activeTurn = null
            unassignedExpiries.clear()
            seenIds.clear()
            epoch = 0L
        }
    }

    fun ingestJsonEvent(rawJson: String) {
        val parsed = StrictJson.parse(rawJson, repairCommas = true)
        val obj = (parsed as? StrictJsonResult.Success)?.value?.asObjOrNull() ?: return
        ingest(obj)
    }

    fun ingest(event: JsonValue.Obj) {
        val type = event["type"]?.asStringOrNull() ?: return
        val itemId = event["item_id"]?.asStringOrNull()?.trim()

        var emitSpeech = false
        var emitSpeechEnd = false
        var emitHeard: String? = null
        var emitStop = false
        var emitCancel = false
        var emitRequest: LiveTurnRequest? = null
        var emitMissing: String? = null
        var emitSettled = false

        synchronized(lock) {
            val now = nanoClock.nowNanos()
            pruneUnassignedLocked(now)

            if (type == "input_audio_buffer.speech_started") {
                val id = if (!itemId.isNullOrEmpty()) itemId else UUID.randomUUID().toString()
                if (id != activeTurn?.id && id !in seenIds) {
                    activeTurn?.let { prior ->
                        if (retireLocked(prior, sendCancel = true, quarantine = true)) {
                            emitCancel = true
                        }
                    }
                    epoch++
                    activeTurn = Turn(id, epoch, now)
                    emitSpeech = true
                }
                // Release lock before callbacks
            } else if (type == "response.created") {
                val respObj = event["response"]?.asObjOrNull()
                val respId = respObj?.get("id")?.asStringOrNull()?.trim()
                if (!respId.isNullOrEmpty() && respId !in seenIds) {
                    if (unassignedExpiries.isNotEmpty()) {
                        unassignedExpiries.removeFirst()
                        rememberLocked(respId)
                        activeTurn?.let { t ->
                            if (t.endNanos != null && t.responseId == null) {
                                t.invalidStream = true
                                t.responseId = respId
                            }
                        }
                    } else {
                        val t = activeTurn
                        if (t != null && t.responseId == null && t.resultObj == null) {
                            if (t.endNanos == null) {
                                rememberLocked(respId)
                            } else {
                                t.responseId = respId
                            }
                        }
                    }
                }
            } else {
                val t = activeTurn ?: return
                if ((type.startsWith("conversation.item.input_audio_transcription.") ||
                        type == "input_audio_buffer.speech_stopped") &&
                    itemId != null && itemId != t.id
                ) {
                    return
                }
                when (type) {
                    "input_audio_buffer.speech_stopped" -> {
                        if (t.endNanos == null) {
                            t.endNanos = now
                            if (now - t.startNanos >= 400_000_000L) {
                                while (unassignedExpiries.isNotEmpty() && unassignedExpiries.first().createdNanos <= t.startNanos) {
                                    unassignedExpiries.removeFirst()
                                }
                            }
                            emitSpeechEnd = true
                        }
                    }
                    "conversation.item.input_audio_transcription.text",
                    "conversation.item.input_audio_transcription.delta" -> {
                        if (t.transcript != null || t.failed) return
                        val delta = event["delta"]?.asStringOrNull()
                        t.partial = if (!delta.isNullOrEmpty()) {
                            t.partial + delta
                        } else {
                            (event["text"]?.asStringOrNull().orEmpty()) + (event["stash"]?.asStringOrNull().orEmpty())
                        }
                        if (CodePointUtil.codePointCount(t.partial) > 4000) {
                            if (retireLocked(t, sendCancel = true, quarantine = true)) emitCancel = true
                            emitSettled = true
                        } else {
                            emitHeard = TextSecurity.redactSensitive(t.partial)
                            val sanitizedPartial = TextSecurity.stripInvisibleChars(t.partial)
                            if (!t.stopSent && SpeechBargeIn.isStop(sanitizedPartial, partial = true, dictationProtected = isDictationProtectedProvider())) {
                                t.stopSent = true
                                emitStop = true
                            }
                        }
                    }
                    "conversation.item.input_audio_transcription.failed",
                    "conversation.item.input_audio_transcription.completed" -> {
                        if (t.transcript != null || t.failed) return
                        val text = event["transcript"]?.asStringOrNull()?.trim().orEmpty()
                        if (type.endsWith(".failed") || text.isEmpty() ||
                            CodePointUtil.codePointCount(text) > 4000 ||
                            TextSecurity.containsSecret(text)
                        ) {
                            t.failed = true
                        } else {
                            emitHeard = text
                            val sanitizedFinal = TextSecurity.stripInvisibleChars(text)
                            if (SpeechBargeIn.isStop(sanitizedFinal, partial = false, dictationProtected = isDictationProtectedProvider())) {
                                if (retireLocked(t, sendCancel = true, quarantine = true)) emitCancel = true
                                if (!t.stopSent) emitStop = true
                                emitSettled = true
                            } else {
                                t.transcript = text
                            }
                        }
                        if (activeTurn === t) {
                            if (t.endNanos == null) {
                                t.endNanos = now
                                emitSpeechEnd = true
                            }
                            if (t.resultObj != null) {
                                val resolved = resolveLocked(t)
                                emitRequest = resolved.first
                                emitMissing = resolved.second
                                emitSettled = true
                            }
                        }
                    }
                    "response.function_call_arguments.done" -> {
                        val respId = event["response_id"]?.asStringOrNull()
                        if (respId == t.responseId && t.resultObj == null && !t.invalidStream) {
                            val args = event["arguments"]?.asStringOrNull()
                            if (!args.isNullOrBlank()) {
                                val prev = t.committedArgs
                                if (prev != null && prev.trim() != args.trim()) {
                                    t.invalidStream = true
                                }
                                t.committedArgs = args
                            }
                            event["call_id"]?.asStringOrNull()?.let { if (it.isNotEmpty()) t.callId = it }
                            event["name"]?.asStringOrNull()?.let { if (it.isNotEmpty()) t.toolName = it }
                        }
                    }
                    "response.text.done", "response.output_text.done" -> {
                        val respId = event["response_id"]?.asStringOrNull()
                        if (respId == t.responseId && t.resultObj == null && !t.invalidStream) {
                            t.committedText = event["text"]?.asStringOrNull()
                        }
                    }
                    "response.done" -> {
                        val resp = event["response"]?.asObjOrNull() ?: return
                        val respId = resp["id"]?.asStringOrNull() ?: return
                        if (respId != t.responseId || t.resultObj != null) return
                        t.resultObj = resp
                        val status = resp["status"]?.asStringOrNull()
                        if (status == "cancelled" || status == "canceled") {
                            retireLocked(t, sendCancel = false, quarantine = false)
                            emitSettled = true
                        } else if (t.failed || t.transcript != null) {
                            val resolved = resolveLocked(t)
                            emitRequest = resolved.first
                            emitMissing = resolved.second
                            emitSettled = true
                        }
                    }
                }
            }
        }

        if (emitSpeech) onSpeech()
        if (emitSpeechEnd) onSpeechEnd()
        emitHeard?.let(onHeard)
        if (emitCancel) onCancelResponse()
        if (emitStop) onStop()
        emitRequest?.let(onRequest)
        emitMissing?.let(onMissingSpeech)
        if (emitSettled) onSettled()
    }

    private fun resolveLocked(t: Turn): Pair<LiveTurnRequest?, String?> {
        endTurnLocked(t)
        if (t.stopSent) return null to null
        val transcript = t.transcript
        if (transcript == null) {
            return null to "没有听清完整指令，请再说一次。"
        }
        val resp = t.resultObj
        val status = resp?.get("status")?.asStringOrNull()
        if (t.invalidStream || status != "completed") {
            return LiveTurnRequest(
                epoch = t.epoch,
                utterance = transcript,
                toolName = null,
                argumentsJson = null,
                messageText = null,
                callId = t.callId,
                needsIntentReview = true,
                startNanos = t.startNanos
            ) to null
        }

        val outputArr = resp["output"]?.asArrOrNull()?.items.orEmpty()
        val calls = outputArr.mapNotNull { it.asObjOrNull() }.filter { it["type"]?.asStringOrNull() == "function_call" }
        val messages = outputArr.mapNotNull { it.asObjOrNull() }.filter { it["type"]?.asStringOrNull() == "message" }

        if (calls.size > 1 || messages.size > 1) {
            return null to "收到冲突的多项回复，未操作。请再说一次。"
        }
        val call = calls.firstOrNull()
        if (call != null) {
            val cid = call["call_id"]?.asStringOrNull() ?: t.callId
            if (cid.isNullOrEmpty() || cid.length > 256 || cid in seenIds) {
                return null to "缺少有效工具调用标识，未操作。"
            }
            rememberLocked(cid)
            val name = call["name"]?.asStringOrNull() ?: t.toolName
            val args = call["arguments"]?.asStringOrNull() ?: t.committedArgs
            return LiveTurnRequest(
                epoch = t.epoch,
                utterance = transcript,
                toolName = name,
                argumentsJson = args,
                messageText = null,
                callId = cid,
                needsIntentReview = args.isNullOrBlank(),
                startNanos = t.startNanos
            ) to null
        }

        val msg = messages.firstOrNull()
        val msgText = msg?.get("content")?.asArrOrNull()?.items?.firstOrNull()?.asObjOrNull()?.get("text")?.asStringOrNull()
            ?: t.committedText
        return LiveTurnRequest(
            epoch = t.epoch,
            utterance = transcript,
            toolName = null,
            argumentsJson = null,
            messageText = msgText,
            callId = null,
            needsIntentReview = true,
            startNanos = t.startNanos
        ) to null
    }

    private fun endTurnLocked(t: Turn) {
        if (activeTurn !== t) return
        t.responseId?.let(::rememberLocked)
        rememberLocked(t.id)
        activeTurn = null
    }

    private fun retireLocked(t: Turn, sendCancel: Boolean, quarantine: Boolean): Boolean {
        if (activeTurn !== t) return false
        val cancel = sendCancel && t.endNanos != null && t.resultObj == null
        if (quarantine && cancel && t.responseId == null) {
            val now = nanoClock.nowNanos()
            unassignedExpiries.addLast(QuarantineWindow(now, now + QUARANTINE_NANOS))
        }
        endTurnLocked(t)
        return cancel
    }

    private fun rememberLocked(id: String) {
        seenIds.addLast(id)
        while (seenIds.size > MAX_SEEN_IDS) {
            seenIds.removeFirst()
        }
    }

    private fun pruneUnassignedLocked(nowNanos: Long) {
        while (unassignedExpiries.isNotEmpty() && unassignedExpiries.first().expiresNanos <= nowNanos) {
            unassignedExpiries.removeFirst()
        }
    }

    companion object {
        const val MAX_SEEN_IDS = 128
        const val QUARANTINE_NANOS = 450_000_000L // 450ms
    }
}
