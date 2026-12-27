package com.aircue.android.model

import com.aircue.android.safety.JsonValue
import com.aircue.android.safety.StrictJson
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

@OptIn(ExperimentalCoroutinesApi::class)
class RealtimeWebSocketClientTest {

    private class FakeTransport : RealtimeWebSocketTransport {
        val sentMessages = CopyOnWriteArrayList<String>()
        val closed = AtomicBoolean(false)
        var failNextSend = false
        var queueBytes = 0L
        lateinit var callbacks: RealtimeWebSocketCallbacks

        override fun sendText(text: String): Boolean {
            if (closed.get() || failNextSend) return false
            sentMessages.add(text)
            return true
        }

        override fun queueSizeBytes(): Long = queueBytes

        override fun closeGracefully(code: Int, reason: String) {
            closed.set(true)
        }

        override fun close() {
            closed.set(true)
        }
    }

    @Test
    fun enforcesAudioBeforeImageAndFrameWireCap() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val fake = FakeTransport()
        val client = RealtimeWebSocketClient(
            endpoint = "https://dashscope.aliyuncs.com/compatible-mode/v1",
            model = "qwen3.8-omni-flash-realtime",
            transportFactory = { _, _, cb ->
                fake.callbacks = cb
                fake
            },
            dispatcher = dispatcher,
            maxReconnectAttempts = 0
        )

        val connectJob = async { client.connect("sk-test-key-123456") }
        runCurrent()
        fake.callbacks.onOpen()
        fake.callbacks.onTextMessage("""{"type":"session.created","session":{"id":"s1"}}""")
        connectJob.await()
        assertTrue(client.isHealthy)

        // Push oversized frame -> MUST be rejected cleanly.
        val oversized = ByteArray(RealtimeWebSocketClient.DEFAULT_MAX_RAW_IMAGE_BYTES + 10_000) { 1 }
        assertFalse(client.pushImageFrame(oversized))

        // Push valid frame before any audio -> MUST prepend silent 40ms PCM16 audio chunk first!
        val smallJpeg = ByteArray(64) { 7 }
        assertTrue(client.pushImageFrame(smallJpeg))
        advanceUntilIdle()

        assertEquals(2, fake.sentMessages.size)
        assertTrue(fake.sentMessages[0].contains("input_audio_buffer.append"))
        assertTrue(fake.sentMessages[1].contains("input_image_buffer.append"))
        assertEquals(1, client.sentAudioFramesCount)

        // Barge-in cancel sends response.cancel immediately.
        client.sendCancelBestEffort()
        assertTrue(fake.sentMessages.last().contains("response.cancel"))

