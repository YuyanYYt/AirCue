package com.aircue.android.service

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import com.aircue.android.engine.SystemGuardListener
import com.aircue.android.engine.SystemGuardSnapshot
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * Bridges [SystemLifecycleGuard], [ServiceRuntimeBridge], and permission APIs into
 * the engine's [SystemGuardListener] interface.
 */
class AndroidSystemGuardListener(
    private val context: Context,
    private val lifecycleGuard: SystemLifecycleGuard,
    private val overlayManager: OverlayManager,
    private val onRequestProjectionFromActivity: () -> Unit,
) : SystemGuardListener {

    private val powerManager = context.getSystemService(PowerManager::class.java)

    @Volatile
    private var activePackage: String = ""

    @Volatile
    private var activeActivity: String = ""

    @Volatile
    private var activeWindowTitle: String = ""

    private val _state = MutableStateFlow(buildSnapshot())
    override val state: StateFlow<SystemGuardSnapshot> = _state.asStateFlow()

    private val _uiChangeCount = MutableStateFlow(0L)
    override val uiChangeCount: StateFlow<Long> = _uiChangeCount.asStateFlow()

    fun syncUiChangeCount(value: Long) {
        _uiChangeCount.value = value
    }

    fun updateActiveWindow(packageName: String, activityName: String, windowTitle: String) {
        activePackage = packageName
        activeActivity = activityName
        activeWindowTitle = windowTitle
        _state.value = _state.value.copy(
            activePackage = packageName,
            activeActivity = activityName,
            activeWindowTitle = windowTitle,
            isScreenLocked = lifecycleGuard.isKeyguardLocked,
            isScreenOff = powerManager?.isInteractive == false,
        )
    }

    override fun refreshPermissions() {
        _state.value = buildSnapshot()
    }

    override fun startProjectionRequest() {
        onRequestProjectionFromActivity()
    }

    override fun startVoiceForegroundService(): Boolean {
        val ok = VoiceForegroundService.start(context)
        refreshPermissions()
        return ok
    }

    override fun stopVoiceForegroundService() {
        VoiceForegroundService.stop(context)
        refreshPermissions()
    }

    override fun stopProjectionForegroundService() {
        ProjectionForegroundService.stop(context)
        refreshPermissions()
    }

    private fun buildSnapshot(): SystemGuardSnapshot {
        val a11yOn = lifecycleGuard.isAccessibilitySettingEnabled()
        val a11yConnected = ServiceRuntimeBridge.accessibilityConnected.value
        val micGranted = context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
        val notifGranted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        } else {
            true
        }
        val overlayGranted = Settings.canDrawOverlays(context)
        val batteryIgnored = powerManager?.isIgnoringBatteryOptimizations(context.packageName) == true

        return SystemGuardSnapshot(
            isScreenLocked = lifecycleGuard.isKeyguardLocked,
            isScreenOff = powerManager?.isInteractive == false,
            activePackage = activePackage,
            activeActivity = activeActivity,
            activeWindowTitle = activeWindowTitle,
            isAccessibilitySettingOn = a11yOn,
            isAccessibilityConnected = a11yConnected,
            isProjectionActive = ServiceRuntimeBridge.projectionActive.value,
            overlayGranted = overlayGranted,
            overlayUsingFallback = !overlayGranted || overlayManager.isUsingFallbackOverlay,
            microphoneGranted = micGranted,
            notificationsGranted = notifGranted,
            batteryOptimizationIgnored = batteryIgnored,
            deviceBrand = Build.MANUFACTURER.orEmpty(),
            harmonyNextUnsupported = lifecycleGuard.isHarmonyNextUnsupported(),
            showRestrictedSettingsGuide = Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && !a11yOn,
            fgsStartFailureReason = ServiceRuntimeBridge.lastServiceError.value,
        )
    }
}
