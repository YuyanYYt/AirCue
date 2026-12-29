package com.aircue.android.voice

import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import java.io.IOException
import java.util.Locale
import java.util.TreeMap
import java.util.UUID
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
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
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withTimeout
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.MultipartBody
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import okio.ByteString.Companion.toByteString
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

/**
 * Common interface for all streaming ASR providers (Bailian WS, Volcano SeedASR WS,
 * Custom HTTP+VAD, Custom Realtime WS, and optional Android SpeechRecognizer fallback).
 */
interface StreamingAsrClient {
    val statusCode: Int
    val silentRotateMs: Long
    val events: Flow<SpeechPacket>
    suspend fun connect()
    suspend fun pushAudio(pcm16: ByteArray, last: Boolean)
    fun close()
}

/**
 * Pure-JVM WebSocket abstraction so WS protocol clients remain testable without live sockets.
 */
interface VoiceWebSocketTransport {
    interface Listener {
        fun onOpen(httpStatus: Int)
        fun onText(text: String)
        fun onBinary(bytes: ByteArray)
        fun onClosed(code: Int, reason: String)
        fun onFailure(httpStatus: Int, error: Throwable)
    }

    val statusCode: Int
    suspend fun open(url: String, headers: Map<String, String>, listener: Listener)
    fun sendText(text: String): Boolean
    fun sendBinary(bytes: ByteArray): Boolean
    fun queueSizeBytes(): Long
    fun close(code: Int = 1001, reason: String = "closing")
    fun cancelImmediate() = close(1001, "abort")
}

private object WsCloseReaper {
    private val scheduler = java.util.concurrent.Executors.newSingleThreadScheduledExecutor { r ->
        Thread(r, "AirCueWsCloseReaper").apply { isDaemon = true }
    }

    fun scheduleCancel(ws: WebSocket, delayMs: Long = 500L): java.util.concurrent.ScheduledFuture<*> =
        scheduler.schedule({ ws.cancel() }, delayMs, TimeUnit.MILLISECONDS)
}

/**
 * Derives a redirect-disabled, ping-enabled OkHttpClient sharing the caller's connection pool.
 */
object VoiceHttpClientPolicy {
    const val MAX_WS_QUEUE_BYTES = 1_048_576L

    fun deriveSharedClient(base: OkHttpClient, readTimeoutSec: Long = 20L): OkHttpClient =
        base.newBuilder()
            .followRedirects(false)
            .followSslRedirects(false)
            .retryOnConnectionFailure(false)
            .connectTimeout(15L, TimeUnit.SECONDS)
            .readTimeout(readTimeoutSec, TimeUnit.SECONDS)
            .writeTimeout(20L, TimeUnit.SECONDS)
            .pingInterval(20L, TimeUnit.SECONDS)
            .build()
}

/**
 * OkHttp-backed [VoiceWebSocketTransport] enforcing redirects-disabled, 1MB max message cap,
 * `ws.send()` return checks, queue backpressure visibility, and clean cancellation.
 */
class OkHttpVoiceWebSocketTransport(
    sharedClient: OkHttpClient,
    private val maxMessageBytes: Int = 1_048_576,
    private val maxQueueBytes: Long = VoiceHttpClientPolicy.MAX_WS_QUEUE_BYTES,
) : VoiceWebSocketTransport {
    private val client = VoiceHttpClientPolicy.deriveSharedClient(sharedClient)
    private val lastStatus = AtomicInteger(0)
    @Volatile private var socket: WebSocket? = null
    @Volatile private var closeReaperTask: java.util.concurrent.ScheduledFuture<*>? = null

    override val statusCode: Int get() = lastStatus.get()

    override suspend fun open(
        url: String,
        headers: Map<String, String>,
        listener: VoiceWebSocketTransport.Listener,
    ) {
        val reqBuilder = Request.Builder().url(url)
        for ((k, v) in headers) {
            reqBuilder.header(k, v)
        }
        val opened = AtomicBoolean(false)
        suspendCancellableCoroutine<Unit> { cont ->
            val ws = client.newWebSocket(
                reqBuilder.build(),
                object : WebSocketListener() {
                    override fun onOpen(webSocket: WebSocket, response: Response) {
                        // CRITICAL: assign socket BEFORE listener.onOpen() so handshake sendText never sees null.
                        socket = webSocket
                        lastStatus.set(response.code)
                        opened.set(true)
                        listener.onOpen(response.code)
                        if (cont.isActive) cont.resume(Unit)
                    }

                    override fun onMessage(webSocket: WebSocket, text: String) {
                        val byteLen = text.toByteArray(Charsets.UTF_8).size
                        if (byteLen > maxMessageBytes) {
                            val err = AsrProtocolException("语音服务文本消息超出 1MB 安全上限。")
                            listener.onFailure(lastStatus.get(), err)
                            webSocket.cancel()
                            return
                        }
                        listener.onText(text)
                    }

                    override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                        if (bytes.size > maxMessageBytes) {
                            val err = AsrProtocolException("语音服务二进制消息超出 1MB 安全上限。")
                            listener.onFailure(lastStatus.get(), err)
                            webSocket.cancel()
                            return
                        }
                        listener.onBinary(bytes.toByteArray())
                    }

                    override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                        socket = webSocket
                        webSocket.close(code, reason)
                    }

                    override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                        closeReaperTask?.cancel(false)
                        closeReaperTask = null
                        listener.onClosed(code, reason)
                    }

                    override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                        closeReaperTask?.cancel(false)
                        closeReaperTask = null
                        val code = response?.code ?: lastStatus.get()
                        lastStatus.set(code)
                        if (!opened.get() && cont.isActive) {
                            cont.resumeWithException(t)
                        }
                        listener.onFailure(code, t)
                    }
                },
            )
            if (socket == null) socket = ws
            cont.invokeOnCancellation {
                closeReaperTask?.cancel(false)
                closeReaperTask = null
                ws.cancel()
            }
        }
    }

    override fun sendText(text: String): Boolean {
        val ws = socket ?: return false
        if (ws.queueSize() > maxQueueBytes) return false
        return ws.send(text)
    }

    override fun sendBinary(bytes: ByteArray): Boolean {
        val ws = socket ?: return false
        if (ws.queueSize() > maxQueueBytes) return false
        return ws.send(bytes.toByteString(0, bytes.size))
    }

    override fun queueSizeBytes(): Long = socket?.queueSize() ?: 0L

    override fun close(code: Int, reason: String) {
        val ws = socket ?: return
        socket = null
        val closedCleanly = ws.close(code, reason)
        if (!closedCleanly) {
            ws.cancel()
        } else {
            // Preserve RFC 6455 close handshake while bounding hung peers to 500ms.
            closeReaperTask = WsCloseReaper.scheduleCancel(ws, 500L)
        }
    }

    override fun cancelImmediate() {
        closeReaperTask?.cancel(false)
        closeReaperTask = null
        val ws = socket ?: return
        socket = null
        ws.cancel()
    }
}

