package com.tapsend.app

import android.Manifest
import android.annotation.SuppressLint
import android.app.PendingIntent
import android.bluetooth.BluetoothManager
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.BluetoothLeAdvertiser
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanSettings
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.core.content.ContextCompat
import org.json.JSONArray
import org.json.JSONObject
import java.net.Inet4Address
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicInteger

object BleWakeManager {
    const val PREFS_NAME = "tapsend_wake_prefs"
    const val KEY_MY_DEVICE_ID = "my_device_id"
    const val KEY_MY_DEVICE_NAME = "my_device_name"
    const val KEY_MY_HTTP_PORT = "my_http_port"
    const val KEY_CACHED_PEERS_JSON = "cached_peers_json"
    const val KEY_PENDING_WAKE_MESSAGES = "pending_wake_messages_json"
    const val KEY_PENDING_WAKE_LAUNCH = "pending_wake_launch_json"
    const val KEY_LAST_DEDUP_KEY = "last_dedup_key"
    const val KEY_LAST_DEDUP_AT = "last_dedup_at"
    const val KEY_WAKE_ENABLED = "wake_enabled"

    const val MANUFACTURER_ID = 0x5453 // "TS"
    const val MAGIC_T: Byte = 0x54 // 'T'
    const val MAGIC_W: Byte = 0x57 // 'W'

    const val KIND_MESSAGE: Byte = 1
    const val KIND_VOICE_CALL: Byte = 2
    const val KIND_VIDEO_CALL: Byte = 3
    const val KIND_FILE: Byte = 4
    const val KIND_CALL_CANCEL: Byte = 5

    private const val SCAN_REQUEST_CODE = 4201
    private val mainHandler = Handler(Looper.getMainLooper())
    private val nonceSeq = AtomicInteger(1)
    private var activePulseCallback: AdvertiseCallback? = null
    private var activePulseAdvertiser: BluetoothLeAdvertiser? = null
    private var activePulseStopRunnable: Runnable? = null

    fun sha256Prefix8(input: String): ByteArray {
        val digest = MessageDigest.getInstance("SHA-256").digest(input.toByteArray(Charsets.UTF_8))
        return digest.copyOf(8)
    }

    fun isWakeEnabled(context: Context): Boolean {
        return try {
            context.applicationContext
                .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .getBoolean(KEY_WAKE_ENABLED, true)
        } catch (_: Throwable) {
            true
        }
    }

    fun setWakeEnabled(context: Context, enabled: Boolean) {
        val appCtx = context.applicationContext
        try {
            appCtx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putBoolean(KEY_WAKE_ENABLED, enabled)
                .apply()
        } catch (_: Throwable) {}
        setBootReceiverEnabled(appCtx, enabled)
        if (!enabled) {
            stopBackgroundScan(appCtx)
        } else {
            ensureBackgroundScanRegistered(appCtx)
        }
    }

    fun registerWakeConfig(
        context: Context,
        deviceId: String,
        deviceName: String,
        httpPort: Int,
        peersMap: Map<String, String>?,
    ): Boolean {
        val cleanId = deviceId.trim()
        if (cleanId.isEmpty()) return false
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val editor = prefs.edit()
            .putString(KEY_MY_DEVICE_ID, cleanId)
            .putString(KEY_MY_DEVICE_NAME, deviceName.trim())
            .putInt(KEY_MY_HTTP_PORT, httpPort)
            .putBoolean(KEY_WAKE_ENABLED, true)
        if (peersMap != null && peersMap.isNotEmpty()) {
            val existingRaw = prefs.getString(KEY_CACHED_PEERS_JSON, null)
            val obj = try {
                if (!existingRaw.isNullOrEmpty()) JSONObject(existingRaw) else JSONObject()
            } catch (_: Throwable) {
                JSONObject()
            }
            for ((k, v) in peersMap) {
                if (k.isNotBlank() && v.isNotBlank()) obj.put(k, v)
            }
            editor.putString(KEY_CACHED_PEERS_JSON, obj.toString())
        }
        editor.apply()

        setBootReceiverEnabled(context.applicationContext, true)
        return ensureBackgroundScanRegistered(context.applicationContext)
    }

    fun setBootReceiverEnabled(context: Context, enabled: Boolean) {
        try {
            val pm = context.packageManager
            val comp = ComponentName(context, BootReceiver::class.java)
            val state = if (enabled) {
                PackageManager.COMPONENT_ENABLED_STATE_ENABLED
            } else {
                PackageManager.COMPONENT_ENABLED_STATE_DISABLED
            }
            pm.setComponentEnabledSetting(comp, state, PackageManager.DONT_KILL_APP)
        } catch (_: Throwable) {}
    }

