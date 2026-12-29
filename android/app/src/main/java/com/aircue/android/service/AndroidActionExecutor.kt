package com.aircue.android.service

import android.content.Context
import android.content.Intent
import android.media.AudioManager
import android.os.SystemClock
import android.view.KeyEvent
import com.aircue.android.engine.ActionExecutor
import com.aircue.android.engine.ClipboardPort
import com.aircue.android.engine.DeviceControlType
import com.aircue.android.engine.ExecutionOutcome
import com.aircue.android.safety.Action
import com.aircue.android.safety.AddressBarGuard
import com.aircue.android.safety.CoordinateMapper
import com.aircue.android.safety.DestructiveGuard
import com.aircue.android.safety.PasswordManagerBlocklist
import com.aircue.android.safety.ScreenGeometry
import com.aircue.android.safety.TextSecurity
import com.aircue.android.safety.WindowSnapshot
import kotlinx.coroutines.delay
import java.util.Locale
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.hypot

data class GesturePointF(val x: Float, val y: Float)

data class GestureSegment(
    val points: List<GesturePointF>,
    val durationMs: Long,
    val willContinue: Boolean,
) {
    val startPoint: GesturePointF get() = points.first()
    val endPoint: GesturePointF get() = points.last()
}

/**
 * Pure Kotlin gesture segmentation planner so long presses, drags, and multi-point strokes (>250ms)
 * can be dispatched via `StrokeDescription.continueStroke(..., willContinue = true)` in ~150ms slices
 * and cleanly aborted with `ACTION_UP` within <=180ms when emergency stop fires.
 */
object SegmentedGesturePlanner {
    const val SEGMENT_THRESHOLD_MS = 550L
    const val LONG_PRESS_SEGMENT_THRESHOLD_MS = 399L
    const val DEFAULT_SEGMENT_MS = 150L
    private const val MIN_TAIL_MS = 20L

    fun sliceDurations(
        totalDurationMs: Long,
        segmentMs: Long = DEFAULT_SEGMENT_MS,
        thresholdMs: Long = SEGMENT_THRESHOLD_MS,
    ): List<Long> {
        val total = totalDurationMs.coerceAtLeast(1L)
        val chunk = segmentMs.coerceAtLeast(20L)
        if (total <= thresholdMs) return listOf(total)
        val slices = ArrayList<Long>(((total + chunk - 1L) / chunk).toInt().coerceAtLeast(1))
        var remaining = total
        while (remaining > 0L) {
            if (remaining <= chunk || remaining - chunk < MIN_TAIL_MS) {
                slices += remaining
                break
            }
            slices += chunk
            remaining -= chunk
        }
        return slices
    }

    fun planLongPress(
        x: Float,
        y: Float,
        totalDurationMs: Long,
        segmentMs: Long = DEFAULT_SEGMENT_MS,
    ): List<GestureSegment> {
        val pt = GesturePointF(x, y)
        val durations = sliceDurations(totalDurationMs, segmentMs, thresholdMs = LONG_PRESS_SEGMENT_THRESHOLD_MS)
        return durations.mapIndexed { idx, dur ->
            GestureSegment(
                points = listOf(pt),
                durationMs = dur,
                willContinue = idx < durations.lastIndex,
            )
        }
    }

    fun planDrag(
        fromX: Float,
        fromY: Float,
        toX: Float,
        toY: Float,
        totalDurationMs: Long,
        segmentMs: Long = DEFAULT_SEGMENT_MS,
    ): List<GestureSegment> = planStroke(
        points = listOf(GesturePointF(fromX, fromY), GesturePointF(toX, toY)),
        totalDurationMs = totalDurationMs,
        segmentMs = segmentMs,
    )

    fun planStroke(
        points: List<GesturePointF>,
        totalDurationMs: Long,
        segmentMs: Long = DEFAULT_SEGMENT_MS,
    ): List<GestureSegment> {
        if (points.size < 2) return emptyList()
        val cumLen = DoubleArray(points.size)
        for (i in 1 until points.size) {
            val dx = (points[i].x - points[i - 1].x).toDouble()
            val dy = (points[i].y - points[i - 1].y).toDouble()
            cumLen[i] = cumLen[i - 1] + hypot(dx, dy)
        }
        val totalLen = cumLen.last()
        if (totalLen <= 0.0) {
            return planLongPress(points.first().x, points.first().y, totalDurationMs, segmentMs)
        }
        val durations = sliceDurations(totalDurationMs, segmentMs)
        if (durations.size == 1) {
            return listOf(GestureSegment(points = points, durationMs = durations[0], willContinue = false))
        }
        val totalDur = durations.sum().toDouble()
        var elapsed = 0L
        val segments = ArrayList<GestureSegment>(durations.size)
        var prevEnd = points.first()
        for ((idx, dur) in durations.withIndex()) {
            val dStart = (elapsed.toDouble() / totalDur) * totalLen
            elapsed += dur
            val dEnd = if (idx == durations.lastIndex) {
                totalLen
            } else {
                (elapsed.toDouble() / totalDur) * totalLen
            }
            val segPts = ArrayList<GesturePointF>(4)
            segPts += prevEnd
            for (i in 1 until points.lastIndex) {
                if (cumLen[i] > dStart && cumLen[i] < dEnd) {
                    segPts += points[i]
                }
            }
            val endPt = if (idx == durations.lastIndex) {
                points.last()
            } else {
                interpolateAlongPolyline(points, cumLen, dEnd)
            }
            if (segPts.size == 1 || segPts.last() != endPt) {
                segPts += endPt
            }
            prevEnd = endPt
            segments += GestureSegment(
                points = segPts,
                durationMs = dur,
                willContinue = idx < durations.lastIndex,
            )
        }
        return segments
    }

