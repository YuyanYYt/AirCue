package com.aircue.android.safety

/**
 * Zero-dependency core contracts for AirCue Android.
 * Mirrors Rust `Core/src/lib.rs` leaf-crate isolation so `voice/`, `model/`,
 * `engine/`, `service/`, and `ui/` share immutable data types without cycles.
 */

enum class CoordinateMode {
    NORMALIZED_1000,
    IMAGE_PIXELS,
}

data class IntRect(
    val left: Int,
    val top: Int,
    val right: Int,
    val bottom: Int,
) {
    val width: Int get() = (right - left).coerceAtLeast(0)
    val height: Int get() = (bottom - top).coerceAtLeast(0)
    val isEmpty: Boolean get() = right <= left || bottom <= top
    val centerX: Int get() = left + width / 2
    val centerY: Int get() = top + height / 2

    fun contains(x: Int, y: Int): Boolean = x in left until right && y in top until bottom

    fun intersects(other: IntRect): Boolean =
        !isEmpty && !other.isEmpty &&
            left < other.right && right > other.left &&
            top < other.bottom && bottom > other.top
}

data class ScreenGeometry(
    val captureWidth: Int,
    val captureHeight: Int,
    val sourceWidth: Int,
    val sourceHeight: Int,
    val screenWidth: Int,
    val screenHeight: Int,
    val contentRect: IntRect,
    val rotation: Int,
    val geometryEpoch: Long,
    val insetLeft: Int = 0,
    val insetTop: Int = 0,
    val insetRight: Int = 0,
    val insetBottom: Int = 0,
) {
    fun isValid(): Boolean {
        if (captureWidth < 1 || captureHeight < 1) return false
        if (sourceWidth < 1 || sourceHeight < 1) return false
        if (screenWidth < 1 || screenHeight < 1) return false
        if (rotation !in 0..3) return false
        if (contentRect.isEmpty) return false
        if (contentRect.left < 0 || contentRect.top < 0) return false
        if (contentRect.right > screenWidth || contentRect.bottom > screenHeight) return false
        return true
    }

    fun matchesGeometry(other: ScreenGeometry): Boolean =
        geometryEpoch == other.geometryEpoch &&
            rotation == other.rotation &&
            screenWidth == other.screenWidth &&
            screenHeight == other.screenHeight &&
            contentRect == other.contentRect
}

data class PhysicalPoint(val x: Int, val y: Int)

data class ScreenNode(
    val id: Int,
    val className: String,
    val text: String,
    val contentDescription: String,
    val viewId: String,
    val bounds: IntRect,
    val clickable: Boolean,
    val editable: Boolean,
    val scrollable: Boolean,
    val focused: Boolean,
    val isPassword: Boolean,
    val windowId: Int = 0,
    val isEnabled: Boolean = true,
    val hintText: String = "",
    val isMultiLine: Boolean = false,
    val supportsImeEnter: Boolean = false,
    val checked: Boolean = false,
    val selected: Boolean = false,
    val hasClickableAncestor: Boolean = false,
    val clickableAncestorBounds: IntRect? = null,
)

data class WindowSnapshot(
    val packageName: String,
    val activityName: String,
    val className: String,
    val title: String,
    val windowId: Int,
    val nodes: List<ScreenNode>,
    val truncatedByBudget: Boolean,
    val timestampNanos: Long,
    val signature: String,
    val isSecureWindow: Boolean = false,
    val hasConfirmOrPauseWindow: Boolean = false,
)

data class ReadBudget(
    val deadlineMs: Long = 150L,
    val maxNodes: Int = 3000,
    val maxDepth: Int = 60,
)

data class RedCrossSpec(
    val xPx: Int,
    val yPx: Int,
    val radiusPx: Int = 14,
    val armPx: Int = 21,
)

/** Binds a red crosshair marker to its originating window and geometry epoch so it never drifts across windows. */
data class RedCrossAnchor(
    val spec: RedCrossSpec,
    val packageName: String,
    val windowId: Int,
    val geometryEpoch: Long,
    val sourceWidth: Int,
    val sourceHeight: Int,
)

/**
 * Platform-agnostic frame handle owning any underlying native Bitmap/HardwareBuffer.
 * Implementations MUST make [close] idempotent and safe to invoke in `finally` blocks.
 */
interface PlatformFrame : AutoCloseable {
    val width: Int
    val height: Int
    val geometry: ScreenGeometry
    val captureNanos: Long
    val generation: Long
    /** `"media_projection" | "a11y_screenshot" | "a11y_window"` */
    val source: String

    fun computeDownsampledLuma(gridW: Int = 64, gridH: Int = 64): ByteArray

    /**
     * Single-pass offscreen resize + optional red crosshair + JPEG encoding.
     * MUST NOT mutate the underlying frame buffer.
     */
    fun cropAndAnnotateToJpeg(
        maxEdge: Int,
        quality: Int,
        redCross: RedCrossSpec? = null,
    ): ByteArray

