package com.aircue.android.model

import com.aircue.android.safety.Action
import com.aircue.android.safety.GlobalActionType
import com.aircue.android.safety.ScreenNode
import com.aircue.android.safety.TextSecurity
import com.aircue.android.safety.WindowSnapshot
import com.aircue.android.telemetry.NanoClock
import java.text.Normalizer
import java.util.Locale

data class InstalledAppInfo(
    val packageName: String,
    val label: String,
    val aliases: List<String> = emptyList()
)

enum class DeviceControlType {
    VOLUME_UP,
    VOLUME_DOWN,
    MUTE,
    VOLUME_MUTE,
    VOLUME_UNMUTE,
    MEDIA_PLAY_PAUSE,
    MEDIA_PLAY,
    MEDIA_PAUSE,
    MEDIA_NEXT,
    MEDIA_PREV
}

sealed interface LocalPlanResult {
    /**
     * Proposed [Action] ONLY. Callers MUST pass this through `SafetyKernel`
     * (`ActionValidator` + `DestructiveGuard`) and `SingleActionDispatcher` before execution!
     */
    data class ActionProposal(val action: Action, val reason: String) : LocalPlanResult

    /**
     * Proposed non-screen device control (volume/media), still routed through `engine/`.
     */
    data class DeviceControl(val type: DeviceControlType, val reason: String) : LocalPlanResult
}

/**
 * L0 zero-latency Android local fast-path planner (<50ms, 0 Token).
 *
 * Security invariant:
 * - Strictly proposal-only: NEVER executes actions or bypasses `SafetyKernel`.
 * - Rejects dictation/clicks on password fields or secure windows.
 * - Continuation scrolling (15s TTL) is tightly bound to `(packageName, windowSignature, epoch)`
 *   and invalidated immediately on window change, lock/purge ([resetContinuation]), or expiry.
 */
