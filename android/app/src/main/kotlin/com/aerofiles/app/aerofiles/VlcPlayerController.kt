package com.aerofiles.app.aerofiles

import android.content.Context
import android.graphics.Color
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import org.videolan.libvlc.LibVLC
import org.videolan.libvlc.Media
import org.videolan.libvlc.MediaPlayer
import org.videolan.libvlc.interfaces.IMedia
import org.videolan.libvlc.util.VLCVideoLayout

class VlcPlayerController(
    private val context: Context,
    messenger: BinaryMessenger
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    companion object {
        private const val TAG = "AeroVLC"
        const val VIEW_TYPE = "com.aerofiles.app/vlc_video_view"
        private const val METHOD_CHANNEL = "com.aerofiles.app/vlc_player"
        private const val EVENT_CHANNEL = "com.aerofiles.app/vlc_player_events"
    }

    private data class PlayerSession(
        val id: Int,
        val libVLC: LibVLC,
        val mediaPlayer: MediaPlayer,
        var layout: VLCVideoLayout? = null,
        var useTextureView: Boolean = false,
        var videoOnly: Boolean = false,
        var decoderMode: String = "hwPlus",
        var currentUri: String? = null,
        var looping: Boolean = false,
        var autoPlay: Boolean = true,
        var lastWidth: Int = 0,
        var lastHeight: Int = 0,
        var lastDurationMs: Long = 0L,
        var lastPositionEmitMs: Long = 0L,
        var lastEmittedPosMs: Long = -1L,
        var lastVideoTrackId: Int = -1,
        var lastAudioTrackId: Int = -1,
        var lastSpuTrackId: Int = -1,
        var completed: Boolean = false,
        var disposed: Boolean = false
    )

    private val methodChannel = MethodChannel(messenger, METHOD_CHANNEL)
    private val eventChannel = EventChannel(messenger, EVENT_CHANNEL)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val sessions = HashMap<Int, PlayerSession>()
    private val pendingViews = HashMap<Int, Pair<VLCVideoLayout, Boolean>>()
    private var eventSink: EventChannel.EventSink? = null

    init {
        methodChannel.setMethodCallHandler(this)
        eventChannel.setStreamHandler(this)
    }

    fun getFactory(): PlatformViewFactory {
        return object : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
            override fun create(ctx: Context, viewId: Int, args: Any?): PlatformView {
                val params = args as? Map<*, *>
                val playerId = (params?.get("playerId") as? Number)?.toInt() ?: 0
                val useTextureView = (params?.get("useTextureView") as? Boolean) ?: false
                return VlcVideoPlatformView(ctx, playerId, useTextureView)
            }
        }
    }

    private inner class VlcVideoPlatformView(
        ctx: Context,
        private val playerId: Int,
        useTextureView: Boolean
    ) : PlatformView {
        private val container = FrameLayout(ctx).apply {
            setBackgroundColor(Color.BLACK)
            clipChildren = true
            clipToPadding = true
            layoutParams = ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT
            )
        }

        private val videoLayout = VLCVideoLayout(ctx).apply {
            setBackgroundColor(Color.TRANSPARENT)
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
        }

        init {
            container.addView(videoLayout)
            attachViewToSession(playerId, videoLayout, useTextureView)
        }

        override fun getView(): View = container

        override fun dispose() {
            detachViewFromSession(playerId, videoLayout)
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    private fun emit(event: Map<String, Any?>) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            eventSink?.success(event)
        } else {
            mainHandler.post { eventSink?.success(event) }
        }
    }

    private fun buildLibVlc(decoderMode: String, verboseLog: Boolean): LibVLC {
        val options = ArrayList<String>().apply {
            add("--no-drop-late-frames")
            add("--no-skip-frames")
            add("--file-caching=600")
            add("--network-caching=1500")
            add("--http-reconnect")
            add("--avcodec-fast")
            add("--sub-autodetect-file")
            add("--audio-resampler=soxr")
            if (decoderMode == "sw") {
                add("--avcodec-hw=none")
                add("--avcodec-threads=6")
            } else {
                add("--avcodec-threads=4")
            }
            if (verboseLog) {
                add("-v")
            }
        }
        return LibVLC(context, options)
    }

    private fun attachViewToSession(playerId: Int, layout: VLCVideoLayout, useTextureView: Boolean) {
        mainHandler.post {
            val session = sessions[playerId]
            if (session == null || session.disposed) {
                pendingViews[playerId] = Pair(layout, useTextureView)
                return@post
            }
            pendingViews.remove(playerId)
            try {
                if (session.layout != null && session.layout != layout) {
                    session.mediaPlayer.detachViews()
                }
            } catch (_: Throwable) {}

            session.layout = layout
            session.useTextureView = useTextureView
            if (!session.videoOnly) {
                try {
                    session.mediaPlayer.attachViews(layout, null, true, useTextureView)
                    emit(
                        mapOf(
                            "type" to "surface",
                            "playerId" to playerId,
                            "attached" to true,
                            "textureView" to useTextureView
                        )
                    )
                } catch (e: Throwable) {
                    Log.e(TAG, "attachViews failed for player $playerId", e)
                }
            }
        }
    }

    private fun detachViewFromSession(playerId: Int, layout: VLCVideoLayout) {
        pendingViews.remove(playerId)
        val session = sessions[playerId] ?: return
        if (session.layout == layout) {
            try {
                session.mediaPlayer.detachViews()
            } catch (_: Throwable) {}
            session.layout = null
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "createPlayer" -> {
                val playerId = (call.argument<Number>("playerId"))?.toInt() ?: 0
                val decoderMode = call.argument<String>("decoderMode") ?: "hwPlus"
                val videoOnly = call.argument<Boolean>("audioOnly") ?: false
                val verboseLog = call.argument<Boolean>("verboseLog") ?: false
                createSession(playerId, decoderMode, videoOnly, verboseLog)
                result.success(true)
            }
            "open" -> {
                val playerId = (call.argument<Number>("playerId"))?.toInt() ?: 0
                val uri = call.argument<String>("uri") ?: ""
                val autoPlay = call.argument<Boolean>("autoPlay") ?: true
                val decoderMode = call.argument<String>("decoderMode")
                val looping = call.argument<Boolean>("looping")
                openMedia(playerId, uri, autoPlay, decoderMode, looping)
                result.success(true)
            }
            "play" -> {
                val playerId = (call.argument<Number>("playerId"))?.toInt() ?: 0
                sessions[playerId]?.let { s ->
                    if (s.completed && s.currentUri != null) {
                        openMedia(playerId, s.currentUri!!, true, s.decoderMode, s.looping)
                    } else {
                        s.mediaPlayer.play()
                    }
                    s.layout?.keepScreenOn = true
                }
                result.success(true)
            }
            "pause" -> {
                val playerId = (call.argument<Number>("playerId"))?.toInt() ?: 0
                sessions[playerId]?.let { s ->
                    s.mediaPlayer.pause()
                    s.layout?.keepScreenOn = false
                }
                result.success(true)
            }
            "stop" -> {
                val playerId = (call.argument<Number>("playerId"))?.toInt() ?: 0
                sessions[playerId]?.let { s ->
                    s.mediaPlayer.stop()
                    s.layout?.keepScreenOn = false
                }
                result.success(true)
            }
            "seek" -> {
                val playerId = (call.argument<Number>("playerId"))?.toInt() ?: 0
                val posMs = (call.argument<Number>("positionMs"))?.toLong() ?: 0L
                sessions[playerId]?.let { s ->
                    val target = posMs.coerceAtLeast(0L)
                    if (s.mediaPlayer.isSeekable) {
                        s.mediaPlayer.time = target
                    } else if (s.lastDurationMs > 0L) {
                        s.mediaPlayer.position = (target.toFloat() / s.lastDurationMs.toFloat()).coerceIn(0f, 1f)
                    }
                }
                result.success(true)
            }
            "setRate" -> {
                val playerId = (call.argument<Number>("playerId"))?.toInt() ?: 0
                val rate = (call.argument<Number>("rate"))?.toFloat() ?: 1.0f
                sessions[playerId]?.mediaPlayer?.rate = rate.coerceIn(0.25f, 4.0f)
                result.success(true)
            }
            "setVolume" -> {
                val playerId = (call.argument<Number>("playerId"))?.toInt() ?: 0
                val vol = (call.argument<Number>("volume"))?.toInt() ?: 100
                sessions[playerId]?.mediaPlayer?.volume = vol.coerceIn(0, 200)
                result.success(true)
            }
            "setLooping" -> {
                val playerId = (call.argument<Number>("playerId"))?.toInt() ?: 0
                val looping = call.argument<Boolean>("looping") ?: false
                sessions[playerId]?.looping = looping
                result.success(true)
            }
            "setAspectFitMode" -> {
                val playerId = (call.argument<Number>("playerId"))?.toInt() ?: 0
                val mode = call.argument<String>("mode") ?: "contain"
                sessions[playerId]?.mediaPlayer?.let { mp ->
                    when (mode) {
                        "cover" -> {
                            mp.aspectRatio = null
                            mp.videoScale = MediaPlayer.ScaleType.SURFACE_FIT_SCREEN
                        }
                        "fill" -> {
                            mp.aspectRatio = null
                            mp.videoScale = MediaPlayer.ScaleType.SURFACE_FILL
                        }
                        else -> {
                            mp.aspectRatio = null
                            mp.videoScale = MediaPlayer.ScaleType.SURFACE_BEST_FIT
                        }
                    }
                }
                result.success(true)
            }
            "setZoomTransform" -> {
                val playerId = (call.argument<Number>("playerId"))?.toInt() ?: 0
                val scale = (call.argument<Number>("scale"))?.toFloat() ?: 1.0f
                val panX = (call.argument<Number>("panX"))?.toFloat() ?: 0.0f
                val panY = (call.argument<Number>("panY"))?.toFloat() ?: 0.0f
                sessions[playerId]?.layout?.let { layout ->
                    val density = context.resources.displayMetrics.density
                    layout.scaleX = scale
                    layout.scaleY = scale
                    layout.translationX = panX * density
                    layout.translationY = panY * density
                }
                result.success(true)
            }
            "setAudioTrack" -> {
                val playerId = (call.argument<Number>("playerId"))?.toInt() ?: 0
                val trackId = (call.argument<Number>("trackId"))?.toInt() ?: -1
                val ok = sessions[playerId]?.mediaPlayer?.setAudioTrack(trackId) ?: false
                sessions[playerId]?.let { publishSnapshot(it) }
                result.success(ok)
            }
            "setSubtitleTrack" -> {
                val playerId = (call.argument<Number>("playerId"))?.toInt() ?: 0
                val trackId = (call.argument<Number>("trackId"))?.toInt() ?: -1
                val ok = sessions[playerId]?.mediaPlayer?.setSpuTrack(trackId) ?: false
                sessions[playerId]?.let { publishSnapshot(it) }
                result.success(ok)
            }
            "addSubtitleSlave" -> {
                val playerId = (call.argument<Number>("playerId"))?.toInt() ?: 0
                val path = call.argument<String>("path") ?: ""
                val session = sessions[playerId]
                if (session != null && path.isNotEmpty()) {
                    val uri = if (path.startsWith("/")) Uri.fromFile(java.io.File(path)) else Uri.parse(path)
                    val ok = session.mediaPlayer.addSlave(IMedia.Slave.Type.Subtitle, uri, true)
                    mainHandler.postDelayed({
                        if (!session.disposed) publishSnapshot(session)
                    }, 350)
                    result.success(ok)
                } else {
                    result.success(false)
                }
            }
            "setDecoderMode" -> {
                val playerId = (call.argument<Number>("playerId"))?.toInt() ?: 0
                val decoderMode = call.argument<String>("decoderMode") ?: "hwPlus"
                sessions[playerId]?.decoderMode = decoderMode
                result.success(true)
            }
            "disposePlayer" -> {
                val playerId = (call.argument<Number>("playerId"))?.toInt() ?: 0
                disposeSession(playerId)
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    private fun createSession(
        playerId: Int,
        decoderMode: String,
        audioOnly: Boolean,
        verboseLog: Boolean
    ) {
        disposeSession(playerId)
        val libVLC = buildLibVlc(decoderMode, verboseLog)
        val mp = MediaPlayer(libVLC)
        val session = PlayerSession(
            id = playerId,
            libVLC = libVLC,
            mediaPlayer = mp,
            videoOnly = audioOnly,
            decoderMode = decoderMode
        )
        sessions[playerId] = session

        val pending = pendingViews.remove(playerId)
        if (pending != null && !audioOnly) {
            session.layout = pending.first
            session.useTextureView = pending.second
            try {
                mp.attachViews(pending.first, null, true, pending.second)
                emit(
                    mapOf(
                        "type" to "surface",
                        "playerId" to playerId,
                        "attached" to true,
                        "textureView" to pending.second
                    )
                )
            } catch (e: Throwable) {
                Log.e(TAG, "attach pending layout failed", e)
            }
        }

        mp.setEventListener { event ->
            if (session.disposed) return@setEventListener
            when (event.type) {
                MediaPlayer.Event.Opening -> {
                    session.completed = false
                    emit(mapOf("type" to "state", "playerId" to playerId, "buffering" to true, "completed" to false))
                }
                MediaPlayer.Event.Buffering -> {
                    val pct = event.buffering
                    emit(
                        mapOf(
                            "type" to "state",
                            "playerId" to playerId,
                            "buffering" to (pct < 99.5f),
                            "bufferingPercent" to pct.toDouble()
                        )
                    )
                }
                MediaPlayer.Event.Playing -> {
                    session.completed = false
                    mainHandler.post { session.layout?.keepScreenOn = true }
                    emit(
                        mapOf(
                            "type" to "state",
                            "playerId" to playerId,
                            "playing" to true,
                            "buffering" to false,
                            "completed" to false
                        )
                    )
                    mainHandler.post { if (!session.disposed) publishSnapshot(session) }
                }
                MediaPlayer.Event.Paused -> {
                    mainHandler.post { session.layout?.keepScreenOn = false }
                    emit(
                        mapOf(
                            "type" to "state",
                            "playerId" to playerId,
                            "playing" to false,
                            "buffering" to false
                        )
                    )
                }
                MediaPlayer.Event.Stopped -> {
                    mainHandler.post { session.layout?.keepScreenOn = false }
                    emit(
                        mapOf(
                            "type" to "state",
                            "playerId" to playerId,
                            "playing" to false,
                            "buffering" to false
                        )
                    )
                }
                MediaPlayer.Event.EndReached -> {
                    session.completed = true
                    mainHandler.post {
                        if (session.disposed) return@post
                        if (session.looping && session.currentUri != null) {
                            openMedia(playerId, session.currentUri!!, true, session.decoderMode, true)
                        } else {
                            session.layout?.keepScreenOn = false
                            emit(
                                mapOf(
                                    "type" to "state",
                                    "playerId" to playerId,
                                    "playing" to false,
                                    "buffering" to false,
                                    "completed" to true
                                )
                            )
                        }
                    }
                }
                MediaPlayer.Event.EncounteredError -> {
                    mainHandler.post { session.layout?.keepScreenOn = false }
                    emit(
                        mapOf(
                            "type" to "error",
                            "playerId" to playerId,
                            "message" to "VLC encountered a playback error (${session.decoderMode})"
                        )
                    )
                }
                MediaPlayer.Event.TimeChanged -> {
                    val now = android.os.SystemClock.elapsedRealtime()
                    val t = event.timeChanged
                    if (t >= 0 && (t - session.lastEmittedPosMs >= 120 || t < session.lastEmittedPosMs || now - session.lastPositionEmitMs >= 160)) {
                        session.lastEmittedPosMs = t
                        session.lastPositionEmitMs = now
                        val dur = mp.length
                        if (dur > 0 && dur != session.lastDurationMs) {
                            session.lastDurationMs = dur
                            emit(mapOf("type" to "duration", "playerId" to playerId, "durationMs" to dur))
                        }
                        emit(mapOf("type" to "position", "playerId" to playerId, "positionMs" to t))
                    }
                }
                MediaPlayer.Event.LengthChanged -> {
                    val dur = event.lengthChanged
                    if (dur > 0) {
                        session.lastDurationMs = dur
                        emit(mapOf("type" to "duration", "playerId" to playerId, "durationMs" to dur))
                    }
                }
                MediaPlayer.Event.Vout,
                MediaPlayer.Event.ESAdded,
                MediaPlayer.Event.ESDeleted,
                MediaPlayer.Event.ESSelected -> {
                    mainHandler.post { if (!session.disposed) publishSnapshot(session) }
                }
            }
        }
    }

    private fun openMedia(
        playerId: Int,
        uriString: String,
        autoPlay: Boolean,
        decoderModeArg: String?,
        loopingArg: Boolean?
    ) {
        val session = sessions[playerId] ?: return
        if (session.disposed || uriString.isEmpty()) return

        if (decoderModeArg != null) session.decoderMode = decoderModeArg
        if (loopingArg != null) session.looping = loopingArg
        session.currentUri = uriString
        session.autoPlay = autoPlay
        session.completed = false
        session.lastDurationMs = 0L
        session.lastEmittedPosMs = -1L
        session.lastWidth = 0
        session.lastHeight = 0

        try {
            val mp = session.mediaPlayer
            mp.stop()

            val media = if (
                uriString.startsWith("http://", ignoreCase = true) ||
                uriString.startsWith("https://", ignoreCase = true) ||
                uriString.startsWith("content://", ignoreCase = true) ||
                uriString.startsWith("rtsp://", ignoreCase = true) ||
                uriString.startsWith("file://", ignoreCase = true)
            ) {
                Media(session.libVLC, Uri.parse(uriString))
            } else {
                Media(session.libVLC, uriString)
            }

            when (session.decoderMode) {
                "sw" -> {
                    media.setHWDecoderEnabled(false, false)
                    media.addOption(":avcodec-threads=6")
                }
                "hw" -> {
                    media.setHWDecoderEnabled(true, true)
                }
                else -> { // "hwPlus" (VLC MediaCodec auto with clean SW fallback)
                    media.setHWDecoderEnabled(true, false)
                }
            }
            media.addOption(":file-caching=600")
            media.addOption(":network-caching=1500")
            media.addOption(":clock-jitter=0")
            media.addOption(":clock-synchro=0")

            mp.media = media
            media.release()

            emit(
                mapOf(
                    "type" to "log",
                    "playerId" to playerId,
                    "message" to "VLC opening (${session.decoderMode}) uri: $uriString"
                )
            )

            mp.play()
            if (!autoPlay) {
                mainHandler.postDelayed({
                    if (!session.disposed && !session.autoPlay) {
                        session.mediaPlayer.pause()
                    }
                }, 120)
            } else {
                session.layout?.keepScreenOn = true
            }
        } catch (e: Throwable) {
            Log.e(TAG, "openMedia failed for player $playerId", e)
            emit(
                mapOf(
                    "type" to "error",
                    "playerId" to playerId,
                    "message" to (e.message ?: "Failed to open media in LibVLC")
                )
            )
        }
    }

    private fun publishSnapshot(session: PlayerSession) {
        if (session.disposed) return
        val mp = session.mediaPlayer
        try {
            val vTrack = mp.currentVideoTrack
            if (vTrack != null && vTrack.width > 0 && vTrack.height > 0) {
                val swapped = vTrack.orientation == IMedia.VideoTrack.Orientation.LeftTop ||
                    vTrack.orientation == IMedia.VideoTrack.Orientation.RightBottom ||
                    vTrack.orientation == IMedia.VideoTrack.Orientation.LeftBottom ||
                    vTrack.orientation == IMedia.VideoTrack.Orientation.RightTop
                val w = if (swapped) vTrack.height else vTrack.width
                val h = if (swapped) vTrack.width else vTrack.height
                if (w != session.lastWidth || h != session.lastHeight) {
                    session.lastWidth = w
                    session.lastHeight = h
                    emit(
                        mapOf(
                            "type" to "videoSize",
                            "playerId" to session.id,
                            "width" to w,
                            "height" to h,
                            "codec" to (vTrack.codec ?: "")
                        )
                    )
                }
            }

            val dur = mp.length
            if (dur > 0 && dur != session.lastDurationMs) {
                session.lastDurationMs = dur
                emit(mapOf("type" to "duration", "playerId" to session.id, "durationMs" to dur))
            }

            val audioList = (mp.audioTracks ?: emptyArray()).map {
                mapOf("id" to it.id, "name" to (it.name ?: "Audio ${it.id}"))
            }
            val spuList = (mp.spuTracks ?: emptyArray()).map {
                mapOf("id" to it.id, "name" to (it.name ?: "Subtitle ${it.id}"))
            }
            val currentAudio = mp.audioTrack
            val currentSpu = mp.spuTrack
            val currentVideo = mp.videoTrack

            if (currentAudio != session.lastAudioTrackId ||
                currentSpu != session.lastSpuTrackId ||
                currentVideo != session.lastVideoTrackId ||
                audioList.isNotEmpty() ||
                spuList.isNotEmpty()
            ) {
                session.lastAudioTrackId = currentAudio
                session.lastSpuTrackId = currentSpu
                session.lastVideoTrackId = currentVideo
                emit(
                    mapOf(
                        "type" to "tracks",
                        "playerId" to session.id,
                        "audioTrack" to currentAudio,
                        "spuTrack" to currentSpu,
                        "videoTrack" to currentVideo,
                        "audioTracks" to audioList,
                        "spuTracks" to spuList,
                        "videoCodec" to (vTrack?.codec ?: "")
                    )
                )
            }
        } catch (_: Throwable) {}
    }

    private fun disposeSession(playerId: Int) {
        val session = sessions.remove(playerId) ?: return
        session.disposed = true
        try {
            session.mediaPlayer.setEventListener(null)
        } catch (_: Throwable) {}
        try {
            session.layout?.keepScreenOn = false
        } catch (_: Throwable) {}
        try {
            session.mediaPlayer.detachViews()
        } catch (_: Throwable) {}
        try {
            session.mediaPlayer.stop()
        } catch (_: Throwable) {}
        try {
            session.mediaPlayer.release()
        } catch (_: Throwable) {}
        try {
            session.libVLC.release()
        } catch (_: Throwable) {}
    }

    fun releaseAll() {
        val ids = sessions.keys.toList()
        for (id in ids) {
            disposeSession(id)
        }
        pendingViews.clear()
        methodChannel.setMethodCallHandler(null)
        eventSink = null
    }
}
