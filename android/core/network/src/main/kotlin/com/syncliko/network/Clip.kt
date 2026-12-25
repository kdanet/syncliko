package com.syncliko.network

import kotlinx.serialization.Serializable

/** What a clip says about itself (§7). Keys in alphabetical order, like all headers. */
@Serializable
data class ClipHeader(
    /** ms since copying, set when the frame is written. */
    val age: Long = 0,
    val createdAt: Long,
    val id: String,
    /** `text`, `url` or `image`. */
    val kind: String,
    val mime: String,
    val net: String = "",
    /** The keys it is addressed to; null for everybody. */
    val only: List<String>? = null,
    val origin: String = "",
    val sensitive: Boolean,
    val sha256: String,
    val size: Long,
    val stamp: Long = 0,
    /** Who has it, gets it directly or shouldn't get it: first characters of their keys. */
    val to: List<String> = emptyList(),
) : Header

class Clip(val header: ClipHeader, val content: ByteArray) {
    val id get() = header.id
    val text: String? get() = if (header.kind == "image") null else content.decodeToString()

    override fun toString() = "Clip(${header.kind}, ${content.size} B, ${header.id})"

    companion object {
        /** Text or a link, as it travels: with LF line ends. */
        fun text(text: String, sensitive: Boolean = false): Clip {
            val isLink = isLink(text)
            return make(if (isLink) "url" else "text", if (isLink) "text/uri-list" else "text/plain;charset=utf-8", wireText(text).encodeToByteArray(), sensitive)
        }

        fun image(mime: String, content: ByteArray, sensitive: Boolean = false) = make("image", mime, content, sensitive)

        private fun make(kind: String, mime: String, content: ByteArray, sensitive: Boolean) = Clip(
            ClipHeader(
                createdAt = System.currentTimeMillis(), id = b64(randomBytes(16)), kind = kind, mime = mime, sensitive = sensitive,
                sha256 = hex(sha256(content)), size = content.size.toLong(),
            ),
            content,
        )
    }
}

internal fun wireText(text: String): String = if ('\r' in text) text.replace("\r\n", "\n").replace('\r', '\n') else text

/** For recognising our own clip when another clipboard bridge brings it back slightly changed. */
fun Clip.echoHash(): Id = Id(sha256(text?.let { wireText(it).trimEnd('\n').encodeToByteArray() } ?: content))

/** True if the trimmed text is a single web link; the same rule on every platform. */
fun isLink(text: String): Boolean {
    if (text.length > 8_192 || text.encodeToByteArray().size > 32_768) return false
    val trimmed = text.trim()
    // Not startsWith(ignoreCase): to Java "httpſ" is the same as "https".
    val start = trimmed.take(8).lowercase()
    val rest = when { start.startsWith("https://") -> trimmed.drop(8); start.startsWith("http://") -> trimmed.drop(7); else -> return false }
    if (rest.any { it.isWhitespace() }) return false
    return rest.takeWhile { it !in "/?#" }.substringAfterLast('@').substringBefore(':').isNotEmpty()
}

/** Greater values are a protocol error: beyond 2^53 JSON parsers disagree. */
internal const val MAX_STAMP = 1L shl 52

/** The newest copy a device knows, as its `hello` says. */
@Serializable
data class Current(val age: Long, val id: String, val origin: String, val stamp: Long)

/** Which copy is the current one. `running` is a clock in ms that doesn't stop while the device sleeps. */
internal class Order(highest: Long = 0) {
    /** The highest stamp seen. */
    var highest = highest
        private set
    private class Copy(val stamp: Long, val origin: String, val id: String, val at: Long) {
        fun isBelow(stamp: Long, origin: String) = compareValuesBy(this, Copy(stamp, origin, "", 0), Copy::stamp, Copy::origin) < 0
        fun raised(stamp: Long) = Copy(stamp, origin, id, at)
    }
    private var current: Copy? = null

    /**
     * A copy made here: its stamp is above every stamp seen before. If somebody has used up all stamps, it's the last one again:
     * the others hang up on anything above.
     */
    fun copied(id: String, origin: String, wall: Long, running: Long): Long {
        highest = minOf(MAX_STAMP, maxOf(wall, highest + 1))
        current = Copy(highest, origin, id, running)
        return highest
    }

    /** Learnt from a header or a hello. False: out of range, a protocol error. */
    fun learn(stamp: Long): Boolean {
        if (stamp !in 0..MAX_STAMP) return false
        highest = maxOf(highest, stamp)
        return true
    }

    /** Whether a received clip goes on the clipboard; otherwise only to Recent. */
    fun received(stamp: Long, origin: String, id: String, age: Long, running: Long): Boolean {
        learn(stamp)
        if (current?.let { it.id == id || !it.isBelow(stamp, origin) } == true) return false
        current = Copy(stamp, origin, id, running - age)
        return true
    }

    fun current(running: Long): Current? = current?.let { Current(maxOf(0, running - it.at), it.id, it.origin, it.stamp) }

    /** The same clip came with a greater stamp: its holder raised it. */
    fun raised(id: String, stamp: Long) {
        val c = current ?: return
        if (c.id == id && c.stamp < stamp && learn(stamp)) current = c.raised(stamp)
    }

    /**
     * On a new connection: if our copy is the younger one but has the lower stamp, a clock is wrong and ours moves up.
     * Returns the new stamp then. The other side does the same with the roles swapped.
     */
    fun settle(theirs: Current?, running: Long): Long? {
        val c = current ?: return null
        if (theirs == null || theirs.id == c.id || maxOf(0, running - c.at) + 1000 >= theirs.age || !c.isBelow(theirs.stamp, theirs.origin)) return null
        highest = minOf(MAX_STAMP, highest + 1)
        current = c.raised(highest)
        return highest
    }
}
