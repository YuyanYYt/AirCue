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
import com.aircue.android.safety.PasswordManagerBlocklist
import com.aircue.android.safety.ScreenGeometry
import com.aircue.android.safety.TextSecurity
import com.aircue.android.safety.WindowSnapshot
import kotlinx.coroutines.delay
import java.util.Locale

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
                val pt = CoordinateMapper.toPhysicalPoint(
                    action.x, action.y, geometry, expectedGeometryEpoch = lifecycleGuard.geometryEpoch,
                ) ?: return finish(false, "gesture", error = "屏幕尺寸或旋转已变化，请重采样")
                if (a11y == null) return finish(false, "gesture", error = "无障碍服务未连接")
                overlayManager.pulseClick(pt.x, pt.y)
                val ok = a11y.dispatchClick(pt.x, pt.y, action.count)
                finish(ok, "gesture", error = if (ok) null else "手势派发被系统拒绝或取消")
            }

            is Action.LongPress -> {
                val pt = CoordinateMapper.toPhysicalPoint(
                    action.x, action.y, geometry, expectedGeometryEpoch = lifecycleGuard.geometryEpoch,
                ) ?: return finish(false, "gesture", error = "屏幕尺寸或旋转已变化，请重采样")
                if (a11y == null) return finish(false, "gesture", error = "无障碍服务未连接")
                overlayManager.pulseClick(pt.x, pt.y)
                val ok = a11y.dispatchLongPress(pt.x, pt.y, action.durationMs)
                finish(ok, "gesture", error = if (ok) null else "长按手势派发失败")
            }

            is Action.ClickElement -> {
                if (a11y == null) return finish(false, "a11y_node", error = "无障碍服务未连接")
                val node = snapshot?.nodes?.firstOrNull { it.id == action.id }
                    ?: return finish(false, "a11y_node", error = "目标控件已不在当前快照中")
                if (node.isPassword) return finish(false, "blocked", error = "禁止操作密码输入框")
                val ok = a11y.clickNode(node)
                if (ok) {
                    overlayManager.pulseClick(node.bounds.centerX, node.bounds.centerY)
                    finish(true, "a11y_node")
                } else {
                    if (geometry.geometryEpoch != lifecycleGuard.geometryEpoch) {
                        return finish(false, "gesture", error = "屏幕尺寸或旋转已变化，取消控件兜底点击")
                    }
                    val cx = node.bounds.centerX.coerceIn(0, (geometry.screenWidth - 1).coerceAtLeast(0))
                    val cy = node.bounds.centerY.coerceIn(0, (geometry.screenHeight - 1).coerceAtLeast(0))
                    val gestureOk = a11y.dispatchClick(cx, cy, 1)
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
                val ok = a11y.dispatchDrag(from.x, from.y, to.x, to.y, action.durationMs)
                finish(ok, "gesture", error = if (ok) null else "拖拽手势派发失败")
            }

            is Action.Stroke -> {
                if (a11y == null) return finish(false, "gesture", error = "无障碍服务未连接")
                val expectedEpoch = lifecycleGuard.geometryEpoch
                val ok = a11y.dispatchStroke(action.points, action.durationMs) { pt ->
                    CoordinateMapper.toPhysicalPoint(pt.x, pt.y, geometry, expectedEpoch)
                        ?.let { it.x to it.y }
                }
                finish(ok, "gesture", error = if (ok) null else "轨迹手势派发失败或坐标过期")
            }

            is Action.Scroll -> {
                val origin = CoordinateMapper.toPhysicalPoint(
                    action.x, action.y, geometry, expectedGeometryEpoch = lifecycleGuard.geometryEpoch,
                ) ?: return finish(false, "gesture", error = "滚动锚点无效或已旋转")
                if (a11y == null) return finish(false, "gesture", error = "无障碍服务未连接")
                // Align with macOS: dy < 0 scrolls content downward => finger swipes UP.
                val spanY = (geometry.contentRect.height * 0.42).toInt().coerceIn(120, 900)
                val spanX = (geometry.contentRect.width * 0.42).toInt().coerceIn(120, 700)
                val deltaY = if (action.dy != 0) ((action.dy.coerceIn(-2400, 2400) / 1000.0) * spanY).toInt() else 0
                val deltaX = if (action.dx != 0) ((action.dx.coerceIn(-2400, 2400) / 1000.0) * spanX).toInt() else 0
                val endX = (origin.x + deltaX).coerceIn(geometry.contentRect.left + 8, (geometry.contentRect.right - 8).coerceAtLeast(geometry.contentRect.left + 8))
                val endY = (origin.y + deltaY).coerceIn(geometry.contentRect.top + 8, (geometry.contentRect.bottom - 8).coerceAtLeast(geometry.contentRect.top + 8))
                val ok = a11y.dispatchDrag(origin.x, origin.y, endX, endY, 260)
                finish(ok, "gesture", error = if (ok) null else "滑动手势派发失败")
            }

            is Action.Text -> {
                if (a11y == null) return finish(false, "set_text", error = "无障碍服务未连接")
                if (a11y.hasPasswordFocus()) return finish(false, "blocked", error = "禁止向密码框输入文本")
                if (TextSecurity.containsSecret(action.text)) return finish(false, "blocked", error = "检测到疑似密钥或令牌，已拦截输入")
                val (livePkg, liveAct, liveTitle) = a11y.currentSurface()
                val snapPkg = snapshot?.packageName.orEmpty()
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
                // Level 1: ACTION_SET_TEXT + strict AddressBarGuard readback (blocks inline autocomplete drift)
                val setRes = a11y.setTextOnFocused(sanitized)
                val readbackOk = setRes.readback == null || AddressBarGuard.queryMatches(setRes.readback, sanitized)
                if (setRes.success && readbackOk) {
                    return finish(true, "set_text", readback = setRes.readback)
                }
                // Level 2: Optional API 33+ Accessibility IME commitText
                if (imeCommitEnabledProvider() && a11y.commitTextViaIme(sanitized)) {
                    return finish(true, "ime_commit", readback = sanitized)
                }
                // Level 3: Explicit opt-in controlled paste with sensitive pre-check & fast restore
                if (controlledPasteAllowed) {
                    if (clipboardPort.isCurrentClipSensitive()) {
                        return finish(false, "paste_controlled", error = "原剪贴板含敏感内容，已中止受控粘贴")
                    }
                    if (!clipboardPort.writeTemporarySensitiveText(sanitized)) {
                        return finish(false, "paste_controlled", error = "受控剪贴板准备失败")
                    }
                    return try {
                        val pasteRes = a11y.pasteOnFocused()
                        delay(180L)
                        finish(
                            dispatched = pasteRes.success,
                            path = "paste_controlled",
                            readback = pasteRes.readback,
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
                val norm = action.keys.map { it.trim().uppercase(Locale.ROOT) }
                when {
                    norm == listOf("BACKSPACE") -> {
                        val ok = a11y.backspaceOnFocused()
                        finish(ok, "set_text", error = if (ok) null else "当前无聚焦可编辑输入框")
                    }
                    norm == listOf("FORWARD_DELETE") -> {
                        val ok = a11y.forwardDeleteOnFocused()
                        finish(ok, "set_text", error = if (ok) null else "当前无聚焦可编辑输入框")
                    }
                    norm == listOf("CTRL", "A") || norm == listOf("CTRL+A") -> {
                        val ok = a11y.selectAllOnFocused()
                        finish(ok, "set_text", error = if (ok) null else "全选动作失败")
                    }
                    norm == listOf("RETURN") || norm == listOf("ENTER") -> {
                        finish(false, "unsupported", unsupported = true, error = "无障碍服务不支持通用回车键注入，请点击键盘或表单按钮")
                    }
                    else -> {
                        finish(false, "unsupported", unsupported = true, error = "Android 触屏端暂不支持按键组合：${norm.joinToString("+")}")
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
                if (PasswordManagerBlocklist.isHardBlockPackage(pkg, customHardBlockPackages = customHardBlockPackages)) {
                    return finish(false, "blocked", error = "目标包名属于敏感或支付应用，已拦截启动")
                }
                val launchIntent = context.packageManager.getLaunchIntentForPackage(pkg)?.apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                } ?: return finish(false, "launch", error = "应用无启动入口：$pkg")
                return try {
                    context.startActivity(launchIntent)
                    finish(true, "launch", readback = pkg)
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
                val tl = CoordinateMapper.toPhysicalPoint(
                    action.x, action.y, geometry, expectedGeometryEpoch = lifecycleGuard.geometryEpoch,
                ) ?: return finish(false, "global", error = "标注坐标无效或已旋转")
                val br = CoordinateMapper.toPhysicalPoint(
                    (action.x + action.w).coerceIn(0, 1000),
                    (action.y + action.h).coerceIn(0, 1000),
                    geometry,
                    expectedGeometryEpoch = lifecycleGuard.geometryEpoch,
                ) ?: tl
                overlayManager.showAnnotations(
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
                finish(true, "global")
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
                mgr.adjustStreamVolume(AudioManager.STREAM_MUSIC, AudioManager.ADJUST_TOGGLE_MUTE, AudioManager.FLAG_SHOW_UI)
                ExecutionOutcome(true, "device", readbackText = "volume_mute")
            }
            DeviceControlType.MEDIA_PLAY_PAUSE -> dispatchMediaKey(mgr, KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE, "play_pause")
            DeviceControlType.MEDIA_NEXT -> dispatchMediaKey(mgr, KeyEvent.KEYCODE_MEDIA_NEXT, "media_next")
            DeviceControlType.MEDIA_PREV -> dispatchMediaKey(mgr, KeyEvent.KEYCODE_MEDIA_PREVIOUS, "media_prev")
        }
    }

    override fun cancelActiveGestures() {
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
