package com.aircue.android.telemetry

/**
 * Monotonic nanosecond clock abstraction so core telemetry logic remains 100% JVM-testable
 * without depending on `android.os.SystemClock`.
 *
 * On Android, inject `{ SystemClock.elapsedRealtimeNanos() }`.
 */
fun interface NanoClock {
    fun nowNanos(): Long

    companion object {
        val SYSTEM: NanoClock = NanoClock { System.nanoTime() }
    }
}

/**
 * Wall-clock millisecond abstraction used only for human-readable log timestamps and UI display.
 * Never used for elapsed duration math.
 */
fun interface WallClock {
    fun nowMillis(): Long

    companion object {
        val SYSTEM: WallClock = WallClock { System.currentTimeMillis() }
    }
}
