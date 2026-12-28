package com.aerofiles.app.aerofiles

import android.content.Context
import java.io.File
import java.security.MessageDigest

/**
 * A damaged file can crash Android's own decoder, which closes the app with nothing to catch.
 * So each try is noted first and the note removed afterwards: a file that never came back
 * twice is left alone. Clearing the thumbnail cache forgets the notes.
 */
object DecodeGuard {
    fun folder(context: Context) = File(context.cacheDir, "decoding")

    /** The note to delete when done, or null if [file] has crashed the app twice. */
    fun begin(context: Context, file: File): File? {
        val name = MessageDigest.getInstance("MD5")
            .digest("${file.absolutePath}:${file.lastModified()}".toByteArray())
            .joinToString("") { "%02x".format(it) }
        val note = File(folder(context).apply { mkdirs() }, name)
        if (note.length() >= 2) return null
        runCatching { note.appendText(".") }
        return note
    }
}
