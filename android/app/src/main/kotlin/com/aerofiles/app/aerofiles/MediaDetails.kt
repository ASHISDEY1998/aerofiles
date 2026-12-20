package com.aerofiles.app.aerofiles

import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever

/** Reads length, resolution, formats and bitrate of a media file. Leaves out what it cannot read. */
object MediaDetails {
    fun read(path: String): Map<String, Any> {
        val details = HashMap<String, Any>()
        // Files on a server come as the app's own local streaming address
        val isStream = path.startsWith("http://") || path.startsWith("https://")

        val retriever = MediaMetadataRetriever()
        try {
            if (isStream) retriever.setDataSource(path, HashMap<String, String>()) else retriever.setDataSource(path)
            fun number(key: Int) = retriever.extractMetadata(key)?.toLongOrNull()
            number(MediaMetadataRetriever.METADATA_KEY_DURATION)?.let { details["durationMs"] = it }
            number(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.let { details["width"] = it }
            number(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.let { details["height"] = it }
            number(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.let { details["rotation"] = it }
            number(MediaMetadataRetriever.METADATA_KEY_BITRATE)?.let { details["bitrate"] = it }
        } catch (_: Throwable) {
        } finally {
            try {
                retriever.release()
            } catch (_: Throwable) {}
        }

        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(path)
            for (i in 0 until extractor.trackCount) {
                val format = extractor.getTrackFormat(i)
                val mime = format.getString(MediaFormat.KEY_MIME) ?: continue
                if (mime.startsWith("video/") && "videoMime" !in details) {
                    details["videoMime"] = mime
                    format.number(MediaFormat.KEY_FRAME_RATE)?.let { details["frameRate"] = it.toDouble() }
                } else if (mime.startsWith("audio/") && "audioMime" !in details) {
                    details["audioMime"] = mime
                    format.number(MediaFormat.KEY_CHANNEL_COUNT)?.let { details["channels"] = it.toInt() }
                    format.number(MediaFormat.KEY_SAMPLE_RATE)?.let { details["sampleRate"] = it.toInt() }
                }
            }
        } catch (_: Throwable) {
        } finally {
            extractor.release()
        }
        return details
    }

    /** Some files store these as whole numbers and others as decimals. */
    private fun MediaFormat.number(key: String): Number? {
        if (!containsKey(key)) return null
        return try {
            getInteger(key)
        } catch (_: ClassCastException) {
            try {
                getFloat(key)
            } catch (_: ClassCastException) {
                null
            }
        }
    }
}