/**
 * Non-blocking packet channel helper ensuring OkHttp reader callbacks never stall while
 * never silently dropping final/ended/last packets.
 */
internal class AsrEventQueue(capacity: Int = 128) {
    private val channel = Channel<SpeechPacket>(capacity = capacity)
    val flow: Flow<SpeechPacket> = channel.receiveAsFlow()

    fun emit(packet: SpeechPacket): Boolean {
        val result = channel.trySend(packet)
        if (result.isSuccess) return true
        return false
    }

    fun fail(error: Throwable) {
        channel.close(error)
    }

    fun close() {
        channel.close()
    }
}

/**
 * DashScope Bailian WebSocket duplex ASR client (`qwen-audio-3.1-asr-flash-streaming` / `fun-asr-realtime`).
 */
class BailianWsAsrClient(
    private val endpoint: String,
    private val apiKey: String,
    private val model: String = BailianProtocolCodec.MODEL_QWEN,
    private val transport: VoiceWebSocketTransport,
    private val config: VoiceConfig = VoiceConfig(),
    private val taskId: String = UUID.randomUUID().toString().lowercase(),
) : StreamingAsrClient {
    private val queue = AsrEventQueue()
    private val startedDeferred = CompletableDeferred<Unit>()
    private val closed = AtomicBoolean(false)

    override val statusCode: Int get() = transport.statusCode
    override val silentRotateMs: Long get() = config.bailianSilentRotateMs
    override val events: Flow<SpeechPacket> get() = queue.flow

    private val wsUrl: String = BailianProtocolCodec.inferenceWsUrl(endpoint)

    init {
        if (model != BailianProtocolCodec.MODEL_QWEN && model != BailianProtocolCodec.MODEL_FUN) {
            throw AsrProtocolException("百炼语音模型名称无效。")
        }
        AsrEndpointValidator.validateApiKey(apiKey, required = true)
    }

    override suspend fun connect() {
        if (closed.get()) throw CancellationException("Client already closed")
        transport.open(
            url = wsUrl,
            headers = mapOf("Authorization" to "Bearer $apiKey"),
            listener = object : VoiceWebSocketTransport.Listener {
                override fun onOpen(httpStatus: Int) {
                    val cmd = BailianProtocolCodec.buildCommandJson(
                        model = model,
                        taskId = taskId,
                        finish = false,
                        maxSentenceSilenceMs = config.maxSentenceSilenceMs,
                    )
                    if (!transport.sendText(cmd)) {
                        val err = IOException("百炼任务启动指令发送失败。")
                        startedDeferred.completeExceptionally(err)
                        queue.fail(err)
                    }
                }

                override fun onText(text: String) {
                    handleFrame(text.toByteArray(Charsets.UTF_8))
                }

                override fun onBinary(bytes: ByteArray) {
                    handleFrame(bytes)
                }

                override fun onClosed(code: Int, reason: String) {
                    if (!startedDeferred.isCompleted) {
                        startedDeferred.completeExceptionally(IOException("百炼连接在任务启动前关闭（$code）。"))
                    }
                    queue.close()
                }

                override fun onFailure(httpStatus: Int, error: Throwable) {
                    if (!startedDeferred.isCompleted) {
                        startedDeferred.completeExceptionally(error)
                    }
                    if (!closed.get()) queue.fail(error)
                }
            },
        )
        withTimeout(15_000L) {
            startedDeferred.await()
        }
    }

    private fun handleFrame(bytes: ByteArray) {
        if (closed.get()) return
        try {
            when (val parsed = BailianProtocolCodec.parseResponse(bytes, taskId, config.maxWsMessageBytes)) {
                BailianProtocolCodec.ParsedEvent.Started -> startedDeferred.complete(Unit)
                BailianProtocolCodec.ParsedEvent.Skipped -> Unit
                is BailianProtocolCodec.ParsedEvent.Update -> {
                    if (!queue.emit(parsed.packet)) {
                        queue.fail(IOException("百炼识别事件背压溢出。"))
                    }
                }
            }
        } catch (t: Throwable) {
            if (!startedDeferred.isCompleted) startedDeferred.completeExceptionally(t)
            queue.fail(t)
            close()
        }
    }

    override suspend fun pushAudio(pcm16: ByteArray, last: Boolean) {
        if (closed.get()) return
        if (pcm16.isNotEmpty() && !transport.sendBinary(pcm16)) {
            throw IOException("百炼音频发送失败或发送队列已满。")
        }
        if (last) {
            val finish = BailianProtocolCodec.buildCommandJson(
                model = model,
                taskId = taskId,
                finish = true,
                maxSentenceSilenceMs = config.maxSentenceSilenceMs,
            )
            if (!transport.sendText(finish)) {
                throw IOException("百炼 finish-task 发送失败。")
            }
        }
    }

    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        startedDeferred.cancel()
        transport.close(1001, "closing")
        queue.close()
    }
}

