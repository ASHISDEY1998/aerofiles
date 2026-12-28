package com.aerofiles.app.aerofiles

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.bluetooth.BluetoothA2dp
import android.bluetooth.BluetoothHeadset
import android.bluetooth.BluetoothProfile
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.Bitmap
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaMetadataRetriever
import android.media.MediaScannerConnection
import android.media.ThumbnailUtils
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Environment
import android.os.PowerManager
import android.os.StatFs
import android.util.Size
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import android.os.Bundle
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.util.Log
import io.flutter.embedding.android.FlutterFragment
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.android.RenderMode
import io.flutter.embedding.android.TransparencyMode
import io.flutter.embedding.engine.FlutterShellArgs
import io.flutter.embedding.android.FlutterActivityLaunchConfigs.BackgroundMode
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.Executors

private const val TAILSCALE = "com.tailscale.ipn"

class MainActivity : FlutterFragmentActivity() {
    private val CHANNEL = "com.aerofiles.app/storage"
    private var currentEngine: FlutterEngine? = null
    private val thumbnailExecutor = Executors.newFixedThreadPool(4)

    private var notificationManager: NotificationManager? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private val VIDEO_CHANNEL_ID = "aerofiles_transfers"
    private val VIDEO_NOTIFICATION_ID = 2003

    private var audioManager: AudioManager? = null
    private var audioFocusRequest: AudioFocusRequest? = null
    private var focusChangeListener: AudioManager.OnAudioFocusChangeListener? = null
    private var becomingNoisyReceiver: BroadcastReceiver? = null
    private var methodChannel: MethodChannel? = null
    private var videoMethodChannel: MethodChannel? = null
    private var usbMethodChannel: MethodChannel? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private var mediaSession: MediaSession? = null
    private var videoEditorHelper: VideoEditorHelper? = null

    private var initialUsbIntentData: Map<String, String>? = null
    private var initialViewIntentData: Map<String, String>? = null
    private var initialSharedText: String? = null
    private var initialShortcutData: Map<String, String>? = null

