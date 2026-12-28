package com.aircue.android.service

import android.content.Intent
import android.media.projection.MediaProjection
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.withTimeoutOrNull
import java.lang.ref.WeakReference
import java.util.concurrent.atomic.AtomicReference

/**
 * Single-use Android 14+ MediaProjection authorization token.
 * Must be consumed exactly once via [ServiceRuntimeBridge.consumeProjectionGrant].
 */
class MediaProjectionGrant(
    val resultCode: Int,
    val data: Intent,
    val issuedAtNanos: Long,
)

/**
 * Process-local coordination bridge between Android services and the runtime graph.
 * Holds only WeakReference to AccessibilityService and never retains Activity instances.
 */
object ServiceRuntimeBridge {
    private val accessibilityRef = AtomicReference<WeakReference<AirCueAccessibilityService>?>(null)
    private val pendingProjectionGrant = AtomicReference<MediaProjectionGrant?>(null)
    private val activeProjection = AtomicReference<MediaProjection?>(null)

    private val _accessibilityConnected = MutableStateFlow(false)
    val accessibilityConnected: StateFlow<Boolean> = _accessibilityConnected.asStateFlow()

    private val _voiceServiceRunning = MutableStateFlow(false)
    val voiceServiceRunning: StateFlow<Boolean> = _voiceServiceRunning.asStateFlow()

    private val voiceStartSignal = AtomicReference<CompletableDeferred<Boolean>?>(null)

    private val _projectionActive = MutableStateFlow(false)
    val projectionActive: StateFlow<Boolean> = _projectionActive.asStateFlow()

    private val _lastServiceError = MutableStateFlow<String?>(null)
    val lastServiceError: StateFlow<String?> = _lastServiceError.asStateFlow()

    private val _emergencyStopEvents = MutableSharedFlow<Long>(extraBufferCapacity = 8)
    val emergencyStopEvents: SharedFlow<Long> = _emergencyStopEvents.asSharedFlow()

    @Volatile
    var onProjectionReady: ((MediaProjection) -> Unit)? = null

    @Volatile
    var onProjectionStopped: (() -> Unit)? = null

    @Volatile
    var onOverlayConfirmDecision: ((cardId: String, approved: Boolean) -> Unit)? = null

    @Volatile
    var onSteeringTextSubmitted: ((text: String) -> Unit)? = null

    @Volatile
    var onStopRequested: (() -> Unit)? = null

    @Volatile
    var onNotificationEmergencyStop: (() -> Unit)? = null

    @Volatile
    var onNotificationStopVoice: (() -> Unit)? = null

    @Volatile
    var onVoiceServiceDestroyed: (() -> Unit)? = null

    @Volatile
    var onOverlayCloseRequested: (() -> Unit)? = null

    @Volatile
    var onToggleMuteRequested: (() -> Unit)? = null

    fun attachAccessibility(service: AirCueAccessibilityService) {
        accessibilityRef.set(WeakReference(service))
        _accessibilityConnected.value = true
    }

    fun detachAccessibility(service: AirCueAccessibilityService) {
        val current = accessibilityRef.get()?.get()
        if (current === service) {
            accessibilityRef.set(null)
            _accessibilityConnected.value = false
        }
    }

    fun getAccessibility(): AirCueAccessibilityService? = accessibilityRef.get()?.get()

    fun prepareVoiceServiceStart(): CompletableDeferred<Boolean> {
        val next = CompletableDeferred<Boolean>()
        if (_voiceServiceRunning.value) {
            next.complete(true)
            return next
        }
        voiceStartSignal.getAndSet(next)?.complete(false)
        return next
    }

    suspend fun awaitVoiceServiceReady(signal: CompletableDeferred<Boolean>, timeoutMs: Long = 1500L): Boolean {
        if (_voiceServiceRunning.value) {
            signal.complete(true)
            return true
        }
        return withTimeoutOrNull(timeoutMs) { signal.await() } == true
    }

    fun setVoiceServiceRunning(running: Boolean) {
        _voiceServiceRunning.value = running
        voiceStartSignal.getAndSet(null)?.complete(running)
    }

    fun stageProjectionGrant(grant: MediaProjectionGrant) {
        pendingProjectionGrant.set(grant)
        _lastServiceError.value = null
    }

    fun consumeProjectionGrant(): MediaProjectionGrant? = pendingProjectionGrant.getAndSet(null)

    fun clearPendingProjectionGrant() {
        pendingProjectionGrant.set(null)
    }

    fun setActiveProjection(projection: MediaProjection?) {
        activeProjection.set(projection)
        _projectionActive.value = projection != null
        if (projection != null) {
            onProjectionReady?.invoke(projection)
        }
    }

    fun clearActiveProjection(target: MediaProjection? = null) {
        val transitioned = synchronized(this) {
            val prev = activeProjection.get()
            if (target == null || prev === target) {
                activeProjection.set(null)
                _projectionActive.value = false
                pendingProjectionGrant.set(null)
                prev != null
            } else {
                false
            }
        }
        // Only notify on a real non-null -> null transition to prevent duplicate/recursive stops (A16).
        if (transitioned) {
            onProjectionStopped?.invoke()
        }
    }

    fun reportServiceError(message: String?) {
        _lastServiceError.value = message
    }

    fun emitEmergencyStop(timestampNanos: Long) {
        _emergencyStopEvents.tryEmit(timestampNanos)
        onStopRequested?.invoke()
    }
}
