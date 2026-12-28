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
import android.view.WindowManager
import android.view.animation.DecelerateInterpolator
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.Button
import android.widget.EditText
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
    private var pillUsingFallback = false
    private var touchThroughRefCount = 0

    // Pill child references
    private var pillStatusDot: View? = null
    private var pillTitleView: TextView? = null
    private var pillSubView: TextView? = null
    private var pillBadgeView: TextView? = null
    private var pillInputRow: LinearLayout? = null
    private var pillEditText: EditText? = null
    private var pillConfirmRow: LinearLayout? = null
    private var pillConfirmTitle: TextView? = null
    private var pillAllowBtn: Button? = null
    private var pillDenyBtn: Button? = null
    private var pillMuteBtn: Button? = null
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

    fun updateSteeringPill(state: SteeringPillState) {
        // Always render the latest published snapshot inside runOnMain so an older background
        // mainHandler.post can never overwrite a newer synchronous main-thread update (e.g. EMERGENCY_STOP).
        lastRenderedPill = state
        runOnMain {
            val latest = lastRenderedPill
            if (!latest.visible) {
                detachPill()
                return@runOnMain
            }
            val root = ensurePillLayer() ?: return@runOnMain
            bindPillState(root, latest)
        }
    }

    fun setPillTextInputActive(active: Boolean) {
        runOnMain {
            val wm = pillWindowManager ?: return@runOnMain
            val root = pillRoot ?: return@runOnMain
            val params = pillParams ?: return@runOnMain
            if (!pillAttached) return@runOnMain
            if (active) {
                params.flags = params.flags and WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE.inv()
                pillInputRow?.visibility = View.VISIBLE
                runCatching { wm.updateViewLayout(root, params) }
                pillEditText?.requestFocus()
                val imm = appContext.getSystemService(InputMethodManager::class.java)
                imm?.showSoftInput(pillEditText, InputMethodManager.SHOW_IMPLICIT)
            } else {
                val imm = appContext.getSystemService(InputMethodManager::class.java)
                pillEditText?.let { imm?.hideSoftInputFromWindow(it.windowToken, 0) }
                pillInputRow?.visibility = View.GONE
                params.flags = params.flags or WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
                runCatching { wm.updateViewLayout(root, params) }
            }
        }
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
     * Temporarily sets `FLAG_NOT_TOUCHABLE` on the floating `SteeringPill` during gesture
     * injection while keeping `View.VISIBLE` and `alpha=1f` (preserving Android 15 FGS exemption),
     * preventing taps near the pill from being swallowed or accidentally hitting Emergency Stop.
     */
    suspend fun <T> withPillTouchThrough(block: suspend () -> T): T {
        val acquiredRoot = withContext(Dispatchers.Main.immediate) {
            val wm = pillWindowManager ?: return@withContext null
            val root = pillRoot ?: return@withContext null
            val params = pillParams ?: return@withContext null
            if (!pillAttached || activeConfirmId != null) return@withContext null
            touchThroughRefCount += 1
            if (touchThroughRefCount == 1 &&
                (params.flags and WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE) == 0
            ) {
                params.flags = params.flags or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
                runCatching { wm.updateViewLayout(root, params) }
            }
            root
        }
        if (acquiredRoot == null) return block()
        return try {
            awaitTwoFrames()
            block()
        } finally {
            withContext(NonCancellable + Dispatchers.Main.immediate) {
                if (pillRoot === acquiredRoot) {
                    touchThroughRefCount = (touchThroughRefCount - 1).coerceAtLeast(0)
                    if (touchThroughRefCount == 0 && pillAttached) {
                        val wm = pillWindowManager
                        val params = pillParams
                        if (wm != null && params != null &&
                            (params.flags and WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE) != 0
                        ) {
                            params.flags = params.flags and WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE.inv()
                            runCatching { wm.updateViewLayout(acquiredRoot, params) }
                        }
                    }
                }
            }
        }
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
        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.WRAP_CONTENT,
            windowType,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL,
            PixelFormat.TRANSLUCENT,
        ).apply {
            // Avoid covering top-center app search bars / navigation headers.
            gravity = Gravity.TOP or Gravity.END
            x = dp(context, 10)
            y = dp(context, 112)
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
                    downRawX = ev.rawX
                    downRawY = ev.rawY
                    startX = params.x
                    startY = params.y
                    dragging = false
                    true
                }
                android.view.MotionEvent.ACTION_MOVE -> {
                    val dx = (downRawX - ev.rawX).toInt()
                    val dy = (ev.rawY - downRawY).toInt()
                    if (!dragging && (kotlin.math.abs(dx) > touchSlop || kotlin.math.abs(dy) > touchSlop)) {
                        dragging = true
                    }
                    if (dragging) {
                        val bounds = runCatching { wm.maximumWindowMetrics.bounds }.getOrNull()
                        val screenW = bounds?.width() ?: context.resources.displayMetrics.widthPixels
                        val screenH = bounds?.height() ?: context.resources.displayMetrics.heightPixels
                        val minY = dp(context, 24)
                        val maxX = (screenW - v.width).coerceAtLeast(0)
                        val maxY = (screenH - v.height).coerceAtLeast(minY)
                        params.x = (startX + dx).coerceIn(0, maxX)
                        params.y = (startY + dy).coerceIn(minY, maxY)
                        runCatching { wm.updateViewLayout(v, params) }
                        true
                    } else false
                }
                android.view.MotionEvent.ACTION_UP, android.view.MotionEvent.ACTION_CANCEL -> {
                    val wasDrag = dragging
                    dragging = false
                    wasDrag
                }
                else -> false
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
            val imm = appContext.getSystemService(InputMethodManager::class.java)
            pillEditText?.let { imm?.hideSoftInputFromWindow(it.windowToken, 0) }
            runCatching { wm.removeViewImmediate(root) }
        }
        pillAttached = false
        pillRoot = null
        pillWindowManager = null
        pillParams = null
        touchThroughRefCount = 0
        pillStatusDot = null
        pillTitleView = null
        pillSubView = null
        pillBadgeView = null
        pillInputRow = null
        pillEditText = null
        pillConfirmRow = null
        pillConfirmTitle = null
        pillAllowBtn = null
        pillDenyBtn = null
        pillMuteBtn = null
        activeConfirmId = null
    }

    private fun buildPillView(context: Context): LinearLayout {
        val container = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(context, 10), dp(context, 8), dp(context, 10), dp(context, 8))
            background = GradientDrawable().apply {
                setColor(Color.argb(232, 24, 24, 28))
                cornerRadius = dp(context, 22).toFloat()
                setStroke(dp(context, 1), Color.argb(80, 255, 255, 255))
            }
            elevation = dp(context, 8).toFloat()
        }

        val topRow = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }

        val dot = View(context).apply {
            val sz = dp(context, 10)
            layoutParams = LinearLayout.LayoutParams(sz, sz).apply { marginEnd = dp(context, 8) }
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(Color.rgb(10, 132, 255))
            }
        }
        pillStatusDot = dot

        val textCol = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = dp(context, 6)
            }
            minimumWidth = dp(context, 64)
        }
        val title = TextView(context).apply {
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            text = "AirCue"
        }
        val sub = TextView(context).apply {
            setTextColor(Color.argb(200, 220, 224, 232))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            visibility = View.GONE
        }
        val badge = TextView(context).apply {
            setTextColor(Color.rgb(255, 214, 10))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 10f)
            maxLines = 1
            visibility = View.GONE
        }
        pillTitleView = title
        pillSubView = sub
        pillBadgeView = badge
        textCol.addView(title)
        textCol.addView(sub)
        textCol.addView(badge)

        val muteBtn = Button(context).apply {
            text = "静音"
            isAllCaps = false
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
            setTextColor(Color.WHITE)
            minWidth = 0
            minHeight = 0
            minimumHeight = dp(context, 32)
            minimumWidth = dp(context, 42)
            setPadding(dp(context, 9), 0, dp(context, 9), 0)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                dp(context, 32),
            ).apply { marginEnd = dp(context, 5) }
            background = GradientDrawable().apply {
                setColor(Color.argb(75, 255, 255, 255))
                cornerRadius = dp(context, 14).toFloat()
            }
            contentDescription = "静音切换"
            setOnClickListener {
                ServiceRuntimeBridge.onToggleMuteRequested?.invoke()
            }
        }
        pillMuteBtn = muteBtn

        val steerBtn = Button(context).apply {
            text = "插话"
            isAllCaps = false
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
            setTextColor(Color.WHITE)
            minWidth = 0
            minHeight = 0
            minimumHeight = dp(context, 32)
            minimumWidth = dp(context, 42)
            setPadding(dp(context, 9), 0, dp(context, 9), 0)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                dp(context, 32),
            )
            background = GradientDrawable().apply {
                setColor(Color.argb(90, 255, 255, 255))
                cornerRadius = dp(context, 14).toFloat()
            }
            setOnClickListener {
                setPillTextInputActive(pillInputRow?.visibility != View.VISIBLE)
            }
        }

        val stopBtn = Button(context).apply {
            text = "急停"
            isAllCaps = false
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
            setTextColor(Color.WHITE)
            minWidth = 0
            minHeight = 0
            minimumHeight = dp(context, 32)
            minimumWidth = dp(context, 42)
            setPadding(dp(context, 10), 0, dp(context, 10), 0)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                dp(context, 32),
            ).apply { marginStart = dp(context, 5) }
            background = GradientDrawable().apply {
                setColor(Color.rgb(255, 59, 48))
                cornerRadius = dp(context, 14).toFloat()
            }
            setOnClickListener {
                ServiceRuntimeBridge.emitEmergencyStop(android.os.SystemClock.elapsedRealtimeNanos())
            }
        }

        val closeBtn = Button(context).apply {
            text = "×"
            isAllCaps = false
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
            setTextColor(Color.argb(230, 255, 255, 255))
            minWidth = 0
            minHeight = 0
            minimumHeight = dp(context, 32)
            minimumWidth = dp(context, 30)
            setPadding(0, 0, 0, 0)
            layoutParams = LinearLayout.LayoutParams(
                dp(context, 30),
                dp(context, 32),
            ).apply { marginStart = dp(context, 5) }
            background = GradientDrawable().apply {
                setColor(Color.argb(65, 255, 255, 255))
                cornerRadius = dp(context, 16).toFloat()
            }
            contentDescription = "隐藏悬浮窗"
            setOnClickListener {
                ServiceRuntimeBridge.onOverlayCloseRequested?.invoke()
            }
        }

        topRow.addView(dot)
        topRow.addView(textCol)
        topRow.addView(muteBtn)
        topRow.addView(steerBtn)
        topRow.addView(stopBtn)
        topRow.addView(closeBtn)
        container.addView(topRow)

        // Inline steering text input row (focusable flag toggled dynamically)
        val inputRow = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            visibility = View.GONE
            setPadding(0, dp(context, 6), 0, 0)
        }
        val edit = EditText(context).apply {
            hint = "输入补充要求或纠正指令"
            setHintTextColor(Color.argb(150, 200, 200, 210))
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            isSingleLine = true
            imeOptions = EditorInfo.IME_ACTION_SEND
            layoutParams = LinearLayout.LayoutParams(dp(context, 200), LinearLayout.LayoutParams.WRAP_CONTENT)
            setOnEditorActionListener { v, actionId, _ ->
                if (actionId == EditorInfo.IME_ACTION_SEND || actionId == EditorInfo.IME_ACTION_DONE) {
                    val txt = v.text?.toString()?.trim().orEmpty()
                    v.text = ""
                    setPillTextInputActive(false)
                    if (txt.isNotEmpty()) {
                        ServiceRuntimeBridge.onSteeringTextSubmitted?.invoke(txt)
                    }
                    true
                } else {
                    false
                }
            }
        }
        val sendBtn = Button(context).apply {
            text = "发送"
            isAllCaps = false
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
            setTextColor(Color.WHITE)
            minWidth = 0
            minHeight = 0
            minimumHeight = dp(context, 32)
            minimumWidth = dp(context, 46)
            setPadding(dp(context, 10), 0, dp(context, 10), 0)
            background = GradientDrawable().apply {
                setColor(Color.rgb(10, 132, 255))
                cornerRadius = dp(context, 14).toFloat()
            }
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                dp(context, 32),
            ).apply { marginStart = dp(context, 6) }
            setOnClickListener {
                val txt = edit.text?.toString()?.trim().orEmpty()
                edit.setText("")
                setPillTextInputActive(false)
                if (txt.isNotEmpty()) {
                    ServiceRuntimeBridge.onSteeringTextSubmitted?.invoke(txt)
                }
            }
        }
        pillInputRow = inputRow
        pillEditText = edit
        inputRow.addView(edit)
        inputRow.addView(sendBtn)
        container.addView(inputRow)

        // Inline safety confirmation row (fallback when OEM blocks background Activity popup, e.g. MIUI 10021)
        val confirmRow = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            visibility = View.GONE
            setPadding(0, dp(context, 6), 0, 0)
        }
        val confirmTitle = TextView(context).apply {
            setTextColor(Color.rgb(255, 214, 10))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.END
            layoutParams = LinearLayout.LayoutParams(dp(context, 160), LinearLayout.LayoutParams.WRAP_CONTENT)
        }
        val allowBtn = Button(context).apply {
            text = "允许"
            isAllCaps = false
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
            setTextColor(Color.WHITE)
            minWidth = 0
            minHeight = 0
            minimumHeight = dp(context, 32)
            minimumWidth = dp(context, 46)
            setPadding(dp(context, 10), 0, dp(context, 10), 0)
            background = GradientDrawable().apply {
                setColor(Color.rgb(52, 199, 89))
                cornerRadius = dp(context, 12).toFloat()
            }
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                dp(context, 32),
            ).apply { marginStart = dp(context, 6) }
            setOnClickListener {
                val id = activeConfirmId ?: return@setOnClickListener
                ServiceRuntimeBridge.onOverlayConfirmDecision?.invoke(id, true)
            }
        }
        val denyBtn = Button(context).apply {
            text = "取消"
            isAllCaps = false
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
            setTextColor(Color.WHITE)
            minWidth = 0
            minHeight = 0
            minimumHeight = dp(context, 32)
            minimumWidth = dp(context, 46)
            setPadding(dp(context, 10), 0, dp(context, 10), 0)
            background = GradientDrawable().apply {
                setColor(Color.argb(110, 255, 255, 255))
                cornerRadius = dp(context, 12).toFloat()
            }
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                dp(context, 32),
            ).apply { marginStart = dp(context, 6) }
            setOnClickListener {
                val id = activeConfirmId ?: return@setOnClickListener
                ServiceRuntimeBridge.onOverlayConfirmDecision?.invoke(id, false)
            }
        }
        pillConfirmRow = confirmRow
        pillConfirmTitle = confirmTitle
        pillAllowBtn = allowBtn
        pillDenyBtn = denyBtn
        confirmRow.addView(confirmTitle)
        confirmRow.addView(allowBtn)
        confirmRow.addView(denyBtn)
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

        val suffix = if (state.guideMode) " · 引导模式" else ""
        pillTitleView?.text = "${state.phase.displayLabel}$suffix"

        val subText = state.heardPartial.ifBlank { state.bubbleReply }
        if (subText.isNotBlank()) {
            pillSubView?.text = subText
            pillSubView?.visibility = View.VISIBLE
        } else {
            pillSubView?.visibility = View.GONE
        }

        val badgeText = when {
            state.privacyBadge.isNotBlank() -> state.privacyBadge
            state.micPreemptedWarning -> "麦克风被其他应用抢占"
            else -> ""
        }
        if (badgeText.isNotBlank()) {
            pillBadgeView?.text = badgeText
            pillBadgeView?.setTextColor(
                if (state.privacyLevel == PrivacyLevel.HARD_BLOCK_RED) Color.rgb(255, 69, 58)
                else Color.rgb(255, 214, 10),
            )
            pillBadgeView?.visibility = View.VISIBLE
        } else {
            pillBadgeView?.visibility = View.GONE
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
            pillConfirmRow?.visibility = View.VISIBLE
        } else {
            activeConfirmId = null
            pillConfirmRow?.visibility = View.GONE
        }

        pillMuteBtn?.let { btn ->
            btn.text = if (state.isMuted) "已静" else "静音"
            (btn.background as? GradientDrawable)?.setColor(
                if (state.isMuted) Color.argb(200, 255, 159, 10) else Color.argb(75, 255, 255, 255),
            )
            btn.contentDescription = if (state.isMuted) "已静音，点击取消静音" else "点击静音语音播报"
        }

        if (state.isTextInputActive != (pillInputRow?.visibility == View.VISIBLE)) {
            setPillTextInputActive(state.isTextInputActive)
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