    // Transparent FlutterView: the video player's native SurfaceView (media_kit_video NativeVideoLayer)
    // sits behind Flutter and shows through the player's transparent video area, MX Player style.
    override fun getBackgroundMode(): BackgroundMode = BackgroundMode.transparent

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        com.alexmercerind.media_kit_video.NativeVideoLayer.setLogSink { msg ->
            NativeDiagnostics.log("INFO", "VIDEOLAYER", msg)
        }
        UsbMonitor.register(applicationContext)
        UsbMonitor.setStateChangedListener {
            runOnUiThread {
                usbMethodChannel?.invokeMethod("onUsbStateChanged", null)
            }
        }
        handleIncomingIntent(intent)
    }

    override fun onResume() {
        super.onResume()
        NativeDiagnostics.log("INFO", "LIFECYCLE", "Activity onResume")
        UsbMonitor.register(applicationContext)
        runOnUiThread {
            usbMethodChannel?.invokeMethod("onUsbStateChanged", null)
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (intent.action == TransferCenter.ACTION_OPEN_TRANSFERS) {
            currentEngine?.let { TransferCenter.openTransferScreen(it) }
        }
        handleIncomingIntent(intent)
    }

    /** Files of this app itself, which other apps must not get it to open (and so maybe share). */
    private fun isPrivatePath(path: String): Boolean {
        val real = try { File(path).canonicalPath } catch (_: Exception) { return true }
        val roots = listOfNotNull(
            applicationInfo.dataDir,
            dataDir.path,
            "/data/data/$packageName",
            "/data/user/",
            "/data/user_de/",
            getExternalFilesDir(null)?.parentFile?.path,
            externalCacheDir?.parentFile?.path,
        )
        return roots.any { root ->
            val canonical = try { File(root).canonicalPath } catch (_: Exception) { root }
            if (root.endsWith("/")) real.startsWith(root) && real.contains("/$packageName")
            else real == canonical || real.startsWith("$canonical/")
        }
    }

    private fun resolveUriToLocalPath(uri: android.net.Uri): String? {
        try {
            if ("file".equals(uri.scheme, ignoreCase = true)) {
                val path = uri.path ?: return null
                if (isPrivatePath(path)) {
                    Log.w("AeroFiles", "Refused to open a private file for another app")
                    return null
                }
                return path
            }
            if ("content".equals(uri.scheme, ignoreCase = true)) {
                // 1. Try ExternalStorageProvider document ID (e.g. primary:... or 1234-ABCD:...)
                val authority = uri.authority ?: ""
                if (authority == "com.android.externalstorage.documents") {
                    try {
                        val docId = if (DocumentsContract.isDocumentUri(this, uri)) {
                            DocumentsContract.getDocumentId(uri)
                        } else {
                            uri.lastPathSegment
                        }
                        if (!docId.isNullOrEmpty() && docId.contains(":")) {
                            val parts = docId.split(":", limit = 2)
                            val vol = parts[0]
                            val rel = parts[1]
                            val directPath = if (vol.equals("primary", ignoreCase = true)) {
                                "/storage/emulated/0/$rel"
                            } else {
                                "/storage/$vol/$rel"
                            }
                            val f = File(directPath)
                            if (f.exists() && f.canRead() && !isPrivatePath(f.path)) {
                                return f.absolutePath
                            }
                        }
                    } catch (_: Exception) {}
                }

                // 2. Query _data column if exposed
                var displayName = "shared_media_${System.currentTimeMillis()}"
                try {
                    contentResolver.query(uri, arrayOf("_data", OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
                        if (cursor.moveToFirst()) {
                            val dataIdx = cursor.getColumnIndex("_data")
                            if (dataIdx != -1) {
                                val dataPath = cursor.getString(dataIdx)
                                // Any app can claim any path here, also one of this app's own files
                                if (!dataPath.isNullOrEmpty() && File(dataPath).canRead() && !isPrivatePath(dataPath)) {
                                    return dataPath
                                }
                            }
                            val nameIdx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                            if (nameIdx != -1) {
                                val nameVal = cursor.getString(nameIdx)
                                if (!nameVal.isNullOrBlank()) {
                                    displayName = nameVal.replace(Regex("[^a-zA-Z0-9._\\- ]"), "_")
                                }
                            }
                        }
                    }
                } catch (_: Exception) {}

                // 3. Fallback: stream safely to cache directory so in-app viewers/players render identically.
                // Each copy gets its own folder: two files with the same name must not replace each other.
                if (displayName == "." || displayName == "..") displayName = "shared_media_${System.currentTimeMillis()}"
                val viewCacheDir = File(cacheDir, "external_view").apply {
                    if (!exists()) mkdirs()
                    // Keep the 10 most recent; one opened in the last hour may still be playing
                    val hourAgo = System.currentTimeMillis() - 60 * 60 * 1000
                    listFiles()?.sortedBy { it.lastModified() }?.dropLast(10)
                        ?.filter { it.lastModified() < hourAgo }
                        ?.forEach {
                            try { it.deleteRecursively() } catch (_: Exception) {}
                        }
                }
                val copyDir = File(viewCacheDir, "${System.currentTimeMillis()}_${System.nanoTime() % 100000}").apply { mkdirs() }
                val outFile = File(copyDir, displayName)
                contentResolver.openInputStream(uri)?.use { input ->
                    outFile.outputStream().use { output ->
                        input.copyTo(output, bufferSize = 64 * 1024)
                    }
                }
                if (outFile.exists() && outFile.length() > 0) {
                    return outFile.absolutePath
                }
            }
        } catch (e: Exception) {
            Log.e("AeroFiles", "Error resolving ACTION_VIEW uri: $uri", e)
        }
        return null
    }

    private fun handleIncomingIntent(intent: Intent?) {
        if (intent == null) return
        val action = intent.action
        if (action == HomeWidgets.ACTION_SHORTCUT) {
            // Anyone can send this: the app only opens it if it is one of its own favorites
            val data = mapOf(
                "kind" to (intent.getStringExtra("kind") ?: ""),
                "target" to (intent.getStringExtra("target") ?: ""),
            )
            // At start the app asks for it once it is ready; sending it as well would open it twice
            if (lifecycle.currentState.isAtLeast(androidx.lifecycle.Lifecycle.State.STARTED)) {
                runOnUiThread { usbMethodChannel?.invokeMethod("onShortcut", data) }
            } else {
                initialShortcutData = data
            }
            return
        }
        if (action == "com.aerofiles.app.OPEN_USB" || intent.getStringExtra("route") == "usb_drive") {
            var path = intent.getStringExtra("usb_path") ?: ""
            var name = intent.getStringExtra("usb_name") ?: "USB Drive"
            // Anyone can send this: only open a drive, never another folder
            val real = try { File(path).canonicalPath } catch (_: Exception) { "" }
            if (path.isNotEmpty() && (isPrivatePath(path) || !(real.startsWith("/storage/") || real.startsWith("/mnt/")))) {
                path = ""
            }
            if (path.isEmpty()) {
                val volumes = UsbMonitor.getExternalStorageVolumes(applicationContext)
                if (volumes.isNotEmpty()) {
                    path = volumes.first()["path"] as? String ?: ""
                    name = volumes.first()["name"] as? String ?: name
                }
            }
            if (path.isNotEmpty()) {
                val data = mapOf("path" to path, "name" to name)
                initialUsbIntentData = data
                runOnUiThread {
                    usbMethodChannel?.invokeMethod("onUsbIntent", data)
                }
            }
        } else if (action == Intent.ACTION_SEND && intent.type == "text/plain") {
            // A link shared from another app: it is only opened, never downloaded by itself
            val text = intent.getStringExtra(Intent.EXTRA_TEXT)?.take(4000) ?: return
            intent.removeExtra(Intent.EXTRA_TEXT)
            if (lifecycle.currentState.isAtLeast(androidx.lifecycle.Lifecycle.State.STARTED)) {
                runOnUiThread { usbMethodChannel?.invokeMethod("onSharedText", text) }
            } else {
                initialSharedText = text
            }
        } else if (action == Intent.ACTION_VIEW) {
            val uri = intent.data
            if (uri != null) {
                val mimeType = intent.type ?: contentResolver.getType(uri) ?: ""
                thumbnailExecutor.execute {
                    val resolvedPath = resolveUriToLocalPath(uri)
                    if (!resolvedPath.isNullOrEmpty()) {
                        val data = mapOf(
                            "path" to resolvedPath,
                            "uri" to uri.toString(),
                            "type" to mimeType
                        )
                        initialViewIntentData = data
                        runOnUiThread {
                            usbMethodChannel?.invokeMethod("onViewIntent", data)
                        }
                    }
                }
            }
        }
    }

    private fun setupMediaSession() {
        if (mediaSession == null) {
            mediaSession = MediaSession(this, "AeroFilesMediaSession").apply {
                setCallback(object : MediaSession.Callback() {
                    override fun onPlay() {
                        runOnUiThread {
                            methodChannel?.invokeMethod("onMediaPlay", null)
                        }
                    }

                    override fun onPause() {
                        runOnUiThread {
                            methodChannel?.invokeMethod("onMediaPause", null)
                        }
                    }

                    override fun onSkipToNext() {
                        runOnUiThread {
                            methodChannel?.invokeMethod("onMediaNext", null)
                        }
                    }

                    override fun onSkipToPrevious() {
                        runOnUiThread {
                            methodChannel?.invokeMethod("onMediaPrevious", null)
                        }
                    }

                    override fun onFastForward() {
                        runOnUiThread {
                            methodChannel?.invokeMethod("onMediaNext", null)
                        }
                    }

                    override fun onRewind() {
                        runOnUiThread {
                            methodChannel?.invokeMethod("onMediaPrevious", null)
                        }
                    }

                    override fun onStop() {
                        runOnUiThread {
                            methodChannel?.invokeMethod("onMediaPause", null)
                        }
                    }

                    override fun onMediaButtonEvent(mediaButtonIntent: Intent): Boolean {
                        val event = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            mediaButtonIntent.getParcelableExtra(Intent.EXTRA_KEY_EVENT, android.view.KeyEvent::class.java)
                        } else {
                            @Suppress("DEPRECATION")
                            mediaButtonIntent.getParcelableExtra(Intent.EXTRA_KEY_EVENT)
                        }
                        if (event != null && event.action == android.view.KeyEvent.ACTION_DOWN) {
                            when (event.keyCode) {
                                android.view.KeyEvent.KEYCODE_HEADSETHOOK,
                                android.view.KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE -> {
                                    runOnUiThread {
                                        methodChannel?.invokeMethod("onMediaPlayPause", null)
                                    }
                                    return true
                                }
                                android.view.KeyEvent.KEYCODE_MEDIA_PLAY -> {
                                    runOnUiThread {
                                        methodChannel?.invokeMethod("onMediaPlay", null)
                                    }
                                    return true
                                }
                                android.view.KeyEvent.KEYCODE_MEDIA_PAUSE -> {
                                    runOnUiThread {
                                        methodChannel?.invokeMethod("onMediaPause", null)
                                    }
                                    return true
                                }
                                android.view.KeyEvent.KEYCODE_MEDIA_NEXT,
                                android.view.KeyEvent.KEYCODE_MEDIA_FAST_FORWARD,
                                android.view.KeyEvent.KEYCODE_MEDIA_STEP_FORWARD -> {
                                    runOnUiThread {
                                        methodChannel?.invokeMethod("onMediaNext", null)
                                    }
                                    return true
                                }
                                android.view.KeyEvent.KEYCODE_MEDIA_PREVIOUS,
                                android.view.KeyEvent.KEYCODE_MEDIA_REWIND,
                                android.view.KeyEvent.KEYCODE_MEDIA_STEP_BACKWARD -> {
                                    runOnUiThread {
                                        methodChannel?.invokeMethod("onMediaPrevious", null)
                                    }
                                    return true
                                }
                            }
                        }
                        return super.onMediaButtonEvent(mediaButtonIntent)
                    }
                })
                setFlags(
                    MediaSession.FLAG_HANDLES_MEDIA_BUTTONS or
                    MediaSession.FLAG_HANDLES_TRANSPORT_CONTROLS
                )
            }
        }
    }

    private fun updateMediaSessionPlaybackState(isPlaying: Boolean) {
        try {
            setupMediaSession()
            val actions = PlaybackState.ACTION_PLAY or
                    PlaybackState.ACTION_PAUSE or
                    PlaybackState.ACTION_PLAY_PAUSE or
                    PlaybackState.ACTION_SKIP_TO_NEXT or
                    PlaybackState.ACTION_SKIP_TO_PREVIOUS or
                    PlaybackState.ACTION_FAST_FORWARD or
                    PlaybackState.ACTION_REWIND or
                    PlaybackState.ACTION_STOP

            val state = if (isPlaying) PlaybackState.STATE_PLAYING else PlaybackState.STATE_PAUSED
            val playbackState = PlaybackState.Builder()
                .setActions(actions)
                .setState(state, PlaybackState.PLAYBACK_POSITION_UNKNOWN, 1.0f)
                .build()

            mediaSession?.setPlaybackState(playbackState)
            mediaSession?.isActive = true
        } catch (_: Throwable) {}
    }

    private fun releaseMediaSession() {
        try {
            mediaSession?.isActive = false
            mediaSession?.release()
            mediaSession = null
        } catch (_: Throwable) {}
    }

    private fun acquireMulticastLock() {
        try {
            if (multicastLock == null) {
                val wifiManager = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                multicastLock = wifiManager?.createMulticastLock("AeroFiles::AeroLinkMulticastLock")?.apply {
                    setReferenceCounted(true)
                }
            }
            if (multicastLock?.isHeld != true) {
                multicastLock?.acquire()
            }
        } catch (_: Throwable) {}
    }

    private fun releaseMulticastLock() {
        try {
            if (multicastLock?.isHeld == true) {
                multicastLock?.release()
            }
        } catch (_: Throwable) {}
    }

    private fun setupAudioFocus() {
        setupMediaSession()
        updateMediaSessionPlaybackState(true)

        if (audioManager == null) {
            audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        }

        if (focusChangeListener == null) {
            focusChangeListener = AudioManager.OnAudioFocusChangeListener { focusChange ->
                when (focusChange) {
                    AudioManager.AUDIOFOCUS_LOSS,
                    AudioManager.AUDIOFOCUS_LOSS_TRANSIENT,
                    AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> {
                        runOnUiThread {
                            methodChannel?.invokeMethod("onAudioFocusLost", null)
                        }
                    }
                    AudioManager.AUDIOFOCUS_GAIN -> {
                        runOnUiThread {
                            methodChannel?.invokeMethod("onAudioFocusGained", null)
                        }
                    }
                }
            }
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val playbackAttributes = AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE)
                .build()

            audioFocusRequest = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                .setAudioAttributes(playbackAttributes)
                .setAcceptsDelayedFocusGain(false)
                .setOnAudioFocusChangeListener(focusChangeListener!!)
                .build()

            audioManager?.requestAudioFocus(audioFocusRequest!!)
        } else {
            @Suppress("DEPRECATION")
            audioManager?.requestAudioFocus(
                focusChangeListener,
                AudioManager.STREAM_MUSIC,
                AudioManager.AUDIOFOCUS_GAIN
            )
        }

        registerBecomingNoisyReceiver()
    }

    private fun abandonAudioFocus() {
        updateMediaSessionPlaybackState(false)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && audioFocusRequest != null) {
                audioManager?.abandonAudioFocusRequest(audioFocusRequest!!)
                audioFocusRequest = null
            } else if (focusChangeListener != null) {
                @Suppress("DEPRECATION")
                audioManager?.abandonAudioFocus(focusChangeListener)
            }
        } catch (_: Throwable) {}

        unregisterBecomingNoisyReceiver()
    }

    private fun registerBecomingNoisyReceiver() {
        if (becomingNoisyReceiver == null) {
            becomingNoisyReceiver = object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) {
                    val action = intent?.action
                    if (action == AudioManager.ACTION_AUDIO_BECOMING_NOISY) {
                        runOnUiThread {
                            methodChannel?.invokeMethod("onAudioBecomingNoisy", null)
                        }
                    } else if (action == BluetoothA2dp.ACTION_CONNECTION_STATE_CHANGED ||
                               action == BluetoothHeadset.ACTION_CONNECTION_STATE_CHANGED) {
                        val state = intent.getIntExtra(BluetoothProfile.EXTRA_STATE, BluetoothProfile.STATE_CONNECTED)
                        if (state == BluetoothProfile.STATE_DISCONNECTED || state == BluetoothProfile.STATE_DISCONNECTING) {
                            runOnUiThread {
                                methodChannel?.invokeMethod("onAudioBecomingNoisy", null)
                            }
                        }
                    }
                }
            }

            val filter = IntentFilter().apply {
                addAction(AudioManager.ACTION_AUDIO_BECOMING_NOISY)
                addAction(BluetoothA2dp.ACTION_CONNECTION_STATE_CHANGED)
                addAction(BluetoothHeadset.ACTION_CONNECTION_STATE_CHANGED)
            }

            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    registerReceiver(becomingNoisyReceiver, filter, Context.RECEIVER_EXPORTED)
                } else {
                    registerReceiver(becomingNoisyReceiver, filter)
                }
            } catch (_: Throwable) {}
        }
    }

    private fun unregisterBecomingNoisyReceiver() {
        if (becomingNoisyReceiver != null) {
            try {
                unregisterReceiver(becomingNoisyReceiver)
            } catch (_: Throwable) {}
            becomingNoisyReceiver = null
        }
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                VIDEO_CHANNEL_ID,
                "File Transfers",
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                description = "Progress notifications for background file copying, moving, and downloads"
                setShowBadge(false)
            }
            notificationManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            notificationManager?.createNotificationChannel(channel)
        } else {
            notificationManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        }
    }

    /** Progress of video trim/merge. File transfers use TransferService. */
    private fun updateVideoNotification(title: String, content: String, progress: Int, max: Int) {
        if (notificationManager == null) createNotificationChannel()

        if (wakeLock == null) {
            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "AeroFiles::TransferWakeLock")
            wakeLock?.acquire(20 * 60 * 1000L)
        }

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(applicationContext, VIDEO_CHANNEL_ID)
        } else {
            Notification.Builder(applicationContext)
        }

        builder.setContentTitle(title)
            .setContentText(content)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setOngoing(true)
            .setOnlyAlertOnce(true)

        if (max > 0) {
            builder.setProgress(max, progress, false)
        } else {
            builder.setProgress(0, 0, true)
        }

        notificationManager?.notify(VIDEO_NOTIFICATION_ID, builder.build())
    }

    private fun stopVideoNotification() {
        notificationManager?.cancel(VIDEO_NOTIFICATION_ID)
        try {
            if (wakeLock?.isHeld == true) {
                wakeLock?.release()
            }
        } catch (_: Throwable) {}
        wakeLock = null
    }

    private fun isMpegTs(file: File): Boolean {
        try {
            if (!file.exists() || file.length() < 377) return false
            java.io.FileInputStream(file).use { fis ->
                val buf = ByteArray(1024)
                val read = fis.read(buf)
                if (read >= 377) {
                    for (i in 0..(read - 377)) {
                        if (buf[i] == 0x47.toByte() &&
                            buf[i + 188] == 0x47.toByte() &&
                            buf[i + 376] == 0x47.toByte()) {
                            return true
                        }
                    }
                }
            }
        } catch (_: Throwable) {}
        return false
    }

    private fun md5(input: String): String {
        return try {
            val md = java.security.MessageDigest.getInstance("MD5")
            val digest = md.digest(input.toByteArray(Charsets.UTF_8))
            digest.joinToString("") { "%02x".format(it) }
        } catch (_: Throwable) {
            input.hashCode().toString()
        }
    }

    private fun trimThumbnailDiskCache(thumbDir: File) {
        try {
            val files = thumbDir.listFiles() ?: return
            val maxFiles = 1500
            val maxBytes = 60L * 1024 * 1024 // 60 MB

            var totalBytes = 0L
            for (f in files) {
                totalBytes += f.length()
            }

            if (files.size > maxFiles || totalBytes > maxBytes) {
                val sorted = files.sortedBy { it.lastModified() }
                var currentBytes = totalBytes
                var currentCount = files.size
                for (f in sorted) {
                    if (currentCount <= maxFiles * 0.8 && currentBytes <= maxBytes * 0.8) break
                    val len = f.length()
                    if (f.delete()) {
                        currentBytes -= len
                        currentCount--
                    }
                }
            }
        } catch (_: Throwable) {}
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        currentEngine = flutterEngine
        TransferCenter.attach(applicationContext, flutterEngine)
        // True when reconnecting to a transfer whose screen was closed
        val alreadyRunning = flutterEngine.dartExecutor.isExecutingDart
        if (alreadyRunning && intent?.action == TransferCenter.ACTION_OPEN_TRANSFERS) {
            TransferCenter.openTransferScreen(flutterEngine)
        }
        methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        methodChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "toMp4" -> {
                    val inputs = call.argument<List<String>>("inputs") ?: emptyList()
                    val output = call.argument<String>("output")
                    if (inputs.isEmpty() || output == null) {
                        result.success(false)
                    } else {
                        MediaJoin.toMp4(applicationContext, inputs, output) { ok -> result.success(ok) }
                    }
                }
                "openLink" -> {
                    // Only links that start another app's own screen, never file or app intents
                    val uri = android.net.Uri.parse(call.argument<String>("url") ?: "")
                    result.success(
                        uri.scheme in listOf("mailto", "tel", "sms", "geo") &&
                            runCatching { startActivity(Intent(Intent.ACTION_VIEW, uri)) }.isSuccess
                    )
                }
                "setBlockedHosts" -> {
                    com.pichillilorenzo.flutter_inappwebview_android.webview.WebViewChannelDelegate.blockedHosts =
                        (call.argument<List<String>>("hosts") ?: emptyList()).toHashSet()
                    result.success(null)
                }
                "isMetered" -> result.success(MediaJoin.isMetered(applicationContext))
                "updateWidgets" -> {
                    HomeWidgets.update(applicationContext, call.argument<String>("favorites"), call.argument<String>("servers"))
                    result.success(true)
                }
                "pdfOpen" -> {
                    val path = call.argument<String>("path") ?: ""
                    PdfPages.run({
                        val note = DecodeGuard.begin(applicationContext, java.io.File(path))
                            ?: throw IllegalStateException("This PDF closed the app twice, so it is not opened again")
                        try { PdfPages.open(path) } finally { note.delete() }
                    }) { r ->
                        runOnUiThread {
                            r.fold({ result.success(it) }, {
                                // A password-protected PDF throws SecurityException
                                val code = if (it is SecurityException) "PASSWORD" else "ERROR"
                                result.error(code, it.message ?: "Could not open the PDF", null)
                            })
                        }
                    }
                }
                "pdfRender" -> {
                    val id = call.argument<Int>("id") ?: 0
                    val page = call.argument<Int>("page") ?: 0
                    val width = call.argument<Int>("width") ?: 1080
                    PdfPages.run({ PdfPages.render(id, page, width) }) { r ->
                        runOnUiThread { r.fold({ result.success(it) }, { result.error("ERROR", it.message, null) }) }
                    }
                }
                "pdfClose" -> {
                    val id = call.argument<Int>("id") ?: 0
                    PdfPages.run({ PdfPages.close(id) }) { runOnUiThread { result.success(true) } }
                }
                "tailscaleInstalled" -> {
                    result.success(
                        try { packageManager.getPackageInfo(TAILSCALE, 0); true } catch (_: Exception) { false }
                    )
                }
                "tailscaleConnect", "tailscaleDisconnect" -> {
                    val connect = call.method == "tailscaleConnect"
                    val action = if (connect) "com.tailscale.ipn.CONNECT_VPN" else "com.tailscale.ipn.DISCONNECT_VPN"
                    fun viaActivity() = try {
                        // Wakes Tailscale reliably, and opens it if it still needs a login or the VPN permission
                        startActivity(Intent(action).setClassName(TAILSCALE, "$TAILSCALE.AutomationActivity").addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                        true
                    } catch (_: Exception) { false }
                    fun viaBroadcast() = try {
                        // Older versions; also works while AeroFiles is in the background
                        sendBroadcast(Intent(action).setClassName(TAILSCALE, "$TAILSCALE.IPNReceiver"))
                        true
                    } catch (_: Exception) { false }
                    result.success(if (connect) viaActivity() || viaBroadcast() else viaBroadcast() || viaActivity())
                }
                "clock" -> {
                    // Time since the phone started, which the user cannot change, and which start it is
                    val boot = android.provider.Settings.Global.getInt(contentResolver, android.provider.Settings.Global.BOOT_COUNT, -1)
                    result.success(mapOf("boot" to boot, "elapsed" to android.os.SystemClock.elapsedRealtime()))
                }
                "protectSecret", "revealSecret" -> {
                    val value = call.argument<String>("value").orEmpty()
                    try {
                        result.success(
                            if (call.method == "protectSecret") SecretStore.protect(value) else SecretStore.reveal(value)
                        )
                    } catch (e: Exception) {
                        result.error("KEYSTORE", e.javaClass.simpleName, null)
                    }
                }
                "lastExit" -> result.success(NativeDiagnostics.lastExit(applicationContext))
                "setNativeDiagnostics" -> {
                    NativeDiagnostics.configure(call.argument<String>("logPath"))
                    NativeDiagnostics.hookSurfaces(this)
                    result.success(true)
                }
                "requestAudioFocus" -> {
                    setupAudioFocus()
                    result.success(true)
                }
                "abandonAudioFocus" -> {
                    abandonAudioFocus()
                    result.success(true)
                }
                "updatePlaybackState" -> {
                    val isPlaying = call.argument<Boolean>("isPlaying") ?: false
                    updateMediaSessionPlaybackState(isPlaying)
                    result.success(true)
                }
                "acquireMulticastLock" -> {
                    acquireMulticastLock()
                    result.success(true)
                }
                "releaseMulticastLock" -> {
                    releaseMulticastLock()
                    result.success(true)
                }
                "getStorageStats" -> {
                    try {
                        val path = call.argument<String>("path") ?: Environment.getExternalStorageDirectory().path
                        val stat = StatFs(path)
                        val blockSize = stat.blockSizeLong
                        val totalBlocks = stat.blockCountLong
                        val availableBlocks = stat.availableBlocksLong

                        val totalBytes = totalBlocks * blockSize
                        val freeBytes = availableBlocks * blockSize
                        val usedBytes = totalBytes - freeBytes

                        val map = mapOf(
                            "totalBytes" to totalBytes,
                            "usedBytes" to usedBytes,
                            "freeBytes" to freeBytes
                        )
                        result.success(map)
                    } catch (e: Exception) {
                        result.error("ERROR", e.message ?: "Failed to get storage stats", null)
                    }
                }
                "scanFiles" -> {
                    // Many files at once: after a folder was hidden from or shown in the gallery
                    val paths = call.argument<List<String>>("paths") ?: emptyList()
                    if (paths.isNotEmpty()) {
                        MediaScannerConnection.scanFile(applicationContext, paths.toTypedArray(), null, null)
                    }
                    result.success(true)
                }
                "imageEdit" -> {
                    Thread {
                        try {
                            @Suppress("UNCHECKED_CAST")
                            val out = ImageTools.edit(
                                java.io.File(call.argument<String>("input")!!),
                                java.io.File(call.argument<String>("output")!!),
                                call.argument<Int>("rotate") ?: 0,
                                (call.argument<List<Number>>("crop"))?.map { it.toDouble() },
                                call.argument<Int>("maxSide") ?: 0,
                                call.argument<String>("format") ?: "jpg",
                                call.argument<Int>("quality") ?: 92,
                                call.argument<Boolean>("removeLocation") ?: false,
                            )
                            runOnUiThread { result.success(out) }
                        } catch (e: Throwable) {
                            runOnUiThread { result.error("IMAGE_ERROR", e.message ?: "The photo could not be saved", null) }
                        }
                    }.start()
                }
                "imageWithoutLocation" -> {
                    Thread {
                        try {
                            val path = ImageTools.withoutLocation(
                                java.io.File(call.argument<String>("input")!!),
                                java.io.File(call.argument<String>("outputDir")!!),
                            )
                            runOnUiThread { result.success(path) }
                        } catch (e: Throwable) {
                            runOnUiThread { result.error("IMAGE_ERROR", e.message ?: "The photo could not be copied", null) }
                        }
                    }.start()
                }
                "aerolinkSharing" -> {
                    if (call.argument<Boolean>("on") == true) {
                        SharingService.start(applicationContext, call.argument<String>("name") ?: "This device")
                    } else {
                        SharingService.stop(applicationContext)
                    }
                    result.success(true)
                }
                "backgroundPlay" -> {
                    if (call.argument<Boolean>("on") == true) {
                        setupMediaSession()
                        PlaybackService.sessionToken = mediaSession?.sessionToken
                        PlaybackService.start(applicationContext, call.argument<String>("title") ?: "AeroFiles")
                    } else {
                        PlaybackService.stop(applicationContext)
                    }
                    result.success(true)
                }
                "scanFile" -> {
                    try {
                        val path = call.argument<String>("path")
                        if (path != null) {
                            MediaScannerConnection.scanFile(applicationContext, arrayOf(path), null, null)
                            result.success(true)
                        } else {
                            result.success(false)
                        }
                    } catch (e: Exception) {
                        result.error("ERROR", e.message ?: "Failed to scan file", null)
                    }
                }
                "openUrl" -> {
                    try {
                        startActivity(Intent(Intent.ACTION_VIEW, android.net.Uri.parse(call.argument<String>("url"))))
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("ERROR", e.message ?: "Failed to open link", null)
                    }
                }
                "openWith" -> {
                    val path = call.argument<String>("path")
                    var mimeType = call.argument<String>("mimeType")
                    if (path.isNullOrEmpty()) {
                        result.error("INVALID_PATH", "Path is empty", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val file = File(path)
                        if (!file.exists()) {
                            result.error("NOT_FOUND", "File does not exist: $path", null)
                            return@setMethodCallHandler
                        }
                        if (mimeType.isNullOrEmpty() || mimeType == "application/octet-stream") {
                            val ext = file.extension.lowercase()
                            mimeType = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "*/*"
                        }
                        val uri = FileProvider.getUriForFile(
                            applicationContext,
                            "${applicationContext.packageName}.fileProvider.com.crazecoder.openfile",
                            file
                        )
                        val intent = Intent(Intent.ACTION_VIEW).apply {
                            setDataAndType(uri, mimeType)
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        val chooser = Intent.createChooser(intent, "Open with").apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }
                        startActivity(chooser)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("ERROR", e.message ?: "Failed to open chooser", null)
                    }
                }
                "setAutoPip" -> {
                    // A video plays and auto PiP is on: leaving the app shrinks it into PiP
                    autoPip = call.argument<Boolean>("enabled") == true
                    pipWidth = call.argument<Int>("width") ?: pipWidth
                    pipHeight = call.argument<Int>("height") ?: pipHeight
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                        try {
                            setPictureInPictureParams(pipParams(autoEnter = autoPip))
                        } catch (_: Exception) {}
                    }
                    result.success(true)
                }
                "enterPipMode" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        try {
                            call.argument<Int>("width")?.let { pipWidth = it }
                            call.argument<Int>("height")?.let { pipHeight = it }
                            val entered = enterPictureInPictureMode(pipParams(autoEnter = autoPip))
                            result.success(entered)
                        } catch (e: Exception) {
                            result.error("PIP_ERROR", e.message ?: "Failed to enter PiP mode", null)
                        }
                    } else {
                        result.success(false)
                    }
                }
                "trimVideo" -> {
                    val inputPath = call.argument<String>("inputPath")
                    val outputPath = call.argument<String>("outputPath")
                    val startMs = (call.argument<Number>("startMs"))?.toLong() ?: 0L
                    val endMs = (call.argument<Number>("endMs"))?.toLong() ?: 0L

                    if (inputPath.isNullOrEmpty() || outputPath.isNullOrEmpty() || endMs <= startMs) {
                        result.error("INVALID_ARGS", "Invalid trim arguments", null)
                        return@setMethodCallHandler
                    }

                    if (videoEditorHelper == null) {
                        videoEditorHelper = VideoEditorHelper(applicationContext)
                    }

                    val isReplied = java.util.concurrent.atomic.AtomicBoolean(false)
                    fun safeSuccess(data: Any?) {
                        if (isReplied.compareAndSet(false, true)) {
                            runOnUiThread {
                                stopVideoNotification()
                                result.success(data)
                            }
                        }
                    }
                    fun safeError(code: String, message: String?) {
                        if (isReplied.compareAndSet(false, true)) {
                            runOnUiThread {
                                stopVideoNotification()
                                result.error(code, message, null)
                            }
                        }
                    }

                    var lastNotifiedP = -1
                    updateVideoNotification("Trimming Video", "Rendering trimmed clip...", 0, 100)

                    videoEditorHelper?.trimVideo(
                        inputPath,
                        outputPath,
                        startMs,
                        endMs,
                        onProgress = { progress ->
                            runOnUiThread {
                                methodChannel?.invokeMethod("onVideoProcessProgress", mapOf(
                                    "progress" to progress
                                ))
                                videoMethodChannel?.invokeMethod("onVideoProcessProgress", mapOf(
                                    "progress" to progress
                                ))
                                if (progress != lastNotifiedP) {
                                    lastNotifiedP = progress
                                    updateVideoNotification("Trimming Video", "Rendering: $progress%", progress, 100)
                                }
                            }
                        },
                        onComplete = { outPath ->
                            runOnUiThread {
                                methodChannel?.invokeMethod("onVideoProcessProgress", mapOf(
                                    "progress" to 100
                                ))
                                videoMethodChannel?.invokeMethod("onVideoProcessProgress", mapOf(
                                    "progress" to 100
                                ))
                                safeSuccess(outPath)
                            }
                        },
                        onError = { error ->
                            safeError("TRIM_ERROR", error)
                        }
                    )
                }
                "mergeVideos" -> {
                    val inputPaths = call.argument<List<String>>("inputPaths")
                    val outputPath = call.argument<String>("outputPath")

                    if (inputPaths.isNullOrEmpty() || outputPath.isNullOrEmpty()) {
                        result.error("INVALID_ARGS", "Invalid merge arguments", null)
                        return@setMethodCallHandler
                    }

                    if (videoEditorHelper == null) {
                        videoEditorHelper = VideoEditorHelper(applicationContext)
                    }

                    val isReplied = java.util.concurrent.atomic.AtomicBoolean(false)
                    fun safeSuccess(data: Any?) {
                        if (isReplied.compareAndSet(false, true)) {
                            runOnUiThread {
                                stopVideoNotification()
                                result.success(data)
                            }
                        }
                    }
                    fun safeError(code: String, message: String?) {
                        if (isReplied.compareAndSet(false, true)) {
                            runOnUiThread {
                                stopVideoNotification()
                                result.error(code, message, null)
                            }
                        }
                    }

                    var lastNotifiedP = -1
                    updateVideoNotification("Merging Videos", "Combining ${inputPaths.size} clips...", 0, 100)

                    videoEditorHelper?.mergeVideos(
                        inputPaths,
                        outputPath,
                        onProgress = { progress ->
                            runOnUiThread {
                                methodChannel?.invokeMethod("onVideoProcessProgress", mapOf(
                                    "progress" to progress
                                ))
                                videoMethodChannel?.invokeMethod("onVideoProcessProgress", mapOf(
                                    "progress" to progress
                                ))
                                if (progress != lastNotifiedP) {
                                    lastNotifiedP = progress
                                    updateVideoNotification("Merging Videos", "Rendering: $progress%", progress, 100)
                                }
                            }
                        },
                        onComplete = { outPath ->
                            runOnUiThread {
                                methodChannel?.invokeMethod("onVideoProcessProgress", mapOf(
                                    "progress" to 100
                                ))
                                videoMethodChannel?.invokeMethod("onVideoProcessProgress", mapOf(
                                    "progress" to 100
                                ))
                                safeSuccess(outPath)
                            }
                        },
                        onError = { error ->
                            safeError("MERGE_ERROR", error)
                        }
                    )
                }
                "cancelVideoProcess" -> {
                    videoEditorHelper?.cancel()
                    stopVideoNotification()
                    result.success(true)
                }
                "getVideoMetadata" -> {
                    val path = call.argument<String>("path")
                    if (path.isNullOrEmpty()) {
                        result.error("INVALID_PATH", "Path is empty", null)
                        return@setMethodCallHandler
                    }
                    if (videoEditorHelper == null) {
                        videoEditorHelper = VideoEditorHelper(applicationContext)
                    }
                    val meta = videoEditorHelper?.getVideoMetadata(path) ?: emptyMap<String, Any>()
                    result.success(meta)
                }
                "getMediaDetails" -> {
                    val path = call.argument<String>("path")
                    if (path.isNullOrEmpty()) {
                        result.error("INVALID_PATH", "Path is empty", null)
                        return@setMethodCallHandler
                    }
                    // Reading a large file can take a moment, so keep it off the UI thread
                    Thread {
                        val details = MediaDetails.read(path)
                        runOnUiThread { result.success(details) }
                    }.start()
                }
                "getVideoThumbnail" -> {
                    val path = call.argument<String>("path")
                    if (path.isNullOrEmpty()) {
                        result.success(null)
                        return@setMethodCallHandler
                    }

                    val file = File(path)
                    if (!file.exists() || !file.canRead()) {
                        result.success(null)
                        return@setMethodCallHandler
                    }

                    thumbnailExecutor.execute {
                        val thumbDir = File(applicationContext.cacheDir, "thumbnails").apply {
                            if (!exists()) mkdirs()
                        }
                        val lastModified = file.lastModified()
                        val cacheKey = "${md5(file.absolutePath)}_${lastModified}.jpg"
                        val cacheFile = File(thumbDir, cacheKey)

                        // ⚡ Instant Disk-Cache Hit: return cached thumbnail immediately without decoding
                        if (cacheFile.exists() && cacheFile.length() > 0) {
                            try {
                                val cachedBytes = cacheFile.readBytes()
                                cacheFile.setLastModified(System.currentTimeMillis())
                                runOnUiThread { result.success(cachedBytes) }
                                return@execute
                            } catch (_: Throwable) {}
                        }

                        val note = DecodeGuard.begin(applicationContext, file)
                        if (note == null) {
                            runOnUiThread { result.success(null) }
                            return@execute
                        }

                        try {
                        var bitmap: Bitmap? = null
                        var retriever: MediaMetadataRetriever? = null
                        var fis: java.io.FileInputStream? = null
                        var tempLink: File? = null
                        try {
                            val isTransportStream = isMpegTs(file) ||
                                file.name.contains(".digital", ignoreCase = true) ||
                                file.name.contains(".mms", ignoreCase = true) ||
                                file.extension.equals("ts", ignoreCase = true)

                            // For transport streams (even if disguised as .mp4 by downloaders),
                            // create a zero-copy .ts symlink so Android demuxes it as MPEG-TS:
                            if (isTransportStream) {
                                try {
                                    val linkFile = File(applicationContext.cacheDir, "th_${System.nanoTime()}_${Thread.currentThread().id}.ts")
                                    android.system.Os.symlink(file.absolutePath, linkFile.absolutePath)
                                    tempLink = linkFile

                                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                                        try {
                                            bitmap = ThumbnailUtils.createVideoThumbnail(linkFile, Size(320, 320), null)
                                        } catch (_: Throwable) {}
                                    }

                                    if (bitmap == null) {
                                        retriever = MediaMetadataRetriever()
                                        retriever.setDataSource(linkFile.absolutePath)
                                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                                            try {
                                                bitmap = retriever.getFrameAtIndex(0)
                                            } catch (_: Throwable) {}
                                        }
                                        if (bitmap == null) {
                                            bitmap = retriever.frameAtTime
                                                ?: retriever.getFrameAtTime(-1)
                                                ?: retriever.getFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST)
                                                ?: retriever.getFrameAtTime(1000000, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                                        }
                                    }
                                } catch (_: Throwable) {}
                            }

                            // Standard container processing
                            if (bitmap == null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                                try {
                                    bitmap = ThumbnailUtils.createVideoThumbnail(file, Size(320, 320), null)
                                } catch (_: Throwable) {}
                            }

                            if (bitmap == null) {
                                try {
                                    retriever?.release()
                                    retriever = MediaMetadataRetriever()
                                    retriever.setDataSource(file.absolutePath)
                                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                                        try {
                                            bitmap = retriever.getFrameAtIndex(0)
                                        } catch (_: Throwable) {}
                                    }
                                    if (bitmap == null) {
                                        bitmap = retriever.frameAtTime
                                            ?: retriever.getFrameAtTime(-1)
                                            ?: retriever.getFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST)
                                            ?: retriever.getFrameAtTime(1000000, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                                    }
                                } catch (_: Throwable) {}
                            }

                            if (bitmap == null) {
                                try {
                                    fis = java.io.FileInputStream(file)
                                    retriever?.release()
                                    retriever = MediaMetadataRetriever()
                                    retriever.setDataSource(fis.fd)
                                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                                        try {
                                            bitmap = retriever.getFrameAtIndex(0)
                                        } catch (_: Throwable) {}
                                    }
                                    if (bitmap == null) {
                                        bitmap = retriever.frameAtTime
                                            ?: retriever.getFrameAtTime(-1)
                                            ?: retriever.getFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST)
                                            ?: retriever.getFrameAtTime(1000000, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                                    }
                                } catch (_: Throwable) {
                                    try {
                                        retriever?.release()
                                        retriever = MediaMetadataRetriever()
                                        retriever.setDataSource(path)
                                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                                            try {
                                                bitmap = retriever.getFrameAtIndex(0)
                                            } catch (_: Throwable) {}
                                        }
                                        if (bitmap == null) {
                                            bitmap = retriever.frameAtTime
                                                ?: retriever.getFrameAtTime(-1)
                                                ?: retriever.getFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST)
                                        }
                                    } catch (_: Throwable) {}
                                }
                            }

                            if (bitmap != null) {
                                val maxDim = 320
                                val width = bitmap.width
                                val height = bitmap.height
                                val scale = if (width > height) maxDim.toFloat() / width else maxDim.toFloat() / height
                                val scaledBitmap = if (scale < 1.0f) {
                                    Bitmap.createScaledBitmap(
                                        bitmap,
                                        (width * scale).toInt().coerceAtLeast(1),
                                        (height * scale).toInt().coerceAtLeast(1),
                                        true
                                    )
                                } else {
                                    bitmap
                                }

                                val stream = ByteArrayOutputStream()
                                scaledBitmap.compress(Bitmap.CompressFormat.JPEG, 75, stream)
                                val bytes = stream.toByteArray()
                                if (scaledBitmap != bitmap) {
                                    scaledBitmap.recycle()
                                }
                                bitmap.recycle()

                                // Save to persistent disk cache
                                try {
                                    cacheFile.writeBytes(bytes)
                                    trimThumbnailDiskCache(thumbDir)
                                } catch (_: Throwable) {}

                                runOnUiThread { result.success(bytes) }
                            } else {
                                runOnUiThread { result.success(null) }
                            }
                        } catch (_: Throwable) {
                            runOnUiThread { result.success(null) }
                        } finally {
                            try {
                                retriever?.release()
                            } catch (_: Throwable) {}
                            try {
                                fis?.close()
                            } catch (_: Throwable) {}
                            try {
                                tempLink?.delete()
                            } catch (_: Throwable) {}
                        }
                        } finally {
                            note.delete()
                        }
                    }
                }
                "getImageThumbnail" -> {
                    val path = call.argument<String>("path")
                    if (path.isNullOrEmpty()) {
                        result.success(null)
                        return@setMethodCallHandler
                    }
                    val maxDim = (call.argument<Int>("maxDim") ?: 320).coerceIn(64, 4096)

                    val file = File(path)
                    if (!file.exists() || !file.canRead()) {
                        result.success(null)
                        return@setMethodCallHandler
                    }

                    thumbnailExecutor.execute {
                        val thumbDir = File(applicationContext.cacheDir, "thumbnails").apply {
                            if (!exists()) mkdirs()
                        }
                        val lastModified = file.lastModified()
                        val cacheKey = "img_${maxDim}_${md5(file.absolutePath)}_${lastModified}.jpg"
                        val cacheFile = File(thumbDir, cacheKey)

                        // ⚡ Instant disk-cache hit
                        if (cacheFile.exists() && cacheFile.length() > 0) {
                            try {
                                val cachedBytes = cacheFile.readBytes()
                                cacheFile.setLastModified(System.currentTimeMillis())
                                runOnUiThread { result.success(cachedBytes) }
                                return@execute
                            } catch (_: Throwable) {}
                        }

                        val note = DecodeGuard.begin(applicationContext, file)
                        if (note == null) {
                            runOnUiThread { result.success(null) }
                            return@execute
                        }

                        try {
                        var bitmap: Bitmap? = null
                        try {
                            // Android's native decoders handle HEIC/HEIF, TIFF and more,
                            // which Flutter's built-in image codec cannot.
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                                try {
                                    bitmap = ThumbnailUtils.createImageThumbnail(file, Size(maxDim, maxDim), null)
                                } catch (_: Throwable) {}
                            }

                            // Fallback: downsampled BitmapFactory decode (also covers HEIC on API 28).
                            if (bitmap == null) {
                                try {
                                    val bounds = android.graphics.BitmapFactory.Options().apply { inJustDecodeBounds = true }
                                    android.graphics.BitmapFactory.decodeFile(file.absolutePath, bounds)
                                    var sample = 1
                                    val longest = maxOf(bounds.outWidth, bounds.outHeight)
                                    while (longest / sample > maxDim * 2) sample *= 2
                                    val opts = android.graphics.BitmapFactory.Options().apply { inSampleSize = sample }
                                    bitmap = android.graphics.BitmapFactory.decodeFile(file.absolutePath, opts)
                                } catch (_: Throwable) {}
                            }

                            if (bitmap != null) {
                                val width = bitmap.width
                                val height = bitmap.height
                                val scale = if (width > height) maxDim.toFloat() / width else maxDim.toFloat() / height
                                val scaledBitmap = if (scale < 1.0f) {
                                    Bitmap.createScaledBitmap(
                                        bitmap,
                                        (width * scale).toInt().coerceAtLeast(1),
                                        (height * scale).toInt().coerceAtLeast(1),
                                        true
                                    )
                                } else {
                                    bitmap
                                }

                                val stream = ByteArrayOutputStream()
                                scaledBitmap.compress(Bitmap.CompressFormat.JPEG, 80, stream)
                                val bytes = stream.toByteArray()
                                if (scaledBitmap != bitmap) {
                                    scaledBitmap.recycle()
                                }
                                bitmap.recycle()

                                try {
                                    cacheFile.writeBytes(bytes)
                                    trimThumbnailDiskCache(thumbDir)
                                } catch (_: Throwable) {}

                                runOnUiThread { result.success(bytes) }
                            } else {
                                runOnUiThread { result.success(null) }
                            }
                        } catch (_: Throwable) {
                            try { bitmap?.recycle() } catch (_: Throwable) {}
                            runOnUiThread { result.success(null) }
                        }
                        } finally {
                            note.delete()
                        }
                    }
                }
                "openStorageSettings" -> {
                    try {
                        startActivity(Intent(android.provider.Settings.ACTION_INTERNAL_STORAGE_SETTINGS))
                        result.success(true)
                    } catch (_: Exception) {
                        result.success(false)
                    }
                }
                "clearThumbnailCache" -> {
                    thumbnailExecutor.execute {
                        try {
                            DecodeGuard.folder(applicationContext).deleteRecursively()
                            val thumbDir = File(applicationContext.cacheDir, "thumbnails")
                            if (thumbDir.exists()) {
                                thumbDir.deleteRecursively()
                                thumbDir.mkdirs()
                            }
                        } catch (_: Throwable) {}
                        runOnUiThread { result.success(true) }
                    }
                }
                "getScreenBrightness" -> {
                    try {
                        val winVal = window.attributes.screenBrightness
                        if (winVal >= 0f) {
                            result.success(winVal.toDouble().coerceIn(0.0, 1.0))
                        } else {
                            val sysRaw = android.provider.Settings.System.getInt(
                                contentResolver,
                                android.provider.Settings.System.SCREEN_BRIGHTNESS,
                                128
                            )
                            val normalized = (sysRaw / 255.0).coerceIn(0.05, 1.0)
                            result.success(normalized)
                        }
                    } catch (_: Throwable) {
                        result.success(0.5)
                    }
                }
                "setScreenBrightness" -> {
                    val value = call.argument<Number>("value")?.toFloat() ?: -1f
                    runOnUiThread {
                        try {
                            val lp = window.attributes
                            lp.screenBrightness = if (value < 0f) {
                                android.view.WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
                            } else {
                                value.coerceIn(0.01f, 1.0f)
                            }
                            window.attributes = lp
                            result.success(true)
                        } catch (_: Throwable) {
                            result.success(false)
                        }
                    }
                }
                "getMediaVolume" -> {
                    try {
                        val am = audioManager ?: (getSystemService(Context.AUDIO_SERVICE) as AudioManager).also {
                            audioManager = it
                        }
                        val cur = am.getStreamVolume(AudioManager.STREAM_MUSIC)
                        val max = am.getStreamMaxVolume(AudioManager.STREAM_MUSIC).coerceAtLeast(1)
                        result.success((cur.toDouble() / max.toDouble()) * 100.0)
                    } catch (_: Throwable) {
                        result.success(100.0)
                    }
                }
                "setMediaVolume" -> {
                    val percent = (call.argument<Number>("percent")?.toDouble() ?: 100.0).coerceIn(0.0, 100.0)
                    try {
                        val am = audioManager ?: (getSystemService(Context.AUDIO_SERVICE) as AudioManager).also {
                            audioManager = it
                        }
                        val max = am.getStreamMaxVolume(AudioManager.STREAM_MUSIC).coerceAtLeast(1)
                        val targetIdx = kotlin.math.round((percent / 100.0) * max).toInt().coerceIn(0, max)
                        am.setStreamVolume(AudioManager.STREAM_MUSIC, targetIdx, 0)
                        result.success((targetIdx.toDouble() / max.toDouble()) * 100.0)
                    } catch (_: Throwable) {
                        result.success(percent)
                    }
                }
                else -> {
                    result.notImplemented()
                }
            }
        }

        videoMethodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.aerofiles.app/video_editor")
        videoMethodChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "trimVideo" -> {
                    val inputPath = call.argument<String>("inputPath")
                    val outputPath = call.argument<String>("outputPath")
                    val startMs = (call.argument<Number>("startMs"))?.toLong() ?: 0L
                    val endMs = (call.argument<Number>("endMs"))?.toLong() ?: 0L

                    if (inputPath.isNullOrEmpty() || outputPath.isNullOrEmpty() || endMs <= startMs) {
                        result.error("INVALID_ARGS", "Invalid trim arguments", null)
                        return@setMethodCallHandler
                    }

                    if (videoEditorHelper == null) {
                        videoEditorHelper = VideoEditorHelper(applicationContext)
                    }

                    val isReplied = java.util.concurrent.atomic.AtomicBoolean(false)
                    fun safeSuccess(data: Any?) {
                        if (isReplied.compareAndSet(false, true)) {
                            runOnUiThread {
                                stopVideoNotification()
                                result.success(data)
                            }
                        }
                    }
                    fun safeError(code: String, message: String?) {
                        if (isReplied.compareAndSet(false, true)) {
                            runOnUiThread {
                                stopVideoNotification()
                                result.error(code, message, null)
                            }
                        }
                    }

                    var lastNotifiedP = -1
                    updateVideoNotification("Trimming Video", "Rendering trimmed clip...", 0, 100)

                    videoEditorHelper?.trimVideo(
                        inputPath,
                        outputPath,
                        startMs,
                        endMs,
                        onProgress = { progress ->
                            runOnUiThread {
                                videoMethodChannel?.invokeMethod("onVideoProcessProgress", mapOf(
                                    "progress" to progress
                                ))
                                methodChannel?.invokeMethod("onVideoProcessProgress", mapOf(
                                    "progress" to progress
                                ))
                                if (progress != lastNotifiedP) {
                                    lastNotifiedP = progress
                                    updateVideoNotification("Trimming Video", "Rendering: $progress%", progress, 100)
                                }
                            }
                        },
                        onComplete = { outPath ->
                            runOnUiThread {
                                videoMethodChannel?.invokeMethod("onVideoProcessProgress", mapOf(
                                    "progress" to 100
                                ))
                                methodChannel?.invokeMethod("onVideoProcessProgress", mapOf(
                                    "progress" to 100
                                ))
                                safeSuccess(outPath)
                            }
                        },
                        onError = { error ->
                            safeError("TRIM_ERROR", error)
                        }
                    )
                }
                "mergeVideos" -> {
                    val inputPaths = call.argument<List<String>>("inputPaths")
                    val outputPath = call.argument<String>("outputPath")

                    if (inputPaths.isNullOrEmpty() || outputPath.isNullOrEmpty()) {
                        result.error("INVALID_ARGS", "Invalid merge arguments", null)
                        return@setMethodCallHandler
                    }

                    if (videoEditorHelper == null) {
                        videoEditorHelper = VideoEditorHelper(applicationContext)
                    }

                    val isReplied = java.util.concurrent.atomic.AtomicBoolean(false)
                    fun safeSuccess(data: Any?) {
                        if (isReplied.compareAndSet(false, true)) {
                            runOnUiThread {
                                stopVideoNotification()
                                result.success(data)
                            }
                        }
                    }
                    fun safeError(code: String, message: String?) {
                        if (isReplied.compareAndSet(false, true)) {
                            runOnUiThread {
                                stopVideoNotification()
                                result.error(code, message, null)
                            }
                        }
                    }

                    var lastNotifiedP = -1
                    updateVideoNotification("Merging Videos", "Combining ${inputPaths.size} clips...", 0, 100)

                    videoEditorHelper?.mergeVideos(
                        inputPaths,
                        outputPath,
                        onProgress = { progress ->
                            runOnUiThread {
                                videoMethodChannel?.invokeMethod("onVideoProcessProgress", mapOf(
                                    "progress" to progress
                                ))
                                methodChannel?.invokeMethod("onVideoProcessProgress", mapOf(
                                    "progress" to progress
                                ))
                                if (progress != lastNotifiedP) {
                                    lastNotifiedP = progress
                                    updateVideoNotification("Merging Videos", "Rendering: $progress%", progress, 100)
                                }
                            }
                        },
                        onComplete = { outPath ->
                            runOnUiThread {
                                videoMethodChannel?.invokeMethod("onVideoProcessProgress", mapOf(
                                    "progress" to 100
                                ))
                                methodChannel?.invokeMethod("onVideoProcessProgress", mapOf(
                                    "progress" to 100
                                ))
                                safeSuccess(outPath)
                            }
                        },
                        onError = { error ->
                            safeError("MERGE_ERROR", error)
                        }
                    )
                }
                "cancelVideoProcess" -> {
                    videoEditorHelper?.cancel()
                    stopVideoNotification()
                    result.success(true)
                }
                "getVideoMetadata" -> {
                    val path = call.argument<String>("path")
                    if (path.isNullOrEmpty()) {
                        result.error("INVALID_PATH", "Path is empty", null)
                        return@setMethodCallHandler
                    }
                    if (videoEditorHelper == null) {
                        videoEditorHelper = VideoEditorHelper(applicationContext)
                    }
                    val meta = videoEditorHelper?.getVideoMetadata(path) ?: emptyMap<String, Any>()
                    result.success(meta)
                }
                else -> {
                    result.notImplemented()
                }
            }
        }

        usbMethodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.aerofiles.app/usb")
        if (alreadyRunning) {
            initialUsbIntentData?.let { usbMethodChannel?.invokeMethod("onUsbIntent", it) }
        }
        usbMethodChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "getUsbDrives" -> {
                    try {
                        val volumes = UsbMonitor.getExternalStorageVolumes(applicationContext)
                        result.success(volumes)
                    } catch (e: Exception) {
                        result.error("ERROR", e.message ?: "Failed to get USB drives", null)
                    }
                }
                "getInitialUsbIntent" -> {
                    result.success(initialUsbIntentData)
                    initialUsbIntentData = null
                }
                "getInitialShortcut" -> {
                    result.success(initialShortcutData)
                    initialShortcutData = null
                }
                "getInitialSharedText" -> {
                    result.success(initialSharedText)
                    initialSharedText = null
                }
                "getInitialViewIntent" -> {
                    result.success(initialViewIntentData)
                    initialViewIntentData = null
                }
                "dismissUsbNotification" -> {
                    UsbMonitor.dismissUsbNotification(applicationContext)
                    result.success(true)
                }
                "checkUsbAndNotify" -> {
                    UsbMonitor.checkAndNotifyUsb(applicationContext)
                    result.success(true)
                }
                else -> {
                    result.notImplemented()
                }
            }
        }
    }

    /** Reconnects to a transfer that kept running after the app was closed. */
    override fun provideFlutterEngine(context: Context): FlutterEngine? =
        // A file opened from another app gets its own screen and must not take over the transfer
        if (intent?.action == Intent.ACTION_VIEW) null else TransferCenter.takeDetachedEngine()

    /** Same as the default, but with a fragment that can leave its engine running. */
    override fun createFlutterFragment(): FlutterFragment =
        FlutterFragment.NewEngineFragmentBuilder(TransferFlutterFragment::class.java)
            .dartEntrypoint(dartEntrypointFunctionName)
            .initialRoute(initialRoute)
            .appBundlePath(appBundlePath)
            .flutterShellArgs(FlutterShellArgs.fromIntent(intent))
            .handleDeeplinking(shouldHandleDeeplinking())
            .renderMode(renderMode)
            .transparencyMode(TransparencyMode.transparent)
            .shouldAttachEngineToActivity(shouldAttachEngineToActivity())
            .shouldDelayFirstAndroidViewDraw(renderMode == RenderMode.surface)
            .shouldAutomaticallyHandleOnBackPressed(true)
            .build()

    override fun onStart() {
        super.onStart()
        TransferCenter.onActivityStarted(this)
    }

    override fun onStop() {
        TransferCenter.onActivityStopped()
        super.onStop()
    }

    override fun onPause() {
        NativeDiagnostics.log("INFO", "LIFECYCLE", "Activity onPause")
        super.onPause()
    }

    private var autoPip = false
    private var pipWidth = 16
    private var pipHeight = 9

    /** PiP in the video's own shape, within what Android allows (2.39:1 either way). */
    @androidx.annotation.RequiresApi(Build.VERSION_CODES.O)
    private fun pipParams(autoEnter: Boolean): android.app.PictureInPictureParams {
        var w = pipWidth.coerceAtLeast(1)
        var h = pipHeight.coerceAtLeast(1)
        if (w * 100 > h * 239) w = h * 239 / 100
        if (h * 100 > w * 239) h = w * 239 / 100
        val builder = android.app.PictureInPictureParams.Builder()
            .setAspectRatio(android.util.Rational(w.coerceAtLeast(1), h.coerceAtLeast(1)))
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            builder.setAutoEnterEnabled(autoEnter).setSeamlessResizeEnabled(true)
        }
        return builder.build()
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        // Android 12+ enters by itself (setAutoEnterEnabled); older versions are asked here
        if (autoPip && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
            try {
                enterPictureInPictureMode(pipParams(autoEnter = true))
            } catch (_: Exception) {}
        }
    }

    override fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean, newConfig: android.content.res.Configuration) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        methodChannel?.invokeMethod("onPipChanged", mapOf("inPip" to isInPictureInPictureMode))
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        NativeDiagnostics.log("INFO", "LIFECYCLE", "Window focus changed: hasFocus=$hasFocus")
        if (hasFocus) NativeDiagnostics.hookSurfaces(this)
    }

    @Suppress("DEPRECATION")
    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        NativeDiagnostics.log("WARN", "LIFECYCLE", "onTrimMemory level=$level")
    }

    override fun onDestroy() {
        NativeDiagnostics.log("INFO", "LIFECYCLE", "Activity onDestroy")
        if (!isChangingConfigurations) PlaybackService.stop(applicationContext)
        if (!isChangingConfigurations) SharingService.stop(applicationContext)
        UsbMonitor.setStateChangedListener(null)
        abandonAudioFocus()
        releaseMediaSession()
        videoEditorHelper?.cancel()
        stopVideoNotification()
        currentEngine?.takeIf { TransferCenter.isActive(it) && !isChangingConfigurations }?.let {
            methodChannel?.invokeMethod("onMediaPause", null)
            TransferCenter.notifyScreenClosed(it)
        }
        super.onDestroy()
    }

    override fun dispatchKeyEvent(event: android.view.KeyEvent): Boolean {
        if (event.action == android.view.KeyEvent.ACTION_DOWN) {
            when (event.keyCode) {
                android.view.KeyEvent.KEYCODE_HEADSETHOOK,
                android.view.KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE -> {
                    runOnUiThread {
                        methodChannel?.invokeMethod("onMediaPlayPause", null)
                    }
                    return true
                }
                android.view.KeyEvent.KEYCODE_MEDIA_PLAY -> {
                    runOnUiThread {
                        methodChannel?.invokeMethod("onMediaPlay", null)
                    }
                    return true
                }
                android.view.KeyEvent.KEYCODE_MEDIA_PAUSE -> {
                    runOnUiThread {
                        methodChannel?.invokeMethod("onMediaPause", null)
                    }
                    return true
                }
                android.view.KeyEvent.KEYCODE_MEDIA_NEXT -> {
                    runOnUiThread {
                        methodChannel?.invokeMethod("onMediaNext", null)
                    }
                    return true
                }
                android.view.KeyEvent.KEYCODE_MEDIA_PREVIOUS -> {
                    runOnUiThread {
                        methodChannel?.invokeMethod("onMediaPrevious", null)
                    }
                    return true
                }
            }
        }
        return super.dispatchKeyEvent(event)
    }
}
