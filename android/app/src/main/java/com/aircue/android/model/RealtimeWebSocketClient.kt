package com.aircue.android.model

import com.aircue.android.safety.JsonValue
import com.aircue.android.safety.StrictJson
import com.aircue.android.safety.StrictJsonResult
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import java.io.Closeable
import java.util.Base64
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

/**
 * Structured error for Realtime WebSocket failures preserving HTTP status, WS close code,
 * redacted reason, and retryability.
 */
class RealtimeTransportException(
    httpStatus: Int = 0,
    val closeCode: Int = 0,
    val closeReason: String? = null,
    underlyingDescription: String = "",
    retryable: Boolean,
    cause: Throwable? = null
) : ModelTransportException(
    message = buildMessage(httpStatus, closeCode, closeReason, underlyingDescription),
    httpStatus = httpStatus,
    retryable = if (httpStatus == 401 || httpStatus == 403) false else retryable,
    cause = cause
) {
    companion object {
        fun isRetryableCloseCode(code: Int): Boolean = code in setOf(1001, 1006, 1009, 1011, 1012, 1013)

        private fun buildMessage(httpStatus: Int, closeCode: Int, closeReason: String?, desc: String): String {
            val parts = mutableListOf<String>()
            if (httpStatus > 0 && httpStatus != 101) parts.add("HTTP $httpStatus")
            if (closeCode > 0) parts.add("close=$closeCode")
            closeReason?.takeIf { it.isNotBlank() }?.let {
                parts.add(EndpointValidator.redactErrorSnippet(it, 160))
            }
            desc.takeIf { it.isNotBlank() }?.let {
                parts.add(EndpointValidator.redactErrorSnippet(it, 200))
            }
            return if (parts.isEmpty()) "实时流连接断开。" else "实时流连接断开（${parts.joinToString("，")}）。"
        }
    }
}

/**
 * Transport abstraction so [RealtimeWebSocketClient] is 100% pure-JVM testable
 * without live network sockets.
 */
interface RealtimeWebSocketTransport : Closeable {
    fun sendText(text: String): Boolean
    fun queueSizeBytes(): Long
    fun closeGracefully(code: Int = 1001, reason: String = "closing")
    override fun close()
}

interface RealtimeWebSocketCallbacks {
    fun onOpen()
    fun onTextMessage(text: String)
    fun onClosing(code: Int, reason: String)
    fun onClosed(code: Int, reason: String)
    fun onFailure(error: Throwable, httpStatus: Int)
}

fun interface RealtimeWebSocketFactory {
    fun open(url: String, apiKey: String, callbacks: RealtimeWebSocketCallbacks): RealtimeWebSocketTransport
}

/**
 * Coordinates RFC 6455 close handshakes without truncating outgoing close frames:
 * cancels immediately only when `close()` returns `false`, otherwise schedules a bounded
 * grace cancel that is aborted once `onClosed`/`onFailure` arrives.
 */
internal class GracefulCloseTransport(
    private val sendFn: (String) -> Boolean,
    private val queueSizeFn: () -> Long,
    private val closeFn: (Int, String) -> Boolean,
    private val cancelFn: () -> Unit,
    private val scheduler: ScheduledExecutorService,
    private val graceMs: Long = DEFAULT_CLOSE_GRACE_MS
) : RealtimeWebSocketTransport {
    private val closed = AtomicBoolean(false)
    private val handshakeFinished = AtomicBoolean(false)
    private val pendingCancel = AtomicReference<ScheduledFuture<*>?>(null)

    fun markFinished() {
        handshakeFinished.set(true)
        pendingCancel.getAndSet(null)?.cancel(false)
    }

    override fun sendText(text: String): Boolean = if (closed.get()) false else sendFn(text)

    override fun queueSizeBytes(): Long = queueSizeFn()

    override fun closeGracefully(code: Int, reason: String) {
        if (!closed.compareAndSet(false, true)) return
        val accepted = closeFn(code, reason)
        if (!accepted) {
            markFinished()
            cancelFn()
            return
        }
        if (handshakeFinished.get()) return
        val task = scheduler.schedule({
            if (!handshakeFinished.get()) cancelFn()
        }, graceMs, TimeUnit.MILLISECONDS)
        pendingCancel.getAndSet(task)?.cancel(false)
        if (handshakeFinished.get()) {
            pendingCancel.getAndSet(null)?.cancel(false)
        }
    }

    override fun close() = closeGracefully()

    companion object {
        const val DEFAULT_CLOSE_GRACE_MS = 500L
    }
}

/**
 * Real OkHttp WebSocket factory sharing [AirCueHttpClient.shared] (`followRedirects=false`,
 * `pingInterval=20s`), checking `send()` return boolean and `queueSize()` backpressure,
 * and closing cleanly with a bounded 500ms grace fallback cancel for hung peers.
 */
