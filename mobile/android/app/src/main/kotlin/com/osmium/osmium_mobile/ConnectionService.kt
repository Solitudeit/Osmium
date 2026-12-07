package com.osmium.osmium_mobile

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.util.Log
import androidx.core.app.ServiceCompat

class ConnectionService : Service() {
    companion object {
        private const val CHANNEL_ID = "osmium_connection"
        private const val NOTIFICATION_ID = 1842
        private var service: ConnectionService? = null
        private var starting = false
        private var keepOnline = false
        private var remoteSession = false

        fun update(context: Context, enabled: Boolean, sessionActive: Boolean): Boolean {
            keepOnline = enabled
            remoteSession = sessionActive
            service?.let { active ->
                if (enabled) {
                    active.updateNotification()
                } else {
                    active.releaseWakeLock()
                    active.stopSelf()
                }
                return true
            }
            if (!enabled || starting) return true
            return try {
                context.startForegroundService(Intent(context, ConnectionService::class.java))
                starting = true
                true
            } catch (error: IllegalStateException) {
                Log.w("OsmiumConnection", "Unable to start connection service", error)
                false
            } catch (error: SecurityException) {
                Log.w("OsmiumConnection", "Unable to start connection service", error)
                false
            }
        }
    }

    private var wakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        starting = false
        service = this
        val manager = getSystemService(NotificationManager::class.java)
        manager?.createNotificationChannel(
            NotificationChannel(CHANNEL_ID, getString(R.string.connection_channel), NotificationManager.IMPORTANCE_LOW)
        )
        try {
            updateNotification()
        } catch (error: SecurityException) {
            Log.w("OsmiumConnection", "Unable to promote connection service", error)
            stopSelf(startId)
            return START_NOT_STICKY
        }
        if (!keepOnline) stopSelf(startId)
        return START_NOT_STICKY
    }

    private fun updateNotification() {
        val openApp = Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        val contentIntent = PendingIntent.getActivity(this, 0, openApp, PendingIntent.FLAG_IMMUTABLE)
        val notification = Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("Osmium Plus")
            .setContentText(getString(if (remoteSession) R.string.connection_active else R.string.connection_online))
            .setContentIntent(contentIntent)
            .setOnlyAlertOnce(true)
            .setOngoing(true)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .build()
        val serviceType = if (Build.VERSION.SDK_INT >= 34) {
            ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
        } else {
            0
        }
        ServiceCompat.startForeground(this, NOTIFICATION_ID, notification, serviceType)
        if (keepOnline && remoteSession) {
            if (wakeLock?.isHeld != true) {
                wakeLock = getSystemService(PowerManager::class.java)
                    ?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "OsmiumPlus:RemoteConnection")
                    ?.apply {
                        setReferenceCounted(false)
                        acquire()
                    }
            }
        } else {
            releaseWakeLock()
        }
    }

    private fun releaseWakeLock() {
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
    }

    override fun onDestroy() {
        if (service === this) service = null
        releaseWakeLock()
        super.onDestroy()
    }
}
