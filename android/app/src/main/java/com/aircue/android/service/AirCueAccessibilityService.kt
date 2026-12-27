package com.aircue.android.service

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.graphics.Path
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.view.Display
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
        val count = eventCounter.incrementAndGet()
        _uiChangeCount.value = count

        val eventPkg = event.packageName?.toString().orEmpty()
        if (eventPkg == packageName) {
            return
        }

        val type = event.eventType
        if (type == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED ||
            type == AccessibilityEvent.TYPE_VIEW_FOCUSED ||
            type == AccessibilityEvent.TYPE_WINDOWS_CHANGED
        ) {
            val prevPkg = lastPackageName
            val prevAct = lastActivityName
            if (eventPkg.isNotEmpty()) {
                lastPackageName = eventPkg
            }
            val windowChanged = type == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED &&
                (eventPkg.isNotEmpty() && eventPkg != prevPkg ||
                    event.className?.toString().orEmpty().let { it.isNotEmpty() && it != prevAct })
            if (type == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) {
                val cls = event.className?.toString().orEmpty()
                if (cls.isNotEmpty()) lastActivityName = cls
                val textJoin = event.text?.joinToString(" ").orEmpty().trim()
                if (textJoin.isNotEmpty()) {
                    lastWindowTitle = textJoin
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
            // Never let a same-window TYPE_VIEW_FOCUSED clear a secure flag discovered by takeScreenshot error code 6.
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

        val rootsToVisit = mutableListOf<Pair<AccessibilityWindowInfo?, AccessibilityNodeInfo>>()
        for (win in windowList) {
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
            if (win.isActive || activeWindowId == -1 && win.type == AccessibilityWindowInfo.TYPE_APPLICATION) {
                activeWindowId = win.id
                if (rootPkg.isNotEmpty()) activePkg = rootPkg
                val winTitle = win.title?.toString().orEmpty()
                if (winTitle.isNotEmpty()) activeTitle = winTitle
                activeClass = root.className?.toString().orEmpty().ifEmpty { activeClass }
            }
            rootsToVisit += win to root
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
                rootsToVisit += null to fallback
            } else if (fallback != null) {
                recycleQuietly(fallback)
            }
        }

        var nextId = 1
        val rectBuf = Rect()
        fun traverse(node: AccessibilityNodeInfo, depth: Int) {
            if (nextId > 256 || nodes.size >= budget.maxNodes || depth > budget.maxDepth) {
                truncated = true
                return
            }
            if (SystemClock.elapsedRealtime() >= deadlineMs) {
                truncated = true
                return
            }
            node.getBoundsInScreen(rectBuf)
            val bounds = IntRect(rectBuf.left, rectBuf.top, rectBuf.right, rectBuf.bottom)
            val text = node.text?.toString().orEmpty()
            val desc = node.contentDescription?.toString().orEmpty()
            val viewId = node.viewIdResourceName.orEmpty()
            val isInteresting = node.isClickable || node.isEditable || node.isScrollable ||
                node.isFocused || node.isPassword || text.isNotBlank() || desc.isNotBlank()
            if (isInteresting && !bounds.isEmpty && nextId <= 256) {
                nodes += ScreenNode(
                    id = nextId++,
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
                )
            }
            val childCount = node.childCount
            for (i in 0 until childCount) {
                if (nodes.size >= budget.maxNodes || SystemClock.elapsedRealtime() >= deadlineMs) {
                    truncated = true
                    break
                }
                val child = try {
                    node.getChild(i)
                } catch (_: Exception) {
                    null
                } ?: continue
                try {
                    traverse(child, depth + 1)
                } finally {
                    recycleQuietly(child)
                }
            }
        }

        try {
            for ((_, root) in rootsToVisit) {
                traverse(root, 0)
            }
        } finally {
            for ((_, root) in rootsToVisit) {
                recycleQuietly(root)
            }
        }

        // Even when DFS truncated past node #256, ALWAYS probe the focused input for isPassword.
        val focusedPwd = try {
            val focused = findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
            if (focused != null) {
                try {
                    if (focused.isPassword) {
                        focused.getBoundsInScreen(rectBuf)
                        ScreenNode(
                            id = nextId.coerceAtMost(256),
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
            val stroke = GestureDescription.StrokeDescription(path, 0L, 45L)
            val gesture = GestureDescription.Builder().addStroke(stroke).build()
            if (!dispatchGestureSuspend(gesture)) {
                allOk = false
                return@repeat
            }
            if (idx < safeCount - 1) {
                kotlinx.coroutines.delay(55L)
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
        return null
    }

    private fun findLiveNode(target: ScreenNode): AccessibilityNodeInfo? {
        val rectBuf = Rect()
        val windowList = try {
            windows ?: emptyList()
        } catch (_: Exception) {
            emptyList()
        }
        fun search(node: AccessibilityNodeInfo, depth: Int): AccessibilityNodeInfo? {
            if (depth > 48) return null
            node.getBoundsInScreen(rectBuf)
            val sameBounds = rectBuf.left == target.bounds.left &&
                rectBuf.top == target.bounds.top &&
                rectBuf.right == target.bounds.right &&
                rectBuf.bottom == target.bounds.bottom
            val sameClass = node.className?.toString().orEmpty() == target.className
            val sameViewId = node.viewIdResourceName.orEmpty() == target.viewId
            val sameText = node.text?.toString().orEmpty() == target.text
            if (sameBounds && sameClass && (sameViewId || sameText)) {
                return node
            }
            for (i in 0 until node.childCount) {
                val child = try {
                    node.getChild(i)
                } catch (_: Exception) {
                    null
                } ?: continue
                val found = search(child, depth + 1)
                if (found != null) {
                    if (found !== child) recycleQuietly(child)
                    return found
                }
                recycleQuietly(child)
            }
            return null
        }
        for (win in windowList) {
            val root = try {
                win.root
            } catch (_: Exception) {
                null
            } ?: continue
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
        val text = event.text?.joinToString(" ").orEmpty().lowercase()
        val cls = event.className?.toString().orEmpty().lowercase()
        return cls.contains("securekeyboard") || text.contains("安全键盘") || text.contains("已禁止截屏")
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
