package com.aircue.android

import android.Manifest
import android.app.Activity
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import com.aircue.android.engine.PermissionAction
import com.aircue.android.service.MediaProjectionGrant
import com.aircue.android.service.OemPermissionIntents
import com.aircue.android.service.ProjectionForegroundService
import com.aircue.android.ui.AirCueApp
import kotlinx.coroutines.launch

/**
 * Single Activity host using Edge-to-Edge Compose UI and predictive-back compliant navigation
 * (no legacy `onBackPressed()` override).
 */
class MainActivity : ComponentActivity() {

    private val app: AirCueApplication
        get() = application as AirCueApplication

    private val micPermissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestPermission(),
    ) { _ ->
        app.session.onRefreshPermissions()
    }

    private val notificationsPermissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestPermission(),
    ) { _ ->
        app.session.onRefreshPermissions()
    }

    private val mediaProjectionLauncher = registerForActivityResult(
        ActivityResultContracts.StartActivityForResult(),
    ) { result ->
        val data = result.data
        if (result.resultCode == Activity.RESULT_OK && data != null) {
            val grant = MediaProjectionGrant(
                resultCode = result.resultCode,
                data = data,
                issuedAtNanos = SystemClock.elapsedRealtimeNanos(),
            )
            ProjectionForegroundService.start(this, grant)
        }
        app.session.onRefreshPermissions()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)

        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                app.projectionRequestEvents.collect {
                    requestMediaProjectionOnce()
                }
            }
        }

        setContent {
            AirCueApp(controller = app.session)
        }
    }

    override fun onStart() {
        super.onStart()
        app.attachActivity(this)
    }

    override fun onResume() {
        super.onResume()
        app.session.onRefreshPermissions()
    }

    override fun onStop() {
        app.detachActivity(this)
        super.onStop()
    }

    fun handlePermissionAction(action: PermissionAction) {
        when (action) {
            PermissionAction.OPEN_ACCESSIBILITY ->
                OemPermissionIntents.launchFirstSupported(this, OemPermissionIntents.accessibilitySettingsIntents(this))
            PermissionAction.REQUEST_MICROPHONE ->
                micPermissionLauncher.launch(Manifest.permission.RECORD_AUDIO)
            PermissionAction.REQUEST_NOTIFICATIONS -> {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    notificationsPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
                } else {
                    OemPermissionIntents.launchFirstSupported(this, OemPermissionIntents.notificationSettingsIntents(this))
                }
            }
            PermissionAction.OPEN_OVERLAY_SETTINGS ->
                OemPermissionIntents.launchFirstSupported(this, OemPermissionIntents.overlaySettingsIntents(this))
            PermissionAction.REQUEST_MEDIA_PROJECTION ->
                requestMediaProjectionOnce()
            PermissionAction.OPEN_BATTERY_OPTIMIZATION ->
                OemPermissionIntents.launchFirstSupported(this, OemPermissionIntents.batterySettingsIntents(this))
            PermissionAction.OPEN_APP_DETAILS_RESTRICTED ->
                OemPermissionIntents.launchFirstSupported(this, listOf(OemPermissionIntents.appDetailsIntent(this)))
            PermissionAction.OPEN_OEM_AUTOSTART, PermissionAction.OPEN_OEM_BACKGROUND_POPUP ->
                OemPermissionIntents.launchFirstSupported(
                    this,
                    OemPermissionIntents.oemBackgroundIntents(this, Build.MANUFACTURER.orEmpty()),
                )
        }
    }

    private fun requestMediaProjectionOnce() {
        val mgr = getSystemService(MediaProjectionManager::class.java) ?: return
        runCatching {
            val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                mgr.createScreenCaptureIntent(android.media.projection.MediaProjectionConfig.createConfigForDefaultDisplay())
            } else {
                mgr.createScreenCaptureIntent()
            }
            mediaProjectionLauncher.launch(intent)
        }
    }
}
