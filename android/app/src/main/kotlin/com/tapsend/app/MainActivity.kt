package com.tapsend.app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.PictureInPictureParams
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.content.res.Configuration
import android.util.Rational
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.media.Ringtone
import android.media.RingtoneManager
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.AutomaticGainControl
import android.media.audiofx.NoiseSuppressor
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothA2dp
import android.bluetooth.BluetoothHeadset
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothClass
import android.content.BroadcastReceiver
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.os.IBinder
import android.os.PowerManager
import android.view.Display
import android.view.Surface
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.plugin.common.MethodChannel
import androidx.core.content.ContextCompat
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.util.Collections
import android.graphics.Bitmap
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.graphics.Canvas
import android.graphics.ImageFormat
import android.graphics.Rect
import android.graphics.YuvImage
import java.io.ByteArrayOutputStream

class MainActivity : FlutterFragmentActivity() {
    companion object {
        const val ENGINE_ID = "tapsend_flutter_engine"

        @Volatile
        private var activeMethodChannel: MethodChannel? = null
        @Volatile
        private var activeActivityInstance: java.lang.ref.WeakReference<MainActivity>? = null
        @Volatile
        private var sharedBleMeshManager: BleMeshManager? = null
        @Volatile
        private var sharedNetworkCallback: ConnectivityManager.NetworkCallback? = null
        private val activeWifiNetworks = Collections.synchronizedSet(mutableSetOf<Network>())
        private var sharedWakeLock: PowerManager.WakeLock? = null
        private var sharedWifiLock: android.net.wifi.WifiManager.WifiLock? = null
        private var sharedMulticastLock: android.net.wifi.WifiManager.MulticastLock? = null

        fun getOrCreateEngine(appContext: Context): FlutterEngine {
            val cache = FlutterEngineCache.getInstance()
            var engine = cache.get(ENGINE_ID)
            if (engine == null) {
                engine = FlutterEngine(appContext.applicationContext)
                engine.dartExecutor.executeDartEntrypoint(
                    io.flutter.embedding.engine.dart.DartExecutor.DartEntrypoint.createDefault()
                )
                cache.put(ENGINE_ID, engine)
            }
            return engine
        }
    }

    override fun provideFlutterEngine(context: Context): FlutterEngine? =
        getOrCreateEngine(context.applicationContext)

    override fun shouldDestroyEngineWithHost(): Boolean = false

