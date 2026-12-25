package com.syncliko.android.core

import com.syncliko.protocol.ClipHeader

// How the list of recent clips changes, newest first. The contents and the file are HistoryStore's business.

private const val HISTORY_LIMIT = 30
private const val HISTORY_MAX_BYTES = 200L * 1_048_576

/** [item] goes to the top and takes the place of an older entry with the same content. */
fun List<HistoryItem>.adding(item: HistoryItem): List<HistoryItem> {
    val (same, others) = partition { it.header.sha256 == item.header.sha256 }
    return (listOf(item.copy(pinned = same.any { it.pinned })) + others).trimmed()
}

/**
 * [mac] confirmed the clip [id]. [header] belongs to that clip, unless a newer one has already taken its place.
 *
 * An entry that isn't there any more was removed by the user, and an acknowledgement doesn't bring it back.
 */
fun List<HistoryItem>.confirmed(id: String, header: ClipHeader?, mac: String, now: Long): List<HistoryItem> {
    fun HistoryItem.reached() = copy(delivered = true, deliveredTo = (deliveredTo + mac).distinct())
    if (any { it.key == id }) return map { if (it.key == id) it.reached() else it }
    if (header == null) return this
    val old = firstOrNull { it.header.sha256 == header.sha256 } ?: return this
    // The very same copy, read from the clipboard once more for a device that was away the first time.
    if (!old.received && old.header.createdAt == header.createdAt) return map { if (it.key == old.key) it.reached() else it }
    // Copied again. The entry of the last time stayed as it was until now, because that one had arrived.
    val renewed = old.copy(header = header, received = false, from = null, at = now, delivered = true, deliveredTo = listOf(mac))
    return listOf(renewed) + filter { it.key != old.key }
}

/** Drops the oldest clips past the limits; pinned ones stay. */
private fun List<HistoryItem>.trimmed(): List<HistoryItem> {
    var count = 0
    var bytes = 0L
    return filter { item ->
        if (item.pinned) return@filter true
        count++
        bytes += item.header.size
        count <= HISTORY_LIMIT && (count == 1 || bytes <= HISTORY_MAX_BYTES)
    }
}
