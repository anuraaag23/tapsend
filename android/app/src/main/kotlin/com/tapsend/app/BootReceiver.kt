package com.tapsend.app

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val action = intent.action ?: return
        if (action != Intent.ACTION_BOOT_COMPLETED &&
            action != Intent.ACTION_MY_PACKAGE_REPLACED &&
            action != "android.intent.action.QUICKBOOT_POWERON"
        ) {
            return
        }
        val hasBtConnect = if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.S) {
            androidx.core.content.ContextCompat.checkSelfPermission(
                context,
                android.Manifest.permission.BLUETOOTH_CONNECT
            ) == android.content.pm.PackageManager.PERMISSION_GRANTED
        } else {
            true
        }
        val allowBootFgs = android.os.Build.VERSION.SDK_INT < 35 || hasBtConnect
        if (TapSendService.isBleMeshPersistentEnabled(context) && allowBootFgs) {
            // User opted in to 24/7 off-grid BLE service; start quietly on boot/update.
            TapSendService.start(context)
        } else {
            // Default OFF: never keep an ongoing foreground notification alive while closed/unused.
            TapSendService.stopIfIdle(context)
        }
        // Always keep zero-notification OS BLE hardware wake filter registered.
        BleWakeManager.ensureBackgroundScanRegistered(context)
    }
}
