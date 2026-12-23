package com.syncliko.protocol

import java.io.ByteArrayOutputStream
import java.security.MessageDigest
import java.util.UUID

/** A complete clipboard item (header + full content). */
class Clip(val header: ClipHeader, val content: ByteArray) {
    val id: String get() = header.id
    val kind: ClipKind get() = header.kind
    val text: String? get() = if (kind == ClipKind.IMAGE) null else content.decodeToString()

    /** Splits the clip into a `clip` message followed by `clipChunk` messages (PROTOCOL.md §4). */
    fun messages(chunkSize: Int = SynclikoProtocol.CHUNK_SIZE): List<Message> {
        return List(messageCount(chunkSize)) { message(it, chunkSize) }
    }

    fun messageCount(chunkSize: Int = SynclikoProtocol.CHUNK_SIZE): Int = maxOf(1, (content.size + chunkSize - 1) / chunkSize)

    /** The [index]-th of [messages], for senders that don't want them all in memory at once. */
    fun message(index: Int, chunkSize: Int = SynclikoProtocol.CHUNK_SIZE): Message {
        val offset = index * chunkSize
        val slice = content.copyOfRange(offset, minOf(offset + chunkSize, content.size))
        return if (index == 0) Message.ClipMsg(header, slice) else Message.ClipChunkMsg(ClipChunk(header.id, offset), slice)
    }

    override fun equals(other: Any?) = other is Clip && header == other.header && content.contentEquals(other.content)
    override fun hashCode() = header.hashCode() * 31 + content.contentHashCode()
    override fun toString() = "Clip(${header.kind}, ${content.size} B, ${header.id})"

    companion object {
        fun make(
            kind: ClipKind,
            mime: String,
            content: ByteArray,
            origin: String,
            sensitive: Boolean = false,
            id: String = UUID.randomUUID().toString().uppercase(),
            createdAt: Long = System.currentTimeMillis(),
        ) = Clip(
            ClipHeader(
                createdAt = createdAt,
                id = id,
                kind = kind,
                mime = mime,
                origin = origin,
                sensitive = sensitive,
                sha256 = content.sha256Hex(),
                size = content.size,
            ),
            content,
        )

        fun text(text: String, origin: String, sensitive: Boolean = false): Clip {
            val isUrl = text.isSingleWebUrl()
            return make(
                kind = if (isUrl) ClipKind.URL else ClipKind.TEXT,
                mime = if (isUrl) "text/uri-list" else "text/plain;charset=utf-8",
                content = text.encodeToByteArray(),
                origin = origin,
                sensitive = sensitive,
            )
        }
    }
}

class ClipAssemblyException(message: String) : Exception(message)

/**
 * Reassembles chunked clips from incoming messages, one at a time: a sender that starts a new clip has given up on the
 * one it was sending. Not thread-safe.
 */
class ClipAssembler {
    companion object {
        /** Clip ids end up in file names on the receiving side: keep them boring. */
        val ID_PATTERN = Regex("^[A-Za-z0-9-]{1,64}$")
    }

    private class Partial(val header: ClipHeader, val data: ByteArrayOutputStream)

    private var partial: Partial? = null

    fun begin(header: ClipHeader, firstChunk: ByteArray): Clip? {
        partial = null
        if (header.size !in 0..SynclikoProtocol.MAX_CLIP_SIZE) throw ClipAssemblyException("bad size: ${header.size}")
        if (!header.id.matches(ID_PATTERN)) throw ClipAssemblyException("bad id")
        if (firstChunk.size > minOf(header.size, SynclikoProtocol.CHUNK_SIZE)) throw ClipAssemblyException("chunk larger than clip")
        // Don't trust the claimed size for allocation; grow as data actually arrives.
        val started = Partial(header, ByteArrayOutputStream(minOf(header.size, SynclikoProtocol.CHUNK_SIZE)))
        started.data.write(firstChunk, 0, firstChunk.size)
        return finishIfComplete(started)
    }

    fun append(chunk: ClipChunk, data: ByteArray): Clip? {
        val current = partial
        if (current == null || current.header.id != chunk.id || current.data.size() != chunk.offset ||
            data.size > SynclikoProtocol.CHUNK_SIZE || current.data.size() + data.size > current.header.size
        ) {
            if (current?.header?.id == chunk.id) partial = null
            throw ClipAssemblyException("unexpected chunk ${chunk.id}@${chunk.offset}")
        }
        current.data.write(data, 0, data.size)
        return finishIfComplete(current)
    }

    private fun finishIfComplete(current: Partial): Clip? {
        if (current.data.size() < current.header.size) {
            partial = current
            return null
        }
        partial = null
        val bytes = current.data.toByteArray()
        if (bytes.size != current.header.size || bytes.sha256Hex() != current.header.sha256) {
            throw ClipAssemblyException("hash mismatch ${current.header.id}")
        }
        return Clip(current.header, bytes)
    }
}

fun ByteArray.sha256(): ByteArray = MessageDigest.getInstance("SHA-256").digest(this)
fun ByteArray.sha256Hex(): String = sha256().toHex()
fun ByteArray.toHex(): String = joinToString("") { "%02x".format(it) }
fun String.hexToBytes(): ByteArray = chunked(2).map { it.toInt(16).toByte() }.toByteArray()

private const val MAX_URL_LENGTH = 8_192

/**
 * True when the trimmed string is exactly one http(s) URL. Checked by hand, the same way as on the Mac: java.net.URI
 * rejects links that work everywhere else (Cyrillic domains, "|" or "{" in the query, "_" in the host).
 */
fun String.isSingleWebUrl(): Boolean {
    if (length > MAX_URL_LENGTH) return false
    val trimmed = trim()
    val rest = listOf("https://", "http://").firstOrNull { trimmed.startsWith(it, ignoreCase = true) }?.let { trimmed.substring(it.length) }
    if (rest == null || rest.any { it.isWhitespace() }) return false
    val host = rest.takeWhile { it != '/' && it != '?' && it != '#' }.substringAfterLast('@').substringBefore(':')
    return host.isNotEmpty()
}
