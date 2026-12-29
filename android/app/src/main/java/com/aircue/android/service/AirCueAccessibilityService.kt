package com.aircue.android.service

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.res.Configuration
import android.graphics.Path
import android.graphics.Rect
import android.hardware.display.DisplayManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.view.Display
import android.view.View
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import com.aircue.android.safety.ActionPoint
import com.aircue.android.safety.DestructiveGuard
import com.aircue.android.safety.GlobalActionType
import com.aircue.android.safety.IntRect
import com.aircue.android.safety.PasswordManagerBlocklist
import com.aircue.android.safety.ReadBudget
import com.aircue.android.safety.RiskPolicy
import com.aircue.android.safety.ScreenNode
import com.aircue.android.safety.TextSecurity
import com.aircue.android.safety.WindowSnapshot
import kotlinx.coroutines.CancellableContinuation
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.Executor
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import kotlin.coroutines.resume

data class WindowPrivacyMetadata(
    val windowId: Int,
    val type: Int,
    val packageName: String,
    val title: String,
    val className: String,
    val isActive: Boolean,
    val isSecure: Boolean,
    val hasPasswordFocus: Boolean,
    val riskPolicy: RiskPolicy,
)

data class SplitScreenPrivacyEvaluation(
    val shouldHardBlockFullFrame: Boolean,
    val reason: String?,
    val blockingWindowId: Int?,
    val blockingPackageName: String?,
    val hasConfirmOrPauseWindow: Boolean = false,
)

/**
 * Pure Kotlin split-screen privacy & live-node matching rules for unit testing on plain JVM.
 */
object WindowPrivacyHelper {
    const val WINDOW_TYPE_APPLICATION = 1
    const val WINDOW_TYPE_INPUT_METHOD = 2
    const val SYSTEM_UI_PACKAGE = "com.android.systemui"

    /**
     * Conservatively treats focused known HARD_BLOCK app windows whose root is withheld (null) as secure.
     * Transient null roots on ordinary/loading apps on HyperOS must NOT falsely hard-block normal usage;
     * real OS FLAG_SECURE windows are still enforced fail-closed by `takeScreenshot()`.
     */
    fun isOpaqueFocusedAppWindow(
        windowType: Int,
        isFocused: Boolean,
        hasRoot: Boolean,
        knownPackage: String,
        selfPackage: String,
    ): Boolean {
        if (hasRoot || !isFocused || windowType != WINDOW_TYPE_APPLICATION) return false
        if (knownPackage.isBlank() || knownPackage == selfPackage || knownPackage == SYSTEM_UI_PACKAGE) return false
        return PasswordManagerBlocklist.isHardBlockPackage(knownPackage)
    }

    /** Fail-closed: if ANY visible window is secure, password-focused, or HARD_BLOCK, block the full frame. */
    fun evaluateVisibleWindows(
        windows: List<WindowPrivacyMetadata>,
        fallbackGlobalSecure: Boolean = false,
        fallbackGlobalPasswordFocus: Boolean = false,
    ): SplitScreenPrivacyEvaluation {
        val hasConfirmOrPause = windows.any {
            it.type == WINDOW_TYPE_APPLICATION && it.riskPolicy == RiskPolicy.CONFIRM_OR_PAUSE
        }
        for (w in windows) {
            if (w.isSecure) {
                return SplitScreenPrivacyEvaluation(true, "window_secure", w.windowId, w.packageName, hasConfirmOrPause)
            }
            if (w.hasPasswordFocus) {
                return SplitScreenPrivacyEvaluation(true, "window_password_focus", w.windowId, w.packageName, hasConfirmOrPause)
            }
            if (w.riskPolicy == RiskPolicy.HARD_BLOCK) {
                return SplitScreenPrivacyEvaluation(true, "window_hard_block:${w.packageName}", w.windowId, w.packageName, hasConfirmOrPause)
            }
        }
        if (fallbackGlobalSecure) {
            return SplitScreenPrivacyEvaluation(true, "global_secure_flag", null, null, hasConfirmOrPause)
        }
        if (fallbackGlobalPasswordFocus) {
            return SplitScreenPrivacyEvaluation(true, "global_password_focus", null, null, hasConfirmOrPause)
        }
        return SplitScreenPrivacyEvaluation(false, null, null, null, hasConfirmOrPause)
    }

    /** Only traverse the active `TYPE_APPLICATION` window; exclude inactive split-screen panes and IME windows. */
    fun shouldTraverseWindowNodes(
        windowType: Int,
        isActive: Boolean,
        isSelfPackage: Boolean,
    ): Boolean = !isSelfPackage && windowType == WINDOW_TYPE_APPLICATION && isActive

    private val TRAILING_BADGE_REGEX = Regex("""\s*[\(\[（【]\s*\d+\+?\s*[\)\]）】]\s*$""")
    private val NORMALIZE_STRIP_REGEX = Regex("""(?:(?![+\-¥$€%])[\s\p{P}\p{S}])+""")

    private val IME_ACTION_EXACT_LABELS = setOf(
        "发送", "搜索", "前往", "确认", "完成",
        "send", "search", "go", "done", "enter",
    )
    private val IME_SIBLING_SAFE_SEARCH_LABELS = setOf(
        "搜索", "前往", "search", "go",
    )
    private val IME_ACTION_FORBIDDEN_KEYWORDS = listOf(
        "支付", "付款", "转账", "购买", "下单", "提现", "删除", "注销",
        "发红包", "发送红包", "确认收货", "确认卸载", "发送短信", "确认打款",
        "拼单确认", "提交订单", "群发", "拨打", "清除", "清空", "恢复出厂", "格式化",
        "pay", "transfer", "checkout", "delete",
        "send money", "send sms", "send message",
    )

    fun isScrollableContainer(className: String, isScrollable: Boolean): Boolean {
        if (isScrollable) return true
        val lower = className.lowercase()
        return lower.contains("recyclerview") ||
            lower.contains("listview") ||
            lower.contains("scrollview") ||
            lower.contains("nestedscrollview") ||
            lower.contains("viewpager") ||
            lower.contains("gridview") ||
            lower.contains("horizontalscrollview")
    }

    fun stripTrailingBadge(raw: String): String =
        raw.trim().replace(TRAILING_BADGE_REGEX, "").trim()

    fun normalizeNodeText(raw: String): String {
        if (raw.isBlank()) return ""
        val secNorm = TextSecurity.normalizeForSecurity(raw)
        return stripTrailingBadge(secNorm).replace(NORMALIZE_STRIP_REGEX, "")
    }

    fun textsMatchNormalized(target: String, live: String): Boolean {
        if (target == live) return true
        val normTarget = normalizeNodeText(target)
        val normLive = normalizeNodeText(live)
        // Guard symbol-only labels (e.g. "+" vs "-") where punctuation stripping turns both empty.
        if (normTarget.isEmpty() || normLive.isEmpty()) {
            return target.trim().lowercase() == live.trim().lowercase()
        }
        return normTarget == normLive
    }

    /** Returns true only when a non-password clickable/long-clickable/checkable container needs descendant label merging. */
    fun shouldMergeDescendantLabel(
        isPassword: Boolean,
        isClickable: Boolean,
        isLongClickable: Boolean,
        isCheckable: Boolean,
        text: String,
        contentDesc: String,
    ): Boolean = !isPassword && (isClickable || isLongClickable || isCheckable) && text.isBlank() && contentDesc.isBlank()

    /** Drops an entire merged container label if any visited descendant is a password field. */
    fun mergeDescendantSegments(
        segments: List<String>,
        sawPasswordChild: Boolean,
        maxChars: Int = 48,
    ): String = if (sawPasswordChild) "" else segments.joinToString(" ").take(maxChars).trim()

    fun isReasonablePureIconBounds(bounds: IntRect, screenWidth: Int, screenHeight: Int): Boolean {
        if (bounds.isEmpty) return false
        val maxW = (screenWidth * 0.4f).toInt().coerceAtLeast(16)
        val maxH = (screenHeight * 0.4f).toInt().coerceAtLeast(16)
        return bounds.width in 16..maxW && bounds.height in 16..maxH
    }

    /**
     * Assigns IDs `1..maxTotal` balancing labeled interactive nodes, plain labels, and pure icons
     * so 200 empty toolbar icons can never starve chat rows or text labels.
     */
    fun selectBalancedNodes(
        labeledInteractive: List<ScreenNode>,
        labels: List<ScreenNode>,
        icons: List<ScreenNode>,
        maxTotal: Int = 255,
    ): List<ScreenNode> {
        val out = ArrayList<ScreenNode>(minOf(maxTotal, labeledInteractive.size + labels.size + icons.size))
        var nextId = 1
        fun appendSlice(src: List<ScreenNode>, from: Int, count: Int): Int {
            var added = 0
            var idx = from
            while (idx < src.size && added < count && nextId <= maxTotal) {
                out += src[idx++].copy(id = nextId++)
                added++
            }
            return idx
        }
        val labeledEnd = appendSlice(labeledInteractive, 0, 160)
        val labelsEnd = appendSlice(labels, 0, 64)
        val iconsEnd = appendSlice(icons, 0, 31)
        appendSlice(labeledInteractive, labeledEnd, maxTotal)
        appendSlice(labels, labelsEnd, maxTotal)
        appendSlice(icons, iconsEnd, maxTotal)
        return out
    }

    fun isImeActionLabel(text: String, contentDesc: String): Boolean {
        val normText = TextSecurity.normalizeForSecurity(text).trim()
        val normDesc = TextSecurity.normalizeForSecurity(contentDesc).trim()
        val combined = "$normText $normDesc".trim()
        if (combined.isEmpty()) return false
        if (DestructiveGuard.isIrreversibleLabel(normText) ||
            DestructiveGuard.isIrreversibleLabel(normDesc) ||
            DestructiveGuard.isIrreversibleLabel(combined)
        ) {
            return false
        }
        val compactCombined = combined.replace(Regex("\\s+"), "")
        if (IME_ACTION_FORBIDDEN_KEYWORDS.any { kw ->
                combined.contains(kw) || compactCombined.contains(kw.replace(" ", ""))
            }
        ) {
            return false
        }
        return normText in IME_ACTION_EXACT_LABELS || normDesc in IME_ACTION_EXACT_LABELS
    }

    fun isSafeSiblingSearchLabel(text: String, contentDesc: String): Boolean {
        if (!isImeActionLabel(text, contentDesc)) return false
        val normText = TextSecurity.normalizeForSecurity(text).trim()
        val normDesc = TextSecurity.normalizeForSecurity(contentDesc).trim()
        return normText in IME_SIBLING_SAFE_SEARCH_LABELS || normDesc in IME_SIBLING_SAFE_SEARCH_LABELS
    }

    fun isHorizontalSiblingSearchBounds(focused: IntRect, sibling: IntRect): Boolean {
        if (focused.isEmpty || sibling.isEmpty || sibling == focused) return false
        val verticalOverlap = sibling.top < focused.bottom && sibling.bottom > focused.top
        val maxCenterDiff = maxOf(24, maxOf(focused.height, sibling.height) / 2)
        val verticallyAligned = verticalOverlap && kotlin.math.abs(sibling.centerY - focused.centerY) <= maxCenterDiff
        val toTheRight = sibling.centerX > focused.centerX && sibling.left >= focused.right - 16
        return verticallyAligned && toTheRight
    }

    /** Strict consistency check preventing stale viewId, disabled buttons, or cross-window mismatches. */
    fun matchesLiveNode(
        targetWindowId: Int,
        liveWindowId: Int,
        targetPackage: String,
        livePackage: String,
        targetClassName: String,
        liveClassName: String,
        targetViewId: String,
        liveViewId: String,
        targetText: String,
        liveText: String,
        targetContentDesc: String,
        liveContentDesc: String,
        targetClickable: Boolean,
        liveClickable: Boolean,
        targetEditable: Boolean,
        liveEditable: Boolean,
        liveEnabled: Boolean,
        targetBounds: IntRect,
        liveBounds: IntRect,
        boundsTolerancePx: Int = 24,
    ): Boolean {
        if (targetWindowId > 0 && liveWindowId != targetWindowId) return false
        if (targetPackage.isNotEmpty() && livePackage != targetPackage) return false
        if (liveClassName != targetClassName) return false
        if (!liveEnabled) return false
        if (liveClickable != targetClickable || liveEditable != targetEditable) return false
        val boundsMatch = kotlin.math.abs(liveBounds.left - targetBounds.left) <= boundsTolerancePx &&
            kotlin.math.abs(liveBounds.top - targetBounds.top) <= boundsTolerancePx &&
            kotlin.math.abs(liveBounds.right - targetBounds.right) <= boundsTolerancePx &&
            kotlin.math.abs(liveBounds.bottom - targetBounds.bottom) <= boundsTolerancePx
        if (!boundsMatch) return false

        val hasStrongId = targetViewId.isNotEmpty() || targetText.isNotEmpty() || targetContentDesc.isNotEmpty()
        if (hasStrongId) {
            if (targetViewId.isNotEmpty() && liveViewId != targetViewId) return false
            if (targetText.isNotEmpty()) {
                if (!textsMatchNormalized(targetText, liveText)) return false
            } else if (liveText.isNotBlank()) {
                return false
            }
            if (targetContentDesc.isNotEmpty()) {
                if (!textsMatchNormalized(targetContentDesc, liveContentDesc)) return false
            } else if (liveContentDesc.isNotBlank()) {
                return false
            }
            return true
        }
        return true
    }

    /** Pure Kotlin gate skipping expensive IPC attribute reads on non-interactive empty nodes. */
    fun shouldReadExtraNodeMetadata(
        isInteractive: Boolean,
        text: String,
        contentDesc: String,
    ): Boolean = isInteractive || text.isNotBlank() || contentDesc.isNotBlank()

