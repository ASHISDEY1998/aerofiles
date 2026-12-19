package com.aerofiles.app.aerofiles

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Environment
import android.os.StatFs
import android.view.View
import android.widget.RemoteViews
import org.json.JSONArray

/** Home screen widgets. Taps open AeroFiles, which only follows them to favorites it knows. */
object HomeWidgets {
    const val ACTION_SHORTCUT = "com.aerofiles.app.OPEN_SHORTCUT"
    private const val PREFS = "aerofiles_widgets"
    private const val FAVORITES = "favorites"
    private const val SERVERS = "servers"
    private val serverSlots = intArrayOf(R.id.server_0, R.id.server_1, R.id.server_2, R.id.server_3)
    private val slots = intArrayOf(R.id.slot_0, R.id.slot_1, R.id.slot_2, R.id.slot_3)

    /** Saves the favorites from the app and redraws every widget. */
    fun update(context: Context, favoritesJson: String?, serversJson: String? = null) {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
        if (favoritesJson != null) prefs.putString(FAVORITES, favoritesJson)
        if (serversJson != null) prefs.putString(SERVERS, serversJson)
        prefs.apply()
        val manager = AppWidgetManager.getInstance(context)
        StorageWidget.draw(context, manager, manager.getAppWidgetIds(ComponentName(context, StorageWidget::class.java)))
        ShortcutsWidget.draw(context, manager, manager.getAppWidgetIds(ComponentName(context, ShortcutsWidget::class.java)))
        ServersWidget.draw(context, manager, manager.getAppWidgetIds(ComponentName(context, ServersWidget::class.java)))
    }

    fun serverViews(context: Context): RemoteViews {
        val views = RemoteViews(context.packageName, R.layout.widget_servers)
        val json = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(SERVERS, "[]") ?: "[]"
        val servers = try { JSONArray(json) } catch (_: Exception) { JSONArray() }
        val count = minOf(servers.length(), serverSlots.size)
        for (i in serverSlots.indices) {
            if (i < count) {
                val server = servers.getJSONObject(i)
                views.setViewVisibility(serverSlots[i], View.VISIBLE)
                views.setTextViewText(serverSlots[i], "🗄\n${server.optString("name")}")
                views.setOnClickPendingIntent(serverSlots[i], open(context, 20 + i, "server", server.optString("id")))
            } else {
                views.setViewVisibility(serverSlots[i], View.GONE)
            }
        }
        views.setViewVisibility(R.id.servers_empty, if (count == 0) View.VISIBLE else View.GONE)
        return views
    }

    private fun open(context: Context, request: Int, kind: String?, target: String?): PendingIntent {
        val intent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
            if (kind != null) {
                action = ACTION_SHORTCUT
                putExtra("kind", kind)
                putExtra("target", target ?: "")
                // Each button needs its own intent, or they all open the last one
                data = Uri.parse("aerofiles://shortcut/$request")
            }
        }
        return PendingIntent.getActivity(
            context, request, intent, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    fun storageViews(context: Context): RemoteViews {
        val views = RemoteViews(context.packageName, R.layout.widget_storage)
        try {
            val stat = StatFs(Environment.getExternalStorageDirectory().path)
            val total = stat.totalBytes
            val free = stat.availableBytes
            val used = total - free
            views.setTextViewText(R.id.storage_free, "${size(free)} free")
            views.setTextViewText(R.id.storage_detail, "${size(used)} used of ${size(total)}")
            views.setProgressBar(R.id.storage_bar, 1000, if (total > 0) (used * 1000 / total).toInt() else 0, false)
        } catch (_: Exception) {
            views.setTextViewText(R.id.storage_free, "—")
        }
        views.setOnClickPendingIntent(R.id.widget_root, open(context, 0, null, null))
        return views
    }

    fun shortcutViews(context: Context): RemoteViews {
        val views = RemoteViews(context.packageName, R.layout.widget_shortcuts)
        val json = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(FAVORITES, "[]") ?: "[]"
        val favorites = try { JSONArray(json) } catch (_: Exception) { JSONArray() }
        val count = minOf(favorites.length(), slots.size)
        for (i in slots.indices) {
            if (i < count) {
                val f = favorites.getJSONObject(i)
                val kind = f.optString("kind")
                val icon = if (kind == "server") "🗄" else "📁"
                views.setViewVisibility(slots[i], View.VISIBLE)
                views.setTextViewText(slots[i], "$icon\n${f.optString("name")}")
                views.setOnClickPendingIntent(slots[i], open(context, 10 + i, kind, f.optString("target")))
            } else {
                views.setViewVisibility(slots[i], View.GONE)
            }
        }
        views.setViewVisibility(R.id.shortcuts_empty, if (count == 0) View.VISIBLE else View.GONE)
        views.setOnClickPendingIntent(R.id.slot_recent, open(context, 9, "recent", ""))
        return views
    }

    private fun size(bytes: Long): String = when {
        bytes >= 1L shl 30 -> String.format("%.1f GB", bytes / (1L shl 30).toDouble())
        else -> "${bytes / (1L shl 20)} MB"
    }
}

class StorageWidget : AppWidgetProvider() {
    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) = draw(context, manager, ids)

    companion object {
        fun draw(context: Context, manager: AppWidgetManager, ids: IntArray) {
            for (id in ids) manager.updateAppWidget(id, HomeWidgets.storageViews(context))
        }
    }
}

class ShortcutsWidget : AppWidgetProvider() {
    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) = draw(context, manager, ids)

    companion object {
        fun draw(context: Context, manager: AppWidgetManager, ids: IntArray) {
            for (id in ids) manager.updateAppWidget(id, HomeWidgets.shortcutViews(context))
        }
    }
}

class ServersWidget : AppWidgetProvider() {
    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) = draw(context, manager, ids)

    companion object {
        fun draw(context: Context, manager: AppWidgetManager, ids: IntArray) {
            for (id in ids) manager.updateAppWidget(id, HomeWidgets.serverViews(context))
        }
    }
}