    private fun interpolateAlongPolyline(
        points: List<GesturePointF>,
        cumLen: DoubleArray,
        distance: Double,
    ): GesturePointF {
        if (distance <= 0.0) return points.first()
        if (distance >= cumLen.last()) return points.last()
        for (i in 1 until points.size) {
            if (distance <= cumLen[i]) {
                val segLen = cumLen[i] - cumLen[i - 1]
                val t = if (segLen <= 0.0) 0.0 else ((distance - cumLen[i - 1]) / segLen).coerceIn(0.0, 1.0)
                val a = points[i - 1]
                val b = points[i]
                return GesturePointF(
                    x = (a.x + (b.x - a.x) * t).toFloat(),
                    y = (a.y + (b.y - a.y) * t).toFloat(),
                )
            }
        }
        return points.last()
    }
}

/** Pure Kotlin guard ensuring coordinate fallback clicks never fire after a window switch. */
internal object WindowMatchHelper {
    fun matchesTargetWindow(
        snapshotPackage: String,
        snapshotWindowId: Int,
        targetNodeWindowId: Int,
        livePackage: String?,
        liveWindowId: Int?,
    ): Boolean {
        if (livePackage.isNullOrEmpty()) return false
        if (snapshotPackage.isNotEmpty() && livePackage != snapshotPackage) return false
        if (snapshotWindowId > 0) {
            if (liveWindowId == null || liveWindowId <= 0 || liveWindowId != snapshotWindowId) {
                return false
            }
        }
        if (targetNodeWindowId > 0 && liveWindowId != null && liveWindowId > 0 && targetNodeWindowId != liveWindowId) {
            return false
        }
        return true
    }

    /** Evaluates live host window risk using surface activity/title only when matching the live package (ADV-C17-04). */
    fun isLiveHostBlocked(
        livePackage: String,
        surfacePackage: String,
        surfaceActivity: String,
        surfaceTitle: String,
        customHardBlockPackages: Set<String> = emptySet(),
    ): Boolean {
        val useSurfaceDetails = surfacePackage == livePackage || livePackage.isEmpty()
        val checkPkg = livePackage.ifEmpty { surfacePackage }
        if (checkPkg.isEmpty()) return false
        return PasswordManagerBlocklist.isHardBlockPackage(
            packageName = checkPkg,
            activityName = if (useSurfaceDetails) surfaceActivity else "",
            windowTitle = if (useSurfaceDetails) surfaceTitle else "",
            customHardBlockPackages = customHardBlockPackages,
        )
    }
}

/**
 * Android implementation of [ActionExecutor].
 *
 * Security & honesty invariants:
 * - Always re-checks `geometryEpoch` via [CoordinateMapper.toPhysicalPoint] before dispatching gestures.
 * - `Action.Close("app")` honestly returns `unsupported = true` (Android forbids third-party force-stop).
 * - `Action.Activate(app)` only resolves via `CATEGORY_LAUNCHER` + `getLaunchIntentForPackage()`, never `parseUri()`.
 * - Level-3 controlled paste strictly verifies `!isPassword`, `!isHardBlockPackage`, `!containsSecret`,
 *   and `!clipboardPort.isCurrentClipSensitive()`, restoring the clipboard within <= 250ms.
 */