/**
 * Volcano Engine SeedASR 2.0 WebSocket client (`volc.seedasr.sauc.duration`).
 */
class ArkSeedAsrWsClient(
    private val apiKey: String,
    private val transport: VoiceWebSocketTransport,
    private val config: VoiceConfig = VoiceConfig(),
    endpoint: String = ArkSeedProtocolCodec.ENDPOINT,
) : StreamingAsrClient {
    private val wsUrl: String = endpoint.trim()
    private val queue = AsrEventQueue()
    private val closed = AtomicBoolean(false)

    override val statusCode: Int get() = transport.statusCode
    override val silentRotateMs: Long get() = config.arkSilentRotateMs
    override val events: Flow<SpeechPacket> get() = queue.flow

    init {
        val uri = AsrEndpointValidator.parseAndValidate(wsUrl, setOf("wss"), allowLocalCleartext = false)
        val host = uri.host?.lowercase(Locale.ROOT)?.trimEnd('.').orEmpty()
        if (host != "openspeech.bytedance.com" || (uri.port != -1 && uri.port != 443)) {
            throw AsrProtocolException("火山语音服务域名无效，仅允许 openspeech.bytedance.com。")
        }
        AsrEndpointValidator.validateApiKey(apiKey, required = true)
    }

    override suspend fun connect() {
        if (closed.get()) throw CancellationException("Client already closed")
        val reqId = UUID.randomUUID().toString()
        val headers = mapOf(
            "X-Api-Key" to apiKey,
            "X-Api-Resource-Id" to ArkSeedProtocolCodec.RESOURCE_ID,
            "X-Api-Request-Id" to reqId,
            "X-Api-Connect-Id" to reqId,
        )
        transport.open(
            url = wsUrl,
            headers = headers,
            listener = object : VoiceWebSocketTransport.Listener {
                override fun onOpen(httpStatus: Int) {
                    val metaBytes = ArkSeedProtocolCodec.buildConnectMetaJson(config.maxSentenceSilenceMs)
                        .toByteArray(Charsets.UTF_8)
                    val frame = ArkSeedProtocolCodec.encodePacket(
                        ArkSeedProtocolCodec.TYPE_FULL_CLIENT_REQUEST,
                        metaBytes,
                    )
                    if (!transport.sendBinary(frame)) {
                        queue.fail(IOException("火山语音握手包发送失败。"))
                    }
                }

                override fun onText(text: String) {
                    queue.fail(AsrProtocolException("火山语音未返回二进制数据。"))
                    close()
                }

                override fun onBinary(bytes: ByteArray) {
                    if (closed.get()) return
                    try {
                        val packet = ArkSeedProtocolCodec.unpackPacket(
                            data = bytes,
                            maxPayloadBytes = config.maxWsMessageBytes,
                            maxGunzipBytes = config.maxArkGunzipBytes,
                        )
                        if (!queue.emit(packet)) {
                            queue.fail(IOException("火山语音识别事件背压溢出。"))
                        }
                    } catch (t: Throwable) {
                        queue.fail(t)
                        close()
                    }
                }

                override fun onClosed(code: Int, reason: String) {
                    queue.close()
                }

                override fun onFailure(httpStatus: Int, error: Throwable) {
                    if (!closed.get()) queue.fail(error)
                }
            },
        )
    }

    override suspend fun pushAudio(pcm16: ByteArray, last: Boolean) {
        if (closed.get()) return
        val type = if (last) ArkSeedProtocolCodec.TYPE_AUDIO_ONLY_LAST else ArkSeedProtocolCodec.TYPE_AUDIO_ONLY_CHUNK
        val packet = ArkSeedProtocolCodec.encodePacket(type, pcm16)
        if (!transport.sendBinary(packet)) {
            throw IOException("火山音频发送失败或发送队列已满。")
        }
    }

    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        transport.close(1001, "closing")
        queue.close()
    }
}

/**
 * Custom OpenAI-compatible HTTP `/v1/audio/transcriptions` client using local pause VAD
 * and a 384ms pre-roll ring buffer for progressive clause transcription.
 */