    /**
     * Returns `(cleanJpeg, annotatedJpeg)` in a single pass when a red crosshair is drawn.
     * Bitmap-backed implementations override this to avoid decoding/resizing twice;
     * default falls back to two [cropAndAnnotateToJpeg] calls for simple fakes.
     */
    fun encodeCleanAndAnnotatedJpeg(
        maxEdge: Int,
        quality: Int,
        redCross: RedCrossSpec,
    ): Pair<ByteArray, ByteArray> =
        cropAndAnnotateToJpeg(maxEdge = maxEdge, quality = quality, redCross = null) to
            cropAndAnnotateToJpeg(maxEdge = maxEdge, quality = quality, redCross = redCross)

    override fun close()
}

data class ActionPoint(val x: Int, val y: Int) {
    fun isNormalizedValid(): Boolean = x in 0..1000 && y in 0..1000
}

enum class GlobalActionType {
    BACK,
    HOME,
    RECENTS,
    NOTIFICATIONS,
    QUICK_SETTINGS,
}

/**
 * Canonical validated Action union.
 * All screen coordinates inside `Action` are normalized to `0..1000`.
 * Call [CoordinateMapper.normalizeModelAction] first when receiving `IMAGE_PIXELS` output.
 */
sealed interface Action {
    data class Click(
        val x: Int,
        val y: Int,
        val count: Int = 1,
        val button: String = "left",
    ) : Action

    data class LongPress(
        val x: Int,
        val y: Int,
        val durationMs: Int = 600,
    ) : Action

    data class ClickElement(val id: Int) : Action

    data class Move(
        val x: Int,
        val y: Int,
        val relative: Boolean? = null,
        val dx: Int? = null,
        val dy: Int? = null,
        val speed: Double? = null,
    ) : Action

    data class Drag(
        val from: ActionPoint,
        val to: ActionPoint,
        val durationMs: Int = 300,
    ) : Action

    data class Stroke(
        val points: List<ActionPoint>,
        val durationMs: Int = 450,
        val button: String = "left",
        val smooth: Boolean = true,
        val holdEndMs: Int? = null,
    ) : Action

    data class Scroll(
        val x: Int,
        val y: Int,
        val dx: Int = 0,
        val dy: Int = 0,
    ) : Action

    data class Inspect(val x: Int, val y: Int) : Action

    data class Key(val keys: List<String>) : Action

    data class GlobalAction(val action: GlobalActionType) : Action

    data class Text(val text: String) : Action

    data class Search(
        val text: String,
        val scope: String? = null,
        val site: String? = null,
    ) : Action

    data class Activate(val app: String) : Action

    data class Close(
        val closeTarget: String,
        val app: String? = null,
    ) : Action

    data class Wait(val ms: Int = 400) : Action

    data class Done(
        val summary: String = "",
        val completion: String? = null,
        val evidence: String? = null,
        val remaining: String? = null,
    ) : Action

    data class Ask(
        val question: String,
        val decisionRequired: Boolean? = null,
    ) : Action

    data class Annotate(
        val x: Int,
        val y: Int,
        val w: Int = 0,
        val h: Int = 0,
        val shape: String = "box",
        val label: String = "",
        val color: String? = null,
    ) : Action

    data object ClearAnnotations : Action

    data object Release : Action

    // Parsed explicitly so DestructiveGuard can emit auditable HARD_BLOCK records.
    data class Shell(
        val command: String,
        val timeoutS: Int? = null,
        val cwd: String? = null,
    ) : Action

    data class MouseDown(
        val x: Int,
        val y: Int,
        val button: String? = null,
    ) : Action

    data class MouseUp(
        val x: Int,
        val y: Int,
        val button: String? = null,
    ) : Action

    data class Confirm(
        val x: Int,
        val y: Int,
        val ms: Int,
        val button: String? = null,
    ) : Action
}

enum class RiskLevel { LOW, MEDIUM, HIGH }

enum class ReviewVerdict { ALLOW, CONFIRM, BLOCK }

enum class RiskPolicy { ALLOW, CONFIRM_OR_PAUSE, HARD_BLOCK }

data class ReviewContext(
    val packageName: String,
    val activityName: String = "",
    val windowTitle: String = "",
    val focusedClassName: String = "",
    val targetClassName: String = "",
    val targetIsEditable: Boolean = false,
    val targetIsClickable: Boolean = false,
    val targetLabel: String = "",
    val utterance: String = "",
    val isPasswordField: Boolean = false,
    val isSecureWindow: Boolean = false,
    val isKeyguardLocked: Boolean = false,
    val strictMode: Boolean = false,
    val guideMode: Boolean = false,
    /**
     * MUST only be set by local trusted UI/dispatcher after explicit user tap.
     * Even when `true`, it NEVER overrides any HARD_BLOCK rule.
     */
    val userConfirmed: Boolean = false,
    /**
     * Set ONLY when the user explicitly uttered a command to return Home from a HARD_BLOCK screen.
     */
    val userRequestedHomeEscape: Boolean = false,
)

data class ReviewResult(
    val verdict: ReviewVerdict,
    val risk: RiskLevel,
    val reason: String,
    val ruleName: String = "",
)
