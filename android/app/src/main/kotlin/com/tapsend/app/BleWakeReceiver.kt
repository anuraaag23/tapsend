package com.tapsend.app

import android.Manifest
import android.annotation.SuppressLint
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.bluetooth.le.BluetoothLeScanner
import android.bluetooth.le.ScanResult
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.BitmapFactory
import android.media.AudioAttributes
import android.media.RingtoneManager
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedReader
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.util.concurrent.Executors

class BleWakeReceiver : BroadcastReceiver() {
    companion object {
        const val ACTION_DECLINE_CALL = "com.tapsend.app.ACTION_DECLINE_WAKE_CALL"
        const val EXTRA_SENDER_IP = "sender_ip"
        const val EXTRA_SENDER_PORT = "sender_port"
        const val EXTRA_SENDER_ID = "sender_id"
        const val EXTRA_SENDER_NAME = "sender_name"
        const val EXTRA_IS_VIDEO = "is_video"
        const val EXTRA_CALL_ID = "call_id"
        const val EXTRA_WAKE_OPEN_PEER_ID = "wake_open_peer_id"
        const val EXTRA_WAKE_ACTION = "wake_action"
        const val CALL_NOTIFICATION_ID = 9999
        const val WAKE_FALLBACK_NOTIFICATION_ID = 9998

        private const val MSG_CHANNEL_ID = "tapsend_messages_v2"
        private const val FILE_CHANNEL_ID = "tapsend_files_v2"
        private const val CALL_CHANNEL_ID = "tapsend_calls_v2"

        private const val WAKE_MSG_NOTIFICATION_BASE = 90000
        private const val WAKE_MSG_NOTIFICATION_SPAN = 990
        private const val WAKE_FILE_NOTIFICATION_ID = 99991
        private const val MAX_SYNC_BODY_BYTES = 65536
        private const val WAKE_SYNC_BUDGET_MS = 6500L

        private val networkExecutor = Executors.newSingleThreadExecutor()
        private val seenDedups = LinkedHashMap<String, Long>()

        private fun isPrivateLanIpv4(ip: String): Boolean {
            val parts = ip.split('.')
            if (parts.size != 4) return false
            val nums = IntArray(4)
            for (i in 0 until 4) {
                val v = parts[i].toIntOrNull() ?: return false
                if (v !in 0..255) return false
                nums[i] = v
            }
            val a = nums[0]
            val b = nums[1]
            return a == 10 || (a == 172 && b in 16..31) || (a == 192 && b == 168)
        }

        private fun readBoundedUtf8(stream: java.io.InputStream, maxBytes: Int): String {
            val buf = ByteArray(4096)
            val out = java.io.ByteArrayOutputStream()
            var total = 0
            while (total < maxBytes) {
                val n = stream.read(buf, 0, minOf(buf.size, maxBytes - total))
                if (n <= 0) break
                out.write(buf, 0, n)
                total += n
            }
            return out.toString("UTF-8")
        }
    }