class CustomHttpVadAsrClient(
    private val baseUrl: String,
    private val apiKey: String,
    private val model: String,
    sharedHttpClient: OkHttpClient,
    private val config: VoiceConfig = VoiceConfig(),
    ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) : StreamingAsrClient {
    private val cleanModel = model.trim()
    private val url = CustomAsrCodec.transcriptionUrl(baseUrl)
    private val client = VoiceHttpClientPolicy.deriveSharedClient(sharedHttpClient, readTimeoutSec = 25L)
    private val queue = AsrEventQueue()
    private val scope = CoroutineScope(SupervisorJob() + ioDispatcher)
    private val stateLock = Any()
    private data class PendingSegment(
        val pcm: ByteArray,
        val sentenceId: Long,
        val continuedFromSplit: Boolean,
    )

    private data class SegmentOutcome(
        val text: String,
        val continuedFromSplit: Boolean,
    )

    private val preRoll = PreRollRingBuffer(config.preRollBytes)
    private val activePcm = ArrayList<ByteArray>()
    private var activePcmBytes = 0
    private var inSpeech = false
    private var speechMs = 0
    private var silenceMs = 0
    private var peakRms = 0.0
    private var segmentContinuedFromSplit = false
    private var nextSentenceId = 1L
    private var nextEmitSentenceId = 1L
    private var lastEmittedText = ""
    private val pendingEmit = TreeMap<Long, SegmentOutcome>()
    private var pendingRequests = 0
    @Volatile private var streamEndedFlag = false
    private var terminalEmitted = false
    private val closed = AtomicBoolean(false)
    private val lastStatus = AtomicInteger(0)
    private val concurrencyLimit = Semaphore(4)

    internal val bufferedAudioBytes: Int get() = synchronized(stateLock) { activePcmBytes }
    internal val isInSpeech: Boolean get() = synchronized(stateLock) { inSpeech }

    override val statusCode: Int get() = lastStatus.get()
    override val silentRotateMs: Long get() = config.bailianSilentRotateMs
    override val events: Flow<SpeechPacket> get() = queue.flow

    init {
        if (cleanModel.isEmpty() || cleanModel.length > 180) {
            throw AsrProtocolException("请先填写有效的自定义语音模型名称。")
        }
        val host = AsrEndpointValidator.parseAndValidate(url, setOf("http", "https")).host.orEmpty()
        AsrEndpointValidator.validateApiKey(apiKey.trim(), required = !AsrEndpointValidator.isLocalHost(host))
    }

    override suspend fun connect() {
        // Stateless HTTP multipart endpoint; ready immediately.
    }

    override suspend fun pushAudio(pcm16: ByteArray, last: Boolean) {
        if (closed.get()) return
        val segments = mutableListOf<PendingSegment>()
        synchronized(stateLock) {
            if (closed.get()) return
            if (pcm16.isNotEmpty()) {
                val chunkMs = maxOf(20, (pcm16.size / 2) * 1000 / config.sampleRateHz)
                val rms = Pcm16Utils.computeRms(pcm16)
                val voiced = rms >= 0.013
                if (voiced) {
                    if (!inSpeech) {
                        inSpeech = true
                        val roll = preRoll.drainCopy()
                        if (roll.isNotEmpty()) {
                            activePcm.add(roll)
                            activePcmBytes += roll.size
                        }
                        speechMs = 0
                        peakRms = 0.0
                        segmentContinuedFromSplit = false
                    }
                    val copy = pcm16.copyOf()
                    activePcm.add(copy)
                    activePcmBytes += copy.size
                    speechMs += chunkMs
                    silenceMs = 0
                    if (rms > peakRms) peakRms = rms
                    if (speechMs >= MAX_CONTINUOUS_SPEECH_MS || activePcmBytes >= MAX_ACTIVE_PCM_BYTES) {
                        val segmentBytes = drainActiveLocked()
                        segments.add(PendingSegment(segmentBytes, nextSentenceId++, segmentContinuedFromSplit))
                        pendingRequests++
                        val overlapBytes = ((config.sampleRateHz * config.channels * config.bytesPerSample * OVERLAP_MS) / 1000) and 1.inv()
                        val keep = minOf(overlapBytes, segmentBytes.size) and 1.inv()
                        if (keep > 0) {
                            val overlap = segmentBytes.copyOfRange(segmentBytes.size - keep, segmentBytes.size)
                            activePcm.add(overlap)
                            activePcmBytes = overlap.size
                        }
                        speechMs = 0
                        peakRms = 0.0
                        inSpeech = true
                        segmentContinuedFromSplit = true
                    }
                } else if (inSpeech) {
                    val copy = pcm16.copyOf()
                    activePcm.add(copy)
                    activePcmBytes += copy.size
                    silenceMs += chunkMs
                    val pureOverlapDiscard = segmentContinuedFromSplit && speechMs == 0 && silenceMs >= 320
                    val continuedTailPause = segmentContinuedFromSplit && speechMs >= 40 && silenceMs >= 320
                    val shortCommandPause = silenceMs >= 320 && speechMs >= 120 && peakRms >= SHORT_COMMAND_PEAK_RMS
                    val naturalPause = silenceMs >= 360 && speechMs >= 280
                    val rollingPause = speechMs >= 1_800 && silenceMs >= 160
                    val dropNoise = !segmentContinuedFromSplit && silenceMs >= 480 && (speechMs < 120 || peakRms < SHORT_COMMAND_PEAK_RMS)
                    if (pureOverlapDiscard || dropNoise) {
                        activePcm.clear()
                        activePcmBytes = 0
                        inSpeech = false
                        speechMs = 0
                        silenceMs = 0
                        peakRms = 0.0
                        segmentContinuedFromSplit = false
                    } else if (continuedTailPause || shortCommandPause || naturalPause || rollingPause) {
                        segments.add(PendingSegment(drainActiveLocked(), nextSentenceId++, segmentContinuedFromSplit))
                        pendingRequests++
                        inSpeech = false
                        speechMs = 0
                        silenceMs = 0
                        peakRms = 0.0
                        segmentContinuedFromSplit = false
                    }
                } else {
                    preRoll.write(pcm16)
                }
            }
            if (last) {
                streamEndedFlag = true
                val shouldFlushTail = inSpeech && activePcmBytes > 0 && (
                    speechMs >= 120 ||
                        (speechMs >= 80 && peakRms >= SHORT_COMMAND_PEAK_RMS) ||
                        (segmentContinuedFromSplit && speechMs >= 40)
                    )
                if (shouldFlushTail) {
                    segments.add(PendingSegment(drainActiveLocked(), nextSentenceId++, segmentContinuedFromSplit))
                    pendingRequests++
                } else {
                    activePcm.clear()
                    activePcmBytes = 0
                }
                inSpeech = false
                speechMs = 0
                silenceMs = 0
                peakRms = 0.0
                segmentContinuedFromSplit = false
                if (pendingRequests == 0 && pendingEmit.isEmpty() && !terminalEmitted) {
                    terminalEmitted = true
                    queue.emit(SpeechPacket(text = "", last = true))
                }
            }
        }
        for (segment in segments) {
            launchUpload(segment.pcm, segment.sentenceId, segment.continuedFromSplit)
        }
    }

    private fun drainActiveLocked(): ByteArray {
        val out = ByteArray(activePcmBytes)
        var pos = 0
        for (chunk in activePcm) {
            System.arraycopy(chunk, 0, out, pos, chunk.size)
            pos += chunk.size
        }
        activePcm.clear()
        activePcmBytes = 0
        return out
    }

    private fun launchUpload(pcm: ByteArray, sentenceId: Long, continuedFromSplit: Boolean) {
        scope.launch {
            concurrencyLimit.withPermit {
                if (closed.get()) return@withPermit
                try {
                    val wav = CustomAsrCodec.encodeWavPcm16Mono16k(pcm)
                    val body = MultipartBody.Builder()
                        .setType(MultipartBody.FORM)
                        .addFormDataPart("file", "speech.wav", wav.toRequestBody("audio/wav".toMediaType()))
                        .addFormDataPart("model", cleanModel)
                        .addFormDataPart("language", "zh")
                        .addFormDataPart("response_format", "json")
                        .build()
                    val reqBuilder = Request.Builder().url(url).post(body)
                    val cleanKey = apiKey.trim()
                    if (cleanKey.isNotEmpty()) {
                        reqBuilder.header("Authorization", "Bearer $cleanKey")
                    }
                    val call = client.newCall(reqBuilder.build())
                    val responseBytes = suspendCancellableCoroutine<Pair<Int, ByteArray>> { cont ->
                        cont.invokeOnCancellation { call.cancel() }
                        call.enqueue(object : okhttp3.Callback {
                            override fun onFailure(call: okhttp3.Call, e: IOException) {
                                if (cont.isActive) cont.resumeWithException(e)
                            }

                            override fun onResponse(call: okhttp3.Call, resp: Response) {
                                try {
                                    resp.use { r ->
                                        val code = r.code
                                        val stream = r.body?.byteStream()
                                        val raw = if (stream != null) {
                                            readBoundedBytes(stream, config.maxWsMessageBytes)
                                        } else {
                                            ByteArray(0)
                                        }
                                        if (cont.isActive) cont.resume(code to raw)
                                    }
                                } catch (t: Throwable) {
                                    if (cont.isActive) cont.resumeWithException(t)
                                }
                            }
                        })
                    }
                    val code = responseBytes.first
                    lastStatus.set(code)
                    if (code !in 200..299) {
                        if (code == 401 || code == 403) {
                            queue.fail(AsrProtocolException("自定义语音鉴权失败（$code）。", code))
                            close()
                            return@withPermit
                        }
                        finishSegment("", sentenceId, continuedFromSplit)
                        return@withPermit
                    }
                    val recognized = CustomAsrCodec.extractTranscribedText(responseBytes.second, config.maxWsMessageBytes)
                    finishSegment(recognized, sentenceId, continuedFromSplit)
                } catch (ce: CancellationException) {
                    throw ce
                } catch (_: Throwable) {
                    finishSegment("", sentenceId, continuedFromSplit)
                }
            }
        }
    }

    private fun finishSegment(text: String, sentenceId: Long, continuedFromSplit: Boolean) {
        val clean = text.trim()
        synchronized(stateLock) {
            if (closed.get()) return
            pendingRequests = maxOf(0, pendingRequests - 1)
            pendingEmit[sentenceId] = SegmentOutcome(clean, continuedFromSplit)
            while (pendingEmit.containsKey(nextEmitSentenceId)) {
                val sid = nextEmitSentenceId++
                val outcome = pendingEmit.remove(sid) ?: continue
                val resolvedText = if (outcome.continuedFromSplit && outcome.text.isNotEmpty() && lastEmittedText.isNotEmpty()) {
                    deduplicateSplitOverlap(lastEmittedText, outcome.text).trim()
                } else {
                    outcome.text
                }
                if (resolvedText.isNotEmpty()) {
                    lastEmittedText = resolvedText
                }
                val isLast = streamEndedFlag && pendingRequests == 0 && pendingEmit.isEmpty() && !terminalEmitted
                if (resolvedText.isNotEmpty() || isLast) {
                    if (isLast) terminalEmitted = true
                    val parts = if (resolvedText.isEmpty()) emptyList() else {
                        listOf(SpeechPart(resolvedText, (sid * 100L).toInt(), (sid * 100L + 50L).toInt(), true))
                    }
                    val emitted = queue.emit(
                        SpeechPacket(
                            text = resolvedText,
                            parts = parts,
                            last = isLast,
                            sentenceId = sid,
                            sentenceEnded = true,
                        ),
                    )
                    if (!emitted) {
                        queue.fail(IOException("自定义语音识别事件背压溢出。"))
                        return
                    }
                }
            }
        }
    }

    private fun deduplicateSplitOverlap(previous: String, current: String): String {
        val prevNorm = UnicodeCodePointUtils.normalizedCodePoints(previous)
        val currNorm = UnicodeCodePointUtils.normalizedCodePoints(current)
        val maxOverlap = minOf(3, prevNorm.size, currNorm.size)
        for (len in maxOverlap downTo 1) {
            if (UnicodeCodePointUtils.sliceEquals(prevNorm, prevNorm.size - len, currNorm, 0, len)) {
                return UnicodeCodePointUtils.sliceAfterNormalizedCount(current, len)
            }
        }
        return current
    }

    private fun readBoundedBytes(stream: java.io.InputStream, maxBytes: Int): ByteArray {
        val out = java.io.ByteArrayOutputStream(minOf(4_096, maxBytes.coerceAtLeast(1)))
        val buf = ByteArray(8_192)
        var total = 0
        while (true) {
            val n = stream.read(buf)
            if (n < 0) break
            total += n
            if (total > maxBytes) {
                throw AsrProtocolException("转写响应体积超出上限。")
            }
            out.write(buf, 0, n)
        }
        return out.toByteArray()
    }

    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        synchronized(stateLock) {
            preRoll.clear()
            activePcm.clear()
            activePcmBytes = 0
            inSpeech = false
            speechMs = 0
            silenceMs = 0
            peakRms = 0.0
            segmentContinuedFromSplit = false
            pendingEmit.clear()
            lastEmittedText = ""
        }
        scope.cancel()
        queue.close()
    }

    companion object {
        private const val MAX_CONTINUOUS_SPEECH_MS = 6_000
        private const val MAX_ACTIVE_PCM_BYTES = 256_000
        private const val OVERLAP_MS = 240
        private const val SHORT_COMMAND_PEAK_RMS = 0.022
    }
}

