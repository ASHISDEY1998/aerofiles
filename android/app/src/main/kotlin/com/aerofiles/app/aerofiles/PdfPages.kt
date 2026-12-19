package com.aerofiles.app.aerofiles

import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.os.ParcelFileDescriptor
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

/** Draws PDF pages with Android's own renderer, which needs no extra library. */
object PdfPages {
    private class Doc(val fd: ParcelFileDescriptor, val renderer: PdfRenderer)

    private val docs = mutableMapOf<Int, Doc>()
    private val nextId = AtomicInteger(1)

    // PdfRenderer allows one open page at a time: every call goes through this one thread
    private val worker = Executors.newSingleThreadExecutor()

    /** Runs [block] off the main thread and hands its result or error to [done]. */
    fun <T> run(block: () -> T, done: (Result<T>) -> Unit) {
        worker.execute { done(runCatching(block)) }
    }

    /** Opens [path]: its id, and each page's size in points. */
    fun open(path: String): Map<String, Any> {
        val fd = ParcelFileDescriptor.open(File(path), ParcelFileDescriptor.MODE_READ_ONLY)
        val renderer = try {
            PdfRenderer(fd)
        } catch (e: Exception) {
            fd.close()
            throw e
        }
        val sizes = (0 until renderer.pageCount).map { i ->
            renderer.openPage(i).use { listOf(it.width, it.height) }
        }
        val id = nextId.getAndIncrement()
        synchronized(docs) { docs[id] = Doc(fd, renderer) }
        return mapOf("id" to id, "sizes" to sizes)
    }

    /** Page [index] of [id] as a PNG [width] pixels wide, on white like paper. */
    fun render(id: Int, index: Int, width: Int): ByteArray {
        val doc = synchronized(docs) { docs[id] } ?: throw IllegalStateException("closed")
        doc.renderer.openPage(index).use { page ->
            val w = width.coerceIn(64, 4096)
            val h = (w.toLong() * page.height / page.width.coerceAtLeast(1)).toInt().coerceIn(64, 8192)
            val bitmap = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
            try {
                bitmap.eraseColor(Color.WHITE)
                page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                val out = ByteArrayOutputStream()
                bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)
                return out.toByteArray()
            } finally {
                bitmap.recycle()
            }
        }
    }

    fun close(id: Int) {
        val doc = synchronized(docs) { docs.remove(id) } ?: return
        try { doc.renderer.close() } catch (_: Exception) {}
        try { doc.fd.close() } catch (_: Exception) {}
    }
}