class OkHttpRealtimeWebSocketFactory(
    httpClient: OkHttpClient = AirCueHttpClient.shared,
    private val closeGraceMs: Long = GracefulCloseTransport.DEFAULT_CLOSE_GRACE_MS,
    private val closeScheduler: ScheduledExecutorService = sharedCloseScheduler
) : RealtimeWebSocketFactory {
    private val client: OkHttpClient = AirCueHttpClient.withTimeouts(
        base = httpClient,
        connectTimeoutSec = 15,
        readTimeoutSec = 0,
        writeTimeoutSec = 20,
        pingIntervalSec = 20
    )

    override fun open(
        url: String,
        apiKey: String,
        callbacks: RealtimeWebSocketCallbacks
    ): RealtimeWebSocketTransport {
        val reqBuilder = Request.Builder().url(url)
        val cleanKey = apiKey.trim()
        if (cleanKey.isNotEmpty()) {
            reqBuilder.header("Authorization", "Bearer $cleanKey")
        }
        val transportRef = AtomicReference<GracefulCloseTransport?>(null)
        val finishedEarly = AtomicBoolean(false)
        val ws = client.newWebSocket(reqBuilder.build(), object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                callbacks.onOpen()
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                callbacks.onTextMessage(text)
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                callbacks.onClosing(code, reason)
                webSocket.close(code, reason)
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                finishedEarly.set(true)
                transportRef.get()?.markFinished()
                callbacks.onClosed(code, reason)
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                finishedEarly.set(true)
                transportRef.get()?.markFinished()
                callbacks.onFailure(t, response?.code ?: 0)
            }
        })
        val transport = GracefulCloseTransport(
            sendFn = { ws.send(it) },
            queueSizeFn = { ws.queueSize() },
            closeFn = { code, reason -> ws.close(code, reason) },
            cancelFn = { ws.cancel() },
            scheduler = closeScheduler,
            graceMs = closeGraceMs
        )
        transportRef.set(transport)
        if (finishedEarly.get()) {
            transport.markFinished()
        }
        return transport
    }

    companion object {
        private val sharedCloseScheduler: ScheduledExecutorService by lazy {
            Executors.newSingleThreadScheduledExecutor { runnable ->
                Thread(runnable, "aircue-ws-close-grace").apply { isDaemon = true }
            }
        }
    }
}

/**
 * Full-duplex Realtime WebSocket client modeled after `DuplexOmniWSTransport` and `RealtimeClient`.
 *
 * Critical RFC-v2 invariants:
 * - **Single-mic ownership**: NEVER opens `AudioRecord`; receives PCM16 chunks exclusively via [pushAudioChunk].
 * - **Audio-Before-Image**: Prepends 40ms silent 16kHz PCM16 (`1280` zero bytes) if `audioFramesSent == 0`.
 * - **256,000B wire ceiling**: Rejects/guards oversized `input_image_buffer.append` frames.
 * - **Serialized FIFO outbound queue**: Control priority > media; audio capped at 64, images at 4.
 * - **OkHttp send safety**: Checks `sendText()` boolean return value and `queueSizeBytes()` ceiling.
 * - **Generation isolation**: Retired socket events and queued envelopes are dropped immediately.
 * - **Idle-only rollover**: [rolloverIfIdle] never breaks active speech or in-flight responses.
 * - **Exponential backoff reconnect**: Never retries 401/403, TLS/cert errors, invalid URL, or cancellation.
 */