    /** Prevents clearing lastSecureFlag when an active secure/opaque window or password focus remains. */
    fun shouldClearSecureFlagOnScreenshotSuccess(
        hasActiveSecureOrOpaqueWindow: Boolean,
        hasLivePasswordFocus: Boolean,
    ): Boolean = !hasActiveSecureOrOpaqueWindow && !hasLivePasswordFocus

    /**
     * Avoids clearing `windowPrivacyStates[eventWindowId].isSecure` solely because an in-app
     * Dialog/PopupWindow changed `cls` inside the same `windowId` and package.
     */
    fun shouldClearWindowSecureOnStateChange(
        eventWindowId: Int,
        prevWindowId: Int?,
        eventPackage: String,
        prevPackage: String,
    ): Boolean {
        if (eventWindowId > 0 && prevWindowId != null && eventWindowId == prevWindowId) {
            return eventPackage.isNotEmpty() && prevPackage.isNotEmpty() && eventPackage != prevPackage
        }
        return eventPackage.isNotEmpty() && eventPackage != prevPackage
    }

    /** Verifies unlock rescan sees at least one real application window (not just SystemUI/keyguard exit). */
    fun hasVerifiableAppWindow(windowTypes: List<Int>): Boolean =
        windowTypes.any { it == WINDOW_TYPE_APPLICATION }

    /**
     * Verifies the live focused editable field without strict Y-coordinate pinning
     * (soft-keyboard appearance legitimately shifts the same input vertically; A02).
     */
    fun matchesFocusedEditable(
        nodePackage: String,
        selfPackage: String,
        isPassword: Boolean,
        isEnabled: Boolean,
        isVisibleToUser: Boolean,
        liveWindowId: Int,
        liveViewId: String,
        liveClassName: String,
        expectedPackage: String = "",
        expectedWindowId: Int = 0,
        expectedViewId: String = "",
        expectedClassName: String = "",
    ): Boolean {
        if (nodePackage == selfPackage) return false
        if (isPassword || !isEnabled || !isVisibleToUser) return false
        if (expectedPackage.isNotEmpty() && nodePackage != expectedPackage) return false
        if (expectedWindowId > 0 && liveWindowId > 0 && liveWindowId != expectedWindowId) return false
        if (expectedViewId.isNotBlank() && liveViewId != expectedViewId) return false
        if (expectedClassName.isNotBlank() && liveClassName != expectedClassName) return false
        return true
    }
}

/**
 * Core Android AccessibilityService providing:
 * - Bounded A11y tree snapshots respecting [ReadBudget] (deadlineMs / maxNodes / maxDepth).
 * - Monotonic [uiChangeCount] event stream driving `IdleWaiter`.
 * - Gesture dispatch (`click`, `longPress`, `drag`, `stroke`, `scroll`) bridged via `suspendCancellableCoroutine`.
 * - `ACTION_SET_TEXT` + readback, optional API 33+ IME `commitText`, and `ACTION_PASTE`.
 * - API 30+ `takeScreenshot` and API 34+ `takeScreenshotOfWindow` on caller-supplied background Executor.
 */
class AirCueAccessibilityService : AccessibilityService() {

    private val eventCounter = AtomicLong(0L)
    private val _lastUiEventNanos = AtomicLong(SystemClock.elapsedRealtimeNanos())
    val lastUiEventNanos: Long
        get() = _lastUiEventNanos.get()
    private val _uiChangeCount = MutableStateFlow(0L)
    val uiChangeCount: StateFlow<Long> = _uiChangeCount.asStateFlow()

    @Volatile
    private var lastActivityName: String = ""

    @Volatile
    private var lastPackageName: String = ""

    @Volatile
    private var lastWindowTitle: String = ""

    @Volatile
    private var lastPasswordFocus: Boolean = false

    @Volatile
    private var lastSecureFlag: Boolean = false

    private data class WindowPrivacyState(
        val windowId: Int,
        val type: Int = WindowPrivacyHelper.WINDOW_TYPE_APPLICATION,
        val packageName: String = "",
        val activityName: String = "",
        val windowTitle: String = "",
        val isActive: Boolean = false,
        val isSecure: Boolean = false,
        val isOpaqueNullRoot: Boolean = false,
        val hasPasswordFocus: Boolean = false,
        val riskPolicy: RiskPolicy = RiskPolicy.ALLOW,
    )

    private val windowPrivacyStates = ConcurrentHashMap<Int, WindowPrivacyState>()
    private val privacyStateLock = Any()
    private val pendingRecheckCallbacks = ConcurrentLinkedQueue<(Boolean) -> Unit>()
    private val recheckLock = Any()
    private var activeRecheckRunnable: Runnable? = null
    private val recheckEpoch = AtomicLong(0L)
    private val privacyCheckThread = HandlerThread("AirCueA11yPrivacy").apply { start() }
    private val privacyCheckHandler = Handler(privacyCheckThread.looper)
    private val gestureCallbackThread = HandlerThread("AirCueA11yGesture").apply { start() }
    private val gestureCallbackHandler = Handler(gestureCallbackThread.looper)
    private val passwordRecheckScheduled = AtomicBoolean(false)
    private val activeGestureToken = AtomicLong(0L)
    private val inFlightGestureDone = AtomicReference<CompletableDeferred<Unit>?>(null)
    private val activeGestureContinuations = ConcurrentHashMap<CancellableContinuation<Boolean>, () -> Unit>()
    private val geometryEpoch = AtomicLong(0L)
    @Volatile private var cachedScreenRectEpoch = Long.MIN_VALUE
    @Volatile private var cachedScreenRect: IntRect? = null
    @Volatile private var cachedRotation = -1
    @Volatile private var cachedDmWidth = -1
    @Volatile private var cachedDmHeight = -1
    private val displayListenerRegistered = AtomicBoolean(false)
    private val displayListener = object : DisplayManager.DisplayListener {
        override fun onDisplayAdded(displayId: Int) = Unit
        override fun onDisplayRemoved(displayId: Int) = Unit
        override fun onDisplayChanged(displayId: Int) {
            if (displayId != Display.DEFAULT_DISPLAY) return
            val dm = getSystemService(DisplayManager::class.java)
            val rot = runCatching { dm?.getDisplay(Display.DEFAULT_DISPLAY)?.rotation ?: -1 }.getOrDefault(-1)
            val metrics = resources.displayMetrics
            if (rot != cachedRotation || metrics.widthPixels != cachedDmWidth || metrics.heightPixels != cachedDmHeight) {
                invalidateGeometryCache()
            }
        }
    }

    @Volatile
    private var destroyed = false

    fun invalidateGeometryCache() {
        cachedScreenRect = null
        cachedScreenRectEpoch = Long.MIN_VALUE
        geometryEpoch.incrementAndGet()
    }

    private fun getCachedScreenRect(): IntRect {
        val curEpoch = geometryEpoch.get()
        val cached = cachedScreenRect
        if (cached != null && cachedScreenRectEpoch == curEpoch) {
            return cached
        }
        val wmBounds = runCatching {
            getSystemService(WindowManager::class.java)?.maximumWindowMetrics?.bounds
        }.getOrNull()
        val dm = resources.displayMetrics
        val rect = IntRect(
            0,
            0,
            (wmBounds?.width() ?: dm.widthPixels).coerceAtLeast(1),
            (wmBounds?.height() ?: dm.heightPixels).coerceAtLeast(1),
        )
        val rot = runCatching {
            getSystemService(DisplayManager::class.java)?.getDisplay(Display.DEFAULT_DISPLAY)?.rotation ?: -1
        }.getOrDefault(-1)
        cachedRotation = rot
        cachedDmWidth = dm.widthPixels
        cachedDmHeight = dm.heightPixels
        cachedScreenRect = rect
        cachedScreenRectEpoch = curEpoch
        return rect
    }

    data class ActiveWindowIdentity(val packageName: String, val windowId: Int)

    private fun isServiceAlive(): Boolean =
        !destroyed && ServiceRuntimeBridge.getAccessibility() === this

    private fun drainRecheckCallbacks(verified: Boolean) {
        while (true) {
            val cb = pendingRecheckCallbacks.poll() ?: break
            runCatching { cb.invoke(verified) }
        }
    }

    private fun abortAllActiveGestures() {
        val entries = activeGestureContinuations.entries.toList()
        for ((cont, abortAction) in entries) {
            activeGestureContinuations.remove(cont)
            runCatching { abortAction.invoke() }
            if (cont.isActive) {
                runCatching { cont.resume(false) }
            }
        }
    }

    private fun teardownPrivacyState() {
        destroyed = true
        if (displayListenerRegistered.compareAndSet(true, false)) {
            runCatching {
                getSystemService(DisplayManager::class.java)?.unregisterDisplayListener(displayListener)
            }
        }
        invalidateGeometryCache()
        synchronized(recheckLock) {
            recheckEpoch.incrementAndGet()
            activeRecheckRunnable?.let { privacyCheckHandler.removeCallbacks(it) }
            activeRecheckRunnable = null
            passwordRecheckScheduled.set(false)
        }
        privacyCheckHandler.removeCallbacksAndMessages(null)
        windowPrivacyStates.clear()
        activeGestureToken.incrementAndGet()
        abortAllActiveGestures()
        inFlightGestureDone.getAndSet(null)?.complete(Unit)
        drainRecheckCallbacks(verified = false)
    }

    override fun onServiceConnected() {
        super.onServiceConnected()
        destroyed = false
        invalidateGeometryCache()
        if (displayListenerRegistered.compareAndSet(false, true)) {
            runCatching {
                getSystemService(DisplayManager::class.java)?.registerDisplayListener(displayListener, privacyCheckHandler)
            }.onFailure {
                displayListenerRegistered.set(false)
            }
        }
        ServiceRuntimeBridge.attachAccessibility(this)
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        invalidateGeometryCache()
    }

    override fun onUnbind(intent: android.content.Intent?): Boolean {
        teardownPrivacyState()
        ServiceRuntimeBridge.detachAccessibility(this)
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        teardownPrivacyState()
        privacyCheckThread.quitSafely()
        gestureCallbackThread.quitSafely()
        ServiceRuntimeBridge.detachAccessibility(this)
        super.onDestroy()
    }

    override fun onInterrupt() {
        // No persistent speech queue owned inside AccessibilityService.
    }

    /**
     * Public hook allowing `ACTION_USER_PRESENT` unlock handler to trigger a fresh async privacy rescan.
     * Cancels any stale queued lockscreen task so it never piggybacks prematurely, requires at least one
     * `TYPE_APPLICATION` window for `verified = true`, and unconditionally invokes [onFinished] (A04 / N-C17-01).
     */
    fun requestPrivacyRecheckAsync(onFinished: ((verified: Boolean) -> Unit)? = null) {
        if (!isServiceAlive()) {
            onFinished?.invoke(false)
            return
        }
        if (onFinished != null) {
            pendingRecheckCallbacks.add(onFinished)
            // Cancel any pending stale lockscreen task and start a fresh 30ms unlock check (ADV-CODEX-He01).
            schedulePasswordFocusRecheck(attempt = 0, delayMs = 30L, forceReschedule = true, forceCallbackSync = true)
        } else {
            schedulePasswordFocusRecheck(attempt = 0, delayMs = 30L, forceReschedule = false, forceCallbackSync = false)
        }
    }

    /**
     * Marks cancellation without bumping [activeGestureToken] so an in-flight segmented stroke
     * can emit a clean `willContinue = false` lift if (and only if) no new gesture took over.
     */
    fun cancelActiveGestureToken() {
        // Intentionally leave activeGestureToken untouched; cancellation is signaled by gestureCancelEpoch.
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null || !isServiceAlive()) return
        val eventPkg = event.packageName?.toString().orEmpty()
        if (eventPkg == packageName) {
            return
        }
        val cls = event.className?.toString().orEmpty()
        // Ignore transient Toast events so they never overwrite active package/title or clear security flags.
        if (event.eventType == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED &&
            cls.contains("Toast", ignoreCase = true)
        ) {
            return
        }
        _lastUiEventNanos.set(SystemClock.elapsedRealtimeNanos())
        val count = eventCounter.incrementAndGet()
        _uiChangeCount.value = count

        val type = event.eventType
        val eventWindowId = event.windowId
        if (type == AccessibilityEvent.TYPE_VIEW_CLICKED ||
            type == AccessibilityEvent.TYPE_VIEW_TEXT_CHANGED
        ) {
            if (event.isPassword) {
                if (eventWindowId > 0) {
                    val prev = windowPrivacyStates[eventWindowId]
                    windowPrivacyStates[eventWindowId] = (prev ?: WindowPrivacyState(eventWindowId)).copy(
                        packageName = eventPkg.ifEmpty { prev?.packageName.orEmpty() },
                        hasPasswordFocus = true,
                    )
                }
                val wasPwd = lastPasswordFocus
                lastPasswordFocus = true
                if (!wasPwd && isServiceAlive()) {
                    windowSecurityCallback?.invoke(
                        lastPackageName,
                        lastActivityName,
                        lastWindowTitle,
                        true,
                        lastSecureFlag,
                    )
                }
            } else if (lastPasswordFocus) {
                // Re-verify off the event/audio hot path so password state never gets stuck true.
                schedulePasswordFocusRecheck()
            }
            return
        }

        if (type == AccessibilityEvent.TYPE_WINDOWS_CHANGED) {
            schedulePasswordFocusRecheck()
            return
        }