    private fun hasScanPermission(context: Context): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            ContextCompat.checkSelfPermission(context, Manifest.permission.BLUETOOTH_SCAN) == PackageManager.PERMISSION_GRANTED
        } else {
            ContextCompat.checkSelfPermission(context, Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED ||
                ContextCompat.checkSelfPermission(context, Manifest.permission.ACCESS_COARSE_LOCATION) == PackageManager.PERMISSION_GRANTED
        }
    }

    private fun hasAdvertisePermission(context: Context): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            ContextCompat.checkSelfPermission(context, Manifest.permission.BLUETOOTH_ADVERTISE) == PackageManager.PERMISSION_GRANTED
        } else {
            true
        }
    }

    private fun buildWakePendingIntent(context: Context): PendingIntent {
        val intent = Intent(context.applicationContext, BleWakeReceiver::class.java)
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE else 0
        return PendingIntent.getBroadcast(
            context.applicationContext,
            SCAN_REQUEST_CODE,
            intent,
            flags,
        )
    }

    @Volatile
    private var lastRegisteredScanId: String = ""

    fun clearRegisteredScanCache() {
        lastRegisteredScanId = ""
    }

    @SuppressLint("MissingPermission")
    fun ensureBackgroundScanRegistered(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return false
        val appCtx = context.applicationContext
        if (!isWakeEnabled(appCtx)) {
            stopBackgroundScan(appCtx)
            return false
        }
        val prefs = appCtx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val myDeviceId = prefs.getString(KEY_MY_DEVICE_ID, "")?.trim() ?: ""
        if (myDeviceId.isEmpty() || !hasScanPermission(appCtx)) return false
        if (lastRegisteredScanId == myDeviceId) return true

        val btMgr = appCtx.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager ?: return false
        val adapter = btMgr.adapter ?: return false
        if (!adapter.isEnabled) return false
        val scanner = adapter.bluetoothLeScanner ?: return false

        val idHash = sha256Prefix8(myDeviceId)
        val filterData = ByteArray(11)
        val filterMask = ByteArray(11)
        filterData[0] = MAGIC_T
        filterData[1] = MAGIC_W
        filterData[2] = 0
        filterMask[0] = 0xFF.toByte()
        filterMask[1] = 0xFF.toByte()
        filterMask[2] = 0x00.toByte()
        for (i in 0 until 8) {
            filterData[3 + i] = idHash[i]
            filterMask[3 + i] = 0xFF.toByte()
        }

        val filter = ScanFilter.Builder()
            .setManufacturerData(MANUFACTURER_ID, filterData, filterMask)
            .build()
        val settings = ScanSettings.Builder()
            .setScanMode(ScanSettings.SCAN_MODE_LOW_POWER)
            .setReportDelay(0L)
            .build()

        return try {
            scanner.startScan(listOf(filter), settings, buildWakePendingIntent(appCtx))
            lastRegisteredScanId = myDeviceId
            true
        } catch (_: Throwable) {
            lastRegisteredScanId = ""
            false
        }
    }

    @SuppressLint("MissingPermission")
    fun stopBackgroundScan(context: Context) {
        lastRegisteredScanId = ""
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val appCtx = context.applicationContext
        if (!hasScanPermission(appCtx)) return
        val btMgr = appCtx.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager ?: return
        val scanner = btMgr.adapter?.bluetoothLeScanner ?: return
        try {
            scanner.stopScan(buildWakePendingIntent(appCtx))
        } catch (_: Throwable) {}
    }

    @SuppressLint("MissingPermission")
    fun sendWakePulse(
        context: Context,
        targetPeerId: String,
        kind: Byte,
        senderIp: String,
        senderPort: Int,
        durationMs: Long = 2200L,
    ): Boolean {
        val appCtx = context.applicationContext
        if (targetPeerId.isBlank() || !hasAdvertisePermission(appCtx)) return false
        val btMgr = appCtx.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager ?: return false
        val adapter = btMgr.adapter ?: return false
        if (!adapter.isEnabled || !adapter.isMultipleAdvertisementSupported) return false
        val advertiser = adapter.bluetoothLeAdvertiser ?: return false

        val ipBytes = try {
            val addr = java.net.InetAddress.getByName(senderIp)
            if (addr is Inet4Address) addr.address else ByteArray(4)
        } catch (_: Throwable) {
            ByteArray(4)
        }

        val targetHash = sha256Prefix8(targetPeerId.trim())
        val nonce = nonceSeq.incrementAndGet() and 0xFFFF
        val payload = ByteArray(19)
        payload[0] = MAGIC_T
        payload[1] = MAGIC_W
        payload[2] = kind
        System.arraycopy(targetHash, 0, payload, 3, 8)
        System.arraycopy(ipBytes, 0, payload, 11, 4)
        payload[15] = ((senderPort shr 8) and 0xFF).toByte()
        payload[16] = (senderPort and 0xFF).toByte()
        payload[17] = ((nonce shr 8) and 0xFF).toByte()
        payload[18] = (nonce and 0xFF).toByte()

        val advSettings = AdvertiseSettings.Builder()
            .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY)
            .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_HIGH)
            .setConnectable(false)
            .setTimeout(durationMs.coerceIn(600L, 4000L).toInt())
            .build()

        val advData = AdvertiseData.Builder()
            .setIncludeDeviceName(false)
            .setIncludeTxPowerLevel(false)
            .addManufacturerData(MANUFACTURER_ID, payload)
            .build()

        return try {
            mainHandler.post {
                stopActiveWakeAdvertise()
                val cb = object : AdvertiseCallback() {
                    override fun onStartFailure(errorCode: Int) {
                        if (activePulseCallback === this) {
                            activePulseCallback = null
                        }
                    }
                }
                activePulseCallback = cb
                activePulseAdvertiser = advertiser
                try {
                    advertiser.startAdvertising(advSettings, advData, cb)
                    val stopRunnable = Runnable { stopActiveWakeAdvertise() }
                    activePulseStopRunnable = stopRunnable
                    mainHandler.postDelayed(stopRunnable, durationMs.coerceIn(600L, 4000L) + 150L)
                } catch (_: Throwable) {
                    activePulseCallback = null
                }
            }
            true
        } catch (_: Throwable) {
            false
        }
    }

    @SuppressLint("MissingPermission")
    private fun stopActiveWakeAdvertise() {
        activePulseStopRunnable?.let { mainHandler.removeCallbacks(it) }
        activePulseStopRunnable = null
        val cb = activePulseCallback
        val adv = activePulseAdvertiser
        activePulseCallback = null
        activePulseAdvertiser = null
        if (cb != null && adv != null) {
            try { adv.stopAdvertising(cb) } catch (_: Throwable) {}
        }
    }

    fun enqueueCachedWakeMessage(context: Context, messageJson: JSONObject) {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        synchronized(this) {
            val raw = prefs.getString(KEY_PENDING_WAKE_MESSAGES, null)
            val arr = try {
                if (!raw.isNullOrEmpty()) JSONArray(raw) else JSONArray()
            } catch (_: Throwable) {
                JSONArray()
            }
            val newId = messageJson.optString("id", "")
            for (i in 0 until arr.length()) {
                val existing = arr.optJSONObject(i)
                if (existing != null && existing.optString("id", "") == newId && newId.isNotEmpty()) {
                    return
                }
            }
            arr.put(messageJson)
            prefs.edit().putString(KEY_PENDING_WAKE_MESSAGES, arr.toString()).apply()
        }
    }

    fun consumeCachedWakeMessages(context: Context): List<Map<String, Any?>> {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val result = ArrayList<Map<String, Any?>>()
        synchronized(this) {
            val raw = prefs.getString(KEY_PENDING_WAKE_MESSAGES, null)
            if (raw.isNullOrEmpty()) return emptyList()
            prefs.edit().remove(KEY_PENDING_WAKE_MESSAGES).apply()
            try {
                val arr = JSONArray(raw)
                for (i in 0 until arr.length()) {
                    val obj = arr.optJSONObject(i) ?: continue
                    result.add(jsonObjectToMap(obj))
                }
            } catch (_: Throwable) {}
        }
        return result
    }

    fun savePendingWakeLaunch(context: Context, launchJson: JSONObject) {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        synchronized(this) {
            prefs.edit().putString(KEY_PENDING_WAKE_LAUNCH, launchJson.toString()).apply()
        }
    }

    fun consumePendingWakeLaunch(context: Context): Map<String, Any?>? {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        synchronized(this) {
            val raw = prefs.getString(KEY_PENDING_WAKE_LAUNCH, null) ?: return null
            prefs.edit().remove(KEY_PENDING_WAKE_LAUNCH).apply()
            return try {
                jsonObjectToMap(JSONObject(raw))
            } catch (_: Throwable) {
                null
            }
        }
    }

    fun clearPendingWakeCallLaunch(context: Context) {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        synchronized(this) {
            val raw = prefs.getString(KEY_PENDING_WAKE_LAUNCH, null) ?: return
            try {
                val obj = JSONObject(raw)
                if (obj.optString("kind", "") == "call") {
                    prefs.edit().remove(KEY_PENDING_WAKE_LAUNCH).apply()
                }
            } catch (_: Throwable) {}
        }
    }

    private fun jsonObjectToMap(obj: JSONObject): Map<String, Any?> {
        val out = LinkedHashMap<String, Any?>()
        val keys = obj.keys()
        while (keys.hasNext()) {
            val key = keys.next()
            val v = obj.opt(key)
            out[key] = when (v) {
                null, JSONObject.NULL -> null
                is JSONObject -> jsonObjectToMap(v)
                else -> v
            }
        }
        return out
    }
}
