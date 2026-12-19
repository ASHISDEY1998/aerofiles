package com.aerofiles.app.aerofiles

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.graphics.Matrix
import android.media.ExifInterface
import android.os.Build
import java.io.File
import java.io.FileOutputStream
import kotlin.math.max
import kotlin.math.roundToInt

/** Rotate, crop, resize, convert (HEIC to JPG) and remove the location of photos. */
object ImageTools {
    private val gpsTags = listOf(
        ExifInterface.TAG_GPS_LATITUDE, ExifInterface.TAG_GPS_LATITUDE_REF,
        ExifInterface.TAG_GPS_LONGITUDE, ExifInterface.TAG_GPS_LONGITUDE_REF,
        ExifInterface.TAG_GPS_ALTITUDE, ExifInterface.TAG_GPS_ALTITUDE_REF,
        ExifInterface.TAG_GPS_TIMESTAMP, ExifInterface.TAG_GPS_DATESTAMP,
        ExifInterface.TAG_GPS_PROCESSING_METHOD,
    )

    /** Kept on edited photos: when and with what they were taken. */
    private val keptTags = listOf(
        ExifInterface.TAG_DATETIME, ExifInterface.TAG_DATETIME_ORIGINAL, ExifInterface.TAG_DATETIME_DIGITIZED,
        ExifInterface.TAG_MAKE, ExifInterface.TAG_MODEL, ExifInterface.TAG_F_NUMBER,
        ExifInterface.TAG_EXPOSURE_TIME, ExifInterface.TAG_ISO_SPEED_RATINGS, ExifInterface.TAG_FOCAL_LENGTH,
        ExifInterface.TAG_FLASH, ExifInterface.TAG_WHITE_BALANCE,
    )

