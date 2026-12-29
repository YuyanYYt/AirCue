package com.aircue.android.service

import android.accessibilityservice.AccessibilityService
import android.content.Context
import android.graphics.Bitmap
import android.graphics.PixelFormat
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.ImageReader
import android.media.projection.MediaProjection
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.util.DisplayMetrics
import android.view.Display
import android.view.WindowInsets
import android.view.WindowManager
import com.aircue.android.engine.CaptureResult
import com.aircue.android.engine.ScreenCaptureProvider
import com.aircue.android.safety.CoordinateMapper
import com.aircue.android.safety.IntRect
import com.aircue.android.safety.ReadBudget
import com.aircue.android.safety.ScreenGeometry
import com.aircue.android.safety.WindowSnapshot
import com.aircue.android.telemetry.CaptureSource
import com.aircue.android.telemetry.FrameDeltaGate
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.Executor
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlin.coroutines.resume

/** Pure Kotlin helper deriving true contentRect when capture dimensions diverge from full display. */
internal object ScreenContentRectHelper {
    private const val ASPECT_TOLERANCE = 0.025

    fun deriveContentRect(
        screenWidth: Int,
        screenHeight: Int,
        sourceWidth: Int,
        sourceHeight: Int,
        activeWindowBounds: IntRect? = null,
    ): IntRect? {
        if (screenWidth <= 0 || screenHeight <= 0) return null
        if (sourceWidth <= 0 || sourceHeight <= 0) return IntRect(0, 0, screenWidth, screenHeight)
        if (sourceWidth == screenWidth && sourceHeight == screenHeight) {
            return IntRect(0, 0, screenWidth, screenHeight)
        }
        val screenAspect = screenWidth.toDouble() / screenHeight.toDouble()
        val srcAspect = sourceWidth.toDouble() / sourceHeight.toDouble()
        if (kotlin.math.abs(srcAspect - screenAspect) / screenAspect <= ASPECT_TOLERANCE) {
            return IntRect(0, 0, screenWidth, screenHeight)
        }
        if (activeWindowBounds != null && !activeWindowBounds.isEmpty) {
            val clamped = IntRect(
                left = activeWindowBounds.left.coerceIn(0, screenWidth),
                top = activeWindowBounds.top.coerceIn(0, screenHeight),
                right = activeWindowBounds.right.coerceIn(0, screenWidth),
                bottom = activeWindowBounds.bottom.coerceIn(0, screenHeight),
            )
            if (!clamped.isEmpty) {
                val winAspect = clamped.width.toDouble() / clamped.height.toDouble()
                if (kotlin.math.abs(srcAspect - winAspect) / winAspect <= ASPECT_TOLERANCE + 0.01) {
                    return clamped
                }
            }
        }
        // Opposite orientation without a matching active window indicates a stale mid-rotation frame.
        val isOppositeOrientation = (screenWidth > screenHeight && sourceHeight > sourceWidth) ||
            (screenHeight > screenWidth && sourceWidth > sourceHeight)
        if (isOppositeOrientation) {
            return null
        }
        // Fallback: aspect-preserving centered letterbox/pillarbox rectangle inside full screen.
        return if (srcAspect > screenAspect) {
            val fittedH = (screenWidth / srcAspect).toInt().coerceIn(1, screenHeight)
            val top = (screenHeight - fittedH) / 2
            IntRect(0, top, screenWidth, top + fittedH)
        } else {
            val fittedW = (screenHeight * srcAspect).toInt().coerceIn(1, screenWidth)
            val left = (screenWidth - fittedW) / 2
            IntRect(left, 0, left + fittedW, screenHeight)
        }
    }
}

/** Pure Kotlin policy for projection scaling and static-screen frame reuse. */
internal object ProjectionFrameCachePolicy {
    const val MAX_STATIC_REUSE_AGE_NANOS = 5_000_000_000L
    const val UI_EVENT_SKEW_TOLERANCE_NANOS = 50_000_000L

    fun computeProjectionDimensions(
        screenWidth: Int,
        screenHeight: Int,
        maxEdge: Int,
    ): Pair<Int, Int> {
        val (w, h) = CoordinateMapper.scaledDimensions(
            sourceWidth = screenWidth,
            sourceHeight = screenHeight,
            maxEdge = maxEdge.coerceIn(320, 2048),
            alignment = 14,
        )
        val evenW = if (w % 2 == 0) w else (w - 1).coerceAtLeast(2)
        val evenH = if (h % 2 == 0) h else (h - 1).coerceAtLeast(2)
        return evenW to evenH
    }

