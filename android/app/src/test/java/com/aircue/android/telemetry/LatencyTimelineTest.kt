package com.aircue.android.telemetry

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.file.Files
import java.nio.file.attribute.PosixFilePermission
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong

class LatencyTimelineTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    @Test
    fun monotonicTimingRedactionAndSnapshotThrottling() = runBlocking {
        val mono = AtomicLong(1_000_000_000L)
        val wall = AtomicLong(1_700_000_000_000L)
        val logDir = tempFolder.newFolder("logs")

        val timeline = LatencyTimeline(
            logDirectory = logDir,
            nanoClock = { mono.get() },
            wallClock = { wall.get() },
            ioDispatcher = Dispatchers.IO,
            snapshotMinIntervalMs = 250L
        )
        timeline.use {
            val anchor = timeline.startAnchor()
            // Simulate NTP wall clock jump backwards while monotonic clock advances +42.5ms
            wall.addAndGet(-60_000L)
            mono.addAndGet(42_500_000L)

            val recordedMs = timeline.record(
                stage = LatencyStage.T6_MODEL_TOTAL,
                anchor = anchor,
                runId = "run-1",
                step = 1,
                app = "com.example.demo",
                outcome = "ok sk-proj-secret1234567890 Bearer topsecret123\u202E",
                details = mapOf("note" to "ark-abcdef12345678")
            )
            assertEquals(42.5, recordedMs, 0.001)

            // Snapshot throttled within 250ms for normal stage
            val snap1At = timeline.snapshot.value.snapshotAtNanos
            mono.addAndGet(50_000_000L)
            timeline.recordDurationNanos(LatencyStage.T8_ACTION_DISPATCH, 25_000_000L, app = "com.example.demo")
            assertEquals(snap1At, timeline.snapshot.value.snapshotAtNanos)

            // T3_BARGE_IN_STOP bypasses throttle immediately
            mono.addAndGet(10_000_000L)
            timeline.recordDurationNanos(LatencyStage.T3_BARGE_IN_STOP, 85_000_000L, outcome = "stop")
            assertTrue(timeline.snapshot.value.snapshotAtNanos > snap1At)

            // High-frequency T0 frame updates stats but does not pollute recentLogs
            timeline.recordDurationNanos(LatencyStage.T0_MIC_FRAME, 32_000_000L)

            // Risk block immediately updates snapshot and persists
            timeline.recordRiskBlock("irreversible_payment", "HIGH", "com.alipay.masked", "click")
            assertEquals(1, timeline.snapshot.value.recentRiskBlocks.size)

            timeline.flushAndClose()
        }

        val files = logDir.listFiles { f -> f.name.endsWith(".jsonl") }!!.sortedBy { it.name }
        assertTrue(files.isNotEmpty())
        val content = files.joinToString("\n") { it.readText() }
        assertTrue(content.contains("\"stage\":\"t6.model_total\""))
        assertTrue(content.contains("\"duration_ms\":42.500"))
        assertTrue(content.contains("\"stage\":\"safety.risk_block\""))
        assertFalse("secret sk- key must be redacted", content.contains("sk-proj-secret1234567890"))
        assertFalse("bearer token must be redacted", content.contains("topsecret123"))
        assertFalse("ark- key must be redacted", content.contains("ark-abcdef12345678"))
        assertFalse("bidi override must be stripped", content.contains('\u202E'))
        assertFalse("recentLogs should exclude T0_MIC_FRAME", timeline.snapshot.value.recentLogs.any { it.contains("t0.mic_frame") })

        // Verify owner-only permissions when supported by POSIX filesystem
        try {
            val perms = Files.getPosixFilePermissions(files.first().toPath())
            assertFalse(perms.contains(PosixFilePermission.GROUP_READ))
            assertFalse(perms.contains(PosixFilePermission.OTHERS_READ))
            assertFalse(perms.contains(PosixFilePermission.OTHERS_WRITE))
        } catch (_: UnsupportedOperationException) {
            // Skip permission assertion on non-POSIX filesystems.
        }
    }

    @Test
    fun rotatesSegmentsAndPrunesOldestWithinBudget() = runBlocking {
        val logDir = tempFolder.newFolder("rotate-logs")
        val wall = AtomicLong(1_700_000_100_000L)
        val timeline = LatencyTimeline(
            logDirectory = logDir,
            wallClock = { wall.incrementAndGet() },
            ioDispatcher = Dispatchers.IO,
            maxSegmentBytes = 900L,
            maxTotalBytes = 2700L,
            queueCapacity = 128
        )
        timeline.use {
            repeat(25) { i ->
                timeline.recordDurationNanos(
                    stage = LatencyStage.T9_IDLE_SETTLE,
                    durationNanos = 180_000_000L,
                    runId = "r-$i",
                    step = i,
                    app = "com.example.app",
                    outcome = "x".repeat(120),
                    exitReason = "quiet"
                )
            }
            timeline.flushAndClose()
        }

        val segments = logDir.listFiles { f -> f.name.startsWith("aircue-") && f.name.endsWith(".jsonl") }!!
        val totalBytes = segments.sumOf { it.length() }
        assertTrue("expected pruning to enforce totalBytes <= 2700, got $totalBytes", totalBytes <= 2700L)
        assertTrue("expected at least one segment retained", segments.isNotEmpty())
        assertEquals("quiet", timeline.snapshot.value.lastExitReason)
    }

    @Test
    fun refusesSymlinkLogDirectory() = runBlocking {
        val realDir = tempFolder.newFolder("real-logs")
        val linkPath = File(tempFolder.root, "symlink-logs").toPath()
        try {
            Files.createSymbolicLink(linkPath, realDir.toPath())
        } catch (_: UnsupportedOperationException) {
            return@runBlocking
        }
        val timeline = LatencyTimeline(
            logDirectory = linkPath.toFile(),
            ioDispatcher = Dispatchers.IO
        )
        timeline.use {
            timeline.recordDurationNanos(LatencyStage.T7_SAFETY_AND_MAP, 1_000_000L)
            timeline.flushAndClose()
        }
        assertNull("symlink dir must never be opened", timeline.currentLogFile)
        assertTrue(realDir.listFiles().isNullOrEmpty())
    }

    @Test
    fun boundedDropOldestQueueCountsExactDropsWithoutBlocking() = runBlocking {
        // Regression for BUG-007 & BUG-008: deterministic latch blocks writer thread so queue overflows reliably.
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val executor = Executors.newSingleThreadExecutor()
        val slowDispatcher = executor.asCoroutineDispatcher()
        try {
            executor.submit {
                started.countDown()
                release.await(5, TimeUnit.SECONDS)
            }
            assertTrue(started.await(5, TimeUnit.SECONDS))

            val timeline = LatencyTimeline(
                logDirectory = tempFolder.newFolder("overflow-logs"),
                ioDispatcher = slowDispatcher,
                queueCapacity = 8
            )
            repeat(50) { i ->
                timeline.recordDurationNanos(LatencyStage.T0_MIC_FRAME, 10_000L, step = i)
            }
            // Exactly 50 - 8 = 42 lines must be dropped while writer thread is blocked.
            assertEquals(42L, timeline.droppedLogCount)

            // Non-blocking close() must return immediately even while writer thread is blocked.
            timeline.close()
            release.countDown()
            timeline.flushAndClose()
            assertEquals(42L, timeline.droppedLogCount)
        } finally {
            release.countDown()
            slowDispatcher.close()
            executor.shutdownNow()
        }
    }

    @Test
    fun nonCaptureStagesPreserveLastActiveCaptureSource() = runBlocking {
        // Regression for BUG-004
        val mono = AtomicLong(1_000_000_000L)
        val timeline = LatencyTimeline(nanoClock = { mono.get() }, snapshotMinIntervalMs = 0L)
        timeline.use {
            timeline.recordDurationNanos(
                stage = LatencyStage.T4_CAPTURE_SCREEN,
                durationNanos = 150_000_000L,
                captureSource = CaptureSource.A11Y_SCREENSHOT
            )
            mono.addAndGet(100_000_000L)
            timeline.recordDurationNanos(
                stage = LatencyStage.T6_MODEL_TOTAL,
                durationNanos = 800_000_000L,
                captureSource = null
            )
            assertTrue(
                "non-capture stage must not reset A11Y_SCREENSHOT interval down to 110ms",
                timeline.snapshot.value.frameDeltaIntervalMs >= FrameDeltaGate.A11Y_ACTIVE_MS
            )
        }
    }

    @Test
    fun sanitizeTextPreservesUnicodeCodePointBoundaries() {
        val emoji = "👍🏽" // 2 code points (4 UTF-16 chars)
        val result = LatencyTimeline.sanitizeText("$emoji$emoji", maxCodePoints = 2)
        assertEquals(emoji, result)
        assertFalse(Character.isHighSurrogate(result.last()))

        // Regression for BUG-001 (NFKC + Cf + AIza + api-key) and BUG-009 (quoted secrets + escaped quotes)
        assertEquals("[REDACTED]", LatencyTimeline.sanitizeText("sk-1234567890abcdef", 64))
        assertEquals("[REDACTED]", LatencyTimeline.sanitizeText("ｓｋ－１２３４５６７８９０abcdef", 64))
        assertEquals("password=[REDACTED]", LatencyTimeline.sanitizeText("ｐａｓｓｗｏｒｄ＝ｓｅｃｒｅｔ", 64))
        assertEquals("[REDACTED]", LatencyTimeline.sanitizeText("sk\u200B-12345678\u206090abcdef", 64))
        assertEquals("[REDACTED]", LatencyTimeline.sanitizeText("AIzaSyFakeKey12345678901234", 64))
        assertEquals("api_key=[REDACTED]", LatencyTimeline.sanitizeText("""api_key="supersecret"""", 64))
        assertEquals("password=[REDACTED]", LatencyTimeline.sanitizeText("""'password':'secret123'""", 64))
        assertEquals("{token=[REDACTED]}", LatencyTimeline.sanitizeText("""{"token":"abc\"def"}""", 64))
        assertEquals("api-key=[REDACTED]", LatencyTimeline.sanitizeText("api-key: 1234567890", 64))
        assertEquals("[REDACTED_KEY]", LatencyTimeline.sanitizeText("-----BEGIN RSA PRIVATE KEY-----abc", 64))
    }

    @Test
    fun collidingSanitizedDetailKeysProduceUniqueJsonKeys() = runBlocking {
        // Regression for BUG-008
        val logDir = tempFolder.newFolder("dup-detail-logs")
        val timeline = LatencyTimeline(logDirectory = logDir, ioDispatcher = Dispatchers.IO)
        timeline.use {
            timeline.recordDurationNanos(
                stage = LatencyStage.T7_SAFETY_AND_MAP,
                durationNanos = 1_000_000L,
                details = mapOf("a\u200Bb" to "first", "ab" to "second")
            )
            timeline.flushAndClose()
        }
        val content = logDir.listFiles { f -> f.name.endsWith(".jsonl") }!!.single().readText()
        assertTrue(content.contains("\"ab\":\"second\"") || content.contains("\"ab\":\"first\""))
        assertTrue("expected colliding key suffix _2 in $content", content.contains("\"ab_2\":"))
    }

    @Test
    fun defaultTotalBytesIsTightenedTo16MiB() {
        assertEquals(16L * 1024L * 1024L, LatencyTimeline.DEFAULT_TOTAL_BYTES)
    }

    @Test
    fun clearAllLogsIncludingDiskPreventsResurrectionAndPreservesNewEntriesAndRefusesSymlinks() = runBlocking {
        val logDir = tempFolder.newFolder("clear-logs")
        val externalFile = File(tempFolder.root, "external-keep.jsonl").apply { writeText("keep\n") }
        val symlinkSegment = File(logDir, "aircue-999-9.jsonl").toPath()
        val symlinkSupported = try {
            Files.createSymbolicLink(symlinkSegment, externalFile.toPath())
            true
        } catch (_: UnsupportedOperationException) {
            false
        }

        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val executor = Executors.newSingleThreadExecutor()
        val slowDispatcher = executor.asCoroutineDispatcher()
        try {
            val timeline = LatencyTimeline(
                logDirectory = logDir,
                ioDispatcher = slowDispatcher,
                queueCapacity = 16
            )
            // First write an entry and flush so a real aircue-*.jsonl segment exists on disk.
            timeline.recordDurationNanos(LatencyStage.T6_MODEL_TOTAL, 20_000_000L, outcome = "old_persisted")
            timeline.flush()
            assertTrue(
                logDir.listFiles { f -> f.name.startsWith("aircue-") && f.name.endsWith(".jsonl") && !Files.isSymbolicLink(f.toPath()) }!!
                    .isNotEmpty()
            )

            // Block writer thread, enqueue stale entries (overflowing queue too), then clear disk logs!
            executor.submit {
                started.countDown()
                release.await(5, TimeUnit.SECONDS)
            }
            assertTrue(started.await(5, TimeUnit.SECONDS))
            repeat(25) { i ->
                timeline.recordDurationNanos(LatencyStage.T7_SAFETY_AND_MAP, 1_000_000L, outcome = "stale_queued_$i")
            }
            assertTrue(timeline.droppedLogCount > 0L)

            timeline.clearAllLogsIncludingDisk()
            assertEquals(0L, timeline.droppedLogCount)
            assertTrue(timeline.snapshot.value.recentLogs.isEmpty())

            // Enqueue a brand-new post-clear entry BEFORE releasing the blocked writer thread.
            timeline.recordDurationNanos(LatencyStage.T8_ACTION_DISPATCH, 5_000_000L, outcome = "fresh_after_clear")

            release.countDown()
            timeline.flushAndClose()

            val regularSegments = logDir.listFiles { f ->
                f.name.startsWith("aircue-") && f.name.endsWith(".jsonl") && !Files.isSymbolicLink(f.toPath())
            }!!.sortedBy { it.name }
            assertEquals(1, regularSegments.size)
            val text = regularSegments.single().readText()
            assertFalse("old persisted entry must be deleted", text.contains("old_persisted"))
            assertFalse("stale queued entry must never resurrect", text.contains("stale_queued_"))
            assertTrue("fresh post-clear entry must be written", text.contains("fresh_after_clear"))

            if (symlinkSupported) {
                assertTrue("symlink must not be deleted", Files.isSymbolicLink(symlinkSegment))
                assertEquals("keep\n", externalFile.readText())
            }
        } finally {
            release.countDown()
            slowDispatcher.close()
            executor.shutdownNow()
        }
    }

    @Test
    fun clearAllLogsIncludingDiskPreparesFreshEmptySegmentAndKeepsUnrelatedFiles() = runBlocking {
        val logDir = tempFolder.newFolder("clear-empty-logs")
        val unrelated = File(logDir, "other.txt").apply { writeText("stay") }
        val timeline = LatencyTimeline(logDirectory = logDir, ioDispatcher = Dispatchers.IO)
        timeline.use {
            timeline.recordDurationNanos(LatencyStage.T6_MODEL_TOTAL, 10_000_000L, outcome = "to_be_deleted")
            timeline.flush()
            val beforeFile = timeline.currentLogFile
            assertNotNull(beforeFile)
            timeline.clearAllLogsIncludingDisk()
            timeline.flush()
            val afterFile = timeline.currentLogFile
            assertNotNull("writer must be prepared immediately after disk clear", afterFile)
            assertEquals("fresh segment must be empty", 0L, afterFile!!.length())
            timeline.flushAndClose()
        }
        val segments = logDir.listFiles { f -> f.name.startsWith("aircue-") && f.name.endsWith(".jsonl") }.orEmpty()
        assertEquals(1, segments.size)
        assertEquals("", segments.single().readText())
        assertTrue(unrelated.exists())
    }

    @Test
    fun unifiedOrdinalSequenceRemainsStrictlyMonotonicAcrossRiskAndStageEntries() = runBlocking {
        val logDir = tempFolder.newFolder("seq-logs")
        val timeline = LatencyTimeline(logDirectory = logDir, ioDispatcher = Dispatchers.IO)
        timeline.use {
            timeline.recordDurationNanos(LatencyStage.T6_MODEL_TOTAL, 10_000_000L, outcome = "a")
            timeline.recordRiskBlock("rule1", "HIGH", "com.example", "click")
            timeline.recordDurationNanos(LatencyStage.T8_ACTION_DISPATCH, 5_000_000L, outcome = "b")
            timeline.flushAndClose()
        }
        val lines = logDir.listFiles { f -> f.name.startsWith("aircue-") && f.name.endsWith(".jsonl") }!!
            .single().readLines().filter { it.isNotBlank() }
        assertEquals(3, lines.size)
        val seqs = lines.map { line ->
            Regex("\"seq\":(\\d+)").find(line)!!.groupValues[1].toLong()
        }
        assertEquals(listOf(1L, 2L, 3L), seqs)
    }

    @Test
    fun recordEventWritesRecentLogsAndJsonlWithoutPollutingDurationStats() = runBlocking {
        val logDir = tempFolder.newFolder("event-logs")
        val timeline = LatencyTimeline(logDirectory = logDir, ioDispatcher = Dispatchers.IO, snapshotMinIntervalMs = 0L)
        timeline.use {
            timeline.recordDurationNanos(LatencyStage.T7_SAFETY_AND_MAP, 20_000_000L, outcome = "allow")
            timeline.recordEvent(
                stage = LatencyStage.T7_SAFETY_AND_MAP,
                outcome = "run_error sk-secret1234567890",
                runId = "run-err",
                step = 2,
                app = "com.example.app",
                details = mapOf("type" to "IllegalStateException", "msg" to "boom Bearer tok12345")
            )
            timeline.flushAndClose()
        }
        val t7Stat = timeline.snapshot.value.stageStats.single { it.stage == LatencyStage.T7_SAFETY_AND_MAP }
        assertEquals("recordEvent must NOT record duration sample into BenchmarkReport", 1, t7Stat.count)
        assertEquals(20.0, t7Stat.p50Ms, 0.001)
        assertTrue(timeline.snapshot.value.recentLogs.any { it.contains("t7.safety_and_map event") && it.contains("run_error") })

        val lines = logDir.listFiles { f -> f.name.startsWith("aircue-") && f.name.endsWith(".jsonl") }!!
            .single().readLines().filter { it.isNotBlank() }
        assertEquals(2, lines.size)
        val eventLine = lines[1]
        assertTrue(eventLine.contains("\"event\":true"))
        assertFalse("event JSON line must omit duration_ms", eventLine.contains("duration_ms"))
        assertFalse("event outcome must redact sk- key", eventLine.contains("sk-secret1234567890"))
        assertFalse("event details must redact bearer token", eventLine.contains("tok12345"))
        assertTrue(eventLine.contains("\"seq\":2"))
    }

    @Test
    fun sanitizeTextRedactsJwtBasicAuthOAuthFieldsAndCookies() {
        val fakeJwt = "eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.signaturepart123"
        assertEquals("[REDACTED]", LatencyTimeline.sanitizeText(fakeJwt, 128))
        assertEquals("[REDACTED]", LatencyTimeline.sanitizeText("Basic dXNlcjpwYXNz", 128))
        assertEquals("id_token=[REDACTED]", LatencyTimeline.sanitizeText("""id_token="abc.def.ghi"""", 128))
        assertEquals("refresh_token=[REDACTED]", LatencyTimeline.sanitizeText("refresh_token=rt_secret_123", 128))
        assertEquals("client_secret=[REDACTED]", LatencyTimeline.sanitizeText("client_secret: cs_secret_999", 128))
        assertFalse(LatencyTimeline.sanitizeText("Set-Cookie: sid=topsecretvalue; HttpOnly", 128).contains("topsecretvalue"))
        assertFalse(LatencyTimeline.sanitizeText("Cookie: session=mycookie123", 128).contains("mycookie123"))
    }

    @Test
    fun snapshotTimestampNeverRegressesWhenClockMovesBackwards() {
        val mono = AtomicLong(5_000_000_000L)
        val timeline = LatencyTimeline(nanoClock = { mono.get() }, snapshotMinIntervalMs = 0L)
        timeline.use {
            timeline.recordDurationNanos(LatencyStage.T6_MODEL_TOTAL, 10_000_000L)
            assertEquals(5_000_000_000L, timeline.snapshot.value.snapshotAtNanos)
            mono.set(3_000_000_000L)
            timeline.publishSnapshotNow()
            assertEquals(5_000_000_000L, timeline.snapshot.value.snapshotAtNanos)
        }
    }
}