        client.close()
        assertTrue(fake.closed.get())
    }

    @Test
    fun rolloverOnlyRunsWhenIdleAndRejectsDuringSpeech() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val nowNanos = AtomicLong(1_000_000_000L)
        val fake = FakeTransport()
        val client = RealtimeWebSocketClient(
            endpoint = "https://api.openai.com/v1",
            model = "gpt-4o-realtime-preview",
            transportFactory = { _, _, cb ->
                fake.callbacks = cb
                fake
            },
            dispatcher = dispatcher,
            clockNanos = { nowNanos.get() },
            maxReconnectAttempts = 0
        )

        val job = async { client.connect("sk-test-key-123456") }
        runCurrent()
        fake.callbacks.onOpen()
        fake.callbacks.onTextMessage("""{"type":"session.created"}""")
        job.await()

        nowNanos.addAndGet(150_000_000_000L)
        assertTrue(client.shouldRolloverWhenIdle(120_000L))

        fake.callbacks.onTextMessage("""{"type":"input_audio_buffer.speech_started"}""")
        assertFalse("must NOT rollover while user is speaking", client.shouldRolloverWhenIdle(120_000L))

        fake.callbacks.onTextMessage("""{"type":"input_audio_buffer.speech_stopped"}""")
        fake.callbacks.onTextMessage("""{"type":"response.created"}""")
        assertFalse("must NOT rollover while response is in flight", client.shouldRolloverWhenIdle(120_000L))

        fake.callbacks.onTextMessage("""{"type":"response.done","response":{"status":"completed","output":[]}}""")
        nowNanos.addAndGet(150_000_000_000L)
        assertTrue(client.shouldRolloverWhenIdle(120_000L))

        client.close()
    }

    @Test
    fun sendFailureDropsConnectionAndNeverRetries401() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val openedCount = AtomicLong(0)
        val fake = FakeTransport()
        val client = RealtimeWebSocketClient(
            endpoint = "https://api.openai.com/v1",
            model = "gpt-4o-realtime-preview",
            transportFactory = { _, _, cb ->
                openedCount.incrementAndGet()
                fake.callbacks = cb
                fake
            },
            dispatcher = dispatcher,
            maxReconnectAttempts = 3
        )

        val connectJob = async {
            var caught: RealtimeTransportException? = null
            try {
                client.connect("sk-bad-key-123456")
            } catch (e: RealtimeTransportException) {
                caught = e
            }
            caught
        }
        runCurrent()
        fake.callbacks.onFailure(RuntimeException("Unauthorized"), httpStatus = 401)
        val err = connectJob.await()
        assertTrue(err != null && !err.retryable)
        advanceUntilIdle()
        assertEquals("401 must never trigger reconnect", 1L, openedCount.get())
        client.close()
    }

    @Test
    fun wireSizeFormulaMatchesExactBase64EnvelopeLength() {
        val raw = ByteArray(RealtimeWebSocketClient.RETRY_MAX_RAW_IMAGE_BYTES) { 0x42 }
        val json = RealtimeWebSocketClient.imageFrameJson(raw)
        assertEquals(json.toByteArray(Charsets.UTF_8).size, RealtimeWebSocketClient.imageFrameWireSize(raw.size))
        assertTrue(RealtimeWebSocketClient.imageFrameWireSize(RealtimeWebSocketClient.DEFAULT_MAX_RAW_IMAGE_BYTES) <= RealtimeWebSocketClient.MAX_IMAGE_WIRE_BYTES)
    }

    @Test
    fun eventAccumulatorHandlesCompletionConflictAndCancellation() {
        val acc = RealtimeEventAccumulator()
        acc.ingest(
            StrictJson.objOf(
                "type" to JsonValue.Str("response.output_item.added"),
                "item" to StrictJson.objOf(
                    "type" to JsonValue.Str("function_call"),
                    "id" to JsonValue.Str("i1"),
                    "call_id" to JsonValue.Str("c1"),
                    "name" to JsonValue.Str("operate")
                )
            )
        )
        acc.ingest(
            StrictJson.objOf(
                "type" to JsonValue.Str("response.function_call_arguments.delta"),
                "item_id" to JsonValue.Str("i1"),
                "call_id" to JsonValue.Str("c1"),
                "delta" to JsonValue.Str("""{"kind":"click","x":100,"y":200}""")
            )
        )
        acc.ingest(
            StrictJson.objOf(
                "type" to JsonValue.Str("response.done"),
                "response" to StrictJson.objOf(
                    "status" to JsonValue.Str("completed"),
                    "output" to StrictJson.arrOf(
                        StrictJson.objOf(
                            "type" to JsonValue.Str("function_call"),
                            "id" to JsonValue.Str("i1"),
                            "call_id" to JsonValue.Str("c1"),
                            "name" to JsonValue.Str("operate"),
                            "arguments" to JsonValue.Str("""{"y":200,"x":100,"kind":"click"}""")
                        )
                    )
                )
            )
        )
        assertTrue(acc.ended)
        assertTrue(acc.finalizedPayload().contains("\"click\""))

        // Cancelled status MUST throw CancellationException.
        var cancelled = false
        try {
            acc.ingest(
                StrictJson.objOf(
                    "type" to JsonValue.Str("response.done"),
                    "response" to StrictJson.objOf("status" to JsonValue.Str("cancelled"))
                )
            )
        } catch (_: CancellationException) {
            cancelled = true
        }
        assertTrue(cancelled)
    }

    @Test
    fun gracefulCloseTransportPreservesCloseFrameAndHonorsGraceTimeout() {
        val scheduledTasks = mutableListOf<Runnable>()
        val cancelledFutures = mutableListOf<Boolean>()
        val fakeScheduler = java.lang.reflect.Proxy.newProxyInstance(
            java.util.concurrent.ScheduledExecutorService::class.java.classLoader,
            arrayOf(java.util.concurrent.ScheduledExecutorService::class.java)
        ) { _, method, args ->
            if (method.name == "schedule" && args != null && args[0] is Runnable) {
                val r = args[0] as Runnable
                scheduledTasks.add(r)
                val idx = cancelledFutures.size
                cancelledFutures.add(false)
                java.lang.reflect.Proxy.newProxyInstance(
                    java.util.concurrent.ScheduledFuture::class.java.classLoader,
                    arrayOf(java.util.concurrent.ScheduledFuture::class.java)
                ) { _, fm, _ ->
                    when (fm.name) {
                        "cancel" -> {
                            cancelledFutures[idx] = true
                            true
                        }
                        "isCancelled" -> cancelledFutures[idx]
                        "isDone" -> cancelledFutures[idx]
                        else -> 0L
                    }
                }
            } else {
                null
            }
        } as java.util.concurrent.ScheduledExecutorService

        // 1. close() returns true and peer answers onClosed -> never cancels, cancels timer.
        var cancelCalls1 = 0
        val t1 = GracefulCloseTransport(
            sendFn = { true },
            queueSizeFn = { 0L },
            closeFn = { _, _ -> true },
            cancelFn = { cancelCalls1++ },
            scheduler = fakeScheduler,
            graceMs = 500L
        )
        t1.closeGracefully(1001, "bye")
        assertEquals("must not truncate outgoing close frame", 0, cancelCalls1)
        assertEquals(1, scheduledTasks.size)
        t1.markFinished()
        assertTrue(cancelledFutures[0])
        scheduledTasks[0].run()
        assertEquals(0, cancelCalls1)

        // 2. close() returns true and peer hangs -> timer triggers cancel().
        var cancelCalls2 = 0
        val t2 = GracefulCloseTransport(
            sendFn = { true },
            queueSizeFn = { 0L },
            closeFn = { _, _ -> true },
            cancelFn = { cancelCalls2++ },
            scheduler = fakeScheduler,
            graceMs = 500L
        )
        t2.closeGracefully(1001, "bye")
        assertEquals(0, cancelCalls2)
        scheduledTasks[1].run()
        assertEquals(1, cancelCalls2)

        // 3. close() returns false -> immediate cancel(), no timer scheduled.
        var cancelCalls3 = 0
        val beforeScheduleCount = scheduledTasks.size
        val t3 = GracefulCloseTransport(
            sendFn = { true },
            queueSizeFn = { 0L },
            closeFn = { _, _ -> false },
            cancelFn = { cancelCalls3++ },
            scheduler = fakeScheduler,
            graceMs = 500L
        )
        t3.closeGracefully(1001, "bye")
        assertEquals(1, cancelCalls3)
        assertEquals(beforeScheduleCount, scheduledTasks.size)
    }
}
