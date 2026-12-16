package com.aerofiles.app.aerofiles

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import io.flutter.embedding.android.FlutterFragment
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * Keeps file transfers running when the app is not on screen, or is swiped away from Recents.
 *
 * The copying happens in Dart, so two things have to survive: the process ([TransferService], a
 * foreground service) and the FlutterEngine running the Dart code ([TransferFlutterFragment] leaves
 * it alive, and the next MainActivity picks it up again through [takeDetachedEngine]).
 *
 * Everything here runs on the main thread.
 */
object TransferCenter {
    const val ACTION_OPEN_TRANSFERS = "com.aerofiles.app.OPEN_TRANSFERS"
    private const val NOTIFICATION_ID = 2001
    private const val RESULT_NOTIFICATION_ID = 2002
    private const val CHANNEL_ID = "aerofiles_transfers"
    private const val METHOD_CHANNEL = "com.aerofiles.app/transfers"
    private const val MIN_UPDATE_INTERVAL_MS = 700L

    private class State(val title: String, val content: String, val percent: Int, val waiting: Boolean)

    private val handler = Handler(Looper.getMainLooper())

    /** One entry per engine with a running transfer ("Open with" can start a second engine). */
    private val active = LinkedHashMap<FlutterEngine, State>()
    private val detachedEngines = LinkedHashSet<FlutterEngine>()

    private var service: TransferService? = null
    private var startPending = false
    private var timedOut = false
    private var visibleActivities = 0
    private var lastPostedAt = 0L
    private var postScheduled = false

    fun isActive(engine: FlutterEngine?) = engine != null && active.containsKey(engine)

    fun attach(context: Context, engine: FlutterEngine) {
        val app = context.applicationContext
        channel(engine).setMethodCallHandler { call, result ->
            when (call.method) {
                "update" -> {
                    update(
                        app, engine,
                        State(
                            call.argument<String>("title") ?: "Transferring files",
                            call.argument<String>("content") ?: "",
                            (call.argument<Int>("percent") ?: 0).coerceIn(0, 100),
                            call.argument<Boolean>("waiting") ?: false
                        )
                    )
                    result.success(null)
                }
                "stop" -> {
                    stop(app, engine, call.argument<String>("title"), call.argument<String>("content"))
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun channel(engine: FlutterEngine) =
        MethodChannel(engine.dartExecutor.binaryMessenger, METHOD_CHANNEL)

    fun openTransferScreen(engine: FlutterEngine) = channel(engine).invokeMethod("openTransfers", null)

    /** The screen is going away while the transfer stays: Dart closes players and open pages. */
    fun notifyScreenClosed(engine: FlutterEngine) = channel(engine).invokeMethod("screenClosed", null)

    fun holdDetachedEngine(engine: FlutterEngine) {
        NativeDiagnostics.log("INFO", "TRANSFER", "App closed, transfer continues in background")
        detachedEngines.add(engine)
    }

    fun takeDetachedEngine(): FlutterEngine? =
        detachedEngines.lastOrNull()?.also { detachedEngines.remove(it) }

    fun onActivityStarted(context: Context) {
        visibleActivities++
        getManager(context).cancel(RESULT_NOTIFICATION_ID)
        // Being on screen renews Android's background time allowance
        timedOut = false
        if (active.isNotEmpty()) ensureService(context.applicationContext)
    }

    fun onActivityStopped() {
        visibleActivities--
    }

    private fun update(context: Context, engine: FlutterEngine, state: State) {
        val isNew = active.put(engine, state) == null
        if (isNew) {
            getManager(context).cancel(RESULT_NOTIFICATION_ID)
            if (!timedOut) ensureService(context)
        }
        if (postScheduled) return
        postScheduled = true
        val wait = lastPostedAt + MIN_UPDATE_INTERVAL_MS - SystemClock.elapsedRealtime()
        handler.postDelayed({
            postScheduled = false
            if (active.isNotEmpty()) {
                lastPostedAt = SystemClock.elapsedRealtime()
                getManager(context).notify(NOTIFICATION_ID, buildProgress(context))
            }
        }, wait.coerceAtLeast(0))
    }

    private fun stop(context: Context, engine: FlutterEngine, title: String?, content: String?) {
        val wasActive = active.remove(engine) != null
        if (active.isEmpty()) {
            timedOut = false
            // A service that is still starting must reach startForeground() first or Android
            // crashes the app; onServiceStarted() ends it instead.
            service?.finish()
            service = null
            getManager(context).cancel(NOTIFICATION_ID)
        }
        if (wasActive && title != null && visibleActivities <= 0) {
            val result = builder(context)
                .setContentTitle(title)
                .setContentText(content)
                .setAutoCancel(true)
                .build()
            getManager(context).notify(RESULT_NOTIFICATION_ID, result)
        }
        // Give Dart a moment to finish its bookkeeping before closing an engine nobody sees
        handler.postDelayed({
            if (!isActive(engine) && detachedEngines.remove(engine)) engine.destroy()
        }, 3000)
    }

    private fun ensureService(context: Context) {
        if (service != null || startPending) return
        try {
            val intent = Intent(context, TransferService::class.java)
            startPending = true
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        } catch (e: Exception) {
            // Android refuses new foreground services while the app is in the background
            startPending = false
            NativeDiagnostics.log("WARN", "TRANSFER", "Could not start transfer service: $e")
        }
    }

    fun onServiceStarted(started: TransferService) {
        startPending = false
        try {
            val notification = buildProgress(started)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                started.startForeground(
                    NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
                )
            } else {
                started.startForeground(NOTIFICATION_ID, notification)
            }
        } catch (e: Exception) {
            NativeDiagnostics.log("WARN", "TRANSFER", "Foreground service refused: $e")
            started.stopSelf()
            return
        }
        if (active.isEmpty()) started.finish() else service = started
    }

    fun onServiceDestroyed(destroyed: TransferService) {
        if (service === destroyed) service = null
    }

    /** Android 15+ allows about 6 hours of background transfer per day. */
    fun onServiceTimeout(expired: TransferService) {
        NativeDiagnostics.log("WARN", "TRANSFER", "Android background time limit reached")
        timedOut = true
        service = null
        expired.finish()
        if (active.isNotEmpty()) {
            getManager(expired).notify(NOTIFICATION_ID, buildProgress(expired))
        }
    }

    private fun buildProgress(context: Context): Notification {
        val state = active.values.lastOrNull() ?: State("Transferring files", "", 0, false)
        val indeterminate = state.waiting || state.percent <= 0
        val builder = builder(context)
            .setContentTitle(state.title)
            .setContentText(if (timedOut) "Open AeroFiles to keep this transfer running" else state.content)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setCategory(Notification.CATEGORY_PROGRESS)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
        }
        if (Build.VERSION.SDK_INT >= 36) {
            // Live Update: Android can show it as a chip beside the camera cutout
            builder.setStyle(
                Notification.ProgressStyle()
                    .setProgress(state.percent)
                    .setProgressIndeterminate(indeterminate)
            )
            builder.setShortCriticalText(if (state.waiting) "Waiting" else "${state.percent}%")
            builder.addExtras(Bundle().apply { putBoolean("android.requestPromotedOngoing", true) })
        } else {
            builder.setProgress(100, state.percent, indeterminate)
        }
        return builder.build()
    }

    private fun builder(context: Context): Notification.Builder {
        val open = PendingIntent.getActivity(
            context,
            NOTIFICATION_ID,
            Intent(context, MainActivity::class.java).apply {
                action = ACTION_OPEN_TRANSFERS
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(context, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context)
        }
        return builder.setSmallIcon(R.drawable.ic_transfer_notification).setContentIntent(open)
    }

    private fun getManager(context: Context): NotificationManager {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "File Transfers", NotificationManager.IMPORTANCE_LOW).apply {
                    description = "Progress of files being copied, moved and downloaded"
                    setShowBadge(false)
                }
            )
        }
        return manager
    }
}

