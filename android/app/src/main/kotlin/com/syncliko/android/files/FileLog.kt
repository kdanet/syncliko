package com.syncliko.android.files

import com.syncliko.android.sync.DeviceState
import com.syncliko.android.sync.DeviceStatus
import com.syncliko.network.Transfer
import com.syncliko.transport.FileTransfer
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray

/** How a file is doing. These names are saved. */
enum class FileStatus {
    WAITING,
    /** From a server: the user has to allow it. */
    ASKING,
    MOVING,
    DONE, CANCELLED, NO_SPACE, CHANGED, UNREADABLE, UNSUPPORTED, FAILED,
    /** Syncliko was closed on the way. */
    INTERRUPTED;

    val isOver: Boolean get() = this > MOVING
}

/** A file going to or coming from another device, as the user sees it. The names are from when there were only Macs, and are saved. */
@Serializable
data class FileItem(
    val id: String,
    val macId: String,
    /** The device's name at that time. */
    val mac: String,
    val name: String,
    val size: Long? = null,
    /** From the device, not to it. */
    val received: Boolean,
    val status: FileStatus,
    /** When it was queued or offered. Once it's over, when that was. */
    val at: Long,
    val bytes: Long = 0,
    /** Where a received file is (content URI). */
    val location: String? = null,
)

/** What one device's connection says about a file, whichever protocol it speaks. */
data class FileReport(val id: String, val name: String, val size: Long?, val bytes: Long, val received: Boolean, val status: FileStatus, val location: String? = null)

/** The files under way with all devices, and the last ones that are over. */
data class FileLog(
    /** Oldest first. */
    val underWay: List<FileItem> = emptyList(),
    /** Latest first, no more than [KEPT]. */
    val over: List<FileItem> = emptyList(),
    /** What each connection listed last, by the device's id. Transfers that are over stay in there for a while. */
    private val reported: Map<String, List<FileReport>> = emptyMap(),
) {
    val isEmpty: Boolean get() = underWay.isEmpty() && over.isEmpty()

    /**
     * [transfers] is everything the connection to one device has to list now.
     *
     * @param savedName the name of a received file where it is now; Android changes one that's taken.
     * @return the new log, and the files that have just ended, also those there's no room for in [over]. Oldest first.
     */
    fun updated(
        macId: String,
        mac: String,
        transfers: List<FileReport>,
        now: Long,
        savedName: (location: String) -> String? = { null },
    ): Pair<FileLog, List<FileItem>> {
        fun item(transfer: FileReport, at: Long): FileItem {
            val location = transfer.location
            return FileItem(
                transfer.id,
                macId,
                mac,
                location?.let(savedName) ?: transfer.name,
                transfer.size ?: transfer.bytes.takeIf { location != null },
                transfer.received,
                transfer.status,
                at,
                transfer.bytes,
                location,
            )
        }

        val since = underWay.associate { it.id to it.at }
        val before = reported[macId].orEmpty()
        val ended = transfers.filter { it.status.isOver && it !in before }.map { item(it, now) }
        val moving = transfers.filterNot { it.status.isOver }.map { item(it, since[it.id] ?: now) }
        // One that was interrupted or failed may be on its way again, under the same id.
        val known = (moving + ended).mapTo(HashSet()) { it.id }
        val log = FileLog(
            (underWay.filter { it.macId != macId } + moving).sortedBy { it.at },
            (ended.asReversed() + over.filter { it.id !in known }).take(KEPT),
            reported + (macId to transfers),
        )
        return log to ended
    }

    /** The user took a file that's over off the list. */
    fun without(id: String) = copy(over = over.filter { it.id != id })

    /** The device was removed. What it got or sent stays on the list. */
    fun withoutMac(macId: String) = copy(underWay = underWay.filter { it.macId != macId }, reported = reported - macId)

    /** What's worth saving, the same however far the files under way have got. */
    fun saved(): List<FileItem> = underWay.map { it.copy(status = FileStatus.WAITING, bytes = 0) } + over

    companion object {
        const val KEPT = 3

        /** After a start nothing is under way any more: the files other apps shared can't be opened again. */
        fun restored(saved: List<FileItem>) = FileLog(
            over = saved.map { if (it.status.isOver) it else it.copy(status = FileStatus.INTERRUPTED) }.sortedByDescending { it.at }.take(KEPT),
        )

        private val json = Json { ignoreUnknownKeys = true }

        fun encode(files: List<FileItem>): String = json.encodeToString(files)

        /** One by one: an entry that can't be read doesn't take the others along. */
        fun decode(raw: String): List<FileItem> = runCatching { json.parseToJsonElement(raw).jsonArray }.getOrDefault(emptyList())
            .mapNotNull { entry -> runCatching { json.decodeFromJsonElement(FileItem.serializer(), entry) }.getOrNull() }
    }
}

fun FileTransfer.report() = FileReport(
    id, name, size, bytes, direction == FileTransfer.Direction.RECEIVING, state.status, (state as? FileTransfer.State.Finished)?.location,
)

fun Transfer.report(): FileReport {
    val state = state
    val status = when (state) {
        Transfer.State.Waiting -> FileStatus.WAITING
        Transfer.State.Asking -> FileStatus.ASKING
        Transfer.State.Moving -> FileStatus.MOVING
        is Transfer.State.Done -> FileStatus.DONE
        is Transfer.State.Failed -> when (state.why) {
            Transfer.Failure.CANCELLED -> FileStatus.CANCELLED
            Transfer.Failure.NO_SPACE -> FileStatus.NO_SPACE
            Transfer.Failure.UNREADABLE -> FileStatus.UNREADABLE
            Transfer.Failure.DAMAGED, Transfer.Failure.FAILED -> FileStatus.FAILED
        }
    }
    return FileReport(id, name, size, bytes, !sending, status, (state as? Transfer.State.Done)?.location)
}

private val FileTransfer.State.status: FileStatus
    get() = when (this) {
        FileTransfer.State.Waiting -> FileStatus.WAITING
        FileTransfer.State.Moving -> FileStatus.MOVING
        is FileTransfer.State.Finished -> FileStatus.DONE
        is FileTransfer.State.Failed -> when (failure) {
            FileTransfer.Failure.CANCELLED -> FileStatus.CANCELLED
            FileTransfer.Failure.NO_SPACE -> FileStatus.NO_SPACE
            FileTransfer.Failure.CHANGED -> FileStatus.CHANGED
            FileTransfer.Failure.UNREADABLE -> FileStatus.UNREADABLE
            FileTransfer.Failure.UNSUPPORTED -> FileStatus.UNSUPPORTED
            FileTransfer.Failure.FAILED -> FileStatus.FAILED
        }
    }

/**
 * The files that keep the app busy: moving, or about to because their device is connected. The one that's moving comes first.
 * Others may wait for hours, for a device that's away or for syncing to be resumed, and nothing has to stay awake for them.
 */
fun busyFiles(files: List<FileItem>, devices: List<DeviceState>, paused: Boolean): List<FileItem> {
    val connected = devices.filter { it.status == DeviceStatus.CONNECTED }.mapTo(HashSet()) { it.id }
    return files.filter { it.status == FileStatus.MOVING || (it.status == FileStatus.WAITING && !paused && it.macId in connected) }
        .sortedByDescending { it.status == FileStatus.MOVING }
}