    fun isSameAspectAsScreen(
        screenWidth: Int,
        screenHeight: Int,
        width: Int,
        height: Int,
        tolerance: Double = 0.025,
    ): Boolean {
        if (screenWidth <= 0 || screenHeight <= 0 || width <= 0 || height <= 0) return false
        val screenAspect = screenWidth.toDouble() / screenHeight.toDouble()
        val targetAspect = width.toDouble() / height.toDouble()
        return kotlin.math.abs(targetAspect - screenAspect) / screenAspect <= tolerance
    }

    fun canReuseCachedFrame(
        cachedGeneration: Long,
        requestedGeneration: Long,
        cachedGeometryEpoch: Long,
        currentGeometryEpoch: Long,
        isKeyguardLocked: Boolean,
        isWindowSecure: Boolean,
        cachedAtNanos: Long,
        nowNanos: Long,
        lastUiEventNanos: Long,
        overlayHidden: Boolean,
        requireOverlayHidden: Boolean,
        maxAgeNanos: Long = MAX_STATIC_REUSE_AGE_NANOS,
    ): Boolean {
        if (isKeyguardLocked || isWindowSecure) return false
        if (cachedGeneration != requestedGeneration) return false
        if (cachedGeometryEpoch != currentGeometryEpoch) return false
        if (requireOverlayHidden && !overlayHidden) return false
        if (nowNanos < cachedAtNanos || nowNanos - cachedAtNanos > maxAgeNanos) return false
        if (lastUiEventNanos > cachedAtNanos + UI_EVENT_SKEW_TOLERANCE_NANOS) return false
        return true
    }
}

/**
 * Dual-path ScreenCaptureProvider (RFC-v2 §4.6):
 * 1. High-frequency `MediaProjection` + `VirtualDisplay` + `ImageReader` (API 34+ strict ordering:
 *    `registerCallback()` MUST run before `createVirtualDisplay()`; single-use token; handles
 *    `onCapturedContentResize` & black-frame + window security detection for FLAG_SECURE).
 * 2. Low-friction fallback `AccessibilityService.takeScreenshot()` (API 30+, dedicated background
 *    Executor, >= 380ms throttle respecting AOSP ~333ms cap, HardwareBuffer copied & closed in finally).
 */
