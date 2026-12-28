package com.aircue.android.service

import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.display.DisplayManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.view.Display
import com.aircue.android.safety.PasswordManagerBlocklist
import com.aircue.android.safety.RiskPolicy
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * Monitors OS lock screen / screen-off / display rotation / accessibility health / foreground
 * sensitive package transitions and triggers immediate privacy purges & geometry epoch bumps.
 */
class SystemLifecycleGuard(
    private val context: Context,
    private val onHardPrivacyTrigger: (reason: String) -> Unit,
    private val onPrivacyPolicyChanged: (policy: RiskPolicy, packageName: String, activityName: String, windowTitle: String, reason: String) -> Unit,
    private val onGeometryChanged: (geometryEpoch: Long, rotation: Int) -> Unit,
    private val customHardBlockPackages: Set<String> = emptySet(),
    private val onUnlockEvent: ((evaluated: RiskPolicy) -> Unit)? = null,
) {
    private val keyguardManager = context.getSystemService(KeyguardManager::class.java)
    private val displayManager = context.getSystemService(DisplayManager::class.java)
    private val registered = AtomicBoolean(false)
    private val _geometryEpoch = AtomicLong(1L)
    private val mainHandler = Handler(Looper.getMainLooper())

    @Volatile
    private var lastPolicy: RiskPolicy = RiskPolicy.ALLOW

    @Volatile
    private var lastPackage: String = ""

    @Volatile
    private var lastActivityName: String = ""

    @Volatile
    private var lastWindowTitle: String = ""

    @Volatile
    private var screenInteractive: Boolean = true

    @Volatile
    private var lastDisplayRotation: Int = -1

    @Volatile
    private var lastDisplayWidth: Int = -1

    @Volatile
    private var lastDisplayHeight: Int = -1

    val geometryEpoch: Long
        get() = _geometryEpoch.get()

    val isKeyguardLocked: Boolean
        get() = keyguardManager?.isKeyguardLocked == true || !screenInteractive

    private val screenReceiver = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context?, intent: Intent?) {
            when (intent?.action) {
                Intent.ACTION_SCREEN_OFF -> {
                    screenInteractive = false
                    onHardPrivacyTrigger("screen_off")
                }
                Intent.ACTION_SCREEN_ON -> {
                    screenInteractive = true
                    if (keyguardManager?.isKeyguardLocked == true) {
                        onHardPrivacyTrigger("keyguard_locked")
                    }
                }
                Intent.ACTION_USER_PRESENT -> {
                    screenInteractive = true
                    val evaluated = PasswordManagerBlocklist.evaluate(
                        packageName = lastPackage,
                        activityName = lastActivityName,
                        windowTitle = lastWindowTitle,
                        customHardBlockPackages = customHardBlockPackages,
                    )
                    lastPolicy = evaluated
                    if (onUnlockEvent != null) {
                        if (evaluated == RiskPolicy.HARD_BLOCK) {
                            onHardPrivacyTrigger("user_unlocked_on_hard_block:$lastPackage")
                        }
                        // Outer unlock gate holds mute via unlockRecheckPending until A11y verifies real app windows.
                        onUnlockEvent.invoke(evaluated)
                    } else {
                        if (evaluated == RiskPolicy.HARD_BLOCK) {
                            onHardPrivacyTrigger("user_unlocked_on_hard_block:$lastPackage")
                        } else {
                            onPrivacyPolicyChanged(evaluated, lastPackage, lastActivityName, lastWindowTitle, "user_unlocked")
                        }
                    }
                }
            }
        }
    }

    private val displayListener = object : DisplayManager.DisplayListener {
        override fun onDisplayAdded(displayId: Int) = Unit
        override fun onDisplayRemoved(displayId: Int) = Unit
        override fun onDisplayChanged(displayId: Int) {
            if (displayId != Display.DEFAULT_DISPLAY) return
            val rotation = displayManager?.getDisplay(Display.DEFAULT_DISPLAY)?.rotation ?: 0
            val wm = (ServiceRuntimeBridge.getAccessibility() ?: context)
                .getSystemService(android.view.WindowManager::class.java)
            val bounds = runCatching { wm?.maximumWindowMetrics?.bounds }.getOrNull()
            val w = bounds?.width() ?: context.resources.displayMetrics.widthPixels
            val h = bounds?.height() ?: context.resources.displayMetrics.heightPixels
            // LTPO refresh-rate / auto-brightness / HDR changes fire onDisplayChanged with identical geometry.
            // Only bump geometryEpoch when rotation or dimensions actually change!
            if (rotation == lastDisplayRotation && w == lastDisplayWidth && h == lastDisplayHeight) {
                return
            }
            val hadPrevious = lastDisplayRotation != -1
            lastDisplayRotation = rotation
            lastDisplayWidth = w
            lastDisplayHeight = h
            if (hadPrevious) {
                val epoch = _geometryEpoch.incrementAndGet()
                onGeometryChanged(epoch, rotation)
            }
        }
    }

    fun start() {
        if (!registered.compareAndSet(false, true)) return
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_USER_PRESENT)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            context.registerReceiver(screenReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            context.registerReceiver(screenReceiver, filter)
        }
        displayManager?.registerDisplayListener(displayListener, mainHandler)
        runCatching {
            lastDisplayRotation = displayManager?.getDisplay(Display.DEFAULT_DISPLAY)?.rotation ?: 0
            val wm = (ServiceRuntimeBridge.getAccessibility() ?: context)
                .getSystemService(android.view.WindowManager::class.java)
            val b = wm?.maximumWindowMetrics?.bounds
            lastDisplayWidth = b?.width() ?: context.resources.displayMetrics.widthPixels
            lastDisplayHeight = b?.height() ?: context.resources.displayMetrics.heightPixels
        }
        if (isKeyguardLocked) {
            onHardPrivacyTrigger("initial_locked")
        }
    }

    fun stop() {
        if (!registered.compareAndSet(true, false)) return
        runCatching { context.unregisterReceiver(screenReceiver) }
        runCatching { displayManager?.unregisterDisplayListener(displayListener) }
    }

    fun bumpGeometryEpoch(): Long {
        val rotation = displayManager?.getDisplay(Display.DEFAULT_DISPLAY)?.rotation ?: 0
        val epoch = _geometryEpoch.incrementAndGet()
        onGeometryChanged(epoch, rotation)
        return epoch
    }

    /**
     * Evaluates foreground app / activity / window security signals.
     * Fires [onHardPrivacyTrigger] immediately when locked, secure, password-focused, or HARD_BLOCK.
     */
    fun onForegroundWindowChanged(
        packageName: String,
        activityName: String = "",
        windowTitle: String = "",
        isPasswordField: Boolean = false,
        isSecureWindow: Boolean = false,
    ): RiskPolicy {
        lastPackage = packageName
        lastActivityName = activityName
        lastWindowTitle = windowTitle
        if (isKeyguardLocked) {
            lastPolicy = RiskPolicy.HARD_BLOCK
            onHardPrivacyTrigger("keyguard_locked")
            return RiskPolicy.HARD_BLOCK
        }
        if (isPasswordField) {
            lastPolicy = RiskPolicy.HARD_BLOCK
            onHardPrivacyTrigger("password_field")
            return RiskPolicy.HARD_BLOCK
        }
        if (isSecureWindow) {
            lastPolicy = RiskPolicy.HARD_BLOCK
            onHardPrivacyTrigger("secure_window")
            return RiskPolicy.HARD_BLOCK
        }
        val policy = PasswordManagerBlocklist.evaluate(
            packageName = packageName,
            activityName = activityName,
            windowTitle = windowTitle,
            customHardBlockPackages = customHardBlockPackages,
        )
        lastPolicy = policy
        when (policy) {
            RiskPolicy.HARD_BLOCK -> onHardPrivacyTrigger("hard_block_app:$packageName")
            RiskPolicy.CONFIRM_OR_PAUSE -> onPrivacyPolicyChanged(policy, packageName, activityName, windowTitle, "confirm_or_pause_app")
            RiskPolicy.ALLOW -> onPrivacyPolicyChanged(policy, packageName, activityName, windowTitle, "allow")
        }
        return policy
    }

    /**
     * Double-check Accessibility health: detects OEM zombie state where system setting is ON
     * but the AccessibilityService binding is dead.
     */
    fun isAccessibilitySettingEnabled(): Boolean {
        val enabled = Settings.Secure.getString(
            context.contentResolver,
            Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
        ) ?: return false
        val expected = "${context.packageName}/${AirCueAccessibilityService::class.java.name}"
        val shortExpected = "${context.packageName}/.service.AirCueAccessibilityService"
        return enabled.split(':').any {
            it.equals(expected, ignoreCase = true) || it.equals(shortExpected, ignoreCase = true)
        }
    }

    fun isAccessibilityZombie(): Boolean =
        isAccessibilitySettingEnabled() && !ServiceRuntimeBridge.accessibilityConnected.value

    fun isHarmonyNextUnsupported(): Boolean {
        val manufacturer = Build.MANUFACTURER.orEmpty().lowercase()
        val display = Build.DISPLAY.orEmpty().lowercase()
        val brand = Build.BRAND.orEmpty().lowercase()
        return ("huawei" in manufacturer || "huawei" in brand) && "next" in display
    }
}
