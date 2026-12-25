package com.syncliko.android.core

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.net.Uri
import android.os.PersistableBundle
import android.util.Log
import androidx.core.content.FileProvider
import com.syncliko.android.files.imageType
import com.syncliko.android.files.isClipImage
import com.syncliko.android.files.nameAndSize
import com.syncliko.protocol.Clip
import com.syncliko.protocol.ClipKind
import com.syncliko.protocol.SynclikoProtocol
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream

/** What reading the clipboard, or something shared to Syncliko, came to. */
sealed interface ClipContent {
    data class Ready(val clip: Clip) : ClipContent
    /** Syncliko put it there: it came from another device or from Recent. */
    data object Ours : ClipContent
    data object TooLarge : ClipContent
    /** Something that isn't text or an image, or that couldn't be read. */
    data object Unsupported : ClipContent
    data object Empty : ClipContent
}

/**
 * Reads and writes the system clipboard.
 *
 * Writing works from the background. Reading works only while one of our windows has focus
 * (Android 10+), so callers read from an activity: [com.syncliko.android.capture.SendActivity] or
 * the main screen.
 */
class ClipboardBridge(private val context: Context, private val deviceId: String) {
    private val clipboard = context.getSystemService(ClipboardManager::class.java)
    private val clipsDir = File(context.cacheDir, "clips")

    companion object {
        private const val TAG = "SynclikoClipboard"
        const val ORIGIN_EXTRA = "com.syncliko.origin"
        private const val LABEL = "Syncliko"

        /** The value of ClipDescription.EXTRA_IS_SENSITIVE, which has a name only since Android 13. */
        private const val SENSITIVE_EXTRA = "android.content.extra.IS_SENSITIVE"

        /** setPrimaryClip goes through Binder, which takes about 1 MB, and text travels there as UTF-16. */
        private const val MAX_INLINE_TEXT = 200_000
    }

    /** Puts a clip on the clipboard, tagged as ours. Returns false if Android didn't take it. */
    fun write(clip: Clip): Boolean = runCatching {
        val text = clip.text
        val data = when {
            clip.kind == ClipKind.IMAGE -> ClipData.newUri(context.contentResolver, LABEL, saveFile(clip, imageExtension(clip.header.mime)))
            // Too long to hand over directly: apps that paste it read the file behind the link instead.
            text.orEmpty().length > MAX_INLINE_TEXT -> ClipData.newUri(context.contentResolver, LABEL, saveFile(clip, "txt"))
            else -> ClipData.newPlainText(LABEL, text.orEmpty())
        }
        data.description.extras = PersistableBundle().apply {
            putString(ORIGIN_EXTRA, clip.header.origin)
            if (clip.header.sensitive) putBoolean(SENSITIVE_EXTRA, true)
        }
        clipboard.setPrimaryClip(data)
    }.onFailure { Log.w(TAG, "clipboard write failed", it) }.isSuccess

    /**
     * Grabs the raw ClipData — the only part that needs input focus. Cheap; safe on the main thread.
     * Converting it ([read]) may read image streams and belongs on a background thread.
     */
    fun snapshot(): ClipData? = runCatching { clipboard.primaryClip }.getOrNull()

    fun isOurs(description: ClipDescription): Boolean = description.extras?.containsKey(ORIGIN_EXTRA) == true

    /** @param includeOurs also take what Syncliko itself put there (the user explicitly asks to send it). */
    fun read(data: ClipData, includeOurs: Boolean = false): ClipContent {
        val description = data.description
        if (!includeOurs && isOurs(description)) return ClipContent.Ours
        val sensitive = description.extras?.getBoolean(SENSITIVE_EXTRA) == true
        val copiedAt = description.timestamp.takeIf { it > 0 } ?: System.currentTimeMillis()
        val items = List(data.itemCount, data::getItemAt)

        // An image wins: apps put its link or name next to it as text.
        var problem: ClipContent? = null
        for (uri in items.mapNotNull { it.uri }) {
            when (val image = readImage(uri, sensitive, copiedAt)) {
                is ClipContent.Ready -> return image
                ClipContent.TooLarge -> problem = image
                else -> if (problem == null) problem = image
            }
        }
        // Not coerceToText: it reads files of any size into memory and turns errors and intents into "text".
        val text = items.mapNotNull { it.text?.toString()?.ifEmpty { null } }.joinToString("\n")
        if (text.isNotEmpty()) return textClip(text, sensitive, copiedAt)
        for (uri in items.mapNotNull { it.uri }) {
            if (uri.scheme == "http" || uri.scheme == "https") return textClip(uri.toString(), sensitive, copiedAt)
            val file = readTextFile(uri, sensitive, copiedAt)
            if (file is ClipContent.Ready || file is ClipContent.TooLarge) return file
        }
        return problem ?: ClipContent.Empty
    }

