package com.aircue.android.service

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.graphics.Path
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.view.Display
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import com.aircue.android.safety.ActionPoint
import com.aircue.android.safety.GlobalActionType
import com.aircue.android.safety.IntRect
import com.aircue.android.safety.ReadBudget
import com.aircue.android.safety.ScreenNode
import com.aircue.android.safety.WindowSnapshot
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.suspendCancellableCoroutine
import java.security.MessageDigest
import java.util.concurrent.Executor
import java.util.concurrent.atomic.AtomicLong
import kotlin.coroutines.resume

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

    override fun onServiceConnected() {
        super.onServiceConnected()
        ServiceRuntimeBridge.attachAccessibility(this)
    }

    override fun onUnbind(intent: android.content.Intent?): Boolean {
        ServiceRuntimeBridge.detachAccessibility(this)
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        ServiceRuntimeBridge.detachAccessibility(this)
        super.onDestroy()
    }

    override fun onInterrupt() {
        // No persistent speech queue owned inside AccessibilityService.
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null) return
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
        if (type == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED ||
            type == AccessibilityEvent.TYPE_VIEW_FOCUSED ||
            type == AccessibilityEvent.TYPE_WINDOWS_CHANGED
        ) {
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
                    windows?.firstOrNull { it.isActive && it.type == AccessibilityWindowInfo.TYPE_APPLICATION }
                        ?.title?.toString()?.trim().orEmpty()
                }.getOrDefault("")
                if (windowTitle.isNotEmpty()) {
                    lastWindowTitle = windowTitle
                } else if (windowChanged) {
                    lastWindowTitle = ""
                }
            }
            val isPwd = event.isPassword || runCatching {
                val focused = findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
                if (focused != null) {
                    try {
                        focused.isPassword
                    } finally {
                        recycleQuietly(focused)
                    }
                } else {
                    false
                }
            }.getOrDefault(false)
            lastPasswordFocus = isPwd

            val hintSecure = detectSecureHint(event)
            // Never latch based on arbitrary text; clear on window change so transient secure flags cannot deadlock.
            val effectiveSecure = if (windowChanged) {
                hintSecure
            } else {
                lastSecureFlag || hintSecure
            }
            lastSecureFlag = effectiveSecure

            windowSecurityCallback?.invoke(
                lastPackageName,
                lastActivityName,
                lastWindowTitle,
                isPwd,
                effectiveSecure,
            )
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
        var isSecure = lastSecureFlag

        val windowList = try {
            windows ?: emptyList()
        } catch (_: Exception) {
            emptyList()
        }
        // Prioritize active TYPE_APPLICATION window first, then other app windows / IME; skip system bars.
        val sortedWindows = windowList.sortedBy { w ->
            when {
                w.type == AccessibilityWindowInfo.TYPE_APPLICATION && w.isActive -> 0
                w.type == AccessibilityWindowInfo.TYPE_APPLICATION -> 1
                w.type == AccessibilityWindowInfo.TYPE_INPUT_METHOD -> 2
                w.type == AccessibilityWindowInfo.TYPE_SYSTEM -> 4
                else -> 3
            }
        }

        val rootsToVisit = mutableListOf<Triple<Int, AccessibilityWindowInfo?, AccessibilityNodeInfo>>()
        for (win in sortedWindows) {
            // Skip pure status/navigation bars once we have an application window.
            if (win.type == AccessibilityWindowInfo.TYPE_SYSTEM && rootsToVisit.isNotEmpty()) {
                continue
            }
            val root = try {
                win.root
            } catch (_: Exception) {
                null
            } ?: continue
            val rootPkg = root.packageName?.toString().orEmpty()
            if (rootPkg == packageName) {
                recycleQuietly(root)
                continue
            }
            if (win.type == AccessibilityWindowInfo.TYPE_APPLICATION && (win.isActive || activeWindowId == -1)) {
                activeWindowId = win.id
                if (rootPkg.isNotEmpty()) activePkg = rootPkg
                val winTitle = win.title?.toString().orEmpty()
                if (winTitle.isNotEmpty()) activeTitle = winTitle
                activeClass = root.className?.toString().orEmpty().ifEmpty { activeClass }
            }
            rootsToVisit += Triple(win.id, win, root)
        }

        if (rootsToVisit.isEmpty()) {
            val fallback = try {
                rootInActiveWindow
            } catch (_: Exception) {
                null
            }
            if (fallback != null && fallback.packageName?.toString() != packageName) {
                activeWindowId = fallback.windowId
                activePkg = fallback.packageName?.toString().orEmpty().ifEmpty { activePkg }
                activeClass = fallback.className?.toString().orEmpty().ifEmpty { activeClass }
                rootsToVisit += Triple(fallback.windowId, null, fallback)
            } else if (fallback != null) {
                recycleQuietly(fallback)
            }
        }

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
        val rectBuf = Rect()
        val imeEnterActionId = AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id

        fun traverse(node: AccessibilityNodeInfo, winId: Int, depth: Int) {
            if (visitedCount >= budget.maxNodes || depth > budget.maxDepth ||
                (interactiveBuf.size >= maxInteractive && labelBuf.size >= maxLabels)
            ) {
                truncated = true
                return
            }
            if (SystemClock.elapsedRealtime() >= deadlineMs) {
                truncated = true
                return
            }
            // Skip invisible subtrees immediately to eliminate wasted Binder IPC calls.
            if (!node.isVisibleToUser) {
                return
            }
            visitedCount++
            node.getBoundsInScreen(rectBuf)
            val bounds = IntRect(rectBuf.left, rectBuf.top, rectBuf.right, rectBuf.bottom)
            // Skip non-empty off-screen subtrees immediately, but still descend through empty-bounds wrappers.
            if (!bounds.isEmpty && !bounds.intersects(screenRect)) {
                return
            }
            if (!bounds.isEmpty) {
                val text = node.text?.toString().orEmpty()
                val desc = node.contentDescription?.toString().orEmpty()
                val hint = node.hintText?.toString().orEmpty()
                val viewId = node.viewIdResourceName.orEmpty()
                val isInteractive = node.isClickable || node.isEditable || node.isScrollable ||
                    node.isFocused || node.isPassword
                if (isInteractive && interactiveBuf.size < maxInteractive) {
                    val hasImeEnter = node.isEditable && node.actionList.any { it.id == imeEnterActionId }
                    interactiveBuf += ScreenNode(
                        id = 0,
                        className = node.className?.toString().orEmpty(),
                        text = text,
                        contentDescription = desc,
                        viewId = viewId,
                        bounds = bounds,
                        clickable = node.isClickable,
                        editable = node.isEditable,
                        scrollable = node.isScrollable,
                        focused = node.isFocused,
                        isPassword = node.isPassword,
                        windowId = winId,
                        isEnabled = node.isEnabled,
                        hintText = hint,
                        isMultiLine = node.isMultiLine,
                        supportsImeEnter = hasImeEnter,
                    )
                } else if ((text.isNotBlank() || desc.isNotBlank()) && labelBuf.size < maxLabels) {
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
                        hintText = hint,
                    )
                }
            }
            val childCount = node.childCount
            for (i in 0 until childCount) {
                if (visitedCount >= budget.maxNodes || SystemClock.elapsedRealtime() >= deadlineMs) {
                    truncated = true
                    break
                }
                val child = try {
                    node.getChild(i)
                } catch (_: Exception) {
                    null
                } ?: continue
                try {
                    traverse(child, winId, depth + 1)
                } finally {
                    recycleQuietly(child)
                }
            }
        }

        try {
            for ((winId, _, root) in rootsToVisit) {
                traverse(root, winId, 0)
            }
        } finally {
            for ((_, _, root) in rootsToVisit) {
                recycleQuietly(root)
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

        // Always probe focused input for isPassword; reserve ID 256 so it never collides with regular nodes.
        val focusedPwd = try {
            val focused = findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
            if (focused != null) {
                try {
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
        if (focusedPwd != null) {
            lastPasswordFocus = true
            if (nodes.none { it.isPassword && it.focused }) {
                nodes += focusedPwd
            }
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
        )
    }

    fun currentSurface(): Triple<String, String, String> =
        Triple(lastPackageName, lastActivityName, lastWindowTitle)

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
        lastSecureFlag = secure
    }

    suspend fun dispatchClick(x: Int, y: Int, count: Int = 1): Boolean {
        val safeCount = count.coerceIn(1, 3)
        var allOk = true
        repeat(safeCount) { idx ->
            val path = Path().apply { moveTo(x.toFloat(), y.toFloat()) }
            val stroke = GestureDescription.StrokeDescription(path, 0L, 68L)
            val gesture = GestureDescription.Builder().addStroke(stroke).build()
            if (!dispatchGestureSuspend(gesture)) {
                allOk = false
                return@repeat
            }
            if (idx < safeCount - 1) {
                kotlinx.coroutines.delay(75L)
            }
        }
        return allOk
    }

    suspend fun dispatchLongPress(x: Int, y: Int, durationMs: Int): Boolean {
        val path = Path().apply { moveTo(x.toFloat(), y.toFloat()) }
        val stroke = GestureDescription.StrokeDescription(path, 0L, durationMs.coerceIn(400, 2500).toLong())
        return dispatchGestureSuspend(GestureDescription.Builder().addStroke(stroke).build())
    }

    suspend fun dispatchDrag(fromX: Int, fromY: Int, toX: Int, toY: Int, durationMs: Int): Boolean {
        val path = Path().apply {
            moveTo(fromX.toFloat(), fromY.toFloat())
            lineTo(toX.toFloat(), toY.toFloat())
        }
        val stroke = GestureDescription.StrokeDescription(path, 0L, durationMs.coerceIn(60, 5000).toLong())
        return dispatchGestureSuspend(GestureDescription.Builder().addStroke(stroke).build())
    }

    suspend fun dispatchStroke(points: List<ActionPoint>, durationMs: Int, mapper: (ActionPoint) -> Pair<Int, Int>?): Boolean {
        if (points.size < 2) return false
        val path = Path()
        var started = false
        for (pt in points) {
            val mapped = mapper(pt) ?: return false
            if (!started) {
                path.moveTo(mapped.first.toFloat(), mapped.second.toFloat())
                started = true
            } else {
                path.lineTo(mapped.first.toFloat(), mapped.second.toFloat())
            }
        }
        val stroke = GestureDescription.StrokeDescription(path, 0L, durationMs.coerceIn(60, 8000).toLong())
        return dispatchGestureSuspend(GestureDescription.Builder().addStroke(stroke).build())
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

    fun clickNode(target: ScreenNode): Boolean {
        val live = findLiveNode(target) ?: return false
        return try {
            val ok = live.performAction(AccessibilityNodeInfo.ACTION_CLICK)
            if (!ok) {
                // Walk up at most 3 clickable ancestors
                var p = live.parent
                var depth = 0
                while (p != null && depth < 3) {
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

    fun setTextOnFocused(text: String): SetTextOutcome {
        val node = findFocusedEditableNode() ?: return SetTextOutcome(false, null)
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

    fun selectAllOnFocused(): Boolean {
        val node = findFocusedEditableNode() ?: return false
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

    fun pasteOnFocused(): SetTextOutcome {
        val node = findFocusedEditableNode() ?: return SetTextOutcome(false, null)
        return try {
            if (node.isPassword) return SetTextOutcome(false, null)
            val ok = node.performAction(AccessibilityNodeInfo.ACTION_PASTE)
            node.refresh()
            SetTextOutcome(ok, node.text?.toString())
        } finally {
            recycleQuietly(node)
        }
    }

    fun commitTextViaIme(text: String): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return false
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

    fun backspaceOnFocused(): Boolean {
        val node = findFocusedEditableNode() ?: return false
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

    fun forwardDeleteOnFocused(): Boolean {
        val node = findFocusedEditableNode() ?: return false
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

    fun refreshFocusedText(): String? {
        val node = findFocusedEditableNode() ?: return null
        return try {
            node.refresh()
            node.text?.toString()
        } finally {
            recycleQuietly(node)
        }
    }

    fun performImeEnterOnFocused(): Boolean {
        val node = findFocusedEditableNode() ?: return false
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

    private fun findFocusedEditableNode(): AccessibilityNodeInfo? {
        val direct = try {
            findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
        } catch (_: Exception) {
            null
        }
        if (direct != null) {
            if (direct.isEditable || direct.className?.toString()?.contains("EditText", true) == true) {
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
        if (root.packageName?.toString() == packageName) {
            recycleQuietly(root)
            return null
        }
        val deadline = SystemClock.elapsedRealtime() + 40L
        var visited = 0
        fun searchFocused(node: AccessibilityNodeInfo, depth: Int): AccessibilityNodeInfo? {
            if (depth > 32 || visited++ >= 120 || SystemClock.elapsedRealtime() >= deadline) return null
            if (!node.isVisibleToUser) return null
            if (node.isFocused && (node.isEditable || node.className?.toString()?.contains("EditText", true) == true)) {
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

    private fun findLiveNode(target: ScreenNode): AccessibilityNodeInfo? {
        val rectBuf = Rect()
        val deadline = SystemClock.elapsedRealtime() + 80L
        var visited = 0
        val hasStrongId = target.viewId.isNotEmpty() || target.text.isNotEmpty() || target.contentDescription.isNotEmpty()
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
        fun search(node: AccessibilityNodeInfo, depth: Int): AccessibilityNodeInfo? {
            if (depth > 48 || visited++ >= 400 || SystemClock.elapsedRealtime() >= deadline) return null
            if (!node.isVisibleToUser) return null
            node.getBoundsInScreen(rectBuf)
            val boundsMatch = kotlin.math.abs(rectBuf.left - target.bounds.left) <= 6 &&
                kotlin.math.abs(rectBuf.top - target.bounds.top) <= 6 &&
                kotlin.math.abs(rectBuf.right - target.bounds.right) <= 6 &&
                kotlin.math.abs(rectBuf.bottom - target.bounds.bottom) <= 6
            val sameClass = node.className?.toString().orEmpty() == target.className
            val liveViewId = node.viewIdResourceName.orEmpty()
            val liveText = node.text?.toString().orEmpty()
            val liveDesc = node.contentDescription?.toString().orEmpty()
            val idMatch = target.viewId.isNotEmpty() && liveViewId == target.viewId
            val textMatch = target.text.isNotEmpty() && liveText == target.text
            val descMatch = target.contentDescription.isNotEmpty() && liveDesc == target.contentDescription
            val matched = if (hasStrongId) {
                boundsMatch && sameClass && (idMatch || textMatch || descMatch)
            } else {
                boundsMatch && sameClass && node.isClickable == target.clickable && node.isEditable == target.editable
            }
            if (matched) return node
            for (i in 0 until node.childCount) {
                if (visited >= 400 || SystemClock.elapsedRealtime() >= deadline) break
                val child = try { node.getChild(i) } catch (_: Exception) { null } ?: continue
                val found = search(child, depth + 1)
                if (found != null) {
                    if (found !== child) recycleQuietly(child)
                    return found
                }
                recycleQuietly(child)
            }
            return null
        }
        for (win in orderedWindows) {
            if (!hasStrongId && target.windowId > 0 && win.id != target.windowId) {
                continue
            }
            if (target.windowId > 0 && win.id != target.windowId && win.type == AccessibilityWindowInfo.TYPE_SYSTEM) {
                continue
            }
            val root = try { win.root } catch (_: Exception) { null } ?: continue
            if (root.packageName?.toString() == packageName) {
                recycleQuietly(root)
                continue
            }
            val hit = search(root, 0)
            if (hit != null) {
                if (hit !== root) recycleQuietly(root)
                return hit
            }
            recycleQuietly(root)
            if (visited >= 400 || SystemClock.elapsedRealtime() >= deadline) break
        }
        return null
    }

    private suspend fun dispatchGestureSuspend(gesture: GestureDescription): Boolean =
        suspendCancellableCoroutine { cont ->
            val accepted = try {
                dispatchGesture(
                    gesture,
                    object : GestureResultCallback() {
                        override fun onCompleted(gestureDescription: GestureDescription?) {
                            if (cont.isActive) cont.resume(true)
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