/**
 * Custom OpenAI / DashScope Realtime WebSocket speech client (`modalities: ["text"]`, zero self-echo).
 */
class CustomRealtimeWsAsrClient(
    baseUrl: String,
    private val apiKey: String,
    model: String,
    private val transport: VoiceWebSocketTransport,
    private val config: VoiceConfig = VoiceConfig(),
    overrideUrl: String? = null,
    transcriptionModel: String = "",
) : StreamingAsrClient {
    private val wsUrl = CustomAsrCodec.realtimeWsUrl(baseUrl, model, overrideUrl)
    private val effectiveTranscriptionModel: String
    private val queue = AsrEventQueue()
    private val lock = Any()
    private var currentTranscript = ""
    private var sentenceCounter = 1L
    private var activeSentenceId = 1L
    private val closed = AtomicBoolean(false)

    override val statusCode: Int get() = transport.statusCode
    override val silentRotateMs: Long get() = config.bailianSilentRotateMs
    override val events: Flow<SpeechPacket> get() = queue.flow

    init {
        val uri = AsrEndpointValidator.parseAndValidate(wsUrl, setOf("ws", "wss"), allowLocalCleartext = true)
        if (!overrideUrl.isNullOrBlank()) {
            val baseUri = AsrEndpointValidator.parseAndValidate(
                baseUrl,
                setOf("http", "https", "ws", "wss"),
                allowLocalCleartext = true,
            )
            val expectedScheme = if (baseUri.scheme.lowercase(Locale.ROOT) in setOf("http", "ws")) "ws" else "wss"
            val actualScheme = uri.scheme.lowercase(Locale.ROOT)
            val expectedPort = if (baseUri.port != -1) baseUri.port else if (expectedScheme == "ws") 80 else 443
            val actualPort = if (uri.port != -1) uri.port else if (actualScheme == "ws") 80 else 443
            if (actualScheme != expectedScheme ||
                uri.host?.lowercase(Locale.ROOT)?.trimEnd('.') != baseUri.host?.lowercase(Locale.ROOT)?.trimEnd('.') ||
                actualPort != expectedPort
            ) {
                throw AsrProtocolException("实时语音覆盖地址必须与 baseUrl 保持相同的协议、主机和端口。")
            }
        }
        val host = uri.host.orEmpty().lowercase(Locale.ROOT).trimEnd('.')
        AsrEndpointValidator.validateApiKey(apiKey.trim(), required = !AsrEndpointValidator.isLocalHost(host))
        val requested = transcriptionModel.trim()
        effectiveTranscriptionModel = when {
            requested.isNotEmpty() -> requested
            host.endsWith(".aliyuncs.com") -> "gummy-realtime-v1"
            host == "api.openai.com" -> "gpt-4o-mini-transcribe"
            else -> model.trim()
        }
    }

    override suspend fun connect() {
        if (closed.get()) throw CancellationException("Client already closed")
        val headers = mutableMapOf("OpenAI-Beta" to "realtime=v1")
        val cleanKey = apiKey.trim()
        if (cleanKey.isNotEmpty()) {
            headers["Authorization"] = "Bearer $cleanKey"
        }
        transport.open(
            url = wsUrl,
            headers = headers,
            listener = object : VoiceWebSocketTransport.Listener {
                override fun onOpen(httpStatus: Int) {
                    val eventId = "evt_${UUID.randomUUID().toString().take(12)}"
                    val update = CustomAsrCodec.buildRealtimeSessionUpdateJson(
                        eventId = eventId,
                        transcriptionModel = effectiveTranscriptionModel,
                        prefixPaddingMs = config.realtimePrefixPaddingMs,
                        silenceDurationMs = config.realtimeSilenceDurationMs,
                    )
                    if (!transport.sendText(update)) {
                        queue.fail(IOException("实时语音 session.update 发送失败。"))
                    }
                }

                override fun onText(text: String) {
                    handleMessage(text.toByteArray(Charsets.UTF_8))
                }

                override fun onBinary(bytes: ByteArray) {
                    handleMessage(bytes)
                }

                override fun onClosed(code: Int, reason: String) {
                    queue.close()
                }

                override fun onFailure(httpStatus: Int, error: Throwable) {
                    if (!closed.get()) queue.fail(error)
                }
            },
        )
    }

    private fun handleMessage(bytes: ByteArray) {
        if (closed.get()) return
        try {
            when (val ev = CustomAsrCodec.parseRealtimeEvent(bytes, config.maxWsMessageBytes)) {
                CustomAsrCodec.RealtimeEvent.Ignored -> Unit
                is CustomAsrCodec.RealtimeEvent.SpeechActivity -> {
                    val sid = synchronized(lock) {
                        if (ev.active) {
                            currentTranscript = ""
                            sentenceCounter++
                            activeSentenceId = sentenceCounter
                        }
                        activeSentenceId
                    }
                    queue.emit(
                        SpeechPacket(
                            text = "",
                            sentenceId = sid,
                            sentenceEnded = false,
                            speechActivity = ev.active,
                        ),
                    )
                }
                is CustomAsrCodec.RealtimeEvent.Delta -> {
                    val (text, sid) = synchronized(lock) {
                        currentTranscript += ev.text
                        currentTranscript to activeSentenceId
                    }
                    queue.emit(SpeechPacket(text = text, sentenceId = sid, sentenceEnded = false))
                }
                is CustomAsrCodec.RealtimeEvent.Completed -> {
                    val (text, sid) = synchronized(lock) {
                        val resolved = ev.transcript.ifEmpty { currentTranscript.trim() }
                        currentTranscript = ""
                        val completedId = activeSentenceId
                        sentenceCounter++
                        activeSentenceId = sentenceCounter
                        resolved to completedId
                    }
                    if (text.isNotEmpty()) {
                        queue.emit(SpeechPacket(text = text, sentenceId = sid, sentenceEnded = true))
                    }
                }
            }
        } catch (t: Throwable) {
            queue.fail(t)
            close()
        }
    }

    override suspend fun pushAudio(pcm16: ByteArray, last: Boolean) {
        if (closed.get()) return
        if (pcm16.isNotEmpty()) {
            val payload = CustomAsrCodec.buildRealtimeAudioAppendJson(pcm16)
            if (!transport.sendText(payload)) {
                throw IOException("实时语音音频分块发送失败或队列已满。")
            }
        }
        if (last) {
            if (!transport.sendText(CustomAsrCodec.buildRealtimeCommitJson())) {
                throw IOException("实时语音 commit 指令发送失败或队列已满。")
            }
        }
    }

    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        synchronized(lock) { currentTranscript = "" }
        transport.close(1001, "closing")
        queue.close()
    }
}

