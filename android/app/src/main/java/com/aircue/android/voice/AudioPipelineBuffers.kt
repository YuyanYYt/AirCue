package com.aircue.android.voice

import kotlin.math.sqrt

/**
 * Fixed-capacity, zero-allocation circular byte buffer retaining the last `capacity` bytes
 * (default 384ms = 12,288 bytes @ 16kHz PCM16 mono) so initial consonants are never clipped on VAD onset.
 *
 * Thread-safe for concurrent audio-thread writes and lifecycle-guard `clear()` purges.
 */
class PreRollRingBuffer(val capacity: Int = 12_288) {
    init {
        require(capacity > 0) { "capacity must be positive" }
    }

    private val lock = Any()
    private val storage = ByteArray(capacity)
    private var readPos = 0
    private var writePos = 0
    private var size = 0

    val bufferedBytes: Int
        get() = synchronized(lock) { size }

    fun write(data: ByteArray, offset: Int = 0, length: Int = data.size - offset) {
        if (length <= 0) return
        require(offset >= 0 && offset <= data.size && length <= data.size - offset) {
            "Invalid range: offset=$offset, length=$length, size=${data.size}"
        }
        synchronized(lock) {
            val effectiveOffset: Int
            val effectiveLen: Int
            if (length >= capacity) {
                // Keep only the most recent `capacity` bytes; overwrite entire ring cleanly.
                effectiveOffset = offset + (length - capacity)
                effectiveLen = capacity
                System.arraycopy(data, effectiveOffset, storage, 0, capacity)
                readPos = 0
                writePos = 0
                size = capacity
                return
            } else {
                effectiveOffset = offset
                effectiveLen = length
            }

            val firstCopy = minOf(effectiveLen, capacity - writePos)
            System.arraycopy(data, effectiveOffset, storage, writePos, firstCopy)
            val remaining = effectiveLen - firstCopy
            if (remaining > 0) {
                System.arraycopy(data, effectiveOffset + firstCopy, storage, 0, remaining)
            }
            writePos = (writePos + effectiveLen) % capacity
            val newSize = size + effectiveLen
            if (newSize > capacity) {
                val overflow = newSize - capacity
                readPos = (readPos + overflow) % capacity
                size = capacity
            } else {
                size = newSize
            }
        }
    }

    /**
     * Drains all buffered bytes in chronological order into a fresh array and resets the ring.
     */
    fun drainCopy(): ByteArray {
        synchronized(lock) {
            if (size == 0) return ByteArray(0)
            val out = ByteArray(size)
            val firstCopy = minOf(size, capacity - readPos)
            System.arraycopy(storage, readPos, out, 0, firstCopy)
            val remaining = size - firstCopy
            if (remaining > 0) {
                System.arraycopy(storage, 0, out, firstCopy, remaining)
            }
            readPos = 0
            writePos = 0
            size = 0
            return out
        }
    }

    /**
     * Immediately zeroes retained audio and resets pointers (used on `HARD_MUTE` / cancel).
     */
    fun clear() {
        synchronized(lock) {
            storage.fill(0)
            readPos = 0
            writePos = 0
            size = 0
        }
    }
}

/**
 * Sample-aligned accumulator converting `captureFrameBytes` (e.g. 32ms / 1024B) into fixed
 * `outputChunkBytes` (e.g. 40ms / 1280B) streaming WS chunks.
 *
 * Preserves odd trailing bytes across calls so PCM16 little-endian sample boundaries never shift.
 */
class PcmRechunker(val outputChunkBytes: Int = 1_280) {
    init {
        require(outputChunkBytes >= 2 && outputChunkBytes % 2 == 0) {
            "outputChunkBytes must be an even integer >= 2"
        }
    }

    private val lock = Any()
    private var accumulator = ByteArray(outputChunkBytes * 2)
    private var length = 0

    val bufferedBytes: Int
        get() = synchronized(lock) { length }

    fun push(data: ByteArray, offset: Int = 0, count: Int = data.size - offset): List<ByteArray> {
        if (count <= 0) return emptyList()
        require(offset >= 0 && offset <= data.size && count <= data.size - offset) {
            "Invalid range: offset=$offset, count=$count, size=${data.size}"
        }
        synchronized(lock) {
            ensureCapacity(length + count)
            System.arraycopy(data, offset, accumulator, length, count)
            length += count

            if (length < outputChunkBytes) return emptyList()
            val chunkCount = length / outputChunkBytes
            val chunks = ArrayList<ByteArray>(chunkCount)
            var pos = 0
            repeat(chunkCount) {
                val chunk = ByteArray(outputChunkBytes)
                System.arraycopy(accumulator, pos, chunk, 0, outputChunkBytes)
                chunks.add(chunk)
                pos += outputChunkBytes
            }
            val leftover = length - pos
            if (leftover > 0) {
                System.arraycopy(accumulator, pos, accumulator, 0, leftover)
            }
            length = leftover
            return chunks
        }
    }

    /**
     * Flushes remaining sample-aligned bytes on EOS (drops a lone incomplete trailing byte).
     */
    fun flush(): ByteArray? {
        synchronized(lock) {
            val alignedLen = length and 1.inv()
            val out = if (alignedLen > 0) {
                ByteArray(alignedLen).also { System.arraycopy(accumulator, 0, it, 0, alignedLen) }
            } else {
                null
            }
            length = 0
            return out
        }
    }

    fun reset() {
        synchronized(lock) {
            accumulator.fill(0, 0, length)
            length = 0
        }
    }

    private fun ensureCapacity(needed: Int) {
        if (needed <= accumulator.size) return
        val newSize = maxOf(needed, accumulator.size * 2)
        accumulator = accumulator.copyOf(newSize)
    }
}

