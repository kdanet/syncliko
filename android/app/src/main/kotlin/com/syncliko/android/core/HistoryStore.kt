package com.syncliko.android.core

import android.content.Context
import android.util.Log
import com.syncliko.protocol.Clip
import com.syncliko.protocol.ClipAssembler
import com.syncliko.protocol.ClipHeader
import com.syncliko.protocol.ClipKind
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.io.File

/**
 * A clip in Recent. Only what the list shows is kept in memory; the content stays in its file and is read when
 * someone needs it ([HistoryStore.content]). Thirty photos would otherwise be up to 600 MB of heap.
 */
@Serializable
data class HistoryItem(
    val header: ClipHeader,
    val received: Boolean,
    val at: Long,
    /** Stays when Recent is cleared or grows past its limit. */
    val pinned: Boolean = false,
    /** False for a copy made on this phone that hasn't reached any Mac. */
    val delivered: Boolean = true,
    /** The beginning of the text on one line. */
    val preview: String = "",
    /** The devices that confirmed it, by name. Clips from before 0.5 don't have these two: there was only one Mac. */
    val deliveredTo: List<String> = emptyList(),
    /** The Mac it came from, by name. */
    val from: String? = null,
) {
    val key: String get() = header.id

    /** There may be more text than [preview] has. */
    val isLong: Boolean get() = header.kind != ClipKind.IMAGE && (header.size > PREVIEW_BYTES || preview.length >= PREVIEW_CHARS - 10)

    companion object {
        private const val PREVIEW_BYTES = 2_000
        private const val PREVIEW_CHARS = 300
        private val WHITESPACE = Regex("\\s+")

        /** @param from the name of the device that sent it; null for a copy made on this phone, which nobody else has yet. */
        fun of(clip: Clip, from: String?) = HistoryItem(
            clip.header,
            received = from != null,
            at = System.currentTimeMillis(),
            delivered = from != null,
            preview = previewOf(clip.kind, clip.content),
            from = from,
        )

        /** Decodes only the beginning: a 20 MB log needs no more than that to be recognised. */
        fun previewOf(kind: ClipKind, content: ByteArray): String {
            if (kind == ClipKind.IMAGE) return ""
            // A cut in the middle of a character decodes to U+FFFD at the end; drop it.
            return content.decodeToString(0, minOf(content.size, PREVIEW_BYTES)).trimEnd('\uFFFD')
                .replace(WHITESPACE, " ").trim().take(PREVIEW_CHARS)
        }
    }
}

/**
 * Recent clips on disk: `history/index.json` and one file per clip. Everything is stored, including clips the source
 * app marked as sensitive. Not thread-safe: the controller runs every call on one thread.
 */
class HistoryStore(context: Context) {
    private val dir = File(context.filesDir, "history").apply { mkdirs() }
    private val index = File(dir, "index.json")
    private val json = Json { ignoreUnknownKeys = true }

    /** Ids come from the peer; never let one become a path. */
    private fun file(id: String): File? = if (id.matches(ClipAssembler.ID_PATTERN)) File(dir, id) else null

    fun load(): List<HistoryItem> {
        if (!index.exists()) return emptyList()
        val items = runCatching { json.decodeFromString<List<HistoryItem>>(index.readText()) }
            .onFailure { Log.w(TAG, "can't load history", it) }.getOrDefault(emptyList())
        return items.mapNotNull { item ->
            val file = file(item.header.id)?.takeIf { it.length() == item.header.size.toLong() } ?: return@mapNotNull null
            // Indexes written before 0.4 have no previews.
            if (item.preview.isNotEmpty() || item.header.kind == ClipKind.IMAGE) return@mapNotNull item
            runCatching { item.copy(preview = HistoryItem.previewOf(item.header.kind, head(file))) }.getOrDefault(item)
        }
    }

    private fun head(file: File): ByteArray = file.inputStream().use { input ->
        val buffer = ByteArray(2_000)
        var size = 0
        while (size < buffer.size) {
            val n = input.read(buffer, size, buffer.size - size)
            if (n < 0) break
            size += n
        }
        buffer.copyOf(size)
    }

    /** Stores a clip's content. It isn't part of history until an item with its header is saved. */
    fun put(clip: Clip): Boolean = runCatching {
        val file = file(clip.id) ?: return false
        if (file.length() == clip.content.size.toLong()) return true
        val tmp = File(dir, "${clip.id}.tmp")
        tmp.writeBytes(clip.content)
        tmp.renameTo(file)
    }.onFailure { Log.w(TAG, "can't store a clip", it) }.getOrDefault(false)

    /** The clip behind an item, or null if its file is gone. */
    fun clip(item: HistoryItem): Clip? = runCatching { file(item.header.id)?.readBytes()?.let { Clip(item.header, it) } }.getOrNull()

    /** For thumbnails: the file to decode from, without loading it. */
    fun contentFile(item: HistoryItem): File? = file(item.header.id)?.takeIf { it.exists() }

    /** Writes the list and deletes the contents of clips in neither [items] nor [undoable]. */
    fun save(items: List<HistoryItem>, undoable: List<HistoryItem> = emptyList()) {
        runCatching {
            val tmp = File(dir, "index.json.tmp")
            tmp.writeText(json.encodeToString(items))
            check(tmp.renameTo(index)) { "rename failed" }
            val keep = (items + undoable).mapTo(HashSet()) { it.header.id } + index.name
            dir.listFiles()?.forEach { if (it.name !in keep) it.delete() }
        }.onFailure { Log.w(TAG, "can't save history", it) }
    }

    private companion object {
        const val TAG = "SynclikoHistory"
    }
}