/**
 * Pure-JVM abstraction over Android's main-thread `SpeechRecognizer` so debounce, restart,
 * and non-fake-`last` settle behavior are fully unit-testable.
 */
interface SystemRecognizerBackend {
    interface Listener {
        fun onPartial(text: String)
        fun onFinal(text: String)
        fun onError(code: Int)
    }

    fun isAvailable(): Boolean
    fun start(listener: Listener, preferOffline: Boolean, hotwords: List<String>)
    fun stop()
    fun cancel()
    fun destroy()
}

fun interface MainThreadRunner {
    fun run(action: () -> Unit)
}

/**
 * Optional Android system `SpeechRecognizer` fallback adapter.
 *
 * Key invariants (RFC-v2 §4.3):
 * - All start/stop/cancel/destroy calls strictly marshal onto the main thread.
 * - `300ms` cancel→restart debounce prevents `ERROR_RECOGNIZER_BUSY`.
 * - Silent settle timer emits `SpeechPacket(text, last = false, settled = true)` — **never fakes `last = true`**.
 */
class AndroidSpeechRecognizerAdapter(
    private val backend: SystemRecognizerBackend,
    private val mainRunner: MainThreadRunner,
    private val config: VoiceConfig = VoiceConfig(),
    private val preferOffline: Boolean = false,
    private val hotwords: List<String> = emptyList(),
    timerDispatcher: CoroutineDispatcher = Dispatchers.Default,
) : StreamingAsrClient {
    private val queue = AsrEventQueue()
    private val scope = CoroutineScope(SupervisorJob() + timerDispatcher)
    private val closed = AtomicBoolean(false)
    private val generation = AtomicLong(0L)
    private val attemptGen = AtomicLong(0L)
    private val nextSentenceId = AtomicLong(1L)
    private val busyRetries = AtomicInteger(0)
    private val lastError = AtomicInteger(0)
    private val pendingText = java.util.concurrent.atomic.AtomicReference<String?>(null)
    @Volatile private var settleJob: Job? = null
    @Volatile private var restartJob: Job? = null
    @Volatile private var active = false

    override val statusCode: Int get() = lastError.get()
    override val silentRotateMs: Long get() = config.systemSilentRotateMs
    override val events: Flow<SpeechPacket> get() = queue.flow

    override suspend fun connect() {
        if (closed.get()) throw CancellationException("Adapter already closed")
        if (!backend.isAvailable()) {
            throw AsrProtocolException("系统中文听写服务暂不可用。")
        }
        val gen = generation.incrementAndGet()
        busyRetries.set(0)
        pendingText.set(null)
        active = true
        mainRunner.run {
            if (!closed.get() && generation.get() == gen) {
                val sid = nextSentenceId.incrementAndGet()
                val myAttempt = attemptGen.incrementAndGet()
                backend.start(createListener(gen, myAttempt, sid), preferOffline, hotwords)
            }
        }
    }

    private fun createListener(gen: Long, myAttempt: Long, sid: Long): SystemRecognizerBackend.Listener =
        object : SystemRecognizerBackend.Listener {
            override fun onPartial(text: String) {
                if (closed.get() || generation.get() != gen || attemptGen.get() != myAttempt || text.isBlank()) return
                busyRetries.set(0)
                pendingText.set(text)
                queue.emit(SpeechPacket(text = text, last = false, sentenceId = sid, settled = false))
                scheduleSettle(text, gen, myAttempt, sid)
            }

            override fun onFinal(text: String) {
                if (closed.get() || generation.get() != gen || attemptGen.get() != myAttempt) return
                settleJob?.cancel()
                val uncommitted = pendingText.getAndSet(null)
                if (text.isNotBlank()) {
                    busyRetries.set(0)
                    queue.emit(SpeechPacket(text = text, last = false, sentenceId = sid, sentenceEnded = true, settled = true))
                } else if (!uncommitted.isNullOrBlank()) {
                    busyRetries.set(0)
                    queue.emit(SpeechPacket(text = uncommitted, last = false, sentenceId = sid, sentenceEnded = true, settled = true))
                }
                scheduleRestart(gen, config.speechRecognizerRestartDebounceMs)
            }

            override fun onError(code: Int) {
                if (closed.get() || generation.get() != gen || attemptGen.get() != myAttempt) return
                lastError.set(code)
                settleJob?.cancel()
                pendingText.set(null)
                when (code) {
                    ERROR_RECOGNIZER_BUSY -> {
                        val attempt = busyRetries.getAndIncrement()
                        if (attempt < MAX_BUSY_RETRIES) {
                            val backoff = BUSY_RETRY_BACKOFF_MS.getOrElse(attempt) { BUSY_RETRY_BACKOFF_MS.last() }
                            scheduleRestart(gen, backoff)
                        } else {
                            active = false
                            queue.fail(AsrProtocolException("系统听写服务持续繁忙（错误码 $code）。", code))
                        }
                    }
                    ERROR_NO_MATCH,
                    ERROR_SPEECH_TIMEOUT,
                    -> scheduleRestart(gen, config.speechRecognizerRestartDebounceMs)
                    ERROR_NETWORK_TIMEOUT,
                    ERROR_NETWORK,
                    ERROR_AUDIO,
                    ERROR_SERVER,
                    -> queue.fail(IOException("系统听写临时中断（错误码 $code）。"))
                    else -> queue.fail(AsrProtocolException("系统听写中断（错误码 $code）。", code))
                }
            }
        }

    private fun scheduleSettle(text: String, gen: Long, myAttempt: Long, sid: Long) {
        settleJob?.cancel()
        settleJob = scope.launch {
            delay(config.speechRecognizerSettleMs)
            if (!closed.get() && generation.get() == gen && attemptGen.get() == myAttempt) {
                // CRITICAL: NEVER fabricate last = true on silent settle timeout!
                queue.emit(SpeechPacket(text = text, last = false, sentenceId = sid, sentenceEnded = false, settled = true))
            }
        }
    }

    private fun scheduleRestart(gen: Long, delayMs: Long) {
        pendingText.set(null)
        val restartAttempt = attemptGen.incrementAndGet()
        restartJob?.cancel()
        restartJob = scope.launch {
            mainRunner.run {
                if (!closed.get() && generation.get() == gen && attemptGen.get() == restartAttempt) {
                    runCatching { backend.cancel() }
                }
            }
            // Mandatory cancel→restart settle debounce / BUSY backoff preventing ERROR_RECOGNIZER_BUSY.
            delay(delayMs)
            if (!closed.get() && active && generation.get() == gen && attemptGen.get() == restartAttempt) {
                mainRunner.run {
                    if (!closed.get() && active && generation.get() == gen && attemptGen.get() == restartAttempt) {
                        val sid = nextSentenceId.incrementAndGet()
                        val myAttempt = attemptGen.incrementAndGet()
                        backend.start(createListener(gen, myAttempt, sid), preferOffline, hotwords)
                    }
                }
            }
        }
    }

    override suspend fun pushAudio(pcm16: ByteArray, last: Boolean) {
        if (last && !closed.get()) {
            active = false
            pendingText.set(null)
            settleJob?.cancel()
            restartJob?.cancel()
            mainRunner.run { runCatching { backend.stop() } }
        }
    }

    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        active = false
        pendingText.set(null)
        generation.incrementAndGet()
        attemptGen.incrementAndGet()
        settleJob?.cancel()
        restartJob?.cancel()
        scope.cancel()
        mainRunner.run {
            runCatching { backend.cancel() }
            runCatching { backend.destroy() }
        }
        queue.close()
    }

    companion object {
        const val ERROR_NETWORK_TIMEOUT = 1
        const val ERROR_NETWORK = 2
        const val ERROR_AUDIO = 3
        const val ERROR_SERVER = 4
        const val ERROR_SPEECH_TIMEOUT = 6
        const val ERROR_NO_MATCH = 7
        const val ERROR_RECOGNIZER_BUSY = 8
        const val MAX_BUSY_RETRIES = 3
        val BUSY_RETRY_BACKOFF_MS: List<Long> = listOf(300L, 600L, 1_200L)

        fun mainLooperRunner(): MainThreadRunner {
            val handler = Handler(Looper.getMainLooper())
            return MainThreadRunner { action ->
                if (Looper.myLooper() == Looper.getMainLooper()) {
                    action()
                } else {
                    handler.post(action)
                }
            }
        }
    }
}

