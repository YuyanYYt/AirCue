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
    private var tabOriginFocusedBounds: IntRect? = initialTabOrigin
    private var pendingPostTabCheck: Boolean = initialTabOrigin != null

    val isEmpty: Boolean get() = remaining.isEmpty()

    fun invalidate() {
        remaining.clear()
        awaitingFeedback = false
        tabOriginFocusedBounds = null
        pendingPostTabCheck = false
    }

    /** Records feedback from the action that just executed. */
    fun recordFeedback(action: Action, changed: Boolean, focusMoved: Boolean) {
        awaitingFeedback = false
        lastDispatchedKind = action::class.simpleName
        lastFeedbackChanged = changed
        lastFeedbackFocusMoved = focusMoved
        if (!changed && !focusMoved) {
            if ((action is Action.Click || action is Action.ClickElement) && remaining.firstOrNull() !is Action.Wait) {
                invalidate()
            } else if (action is Action.Text || action is Action.Key) {
                invalidate()
            }
        }
    }

    /**
     * Pops the next action ONLY if all 5 circuit breakers AND fresh [safetyReview] return `ALLOW`.
     * Returns `null` and invalidates remaining steps on any mismatch, password field, focus failure,
     * `CONFIRM`, or `BLOCK`.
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
            invalidate()
            return null
        }

        // Circuit Breaker 2: app / window / title jump (do NOT invalidate on node-text signature changes during typing)
        if (freshSnapshot.packageName != packageName ||
            freshSnapshot.windowId != windowId ||
            freshSnapshot.title != windowTitle
        ) {
            invalidate()
            return null
        }

        // Circuit Breaker 3: secure window or password field
        val focusedNode = freshSnapshot.nodes.firstOrNull { it.focused }
        if (freshSnapshot.isSecureWindow || focusedNode?.isPassword == true ||
            baseReviewContext.isPasswordField || baseReviewContext.isSecureWindow || baseReviewContext.isKeyguardLocked
        ) {
            invalidate()
            return null
        }

        var candidate = remaining.removeFirst()

        // Circuit Breaker 4: sticky post-TAB focus movement guard
        if (pendingPostTabCheck) {
            val origin = tabOriginFocusedBounds
            val currentBounds = focusedNode?.bounds
            if (!lastFeedbackFocusMoved || focusedNode == null || !focusedNode.editable ||
                origin == null || currentBounds == null || sameBounds(origin, currentBounds)
            ) {
                invalidate()
                return null
            }
            pendingPostTabCheck = false
        } else if (candidate is Action.Text) {
            val editableFocused = focusedNode?.editable == true
            val focusConfirmed = when (lastDispatchedKind) {
                "Click", "ClickElement" -> lastFeedbackFocusMoved || lastFeedbackChanged
                "Key" -> lastFeedbackChanged || lastFeedbackFocusMoved
                "Text" -> lastFeedbackChanged
                else -> lastFeedbackFocusMoved
            }
            if (!editableFocused || !focusConfirmed) {
                invalidate()
                return null
            }
        }

        // Pre-TAB guard: only leave an editable field with known bounds
        if (candidate is Action.Key && normalizedChord(candidate) == "TAB") {
            if (focusedNode == null || !focusedNode.editable || focusedNode.bounds.isEmpty) {
                invalidate()
                return null
            }
            tabOriginFocusedBounds = focusedNode.bounds
            pendingPostTabCheck = true
        }

        // Circuit Breaker 5: rebind ClickElement uniquely (defensive even though 2nd click is banned)
        if (candidate is Action.ClickElement) {
            val original = initialNodes.firstOrNull { it.id == candidate.id }
            if (original == null || !original.isEnabled || !original.clickable) {
                invalidate()
                return null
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
                invalidate()
                return null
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
            invalidate()
            return null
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
            val tabOrigin = if (first is Action.Key && normalizedChord(first) == "TAB") {
                val focused = snapshot.nodes.firstOrNull { it.focused }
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