    private val CHANNEL = "com.tapsend.app/audio"
    private var ringtone: Ringtone? = null
    private var proximityWakeLock: PowerManager.WakeLock? = null
    private val threadLocalNv21 = object : ThreadLocal<ByteArray>() {
        override fun initialValue(): ByteArray = ByteArray(0)
    }
    private var isCallActive = false
    private var callIsVideo = false
    private val pickFileRequestCode = 0x5453
    @Volatile
    private var pendingPickResult: MethodChannel.Result? = null
    @Volatile
    private var pendingPickMultiple: Boolean = false
    @Volatile
    private var pendingSharedPayload: Map<String, Any>? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        activeActivityInstance = java.lang.ref.WeakReference(this)
        if (!TapSendService.shouldRunForegroundNow(this)) {
            TapSendService.stop(this)
        }
        captureWidgetIntentExtras(intent)
        captureSharedIntent(intent)
        enableMaximumRefreshRate()
    }

    override fun onStart() {
        super.onStart()
        TapSendService.isActivityVisible = true
    }

    override fun onPostResume() {
        super.onPostResume()
        enableMaximumRefreshRate()
        TapSendService.isActivityVisible = true
        val keyguardLocked = try {
            (getSystemService(Context.KEYGUARD_SERVICE) as? android.app.KeyguardManager)?.isKeyguardLocked == true
        } catch (_: Exception) {
            false
        }
        // Avoid calling startForegroundService while locked/behind NotificationShade on Android 14+
        // unless an active call or transfer is running; it will start on unlock/focus gain.
        val canStartFgsNow = !keyguardLocked || TapSendService.isOngoingCall || TapSendService.hasOngoingTransfer
        if (canStartFgsNow && TapSendService.shouldRunForegroundNow(this)) {
            TapSendService.start(this)
        }
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        enableMaximumRefreshRate()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            enableMaximumRefreshRate()
        }
    }

    private fun enableMaximumRefreshRate(): Double {
        var appliedRate = 60.0
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                val display = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    display
                } else {
                    @Suppress("DEPRECATION")
                    windowManager.defaultDisplay
                }
                appliedRate = display?.refreshRate?.toDouble()?.takeIf { it > 0.0 } ?: 60.0
                val modes = display?.supportedModes
                if (!modes.isNullOrEmpty()) {
                    var maxMode: android.view.Display.Mode? = null
                    var maxRate = 0f
                    var maxPixels = 0L
                    for (mode in modes) {
                        val pixels = mode.physicalWidth.toLong() * mode.physicalHeight.toLong()
                        if (mode.refreshRate > maxRate + 0.1f ||
                            (kotlin.math.abs(mode.refreshRate - maxRate) <= 0.1f && pixels > maxPixels)
                        ) {
                            maxRate = mode.refreshRate
                            maxPixels = pixels
                            maxMode = mode
                        }
                    }
                    if (maxMode != null && maxRate >= 60f) {
                        appliedRate = maxRate.toDouble()
                        val params = window.attributes
                        params.preferredDisplayModeId = maxMode.modeId
                        @Suppress("DEPRECATION")
                        params.preferredRefreshRate = maxRate
                        window.attributes = params

                        // Apply highest frame rate via public API 34+/35+ when supported
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                            try {
                                val setFrameRateMethod = window.decorView.javaClass.getMethod(
                                    "setRequestedFrameRate",
                                    Float::class.javaPrimitiveType
                                )
                                setFrameRateMethod.invoke(window.decorView, maxRate)
                            } catch (_: Exception) {}
                        }

                        window.decorView.post {
                            val sfSetRate = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                                try {
                                    window.decorView.javaClass.getMethod(
                                        "setRequestedFrameRate",
                                        Float::class.javaPrimitiveType
                                    )
                                } catch (_: Exception) { null }
                            } else null
                            fun applyRate(v: android.view.View) {
                                if (sfSetRate != null) {
                                    try { sfSetRate.invoke(v, maxRate) } catch (_: Exception) {}
                                }
                                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R &&
                                    v is android.view.SurfaceView &&
                                    v.holder.surface.isValid
                                ) {
                                    try {
                                        v.holder.surface.setFrameRate(
                                            maxRate,
                                            android.view.Surface.FRAME_RATE_COMPATIBILITY_DEFAULT
                                        )
                                    } catch (_: Exception) {}
                                }
                                if (v is android.view.ViewGroup) {
                                    for (i in 0 until v.childCount) {
                                        applyRate(v.getChildAt(i))
                                    }
                                }
                            }
                            applyRate(window.decorView)
                        }
                    }
                }
            }
        } catch (_: Exception) {}
        return appliedRate
    }

    // P2P Voice Streaming
    @Volatile
    private var isStreamingAudio = false
    private val audioStreamLock = Any()
    @Volatile
    private var isMuted = false
    @Volatile
    private var audioRecord: AudioRecord? = null
    @Volatile
    private var audioTrack: AudioTrack? = null
    @Volatile
    private var audioSocket: DatagramSocket? = null
    private var recordThread: Thread? = null
    private var playbackThread: Thread? = null
    @Volatile
    private var echoCanceler: AcousticEchoCanceler? = null
    @Volatile
    private var noiseSuppressor: NoiseSuppressor? = null
    @Volatile
    private var autoGainControl: AutomaticGainControl? = null
    private var audioFocusRequest: AudioFocusRequest? = null

    // Audio Output Routing (Speaker, Earpiece, Bluetooth, Wired)
    @Volatile
    private var currentAudioRoute = "speaker"
    @Volatile
    private var pendingAudioRoute: String? = null
    private var audioDeviceCallback: AudioDeviceCallback? = null
    private var headsetReceiver: BroadcastReceiver? = null
    private val compressionExecutor = java.util.concurrent.Executors.newFixedThreadPool(4)
    private val videoEncoderExecutor = java.util.concurrent.Executors.newSingleThreadExecutor()
    private val uploadExecutor = java.util.concurrent.Executors.newCachedThreadPool()
    private val activeContentUploads = java.util.concurrent.ConcurrentHashMap<String, Pair<java.net.HttpURLConnection, java.util.concurrent.atomic.AtomicBoolean>>()
    private val priorityContentUploads = java.util.concurrent.ConcurrentHashMap<String, Boolean>()
    private val uploadTurnLock = Object()
    private val uploadTurnQueue = java.util.ArrayDeque<String>()
    private var prevVideoY = ByteArray(0)
    private var prevVideoUv = ByteArray(0)
    private var denoisedVideoNv21 = ByteArray(0)
    private var prevVideoW = 0
    private var prevVideoH = 0
    private var prevVideoFront = false
    private var prevVideoFrameNs = 0L
    private var hasPrevVideoFrame = false
    private var encodedVideoFrameCount = 0
    private val isSwitchingAudioRoute = java.util.concurrent.atomic.AtomicBoolean(false)
    private val discoveredBtDevices = java.util.concurrent.ConcurrentHashMap<String, Map<String, String>>()
    private var btDiscoveryReceiver: BroadcastReceiver? = null

    private fun acquireAppRuntimeLocks() {
        try {
            if (sharedWakeLock == null) {
                val pm = applicationContext.getSystemService(Context.POWER_SERVICE) as? PowerManager
                sharedWakeLock = pm?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "tapsend:app_wakelock")
                sharedWakeLock?.setReferenceCounted(false)
            }
            if (sharedWakeLock?.isHeld == false) {
                sharedWakeLock?.acquire(24 * 60 * 60 * 1000L)
            }
        } catch (_: Exception) {}

        try {
            val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? android.net.wifi.WifiManager
            if (sharedMulticastLock == null) {
                sharedMulticastLock = wm?.createMulticastLock("tapsend_multicast_lock")
                sharedMulticastLock?.setReferenceCounted(false)
            }
            if (sharedMulticastLock?.isHeld == false) {
                sharedMulticastLock?.acquire()
            }

            if (sharedWifiLock == null) {
                sharedWifiLock = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    wm?.createWifiLock(android.net.wifi.WifiManager.WIFI_MODE_FULL_LOW_LATENCY, "tapsend:app_wifilock")
                } else {
                    @Suppress("DEPRECATION")
                    wm?.createWifiLock(android.net.wifi.WifiManager.WIFI_MODE_FULL_HIGH_PERF, "tapsend:app_wifilock")
                }
                sharedWifiLock?.setReferenceCounted(false)
            }
            if (sharedWifiLock?.isHeld == false) {
                sharedWifiLock?.acquire()
            }
        } catch (_: Exception) {}
    }

    private fun releaseAppRuntimeLocks() {
        try {
            if (sharedMulticastLock?.isHeld == true) sharedMulticastLock?.release()
            if (sharedWakeLock?.isHeld == true) sharedWakeLock?.release()
            if (sharedWifiLock?.isHeld == true) sharedWifiLock?.release()
        } catch (_: Exception) {}
        sharedMulticastLock = null
        sharedWakeLock = null
        sharedWifiLock = null
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        flutterEngine.renderer.addIsDisplayingFlutterUiListener(object : io.flutter.embedding.engine.renderer.FlutterUiDisplayListener {
            override fun onFlutterUiDisplayed() {
                try {
                    reportFullyDrawn()
                } catch (_: Exception) {}
            }
            override fun onFlutterUiNoLongerDisplayed() {}
        })

        // Runtime locks are acquired in onResume() (or by TapSendService when actively used),
        // not during headless background engine creation.

        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        activeMethodChannel = channel
        if (sharedBleMeshManager == null) {
            sharedBleMeshManager = BleMeshManager(applicationContext, flutterEngine.dartExecutor.binaryMessenger)
        }
        registerAudioRoutingListeners()
        registerNetworkConnectivityCallback()
        registerBluetoothDiscoveryReceiver()

        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "playRingtone" -> {
                    try {
                        ringtone?.stop()
                        val uri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
                        ringtone = RingtoneManager.getRingtone(applicationContext, uri)
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                            ringtone?.isLooping = true
                        }
                        ringtone?.play()
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("RINGTONE_ERROR", e.message, null)
                    }
                }
                "stopRingtone" -> {
                    try {
                        ringtone?.stop()
                        ringtone = null
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("STOP_ERROR", e.message, null)
                    }
                }
                "setSpeakerphoneOn" -> {
                    val on = call.argument<Boolean>("on") ?: true
                    compressionExecutor.execute {
                        try {
                            val success = setAudioOutputDevice(if (on) "speaker" else "earpiece")
                            runOnUiThread { result.success(success) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("AUDIO_ERROR", e.message, null) }
                        }
                    }
                }
                "getAudioOutputs" -> {
                    try {
                        result.success(getAvailableAudioOutputs())
                    } catch (e: Exception) {
                        result.error("AUDIO_ERROR", e.message, null)
                    }
                }
                "setAudioOutput" -> {
                    val type = call.argument<String>("type") ?: "speaker"
                    compressionExecutor.execute {
                        try {
                            val success = setAudioOutputDevice(type)
                            runOnUiThread { result.success(success) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("AUDIO_ERROR", e.message, null) }
                        }
                    }
                }
                "setProximityScreenOff" -> {
                    try {
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager

                        if (enabled) {
                            if (proximityWakeLock == null) {
                                val field = PowerManager::class.java.getField("PROXIMITY_SCREEN_OFF_WAKE_LOCK")
                                val flag = field.getInt(null)
                                proximityWakeLock = powerManager.newWakeLock(flag, "TapSend:ProximityLock")
                            }
                            if (proximityWakeLock?.isHeld == false) {
                                proximityWakeLock?.acquire()
                            }
                        } else {
                            if (proximityWakeLock?.isHeld == true) {
                                proximityWakeLock?.release()
                            }
                        }
                        result.success(true)
                    } catch (e: Exception) {
                        result.success(false)
                    }
                }
                "startVoiceStream" -> {
                    try {
                        val targetIp = call.argument<String>("targetIp") ?: ""
                        val port = call.argument<Int>("port") ?: 45457
                        if (targetIp.isNotEmpty()) {
                            startAudioStream(targetIp, port)
                            result.success(true)
                        } else {
                            result.error("INVALID_IP", "Target IP must not be empty", null)
                        }
                    } catch (e: Exception) {
                        result.error("STREAM_ERROR", e.message, null)
                    }
                }
                "stopVoiceStream" -> {
                    try {
                        stopAudioStream()
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("STREAM_STOP_ERROR", e.message, null)
                    }
                }
                "setVoiceMute" -> {
                    isMuted = call.argument<Boolean>("muted") ?: false
                    result.success(true)
                }
                "pickFileNative", "pickFilesNative" -> {
                    val existing = pendingPickResult
                    if (existing != null) {
                        result.error(
                            "already_active",
                            "File picker is still opening or copying your previous file.",
                            null
                        )
                        return@setMethodCallHandler
                    }
                    val isImage = call.argument<Boolean>("isImage") ?: false
                    val isMulti = call.method == "pickFilesNative" || (call.argument<Boolean>("allowMultiple") ?: false)
                    pendingPickResult = result
                    pendingPickMultiple = isMulti
                    try {
                        val intent = if (isImage) {
                            Intent(Intent.ACTION_GET_CONTENT).apply {
                                type = "image/*"
                                addCategory(Intent.CATEGORY_OPENABLE)
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                if (isMulti) putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
                            }
                        } else {
                            Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                                type = "*/*"
                                addCategory(Intent.CATEGORY_OPENABLE)
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                if (isMulti) putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
                            }
                        }
                        @Suppress("DEPRECATION")
                        startActivityForResult(intent, pickFileRequestCode)
                    } catch (e: Exception) {
                        val fallback = pendingPickResult
                        pendingPickResult = null
                        pendingPickMultiple = false
                        fallback?.error(
                            "picker_launch_failed",
                            e.message ?: "No file manager app found on this device.",
                            null
                        )
                    }
                }
                "consumePendingSharedContent" -> {
                    val payload = pendingSharedPayload
                    pendingSharedPayload = null
                    result.success(payload)
                }
                "checkContentUriExists" -> {
                    val uriStr = call.argument<String>("uri")?.trim().orEmpty()
                    compressionExecutor.execute {
                        val exists = try {
                            if (uriStr.startsWith("content://")) {
                                val u = android.net.Uri.parse(uriStr)
                                val afd = contentResolver.openAssetFileDescriptor(u, "r")
                                if (afd != null) {
                                    afd.close()
                                    true
                                } else {
                                    contentResolver.openInputStream(u)?.use { true } ?: false
                                }
                            } else {
                                false
                            }
                        } catch (_: Exception) {
                            false
                        }
                        runOnUiThread { result.success(exists) }
                    }
                }
                "getContentUriLength" -> {
                    val uriStr = call.argument<String>("uri")?.trim().orEmpty()
                    compressionExecutor.execute {
                        val len = if (uriStr.startsWith("content://")) {
                            queryContentUriSize(android.net.Uri.parse(uriStr))
                        } else {
                            0L
                        }
                        runOnUiThread { result.success(len) }
                    }
                }
                "openContentUri" -> {
                    val uriStr = call.argument<String>("uri")?.trim().orEmpty()
                    val opened = try {
                        if (uriStr.startsWith("content://")) {
                            val u = android.net.Uri.parse(uriStr)
                            val mime = contentResolver.getType(u) ?: "*/*"
                            val intent = Intent(Intent.ACTION_VIEW).apply {
                                setDataAndType(u, mime)
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            startActivity(intent)
                            true
                        } else {
                            false
                        }
                    } catch (_: Exception) {
                        false
                    }
                    result.success(opened)
                }
                "streamContentUriUpload" -> {
                    val messageId = call.argument<String>("messageId")?.trim().orEmpty()
                    val uriStr = call.argument<String>("uri")?.trim().orEmpty()
                    val urlStr = call.argument<String>("url")?.trim().orEmpty()
                    val fileName = call.argument<String>("fileName") ?: "file"
                    val fileSize = (call.argument<Number>("fileSize")?.toLong() ?: 0L).coerceAtLeast(0L)
                    val startOffset = (call.argument<Number>("startOffset")?.toLong() ?: 0L).coerceAtLeast(0L)
                    val senderId = call.argument<String>("senderId") ?: ""
                    val senderName = call.argument<String>("senderName") ?: "Peer"
                    val pairToken = call.argument<String>("pairToken")?.trim().orEmpty()
                    val relativePath = call.argument<String>("relativePath")?.trim().orEmpty()

                    if (messageId.isEmpty() || !uriStr.startsWith("content://") || !urlStr.startsWith("http://")) {
                        result.success(
                            mapOf(
                                "statusCode" to 0,
                                "cancelled" to false,
                                "bytesSent" to 0L,
                                "error" to "Invalid content upload parameters",
                            )
                        )
                        return@setMethodCallHandler
                    }

                    uploadExecutor.execute {
                        val res = performContentUriUpload(
                            messageId = messageId,
                            uri = android.net.Uri.parse(uriStr),
                            urlStr = urlStr,
                            fileName = fileName,
                            fileSize = fileSize,
                            startOffset = startOffset,
                            senderId = senderId,
                            senderName = senderName,
                            pairToken = pairToken,
                            relativePath = relativePath,
                        )
                        runOnUiThread { result.success(res) }
                    }
                }
                "cancelContentUriUpload" -> {
                    val messageId = call.argument<String>("messageId")?.trim().orEmpty()
                    priorityContentUploads.remove(messageId)
                    val entry = activeContentUploads.remove(messageId)
                    if (entry != null) {
                        entry.second.set(true)
                        uploadExecutor.execute {
                            try { entry.first.disconnect() } catch (_: Exception) {}
                        }
                    }
                    synchronized(uploadTurnLock) {
                        uploadTurnQueue.remove(messageId)
                        uploadTurnLock.notifyAll()
                    }
                    result.success(true)
                }
                "setContentUploadPriority" -> {
                    val messageId = call.argument<String>("messageId")?.trim().orEmpty()
                    val high = call.argument<Boolean>("high") ?: false
                    if (messageId.isNotEmpty()) {
                        if (high) {
                            priorityContentUploads[messageId] = true
                        } else {
                            priorityContentUploads.remove(messageId)
                        }
                        synchronized(uploadTurnLock) {
                            uploadTurnLock.notifyAll()
                        }
                    }
                    result.success(true)
                }
                "isBatteryOptimizationIgnored" -> {
                    try {
                        val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
                        val ignored = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                            pm?.isIgnoringBatteryOptimizations(packageName) ?: false
                        } else {
                            true
                        }
                        result.success(ignored)
                    } catch (_: Exception) {
                        result.success(false)
                    }
                }
                "requestIgnoreBatteryOptimizations" -> {
                    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
                        result.success(true)
                    } else {
                        val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
                        if (pm?.isIgnoringBatteryOptimizations(packageName) == true) {
                            result.success(true)
                        } else {
                            val candidates = listOf(
                                Intent(android.provider.Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                                    data = android.net.Uri.parse("package:$packageName")
                                },
                                Intent(android.provider.Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS),
                                Intent(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                                    data = android.net.Uri.parse("package:$packageName")
                                },
                            )
                            var launched = false
                            for (intent in candidates) {
                                try {
                                    if (intent.resolveActivity(packageManager) != null) {
                                        startActivity(intent)
                                        launched = true
                                        break
                                    }
                                } catch (_: Exception) {}
                            }
                            result.success(launched)
                        }
                    }
                }
                "moveTaskToBack" -> {
                    moveTaskToBack(true)
                    result.success(true)
                }
                "openExternalUrl" -> {
                    val raw = call.argument<String>("url")?.trim().orEmpty()
                    val uri = try { android.net.Uri.parse(raw) } catch (_: Exception) { null }
                    val scheme = uri?.scheme?.lowercase()
                    if (uri == null || (scheme != "https" && scheme != "mailto")) {
                        result.success(false)
                    } else if (scheme == "https" && uri.host.isNullOrBlank()) {
                        result.success(false)
                    } else {
                        val action = if (scheme == "mailto") Intent.ACTION_SENDTO else Intent.ACTION_VIEW
                        val intent = Intent(action, uri).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        val launched = try {
                            startActivity(intent)
                            true
                        } catch (_: Exception) {
                            false
                        }
                        result.success(launched)
                    }
                }
                "setCallActiveState" -> {
                    isCallActive = call.argument<Boolean>("isActive") ?: false
                    callIsVideo = call.argument<Boolean>("isVideo") ?: false
                    TapSendService.isOngoingCall = isCallActive
                    if (isCallActive) {
                        if (TapSendService.shouldRunForegroundNow(this)) {
                            TapSendService.start(this)
                        }
                    } else {
                        TapSendService.stopIfIdle(this)
                    }
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                        try {
                            if (isCallActive) {
                                val isLandscape = resources.configuration.orientation == Configuration.ORIENTATION_LANDSCAPE
                                val ratio = if (callIsVideo) {
                                    if (isLandscape) Rational(16, 9) else Rational(9, 16)
                                } else {
                                    Rational(1, 1)
                                }
                                val builder = PictureInPictureParams.Builder()
                                    .setAspectRatio(ratio)
                                    .setAutoEnterEnabled(true)
                                setPictureInPictureParams(builder.build())
                            } else {
                                val builder = PictureInPictureParams.Builder()
                                    .setAutoEnterEnabled(false)
                                setPictureInPictureParams(builder.build())
                            }
                        } catch (_: Exception) {}
                    }
                    result.success(true)
                }
                "enterPipMode" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        val isVideo = call.argument<Boolean>("isVideo") ?: false
                        val width = call.argument<Int>("width") ?: 16
                        val height = call.argument<Int>("height") ?: 9
                        try {
                            val rational = Rational(width.coerceAtLeast(1), height.coerceAtLeast(1))
                            val builder = PictureInPictureParams.Builder()
                                .setAspectRatio(rational)
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                                builder.setAutoEnterEnabled(true)
                            }
                            val entered = enterPictureInPictureMode(builder.build())
                            result.success(entered)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    } else {
                        result.success(false)
                    }
                }
                "startBackgroundService" -> {
                    TapSendService.setRunInBackgroundPref(this, true)
                    if (TapSendService.shouldRunForegroundNow(this)) {
                        TapSendService.start(this)
                    }
                    result.success(true)
                }
                "stopBackgroundService" -> {
                    TapSendService.setRunInBackgroundPref(this, false)
                    TapSendService.stop(this)
                    result.success(true)
                }
                "stopBackgroundServiceIfIdle" -> {
                    TapSendService.stopIfIdle(this)
                    result.success(true)
                }
                "setBleMeshPersistent" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: false
                    TapSendService.setBleMeshPersistentEnabled(this, enabled)
                    if (enabled) {
                        BleWakeManager.ensureBackgroundScanRegistered(applicationContext)
                        if (TapSendService.shouldRunForegroundNow(this)) {
                            TapSendService.start(this)
                        }
                    } else {
                        TapSendService.stopIfIdle(this)
                    }
                    result.success(true)
                }
                "setTransferActive" -> {
                    val active = call.argument<Boolean>("active") ?: false
                    TapSendService.hasOngoingTransfer = active
                    if (active) {
                        if (TapSendService.shouldRunForegroundNow(this)) {
                            TapSendService.start(this)
                        }
                    } else {
                        TapSendService.stopIfIdle(this)
                    }
                    result.success(true)
                }
                "getDeviceName" -> {
                    try {
                        var modelName: String? = null
                        val rawModel = android.os.Build.MODEL ?: ""
                        val manufacturer = android.os.Build.MANUFACTURER ?: ""

                        // 1. Check system properties for specific OEM marketing release names
                        try {
                            val sysProp = Class.forName("android.os.SystemProperties")
                            val getMethod = sysProp.getMethod("get", String::class.java)

                            val vivoName = getMethod.invoke(null, "ro.vivo.product.release.name") as? String
                            if (!vivoName.isNullOrBlank()) {
                                modelName = vivoName
                            }

                            if (modelName.isNullOrBlank()) {
                                val marketName = getMethod.invoke(null, "ro.product.marketname") as? String
                                if (!marketName.isNullOrBlank()) {
                                    modelName = marketName
                                }
                            }

                            if (modelName.isNullOrBlank()) {
                                val oppoName = getMethod.invoke(null, "ro.oppo.market.name") as? String
                                if (!oppoName.isNullOrBlank()) {
                                    modelName = oppoName
                                }
                            }
                        } catch (_: Exception) {}

                        // 2. Direct map for known internal model codes
                        if (modelName.isNullOrBlank() || modelName == "I2221" || modelName == "23043RP34I") {
                            modelName = when {
                                rawModel == "I2221" || rawModel.contains("PD2352") -> "iQOO Neo 10R"
                                rawModel == "23043RP34I" || rawModel.contains("pipa") -> "Xiaomi Pad 6"
                                else -> null
                            }
                        }

                        // 3. Check Settings.Global device_name if valid model name
                        if (modelName.isNullOrBlank()) {
                            try {
                                val gName = android.provider.Settings.Global.getString(contentResolver, "device_name")
                                if (!gName.isNullOrBlank() && gName != "I2221" && gName != "23043RP34I" && gName != "Android" && !gName.contains("'")) {
                                    modelName = gName
                                }
                            } catch (_: Exception) {}
                        }

                        // 4. Default to Manufacturer + Model name (e.g. "Xiaomi Pad 6", "iQOO Neo 10R", "Samsung Galaxy S23")
                        if (modelName.isNullOrBlank()) {
                            if (rawModel.isNotBlank()) {
                                val mfgCap = manufacturer.trim().replaceFirstChar { if (it.isLowerCase()) it.titlecase() else it.toString() }
                                modelName = if (rawModel.lowercase().startsWith(mfgCap.lowercase())) {
                                    rawModel
                                } else {
                                    "$mfgCap $rawModel"
                                }
                            }
                        }

                        android.util.Log.i("TapSend", "getDeviceName -> resolved model='$modelName' rawModel='$rawModel'")
                        result.success(if (!modelName.isNullOrBlank()) modelName else "Android Device")
                    } catch (e: Exception) {
                        val rawModel = android.os.Build.MODEL ?: ""
                        val fallback = if (rawModel == "I2221") "iQOO Neo 10R" else if (rawModel == "23043RP34I") "Xiaomi Pad 6" else rawModel
                        result.success(if (fallback.isNotEmpty()) fallback else "Android Device")
                    }
                }
                "getOsDeviceName" -> {
                    try {
                        var osName: String? = null
                        fun isValidOsName(candidate: String?): Boolean {
                            val trimmed = candidate?.trim() ?: return false
                            if (trimmed.isEmpty()) return false
                            val lower = trimmed.lowercase()
                            return lower != "android" && lower != "localhost" && lower != "unknown"
                        }
                        try {
                            val gName = android.provider.Settings.Global.getString(contentResolver, "device_name")
                            if (isValidOsName(gName)) osName = gName!!.trim()
                        } catch (_: Exception) {}
                        if (osName.isNullOrBlank()) {
                            try {
                                val sName = android.provider.Settings.Secure.getString(contentResolver, "bluetooth_name")
                                if (isValidOsName(sName)) osName = sName!!.trim()
                            } catch (_: Exception) {}
                        }
                        if (osName.isNullOrBlank()) {
                            try {
                                val hasBtConnect = if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.S) {
                                    androidx.core.content.ContextCompat.checkSelfPermission(
                                        this,
                                        android.Manifest.permission.BLUETOOTH_CONNECT
                                    ) == android.content.pm.PackageManager.PERMISSION_GRANTED
                                } else {
                                    true
                                }
                                if (hasBtConnect) {
                                    @Suppress("DEPRECATION")
                                    val btName = android.bluetooth.BluetoothAdapter.getDefaultAdapter()?.name
                                    if (isValidOsName(btName)) osName = btName!!.trim()
                                }
                            } catch (_: Exception) {}
                        }
                        if (osName.isNullOrBlank()) {
                            val rawModel = android.os.Build.MODEL ?: ""
                            if (isValidOsName(rawModel)) osName = rawModel.trim()
                        }
                        result.success(osName ?: "")
                    } catch (_: Exception) {
                        result.success("")
                    }
                }
                "startBluetoothDiscovery" -> {
                    try {
                        val bt = android.bluetooth.BluetoothAdapter.getDefaultAdapter()
                        if (bt != null && bt.isEnabled) {
                            if (bt.isDiscovering) bt.cancelDiscovery()
                            bt.startDiscovery()
                        }
                        result.success(true)
                    } catch (_: Exception) {
                        result.success(false)
                    }
                }
                "getBondedDevices" -> {
                    try {
                        val bt = android.bluetooth.BluetoothAdapter.getDefaultAdapter()
                        val list = mutableListOf<Map<String, String>>()
                        val seen = mutableSetOf<String>()
                        val bonded = bt?.bondedDevices
                        if (bonded != null) {
                            for (dev in bonded) {
                                val devName = dev.name ?: ""
                                val devClass = when (dev.bluetoothClass?.majorDeviceClass) {
                                    android.bluetooth.BluetoothClass.Device.Major.COMPUTER -> "desktop"
                                    android.bluetooth.BluetoothClass.Device.Major.PHONE -> "phone"
                                    android.bluetooth.BluetoothClass.Device.Major.WEARABLE -> "watch"
                                    android.bluetooth.BluetoothClass.Device.Major.AUDIO_VIDEO -> "audio"
                                    android.bluetooth.BluetoothClass.Device.Major.NETWORKING -> "network"
                                    else -> if (devName.lowercase().contains("watch")) "watch" else "other"
                                }
                                if (devName.isNotEmpty() && seen.add(devName)) {
                                    list.add(mapOf("name" to devName, "type" to devClass))
                                }
                            }
                        }
                        for ((devName, data) in discoveredBtDevices) {
                            if (seen.add(devName)) {
                                list.add(data)
                            }
                        }
                        result.success(list)
                    } catch (_: Exception) {
                        result.success(emptyList<Map<String, String>>())
                    }
                }
                "getCameraFpsCaps" -> {
                    val wantFront = call.argument<Boolean>("isFront") ?: true
                    val cameraName = call.argument<String>("cameraName")?.trim().orEmpty()
                    try {
                        val cm = getSystemService(Context.CAMERA_SERVICE) as? android.hardware.camera2.CameraManager
                        val targetFacing = if (wantFront) {
                            android.hardware.camera2.CameraCharacteristics.LENS_FACING_FRONT
                        } else {
                            android.hardware.camera2.CameraCharacteristics.LENS_FACING_BACK
                        }
                        var chosenId: String? = null
                        val ids = cm?.cameraIdList ?: emptyArray()
                        if (cameraName.isNotEmpty() && ids.contains(cameraName)) {
                            chosenId = cameraName
                        } else {
                            for (id in ids) {
                                val chars = cm?.getCameraCharacteristics(id) ?: continue
                                if (chars.get(android.hardware.camera2.CameraCharacteristics.LENS_FACING) == targetFacing) {
                                    chosenId = id
                                    break
                                }
                            }
                        }
                        var maxFps = 0
                        val exactSet = linkedSetOf<Int>()
                        if (chosenId != null && cm != null) {
                            val ranges = cm.getCameraCharacteristics(chosenId)
                                .get(android.hardware.camera2.CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES)
                            if (ranges != null) {
                                for (r in ranges) {
                                    if (r.upper > maxFps) maxFps = r.upper
                                    if (r.lower == r.upper) exactSet.add(r.upper)
                                }
                            }
                        }
                        result.success(
                            mapOf(
                                "maxFps" to maxFps,
                                "supportedExactFps" to exactSet.toList().sorted(),
                            )
                        )
                    } catch (_: Exception) {
                        result.success(
                            mapOf(
                                "maxFps" to 0,
                                "supportedExactFps" to emptyList<Int>(),
                            )
                        )
                    }
                }
                "compressYuvToJpeg" -> {
                    try {
                        val yBytes = call.argument<ByteArray>("y") ?: ByteArray(0)
                        val uBytes = call.argument<ByteArray>("u") ?: ByteArray(0)
                        val vBytes = call.argument<ByteArray>("v") ?: ByteArray(0)
                        val width = call.argument<Int>("width") ?: 0
                        val height = call.argument<Int>("height") ?: 0
                        val yRowStride = call.argument<Int>("yRowStride") ?: width
                        val uvRowStride = call.argument<Int>("uvRowStride") ?: width
                        val uvPixelStride = call.argument<Int>("uvPixelStride") ?: 1
                        val quality = call.argument<Int>("quality") ?: 75
                        val sensorOrientation = call.argument<Int>("sensorOrientation") ?: 0
                        val isFront = call.argument<Boolean>("isFront") ?: false

                        if (width <= 0 || height <= 0 || yBytes.isEmpty()) {
                            result.success(null)
                            return@setMethodCallHandler
                        }

                        val rotation = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                            display?.rotation ?: Surface.ROTATION_0
                        } else {
                            @Suppress("DEPRECATION")
                            windowManager.defaultDisplay.rotation
                        }
                        val deviceRotation = when (rotation) {
                            Surface.ROTATION_90 -> 90
                            Surface.ROTATION_180 -> 180
                            Surface.ROTATION_270 -> 270
                            else -> 0
                        }

                        // Android Camera2/CameraX official sensor-to-display upright rotation:
                        // Back camera faces away from user -> (sensorOrientation - deviceRotation + 360) % 360
                        // Front camera faces user -> (sensorOrientation + deviceRotation) % 360
                        val rotationDegrees = if (isFront) {
                            (sensorOrientation + deviceRotation) % 360
                        } else {
                            (sensorOrientation - deviceRotation + 360) % 360
                        }
                        val quarterTurns = ((rotationDegrees / 90) % 4 + 4) % 4

                        videoEncoderExecutor.execute {
                            try {
                                val requiredSize = width * height * 3 / 2
                                val ySize = width * height
                                val uvSize = requiredSize - ySize
                                var nv21 = threadLocalNv21.get() ?: ByteArray(0)
                                if (nv21.size < requiredSize) {
                                    nv21 = ByteArray(requiredSize)
                                    threadLocalNv21.set(nv21)
                                }
                                if (denoisedVideoNv21.size < requiredSize) {
                                    denoisedVideoNv21 = ByteArray(requiredSize)
                                }
                                if (prevVideoY.size < ySize) prevVideoY = ByteArray(ySize)
                                if (prevVideoUv.size < uvSize) prevVideoUv = ByteArray(uvSize)

                                // 1. Fast DMA Block Copy for Y plane
                                if (yRowStride == width && yBytes.size >= ySize) {
                                    System.arraycopy(yBytes, 0, nv21, 0, ySize)
                                } else {
                                    var destPos = 0
                                    for (row in 0 until height) {
                                        val srcPos = row * yRowStride
                                        val len = minOf(width, yBytes.size - srcPos)
                                        if (len > 0) {
                                            System.arraycopy(yBytes, srcPos, nv21, destPos, len)
                                        }
                                        destPos += width
                                    }
                                }

                                // 2. Safe VU (NV21) chroma pack across aliased semi-planar, unaliased stride-2, and planar I420 SoCs
                                val chromaHeight = height / 2
                                val chromaWidth = width / 2
                                val uvTotalBytes = width * chromaHeight
                                val midOff = (chromaHeight / 2) * uvRowStride
                                val isAliasedNv21 = uvPixelStride == 2 &&
                                    vBytes.size >= uvTotalBytes &&
                                    uBytes.size >= uvTotalBytes - 1 &&
                                    vBytes.size > 3 &&
                                    vBytes[1] == uBytes[0] &&
                                    (width < 4 || vBytes[3] == uBytes[2]) &&
                                    (midOff + 1 >= vBytes.size || midOff >= uBytes.size || vBytes[midOff + 1] == uBytes[midOff])

                                if (isAliasedNv21) {
                                    if (uvRowStride == width) {
                                        val copyLen = minOf(vBytes.size, uvTotalBytes)
                                        if (copyLen > 0) {
                                            System.arraycopy(vBytes, 0, nv21, ySize, copyLen)
                                        }
                                        if (copyLen < uvTotalBytes && uBytes.isNotEmpty()) {
                                            nv21[ySize + copyLen] = uBytes[uBytes.size - 1]
                                        }
                                    } else {
                                        var destPos = ySize
                                        for (row in 0 until chromaHeight) {
                                            val srcPos = row * uvRowStride
                                            val len = minOf(width, vBytes.size - srcPos)
                                            if (len > 0) {
                                                System.arraycopy(vBytes, srcPos, nv21, destPos, len)
                                            }
                                            destPos += width
                                        }
                                    }
                                } else {
                                    // Works uniformly for both unaliased uvPixelStride == 2 and planar I420 uvPixelStride == 1
                                    var pos = ySize
                                    val uPlaneSize = uBytes.size
                                    val vPlaneSize = vBytes.size
                                    val minUvSize = minOf(uPlaneSize, vPlaneSize)
                                    val safePixelStride = uvPixelStride.coerceAtLeast(1)
                                    val nv21Limit = nv21.size - 1
                                    for (row in 0 until chromaHeight) {
                                        val rowOffset = row * uvRowStride
                                        val maxColByUv = if (rowOffset >= minUvSize) 0 else {
                                            minOf(chromaWidth, ((minUvSize - 1 - rowOffset) / safePixelStride) + 1)
                                        }
                                        val maxColByDst = if (pos >= nv21Limit) 0 else {
                                            minOf(maxColByUv, (nv21Limit - pos) / 2)
                                        }
                                        var idx = rowOffset
                                        for (col in 0 until maxColByDst) {
                                            nv21[pos++] = vBytes[idx]
                                            nv21[pos++] = uBytes[idx]
                                            idx += safePixelStride
                                        }
                                    }
                                }

                                // 3. Motion-adaptive temporal + bilateral-clamped spatial NV21 denoiser.
                                // Runs strictly serially on videoEncoderExecutor -> zero races, strictly in-order frames.
                                val tStartNs = System.nanoTime()
                                if (width != prevVideoW || height != prevVideoH ||
                                    isFront != prevVideoFront ||
                                    (tStartNs - prevVideoFrameNs) > 500_000_000L
                                ) {
                                    hasPrevVideoFrame = false
                                    prevVideoW = width
                                    prevVideoH = height
                                    prevVideoFront = isFront
                                }
                                prevVideoFrameNs = tStartNs

                                val prevY = prevVideoY
                                val prevUv = prevVideoUv
                                val outNv21 = denoisedVideoNv21
                                if (width >= 4 && height >= 4) {
                                    if (!hasPrevVideoFrame) {
                                        System.arraycopy(nv21, 0, prevY, 0, ySize)
                                        System.arraycopy(nv21, ySize, prevUv, 0, uvSize)
                                        hasPrevVideoFrame = true
                                    } else {
                                        var i = 0
                                        while (i < ySize) {
                                            val cur = nv21[i].toInt() and 0xFF
                                            val prv = prevY[i].toInt() and 0xFF
                                            val d = cur - prv
                                            val ad = if (d < 0) -d else d
                                            prevY[i] = when {
                                                ad <= 6 -> ((prv * 5 + cur * 3 + 4) shr 3).toByte()
                                                ad <= 12 -> ((prv + cur + 1) shr 1).toByte()
                                                ad <= 18 -> ((prv + cur * 3 + 2) shr 2).toByte()
                                                else -> cur.toByte()
                                            }
                                            i++
                                        }
                                        var j = 0
                                        while (j < uvSize) {
                                            val cur = nv21[ySize + j].toInt() and 0xFF
                                            val prv = prevUv[j].toInt() and 0xFF
                                            val d = cur - prv
                                            val ad = if (d < 0) -d else d
                                            prevUv[j] = when {
                                                ad <= 10 -> ((prv * 5 + cur * 3 + 4) shr 3).toByte()
                                                ad <= 20 -> ((prv + cur + 1) shr 1).toByte()
                                                else -> cur.toByte()
                                            }
                                            j++
                                        }
                                    }

                                    // Bilateral-clamped 5-tap Y spatial smooth (preserves edges while clearing indoor grain)
                                    System.arraycopy(prevY, 0, outNv21, 0, width)
                                    val lastYRow = (height - 1) * width
                                    System.arraycopy(prevY, lastYRow, outNv21, lastYRow, width)
                                    val lumaThr = 12
                                    for (y in 1 until height - 1) {
                                        val rowOff = y * width
                                        val upOff = rowOff - width
                                        val dnOff = rowOff + width
                                        outNv21[rowOff] = prevY[rowOff]
                                        outNv21[rowOff + width - 1] = prevY[rowOff + width - 1]
                                        for (x in 1 until width - 1) {
                                            val idx = rowOff + x
                                            val c = prevY[idx].toInt() and 0xFF
                                            var l = prevY[idx - 1].toInt() and 0xFF
                                            var r = prevY[idx + 1].toInt() and 0xFF
                                            var u = prevY[upOff + x].toInt() and 0xFF
                                            var d = prevY[dnOff + x].toInt() and 0xFF
                                            val dl = l - c
                                            val dr = r - c
                                            val du = u - c
                                            val dd = d - c
                                            if ((if (dl < 0) -dl else dl) > lumaThr) l = c
                                            if ((if (dr < 0) -dr else dr) > lumaThr) r = c
                                            if ((if (du < 0) -du else du) > lumaThr) u = c
                                            if ((if (dd < 0) -dd else dd) > lumaThr) d = c
                                            outNv21[idx] = ((c * 4 + l + r + u + d + 4) shr 3).toByte()
                                        }
                                    }

                                    // Bilateral-clamped 5-tap UV chroma smooth (step=2 keeps V and U separated)
                                    val uvRowBytes = width
                                    System.arraycopy(prevUv, 0, outNv21, ySize, uvRowBytes)
                                    val lastUvRow = (chromaHeight - 1) * uvRowBytes
                                    System.arraycopy(prevUv, lastUvRow, outNv21, ySize + lastUvRow, uvRowBytes)
                                    val chromaThr = 14
                                    for (cy in 1 until chromaHeight - 1) {
                                        val rowOff = cy * uvRowBytes
                                        val upOff = rowOff - uvRowBytes
                                        val dnOff = rowOff + uvRowBytes
                                        val dstBase = ySize + rowOff
                                        outNv21[dstBase] = prevUv[rowOff]
                                        outNv21[dstBase + 1] = prevUv[rowOff + 1]
                                        outNv21[dstBase + uvRowBytes - 2] = prevUv[rowOff + uvRowBytes - 2]
                                        outNv21[dstBase + uvRowBytes - 1] = prevUv[rowOff + uvRowBytes - 1]
                                        for (cx in 2 until uvRowBytes - 2) {
                                            val idx = rowOff + cx
                                            val c = prevUv[idx].toInt() and 0xFF
                                            var l = prevUv[idx - 2].toInt() and 0xFF
                                            var r = prevUv[idx + 2].toInt() and 0xFF
                                            var u = prevUv[upOff + cx].toInt() and 0xFF
                                            var d = prevUv[dnOff + cx].toInt() and 0xFF
                                            val dl = l - c
                                            val dr = r - c
                                            val du = u - c
                                            val dd = d - c
                                            if ((if (dl < 0) -dl else dl) > chromaThr) l = c
                                            if ((if (dr < 0) -dr else dr) > chromaThr) r = c
                                            if ((if (du < 0) -du else du) > chromaThr) u = c
                                            if ((if (dd < 0) -dd else dd) > chromaThr) d = c
                                            outNv21[ySize + idx] = ((c * 4 + l + r + u + d + 4) shr 3).toByte()
                                        }
                                    }
                                } else {
                                    System.arraycopy(nv21, 0, outNv21, 0, requiredSize)
                                }
                                val tDenoiseDoneNs = System.nanoTime()

                                val safeQuality = quality.coerceIn(60, 95)
                                val yuvImage = YuvImage(outNv21, ImageFormat.NV21, width, height, null)
                                val out = ByteArrayOutputStream((requiredSize / 6).coerceAtLeast(32768))
                                // Prepend 4-byte protocol header: [0x56 ('V'), 0x46 ('F'), quarterTurns, isFront ? 1 : 0]
                                out.write(0x56)
                                out.write(0x46)
                                out.write(quarterTurns)
                                out.write(if (isFront) 1 else 0)
                                yuvImage.compressToJpeg(Rect(0, 0, width, height), safeQuality, out)
                                val packet = out.toByteArray()
                                val tDoneNs = System.nanoTime()
                                encodedVideoFrameCount++
                                if (encodedVideoFrameCount % 60 == 1) {
                                    android.util.Log.d(
                                        "TapSendVideo",
                                        "${width}x$height q=$safeQuality denoiseMs=${(tDenoiseDoneNs - tStartNs) / 1_000_000} jpegMs=${(tDoneNs - tDenoiseDoneNs) / 1_000_000} bytes=${packet.size}"
                                    )
                                }
                                runOnUiThread {
                                    result.success(packet)
                                }
                            } catch (e: Exception) {
                                runOnUiThread {
                                    result.error("COMPRESS_ERROR", e.message, null)
                                }
                            }
                        }
                    } catch (e: Exception) {
                        result.error("COMPRESS_ERROR", e.message, null)
                    }
                }
                "enableMaxRefreshRate" -> {
                    val rate = enableMaximumRefreshRate()
                    result.success(rate)
                }
                "getArpNeighbors" -> {
                    compressionExecutor.execute {
                        val neighbors = mutableMapOf<String, String>()
                        for (row in NativeNetworkHelper.getArpNeighborsDetailed(null)) {
                            val ip = row["ip"] ?: continue
                            val mac = row["mac"] ?: continue
                            val state = row["state"] ?: ""
                            if (mac.isNotEmpty() && state != "FAILED" && state != "INCOMPLETE") {
                                neighbors[ip] = mac
                            }
                        }
                        runOnUiThread { result.success(neighbors) }
                    }
                }
                "getArpNeighborsDetailed" -> {
                    val iface = call.argument<String>("iface")
                    compressionExecutor.execute {
                        val rows = NativeNetworkHelper.getArpNeighborsDetailed(iface)
                        runOnUiThread { result.success(rows) }
                    }
                }
                "getWifiNetworkInfo" -> {
                    compressionExecutor.execute {
                        val info = NativeNetworkHelper.getWifiNetworkInfo(applicationContext)
                        runOnUiThread { result.success(info) }
                    }
                }
                "probeSubnetHosts" -> {
                    val rawIps = call.argument<List<Any?>>("ips") ?: emptyList()
                    val ips = rawIps.mapNotNull { it?.toString() }
                    val port = call.argument<Int>("port") ?: 45456
                    val beaconPort = call.argument<Int>("beaconPort") ?: 45455
                    val timeoutMs = call.argument<Int>("timeoutMs") ?: 280
                    val wakeBytes = call.argument<ByteArray>("wakeBytes")
                    val iface = call.argument<String>("iface")
                    compressionExecutor.execute {
                        val res = NativeNetworkHelper.probeSubnetHosts(
                            ips = ips,
                            tapSendPort = port,
                            beaconPort = beaconPort,
                            timeoutMs = timeoutMs,
                            wakeBytes = wakeBytes,
                            allowedIface = iface,
                        )
                        runOnUiThread { result.success(res) }
                    }
                }
                "registerBleWake" -> {
                    val deviceId = call.argument<String>("deviceId") ?: ""
                    val deviceName = call.argument<String>("deviceName") ?: ""
                    val httpPort = call.argument<Int>("httpPort") ?: 45456
                    val rawPeers = call.argument<Map<Any?, Any?>>("peers")
                    val peersMap = rawPeers?.entries?.mapNotNull { (k, v) ->
                        val ks = k?.toString()
                        val vs = v?.toString()
                        if (ks != null && vs != null) ks to vs else null
                    }?.toMap()
                    val registered = BleWakeManager.registerWakeConfig(
                        applicationContext,
                        deviceId,
                        deviceName,
                        httpPort,
                        peersMap,
                    )
                    result.success(registered)
                }
                "unregisterBleWake" -> {
                    BleWakeManager.setWakeEnabled(applicationContext, false)
                    result.success(true)
                }
                "sendBleWakePulse" -> {
                    val targetPeerId = call.argument<String>("targetPeerId") ?: ""
                    val kindInt = call.argument<Int>("kind") ?: 1
                    val senderIp = call.argument<String>("senderIp") ?: ""
                    val senderPort = call.argument<Int>("senderPort") ?: 45456
                    val durationMs = (call.argument<Int>("durationMs") ?: 2200).toLong()
                    val ok = BleWakeManager.sendWakePulse(
                        applicationContext,
                        targetPeerId = targetPeerId,
                        kind = kindInt.toByte(),
                        senderIp = senderIp,
                        senderPort = senderPort,
                        durationMs = durationMs,
                    )
                    result.success(ok)
                }
                "consumePendingWakeLaunch" -> {
                    captureWakeIntentExtras(intent)
                    result.success(BleWakeManager.consumePendingWakeLaunch(applicationContext))
                }
                "cancelWakeCallNotifications" -> {
                    try {
                        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                        nm?.cancel(BleWakeReceiver.CALL_NOTIFICATION_ID)
                        nm?.cancel(9998)
                        result.success(true)
                    } catch (_: Exception) {
                        result.success(false)
                    }
                }
                "consumeCachedWakeMessages" -> {
                    compressionExecutor.execute {
                        val msgs = BleWakeManager.consumeCachedWakeMessages(applicationContext)
                        runOnUiThread { result.success(msgs) }
                    }
                }
                "getAvailableStorageBytes" -> {
                    val rawPath = call.argument<String>("path")?.trim() ?: ""
                    try {
                        var dir = if (rawPath.isNotEmpty()) java.io.File(rawPath) else filesDir
                        while (!dir.exists() && dir.parentFile != null) {
                            dir = dir.parentFile!!
                        }
                        val stat = android.os.StatFs(dir.absolutePath)
                        result.success(stat.availableBytes)
                    } catch (_: Exception) {
                        result.success(null)
                    }
                }
                "updateHomeWidget" -> {
                    try {
                        val statusText = call.argument<String>("statusText") ?: "Ready · Wi-Fi & BLE"
                        val peerCount = call.argument<Int>("peerCount") ?: 0
                        val wifiConnected = call.argument<Boolean>("wifiConnected") ?: false
                        TapSendWidgetProvider.saveStateAndRefresh(
                            applicationContext,
                            statusText,
                            peerCount,
                            wifiConnected,
                        )
                        result.success(true)
                    } catch (_: Exception) {
                        result.success(false)
                    }
                }
                "consumePendingWidgetAction" -> {
                    val prefs = getSharedPreferences(TapSendWidgetProvider.PREFS_NAME, Context.MODE_PRIVATE)
                    val action = prefs.getString(TapSendWidgetProvider.KEY_PENDING_ACTION, null)
                    if (!action.isNullOrEmpty()) {
                        prefs.edit().remove(TapSendWidgetProvider.KEY_PENDING_ACTION).apply()
                        result.success(action)
                    } else {
                        result.success(null)
                    }
                }
                "getWifiSsid" -> {
                    try {
                        val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? android.net.wifi.WifiManager
                        val info = wm?.connectionInfo
                        var rawSsid = info?.ssid?.replace("\"", "")?.trim() ?: ""
                        if (rawSsid.isEmpty() || rawSsid == "<unknown ssid>") {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                                val cm = applicationContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? android.net.ConnectivityManager
                                val network = cm?.activeNetwork
                                val caps = cm?.getNetworkCapabilities(network)
                                val tInfo = caps?.transportInfo as? android.net.wifi.WifiInfo
                                val capSsid = tInfo?.ssid?.replace("\"", "")?.trim() ?: ""
                                if (capSsid.isNotEmpty() && capSsid != "<unknown ssid>") {
                                    rawSsid = capSsid
                                }
                            }
                        }
                        if (rawSsid.isNotEmpty() && rawSsid != "<unknown ssid>") {
                            result.success(rawSsid)
                        } else {
                            result.success("")
                        }
                    } catch (e: Exception) {
                        result.success("")
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun isDummyBluetoothDevice(dev: AudioDeviceInfo): Boolean {
        val model = Build.MODEL ?: ""
        val nameStr = dev.productName?.toString()?.trim() ?: ""

        return nameStr.equals(model, ignoreCase = true) ||
               nameStr.equals("I2221", ignoreCase = true) ||
               nameStr.equals("23043RP34I", ignoreCase = true) ||
               nameStr.equals("Android Device", ignoreCase = true)
    }

    private fun isBluetoothDevice(dev: AudioDeviceInfo): Boolean {
        return dev.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
               dev.type == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP ||
               (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && dev.type == AudioDeviceInfo.TYPE_BLE_HEADSET) ||
               (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && dev.type == AudioDeviceInfo.TYPE_BLE_SPEAKER) ||
               (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P && dev.type == AudioDeviceInfo.TYPE_HEARING_AID)
    }

    private fun isBluetoothAudioConnected(): Boolean {
        return try {
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val commDevices = audioManager.availableCommunicationDevices
                if (commDevices.any { dev -> isBluetoothDevice(dev) && !isDummyBluetoothDevice(dev) }) {
                    return true
                }
            }
            val connectedOutputs = audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
            connectedOutputs.any { dev -> isBluetoothDevice(dev) && !isDummyBluetoothDevice(dev) }
        } catch (_: Exception) {
            false
        }
    }

    private fun getAvailableAudioOutputs(): List<Map<String, Any>> {
        val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        val list = mutableListOf<Map<String, Any>>()
        val btConnected = isBluetoothAudioConnected()

        if (!btConnected && currentAudioRoute == "bluetooth") {
            currentAudioRoute = "speaker"
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            var hasBluetooth = false
            var hasWired = false
            var hasEarpiece = false
            var hasSpeaker = false

            for (dev in audioManager.availableCommunicationDevices) {
                if (isBluetoothDevice(dev)) {
                    if (!isDummyBluetoothDevice(dev) && !hasBluetooth) {
                        hasBluetooth = true
                        val name = dev.productName?.toString()?.takeIf { it.isNotBlank() } ?: "Bluetooth Earphones"
                        val isActive = currentAudioRoute == "bluetooth"
                        list.add(mapOf(
                            "id" to "bluetooth",
                            "name" to name,
                            "type" to "bluetooth",
                            "isActive" to isActive
                        ))
                    }
                } else {
                    when (dev.type) {
                        AudioDeviceInfo.TYPE_WIRED_HEADSET,
                        AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
                        AudioDeviceInfo.TYPE_USB_HEADSET,
                        AudioDeviceInfo.TYPE_USB_DEVICE -> {
                            if (!hasWired) {
                                hasWired = true
                                val name = dev.productName?.toString()?.takeIf { it.isNotBlank() } ?: "Wired Headphones"
                                val isActive = currentAudioRoute == "wired"
                                list.add(mapOf(
                                    "id" to "wired",
                                    "name" to name,
                                    "type" to "wired",
                                    "isActive" to isActive
                                ))
                            }
                        }
                        AudioDeviceInfo.TYPE_BUILTIN_EARPIECE -> {
                            if (!hasEarpiece) {
                                hasEarpiece = true
                                val isActive = currentAudioRoute == "earpiece"
                                list.add(mapOf(
                                    "id" to "earpiece",
                                    "name" to "Phone Earpiece",
                                    "type" to "earpiece",
                                    "isActive" to isActive
                                ))
                            }
                        }
                        AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> {
                            if (!hasSpeaker) {
                                hasSpeaker = true
                                val isActive = currentAudioRoute == "speaker"
                                list.add(mapOf(
                                    "id" to "speaker",
                                    "name" to "Speaker",
                                    "type" to "speaker",
                                    "isActive" to isActive
                                ))
                            }
                        }
                    }
                }
            }

            if (!hasBluetooth && btConnected) {
                val btDev = audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS).firstOrNull {
                    isBluetoothDevice(it) && !isDummyBluetoothDevice(it)
                }
                val name = btDev?.productName?.toString()?.takeIf { it.isNotBlank() } ?: "Bluetooth Earphones"
                list.add(0, mapOf(
                    "id" to "bluetooth",
                    "name" to name,
                    "type" to "bluetooth",
                    "isActive" to (currentAudioRoute == "bluetooth")
                ))
            }

            if (!hasSpeaker) {
                list.add(mapOf(
                    "id" to "speaker",
                    "name" to "Speaker",
                    "type" to "speaker",
                    "isActive" to (currentAudioRoute == "speaker")
                ))
            }
        } else {
            @Suppress("DEPRECATION")
            if (audioManager.isWiredHeadsetOn) {
                list.add(mapOf(
                    "id" to "wired",
                    "name" to "Wired Headphones",
                    "type" to "wired",
                    "isActive" to (currentAudioRoute == "wired")
                ))
            }
            if (btConnected || audioManager.isBluetoothScoOn) {
                list.add(mapOf(
                    "id" to "bluetooth",
                    "name" to "Bluetooth Earphones",
                    "type" to "bluetooth",
                    "isActive" to (currentAudioRoute == "bluetooth")
                ))
            }
            val hasEarpiece = packageManager.hasSystemFeature(PackageManager.FEATURE_TELEPHONY)
            if (hasEarpiece) {
                list.add(mapOf(
                    "id" to "earpiece",
                    "name" to "Phone Earpiece",
                    "type" to "earpiece",
                    "isActive" to (currentAudioRoute == "earpiece")
                ))
            }
            list.add(mapOf(
                "id" to "speaker",
                "name" to "Speaker",
                "type" to "speaker",
                "isActive" to (currentAudioRoute == "speaker")
            ))
        }

        return list
    }

    private fun setAudioOutputDevice(type: String): Boolean {
        if (!isSwitchingAudioRoute.compareAndSet(false, true)) {
            pendingAudioRoute = type
            return true
        }
        try {
            pendingAudioRoute = null
            currentAudioRoute = type
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            if (audioManager.mode != AudioManager.MODE_IN_COMMUNICATION) {
                audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
            }

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                when (type) {
                    "bluetooth" -> {
                        val bt = audioManager.availableCommunicationDevices.firstOrNull { dev ->
                            isBluetoothDevice(dev) && !isDummyBluetoothDevice(dev)
                        }
                        if (bt != null) {
                            audioManager.setCommunicationDevice(bt)
                            audioManager.isSpeakerphoneOn = false
                        } else {
                            audioManager.clearCommunicationDevice()
                            audioManager.isSpeakerphoneOn = false
                        }
                    }
                    "wired" -> {
                        val wired = audioManager.availableCommunicationDevices.firstOrNull {
                            it.type == AudioDeviceInfo.TYPE_WIRED_HEADSET ||
                            it.type == AudioDeviceInfo.TYPE_WIRED_HEADPHONES ||
                            it.type == AudioDeviceInfo.TYPE_USB_HEADSET ||
                            it.type == AudioDeviceInfo.TYPE_USB_DEVICE
                        }
                        if (wired != null) {
                            audioManager.setCommunicationDevice(wired)
                        } else {
                            audioManager.clearCommunicationDevice()
                        }
                        audioManager.isSpeakerphoneOn = false
                    }
                    "earpiece" -> {
                        val earpiece = audioManager.availableCommunicationDevices.firstOrNull {
                            it.type == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE
                        }
                        if (earpiece != null) {
                            audioManager.setCommunicationDevice(earpiece)
                            audioManager.isSpeakerphoneOn = false
                        } else {
                            // Fallback for tablets or devices without earpiece
                            audioManager.clearCommunicationDevice()
                            audioManager.isSpeakerphoneOn = true
                        }
                    }
                    "speaker" -> {
                        val speaker = audioManager.availableCommunicationDevices.firstOrNull {
                            it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
                        }
                        if (speaker != null) {
                            audioManager.setCommunicationDevice(speaker)
                        } else {
                            audioManager.clearCommunicationDevice()
                        }
                        audioManager.isSpeakerphoneOn = true
                    }
                }
            } else {
                // Fallback for API < 31
                when (type) {
                    "bluetooth" -> {
                        try {
                            audioManager.startBluetoothSco()
                            audioManager.isBluetoothScoOn = true
                        } catch (_: Exception) {}
                        audioManager.isSpeakerphoneOn = false
                    }
                    "speaker" -> {
                        try {
                            audioManager.stopBluetoothSco()
                            audioManager.isBluetoothScoOn = false
                        } catch (_: Exception) {}
                        audioManager.isSpeakerphoneOn = true
                    }
                    "earpiece", "wired" -> {
                        try {
                            audioManager.stopBluetoothSco()
                            audioManager.isBluetoothScoOn = false
                        } catch (_: Exception) {}
                        audioManager.isSpeakerphoneOn = false
                    }
                }
            }
            notifyAudioOutputsChanged()
            return true
        } catch (e: Exception) {
            e.printStackTrace()
            return false
        } finally {
            isSwitchingAudioRoute.set(false)
            val queued = pendingAudioRoute
            pendingAudioRoute = null
            if (queued != null && queued != currentAudioRoute) {
                compressionExecutor.execute { setAudioOutputDevice(queued) }
            }
        }
    }

    private fun registerAudioRoutingListeners() {
        val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager

        if (audioDeviceCallback == null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            audioDeviceCallback = object : AudioDeviceCallback() {
                override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>?) {
                    super.onAudioDevicesAdded(addedDevices)
                    if (isStreamingAudio) {
                        for (dev in addedDevices ?: emptyArray()) {
                            when (dev.type) {
                                AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
                                AudioDeviceInfo.TYPE_BLE_HEADSET,
                                AudioDeviceInfo.TYPE_BLUETOOTH_A2DP -> {
                                    setAudioOutputDevice("bluetooth")
                                    break
                                }
                                AudioDeviceInfo.TYPE_WIRED_HEADSET,
                                AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
                                AudioDeviceInfo.TYPE_USB_HEADSET -> {
                                    setAudioOutputDevice("wired")
                                    break
                                }
                            }
                        }
                    }
                    notifyAudioOutputsChanged()
                }

                override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>?) {
                    super.onAudioDevicesRemoved(removedDevices)
                    if (isStreamingAudio) {
                        val removedActiveRoute = (removedDevices ?: emptyArray()).any { dev ->
                            (currentAudioRoute == "bluetooth" && isBluetoothDevice(dev)) ||
                                (currentAudioRoute == "wired" && (
                                    dev.type == AudioDeviceInfo.TYPE_WIRED_HEADSET ||
                                    dev.type == AudioDeviceInfo.TYPE_WIRED_HEADPHONES ||
                                    dev.type == AudioDeviceInfo.TYPE_USB_HEADSET ||
                                    dev.type == AudioDeviceInfo.TYPE_USB_DEVICE
                                ))
                        }
                        if (removedActiveRoute) {
                            setAudioOutputDevice("speaker")
                        }
                    }
                    notifyAudioOutputsChanged()
                }
            }
            audioManager.registerAudioDeviceCallback(audioDeviceCallback, null)
        }

        if (headsetReceiver == null) {
            try {
                val filter = IntentFilter().apply {
                    addAction(Intent.ACTION_HEADSET_PLUG)
                    addAction(BluetoothHeadset.ACTION_CONNECTION_STATE_CHANGED)
                    addAction(BluetoothA2dp.ACTION_CONNECTION_STATE_CHANGED)
                    addAction(AudioManager.ACTION_SCO_AUDIO_STATE_UPDATED)
                }
                headsetReceiver = object : BroadcastReceiver() {
                    override fun onReceive(context: Context?, intent: Intent?) {
                        val action = intent?.action ?: return
                        if (action == Intent.ACTION_HEADSET_PLUG) {
                            val state = intent.getIntExtra("state", -1)
                            if (state == 1 && isStreamingAudio) {
                                setAudioOutputDevice("wired")
                            } else if (state == 0 && isStreamingAudio && currentAudioRoute == "wired") {
                                setAudioOutputDevice("speaker")
                            }
                        } else if (action == BluetoothHeadset.ACTION_CONNECTION_STATE_CHANGED ||
                                   action == BluetoothA2dp.ACTION_CONNECTION_STATE_CHANGED) {
                            val state = intent.getIntExtra(BluetoothProfile.EXTRA_STATE, BluetoothProfile.STATE_DISCONNECTED)
                            if (state == BluetoothProfile.STATE_CONNECTED && isStreamingAudio) {
                                setAudioOutputDevice("bluetooth")
                            } else if (state == BluetoothProfile.STATE_DISCONNECTED) {
                                if (currentAudioRoute == "bluetooth") {
                                    setAudioOutputDevice("speaker")
                                }
                            }
                        }
                        notifyAudioOutputsChanged()
                    }
                }
                ContextCompat.registerReceiver(this, headsetReceiver, filter, ContextCompat.RECEIVER_NOT_EXPORTED)
            } catch (_: Exception) {}
        }
    }

    private fun notifyAudioOutputsChanged() {
        runOnUiThread {
            try {
                activeMethodChannel?.invokeMethod("onAudioOutputsChanged", getAvailableAudioOutputs())
            } catch (_: Exception) {}
        }
    }

    private fun startAudioStream(targetIp: String, port: Int) {
        synchronized(audioStreamLock) {
            if (isStreamingAudio) return
            if (ContextCompat.checkSelfPermission(this, android.Manifest.permission.RECORD_AUDIO)
                != PackageManager.PERMISSION_GRANTED
            ) {
                return
            }

            // Select highest crisp voice rate supported (48kHz native AudioFlinger -> 24kHz -> 16kHz)
            val candidateRates = intArrayOf(48000, 24000, 16000)
            var sampleRate = 16000
            var minRecBuf = 0
            for (rate in candidateRates) {
                val recBuf = AudioRecord.getMinBufferSize(
                    rate,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT
                )
                val playBuf = AudioTrack.getMinBufferSize(
                    rate,
                    AudioFormat.CHANNEL_OUT_MONO,
                    AudioFormat.ENCODING_PCM_16BIT
                )
                if (recBuf > 0 && playBuf > 0) {
                    sampleRate = rate
                    minRecBuf = recBuf
                    break
                }
            }
            if (minRecBuf <= 0) return

            val srCode: Byte = when (sampleRate) {
                48000 -> 3
                24000 -> 2
                else -> 1
            }

            isStreamingAudio = true

            val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
            audioManager.isMicrophoneMute = false

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                try {
                    val focusAttrs = AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build()
                    val req = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE)
                        .setAudioAttributes(focusAttrs)
                        .setAcceptsDelayedFocusGain(false)
                        .setWillPauseWhenDucked(false)
                        .build()
                    audioFocusRequest = req
                    audioManager.requestAudioFocus(req)
                } catch (_: Exception) {}
            }

            // Auto-route to connected Bluetooth or Wired earphone if available
            val outputs = getAvailableAudioOutputs()
            val hasBluetooth = outputs.any { it["type"] == "bluetooth" }
            val hasWired = outputs.any { it["type"] == "wired" }
            if (hasBluetooth) {
                setAudioOutputDevice("bluetooth")
            } else if (hasWired) {
                setAudioOutputDevice("wired")
            } else {
                setAudioOutputDevice(currentAudioRoute)
            }

            // 10ms PCM frame at 48kHz = 480 samples = 960 bytes (+ 4B header = 964B, zero UDP fragmentation)
            // 20ms at 16kHz = 640 bytes (+ 4B header = 644B)
            val chunkSize = if (sampleRate == 48000) 960 else if (sampleRate == 24000) 960 else 640

            try {
                audioSocket = DatagramSocket(null).apply {
                    reuseAddress = true
                    receiveBufferSize = 65536
                    sendBufferSize = 65536
                    try { trafficClass = 0xB8 } catch (_: Exception) {} // DSCP EF low-latency voice QoS
                    bind(InetSocketAddress(port))
                }
            } catch (_: Exception) {
                try {
                    audioSocket = DatagramSocket().apply {
                        receiveBufferSize = 65536
                        sendBufferSize = 65536
                        try { trafficClass = 0xB8 } catch (_: Exception) {}
                    }
                } catch (_: Exception) {
                    isStreamingAudio = false
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        audioFocusRequest?.let {
                            try { audioManager.abandonAudioFocusRequest(it) } catch (_: Exception) {}
                        }
                        audioFocusRequest = null
                    }
                    try { audioManager.mode = AudioManager.MODE_NORMAL } catch (_: Exception) {}
                    return
                }
            }

            val targetAddress = try {
                InetAddress.getByName(targetIp)
            } catch (_: Exception) {
                try { audioSocket?.close() } catch (_: Exception) {}
                audioSocket = null
                isStreamingAudio = false
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    audioFocusRequest?.let {
                        try { audioManager.abandonAudioFocusRequest(it) } catch (_: Exception) {}
                    }
                    audioFocusRequest = null
                }
                try { audioManager.mode = AudioManager.MODE_NORMAL } catch (_: Exception) {}
                return
            }

            fun buildPlaybackTrack(rate: Int): AudioTrack? {
                val playMin = AudioTrack.getMinBufferSize(
                    rate,
                    AudioFormat.CHANNEL_OUT_MONO,
                    AudioFormat.ENCODING_PCM_16BIT
                )
                if (playMin <= 0) return null
                val attrs = AudioAttributes.Builder()
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                    .build()
                val fmt = AudioFormat.Builder()
                    .setSampleRate(rate)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .build()
                val targetBuf = playMin.coerceAtLeast((rate / 50) * 2 * 3)
                val track = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    AudioTrack.Builder()
                        .setAudioAttributes(attrs)
                        .setAudioFormat(fmt)
                        .setBufferSizeInBytes(targetBuf)
                        .setTransferMode(AudioTrack.MODE_STREAM)
                        .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
                        .build()
                } else {
                    AudioTrack(
                        attrs,
                        fmt,
                        targetBuf,
                        AudioTrack.MODE_STREAM,
                        AudioManager.AUDIO_SESSION_ID_GENERATE
                    )
                }
                if (track.state != AudioTrack.STATE_INITIALIZED) {
                    track.release()
                    return null
                }
                track.play()
                return track
            }

            // 1. Playback Thread: read from UDP port and write to low-latency AudioTrack
            playbackThread = Thread({
                try {
                    android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_URGENT_AUDIO)
                } catch (_: Throwable) {}
                try {
                    var activePlayRate = sampleRate
                    var track = buildPlaybackTrack(activePlayRate) ?: return@Thread
                    audioTrack = track

                    val recvBuffer = ByteArray(2048)
                    val packet = DatagramPacket(recvBuffer, recvBuffer.size)

                    while (isStreamingAudio) {
                        val sock = audioSocket
                        if (sock == null || sock.isClosed) break
                        try {
                            packet.length = recvBuffer.size
                            sock.receive(packet)
                            if (packet.address != targetAddress || packet.length <= 0) continue

                            val data = packet.data
                            var off = packet.offset
                            var len = packet.length
                            var pktRate = 16000
                            if (len >= 4 && data[off] == 0x54.toByte() && data[off + 1] == 0x41.toByte()) {
                                pktRate = when (data[off + 2].toInt()) {
                                    3 -> 48000
                                    2 -> 24000
                                    else -> 16000
                                }
                                off += 4
                                len -= 4
                            }
                            if (len <= 0) continue

                            if (pktRate != activePlayRate) {
                                try {
                                    track.stop()
                                    track.release()
                                } catch (_: Exception) {}
                                val replacement = buildPlaybackTrack(pktRate) ?: return@Thread
                                track = replacement
                                audioTrack = replacement
                                activePlayRate = pktRate
                            }
                            track.write(data, off, len)
                        } catch (_: Exception) {
                            if (!isStreamingAudio || sock.isClosed) break
                            try { Thread.sleep(20L) } catch (_: InterruptedException) { break }
                        }
                    }
                } catch (e: Exception) {
                    e.printStackTrace()
                }
            }, "TapSend-VoiceRx").apply { start() }

            // 2. Recording Thread: try AEC/VOICE_COMMUNICATION first, with safe fallbacks
            // so HyperOS/Android devices never end up with a silently dead microphone.
            recordThread = Thread({
                try {
                    android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_URGENT_AUDIO)
                } catch (_: Throwable) {}
                try {
                    val attempts = listOf(
                        Pair(MediaRecorder.AudioSource.VOICE_COMMUNICATION, sampleRate),
                        Pair(MediaRecorder.AudioSource.VOICE_COMMUNICATION, 16000),
                        Pair(MediaRecorder.AudioSource.MIC, sampleRate),
                        Pair(MediaRecorder.AudioSource.MIC, 16000)
                    ).distinct()

                    var rec: AudioRecord? = null
                    var actualRate = sampleRate
                    var actualChunk = chunkSize
                    for ((src, rate) in attempts) {
                        val minBuf = AudioRecord.getMinBufferSize(
                            rate,
                            AudioFormat.CHANNEL_IN_MONO,
                            AudioFormat.ENCODING_PCM_16BIT
                        )
                        if (minBuf <= 0) continue
                        val candidateChunk = if (rate == 48000 || rate == 24000) 960 else 640
                        val candidate = try {
                            AudioRecord(
                                src,
                                rate,
                                AudioFormat.CHANNEL_IN_MONO,
                                AudioFormat.ENCODING_PCM_16BIT,
                                minBuf.coerceAtLeast(candidateChunk * 4)
                            )
                        } catch (_: Throwable) {
                            null
                        }
                        if (candidate != null && candidate.state == AudioRecord.STATE_INITIALIZED) {
                            rec = candidate
                            actualRate = rate
                            actualChunk = candidateChunk
                            android.util.Log.i("TapSendVoice", "AudioRecord initialized src=$src rate=$rate")
                            break
                        }
                        try { candidate?.release() } catch (_: Exception) {}
                    }

                    val activeRec = rec
                    if (activeRec == null) {
                        android.util.Log.e("TapSendVoice", "All AudioRecord fallback configs failed")
                        return@Thread
                    }
                    audioRecord = activeRec

                    val sessionId = activeRec.audioSessionId
                    if (AcousticEchoCanceler.isAvailable() && sessionId != 0) {
                        echoCanceler = AcousticEchoCanceler.create(sessionId)?.apply { enabled = true }
                    }
                    if (NoiseSuppressor.isAvailable() && sessionId != 0) {
                        noiseSuppressor = NoiseSuppressor.create(sessionId)?.apply { enabled = true }
                    }
                    if (AutomaticGainControl.isAvailable() && sessionId != 0) {
                        autoGainControl = AutomaticGainControl.create(sessionId)?.apply { enabled = true }
                    }

                    activeRec.startRecording()

                    val actualSrCode: Byte = when (actualRate) {
                        48000 -> 3
                        24000 -> 2
                        else -> 1
                    }
                    val sendBuffer = ByteArray(4 + actualChunk)
                    sendBuffer[0] = 0x54.toByte() // 'T'
                    sendBuffer[1] = 0x41.toByte() // 'A'
                    sendBuffer[2] = actualSrCode
                    sendBuffer[3] = 0
                    while (isStreamingAudio) {
                        val read = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                            activeRec.read(sendBuffer, 4, actualChunk, AudioRecord.READ_BLOCKING)
                        } else {
                            activeRec.read(sendBuffer, 4, actualChunk)
                        }
                        if (read > 0 && !isMuted) {
                            val packet = DatagramPacket(sendBuffer, 4 + read, targetAddress, port)
                            try {
                                audioSocket?.send(packet)
                            } catch (_: Exception) {}
                        } else if (read < 0) {
                            if (read == AudioRecord.ERROR_DEAD_OBJECT ||
                                read == AudioRecord.ERROR_INVALID_OPERATION
                            ) {
                                break
                            }
                            try { Thread.sleep(15L) } catch (_: InterruptedException) { break }
                        }
                    }
                } catch (e: Exception) {
                    android.util.Log.e("TapSendVoice", "Voice record loop error: ${e.message}")
                }
            }, "TapSend-VoiceTx").apply { start() }
        }
    }

    private fun stopAudioStream() {
        synchronized(audioStreamLock) {
            isStreamingAudio = false
            isMuted = false
            try {
                audioSocket?.close()
                audioSocket = null
            } catch (_: Exception) {}

            try { audioRecord?.stop() } catch (_: Exception) {}
            recordThread?.interrupt()
            playbackThread?.interrupt()
            try { recordThread?.join(250) } catch (_: Exception) {}
            try { playbackThread?.join(250) } catch (_: Exception) {}
            recordThread = null
            playbackThread = null

            try {
                audioRecord?.release()
                audioRecord = null
            } catch (_: Exception) {}

            try {
                echoCanceler?.release()
                echoCanceler = null
                noiseSuppressor?.release()
                noiseSuppressor = null
                autoGainControl?.release()
                autoGainControl = null
            } catch (_: Exception) {}

            try {
                audioTrack?.stop()
                audioTrack?.release()
                audioTrack = null
            } catch (_: Exception) {}

            val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                audioFocusRequest?.let {
                    try { audioManager.abandonAudioFocusRequest(it) } catch (_: Exception) {}
                }
                audioFocusRequest = null
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                try { audioManager.clearCommunicationDevice() } catch (_: Exception) {}
            }
            try {
                audioManager.stopBluetoothSco()
                audioManager.isBluetoothScoOn = false
            } catch (_: Exception) {}
            audioManager.isMicrophoneMute = false
            audioManager.isSpeakerphoneOn = false
            audioManager.mode = AudioManager.MODE_NORMAL
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        captureWakeIntentExtras(intent)
        captureWidgetIntentExtras(intent)
        captureSharedIntent(intent)
    }

    private fun captureSharedIntent(sourceIntent: Intent?) {
        if (sourceIntent == null) return
        val action = sourceIntent.action ?: return
        if (action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE) return
        try {
            if (action == Intent.ACTION_SEND) {
                val text = sourceIntent.getStringExtra(Intent.EXTRA_TEXT)
                @Suppress("DEPRECATION")
                val streamUri = sourceIntent.getParcelableExtra<android.net.Uri>(Intent.EXTRA_STREAM)
                if (streamUri != null && streamUri.scheme == "content") {
                    val info = resolvePickedUriNoCopy(streamUri)
                    pendingSharedPayload = mapOf("kind" to "files", "files" to listOf(info))
                    activeMethodChannel?.invokeMethod("onSharedContentReceived", pendingSharedPayload)
                } else if (!text.isNullOrBlank()) {
                    pendingSharedPayload = mapOf("kind" to "text", "text" to text.take(16384))
                    activeMethodChannel?.invokeMethod("onSharedContentReceived", pendingSharedPayload)
                }
            } else {
                @Suppress("DEPRECATION")
                val uris = sourceIntent.getParcelableArrayListExtra<android.net.Uri>(Intent.EXTRA_STREAM)
                    ?: arrayListOf()
                val infos = uris
                    .filter { it.scheme == "content" }
                    .take(100)
                    .mapNotNull { u ->
                        try {
                            resolvePickedUriNoCopy(u)
                        } catch (_: Exception) {
                            null
                        }
                    }
                if (infos.isNotEmpty()) {
                    pendingSharedPayload = mapOf("kind" to "files", "files" to infos)
                    activeMethodChannel?.invokeMethod("onSharedContentReceived", pendingSharedPayload)
                }
            }
        } catch (_: Exception) {
        } finally {
            sourceIntent.action = Intent.ACTION_MAIN
        }
    }

    private fun captureWidgetIntentExtras(sourceIntent: Intent?) {
        if (sourceIntent == null) return
        val widgetAction = sourceIntent.getStringExtra(TapSendWidgetProvider.EXTRA_WIDGET_ACTION)
        if (widgetAction.isNullOrEmpty()) return
        try {
            getSharedPreferences(TapSendWidgetProvider.PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putString(TapSendWidgetProvider.KEY_PENDING_ACTION, widgetAction)
                .apply()
        } catch (_: Throwable) {}
        sourceIntent.removeExtra(TapSendWidgetProvider.EXTRA_WIDGET_ACTION)
    }

    private fun captureWakeIntentExtras(sourceIntent: Intent?) {
        if (sourceIntent == null) return
        val action = sourceIntent.getStringExtra(BleWakeReceiver.EXTRA_WAKE_ACTION)
        val openPeerId = sourceIntent.getStringExtra(BleWakeReceiver.EXTRA_WAKE_OPEN_PEER_ID)
        if (action.isNullOrEmpty() && openPeerId.isNullOrEmpty()) return

        try {
            if (action == "accept_call" || action == "open_call") {
                val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                nm?.cancel(BleWakeReceiver.CALL_NOTIFICATION_ID)
                BleWakeManager.savePendingWakeLaunch(
                    applicationContext,
                    org.json.JSONObject()
                        .put("kind", "call")
                        .put("autoAccept", action == "accept_call")
                        .put("senderId", sourceIntent.getStringExtra(BleWakeReceiver.EXTRA_SENDER_ID) ?: openPeerId ?: "")
                        .put("senderName", sourceIntent.getStringExtra(BleWakeReceiver.EXTRA_SENDER_NAME) ?: "Tap Send Peer")
                        .put("senderIp", sourceIntent.getStringExtra(BleWakeReceiver.EXTRA_SENDER_IP) ?: "")
                        .put("senderPort", sourceIntent.getIntExtra(BleWakeReceiver.EXTRA_SENDER_PORT, 45456))
                        .put("isVideo", sourceIntent.getBooleanExtra(BleWakeReceiver.EXTRA_IS_VIDEO, false))
                        .put("callId", sourceIntent.getStringExtra(BleWakeReceiver.EXTRA_CALL_ID) ?: ""),
                )
            } else if (!openPeerId.isNullOrEmpty()) {
                BleWakeManager.savePendingWakeLaunch(
                    applicationContext,
                    org.json.JSONObject()
                        .put("kind", "chat")
                        .put("senderId", openPeerId),
                )
            }
        } catch (_: Throwable) {}

        sourceIntent.removeExtra(BleWakeReceiver.EXTRA_WAKE_ACTION)
        sourceIntent.removeExtra(BleWakeReceiver.EXTRA_WAKE_OPEN_PEER_ID)
    }

    override fun onResume() {
        super.onResume()
        TapSendService.isActivityVisible = true
        acquireAppRuntimeLocks()
        enableMaximumRefreshRate()
        sharedBleMeshManager?.onAppResumed()
        BleWakeManager.ensureBackgroundScanRegistered(applicationContext)
        captureWakeIntentExtras(intent)
    }

    private fun releasePeakRefreshRate() {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                val params = window.attributes
                if (params.preferredDisplayModeId != 0 || params.preferredRefreshRate != 0f) {
                    params.preferredDisplayModeId = 0
                    @Suppress("DEPRECATION")
                    params.preferredRefreshRate = 0f
                    window.attributes = params
                }
            }
        } catch (_: Exception) {}
    }

    override fun onPause() {
        super.onPause()
        releasePeakRefreshRate()
        sharedBleMeshManager?.onAppBackgrounded()
    }

    override fun onStop() {
        super.onStop()
        if (!isChangingConfigurations) {
            TapSendService.isActivityVisible = false
            if (!TapSendService.isAppActivelyUsed()) {
                releaseAppRuntimeLocks()
            }
            if (TapSendService.isBleMeshPersistentEnabled(this) &&
                !TapSendService.isAppActivelyUsed()
            ) {
                TapSendService.start(this)
            } else {
                TapSendService.stopIfIdle(this)
            }
        }
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        if (isCallActive && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            try {
                val isLandscape = resources.configuration.orientation == Configuration.ORIENTATION_LANDSCAPE
                val ratio = if (callIsVideo) {
                    if (isLandscape) Rational(16, 9) else Rational(9, 16)
                } else {
                    Rational(1, 1)
                }
                val builder = PictureInPictureParams.Builder()
                    .setAspectRatio(ratio)
                enterPictureInPictureMode(builder.build())
            } catch (_: Exception) {}
        }
    }

    private fun registerNetworkConnectivityCallback() {
        if (sharedNetworkCallback != null) return
        try {
            val cm = applicationContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return
            val request = NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .build()

            val callback = object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    activeWifiNetworks.add(network)
                    runOnUiThread {
                        activeMethodChannel?.invokeMethod("onWifiStateChanged", mapOf("connected" to true))
                    }
                }

                override fun onLost(network: Network) {
                    activeWifiNetworks.remove(network)
                    val stillConnected = activeWifiNetworks.isNotEmpty()
                    runOnUiThread {
                        activeMethodChannel?.invokeMethod("onWifiStateChanged", mapOf("connected" to stillConnected))
                    }
                }

                override fun onUnavailable() {
                    if (activeWifiNetworks.isEmpty()) {
                        runOnUiThread {
                            activeMethodChannel?.invokeMethod("onWifiStateChanged", mapOf("connected" to false))
                        }
                    }
                }
            }
            sharedNetworkCallback = callback
            cm.registerNetworkCallback(request, callback)
        } catch (e: Exception) {
            e.printStackTrace()
        }
    }

    override fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean, newConfig: Configuration) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        runOnUiThread {
            activeMethodChannel?.invokeMethod("onPipModeChanged", isInPictureInPictureMode)
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == pickFileRequestCode) {
            val cb = pendingPickResult
            val isMulti = pendingPickMultiple
            pendingPickResult = null
            pendingPickMultiple = false
            if (cb == null) return
            if (resultCode != android.app.Activity.RESULT_OK || data == null) {
                cb.success(if (isMulti) emptyList<Map<String, Any>>() else null)
                return
            }
            val uris = mutableListOf<android.net.Uri>()
            val clip = data.clipData
            if (clip != null && clip.itemCount > 0) {
                for (i in 0 until minOf(clip.itemCount, if (isMulti) 100 else 1)) {
                    val u = clip.getItemAt(i).uri
                    if (u != null) uris.add(u)
                }
            } else {
                data.data?.let { uris.add(it) }
            }
            if (uris.isEmpty()) {
                cb.success(if (isMulti) emptyList<Map<String, Any>>() else null)
                return
            }
            compressionExecutor.execute {
                try {
                    if (isMulti) {
                        val infos = uris.mapNotNull { u ->
                            try { resolvePickedUriNoCopy(u) } catch (_: Exception) { null }
                        }
                        runOnUiThread { cb.success(infos) }
                    } else {
                        val info = resolvePickedUriNoCopy(uris.first())
                        runOnUiThread { cb.success(info) }
                    }
                } catch (e: Exception) {
                    runOnUiThread {
                        cb.error("PICK_ERROR", e.message ?: "Could not read selected file.", null)
                    }
                }
            }
            return
        }
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
    }

    private fun sanitizePickedFileName(raw: String?): String {
        val cleaned = (raw ?: "picked_file")
            .replace(Regex("[\\\\/:*?\"<>|\\x00-\\x1F]"), "_")
            .replace("..", "_")
            .trim()
        val safe = if (cleaned.isEmpty()) "picked_file" else cleaned
        return if (safe.length <= 120) safe else {
            val dot = safe.lastIndexOf('.')
            if (dot > 0 && safe.length - dot <= 12) {
                val ext = safe.substring(dot)
                safe.substring(0, 120 - ext.length) + ext
            } else {
                safe.substring(0, 120)
            }
        }
    }

    private fun resolveDirectReadablePath(uri: android.net.Uri): String? {
        try {
            if (uri.scheme.equals("file", ignoreCase = true)) {
                val p = uri.path
                if (!p.isNullOrEmpty()) {
                    val f = java.io.File(p)
                    if (f.exists() && f.isFile && f.canRead()) return f.absolutePath
                }
            }
            if (android.provider.DocumentsContract.isDocumentUri(this, uri)) {
                val docId = android.provider.DocumentsContract.getDocumentId(uri)
                when (uri.authority) {
                    "com.android.externalstorage.documents" -> {
                        val parts = docId.split(":")
                        if (parts.size >= 2 && parts[0].equals("primary", ignoreCase = true)) {
                            @Suppress("DEPRECATION")
                            val candidate = java.io.File(
                                android.os.Environment.getExternalStorageDirectory(),
                                parts.drop(1).joinToString(":")
                            )
                            if (candidate.exists() && candidate.isFile && candidate.canRead()) {
                                return candidate.absolutePath
                            }
                        }
                    }
                    "com.android.providers.downloads.documents" -> {
                        if (docId.startsWith("raw:")) {
                            val candidate = java.io.File(docId.removePrefix("raw:"))
                            if (candidate.exists() && candidate.isFile && candidate.canRead()) {
                                return candidate.absolutePath
                            }
                        }
                    }
                }
            }
            if (uri.scheme.equals("content", ignoreCase = true)) {
                contentResolver.query(uri, arrayOf("_data"), null, null, null)?.use { c ->
                    if (c.moveToFirst()) {
                        val idx = c.getColumnIndex("_data")
                        if (idx >= 0) {
                            val p = c.getString(idx)
                            if (!p.isNullOrEmpty()) {
                                val f = java.io.File(p)
                                if (f.exists() && f.isFile && f.canRead()) return f.absolutePath
                            }
                        }
                    }
                }
            }
        } catch (_: Exception) {}
        return null
    }

    private fun queryContentUriSize(uri: android.net.Uri): Long {
        var reportedSize = -1L
        try {
            contentResolver.query(
                uri,
                arrayOf(android.provider.OpenableColumns.SIZE),
                null, null, null
            )?.use { c ->
                if (c.moveToFirst()) {
                    val si = c.getColumnIndex(android.provider.OpenableColumns.SIZE)
                    if (si >= 0 && !c.isNull(si)) reportedSize = c.getLong(si)
                }
            }
        } catch (_: Exception) {}
        if (reportedSize <= 0L) {
            try {
                contentResolver.openAssetFileDescriptor(uri, "r")?.use { afd ->
                    if (afd.length > 0L) reportedSize = afd.length
                }
            } catch (_: Exception) {}
        }
        return reportedSize.coerceAtLeast(0L)
    }

    private fun resolvePickedUriNoCopy(uri: android.net.Uri): Map<String, Any> {
        var displayName: String? = null
        var reportedSize = -1L
        try {
            contentResolver.query(
                uri,
                arrayOf(
                    android.provider.OpenableColumns.DISPLAY_NAME,
                    android.provider.OpenableColumns.SIZE
                ),
                null, null, null
            )?.use { c ->
                if (c.moveToFirst()) {
                    val ni = c.getColumnIndex(android.provider.OpenableColumns.DISPLAY_NAME)
                    if (ni >= 0 && !c.isNull(ni)) displayName = c.getString(ni)
                    val si = c.getColumnIndex(android.provider.OpenableColumns.SIZE)
                    if (si >= 0 && !c.isNull(si)) reportedSize = c.getLong(si)
                }
            }
        } catch (_: Exception) {}

        val safeName = sanitizePickedFileName(displayName ?: uri.lastPathSegment)

        // Best-effort cleanup of stale temp copies left by older app versions.
        try {
            val legacyPickDir = java.io.File(cacheDir, "tapsend_picked")
            if (legacyPickDir.exists()) legacyPickDir.deleteRecursively()
        } catch (_: Exception) {}

        val directPath = resolveDirectReadablePath(uri)
        if (directPath != null) {
            val f = java.io.File(directPath)
            return mapOf(
                "path" to directPath,
                "name" to safeName,
                "size" to f.length(),
                "isContentUri" to false,
            )
        }

        // Zero-copy realtime path: keep the raw content:// URI without writing ANY bytes to phone storage!
        try {
            contentResolver.takePersistableUriPermission(
                uri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION
            )
        } catch (_: Exception) {}

        if (reportedSize <= 0L) {
            reportedSize = queryContentUriSize(uri)
        }

        return mapOf(
            "path" to uri.toString(),
            "name" to safeName,
            "size" to reportedSize.coerceAtLeast(0L),
            "isContentUri" to true,
        )
    }

    private fun performContentUriUpload(
        messageId: String,
        uri: android.net.Uri,
        urlStr: String,
        fileName: String,
        fileSize: Long,
        startOffset: Long,
        senderId: String,
        senderName: String,
        pairToken: String = "",
        relativePath: String = "",
    ): Map<String, Any> {
        val cancelled = java.util.concurrent.atomic.AtomicBoolean(false)
        var conn: java.net.HttpURLConnection? = null
        var uploadedBytes = startOffset.coerceAtLeast(0L)
        val shaDigest = if (startOffset <= 0L) {
            try { java.security.MessageDigest.getInstance("SHA-256") } catch (_: Exception) { null }
        } else {
            null
        }
        try {
            val parsedUrl = java.net.URL(urlStr)
            conn = (parsedUrl.openConnection() as java.net.HttpURLConnection).apply {
                requestMethod = "POST"
                connectTimeout = 6000
                readTimeout = 60000
                useCaches = false
                doOutput = true
                setRequestProperty("x-file-name", java.net.URLEncoder.encode(fileName, "UTF-8").replace("+", "%20"))
                setRequestProperty("x-file-size", fileSize.toString())
                setRequestProperty("x-file-id", messageId)
                setRequestProperty("x-sender-id", senderId)
                setRequestProperty("x-sender-name", java.net.URLEncoder.encode(senderName, "UTF-8").replace("+", "%20"))
                setRequestProperty("x-message-id", messageId)
                if (startOffset > 0L) {
                    setRequestProperty("x-start-offset", startOffset.toString())
                }
                if (pairToken.matches(Regex("^[0-9a-f]{64}$"))) {
                    setRequestProperty("x-pair-token", pairToken)
                }
                if (relativePath.isNotEmpty()) {
                    setRequestProperty("x-relative-path", java.net.URLEncoder.encode(relativePath, "UTF-8").replace("+", "%20"))
                }
                if (fileSize > 0L) {
                    val remaining = (fileSize - startOffset).coerceAtLeast(0L)
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.KITKAT) {
                        setFixedLengthStreamingMode(remaining)
                    } else {
                        setChunkedStreamingMode(256 * 1024)
                    }
                } else {
                    setChunkedStreamingMode(256 * 1024)
                }
            }
            activeContentUploads[messageId] = Pair(conn, cancelled)
            synchronized(uploadTurnLock) {
                if (!uploadTurnQueue.contains(messageId)) {
                    uploadTurnQueue.addLast(messageId)
                }
                uploadTurnLock.notifyAll()
            }

            val pfd = try {
                contentResolver.openFileDescriptor(uri, "r")
            } catch (_: Exception) {
                null
            }
            val startNs = System.nanoTime()
            var lastSpeedNs = startNs
            var lastEmitNs = startNs - 150_000_000L
            var speedSampleBytes = 0L
            var speedBps = 0.0
            var wasQueuedEmit = false
            val buf = ByteArray(512 * 1024)

            fun emitProgress(force: Boolean, queued: Boolean = false) {
                val nowNs = System.nanoTime()
                val speedDtNs = nowNs - lastSpeedNs
                if (!queued && speedDtNs >= 260_000_000L) {
                    val instantBps = speedSampleBytes / (speedDtNs / 1_000_000_000.0)
                    speedBps = if (speedBps <= 0.0) instantBps else (0.28 * instantBps + 0.72 * speedBps)
                    speedSampleBytes = 0L
                    lastSpeedNs = nowNs
                }
                if (force || queued != wasQueuedEmit || (nowNs - lastEmitNs >= 120_000_000L)) {
                    lastEmitNs = nowNs
                    wasQueuedEmit = queued
                    val curSent = uploadedBytes
                    val curSpeed = if (queued) -1.0 else speedBps
                    runOnUiThread {
                        activeMethodChannel?.invokeMethod(
                            "onContentUploadProgress",
                            mapOf(
                                "messageId" to messageId,
                                "bytesSent" to curSent,
                                "totalBytes" to fileSize,
                                "speedBps" to curSpeed,
                            )
                        )
                    }
                }
            }

            fun awaitUploadTurn() {
                var yieldedOnce = false
                while (!cancelled.get()) {
                    var shouldWait = false
                    synchronized(uploadTurnLock) {
                        val hasOtherPriority = priorityContentUploads.entries.any {
                            it.value && it.key != messageId && activeContentUploads.containsKey(it.key)
                        }
                        val selfPriority = priorityContentUploads[messageId] == true
                        if (hasOtherPriority && !selfPriority) {
                            shouldWait = true
                            yieldedOnce = false
                        } else if (uploadTurnQueue.size > 1) {
                            val eligible = if (selfPriority) {
                                uploadTurnQueue.filter { priorityContentUploads[it] == true && activeContentUploads.containsKey(it) }
                            } else {
                                uploadTurnQueue.filter { activeContentUploads.containsKey(it) }
                            }
                            if (eligible.size > 1 && eligible.firstOrNull() != messageId && !yieldedOnce) {
                                yieldedOnce = true
                                uploadTurnLock.wait(12L)
                                return@synchronized
                            }
                            uploadTurnQueue.remove(messageId)
                            uploadTurnQueue.addLast(messageId)
                            uploadTurnLock.notifyAll()
                        }
                        if (shouldWait) {
                            uploadTurnLock.wait(150L)
                        }
                    }
                    if (shouldWait) {
                        emitProgress(force = false, queued = true)
                    } else {
                        if (wasQueuedEmit) {
                            lastSpeedNs = System.nanoTime()
                            speedSampleBytes = 0L
                            speedBps = 0.0
                            emitProgress(force = true, queued = false)
                        }
                        return
                    }
                }
            }

            fun pumpStream(ins: java.io.InputStream, outs: java.io.OutputStream, alreadyPositioned: Boolean) {
                if (!alreadyPositioned && startOffset > 0L) {
                    var rem = startOffset
                    while (rem > 0L && !cancelled.get()) {
                        val skipped = ins.skip(rem)
                        if (skipped > 0L) {
                            rem -= skipped
                        } else {
                            val r = ins.read(buf, 0, minOf(buf.size.toLong(), rem).toInt())
                            if (r < 0) break
                            rem -= r
                        }
                    }
                }
                while (!cancelled.get()) {
                    awaitUploadTurn()
                    if (cancelled.get()) break
                    val read = ins.read(buf)
                    if (read < 0) break
                    if (read == 0) continue
                    outs.write(buf, 0, read)
                    shaDigest?.update(buf, 0, read)
                    uploadedBytes += read
                    speedSampleBytes += read
                    emitProgress(fileSize > 0L && uploadedBytes >= fileSize)
                }
                outs.flush()
            }

            if (pfd != null) {
                pfd.use { fd ->
                    java.io.FileInputStream(fd.fileDescriptor).use { fis ->
                        var positioned = false
                        if (startOffset > 0L) {
                            positioned = try {
                                fis.channel.position(startOffset)
                                true
                            } catch (_: Exception) {
                                false
                            }
                        }
                        conn.outputStream.use { outs ->
                            pumpStream(fis, outs, positioned)
                        }
                    }
                }
            } else {
                val ins = contentResolver.openInputStream(uri)
                    ?: throw java.io.IOException("Storage provider did not allow reading this file.")
                ins.use { stream ->
                    conn.outputStream.use { outs ->
                        pumpStream(stream, outs, false)
                    }
                }
            }

            if (cancelled.get()) {
                return mapOf(
                    "statusCode" to 0,
                    "cancelled" to true,
                    "bytesSent" to uploadedBytes,
                    "body" to "",
                    "error" to "Cancelled by sender",
                )
            }

            val code = conn.responseCode
            val respStream = if (code in 200..299) conn.inputStream else conn.errorStream
            val body = try {
                respStream?.bufferedReader()?.use { it.readText() } ?: ""
            } catch (_: Exception) {
                ""
            }
            val shaHex = shaDigest?.digest()?.joinToString("") { "%02x".format(it) } ?: ""
            return mapOf(
                "statusCode" to code,
                "cancelled" to false,
                "bytesSent" to uploadedBytes,
                "body" to body,
                if (shaHex.isNotEmpty()) "sha256" to shaHex else "sha256" to "",
            )
        } catch (e: Exception) {
            return mapOf(
                "statusCode" to 0,
                "cancelled" to cancelled.get(),
                "bytesSent" to uploadedBytes,
                "body" to "",
                "error" to (e.message ?: e.javaClass.simpleName),
            )
        } finally {
            activeContentUploads.remove(messageId)
            priorityContentUploads.remove(messageId)
            synchronized(uploadTurnLock) {
                uploadTurnQueue.remove(messageId)
                uploadTurnLock.notifyAll()
            }
            try { conn?.disconnect() } catch (_: Exception) {}
        }
    }

    override fun onDestroy() {
        val isActiveOwner = activeActivityInstance?.get() == this
        if (isActiveOwner) {
            activeActivityInstance = null
        }
        val runInBackground = TapSendService.shouldRunInBackground(this)
        val keepBlePersistent = TapSendService.isBleMeshPersistentEnabled(this)
        if (!isChangingConfigurations && isActiveOwner) {
            TapSendService.isActivityVisible = false
            if (isFinishing) {
                TapSendService.hasOngoingTransfer = false
                TapSendService.isOngoingCall = false
            }
            TapSendService.stopIfIdle(this)
        }
        if (!isChangingConfigurations && isActiveOwner && (isFinishing || !isCallActive)) {
            stopAudioStream()
            ringtone?.stop()
            ringtone = null
        }
        if (proximityWakeLock?.isHeld == true) {
            proximityWakeLock?.release()
        }
        if (!isChangingConfigurations && isActiveOwner && !keepBlePersistent && (isFinishing || !runInBackground)) {
            sharedBleMeshManager?.dispose()
            sharedBleMeshManager = null
            releaseAppRuntimeLocks()
            try {
                sharedNetworkCallback?.let {
                    val cm = applicationContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                    cm?.unregisterNetworkCallback(it)
                    sharedNetworkCallback = null
                    activeWifiNetworks.clear()
                }
            } catch (_: Exception) {}
        }
        try {
            if (audioDeviceCallback != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
                audioManager.unregisterAudioDeviceCallback(audioDeviceCallback)
                audioDeviceCallback = null
            }
        } catch (_: Exception) {}
        try {
            if (headsetReceiver != null) {
                unregisterReceiver(headsetReceiver)
                headsetReceiver = null
            }
        } catch (_: Exception) {}
        try {
            if (btDiscoveryReceiver != null) {
                unregisterReceiver(btDiscoveryReceiver)
                btDiscoveryReceiver = null
            }
        } catch (_: Exception) {}
        if (!isChangingConfigurations && !keepBlePersistent && (isFinishing || !runInBackground)) {
            for ((_, pair) in activeContentUploads) {
                pair.second.set(true)
                try { pair.first.disconnect() } catch (_: Exception) {}
            }
            activeContentUploads.clear()
            compressionExecutor.shutdownNow()
            videoEncoderExecutor.shutdownNow()
            uploadExecutor.shutdownNow()
        }
        super.onDestroy()
    }

    private fun registerBluetoothDiscoveryReceiver() {
        if (btDiscoveryReceiver != null) return
        try {
            val filter = IntentFilter(BluetoothDevice.ACTION_FOUND)
            btDiscoveryReceiver = object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) {
                    if (BluetoothDevice.ACTION_FOUND == intent?.action) {
                        val device = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE, BluetoothDevice::class.java)
                        } else {
                            @Suppress("DEPRECATION")
                            intent.getParcelableExtra<BluetoothDevice>(BluetoothDevice.EXTRA_DEVICE)
                        }
                        val name = try {
                            device?.name ?: intent.getStringExtra(BluetoothDevice.EXTRA_NAME)
                        } catch (_: SecurityException) {
                            intent.getStringExtra(BluetoothDevice.EXTRA_NAME)
                        }
                        if (!name.isNullOrBlank()) {
                            val devClass = try {
                                when (device?.bluetoothClass?.majorDeviceClass) {
                                    BluetoothClass.Device.Major.COMPUTER -> "desktop"
                                    BluetoothClass.Device.Major.PHONE -> "phone"
                                    BluetoothClass.Device.Major.WEARABLE -> "watch"
                                    BluetoothClass.Device.Major.AUDIO_VIDEO -> "audio"
                                    BluetoothClass.Device.Major.NETWORKING -> "network"
                                    else -> if (name.lowercase().contains("watch")) "watch" else "other"
                                }
                            } catch (_: SecurityException) {
                                if (name.lowercase().contains("watch")) "watch" else "other"
                            }
                            discoveredBtDevices[name] = mapOf("name" to name, "type" to devClass)
                        }
                    }
                }
            }
            ContextCompat.registerReceiver(this, btDiscoveryReceiver, filter, ContextCompat.RECEIVER_NOT_EXPORTED)
        } catch (_: Exception) {}
    }
}