class RealtimeWebSocketClient(
    private val endpoint: String,
    private val model: String,
    private val realtimeUrlOverride: String? = null,
    private val transportFactory: RealtimeWebSocketFactory = OkHttpRealtimeWebSocketFactory(),
    private val dispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val clockNanos: () -> Long = { System.nanoTime() },
    private val maxReconnectAttempts: Int = 3
) : Closeable {
    private enum class OutboundKind { CONTROL, AUDIO, IMAGE }

    private data class OutboundEnvelope(
        val kind: OutboundKind,
        val generation: Long,
        val payloadJson: String
    )

    private val lock = Any()
    private val scope = CoroutineScope(SupervisorJob() + dispatcher)
    private val closed = AtomicBoolean(false)
    private val generation = AtomicLong(0L)
    private val audioFramesSent = AtomicInteger(0)
    private var audioFrameQueued = false
    private var activeTransport: RealtimeWebSocketTransport? = null
    private var connected = false
    private var sessionCreated = false
    private var isSpeechOpen = false
    private var isResponseInFlight = false
    private var lastApiKey: String = ""
    private var lastSessionConfig: JsonValue.Obj? = null
    private var lastInboundNanos: Long = 0L
    private var lastReconnectAttemptAtNanos: Long = 0L

    private var sessionCreatedWaiter: CompletableDeferred<Unit>? = null
    private var sessionUpdatedWaiter: CompletableDeferred<Unit>? = null
    private var senderJob: Job? = null
    private var reconnectJob: Job? = null
    private val sendSignal = Channel<Unit>(capacity = Channel.CONFLATED)

    private val controlQueue = ArrayDeque<OutboundEnvelope>()
    private val mediaQueue = ArrayDeque<OutboundEnvelope>()

    private val _events = MutableSharedFlow<JsonValue.Obj>(extraBufferCapacity = 128)
    val events: SharedFlow<JsonValue.Obj> = _events.asSharedFlow()

    @Volatile
    var onConnectionState: ((Boolean) -> Unit)? = null

    val isHealthy: Boolean get() = synchronized(lock) { !closed.get() && connected && activeTransport != null }
    val currentGeneration: Long get() = generation.get()
    val sentAudioFramesCount: Int get() = audioFramesSent.get()
    val speechOpen: Boolean get() = synchronized(lock) { isSpeechOpen }
    val responseInFlight: Boolean get() = synchronized(lock) { isResponseInFlight }
    val sessionCreatedAcked: Boolean get() = synchronized(lock) { sessionCreated }

    suspend fun connect(apiKey: String, sessionCreatedTimeoutMs: Long = 8_000L) {
        val cleanKey = apiKey.trim()
        if (!EndpointValidator.isLocalEndpoint(endpoint)) {
            require(cleanKey.isNotEmpty() && cleanKey.none { it.isWhitespace() }) { "实时流连接密钥无效。" }
        }
        val wsUrl = EndpointValidator.realtimeUrl(endpoint, model, realtimeUrlOverride)
        val gen: Long
        val openDeferred = CompletableDeferred<Unit>()
        val createdDeferred = CompletableDeferred<Unit>()

        val transport = synchronized(lock) {
            if (closed.get()) throw CancellationException("RealtimeWebSocketClient closed")
            if (connected || activeTransport != null) {
                throw IllegalStateException("Realtime WS 会话已存在。")
            }
            val nextGen = generation.incrementAndGet()
            lastApiKey = cleanKey
            audioFramesSent.set(0)
            audioFrameQueued = false
            sessionCreated = false
            isSpeechOpen = false
            isResponseInFlight = false
            lastInboundNanos = clockNanos()
            sessionCreatedWaiter = createdDeferred
            nextGen to openDeferred
        }
        gen = transport.first

        val ws = transportFactory.open(wsUrl, cleanKey, createCallbacks(gen, openDeferred))
        val accepted = synchronized(lock) {
            if (closed.get() || generation.get() != gen) {
                false
            } else {
                activeTransport = ws
                true
            }
        }
        if (!accepted) {
            ws.close()
            throw CancellationException("Realtime WS connect cancelled")
        }

        ensureSenderStarted()
        try {
            withTimeout(sessionCreatedTimeoutMs) {
                openDeferred.await()
                createdDeferred.await()
            }
        } catch (e: CancellationException) {
            closeTransportLocked(gen, notifyDisconnect = false)
            throw e
        } catch (t: Throwable) {
            closeTransportLocked(gen, notifyDisconnect = false)
            throw t
        }
        onConnectionState?.invoke(true)
    }

    /**
     * Sends `session.update` (defaulting `modalities: ["text"]` and `input_audio_format: "pcm16"`)
     * and awaits `session.updated` ACK.
     */
    suspend fun updateSessionAndAwaitAck(sessionConfig: JsonValue.Obj, timeoutMs: Long = 5_000L) {
        val fields = LinkedHashMap<String, JsonValue>(sessionConfig.fields)
        if (!fields.containsKey("input_audio_format")) {
            fields["input_audio_format"] = JsonValue.Str("pcm16")
        }
        if (!fields.containsKey("modalities")) {
            fields["modalities"] = StrictJson.arrOf(JsonValue.Str("text"))
        }
        val prepared = JsonValue.Obj(fields)
        val waiter = CompletableDeferred<Unit>()
        val priorWaiter = synchronized(lock) {
            if (closed.get() || !connected || activeTransport == null) {
                throw RealtimeTransportException(underlyingDescription = "Realtime WS 通道未连接。", retryable = true)
            }
            lastSessionConfig = prepared
            val old = sessionUpdatedWaiter
            sessionUpdatedWaiter = waiter
            old
        }
        priorWaiter?.cancel()
        val payload = StrictJson.stringify(
            StrictJson.objOf("type" to JsonValue.Str("session.update"), "session" to prepared),
            sortObjectKeys = true
        )
        enqueueControl(payload)
        try {
            withTimeout(timeoutMs) { waiter.await() }
        } catch (e: CancellationException) {
            synchronized(lock) {
                if (sessionUpdatedWaiter === waiter) sessionUpdatedWaiter = null
            }
            throw e
        }
    }

    /**
     * Receives PCM16 audio strictly from `AudioCaptureEngine` (single-mic ownership invariant).
     * Never opens `AudioRecord`.
     */
    fun pushAudioChunk(pcm16: ByteArray): Boolean {
        if (pcm16.isEmpty()) return false
        val encoded = Base64.getEncoder().encodeToString(pcm16)
        val json = StrictJson.stringify(
            StrictJson.objOf(
                "type" to JsonValue.Str("input_audio_buffer.append"),
                "audio" to JsonValue.Str(encoded)
            ),
            sortObjectKeys = true
        )
        val enqueued = synchronized(lock) {
            if (closed.get() || !connected || activeTransport == null) return false
            val audioCount = mediaQueue.count { it.kind == OutboundKind.AUDIO }
            if (audioCount >= MAX_QUEUED_AUDIO_CHUNKS) {
                val idx = mediaQueue.indexOfFirst { it.kind == OutboundKind.AUDIO }
                if (idx >= 0) mediaQueue.removeAt(idx)
            }
            audioFrameQueued = true
            mediaQueue.addLast(OutboundEnvelope(OutboundKind.AUDIO, generation.get(), json))
            true
        }
        if (enqueued) sendSignal.trySend(Unit)
        return enqueued
    }

    /**
     * Enqueues a pre-encoded JPEG frame if it satisfies the strict 256,000-byte wire ceiling.
     * Guarantees Audio-Before-Image by prepending 40ms silent 16kHz PCM16 when `audioFramesSent == 0`.
     */
    fun pushImageFrame(jpegBytes: ByteArray): Boolean {
        if (jpegBytes.isEmpty()) return false
        if (imageFrameWireSize(jpegBytes.size) > MAX_IMAGE_WIRE_BYTES) {
            return false
        }
        val payloadJson = imageFrameJson(jpegBytes)
        val enqueued = synchronized(lock) {
            if (closed.get() || !connected || activeTransport == null) return false
            val gen = generation.get()
            if (audioFramesSent.get() == 0 && !audioFrameQueued) {
                audioFrameQueued = true
                mediaQueue.addLast(OutboundEnvelope(OutboundKind.AUDIO, gen, SILENT_40MS_AUDIO_JSON))
            }
            val imgCount = mediaQueue.count { it.kind == OutboundKind.IMAGE }
            if (imgCount >= MAX_QUEUED_IMAGES) {
                val idx = mediaQueue.indexOfFirst { it.kind == OutboundKind.IMAGE }
                if (idx >= 0) mediaQueue.removeAt(idx)
            }
            mediaQueue.addLast(OutboundEnvelope(OutboundKind.IMAGE, gen, payloadJson))
            true
        }
        if (enqueued) sendSignal.trySend(Unit)
        return enqueued
    }

    fun sendControlJson(obj: JsonValue.Obj): Boolean =
        enqueueControl(StrictJson.stringify(obj, sortObjectKeys = true))

    /** Instant barge-in cancel (best-effort; does not throw on closed socket). */
    fun sendCancelBestEffort() {
        val ws = synchronized(lock) { if (closed.get() || !connected) null else activeTransport }
        ws?.sendText(RESPONSE_CANCEL_JSON)
    }

    /**
     * Idle-only rollover: returns `true` only when safe to rotate without breaking speech or a reply.
     */
    fun shouldRolloverWhenIdle(maxIdleAgeMs: Long = 120_000L): Boolean = synchronized(lock) {
        !closed.get() && connected && !isSpeechOpen && !isResponseInFlight &&
            ((clockNanos() - lastInboundNanos) / 1_000_000L) >= maxIdleAgeMs
    }

    suspend fun rolloverIfIdle(maxIdleAgeMs: Long = 120_000L): Boolean {
        val (apiKey, cfg) = synchronized(lock) {
            if (!shouldRolloverWhenIdle(maxIdleAgeMs)) return false
            lastApiKey to lastSessionConfig
        }
        if (apiKey.isEmpty() && !EndpointValidator.isLocalEndpoint(endpoint)) return false
        closeTransportLocked(generation.get(), notifyDisconnect = false)
        connect(apiKey)
        if (cfg != null) updateSessionAndAwaitAck(cfg)
        return true
    }

    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        val ws: RealtimeWebSocketTransport?
        val created: CompletableDeferred<Unit>?
        val updated: CompletableDeferred<Unit>?
        synchronized(lock) {
            generation.incrementAndGet()
            connected = false
            ws = activeTransport
            activeTransport = null
            controlQueue.clear()
            mediaQueue.clear()
            created = sessionCreatedWaiter
            sessionCreatedWaiter = null
            updated = sessionUpdatedWaiter
            sessionUpdatedWaiter = null
        }
        created?.cancel()
        updated?.cancel()
        reconnectJob?.cancel()
        senderJob?.cancel()
        sendSignal.close()
        ws?.closeGracefully(1001, "closing")
        scope.cancel()
    }

    private fun enqueueControl(json: String): Boolean {
        val added = synchronized(lock) {
            if (closed.get() || !connected || activeTransport == null) return false
            controlQueue.addLast(OutboundEnvelope(OutboundKind.CONTROL, generation.get(), json))
            true
        }
        if (added) sendSignal.trySend(Unit)
        return added
    }

    private fun ensureSenderStarted() {
        synchronized(lock) {
            if (closed.get() || senderJob?.isActive == true) return
            senderJob = scope.launch {
                for (ignored in sendSignal) {
                    drainOutbound()
                }
            }
        }
    }

    private fun drainOutbound() {
        while (!closed.get()) {
            val next = synchronized(lock) {
                val ws = activeTransport ?: return
                if (!connected) return
                val gen = generation.get()
                controlQueue.removeAll { it.generation != gen }
                mediaQueue.removeAll { it.generation != gen }
                val item = when {
                    controlQueue.isNotEmpty() -> controlQueue.removeFirst()
                    mediaQueue.isNotEmpty() -> mediaQueue.removeFirst()
                    else -> return
                }
                val needPreamble = item.kind == OutboundKind.IMAGE && audioFramesSent.get() == 0
                Triple(item, ws, needPreamble)
            }
            val (item, ws, needPreamble) = next
            if (ws.queueSizeBytes() > MAX_OKHTTP_QUEUE_BYTES) {
                handleFailure(
                    item.generation,
                    RealtimeTransportException(underlyingDescription = "WebSocket 发送缓冲超限，触发重连。", retryable = true),
                    httpStatus = 0
                )
                return
            }
            if (needPreamble) {
                val ok = ws.sendText(SILENT_40MS_AUDIO_JSON)
                if (!ok) {
                    handleFailure(
                        item.generation,
                        RealtimeTransportException(underlyingDescription = "静音前导帧发送失败。", retryable = true),
                        httpStatus = 0
                    )
                    return
                }
                audioFramesSent.incrementAndGet()
                synchronized(lock) { audioFrameQueued = true }
            }
            val sent = ws.sendText(item.payloadJson)
            if (!sent) {
                handleFailure(
                    item.generation,
                    RealtimeTransportException(underlyingDescription = "WebSocket 帧发送被拒绝。", retryable = true),
                    httpStatus = 0
                )
                return
            }
            if (item.kind == OutboundKind.AUDIO) {
                audioFramesSent.incrementAndGet()
            }
        }
    }

    private fun createCallbacks(gen: Long, openDeferred: CompletableDeferred<Unit>): RealtimeWebSocketCallbacks =
        object : RealtimeWebSocketCallbacks {
            override fun onOpen() {
                val accepted = synchronized(lock) {
                    if (closed.get() || generation.get() != gen) return@synchronized false
                    connected = true
                    lastInboundNanos = clockNanos()
                    true
                }
                if (accepted) {
                    openDeferred.complete(Unit)
                    sendSignal.trySend(Unit)
                } else {
                    openDeferred.cancel()
                }
            }

            override fun onTextMessage(text: String) {
                if (closed.get() || generation.get() != gen) return
                val res = StrictJson.parse(text, maxBytes = MAX_INBOUND_MESSAGE_BYTES, maxDepth = 48, maxArrayElements = 256)
                val obj = (res as? StrictJsonResult.Success)?.value?.asObjOrNull() ?: return
                handleInboundEvent(gen, obj)
            }

            override fun onClosing(code: Int, reason: String) {
                if (closed.get() || generation.get() != gen) return
                handleFailure(
                    gen,
                    RealtimeTransportException(
                        closeCode = code,
                        closeReason = reason,
                        retryable = RealtimeTransportException.isRetryableCloseCode(code)
                    ),
                    httpStatus = 0
                )
            }

            override fun onClosed(code: Int, reason: String) {
                if (closed.get() || generation.get() != gen) return
                handleFailure(
                    gen,
                    RealtimeTransportException(
                        closeCode = code,
                        closeReason = reason,
                        retryable = RealtimeTransportException.isRetryableCloseCode(code)
                    ),
                    httpStatus = 0
                )
            }

            override fun onFailure(error: Throwable, httpStatus: Int) {
                if (closed.get() || generation.get() != gen) return
                val nonRetryable = LiveModelRouting.isNonRetryableError(error) || httpStatus == 401 || httpStatus == 403
                val ex = RealtimeTransportException(
                    httpStatus = httpStatus,
                    underlyingDescription = error.message ?: "连接异常",
                    retryable = !nonRetryable,
                    cause = error
                )
                openDeferred.completeExceptionally(ex)
                handleFailure(gen, ex, httpStatus)
            }
        }

    private fun handleInboundEvent(gen: Long, obj: JsonValue.Obj) {
        var createdDone: CompletableDeferred<Unit>? = null
        var updatedDone: CompletableDeferred<Unit>? = null
        val accepted = synchronized(lock) {
            if (closed.get() || generation.get() != gen) return@synchronized false
            lastInboundNanos = clockNanos()
            when (obj["type"]?.asStringOrNull()) {
                "session.created" -> {
                    sessionCreated = true
                    createdDone = sessionCreatedWaiter
                    sessionCreatedWaiter = null
                }
                "session.updated" -> {
                    updatedDone = sessionUpdatedWaiter
                    sessionUpdatedWaiter = null
                }
                "input_audio_buffer.speech_started" -> isSpeechOpen = true
                "input_audio_buffer.speech_stopped" -> isSpeechOpen = false
                "response.created" -> isResponseInFlight = true
                "response.done", "error" -> isResponseInFlight = false
            }
            true
        }
        if (!accepted) return
        createdDone?.complete(Unit)
        updatedDone?.complete(Unit)
        _events.tryEmit(obj)
    }

    private fun handleFailure(gen: Long, error: RealtimeTransportException, httpStatus: Int) {
        val shouldReconnect: Boolean
        val createdWaiter: CompletableDeferred<Unit>?
        val updatedWaiter: CompletableDeferred<Unit>?
        val wsToClose: RealtimeWebSocketTransport?
        val apiKeySnapshot: String
        val configSnapshot: JsonValue.Obj?

        synchronized(lock) {
            if (closed.get() || generation.get() != gen) return
            generation.incrementAndGet()
            connected = false
            isSpeechOpen = false
            isResponseInFlight = false
            wsToClose = activeTransport
            activeTransport = null
            controlQueue.clear()
            mediaQueue.clear()
            createdWaiter = sessionCreatedWaiter
            sessionCreatedWaiter = null
            updatedWaiter = sessionUpdatedWaiter
            sessionUpdatedWaiter = null
            apiKeySnapshot = lastApiKey
            configSnapshot = lastSessionConfig
            shouldReconnect = error.retryable && httpStatus != 401 && httpStatus != 403 && maxReconnectAttempts > 0
        }
        wsToClose?.close()
        createdWaiter?.completeExceptionally(error)
        updatedWaiter?.completeExceptionally(error)
        onConnectionState?.invoke(false)

        if (shouldReconnect && (apiKeySnapshot.isNotEmpty() || EndpointValidator.isLocalEndpoint(endpoint))) {
            scheduleReconnect(apiKeySnapshot, configSnapshot)
        }
    }

    private fun closeTransportLocked(expectedGen: Long, notifyDisconnect: Boolean) {
        val ws: RealtimeWebSocketTransport?
        synchronized(lock) {
            if (generation.get() != expectedGen) return
            generation.incrementAndGet()
            connected = false
            ws = activeTransport
            activeTransport = null
            controlQueue.clear()
            mediaQueue.clear()
            sessionCreatedWaiter?.cancel()
            sessionCreatedWaiter = null
            sessionUpdatedWaiter?.cancel()
            sessionUpdatedWaiter = null
        }
        ws?.close()
        if (notifyDisconnect) onConnectionState?.invoke(false)
    }

    private fun scheduleReconnect(apiKey: String, config: JsonValue.Obj?) {
        synchronized(lock) {
            if (closed.get() || reconnectJob?.isActive == true) return
            reconnectJob = scope.launch {
                val backoffs = longArrayOf(400L, 900L, 1_800L, 3_600L)
                for (attempt in 0 until maxReconnectAttempts) {
                    if (closed.get()) return@launch
                    val waitMs = backoffs[minOf(attempt, backoffs.lastIndex)]
                    lastReconnectAttemptAtNanos = clockNanos()
                    delay(waitMs)
                    if (closed.get()) return@launch
                    try {
                        connect(apiKey)
                        if (config != null) {
                            updateSessionAndAwaitAck(config)
                        }
                        return@launch
                    } catch (e: CancellationException) {
                        throw e
                    } catch (t: Throwable) {
                        if (LiveModelRouting.isNonRetryableError(t)) return@launch
                    }
                }
            }
        }
    }

    companion object {
        const val MAX_IMAGE_WIRE_BYTES = 256_000
        const val DEFAULT_MAX_RAW_IMAGE_BYTES = 188_000
        const val RETRY_MAX_RAW_IMAGE_BYTES = 120_000
        const val PCM_40MS_BYTES = 1_280 // 40ms @ 16kHz mono PCM16
        const val MAX_QUEUED_AUDIO_CHUNKS = 64
        const val MAX_QUEUED_IMAGES = 4
        const val MAX_OKHTTP_QUEUE_BYTES = 2L * 1024L * 1024L
        const val MAX_INBOUND_MESSAGE_BYTES = 512_000
        private const val IMAGE_ENVELOPE_OVERHEAD_BYTES = 47 // {"type":"input_image_buffer.append","image":""}

        private val SILENT_40MS_AUDIO_JSON: String = StrictJson.stringify(
            StrictJson.objOf(
                "type" to JsonValue.Str("input_audio_buffer.append"),
                "audio" to JsonValue.Str(Base64.getEncoder().encodeToString(ByteArray(PCM_40MS_BYTES)))
            ),
            sortObjectKeys = true
        )

        private const val RESPONSE_CANCEL_JSON = """{"type":"response.cancel"}"""

        /**
         * Exact UTF-8 wire size of `{"type":"input_image_buffer.append","image":"<base64>"}`.
         */
        fun imageFrameWireSize(rawBytes: Int): Int {
            if (rawBytes <= 0) return IMAGE_ENVELOPE_OVERHEAD_BYTES
            return ((rawBytes + 2) / 3) * 4 + IMAGE_ENVELOPE_OVERHEAD_BYTES
        }

        fun imageFrameJson(jpegBytes: ByteArray): String =
            """{"type":"input_image_buffer.append","image":"${Base64.getEncoder().encodeToString(jpegBytes)}"}"""
    }
}

