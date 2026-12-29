package com.aircue.android.engine

import com.aircue.android.safety.Action
import com.aircue.android.safety.IntRect
import com.aircue.android.safety.ReviewContext
import com.aircue.android.safety.ReviewResult
import com.aircue.android.safety.ReviewVerdict
import com.aircue.android.safety.ScreenNode
import com.aircue.android.safety.WindowSnapshot

/**
 * Strictly bounded micro-batch executor with 5 circuit breakers AND RFC-v2 mandatory per-step
 * safety re-review against fresh [WindowSnapshot] + [ReviewContext].
 *
 * Allowed micro-sequences (max 4 steps, at most 1 click on step 1 only):
 * - `click/click_element -> text (-> RETURN)`
 * - `click/click_element -> CTRL+A -> text (-> RETURN)` (or safe form `TAB` without `RETURN`)
 * - `text -> TAB -> text` (single-line non-password fields only; never combined with `RETURN`)
 * - `click/click_element -> wait(<=600ms)`
 *
 * Security invariant (RFC-v2 §4.5):
 * Every queued step MUST re-run [safetyReview] on the fresh snapshot right before dispatch;
 * ANY step returning `CONFIRM` or `BLOCK` immediately invalidates the rest of the batch.
 */
class ActionBatch private constructor(
    private val remaining: ArrayDeque<Action>,
    private val packageName: String,
    private val windowId: Int,
    private val windowTitle: String,
    private val windowSignature: String,
    private val startEpoch: Long,
    private val initialNodes: List<ScreenNode>,
    initialAwaitingFeedback: Boolean,
    initialTabOrigin: IntRect?
) {
    private var awaitingFeedback: Boolean = initialAwaitingFeedback
    private var lastDispatchedKind: String? = null
    private var lastFeedbackChanged: Boolean = true
    private var lastFeedbackFocusMoved: Boolean = false
    private var lastFeedbackFocusReady: Boolean = false
    private var lastFeedbackClickedEditable: Boolean = false
    private var tabOriginFocusedBounds: IntRect? = initialTabOrigin
    private var pendingPostTabCheck: Boolean = initialTabOrigin != null
    private val droppedLog = ArrayList<Action>()
    var lastAbortReason: String? = null
        private set

    val isEmpty: Boolean get() = remaining.isEmpty()

    /** Cumulative audit trail of queued actions that were dropped/aborted without executing. */
    val droppedRemaining: List<Action> get() = droppedLog.toList()

    /** Clears pending actions, records them into [droppedRemaining], and returns the newly dropped list. */
    fun abortBatch(reason: String? = null): List<Action> {
        if (reason != null && lastAbortReason == null) {
            lastAbortReason = reason
        }
        val dropped = if (remaining.isEmpty()) {
            emptyList()
        } else {
            remaining.toList().also { droppedLog.addAll(it) }
        }
        remaining.clear()
        awaitingFeedback = false
        lastFeedbackFocusReady = false
        lastFeedbackClickedEditable = false
        tabOriginFocusedBounds = null
        pendingPostTabCheck = false
        return dropped
    }

    /** Drains all unexecuted remaining actions, preserving them in [droppedRemaining]. */
    fun drainRemaining(): List<Action> = abortBatch()

    fun invalidate() {
        abortBatch()
    }

    private fun abortWithCandidate(candidate: Action, reason: String): Action? {
        if (lastAbortReason == null) {
            lastAbortReason = reason
        }
        droppedLog.add(candidate)
        if (remaining.isNotEmpty()) {
            droppedLog.addAll(remaining)
            remaining.clear()
        }
        awaitingFeedback = false
        lastFeedbackFocusReady = false
        lastFeedbackClickedEditable = false
        tabOriginFocusedBounds = null
        pendingPostTabCheck = false
        return null
    }

    /**
     * Records feedback from the action that just executed.
     * Returns any queued actions dropped because the batch had to abort.
     */
    fun recordFeedback(
        action: Action,
        changed: Boolean,
        focusMoved: Boolean,
        focusReady: Boolean = false,
        clickedEditable: Boolean = false
    ): List<Action> {
        awaitingFeedback = false
        lastDispatchedKind = action::class.simpleName
        lastFeedbackChanged = changed
        lastFeedbackFocusMoved = focusMoved
        lastFeedbackFocusReady = focusReady
        lastFeedbackClickedEditable = clickedEditable
        if (!changed && !focusMoved && !focusReady) {
            if ((action is Action.Click || action is Action.ClickElement) && remaining.firstOrNull() !is Action.Wait) {
                return abortBatch("前置点击未产生变化，已中止后续微批动作")
            } else if (action is Action.Text || action is Action.Key) {
                return abortBatch("前置输入/按键未生效或无变化，已中止后续微批动作")
            }
        }
        return emptyList()
    }

    /**
     * Pops the next action ONLY if all 5 circuit breakers AND fresh [safetyReview] return `ALLOW`.
     * Returns `null` and records dropped actions in [droppedRemaining] on any mismatch, password field,
     * focus failure, unsupported IME `RETURN`, `CONFIRM`, or `BLOCK`.
     */
    fun next(
        freshSnapshot: WindowSnapshot,
        currentEpoch: Long,
        baseReviewContext: ReviewContext,
        safetyReview: (Action, ReviewContext) -> ReviewResult
    ): Action? {
        if (awaitingFeedback || remaining.isEmpty()) return null

        // Circuit Breaker 1: epoch / voice barge-in invalidation
        if (currentEpoch != startEpoch) {
            abortBatch("会话已中断，批动作作废")
            return null
        }

        // Circuit Breaker 2: app / window / title jump (do NOT invalidate on node-text signature changes during typing)
        if (freshSnapshot.packageName != packageName ||
            freshSnapshot.windowId != windowId ||
            freshSnapshot.title != windowTitle
        ) {
            abortBatch("前台窗口或标题已切换，批动作作废")
            return null
        }

        // Circuit Breaker 3: secure window or password field (guard multi-focused snapshots too)
        val focusedNode = freshSnapshot.nodes.firstOrNull { it.focused }
        if (freshSnapshot.isSecureWindow ||
            focusedNode?.isPassword == true ||
            freshSnapshot.nodes.any { it.isPassword && it.focused } ||
            baseReviewContext.isPasswordField || baseReviewContext.isSecureWindow || baseReviewContext.isKeyguardLocked
        ) {
            abortBatch("检测到密码或安全窗口，已中止批动作")
            return null
        }

        var candidate = remaining.removeFirst()

        // Circuit Breaker 4: sticky post-TAB focus movement guard
        if (pendingPostTabCheck) {
            val origin = tabOriginFocusedBounds
            val currentBounds = focusedNode?.bounds
            if ((!lastFeedbackFocusMoved && !lastFeedbackFocusReady) || focusedNode == null || !focusedNode.editable ||
                origin == null || currentBounds == null || sameBounds(origin, currentBounds)
            ) {
                return abortWithCandidate(candidate, "TAB 后焦点未移动到新输入框，已中止后续动作")
            }
            pendingPostTabCheck = false
        } else if (candidate is Action.Text) {
            val editableFocused = focusedNode?.editable == true
            val focusConfirmed = when (lastDispatchedKind) {
                "Click", "ClickElement" -> lastFeedbackFocusMoved || lastFeedbackFocusReady || (lastFeedbackClickedEditable && lastFeedbackChanged)
                "Key" -> lastFeedbackChanged || lastFeedbackFocusMoved
                "Text" -> lastFeedbackChanged
                else -> lastFeedbackFocusMoved
            }
            if (!editableFocused || !focusConfirmed) {
                return abortWithCandidate(candidate, "目标输入框未确认聚焦，已中止输入动作")
            }
        }

        // Trailing RETURN guard: only allow IME Enter on single-line inputs that declare supportsImeEnter.
        if (candidate is Action.Key && normalizedChord(candidate) == "RETURN") {
            if (focusedNode?.supportsImeEnter != true || focusedNode.isMultiLine) {
                return abortWithCandidate(candidate, "当前输入框不支持回车提交或为多行框，请改点界面搜索/发送按钮")
            }
        }

        // Pre-TAB guard: only leave an editable field with known bounds
        if (candidate is Action.Key && normalizedChord(candidate) == "TAB") {
            if (focusedNode == null || !focusedNode.editable || focusedNode.bounds.isEmpty) {
                return abortWithCandidate(candidate, "当前无有效可编辑焦点，已中止 TAB")
            }
            tabOriginFocusedBounds = focusedNode.bounds
            pendingPostTabCheck = true
        }

        // Circuit Breaker 5: rebind ClickElement uniquely (defensive even though 2nd click is banned)
        if (candidate is Action.ClickElement) {
            val original = initialNodes.firstOrNull { it.id == candidate.id }
            if (original == null || !original.isEnabled || !original.clickable) {
                return abortWithCandidate(candidate, "目标控件状态已变更，无法重绑定")
            }
            val exactMatches = freshSnapshot.nodes.filter {
                it.className == original.className &&
                    it.text == original.text &&
                    it.contentDescription == original.contentDescription &&
                    it.viewId == original.viewId &&
                    it.windowId == original.windowId &&
                    it.isEnabled &&
                    it.clickable &&
                    sameBounds(it.bounds, original.bounds, tolerance = REBIND_BOUNDS_TOLERANCE_PX)
            }
            if (exactMatches.size != 1) {
                return abortWithCandidate(candidate, "目标控件在最新画面不唯一，无法重绑定")
            }
            candidate = Action.ClickElement(exactMatches[0].id)
        }

        // RFC-v2 Mandatory Per-Step Safety Re-Review: reject CONFIRM or BLOCK inside batches!
        val targetNode = if (candidate is Action.ClickElement) {
            freshSnapshot.nodes.firstOrNull { it.id == candidate.id }
        } else {
            focusedNode
        }
        val stepContext = baseReviewContext.copy(
            packageName = freshSnapshot.packageName,
            activityName = freshSnapshot.activityName,
            windowTitle = freshSnapshot.title,
            focusedClassName = focusedNode?.className ?: "",
            targetClassName = targetNode?.className ?: "",
            targetIsEditable = targetNode?.editable ?: false,
            targetIsClickable = targetNode?.clickable ?: false,
            targetLabel = targetNode?.let { it.text.ifBlank { it.contentDescription } } ?: "",
            isPasswordField = focusedNode?.isPassword == true || targetNode?.isPassword == true,
            isSecureWindow = freshSnapshot.isSecureWindow || baseReviewContext.isSecureWindow,
            userConfirmed = false // Batch steps may NEVER carry user confirmation
        )
        val review = safetyReview(candidate, stepContext)
        if (review.verdict != ReviewVerdict.ALLOW) {
            return abortWithCandidate(candidate, review.reason.ifBlank { "安全审查拦截" })
        }

        awaitingFeedback = FastBurstCycleDetector.hasSideEffect(candidate)
        return candidate
    }

    companion object {
        const val MAX_TOTAL_STEPS = 4
        const val REBIND_BOUNDS_TOLERANCE_PX = 36 // ~12dp at 3x density

        private val ALLOWED_FIRST_CHORDS = setOf("TAB", "CTRL+A", "CTRL+L", "CTRL+F")
        private val BANNED_BATCH_CHORDS = setOf(
            "SHIFT+TAB",
            "BACKSPACE",
            "FORWARD_DELETE",
            "CTRL+C",
            "CTRL+X",
            "CTRL+V"
        )

        /**
         * Creates a bounded micro-batch from actions that have ALREADY been coordinate-normalized
         * and validated at the `model/` / planner boundary.
         */
        fun tryCreate(
            actions: List<Action>,
            snapshot: WindowSnapshot,
            epoch: Long
        ): ActionBatch? {
            if (actions.size < 2 || actions.size > MAX_TOTAL_STEPS) return null
            val first = actions[0]
            val tail = actions.subList(1, actions.size)
            if (!isAllowedShape(first, tail)) return null
            val focused = snapshot.nodes.firstOrNull { it.focused }
            val hasTrailingReturn = tail.any { it is Action.Key && normalizedChord(it) == "RETURN" }
            // Disallow `text -> RETURN` (no preceding click) on surfaces with zero editable focus
            // (custom-drawn/WebView) or where the focused field does not support single-line IME Enter.
            if (hasTrailingReturn && first !is Action.Click && first !is Action.ClickElement) {
                if (focused == null || !focused.editable || !focused.supportsImeEnter || focused.isMultiLine) {
                    return null
                }
            }
            val tabOrigin = if (first is Action.Key && normalizedChord(first) == "TAB") {
                if (focused == null || !focused.editable || focused.bounds.isEmpty) return null
                focused.bounds
            } else {
                null
            }
            return ActionBatch(
                remaining = ArrayDeque(tail),
                packageName = snapshot.packageName,
                windowId = snapshot.windowId,
                windowTitle = snapshot.title,
                windowSignature = snapshot.signature,
                startEpoch = epoch,
                initialNodes = snapshot.nodes,
                initialAwaitingFeedback = FastBurstCycleDetector.hasSideEffect(first),
                initialTabOrigin = tabOrigin
            )
        }

        fun isAllowedShape(first: Action, tail: List<Action>): Boolean {
            if (tail.isEmpty() || tail.size + 1 > MAX_TOTAL_STEPS) return false
            val firstAllowed = when (first) {
                is Action.Click, is Action.ClickElement, is Action.Text -> true
                is Action.Key -> {
                    val chord = normalizedChord(first)
                    chord !in BANNED_BATCH_CHORDS && chord in ALLOWED_FIRST_CHORDS
                }
                else -> false
            }
            if (!firstAllowed) return false

            val all = listOf(first) + tail
            val chords = all.filterIsInstance<Action.Key>().map(::normalizedChord)
            val tabCount = chords.count { it == "TAB" }
            if (tabCount > 1) return false
            if (tabCount > 0 && chords.any { it == "RETURN" }) return false

            for ((idx, act) in tail.withIndex()) {
                when (act) {
                    is Action.Text -> Unit
                    is Action.Key -> {
                        val chord = normalizedChord(act)
                        if (chord in BANNED_BATCH_CHORDS) return false
                        if (chord != "RETURN" && chord != "TAB" && chord != "CTRL+A") return false
                    }
                    is Action.Wait -> {
                        if (idx != 0) return false
                        if (first !is Action.Click && first !is Action.ClickElement) return false
                        if (act.ms !in 0..600) return false
                    }
                    else -> return false
                }
            }
            return true
        }

        private fun normalizedChord(key: Action.Key): String =
            key.keys.joinToString("+") { raw ->
                when (val up = raw.trim().uppercase()) {
                    "ENTER" -> "RETURN"
                    else -> up
                }
            }

        private fun sameBounds(a: IntRect, b: IntRect, tolerance: Int = 4): Boolean =
            kotlin.math.abs(a.left - b.left) <= tolerance &&
                kotlin.math.abs(a.top - b.top) <= tolerance &&
                kotlin.math.abs(a.right - b.right) <= tolerance &&
                kotlin.math.abs(a.bottom - b.bottom) <= tolerance
    }
}
