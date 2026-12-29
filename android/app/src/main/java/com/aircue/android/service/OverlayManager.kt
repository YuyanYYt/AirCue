package com.aircue.android.service

import android.animation.ValueAnimator
import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PixelFormat
import android.graphics.RectF
import android.graphics.drawable.GradientDrawable
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.text.TextUtils
import android.util.TypedValue
import android.view.Choreographer
import android.view.Gravity
import android.view.View
import android.view.WindowInsets
import android.view.WindowManager
import android.view.animation.DecelerateInterpolator
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import com.aircue.android.engine.PrivacyLevel
import com.aircue.android.engine.SafetyConfirmCardUi
import com.aircue.android.engine.SessionPhase
import com.aircue.android.engine.SteeringPillState
import com.aircue.android.safety.CoordinateMapper
import com.aircue.android.safety.ScreenGeometry
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.coroutines.resume
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.sin

/** Annotation primitive drawn on the click-through overlay canvas in PHYSICAL screen pixels. */
data class OverlayAnnotationItem(
    val leftPx: Int,
    val topPx: Int,
    val rightPx: Int,
    val bottomPx: Int,
    val shape: String = "box", // "box" | "circle" | "arrow" | "line" | "label" | "cross"
    val label: String = "",
    val colorHex: String? = null,
)

/**
 * Pure Kotlin geometry helper for floating-pill hit-test avoidance and opposite-side relocation.
 * Extracted so collision and placement decisions are thoroughly testable on plain JVM.
 */
internal object PillGeometryHelper {
    data class PixelRect(val left: Int, val top: Int, val right: Int, val bottom: Int) {
        val width: Int get() = (right - left).coerceAtLeast(0)
        val height: Int get() = (bottom - top).coerceAtLeast(0)

        fun containsInclusive(x: Int, y: Int): Boolean =
            x in left..right && y in top..bottom
    }

    data class PillPlacement(val alignRight: Boolean, val x: Int, val y: Int)

    fun expandRect(rect: PixelRect, marginPx: Int): PixelRect {
        val m = marginPx.coerceAtLeast(0)
        return PixelRect(
            left = rect.left - m,
            top = rect.top - m,
            right = rect.right + m,
            bottom = rect.bottom + m,
        )
    }

    fun pathOverlapsRect(points: List<Pair<Int, Int>>, rect: PixelRect): Boolean {
        if (points.isEmpty()) return false
        if (points.size == 1) {
            val (x, y) = points[0]
            return rect.containsInclusive(x, y)
        }
        for (i in 0 until points.lastIndex) {
            val (x0, y0) = points[i]
            val (x1, y1) = points[i + 1]
            if (segmentIntersectsRect(x0.toDouble(), y0.toDouble(), x1.toDouble(), y1.toDouble(), rect)) {
                return true
            }
        }
        return false
    }

    /** Liang-Barsky segment-AABB intersection (inclusive boundary). */
    fun segmentIntersectsRect(
        x0: Double,
        y0: Double,
        x1: Double,
        y1: Double,
        rect: PixelRect,
    ): Boolean {
        val dx = x1 - x0
        val dy = y1 - y0
        var tMin = 0.0
        var tMax = 1.0

        val checks = arrayOf(
            -dx to (x0 - rect.left),
            dx to (rect.right - x0),
            -dy to (y0 - rect.top),
            dy to (rect.bottom - y0),
        )
        for ((p, q) in checks) {
            if (p == 0.0) {
                if (q < 0.0) return false
            } else {
                val t = q / p
                if (p < 0.0) {
                    if (t > tMax) return false
                    if (t > tMin) tMin = t
                } else {
                    if (t < tMin) return false
                    if (t < tMax) tMax = t
                }
            }
        }
        return tMin <= tMax
    }

    /**
     * Picks an alternate pill placement when a gesture path overlaps the current pill rectangle:
     * 1. Horizontal opposite side at the same Y (`TOP|RIGHT ↔ TOP|LEFT`, physical coords — RTL-safe).
     * 2. Same side shifted downward away from top gestures (or back upward if currently low).
     * 3. Opposite side shifted vertically.
     * Prefers zero overlap with the full path; for long gestures, falls back to any candidate that
     * does not cover the gesture's `ACTION_DOWN` start point so the stop button stays touchable.
     */
    fun chooseRelocatedPlacement(
        pillWidth: Int,
        pillHeight: Int,
        currentY: Int,
        currentAlignRight: Boolean,
        screenWidth: Int,
        screenHeight: Int,
        marginPx: Int,
        edgeMarginX: Int,
        minTopY: Int,
        bottomMarginY: Int,
        targetPoints: List<Pair<Int, Int>>,
        allowStartOnlyFallback: Boolean,
        edgeMarginLeftPx: Int = edgeMarginX,
        edgeMarginRightPx: Int = edgeMarginX,
    ): PillPlacement? {
        if (pillWidth <= 0 || pillHeight <= 0 || screenWidth <= 0 || screenHeight <= 0) return null
        val maxTop = (screenHeight - pillHeight - bottomMarginY).coerceAtLeast(minTopY)
        val clampedCurY = currentY.coerceIn(minTopY, maxTop)
        val altY = if (clampedCurY <= (minTopY + maxTop) / 2) maxTop else minTopY
        fun offsetFor(alignRight: Boolean): Int = if (alignRight) edgeMarginRightPx else edgeMarginLeftPx
        val candidates = listOf(
            PillPlacement(alignRight = !currentAlignRight, x = offsetFor(!currentAlignRight), y = clampedCurY),
            PillPlacement(alignRight = currentAlignRight, x = offsetFor(currentAlignRight), y = altY),
            PillPlacement(alignRight = !currentAlignRight, x = offsetFor(!currentAlignRight), y = altY),
        )
        fun rectFor(p: PillPlacement): PixelRect {
            val left = if (p.alignRight) {
                (screenWidth - p.x - pillWidth).coerceAtLeast(0)
            } else {
                p.x.coerceAtLeast(0)
            }
            return PixelRect(left, p.y, left + pillWidth, p.y + pillHeight)
        }
        val clear = candidates.firstOrNull { p ->
            !pathOverlapsRect(targetPoints, expandRect(rectFor(p), marginPx))
        }
        if (clear != null) return clear
        if (allowStartOnlyFallback && targetPoints.isNotEmpty()) {
            val startOnly = listOf(targetPoints.first())
            return candidates.firstOrNull { p ->
                !pathOverlapsRect(startOnly, expandRect(rectFor(p), marginPx))
            }
        }
        return null
    }
}

