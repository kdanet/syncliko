package com.syncliko.android.files

import com.syncliko.protocol.SynclikoProtocol
import com.syncliko.transport.safeFileName
import java.time.LocalDateTime
import java.time.format.DateTimeFormatter

// What becomes of things other apps share, and what the files are called. No Android in here.

enum class SharedAs {
    TEXT,
    /** A text and a stream, and it takes a look at the stream to tell which of them the user means. See [isPreview]. */
    TEXT_OR_FILE,
    STREAMS,
    NOTHING,
}

/** @param isSingle shared with ACTION_SEND, not ACTION_SEND_MULTIPLE. */
fun sharedAs(isSingle: Boolean, type: String?, hasText: Boolean, streams: Int): SharedAs = when {
    streams == 0 -> if (hasText) SharedAs.TEXT else SharedAs.NOTHING
    isSingle && hasText && type?.startsWith("text/") == true -> SharedAs.TEXT_OR_FILE
    else -> SharedAs.STREAMS
}

/** Whether a stream is only a picture for the text next to it, as with a link. Else the text is a note about the file. */
fun isPreview(type: String?, name: String?): Boolean = when (type) {
    null -> true
    // That's also what Android calls a "debug.log". It would know the extension of a picture.
    UNKNOWN_TYPE -> name == null || !EXTENSION.containsMatchIn(name)
    else -> type.startsWith("image/")
}

/**
 * The type of a shared stream if it's an image, else null.
 *
 * @param hint what the app declared when sharing, for providers that don't know better. May be "image" with a wildcard.
 */
fun imageType(declared: String?, hint: String?): String? = declared?.takeIf { it.startsWith("image/") }
    ?: hint?.takeIf { it.startsWith("image/") && (declared == null || declared == UNKNOWN_TYPE) }

/** One image goes to the clipboard like a copied one, unless it's known to be too big for that. Everything else is a file. */
fun isClipImage(type: String?, hint: String?, size: Long?): Boolean =
    imageType(type, hint) != null && (size == null || size <= SynclikoProtocol.MAX_CLIP_SIZE)

const val UNKNOWN_TYPE = "application/octet-stream"
private val EXTENSION = Regex("""\.[A-Za-z0-9]{1,10}$""")

/**
 * The name for a shared file. Some apps give none, or one without the extension, and a Mac doesn't know what to do with that.
 *
 * @param lastSegment the end of its URI, better than nothing.
 */
fun sharedFileName(displayName: String?, lastSegment: String?, type: String?, extensionOf: (type: String) -> String?): String {
    val name = safeFileName(displayName?.ifBlank { null } ?: lastSegment?.substringAfterLast('/').orEmpty())
    if (EXTENSION.containsMatchIn(name)) return name
    val extension = type?.takeIf { it != UNKNOWN_TYPE }?.let(extensionOf) ?: return name
    return "$name.$extension"
}

/** The type of a received file as this phone sees it. What the other device calls it doesn't count: it would decide which app opens it. */
fun typeByName(name: String, typeOf: (extension: String) -> String?): String =
    typeOf(name.substringAfterLast('.', "").lowercase()) ?: UNKNOWN_TYPE

/** "report 2026-12-24 15.30.12.pdf", for when all the names Android would try are taken. */
fun timestampedName(name: String, now: LocalDateTime): String {
    val extension = EXTENSION.find(name)?.value.orEmpty()
    return name.removeSuffix(extension) + " " + now.format(DateTimeFormatter.ofPattern("yyyy-MM-dd HH.mm.ss")) + extension
}