/**
 * Strict single-action event accumulator for Realtime WebSocket responses.
 */
class RealtimeEventAccumulator {
    var itemId: String? = null
        private set
    var callId: String? = null
        private set
    var name: String = ""
        private set
    private val deltaArgs = StringBuilder()
    private val doneArgs = StringBuilder()
    private val textBuf = StringBuilder()
    var ended: Boolean = false
        private set
    private var bytes = 0
    private val spokenFilter = SpokenDeltaFilter()

    val arguments: String get() = if (doneArgs.isEmpty()) deltaArgs.toString() else doneArgs.toString()
    val text: String get() = textBuf.toString()

    fun drainSpokenDelta(): String? = spokenFilter.drain()

    fun ingest(event: JsonValue.Obj) {
        val type = event["type"]?.asStringOrNull()
        if (type == null) {
            val msg = event["message"]?.asStringOrNull()?.trim().orEmpty()
            if (msg.isNotEmpty()) {
                throw ModelTransportException("实时流服务拒绝请求：${EndpointValidator.redactErrorSnippet(msg, 120)}")
            }
            return
        }
        when (type) {
            "error" -> {
                val msg = event["error"]?.asObjOrNull()?.get("message")?.asStringOrNull()
                    ?: event["message"]?.asStringOrNull()
                    ?: "未知错误"
                throw ModelTransportException("实时流返回错误：${EndpointValidator.redactErrorSnippet(msg, 120)}")
            }
            "response.text.delta", "response.output_text.delta", "response.audio_transcript.delta" -> {
                val delta = event["delta"]?.asStringOrNull() ?: return
                bytes += delta.toByteArray(Charsets.UTF_8).size
                if (bytes >= 384_000) throw ModelFormatException("实时流返回文本过长。")
                textBuf.append(delta)
                spokenFilter.push(delta)
            }
            "response.text.done", "response.output_text.done" -> {
                if (textBuf.isEmpty()) {
                    event["text"]?.asStringOrNull()?.let {
                        textBuf.append(it)
                        spokenFilter.push(it)
                    }
                }
            }
            "response.output_item.added" -> {
                val item = event["item"]?.asObjOrNull()
                if (item?.get("type")?.asStringOrNull() == "function_call") {
                    recordCall(
                        itemId = item["id"]?.asStringOrNull(),
                        callId = item["call_id"]?.asStringOrNull(),
                        fnName = item["name"]?.asStringOrNull(),
                        args = null,
                        appendArgs = false
                    )
                }
            }
            "response.output_item.done" -> {
                val item = event["item"]?.asObjOrNull()
                if (item?.get("type")?.asStringOrNull() == "function_call") {
                    val status = item["status"]?.asStringOrNull() ?: "completed"
                    if (status != "completed") throw ModelFormatException("实时工具调用未完成。")
                    recordCall(
                        itemId = item["id"]?.asStringOrNull(),
                        callId = item["call_id"]?.asStringOrNull(),
                        fnName = item["name"]?.asStringOrNull(),
                        args = item["arguments"]?.asStringOrNull(),
                        appendArgs = false,
                        authoritativeDone = true
                    )
                }
            }
            "response.function_call_arguments.delta" -> recordCall(
                itemId = event["item_id"]?.asStringOrNull(),
                callId = event["call_id"]?.asStringOrNull(),
                fnName = event["name"]?.asStringOrNull(),
                args = event["delta"]?.asStringOrNull(),
                appendArgs = true
            )
            "response.function_call_arguments.done" -> recordCall(
                itemId = event["item_id"]?.asStringOrNull(),
                callId = event["call_id"]?.asStringOrNull(),
                fnName = event["name"]?.asStringOrNull(),
                args = event["arguments"]?.asStringOrNull(),
                appendArgs = false,
                authoritativeDone = true
            )
            "response.done" -> {
                val resp = event["response"]?.asObjOrNull()
                    ?: throw ModelFormatException("实时流缺少最终响应。")
                when (resp["status"]?.asStringOrNull()) {
                    "cancelled" -> throw CancellationException("Realtime response cancelled")
                    "failed" -> {
                        val msg = resp["status_details"]?.asObjOrNull()?.get("error")?.asObjOrNull()?.get("message")?.asStringOrNull()
                            ?: resp["error"]?.asObjOrNull()?.get("message")?.asStringOrNull()
                            ?: "响应失败"
                        throw ModelTransportException("实时流响应失败：${EndpointValidator.redactErrorSnippet(msg, 120)}")
                    }
                    "incomplete" -> {
                        val reason = resp["status_details"]?.asObjOrNull()?.get("reason")?.asStringOrNull() ?: "incomplete"
                        throw ModelFormatException("实时流响应未完成（${EndpointValidator.redactErrorSnippet(reason, 64)}），已阻止执行。")
                    }
                    "completed" -> Unit
                    else -> throw ModelFormatException("实时流未确认本轮完成。")
                }
                val output = resp["output"]?.asArrOrNull()?.items.orEmpty()
                var callCount = 0
                val collectText = textBuf.isEmpty()
                for (raw in output) {
                    val item = raw.asObjOrNull() ?: continue
                    if (item["type"]?.asStringOrNull() == "function_call") {
                        callCount++
                        if (callCount > 1 || (item["status"]?.asStringOrNull() ?: "completed") != "completed") {
                            throw ModelFormatException("实时流动作不唯一或未完成。")
                        }
                        recordCall(
                            itemId = item["id"]?.asStringOrNull(),
                            callId = item["call_id"]?.asStringOrNull(),
                            fnName = item["name"]?.asStringOrNull(),
                            args = item["arguments"]?.asStringOrNull(),
                            appendArgs = false,
                            authoritativeDone = true
                        )
                    } else if (collectText && item["type"]?.asStringOrNull() == "message") {
                        item["content"]?.asArrOrNull()?.items?.forEach { block ->
                            val bObj = block.asObjOrNull()
                            val bType = bObj?.get("type")?.asStringOrNull()
                            if (bType == "text" || bType == "output_text") {
                                bObj["text"]?.asStringOrNull()?.let {
                                    textBuf.append(it)
                                    spokenFilter.push(it)
                                }
                            }
                        }
                    }
                }
                spokenFilter.finish()
                ended = true
            }
        }
    }

