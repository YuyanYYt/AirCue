package com.aircue.android.service

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.graphics.Path
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.view.Display
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import com.aircue.android.safety.ActionPoint
import com.aircue.android.safety.GlobalActionType
import com.aircue.android.safety.IntRect
import com.aircue.android.safety.PasswordManagerBlocklist
import com.aircue.android.safety.ReadBudget
import com.aircue.android.safety.RiskPolicy
import com.aircue.android.safety.ScreenNode
import com.aircue.android.safety.WindowSnapshot
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.suspendCancellableCoroutine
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
            if (targetText.isNotEmpty() && liveText != targetText) return false
            if (targetContentDesc.isNotEmpty() && liveContentDesc != targetContentDesc) return false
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
    private val passwordRecheckScheduled = AtomicBoolean(false)
    private val activeGestureToken = AtomicLong(0L)
    private val inFlightGestureDone = AtomicReference<CompletableDeferred<Unit>?>(null)

    @Volatile
    private var destroyed = false

    data class ActiveWindowIdentity(val packageName: String, val windowId: Int)

    private fun isServiceAlive(): Boolean =
        !destroyed && ServiceRuntimeBridge.getAccessibility() === this

    private fun drainRecheckCallbacks(verified: Boolean) {
        while (true) {
            val cb = pendingRecheckCallbacks.poll() ?: break
            runCatching { cb.invoke(verified) }
        }
    }

    private fun teardownPrivacyState() {
        destroyed = true
        synchronized(recheckLock) {
            recheckEpoch.incrementAndGet()
            activeRecheckRunnable?.let { privacyCheckHandler.removeCallbacks(it) }
            activeRecheckRunnable = null
            passwordRecheckScheduled.set(false)
        }
        privacyCheckHandler.removeCallbacksAndMessages(null)
        windowPrivacyStates.clear()
        activeGestureToken.incrementAndGet()
        inFlightGestureDone.getAndSet(null)?.complete(Unit)
        drainRecheckCallbacks(verified = false)
    }

    override fun onServiceConnected() {
        super.onServiceConnected()
        destroyed = false
        ServiceRuntimeBridge.attachAccessibility(this)
    }

    override fun onUnbind(intent: android.content.Intent?): Boolean {
        teardownPrivacyState()
        ServiceRuntimeBridge.detachAccessibility(this)
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        teardownPrivacyState()
        privacyCheckThread.quitSafely()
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
                val nextSecure = if (winChanged) hintSecure else (prev?.isSecure == true || hintSecure)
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
            // Never latch based on arbitrary text; clear on window change so transient secure flags cannot deadlock.
            val winSecure = if (windowChanged) hintSecure else ((prevWinState?.isSecure == true) || hintSecure)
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
                        val rootClass = root?.className?.toString().orEmpty().ifEmpty { cached?.activityName.orEmpty() }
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
                        // ADV-R2-He01: Clear transient null-root opaque flag once win.root returns non-null.
                        val nextSecure = opaqueSecure || (!winChanged && cached?.isSecure == true && !(hasRoot && cached.isOpaqueNullRoot))
                        val policy = PasswordManagerBlocklist.evaluate(knownPkg, rootClass, winTitle)
                        val updated = WindowPrivacyState(
                            windowId = win.id,
                            type = win.type,
                            packageName = knownPkg,
                            activityName = rootClass,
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
                        lastPackageName = livePrimary.packageName
                        if (livePrimary.activityName.isNotEmpty()) lastActivityName = livePrimary.activityName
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

        val wmBounds = runCatching {
            getSystemService(WindowManager::class.java)?.maximumWindowMetrics?.bounds
        }.getOrNull()
        val dm = resources.displayMetrics
        val screenRect = IntRect(
            0,
            0,
            (wmBounds?.width() ?: dm.widthPixels).coerceAtLeast(1),
            (wmBounds?.height() ?: dm.heightPixels).coerceAtLeast(1),
        )
        val interactiveBuf = ArrayList<ScreenNode>(160)
        val labelBuf = ArrayList<ScreenNode>(120)
        val maxInteractive = 200
        val maxLabels = 96
        var visitedCount = 0
        val imeEnterActionId = AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id

        // BFS traversal (`ArrayDeque`) prevents deep top lists from starving bottom Tab/Pay/Confirm buttons.
        val queue = ArrayDeque<Triple<AccessibilityNodeInfo, Int, Int>>(64)
        for ((winId, _, root) in rootsToVisit) {
            queue.addLast(Triple(root, winId, 0))
        }
        try {
            while (queue.isNotEmpty()) {
                if (visitedCount >= budget.maxNodes ||
                    (interactiveBuf.size >= maxInteractive && labelBuf.size >= maxLabels) ||
                    SystemClock.elapsedRealtime() >= deadlineMs
                ) {
                    truncated = true
                    break
                }
                val (node, winId, depth) = queue.removeFirst()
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
                    if (!bounds.isEmpty) {
                        val isClickable = node.isClickable
                        val isEditable = node.isEditable
                        val isScrollable = node.isScrollable
                        val isFocused = node.isFocused
                        val isPassword = node.isPassword
                        val isInteractive = isClickable || isEditable || isScrollable ||
                            isFocused || isPassword
                        val text = node.text?.toString().orEmpty()
                        val desc = node.contentDescription?.toString().orEmpty()
                        // Lazy IPC reads: skip viewIdResourceName / hintText / actionList on non-interactive empty containers.
                        if (WindowPrivacyHelper.shouldReadExtraNodeMetadata(isInteractive, text, desc)) {
                            if (isInteractive && interactiveBuf.size < maxInteractive) {
                                val viewId = node.viewIdResourceName.orEmpty()
                                val hint = if (isEditable) node.hintText?.toString().orEmpty() else ""
                                val hasImeEnter = isEditable && node.actionList.any { it.id == imeEnterActionId }
                                interactiveBuf += ScreenNode(
                                    id = 0,
                                    className = node.className?.toString().orEmpty(),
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
                                )
                            } else if ((text.isNotBlank() || desc.isNotBlank()) && labelBuf.size < maxLabels) {
                                val viewId = node.viewIdResourceName.orEmpty()
                                labelBuf += ScreenNode(
                                    id = 0,
                                    className = node.className?.toString().orEmpty(),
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
                                )
                            }
                        }
                    }
                    if (depth < budget.maxDepth) {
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
                            queue.addLast(Triple(child, winId, depth + 1))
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
                recycleQuietly(queue.removeFirst().first)
            }
        }

        // Assign stable 1..255 IDs prioritizing interactive controls first so bottom buttons never get starved.
        var nextId = 1
        for (n in interactiveBuf) {
            if (nextId > 255) break
            nodes += n.copy(id = nextId++)
        }
        for (n in labelBuf) {
            if (nextId > 255) break
            nodes += n.copy(id = nextId++)
        }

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
        if (cancelEpochProvider() != expectedCancelEpoch) return false
        val myToken = activeGestureToken.incrementAndGet()
        inFlightGestureDone.get()?.let { prev ->
            withTimeoutOrNull(200L) { prev.await() }
        }
        if (cancelEpochProvider() != expectedCancelEpoch || activeGestureToken.get() != myToken) {
            return false
        }
        val myDone = CompletableDeferred<Unit>()
        inFlightGestureDone.set(myDone)
        val safeCount = count.coerceIn(1, 3)
        try {
            repeat(safeCount) { idx ->
                if (cancelEpochProvider() != expectedCancelEpoch || activeGestureToken.get() != myToken) {
                    return false
                }
                val path = Path().apply { moveTo(x.toFloat(), y.toFloat()) }
                val stroke = GestureDescription.StrokeDescription(path, 0L, 68L)
                val gesture = GestureDescription.Builder().addStroke(stroke).build()
                // A10: Abort remaining taps immediately if any tap fails or is cancelled.
                if (!dispatchGestureSuspend(gesture, expectedCancelEpoch, cancelEpochProvider, myToken)) {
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
                // Walk up at most 5 clickable ancestors (ADV-He09)
                var p = live.parent
                var depth = 0
                while (p != null && depth < 5) {
                    val clicked = p.isClickable && p.performAction(AccessibilityNodeInfo.ACTION_CLICK)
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
            val start = node.textSelectionStart.coerceIn(0, cur.length)
            val end = node.textSelectionEnd.coerceIn(start, cur.length)
            val updated = if (end > start) {
                cur.removeRange(start, end)
            } else if (start > 0) {
                val prevCp = cur.offsetByCodePoints(start, -1)
                cur.removeRange(prevCp, start)
            } else {
                cur
            }
            val args = Bundle().apply {
                putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, updated)
            }
            node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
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
            val start = node.textSelectionStart.coerceIn(0, cur.length)
            val end = node.textSelectionEnd.coerceIn(start, cur.length)
            val updated = if (end > start) {
                cur.removeRange(start, end)
            } else if (start < cur.length) {
                val nextCp = cur.offsetByCodePoints(start, 1)
                cur.removeRange(start, nextCp)
            } else {
                cur
            }
            val args = Bundle().apply {
                putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, updated)
            }
            node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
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
        val node = findFocusedEditableNode(expectedPkg, expectedWindowId, expectedViewId, expectedClassName)
            ?: return false
        return try {
            if (node.isPassword) return false
            node.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id)
        } finally {
            recycleQuietly(node)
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
        val deadline = SystemClock.elapsedRealtime() + 80L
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
        fun search(node: AccessibilityNodeInfo, winId: Int, rootPkg: String, depth: Int): AccessibilityNodeInfo? {
            if (depth > 48 || visited++ >= 400 || SystemClock.elapsedRealtime() >= deadline) return null
            if (!node.isVisibleToUser) return null
            node.getBoundsInScreen(rectBuf)
            val liveBounds = IntRect(rectBuf.left, rectBuf.top, rectBuf.right, rectBuf.bottom)
            val livePkg = node.packageName?.toString().orEmpty().ifEmpty { rootPkg }
            val matched = WindowPrivacyHelper.matchesLiveNode(
                targetWindowId = target.windowId,
                liveWindowId = winId,
                targetPackage = expectedPkg,
                livePackage = livePkg,
                targetClassName = target.className,
                liveClassName = node.className?.toString().orEmpty(),
                targetViewId = target.viewId,
                liveViewId = node.viewIdResourceName.orEmpty(),
                targetText = target.text,
                liveText = node.text?.toString().orEmpty(),
                targetContentDesc = target.contentDescription,
                liveContentDesc = node.contentDescription?.toString().orEmpty(),
                targetClickable = target.clickable,
                liveClickable = node.isClickable,
                targetEditable = target.editable,
                liveEditable = node.isEditable,
                liveEnabled = node.isEnabled,
                targetBounds = target.bounds,
                liveBounds = liveBounds,
                boundsTolerancePx = boundsTolPx,
            )
            if (matched) return node
            for (i in 0 until node.childCount) {
                if (visited >= 400 || SystemClock.elapsedRealtime() >= deadline) break
                val child = try { node.getChild(i) } catch (_: Exception) { null } ?: continue
                val found = search(child, winId, rootPkg, depth + 1)
                if (found != null) {
                    if (found !== child) recycleQuietly(child)
                    return found
                }
                recycleQuietly(child)
            }
            return null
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
            val hit = search(fallback, fallback.windowId, fbPkg, 0)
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
            val hit = search(root, win.id, rootPkg, 0)
            if (hit != null) {
                if (hit !== root) recycleQuietly(root)
                return hit
            }
            recycleQuietly(root)
            if (visited >= 400 || SystemClock.elapsedRealtime() >= deadline) break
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
        if (segments.isEmpty()) return false
        if (cancelEpochProvider() != expectedCancelEpoch) return false

        val myToken = activeGestureToken.incrementAndGet()
        // Wait briefly for the previous gesture sequence to settle without sending any competing lift stroke (ADV-He01).
        inFlightGestureDone.get()?.let { prev ->
            withTimeoutOrNull(200L) { prev.await() }
        }
        if (cancelEpochProvider() != expectedCancelEpoch || activeGestureToken.get() != myToken) {
            return false
        }
        val myDone = CompletableDeferred<Unit>()
        inFlightGestureDone.set(myDone)

        return suspendCancellableCoroutine { cont ->
            val coroutineCancelled = AtomicBoolean(false)
            val finished = AtomicBoolean(false)

            fun complete(result: Boolean) {
                if (finished.compareAndSet(false, true)) {
                    myDone.complete(Unit)
                    inFlightGestureDone.compareAndSet(myDone, null)
                    if (cont.isActive) cont.resume(result)
                }
            }

            fun isCancelledNow(): Boolean =
                coroutineCancelled.get() ||
                    cancelEpochProvider() != expectedCancelEpoch ||
                    activeGestureToken.get() != myToken

            cont.invokeOnCancellation {
                coroutineCancelled.set(true)
            }

            fun dispatchSegment(index: Int, prevStroke: GestureDescription.StrokeDescription?) {
                val seg = segments[index]
                if (isCancelledNow()) {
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
                    complete(false)
                    return
                }
                val gesture = GestureDescription.Builder().addStroke(stroke).build()
                val accepted = try {
                    dispatchGesture(
                        gesture,
                        object : GestureResultCallback() {
                            override fun onCompleted(gestureDescription: GestureDescription?) {
                                if (!seg.willContinue) {
                                    complete(!isCancelledNow())
                                    return
                                }
                                if (isCancelledNow()) {
                                    // ADV-R2-He02: Emit a clean lift ONLY when cancelled without a newer gesture taking over.
                                    if (activeGestureToken.get() == myToken && isServiceAlive()) {
                                        val lastPt = seg.points.last()
                                        val liftPath = Path().apply { moveTo(lastPt.x, lastPt.y) }
                                        val liftStroke = runCatching {
                                            stroke.continueStroke(liftPath, 0L, 10L, false)
                                        }.getOrNull()
                                        if (liftStroke != null) {
                                            val liftGesture = GestureDescription.Builder().addStroke(liftStroke).build()
                                            val liftAccepted = runCatching {
                                                dispatchGesture(
                                                    liftGesture,
                                                    object : GestureResultCallback() {
                                                        override fun onCompleted(gd: GestureDescription?) = complete(false)
                                                        override fun onCancelled(gd: GestureDescription?) = complete(false)
                                                    },
                                                    null,
                                                )
                                            }.getOrDefault(false)
                                            if (liftAccepted) return
                                        }
                                    }
                                    complete(false)
                                    return
                                }
                                dispatchSegment(index + 1, stroke)
                            }

                            override fun onCancelled(gestureDescription: GestureDescription?) {
                                complete(false)
                            }
                        },
                        null,
                    )
                } catch (_: Exception) {
                    false
                }
                if (!accepted) {
                    complete(false)
                }
            }

            dispatchSegment(0, null)
        }
    }

    private suspend fun dispatchGestureSuspend(
        gesture: GestureDescription,
        expectedCancelEpoch: Long = 0L,
        cancelEpochProvider: () -> Long = { 0L },
        expectedToken: Long? = null,
    ): Boolean =
        suspendCancellableCoroutine { cont ->
            val accepted = try {
                dispatchGesture(
                    gesture,
                    object : GestureResultCallback() {
                        override fun onCompleted(gestureDescription: GestureDescription?) {
                            val stillValid = cancelEpochProvider() == expectedCancelEpoch &&
                                (expectedToken == null || activeGestureToken.get() == expectedToken)
                            if (cont.isActive) cont.resume(stillValid)
                        }

                        override fun onCancelled(gestureDescription: GestureDescription?) {
                            if (cont.isActive) cont.resume(false)
                        }
                    },
                    null,
                )
            } catch (_: Exception) {
                false
            }
            if (!accepted && cont.isActive) {
                cont.resume(false)
            }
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