class ScreenCaptureManager(
    private val context: Context,
    private val overlayManager: OverlayManager,
    private val lifecycleGuard: SystemLifecycleGuard,
    private val frameDeltaGate: FrameDeltaGate,
    private val generationProvider: () -> Long,
    private val maxEdgeProvider: () -> Int = { 1280 },
) : ScreenCaptureProvider {

    private val captureThread = HandlerThread("AirCueScreenCapture").apply { start() }
    private val captureHandler = Handler(captureThread.looper)
    private val captureExecutor = Executor { command -> captureHandler.post(command) }

    private val lock = Any()
    private val readerLock = Any()
    private val frameCacheLock = Any()
    private val closed = AtomicBoolean(false)
    private var mediaProjection: MediaProjection? = null
    private var virtualDisplay: VirtualDisplay? = null
    private var imageReader: ImageReader? = null
    private var projectionWidth = 0
    private var projectionHeight = 0
    private var isSingleAppCapture = false
    private var lastCleanProjectionFrame: CachedProjectionFrame? = null
    private val nextFrameSignal = AtomicReference<CompletableDeferred<Unit>?>(null)
    @Volatile private var lastSecureProbeNanos = 0L

    private data class CachedProjectionFrame(
        val frame: BitmapPlatformFrame,
        val generation: Long,
        val geometryEpoch: Long,
        val cachedAtNanos: Long,
        val overlayHidden: Boolean,
    )

    private val lastSourceRef = AtomicReference("none")

    override val activeSource: String
        get() = lastSourceRef.get()

    override val isProjectionActive: Boolean
        get() = synchronized(lock) { mediaProjection != null && virtualDisplay != null }

    private val projectionCallback = object : MediaProjection.Callback() {
        override fun onStop() {
            val stoppedProj = synchronized(lock) {
                val p = mediaProjection
                releaseProjectionLocked()
                p
            }
            if (stoppedProj != null) {
                ServiceRuntimeBridge.clearActiveProjection(stoppedProj)
            }
        }

        override fun onCapturedContentResize(width: Int, height: Int) {
            if (width <= 0 || height <= 0) return
            val geom = currentScreenGeometry()
            val singleApp = geom != null && !ProjectionFrameCachePolicy.isSameAspectAsScreen(
                screenWidth = geom.screenWidth,
                screenHeight = geom.screenHeight,
                width = width,
                height = height,
            )
            val (targetW, targetH) = ProjectionFrameCachePolicy.computeProjectionDimensions(
                screenWidth = width,
                screenHeight = height,
                maxEdge = maxEdgeProvider(),
            )
            val resized = synchronized(lock) {
                val vd = virtualDisplay ?: return
                if (targetW == projectionWidth && targetH == projectionHeight) {
                    isSingleAppCapture = singleApp
                    return
                }
                if (!recreateImageReaderLocked(targetW, targetH, vd)) {
                    return
                }
                projectionWidth = targetW
                projectionHeight = targetH
                isSingleAppCapture = singleApp
                true
            }
            if (resized) {
                clearCachedProjectionFrame()
                lifecycleGuard.bumpGeometryEpoch()
            }
        }
    }

    fun attachProjection(projection: MediaProjection) {
        if (closed.get()) {
            runCatching { projection.stop() }
            return
        }
        val geom = currentScreenGeometry()
        if (geom == null) {
            runCatching { projection.stop() }
            return
        }
        val (targetW, targetH) = ProjectionFrameCachePolicy.computeProjectionDimensions(
            screenWidth = geom.screenWidth,
            screenHeight = geom.screenHeight,
            maxEdge = maxEdgeProvider(),
        )
        synchronized(lock) {
            releaseProjectionLocked()
            mediaProjection = projection
            projectionWidth = targetW
            projectionHeight = targetH
            isSingleAppCapture = false

            try {
                // Android 14+ HARD REQUIREMENT: registerCallback MUST run BEFORE createVirtualDisplay.
                projection.registerCallback(projectionCallback, captureHandler)

                val reader = ImageReader.newInstance(
                    projectionWidth,
                    projectionHeight,
                    PixelFormat.RGBA_8888,
                    2,
                ).apply {
                    setOnImageAvailableListener({ nextFrameSignal.getAndSet(null)?.complete(Unit) }, captureHandler)
                }
                synchronized(readerLock) {
                    imageReader = reader
                }

                val density = context.resources.displayMetrics.densityDpi
                virtualDisplay = projection.createVirtualDisplay(
                    "AirCueCapture",
                    projectionWidth,
                    projectionHeight,
                    density,
                    DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
                    reader.surface,
                    null,
                    captureHandler,
                )
                lastSourceRef.set(CaptureSource.MEDIA_PROJECTION.wireName)
            } catch (t: Throwable) {
                releaseProjectionLocked()
                ServiceRuntimeBridge.reportServiceError("屏幕共享初始化失败：${t.javaClass.simpleName}")
            }
        }
    }

    fun detachProjection() {
        synchronized(lock) {
            releaseProjectionLocked()
        }
    }

    /** Fallback resize for rotation on API <34 or OEMs where onCapturedContentResize does not fire. */
    fun resizeProjectionIfNeeded() {
        val geom = currentScreenGeometry() ?: return
        val (targetW, targetH) = ProjectionFrameCachePolicy.computeProjectionDimensions(
            screenWidth = geom.screenWidth,
            screenHeight = geom.screenHeight,
            maxEdge = maxEdgeProvider(),
        )
        val resized = synchronized(lock) {
            val vd = virtualDisplay ?: return
            if (isSingleAppCapture) return
            if (targetW == projectionWidth && targetH == projectionHeight) return
            if (!recreateImageReaderLocked(targetW, targetH, vd)) return
            projectionWidth = targetW
            projectionHeight = targetH
            true
        }
        if (resized) {
            clearCachedProjectionFrame()
        }
    }

    fun release() {
        if (!closed.compareAndSet(false, true)) return
        detachProjection()
        clearCachedProjectionFrame()
        captureThread.quitSafely()
    }

    override fun currentGeometry(): ScreenGeometry? = currentScreenGeometry()

    fun currentScreenGeometry(sourceW: Int? = null, sourceH: Int? = null): ScreenGeometry? {
        val dm = context.getSystemService(DisplayManager::class.java)
        val visualCtx = ServiceRuntimeBridge.getAccessibility() ?: context
        val wm = visualCtx.getSystemService(WindowManager::class.java)
            ?: context.getSystemService(WindowManager::class.java)
        val metricsPair = runCatching {
            val metrics = wm?.maximumWindowMetrics ?: return@runCatching null
            val b = metrics.bounds
            val ins = metrics.windowInsets.getInsetsIgnoringVisibility(
                WindowInsets.Type.statusBars() or WindowInsets.Type.navigationBars() or WindowInsets.Type.displayCutout(),
            )
            Pair(intArrayOf(b.width(), b.height()), intArrayOf(ins.left, ins.top, ins.right, ins.bottom))
        }.getOrNull()
        val realFallback = if (metricsPair == null) {
            runCatching {
                val display = dm?.getDisplay(Display.DEFAULT_DISPLAY) ?: return@runCatching null
                val realMetrics = DisplayMetrics()
                @Suppress("DEPRECATION")
                display.getRealMetrics(realMetrics)
                if (realMetrics.widthPixels > 0 && realMetrics.heightPixels > 0) {
                    realMetrics.widthPixels to realMetrics.heightPixels
                } else {
                    null
                }
            }.getOrNull()
        } else {
            null
        }
        val displayFallback = context.resources.displayMetrics
        val screenW = metricsPair?.first?.get(0) ?: realFallback?.first ?: displayFallback.widthPixels
        val screenH = metricsPair?.first?.get(1) ?: realFallback?.second ?: displayFallback.heightPixels
        if (screenW <= 0 || screenH <= 0) return null

        val insetLeft = metricsPair?.second?.get(0) ?: 0
        val insetTop = metricsPair?.second?.get(1) ?: 0
        val insetRight = metricsPair?.second?.get(2) ?: 0
        val insetBottom = metricsPair?.second?.get(3) ?: 0
        val rotation = runCatching { dm?.getDisplay(Display.DEFAULT_DISPLAY)?.rotation ?: 0 }.getOrDefault(0)
        val srcW = sourceW ?: screenW
        val srcH = sourceH ?: screenH
        val screenAspect = screenW.toDouble() / screenH.toDouble()
        val srcAspect = srcW.toDouble() / srcH.toDouble()
        val needsWindowBounds = (srcW != screenW || srcH != screenH) &&
            kotlin.math.abs(srcAspect - screenAspect) / screenAspect > 0.025
        val activeWinBounds = if (needsWindowBounds) {
            ServiceRuntimeBridge.getAccessibility()?.currentActiveWindowBounds()
        } else {
            null
        }
        val contentRect = ScreenContentRectHelper.deriveContentRect(
            screenWidth = screenW,
            screenHeight = screenH,
            sourceWidth = srcW,
            sourceHeight = srcH,
            activeWindowBounds = activeWinBounds,
        ) ?: return null
        val (capW, capH) = CoordinateMapper.scaledDimensions(
            srcW,
            srcH,
            maxEdge = maxEdgeProvider().coerceIn(320, 2048),
            alignment = 14,
        )

        return ScreenGeometry(
            captureWidth = capW,
            captureHeight = capH,
            sourceWidth = srcW,
            sourceHeight = srcH,
            screenWidth = screenW,
            screenHeight = screenH,
            contentRect = contentRect,
            rotation = rotation,
            geometryEpoch = lifecycleGuard.geometryEpoch,
            insetLeft = insetLeft,
            insetTop = insetTop,
            insetRight = insetRight,
            insetBottom = insetBottom,
        )
    }

    override suspend fun snapshotWindow(budget: ReadBudget): WindowSnapshot? {
        return ServiceRuntimeBridge.getAccessibility()?.snapshotWindow(budget)
    }

    override suspend fun captureFrame(expectedGeneration: Long?): CaptureResult {
        val startGen = expectedGeneration ?: generationProvider()
        if (lifecycleGuard.isKeyguardLocked) {
            return CaptureResult.SecureBlocked
        }
        val a11y = ServiceRuntimeBridge.getAccessibility()
        if (a11y?.isCurrentWindowLikelySecure() == true) {
            // Allow a bounded re-probe after cooldown so a stale secure flag can never permanently deadlock capture.
            val nowNs = SystemClock.elapsedRealtimeNanos()
            val canReprobe = nowNs - lastSecureProbeNanos >= 1_200_000_000L
            if (!canReprobe) {
                return CaptureResult.SecureBlocked
            }
            lastSecureProbeNanos = nowNs
        }

        // Prefer active MediaProjection high-frequency buffer when available.
        if (isProjectionActive) {
            val mpResult = captureFromMediaProjection(startGen)
            if (mpResult is CaptureResult.Success || mpResult is CaptureResult.SecureBlocked) {
                return mpResult
            }
        }

        // Fallback to AccessibilityService.takeScreenshot() (API 30+, >= 380ms throttle).
        return captureFromAccessibility(a11y, startGen)
    }

    /**
     * Non-blocking MediaProjection-only frame grab for background timeline sampling (N-C17-02):
     * never hides the pill (`withHiddenForCapture`), never waits 180ms for a new frame,
     * and never falls back to `AccessibilityService.takeScreenshot()`.
     */
    fun captureProjectionFrameOnly(expectedGeneration: Long?): CaptureResult {
        val startGen = expectedGeneration ?: generationProvider()
        if (lifecycleGuard.isKeyguardLocked) {
            return CaptureResult.SecureBlocked
        }
        val a11y = ServiceRuntimeBridge.getAccessibility()
        if (a11y?.isCurrentWindowLikelySecure() == true) {
            return CaptureResult.SecureBlocked
        }
        if (!isProjectionActive || synchronized(readerLock) { imageReader } == null) {
            return CaptureResult.Failed(-1, "projection_inactive")
        }
        val nowNs = SystemClock.elapsedRealtimeNanos()
        val freshFrame = acquireLatestFrameSafely(startGen, nowNs)
        val frame = if (freshFrame != null) {
            if (generationProvider() != startGen || lifecycleGuard.isKeyguardLocked) {
                freshFrame.close()
                clearCachedProjectionFrame()
                return CaptureResult.Failed(-2, "privacy_generation_stale")
            }
            if (a11y?.isCurrentWindowLikelySecure() == true && freshFrame.isEffectivelyUniformBlack()) {
                freshFrame.close()
                clearCachedProjectionFrame()
                return CaptureResult.SecureBlocked
            }
            // Keep a retained copy so background sampling never starves the next foreground capture.
            updateCachedProjectionFrame(
                frame = freshFrame,
                generation = startGen,
                overlayHidden = !overlayManager.hasVisibleOverlayContent(),
            )
            freshFrame
        } else {
            peekCachedProjectionFrame(
                requestedGen = startGen,
                nowNanos = nowNs,
                lastUiEventNanos = a11y?.lastUiEventNanos ?: 0L,
                isWindowSecure = a11y?.isCurrentWindowLikelySecure() == true,
                requireOverlayHidden = false,
            ) ?: return CaptureResult.Failed(-3, "no_frame_available")
        }
        frameDeltaGate.recordCaptureSuccess(CaptureSource.MEDIA_PROJECTION, nowNs)
        lastSourceRef.set(CaptureSource.MEDIA_PROJECTION.wireName)
        return CaptureResult.Success(frame)
    }

    private suspend fun captureFromMediaProjection(startGen: Long): CaptureResult {
        val nowNs = SystemClock.elapsedRealtimeNanos()
        if (synchronized(readerLock) { imageReader } == null) {
            return CaptureResult.Failed(-1, "no_image_reader")
        }
        val a11y = ServiceRuntimeBridge.getAccessibility()
        var fromFreshReader = false
        val frame = overlayManager.withHiddenForCapture(hideAnnotations = true, hidePillPixels = true) {
            // withHiddenForCapture already waited 2 frames if any annotation or pill pixels transitioned.
            val immediate = acquireLatestFrameSafely(startGen, SystemClock.elapsedRealtimeNanos().coerceAtLeast(nowNs))
            if (immediate != null) {
                fromFreshReader = true
                return@withHiddenForCapture immediate
            }
            // On a static screen with no pending ImageReader update, reuse a clean retained frame immediately.
            val cleanCached = peekCachedProjectionFrame(
                requestedGen = startGen,
                nowNanos = SystemClock.elapsedRealtimeNanos().coerceAtLeast(nowNs),
                lastUiEventNanos = a11y?.lastUiEventNanos ?: 0L,
                isWindowSecure = a11y?.isCurrentWindowLikelySecure() == true,
                requireOverlayHidden = true,
            )
            if (cleanCached != null) {
                return@withHiddenForCapture cleanCached
            }
            val signal = CompletableDeferred<Unit>()
            nextFrameSignal.getAndSet(signal)?.complete(Unit)
            withTimeoutOrNull(180L) { signal.await() }
            val waited = acquireLatestFrameSafely(startGen, SystemClock.elapsedRealtimeNanos().coerceAtLeast(nowNs))
            if (waited != null) {
                fromFreshReader = true
                return@withHiddenForCapture waited
            }
            peekCachedProjectionFrame(
                requestedGen = startGen,
                nowNanos = SystemClock.elapsedRealtimeNanos().coerceAtLeast(nowNs),
                lastUiEventNanos = a11y?.lastUiEventNanos ?: 0L,
                isWindowSecure = a11y?.isCurrentWindowLikelySecure() == true,
                requireOverlayHidden = false,
            )
        } ?: return CaptureResult.Failed(-3, "no_frame_available")

        // Guard against privacy generation flip mid-capture.
        if (generationProvider() != startGen || lifecycleGuard.isKeyguardLocked) {
            frame.close()
            clearCachedProjectionFrame()
            return CaptureResult.Failed(-2, "privacy_generation_stale")
        }

        // MediaProjection silently returns black frames on FLAG_SECURE windows instead of erroring.
        // Never clear the secure flag based solely on a non-black MediaProjection frame (ADV-He03);
        // only AccessibilityService.takeScreenshot() success conclusively proves FLAG_SECURE cleared.
        val liveA11y = ServiceRuntimeBridge.getAccessibility()
        if (liveA11y?.isCurrentWindowLikelySecure() == true && frame.isEffectivelyUniformBlack()) {
            frame.close()
            clearCachedProjectionFrame()
            return CaptureResult.SecureBlocked
        }

        if (fromFreshReader) {
            updateCachedProjectionFrame(frame = frame, generation = startGen, overlayHidden = true)
        }

        frameDeltaGate.recordCaptureSuccess(CaptureSource.MEDIA_PROJECTION, SystemClock.elapsedRealtimeNanos())
        lastSourceRef.set(CaptureSource.MEDIA_PROJECTION.wireName)
        return CaptureResult.Success(frame)
    }

    private fun updateCachedProjectionFrame(
        frame: BitmapPlatformFrame,
        generation: Long,
        overlayHidden: Boolean,
    ) {
        if (closed.get() || lifecycleGuard.isKeyguardLocked) return
        val curEpoch = lifecycleGuard.geometryEpoch
        if (generationProvider() != generation || frame.geometry.geometryEpoch != curEpoch) {
            clearCachedProjectionFrame()
            return
        }
        if (!frame.retain()) return
        val toClose = synchronized(frameCacheLock) {
            if (closed.get() || generationProvider() != generation || frame.geometry.geometryEpoch != curEpoch) {
                frame
            } else {
                val prev = lastCleanProjectionFrame?.frame
                lastCleanProjectionFrame = CachedProjectionFrame(
                    frame = frame,
                    generation = generation,
                    geometryEpoch = curEpoch,
                    cachedAtNanos = frame.captureNanos,
                    overlayHidden = overlayHidden,
                )
                prev
            }
        }
        toClose?.close()
    }

    private fun peekCachedProjectionFrame(
        requestedGen: Long,
        nowNanos: Long,
        lastUiEventNanos: Long,
        isWindowSecure: Boolean,
        requireOverlayHidden: Boolean,
    ): BitmapPlatformFrame? {
        val curEpoch = lifecycleGuard.geometryEpoch
        var staleToClose: BitmapPlatformFrame? = null
        val retained = synchronized(frameCacheLock) {
            val entry = lastCleanProjectionFrame ?: return@synchronized null
            val expiredOrInvalid = lifecycleGuard.isKeyguardLocked ||
                isWindowSecure ||
                entry.generation != requestedGen ||
                entry.geometryEpoch != curEpoch ||
                nowNanos < entry.cachedAtNanos ||
                nowNanos - entry.cachedAtNanos > ProjectionFrameCachePolicy.MAX_STATIC_REUSE_AGE_NANOS ||
                lastUiEventNanos > entry.cachedAtNanos + ProjectionFrameCachePolicy.UI_EVENT_SKEW_TOLERANCE_NANOS
            if (expiredOrInvalid) {
                lastCleanProjectionFrame = null
                staleToClose = entry.frame
                return@synchronized null
            }
            if (!ProjectionFrameCachePolicy.canReuseCachedFrame(
                    cachedGeneration = entry.generation,
                    requestedGeneration = requestedGen,
                    cachedGeometryEpoch = entry.geometryEpoch,
                    currentGeometryEpoch = curEpoch,
                    isKeyguardLocked = false,
                    isWindowSecure = false,
                    cachedAtNanos = entry.cachedAtNanos,
                    nowNanos = nowNanos,
                    lastUiEventNanos = lastUiEventNanos,
                    overlayHidden = entry.overlayHidden,
                    requireOverlayHidden = requireOverlayHidden,
                )
            ) {
                return@synchronized null
            }
            if (entry.frame.retain()) entry.frame else null
        }
        staleToClose?.close()
        return retained
    }

    private fun clearCachedProjectionFrame() {
        val old = synchronized(frameCacheLock) {
            val prev = lastCleanProjectionFrame?.frame
            lastCleanProjectionFrame = null
            prev
        }
        old?.close()
    }

    private fun acquireLatestFrameSafely(
        generation: Long,
        captureNanos: Long,
    ): BitmapPlatformFrame? {
        val bitmap = synchronized(readerLock) {
            val reader = imageReader ?: return@synchronized null
            acquireBitmapFromReader(reader)
        } ?: return null

        val geom = try {
            currentScreenGeometry(sourceW = bitmap.width, sourceH = bitmap.height)
        } catch (t: Throwable) {
            bitmap.recycle()
            throw t
        }
        if (geom == null) {
            bitmap.recycle()
            return null
        }
        return BitmapPlatformFrame(
            bitmap = bitmap,
            geometry = geom,
            captureNanos = captureNanos,
            generation = generation,
            source = CaptureSource.MEDIA_PROJECTION.wireName,
        )
    }

    private fun acquireBitmapFromReader(reader: ImageReader): Bitmap? {
        val image = try {
            reader.acquireLatestImage()
        } catch (_: IllegalStateException) {
            null
        } ?: return null

        var rawBitmap: Bitmap? = null
        var finalBitmap: Bitmap? = null
        return try {
            val plane = image.planes.getOrNull(0) ?: return null
            val buffer = plane.buffer
            val pixelStride = plane.pixelStride
            val rowStride = plane.rowStride
            val w = image.width
            val h = image.height
            if (w <= 0 || h <= 0 || pixelStride <= 0) return null

            val rowPaddingPx = (rowStride - pixelStride * w).coerceAtLeast(0) / pixelStride
            val fullW = w + rowPaddingPx
            rawBitmap = Bitmap.createBitmap(fullW, h, Bitmap.Config.ARGB_8888)
            buffer.rewind()
            rawBitmap.copyPixelsFromBuffer(buffer)

            finalBitmap = if (rowPaddingPx > 0) {
                val cropped = Bitmap.createBitmap(rawBitmap, 0, 0, w, h)
                rawBitmap.recycle()
                rawBitmap = null
                cropped
            } else {
                val same = rawBitmap
                rawBitmap = null
                same
            }
            val result = finalBitmap
            finalBitmap = null
            result
        } catch (_: OutOfMemoryError) {
            null
        } catch (_: RuntimeException) {
            null
        } finally {
            rawBitmap?.let { if (!it.isRecycled) it.recycle() }
            finalBitmap?.let { if (!it.isRecycled) it.recycle() }
            image.close()
        }
    }

    private suspend fun captureFromAccessibility(
        a11y: AirCueAccessibilityService?,
        startGen: Long,
    ): CaptureResult {
        if (a11y == null) {
            return CaptureResult.Failed(-10, "accessibility_not_connected")
        }
        val nowNs = SystemClock.elapsedRealtimeNanos()
        if (!frameDeltaGate.shouldCaptureNow(CaptureSource.A11Y_SCREENSHOT, nowNs)) {
            return CaptureResult.RateLimited
        }

        val result = overlayManager.withHiddenForCapture(hideAnnotations = true, hidePillPixels = true) {
            withTimeoutOrNull(1_500L) {
                suspendCancellableCoroutine<CaptureResult> { cont ->
                    val callback = object : AccessibilityService.TakeScreenshotCallback {
                        override fun onSuccess(screenshot: AccessibilityService.ScreenshotResult) {
                            val captureNanos = SystemClock.elapsedRealtimeNanos()
                            val hwBuffer = screenshot.hardwareBuffer
                            var hwBitmap: Bitmap? = null
                            var swBitmap: Bitmap? = null
                            try {
                                hwBitmap = Bitmap.wrapHardwareBuffer(hwBuffer, screenshot.colorSpace)
                                swBitmap = hwBitmap?.copy(Bitmap.Config.ARGB_8888, false)
                            } catch (_: Throwable) {
                                swBitmap?.recycle()
                                swBitmap = null
                            } finally {
                                hwBitmap?.let { if (!it.isRecycled) it.recycle() }
                                hwBuffer.close()
                            }

                            if (swBitmap == null) {
                                if (cont.isActive) cont.resume(CaptureResult.Failed(-11, "hardware_buffer_copy_failed"))
                                return
                            }
                            if (generationProvider() != startGen || lifecycleGuard.isKeyguardLocked) {
                                swBitmap.recycle()
                                if (cont.isActive) cont.resume(CaptureResult.Failed(-2, "privacy_generation_stale"))
                                return
                            }
                            val geom = currentScreenGeometry(sourceW = swBitmap.width, sourceH = swBitmap.height)
                            if (geom == null) {
                                swBitmap.recycle()
                                if (cont.isActive) cont.resume(CaptureResult.Failed(-12, "invalid_geometry"))
                                return
                            }
                            a11y.markSecureWindowDetected(false)
                            frameDeltaGate.recordCaptureSuccess(CaptureSource.A11Y_SCREENSHOT, captureNanos)
                            lastSourceRef.set(CaptureSource.A11Y_SCREENSHOT.wireName)
                            val frame = BitmapPlatformFrame(
                                bitmap = swBitmap,
                                geometry = geom,
                                captureNanos = captureNanos,
                                generation = startGen,
                                source = CaptureSource.A11Y_SCREENSHOT.wireName,
                            )
                            if (cont.isActive) {
                                cont.resume(CaptureResult.Success(frame))
                            } else {
                                frame.close()
                            }
                        }

                        override fun onFailure(errorCode: Int) {
                            val failNs = SystemClock.elapsedRealtimeNanos()
                            val mapped = when (errorCode) {
                                AccessibilityService.ERROR_TAKE_SCREENSHOT_SECURE_WINDOW -> {
                                    a11y.markSecureWindowDetected(true)
                                    CaptureResult.SecureBlocked
                                }
                                AccessibilityService.ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT -> {
                                    frameDeltaGate.recordRateLimited(failNs)
                                    CaptureResult.RateLimited
                                }
                                else -> CaptureResult.Failed(errorCode, "a11y_screenshot_error_$errorCode")
                            }
                            if (cont.isActive) cont.resume(mapped)
                        }
                    }
                    try {
                        a11y.requestDisplayScreenshot(captureExecutor, callback)
                    } catch (e: Exception) {
                        if (cont.isActive) cont.resume(CaptureResult.Failed(-13, e.javaClass.simpleName))
                    }
                }
            } ?: CaptureResult.Failed(-14, "a11y_screenshot_timeout")
        }
        return result
    }

    private fun recreateImageReaderLocked(width: Int, height: Int, vd: VirtualDisplay): Boolean {
        val newReader = try {
            ImageReader.newInstance(width, height, PixelFormat.RGBA_8888, 2).apply {
                setOnImageAvailableListener({ nextFrameSignal.getAndSet(null)?.complete(Unit) }, captureHandler)
            }
        } catch (t: Throwable) {
            ServiceRuntimeBridge.reportServiceError("屏幕共享缓冲区重建失败：${t.javaClass.simpleName}")
            return false
        }
        val oldReader: ImageReader?
        try {
            synchronized(readerLock) {
                vd.resize(width, height, context.resources.displayMetrics.densityDpi)
                vd.surface = newReader.surface
                oldReader = imageReader
                imageReader = newReader
            }
        } catch (t: Throwable) {
            runCatching { newReader.close() }
            ServiceRuntimeBridge.reportServiceError("屏幕共享尺寸切换失败：${t.javaClass.simpleName}")
            return false
        }
        runCatching { oldReader?.close() }
        return true
    }

    private fun releaseProjectionLocked() {
        nextFrameSignal.getAndSet(null)?.complete(Unit)
        runCatching { virtualDisplay?.release() }
        virtualDisplay = null
        isSingleAppCapture = false
        clearCachedProjectionFrame()
        val oldReader: ImageReader?
        synchronized(readerLock) {
            oldReader = imageReader
            imageReader = null
        }
        runCatching { oldReader?.close() }
        val p = mediaProjection
        mediaProjection = null
        if (p != null) {
            runCatching { p.unregisterCallback(projectionCallback) }
            runCatching { p.stop() }
        }
        if (lastSourceRef.get() == CaptureSource.MEDIA_PROJECTION.wireName) {
            lastSourceRef.set(if (ServiceRuntimeBridge.getAccessibility() != null) CaptureSource.A11Y_SCREENSHOT.wireName else "none")
        }
    }
}