class AndroidActionExecutor(
    private val context: Context,
    private val clipboardPort: ClipboardPort,
    private val lifecycleGuard: SystemLifecycleGuard,
    private val overlayManager: OverlayManager,
    private val imeCommitEnabledProvider: () -> Boolean = { false },
    private val customHardBlockPackages: Set<String> = emptySet(),
) : ActionExecutor {

    private val audioManager = context.getSystemService(AudioManager::class.java)

    @Volatile
    private var gestureCancelEpoch = AtomicLong(0L)

    override suspend fun execute(
        action: Action,
        snapshot: WindowSnapshot?,
        geometry: ScreenGeometry,
        isSingleLineEditable: Boolean,
        controlledPasteAllowed: Boolean,
    ): ExecutionOutcome {
        val startMs = SystemClock.elapsedRealtime()
        fun finish(
            dispatched: Boolean,
            path: String,
            readback: String? = null,
            error: String? = null,
            unsupported: Boolean = false,
        ) = ExecutionOutcome(
            dispatched = dispatched,
            path = path,
            readbackText = readback,
            errorMessage = error,
            unsupported = unsupported,
            latencyMs = (SystemClock.elapsedRealtime() - startMs).coerceAtLeast(0L),
        )

        val a11y = ServiceRuntimeBridge.getAccessibility()

        return when (action) {
            is Action.Click -> {
                if (action.button != "left") {
                    return finish(false, "unsupported", unsupported = true, error = "触屏不支持 ${action.button} 按键")
                }
                val pt = CoordinateMapper.toPhysicalPoint(
                    action.x, action.y, geometry, expectedGeometryEpoch = lifecycleGuard.geometryEpoch,
                ) ?: return finish(false, "gesture", error = "屏幕尺寸或旋转已变化，请重采样")
                if (a11y == null) return finish(false, "gesture", error = "无障碍服务未连接")
                verifyLiveWindowForSnapshot(a11y, snapshot)?.let { return it }
                val startCancelEpoch = gestureCancelEpoch.get()
                val ok = overlayManager.withPillTouchThrough(
                    targetPoints = listOf(pt.x to pt.y),
                    isLongGesture = false,
                ) {
                    a11y.dispatchClick(pt.x, pt.y, action.count, startCancelEpoch) { gestureCancelEpoch.get() }
                }
                if (ok) overlayManager.pulseClick(pt.x, pt.y)
                finish(ok, "gesture", error = if (ok) null else "手势派发被系统拒绝或取消")
            }

            is Action.LongPress -> {
                val pt = CoordinateMapper.toPhysicalPoint(
                    action.x, action.y, geometry, expectedGeometryEpoch = lifecycleGuard.geometryEpoch,
                ) ?: return finish(false, "gesture", error = "屏幕尺寸或旋转已变化，请重采样")
                if (a11y == null) return finish(false, "gesture", error = "无障碍服务未连接")
                verifyLiveWindowForSnapshot(a11y, snapshot)?.let { return it }
                val safeDur = action.durationMs.coerceIn(400, 2500)
                val startCancelEpoch = gestureCancelEpoch.get()
                val ok = overlayManager.withPillTouchThrough(
                    targetPoints = listOf(pt.x to pt.y),
                    isLongGesture = true,
                ) {
                    a11y.dispatchLongPress(pt.x, pt.y, safeDur, startCancelEpoch) { gestureCancelEpoch.get() }
                }
                if (ok) overlayManager.pulseClick(pt.x, pt.y)
                finish(ok, "gesture", error = if (ok) null else "长按手势派发失败或已中止")
            }

            is Action.ClickElement -> {
                if (a11y == null) return finish(false, "a11y_node", error = "无障碍服务未连接")
                val targetSnapshot = snapshot
                    ?: return finish(false, "a11y_node", error = "目标控件已不在当前快照中")
                verifyLiveWindowForSnapshot(a11y, targetSnapshot)?.let { return it }
                val node = targetSnapshot.nodes.firstOrNull { it.id == action.id }
                    ?: return finish(false, "a11y_node", error = "目标控件已不在当前快照中")
                if (node.isPassword) return finish(false, "blocked", error = "禁止操作密码输入框")
                val ok = a11y.clickNode(node, targetSnapshot.packageName)
                if (ok) {
                    overlayManager.pulseClick(node.bounds.centerX, node.bounds.centerY)
                    finish(true, "a11y_node")
                } else {
                    if (geometry.geometryEpoch != lifecycleGuard.geometryEpoch) {
                        return finish(false, "gesture", error = "屏幕尺寸或旋转已变化，取消控件兜底点击")
                    }
                    val liveWindow = a11y.currentActiveWindowIdentity()
                    if (!WindowMatchHelper.matchesTargetWindow(
                            snapshotPackage = targetSnapshot.packageName,
                            snapshotWindowId = targetSnapshot.windowId,
                            targetNodeWindowId = node.windowId,
                            livePackage = liveWindow?.packageName,
                            liveWindowId = liveWindow?.windowId,
                        )
                    ) {
                        return finish(false, "gesture", error = "目标窗口已切换或包名不一致，已拒绝坐标兜底点击")
                    }
                    // Intersect bounds with visible screen instead of clamping off-screen nodes to screen corners.
                    val visLeft = maxOf(node.bounds.left, 0)
                    val visTop = maxOf(node.bounds.top, 0)
                    val visRight = minOf(node.bounds.right, geometry.screenWidth)
                    val visBottom = minOf(node.bounds.bottom, geometry.screenHeight)
                    if (visRight <= visLeft || visBottom <= visTop) {
                        return finish(false, "gesture", error = "目标控件已滚出可见区域")
                    }
                    val cx = visLeft + (visRight - visLeft) / 2
                    val cy = visTop + (visBottom - visTop) / 2
                    val startCancelEpoch = gestureCancelEpoch.get()
                    val gestureOk = overlayManager.withPillTouchThrough(
                        targetPoints = listOf(cx to cy),
                        isLongGesture = false,
                    ) {
                        a11y.dispatchClick(cx, cy, 1, startCancelEpoch) { gestureCancelEpoch.get() }
                    }
                    if (gestureOk) overlayManager.pulseClick(cx, cy)
                    finish(gestureOk, "gesture", error = if (gestureOk) null else "控件点击与坐标兜底均失败")
                }
            }

            is Action.Drag -> {
                val from = CoordinateMapper.toPhysicalPoint(
                    action.from.x, action.from.y, geometry, expectedGeometryEpoch = lifecycleGuard.geometryEpoch,
                ) ?: return finish(false, "gesture", error = "起点坐标无效或已旋转")
                val to = CoordinateMapper.toPhysicalPoint(
                    action.to.x, action.to.y, geometry, expectedGeometryEpoch = lifecycleGuard.geometryEpoch,
                ) ?: return finish(false, "gesture", error = "终点坐标无效或已旋转")
                if (a11y == null) return finish(false, "gesture", error = "无障碍服务未连接")
                verifyLiveWindowForSnapshot(a11y, snapshot)?.let { return it }
                val safeDur = action.durationMs.coerceIn(180, 5000)
                val startCancelEpoch = gestureCancelEpoch.get()
                val ok = overlayManager.withPillTouchThrough(
                    targetPoints = listOf(from.x to from.y, to.x to to.y),
                    isLongGesture = safeDur > 250,
                ) {
                    a11y.dispatchDrag(from.x, from.y, to.x, to.y, safeDur, startCancelEpoch) { gestureCancelEpoch.get() }
                }
                finish(ok, "gesture", error = if (ok) null else "拖拽手势派发失败或已中止")
            }

            is Action.Stroke -> {
                if (a11y == null) return finish(false, "gesture", error = "无障碍服务未连接")
                verifyLiveWindowForSnapshot(a11y, snapshot)?.let { return it }
                val expectedEpoch = lifecycleGuard.geometryEpoch
                val mappedPoints = ArrayList<Pair<Int, Int>>(action.points.size)
                for (pt in action.points) {
                    val mapped = CoordinateMapper.toPhysicalPoint(pt.x, pt.y, geometry, expectedEpoch)
                        ?: return finish(false, "gesture", error = "轨迹手势派发失败或坐标过期")
                    mappedPoints += mapped.x to mapped.y
                }
                if (mappedPoints.size < 2) {
                    return finish(false, "gesture", error = "轨迹手势点数不足")
                }
                val safeDur = action.durationMs.coerceIn(60, 8000)
                val startCancelEpoch = gestureCancelEpoch.get()
                val ok = overlayManager.withPillTouchThrough(
                    targetPoints = mappedPoints,
                    isLongGesture = safeDur > 250,
                ) {
                    a11y.dispatchPhysicalStroke(mappedPoints, safeDur, startCancelEpoch) { gestureCancelEpoch.get() }
                }
                finish(ok, "gesture", error = if (ok) null else "轨迹手势派发失败或已中止")
            }

            is Action.Scroll -> {
                val originRaw = CoordinateMapper.toPhysicalPoint(
                    action.x, action.y, geometry, expectedGeometryEpoch = lifecycleGuard.geometryEpoch,
                ) ?: return finish(false, "gesture", error = "滚动锚点无效或已旋转")
                if (a11y == null) return finish(false, "gesture", error = "无障碍服务未连接")
                verifyLiveWindowForSnapshot(a11y, snapshot)?.let { return it }
                // Keep start/end away from system gesture zones (status bar / nav bar / edge back).
                val safeTop = (geometry.contentRect.top + maxOf(geometry.insetTop + 48, 96))
                    .coerceAtMost(geometry.contentRect.bottom - 160)
                val safeBottom = (geometry.contentRect.bottom - maxOf(geometry.insetBottom + 64, 120))
                    .coerceAtLeast(safeTop + 160)
                val safeLeft = (geometry.contentRect.left + maxOf(geometry.insetLeft + 36, 48))
                    .coerceAtMost(geometry.contentRect.right - 120)
                val safeRight = (geometry.contentRect.right - maxOf(geometry.insetRight + 36, 48))
                    .coerceAtLeast(safeLeft + 120)
                val originX = originRaw.x.coerceIn(safeLeft, safeRight)
                val originY = originRaw.y.coerceIn(safeTop, safeBottom)
                // Align with macOS: dy < 0 scrolls content downward => finger swipes UP.
                val spanY = (geometry.contentRect.height * 0.52).toInt().coerceIn(240, 1400)
                val spanX = (geometry.contentRect.width * 0.52).toInt().coerceIn(200, 900)
                val minSwipeY = maxOf(180, (geometry.contentRect.height * 0.16).toInt())
                val minSwipeX = maxOf(160, (geometry.contentRect.width * 0.16).toInt())
                fun computeDelta(raw: Int, span: Int, minSwipe: Int): Int {
                    if (raw == 0) return 0
                    val absRaw = kotlin.math.abs(raw)
                    // Treat tiny wheel-notch values (1..40) as ~0.32x screen scroll rather than a tap (<touchSlop).
                    val scaled = if (absRaw <= 40) {
                        (span * 0.62).toInt()
                    } else {
                        ((absRaw.coerceAtMost(2400) / 1000.0) * span).toInt().coerceAtLeast(minSwipe)
                    }
                    return if (raw < 0) -scaled else scaled
                }
                val deltaY = computeDelta(action.dy, spanY, minSwipeY)
                val deltaX = computeDelta(action.dx, spanX, minSwipeX)
                var startX = originX
                var startY = originY
                val endX = (startX + deltaX).coerceIn(safeLeft, safeRight)
                val endY = (startY + deltaY).coerceIn(safeTop, safeBottom)
                // If clamped near an edge, pull origin back so swipe distance stays >= minSwipe instead of turning into a long press.
                if (deltaY != 0 && kotlin.math.abs(endY - startY) < minSwipeY) {
                    val backOffset = if (deltaY < 0) minSwipeY else -minSwipeY
                    startY = (endY + backOffset).coerceIn(safeTop, safeBottom)
                }
                if (deltaX != 0 && kotlin.math.abs(endX - startX) < minSwipeX) {
                    val backOffset = if (deltaX < 0) minSwipeX else -minSwipeX
                    startX = (endX + backOffset).coerceIn(safeLeft, safeRight)
                }
                val dist = kotlin.math.hypot((endX - startX).toDouble(), (endY - startY).toDouble())
                if (dist < 40.0) {
                    return finish(false, "gesture", error = "滚动起止距离过短，已避免误触长按")
                }
                val durMs = (dist / 3.8).toInt().coerceIn(200, 280)
                val startCancelEpoch = gestureCancelEpoch.get()
                val ok = overlayManager.withPillTouchThrough(
                    targetPoints = listOf(startX to startY, endX to endY),
                    isLongGesture = durMs > 250,
                ) {
                    a11y.dispatchDrag(startX, startY, endX, endY, durMs, startCancelEpoch) { gestureCancelEpoch.get() }
                }
                finish(ok, "gesture", error = if (ok) null else "滑动手势派发失败或已中止")
            }

            is Action.Text -> {
                if (a11y == null) return finish(false, "set_text", error = "无障碍服务未连接")
                verifyLiveWindowForSnapshot(a11y, snapshot)?.let { return it }
                if (a11y.hasPasswordFocus()) return finish(false, "blocked", error = "禁止向密码框输入文本")
                if (TextSecurity.containsSecretAcrossLineBreaks(action.text)) return finish(false, "blocked", error = "检测到疑似密钥或令牌，已拦截输入")
                val (livePkg, liveAct, liveTitle) = a11y.currentSurface()
                val snapPkg = snapshot?.packageName.orEmpty()
                val snapWinId = snapshot?.windowId ?: 0
                val snapFocused = snapshot?.nodes?.firstOrNull { it.focused && it.editable }
                val expectedViewId = snapFocused?.viewId.orEmpty()
                val expectedClass = snapFocused?.className.orEmpty()
                if (PasswordManagerBlocklist.isHardBlockPackage(
                        livePkg.ifEmpty { snapPkg },
                        liveAct.ifEmpty { snapshot?.activityName.orEmpty() },
                        liveTitle.ifEmpty { snapshot?.title.orEmpty() },
                        customHardBlockPackages,
                    ) || (snapPkg.isNotEmpty() && PasswordManagerBlocklist.isHardBlockPackage(
                        snapPkg, snapshot?.activityName.orEmpty(), snapshot?.title.orEmpty(), customHardBlockPackages,
                    ))
                ) {
                    return finish(false, "blocked", error = "当前处于敏感或支付应用，已禁止文本注入")
                }
                val sanitized = if (isSingleLineEditable) {
                    TextSecurity.stripLineBreaksForSingleLine(action.text)
                } else {
                    action.text
                }
                if (TextSecurity.containsSecretAcrossLineBreaks(sanitized)) {
                    return finish(false, "blocked", error = "检测到疑似密钥或令牌，已拦截输入")
                }
                // Level 1: ACTION_SET_TEXT + strict AddressBarGuard readback (with 45ms retry for async UI refresh)
                val setRes = a11y.setTextOnFocused(
                    text = sanitized,
                    expectedPkg = snapPkg,
                    expectedWindowId = snapWinId,
                    expectedViewId = expectedViewId,
                    expectedClassName = expectedClass,
                )
                var finalReadback = setRes.readback
                var readbackOk = finalReadback == null || AddressBarGuard.queryMatches(finalReadback, sanitized)
                if (setRes.success && !readbackOk) {
                    delay(45L)
                    finalReadback = a11y.refreshFocusedText(
                        expectedPkg = snapPkg,
                        expectedWindowId = snapWinId,
                        expectedViewId = expectedViewId,
                        expectedClassName = expectedClass,
                    ) ?: finalReadback
                    readbackOk = finalReadback == null || AddressBarGuard.queryMatches(finalReadback, sanitized)
                }
                if (setRes.success && readbackOk) {
                    return finish(true, "set_text", readback = finalReadback)
                }
                // Level 2: Optional API 33+ Accessibility IME commitText (verified non-password & matching focus)
                if (imeCommitEnabledProvider() &&
                    a11y.commitTextViaIme(
                        text = sanitized,
                        expectedPkg = snapPkg,
                        expectedWindowId = snapWinId,
                        expectedViewId = expectedViewId,
                        expectedClassName = expectedClass,
                    )
                ) {
                    return finish(true, "ime_commit", readback = sanitized)
                }
                // Level 3: Explicit opt-in controlled paste with sensitive pre-check & fast restore
                if (controlledPasteAllowed) {
                    // Re-verify privacy/focus invariants after any earlier suspension (e.g. delay(45L)) before writing clipboard.
                    verifyLiveWindowForSnapshot(a11y, snapshot)?.let { return it }
                    if (a11y.hasPasswordFocus()) {
                        return finish(false, "blocked", error = "禁止向密码框粘贴文本")
                    }
                    val (pasteSurfPkg, pasteSurfAct, pasteSurfTitle) = a11y.currentSurface()
                    val pasteLivePkg = a11y.currentActiveWindowIdentity()?.packageName.orEmpty()
                    if (WindowMatchHelper.isLiveHostBlocked(
                            livePackage = pasteLivePkg,
                            surfacePackage = pasteSurfPkg,
                            surfaceActivity = pasteSurfAct,
                            surfaceTitle = pasteSurfTitle,
                            customHardBlockPackages = customHardBlockPackages,
                        )
                    ) {
                        return finish(false, "blocked", error = "当前处于敏感或支付应用，已中止受控粘贴")
                    }
                    if (clipboardPort.isCurrentClipSensitive()) {
                        return finish(false, "paste_controlled", error = "原剪贴板含敏感内容，已中止受控粘贴")
                    }
                    if (!clipboardPort.writeTemporarySensitiveText(sanitized)) {
                        return finish(false, "paste_controlled", error = "受控剪贴板准备失败")
                    }
                    return try {
                        val pasteRes = a11y.pasteOnFocused(
                            expectedPkg = snapPkg,
                            expectedWindowId = snapWinId,
                            expectedViewId = expectedViewId,
                            expectedClassName = expectedClass,
                        )
                        var latestReadback = pasteRes.readback
                        if (pasteRes.success) {
                            val deadlineMs = SystemClock.elapsedRealtime() + 220L
                            delay(60L)
                            if (latestReadback == null || !AddressBarGuard.queryMatches(latestReadback, sanitized)) {
                                while (SystemClock.elapsedRealtime() < deadlineMs) {
                                    latestReadback = a11y.refreshFocusedText(
                                        expectedPkg = snapPkg,
                                        expectedWindowId = snapWinId,
                                        expectedViewId = expectedViewId,
                                        expectedClassName = expectedClass,
                                    ) ?: latestReadback
                                    if (latestReadback != null && AddressBarGuard.queryMatches(latestReadback, sanitized)) {
                                        break
                                    }
                                    val remaining = deadlineMs - SystemClock.elapsedRealtime()
                                    if (remaining <= 0L) break
                                    delay(minOf(25L, remaining))
                                }
                            }
                        }
                        finish(
                            dispatched = pasteRes.success,
                            path = "paste_controlled",
                            readback = latestReadback,
                            error = if (pasteRes.success) null else "受控粘贴动作失败",
                        )
                    } finally {
                        clipboardPort.restoreIfUnchanged(sanitized)
                    }
                }
                finish(false, "set_text", readback = setRes.readback, error = "当前输入框不支持直接注入，且未开启受控粘贴")
            }

            is Action.Key -> {
                if (a11y == null) return finish(false, "global", error = "无障碍服务未连接")
                verifyLiveWindowForSnapshot(a11y, snapshot)?.let { return it }
                val snapPkg = snapshot?.packageName.orEmpty()
                val snapWinId = snapshot?.windowId ?: 0
                val snapFocused = snapshot?.nodes?.firstOrNull { it.focused && it.editable }
                val expectedViewId = snapFocused?.viewId.orEmpty()
                val expectedClass = snapFocused?.className.orEmpty()
                val norm = action.keys.map { it.trim().uppercase(Locale.ROOT) }
                when {
                    norm == listOf("BACKSPACE") -> {
                        val ok = a11y.backspaceOnFocused(snapPkg, snapWinId, expectedViewId, expectedClass)
                        finish(ok, "set_text", error = if (ok) null else "当前无聚焦可编辑输入框")
                    }
                    norm == listOf("FORWARD_DELETE") -> {
                        val ok = a11y.forwardDeleteOnFocused(snapPkg, snapWinId, expectedViewId, expectedClass)
                        finish(ok, "set_text", error = if (ok) null else "当前无聚焦可编辑输入框")
                    }
                    norm == listOf("CTRL", "A") || norm == listOf("CTRL+A") -> {
                        val ok = a11y.selectAllOnFocused(snapPkg, snapWinId, expectedViewId, expectedClass)
                        finish(ok, "set_text", error = if (ok) null else "全选动作失败")
                    }
                    norm == listOf("RETURN") || norm == listOf("ENTER") -> {
                        val ok = a11y.performImeEnterOnFocused(snapPkg, snapWinId, expectedViewId, expectedClass)
                        finish(
                            ok,
                            "ime_enter",
                            error = if (ok) null else "当前输入框不支持回车提交，请直接点击界面或键盘上的搜索/发送/确认按钮",
                        )
                    }
                    norm == listOf("TAB") -> {
                        val ok = a11y.performTabForward(snapPkg, snapWinId, expectedViewId, expectedClass)
                        finish(ok, "focus_tab", error = if (ok) null else "当前无下一个可聚焦控件")
                    }
                    else -> {
                        finish(false, "unsupported", unsupported = false, error = "Android 触屏端暂不支持按键组合：${norm.joinToString("+")}，请改用界面按钮")
                    }
                }
            }

            is Action.GlobalAction -> {
                if (a11y == null) return finish(false, "global", error = "无障碍服务未连接")
                val ok = a11y.performGlobal(action.action)
                finish(ok, "global", error = if (ok) null else "系统全局动作执行失败")
            }

            is Action.Activate -> {
                if (PasswordManagerBlocklist.isHardBlockedAppNameOrPackage(action.app, customHardBlockPackages)) {
                    return finish(false, "blocked", error = "出于安全策略，已拦截打开敏感或支付应用")
                }
                val pkg = resolveLaunchablePackage(action.app)
                    ?: return finish(false, "launch", error = "未找到可启动应用：${action.app}")
                if (PasswordManagerBlocklist.isHardBlockedAppNameOrPackage(pkg, customHardBlockPackages)) {
                    return finish(false, "blocked", error = "目标包名属于敏感或支付应用，已拦截启动")
                }
                val currentPkg = a11y?.currentActiveWindowIdentity()?.packageName.orEmpty()
                    .ifEmpty { a11y?.currentSurface()?.first.orEmpty() }
                    .ifEmpty { snapshot?.packageName.orEmpty() }
                if ((PasswordManagerBlocklist.isSystemSettingsPackage(currentPkg) ||
                        PasswordManagerBlocklist.isSystemSettingsPackage(snapshot?.packageName.orEmpty())) &&
                    DestructiveGuard.isHighRiskSystemAppTarget(pkg)
                ) {
                    return finish(false, "blocked", error = "从系统设置页跳转至高危系统/安全/安装器应用需人工确认，已拦截自动启动")
                }
                val launchIntent = context.packageManager.getLaunchIntentForPackage(pkg)?.apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                } ?: return finish(false, "launch", error = "应用无启动入口：$pkg")
                return try {
                    val started = serviceStartAttempt(launchIntent)
                    if (started) finish(true, "launch", readback = pkg)
                    else finish(false, "launch", error = "启动应用失败：$pkg")
                } catch (_: Exception) {
                    finish(false, "launch", error = "启动应用失败：$pkg")
                }
            }

            is Action.Close -> {
                if (action.closeTarget.equals("window", ignoreCase = true)) {
                    if (a11y == null) return finish(false, "global", error = "无障碍服务未连接")
                    val ok = a11y.performGlobal(com.aircue.android.safety.GlobalActionType.BACK)
                    finish(ok, "global", readback = "已发送返回键（未强杀进程）", error = if (ok) null else "返回键派发失败")
                } else {
                    finish(
                        dispatched = false,
                        path = "unsupported",
                        unsupported = true,
                        error = "Android 不允许第三方应用强制结束其他应用进程，请手动关闭或改为返回桌面",
                    )
                }
            }

            is Action.Wait -> {
                delay(action.ms.coerceIn(0, 10_000).toLong())
                finish(true, "global")
            }

            is Action.ClearAnnotations -> {
                overlayManager.clearAnnotations()
                finish(true, "global")
            }

            is Action.Release -> {
                overlayManager.hidePointer()
                finish(true, "global")
            }

            is Action.Move -> {
                val pt = CoordinateMapper.toPhysicalPoint(
                    action.x, action.y, geometry, expectedGeometryEpoch = lifecycleGuard.geometryEpoch,
                )
                if (pt != null) {
                    overlayManager.glidePointer(pt.x, pt.y, pt.x, pt.y, 60L)
                }
                finish(true, "global")
            }

            is Action.Annotate -> {
                if (a11y == null) {
                    return finish(false, "global", error = "无障碍服务未连接，无法绘制标注")
                }
                val tl = CoordinateMapper.toPhysicalPoint(
                    action.x, action.y, geometry, expectedGeometryEpoch = lifecycleGuard.geometryEpoch,
                ) ?: return finish(false, "global", error = "标注坐标无效或已旋转")
                val br = CoordinateMapper.toPhysicalPoint(
                    (action.x + action.w).coerceIn(0, 1000),
                    (action.y + action.h).coerceIn(0, 1000),
                    geometry,
                    expectedGeometryEpoch = lifecycleGuard.geometryEpoch,
                ) ?: tl
                val drawn = overlayManager.showAnnotationsChecked(
                    listOf(
                        OverlayAnnotationItem(
                            leftPx = tl.x,
                            topPx = tl.y,
                            rightPx = maxOf(tl.x + 1, br.x),
                            bottomPx = maxOf(tl.y + 1, br.y),
                            shape = action.shape,
                            label = TextSecurity.redactSensitive(action.label),
                            colorHex = action.color,
                        ),
                    ),
                    geometry,
                )
                finish(drawn, "global", error = if (drawn) null else "标注图层创建失败或超时")
            }

            is Action.Search -> {
                finish(false, "unsupported", unsupported = true, error = "搜索复合指令需由上层会话拆解为点击搜索框与输入")
            }

            is Action.Inspect, is Action.Done, is Action.Ask -> finish(true, "global")

            is Action.Shell, is Action.MouseDown, is Action.MouseUp, is Action.Confirm -> {
                finish(false, "blocked", error = "安全策略已硬性拦截不支持或高危动作")
            }
        }
    }

    override suspend fun executeDeviceControl(type: DeviceControlType): ExecutionOutcome {
        val mgr = audioManager ?: return ExecutionOutcome(false, "device", errorMessage = "音频服务不可用")
        return when (type) {
            DeviceControlType.VOLUME_UP -> {
                mgr.adjustStreamVolume(AudioManager.STREAM_MUSIC, AudioManager.ADJUST_RAISE, AudioManager.FLAG_SHOW_UI)
                ExecutionOutcome(true, "device", readbackText = "volume_up")
            }
            DeviceControlType.VOLUME_DOWN -> {
                mgr.adjustStreamVolume(AudioManager.STREAM_MUSIC, AudioManager.ADJUST_LOWER, AudioManager.FLAG_SHOW_UI)
                ExecutionOutcome(true, "device", readbackText = "volume_down")
            }
            DeviceControlType.VOLUME_MUTE -> {
                mgr.adjustStreamVolume(AudioManager.STREAM_MUSIC, AudioManager.ADJUST_MUTE, AudioManager.FLAG_SHOW_UI)
                ExecutionOutcome(true, "device", readbackText = "volume_mute")
            }
            DeviceControlType.VOLUME_UNMUTE -> {
                mgr.adjustStreamVolume(AudioManager.STREAM_MUSIC, AudioManager.ADJUST_UNMUTE, AudioManager.FLAG_SHOW_UI)
                ExecutionOutcome(true, "device", readbackText = "volume_unmute")
            }
            DeviceControlType.MEDIA_PLAY -> dispatchMediaKey(mgr, KeyEvent.KEYCODE_MEDIA_PLAY, "media_play")
            DeviceControlType.MEDIA_PAUSE -> dispatchMediaKey(mgr, KeyEvent.KEYCODE_MEDIA_PAUSE, "media_pause")
            DeviceControlType.MEDIA_PLAY_PAUSE -> dispatchMediaKey(mgr, KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE, "play_pause")
            DeviceControlType.MEDIA_NEXT -> dispatchMediaKey(mgr, KeyEvent.KEYCODE_MEDIA_NEXT, "media_next")
            DeviceControlType.MEDIA_PREV -> dispatchMediaKey(mgr, KeyEvent.KEYCODE_MEDIA_PREVIOUS, "media_prev")
        }
    }

    /** Single lightweight `currentActiveWindowIdentity()` check (<1ms, zero tree walk) before input dispatch (A02). */
    private fun verifyLiveWindowForSnapshot(
        a11y: AirCueAccessibilityService,
        snapshot: WindowSnapshot?,
    ): ExecutionOutcome? {
        if (lifecycleGuard.isKeyguardLocked) {
            return ExecutionOutcome(false, "blocked", errorMessage = "屏幕已锁定，已取消动作")
        }
        if (a11y.isCurrentWindowLikelySecure()) {
            return ExecutionOutcome(false, "blocked", errorMessage = "当前窗口为安全或隐私窗口，已取消动作")
        }
        val liveWin = a11y.currentActiveWindowIdentity()
        val livePkg = liveWin?.packageName.orEmpty()
        val (surfPkg, liveAct, liveTitle) = a11y.currentSurface()
        if (WindowMatchHelper.isLiveHostBlocked(livePkg, surfPkg, liveAct, liveTitle, customHardBlockPackages)) {
            return ExecutionOutcome(false, "blocked", errorMessage = "当前处于敏感或支付应用，已取消动作")
        }
        if (snapshot != null && snapshot.packageName.isNotBlank()) {
            if (!WindowMatchHelper.matchesTargetWindow(
                    snapshotPackage = snapshot.packageName,
                    snapshotWindowId = snapshot.windowId,
                    targetNodeWindowId = 0,
                    livePackage = liveWin?.packageName,
                    liveWindowId = liveWin?.windowId,
                )
            ) {
                return ExecutionOutcome(
                    dispatched = false,
                    path = "stale_window",
                    errorMessage = "目标窗口已切换，已取消过期动作并重新采样",
                )
            }
        }
        return null
    }

    override fun cancelActiveGestures() {
        gestureCancelEpoch.incrementAndGet()
        ServiceRuntimeBridge.getAccessibility()?.cancelActiveGestureToken()
        overlayManager.hidePointer()
    }

    private fun dispatchMediaKey(mgr: AudioManager, keyCode: Int, label: String): ExecutionOutcome {
        return try {
            val now = SystemClock.uptimeMillis()
            mgr.dispatchMediaKeyEvent(KeyEvent(now, now, KeyEvent.ACTION_DOWN, keyCode, 0))
            mgr.dispatchMediaKeyEvent(KeyEvent(now, now, KeyEvent.ACTION_UP, keyCode, 0))
            ExecutionOutcome(true, "device", readbackText = label)
        } catch (_: Exception) {
            ExecutionOutcome(false, "device", errorMessage = "媒体键派发失败")
        }
    }

    /**
     * Resolves an installed launchable app package using minimal `<queries>` (`MAIN`/`LAUNCHER`).
     * Never calls `Intent.parseUri()` or requires `QUERY_ALL_PACKAGES`.
     */
    private fun serviceStartAttempt(intent: Intent): Boolean {
        val a11y = ServiceRuntimeBridge.getAccessibility()
        if (a11y != null && a11y.startActivityFromService(intent)) {
            return true
        }
        return runCatching {
            context.startActivity(intent)
            true
        }.getOrDefault(false)
    }

    private fun resolveLaunchablePackage(query: String): String? {
        val trimmed = query.trim()
        if (trimmed.isEmpty() || '/' in trimmed || ".." in trimmed || ':' in trimmed) return null
        val pm = context.packageManager
        if (pm.getLaunchIntentForPackage(trimmed) != null) {
            return trimmed
        }
        val launcherIntent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        val apps = pm.queryIntentActivities(launcherIntent, 0)
        val normQuery = trimmed.lowercase(Locale.ROOT)
        val exact = apps.firstOrNull { info ->
            info.loadLabel(pm).toString().trim().lowercase(Locale.ROOT) == normQuery
        }
        if (exact != null) return exact.activityInfo.packageName
        val contains = apps.filter { info ->
            info.loadLabel(pm).toString().trim().lowercase(Locale.ROOT).contains(normQuery)
        }
        // Refuse ambiguous multi-matches so L1 handles disambiguation safely.
        return contains.singleOrNull()?.activityInfo?.packageName
    }
}
