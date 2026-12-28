package com.aircue.android.engine

import com.aircue.android.safety.Action
import com.aircue.android.safety.IntRect
import com.aircue.android.safety.PlatformFrame
import com.aircue.android.safety.ReadBudget
import com.aircue.android.safety.ScreenGeometry
import com.aircue.android.safety.WindowSnapshot
import kotlinx.coroutines.flow.StateFlow

/**
 * Platform port interfaces defined in `engine/` and implemented by `service/`.
 * Keeps `engine/` 100% pure Kotlin / JVM-testable with zero `android.*` imports.
 */

sealed interface CaptureResult {
    /** Caller owns [frame] and MUST call `frame.close()` in a `finally`/`use` block. */
    data class Success(val frame: PlatformFrame) : CaptureResult

    /** `FLAG_SECURE` or `ERROR_TAKE_SCREENSHOT_SECURE_WINDOW` (6). Must trigger timeline purge. */
    data object SecureBlocked : CaptureResult

    /** `ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT` (3). Caller must respect backoff. */
    data object RateLimited : CaptureResult

    data class Failed(val code: Int, val message: String) : CaptureResult
}

interface ScreenCaptureProvider {
    /** `"media_projection" | "a11y_screenshot" | "a11y_window" | "none"` */
    val activeSource: String
    val isProjectionActive: Boolean

    /**
     * Captures one screen frame. If [expectedGeneration] is provided and no longer matches the
     * active privacy generation after capture completes, implementations must close the frame
     * and return [CaptureResult.Failed] instead of leaking a stale/sensitive frame.
     */
    suspend fun captureFrame(expectedGeneration: Long? = null): CaptureResult

    suspend fun snapshotWindow(budget: ReadBudget = ReadBudget()): WindowSnapshot?

    fun currentGeometry(): ScreenGeometry?
}

data class ExecutionOutcome(
    val dispatched: Boolean,
    /** `"a11y_node" | "gesture" | "set_text" | "ime_commit" | "paste_controlled" | "global" | "device" | "launch" | "unsupported" | "blocked"` */
    val path: String,
    val readbackText: String? = null,
    val errorMessage: String? = null,
    val unsupported: Boolean = false,
    val latencyMs: Long = 0L
)

enum class DeviceControlType {
    VOLUME_UP,
    VOLUME_DOWN,
    VOLUME_MUTE,
    VOLUME_UNMUTE,
    MEDIA_PLAY_PAUSE,
    MEDIA_PLAY,
    MEDIA_PAUSE,
    MEDIA_NEXT,
    MEDIA_PREV
}

interface ActionExecutor {
    suspend fun execute(
        action: Action,
        snapshot: WindowSnapshot?,
        geometry: ScreenGeometry,
        isSingleLineEditable: Boolean = false,
        controlledPasteAllowed: Boolean = false
    ): ExecutionOutcome

    suspend fun executeDeviceControl(type: DeviceControlType): ExecutionOutcome

    fun cancelActiveGestures()
}

enum class OverlayShape {
    BOX,
    RECTANGLE,
    CIRCLE,
    ARC,
    LINE,
    POLYLINE,
    ARROW,
    CROSS,
    LABEL
}

data class AnnotationOverlayItem(
    val shape: OverlayShape,
    /** Physical screen pixel coordinates matching `geometry.screenWidth × geometry.screenHeight`. */
    val bounds: IntRect,
    val label: String = "",
    val color: String = "#007AFF"
)

interface OverlayController {
    fun showAnnotations(items: List<AnnotationOverlayItem>, geometry: ScreenGeometry)
    suspend fun showAnnotationsChecked(
        items: List<AnnotationOverlayItem>,
        geometry: ScreenGeometry
    ): Boolean {
        showAnnotations(items, geometry)
        return true
    }
    fun clearAnnotations()
    suspend fun glidePointer(fromX: Int, fromY: Int, toX: Int, toY: Int, durationMs: Long)
    fun pulseClick(x: Int, y: Int)
    fun hidePointer()
    fun updateSteeringPill(state: SteeringPillState)

    /**
     * Reference-counted capture hide guard.
     * Only hides visible overlays when needed (e.g., full-display capture lacking `takeScreenshotOfWindow`).
     * [includeApplicationOverlay] controls whether `TYPE_APPLICATION_OVERLAY` (`SteeringPill`) is
     * transiently hidden — keep brief to preserve Android 15 background FGS exemption.
     */
    suspend fun <T> withHiddenForCapture(
        includeApplicationOverlay: Boolean = true,
        block: suspend () -> T
    ): T
}

data class SystemGuardSnapshot(
    val isScreenLocked: Boolean = false,
    val isScreenOff: Boolean = false,
    val activePackage: String = "",
    val activeActivity: String = "",
    val activeWindowTitle: String = "",
    val isAccessibilitySettingOn: Boolean = false,
    val isAccessibilityConnected: Boolean = false,
    val isProjectionActive: Boolean = false,
    val overlayGranted: Boolean = false,
    val overlayUsingFallback: Boolean = false,
    val microphoneGranted: Boolean = false,
    val notificationsGranted: Boolean = false,
    val batteryOptimizationIgnored: Boolean = false,
    val deviceBrand: String = "",
    val harmonyNextUnsupported: Boolean = false,
    val showRestrictedSettingsGuide: Boolean = false,
    val fgsStartFailureReason: String? = null
)

interface SystemGuardListener {
    val state: StateFlow<SystemGuardSnapshot>
    /** Monotonically incremented on AccessibilityEvents to drive [IdleWaiter]. */
    val uiChangeCount: StateFlow<Long>
    fun refreshPermissions()
    fun startProjectionRequest()
    fun startVoiceForegroundService(): Boolean
    fun stopVoiceForegroundService()
    fun stopProjectionForegroundService()
}

interface ClipboardPort {
    fun isCurrentClipSensitive(): Boolean
    fun snapshotClipHash(): String?
    fun writeTemporarySensitiveText(text: String): Boolean
    fun restoreIfUnchanged(expectedWrittenText: String): Boolean
}

interface PermissionNavigator {
    fun perform(action: PermissionAction)
    fun copyTextToClipboard(text: String)
}