/**
 * Pure Kotlin layout/state helper for the floating pill:
 * - Physical `LEFT`/`RIGHT` gravity (immune to RTL reversal).
 * - Safe inset bounds respecting status bar, navigation bar, and display cutout.
 * - Task-active button state (`LISTENING` stays compact `收起`, active tasks turn red `终止`).
 * - Relocation suppression while the user is actively dragging the pill.
 */
internal object PillLayoutHelper {
    const val GRAVITY_TOP = 48
    const val GRAVITY_LEFT = 3
    const val GRAVITY_RIGHT = 5

    data class SafeInsets(val left: Int, val top: Int, val right: Int, val bottom: Int)

    data class SafePillBounds(
        val screenWidth: Int,
        val screenHeight: Int,
        val minLeft: Int,
        val maxRight: Int,
        val minTop: Int,
        val maxBottom: Int,
        val leftOffsetMin: Int,
        val rightOffsetMin: Int,
    )

    fun gravityForSide(alignRight: Boolean): Int =
        GRAVITY_TOP or (if (alignRight) GRAVITY_RIGHT else GRAVITY_LEFT)

    fun shouldSkipRelocation(isUserDragging: Boolean): Boolean = isUserDragging

    /**
     * Suppresses the floating pill on top of the AirCue host app while idle/listening with no
     * pending confirmation card, preventing translucent ghosting over MainActivity's top bar.
     */
    fun shouldShowPill(
        stateVisible: Boolean,
        hostAppForeground: Boolean,
        phase: SessionPhase,
        hasPendingConfirm: Boolean,
    ): Boolean {
        if (!stateVisible) return false
        if (hasPendingConfirm) return true
        if (hostAppForeground && !isPillTaskActive(phase, false)) {
            return false
        }
        return true
    }

    fun shouldClampOnLayoutChange(
        isUserDragging: Boolean,
        left: Int,
        top: Int,
        right: Int,
        bottom: Int,
        oldLeft: Int,
        oldTop: Int,
        oldRight: Int,
        oldBottom: Int,
    ): Boolean = !isUserDragging && ((right - left) != (oldRight - oldLeft) || (bottom - top) != (oldBottom - oldTop))

    fun isPillTaskActive(phase: SessionPhase, hasPendingConfirm: Boolean): Boolean =
        hasPendingConfirm || phase in setOf(
            SessionPhase.THINKING,
            SessionPhase.EXECUTING,
            SessionPhase.REFLECTING,
        )

    fun resolveSafePillBounds(
        screenWidth: Int,
        screenHeight: Int,
        insets: SafeInsets,
        extraEdgeMarginX: Int,
        extraTopMarginY: Int,
        extraBottomMarginY: Int,
    ): SafePillBounds {
        val leftOff = insets.left.coerceAtLeast(0) + extraEdgeMarginX.coerceAtLeast(0)
        val rightOff = insets.right.coerceAtLeast(0) + extraEdgeMarginX.coerceAtLeast(0)
        val minTop = insets.top.coerceAtLeast(0) + extraTopMarginY.coerceAtLeast(0)
        val maxRight = (screenWidth - rightOff).coerceAtLeast(leftOff)
        val maxBottom = (screenHeight - insets.bottom.coerceAtLeast(0) - extraBottomMarginY.coerceAtLeast(0))
            .coerceAtLeast(minTop)
        return SafePillBounds(
            screenWidth = screenWidth,
            screenHeight = screenHeight,
            minLeft = leftOff,
            maxRight = maxRight,
            minTop = minTop,
            maxBottom = maxBottom,
            leftOffsetMin = leftOff,
            rightOffsetMin = rightOff,
        )
    }

    fun clampPillCoords(
        x: Int,
        y: Int,
        pillWidth: Int,
        pillHeight: Int,
        alignRight: Boolean,
        safe: SafePillBounds,
    ): Pair<Int, Int> {
        val w = pillWidth.coerceAtLeast(0)
        val h = pillHeight.coerceAtLeast(0)
        val minX = if (alignRight) safe.rightOffsetMin else safe.leftOffsetMin
        val maxX = if (alignRight) {
            (safe.screenWidth - safe.minLeft - w).coerceAtLeast(minX)
        } else {
            (safe.maxRight - w).coerceAtLeast(minX)
        }
        val maxY = (safe.maxBottom - h).coerceAtLeast(safe.minTop)
        return x.coerceIn(minX, maxX) to y.coerceIn(safe.minTop, maxY)
    }
}

/**
 * Native View+Canvas overlay manager:
 * - Click-through annotation / virtual pointer / red-cross calibration layer uses `TYPE_ACCESSIBILITY_OVERLAY`
 *   (zero `SYSTEM_ALERT_WINDOW` required, zero Compose Recomposer overhead).
 * - Floating `SteeringPill` uses `TYPE_APPLICATION_OVERLAY` when granted (for Android 15 background FGS
 *   visible-window exemption), otherwise falls back to `TYPE_ACCESSIBILITY_OVERLAY`.
 * - Dynamically drops `FLAG_NOT_FOCUSABLE` only while the user types mid-task steering text so the IME opens.
 * - Reference-counted [withHiddenForCapture] hides ONLY the annotation/pointer layer (and sets pill alpha=0
 *   while keeping View.VISIBLE) and waits 2 Choreographer frames so SurfaceFlinger drops pixels cleanly.
 */