    /**
     * Returns validated raw JSON action payload after confirming stream completion and uniqueness.
     */
    fun finalizedPayload(): String {
        if (!ended) throw ModelFormatException("实时流连接中断，未执行未完成的动作。")
        val isTool = name.isNotEmpty() || arguments.isNotEmpty() || callId != null || itemId != null
        if (isTool && name != ModelPromptBuilder.TOOL_NAME) {
            throw ModelFormatException("实时流返回了缺失或未声明的工具名。")
        }
        val raw = if (isTool) arguments.trim() else ReplyAccumulator.stripCodeFence(textBuf.toString().trim())
        if (raw.isEmpty() || (isTool && (!raw.startsWith('{') || !raw.endsWith('}')))) {
            throw ModelFormatException("实时流参数不完整。")
        }
        val parsed = StrictJson.parse(raw, maxBytes = 65_536, repairCommas = true)
        if (parsed is StrictJsonResult.Failure) {
            throw ModelFormatException("实时流参数重复或非法：${EndpointValidator.redactErrorSnippet(parsed.error, 120)}")
        }
        return raw
    }

    private fun recordCall(
        itemId: String?,
        callId: String?,
        fnName: String?,
        args: String?,
        appendArgs: Boolean,
        authoritativeDone: Boolean = false
    ) {
        if (!itemId.isNullOrEmpty()) {
            if (this.itemId != null && this.itemId != itemId) throw ModelFormatException("实时流检测到第二个动作，已停止。")
            this.itemId = itemId
        }
        if (!callId.isNullOrEmpty()) {
            if (this.callId != null && this.callId != callId) throw ModelFormatException("实时流检测到第二个动作，已停止。")
            this.callId = callId
        }
        if (!fnName.isNullOrEmpty()) {
            if (name.isNotEmpty() && name != fnName) throw ModelFormatException("实时流检测到第二个动作，已停止。")
            name = fnName
        }
        if (!args.isNullOrEmpty()) {
            bytes += args.toByteArray(Charsets.UTF_8).size
            if (bytes >= 384_000) throw ModelFormatException("实时流返回数据过长。")
            when {
                appendArgs -> deltaArgs.append(args)
                authoritativeDone -> {
                    if (doneArgs.isNotEmpty() && doneArgs.toString().trim() != args.trim()) {
                        val oldCanon = canonicalObj(doneArgs.toString())
                        val newCanon = canonicalObj(args)
                        if (oldCanon != newCanon) {
                            throw ModelFormatException("同一实时工具的最终参数冲突，未执行。")
                        }
                    }
                    doneArgs.setLength(0)
                    doneArgs.append(args)
                }
                deltaArgs.isEmpty() && doneArgs.isEmpty() -> doneArgs.append(args)
            }
        }
    }

    private fun canonicalObj(raw: String): String {
        val res = StrictJson.parse(raw, maxBytes = 65_536)
        val obj = (res as? StrictJsonResult.Success)?.value?.asObjOrNull()
            ?: throw ModelFormatException("同一实时工具的最终参数冲突，未执行。")
        return StrictJson.stringify(obj, sortObjectKeys = true)
    }
}