        if (type == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED ||
            type == AccessibilityEvent.TYPE_VIEW_FOCUSED
        ) {
            val eventWin = if (eventWindowId > 0) {
                runCatching { windows?.firstOrNull { it.id == eventWindowId } }.getOrNull()
            } else {
                null
            }
            // When eventWin is null for a positive windowId, verify against rootInActiveWindow before
            // treating it as the active foreground window (N-R1-03).
            val activeRootMatchesEventWin = if (eventWin == null && eventWindowId > 0) {
                val activeRoot = runCatching { rootInActiveWindow }.getOrNull()
                try {
                    activeRoot != null && activeRoot.windowId == eventWindowId
                } finally {
                    if (activeRoot != null) recycleQuietly(activeRoot)
                }
            } else {
                false
            }
            val isActiveWindow = when {
                eventWin != null -> eventWin.isActive
                eventWindowId > 0 -> activeRootMatchesEventWin
                else -> true
            }
            val hintSecure = detectSecureHint(event)

            if (!isActiveWindow) {
                val prev = windowPrivacyStates[eventWindowId]
                val winChanged = type == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED &&
                    ((eventPkg.isNotEmpty() && eventPkg != prev?.packageName.orEmpty()) ||
                        (cls.isNotEmpty() && cls != prev?.activityName.orEmpty()))
                val shouldResetSecure = type == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED &&
                    WindowPrivacyHelper.shouldClearWindowSecureOnStateChange(
                        eventWindowId = eventWindowId,
                        prevWindowId = prev?.windowId,
                        eventPackage = eventPkg,
                        prevPackage = prev?.packageName.orEmpty(),
                    )
                val nextSecure = if (shouldResetSecure) hintSecure else (prev?.isSecure == true || hintSecure)
                val nextPkg = eventPkg.ifEmpty { prev?.packageName.orEmpty() }
                val nextAct = if (type == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED && cls.isNotEmpty()) {
                    cls
                } else {
                    prev?.activityName.orEmpty()
                }
                val nextTitle = if (type == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) {
                    eventWin?.title?.toString()?.trim().orEmpty().ifEmpty {
                        if (winChanged) "" else prev?.windowTitle.orEmpty()
                    }
                } else {
                    prev?.windowTitle.orEmpty()
                }
                val nextPolicy = PasswordManagerBlocklist.evaluate(nextPkg, nextAct, nextTitle)
                windowPrivacyStates[eventWindowId] = WindowPrivacyState(
                    windowId = eventWindowId,
                    type = eventWin?.type ?: prev?.type ?: WindowPrivacyHelper.WINDOW_TYPE_APPLICATION,
                    packageName = nextPkg,
                    activityName = nextAct,
                    windowTitle = nextTitle,
                    isActive = false,
                    isSecure = nextSecure,
                    hasPasswordFocus = event.isPassword,
                    riskPolicy = nextPolicy,
                )
                val prevPwd = lastPasswordFocus
                val prevSecure = lastSecureFlag
                recomputePrivacySnapshot(
                    authoritativePwdWinId = if (event.isPassword) eventWindowId else null,
                    authoritativeHasPwd = if (event.isPassword) true else null,
                )
                if ((event.isPassword || nextSecure || nextPolicy == RiskPolicy.HARD_BLOCK ||
                        prevPwd != lastPasswordFocus || prevSecure != lastSecureFlag) &&
                    isServiceAlive()
                ) {
                    // Preserve active foreground metadata while escalating or clearing privacy state immediately.
                    windowSecurityCallback?.invoke(
                        if (nextPolicy == RiskPolicy.HARD_BLOCK) nextPkg else lastPackageName,
                        if (nextPolicy == RiskPolicy.HARD_BLOCK) nextAct else lastActivityName,
                        if (nextPolicy == RiskPolicy.HARD_BLOCK) nextTitle else lastWindowTitle,
                        lastPasswordFocus,
                        lastSecureFlag,
                    )
                }
                return
            }

            val prevPkg = lastPackageName
            val prevAct = lastActivityName
            val windowChanged = type == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED &&
                (eventPkg.isNotEmpty() && eventPkg != prevPkg ||
                    (cls.isNotEmpty() && cls != prevAct))
            if (eventPkg.isNotEmpty()) {
                lastPackageName = eventPkg
            }
            if (type == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) {
                if (cls.isNotEmpty()) lastActivityName = cls
                // Never copy arbitrary event.text into lastWindowTitle (prevents Toast/chat text poisoning blocklist).
                val windowTitle = runCatching {
                    (eventWin ?: windows?.firstOrNull { it.isActive && it.type == AccessibilityWindowInfo.TYPE_APPLICATION })
                        ?.title?.toString()?.trim().orEmpty()
                }.getOrDefault("")
                if (windowTitle.isNotEmpty()) {
                    lastWindowTitle = windowTitle
                } else if (windowChanged) {
                    lastWindowTitle = ""
                }
            }
            val (focusedWinId, focusedIsPwd) = queryFocusedPasswordState()
            val isPwd = event.isPassword || focusedIsPwd
            val prevWinState = if (eventWindowId > 0) windowPrivacyStates[eventWindowId] else null
            // Do not clear isSecure solely because an in-app Dialog/PopupWindow changed cls inside the same windowId.
            val shouldResetSecure = type == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED &&
                WindowPrivacyHelper.shouldClearWindowSecureOnStateChange(
                    eventWindowId = eventWindowId,
                    prevWindowId = prevWinState?.windowId,
                    eventPackage = eventPkg,
                    prevPackage = prevWinState?.packageName.orEmpty(),
                )
            val winSecure = if (shouldResetSecure) hintSecure else ((prevWinState?.isSecure == true) || hintSecure)
            val activePolicy = PasswordManagerBlocklist.evaluate(lastPackageName, lastActivityName, lastWindowTitle)
            if (eventWindowId > 0) {
                windowPrivacyStates[eventWindowId] = WindowPrivacyState(
                    windowId = eventWindowId,
                    type = eventWin?.type ?: WindowPrivacyHelper.WINDOW_TYPE_APPLICATION,
                    packageName = lastPackageName,
                    activityName = lastActivityName,
                    windowTitle = lastWindowTitle,
                    isActive = true,
                    isSecure = winSecure,
                    hasPasswordFocus = isPwd,
                    riskPolicy = activePolicy,
                )
            }
            val authWinId = if (event.isPassword) eventWindowId else focusedWinId
            recomputePrivacySnapshot(
                authoritativePwdWinId = authWinId,
                authoritativeHasPwd = isPwd,
            )

            if (isServiceAlive()) {
                windowSecurityCallback?.invoke(
                    lastPackageName,
                    lastActivityName,
                    lastWindowTitle,
                    lastPasswordFocus,
                    lastSecureFlag,
                )
            }
        }
    }

    private fun queryFocusedPasswordState(): Pair<Int, Boolean> = runCatching {
        val focused = findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
        if (focused != null) {
            try {
                focused.windowId to focused.isPassword
            } finally {
                recycleQuietly(focused)
            }
        } else {
            -1 to false
        }
    }.getOrDefault(-1 to false)

    /**
     * Single source of truth derivation for `lastPasswordFocus` and `lastSecureFlag`.
     * When `authoritativeHasPwd` is supplied from live `findFocus(FOCUS_INPUT)`, it overwrites
     * stale `hasPasswordFocus` flags across all cached windows so departing a password pane clears cleanly.
     */
    private fun recomputePrivacySnapshot(
        authoritativePwdWinId: Int? = null,
        authoritativeHasPwd: Boolean? = null,
    ) = synchronized(privacyStateLock) {
        if (authoritativeHasPwd != null) {
            val targetWinId = authoritativePwdWinId ?: -1
            for ((winId, state) in windowPrivacyStates) {
                val nextPwd = authoritativeHasPwd && winId == targetWinId
                if (state.hasPasswordFocus != nextPwd) {
                    windowPrivacyStates[winId] = state.copy(hasPasswordFocus = nextPwd)
                }
            }
            if (authoritativeHasPwd && targetWinId > 0) {
                val prev = windowPrivacyStates[targetWinId]
                windowPrivacyStates[targetWinId] = (prev ?: WindowPrivacyState(targetWinId)).copy(
                    hasPasswordFocus = true,
                )
            }
            lastPasswordFocus = authoritativeHasPwd
        } else {
            lastPasswordFocus = windowPrivacyStates.values.any { it.hasPasswordFocus }
        }
        lastSecureFlag = windowPrivacyStates.values.any { it.isSecure }
    }

    private fun schedulePasswordFocusRecheck(
        attempt: Int = 0,
        delayMs: Long = 30L,
        forceReschedule: Boolean = false,
        forceCallbackSync: Boolean = false,
    ) {
        if (!isServiceAlive()) {
            synchronized(recheckLock) {
                recheckEpoch.incrementAndGet()
                activeRecheckRunnable = null
                passwordRecheckScheduled.set(false)
            }
            drainRecheckCallbacks(verified = false)
            return
        }
        val myEpoch: Long
        val runnable: Runnable
        synchronized(recheckLock) {
            if (attempt == 0) {
                if (forceReschedule) {
                    activeRecheckRunnable?.let { privacyCheckHandler.removeCallbacks(it) }
                    activeRecheckRunnable = null
                    passwordRecheckScheduled.set(true)
                    myEpoch = recheckEpoch.incrementAndGet()
                } else {
                    if (!passwordRecheckScheduled.compareAndSet(false, true)) return
                    myEpoch = recheckEpoch.get()
                }
            } else {
                myEpoch = recheckEpoch.get()
            }
            runnable = Runnable {
                var retrying = false
                var verified = false
                var superseded = false
                try {
                    if (!isServiceAlive() || myEpoch != recheckEpoch.get()) {
                        superseded = true
                        return@Runnable
                    }
                    val liveWindows = runCatching { windows ?: emptyList() }.getOrDefault(emptyList())
                    val hasAppWindow = WindowPrivacyHelper.hasVerifiableAppWindow(liveWindows.map { it.type })
                    // Require at least one TYPE_APPLICATION window before trusting cleared password/app state;
                    // empty lists or SystemUI/keyguard exit windows retry up to 2 times (+120ms each).
                    if (!hasAppWindow) {
                        if (attempt < 2) {
                            retrying = true
                            schedulePasswordFocusRecheck(
                                attempt = attempt + 1,
                                delayMs = 120L,
                                forceReschedule = false,
                                forceCallbackSync = forceCallbackSync,
                            )
                        }
                        return@Runnable
                    }
                    verified = true
                    val liveIds = liveWindows.map { it.id }.toSet()
                    windowPrivacyStates.keys.retainAll(liveIds)
                    val (focusedWinId, focusedIsPwd) = queryFocusedPasswordState()
                    val prevPwd = lastPasswordFocus
                    val prevSecure = lastSecureFlag

                    var hardBlockWin: WindowPrivacyState? = null
                    var confirmWin: WindowPrivacyState? = null
                    var activeAppWin: WindowPrivacyState? = null
                    var focusedAppWin: WindowPrivacyState? = null
                    for (win in liveWindows) {
                        if (!isServiceAlive() || myEpoch != recheckEpoch.get()) {
                            superseded = true
                            return@Runnable
                        }
                        val root = runCatching { win.root }.getOrNull()
                        val cached = windowPrivacyStates[win.id]
                        val knownPkg = root?.packageName?.toString().orEmpty().ifEmpty { cached?.packageName.orEmpty() }
                        val winTitle = win.title?.toString()?.trim().orEmpty().ifEmpty { cached?.windowTitle.orEmpty() }
                        val hasRoot = root != null
                        if (root != null) recycleQuietly(root)
                        if (knownPkg == packageName) continue
                        val opaqueSecure = WindowPrivacyHelper.isOpaqueFocusedAppWindow(
                            windowType = win.type,
                            isFocused = win.isFocused,
                            hasRoot = hasRoot,
                            knownPackage = knownPkg,
                            selfPackage = packageName,
                        )
                        val winChanged = knownPkg.isNotEmpty() && knownPkg != cached?.packageName.orEmpty()
                        // Never overwrite activityName with win.root.className (View class like FrameLayout).
                        val preservedActivity = if (winChanged) "" else cached?.activityName.orEmpty()
                        // ADV-R2-He01: Clear transient null-root opaque flag once win.root returns non-null.
                        val nextSecure = opaqueSecure || (!winChanged && cached?.isSecure == true && !(hasRoot && cached.isOpaqueNullRoot))
                        val policy = PasswordManagerBlocklist.evaluate(knownPkg, preservedActivity, winTitle)
                        val updated = WindowPrivacyState(
                            windowId = win.id,
                            type = win.type,
                            packageName = knownPkg,
                            activityName = preservedActivity,
                            windowTitle = winTitle,
                            isActive = win.isActive,
                            isSecure = nextSecure,
                            isOpaqueNullRoot = opaqueSecure,
                            hasPasswordFocus = focusedIsPwd && win.id == focusedWinId,
                            riskPolicy = policy,
                        )
                        windowPrivacyStates[win.id] = updated
                        if (win.type == AccessibilityWindowInfo.TYPE_APPLICATION && knownPkg.isNotEmpty()) {
                            if (win.isActive && activeAppWin == null) activeAppWin = updated
                            if (win.isFocused && focusedAppWin == null) focusedAppWin = updated
                        }
                        if (policy == RiskPolicy.HARD_BLOCK && hardBlockWin == null) {
                            hardBlockWin = updated
                        } else if (win.type == AccessibilityWindowInfo.TYPE_APPLICATION &&
                            policy == RiskPolicy.CONFIRM_OR_PAUSE &&
                            confirmWin == null
                        ) {
                            confirmWin = updated
                        }
                    }

                    val livePrimary = activeAppWin ?: focusedAppWin
                    if (livePrimary != null && livePrimary.packageName.isNotEmpty()) {
                        val pkgChanged = livePrimary.packageName != lastPackageName
                        lastPackageName = livePrimary.packageName
                        if (livePrimary.activityName.isNotEmpty()) {
                            lastActivityName = livePrimary.activityName
                        } else if (pkgChanged) {
                            lastActivityName = ""
                        }
                        lastWindowTitle = livePrimary.windowTitle
                    }

                    recomputePrivacySnapshot(
                        authoritativePwdWinId = focusedWinId,
                        authoritativeHasPwd = focusedIsPwd,
                    )
                    if (!isServiceAlive() || myEpoch != recheckEpoch.get()) {
                        superseded = true
                        return@Runnable
                    }

                    val mustSync = forceCallbackSync || prevPwd != lastPasswordFocus || prevSecure != lastSecureFlag
                    when {
                        hardBlockWin != null -> {
                            windowSecurityCallback?.invoke(
                                hardBlockWin.packageName,
                                hardBlockWin.activityName,
                                hardBlockWin.windowTitle,
                                lastPasswordFocus,
                                lastSecureFlag,
                            )
                        }
                        confirmWin != null -> {
                            // ADV-R2-He04: Keep primary active foreground package metadata instead of overwriting with secondary split window.
                            windowSecurityCallback?.invoke(
                                lastPackageName,
                                lastActivityName,
                                lastWindowTitle,
                                lastPasswordFocus,
                                lastSecureFlag,
                            )
                        }
                        mustSync -> {
                            windowSecurityCallback?.invoke(
                                lastPackageName,
                                lastActivityName,
                                lastWindowTitle,
                                lastPasswordFocus,
                                lastSecureFlag,
                            )
                        }
                    }
                } finally {
                    if (!retrying && !superseded) {
                        synchronized(recheckLock) {
                            if (myEpoch == recheckEpoch.get()) {
                                activeRecheckRunnable = null
                                passwordRecheckScheduled.set(false)
                            }
                        }
                        if (myEpoch == recheckEpoch.get()) {
                            drainRecheckCallbacks(verified)
                        }
                    }
                }
            }
            activeRecheckRunnable = runnable
        }
        val posted = privacyCheckHandler.postDelayed(runnable, delayMs)
        if (!posted) {
            synchronized(recheckLock) {
                if (myEpoch == recheckEpoch.get()) {
                    activeRecheckRunnable = null
                    passwordRecheckScheduled.set(false)
                }
            }
            drainRecheckCallbacks(verified = false)
        }
    }

    fun snapshotWindow(budget: ReadBudget = ReadBudget()): WindowSnapshot? {
        val startMs = SystemClock.elapsedRealtime()
        val deadlineMs = startMs + budget.deadlineMs.coerceIn(20L, 1500L)
        val nodes = ArrayList<ScreenNode>(minOf(budget.maxNodes, 256))
        var truncated = false
        var activePkg = lastPackageName
        var activeTitle = lastWindowTitle
        var activeClass = lastActivityName
        var activeWindowId = -1

        val windowList = try {
            windows ?: emptyList()
        } catch (_: Exception) {
            emptyList()
        }
        if (windowList.isNotEmpty()) {
            val liveIds = windowList.map { it.id }.toSet()
            windowPrivacyStates.keys.retainAll(liveIds)
        }

        // Probe focused input once up front so per-window privacy metadata reflects live password focus.
        val rectBuf = Rect()
        var focusedWinId = -1
        val focusedPwd = try {
            val focused = findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
            if (focused != null) {
                try {
                    focusedWinId = focused.windowId
                    if (focused.isPassword) {
                        focused.getBoundsInScreen(rectBuf)
                        ScreenNode(
                            id = 256,
                            className = focused.className?.toString().orEmpty(),
                            text = "",
                            contentDescription = "",
                            viewId = focused.viewIdResourceName.orEmpty(),
                            bounds = IntRect(rectBuf.left, rectBuf.top, rectBuf.right, rectBuf.bottom),
                            clickable = focused.isClickable,
                            editable = focused.isEditable,
                            scrollable = focused.isScrollable,
                            focused = true,
                            isPassword = true,
                            windowId = focused.windowId,
                        )
                    } else {
                        null
                    }
                } finally {
                    recycleQuietly(focused)
                }
            } else {
                null
            }
        } catch (_: Exception) {
            null
        }
        recomputePrivacySnapshot(
            authoritativePwdWinId = focusedWinId,
            authoritativeHasPwd = focusedPwd != null,
        )

        // Prioritize active TYPE_APPLICATION window first, then other app windows / IME; inspect all for privacy.
        val sortedWindows = windowList.sortedBy { w ->
            when {
                w.type == AccessibilityWindowInfo.TYPE_APPLICATION && w.isActive -> 0
                w.type == AccessibilityWindowInfo.TYPE_APPLICATION -> 1
                w.type == AccessibilityWindowInfo.TYPE_INPUT_METHOD -> 2
                w.type == AccessibilityWindowInfo.TYPE_SYSTEM -> 4
                else -> 3
            }
        }

        val windowMetas = ArrayList<WindowPrivacyMetadata>(sortedWindows.size)
        val rootsToVisit = mutableListOf<Triple<Int, AccessibilityWindowInfo?, AccessibilityNodeInfo>>()
        for (win in sortedWindows) {
            val root = try {
                win.root
            } catch (_: Exception) {
                null
            }
            val cachedState = windowPrivacyStates[win.id]
            val rootPkg = root?.packageName?.toString().orEmpty().ifEmpty { cachedState?.packageName.orEmpty() }
            val isSelf = rootPkg == packageName
            if (isSelf) {
                if (root != null) recycleQuietly(root)
                continue
            }
            val winTitle = win.title?.toString().orEmpty().ifEmpty { cachedState?.windowTitle.orEmpty() }
            val rootClass = root?.className?.toString().orEmpty().ifEmpty { cachedState?.activityName.orEmpty() }
            val isFocusedPwdWin = focusedPwd != null && focusedWinId == win.id
            val winHasPwd = isFocusedPwdWin
            val opaqueSecure = WindowPrivacyHelper.isOpaqueFocusedAppWindow(
                windowType = win.type,
                isFocused = win.isFocused,
                hasRoot = root != null,
                knownPackage = rootPkg,
                selfPackage = packageName,
            )
            val winIsSecure = opaqueSecure || (cachedState?.isSecure == true)
            if (root != null || cachedState != null || winTitle.isNotEmpty() || opaqueSecure) {
                windowMetas += WindowPrivacyMetadata(
                    windowId = win.id,
                    type = win.type,
                    packageName = rootPkg,
                    title = winTitle,
                    className = rootClass,
                    isActive = win.isActive,
                    isSecure = winIsSecure,
                    hasPasswordFocus = winHasPwd,
                    riskPolicy = PasswordManagerBlocklist.evaluate(rootPkg, rootClass, winTitle),
                )
            }
            if (win.type == AccessibilityWindowInfo.TYPE_APPLICATION && win.isActive && activeWindowId == -1) {
                activeWindowId = win.id
                if (rootPkg.isNotEmpty()) activePkg = rootPkg
                if (winTitle.isNotEmpty()) activeTitle = winTitle
                activeClass = rootClass.ifEmpty { activeClass }
            }
            // Only collect node trees from the active TYPE_APPLICATION window (exclude split-screen secondary panes & IME).
            if (root != null && WindowPrivacyHelper.shouldTraverseWindowNodes(win.type, win.isActive, isSelf)) {
                rootsToVisit += Triple(win.id, win, root)
            } else if (root != null) {
                recycleQuietly(root)
            }
        }

        if (windowList.isEmpty() && rootsToVisit.isEmpty()) {
            val fallback = try {
                rootInActiveWindow
            } catch (_: Exception) {
                null
            }
            if (fallback != null && fallback.packageName?.toString() != packageName) {
                val fbPkg = fallback.packageName?.toString().orEmpty()
                val fbClass = fallback.className?.toString().orEmpty()
                activeWindowId = fallback.windowId
                activePkg = fbPkg.ifEmpty { activePkg }
                activeClass = fbClass.ifEmpty { activeClass }
                val cachedState = windowPrivacyStates[fallback.windowId]
                windowMetas += WindowPrivacyMetadata(
                    windowId = fallback.windowId,
                    type = AccessibilityWindowInfo.TYPE_APPLICATION,
                    packageName = fbPkg,
                    title = activeTitle,
                    className = fbClass,
                    isActive = true,
                    isSecure = (cachedState?.isSecure == true) || lastSecureFlag,
                    hasPasswordFocus = focusedPwd != null || (cachedState?.hasPasswordFocus == true),
                    riskPolicy = PasswordManagerBlocklist.evaluate(fbPkg, fbClass, activeTitle),
                )
                rootsToVisit += Triple(fallback.windowId, null, fallback)
            } else if (fallback != null) {
                recycleQuietly(fallback)
            }
        }

        val privacyEval = WindowPrivacyHelper.evaluateVisibleWindows(
            windows = windowMetas,
            fallbackGlobalSecure = if (windowMetas.isEmpty()) lastSecureFlag else false,
            fallbackGlobalPasswordFocus = if (windowMetas.isEmpty()) lastPasswordFocus else false,
        )
        val isSecure = privacyEval.shouldHardBlockFullFrame

        val screenRect = getCachedScreenRect()
        val labeledInteractiveBuf = ArrayList<ScreenNode>(160)
        val iconInteractiveBuf = ArrayList<ScreenNode>(80)
        val labelBuf = ArrayList<ScreenNode>(128)
        val maxLabeledInteractive = 180
        val maxIconInteractive = 80
        val maxLabels = 128
        var visitedCount = 0
        val clickActionId = AccessibilityNodeInfo.AccessibilityAction.ACTION_CLICK.id
        val imeEnterActionId = AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id

        data class BfsNodeEntry(
            val node: AccessibilityNodeInfo,
            val winId: Int,
            val depth: Int,
            val clickableAncestorBounds: IntRect?,
        )

        // BFS traversal (`ArrayDeque`) prevents deep top lists from starving bottom Tab/Pay/Confirm buttons.
        val queue = ArrayDeque<BfsNodeEntry>(64)
        for ((winId, _, root) in rootsToVisit) {
            queue.addLast(BfsNodeEntry(root, winId, 0, null))
        }
        try {
            while (queue.isNotEmpty()) {
                if (visitedCount >= budget.maxNodes ||
                    (labeledInteractiveBuf.size >= maxLabeledInteractive &&
                        iconInteractiveBuf.size >= maxIconInteractive &&
                        labelBuf.size >= maxLabels) ||
                    SystemClock.elapsedRealtime() >= deadlineMs
                ) {
                    truncated = true
                    break
                }
                val (node, winId, depth, parentClickableAncestorBounds) = queue.removeFirst()
                try {
                    if (depth > budget.maxDepth) {
                        truncated = true
                        continue
                    }
                    // Skip invisible subtrees immediately to eliminate wasted Binder IPC calls.
                    if (!node.isVisibleToUser) {
                        continue
                    }
                    visitedCount++
                    node.getBoundsInScreen(rectBuf)
                    val bounds = IntRect(rectBuf.left, rectBuf.top, rectBuf.right, rectBuf.bottom)
                    // Skip non-empty off-screen subtrees immediately, but still descend through empty-bounds wrappers.
                    if (!bounds.isEmpty && !bounds.intersects(screenRect)) {
                        continue
                    }
                    val nodeClass = node.className?.toString().orEmpty()
                    val isScrollable = node.isScrollable
                    val rawClickable = node.isClickable
                    val isLongClickable = node.isLongClickable
                    val isCheckable = node.isCheckable
                    val isEditable = node.isEditable
                    val isFocused = node.isFocused
                    val isPassword = node.isPassword
                    val actions = if (!rawClickable || isEditable) {
                        runCatching { node.actionList }.getOrNull()
                    } else {
                        null
                    }
                    val hasClickAction = rawClickable || actions?.any { it.id == clickActionId } == true
                    val isClickable = rawClickable || hasClickAction
                    val isInteractive = isClickable || isLongClickable || isCheckable ||
                        isEditable || isScrollable || isFocused || isPassword
                    val isScrollContainer = WindowPrivacyHelper.isScrollableContainer(nodeClass, isScrollable)
                    if (!bounds.isEmpty) {
                        val text = if (isPassword) "" else node.text?.toString().orEmpty()
                        var desc = if (isPassword) "" else node.contentDescription?.toString().orEmpty()
                        // Merge non-clickable descendant text into empty clickable containers (e.g. QQ/WeChat/Settings rows).
                        if (WindowPrivacyHelper.shouldMergeDescendantLabel(isPassword, isClickable, isLongClickable, isCheckable, text, desc)) {
                            val remainingBudget = (budget.maxNodes - visitedCount).coerceIn(0, 24)
                            if (remainingBudget > 0 && SystemClock.elapsedRealtime() < deadlineMs) {
                                val visitedCounter = IntArray(1)
                                desc = collectDescendantLabel(
                                    container = node,
                                    maxDepth = 3,
                                    maxSegments = 3,
                                    maxChars = 48,
                                    deadlineMs = deadlineMs,
                                    maxVisited = remainingBudget,
                                    visitedOut = visitedCounter,
                                )
                                visitedCount += visitedCounter[0]
                            }
                        }
                        // Lazy IPC reads: skip viewIdResourceName / hintText on non-interactive empty containers.
                        if (WindowPrivacyHelper.shouldReadExtraNodeMetadata(isInteractive, text, desc)) {
                            if (isInteractive) {
                                val hint = if (isEditable && !isPassword) node.hintText?.toString().orEmpty() else ""
                                val hasLabel = text.isNotBlank() || desc.isNotBlank() || hint.isNotBlank() ||
                                    isEditable || isFocused || isPassword
                                val targetBuf = if (hasLabel) labeledInteractiveBuf else iconInteractiveBuf
                                val cap = if (hasLabel) maxLabeledInteractive else maxIconInteractive
                                val iconSizeOk = hasLabel || isScrollable ||
                                    WindowPrivacyHelper.isReasonablePureIconBounds(bounds, screenRect.width, screenRect.height)
                                if (iconSizeOk && targetBuf.size < cap) {
                                    val viewId = node.viewIdResourceName.orEmpty()
                                    val hasImeEnter = isEditable && actions?.any { it.id == imeEnterActionId } == true
                                    targetBuf += ScreenNode(
                                        id = 0,
                                        className = nodeClass,
                                        text = text,
                                        contentDescription = desc,
                                        viewId = viewId,
                                        bounds = bounds,
                                        clickable = isClickable,
                                        editable = isEditable,
                                        scrollable = isScrollable,
                                        focused = isFocused,
                                        isPassword = isPassword,
                                        windowId = winId,
                                        isEnabled = node.isEnabled,
                                        hintText = hint,
                                        isMultiLine = if (isEditable) node.isMultiLine else false,
                                        supportsImeEnter = hasImeEnter,
                                        checked = node.isChecked,
                                        selected = node.isSelected,
                                        hasClickableAncestor = parentClickableAncestorBounds != null,
                                        clickableAncestorBounds = parentClickableAncestorBounds,
                                    )
                                }
                            } else if ((text.isNotBlank() || desc.isNotBlank()) && labelBuf.size < maxLabels) {
                                val viewId = node.viewIdResourceName.orEmpty()
                                labelBuf += ScreenNode(
                                    id = 0,
                                    className = nodeClass,
                                    text = text,
                                    contentDescription = desc,
                                    viewId = viewId,
                                    bounds = bounds,
                                    clickable = false,
                                    editable = false,
                                    scrollable = false,
                                    focused = false,
                                    isPassword = false,
                                    windowId = winId,
                                    isEnabled = node.isEnabled,
                                    hintText = "",
                                    checked = node.isChecked,
                                    selected = node.isSelected,
                                    hasClickableAncestor = parentClickableAncestorBounds != null,
                                    clickableAncestorBounds = parentClickableAncestorBounds,
                                )
                            }
                        }
                    }
                    if (depth < budget.maxDepth) {
                        // Reset clickable ancestor propagation at scrollable container boundaries so list items stay clean.
                        val nextAncestorBounds = when {
                            isScrollContainer -> null
                            isClickable && !bounds.isEmpty -> bounds
                            else -> parentClickableAncestorBounds
                        }
                        val childCount = node.childCount
                        for (i in 0 until childCount) {
                            if (visitedCount + queue.size >= budget.maxNodes ||
                                SystemClock.elapsedRealtime() >= deadlineMs
                            ) {
                                truncated = true
                                break
                            }
                            val child = try {
                                node.getChild(i)
                            } catch (_: Exception) {
                                null
                            } ?: continue
                            queue.addLast(BfsNodeEntry(child, winId, depth + 1, nextAncestorBounds))
                        }
                    } else if (node.childCount > 0) {
                        truncated = true
                    }
                } finally {
                    recycleQuietly(node)
                }
            }
        } finally {
            while (queue.isNotEmpty()) {
                recycleQuietly(queue.removeFirst().node)
            }
        }

        // Balanced 1..255 ID assignment: labeled interactive controls first, reserved label quota, then pure icons.
        nodes += WindowPrivacyHelper.selectBalancedNodes(
            labeledInteractive = labeledInteractiveBuf,
            labels = labelBuf,
            icons = iconInteractiveBuf,
            maxTotal = 255,
        )

        if (focusedPwd != null && nodes.none { it.isPassword && it.focused }) {
            nodes += focusedPwd
        }

        val signature = buildSignature(activePkg, activeTitle, activeWindowId, nodes)
        return WindowSnapshot(
            packageName = activePkg,
            activityName = activeClass,
            className = activeClass,
            title = activeTitle,
            windowId = activeWindowId,
            nodes = nodes,
            truncatedByBudget = truncated,
            timestampNanos = SystemClock.elapsedRealtimeNanos(),
            signature = signature,
            isSecureWindow = isSecure,
            hasConfirmOrPauseWindow = privacyEval.hasConfirmOrPauseWindow,
        )
    }

    fun currentSurface(): Triple<String, String, String> =
        Triple(lastPackageName, lastActivityName, lastWindowTitle)

    fun currentActiveWindowBounds(): IntRect? {
        val windowList = runCatching { windows ?: emptyList() }.getOrDefault(emptyList())
        val activeWin = windowList.firstOrNull {
            it.type == AccessibilityWindowInfo.TYPE_APPLICATION && it.isActive
        } ?: windowList.firstOrNull {
            it.type == AccessibilityWindowInfo.TYPE_APPLICATION && it.isFocused
        } ?: return null
        val root = runCatching { activeWin.root }.getOrNull()
        val isSelf = try {
            root?.packageName?.toString() == packageName
        } finally {
            if (root != null) recycleQuietly(root)
        }
        if (isSelf) return null
        val rect = Rect()
        runCatching { activeWin.getBoundsInScreen(rect) }.getOrNull() ?: return null
        val bounds = IntRect(rect.left, rect.top, rect.right, rect.bottom)
        return if (bounds.isEmpty) null else bounds
    }

    fun currentActiveWindowIdentity(): ActiveWindowIdentity? {
        val windowList = runCatching { windows ?: emptyList() }.getOrDefault(emptyList())
        val activeWin = windowList.firstOrNull {
            it.type == AccessibilityWindowInfo.TYPE_APPLICATION && it.isActive
        } ?: windowList.firstOrNull {
            it.type == AccessibilityWindowInfo.TYPE_APPLICATION && it.isFocused
        }
        if (activeWin != null) {
            val root = runCatching { activeWin.root }.getOrNull()
            val pkg = try {
                root?.packageName?.toString().orEmpty()
            } finally {
                if (root != null) recycleQuietly(root)
            }
            if (pkg.isEmpty() || pkg == packageName) return null
            return ActiveWindowIdentity(pkg, activeWin.id)
        }
        if (windowList.isNotEmpty()) {
            return null
        }
        val fallback = runCatching { rootInActiveWindow }.getOrNull() ?: return null
        return try {
            val pkg = fallback.packageName?.toString().orEmpty()
            if (pkg.isEmpty() || pkg == packageName) null
            else ActiveWindowIdentity(pkg, fallback.windowId)
        } finally {
            recycleQuietly(fallback)
        }
    }

    /** Zero Binder IPC cached password-focus signal for the 32ms audio hot path. */
    fun hasCachedPasswordFocus(): Boolean = lastPasswordFocus

    fun hasPasswordFocus(): Boolean = try {
        findFocus(AccessibilityNodeInfo.FOCUS_INPUT)?.let { node ->
            try {
                node.isPassword
            } finally {
                recycleQuietly(node)
            }
        } ?: lastPasswordFocus
    } catch (_: Exception) {
        lastPasswordFocus
    }

    fun isCurrentWindowLikelySecure(): Boolean = lastSecureFlag

    fun markSecureWindowDetected(secure: Boolean) {
        if (secure) {
            synchronized(privacyStateLock) {
                lastSecureFlag = true
            }
            return
        }
        // Only invoked on AccessibilityService.takeScreenshot() success (OS-enforced against FLAG_SECURE):
        // re-check live windows & authoritative password focus under privacyStateLock so we never race
        // with snapshotWindow() and prematurely clear lastSecureFlag on an active secure/password window.
        val liveWindows = runCatching { windows ?: emptyList() }.getOrDefault(emptyList())
        val (focusedWinId, focusedIsPwd) = queryFocusedPasswordState()
        val liveSecureWinIds = HashSet<Int>()
        for (win in liveWindows) {
            val root = runCatching { win.root }.getOrNull()
            val cached = windowPrivacyStates[win.id]
            val knownPkg = root?.packageName?.toString().orEmpty().ifEmpty { cached?.packageName.orEmpty() }
            val hasRoot = root != null
            if (root != null) recycleQuietly(root)
            if (knownPkg == packageName) continue
            val opaque = WindowPrivacyHelper.isOpaqueFocusedAppWindow(
                windowType = win.type,
                isFocused = win.isFocused,
                hasRoot = hasRoot,
                knownPackage = knownPkg,
                selfPackage = packageName,
            )
            val isSecureKb = cached?.activityName.orEmpty().contains("securekeyboard", ignoreCase = true) ||
                cached?.windowTitle.orEmpty().contains("securekeyboard", ignoreCase = true)
            if (opaque || isSecureKb) {
                liveSecureWinIds += win.id
            }
        }
        synchronized(privacyStateLock) {
            if (liveWindows.isNotEmpty()) {
                windowPrivacyStates.keys.retainAll(liveWindows.map { it.id }.toSet())
            }
            val canClear = WindowPrivacyHelper.shouldClearSecureFlagOnScreenshotSuccess(
                hasActiveSecureOrOpaqueWindow = liveSecureWinIds.isNotEmpty(),
                hasLivePasswordFocus = focusedIsPwd,
            )
            for ((winId, state) in windowPrivacyStates) {
                if (state.isSecure && canClear && winId !in liveSecureWinIds) {
                    windowPrivacyStates[winId] = state.copy(isSecure = false)
                }
            }
            recomputePrivacySnapshot(
                authoritativePwdWinId = focusedWinId,
                authoritativeHasPwd = focusedIsPwd,
            )
            if (liveSecureWinIds.isNotEmpty()) {
                lastSecureFlag = true
            }
        }
    }

    suspend fun dispatchClick(
        x: Int,
        y: Int,
        count: Int = 1,
        expectedCancelEpoch: Long = 0L,
        cancelEpochProvider: () -> Long = { 0L },
    ): Boolean {
        if (!isServiceAlive() || cancelEpochProvider() != expectedCancelEpoch) return false
        val myToken = activeGestureToken.incrementAndGet()
        inFlightGestureDone.get()?.let { prev ->
            withTimeoutOrNull(200L) { prev.await() }
        }
        if (!isServiceAlive() || cancelEpochProvider() != expectedCancelEpoch || activeGestureToken.get() != myToken) {
            return false
        }
        val myDone = CompletableDeferred<Unit>()
        inFlightGestureDone.set(myDone)
        val safeCount = count.coerceIn(1, 3)
        try {
            repeat(safeCount) { idx ->
                if (!isServiceAlive() || cancelEpochProvider() != expectedCancelEpoch || activeGestureToken.get() != myToken) {
                    return false
                }
                val path = Path().apply { moveTo(x.toFloat(), y.toFloat()) }
                val stroke = GestureDescription.StrokeDescription(path, 0L, 38L)
                val gesture = GestureDescription.Builder().addStroke(stroke).build()
                // A10: Abort remaining taps immediately if any tap fails or is cancelled.
                if (!dispatchGestureSuspend(gesture, expectedCancelEpoch, cancelEpochProvider, myToken, strokeTotalMs = 38L)) {
                    return false
                }
                if (idx < safeCount - 1) {
                    kotlinx.coroutines.delay(75L)
                }
            }
        } finally {
            myDone.complete(Unit)
            inFlightGestureDone.compareAndSet(myDone, null)
        }
        return true
    }

    suspend fun dispatchLongPress(
        x: Int,
        y: Int,
        durationMs: Int,
        expectedCancelEpoch: Long = 0L,
        cancelEpochProvider: () -> Long = { 0L },
    ): Boolean {
        val segments = SegmentedGesturePlanner.planLongPress(
            x = x.toFloat(),
            y = y.toFloat(),
            totalDurationMs = durationMs.coerceIn(400, 2500).toLong(),
        )
        return dispatchSegmentedGesture(segments, expectedCancelEpoch, cancelEpochProvider)
    }

    suspend fun dispatchDrag(
        fromX: Int,
        fromY: Int,
        toX: Int,
        toY: Int,
        durationMs: Int,
        expectedCancelEpoch: Long = 0L,
        cancelEpochProvider: () -> Long = { 0L },
    ): Boolean {
        val segments = SegmentedGesturePlanner.planDrag(
            fromX = fromX.toFloat(),
            fromY = fromY.toFloat(),
            toX = toX.toFloat(),
            toY = toY.toFloat(),
            totalDurationMs = durationMs.coerceIn(60, 5000).toLong(),
        )
        return dispatchSegmentedGesture(segments, expectedCancelEpoch, cancelEpochProvider)
    }

    suspend fun dispatchPhysicalStroke(
        points: List<Pair<Int, Int>>,
        durationMs: Int,
        expectedCancelEpoch: Long = 0L,
        cancelEpochProvider: () -> Long = { 0L },
    ): Boolean {
        if (points.size < 2) return false
        val segments = SegmentedGesturePlanner.planStroke(
            points = points.map { GesturePointF(it.first.toFloat(), it.second.toFloat()) },
            totalDurationMs = durationMs.coerceIn(60, 8000).toLong(),
        )
        return dispatchSegmentedGesture(segments, expectedCancelEpoch, cancelEpochProvider)
    }

    suspend fun dispatchStroke(
        points: List<ActionPoint>,
        durationMs: Int,
        expectedCancelEpoch: Long = 0L,
        cancelEpochProvider: () -> Long = { 0L },
        mapper: (ActionPoint) -> Pair<Int, Int>?,
    ): Boolean {
        if (points.size < 2) return false
        val mappedPoints = ArrayList<Pair<Int, Int>>(points.size)
        for (pt in points) {
            val mapped = mapper(pt) ?: return false
            mappedPoints += mapped
        }
        return dispatchPhysicalStroke(mappedPoints, durationMs, expectedCancelEpoch, cancelEpochProvider)
    }

    fun performGlobal(type: GlobalActionType): Boolean {
        val actionId = when (type) {
            GlobalActionType.BACK -> GLOBAL_ACTION_BACK
            GlobalActionType.HOME -> GLOBAL_ACTION_HOME
            GlobalActionType.RECENTS -> GLOBAL_ACTION_RECENTS
            GlobalActionType.NOTIFICATIONS -> GLOBAL_ACTION_NOTIFICATIONS
            GlobalActionType.QUICK_SETTINGS -> GLOBAL_ACTION_QUICK_SETTINGS
        }
        return performGlobalAction(actionId)
    }

    fun clickNode(target: ScreenNode, targetPackageName: String = ""): Boolean {
        val live = findLiveNode(target, targetPackageName) ?: return false
        return try {
            val ok = live.performAction(AccessibilityNodeInfo.ACTION_CLICK)
            if (!ok) {
                // Walk up at most 5 enabled, visible clickable ancestors; stop at scrollable container boundaries.
                var p = live.parent
                var depth = 0
                while (p != null && depth < 5) {
                    val pClass = p.className?.toString().orEmpty()
                    if (WindowPrivacyHelper.isScrollableContainer(pClass, p.isScrollable)) {
                        recycleQuietly(p)
                        return false
                    }
                    val canClick = p.isEnabled && p.isVisibleToUser &&
                        (p.isClickable || hasActionClick(p))
                    val clicked = canClick && p.performAction(AccessibilityNodeInfo.ACTION_CLICK)
                    val next = if (clicked) null else p.parent
                    recycleQuietly(p)
                    if (clicked) return true
                    p = next
                    depth++
                }
                if (p != null) recycleQuietly(p)
            }
            ok
        } finally {
            recycleQuietly(live)
        }
    }

    data class SetTextOutcome(val success: Boolean, val readback: String?)

    fun setTextOnFocused(
        text: String,
        expectedPkg: String = "",
        expectedWindowId: Int = 0,
        expectedViewId: String = "",
        expectedClassName: String = "",
    ): SetTextOutcome {
        val node = findFocusedEditableNode(expectedPkg, expectedWindowId, expectedViewId, expectedClassName)
            ?: return SetTextOutcome(false, null)
        return try {
            if (node.isPassword) return SetTextOutcome(false, null)
            val args = Bundle().apply {
                putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text)
            }
            val ok = node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
            node.refresh()
            val readback = node.text?.toString()
            SetTextOutcome(ok, readback)
        } finally {
            recycleQuietly(node)
        }
    }

    fun selectAllOnFocused(
        expectedPkg: String = "",
        expectedWindowId: Int = 0,
        expectedViewId: String = "",
        expectedClassName: String = "",
    ): Boolean {
        val node = findFocusedEditableNode(expectedPkg, expectedWindowId, expectedViewId, expectedClassName)
            ?: return false
        return try {
            val len = node.text?.length ?: 0
            val args = Bundle().apply {
                putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, 0)
                putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, len)
            }
            node.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, args)
        } finally {
            recycleQuietly(node)
        }
    }

    fun pasteOnFocused(
        expectedPkg: String = "",
        expectedWindowId: Int = 0,
        expectedViewId: String = "",
        expectedClassName: String = "",
    ): SetTextOutcome {
        val node = findFocusedEditableNode(expectedPkg, expectedWindowId, expectedViewId, expectedClassName)
            ?: return SetTextOutcome(false, null)
        return try {
            if (node.isPassword) return SetTextOutcome(false, null)
            val ok = node.performAction(AccessibilityNodeInfo.ACTION_PASTE)
            node.refresh()
            SetTextOutcome(ok, node.text?.toString())
        } finally {
            recycleQuietly(node)
        }
    }

    fun verifyLiveFocusedEditable(
        expectedPkg: String = "",
        expectedWindowId: Int = 0,
        expectedViewId: String = "",
        expectedClassName: String = "",
    ): Boolean {
        val node = findFocusedEditableNode(expectedPkg, expectedWindowId, expectedViewId, expectedClassName)
            ?: return false
        return try {
            true
        } finally {
            recycleQuietly(node)
        }
    }

    fun commitTextViaIme(
        text: String,
        expectedPkg: String = "",
        expectedWindowId: Int = 0,
        expectedViewId: String = "",
        expectedClassName: String = "",
    ): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return false
        if (!verifyLiveFocusedEditable(expectedPkg, expectedWindowId, expectedViewId, expectedClassName)) {
            return false
        }
        val ic = try {
            inputMethod?.currentInputConnection
        } catch (_: Exception) {
            null
        } ?: return false
        return try {
            ic.commitText(text, 1, null)
            true
        } catch (_: Exception) {
            false
        }
    }

    fun backspaceOnFocused(
        expectedPkg: String = "",
        expectedWindowId: Int = 0,
        expectedViewId: String = "",
        expectedClassName: String = "",
    ): Boolean {
        val node = findFocusedEditableNode(expectedPkg, expectedWindowId, expectedViewId, expectedClassName)
            ?: return false
        return try {
            if (node.isPassword) return false
            val cur = node.text?.toString().orEmpty()
            if (cur.isEmpty()) return true
            val rawStart = node.textSelectionStart
            val rawEnd = node.textSelectionEnd
            if (rawStart < 0) return false
            val start = rawStart.coerceIn(0, cur.length)
            val end = if (rawEnd >= start) rawEnd.coerceIn(start, cur.length) else start
            val newCursor: Int
            val updated = if (end > start) {
                newCursor = start
                cur.removeRange(start, end)
            } else if (start > 0) {
                val prevCp = cur.offsetByCodePoints(start, -1)
                newCursor = prevCp
                cur.removeRange(prevCp, start)
            } else {
                return false
            }
            val args = Bundle().apply {
                putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, updated)
            }
            val ok = node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
            if (ok) {
                val selArgs = Bundle().apply {
                    putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, newCursor)
                    putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, newCursor)
                }
                runCatching { node.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, selArgs) }
            }
            ok
        } finally {
            recycleQuietly(node)
        }
    }

    fun forwardDeleteOnFocused(
        expectedPkg: String = "",
        expectedWindowId: Int = 0,
        expectedViewId: String = "",
        expectedClassName: String = "",
    ): Boolean {
        val node = findFocusedEditableNode(expectedPkg, expectedWindowId, expectedViewId, expectedClassName)
            ?: return false
        return try {
            if (node.isPassword) return false
            val cur = node.text?.toString().orEmpty()
            if (cur.isEmpty()) return true
            val rawStart = node.textSelectionStart
            val rawEnd = node.textSelectionEnd
            if (rawStart < 0) return false
            val start = rawStart.coerceIn(0, cur.length)
            val end = if (rawEnd >= start) rawEnd.coerceIn(start, cur.length) else start
            val updated = if (end > start) {
                cur.removeRange(start, end)
            } else if (start < cur.length) {
                val nextCp = cur.offsetByCodePoints(start, 1)
                cur.removeRange(start, nextCp)
            } else {
                return false
            }
            val args = Bundle().apply {
                putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, updated)
            }
            val ok = node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
            if (ok) {
                val selArgs = Bundle().apply {
                    putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, start)
                    putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, start)
                }
                runCatching { node.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, selArgs) }
            }
            ok
        } finally {
            recycleQuietly(node)
        }
    }

    fun requestDisplayScreenshot(executor: Executor, callback: TakeScreenshotCallback) {
        takeScreenshot(Display.DEFAULT_DISPLAY, executor, callback)
    }

    fun requestWindowScreenshot(windowId: Int, executor: Executor, callback: TakeScreenshotCallback): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE && windowId >= 0) {
            takeScreenshotOfWindow(windowId, executor, callback)
            true
        } else {
            false
        }
    }

    fun refreshFocusedText(
        expectedPkg: String = "",
        expectedWindowId: Int = 0,
        expectedViewId: String = "",
        expectedClassName: String = "",
    ): String? {
        val node = findFocusedEditableNode(expectedPkg, expectedWindowId, expectedViewId, expectedClassName)
            ?: return null
        return try {
            node.refresh()
            node.text?.toString()
        } finally {
            recycleQuietly(node)
        }
    }

    fun performImeEnterOnFocused(
        expectedPkg: String = "",
        expectedWindowId: Int = 0,
        expectedViewId: String = "",
        expectedClassName: String = "",
    ): Boolean {
        if (!isServiceAlive() || hasPasswordFocus() || isCurrentWindowLikelySecure()) return false
        val node = findFocusedEditableNode(expectedPkg, expectedWindowId, expectedViewId, expectedClassName)
            ?: return false
        return try {
            if (node.isPassword) return false
            if (node.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id)) {
                return true
            }
            if (clickSiblingImeActionButton(node)) {
                return true
            }
            clickImeWindowActionKey()
        } finally {
            recycleQuietly(node)
        }
    }

    fun performTabForward(
        expectedPkg: String = "",
        expectedWindowId: Int = 0,
        expectedViewId: String = "",
        expectedClassName: String = "",
    ): Boolean {
        if (!isServiceAlive() || hasPasswordFocus() || isCurrentWindowLikelySecure()) return false
        val current = findFocusedEditableNode(expectedPkg, expectedWindowId, expectedViewId, expectedClassName)
            ?: run {
                val focused = runCatching { findFocus(AccessibilityNodeInfo.FOCUS_INPUT) }.getOrNull()
                    ?: return false
                val pkg = focused.packageName?.toString().orEmpty()
                val viewId = focused.viewIdResourceName.orEmpty()
                val cls = focused.className?.toString().orEmpty()
                if (pkg == packageName ||
                    focused.isPassword ||
                    !focused.isEnabled ||
                    !focused.isVisibleToUser ||
                    (expectedPkg.isNotEmpty() && pkg != expectedPkg) ||
                    (expectedWindowId > 0 && focused.windowId > 0 && focused.windowId != expectedWindowId) ||
                    (expectedViewId.isNotBlank() && viewId != expectedViewId) ||
                    (expectedClassName.isNotBlank() && cls != expectedClassName)
                ) {
                    recycleQuietly(focused)
                    return false
                }
                focused
            }
        return try {
            if (current.isPassword) return false
            val requiredPkg = expectedPkg.ifEmpty { current.packageName?.toString().orEmpty() }
            val next = runCatching { current.focusSearch(View.FOCUS_FORWARD) }.getOrNull()
                ?: return false
            try {
                val nextPkg = next.packageName?.toString().orEmpty()
                if (nextPkg.isEmpty() || nextPkg == packageName || next.isPassword || !next.isEnabled || !next.isVisibleToUser) {
                    return false
                }
                if (requiredPkg.isNotEmpty() && nextPkg != requiredPkg) {
                    return false
                }
                if (expectedWindowId > 0 && next.windowId > 0 && next.windowId != expectedWindowId) {
                    return false
                }
                return next.performAction(AccessibilityNodeInfo.ACTION_FOCUS)
            } finally {
                recycleQuietly(next)
            }
        } finally {
            recycleQuietly(current)
        }
    }

    private fun hasActionClick(node: AccessibilityNodeInfo): Boolean =
        runCatching {
            node.actionList?.any { it.id == AccessibilityNodeInfo.AccessibilityAction.ACTION_CLICK.id } == true
        }.getOrDefault(false)

    private fun collectDescendantLabel(
        container: AccessibilityNodeInfo,
        maxDepth: Int = 3,
        maxSegments: Int = 3,
        maxChars: Int = 48,
        deadlineMs: Long = Long.MAX_VALUE,
        maxVisited: Int = 24,
        visitedOut: IntArray? = null,
    ): String {
        val nodeCap = maxVisited.coerceAtMost(24)
        if (container.isPassword || nodeCap <= 0 || SystemClock.elapsedRealtime() >= deadlineMs) return ""
        val parts = ArrayList<String>(maxSegments)
        var totalLen = 0
        var visited = 0
        val queue = ArrayDeque<Pair<AccessibilityNodeInfo, Int>>(12)
        try {
            val initialCount = container.childCount
            for (i in 0 until initialCount) {
                if (visited + queue.size >= nodeCap || SystemClock.elapsedRealtime() >= deadlineMs) break
                val child = runCatching { container.getChild(i) }.getOrNull() ?: continue
                queue.addLast(child to 1)
            }
            while (queue.isNotEmpty() &&
                parts.size < maxSegments &&
                totalLen < maxChars &&
                visited < nodeCap &&
                SystemClock.elapsedRealtime() < deadlineMs
            ) {
                val (child, depth) = queue.removeFirst()
                visited++
                try {
                    if (child.isPassword) return ""
                    if (!child.isVisibleToUser) continue
                    val childClass = child.className?.toString().orEmpty()
                    // Stop descending at another clickable/editable/scrollable boundary; check cheaper flags before actionList IPC.
                    if (child.isClickable || child.isEditable ||
                        WindowPrivacyHelper.isScrollableContainer(childClass, child.isScrollable) ||
                        hasActionClick(child)
                    ) {
                        continue
                    }
                    val t = child.text?.toString()?.trim().orEmpty()
                    val d = child.contentDescription?.toString()?.trim().orEmpty()
                    val segment = t.ifEmpty { d }
                    if (segment.isNotEmpty() && parts.none { it == segment }) {
                        parts += segment
                        totalLen += segment.length + (if (parts.size > 1) 1 else 0)
                    }
                    if (depth < maxDepth && parts.size < maxSegments && totalLen < maxChars) {
                        val subCount = child.childCount
                        for (i in 0 until subCount) {
                            if (visited + queue.size >= nodeCap || SystemClock.elapsedRealtime() >= deadlineMs) break
                            val sub = runCatching { child.getChild(i) }.getOrNull() ?: continue
                            queue.addLast(sub to depth + 1)
                        }
                    }
                } finally {
                    recycleQuietly(child)
                }
            }
        } finally {
            visitedOut?.set(0, visited)
            while (queue.isNotEmpty()) {
                recycleQuietly(queue.removeFirst().first)
            }
        }
        return WindowPrivacyHelper.mergeDescendantSegments(parts, sawPasswordChild = false, maxChars = maxChars)
    }

    private fun clickSiblingImeActionButton(focusedNode: AccessibilityNodeInfo): Boolean {
        if (!isServiceAlive() || hasPasswordFocus() || isCurrentWindowLikelySecure() || focusedNode.isPassword) {
            return false
        }
        val focusedRect = Rect()
        focusedNode.getBoundsInScreen(focusedRect)
        val focusedIntRect = IntRect(focusedRect.left, focusedRect.top, focusedRect.right, focusedRect.bottom)
        if (focusedIntRect.isEmpty) return false
        val ancestor = runCatching { focusedNode.parent }.getOrNull() ?: return false
        return try {
            val ancClass = ancestor.className?.toString().orEmpty()
            if (WindowPrivacyHelper.isScrollableContainer(ancClass, ancestor.isScrollable)) {
                return false
            }
            val count = ancestor.childCount
            val sibRect = Rect()
            for (i in 0 until count) {
                val sib = runCatching { ancestor.getChild(i) }.getOrNull() ?: continue
                try {
                    if (!sib.isVisibleToUser || !sib.isEnabled || sib.isPassword || sib.isEditable) continue
                    sib.getBoundsInScreen(sibRect)
                    val sibIntRect = IntRect(sibRect.left, sibRect.top, sibRect.right, sibRect.bottom)
                    if (!WindowPrivacyHelper.isHorizontalSiblingSearchBounds(focusedIntRect, sibIntRect)) continue
                    if (!(sib.isClickable || hasActionClick(sib))) continue
                    val t = sib.text?.toString().orEmpty()
                    val d = sib.contentDescription?.toString().orEmpty()
                    // Only allow safe horizontal search/go siblings; never auto-click external send/confirm buttons.
                    if (WindowPrivacyHelper.isSafeSiblingSearchLabel(t, d) &&
                        !hasPasswordFocus() &&
                        !isCurrentWindowLikelySecure() &&
                        sib.performAction(AccessibilityNodeInfo.ACTION_CLICK)
                    ) {
                        return true
                    }
                } finally {
                    recycleQuietly(sib)
                }
            }
            false
        } finally {
            recycleQuietly(ancestor)
        }
    }

    private fun clickImeWindowActionKey(): Boolean {
        if (!isServiceAlive() || hasPasswordFocus() || isCurrentWindowLikelySecure()) return false
        val imeWin = runCatching {
            windows?.firstOrNull { it.type == AccessibilityWindowInfo.TYPE_INPUT_METHOD }
        }.getOrNull() ?: return false
        val root = runCatching { imeWin.root }.getOrNull() ?: return false
        val imeBounds = Rect()
        runCatching { imeWin.getBoundsInScreen(imeBounds) }
        val minActionX = if (imeBounds.width() > 0) imeBounds.left + (imeBounds.width() * 0.55f).toInt() else 0
        val minActionY = if (imeBounds.height() > 0) imeBounds.top + (imeBounds.height() * 0.45f).toInt() else 0
        val rectBuf = Rect()
        val deadline = SystemClock.elapsedRealtime() + 40L
        var visited = 0
        var bestNode: AccessibilityNodeInfo? = null
        var bestScore = Int.MIN_VALUE
        val queue = ArrayDeque<Pair<AccessibilityNodeInfo, Int>>(32)
        queue.addLast(root to 0)
        try {
            while (queue.isNotEmpty() && visited < 160 && SystemClock.elapsedRealtime() < deadline) {
                val (node, depth) = queue.removeFirst()
                visited++
                var keepNode = false
                try {
                    if (!node.isVisibleToUser) continue
                    if (node.isEnabled && !node.isPassword && (node.isClickable || hasActionClick(node))) {
                        val t = node.text?.toString().orEmpty()
                        val d = node.contentDescription?.toString().orEmpty()
                        // Restrict IME auto-click fallback strictly to safe search/go labels (never send/confirm/done/enter).
                        if (WindowPrivacyHelper.isSafeSiblingSearchLabel(t, d)) {
                            node.getBoundsInScreen(rectBuf)
                            if (rectBuf.centerX() >= minActionX && rectBuf.centerY() >= minActionY) {
                                val score = rectBuf.bottom + rectBuf.right
                                if (score > bestScore) {
                                    bestNode?.let { recycleQuietly(it) }
                                    bestNode = node
                                    bestScore = score
                                    keepNode = true
                                }
                            }
                        }
                    }
                    if (depth < 16) {
                        val count = node.childCount
                        for (i in 0 until count) {
                            if (visited + queue.size >= 160 || SystemClock.elapsedRealtime() >= deadline) break
                            val child = runCatching { node.getChild(i) }.getOrNull() ?: continue
                            queue.addLast(child to depth + 1)
                        }
                    }
                } finally {
                    if (!keepNode) recycleQuietly(node)
                }
            }
            val target = bestNode ?: return false
            if (!isServiceAlive() || hasPasswordFocus() || isCurrentWindowLikelySecure()) return false
            return target.performAction(AccessibilityNodeInfo.ACTION_CLICK)
        } finally {
            bestNode?.let { recycleQuietly(it) }
            while (queue.isNotEmpty()) {
                recycleQuietly(queue.removeFirst().first)
            }
        }
    }

    fun startActivityFromService(intent: android.content.Intent): Boolean = runCatching {
        startActivity(intent)
        true
    }.getOrDefault(false)

    private fun findFocusedEditableNode(
        expectedPkg: String = "",
        expectedWindowId: Int = 0,
        expectedViewId: String = "",
        expectedClassName: String = "",
    ): AccessibilityNodeInfo? {
        val direct = try {
            findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
        } catch (_: Exception) {
            null
        }
        if (direct != null) {
            val directPkg = direct.packageName?.toString().orEmpty()
            val directClass = direct.className?.toString().orEmpty()
            val directEditable = direct.isEditable || directClass.contains("EditText", true)
            val directValid = directEditable && WindowPrivacyHelper.matchesFocusedEditable(
                nodePackage = directPkg,
                selfPackage = packageName,
                isPassword = direct.isPassword,
                isEnabled = direct.isEnabled,
                isVisibleToUser = direct.isVisibleToUser,
                liveWindowId = direct.windowId,
                liveViewId = direct.viewIdResourceName.orEmpty(),
                liveClassName = directClass,
                expectedPackage = expectedPkg,
                expectedWindowId = expectedWindowId,
                expectedViewId = expectedViewId,
                expectedClassName = expectedClassName,
            )
            if (directValid) {
                return direct
            }
            recycleQuietly(direct)
        }
        // Fallback scan in active application window for custom editors that don't expose FOCUS_INPUT.
        val root = try {
            rootInActiveWindow
        } catch (_: Exception) {
            null
        } ?: return null
        val rootPkg = root.packageName?.toString().orEmpty()
        if (rootPkg == packageName ||
            (expectedPkg.isNotEmpty() && rootPkg != expectedPkg) ||
            (expectedWindowId > 0 && root.windowId > 0 && root.windowId != expectedWindowId)
        ) {
            recycleQuietly(root)
            return null
        }
        val deadline = SystemClock.elapsedRealtime() + 40L
        var visited = 0
        fun searchFocused(node: AccessibilityNodeInfo, depth: Int): AccessibilityNodeInfo? {
            if (depth > 32 || visited++ >= 120 || SystemClock.elapsedRealtime() >= deadline) return null
            if (!node.isVisibleToUser) return null
            val nodeClass = node.className?.toString().orEmpty()
            val nodeEditable = node.isEditable || nodeClass.contains("EditText", true)
            if (node.isFocused && nodeEditable &&
                WindowPrivacyHelper.matchesFocusedEditable(
                    nodePackage = node.packageName?.toString().orEmpty().ifEmpty { rootPkg },
                    selfPackage = packageName,
                    isPassword = node.isPassword,
                    isEnabled = node.isEnabled,
                    isVisibleToUser = node.isVisibleToUser,
                    liveWindowId = node.windowId.takeIf { it > 0 } ?: root.windowId,
                    liveViewId = node.viewIdResourceName.orEmpty(),
                    liveClassName = nodeClass,
                    expectedPackage = expectedPkg,
                    expectedWindowId = expectedWindowId,
                    expectedViewId = expectedViewId,
                    expectedClassName = expectedClassName,
                )
            ) {
                return node
            }
            for (i in 0 until node.childCount) {
                if (visited >= 120 || SystemClock.elapsedRealtime() >= deadline) break
                val child = try { node.getChild(i) } catch (_: Exception) { null } ?: continue
                val hit = searchFocused(child, depth + 1)
                if (hit != null) {
                    if (hit !== child) recycleQuietly(child)
                    return hit
                }
                recycleQuietly(child)
            }
            return null
        }
        return try {
            val found = searchFocused(root, 0)
            if (found !== root) recycleQuietly(root)
            found
        } catch (_: Exception) {
            recycleQuietly(root)
            null
        }
    }

    private fun findLiveNode(target: ScreenNode, targetPackageName: String): AccessibilityNodeInfo? {
        val rectBuf = Rect()
        val deadline = SystemClock.elapsedRealtime() + 120L
        val maxNodes = 1000
        val maxDepth = 60
        var visited = 0
        val expectedPkg = targetPackageName.ifEmpty { lastPackageName }
        val windowList = try {
            windows ?: emptyList()
        } catch (_: Exception) {
            emptyList()
        }
        val orderedWindows = windowList.sortedBy { w ->
            if (target.windowId > 0 && w.id == target.windowId) 0
            else if (w.type == AccessibilityWindowInfo.TYPE_APPLICATION && w.isActive) 1
            else 2
        }
        val boundsTolPx = maxOf(24, (10f * resources.displayMetrics.density).toInt())

        fun matchesCandidate(node: AccessibilityNodeInfo, winId: Int, rootPkg: String): Boolean {
            if (node.isPassword && !target.isPassword) return false
            if (!node.isVisibleToUser) return false
            node.getBoundsInScreen(rectBuf)
            val liveBounds = IntRect(rectBuf.left, rectBuf.top, rectBuf.right, rectBuf.bottom)
            val livePkg = node.packageName?.toString().orEmpty().ifEmpty { rootPkg }
            val liveClickable = node.isClickable || hasActionClick(node)
            val liveText = node.text?.toString().orEmpty()
            val liveRawDesc = node.contentDescription?.toString().orEmpty()
            if (WindowPrivacyHelper.matchesLiveNode(
                    targetWindowId = target.windowId,
                    liveWindowId = winId,
                    targetPackage = expectedPkg,
                    livePackage = livePkg,
                    targetClassName = target.className,
                    liveClassName = node.className?.toString().orEmpty(),
                    targetViewId = target.viewId,
                    liveViewId = node.viewIdResourceName.orEmpty(),
                    targetText = target.text,
                    liveText = liveText,
                    targetContentDesc = target.contentDescription,
                    liveContentDesc = liveRawDesc,
                    targetClickable = target.clickable,
                    liveClickable = liveClickable,
                    targetEditable = target.editable,
                    liveEditable = node.isEditable,
                    liveEnabled = node.isEnabled,
                    targetBounds = target.bounds,
                    liveBounds = liveBounds,
                    boundsTolerancePx = boundsTolPx,
                )
            ) {
                return true
            }
            // Support containers whose snapshot contentDescription was merged from non-clickable descendants.
            if (target.text.isBlank() && target.contentDescription.isNotBlank() &&
                WindowPrivacyHelper.shouldMergeDescendantLabel(
                    isPassword = node.isPassword,
                    isClickable = liveClickable,
                    isLongClickable = node.isLongClickable,
                    isCheckable = node.isCheckable,
                    text = liveText,
                    contentDesc = liveRawDesc,
                ) &&
                WindowPrivacyHelper.matchesLiveNode(
                    targetWindowId = target.windowId,
                    liveWindowId = winId,
                    targetPackage = expectedPkg,
                    livePackage = livePkg,
                    targetClassName = target.className,
                    liveClassName = node.className?.toString().orEmpty(),
                    targetViewId = target.viewId,
                    liveViewId = node.viewIdResourceName.orEmpty(),
                    targetText = "",
                    liveText = "",
                    targetContentDesc = "",
                    liveContentDesc = "",
                    targetClickable = target.clickable,
                    liveClickable = liveClickable,
                    targetEditable = target.editable,
                    liveEditable = node.isEditable,
                    liveEnabled = node.isEnabled,
                    targetBounds = target.bounds,
                    liveBounds = liveBounds,
                    boundsTolerancePx = boundsTolPx,
                )
            ) {
                val visitedCounter = IntArray(1)
                val mergedDesc = collectDescendantLabel(
                    container = node,
                    maxDepth = 3,
                    maxSegments = 3,
                    maxChars = 48,
                    deadlineMs = deadline,
                    maxVisited = (maxNodes - visited).coerceIn(0, 24),
                    visitedOut = visitedCounter,
                )
                visited += visitedCounter[0]
                if (mergedDesc.isNotBlank() &&
                    WindowPrivacyHelper.textsMatchNormalized(target.contentDescription, mergedDesc)
                ) {
                    return true
                }
            }
            return false
        }

        fun checkFastList(
            candidates: List<AccessibilityNodeInfo>?,
            winId: Int,
            rootPkg: String,
        ): AccessibilityNodeInfo? {
            if (candidates.isNullOrEmpty()) return null
            var match: AccessibilityNodeInfo? = null
            var idx = 0
            try {
                while (idx < candidates.size) {
                    val cand = candidates[idx]
                    var kept = false
                    try {
                        if (match == null &&
                            SystemClock.elapsedRealtime() < deadline &&
                            matchesCandidate(cand, winId, rootPkg)
                        ) {
                            match = cand
                            kept = true
                        }
                    } finally {
                        if (!kept) recycleQuietly(cand)
                        idx++
                    }
                }
                return match
            } finally {
                while (idx < candidates.size) {
                    recycleQuietly(candidates[idx++])
                }
            }
        }

        fun searchWindow(root: AccessibilityNodeInfo, winId: Int, rootPkg: String): AccessibilityNodeInfo? {
            // Fast path 1: viewId lookup
            if (target.viewId.isNotBlank()) {
                val byId = runCatching { root.findAccessibilityNodeInfosByViewId(target.viewId) }.getOrNull()
                checkFastList(byId, winId, rootPkg)?.let { return it }
            }
            // Fast path 2: text lookup (trimmed, plus badge-stripped query if different)
            val trimmed = target.text.trim()
            if (trimmed.isNotBlank()) {
                val byText = runCatching { root.findAccessibilityNodeInfosByText(trimmed) }.getOrNull()
                checkFastList(byText, winId, rootPkg)?.let { return it }
                val stripped = WindowPrivacyHelper.stripTrailingBadge(trimmed)
                if (stripped.isNotBlank() && stripped != trimmed) {
                    val byStripped = runCatching { root.findAccessibilityNodeInfosByText(stripped) }.getOrNull()
                    checkFastList(byStripped, winId, rootPkg)?.let { return it }
                }
            }
            // Fallback: BFS matching snapshotWindow's breadth-first order and 1000-node budget.
            val queue = ArrayDeque<Pair<AccessibilityNodeInfo, Int>>(64)
            queue.addLast(root to 0)
            try {
                while (queue.isNotEmpty() && visited < maxNodes && SystemClock.elapsedRealtime() < deadline) {
                    val (node, depth) = queue.removeFirst()
                    visited++
                    var keepNode = false
                    try {
                        if (depth > maxDepth || !node.isVisibleToUser) continue
                        if (matchesCandidate(node, winId, rootPkg)) {
                            keepNode = true
                            return node
                        }
                        if (depth < maxDepth) {
                            val count = node.childCount
                            for (i in 0 until count) {
                                if (visited + queue.size >= maxNodes || SystemClock.elapsedRealtime() >= deadline) break
                                val child = runCatching { node.getChild(i) }.getOrNull() ?: continue
                                queue.addLast(child to depth + 1)
                            }
                        }
                    } finally {
                        if (!keepNode && node !== root) recycleQuietly(node)
                    }
                }
                return null
            } finally {
                while (queue.isNotEmpty()) {
                    val pending = queue.removeFirst().first
                    if (pending !== root) recycleQuietly(pending)
                }
            }
        }

        if (orderedWindows.isEmpty()) {
            val fallback = try { rootInActiveWindow } catch (_: Exception) { null } ?: return null
            val fbPkg = fallback.packageName?.toString().orEmpty()
            if (fbPkg == packageName ||
                (expectedPkg.isNotEmpty() && fbPkg != expectedPkg) ||
                (target.windowId > 0 && fallback.windowId != target.windowId)
            ) {
                recycleQuietly(fallback)
                return null
            }
            val hit = searchWindow(fallback, fallback.windowId, fbPkg)
            if (hit !== fallback) recycleQuietly(fallback)
            return hit
        }
        for (win in orderedWindows) {
            if (target.windowId > 0 && win.id != target.windowId) {
                continue
            }
            if (target.windowId <= 0 && (win.type != AccessibilityWindowInfo.TYPE_APPLICATION || !win.isActive)) {
                continue
            }
            val root = try { win.root } catch (_: Exception) { null } ?: continue
            val rootPkg = root.packageName?.toString().orEmpty()
            if (rootPkg == packageName || (expectedPkg.isNotEmpty() && rootPkg != expectedPkg)) {
                recycleQuietly(root)
                continue
            }
            val hit = searchWindow(root, win.id, rootPkg)
            if (hit != null) {
                if (hit !== root) recycleQuietly(root)
                return hit
            }
            recycleQuietly(root)
            if (visited >= maxNodes || SystemClock.elapsedRealtime() >= deadline) break
        }
        return null
    }

    private fun buildSegmentPath(seg: GestureSegment): Path = Path().apply {
        val first = seg.points.first()
        moveTo(first.x, first.y)
        for (i in 1 until seg.points.size) {
            val pt = seg.points[i]
            lineTo(pt.x, pt.y)
        }
    }

    private suspend fun dispatchSegmentedGesture(
        segments: List<GestureSegment>,
        expectedCancelEpoch: Long,
        cancelEpochProvider: () -> Long,
    ): Boolean {
        if (!isServiceAlive() || segments.isEmpty()) return false
        if (cancelEpochProvider() != expectedCancelEpoch) return false

        val myToken = activeGestureToken.incrementAndGet()
        // Wait briefly for the previous gesture sequence to settle without sending any competing lift stroke (ADV-He01).
        inFlightGestureDone.get()?.let { prev ->
            withTimeoutOrNull(200L) { prev.await() }
        }
        if (!isServiceAlive() || cancelEpochProvider() != expectedCancelEpoch || activeGestureToken.get() != myToken) {
            return false
        }
        val myDone = CompletableDeferred<Unit>()
        inFlightGestureDone.set(myDone)
        val timeoutMs = segments.sumOf { it.durationMs.coerceAtLeast(0L) } + 1500L
        val heldStrokeRef = AtomicReference<Pair<GestureDescription.StrokeDescription, GesturePointF>?>(null)
        val liftDispatched = AtomicBoolean(false)

        fun dispatchLiftIfHeld(onSettled: () -> Unit): Boolean {
            if (activeGestureToken.get() != myToken || !isServiceAlive()) return false
            val held = heldStrokeRef.get() ?: return false
            if (!liftDispatched.compareAndSet(false, true)) return false
            val liftPath = Path().apply { moveTo(held.second.x, held.second.y) }
            val liftStroke = runCatching {
                held.first.continueStroke(liftPath, 0L, 10L, false)
            }.getOrNull()
            if (liftStroke == null) {
                liftDispatched.set(false)
                return false
            }
            val liftGesture = GestureDescription.Builder().addStroke(liftStroke).build()
            val accepted = runCatching {
                dispatchGesture(
                    liftGesture,
                    object : GestureResultCallback() {
                        override fun onCompleted(gd: GestureDescription?) {
                            heldStrokeRef.set(null)
                            onSettled()
                        }

                        override fun onCancelled(gd: GestureDescription?) {
                            heldStrokeRef.set(null)
                            onSettled()
                        }
                    },
                    gestureCallbackHandler,
                )
            }.getOrDefault(false)
            if (!accepted) {
                liftDispatched.set(false)
            } else {
                heldStrokeRef.set(null)
            }
            return accepted
        }

        return try {
            val completedResult = withTimeoutOrNull(timeoutMs) {
                suspendCancellableCoroutine { cont ->
                    val coroutineCancelled = AtomicBoolean(false)
                    val finished = AtomicBoolean(false)

                    fun complete(result: Boolean) {
                        if (finished.compareAndSet(false, true)) {
                            activeGestureContinuations.remove(cont)
                            if (cont.isActive) cont.resume(result)
                        }
                    }

                    fun isCancelledNow(): Boolean =
                        !isServiceAlive() ||
                            coroutineCancelled.get() ||
                            cancelEpochProvider() != expectedCancelEpoch ||
                            activeGestureToken.get() != myToken

                    activeGestureContinuations[cont] = {
                        coroutineCancelled.set(true)
                        complete(false)
                    }
                    cont.invokeOnCancellation {
                        coroutineCancelled.set(true)
                        activeGestureContinuations.remove(cont)
                    }

                    fun dispatchSegment(index: Int, prevStroke: GestureDescription.StrokeDescription?) {
                        val seg = segments[index]
                        if (isCancelledNow()) {
                            if (dispatchLiftIfHeld { complete(false) }) return
                            complete(false)
                            return
                        }
                        val path = buildSegmentPath(seg)
                        val stroke = runCatching {
                            if (prevStroke == null) {
                                GestureDescription.StrokeDescription(path, 0L, seg.durationMs, seg.willContinue)
                            } else {
                                prevStroke.continueStroke(path, 0L, seg.durationMs, seg.willContinue)
                            }
                        }.getOrNull()
                        if (stroke == null) {
                            if (dispatchLiftIfHeld { complete(false) }) return
                            complete(false)
                            return
                        }
                        val gesture = GestureDescription.Builder().addStroke(stroke).build()
                        if (seg.willContinue) {
                            heldStrokeRef.set(stroke to seg.points.last())
                        } else {
                            heldStrokeRef.set(null)
                        }
                        val accepted = try {
                            dispatchGesture(
                                gesture,
                                object : GestureResultCallback() {
                                    override fun onCompleted(gestureDescription: GestureDescription?) {
                                        if (!seg.willContinue) {
                                            heldStrokeRef.set(null)
                                            complete(!isCancelledNow())
                                            return
                                        }
                                        if (isCancelledNow()) {
                                            // ADV-R2-He02: Emit a clean lift ONLY when cancelled without a newer gesture taking over.
                                            if (dispatchLiftIfHeld { complete(false) }) return
                                            complete(false)
                                            return
                                        }
                                        dispatchSegment(index + 1, stroke)
                                    }

                                    override fun onCancelled(gestureDescription: GestureDescription?) {
                                        heldStrokeRef.set(null)
                                        complete(false)
                                    }
                                },
                                gestureCallbackHandler,
                            )
                        } catch (_: Exception) {
                            false
                        }
                        if (!accepted) {
                            heldStrokeRef.set(null)
                            complete(false)
                        }
                    }

                    dispatchSegment(0, null)
                }
            }
            completedResult ?: false
        } finally {
            // Hold inFlightGestureDone until any safe lift callback finishes (or bounded fallback elapses),
            // covering both timeout and outer coroutine cancellation.
            if (heldStrokeRef.get() != null &&
                activeGestureToken.get() == myToken &&
                isServiceAlive()
            ) {
                val liftDone = CompletableDeferred<Unit>()
                if (dispatchLiftIfHeld { liftDone.complete(Unit) }) {
                    withContext(NonCancellable) {
                        withTimeoutOrNull(250L) { liftDone.await() }
                    }
                }
            }
            myDone.complete(Unit)
            inFlightGestureDone.compareAndSet(myDone, null)
        }
    }

    private suspend fun dispatchGestureSuspend(
        gesture: GestureDescription,
        expectedCancelEpoch: Long = 0L,
        cancelEpochProvider: () -> Long = { 0L },
        expectedToken: Long? = null,
        strokeTotalMs: Long = 100L,
    ): Boolean {
        if (!isServiceAlive()) return false
        val timeoutMs = strokeTotalMs.coerceAtLeast(0L) + 1500L
        return withTimeoutOrNull(timeoutMs) {
            suspendCancellableCoroutine { cont ->
                val finished = AtomicBoolean(false)

                fun finish(result: Boolean) {
                    if (finished.compareAndSet(false, true)) {
                        activeGestureContinuations.remove(cont)
                        if (cont.isActive) cont.resume(result)
                    }
                }

                activeGestureContinuations[cont] = { finish(false) }
                cont.invokeOnCancellation {
                    finished.set(true)
                    activeGestureContinuations.remove(cont)
                }
                if (!isServiceAlive()) {
                    finish(false)
                    return@suspendCancellableCoroutine
                }
                val accepted = try {
                    dispatchGesture(
                        gesture,
                        object : GestureResultCallback() {
                            override fun onCompleted(gestureDescription: GestureDescription?) {
                                val stillValid = isServiceAlive() &&
                                    cancelEpochProvider() == expectedCancelEpoch &&
                                    (expectedToken == null || activeGestureToken.get() == expectedToken)
                                finish(stillValid)
                            }

                            override fun onCancelled(gestureDescription: GestureDescription?) {
                                finish(false)
                            }
                        },
                        gestureCallbackHandler,
                    )
                } catch (_: Exception) {
                    false
                }
                if (!accepted) {
                    finish(false)
                }
            }
        } ?: false
    }

    private fun detectSecureHint(event: AccessibilityEvent): Boolean {
        val cls = event.className?.toString().orEmpty().lowercase()
        // Only trust secure keyboard window classes here; arbitrary event.text substrings caused permanent deadlocks.
        return cls.contains("securekeyboard")
    }

    private fun buildSignature(pkg: String, title: String, windowId: Int, nodes: List<ScreenNode>): String {
        val md = MessageDigest.getInstance("SHA-256")
        md.update(pkg.toByteArray(Charsets.UTF_8))
        md.update(0)
        md.update(title.toByteArray(Charsets.UTF_8))
        md.update(0)
        md.update(windowId.toString().toByteArray(Charsets.UTF_8))
        val limit = minOf(nodes.size, 32)
        for (i in 0 until limit) {
            val n = nodes[i]
            md.update(n.className.toByteArray(Charsets.UTF_8))
            md.update(n.viewId.toByteArray(Charsets.UTF_8))
            md.update(n.text.take(24).toByteArray(Charsets.UTF_8))
            md.update("${n.bounds.centerX},${n.bounds.centerY}".toByteArray(Charsets.UTF_8))
        }
        // Cover checked/selected/focused/enabled states for ALL visible interactive nodes (not just first 32).
        md.update(1.toByte())
        for (n in nodes) {
            if (n.clickable || n.editable || n.scrollable || n.focused || n.checked || n.selected || n.isPassword) {
                md.update(n.viewId.toByteArray(Charsets.UTF_8))
                md.update((if (n.checked) 1 else 0).toByte())
                md.update((if (n.selected) 1 else 0).toByte())
                md.update((if (n.focused) 1 else 0).toByte())
                md.update((if (n.isEnabled) 1 else 0).toByte())
                md.update(n.text.take(16).toByteArray(Charsets.UTF_8))
                md.update(n.contentDescription.take(16).toByteArray(Charsets.UTF_8))
                md.update("${n.bounds.left},${n.bounds.top}".toByteArray(Charsets.UTF_8))
            }
        }
        val d = md.digest()
        val sb = StringBuilder(16)
        for (i in 0 until 8) {
            val v = d[i].toInt() and 0xFF
            sb.append("0123456789abcdef"[v ushr 4]).append("0123456789abcdef"[v and 0x0F])
        }
        return sb.toString()
    }

    private fun recycleQuietly(node: AccessibilityNodeInfo) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            @Suppress("DEPRECATION")
            runCatching { node.recycle() }
        }
    }

    companion object {
        @Volatile
        var windowSecurityCallback: ((
            packageName: String,
            activityName: String,
            windowTitle: String,
            isPassword: Boolean,
            isSecure: Boolean,
        ) -> Unit)? = null
    }
}