    fun textClip(text: String, sensitive: Boolean = false, copiedAt: Long = System.currentTimeMillis()): ClipContent {
        if (text.isEmpty()) return ClipContent.Empty
        val clip = Clip.text(text, deviceId, sensitive)
        if (clip.content.size > SynclikoProtocol.MAX_CLIP_SIZE) return ClipContent.TooLarge
        return ClipContent.Ready(Clip(clip.header.copy(createdAt = copiedAt), clip.content))
    }

    /** @param typeHint the type an app declared when sharing, for providers that don't know better. */
    fun readImage(uri: Uri, sensitive: Boolean = false, copiedAt: Long = System.currentTimeMillis(), typeHint: String? = null): ClipContent {
        val mime = imageType(mimeOf(uri), typeHint) ?: return ClipContent.Unsupported
        return readBytes(uri) { bytes ->
            // "image/*" is a wish, not a type; the bytes know better.
            val type = if (mime.endsWith("*")) sniffImage(bytes) ?: return@readBytes ClipContent.Unsupported else mime
            val clip = Clip.make(ClipKind.IMAGE, type, bytes, deviceId, sensitive, createdAt = copiedAt)
            ClipContent.Ready(clip)
        }
    }

    /** For something shared to Syncliko: [ClipContent.Ready] only if it's an image that fits, and not one that should go as a file. */
    fun readSharedImage(uri: Uri, typeHint: String?): ClipContent {
        if (!isClipImage(mimeOf(uri), typeHint, context.contentResolver.nameAndSize(uri).second)) return ClipContent.Unsupported
        return readImage(uri, typeHint = typeHint)
    }

    fun readTextFile(uri: Uri, sensitive: Boolean = false, copiedAt: Long = System.currentTimeMillis()): ClipContent {
        if (mimeOf(uri)?.startsWith("text/") != true) return ClipContent.Unsupported
        return readBytes(uri) { textClip(it.decodeToString(), sensitive, copiedAt) }
    }

    /** Asks the app it's from, so not on the main thread. */
    fun mimeOf(uri: Uri): String? = runCatching { context.contentResolver.getType(uri) }.getOrNull()

    private fun readBytes(uri: Uri, convert: (ByteArray) -> ClipContent): ClipContent = runCatching {
        val bytes = context.contentResolver.openInputStream(uri)?.use(::readLimited) ?: return ClipContent.Unsupported
        if (bytes.size > SynclikoProtocol.MAX_CLIP_SIZE) ClipContent.TooLarge else convert(bytes)
    }.onFailure { Log.w(TAG, "can't read shared content: ${it.javaClass.simpleName}") }.getOrDefault(ClipContent.Unsupported)

    /** Reads up to one byte more than a clip may have. (InputStream.readNBytes does this, but only since Android 13.) */
    private fun readLimited(input: InputStream): ByteArray {
        val out = ByteArrayOutputStream()
        val buffer = ByteArray(64 * 1024)
        while (out.size() <= SynclikoProtocol.MAX_CLIP_SIZE) {
            val n = input.read(buffer, 0, minOf(buffer.size, SynclikoProtocol.MAX_CLIP_SIZE + 1 - out.size()))
            if (n <= 0) break
            out.write(buffer, 0, n)
        }
        return out.toByteArray()
    }

    private fun sniffImage(bytes: ByteArray): String? = when {
        bytes.size < 12 -> null
        bytes[0] == 0x89.toByte() && bytes[1] == 'P'.code.toByte() -> "image/png"
        bytes[0] == 0xFF.toByte() && bytes[1] == 0xD8.toByte() -> "image/jpeg"
        bytes.decodeToString(0, 3) == "GIF" -> "image/gif"
        bytes.decodeToString(8, 12) == "WEBP" -> "image/webp"
        bytes.decodeToString(4, 8) == "ftyp" -> "image/heic"
        else -> null
    }

    private fun imageExtension(mime: String) = when (mime) {
        "image/jpeg" -> "jpg"
        "image/heic" -> "heic"
        "image/gif" -> "gif"
        "image/webp" -> "webp"
        else -> "png"
    }

    private fun saveFile(clip: Clip, extension: String): Uri {
        clipsDir.mkdirs()
        val file = File(clipsDir, "clip-${clip.id.take(8)}.$extension")
        file.writeBytes(clip.content)
        // Keep the most recent few: apps may still be pasting the previous one.
        clipsDir.listFiles()?.filter { it != file }?.sortedByDescending { it.lastModified() }?.drop(3)?.forEach { it.delete() }
        return FileProvider.getUriForFile(context, "${context.packageName}.clips", file)
    }
}