class TransferService : Service() {
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        try {
            wakeLock = (getSystemService(Context.POWER_SERVICE) as PowerManager)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "AeroFiles::Transfer")
                .apply { setReferenceCounted(false); acquire(12 * 60 * 60 * 1000L) }
            @Suppress("DEPRECATION")
            wifiLock = (applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager)
                .createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "AeroFiles::Transfer")
                .apply { setReferenceCounted(false); acquire() }
        } catch (e: Exception) {
            NativeDiagnostics.log("WARN", "TRANSFER", "Could not hold wake/Wi-Fi lock: $e")
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        TransferCenter.onServiceStarted(this)
        return START_NOT_STICKY
    }

    override fun onTimeout(startId: Int, fgsType: Int) = TransferCenter.onServiceTimeout(this)

    fun finish() {
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    override fun onDestroy() {
        TransferCenter.onServiceDestroyed(this)
        try {
            if (wakeLock?.isHeld == true) wakeLock?.release()
            if (wifiLock?.isHeld == true) wifiLock?.release()
        } catch (_: Exception) {}
        super.onDestroy()
    }
}

/** Leaves the engine running when its screen closes during a transfer; otherwise unchanged. */
class TransferFlutterFragment : FlutterFragment() {
    override fun shouldDestroyEngineWithHost(): Boolean =
        !TransferCenter.isActive(flutterEngine) && super.shouldDestroyEngineWithHost()

    override fun onDetach() {
        val engine = flutterEngine
        val keep = TransferCenter.isActive(engine)
        super.onDetach()
        if (keep && engine != null) TransferCenter.holdDetachedEngine(engine)
    }
}
