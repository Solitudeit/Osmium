package com.osmium.osmium_mobile

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkRequest
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import androidx.core.app.NotificationCompat
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Android Foreground Service keeping background Aux-Only file transfers and
 * TCP/UDP port forwarding tunnels alive when the screen turns off or the user
 * switches to a browser/game app.
 *
 * Uses `FOREGROUND_SERVICE_TYPE_SPECIAL_USE` (no 6h Android 15/16 `dataSync` crash cap),
 * monitors network switches for the D3 `0.0.0.0` LAN-bind safety cutoff, and implements
 * defensive `onTimeout`.
 */
class OsmiumTunnelService : Service() {

    companion object {
        const val CHANNEL_ID = "osmium_utility_tunnel"
        const val NOTIFICATION_ID = 4201
        const val ACTION_START_OR_UPDATE = "com.solitudeit.osmium_plus.TUNNEL_START"
        const val ACTION_STOP = "com.solitudeit.osmium_plus.TUNNEL_STOP"
        const val ACTION_DISCONNECT_ALL = "com.solitudeit.osmium_plus.TUNNEL_DISCONNECT_ALL"
        const val EXTRA_TITLE = "title"
        const val EXTRA_BODY = "body"

        @Volatile
        private var eventSink: EventChannel.EventSink? = null

        fun setEventSink(sink: EventChannel.EventSink?) {
            eventSink = sink
        }

        fun emitEvent(event: String) {
            try {
                eventSink?.success(event)
            } catch (_: Exception) {
            }
        }

        fun startOrUpdate(context: Context, title: String, body: String) {
            val intent = Intent(context, OsmiumTunnelService::class.java).apply {
                action = ACTION_START_OR_UPDATE
                putExtra(EXTRA_TITLE, title)
                putExtra(EXTRA_BODY, body)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun stop(context: Context) {
            val intent = Intent(context, OsmiumTunnelService::class.java).apply {
                action = ACTION_STOP
            }
            context.startService(intent)
        }
    }

    private var connectivityManager: ConnectivityManager? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private var lastNetworkHandle: Long? = null
    private var wakeLock: PowerManager.WakeLock? = null

    private fun acquireWakeLock() {
        try {
            if (wakeLock?.isHeld != true) {
                wakeLock = getSystemService(PowerManager::class.java)
                    ?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "OsmiumPlus:UtilityTunnel")
                    ?.apply {
                        setReferenceCounted(false)
                        acquire()
                    }
            }
        } catch (_: Exception) {
        }
    }

    private fun releaseWakeLock() {
        try {
            wakeLock?.let { if (it.isHeld) it.release() }
        } catch (_: Exception) {
        } finally {
            wakeLock = null
        }
    }

    override fun onCreate() {
        super.onCreate()
        ensureChannel()
        registerNetworkMonitor()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                releaseWakeLock()
                stopForegroundCompat()
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_DISCONNECT_ALL -> {
                emitEvent("disconnect_all")
                releaseWakeLock()
                stopForegroundCompat()
                stopSelf()
                return START_NOT_STICKY
            }
            else -> {
                val title = intent?.getStringExtra(EXTRA_TITLE) ?: "Osmium Plus 后台通道运行中"
                val body = intent?.getStringExtra(EXTRA_BODY) ?: "正在保持文件传输与端口转发连接"
                val notification = buildNotification(title, body)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                    startForeground(
                        NOTIFICATION_ID,
                        notification,
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE,
                    )
                } else {
                    startForeground(NOTIFICATION_ID, notification)
                }
                acquireWakeLock()
                return START_STICKY
            }
        }
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        emitEvent("service_timeout")
        stopForegroundCompat()
        stopSelf()
    }

    override fun onDestroy() {
        releaseWakeLock()
        unregisterNetworkMonitor()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun stopForegroundCompat() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val existing = nm.getNotificationChannel(CHANNEL_ID)
            if (existing == null) {
                val channel = NotificationChannel(
                    CHANNEL_ID,
                    "Osmium Plus 后台传输与端口转发",
                    NotificationManager.IMPORTANCE_LOW,
                ).apply {
                    description = "保持后台文件传输与端口转发隧道连接"
                    setShowBadge(false)
                }
                nm.createNotificationChannel(channel)
            }
        }
    }

    private fun buildNotification(title: String, body: String): Notification {
        val openIntent = packageManager.getLaunchIntentForPackage(packageName)
        val openPending = PendingIntent.getActivity(
            this,
            0,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val disconnectIntent = Intent(this, OsmiumTunnelService::class.java).apply {
            action = ACTION_DISCONNECT_ALL
        }
        val disconnectPending = PendingIntent.getService(
            this,
            1,
            disconnectIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(title)
            .setContentText(body)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(openPending)
            .addAction(0, "断开所有通道", disconnectPending)
            .build()
    }

    private fun registerNetworkMonitor() {
        try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            connectivityManager = cm
            val cb = object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    val handle = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                        network.networkHandle
                    } else {
                        network.hashCode().toLong()
                    }
                    val prev = lastNetworkHandle
                    lastNetworkHandle = handle
                    if (prev != null && prev != handle) {
                        emitEvent("network_changed")
                    }
                }

                override fun onLost(network: Network) {
                    emitEvent("network_changed")
                }
            }
            networkCallback = cb
            cm.registerNetworkCallback(NetworkRequest.Builder().build(), cb)
        } catch (_: Exception) {
        }
    }

    private fun unregisterNetworkMonitor() {
        try {
            val cb = networkCallback
            if (cb != null) {
                connectivityManager?.unregisterNetworkCallback(cb)
            }
        } catch (_: Exception) {
        } finally {
            networkCallback = null
            connectivityManager = null
        }
    }
}

class TunnelServiceBridge(private val context: Context) :
    MethodChannel.MethodCallHandler,
    EventChannel.StreamHandler {

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "startOrUpdate" -> {
                val title = call.argument<String>("title") ?: "Osmium Plus 后台通道运行中"
                val body = call.argument<String>("body") ?: "正在保持文件传输与端口转发连接"
                try {
                    OsmiumTunnelService.startOrUpdate(context, title, body)
                    result.success(true)
                } catch (e: Exception) {
                    result.error("FGS_FAILED", e.message, null)
                }
            }
            "stop" -> {
                try {
                    OsmiumTunnelService.stop(context)
                    result.success(true)
                } catch (_: Exception) {
                    result.success(false)
                }
            }
            "openUrl" -> {
                val url = call.argument<String>("url")
                if (url.isNullOrBlank()) {
                    result.success(false)
                    return
                }
                try {
                    val intent = Intent(Intent.ACTION_VIEW, android.net.Uri.parse(url)).apply {
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    }
                    context.startActivity(intent)
                    result.success(true)
                } catch (_: Exception) {
                    result.success(false)
                }
            }
            else -> result.notImplemented()
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        OsmiumTunnelService.setEventSink(events)
    }

    override fun onCancel(arguments: Any?) {
        OsmiumTunnelService.setEventSink(null)
    }
}
