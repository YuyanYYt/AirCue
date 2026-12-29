package com.aircue.android.engine

import com.aircue.android.safety.Action
import com.aircue.android.safety.CoordinateMapper
import com.aircue.android.safety.CoordinateMode
import com.aircue.android.safety.ScreenGeometry
import com.aircue.android.safety.WindowSnapshot
import kotlin.math.roundToInt

/**
 * Progress- and reversion-aware fast-burst loop detector.
 *
 * Port of AirCue macOS `FastBurstCycleDetector` (`SharedKVMemory.swift`):
 * - Detects 1-step, 2-step, and 3-step stuck repeating loops.
 * - Exempts legitimate productive repeats (e.g., typing calculator digits or scrolling 4 times)
 *   up to [PRODUCTIVE_PERIOD_1_CEILING], while immediately catching oscillation/reversion loops.
 */
class FastBurstCycleDetector(
    private val maxHistory: Int = DEFAULT_MAX_HISTORY
) {
    private data class Entry(
        val action: Action,
        val sig: String,
        val progressed: Boolean,
        val windowKey: String,
        val axDigest: Int,
        val packageName: String = "",
        val highRisk: Boolean = false,
    )

    private val lock = Any()
    private val entries = ArrayList<Entry>()

    fun reset() {
        synchronized(lock) {
            entries.clear()
        }
    }

    /**
     * Records one dispatched action and returns detected cycle length (`1`, `2`, or `3`), or `0`.
     */
    fun record(
        action: Action,
        progressed: Boolean = false,
        windowKey: String = "",
        axDigest: Int = 0,
        packageName: String = "",
        highRisk: Boolean = false,
    ): Int {
        if (!hasSideEffect(action)) return 0
        val sig = signature(action)
        val pkg = packageName.ifBlank { windowKey.substringBefore('|', "") }
        synchronized(lock) {
            entries.add(Entry(action, sig, progressed, windowKey, axDigest, pkg, highRisk))
            if (entries.size > maxHistory) {
                entries.removeAt(0)
            }
            return detectCycleLengthLocked()
        }
    }

    /**
     * Human-readable warning summarizing the detected loop so the model stops repeating it.
     * Formats coordinates strictly in [coordMode] using [geometry] so `IMAGE_PIXELS` sessions
     * never see polluted `0..1000` coordinates.
     */
    fun lastForbiddenHint(
        coordMode: CoordinateMode = CoordinateMode.NORMALIZED_1000,
        geometry: ScreenGeometry? = null,
    ): String? = synchronized(lock) {
        val len = detectCycleLengthLocked()
        if (len <= 0 || entries.isEmpty()) return@synchronized null
        val recent = entries.takeLast(len)
            .map { formatActionHint(it.action, it.sig, coordMode, geometry) }
            .distinct()
            .joinToString(" / ")
        val pkgPingPong = hasPackagePingPongLocked()
        if (pkgPingPong) {
            "检测到在两个应用之间反复切换循环（涉及：$recent），禁止继续按 BACK/HOME 或重复点击同一桌面图标；请直接调用 activate(app) 或换用页面内入口。"
        } else {
            "检测到重复无效动作循环（周期 $len，动作：$recent），请不要重复该操作，换用其他控件、坐标或先确认当前页面状态。"
        }
    }

    private fun formatActionHint(
        action: Action,
        fallbackSig: String,
        coordMode: CoordinateMode,
        geometry: ScreenGeometry?,
    ): String {
        if (coordMode != CoordinateMode.IMAGE_PIXELS || geometry == null || !geometry.isValid()) {
            return fallbackSig
        }
        fun unitToModelPx(ux: Int, uy: Int): Pair<Int, Int> {
            val phys = CoordinateMapper.toPhysicalPoint(ux, uy, geometry) ?: return ux to uy
            val cw = geometry.captureWidth
            val ch = geometry.captureHeight
            val relX = (phys.x - geometry.contentRect.left).coerceIn(0, geometry.contentRect.width)
            val relY = (phys.y - geometry.contentRect.top).coerceIn(0, geometry.contentRect.height)
            val mx = (relX.toDouble() * cw.toDouble() / geometry.contentRect.width.toDouble())
                .roundToInt().coerceIn(0, (cw - 1).coerceAtLeast(0))
            val my = (relY.toDouble() * ch.toDouble() / geometry.contentRect.height.toDouble())
                .roundToInt().coerceIn(0, (ch - 1).coerceAtLeast(0))
            return mx to my
        }
        return when (action) {
            is Action.Click -> {
                val (mx, my) = unitToModelPx(action.x, action.y)
                "click:${action.button.lowercase()}:${action.count}@$mx,$my"
            }
            is Action.LongPress -> {
                val (mx, my) = unitToModelPx(action.x, action.y)
                "long_press@$mx,$my"
            }
            is Action.Move -> {
                val (mx, my) = unitToModelPx(action.x, action.y)
                "move@$mx,$my"
            }
            is Action.Drag -> {
                val dy = action.to.y - action.from.y
                val dx = action.to.x - action.from.x
                if (kotlin.math.abs(dy) >= 150 && kotlin.math.abs(dx) * 2 <= kotlin.math.abs(dy)) {
                    fallbackSig
                } else if (kotlin.math.abs(dx) >= 150 && kotlin.math.abs(dy) * 2 <= kotlin.math.abs(dx)) {
                    fallbackSig
                } else {
                    val (fx, fy) = unitToModelPx(action.from.x, action.from.y)
                    val (tx, ty) = unitToModelPx(action.to.x, action.to.y)
                    "drag:$fx,$fy->$tx,$ty"
                }
            }
            is Action.Stroke -> {
                val first = action.points.firstOrNull()?.let { unitToModelPx(it.x, it.y) }
                val last = action.points.lastOrNull()?.let { unitToModelPx(it.x, it.y) }
                "stroke:${action.points.size}:${first?.first ?: 0},${first?.second ?: 0}->${last?.first ?: 0},${last?.second ?: 0}"
            }
            else -> fallbackSig
        }
    }

    private fun hasPackagePingPongLocked(): Boolean {
        if (entries.size < 4) return false
        val lastPkg = entries.last().packageName
        val prevPkg = entries[entries.lastIndex - 1].packageName
        // Require the latest step to have actually bounced back (clears once agent stays & acts in target app).
        if (lastPkg.isBlank() || prevPkg.isBlank() || lastPkg == prevPkg) return false
        // Exempt a single first-time activate(app) recovery recommended by lastForbiddenHint();
        // repeated activate(A) <-> activate(B) oscillations within the last 4 steps still trigger ping-pong.
        if (entries.last().sig.startsWith("activate:") &&
            entries.takeLast(4).count { it.sig.startsWith("activate:") } == 1
        ) {
            return false
        }
        val distinctRun = ArrayList<String>()
        for (e in entries) {
            if (e.packageName.isBlank()) continue
            if (distinctRun.lastOrNull() != e.packageName) {
                distinctRun.add(e.packageName)
            }
        }
        val m = distinctRun.size
        return m >= 4 &&
            distinctRun[m - 1] == distinctRun[m - 3] &&
            distinctRun[m - 2] == distinctRun[m - 4] &&
            distinctRun[m - 1] != distinctRun[m - 2]
    }

    fun detectCycleLength(): Int = synchronized(lock) { detectCycleLengthLocked() }

    private fun detectCycleLengthLocked(): Int {
        val n = entries.size
        if (n < 2) return 0

        // Period 1: repeated identical action
        if (entries[n - 1].sig == entries[n - 2].sig) {
            // Rule 1A: 2 consecutive non-progressing repeats -> immediate cycle
            if (!entries[n - 1].progressed && !entries[n - 2].progressed) {
                return 1
            }
            // Rule 1B: 3 consecutive identical actions reverting UI state (e.g., Play -> Pause -> Play)
            if (n >= 3 &&
                entries[n - 1].sig == entries[n - 3].sig &&
                entries[n - 1].windowKey.isNotEmpty() &&
                entries[n - 1].windowKey == entries[n - 3].windowKey &&
                entries[n - 1].axDigest == entries[n - 3].axDigest &&
                (entries[n - 1].windowKey != entries[n - 2].windowKey || entries[n - 1].axDigest != entries[n - 2].axDigest)
            ) {
                return 1
            }
            // Rule 1C: Runaway ceiling (12 for productive non-high-risk repeats, 5 for unprogressed/high-risk)
            var sameRun = 1
            for (idx in n - 2 downTo 0) {
                if (entries[idx].sig == entries[n - 1].sig) sameRun++ else break
            }
            val anyUnprogressedOrHighRisk = (n - sameRun until n).any { idx ->
                entries[idx].highRisk || !entries[idx].progressed
            }
            val ceiling = if (anyUnprogressedOrHighRisk) HIGH_RISK_PERIOD_1_CEILING else PRODUCTIVE_PERIOD_1_CEILING
            if (sameRun >= ceiling) {
                return 1
            }
        }

        // Surface package ping-pong guard (e.g. lark -> home -> lark -> home) resilient to bin/axDigest jitter
        if (hasPackagePingPongLocked()) {
            return 2
        }

        // Period 2..3: alternating oscillations (e.g., open -> close -> open -> close)
        for (period in 2..3) {
            if (n < period * 2) continue
            val recent = entries.subList(n - period, n).map { it.sig }
            val prior = entries.subList(n - period * 2, n - period).map { it.sig }
            if (recent != prior || recent.toSet().size <= 1) continue

            val hasStateContext = entries[n - 1].windowKey.isNotEmpty() &&
                entries[n - 1 - period].windowKey.isNotEmpty()
            val reverted = hasStateContext &&
                entries[n - 1].windowKey == entries[n - 1 - period].windowKey &&
                entries[n - 1].axDigest == entries[n - 1 - period].axDigest
            if (!entries[n - 1].progressed || !entries[n - 1 - period].progressed || reverted || !hasStateContext) {
                return period
            }
        }
        return 0
    }

    companion object {
        const val DEFAULT_MAX_HISTORY = 14
        const val PRODUCTIVE_PERIOD_1_CEILING = 12
        const val HIGH_RISK_PERIOD_1_CEILING = 5

        fun hasSideEffect(action: Action): Boolean = when (action) {
            is Action.Inspect,
            is Action.Move,
            is Action.Wait,
            is Action.Done,
            is Action.Ask,
            is Action.Annotate,
            Action.ClearAnnotations,
            Action.Release -> false
            else -> true
        }

        fun windowKey(snapshot: WindowSnapshot): String {
            val focused = snapshot.nodes.firstOrNull { it.focused }
            val fx = focused?.bounds?.let { "${it.left}x${it.top}" } ?: "-"
            return "${snapshot.packageName}|${snapshot.windowId}|${snapshot.title}|${focused?.className ?: ""}|$fx"
        }

        /**
         * Timer-filtered structural digest so ticking 1 Hz clocks/playback timers do not mask
         * genuine oscillation loops.
         */
        fun axDigest(snapshot: WindowSnapshot): Int {
            var h = 17
            h = 31 * h + snapshot.title.hashCode()
            val limit = minOf(snapshot.nodes.size, 48)
            for (i in 0 until limit) {
                val n = snapshot.nodes[i]
                val label = n.text.ifBlank { n.contentDescription }.trim()
                if (label.isEmpty() || looksLikeTimer(label)) continue
                h = 31 * h + n.className.hashCode()
                h = 31 * h + label.hashCode()
            }
            return h
        }

        fun signature(action: Action): String = when (action) {
            is Action.Click -> "click:${action.button.lowercase()}:${action.count}@${bin20(action.x)},${bin20(action.y)}"
            is Action.LongPress -> "long_press@${bin20(action.x)},${bin20(action.y)}"
            is Action.Move -> "move@${bin20(action.x)},${bin20(action.y)}"
            is Action.Scroll -> {
                if (kotlin.math.abs(action.dy) >= kotlin.math.abs(action.dx)) {
                    if (action.dy >= 0) "vscroll:up" else "vscroll:dn"
                } else {
                    if (action.dx >= 0) "hscroll:rt" else "hscroll:lt"
                }
            }
            is Action.ClickElement -> "click_element#${action.id}"
            is Action.Key -> "key:${action.keys.joinToString("+") { it.uppercase() }}"
            is Action.GlobalAction -> "global:${action.action.name}"
            is Action.Text -> "text:${CodePointUtil.takeCodePoints(action.text.trim(), 24)}"
            is Action.Search -> "search:${action.scope ?: ""}:${CodePointUtil.takeCodePoints(action.text.trim(), 24)}"
            is Action.Activate -> "activate:${action.app.trim().lowercase()}"
            is Action.Close -> "close:${action.closeTarget}:${action.app ?: ""}"
            is Action.Drag -> {
                val dx = action.to.x - action.from.x
                val dy = action.to.y - action.from.y
                // Collapse scroll-like long drags onto the same directional signature as Action.Scroll
                // so alternating `scroll` and `drag` at list bottom cannot escape loop detection.
                if (kotlin.math.abs(dy) >= 150 && kotlin.math.abs(dx) * 2 <= kotlin.math.abs(dy)) {
                    if (dy >= 0) "vscroll:up" else "vscroll:dn"
                } else if (kotlin.math.abs(dx) >= 150 && kotlin.math.abs(dy) * 2 <= kotlin.math.abs(dx)) {
                    if (dx >= 0) "hscroll:rt" else "hscroll:lt"
                } else {
                    "drag:${bin20(action.from.x)},${bin20(action.from.y)}->${bin20(action.to.x)},${bin20(action.to.y)}"
                }
            }
            is Action.Stroke -> {
                val first = action.points.firstOrNull()
                val last = action.points.lastOrNull()
                "stroke:${action.points.size}:${first?.x ?: 0},${first?.y ?: 0}->${last?.x ?: 0},${last?.y ?: 0}"
            }
            else -> action::class.simpleName ?: "unknown"
        }

        private fun bin20(v: Int): Int = (v / 20) * 20

        private val TIMER_PATTERN = Regex("^\\d{1,2}:\\d{2}(?::\\d{2})?$")
        private fun looksLikeTimer(label: String): Boolean = TIMER_PATTERN.matches(label)
    }
}
