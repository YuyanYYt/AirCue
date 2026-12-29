package com.aircue.android.service

import android.app.ForegroundServiceStartNotAllowedException
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.SystemClock
import com.aircue.android.MainActivity
import com.aircue.android.R
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Dedicated microphone foreground service (decoupled from MediaProjection per Android 14/15 rules).
 * Failing to start due to missing RECORD_AUDIO or background FGS restriction never crashes the app.
 */
class VoiceForegroundService : Service() {

    private val stopNotified = AtomicBoolean(false)

    @Volatile
    private var foregroundStarted = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_EMERGENCY_STOP -> {
                stopNotified.set(true)
                try {
                    val handler = ServiceRuntimeBridge.onNotificationEmergencyStop
                    if (handler != null) {
                        handler.invoke()
                    } else {
                        ServiceRuntimeBridge.emitEmergencyStop(SystemClock.elapsedRealtimeNanos())
                    }
                } finally {
                    ServiceRuntimeBridge.setVoiceServiceRunning(false)
                    stopAfterMinimalForeground()
                }
                return START_NOT_STICKY
            }
            ACTION_STOP -> {
                stopNotified.set(true)
                ServiceRuntimeBridge.setVoiceServiceRunning(false)
                try {
                    ServiceRuntimeBridge.onNotificationStopVoice?.invoke()
                } finally {
                    stopAfterMinimalForeground()
                }
                return START_NOT_STICKY
            }
            ACTION_START -> {
                stopNotified.set(false)
            }
        }

        if (checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            ServiceRuntimeBridge.reportServiceError("缺少麦克风权限，无法启动语音监听服务")
            ServiceRuntimeBridge.setVoiceServiceRunning(false)
            stopAfterMinimalForeground()
            return START_NOT_STICKY
        }

        ensureNotificationChannel(this)
        val notification = buildNotification(this)

        val started = try {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE,
            )
            foregroundStarted = true
            true
        } catch (e: SecurityException) {
            ServiceRuntimeBridge.reportServiceError("系统拒绝启动麦克风前台服务：请回到前台后重试")
            false
        } catch (e: Exception) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && e is ForegroundServiceStartNotAllowedException) {
                ServiceRuntimeBridge.reportServiceError("后台启动麦克风受限（Android 14/15），请回到前台或开启可见悬浮条")
            } else {
                ServiceRuntimeBridge.reportServiceError("语音前台服务启动失败：${e.javaClass.simpleName}")
            }
            false
        }

        if (!started) {
            ServiceRuntimeBridge.setVoiceServiceRunning(false)
            stopAfterMinimalForeground()
            return START_NOT_STICKY
        }

        ServiceRuntimeBridge.reportServiceError(null)
        ServiceRuntimeBridge.setVoiceServiceRunning(true)
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        foregroundStarted = false
        ServiceRuntimeBridge.setVoiceServiceRunning(false)
        if (stopNotified.compareAndSet(false, true)) {
            ServiceRuntimeBridge.onVoiceServiceDestroyed?.invoke()
        }
        super.onDestroy()
    }

    private fun stopForegroundCleanly() {
        ServiceRuntimeBridge.setVoiceServiceRunning(false)
        runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
        foregroundStarted = false
    }

    /**
     * Avoids Android 12–15 `ForegroundServiceDidNotStartInTimeException` when aborting right
     * after `startForegroundService()` by attempting a minimal `startForeground(...)` inside
     * try/catch before removing the notification and stopping self.
     */
    private fun stopAfterMinimalForeground() {
        if (!foregroundStarted) {
            runCatching {
                ensureNotificationChannel(this)
                startForeground(NOTIFICATION_ID, buildNotification(this))
                foregroundStarted = true
            }
        }
        stopForegroundCleanly()
        stopSelf()
    }

    companion object {
        const val CHANNEL_ID = "aircue_service_channel"
        const val SAFETY_CHANNEL_ID = "aircue_safety_channel"
        const val NOTIFICATION_ID = 4101
        const val ACTION_START = "com.aircue.android.action.VOICE_START"
        const val ACTION_STOP = "com.aircue.android.action.VOICE_STOP"
        const val ACTION_EMERGENCY_STOP = "com.aircue.android.action.EMERGENCY_STOP"

        fun start(context: Context): Boolean {
            if (context.checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
                ServiceRuntimeBridge.reportServiceError("缺少麦克风权限，无法启动语音监听服务")
                ServiceRuntimeBridge.setVoiceServiceRunning(false)
                return false
            }
            val intent = Intent(context, VoiceForegroundService::class.java).apply {
                action = ACTION_START
            }
            return try {
                context.startForegroundService(intent)
                true
            } catch (e: SecurityException) {
                ServiceRuntimeBridge.reportServiceError("系统拒绝启动语音前台服务")
                false
            } catch (e: Exception) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && e is ForegroundServiceStartNotAllowedException) {
                    ServiceRuntimeBridge.reportServiceError("后台无法启动语音监听，请回到 AirCue 前台或开启悬浮条")
                } else {
                    ServiceRuntimeBridge.reportServiceError("无法启动语音服务：${e.javaClass.simpleName}")
                }
                false
            }
        }

        fun stop(context: Context) {
            val intent = Intent(context, VoiceForegroundService::class.java).apply {
                action = ACTION_STOP
            }
            runCatching { context.stopService(intent) }
            ServiceRuntimeBridge.setVoiceServiceRunning(false)
        }

        fun ensureNotificationChannel(context: Context) {
            val manager = context.getSystemService(NotificationManager::class.java) ?: return
            if (manager.getNotificationChannel(CHANNEL_ID) == null) {
                val channel = NotificationChannel(
                    CHANNEL_ID,
                    context.getString(R.string.notification_channel_service_name),
                    NotificationManager.IMPORTANCE_LOW,
                ).apply {
                    description = context.getString(R.string.notification_channel_service_desc)
                    setShowBadge(false)
                }
                manager.createNotificationChannel(channel)
            }
            if (manager.getNotificationChannel(SAFETY_CHANNEL_ID) == null) {
                val safetyChannel = NotificationChannel(
                    SAFETY_CHANNEL_ID,
                    context.getString(R.string.notification_channel_safety_name),
                    NotificationManager.IMPORTANCE_HIGH,
                ).apply {
                    description = context.getString(R.string.notification_channel_safety_desc)
                }
                manager.createNotificationChannel(safetyChannel)
            }
        }

        private fun buildNotification(context: Context): Notification {
            val openAppIntent = PendingIntent.getActivity(
                context,
                1001,
                Intent(context, MainActivity::class.java).apply {
                    flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
                },
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val stopIntent = PendingIntent.getService(
                context,
                1002,
                Intent(context, VoiceForegroundService::class.java).apply {
                    action = ACTION_EMERGENCY_STOP
                },
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            return Notification.Builder(context, CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_stat_aircue)
                .setContentTitle(context.getString(R.string.app_name))
                .setContentText("语音监听运行中 · 点击急停可立即中止")
                .setContentIntent(openAppIntent)
                .setOngoing(true)
                .addAction(
                    Notification.Action.Builder(
                        null,
                        "急停",
                        stopIntent,
                    ).build()
                )
                .build()
        }
    }
}
