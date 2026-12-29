package com.aircue.android.service

import android.app.ForegroundServiceStartNotAllowedException
import android.app.Notification
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.IBinder
import android.os.SystemClock
import com.aircue.android.MainActivity
import com.aircue.android.R

/**
 * Dedicated MediaProjection foreground service (Android 14/15 compliant).
 * Strict lifecycle:
 *   1. startForeground(FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
 *   2. consume single-use MediaProjectionGrant exactly once
 *   3. obtain MediaProjection and hand off to ScreenCaptureManager (which calls registerCallback BEFORE createVirtualDisplay)
 *   4. stop cleanly on screen lock / status-bar chip stop without killing VoiceForegroundService.
 */
class ProjectionForegroundService : Service() {

    @Volatile
    private var foregroundStarted = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_EMERGENCY_STOP -> {
                try {
                    val handler = ServiceRuntimeBridge.onNotificationEmergencyStop
                    if (handler != null) {
                        handler.invoke()
                    } else {
                        ServiceRuntimeBridge.emitEmergencyStop(SystemClock.elapsedRealtimeNanos())
                    }
                } finally {
                    teardown(clearPendingGrant = true)
                    stopAfterMinimalForeground()
                }
                return START_NOT_STICKY
            }
            ACTION_STOP -> {
                teardown(clearPendingGrant = true)
                stopAfterMinimalForeground()
                return START_NOT_STICKY
            }
        }

        val grantEpoch = ServiceRuntimeBridge.currentProjectionEpoch()
        val grant = ServiceRuntimeBridge.consumeProjectionGrant()
        if (grant == null) {
            ServiceRuntimeBridge.reportServiceError("屏幕共享授权已失效或已被使用，请重新授权")
            stopAfterMinimalForeground()
            return START_NOT_STICKY
        }

        VoiceForegroundService.ensureNotificationChannel(this)
        val notification = buildNotification(this)

        val fgStarted = try {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION,
            )
            foregroundStarted = true
            true
        } catch (e: SecurityException) {
            ServiceRuntimeBridge.reportServiceError("系统拒绝启动屏幕共享前台服务，请重新授予单次权限")
            false
        } catch (e: Exception) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && e is ForegroundServiceStartNotAllowedException) {
                ServiceRuntimeBridge.reportServiceError("后台启动屏幕共享受限，请回到前台重新授权")
            } else {
                ServiceRuntimeBridge.reportServiceError("屏幕共享服务启动失败：${e.javaClass.simpleName}")
            }
            false
        }

        if (!fgStarted) {
            ServiceRuntimeBridge.clearActiveProjection(clearPendingGrant = false)
            stopAfterMinimalForeground()
            return START_NOT_STICKY
        }

        val manager = getSystemService(MediaProjectionManager::class.java)
        val projection = try {
            manager?.getMediaProjection(grant.resultCode, grant.data)
        } catch (e: SecurityException) {
            ServiceRuntimeBridge.reportServiceError("MediaProjection 单次授权已过期，请重新授权")
            null
        } catch (e: IllegalStateException) {
            ServiceRuntimeBridge.reportServiceError("MediaProjection 状态异常，请重新授权")
            null
        }

        if (projection == null) {
            ServiceRuntimeBridge.clearActiveProjection(clearPendingGrant = false)
            stopForegroundSafely()
            stopSelf()
            return START_NOT_STICKY
        }

        ServiceRuntimeBridge.reportServiceError(null)
        if (!ServiceRuntimeBridge.setActiveProjectionIfCurrent(projection, grantEpoch)) {
            runCatching { projection.stop() }
            stopForegroundSafely()
            stopSelf()
            return START_NOT_STICKY
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        teardown(clearPendingGrant = false)
        super.onDestroy()
    }

    private fun teardown(clearPendingGrant: Boolean) {
        ServiceRuntimeBridge.clearActiveProjection(clearPendingGrant = clearPendingGrant)
        stopForegroundSafely()
    }

    private fun stopForegroundSafely() {
        runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
        foregroundStarted = false
    }

    /**
     * Avoids Android 12–15 `ForegroundServiceDidNotStartInTimeException` when `onStartCommand`
     * must abort after `startForegroundService()`: attempts a minimal `startForeground(...)`
     * before immediately removing the notification and stopping self.
     */
    private fun stopAfterMinimalForeground() {
        if (!foregroundStarted) {
            runCatching {
                VoiceForegroundService.ensureNotificationChannel(this)
                startForeground(NOTIFICATION_ID, buildNotification(this))
                foregroundStarted = true
            }
        }
        stopForegroundSafely()
        stopSelf()
    }

    companion object {
        const val NOTIFICATION_ID = 4102
        const val ACTION_START = "com.aircue.android.action.PROJECTION_START"
        const val ACTION_STOP = "com.aircue.android.action.PROJECTION_STOP"
        const val ACTION_EMERGENCY_STOP = "com.aircue.android.action.PROJECTION_EMERGENCY_STOP"

        fun start(context: Context, grant: MediaProjectionGrant): Boolean {
            ServiceRuntimeBridge.stageProjectionGrant(grant)
            val intent = Intent(context, ProjectionForegroundService::class.java).apply {
                action = ACTION_START
            }
            return try {
                context.startForegroundService(intent)
                true
            } catch (e: SecurityException) {
                ServiceRuntimeBridge.clearPendingProjectionGrant(grant)
                ServiceRuntimeBridge.reportServiceError("无法启动屏幕共享服务：权限被拒绝")
                false
            } catch (e: Exception) {
                ServiceRuntimeBridge.clearPendingProjectionGrant(grant)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && e is ForegroundServiceStartNotAllowedException) {
                    ServiceRuntimeBridge.reportServiceError("后台无法启动屏幕共享，请回到前台授权")
                } else {
                    ServiceRuntimeBridge.reportServiceError("启动屏幕共享服务失败：${e.javaClass.simpleName}")
                }
                false
            }
        }

        fun stop(context: Context) {
            val intent = Intent(context, ProjectionForegroundService::class.java).apply {
                action = ACTION_STOP
            }
            runCatching { context.stopService(intent) }
            ServiceRuntimeBridge.clearActiveProjection(clearPendingGrant = true)
        }

        private fun buildNotification(context: Context): Notification {
            val openAppIntent = PendingIntent.getActivity(
                context,
                1003,
                Intent(context, MainActivity::class.java).apply {
                    flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
                },
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val emergencyStopIntent = PendingIntent.getService(
                context,
                1005,
                Intent(context, ProjectionForegroundService::class.java).apply {
                    action = ACTION_EMERGENCY_STOP
                },
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val stopIntent = PendingIntent.getService(
                context,
                1004,
                Intent(context, ProjectionForegroundService::class.java).apply {
                    action = ACTION_STOP
                },
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            return Notification.Builder(context, VoiceForegroundService.CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_stat_aircue)
                .setContentTitle(context.getString(R.string.app_name))
                .setContentText("屏幕高频采帧已开启（单次授权 · 锁屏自动停止）")
                .setContentIntent(openAppIntent)
                .setOngoing(true)
                .addAction(
                    Notification.Action.Builder(
                        null,
                        "急停",
                        emergencyStopIntent,
                    ).build()
                )
                .addAction(
                    Notification.Action.Builder(
                        null,
                        "停止共享",
                        stopIntent,
                    ).build()
                )
                .build()
        }
    }
}
