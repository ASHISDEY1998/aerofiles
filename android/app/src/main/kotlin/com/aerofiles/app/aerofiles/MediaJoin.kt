package com.aerofiles.app.aerofiles

import android.content.Context
import android.net.ConnectivityManager
import android.net.Uri
import android.os.Handler
import android.os.Looper
import androidx.media3.common.MediaItem
import androidx.media3.transformer.Composition
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.InAppMuxer
import androidx.media3.transformer.Transformer
import java.io.File

/** For downloaded streams: makes an MP4 of one file, or of a picture file and a sound file. */
object MediaJoin {
    /** True when data may cost money (mobile data or a hotspot). */
    fun isMetered(context: Context): Boolean =
        (context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager).isActiveNetworkMetered

    fun toMp4(context: Context, inputs: List<String>, output: String, done: (Boolean) -> Unit) {
        Handler(Looper.getMainLooper()).post {
            try {
                File(output).delete()
                val items = inputs.map { EditedMediaItem.Builder(MediaItem.fromUri(Uri.fromFile(File(it)))).build() }
                val transformer = Transformer.Builder(context)
                    // Media3's own MP4 writer. The phone's native one (MPEG4Writer) closed the
                    // whole app on some downloaded streams
                    .setMuxerFactory(InAppMuxer.Factory.Builder().build())
                    .setLooper(Looper.getMainLooper())
                    .addListener(object : Transformer.Listener {
                        override fun onCompleted(composition: Composition, exportResult: ExportResult) = done(true)

                        override fun onError(
                            composition: Composition,
                            exportResult: ExportResult,
                            exportException: ExportException
                        ) {
                            NativeDiagnostics.log("WARN", "DOWNLOAD", "Could not make an MP4: $exportException")
                            File(output).delete()
                            done(false)
                        }
                    })
                    .build()
                if (items.size == 1) {
                    transformer.start(items[0], output)
                } else {
                    // One row for the picture, one for the sound; the picture is copied as it is
                    val composition = Composition.Builder(items.map { EditedMediaItemSequence(listOf(it)) })
                        .setTransmuxVideo(true)
                        .build()
                    transformer.start(composition, output)
                }
            } catch (e: Throwable) {
                NativeDiagnostics.log("WARN", "DOWNLOAD", "Could not make an MP4: $e")
                done(false)
            }
        }
    }
}