    override fun onReceive(context: Context?, intent: Intent?) {
        val ctx = context?.applicationContext ?: return
        if (intent == null) return

        if (intent.action == ACTION_DECLINE_CALL) {
            handleDeclineAction(ctx, intent)
            return
        }

        val prefs = ctx.getSharedPreferences(BleWakeManager.PREFS_NAME, Context.MODE_PRIVATE)
        val myDeviceId = prefs.getString(BleWakeManager.KEY_MY_DEVICE_ID, "")?.trim() ?: ""
        if (myDeviceId.isEmpty()) return
        val myHash = BleWakeManager.sha256Prefix8(myDeviceId)

        val results = extractScanResults(intent)
        if (results.isEmpty()) return

        var matchedKind: Byte = 0
        var matchedIp = ""
        var matchedPort = 45456
        var matchedNonce = 0

        for (res in results) {
            val data = res.scanRecord?.getManufacturerSpecificData(BleWakeManager.MANUFACTURER_ID) ?: continue
            if (data.size < 19) continue
            if (data[0] != BleWakeManager.MAGIC_T || data[1] != BleWakeManager.MAGIC_W) continue

            var hashMatches = true
            for (i in 0 until 8) {
                if (data[3 + i] != myHash[i]) {
                    hashMatches = false
                    break
                }
            }
            if (!hashMatches) continue

            val ip = "${data[11].toInt() and 0xFF}.${data[12].toInt() and 0xFF}.${data[13].toInt() and 0xFF}.${data[14].toInt() and 0xFF}"
            val port = ((data[15].toInt() and 0xFF) shl 8) or (data[16].toInt() and 0xFF)
            val nonce = ((data[17].toInt() and 0xFF) shl 8) or (data[18].toInt() and 0xFF)
            matchedKind = data[2]
            matchedIp = ip
            matchedPort = if (port in 1024..65535) port else 45456
            matchedNonce = nonce
            break
        }

        if (matchedKind == 0.toByte() || matchedIp == "0.0.0.0" || !isPrivateLanIpv4(matchedIp)) return

        // Always cancel ringing notifications immediately on KIND_CALL_CANCEL, even during launch/transition
        if (matchedKind == BleWakeManager.KIND_CALL_CANCEL) {
            NotificationManagerCompat.from(ctx).cancel(CALL_NOTIFICATION_ID)
            NotificationManagerCompat.from(ctx).cancel(WAKE_FALLBACK_NOTIFICATION_ID)
            BleWakeManager.clearPendingWakeCallLaunch(ctx)
            return
        }

        // Ignore non-cancel wake pulses if Tap Send UI is actively in foreground (LocalServer + in-app stream handle it directly)
        if (TapSendService.isActivityVisible) return

        val dedupKey = "$matchedIp:$matchedPort:$matchedKind:$matchedNonce"
        val now = System.currentTimeMillis()
        synchronized(seenDedups) {
            val lastSeen = seenDedups[dedupKey] ?: 0L
            if (now - lastSeen < 7500L) return
            seenDedups[dedupKey] = now
            if (seenDedups.size > 32) {
                val oldest = seenDedups.keys.firstOrNull()
                if (oldest != null) seenDedups.remove(oldest)
            }
        }
        val persistedKey = prefs.getString(BleWakeManager.KEY_LAST_DEDUP_KEY, "")
        val persistedAt = prefs.getLong(BleWakeManager.KEY_LAST_DEDUP_AT, 0L)
        if (persistedKey == dedupKey && (now - persistedAt) < 7500L) return
        prefs.edit()
            .putString(BleWakeManager.KEY_LAST_DEDUP_KEY, dedupKey)
            .putLong(BleWakeManager.KEY_LAST_DEDUP_AT, now)
            .apply()

        val pendingResult = goAsync()
        networkExecutor.execute {
            try {
                syncPendingFromSender(ctx, myDeviceId, matchedKind, matchedIp, matchedPort)
            } finally {
                try { pendingResult.finish() } catch (_: Throwable) {}
            }
        }
    }