/**
 * Real Android `SpeechRecognizer` wrapper used by [AndroidSpeechRecognizerAdapter].
 */
class AndroidPlatformSpeechRecognizerBackend(context: Context) : SystemRecognizerBackend {
    private val appContext = context.applicationContext
    private var recognizer: SpeechRecognizer? = null

    override fun isAvailable(): Boolean = SpeechRecognizer.isRecognitionAvailable(appContext)

    override fun start(listener: SystemRecognizerBackend.Listener, preferOffline: Boolean, hotwords: List<String>) {
        if (recognizer == null) {
            recognizer = SpeechRecognizer.createSpeechRecognizer(appContext)
        }
        val active = recognizer ?: return
        active.setRecognitionListener(object : RecognitionListener {
            override fun onReadyForSpeech(params: Bundle?) = Unit
            override fun onBeginningOfSpeech() = Unit
            override fun onRmsChanged(rmsdB: Float) = Unit
            override fun onBufferReceived(buffer: ByteArray?) = Unit
            override fun onEndOfSpeech() = Unit
            override fun onError(error: Int) = listener.onError(error)
            override fun onResults(results: Bundle?) {
                val text = results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull().orEmpty()
                listener.onFinal(text)
            }

            override fun onPartialResults(partialResults: Bundle?) {
                val text = partialResults?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull().orEmpty()
                listener.onPartial(text)
            }

            override fun onEvent(eventType: Int, params: Bundle?) = Unit
        })
        val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
            putExtra(RecognizerIntent.EXTRA_LANGUAGE, "zh-CN")
            putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
            putExtra(RecognizerIntent.EXTRA_PREFER_OFFLINE, preferOffline)
            if (hotwords.isNotEmpty()) {
                putStringArrayListExtra("android.speech.extra.BIASING_STRINGS", ArrayList(hotwords.take(40)))
            }
        }
        active.startListening(intent)
    }

    override fun stop() {
        recognizer?.stopListening()
    }

    override fun cancel() {
        recognizer?.cancel()
    }

    override fun destroy() {
        recognizer?.destroy()
        recognizer = null
    }
}
