package com.tapsend.app

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Build
import android.widget.RemoteViews

class TapSendWidgetProvider : AppWidgetProvider() {
    companion object {
        const val PREFS_NAME = "tapsend_widget_prefs"
        const val KEY_STATUS_TEXT = "status_text"
        const val KEY_PEER_COUNT = "peer_count"
        const val KEY_WIFI_CONNECTED = "wifi_connected"
        const val KEY_PENDING_ACTION = "pending_action"
        const val EXTRA_WIDGET_ACTION = "tapsend_widget_action"

        fun saveStateAndRefresh(
            context: Context,
            statusText: String,
            peerCount: Int,
            wifiConnected: Boolean,
        ) {
            val appCtx = context.applicationContext
            appCtx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putString(KEY_STATUS_TEXT, statusText)
                .putInt(KEY_PEER_COUNT, peerCount)
                .putBoolean(KEY_WIFI_CONNECTED, wifiConnected)
                .apply()
            updateAllWidgets(appCtx)
        }

        fun updateAllWidgets(context: Context) {
            val appCtx = context.applicationContext
            val manager = AppWidgetManager.getInstance(appCtx)
            val ids = manager.getAppWidgetIds(
                ComponentName(appCtx, TapSendWidgetProvider::class.java)
            )
            if (ids.isEmpty()) return
            for (id in ids) {
                updateWidget(appCtx, manager, id)
            }
        }

        private fun buildLaunchIntent(
            context: Context,
            requestCode: Int,
            action: String?,
        ): PendingIntent {
            val intent = Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP
                if (!action.isNullOrEmpty()) {
                    putExtra(EXTRA_WIDGET_ACTION, action)
                }
            }
            val flags = PendingIntent.FLAG_UPDATE_CURRENT or
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    PendingIntent.FLAG_IMMUTABLE
                } else {
                    0
                }
            return PendingIntent.getActivity(context, requestCode, intent, flags)
        }

        fun updateWidget(
            context: Context,
            manager: AppWidgetManager,
            appWidgetId: Int,
        ) {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            val peerCount = prefs.getInt(KEY_PEER_COUNT, 0)
            val wifiConnected = prefs.getBoolean(KEY_WIFI_CONNECTED, false)
            val fallbackStatus = if (peerCount > 0) {
                val noun = if (peerCount == 1) "peer" else "peers"
                "$peerCount nearby $noun"
            } else if (wifiConnected) {
                "Ready · Wi-Fi LAN"
            } else {
                "Ready · Tap to scan"
            }
            val status = prefs.getString(KEY_STATUS_TEXT, null)?.takeIf { it.isNotBlank() }
                ?: fallbackStatus

            val views = RemoteViews(context.packageName, R.layout.tapsend_widget)
            views.setTextViewText(R.id.widget_status, status)
            views.setOnClickPendingIntent(
                R.id.widget_root,
                buildLaunchIntent(context, 7100 + appWidgetId, "chats"),
            )
            views.setOnClickPendingIntent(
                R.id.widget_btn_radar,
                buildLaunchIntent(context, 7200 + appWidgetId, "radar"),
            )
            views.setOnClickPendingIntent(
                R.id.widget_btn_chats,
                buildLaunchIntent(context, 7300 + appWidgetId, "chats"),
            )
            manager.updateAppWidget(appWidgetId, views)
        }
    }

    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
    ) {
        for (appWidgetId in appWidgetIds) {
            updateWidget(context, appWidgetManager, appWidgetId)
        }
    }
}