    private fun extractScanResults(intent: Intent): List<ScanResult> {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableArrayListExtra(
                BluetoothLeScanner.EXTRA_LIST_SCAN_RESULT,
                ScanResult::class.java,
            ) ?: emptyList()
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableArrayListExtra<ScanResult>(
                BluetoothLeScanner.EXTRA_LIST_SCAN_RESULT,
            ) ?: emptyList()
        }
    }

    private fun syncPendingFromSender(
        ctx: Context,
        myDeviceId: String,
        kind: Byte,
        senderIp: String,
        senderPort: Int,
    ) {
        var jsonText: String? = null
        val encodedPeer = URLEncoder.encode(myDeviceId, "UTF-8")
        val targetUrl = "http://$senderIp:$senderPort/api/pending_sync?peerId=$encodedPeer"
        val deadlineMs = System.currentTimeMillis() + WAKE_SYNC_BUDGET_MS

        for (attempt in 0..1) {
            if (System.currentTimeMillis() >= deadlineMs) break
            var conn: HttpURLConnection? = null
            try {
                conn = (URL(targetUrl).openConnection() as HttpURLConnection).apply {
                    requestMethod = "GET"
                    instanceFollowRedirects = false
                    connectTimeout = 1000
                    readTimeout = 1200
                    useCaches = false
                }
                if (conn.responseCode == HttpURLConnection.HTTP_OK) {
                    jsonText = conn.inputStream.use { readBoundedUtf8(it, MAX_SYNC_BODY_BYTES) }
                    break
                }
            } catch (_: Throwable) {
                if (attempt == 0 && System.currentTimeMillis() + 1200L < deadlineMs) {
                    try { Thread.sleep(200L) } catch (_: InterruptedException) {}
                }
            } finally {
                try { conn?.disconnect() } catch (_: Throwable) {}
            }
        }

        if (jsonText.isNullOrEmpty()) {
            // Even if Wi-Fi handshake hasn't warmed yet, alert user immediately so nothing goes unnoticed
            val label = when (kind) {
                BleWakeManager.KIND_VOICE_CALL -> "Incoming Voice Call"
                BleWakeManager.KIND_VIDEO_CALL -> "Incoming Video Call"
                BleWakeManager.KIND_FILE -> "Incoming File"
                else -> "New Message"
            }
            postSimpleLaunchNotification(
                ctx = ctx,
                channelId = if (kind == BleWakeManager.KIND_VOICE_CALL || kind == BleWakeManager.KIND_VIDEO_CALL) CALL_CHANNEL_ID else MSG_CHANNEL_ID,
                notificationId = WAKE_FALLBACK_NOTIFICATION_ID,
                title = label,
                body = "A Tap Send device on Wi-Fi ($senderIp) is trying to reach you. Tap to open.",
                senderId = "",
            )
            return
        }

        try {
            val root = JSONObject(jsonText)
            val senderId = root.optString("senderId", "")
            val senderName = root.optString("senderName", "Tap Send Peer").ifBlank { "Tap Send Peer" }

            // 1. Ingest queued messages and ACK sender immediately so checkmarks update
            val messages = root.optJSONArray("messages")
            val ackIds = JSONArray()
            if (messages != null && messages.length() > 0) {
                var latestText = ""
                for (i in 0 until messages.length()) {
                    val m = messages.optJSONObject(i) ?: continue
                    val mId = m.optString("id", "")
                    if (mId.isNotEmpty()) ackIds.put(mId)
                    BleWakeManager.enqueueCachedWakeMessage(ctx, m)
                    latestText = m.optString("content", latestText)
                }

                if (ackIds.length() > 0 && System.currentTimeMillis() < deadlineMs) {
                    sendAckToSender(senderIp, senderPort, myDeviceId, ackIds)
                }

                val summary = if (messages.length() == 1) {
                    latestText.ifBlank { "Sent you a message" }
                } else {
                    "${messages.length()} new messages · $latestText"
                }
                postSimpleLaunchNotification(
                    ctx = ctx,
                    channelId = MSG_CHANNEL_ID,
                    notificationId = ((senderId.ifEmpty { senderIp }.hashCode()) and 0x7FFFFFFF) % WAKE_MSG_NOTIFICATION_SPAN + WAKE_MSG_NOTIFICATION_BASE,
                    title = senderName,
                    body = summary,
                    senderId = senderId,
                )
            }

            // 2. Check pending files
            val pendingFiles = root.optJSONArray("pendingFiles")
            if (pendingFiles != null && pendingFiles.length() > 0) {
                val f = pendingFiles.optJSONObject(0)
                val fileName = f?.optString("fileName", "File") ?: "File"
                postSimpleLaunchNotification(
                    ctx = ctx,
                    channelId = FILE_CHANNEL_ID,
                    notificationId = WAKE_FILE_NOTIFICATION_ID,
                    title = "Incoming File from $senderName",
                    body = "$fileName · Tap to accept transfer",
                    senderId = senderId,
                )
            }

            // 3. Check active call offer
            val activeCall = root.optJSONObject("activeCall")
            if (activeCall != null) {
                val isVideo = activeCall.optBoolean("isVideo", false)
                val callId = activeCall.optString("callId", "")
                val callSenderId = activeCall.optString("senderId", senderId)
                val callSenderName = activeCall.optString("senderName", senderName)
                postIncomingCallNotification(
                    ctx = ctx,
                    senderId = callSenderId,
                    senderName = callSenderName,
                    senderIp = senderIp,
                    senderPort = senderPort,
                    isVideo = isVideo,
                    callId = callId,
                )
            } else if (kind == BleWakeManager.KIND_VOICE_CALL || kind == BleWakeManager.KIND_VIDEO_CALL) {
                // Caller already hung up or cancelled before sync finished; dismiss any stale ringing alert
                NotificationManagerCompat.from(ctx).cancel(CALL_NOTIFICATION_ID)
                NotificationManagerCompat.from(ctx).cancel(WAKE_FALLBACK_NOTIFICATION_ID)
                BleWakeManager.clearPendingWakeCallLaunch(ctx)
            }
        } catch (_: Throwable) {}
    }

    private fun sendAckToSender(
        senderIp: String,
        senderPort: Int,
        myDeviceId: String,
        messageIds: JSONArray,
    ) {
        var conn: HttpURLConnection? = null
        try {
            val payload = JSONObject()
                .put("peerId", myDeviceId)
                .put("messageIds", messageIds)
            conn = (URL("http://$senderIp:$senderPort/api/pending_ack").openConnection() as HttpURLConnection).apply {
                requestMethod = "POST"
                doOutput = true
                instanceFollowRedirects = false
                connectTimeout = 800
                readTimeout = 800
                setRequestProperty("Content-Type", "application/json")
            }
            OutputStreamWriter(conn.outputStream, Charsets.UTF_8).use { it.write(payload.toString()) }
            conn.responseCode
        } catch (_: Throwable) {
        } finally {
            try { conn?.disconnect() } catch (_: Throwable) {}
        }
    }

    private fun handleDeclineAction(ctx: Context, intent: Intent) {
        NotificationManagerCompat.from(ctx).cancel(CALL_NOTIFICATION_ID)
        NotificationManagerCompat.from(ctx).cancel(WAKE_FALLBACK_NOTIFICATION_ID)
        BleWakeManager.clearPendingWakeCallLaunch(ctx)
        val senderIp = intent.getStringExtra(EXTRA_SENDER_IP) ?: return
        if (!isPrivateLanIpv4(senderIp)) return
        val senderPort = intent.getIntExtra(EXTRA_SENDER_PORT, 45456).let { if (it in 1024..65535) it else 45456 }
        val prefs = ctx.getSharedPreferences(BleWakeManager.PREFS_NAME, Context.MODE_PRIVATE)
        val myDeviceId = prefs.getString(BleWakeManager.KEY_MY_DEVICE_ID, "") ?: ""
        val myName = prefs.getString(BleWakeManager.KEY_MY_DEVICE_NAME, "Peer") ?: "Peer"

        val pending = goAsync()
        networkExecutor.execute {
            var conn: HttpURLConnection? = null
            try {
                val payload = JSONObject()
                    .put("action", "decline")
                    .put("callerId", myDeviceId)
                    .put("peerId", myDeviceId)
                    .put("callerName", myName)
                    .put("peerName", myName)
                conn = (URL("http://$senderIp:$senderPort/api/call").openConnection() as HttpURLConnection).apply {
                    requestMethod = "POST"
                    doOutput = true
                    instanceFollowRedirects = false
                    connectTimeout = 1200
                    readTimeout = 1200
                    setRequestProperty("Content-Type", "application/json")
                }
                OutputStreamWriter(conn.outputStream, Charsets.UTF_8).use { it.write(payload.toString()) }
                conn.responseCode
            } catch (_: Throwable) {
            } finally {
                try { conn?.disconnect() } catch (_: Throwable) {}
                try { pending.finish() } catch (_: Throwable) {}
            }
        }
    }

    private fun ensureChannels(ctx: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val nm = ctx.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return

        if (nm.getNotificationChannel(MSG_CHANNEL_ID) == null) {
            val ch = NotificationChannel(MSG_CHANNEL_ID, "Tap Send Messages", NotificationManager.IMPORTANCE_HIGH).apply {
                description = "Incoming messages and quick alerts"
                enableVibration(true)
            }
            nm.createNotificationChannel(ch)
        }
        if (nm.getNotificationChannel(FILE_CHANNEL_ID) == null) {
            val ch = NotificationChannel(FILE_CHANNEL_ID, "Tap Send Files", NotificationManager.IMPORTANCE_HIGH).apply {
                description = "Incoming file alerts"
                enableVibration(true)
            }
            nm.createNotificationChannel(ch)
        }
        if (nm.getNotificationChannel(CALL_CHANNEL_ID) == null) {
            val ringUri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
            val attrs = AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
                .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                .build()
            val ch = NotificationChannel(CALL_CHANNEL_ID, "Tap Send Calls", NotificationManager.IMPORTANCE_HIGH).apply {
                description = "Incoming voice and video calls"
                enableVibration(true)
                setSound(ringUri, attrs)
            }
            nm.createNotificationChannel(ch)
        }
    }

    private fun canPostNotifications(ctx: Context): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            ContextCompat.checkSelfPermission(ctx, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        } else {
            true
        }
    }

    @SuppressLint("MissingPermission")
    private fun postSimpleLaunchNotification(
        ctx: Context,
        channelId: String,
        notificationId: Int,
        title: String,
        body: String,
        senderId: String,
    ) {
        if (!canPostNotifications(ctx)) return
        ensureChannels(ctx)

        val launchIntent = Intent(ctx, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            if (senderId.isNotEmpty()) {
                putExtra(EXTRA_WAKE_ACTION, "open_chat")
                putExtra(EXTRA_WAKE_OPEN_PEER_ID, senderId)
            }
        }
        val piFlags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        val contentPi = PendingIntent.getActivity(ctx, notificationId, launchIntent, piFlags)

        val largeIcon = try {
            BitmapFactory.decodeResource(ctx.resources, R.drawable.ic_notification_large)
        } catch (_: Throwable) {
            null
        }

        val builder = NotificationCompat.Builder(ctx, channelId)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setCategory(NotificationCompat.CATEGORY_MESSAGE)
            .setAutoCancel(true)
            .setContentIntent(contentPi)
            .setDefaults(NotificationCompat.DEFAULT_ALL)
        if (channelId == CALL_CHANNEL_ID) {
            builder.setTimeoutAfter(45_000L)
        }
        if (largeIcon != null) {
            builder.setLargeIcon(largeIcon)
        }

        try {
            NotificationManagerCompat.from(ctx).notify(notificationId, builder.build())
        } catch (_: Throwable) {}
    }

    @SuppressLint("MissingPermission")
    private fun postIncomingCallNotification(
        ctx: Context,
        senderId: String,
        senderName: String,
        senderIp: String,
        senderPort: Int,
        isVideo: Boolean,
        callId: String,
    ) {
        if (!canPostNotifications(ctx)) return
        ensureChannels(ctx)

        val piFlags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE

        val fullScreenIntent = Intent(ctx, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            putExtra(EXTRA_WAKE_ACTION, "open_call")
            putExtra(EXTRA_WAKE_OPEN_PEER_ID, senderId)
            putExtra(EXTRA_SENDER_ID, senderId)
            putExtra(EXTRA_SENDER_NAME, senderName)
            putExtra(EXTRA_SENDER_IP, senderIp)
            putExtra(EXTRA_SENDER_PORT, senderPort)
            putExtra(EXTRA_IS_VIDEO, isVideo)
            putExtra(EXTRA_CALL_ID, callId)
        }
        val fullScreenPi = PendingIntent.getActivity(ctx, CALL_NOTIFICATION_ID, fullScreenIntent, piFlags)

        // Android 12+ requires PendingIntent.getActivity directly on notification actions that open UI (no broadcast trampoline)
        val acceptIntent = Intent(ctx, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            putExtra(EXTRA_WAKE_ACTION, "accept_call")
            putExtra(EXTRA_WAKE_OPEN_PEER_ID, senderId)
            putExtra(EXTRA_SENDER_ID, senderId)
            putExtra(EXTRA_SENDER_NAME, senderName)
            putExtra(EXTRA_SENDER_IP, senderIp)
            putExtra(EXTRA_SENDER_PORT, senderPort)
            putExtra(EXTRA_IS_VIDEO, isVideo)
            putExtra(EXTRA_CALL_ID, callId)
        }
        val acceptPi = PendingIntent.getActivity(ctx, CALL_NOTIFICATION_ID + 1, acceptIntent, piFlags)

        val declineIntent = Intent(ctx, BleWakeReceiver::class.java).apply {
            action = ACTION_DECLINE_CALL
            putExtra(EXTRA_SENDER_IP, senderIp)
            putExtra(EXTRA_SENDER_PORT, senderPort)
        }
        val declinePi = PendingIntent.getBroadcast(ctx, CALL_NOTIFICATION_ID + 2, declineIntent, piFlags)

        val largeIcon = try {
            BitmapFactory.decodeResource(ctx.resources, R.drawable.ic_notification_large)
        } catch (_: Throwable) {
            null
        }

        val label = if (isVideo) "Incoming Video Call" else "Incoming Voice Call"
        val builder = NotificationCompat.Builder(ctx, CALL_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(label)
            .setContentText("$senderName is calling over Tap Send")
            .setPriority(NotificationCompat.PRIORITY_MAX)
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setAutoCancel(true)
            .setOngoing(true)
            .setTimeoutAfter(45_000L)
            .setContentIntent(fullScreenPi)
            .setFullScreenIntent(fullScreenPi, true)
            .addAction(0, "Answer", acceptPi)
            .addAction(0, "Decline", declinePi)
        if (largeIcon != null) {
            builder.setLargeIcon(largeIcon)
        }

        try {
            NotificationManagerCompat.from(ctx).notify(CALL_NOTIFICATION_ID, builder.build())
        } catch (_: Throwable) {}
    }
}
