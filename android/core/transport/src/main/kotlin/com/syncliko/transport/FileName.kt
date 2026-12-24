package com.syncliko.transport

private const val MAX_NAME_BYTES = 200
/** What follows the last dot is an extension only if it's short; "Dr. Strangelove, or how I learned…" has none. */
private const val MAX_EXTENSION_BYTES = 20

/**
 * Makes a file name out of what the other side sent, which may be anything (PROTOCOL.md §7). It can't lead out of the
 * folder or hide the file, and leaves room for " 2" within the 255 bytes a file system allows. The Mac has the same rule.
 */
fun safeFileName(name: String): String {
    val clean = name.filterNot { it == '/' || it == '\\' || it == ':' || it.isISOControl() }
        .trimStart { it == '.' || it.isWhitespace() }.trimEnd()
    if (clean.isEmpty()) return "file"
    if (clean.encodeToByteArray().size <= MAX_NAME_BYTES) return clean
    val dot = clean.lastIndexOf('.')
    val extension = if (dot > 0) clean.substring(dot).takeIf { it.encodeToByteArray().size <= MAX_EXTENSION_BYTES }.orEmpty() else ""
    return clean.removeSuffix(extension).cut(MAX_NAME_BYTES - extension.encodeToByteArray().size).trimEnd() + extension
}

/** The longest beginning that fits into [bytes] of UTF-8, without splitting a character. */
private fun String.cut(bytes: Int): String {
    var used = 0
    var end = 0
    while (end < length) {
        val next = end + Character.charCount(codePointAt(end))
        used += substring(end, next).encodeToByteArray().size
        if (used > bytes) break
        end = next
    }
    return substring(0, end)
}
