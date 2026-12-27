package com.aircue.android.model

import okhttp3.OkHttpClient
import java.util.concurrent.TimeUnit

/**
 * Shared singleton OkHttpClient factory for all HTTP/SSE/WebSocket traffic in `model/`.
 * Enforces:
 * - Zero redirects (prevents cross-origin Authorization header leak)
 * - Strict connect/read/write timeouts
 * - Native WebSocket ping/pong keepalive (20s)
 * - Single connection pool & dispatcher across clients (no thread/socket leaks)
 */
object AirCueHttpClient {
    const val DEFAULT_CONNECT_TIMEOUT_SEC = 15L
    const val DEFAULT_READ_TIMEOUT_SEC = 60L
    const val DEFAULT_WRITE_TIMEOUT_SEC = 30L
    const val DEFAULT_PING_INTERVAL_SEC = 20L

    val shared: OkHttpClient by lazy {
        OkHttpClient.Builder()
            .followRedirects(false)
            .followSslRedirects(false)
            .retryOnConnectionFailure(false)
            .connectTimeout(DEFAULT_CONNECT_TIMEOUT_SEC, TimeUnit.SECONDS)
            .readTimeout(DEFAULT_READ_TIMEOUT_SEC, TimeUnit.SECONDS)
            .writeTimeout(DEFAULT_WRITE_TIMEOUT_SEC, TimeUnit.SECONDS)
            .pingInterval(DEFAULT_PING_INTERVAL_SEC, TimeUnit.SECONDS)
            .build()
    }

    /**
     * Derives a lightweight client sharing the same connection pool and dispatcher thread pool,
     * overriding only per-operation timeouts.
     */
    fun withTimeouts(
        base: OkHttpClient = shared,
        connectTimeoutSec: Long = DEFAULT_CONNECT_TIMEOUT_SEC,
        readTimeoutSec: Long = DEFAULT_READ_TIMEOUT_SEC,
        writeTimeoutSec: Long = DEFAULT_WRITE_TIMEOUT_SEC,
        callTimeoutSec: Long = 0L,
        pingIntervalSec: Long = DEFAULT_PING_INTERVAL_SEC
    ): OkHttpClient {
        return base.newBuilder()
            .followRedirects(false)
            .followSslRedirects(false)
            .connectTimeout(connectTimeoutSec, TimeUnit.SECONDS)
            .readTimeout(readTimeoutSec, TimeUnit.SECONDS)
            .writeTimeout(writeTimeoutSec, TimeUnit.SECONDS)
            .callTimeout(callTimeoutSec, TimeUnit.SECONDS)
            .pingInterval(pingIntervalSec, TimeUnit.SECONDS)
            .build()
    }
}