/**
 * Detects silent microphone hijacking (e.g. phone call or another app stealing mic input and
 * delivering all-zero PCM16 frames) with exponential backoff and a strict retry cap so the
 * recorder never spin-loops draining battery.
 */
class ZeroFrameHijackDetector(
    private val zeroFrameThreshold: Int = 120,
    private val backoffMs: List<Long> = listOf(500L, 1_500L, 4_000L),
    private val maxReopens: Int = 3,
    private val nonZeroResetThreshold: Int = 2,
) {
    sealed interface Action {
        data object None : Action
        data class RequestReopen(val attempt: Int, val backoffMs: Long) : Action
        data class Exhausted(val attempts: Int) : Action
    }

    init {
        require(zeroFrameThreshold > 0) { "zeroFrameThreshold must be positive" }
        require(maxReopens >= 0) { "maxReopens must be non-negative" }
        require(nonZeroResetThreshold > 0) { "nonZeroResetThreshold must be positive" }
    }

    private val lock = Any()
    private var consecutiveZeroFrames = 0
    private var consecutiveNonZeroFrames = 0
    private var reopenAttempts = 0
    private var nextAllowedReopenNanos = 0L
    private var exhaustedReported = false

    fun onFrame(isAllZero: Boolean, suppressed: Boolean, nowNanos: Long, rms: Double? = null): Action {
        synchronized(lock) {
            if (suppressed) {
                // Do not interpret intentional mute/suppression as mic hijacking.
                consecutiveZeroFrames = 0
                consecutiveNonZeroFrames = 0
                return Action.None
            }
            val effectivelyZero = isAllZero || (rms != null && (!rms.isFinite() || rms < MIN_MEANINGFUL_RMS))
            if (!effectivelyZero) {
                consecutiveZeroFrames = 0
                consecutiveNonZeroFrames++
                if (consecutiveNonZeroFrames >= nonZeroResetThreshold) {
                    reopenAttempts = 0
                    nextAllowedReopenNanos = 0L
                    exhaustedReported = false
                }
                return Action.None
            }
            consecutiveNonZeroFrames = 0
            consecutiveZeroFrames++
            if (consecutiveZeroFrames < zeroFrameThreshold) {
                return Action.None
            }
            if (reopenAttempts >= maxReopens) {
                return if (!exhaustedReported) {
                    exhaustedReported = true
                    Action.Exhausted(reopenAttempts)
                } else {
                    Action.None
                }
            }
            if (nowNanos < nextAllowedReopenNanos) {
                return Action.None
            }
            val delayMs = backoffMs.getOrElse(reopenAttempts) { backoffMs.lastOrNull() ?: 1_000L }
            reopenAttempts++
            consecutiveZeroFrames = 0
            nextAllowedReopenNanos = nowNanos + delayMs * 1_000_000L
            return Action.RequestReopen(reopenAttempts, delayMs)
        }
    }

    fun reset() {
        synchronized(lock) {
            consecutiveZeroFrames = 0
            consecutiveNonZeroFrames = 0
            reopenAttempts = 0
            nextAllowedReopenNanos = 0L
            exhaustedReported = false
        }
    }

    companion object {
        const val MIN_MEANINGFUL_RMS = 1e-4
    }
}

/**
 * Pure-Kotlin PCM16 little-endian audio helpers.
 */
object Pcm16Utils {
    fun isAllZero(data: ByteArray, offset: Int = 0, length: Int = data.size - offset): Boolean {
        val end = offset + length
        var i = offset
        while (i < end) {
            if (data[i].toInt() != 0) return false
            i++
        }
        return true
    }

    /**
     * Computes normalized RMS in `[0.0, 1.0]` from little-endian PCM16 bytes.
     */
    fun computeRms(data: ByteArray, offset: Int = 0, length: Int = data.size - offset): Double {
        val sampleCount = length / 2
        if (sampleCount <= 0) return 0.0
        val step = maxOf(1, sampleCount / 160)
        var sumSq = 0.0
        var counted = 0
        var s = 0
        while (s < sampleCount) {
            val idx = offset + s * 2
            val lo = data[idx].toInt() and 0xFF
            val hi = data[idx + 1].toInt()
            val sample = (hi shl 8) or lo
            val norm = sample / 32768.0
            sumSq += norm * norm
            counted++
            s += step
        }
        return if (counted > 0) sqrt(sumSq / counted) else 0.0
    }

    /**
     * Converts little-endian PCM16 bytes into normalized floats in `[-1.0, 1.0]` writing into [out].
     * Returns the number of samples written.
     */
    fun decodeToFloats(
        data: ByteArray,
        out: FloatArray,
        offset: Int = 0,
        length: Int = data.size - offset,
    ): Int {
        val sampleCount = minOf(length / 2, out.size)
        for (i in 0 until sampleCount) {
            val idx = offset + i * 2
            val lo = data[idx].toInt() and 0xFF
            val hi = data[idx + 1].toInt()
            val sample = (hi shl 8) or lo
            out[i] = sample / 32768.0f
        }
        return sampleCount
    }

    fun encodeFromFloats(samples: FloatArray, count: Int = samples.size): ByteArray {
        val n = minOf(count, samples.size)
        val out = ByteArray(n * 2)
        for (i in 0 until n) {
            val clamped = samples[i].coerceIn(-1.0f, 1.0f)
            val s = (clamped * 32767.0f).toInt()
            out[i * 2] = (s and 0xFF).toByte()
            out[i * 2 + 1] = ((s ushr 8) and 0xFF).toByte()
        }
        return out
    }
}