class LocalActionPlanner(
    private val nanoClock: NanoClock = NanoClock.SYSTEM,
    private val continuationTtlMs: Long = DEFAULT_CONTINUATION_TTL_MS
) {
    private data class ScrollMemory(
        val packageName: String,
        val windowSignature: String,
        val epoch: Long,
        val dx: Int,
        val dy: Int,
        val updatedAtNanos: Long
    )

    private val lock = Any()
    private var lastScroll: ScrollMemory? = null

    fun resetContinuation() {
        synchronized(lock) { lastScroll = null }
    }

    /**
     * Records a dispatched scroll action so same-window continuation ("再滚一下") is only primed
     * AFTER execution succeeds.
     */
    fun recordScrollExecuted(
        action: Action.Scroll,
        snapshot: WindowSnapshot?,
        epoch: Long,
    ) {
        if (snapshot == null || snapshot.isSecureWindow) return
        synchronized(lock) {
            lastScroll = ScrollMemory(
                packageName = snapshot.packageName,
                windowSignature = snapshot.signature,
                epoch = epoch,
                dx = action.dx,
                dy = action.dy,
                updatedAtNanos = nanoClock.nowNanos()
            )
        }
    }

    /**
     * Matches unambiguous L0 commands. Returns `null` when the command requires VLM/L1 planning.
     */
    fun plan(
        rawGoal: String,
        snapshot: WindowSnapshot?,
        epoch: Long,
        installedApps: List<InstalledAppInfo> = emptyList(),
        recordScrollImmediately: Boolean = false,
    ): LocalPlanResult? {
        val cleaned = cleanGoal(rawGoal)
        if (cleaned.isEmpty()) return null

        // 1. Global navigation (unambiguous single commands only).
        matchGlobalAction(cleaned)?.let { return it }

        // 2. Volume / media controls.
        matchDeviceControl(cleaned)?.let { return it }

        // 3. Open / switch installed app (exact or unique normalized match).
        matchOpenApp(cleaned, installedApps)?.let { return it }

        // 4. Scroll / page turn (plus 15s same-window continuation).
        matchScroll(cleaned, snapshot, epoch, recordScrollImmediately)?.let { return it }

        // Everything touching current window content requires a valid non-secure snapshot.
        if (snapshot == null || snapshot.isSecureWindow) return null

        // 5. Literal dictation into focused non-password editable node.
        matchDictation(cleaned, snapshot)?.let { return it }

        // 6. Unique exact / ellipsis / count-badge clickable A11y node match.
        matchNamedControl(cleaned, snapshot)?.let { return it }

        return null
    }

    private fun matchGlobalAction(goal: String): LocalPlanResult.ActionProposal? {
        if (hasAmbiguousRoutingMarker(goal)) return null
        val rawKey = normalizeKey(stripTrailingPunct(goal))
        val key = normalizeKey(stripTrailingParticles(goal))
        val action = globalActionForKey(rawKey) ?: globalActionForKey(key) ?: return null
        return LocalPlanResult.ActionProposal(
            action = Action.GlobalAction(action),
            reason = "L0 全局动作：${action.name}"
        )
    }

    private fun globalActionForKey(key: String): GlobalActionType? = when (key) {
        "返回", "后退", "退回", "back", "goback",
        "返回上一个页面", "返回上一页", "返回上个页面",
        "回到上一页", "回到上一个页面",
        "退回上一页", "退回上一个页面",
        "返回上一级", "上一级" -> GlobalActionType.BACK
        "桌面", "回桌面", "返回桌面", "主屏幕", "回到主屏幕", "回到桌面", "home", "gohome" -> GlobalActionType.HOME
        "最近任务", "多任务", "任务列表", "后台任务", "recents", "recentapps" -> GlobalActionType.RECENTS
        else -> null
    }

    private fun matchDeviceControl(goal: String): LocalPlanResult.DeviceControl? {
        if (hasAmbiguousRoutingMarker(goal)) return null
        val rawKey = normalizeKey(stripTrailingPunct(goal))
        val key = normalizeKey(stripTrailingParticles(goal))
        val type = deviceControlForKey(rawKey) ?: deviceControlForKey(key) ?: return null
        return LocalPlanResult.DeviceControl(type = type, reason = "L0 媒体/音量控制：${type.name}")
    }

    private fun deviceControlForKey(key: String): DeviceControlType? = when (key) {
        "大声点", "调大音量", "增大音量", "音量加", "声音大一点", "音量大一点", "volumeup" -> DeviceControlType.VOLUME_UP
        "小声点", "调小音量", "降低音量", "音量减", "声音小一点", "音量小一点", "volumedown" -> DeviceControlType.VOLUME_DOWN
        "静音", "闭嘴静音", "mute" -> DeviceControlType.VOLUME_MUTE
        "取消静音", "解除静音", "恢复声音", "unmute" -> DeviceControlType.VOLUME_UNMUTE
        "播放", "继续播放", "恢复播放", "play" -> DeviceControlType.MEDIA_PLAY
        "暂停", "暂停播放", "pause" -> DeviceControlType.MEDIA_PAUSE
        "播放暂停", "切换播放", "playpause" -> DeviceControlType.MEDIA_PLAY_PAUSE
        "下一首", "下一曲", "切歌", "nexttrack", "nextsong" -> DeviceControlType.MEDIA_NEXT
        "上一首", "上一曲", "previoustrack", "previoussong" -> DeviceControlType.MEDIA_PREV
        else -> null
    }

    private fun matchOpenApp(goal: String, installedApps: List<InstalledAppInfo>): LocalPlanResult.ActionProposal? {
        if (installedApps.isEmpty() || hasAmbiguousRoutingMarker(goal)) return null
        val trimmed = stripTrailingPunct(goal)
        return matchOpenAppExact(trimmed, installedApps)
            ?: stripTrailingParticles(trimmed).takeIf { it != trimmed }?.let { matchOpenAppExact(it, installedApps) }
    }

    private fun matchOpenAppExact(trimmed: String, installedApps: List<InstalledAppInfo>): LocalPlanResult.ActionProposal? {
        // Reject compound commands so L1 handles multi-step instructions.
        if (COMPOUND_MARKERS.any { trimmed.contains(it) }) return null
        val lowerTrimmed = trimmed.lowercase(Locale.ROOT)
        val verb = OPEN_APP_VERBS.firstOrNull { v ->
            if (v.all { it.code < 128 }) {
                lowerTrimmed.startsWith("$v ")
            } else {
                trimmed.startsWith(v)
            }
        } ?: return null
        val target = trimmed.substring(verb.length).trim()
        if (target.isEmpty() || target.contains('/') || target.contains('\\') || target.contains("..")) return null
        val targetKey = normalizeKey(target)
        if (targetKey.isEmpty()) return null

        val matches = installedApps.filter { app ->
            normalizeKey(app.label) == targetKey ||
                normalizeKey(app.packageName) == targetKey ||
                app.aliases.any { normalizeKey(it) == targetKey }
        }
        if (matches.size != 1) return null
        val chosen = matches.first()
        return LocalPlanResult.ActionProposal(
            action = Action.Activate(chosen.packageName),
            reason = "L0 打开应用：${chosen.label}"
        )
    }

    private fun matchScroll(
        goal: String,
        snapshot: WindowSnapshot?,
        epoch: Long,
        recordScrollImmediately: Boolean = false,
    ): LocalPlanResult.ActionProposal? {
        if (hasAmbiguousRoutingMarker(goal)) return null
        val rawKey = normalizeKey(stripTrailingPunct(goal))
        val key = normalizeKey(stripTrailingParticles(goal))

        // Explicit scroll direction.
        val delta: Pair<Int, Int>? = scrollDeltaForKey(rawKey) ?: scrollDeltaForKey(key)
        if (delta != null) {
            if (recordScrollImmediately && snapshot != null && !snapshot.isSecureWindow) {
                synchronized(lock) {
                    lastScroll = ScrollMemory(
                        packageName = snapshot.packageName,
                        windowSignature = snapshot.signature,
                        epoch = epoch,
                        dx = delta.first,
                        dy = delta.second,
                        updatedAtNanos = nanoClock.nowNanos()
                    )
                }
            }
            return LocalPlanResult.ActionProposal(
                action = Action.Scroll(x = 500, y = 500, dx = delta.first, dy = delta.second),
                reason = "L0 滚动"
            )
        }

        // 15s same-window continuation phrase ("再滚一下" / "再翻一页" / "继续滑").
        if (rawKey in CONTINUATION_SCROLL_PHRASES || key in CONTINUATION_SCROLL_PHRASES) {
            val now = nanoClock.nowNanos()
            val validMemory = synchronized(lock) {
                val mem = lastScroll ?: return@synchronized null
                val ageMs = (now - mem.updatedAtNanos) / 1_000_000L
                val sameWindow = snapshot != null &&
                    !snapshot.isSecureWindow &&
                    mem.packageName == snapshot.packageName &&
                    mem.windowSignature == snapshot.signature &&
                    mem.epoch == epoch &&
                    ageMs in 0..continuationTtlMs
                if (!sameWindow) {
                    lastScroll = null
                    null
                } else if (recordScrollImmediately) {
                    mem.copy(updatedAtNanos = now).also { lastScroll = it }
                } else {
                    mem
                }
            } ?: return null

            return LocalPlanResult.ActionProposal(
                action = Action.Scroll(x = 500, y = 500, dx = validMemory.dx, dy = validMemory.dy),
                reason = "L0 同窗续滚"
            )
        }
        return null
    }

    private fun scrollDeltaForKey(key: String): Pair<Int, Int>? = when (key) {
        "下滑", "向下滚", "往下滚", "向下滑", "往下滑", "向下滑动", "往下滑动", "下一页", "下翻", "往下翻", "翻下一页", "scrolldown", "pagedown" ->
            0 to -DEFAULT_SCROLL_DELTA
        "上滑", "向上滚", "往上滚", "向上滑", "往上滑", "向上滑动", "往上滑动", "上一页", "上翻", "往上翻", "scrollup", "pageup" ->
            0 to DEFAULT_SCROLL_DELTA
        // Finger swipe direction vs content/viewport scroll direction:
        "左滑", "向左滑", "往左滑" ->
            -DEFAULT_SCROLL_DELTA to 0
        "右滑", "向右滑", "往右滑" ->
            DEFAULT_SCROLL_DELTA to 0
        "向左滚", "往左滚", "scrollleft" ->
            DEFAULT_SCROLL_DELTA to 0
        "向右滚", "往右滚", "scrollright" ->
            -DEFAULT_SCROLL_DELTA to 0
        else -> null
    }

    private fun matchDictation(goal: String, snapshot: WindowSnapshot): LocalPlanResult.ActionProposal? {
        val focused = snapshot.nodes.firstOrNull { it.focused } ?: return null
        if (!focused.editable || focused.isPassword) return null
        val text = extractDictatedText(goal) ?: return null
        if (TextSecurity.containsSecret(text)) return null
        return LocalPlanResult.ActionProposal(
            action = Action.Text(text),
            reason = "L0 聚焦框字面听写"
        )
    }

    private fun matchNamedControl(goal: String, snapshot: WindowSnapshot): LocalPlanResult.ActionProposal? {
        if (snapshot.nodes.isEmpty()) return null
        if (hasAmbiguousRoutingMarker(goal)) return null
        return matchNamedControlExact(goal, snapshot)
            ?: stripTrailingParticles(goal, includeQuestionParticle = false)
                .takeIf { it != stripTrailingPunct(goal) }
                ?.let { matchNamedControlExact(it, snapshot) }
    }

    private fun matchNamedControlExact(goal: String, snapshot: WindowSnapshot): LocalPlanResult.ActionProposal? {
        val targetName = extractClickTargetName(goal) ?: return null
        val targetKey = normalizeKey(targetName)
        if (targetKey.isEmpty()) return null

        // Strictly literal matching only — NEVER blind-click non-literal homophones in L0!
        val rawMatches = snapshot.nodes.filter { node ->
            if ((!node.clickable && !node.hasClickableAncestor) || node.isPassword) return@filter false
            val effectiveBounds = if (node.clickable) {
                node.bounds
            } else {
                node.clickableAncestorBounds?.takeIf { !it.isEmpty } ?: node.bounds
            }
            if (effectiveBounds.isEmpty) return@filter false
            val label = node.text.trim().ifEmpty { node.contentDescription.trim() }
            if (label.isEmpty()) return@filter false
            labelMatches(label, targetKey)
        }
        // Collapse child text nodes whose clickable ancestor itself already matched the same label.
        val clickableBoundsSet = rawMatches.filter { it.clickable }.map { it.bounds }.toSet()
        val matches = rawMatches.filter { node ->
            node.clickable || node.clickableAncestorBounds == null || node.clickableAncestorBounds !in clickableBoundsSet
        }
        if (matches.size != 1) return null
        val item = matches.first()
        if (item.id !in 1..256) return null
        return LocalPlanResult.ActionProposal(
            action = Action.ClickElement(item.id),
            reason = "L0 唯一控件匹配：${item.text.ifEmpty { item.contentDescription }}"
        )
    }

    internal fun hasAmbiguousRoutingMarker(goal: String): Boolean {
        val normalized = Normalizer.normalize(TextSecurity.stripInvisibleChars(goal), Normalizer.Form.NFKC)
            .lowercase(Locale.ROOT)
            .trim()
        if (normalized.isEmpty()) return true
        if (normalized.endsWith('?') || normalized.endsWith('？') || normalized.contains('?') || normalized.contains('？')) {
            return true
        }
        return AMBIGUOUS_ROUTING_MARKERS.any { normalized.contains(it) }
    }

    private fun extractDictatedText(goal: String): String? {
        var phrase = goal.trim()
        for (lead in LEADING_FILLERS) {
            if (phrase.startsWith(lead)) phrase = phrase.substring(lead.length).trim()
        }
        val verb = DICTATION_VERBS.firstOrNull { phrase.startsWith(it) } ?: return null
        var body = phrase.substring(verb.length).trim()
        if (body.isNotEmpty() && (body[0] == '：' || body[0] == ':')) {
            body = body.substring(1).trim()
        }
        if (body.isEmpty() || body.contains('\n') || body.contains('\r')) return null
        val closeQuote = body.firstOrNull()?.let { QUOTE_PAIRS[it] }
        if (closeQuote != null) {
            val closeIdx = body.indexOf(closeQuote, startIndex = 1)
            if (closeIdx <= 1) return null
            val trailing = body.substring(closeIdx + 1)
            if (!trailing.all { it.isWhitespace() || it == '。' || it == '！' || it == '!' }) return null
            val inner = body.substring(1, closeIdx)
            return inner.takeIf { it.isNotBlank() }
        }
        if (verb == "原样输入") return body
        if (DICTATION_CLAUSE_BREAKERS.any { body.contains(it) }) return null
        return body
    }

    private fun extractClickTargetName(goal: String): String? {
        val trimmed = stripTrailingPunct(goal)
        // Reject ordinal ranks ("第几行第几个") and section-qualified references ("谷歌下面的重要").
        if (ORDINAL_REGEX.containsMatchIn(trimmed) || SECTION_QUALIFIERS.any { trimmed.contains(it) }) {
            return null
        }
        if (COMPOUND_MARKERS.any { trimmed.contains(it) }) return null
        val verb = CLICK_VERBS.firstOrNull { trimmed.startsWith(it) } ?: return null
        var name = trimmed.substring(verb.length).trim()
        for (suffix in listOf("按钮", "标签", "选项", "图标")) {
            if (name.endsWith(suffix) && name.length > suffix.length) {
                name = name.dropLast(suffix.length).trim()
            }
        }
        if (name.isEmpty() || name.length > 24) return null
        return name
    }

    private fun cleanGoal(raw: String): String {
        var s = TextSecurity.stripInvisibleChars(raw).trim()
        for (prefix in listOf("请帮我", "帮我", "请你", "麻烦你", "麻烦", "请")) {
            if (s.startsWith(prefix)) {
                s = s.substring(prefix.length).trim()
                break
            }
        }
        return s
    }

    private fun stripTrailingPunct(s: String): String =
        s.trimEnd { it.isWhitespace() || it in "。！？!?.，,；;" }

    private fun stripTrailingParticles(s: String, includeQuestionParticle: Boolean = true): String {
        val particles = if (includeQuestionParticle) TRAILING_PARTICLES else TRAILING_PARTICLES_NO_NE
        var out = stripTrailingPunct(s)
        var changed = true
        while (changed && out.isNotEmpty()) {
            changed = false
            for (p in particles) {
                if (out.endsWith(p) && out.length > p.length) {
                    out = stripTrailingPunct(out.dropLast(p.length))
                    changed = true
                    break
                }
            }
        }
        return out
    }

    private fun normalizeKey(text: String): String {
        val nfkc = Normalizer.normalize(TextSecurity.stripInvisibleChars(text), Normalizer.Form.NFKC)
        return nfkc.lowercase(Locale.ROOT).filter { !it.isWhitespace() }
    }

    internal fun labelMatches(rawLabel: String, targetKey: String): Boolean {
        val value = normalizeKey(rawLabel)
        if (value == targetKey) return true
        for (dots in listOf("…", "...")) {
            if (value.endsWith(dots) && value.dropLast(dots.length) == targetKey) return true
        }
        if (value.endsWith(')') || value.endsWith('）')) {
            val openIdx = value.indexOfLast { it == '(' || it == '（' }
            if (openIdx > 0 && value.substring(0, openIdx) == targetKey) {
                val badge = value.substring(openIdx + 1, value.length - 1)
                if (badge.isNotEmpty() && badge.all { it.isDigit() }) return true
            }
        }
        return false
    }

    companion object {
        const val DEFAULT_CONTINUATION_TTL_MS = 15_000L
        const val DEFAULT_SCROLL_DELTA = 720

        private val OPEN_APP_VERBS = listOf("打开应用", "切换到", "切换到应用", "启动", "打开", "open", "launch")
        private val CLICK_VERBS = listOf("点击", "点一下", "轻点", "点开", "点")
        private val DICTATION_VERBS = listOf("原样输入", "输入文字", "写入文字")
        private val LEADING_FILLERS = listOf("然后", "接着", "再", "请", "帮我")
        private val COMPOUND_MARKERS = listOf("然后", "接着", "并且", "并按", "再按", "再点", "后按", "输入")
        private val SECTION_QUALIFIERS = listOf("下面", "上面", "左边", "右边", "旁边", "里面", "里面那个", "底部", "顶部")
        private val ORDINAL_REGEX = Regex("第[0-9一二三四五六七八九十百]+[个行条列项页张]")
        private val DICTATION_CLAUSE_BREAKERS = listOf("然后", "接着", "并且", "并按", "再按", "再点", "后按", "帮我", "。", "，", ",", ";", "；")
        private val QUOTE_PAIRS = mapOf('“' to '”', '「' to '」', '『' to '』', '‘' to '’', '"' to '"')

        private val TRAILING_PARTICLES = listOf("一下", "吧", "啊", "呢", "呀")
        private val TRAILING_PARTICLES_NO_NE = listOf("一下", "吧", "啊", "呀")
        private val CONTINUATION_SCROLL_PHRASES = setOf(
            "再滚一下", "再滚一点", "再滑一下", "再滑一点", "再翻一页", "继续滚", "继续滑", "继续翻", "继续往下", "继续往上", "再来一页"
        )
        private val AMBIGUOUS_ROUTING_MARKERS = listOf(
            "不要", "别点", "不用", "不是", "算了", "改成", "改点", "换成", "换点",
            "还是", "或者", "如果", "要是", "能不能", "可不可以", "要不要", "是不是",
            "是否", "应该", "可能", "好像", "不确定", "哪个", "哪一个", "吗", "呢",
            "don't", "do not", "instead", "maybe", "whether", "should i", "could you", "which "
        )
    }
}
