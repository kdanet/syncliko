package com.syncliko.android.files

import android.content.Context
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import com.syncliko.android.sync.DeviceState
import com.syncliko.network.Transfer
import com.syncliko.transport.FileSinks
import com.syncliko.transport.FileSource
import com.syncliko.transport.FileTransfers
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import java.io.File
import java.util.concurrent.ConcurrentHashMap

/**
 * The files of all devices together: the list the user sees, the notifications, and staying awake while something moves. Moving
 * them is up to each old Mac's [FileTransfers], and to the node for everybody else.
 */
class FileCenter(
    context: Context,
    private val scope: CoroutineScope,
    private val devices: StateFlow<List<DeviceState>>,
    paused: StateFlow<Boolean>,
) {
    private val store = File(context.filesDir, "files.json")
    private val notifications = FileNotifications(context)
    private val received = MediaStoreSinks(context)
    /** Where the files of others go. */
    val sinks: FileSinks get() = received

    /** Every change to the list happens here, one at a time. */
    private val thread = Dispatchers.IO.limitedParallelism(1)

    private val _log = MutableStateFlow(FileLog())
    val log: StateFlow<FileLog> = _log.asStateFlow()

    /** Those moving, or about to: while there are any, the app has to stay alive and connected. See [busyFiles]. */
    val busy: StateFlow<List<FileItem>> = combine(_log, devices, paused) { log, devices, paused -> busyFiles(log.underWay, devices, paused) }
        .stateIn(scope, SharingStarted.Eagerly, emptyList())
    val isBusy: Boolean get() = busy.value.isNotEmpty()

    private class Client(val transfers: FileTransfers, val watching: Job)

    private val clients = ConcurrentHashMap<String, Client>()

    /** What the node has said about files so far, by the device's id. On [thread]. */
    private val netFiles = HashMap<String, LinkedHashMap<String, FileReport>>()
    /** Those with a notification that waits for an answer. On [thread]. */
    private val asked = HashSet<String>()
    /** Cancelled here: they just disappear. */
    private val cancelled = ConcurrentHashMap.newKeySet<String>()
    /** How to cancel or allow a file of the node. */
    var cancelNetFile: (String) -> Unit = {}
    var allowNetFile: (String) -> Unit = {}

    /** Keeps the phone from falling asleep in the middle of a file. It runs out by itself if the file gets stuck. */
    private val wakeLock = context.getSystemService(PowerManager::class.java)
        .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Syncliko:files").apply { setReferenceCounted(false) }
    private var awakeSince = 0L

    private var lastSaved = emptyList<FileItem>()

    init {
        scope.launch(thread) {
            lastSaved = runCatching { FileLog.decode(store.readText()) }.getOrDefault(emptyList())
            _log.value = FileLog.restored(lastSaved)
            save()
        }
    }

    /** A Mac was paired, or the app has started. */
    fun add(macId: String, transfers: FileTransfers) {
        val watching = scope.launch(thread) { transfers.transfers.collect { list -> update(macId, list.map { it.report() }) } }
        clients.put(macId, Client(transfers, watching))?.watching?.cancel()
    }

    /** The Mac was unpaired: nothing goes on, and nothing half done stays behind. If it's just [movedOn], somebody else takes the rest. */
    fun remove(macId: String, movedOn: ((List<FileSource>) -> Unit)? = null) {
        val client = clients.remove(macId) ?: return
        if (movedOn == null) client.transfers.discard() else client.transfers.handOver(movedOn)
        client.watching.cancel()
        scope.launch(thread) { change(_log.value.withoutMac(macId)) }
    }

    /** The node said something about a file. */
    fun update(transfer: Transfer) {
        scope.launch(thread) {
            val id = "${transfer.peer}"
            val report = transfer.report()
            val files = netFiles.getOrPut(id, ::LinkedHashMap)
            val isGone = report.status == FileStatus.CANCELLED && cancelled.remove(report.id)
            if (isGone) files.remove(report.id) else files[report.id] = report
            // Those that are over are on the list by now.
            files.values.filter { it.status.isOver }.dropLast(FileTransfers.REMEMBERED).forEach { files.remove(it.id) }
            update(id, files.values.toList())
            if (report.status != FileStatus.ASKING) {
                if (asked.remove(report.id)) notifications.dismissQuestion(report.id)
            } else if (asked.add(report.id)) {
                _log.value.underWay.firstOrNull { it.id == report.id }?.let(notifications::ask)
            }
        }
    }

    private fun update(id: String, reports: List<FileReport>) {
        val name = devices.value.firstOrNull { it.id == id }?.label ?: _log.value.underWay.firstOrNull { it.macId == id }?.mac ?: return
        val (log, ended) = _log.value.updated(id, name, reports, System.currentTimeMillis(), received::nameOf)
        change(log)
        ended.forEach(notifications::tell)
    }

    private fun change(log: FileLog) {
        _log.value = log
        stayAwake(log)
        save()
    }

    private fun stayAwake(log: FileLog) {
        val now = SystemClock.elapsedRealtime()
        when {
            log.underWay.isEmpty() -> if (wakeLock.isHeld) wakeLock.release()
            // If the connection breaks, what's left of the time is for getting it back.
            log.underWay.none { it.status == FileStatus.MOVING } -> Unit
            !wakeLock.isHeld || now - awakeSince > WAKE_MS / 6 -> {
                awakeSince = now
                wakeLock.acquire(WAKE_MS)
            }
        }
    }

    private fun save() {
        val files = _log.value.saved()
        if (files == lastSaved) return
        runCatching {
            val tmp = File(store.path + ".tmp")
            tmp.writeText(FileLog.encode(files))
            check(tmp.renameTo(store)) { "rename failed" }
            lastSaved = files
        }.onFailure { Log.w("SynclikoFiles", "can't save the list of files", it) }
    }

    /** Stops these transfers on both sides. */
    fun cancel(ids: Collection<String>) {
        for (file in _log.value.underWay) if (file.id in ids) {
            val client = clients[file.macId]
            if (client != null) client.transfers.cancel(file.id) else {
                cancelled += file.id
                cancelNetFile(file.id)
            }
        }
    }

    /** The user has answered in the notification, maybe after a restart, when nobody knows of that file any more. */
    fun answered(id: String) = notifications.dismissQuestion(id)

    /** Takes a file that a server offers. */
    fun allow(id: String) = allowNetFile(id)

    /** Takes a file that's over off the list. The file itself stays where it is. */
    fun forget(id: String) {
        notifications.dismiss(id)
        scope.launch(thread) { change(_log.value.without(id)) }
    }

    private companion object {
        /** Longer than a chunk takes on any connection worth the name, and than getting a broken one back. */
        const val WAKE_MS = 60_000L
    }
}
