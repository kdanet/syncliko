package com.syncliko.android.core

import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.util.Log
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer

/** Every device can show these. */
fun isPlainImage(mime: String): Boolean = mime == "image/png" || mime == "image/jpeg"

/**
 * An image as PNG or JPEG, with its type: Linux and Windows usually can't open what phones and browsers prefer (HEIC, WebP, AVIF).
 * Null if Android can't read it either. Takes a moment.
 */
fun plainImage(content: ByteArray): Pair<String, ByteArray>? = try {
    // It also turns the picture the way it was taken.
    val bitmap = ImageDecoder.decodeBitmap(ImageDecoder.createSource(ByteBuffer.wrap(content))) { decoder, info, _ ->
        decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
        decoder.setTargetSampleSize(sampleSize(info.size.width, info.size.height))
    }
    val out = ByteArrayOutputStream()
    val isTransparent = bitmap.hasAlpha()
    check(bitmap.compress(if (isTransparent) Bitmap.CompressFormat.PNG else Bitmap.CompressFormat.JPEG, 92, out)) { "not compressed" }
    bitmap.recycle()
    (if (isTransparent) "image/png" else "image/jpeg") to out.toByteArray()
} catch (e: Exception) {
    Log.w("SynclikoClipboard", "can't convert an image: $e")
    null
} catch (_: OutOfMemoryError) {
    null
}

/** Whole, a photo of 200 megapixels would take 800 MB. */
internal fun sampleSize(width: Int, height: Int): Int = generateSequence(1) { it * 2 }.first { width.toLong() / it * (height / it) <= MAX_PIXELS }

private const val MAX_PIXELS = 50_000_000L
