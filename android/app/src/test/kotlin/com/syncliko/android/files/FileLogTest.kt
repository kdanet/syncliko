package com.syncliko.android.files

import com.syncliko.android.core.PairedMac
import com.syncliko.android.sync.DeviceState
import com.syncliko.android.sync.MacState
import com.syncliko.android.sync.device
import com.syncliko.network.Id
import com.syncliko.network.Transfer
import com.syncliko.protocol.Endpoint
import com.syncliko.protocol.Feature
import com.syncliko.protocol.Hello
import com.syncliko.protocol.Platform
import com.syncliko.transport.FileTransfer
import com.syncliko.transport.FileTransfer.Direction
import com.syncliko.transport.FileTransfer.Failure
import com.syncliko.transport.FileTransfer.State
import com.syncliko.transport.HostPort
import com.syncliko.transport.MacTarget
import com.syncliko.transport.SyncClient
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class FileLogTest {
    private fun transfer(
        id: String,
        state: State = State.Moving,
        bytes: Long = 0,
        size: Long? = 100,
        direction: Direction = Direction.SENDING,
    ) = FileTransfer(id, "$id.pdf", size, bytes, direction, state)

    private fun FileLog.from(mac: String, vararg transfers: FileTransfer, now: Long = 1, savedName: (String) -> String? = { null }) =
        updated(mac, "Mac $mac", transfers.map { it.report() }, now, savedName)

    private fun FileLog.after(mac: String, vararg transfers: FileTransfer, now: Long = 1) = from(mac, *transfers, now = now).first

    private val done = State.Finished(null)
    private val List<FileItem>.ids get() = map { it.id }

    @Test
    fun aFileOnItsWay() {
        var log = FileLog().after("a", transfer("1", State.Waiting), now = 5)
        assertEquals(FileItem("1", "a", "Mac a", "1.pdf", 100, received = false, FileStatus.WAITING, at = 5), log.underWay.single())
        log = log.after("a", transfer("1", bytes = 40), now = 9)
        assertEquals(FileItem("1", "a", "Mac a", "1.pdf", 100, received = false, FileStatus.MOVING, at = 5, bytes = 40), log.underWay.single())
        // Cancelled here, it just disappears.
        log = log.after("a")
        assertTrue(log.isEmpty)
    }

    /** The client lists a transfer that's over for a long time. It ended only once, and must be told about only once. */
    @Test
    fun anEndIsReportedOnce() {
        val moving = FileLog().after("a", transfer("1"))
        val (log, ended) = moving.from("a", transfer("1", done, bytes = 100), now = 7)
        assertEquals(listOf("1"), ended.ids)
        assertEquals(FileItem("1", "a", "Mac a", "1.pdf", 100, received = false, FileStatus.DONE, at = 7, bytes = 100), log.over.single())
        assertTrue(log.underWay.isEmpty())
        val (later, again) = log.from("a", transfer("2"), transfer("1", done, bytes = 100), now = 8)
        assertTrue(again.isEmpty())
        assertEquals(7, later.over.single().at)
    }

    /** Taken off the list, it's still in the client's one. */
    @Test
    fun aRemovedFileStaysAway() {
        val log = FileLog().after("a", transfer("1", done)).without("1")
        val (later, ended) = log.from("a", transfer("2"), transfer("1", done))
        assertTrue(later.over.isEmpty())
        assertTrue(ended.isEmpty())
    }

    /** A small file is over before anyone has looked, and many at once are more than the list holds. Each gets its notification. */
    @Test
    fun onlyTheLatestAreKeptButAllAreReported() {
        val files = (1..5).map { transfer("$it", done) }.toTypedArray()
        val (log, ended) = FileLog().after("b", transfer("0", done), now = 1).from("a", *files, now = 2)
        assertEquals(listOf("1", "2", "3", "4", "5"), ended.ids)
        assertEquals(listOf("5", "4", "3"), log.over.ids)
        assertTrue(log.from("a", *files).second.isEmpty())
    }

    /** The Mac tries again with the same id, for example after this app was closed in the middle. */
    @Test
    fun aFileThatGoesOnIsNotAFailureAnyMore() {
        val interrupted = FileLog.restored(FileLog().after("a", transfer("1", direction = Direction.RECEIVING)).saved())
        assertEquals(FileStatus.INTERRUPTED, interrupted.over.single().status)
        val again = interrupted.after("a", transfer("1", direction = Direction.RECEIVING))
        assertTrue(again.over.isEmpty())
        assertEquals(listOf("1"), again.underWay.ids)

        val failed = FileLog().after("a", transfer("1", State.Failed(Failure.FAILED)))
        val (finished, ended) = failed.from("a", transfer("1", done))
        assertEquals(FileStatus.DONE, finished.over.single().status)
        assertEquals(listOf("1"), ended.ids)
    }

    @Test
    fun aReceivedFileHasTheNameAndroidGaveIt() {
        val file = transfer("1", State.Finished("content://media/1"), size = null, bytes = 70, direction = Direction.RECEIVING)
        val (log, _) = FileLog().from("a", file, savedName = { if (it == "content://media/1") "1 (1).pdf" else null })
        assertEquals(
            FileItem("1", "a", "Mac a", "1 (1).pdf", 70, received = true, FileStatus.DONE, at = 1, bytes = 70, location = "content://media/1"),
            log.over.single(),
        )
        // Deleted the moment it arrived.
        assertEquals("1.pdf", FileLog().after("a", file).over.single().name)
    }

    @Test
    fun severalMacs() {
        var log = FileLog().after("a", transfer("1"), now = 1).after("b", transfer("2"), now = 2).after("a", transfer("1"), transfer("3"), now = 3)
        assertEquals(listOf("1", "2", "3"), log.underWay.ids)
        log = log.after("b", transfer("2", done), now = 4)
        assertEquals(listOf("1", "3"), log.underWay.ids)
        // Unpaired: what was still on its way is gone, what has arrived isn't.
        log = log.after("a", transfer("3"), transfer("1", done), now = 5).withoutMac("a")
        assertTrue(log.underWay.isEmpty())
        assertEquals(listOf("1", "2"), log.over.ids)
    }

    @Test
    fun everyEndHasItsReason() {
        val statuses = Failure.entries.map { FileLog().after("a", transfer("1", State.Failed(it))).over.single().status }
        assertEquals(
            listOf(FileStatus.CANCELLED, FileStatus.NO_SPACE, FileStatus.CHANGED, FileStatus.UNREADABLE, FileStatus.UNSUPPORTED, FileStatus.FAILED),
            statuses,
        )
        assertTrue(FileStatus.entries.filter { it.isOver } == FileStatus.entries - FileStatus.WAITING - FileStatus.ASKING - FileStatus.MOVING)
    }

    @Test
    fun whatSurvivesAStart() {
        val log = FileLog()
            .after("a", transfer("old", done), now = 1)
            .after("a", transfer("moving", bytes = 40), transfer("old", done), now = 2)
            .after("a", transfer("moving", bytes = 50), transfer("old", done), transfer("bad", State.Failed(Failure.NO_SPACE)), now = 3)
        val restored = FileLog.restored(FileLog.decode(FileLog.encode(log.saved())))
        assertTrue(restored.underWay.isEmpty())
        assertEquals(listOf("bad", "moving", "old"), restored.over.ids)
        assertEquals(listOf(FileStatus.NO_SPACE, FileStatus.INTERRUPTED, FileStatus.DONE), restored.over.map { it.status })
        assertEquals(restored.over, FileLog.restored(restored.saved()).over)
    }

    /** Otherwise the file would be written several times a second while something moves. */
    @Test
    fun progressIsNotWorthSaving() {
        val before = FileLog().after("a", transfer("1", State.Waiting), now = 1)
        assertEquals(before.saved(), before.after("a", transfer("1", bytes = 40), now = 2).saved())
    }

    @Test
    fun aDamagedEntryDoesNotTakeTheOthersAlong() {
        val good = FileLog.encode(FileLog().after("a", transfer("1", done)).saved()).removeSurrounding("[", "]")
        val fromTheFuture = good.replace("DONE", "TELEPORTED")
        assertEquals(listOf("1"), FileLog.decode("""[{"id":"x"},$fromTheFuture,${good.replaceFirst("{", """{"new":1,""")}]""").ids)
        assertTrue(FileLog.decode("nonsense").isEmpty())
    }

    /** The node reports file by file, and a server's needs an OK first. */
    @Test
    fun filesOfTheNode() {
        val peer = Id(ByteArray(32) { 7 })
        fun transfer(state: Transfer.State, bytes: Long = 0) = Transfer("1", peer, "log.txt", 100, bytes, sending = false, state).report()
        fun FileLog.after(report: FileReport) = updated("$peer", "vps", listOf(report), now = 5).first

        val asking = FileLog().after(transfer(Transfer.State.Asking))
        assertEquals(FileItem("1", "$peer", "vps", "log.txt", 100, received = true, FileStatus.ASKING, at = 5), asking.underWay.single())
        assertTrue("nothing has to stay awake for the answer", busyFiles(asking.underWay, listOf(mac("$peer", connected())), paused = false).isEmpty())
        assertEquals(FileStatus.MOVING, asking.after(transfer(Transfer.State.Moving, 40)).underWay.single().status)
        val done = asking.after(transfer(Transfer.State.Done("content://media/1"), 100))
        assertEquals("content://media/1" to FileStatus.DONE, done.over.single().run { location to status })
        val ends = Transfer.Failure.entries.associateWith { asking.after(transfer(Transfer.State.Failed(it))).over.single().status }
        assertEquals(FileStatus.CANCELLED, ends[Transfer.Failure.CANCELLED])
        assertEquals(FileStatus.NO_SPACE, ends[Transfer.Failure.NO_SPACE])
        assertEquals(FileStatus.FAILED, ends[Transfer.Failure.DAMAGED])
    }

    // What keeps the app awake and its service running

    private fun mac(id: String, state: SyncClient.State) =
        MacState(PairedMac(MacTarget(id, "Mac $id", ByteArray(32), emptyList())), connection = state).device()

    private fun connected(paused: Boolean = false) = SyncClient.State.Connected(
        Hello("1", "mac", "Mac", listOf(Feature.FILES), paused = paused, platform = Platform.MACOS), HostPort("h", 1, Endpoint.Kind.LAN),
    )

    private fun busy(log: FileLog, vararg macs: DeviceState, paused: Boolean = false) = busyFiles(log.underWay, macs.toList(), paused).ids

    @Test
    fun aMovingFileKeepsTheAppBusy() {
        val log = FileLog().after("a", transfer("1", State.Waiting), transfer("2"))
        // It comes first: the notification is about it.
        assertEquals(listOf("2", "1"), busy(log, mac("a", connected())))
        // What has begun is finished, even if syncing is paused on either side.
        assertEquals(listOf("2"), busy(log, mac("a", connected()), paused = true))
        assertEquals(listOf("2"), busy(log, mac("a", connected(paused = true))))
        assertTrue(busy(FileLog().after("a", transfer("1", done)), mac("a", connected())).isEmpty())
    }

    @Test
    fun aFileThatHasToWaitDoesNot() {
        val log = FileLog().after("a", transfer("1", State.Waiting))
        assertEquals(listOf("1"), busy(log, mac("a", connected())))
        assertTrue(busy(log, mac("a", SyncClient.State.Waiting(1_000, null))).isEmpty())
        assertTrue(busy(log, mac("a", SyncClient.State.Connecting(1)), mac("b", connected())).isEmpty())
        assertTrue(busy(log, mac("a", connected()), paused = true).isEmpty())
        assertTrue(busy(log, mac("a", connected(paused = true))).isEmpty())
    }
}