    /** The photo upright (as its EXIF orientation says), at most about [maxSide] pixels on its long side. */
    private fun decode(input: File, maxSide: Int): Bitmap {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            // Applies the orientation itself and reads HEIC
            return ImageDecoder.decodeBitmap(ImageDecoder.createSource(input)) { decoder, info, _ ->
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                val long = max(info.size.width, info.size.height)
                if (maxSide in 1 until long) {
                    var sample = 1
                    while (long / (sample * 2) >= maxSide) sample *= 2
                    decoder.setTargetSampleSize(sample)
                }
            }
        }
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(input.path, bounds)
        var sample = 1
        val long = max(bounds.outWidth, bounds.outHeight)
        if (maxSide in 1 until long) while (long / (sample * 2) >= maxSide) sample *= 2
        val bitmap = BitmapFactory.decodeFile(input.path, BitmapFactory.Options().apply { inSampleSize = sample })
            ?: throw IllegalArgumentException("This photo could not be read")
        val degrees = try {
            when (ExifInterface(input.path).getAttributeInt(ExifInterface.TAG_ORIENTATION, 1)) {
                ExifInterface.ORIENTATION_ROTATE_90 -> 90
                ExifInterface.ORIENTATION_ROTATE_180 -> 180
                ExifInterface.ORIENTATION_ROTATE_270 -> 270
                else -> 0
            }
        } catch (_: Exception) { 0 }
        return rotated(bitmap, degrees)
    }

    private fun rotated(bitmap: Bitmap, degrees: Int): Bitmap {
        if (degrees % 360 == 0) return bitmap
        val out = Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, Matrix().apply { postRotate(degrees.toFloat()) }, true)
        if (out != bitmap) bitmap.recycle()
        return out
    }

    /**
     * Writes [output] from [input]: turned by [rotate] degrees, cut to [crop] (left, top, right,
     * bottom from 0 to 1 of the turned photo), at most [maxSide] pixels (0: as it is), as [format]
     * (jpg, png, webp) with [quality]. Keeps the date and camera, and the location unless
     * [removeLocation]. Returns the width, height and size written.
     */
    fun edit(
        input: File, output: File, rotate: Int, crop: List<Double>?, maxSide: Int,
        format: String, quality: Int, removeLocation: Boolean,
    ): Map<String, Any> {
        // Read big enough for the cut-out to keep the asked size
        val cropShare = if (crop != null && crop.size == 4) max(crop[2] - crop[0], crop[3] - crop[1]).coerceIn(0.05, 1.0) else 1.0
        val readSide = if (maxSide > 0) (maxSide / cropShare).roundToInt() else 0
        var bitmap = rotated(decode(input, readSide), ((rotate % 360) + 360) % 360)
        if (crop != null && crop.size == 4) {
            val l = (crop[0].coerceIn(0.0, 1.0) * bitmap.width).roundToInt()
            val t = (crop[1].coerceIn(0.0, 1.0) * bitmap.height).roundToInt()
            val r = (crop[2].coerceIn(0.0, 1.0) * bitmap.width).roundToInt()
            val b = (crop[3].coerceIn(0.0, 1.0) * bitmap.height).roundToInt()
            if (r - l >= 1 && b - t >= 1 && (r - l < bitmap.width || b - t < bitmap.height)) {
                val cut = Bitmap.createBitmap(bitmap, l, t, r - l, b - t)
                if (cut != bitmap) bitmap.recycle()
                bitmap = cut
            }
        }
        val long = max(bitmap.width, bitmap.height)
        if (maxSide in 1 until long) {
            val s = maxSide.toDouble() / long
            val scaled = Bitmap.createScaledBitmap(bitmap, (bitmap.width * s).roundToInt().coerceAtLeast(1), (bitmap.height * s).roundToInt().coerceAtLeast(1), true)
            if (scaled != bitmap) bitmap.recycle()
            bitmap = scaled
        }
        val compress = when (format) {
            "png" -> Bitmap.CompressFormat.PNG
            "webp" -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) Bitmap.CompressFormat.WEBP_LOSSY else @Suppress("DEPRECATION") Bitmap.CompressFormat.WEBP
            else -> Bitmap.CompressFormat.JPEG
        }
        output.parentFile?.mkdirs()
        val temp = File(output.path + ".part")
        FileOutputStream(temp).use { bitmap.compress(compress, quality.coerceIn(10, 100), it) }
        val width = bitmap.width
        val height = bitmap.height
        bitmap.recycle()
        if (compress == Bitmap.CompressFormat.JPEG) copyExif(input, temp, removeLocation)
        if (!temp.renameTo(output)) {
            temp.copyTo(output, overwrite = true)
            temp.delete()
        }
        return mapOf("width" to width, "height" to height, "size" to output.length())
    }

    private fun copyExif(from: File, to: File, removeLocation: Boolean) {
        try {
            val src = ExifInterface(from.path)
            val dst = ExifInterface(to.path)
            for (tag in keptTags + if (removeLocation) emptyList() else gpsTags) {
                src.getAttribute(tag)?.let { dst.setAttribute(tag, it) }
            }
            dst.setAttribute(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL.toString())
            dst.saveAttributes()
        } catch (_: Exception) {}
    }

    /**
     * A copy of [input] without its location. JPEG keeps every pixel as it is; other kinds
     * (HEIC) are written again as JPEG. Returns the path written.
     */
    fun withoutLocation(input: File, outputDir: File): String {
        val name = input.nameWithoutExtension
        val ext = input.extension.lowercase()
        outputDir.mkdirs()
        if (ext == "jpg" || ext == "jpeg") {
            val out = File(outputDir, "$name.$ext")
            input.copyTo(out, overwrite = true)
            try {
                val exif = ExifInterface(out.path)
                for (tag in gpsTags) exif.setAttribute(tag, null)
                exif.saveAttributes()
                return out.path
            } catch (_: Exception) {
                out.delete() // Fall through: write it again
            }
        }
        val out = File(outputDir, "$name.jpg")
        edit(input, out, 0, null, 0, "jpg", 95, removeLocation = true)
        return out.path
    }
}
