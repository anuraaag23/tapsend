package com.tapsend.app

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

class TapSendService : Service() {
    companion object {
        const val NOTIFICATION_ID = 1001
        const val CHANNEL_ID = "tapsend_background_service"
        const val ACTION_START = "com.tapsend.app.START_SERVICE"
        const val ACTION_STOP = "com.tapsend.app.STOP_SERVICE"
        const val PREFS_NAME = "tapsend_native_prefs"
        const val KEY_RUN_IN_BACKGROUND = "run_in_background"
        const val KEY_BLE_MESH_ENABLED = "ble_mesh_enabled"

        @Volatile
        var isServiceRunning = false

        @Volatile
        private var lastForegroundIdleBle: Boolean? = null

        @Volatile
        var isActivityVisible = false

        @Volatile
        var hasOngoingTransfer = false

        @Volatile
        var isOngoingCall = false

        fun isBleMeshPersistentEnabled(context: Context): Boolean {
            return try {
                context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                    .getBoolean(KEY_BLE_MESH_ENABLED, false)
            } catch (_: Exception) {
                false
            }
        }

        fun setBleMeshPersistentEnabled(context: Context, enabled: Boolean) {
            try {
                context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                    .edit()
                    .putBoolean(KEY_BLE_MESH_ENABLED, enabled)
                    .apply()
            } catch (_: Exception) {}
        }

        fun isAppActivelyUsed(): Boolean =
            isActivityVisible || hasOngoingTransfer || isOngoingCall

        fun shouldRunInBackground(context: Context): Boolean {
            return try {
                context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                    .getBoolean(KEY_RUN_IN_BACKGROUND, true)
            } catch (_: Exception) {
                true
            }
        }

        // Android 8+ requires an ongoing notification for any foreground service.
        // Default OFF: never run TapSendService when closed/idle so no persistent notification remains.
        // Opt-in 24/7 Off-Grid BLE Service toggle keeps the foreground service alive after closing.
        fun shouldRunForegroundNow(context: Context): Boolean =
            (shouldRunInBackground(context) && isAppActivelyUsed()) ||
                isBleMeshPersistentEnabled(context)

        fun setRunInBackgroundPref(context: Context, enabled: Boolean) {
            try {
                context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                    .edit()
                    .putBoolean(KEY_RUN_IN_BACKGROUND, enabled)
                    .apply()
            } catch (_: Exception) {}
        }

        fun start(context: Context) {
            if (!shouldRunForegroundNow(context)) {
                stop(context)
                return
            }
            val desiredIdleBle = isBleMeshPersistentEnabled(context) && !isAppActivelyUsed()
            if (isServiceRunning && lastForegroundIdleBle == desiredIdleBle) {
                return
            }
            val intent = Intent(context, TapSendService::class.java).apply {
                action = ACTION_START
            }
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    ContextCompat.startForegroundService(context, intent)
                } else {
                    context.startService(intent)
                }
            } catch (_: Exception) {}
        }

        fun stop(context: Context) {
            try {
                val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                nm?.cancel(NOTIFICATION_ID)
            } catch (_: Exception) {}
            try {
                val intent = Intent(context, TapSendService::class.java)
                context.stopService(intent)
            } catch (_: Exception) {}
        }

        fun stopIfIdle(context: Context) {
            if (!isAppActivelyUsed() && !isBleMeshPersistentEnabled(context)) {
                stop(context)
            }
        }
    }

    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var multicastLock: WifiManager.MulticastLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Satisfy Android O+ startForegroundService() contract even when stopping immediately.
        val startedForeground = ensureForeground()
        if (!startedForeground) {
            isServiceRunning = false
            stopSelf()
            return START_NOT_STICKY
        }
        if (intent?.action == ACTION_STOP || !shouldRunForegroundNow(this)) {
            stopCleanly()
            return START_NOT_STICKY
        }

        if (isAppActivelyUsed()) {
            acquireLocks()
        } else {
            // Persistent BLE standby needs no 24h CPU/Wi-Fi/Multicast locks while screen is off.
            releaseLocks()
        }
        ensureEngineInitialized()
        isServiceRunning = startedForeground
        lastForegroundIdleBle = isBleMeshPersistentEnabled(this) && !isAppActivelyUsed()
        return if (isBleMeshPersistentEnabled(this)) START_STICKY else START_NOT_STICKY
    }

    private fun ensureEngineInitialized() {
        Handler(Looper.getMainLooper()).post {
            try {
                MainActivity.getOrCreateEngine(applicationContext)
            } catch (_: Exception) {}
        }
    }

    private fun ensureForeground(): Boolean {
        try {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && nm != null) {
                val existing = nm.getNotificationChannel(CHANNEL_ID)
                if (existing == null || existing.importance > NotificationManager.IMPORTANCE_MIN) {
                    val channel = NotificationChannel(
                        CHANNEL_ID,
                        "Background Wi-Fi Sync",
                        NotificationManager.IMPORTANCE_MIN
                    ).apply {
                        description = "Keeps Tap Send reachable for Wi-Fi transfers, messages & call alerts"
                        setShowBadge(false)
                        enableLights(false)
                        enableVibration(false)
                        setSound(null, null)
                    }
                    nm.createNotificationChannel(channel)
                }
            }

            val launchIntent = Intent(this, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_NEW_TASK
            }
            val pendingFlags = PendingIntent.FLAG_UPDATE_CURRENT or
                (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0)
            val contentIntent = PendingIntent.getActivity(this, 0, launchIntent, pendingFlags)

            val isPersistentIdleBle =
                isBleMeshPersistentEnabled(this) && !isAppActivelyUsed()
            val notifTitle = if (isPersistentIdleBle) {
                "Tap Send · Off-Grid BLE Mesh Active"
            } else {
                "Tap Send · Connected to Wi-Fi"
            }
            val notifText = if (isPersistentIdleBle) {
                "Listening for nearby off-grid messages & calls"
            } else {
                "Ready for instant transfers & messages"
            }

            val notification: Notification = NotificationCompat.Builder(this, CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_notification)
                .setContentTitle(notifTitle)
                .setContentText(notifText)
                .setPriority(NotificationCompat.PRIORITY_MIN)
                .setCategory(NotificationCompat.CATEGORY_SERVICE)
                .setOngoing(true)
                .setSilent(true)
                .setShowWhen(false)
                .setContentIntent(contentIntent)
                .build()

            val baseType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
            } else {
                0
            }
            val hasBtConnect = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                ContextCompat.checkSelfPermission(
                    this,
                    Manifest.permission.BLUETOOTH_CONNECT
                ) == PackageManager.PERMISSION_GRANTED
            } else {
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
            }

            // Build ordered FGS type attempts. On Android 15/16/17 (SDK 35+), `dataSync`
            // has a 6-hour rolling quota and is barred from BOOT_COMPLETED/background starts,
            // while `connectedDevice` remains permitted when BLUETOOTH_CONNECT is granted.
            val candidateTypes = mutableListOf<Int>()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                if (hasBtConnect && isAppActivelyUsed()) {
                    candidateTypes.add(baseType or ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
                }
                if (hasBtConnect) {
                    candidateTypes.add(ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
                }
                candidateTypes.add(baseType)
            } else {
                candidateTypes.add(0)
            }

            for (fgsType in candidateTypes.distinct()) {
                try {
                    ServiceCompat.startForeground(this, NOTIFICATION_ID, notification, fgsType)
                    return true
                } catch (e: Exception) {
                    android.util.Log.w(
                        "TapSendService",
                        "startForeground(type=$fgsType) failed: ${e.javaClass.simpleName}: ${e.message}"
                    )
                }
            }
            // Final safety fallback to satisfy OS startForegroundService() contract cleanly (pre-Android 14 only;
            // shortService is intentionally not declared in AndroidManifest.xml)
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                try {
                    startForeground(NOTIFICATION_ID, notification)
                    return true
                } catch (e: Exception) {
                    android.util.Log.w("TapSendService", "legacy startForeground failed: ${e.message}")
                }
            }
            return false
        } catch (e: Exception) {
            android.util.Log.w("TapSendService", "ensureForeground failed: ${e.message}")
            return false
        }
    }

    private fun acquireLocks() {
        try {
            if (wakeLock == null) {
                val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
                wakeLock = pm?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "tapsend:service_wakelock")
                wakeLock?.setReferenceCounted(false)
            }
            if (wakeLock?.isHeld == false) {
                wakeLock?.acquire(24 * 60 * 60 * 1000L)
            }
        } catch (_: Exception) {}

        try {
            val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
            if (multicastLock == null) {
                multicastLock = wm?.createMulticastLock("tapsend:service_multicast")
                multicastLock?.setReferenceCounted(false)
            }
            if (multicastLock?.isHeld == false) {
                multicastLock?.acquire()
            }

            if (wifiLock == null) {
                wifiLock = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    wm?.createWifiLock(WifiManager.WIFI_MODE_FULL_LOW_LATENCY, "tapsend:service_wifilock")
                } else {
                    @Suppress("DEPRECATION")
                    wm?.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "tapsend:service_wifilock")
                }
                wifiLock?.setReferenceCounted(false)
            }
            if (wifiLock?.isHeld == false) {
                wifiLock?.acquire()
            }
        } catch (_: Exception) {}
    }

    private fun releaseLocks() {
        try { if (multicastLock?.isHeld == true) multicastLock?.release() } catch (_: Exception) {}
        try { if (wifiLock?.isHeld == true) wifiLock?.release() } catch (_: Exception) {}
        try { if (wakeLock?.isHeld == true) wakeLock?.release() } catch (_: Exception) {}
    }

    private fun stopCleanly() {
        isServiceRunning = false
        lastForegroundIdleBle = null
        releaseLocks()
        try {
            ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        } catch (_: Exception) {}
        try {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            nm?.cancel(NOTIFICATION_ID)
        } catch (_: Exception) {}
        stopSelf()
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        stopCleanly()
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        isActivityVisible = false
        if (!hasOngoingTransfer && !isOngoingCall && !isBleMeshPersistentEnabled(this)) {
            stopCleanly()
        }
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        isServiceRunning = false
        lastForegroundIdleBle = null
        releaseLocks()
        try {
            ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        } catch (_: Exception) {}
        try {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            nm?.cancel(NOTIFICATION_ID)
        } catch (_: Exception) {}
        super.onDestroy()
    }
}
