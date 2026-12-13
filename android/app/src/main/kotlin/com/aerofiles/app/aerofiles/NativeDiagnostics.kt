package com.aerofiles.app.aerofiles

import android.app.Activity
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup
import java.io.File
import java.io.FileOutputStream
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors

/**
 * Native-side diagnostics appended to the same `aerofiles_debug.log` that Dart's LogService writes,
 * so one exported file shows both sides. Enabled from Dart (`setNativeDiagnostics`) only while the
 * user has diagnostics logging switched on.
 *
 * Main-thread watchdog: on Flutter 3.44 Android the Dart UI isolate runs on the platform (main)
 * thread, so a blocked main thread freezes every Flutter frame and tap while mpv audio keeps
 * playing. The watchdog logs the stall duration and the main thread's Java stack.
 */
object NativeDiagnostics {
    private const val STALL_THRESHOLD_MS = 1500L
    private const val PING_INTERVAL_MS = 500L

    @Volatile private var logFile: File? = null
    private val writer = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())
    private val timeFormat = SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.US)

    @Volatile private var watchdogThread: Thread? = null
    @Volatile private var lastMainPong = SystemClock.uptimeMillis()
    private val hookedSurfaces = HashSet<Int>()

    val isEnabled: Boolean get() = logFile != null

    fun configure(path: String?) {
        logFile = path?.let { File(it) }
        if (logFile != null) {
            log("INFO", "NATIVE", "Native diagnostics enabled (main-thread watchdog ${STALL_THRESHOLD_MS}ms)")
            startWatchdog()
        } else {
            watchdogThread?.interrupt()
            watchdogThread = null
        }
    }

    fun log(level: String, tag: String, message: String) {
        val file = logFile ?: return
        val line = "[${synchronized(timeFormat) { timeFormat.format(Date()) }}] [$level] [$tag] $message\n"
        writer.execute {
            try {
                FileOutputStream(file, true).use { it.write(line.toByteArray()) }
            } catch (_: Throwable) {
            }
        }
    }

    private fun startWatchdog() {
        if (watchdogThread?.isAlive == true) return
        lastMainPong = SystemClock.uptimeMillis()
        val thread = Thread({
            var stallReported = false
            var stallStart = 0L
            while (!Thread.currentThread().isInterrupted && logFile != null) {
                mainHandler.post { lastMainPong = SystemClock.uptimeMillis() }
                try {
                    Thread.sleep(PING_INTERVAL_MS)
                } catch (_: InterruptedException) {
                    return@Thread
                }
                val now = SystemClock.uptimeMillis()
                val sincePong = now - lastMainPong
                if (sincePong > STALL_THRESHOLD_MS) {
                    if (!stallReported) {
                        stallReported = true
                        stallStart = lastMainPong
                        val stack = Looper.getMainLooper().thread.stackTrace
                            .take(40)
                            .joinToString("\n    ") { it.toString() }
                        log("ERROR", "WATCHDOG", "MAIN THREAD BLOCKED for ${sincePong}ms (Dart UI + Flutter input frozen). Main stack:\n    $stack")
                    }
                } else if (stallReported) {
                    stallReported = false
                    log("WARN", "WATCHDOG", "Main thread recovered after ~${now - stallStart}ms")
                }
            }
        }, "AeroDiagWatchdog")
        thread.isDaemon = true
        thread.priority = Thread.MAX_PRIORITY
        watchdogThread = thread
        thread.start()
    }

    /** Logs surface create/change/destroy of every SurfaceView in the window (FlutterSurfaceView). */
    fun hookSurfaces(activity: Activity) {
        if (!isEnabled) return
        val root = activity.window?.decorView ?: return
        val found = ArrayList<SurfaceView>()
        collectSurfaceViews(root, found)
        for (sv in found) {
            val key = System.identityHashCode(sv)
            if (!hookedSurfaces.add(key)) continue
            val name = sv.javaClass.simpleName
            log("INFO", "NATIVE", "Hooked $name@$key valid=${sv.holder.surface?.isValid} size=${sv.width}x${sv.height}")
            sv.holder.addCallback(object : SurfaceHolder.Callback {
                override fun surfaceCreated(holder: SurfaceHolder) {
                    log("INFO", "SURFACE", "$name@$key surfaceCreated")
                }

                override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
                    log("INFO", "SURFACE", "$name@$key surfaceChanged ${width}x$height format=$format")
                }

                override fun surfaceDestroyed(holder: SurfaceHolder) {
                    log("WARN", "SURFACE", "$name@$key surfaceDestroyed")
                }
            })
        }
        if (found.isEmpty()) {
            log("INFO", "NATIVE", "No SurfaceView found in window (Flutter render mode is not surface?)")
        }
    }

    private fun collectSurfaceViews(view: View, out: MutableList<SurfaceView>) {
        if (view is SurfaceView) out.add(view)
        if (view is ViewGroup) {
            for (i in 0 until view.childCount) collectSurfaceViews(view.getChildAt(i), out)
        }
    }
}
