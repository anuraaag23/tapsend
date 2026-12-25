package com.tapsend.app

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothStatusCodes
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.BluetoothLeAdvertiser
import android.bluetooth.le.BluetoothLeScanner
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.BatteryManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import android.util.Log
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

class BleMeshManager(
    private val context: Context,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    companion object {
        private const val TAG = "TapSendBLE"

        const val METHOD_CHANNEL = "com.tapsend.app/ble_mesh"
        const val EVENT_CHANNEL = "com.tapsend.app/ble_mesh_events"

        // Tap Send dual-role BLE GATT Mesh UUIDs (no ongoing foreground notification)
        val SERVICE_UUID: UUID = UUID.fromString("D52C7A10-4E31-4B8F-9A4D-7F1E2B3C4D5E")
        val CHARACTERISTIC_UUID: UUID = UUID.fromString("D52C7A11-4E31-4B8F-9A4D-7F1E2B3C4D5E")
        val CCCD_UUID: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")

        private const val MAX_FRAME_BYTES = 65536
        private const val MAX_CONNECTIONS = 8
        private const val RECONNECT_COOLDOWN_MS = 1500L
        private const val MAX_RECONNECT_COOLDOWN_MS = 60000L
        private const val CONNECT_TIMEOUT_MS = 12000L
        private const val IO_WATCHDOG_MS = 4000L
        private const val CRITICAL_BATTERY_PCT = 10
        private const val LOW_BATTERY_PCT = 20
        private const val DISCOVERY_BURST_MS = 12000L
    }

    private enum class PowerProfile(
        val scanOnMs: Long,
        val scanOffMs: Long,
        val scanMode: Int,
        val advMode: Int,
        val txPower: Int,
    ) {
        PERFORMANCE(0L, 0L, ScanSettings.SCAN_MODE_LOW_LATENCY, AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY, AdvertiseSettings.ADVERTISE_TX_POWER_HIGH),
        BALANCED(10000L, 1500L, ScanSettings.SCAN_MODE_BALANCED, AdvertiseSettings.ADVERTISE_MODE_BALANCED, AdvertiseSettings.ADVERTISE_TX_POWER_MEDIUM),
        POWER_SAVER(3000L, 17000L, ScanSettings.SCAN_MODE_LOW_POWER, AdvertiseSettings.ADVERTISE_MODE_LOW_POWER, AdvertiseSettings.ADVERTISE_TX_POWER_LOW),
        ULTRA_LOW_POWER(1000L, 29000L, ScanSettings.SCAN_MODE_LOW_POWER, AdvertiseSettings.ADVERTISE_MODE_LOW_POWER, AdvertiseSettings.ADVERTISE_TX_POWER_ULTRA_LOW),
    }

    private data class OutboundFrame(val bytes: ByteArray, var attempts: Int = 0)

    private data class CentralPeerLink(
        val gatt: BluetoothGatt,
        var characteristic: BluetoothGattCharacteristic? = null,
        var mtu: Int = 23,
        val writeQueue: ArrayDeque<OutboundFrame> = ArrayDeque(),
        var inFlightFrame: OutboundFrame? = null,
        var writeInFlight: Boolean = false,
        var ready: Boolean = false,
        var servicesRequested: Boolean = false,
        var cccdAttempts: Int = 0,
        var setupTimeoutRunnable: Runnable? = null,
        var writeTimeoutRunnable: Runnable? = null,
    )

    private data class PeripheralPeerLink(
        val device: BluetoothDevice,
        var mtu: Int = 23,
        var notificationsEnabled: Boolean = false,
        val notifyQueue: ArrayDeque<OutboundFrame> = ArrayDeque(),
        var notifyInFlight: Boolean = false,
        var notifyTimeoutRunnable: Runnable? = null,
    )

    private val methodChannel = MethodChannel(messenger, METHOD_CHANNEL)
    private val eventChannel = EventChannel(messenger, EVENT_CHANNEL)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val lock = Any()
    private val serverNotifyLock = Any()

    private var eventSink: EventChannel.EventSink? = null
    private var bluetoothManager: BluetoothManager? = null
    private var bluetoothAdapter: BluetoothAdapter? = null
    private var scanner: BluetoothLeScanner? = null
    private var advertiser: BluetoothLeAdvertiser? = null
    private var gattServer: BluetoothGattServer? = null
    private var serverCharacteristic: BluetoothGattCharacteristic? = null

    @Volatile private var meshActive = false
    private var receiverRegistered = false
    @Volatile private var serviceAdded = false
    @Volatile private var scanningActive = false
    @Volatile private var advertisingActive = false
    @Volatile private var advertisingStarting = false
    @Volatile private var isForeground = true
    @Volatile private var batteryPct = 100
    @Volatile private var isCharging = false
    @Volatile private var powerModeOverride = "auto"
    @Volatile private var discoveryBurstUntilMs = 0L
    @Volatile private var myPeerIdBytes: ByteArray = ByteArray(0)

    private var advRetries = 0
    private var scanRetries = 0
    private var startRolesRunnable: Runnable? = null
    private var dutyCycleRunnable: Runnable? = null
    private var currentProfile: PowerProfile = PowerProfile.BALANCED

    private val centralPeers = ConcurrentHashMap<String, CentralPeerLink>()
    private val connectingAddresses = ConcurrentHashMap.newKeySet<String>()
    private val connectingGatts = ConcurrentHashMap<String, BluetoothGatt>()
    private val connectTimeouts = ConcurrentHashMap<String, Runnable>()
    private val connectCooldownUntil = ConcurrentHashMap<String, Long>()
    private val connectFailureCount = ConcurrentHashMap<String, Int>()
    private val scanRssi = ConcurrentHashMap<String, Int>()

    private fun scheduleReconnectBackoff(addr: String) {
        val count = ((connectFailureCount[addr] ?: 0) + 1).coerceAtMost(6)
        connectFailureCount[addr] = count
        val delayMs = (RECONNECT_COOLDOWN_MS shl (count - 1)).coerceAtMost(MAX_RECONNECT_COOLDOWN_MS)
        connectCooldownUntil[addr] = System.currentTimeMillis() + delayMs
    }
    private val peripheralPeers = ConcurrentHashMap<String, PeripheralPeerLink>()
    private val pendingPreparedWrites = ConcurrentHashMap<String, java.io.ByteArrayOutputStream>()

    private val systemReceiver = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context?, intent: Intent?) {
            when (intent?.action) {
                BluetoothAdapter.ACTION_STATE_CHANGED -> {
                    val state = intent.getIntExtra(BluetoothAdapter.EXTRA_STATE, BluetoothAdapter.ERROR)
                    when (state) {
                        BluetoothAdapter.STATE_ON -> {
                            cancelScheduledStartRoles()
                            refreshAdapterRefs()
                            emitState("poweredOn")
                            if (meshActive) {
                                discoveryBurstUntilMs = System.currentTimeMillis() + DISCOVERY_BURST_MS
                                val task = Runnable {
                                    if (meshActive && bluetoothAdapter?.isEnabled == true) {
                                        startRadioRoles()
                                    }
                                }
                                startRolesRunnable = task
                                mainHandler.postDelayed(task, 350L)
                            }
                        }
                        BluetoothAdapter.STATE_OFF, BluetoothAdapter.STATE_TURNING_OFF -> {
                            cancelScheduledStartRoles()
                            stopRadioRoles()
                            BleWakeManager.clearRegisteredScanCache()
                            emitState("poweredOff")
                        }
                    }
                }
                Intent.ACTION_BATTERY_CHANGED -> {
                    val level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
                    val scale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, 100).coerceAtLeast(1)
                    if (level >= 0) batteryPct = ((level * 100f) / scale).toInt().coerceIn(0, 100)
                    val status = intent.getIntExtra(BatteryManager.EXTRA_STATUS, -1)
                    isCharging = status == BatteryManager.BATTERY_STATUS_CHARGING ||
                        status == BatteryManager.BATTERY_STATUS_FULL
                    evaluatePowerProfile()
                }
            }
        }
    }

    init {
        methodChannel.setMethodCallHandler(this)
        eventChannel.setStreamHandler(this)
        refreshAdapterRefs()
    }

    private fun refreshAdapterRefs() {
        bluetoothManager = context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager
        bluetoothAdapter = bluetoothManager?.adapter
    }

    private fun cancelScheduledStartRoles() {
        startRolesRunnable?.let { mainHandler.removeCallbacks(it) }
        startRolesRunnable = null
    }

    private fun cancelDutyCycle() {
        dutyCycleRunnable?.let { mainHandler.removeCallbacks(it) }
        dutyCycleRunnable = null
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
        emitState(currentAdapterStateString())
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "startMesh" -> handleStartMesh(result)
            "stopMesh" -> {
                meshActive = false
                cancelScheduledStartRoles()
                stopRadioRoles()
                result.success(null)
            }
            "configureBle" -> {
                val peerHex = call.argument<String>("peerIdHex")
                val mode = call.argument<String>("powerMode")
                if (!peerHex.isNullOrBlank()) {
                    val parsed = decodeHex8(peerHex)
                    if (parsed.size == 8 && !parsed.contentEquals(myPeerIdBytes)) {
                        myPeerIdBytes = parsed
                        if (meshActive && serviceAdded && bluetoothAdapter?.isEnabled == true) {
                            restartAdvertising()
                        }
                    }
                }
                if (!mode.isNullOrBlank()) {
                    val normalized = mode.lowercase()
                    val modeChanged = normalized != powerModeOverride
                    powerModeOverride = normalized
                    if (modeChanged) {
                        evaluatePowerProfile(forceRestart = true)
                    }
                }
                result.success(null)
            }
            "broadcastPacket" -> {
                val data = call.argument<ByteArray>("data")
                val exclude = call.argument<String>("excludeAddress")
                if (data == null || data.isEmpty() || data.size > MAX_FRAME_BYTES) {
                    result.error("INVALID_PACKET", "Packet bytes missing or out of bounds", null)
                    return
                }
                result.success(broadcastBytes(data, exclude))
            }
            "sendPacketToPeer" -> {
                val address = call.argument<String>("address")
                val data = call.argument<ByteArray>("data")
                if (address.isNullOrBlank() || data == null || data.isEmpty() || data.size > MAX_FRAME_BYTES) {
                    result.success(false)
                    return
                }
                result.success(sendBytesToPeer(address, data))
            }
            "getAdapterStatus" -> result.success(currentAdapterStateString())
            else -> result.notImplemented()
        }
    }

    fun onAppResumed() {
        isForeground = true
        discoveryBurstUntilMs = System.currentTimeMillis() + DISCOVERY_BURST_MS
        refreshAdapterRefs()
        val state = currentAdapterStateString()
        emitState(state)
        evaluatePowerProfile(forceRestart = false)
        if (meshActive && state == "poweredOn" && powerModeOverride != "call_quiet" && (!scanningActive || !advertisingActive || gattServer == null)) {
            startRadioRoles()
        }
    }

    fun onAppBackgrounded() {
        isForeground = false
        evaluatePowerProfile(forceRestart = true)
    }

    private fun resolvePowerProfile(): PowerProfile {
        when (powerModeOverride) {
            "performance" -> return PowerProfile.PERFORMANCE
            "balanced" -> return PowerProfile.BALANCED
            "saver" -> return PowerProfile.POWER_SAVER
            "ultra", "background_standby" -> return PowerProfile.ULTRA_LOW_POWER
        }
        // Check background BEFORE charging so plugged-in overnight phones don't run 100% low-latency scans.
        if (!isForeground) {
            if (batteryPct <= CRITICAL_BATTERY_PCT) return PowerProfile.ULTRA_LOW_POWER
            return PowerProfile.POWER_SAVER
        }
        if (isCharging) return PowerProfile.PERFORMANCE
        if (System.currentTimeMillis() < discoveryBurstUntilMs) return PowerProfile.PERFORMANCE
        return PowerProfile.BALANCED
    }

    private fun evaluatePowerProfile(forceRestart: Boolean = false) {
        if (powerModeOverride == "call_quiet" || powerModeOverride == "background_standby") {
            if (powerModeOverride == "background_standby") {
                currentProfile = PowerProfile.ULTRA_LOW_POWER
            }
            cancelDutyCycle()
            stopScanningOnly()
            return
        }
        val next = resolvePowerProfile()
        val changed = next != currentProfile
        currentProfile = next
        if (!meshActive || bluetoothAdapter?.isEnabled != true) return
        if (changed || forceRestart) {
            scheduleDutyCycleScan(immediate = true)
            if (serviceAdded) restartAdvertising()
        }
    }

    private fun handleStartMesh(result: MethodChannel.Result) {
        refreshAdapterRefs()
        if (!context.packageManager.hasSystemFeature(PackageManager.FEATURE_BLUETOOTH_LE)) {
            emitState("unsupported")
            result.error("UNSUPPORTED", "BLE hardware not supported", null)
            return
        }
        val adapter = bluetoothAdapter
        if (adapter == null) {
            emitState("unsupported")
            result.error("UNSUPPORTED", "Bluetooth adapter unavailable", null)
            return
        }
        if (!hasBlePermissions()) {
            emitState("unauthorized")
            result.error("UNAUTHORIZED", "Missing Bluetooth runtime permissions", null)
            return
        }
        registerSystemReceiver()
        meshActive = true
        discoveryBurstUntilMs = System.currentTimeMillis() + DISCOVERY_BURST_MS
        if (!adapter.isEnabled) {
            stopRadioRoles()
            emitState("poweredOff")
            result.success("poweredOff")
            return
        }
        startRadioRoles()
        emitState("poweredOn")
        result.success("poweredOn")
    }

    private fun registerSystemReceiver() {
        if (receiverRegistered) return
        val filter = IntentFilter().apply {
            addAction(BluetoothAdapter.ACTION_STATE_CHANGED)
            addAction(Intent.ACTION_BATTERY_CHANGED)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            context.registerReceiver(systemReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            context.registerReceiver(systemReceiver, filter)
        }
        receiverRegistered = true
    }

    private fun hasBlePermissions(): Boolean {
        val perms = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            arrayOf(
                Manifest.permission.BLUETOOTH_SCAN,
                Manifest.permission.BLUETOOTH_ADVERTISE,
                Manifest.permission.BLUETOOTH_CONNECT,
            )
        } else {
            arrayOf(
                Manifest.permission.ACCESS_FINE_LOCATION,
                Manifest.permission.BLUETOOTH,
                Manifest.permission.BLUETOOTH_ADMIN,
            )
        }
        return perms.all {
            ContextCompat.checkSelfPermission(context, it) == PackageManager.PERMISSION_GRANTED
        }
    }

    private fun currentAdapterStateString(): String {
        if (!context.packageManager.hasSystemFeature(PackageManager.FEATURE_BLUETOOTH_LE)) return "unsupported"
        val adapter = bluetoothAdapter ?: return "unsupported"
        if (!hasBlePermissions()) return "unauthorized"
        return if (adapter.isEnabled) "poweredOn" else "poweredOff"
    }

    @SuppressLint("MissingPermission")
    private fun startRadioRoles() {
        refreshAdapterRefs()
        val adapter = bluetoothAdapter ?: return
        if (!adapter.isEnabled || !hasBlePermissions()) return

        currentProfile = resolvePowerProfile()
        advRetries = 0
        scanRetries = 0
        try {
            setupGattServer()
            scheduleDutyCycleScan(immediate = true)
            if (serviceAdded) startAdvertising(adapter)
        } catch (e: SecurityException) {
            Log.w(TAG, "SecurityException starting BLE roles: ${e.message}")
            emitState("unauthorized")
        }
    }

    @SuppressLint("MissingPermission")
    private fun setupGattServer() {
        if (gattServer != null) return
        val mgr = bluetoothManager ?: return
        val server = mgr.openGattServer(context, gattServerCallback) ?: return

        val service = BluetoothGattService(SERVICE_UUID, BluetoothGattService.SERVICE_TYPE_PRIMARY)
        val meshChar = BluetoothGattCharacteristic(
            CHARACTERISTIC_UUID,
            BluetoothGattCharacteristic.PROPERTY_READ or
                BluetoothGattCharacteristic.PROPERTY_WRITE or
                BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE or
                BluetoothGattCharacteristic.PROPERTY_NOTIFY,
            BluetoothGattCharacteristic.PERMISSION_READ or BluetoothGattCharacteristic.PERMISSION_WRITE,
        )
        meshChar.addDescriptor(
            BluetoothGattDescriptor(
                CCCD_UUID,
                BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE,
            ),
        )
        service.addCharacteristic(meshChar)
        serverCharacteristic = meshChar
        gattServer = server
        serviceAdded = false
        val added = try {
            server.addService(service)
        } catch (_: Throwable) {
            false
        }
        if (!added) {
            try { server.close() } catch (_: Throwable) {}
            gattServer = null
            serverCharacteristic = null
        }
    }

    @SuppressLint("MissingPermission")
    private fun startAdvertising(adapter: BluetoothAdapter) {
        if (advertisingActive || advertisingStarting || !meshActive || !adapter.isEnabled) return
        val adv = adapter.bluetoothLeAdvertiser ?: return
        advertisingStarting = true
        advertiser = adv
        val profile = currentProfile
        val settings = AdvertiseSettings.Builder()
            .setAdvertiseMode(profile.advMode)
            .setTxPowerLevel(profile.txPower)
            .setConnectable(true)
            .build()
        val data = AdvertiseData.Builder()
            .setIncludeDeviceName(false)
            .setIncludeTxPowerLevel(false)
            .addServiceUuid(ParcelUuid(SERVICE_UUID))
            .build()
        if (myPeerIdBytes.size == 8) {
            val scanResponse = AdvertiseData.Builder()
                .setIncludeDeviceName(false)
                .setIncludeTxPowerLevel(false)
                .addServiceData(ParcelUuid(SERVICE_UUID), myPeerIdBytes)
                .build()
            adv.startAdvertising(settings, data, scanResponse, advertiseCallback)
        } else {
            adv.startAdvertising(settings, data, advertiseCallback)
        }
    }

    @SuppressLint("MissingPermission")
    private fun restartAdvertising() {
        try {
            advertiser?.stopAdvertising(advertiseCallback)
        } catch (_: Throwable) {}
        advertisingActive = false
        advertisingStarting = false
        mainHandler.postDelayed({
            val adapter = bluetoothAdapter
            if (meshActive && serviceAdded && adapter != null && adapter.isEnabled) {
                startAdvertising(adapter)
            }
        }, 120L)
    }

    @SuppressLint("MissingPermission")
    private fun scheduleDutyCycleScan(immediate: Boolean) {
        cancelDutyCycle()
        val adapter = bluetoothAdapter ?: return
        if (!meshActive || powerModeOverride == "call_quiet" || !adapter.isEnabled || !hasBlePermissions()) return

        currentProfile = resolvePowerProfile()
        val profile = currentProfile

        if (profile.scanOffMs <= 0L) {
            stopScanningOnly()
            startScanningOnce(adapter, profile.scanMode)
            val remainingBurst = discoveryBurstUntilMs - System.currentTimeMillis()
            if (remainingBurst > 0L) {
                val settleTask = Runnable { evaluatePowerProfile() }
                dutyCycleRunnable = settleTask
                mainHandler.postDelayed(settleTask, remainingBurst + 250L)
            }
            return
        }

        if (immediate) {
            stopScanningOnly()
            startScanningOnce(adapter, profile.scanMode)
            val offTask = Runnable {
                stopScanningOnly()
                if (!meshActive || bluetoothAdapter?.isEnabled != true) return@Runnable
                val onTask = Runnable { scheduleDutyCycleScan(immediate = true) }
                dutyCycleRunnable = onTask
                mainHandler.postDelayed(onTask, currentProfile.scanOffMs)
            }
            dutyCycleRunnable = offTask
            mainHandler.postDelayed(offTask, profile.scanOnMs)
        }
    }

    @SuppressLint("MissingPermission")
    private fun startScanningOnce(adapter: BluetoothAdapter, scanMode: Int) {
        if (scanningActive || !meshActive || !adapter.isEnabled) return
        val leScanner = adapter.bluetoothLeScanner ?: return
        scanner = leScanner
        val filter = ScanFilter.Builder().setServiceUuid(ParcelUuid(SERVICE_UUID)).build()
        val settings = ScanSettings.Builder().setScanMode(scanMode).build()
        try {
            leScanner.startScan(listOf(filter), settings, scanCallback)
            scanningActive = true
        } catch (_: SecurityException) {
            scanningActive = false
        }
    }

    @SuppressLint("MissingPermission")
    private fun stopScanningOnly() {
        if (!scanningActive) return
        scanningActive = false
        try {
            scanner?.stopScan(scanCallback)
        } catch (_: Throwable) {}
    }

    @SuppressLint("MissingPermission")
    private fun stopRadioRoles() {
        cancelDutyCycle()
        stopScanningOnly()
        advertisingActive = false
        advertisingStarting = false
        serviceAdded = false
        mainHandler.removeCallbacksAndMessages(null)
        connectTimeouts.clear()
        try {
            advertiser?.stopAdvertising(advertiseCallback)
        } catch (_: Throwable) {}
        scanner = null
        advertiser = null
        for (gatt in connectingGatts.values) {
            try { gatt.close() } catch (_: Throwable) {}
        }
        connectingGatts.clear()
        for (link in centralPeers.values) {
            link.setupTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
            link.setupTimeoutRunnable = null
            link.writeTimeoutRunnable = null
            try { gattServer?.cancelConnection(link.gatt.device) } catch (_: Throwable) {}
            try { link.gatt.close() } catch (_: Throwable) {}
        }
        centralPeers.clear()
        connectingAddresses.clear()
        connectCooldownUntil.clear()
        connectFailureCount.clear()
        scanRssi.clear()
        peripheralPeers.clear()
        pendingPreparedWrites.clear()
        try {
            gattServer?.close()
        } catch (_: Throwable) {}
        gattServer = null
        serverCharacteristic = null
    }

    private fun activeConnectionCount(): Int =
        (centralPeers.keys + peripheralPeers.keys + connectingAddresses).size

    private val advertiseCallback = object : AdvertiseCallback() {
        override fun onStartSuccess(settingsInEffect: AdvertiseSettings?) {
            advertisingStarting = false
            advertisingActive = true
            advRetries = 0
        }

        override fun onStartFailure(errorCode: Int) {
            advertisingStarting = false
            advertisingActive = false
            if (errorCode == ADVERTISE_FAILED_ALREADY_STARTED) {
                advertisingActive = true
                return
            }
            if (meshActive && bluetoothAdapter?.isEnabled == true && serviceAdded && advRetries < 3) {
                advRetries++
                mainHandler.postDelayed({ bluetoothAdapter?.let { startAdvertising(it) } }, 900L * advRetries)
            }
        }
    }

    private val scanCallback = object : ScanCallback() {
        override fun onScanFailed(errorCode: Int) {
            scanningActive = false
            if (errorCode == SCAN_FAILED_ALREADY_STARTED) {
                scanningActive = true
                return
            }
            if (meshActive && bluetoothAdapter?.isEnabled == true && scanRetries < 3) {
                scanRetries++
                mainHandler.postDelayed({ scheduleDutyCycleScan(immediate = true) }, 1000L * scanRetries)
            }
        }

        @SuppressLint("MissingPermission")
        override fun onScanResult(callbackType: Int, result: ScanResult) {
            if (!meshActive || !hasBlePermissions()) return
            val device = result.device ?: return
            val addr = device.address ?: return
            if (scanRssi.size >= 128 && !scanRssi.containsKey(addr)) {
                scanRssi.keys.firstOrNull()?.let { scanRssi.remove(it) }
            }
            scanRssi[addr] = result.rssi
            if (connectCooldownUntil.size >= 128) {
                val nowPrune = System.currentTimeMillis()
                connectCooldownUntil.entries.removeIf { it.value <= nowPrune }
            }
            val now = System.currentTimeMillis()
            if (now < (connectCooldownUntil[addr] ?: 0L)) return
            if (activeConnectionCount() >= MAX_CONNECTIONS) return
            if (centralPeers.containsKey(addr) || !connectingAddresses.add(addr)) return

            mainHandler.post {
                if (!meshActive || bluetoothAdapter?.isEnabled != true) {
                    connectingAddresses.remove(addr)
                    return@post
                }
                try {
                    val gatt = device.connectGatt(context, false, gattClientCallback, BluetoothDevice.TRANSPORT_LE)
                    if (gatt == null) {
                        connectingAddresses.remove(addr)
                        scheduleReconnectBackoff(addr)
                        return@post
                    }
                    connectingGatts[addr] = gatt
                    val timeoutRunnable = Runnable {
                        if (connectingAddresses.remove(addr)) {
                            connectingGatts.remove(addr)
                            scheduleReconnectBackoff(addr)
                            try { gatt.close() } catch (_: Throwable) {}
                        }
                    }
                    connectTimeouts[addr] = timeoutRunnable
                    mainHandler.postDelayed(timeoutRunnable, CONNECT_TIMEOUT_MS)
                } catch (_: Throwable) {
                    connectingAddresses.remove(addr)
                    scheduleReconnectBackoff(addr)
                }
            }
        }
    }

    private fun clearConnectTimeout(addr: String) {
        connectTimeouts.remove(addr)?.let { mainHandler.removeCallbacks(it) }
    }

    private fun tryRefreshGattCache(gatt: BluetoothGatt) {
        try {
            gatt.javaClass.getMethod("refresh").invoke(gatt)
        } catch (_: Throwable) {}
    }

    private val gattClientCallback = object : BluetoothGattCallback() {
        @SuppressLint("MissingPermission")
        override fun onConnectionStateChange(gatt: BluetoothGatt, status: Int, newState: Int) {
            val addr = gatt.device.address
            clearConnectTimeout(addr)
            connectingGatts.remove(addr)

            if (status != BluetoothGatt.GATT_SUCCESS || newState != BluetoothProfile.STATE_CONNECTED) {
                connectingAddresses.remove(addr)
                scheduleReconnectBackoff(addr)
                val removed = centralPeers.remove(addr)
                removed?.setupTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
                removed?.writeTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
                tryRefreshGattCache(gatt)
                try { gatt.close() } catch (_: Throwable) {}
                if (removed != null && !peripheralPeers.containsKey(addr)) {
                    emitPeerDisconnected(addr)
                } else if (removed != null) {
                    emitMtuChanged(addr, effectiveMtuFor(addr))
                }
                return
            }

            connectingAddresses.remove(addr)
            val link = CentralPeerLink(gatt = gatt)
            centralPeers[addr] = link
            val setupWatchdog = Runnable {
                val current = centralPeers[addr]
                if (current === link && !link.ready) {
                    Log.w(TAG, "GATT setup stalled for $addr; resetting link")
                    closeBadCentralLink(addr, gatt)
                }
            }
            link.setupTimeoutRunnable = setupWatchdog
            mainHandler.postDelayed(setupWatchdog, 6000L)

            mainHandler.postDelayed({
                if (centralPeers[addr] !== link) return@postDelayed
                try {
                    val requested = gatt.requestMtu(517)
                    if (!requested) {
                        requestDiscoverServicesOnce(link)
                    } else {
                        mainHandler.postDelayed({
                            if (centralPeers[addr] === link && !link.servicesRequested) requestDiscoverServicesOnce(link)
                        }, 1200L)
                    }
                } catch (_: SecurityException) {
                    closeBadCentralLink(addr, gatt)
                }
            }, 120L)
        }

        @SuppressLint("MissingPermission")
        private fun requestDiscoverServicesOnce(link: CentralPeerLink) {
            if (link.servicesRequested) return
            link.servicesRequested = true
            try { link.gatt.discoverServices() } catch (_: SecurityException) {}
        }

        @SuppressLint("MissingPermission")
        override fun onMtuChanged(gatt: BluetoothGatt, mtu: Int, status: Int) {
            val addr = gatt.device.address
            val link = centralPeers[addr] ?: return
            if (status == BluetoothGatt.GATT_SUCCESS && mtu >= 23) {
                link.mtu = mtu
                if (link.ready) {
                    emitMtuChanged(addr, effectiveMtuFor(addr))
                }
            }
            mainHandler.post {
                if (centralPeers[addr] === link) requestDiscoverServicesOnce(link)
            }
        }

        @SuppressLint("MissingPermission")
        override fun onServicesDiscovered(gatt: BluetoothGatt, status: Int) {
            val addr = gatt.device.address
            val link = centralPeers[addr] ?: return
            if (status != BluetoothGatt.GATT_SUCCESS) {
                closeBadCentralLink(addr, gatt)
                return
            }
            val meshChar = gatt.getService(SERVICE_UUID)?.getCharacteristic(CHARACTERISTIC_UUID)
            if (meshChar == null) {
                closeBadCentralLink(addr, gatt)
                return
            }
            link.characteristic = meshChar
            enableNotifications(addr, link, meshChar)
        }

        @SuppressLint("MissingPermission")
        private fun closeBadCentralLink(addr: String, gatt: BluetoothGatt) {
            val removed = centralPeers.remove(addr)
            removed?.setupTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
            removed?.setupTimeoutRunnable = null
            removed?.writeTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
            removed?.writeTimeoutRunnable = null
            scheduleReconnectBackoff(addr)
            tryRefreshGattCache(gatt)
            try {
                gatt.disconnect()
                gatt.close()
            } catch (_: Throwable) {}
            if (removed != null && !peripheralPeers.containsKey(addr)) {
                emitPeerDisconnected(addr)
            }
        }

        @SuppressLint("MissingPermission")
        private fun markCentralReady(addr: String, link: CentralPeerLink) {
            link.setupTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
            link.setupTimeoutRunnable = null
            link.ready = link.characteristic != null
            if (link.ready) {
                connectFailureCount.remove(addr)
                connectCooldownUntil.remove(addr)
                emitPeerConnected(addr, scanRssi[addr], effectiveMtuFor(addr))
            }
        }

        @SuppressLint("MissingPermission")
        private fun enableNotifications(addr: String, link: CentralPeerLink, meshChar: BluetoothGattCharacteristic) {
            try {
                link.gatt.setCharacteristicNotification(meshChar, true)
                val cccd = meshChar.getDescriptor(CCCD_UUID)
                if (cccd != null) {
                    val ok = writeDescriptorCompat(link.gatt, cccd, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE)
                    if (ok) return
                    if (link.cccdAttempts < 3) {
                        link.cccdAttempts++
                        mainHandler.postDelayed({
                            if (centralPeers[addr] === link) enableNotifications(addr, link, meshChar)
                        }, 200L)
                        return
                    }
                    closeBadCentralLink(addr, link.gatt)
                    return
                }
            } catch (_: SecurityException) {
                closeBadCentralLink(addr, link.gatt)
                return
            }
            markCentralReady(addr, link)
        }

        override fun onDescriptorWrite(gatt: BluetoothGatt, descriptor: BluetoothGattDescriptor, status: Int) {
            val addr = gatt.device.address
            val link = centralPeers[addr] ?: return
            if (descriptor.uuid != CCCD_UUID) return
            if (status == BluetoothGatt.GATT_SUCCESS) {
                markCentralReady(addr, link)
            } else {
                val meshChar = link.characteristic
                if (meshChar != null && link.cccdAttempts < 3) {
                    link.cccdAttempts++
                    mainHandler.postDelayed({
                        if (centralPeers[addr] === link) enableNotifications(addr, link, meshChar)
                    }, 220L)
                } else {
                    Log.w(TAG, "CCCD write failed status=$status for $addr; closing link")
                    closeBadCentralLink(addr, gatt)
                }
            }
        }

        override fun onCharacteristicWrite(gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic, status: Int) {
            val link = centralPeers[gatt.device.address] ?: return
            synchronized(lock) {
                link.writeTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
                link.writeTimeoutRunnable = null
                link.writeInFlight = false
                val sent = link.inFlightFrame
                link.inFlightFrame = null
                if (status != BluetoothGatt.GATT_SUCCESS && sent != null && sent.attempts < 3) {
                    sent.attempts++
                    link.writeQueue.addFirst(sent)
                    mainHandler.postDelayed({
                        synchronized(lock) {
                            if (meshActive && centralPeers[gatt.device.address] === link) drainCentralWriteQueueLocked(link)
                        }
                    }, 60L)
                    return
                }
                drainCentralWriteQueueLocked(link)
            }
        }

        @Deprecated("Deprecated in API 33")
        override fun onCharacteristicChanged(gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic) {
            if (characteristic.uuid == CHARACTERISTIC_UUID) {
                val value = characteristic.value ?: return
                if (value.isNotEmpty() && value.size <= MAX_FRAME_BYTES) emitPacketReceived(gatt.device.address, value)
            }
        }

        override fun onCharacteristicChanged(gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic, value: ByteArray) {
            if (characteristic.uuid == CHARACTERISTIC_UUID && value.isNotEmpty() && value.size <= MAX_FRAME_BYTES) {
                emitPacketReceived(gatt.device.address, value)
            }
        }
    }

    private val gattServerCallback = object : BluetoothGattServerCallback() {
        @SuppressLint("MissingPermission")
        override fun onServiceAdded(status: Int, service: BluetoothGattService?) {
            if (service?.uuid == SERVICE_UUID && status == BluetoothGatt.GATT_SUCCESS) {
                serviceAdded = true
                mainHandler.post { bluetoothAdapter?.let { startAdvertising(it) } }
            } else {
                serviceAdded = false
                try { gattServer?.close() } catch (_: Throwable) {}
                gattServer = null
                serverCharacteristic = null
            }
        }

        override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) {
            val addr = device.address
            if (newState == BluetoothProfile.STATE_CONNECTED) {
                if (activeConnectionCount() < MAX_CONNECTIONS || peripheralPeers.containsKey(addr)) {
                    peripheralPeers.putIfAbsent(addr, PeripheralPeerLink(device = device))
                }
            } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                pendingPreparedWrites.remove(addr)
                val removed = peripheralPeers.remove(addr)
                if (removed != null) {
                    removed.notifyTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
                    removed.notifyTimeoutRunnable = null
                }
                if (removed != null && !centralPeers.containsKey(addr)) emitPeerDisconnected(addr)
            }
        }

        override fun onMtuChanged(device: BluetoothDevice, mtu: Int) {
            val addr = device.address
            val link = peripheralPeers.computeIfAbsent(addr) { PeripheralPeerLink(device = device) }
            if (mtu >= 23) {
                link.mtu = mtu
                if (link.notificationsEnabled) {
                    emitMtuChanged(addr, effectiveMtuFor(addr))
                }
            }
        }

        @SuppressLint("MissingPermission")
        override fun onCharacteristicReadRequest(device: BluetoothDevice, requestId: Int, offset: Int, characteristic: BluetoothGattCharacteristic) {
            if (characteristic.uuid == CHARACTERISTIC_UUID) {
                gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, ByteArray(0))
            } else {
                gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, 0, null)
            }
        }

        @SuppressLint("MissingPermission")
        override fun onDescriptorWriteRequest(
            device: BluetoothDevice,
            requestId: Int,
            descriptor: BluetoothGattDescriptor,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray?,
        ) {
            if (descriptor.uuid == CCCD_UUID) {
                if (activeConnectionCount() >= MAX_CONNECTIONS && !peripheralPeers.containsKey(device.address)) {
                    if (responseNeeded) gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, 0, null)
                    return
                }
                val enabled = value?.contentEquals(BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE) == true
                val link = peripheralPeers.computeIfAbsent(device.address) { PeripheralPeerLink(device = device) }
                link.notificationsEnabled = enabled
                if (responseNeeded) gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, value)
                if (enabled) emitPeerConnected(device.address, scanRssi[device.address], effectiveMtuFor(device.address))
            } else if (responseNeeded) {
                gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, 0, null)
            }
        }

        @SuppressLint("MissingPermission")
        override fun onCharacteristicWriteRequest(
            device: BluetoothDevice,
            requestId: Int,
            characteristic: BluetoothGattCharacteristic,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray?,
        ) {
            if (characteristic.uuid == CHARACTERISTIC_UUID && value != null) {
                if (preparedWrite) {
                    val buf = pendingPreparedWrites.computeIfAbsent(device.address) { java.io.ByteArrayOutputStream() }
                    if (buf.size() + value.size <= MAX_FRAME_BYTES) {
                        buf.write(value)
                        if (responseNeeded) gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, value)
                    } else if (responseNeeded) {
                        pendingPreparedWrites.remove(device.address)
                        gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, offset, null)
                    }
                    return
                }
                if (responseNeeded) gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
                if (value.isNotEmpty() && value.size <= MAX_FRAME_BYTES) emitPacketReceived(device.address, value)
            } else if (responseNeeded) {
                gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, 0, null)
            }
        }

        @SuppressLint("MissingPermission")
        override fun onExecuteWrite(device: BluetoothDevice, requestId: Int, execute: Boolean) {
            val buf = pendingPreparedWrites.remove(device.address)
            if (execute && buf != null) {
                val assembled = buf.toByteArray()
                if (assembled.isNotEmpty() && assembled.size <= MAX_FRAME_BYTES) {
                    emitPacketReceived(device.address, assembled)
                }
            }
            gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
        }

        override fun onNotificationSent(device: BluetoothDevice, status: Int) {
            val link = peripheralPeers[device.address] ?: return
            synchronized(lock) {
                link.notifyTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
                link.notifyTimeoutRunnable = null
                link.notifyInFlight = false
                drainPeripheralNotifyQueueLocked(link)
            }
        }
    }

    private fun effectiveMtuFor(address: String): Int {
        val central = centralPeers[address]
        if (central != null && central.ready && central.characteristic != null) {
            return central.mtu.coerceAtLeast(23)
        }
        val peripheral = peripheralPeers[address]
        if (peripheral != null && peripheral.notificationsEnabled) {
            return peripheral.mtu.coerceAtLeast(23)
        }
        return 23
    }

    private fun broadcastBytes(data: ByteArray, excludeAddress: String?): Boolean {
        val addresses = (centralPeers.keys + peripheralPeers.keys).toSet()
        var anySent = false
        for (addr in addresses) {
            if (addr != excludeAddress && sendBytesToPeer(addr, data)) {
                anySent = true
            }
        }
        return anySent
    }

    private fun sendBytesToPeer(address: String, data: ByteArray): Boolean {
        val central = centralPeers[address]
        if (central != null && central.ready && central.characteristic != null) {
            val centralMax = (central.mtu - 3).coerceAtLeast(20)
            if (data.size <= centralMax) {
                synchronized(lock) {
                    if (central.writeQueue.size >= 4096) central.writeQueue.removeFirst()
                    central.writeQueue.addLast(OutboundFrame(data))
                    drainCentralWriteQueueLocked(central)
                }
                return true
            }
            emitMtuChanged(address, effectiveMtuFor(address))
            return false
        }
        val peripheral = peripheralPeers[address]
        if (peripheral != null && peripheral.notificationsEnabled && serverCharacteristic != null) {
            val peripheralMax = (peripheral.mtu - 3).coerceAtLeast(20)
            if (data.size <= peripheralMax) {
                synchronized(lock) {
                    if (peripheral.notifyQueue.size >= 4096) peripheral.notifyQueue.removeFirst()
                    peripheral.notifyQueue.addLast(OutboundFrame(data))
                    drainPeripheralNotifyQueueLocked(peripheral)
                }
                return true
            }
            emitMtuChanged(address, effectiveMtuFor(address))
            return false
        }
        return false
    }

    @SuppressLint("MissingPermission")
    private fun drainCentralWriteQueueLocked(link: CentralPeerLink) {
        if (link.writeInFlight || link.writeQueue.isEmpty()) return
        val meshChar = link.characteristic ?: return
        val next = link.writeQueue.first()
        val maxPayload = (link.mtu - 3).coerceAtLeast(20)
        if (next.bytes.size > maxPayload) {
            Log.w(TAG, "Dropping oversized central BLE frame ${next.bytes.size} > $maxPayload")
            link.writeQueue.removeFirst()
            drainCentralWriteQueueLocked(link)
            return
        }
        link.writeInFlight = true
        val ok = writeCharacteristicCompat(link.gatt, meshChar, next.bytes, BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT)
        if (ok) {
            link.inFlightFrame = link.writeQueue.removeFirst()
            link.writeTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
            val watchdog = Runnable {
                synchronized(lock) {
                    if (link.writeInFlight) {
                        link.writeInFlight = false
                        link.inFlightFrame = null
                        drainCentralWriteQueueLocked(link)
                    }
                }
            }
            link.writeTimeoutRunnable = watchdog
            mainHandler.postDelayed(watchdog, IO_WATCHDOG_MS)
        } else {
            link.writeInFlight = false
            next.attempts++
            if (next.attempts <= 16) {
                mainHandler.postDelayed({
                    synchronized(lock) {
                        if (meshActive && centralPeers.values.any { it === link }) drainCentralWriteQueueLocked(link)
                    }
                }, 45L)
            } else {
                link.writeQueue.clear()
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun drainPeripheralNotifyQueueLocked(link: PeripheralPeerLink) {
        if (link.notifyInFlight || link.notifyQueue.isEmpty()) return
        val server = gattServer ?: return
        val meshChar = serverCharacteristic ?: return
        val next = link.notifyQueue.first()
        val maxPayload = (link.mtu - 3).coerceAtLeast(20)
        if (next.bytes.size > maxPayload) {
            Log.w(TAG, "Dropping oversized peripheral BLE frame ${next.bytes.size} > $maxPayload")
            link.notifyQueue.removeFirst()
            drainPeripheralNotifyQueueLocked(link)
            return
        }
        link.notifyInFlight = true
        val ok = notifyCharacteristicCompat(server, link.device, meshChar, next.bytes)
        if (ok) {
            link.notifyQueue.removeFirst()
            link.notifyTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
            val watchdog = Runnable {
                synchronized(lock) {
                    if (link.notifyInFlight) {
                        link.notifyInFlight = false
                        drainPeripheralNotifyQueueLocked(link)
                    }
                }
            }
            link.notifyTimeoutRunnable = watchdog
            mainHandler.postDelayed(watchdog, IO_WATCHDOG_MS)
        } else {
            link.notifyInFlight = false
            next.attempts++
            if (next.attempts <= 16) {
                mainHandler.postDelayed({
                    synchronized(lock) {
                        if (meshActive && peripheralPeers.values.any { it === link }) drainPeripheralNotifyQueueLocked(link)
                    }
                }, 35L)
            } else {
                link.notifyQueue.clear()
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun writeCharacteristicCompat(gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic, value: ByteArray, writeType: Int): Boolean {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                gatt.writeCharacteristic(characteristic, value, writeType) == BluetoothStatusCodes.SUCCESS
            } else {
                @Suppress("DEPRECATION")
                characteristic.writeType = writeType
                @Suppress("DEPRECATION")
                characteristic.value = value
                @Suppress("DEPRECATION")
                gatt.writeCharacteristic(characteristic)
            }
        } catch (_: SecurityException) {
            false
        }
    }

    @SuppressLint("MissingPermission")
    private fun writeDescriptorCompat(gatt: BluetoothGatt, descriptor: BluetoothGattDescriptor, value: ByteArray): Boolean {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                gatt.writeDescriptor(descriptor, value) == BluetoothStatusCodes.SUCCESS
            } else {
                @Suppress("DEPRECATION")
                descriptor.value = value
                @Suppress("DEPRECATION")
                gatt.writeDescriptor(descriptor)
            }
        } catch (_: SecurityException) {
            false
        }
    }

    @SuppressLint("MissingPermission")
    private fun notifyCharacteristicCompat(server: BluetoothGattServer, device: BluetoothDevice, characteristic: BluetoothGattCharacteristic, value: ByteArray): Boolean {
        return synchronized(serverNotifyLock) {
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    server.notifyCharacteristicChanged(device, characteristic, false, value) == BluetoothStatusCodes.SUCCESS
                } else {
                    @Suppress("DEPRECATION")
                    characteristic.value = value
                    @Suppress("DEPRECATION")
                    server.notifyCharacteristicChanged(device, characteristic, false)
                }
            } catch (_: SecurityException) {
                false
            }
        }
    }

    private fun decodeHex8(hex: String): ByteArray {
        val clean = hex.trim().lowercase().take(16)
        if (clean.length < 16) return ByteArray(0)
        return try {
            ByteArray(8) { idx -> clean.substring(idx * 2, idx * 2 + 2).toInt(16).toByte() }
        } catch (_: Throwable) {
            ByteArray(0)
        }
    }

    private fun emitState(state: String) {
        mainHandler.post { eventSink?.success(mapOf("event" to "stateChanged", "state" to state)) }
    }

    private fun emitPeerConnected(address: String, rssi: Int?, mtu: Int = 23) {
        mainHandler.post {
            eventSink?.success(
                mapOf(
                    "event" to "peerConnected",
                    "peerAddress" to address,
                    "rssi" to rssi,
                    "mtu" to mtu.coerceAtLeast(23),
                ),
            )
        }
    }

    private fun emitMtuChanged(address: String, mtu: Int) {
        mainHandler.post {
            eventSink?.success(
                mapOf(
                    "event" to "mtuChanged",
                    "peerAddress" to address,
                    "mtu" to mtu.coerceAtLeast(23),
                ),
            )
        }
    }

    private fun emitPeerDisconnected(address: String) {
        mainHandler.post { eventSink?.success(mapOf("event" to "peerDisconnected", "peerAddress" to address)) }
    }

    private fun emitPacketReceived(address: String, data: ByteArray) {
        mainHandler.post {
            eventSink?.success(mapOf("event" to "packetReceived", "peerAddress" to address, "data" to data))
        }
    }

    fun dispose() {
        meshActive = false
        cancelScheduledStartRoles()
        stopRadioRoles()
        if (receiverRegistered) {
            try { context.unregisterReceiver(systemReceiver) } catch (_: Throwable) {}
            receiverRegistered = false
        }
        methodChannel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
    }
}