class OverlayManager(
    private val appContext: Context,
) {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val hideLock = Any()
    private var hiddenRefCount = 0
    private var hideReadyGate: CompletableDeferred<Unit>? = null

    private var annotationWindowManager: WindowManager? = null
    private var annotationView: AnnotationCanvasView? = null
    @Volatile private var annotationAttached = false

    private var pillWindowManager: WindowManager? = null
    private var pillParams: WindowManager.LayoutParams? = null
    private var pillRoot: LinearLayout? = null
    @Volatile private var pillAttached = false
    @Volatile private var pillUserDragging = false
    @Volatile private var hostAppForeground = false
    private var pillUsingFallback = false
    private var touchThroughRefCount = 0

    // Pill child references
    private var pillStatusDot: View? = null
    private var pillTitleView: TextView? = null
    private var pillStopBtn: Button? = null
    private var pillConfirmRow: LinearLayout? = null
    private var pillConfirmTitle: TextView? = null
    private var pillConfirmDetail: TextView? = null
    private var pillAllowBtn: Button? = null
    private var pillDenyBtn: Button? = null
    @Volatile private var activeConfirmId: String? = null
    @Volatile private var lastRenderedPill: SteeringPillState = SteeringPillState()

    val isUsingFallbackOverlay: Boolean
        get() = pillUsingFallback

    val activeAnnotationCount: Int
        get() = annotationView?.annotationCount ?: 0

    fun hasVisibleOverlayContent(): Boolean =
        (annotationAttached && (annotationView?.hasDrawableContent() == true)) ||
            (pillAttached && pillRoot?.visibility == View.VISIBLE)

    fun showAnnotations(items: List<OverlayAnnotationItem>, geometry: ScreenGeometry) {
        runOnMain {
            val view = ensureAnnotationLayer() ?: return@runOnMain
            view.setAnnotations(items, geometry)
        }
    }

    /** Suspends until annotation layer attach & draw succeed (or returns `false` on error / 500ms timeout, A17). */
    suspend fun showAnnotationsChecked(
        items: List<OverlayAnnotationItem>,
        geometry: ScreenGeometry,
        timeoutMs: Long = 500L,
    ): Boolean {
        val done = CompletableDeferred<Boolean>()
        runOnMain {
            try {
                val view = ensureAnnotationLayer()
                if (view == null) {
                    done.complete(false)
                    return@runOnMain
                }
                view.setAnnotations(items, geometry)
                done.complete(true)
            } catch (_: Throwable) {
                done.complete(false)
            }
        }
        return withTimeoutOrNull(timeoutMs) { done.await() } == true
    }

    fun clearAnnotations() {
        runOnMain {
            annotationView?.clearAnnotations()
        }
    }

    fun glidePointer(fromX: Int, fromY: Int, toX: Int, toY: Int, durationMs: Long = 160L) {
        runOnMain {
            val view = ensureAnnotationLayer() ?: return@runOnMain
            view.glidePointer(fromX.toFloat(), fromY.toFloat(), toX.toFloat(), toY.toFloat(), durationMs.coerceIn(40L, 800L))
        }
    }

    fun pulseClick(x: Int, y: Int) {
        runOnMain {
            val view = ensureAnnotationLayer() ?: return@runOnMain
            view.pulseClick(x.toFloat(), y.toFloat())
        }
    }

    fun showRedCross(x: Int, y: Int) {
        runOnMain {
            val view = ensureAnnotationLayer() ?: return@runOnMain
            view.showRedCross(x.toFloat(), y.toFloat())
        }
    }

    fun hidePointer() {
        runOnMain {
            annotationView?.hidePointer()
        }
    }

    fun setHostAppForeground(inHostApp: Boolean) {
        hostAppForeground = inHostApp
        runOnMain {
            val latest = lastRenderedPill
            if (!PillLayoutHelper.shouldShowPill(latest.visible, hostAppForeground, latest.phase, latest.pendingConfirm != null)) {
                detachPill()
                return@runOnMain
            }
            val root = ensurePillLayer() ?: return@runOnMain
            bindPillState(root, latest)
        }
    }

    fun updateSteeringPill(state: SteeringPillState) {
        // Always render the latest published snapshot inside runOnMain so an older background
        // mainHandler.post can never overwrite a newer synchronous main-thread update (e.g. EMERGENCY_STOP).
        lastRenderedPill = state
        runOnMain {
            val latest = lastRenderedPill
            if (!PillLayoutHelper.shouldShowPill(latest.visible, hostAppForeground, latest.phase, latest.pendingConfirm != null)) {
                detachPill()
                return@runOnMain
            }
            val root = ensurePillLayer() ?: return@runOnMain
            bindPillState(root, latest)
        }
    }

    fun setPillTextInputActive(active: Boolean) {
        // Inline steering input was removed to keep the floating pill ultra-compact;
        // steering text is submitted from the main AirCue console.
    }

    /**
     * Reference-counted overlay suppression for full-display captures.
     * Avoids setting `TYPE_APPLICATION_OVERLAY` to `INVISIBLE` (preserves Android 15 FGS visibility
     * check) by transiently dropping alpha to 0 while hiding the annotation/pointer layer.
     */
    suspend fun <T> withHiddenForCapture(
        hideAnnotations: Boolean = true,
        hidePillPixels: Boolean = true,
        block: suspend () -> T,
    ): T {
        val hasVisibleContent = (hideAnnotations && annotationAttached && (annotationView?.hasDrawableContent() == true)) ||
            (hidePillPixels && pillAttached && pillRoot?.visibility == View.VISIBLE)
        if (!hasVisibleContent) {
            return block()
        }
        val gateToAwait: CompletableDeferred<Unit>
        val isLeader: Boolean
        synchronized(hideLock) {
            hiddenRefCount += 1
            if (hiddenRefCount == 1) {
                val created = CompletableDeferred<Unit>()
                hideReadyGate = created
                gateToAwait = created
                isLeader = true
            } else {
                gateToAwait = hideReadyGate ?: CompletableDeferred<Unit>().also { it.complete(Unit) }
                isLeader = false
            }
        }
        return try {
            if (isLeader) {
                withContext(Dispatchers.Main.immediate) {
                    if (hideAnnotations) annotationView?.visibility = View.INVISIBLE
                    if (hidePillPixels) pillRoot?.alpha = 0f
                }
                try {
                    awaitTwoFrames()
                } finally {
                    gateToAwait.complete(Unit)
                }
            } else {
                gateToAwait.await()
            }
            block()
        } finally {
            val shouldRestore = synchronized(hideLock) {
                hiddenRefCount -= 1
                if (hiddenRefCount <= 0) {
                    hiddenRefCount = 0
                    hideReadyGate = null
                    true
                } else {
                    false
                }
            }
            if (shouldRestore) {
                runOnMain {
                    annotationView?.visibility = View.VISIBLE
                    pillRoot?.alpha = 1f
                }
            }
        }
    }

    /**
     * Keeps the floating `SteeringPill` Emergency Stop button clickable whenever possible:
     * - When [targetPoints] do NOT overlap the pill rectangle (+8dp margin): zero `FLAG_NOT_TOUCHABLE`
     *   and zero `awaitTwoFrames()` latency.
     * - When overlapping a long gesture (>250ms) or avoidable short tap: relocates the pill to the
     *   opposite side / alternate vertical band (keeping it clickable without interrupting after).
     * - Only sets transient `FLAG_NOT_TOUCHABLE` when relocation cannot avoid the touch target
     *   (or when called with no [targetPoints] by legacy callers).
     */
    suspend fun <T> withPillTouchThrough(
        targetPoints: List<Pair<Int, Int>> = emptyList(),
        isLongGesture: Boolean = false,
        block: suspend () -> T,
    ): T {
        val action = withContext(Dispatchers.Main.immediate) {
            val wm = pillWindowManager ?: return@withContext PillTouchAction.NO_OP
            val root = pillRoot ?: return@withContext PillTouchAction.NO_OP
            val params = pillParams ?: return@withContext PillTouchAction.NO_OP
            if (!pillAttached || activeConfirmId != null) return@withContext PillTouchAction.NO_OP
            if (PillLayoutHelper.shouldSkipRelocation(pillUserDragging)) {
                return@withContext PillTouchAction.NO_OP
            }

            if (targetPoints.isNotEmpty()) {
                val pillRect = resolvePillRectOnScreen(root, params, wm)
                if (pillRect != null) {
                    val marginPx = dp(root.context, 8)
                    val expanded = PillGeometryHelper.expandRect(pillRect, marginPx)
                    if (!PillGeometryHelper.pathOverlapsRect(targetPoints, expanded)) {
                        return@withContext PillTouchAction.NO_OP
                    }
                    val safe = resolveSafePillBounds(root.context, wm)
                    val placement = PillGeometryHelper.chooseRelocatedPlacement(
                        pillWidth = pillRect.width,
                        pillHeight = pillRect.height,
                        currentY = pillRect.top,
                        currentAlignRight = isRightAligned(params),
                        screenWidth = safe.screenWidth,
                        screenHeight = safe.screenHeight,
                        marginPx = marginPx,
                        edgeMarginX = dp(root.context, 10),
                        minTopY = safe.minTop,
                        bottomMarginY = (safe.screenHeight - safe.maxBottom).coerceAtLeast(0),
                        targetPoints = targetPoints,
                        allowStartOnlyFallback = isLongGesture,
                        edgeMarginLeftPx = safe.leftOffsetMin,
                        edgeMarginRightPx = safe.rightOffsetMin,
                    )
                    if (placement != null) {
                        params.gravity = PillLayoutHelper.gravityForSide(placement.alignRight)
                        params.x = placement.x
                        params.y = placement.y
                        runCatching { wm.updateViewLayout(root, params) }
                        return@withContext PillTouchAction.RELOCATED
                    }
                }
            }

            touchThroughRefCount += 1
            if (touchThroughRefCount == 1 &&
                (params.flags and WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE) == 0
            ) {
                params.flags = params.flags or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
                runCatching { wm.updateViewLayout(root, params) }
            }
            PillTouchAction.TOUCH_THROUGH(root)
        }
        return when (action) {
            PillTouchAction.NO_OP -> block()
            PillTouchAction.RELOCATED -> {
                awaitTwoFrames()
                block()
            }
            is PillTouchAction.TOUCH_THROUGH -> try {
                awaitTwoFrames()
                block()
            } finally {
                withContext(NonCancellable + Dispatchers.Main.immediate) {
                    if (pillRoot === action.root) {
                        touchThroughRefCount = (touchThroughRefCount - 1).coerceAtLeast(0)
                        if (touchThroughRefCount == 0 && pillAttached) {
                            val wm = pillWindowManager
                            val params = pillParams
                            if (wm != null && params != null &&
                                (params.flags and WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE) != 0
                            ) {
                                params.flags = params.flags and WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE.inv()
                                runCatching { wm.updateViewLayout(action.root, params) }
                            }
                        }
                    }
                }
            }
        }
    }

    private sealed interface PillTouchAction {
        data object NO_OP : PillTouchAction
        data object RELOCATED : PillTouchAction
        data class TOUCH_THROUGH(val root: View) : PillTouchAction
    }

    private fun isRightAligned(params: WindowManager.LayoutParams): Boolean =
        (params.gravity and Gravity.HORIZONTAL_GRAVITY_MASK) == Gravity.RIGHT

    private fun resolveSafePillBounds(context: Context, wm: WindowManager): PillLayoutHelper.SafePillBounds {
        val metrics = runCatching { wm.maximumWindowMetrics }.getOrNull()
        val bounds = metrics?.bounds
        val screenW = bounds?.width() ?: context.resources.displayMetrics.widthPixels
        val screenH = bounds?.height() ?: context.resources.displayMetrics.heightPixels
        val sysInsets = runCatching {
            metrics?.windowInsets?.getInsetsIgnoringVisibility(
                WindowInsets.Type.statusBars() or
                    WindowInsets.Type.navigationBars() or
                    WindowInsets.Type.displayCutout(),
            )
        }.getOrNull()
        return PillLayoutHelper.resolveSafePillBounds(
            screenWidth = screenW,
            screenHeight = screenH,
            insets = PillLayoutHelper.SafeInsets(
                left = sysInsets?.left ?: 0,
                top = sysInsets?.top ?: 0,
                right = sysInsets?.right ?: 0,
                bottom = sysInsets?.bottom ?: 0,
            ),
            extraEdgeMarginX = dp(context, 10),
            extraTopMarginY = dp(context, 8),
            extraBottomMarginY = dp(context, 12),
        )
    }

    /** Re-clamps the floating pill inside safe screen insets after rotation or resize (`onGeometryChanged`). */
    fun clampPillToScreen() {
        runOnMain {
            if (!pillAttached) return@runOnMain
            val wm = pillWindowManager ?: return@runOnMain
            val root = pillRoot ?: return@runOnMain
            val params = pillParams ?: return@runOnMain
            val safe = resolveSafePillBounds(root.context, wm)
            val w = if (root.width > 0) root.width else {
                root.measure(View.MeasureSpec.UNSPECIFIED, View.MeasureSpec.UNSPECIFIED)
                root.measuredWidth
            }
            val h = if (root.height > 0) root.height else {
                root.measure(View.MeasureSpec.UNSPECIFIED, View.MeasureSpec.UNSPECIFIED)
                root.measuredHeight
            }
            val (newX, newY) = PillLayoutHelper.clampPillCoords(
                x = params.x,
                y = params.y,
                pillWidth = w,
                pillHeight = h,
                alignRight = isRightAligned(params),
                safe = safe,
            )
            if (newX != params.x || newY != params.y) {
                params.x = newX
                params.y = newY
                runCatching { wm.updateViewLayout(root, params) }
            }
        }
    }

    private fun resolvePillRectOnScreen(
        root: View,
        params: WindowManager.LayoutParams,
        wm: WindowManager,
    ): PillGeometryHelper.PixelRect? {
        val measured = if (root.width > 0 && root.height > 0) {
            val loc = IntArray(2)
            root.getLocationOnScreen(loc)
            return PillGeometryHelper.PixelRect(loc[0], loc[1], loc[0] + root.width, loc[1] + root.height)
        } else {
            root.measure(View.MeasureSpec.UNSPECIFIED, View.MeasureSpec.UNSPECIFIED)
            root.measuredWidth to root.measuredHeight
        }
        val (w, h) = measured
        if (w <= 0 || h <= 0) return null
        val bounds = runCatching { wm.maximumWindowMetrics.bounds }.getOrNull()
        val screenW = bounds?.width() ?: root.resources.displayMetrics.widthPixels
        val left = if (isRightAligned(params)) {
            (screenW - params.x - w).coerceAtLeast(0)
        } else {
            params.x.coerceAtLeast(0)
        }
        val top = params.y.coerceAtLeast(0)
        return PillGeometryHelper.PixelRect(left, top, left + w, top + h)
    }

    fun releaseAll() {
        runOnMain {
            detachAnnotationLayer()
            detachPill()
        }
    }

    private fun ensureAnnotationLayer(): AnnotationCanvasView? {
        val a11yService = ServiceRuntimeBridge.getAccessibility() ?: return null
        if (annotationAttached && annotationView != null) return annotationView
        val wm = a11yService.getSystemService(WindowManager::class.java) ?: return null
        val view = AnnotationCanvasView(a11yService)
        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS or
                WindowManager.LayoutParams.FLAG_HARDWARE_ACCELERATED,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            fitInsetsTypes = 0
            layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
        }
        return try {
            wm.addView(view, params)
            annotationWindowManager = wm
            annotationView = view
            annotationAttached = true
            view
        } catch (_: Exception) {
            null
        }
    }

    private fun detachAnnotationLayer() {
        val wm = annotationWindowManager
        val view = annotationView
        if (annotationAttached && wm != null && view != null) {
            view.stopAnimations()
            runCatching { wm.removeViewImmediate(view) }
        }
        annotationAttached = false
        annotationView = null
        annotationWindowManager = null
    }

    private fun ensurePillLayer(): LinearLayout? {
        if (pillAttached && pillRoot != null) return pillRoot

        val hasOverlayPerm = Settings.canDrawOverlays(appContext)
        val (context, windowType, fallback) = if (hasOverlayPerm) {
            Triple(appContext, WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY, false)
        } else {
            val a11y = ServiceRuntimeBridge.getAccessibility() ?: return null
            Triple(a11y, WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY, true)
        }
        val wm = context.getSystemService(WindowManager::class.java) ?: return null
        val root = buildPillView(context)
        val safeInit = resolveSafePillBounds(context, wm)
        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.WRAP_CONTENT,
            windowType,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL,
            PixelFormat.TRANSLUCENT,
        ).apply {
            // Physical TOP|RIGHT (immune to RTL reversal) + explicit cutout/insets control (ADV-He08).
            gravity = PillLayoutHelper.gravityForSide(alignRight = true)
            fitInsetsTypes = 0
            layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            x = safeInit.rightOffsetMin
            y = safeInit.minTop
        }
        // Allow user to drag the pill vertically/horizontally out of the way.
        var downRawX = 0f
        var downRawY = 0f
        var startX = 0
        var startY = 0
        var dragging = false
        val touchSlop = android.view.ViewConfiguration.get(context).scaledTouchSlop
        root.setOnTouchListener { v, ev ->
            when (ev.actionMasked) {
                android.view.MotionEvent.ACTION_DOWN -> {
                    pillUserDragging = true
                    downRawX = ev.rawX
                    downRawY = ev.rawY
                    startX = params.x
                    startY = params.y
                    dragging = false
                    true
                }
                android.view.MotionEvent.ACTION_MOVE -> {
                    val rightAligned = isRightAligned(params)
                    val dx = if (rightAligned) {
                        (downRawX - ev.rawX).toInt()
                    } else {
                        (ev.rawX - downRawX).toInt()
                    }
                    val dy = (ev.rawY - downRawY).toInt()
                    if (!dragging && (kotlin.math.abs(dx) > touchSlop || kotlin.math.abs(dy) > touchSlop)) {
                        dragging = true
                    }
                    if (dragging) {
                        val safe = resolveSafePillBounds(context, wm)
                        val (cx, cy) = PillLayoutHelper.clampPillCoords(
                            x = startX + dx,
                            y = startY + dy,
                            pillWidth = v.width,
                            pillHeight = v.height,
                            alignRight = rightAligned,
                            safe = safe,
                        )
                        params.x = cx
                        params.y = cy
                        runCatching { wm.updateViewLayout(v, params) }
                        true
                    } else false
                }
                android.view.MotionEvent.ACTION_UP, android.view.MotionEvent.ACTION_CANCEL -> {
                    val wasDrag = dragging
                    dragging = false
                    pillUserDragging = false
                    wasDrag
                }
                else -> false
            }
        }
        // Re-clamp after real layout measurement so expanding/collapsing confirm cards never clip off-screen (ADV-C17-03).
        root.addOnLayoutChangeListener { _, l, t, r, b, oldL, oldT, oldR, oldB ->
            if (PillLayoutHelper.shouldClampOnLayoutChange(pillUserDragging, l, t, r, b, oldL, oldT, oldR, oldB)) {
                clampPillToScreen()
            }
        }
        return try {
            wm.addView(root, params)
            pillWindowManager = wm
            pillParams = params
            pillRoot = root
            pillAttached = true
            pillUsingFallback = fallback
            root
        } catch (_: Exception) {
            null
        }
    }

    private fun detachPill() {
        val wm = pillWindowManager
        val root = pillRoot
        if (pillAttached && wm != null && root != null) {
            runCatching { wm.removeViewImmediate(root) }
        }
        pillAttached = false
        pillUserDragging = false
        pillRoot = null
        pillWindowManager = null
        pillParams = null
        touchThroughRefCount = 0
        pillStatusDot = null
        pillTitleView = null
        pillStopBtn = null
        pillConfirmRow = null
        pillConfirmTitle = null
        pillConfirmDetail = null
        pillAllowBtn = null
        pillDenyBtn = null
        activeConfirmId = null
    }

    private fun buildPillView(context: Context): LinearLayout {
        val container = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(context, 10), dp(context, 5), dp(context, 6), dp(context, 5))
            background = GradientDrawable().apply {
                setColor(Color.argb(242, 22, 22, 26))
                cornerRadius = dp(context, 20).toFloat()
                setStroke(dp(context, 1), Color.argb(75, 255, 255, 255))
            }
            elevation = dp(context, 6).toFloat()
        }

        val topRow = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }

        val dot = View(context).apply {
            val sz = dp(context, 8)
            layoutParams = LinearLayout.LayoutParams(sz, sz).apply { marginEnd = dp(context, 6) }
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(Color.rgb(10, 132, 255))
            }
        }
        pillStatusDot = dot

        val bubble = TextView(context).apply {
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.5f)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            maxWidth = dp(context, 152)
            text = "AirCue"
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { marginEnd = dp(context, 7) }
        }
        pillTitleView = bubble

        val stopBtn = Button(context).apply {
            text = "终止"
            isAllCaps = false
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
            setTextColor(Color.WHITE)
            minWidth = 0
            minHeight = 0
            minimumHeight = dp(context, 26)
            minimumWidth = dp(context, 40)
            setPadding(dp(context, 9), 0, dp(context, 9), 0)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                dp(context, 26),
            )
            background = GradientDrawable().apply {
                setColor(Color.rgb(255, 59, 48))
                cornerRadius = dp(context, 13).toFloat()
            }
            setOnClickListener {
                val cur = lastRenderedPill
                if (PillLayoutHelper.isPillTaskActive(cur.phase, cur.pendingConfirm != null)) {
                    ServiceRuntimeBridge.emitEmergencyStop(android.os.SystemClock.elapsedRealtimeNanos())
                } else {
                    ServiceRuntimeBridge.onOverlayCloseRequested?.invoke()
                }
            }
        }
        pillStopBtn = stopBtn

        topRow.addView(dot)
        topRow.addView(bubble)
        topRow.addView(stopBtn)
        container.addView(topRow)

        // Inline safety confirmation card (hidden 0px unless a confirmation prompt is active; A05).
        val confirmRow = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            visibility = View.GONE
            setPadding(0, dp(context, 6), 0, dp(context, 2))
        }
        val confirmTitle = TextView(context).apply {
            setTextColor(Color.rgb(255, 214, 10))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 10.5f)
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.END
            maxWidth = dp(context, 232)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
        }
        val confirmDetail = TextView(context).apply {
            setTextColor(Color.rgb(229, 229, 234))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 10.5f)
            maxLines = 4
            ellipsize = TextUtils.TruncateAt.END
            maxWidth = dp(context, 232)
            visibility = View.GONE
            setPadding(0, dp(context, 2), 0, 0)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
        }
        val confirmButtons = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.END or Gravity.CENTER_VERTICAL
            setPadding(0, dp(context, 5), 0, 0)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
        }
        val allowBtn = Button(context).apply {
            text = "允许"
            isAllCaps = false
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 10.5f)
            setTextColor(Color.WHITE)
            minWidth = 0
            minHeight = 0
            minimumHeight = dp(context, 26)
            minimumWidth = dp(context, 38)
            setPadding(dp(context, 8), 0, dp(context, 8), 0)
            background = GradientDrawable().apply {
                setColor(Color.rgb(52, 199, 89))
                cornerRadius = dp(context, 12).toFloat()
            }
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                dp(context, 26),
            ).apply { marginStart = dp(context, 6) }
            setOnClickListener {
                val id = activeConfirmId ?: return@setOnClickListener
                ServiceRuntimeBridge.onOverlayConfirmDecision?.invoke(id, true)
            }
        }
        val denyBtn = Button(context).apply {
            text = "取消"
            isAllCaps = false
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 10.5f)
            setTextColor(Color.WHITE)
            minWidth = 0
            minHeight = 0
            minimumHeight = dp(context, 26)
            minimumWidth = dp(context, 38)
            setPadding(dp(context, 8), 0, dp(context, 8), 0)
            background = GradientDrawable().apply {
                setColor(Color.argb(110, 255, 255, 255))
                cornerRadius = dp(context, 12).toFloat()
            }
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                dp(context, 26),
            )
            setOnClickListener {
                val id = activeConfirmId ?: return@setOnClickListener
                ServiceRuntimeBridge.onOverlayConfirmDecision?.invoke(id, false)
            }
        }
        pillConfirmRow = confirmRow
        pillConfirmTitle = confirmTitle
        pillConfirmDetail = confirmDetail
        pillAllowBtn = allowBtn
        pillDenyBtn = denyBtn
        confirmButtons.addView(denyBtn)
        confirmButtons.addView(allowBtn)
        confirmRow.addView(confirmTitle)
        confirmRow.addView(confirmDetail)
        confirmRow.addView(confirmButtons)
        container.addView(confirmRow)

        return container
    }

    private fun bindPillState(root: LinearLayout, state: SteeringPillState) {
        val dotColor = when {
            state.privacyLevel == PrivacyLevel.HARD_BLOCK_RED || state.phase == SessionPhase.BLOCKED -> Color.rgb(255, 59, 48)
            state.phase == SessionPhase.EMERGENCY_STOP -> Color.rgb(255, 59, 48)
            state.privacyLevel == PrivacyLevel.PRIVACY_PAUSE_AMBER -> Color.rgb(255, 159, 10)
            state.phase == SessionPhase.LISTENING -> Color.rgb(10, 132, 255)
            state.phase == SessionPhase.EXECUTING -> Color.rgb(52, 199, 89)
            state.phase == SessionPhase.REFLECTING -> Color.rgb(191, 90, 242)
            else -> Color.rgb(142, 142, 147)
        }
        (pillStatusDot?.background as? GradientDrawable)?.setColor(dotColor)

        val bubbleText = when {
            state.heardPartial.isNotBlank() -> state.heardPartial
            state.privacyLevel != PrivacyLevel.NONE && state.privacyBadge.isNotBlank() -> state.privacyBadge
            state.bubbleReply.isNotBlank() -> state.bubbleReply
            state.micPreemptedWarning -> "麦克风被抢占"
            else -> state.phase.displayLabel
        }
        pillTitleView?.text = bubbleText

        val isActive = PillLayoutHelper.isPillTaskActive(state.phase, state.pendingConfirm != null)
        pillStopBtn?.let { btn ->
            btn.text = if (isActive) "终止" else "收起"
            (btn.background as? GradientDrawable)?.setColor(
                if (isActive) Color.rgb(255, 59, 48) else Color.rgb(72, 72, 78),
            )
            btn.contentDescription = if (isActive) "终止当前任务" else "收起悬浮窗"
        }

        val confirm: SafetyConfirmCardUi? = state.pendingConfirm
        if (confirm != null) {
            val isHardBlock = confirm.isHardBlock ||
                confirm.actionKind.uppercase() in setOf("BLOCK", "SHELL", "HARD_BLOCK")
            activeConfirmId = confirm.cardId
            val wm = pillWindowManager
            val params = pillParams
            if (wm != null && params != null &&
                (params.flags and WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE) != 0
            ) {
                params.flags = params.flags and WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE.inv()
                runCatching { wm.updateViewLayout(root, params) }
            }
            if (isHardBlock) {
                pillConfirmTitle?.setTextColor(Color.rgb(255, 69, 58))
                pillConfirmTitle?.text = "已拦截 · ${confirm.title}"
                pillAllowBtn?.visibility = View.GONE
                pillDenyBtn?.text = "知道了"
            } else {
                pillConfirmTitle?.setTextColor(Color.rgb(255, 214, 10))
                pillConfirmTitle?.text = "${confirm.title}：${confirm.reason}"
                pillAllowBtn?.visibility = View.VISIBLE
                pillDenyBtn?.text = "取消"
            }
            if (confirm.detail.isBlank()) {
                pillConfirmDetail?.text = ""
                pillConfirmDetail?.visibility = View.GONE
            } else {
                pillConfirmDetail?.text = confirm.detail
                pillConfirmDetail?.visibility = View.VISIBLE
            }
            pillConfirmRow?.visibility = View.VISIBLE
        } else {
            activeConfirmId = null
            pillConfirmDetail?.visibility = View.GONE
            pillConfirmRow?.visibility = View.GONE
        }

        root.invalidate()
    }

    private suspend fun awaitTwoFrames() {
        repeat(2) {
            suspendCancellableCoroutine { cont ->
                mainHandler.post {
                    Choreographer.getInstance().postFrameCallback {
                        if (cont.isActive) cont.resume(Unit)
                    }
                }
            }
        }
    }

    private fun runOnMain(action: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            action()
        } else {
            mainHandler.post(action)
        }
    }

    private fun dp(context: Context, value: Int): Int =
        TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            value.toFloat(),
            context.resources.displayMetrics,
        ).toInt()

    /** Pure View+Canvas renderer for guide annotations, smooth virtual cursor, ripple, and red cross. */
    private class AnnotationCanvasView(context: Context) : View(context) {
        private var items: List<OverlayAnnotationItem> = emptyList()
        private var geometry: ScreenGeometry? = null

        private var pointerVisible = false
        private var pointerX = 0f
        private var pointerY = 0f
        private var pointerAnimator: ValueAnimator? = null

        private var rippleVisible = false
        private var rippleX = 0f
        private var rippleY = 0f
        private var rippleProgress = 0f
        private var rippleAnimator: ValueAnimator? = null

        private var redCrossVisible = false
        private var redCrossX = 0f
        private var redCrossY = 0f

        private val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = 6f
            strokeCap = Paint.Cap.ROUND
            strokeJoin = Paint.Join.ROUND
        }
        private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.FILL
        }
        private val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            textSize = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_SP, 13f, resources.displayMetrics)
        }
        private val pointerPath = Path()
        private val screenLoc = IntArray(2)

        val annotationCount: Int
            get() = items.size

        fun hasDrawableContent(): Boolean =
            items.isNotEmpty() || pointerVisible || rippleVisible || redCrossVisible

        fun setAnnotations(newItems: List<OverlayAnnotationItem>, newGeometry: ScreenGeometry) {
            items = newItems
            geometry = newGeometry
            invalidate()
        }

        fun clearAnnotations() {
            items = emptyList()
            redCrossVisible = false
            invalidate()
        }

        fun glidePointer(fromX: Float, fromY: Float, toX: Float, toY: Float, durationMs: Long) {
            pointerAnimator?.cancel()
            pointerVisible = true
            pointerAnimator = ValueAnimator.ofFloat(0f, 1f).apply {
                duration = durationMs
                interpolator = DecelerateInterpolator()
                addUpdateListener { anim ->
                    val t = anim.animatedValue as Float
                    pointerX = fromX + (toX - fromX) * t
                    pointerY = fromY + (toY - fromY) * t
                    invalidate()
                }
                start()
            }
        }

        fun pulseClick(x: Float, y: Float) {
            rippleAnimator?.cancel()
            rippleVisible = true
            rippleX = x
            rippleY = y
            rippleAnimator = ValueAnimator.ofFloat(0f, 1f).apply {
                duration = 280L
                addUpdateListener { anim ->
                    val t = anim.animatedValue as Float
                    rippleProgress = t
                    if (t >= 1f) rippleVisible = false
                    invalidate()
                }
                start()
            }
        }

        fun showRedCross(x: Float, y: Float) {
            redCrossVisible = true
            redCrossX = x
            redCrossY = y
            invalidate()
        }

        fun hidePointer() {
            pointerAnimator?.cancel()
            pointerVisible = false
            invalidate()
        }

        fun stopAnimations() {
            pointerAnimator?.cancel()
            rippleAnimator?.cancel()
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            // Compensate for any OEM/HyperOS status-bar or window inset offset so screen-pixel annotations stay aligned.
            getLocationOnScreen(screenLoc)
            val offsetX = screenLoc[0].toFloat()
            val offsetY = screenLoc[1].toFloat()
            canvas.save()
            if (offsetX != 0f || offsetY != 0f) {
                canvas.translate(-offsetX, -offsetY)
            }
            try {
            val geom = geometry
            if (geom != null) {
                for (item in items) {
                    val color = parseColor(item.colorHex)
                    val px = item.leftPx.toFloat().coerceIn(0f, (geom.screenWidth - 1).coerceAtLeast(0).toFloat())
                    val py = item.topPx.toFloat().coerceIn(0f, (geom.screenHeight - 1).coerceAtLeast(0).toFloat())
                    val rx = item.rightPx.toFloat().coerceIn(px, geom.screenWidth.coerceAtLeast(1).toFloat())
                    val by = item.bottomPx.toFloat().coerceIn(py, geom.screenHeight.coerceAtLeast(1).toFloat())
                    val pw = (rx - px).coerceAtLeast(0f)
                    val ph = (by - py).coerceAtLeast(0f)
                    strokePaint.color = color
                    when (item.shape.lowercase()) {
                        "circle" -> {
                            val r = (maxOf(pw, ph) * 0.5f).coerceAtLeast(28f)
                            val cx = px + pw * 0.5f
                            val cy = py + ph * 0.5f
                            canvas.drawCircle(cx, cy, r, strokePaint)
                        }
                        "arrow", "line" -> {
                            canvas.drawLine(px, py, rx, by, strokePaint)
                            if (item.shape.equals("arrow", ignoreCase = true)) {
                                drawArrowHead(canvas, px, py, rx, by, color)
                            }
                        }
                        "cross" -> {
                            drawRedCross(canvas, px + pw * 0.5f, py + ph * 0.5f)
                        }
                        "label" -> Unit
                        else -> {
                            val rect = RectF(px, py, maxOf(rx, px + 36f), maxOf(by, py + 28f))
                            canvas.drawRoundRect(rect, 14f, 14f, strokePaint)
                        }
                    }
                    if (item.label.isNotBlank()) {
                        drawLabelBubble(canvas, px, (py - 16f).coerceAtLeast(48f), item.label, color)
                    }
                }
            }

            if (redCrossVisible) {
                drawRedCross(canvas, redCrossX, redCrossY)
            }

            if (rippleVisible) {
                val radius = 14f + 42f * rippleProgress
                strokePaint.color = Color.argb(((1f - rippleProgress) * 220).toInt(), 10, 132, 255)
                strokePaint.strokeWidth = 5f * (1f - rippleProgress * 0.5f)
                canvas.drawCircle(rippleX, rippleY, radius, strokePaint)
                strokePaint.strokeWidth = 6f
            }

            if (pointerVisible) {
                drawPointerArrow(canvas, pointerX, pointerY)
            }
            } finally {
                canvas.restore()
            }
        }

        private fun drawArrowHead(canvas: Canvas, x1: Float, y1: Float, x2: Float, y2: Float, color: Int) {
            val angle = atan2((y2 - y1).toDouble(), (x2 - x1).toDouble())
            val len = 26.0
            strokePaint.color = color
            canvas.drawLine(
                x2,
                y2,
                (x2 - len * cos(angle - 0.5)).toFloat(),
                (y2 - len * sin(angle - 0.5)).toFloat(),
                strokePaint,
            )
            canvas.drawLine(
                x2,
                y2,
                (x2 - len * cos(angle + 0.5)).toFloat(),
                (y2 - len * sin(angle + 0.5)).toFloat(),
                strokePaint,
            )
        }

        private fun drawLabelBubble(canvas: Canvas, x: Float, y: Float, label: String, accentColor: Int) {
            val padH = 16f
            val padV = 10f
            val textW = textPaint.measureText(label)
            val fm = textPaint.fontMetrics
            val rect = RectF(x, y - (fm.descent - fm.ascent) - padV, x + textW + padH * 2, y + padV * 0.4f)
            fillPaint.color = Color.argb(230, 20, 20, 24)
            canvas.drawRoundRect(rect, 14f, 14f, fillPaint)
            strokePaint.color = accentColor
            strokePaint.strokeWidth = 2.5f
            canvas.drawRoundRect(rect, 14f, 14f, strokePaint)
            strokePaint.strokeWidth = 6f
            canvas.drawText(label, rect.left + padH, rect.bottom - padV * 0.6f - fm.descent * 0.5f, textPaint)
        }

        private fun drawRedCross(canvas: Canvas, cx: Float, cy: Float) {
            strokePaint.color = Color.WHITE
            strokePaint.strokeWidth = 9f
            canvas.drawCircle(cx, cy, 20f, strokePaint)
            canvas.drawLine(cx - 32f, cy, cx + 32f, cy, strokePaint)
            canvas.drawLine(cx, cy - 32f, cx, cy + 32f, strokePaint)
            strokePaint.color = Color.rgb(255, 59, 48)
            strokePaint.strokeWidth = 4f
            canvas.drawCircle(cx, cy, 20f, strokePaint)
            canvas.drawLine(cx - 32f, cy, cx + 32f, cy, strokePaint)
            canvas.drawLine(cx, cy - 32f, cx, cy + 32f, strokePaint)
            strokePaint.strokeWidth = 6f
        }

        private fun drawPointerArrow(canvas: Canvas, x: Float, y: Float) {
            pointerPath.reset()
            pointerPath.moveTo(x, y)
            pointerPath.lineTo(x + 6f, y + 38f)
            pointerPath.lineTo(x + 17f, y + 29f)
            pointerPath.lineTo(x + 30f, y + 31f)
            pointerPath.close()
            fillPaint.color = Color.rgb(10, 132, 255)
            canvas.drawPath(pointerPath, fillPaint)
            strokePaint.color = Color.WHITE
            strokePaint.strokeWidth = 3f
            canvas.drawPath(pointerPath, strokePaint)
            strokePaint.strokeWidth = 6f
        }

        private fun parseColor(raw: String?): Int {
            val cleaned = CoordinateMapper.parseColor(raw.orEmpty()) ?: return Color.rgb(10, 132, 255)
            return when (cleaned) {
                "red" -> Color.rgb(255, 59, 48)
                "green" -> Color.rgb(52, 199, 89)
                "yellow" -> Color.rgb(255, 214, 10)
                "orange" -> Color.rgb(255, 159, 10)
                "purple" -> Color.rgb(191, 90, 242)
                "cyan" -> Color.rgb(100, 210, 255)
                "white" -> Color.WHITE
                "black" -> Color.BLACK
                "blue" -> Color.rgb(10, 132, 255)
                else -> runCatching { Color.parseColor(cleaned) }.getOrDefault(Color.rgb(10, 132, 255))
            }
        }
    }
}
