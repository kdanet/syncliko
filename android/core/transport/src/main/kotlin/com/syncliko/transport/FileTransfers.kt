package com.syncliko.transport

import com.syncliko.protocol.ClipAssembler
import com.syncliko.protocol.Feature
import com.syncliko.protocol.FileCancel
import com.syncliko.protocol.FileDone
import com.syncliko.protocol.FileEnd
import com.syncliko.protocol.FileOffer
import com.syncliko.protocol.FilePosition
import com.syncliko.protocol.Hello
import com.syncliko.protocol.Message
import com.syncliko.protocol.SynclikoProtocol.CHUNK_SIZE
import com.syncliko.protocol.SynclikoProtocol.FILE_WINDOW
import com.syncliko.protocol.toHex
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import java.io.Closeable
import java.io.IOException
import java.security.MessageDigest
import java.util.TreeMap
import java.util.concurrent.atomic.AtomicReference

/** A file to send, already open. It's read on a background thread, and closed once the transfer is over. */
interface FileSource : Closeable {
    /** A UUID, new for every transfer: the Mac remembers which ones it has finished or refused. */
    val id: String
    val name: String
    val mime: String
    /** As it was when the file was opened. Null if there's no telling; then it's read to its end. */
    val size: Long?

    /** Reads up to [length] bytes at [position] into [buffer] from [offset] on. Returns how many, or -1 at the end of the file. */
    fun read(position: Long, buffer: ByteArray, offset: Int, length: Int): Int

    /** The file's size and time of change right now. If they change on the way, the transfer fails instead of sending a mix. */
    fun version(): Version

    data class Version(val size: Long, val modifiedAt: Long)
}

/** Where received files go. Called on one background thread; anything may throw, and then the transfer fails. */
interface FileSinks {
    fun freeBytes(): Long
    /** Starts a file that isn't visible to the user yet. The name in [offer] is safe to use as a file name. */
    fun create(offer: FileOffer): FileSink
}

/** One file being received. It ends with [commit] or [discard]; a [commit] that failed is followed by [discard]. */
interface FileSink {
    fun write(data: ByteArray)
    /** Puts the complete file in its place and returns where that is (a path or a content URI). */
    fun commit(): String
    fun discard()
}

/** A transfer as the user sees it. */
data class FileTransfer(
    val id: String,
    val name: String,
    val size: Long?,
    /** Confirmed by the other side when sending, written when receiving. */
    val bytes: Long,
    val direction: Direction,
    val state: State,
) {
    enum class Direction { SENDING, RECEIVING }

    sealed interface State {
        /** For its turn, for the connection or for a paused Mac. It goes on by itself. */
        data object Waiting : State
        data object Moving : State
        /** [location] is what [FileSink.commit] returned; null for a file we sent. */
        data class Finished(val location: String?) : State
        data class Failed(val failure: Failure) : State
    }

    enum class Failure {
        /** By the other side. One cancelled here just disappears. */
        CANCELLED,
        /** On the receiving side. */
        NO_SPACE,
        /** The file was written to while it was being sent. */
        CHANGED,
        UNREADABLE,
        /** The Mac's Syncliko is older than 0.5. */
        UNSUPPORTED,
        FAILED,
    }

    val isOver: Boolean get() = state is State.Finished || state is State.Failed
}

/** How long things may take. Only tests change it. */
internal class FileLimits(
    /** Data or an offer unanswered, and nothing at all coming from the other side: the connection is dead. */
    val silenceMs: Long = 30_000,
    /** For putting a complete file in its place, or for one read, which may have to hash a big file again from the start. */
    val finishMs: Long = 600_000,
    /** For the sender to offer an unfinished file again after a reconnect. */
    val partialMs: Long = 30_000,
    val uiMs: Long = 200,
)

/**
 * The files going to and coming from one Mac (PROTOCOL.md §7). Lives longer than a connection: what was moving when one
 * broke goes on with the next.
 *
 * All state belongs to the single-threaded [serial] context. Reading and writing happen on lanes of their own, and
 * everything that comes back from there or from the network says which [Link] it was meant for, so what's late does no harm.
 */
class FileTransfers internal constructor(
    private val sinks: FileSinks,
    private val scope: CoroutineScope,
    private val clock: () -> Long,
    private var paused: Boolean,
) {
    private val _transfers = MutableStateFlow<List<FileTransfer>>(emptyList())
    /** Those under way, oldest first, then those that are over, latest last. The latter ([REMEMBERED] of them) stay until [cancel]. */
    val transfers: StateFlow<List<FileTransfer>> = _transfers.asStateFlow()

    @Volatile internal var limits = FileLimits()

    private val serial = Dispatchers.Default.limitedParallelism(1)
    private val writing = Dispatchers.IO.limitedParallelism(1)

    /** One connection to the Mac, from its hello to its end. */
    private class Link(val session: Session, var peer: Hello) {
        val takesFiles get() = peer.supports(Feature.FILES)
        fun send(message: Message) = session.send(message)
    }

    @Volatile private var link: Link? = null
    private val underWay = LinkedHashMap<String, FileTransfer>()
    private val over = LinkedHashMap<String, FileTransfer>()

    // Sending

    private enum class Stage { QUEUED, OFFERED, MOVING, ENDED }

    private class Outgoing(val source: FileSource) {
        val id get() = source.id
        val reader = HashingReader(source)
        /** Not shared with the other files: a read can hang for good if the app that provides the file does. */
        val reading = Dispatchers.IO.limitedParallelism(1)
        /** On this connection. */
        var stage = Stage.QUEUED
        /** Ever, so the Mac may know about it. */
        var wasOffered = false
        var wasAccepted = false
        var isReading = false
        var sent = 0L
        var confirmed = 0L
        /** The most that was ever confirmed. Only getting past it proves that a connection was of any use. */
        var record = 0L
        var stalls = 0
        /** When this transfer last got anywhere. */
        var movedAt = 0L
    }

    /** Only the first one is ever offered. */
    private val outgoing = ArrayDeque<Outgoing>()
    /** Files we gave up on that the Mac doesn't know about yet. */
    private val unsaid = LinkedHashMap<String, FileCancel.Reason>()

    // Receiving

    private enum class Fate { OPEN, COMMITTING, DROPPED }

    private class Incoming(val id: String, var size: Long?, val sink: FileSink) {
        /** Handed over for writing, and written. */
        var taken = 0L
        var written = 0L
        var offeredAgain = true
        /** Settles whether the file was cancelled or put in its place, whichever came first. */
        val fate = AtomicReference(Fate.OPEN)
        val digest: MessageDigest = MessageDigest.getInstance("SHA-256") // writing lane only
    }

    private var incoming: Incoming? = null
    /** The offer being answered, and the one that waits for syncing to be resumed. */
    private var offer: FileOffer? = null
    private var heldOffer: FileOffer? = null
    private val finished = RecentIds()
    private val refused = RecentIds()

    // For the app

    /** Queues a file. It's offered as soon as the Mac is there and it's this one's turn. */
    fun send(source: FileSource) = change {
        val out = Outgoing(source)
        outgoing.addLast(out)
        on(out.reading, { out.reader.open() })
        show(FileTransfer(source.id, source.name, source.size, 0, FileTransfer.Direction.SENDING, FileTransfer.State.Waiting))
        offerNext()
    }

    /** Stops a transfer in either direction and forgets it, or takes one that's over off the list. */
    fun cancel(id: String) = change {
        val file = incoming?.takeIf { it.id == id }
        if (file != null) {
            if (!drop(file)) return@change // too late: it's being put in its place
            refused.add(id)
            link?.send(cancelled(id, FileCancel.Reason.CANCELLED))
        }
        outgoing.find { it.id == id }?.let { leave(it, tell = FileCancel.Reason.CANCELLED) }
        underWay.remove(id)
        over.remove(id)
        publish()
        offerNext()
    }

    /** The Mac was unpaired: nothing will ever go on, so files are closed and unfinished ones deleted. */
    fun discard() = change {
        outgoing.toList().forEach { leave(it, tell = FileCancel.Reason.CANCELLED) }
        incoming?.let { if (drop(it)) link?.send(cancelled(it.id, FileCancel.Reason.CANCELLED)) }
        detach()
        underWay.clear()
        over.clear()
        unsaid.clear()
        publish()
    }

    /**
     * The Mac is reached another way from now on. [take] gets the files it hasn't got completely, still open; otherwise like [discard].
     * What was coming from there isn't cancelled: the Mac sends it again the other way, unless it hears that nobody wants it.
     */
    fun handOver(take: (List<FileSource>) -> Unit) {
        change {
            val unfinished = outgoing.map { it.source }
            link?.session?.dropFileData()
            outgoing.clear()
            incoming?.let(::drop)
            take(unfinished)
        }
        discard()
    }

    // For SyncClient

    internal fun attach(session: Session, peer: Hello) = change {
        detach()
        val link = Link(session, peer).also { link = it }
        if (link.takesFiles) unsaid.forEach { (id, reason) -> link.send(cancelled(id, reason)) }
        unsaid.clear()
        incoming?.let { file ->
            file.offeredAgain = false
            after(limits.partialMs) {
                if (link === this.link && file === incoming && !file.offeredAgain) giveUp(file, FileTransfer.Failure.FAILED)
            }
        }
        offerNext()
    }

    /** Does nothing if another session has taken over already. */
    internal fun detach(session: Session) = change { if (link?.session === session) detach() }

    internal fun peerChanged(session: Session, peer: Hello) = change { link?.takeIf { it.session === session }?.peer = peer }

    /** Syncing was paused or resumed here: no new file is started meanwhile, one that has begun is finished. */
    internal fun setPaused(paused: Boolean) = change {
        this.paused = paused
        if (paused) return@change
        val link = link ?: return@change
        heldOffer?.let { answer(link, it) }
        offerNext()
    }

    internal fun received(session: Session, message: Message) = change {
        val link = link?.takeIf { it.session === session } ?: return@change
        when (message) {
            is Message.FileOfferMsg -> onOffer(link, message.offer)
            is Message.FileChunkMsg -> onChunk(link, message.position, message.data)
            is Message.FileEndMsg -> onEnd(message.end)
            is Message.FileAcceptMsg -> onAccept(link, message.position)
            is Message.FileProgressMsg -> onProgress(link, message.position)
            is Message.FileDoneMsg -> current(message.done.id)?.let { end(it, FileTransfer.State.Finished(null)) }
            is Message.FileCancelMsg -> onCancel(message.cancel)
            else -> Unit
        }
    }

    private fun detach() {
        val link = link ?: return
        this.link = null
        link.session.dropFileData()
        offer = null
        heldOffer = null
        outgoing.firstOrNull()?.takeIf { it.stage != Stage.QUEUED }?.let {
            it.stage = Stage.QUEUED
            show(it.id, FileTransfer.State.Waiting)
        }
        incoming?.let { show(it.id, FileTransfer.State.Waiting) }
    }

    private fun onCancel(cancel: FileCancel) {
        val failure = when (cancel.reason) {
            FileCancel.Reason.CANCELLED -> FileTransfer.Failure.CANCELLED
            FileCancel.Reason.NO_SPACE -> FileTransfer.Failure.NO_SPACE
            FileCancel.Reason.FAILED -> FileTransfer.Failure.FAILED
        }
        if (offer?.id == cancel.id) offer = null
        if (heldOffer?.id == cancel.id) heldOffer = null
        incoming?.takeIf { it.id == cancel.id }?.let { giveUp(it, failure) }
        current(cancel.id)?.let { end(it, FileTransfer.State.Failed(failure)) }
    }

    // Sending

    /** The file on its way over this connection, if it's that one. Anything about others crossed a cancel or a reconnect. */
    private fun current(id: String) = outgoing.firstOrNull()?.takeIf { it.id == id && it.stage != Stage.QUEUED }

    private fun offerNext() {
        val link = link ?: return
        if (!link.takesFiles) {
            return outgoing.toList().forEach {
                leave(it, tell = null)
                show(it.id, FileTransfer.State.Failed(FileTransfer.Failure.UNSUPPORTED))
            }
        }
        val out = outgoing.firstOrNull() ?: return
        if (out.stage != Stage.QUEUED || (paused && !out.wasAccepted)) return
        out.stage = Stage.OFFERED
        out.wasOffered = true
        out.isReading = false
        out.movedAt = clock()
        link.send(Message.FileOfferMsg(FileOffer(out.id, out.source.mime, out.source.name, out.source.size)))
        watch(link, out)
    }

    private fun onAccept(link: Link, position: FilePosition) {
        val out = current(position.id)?.takeIf { it.stage == Stage.OFFERED } ?: return
        if (position.offset !in 0..(out.source.size ?: Long.MAX_VALUE)) return fail(out, FileTransfer.Failure.FAILED)
        out.stage = Stage.MOVING
        out.wasAccepted = true
        out.sent = position.offset
        confirm(out, position.offset)
        show(out.id, FileTransfer.State.Moving)
        readOn(link, out)
    }

    private fun onProgress(link: Link, position: FilePosition) {
        val out = current(position.id) ?: return
        if (out.stage == Stage.OFFERED || position.offset !in out.confirmed..out.sent) return
        confirm(out, position.offset)
        readOn(link, out)
    }

    private fun confirm(out: Outgoing, offset: Long) {
        out.confirmed = offset
        out.movedAt = clock()
        if (offset > out.record) {
            out.record = offset
            out.stalls = 0
        }
        showBytes(out.id, offset)
    }

    /** Reads and sends the next chunk, and then the one after it, as far as the window allows. */
    private fun readOn(link: Link, out: Outgoing) {
        if (out.stage != Stage.MOVING || out.isReading || out.sent + CHUNK_SIZE - out.confirmed > FILE_WINDOW) return
        out.isReading = true
        val from = out.sent
        val confirmed = out.confirmed
        on(out.reading, { out.reader.read(from, confirmed) { link !== this.link } }) { result ->
            if (link !== this.link || out !== outgoing.firstOrNull()) return@on
            out.isReading = false
            val piece = result.getOrElse {
                return@on fail(out, if (it is FileChangedException) FileTransfer.Failure.CHANGED else FileTransfer.Failure.UNREADABLE)
            } ?: return@on
            out.movedAt = clock()
            if (piece.data.isNotEmpty()) {
                link.session.sendFileData(Message.FileChunkMsg(FilePosition(out.id, from), piece.data))
                out.sent += piece.data.size
            }
            if (piece.sha256 != null) {
                link.session.sendFileData(Message.FileEndMsg(FileEnd(out.id, piece.sha256, out.sent)))
                out.stage = Stage.ENDED
            }
            readOn(link, out)
        }
    }

    /**
     * A connection can look open for minutes after it died. With a file on the way there's always something to hear, so
     * silence means it's gone: close it, and the transfer goes on with the next one. A read that hangs ends the transfer.
     */
    private fun watch(link: Link, out: Outgoing) {
        after(limits.silenceMs / 6) {
            if (link !== this.link || out !== outgoing.firstOrNull()) return@after
            if (out.isReading && clock() - out.movedAt > limits.finishMs) return@after fail(out, FileTransfer.Failure.UNREADABLE)
            if (!isStalled(link, out)) return@after watch(link, out)
            detach()
            if (++out.stalls >= MAX_STALLS) fail(out, FileTransfer.Failure.FAILED)
            link.session.close("no answer about a file")
        }
    }

    private fun isStalled(link: Link, out: Outgoing): Boolean {
        val now = clock()
        val unanswered = if (out.stage == Stage.OFFERED) link.peer.paused != true else out.sent > out.confirmed
        // Written counts, too: a big clip goes first, and the Mac has nothing to say until all of it is there.
        if (unanswered) return now - maxOf(out.movedAt, link.session.lastReceivedAt, link.session.lastWrittenAt) > limits.silenceMs
        return out.stage == Stage.ENDED && now - out.movedAt > limits.finishMs
    }

    private fun fail(out: Outgoing, failure: FileTransfer.Failure) =
        end(out, FileTransfer.State.Failed(failure), tell = FileCancel.Reason.FAILED)

    private fun end(out: Outgoing, state: FileTransfer.State, tell: FileCancel.Reason? = null) {
        leave(out, tell)
        if (state is FileTransfer.State.Finished) showBytes(out.id, out.source.size ?: out.sent)
        show(out.id, state)
        offerNext()
    }

    /** Takes a file out of the queue. [tell] is for the Mac, if it isn't the one who ended this. */
    private fun leave(out: Outgoing, tell: FileCancel.Reason?) {
        if (out.stage != Stage.QUEUED) link?.session?.dropFileData()
        outgoing.remove(out)
        if (tell != null && out.wasOffered && link?.send(cancelled(out.id, tell)) != true) unsaid[out.id] = tell
        on(out.reading, { out.source.close() })
    }

    // Receiving

    private fun onOffer(link: Link, offer: FileOffer) {
        this.offer = null
        heldOffer = null
        if (!offer.id.matches(ClipAssembler.ID_PATTERN) || (offer.size ?: 0) < 0) {
            link.send(cancelled(offer.id, FileCancel.Reason.FAILED))
            return
        }
        // Another file means the Mac has given up on the one before.
        incoming?.let { if (it.id == offer.id) it.offeredAgain = true else giveUp(it, FileTransfer.Failure.FAILED) }
        val isNew = incoming?.id != offer.id && offer.id !in finished && offer.id !in refused
        if (paused && isNew) heldOffer = offer else answer(link, offer)
    }

    private fun answer(link: Link, offer: FileOffer) {
        heldOffer = null
        this.offer = offer
        // Behind everything queued for writing: the end of the last connection may still be on its way to the disk.
        on(writing, {}) {
            if (link !== this.link || offer !== this.offer) return@on
            val partial = incoming
            when {
                offer.id in finished -> link.send(Message.FileDoneMsg(FileDone(offer.id)))
                offer.id in refused -> link.send(cancelled(offer.id, FileCancel.Reason.CANCELLED))
                partial != null -> {
                    // The file may have been edited while our first answer got lost. It comes as it's offered now.
                    partial.size = offer.size
                    underWay.computeIfPresent(offer.id) { _, shown -> shown.copy(size = offer.size) }
                    accept(link, partial)
                }
                else -> return@on create(link, offer)
            }
            this.offer = null
        }
    }

    private fun create(link: Link, offer: FileOffer) {
        val named = offer.copy(name = safeFileName(offer.name))
        on(writing, {
            if ((offer.size ?: 0) > sinks.freeBytes() - SPARE_BYTES) throw NoSpaceException()
            storing { sinks.create(named) }
        }) { result ->
            val sink = result.getOrNull()
            if (link !== this.link || offer !== this.offer) {
                if (sink != null) on(writing, { sink.discard() })
                return@on
            }
            this.offer = null
            show(FileTransfer(offer.id, named.name, offer.size, 0, FileTransfer.Direction.RECEIVING, FileTransfer.State.Waiting))
            if (sink == null) return@on refuse(offer.id, result.exceptionOrNull())
            accept(link, Incoming(offer.id, offer.size, sink).also { incoming = it })
        }
    }

    private fun accept(link: Link, file: Incoming) {
        link.send(Message.FileAcceptMsg(FilePosition(file.id, file.written)))
        show(file.id, FileTransfer.State.Moving)
    }

    private fun onChunk(link: Link, position: FilePosition, data: ByteArray) {
        val file = incoming?.takeIf { it.id == position.id } ?: return
        val left = (file.size ?: Long.MAX_VALUE) - file.taken
        // What isn't written yet waits in memory. A Mac that keeps to the window never trips this: it has heard of what's written at most.
        val window = FILE_WINDOW - (file.taken - file.written)
        if (position.offset != file.taken || data.size > minOf(left, window, CHUNK_SIZE.toLong())) return fail(file, null)
        file.taken += data.size
        on(writing, {
            if (file.fate.get() == Fate.OPEN) {
                storing { file.sink.write(data) }
                file.digest.update(data)
            }
        }) { result ->
            if (file !== incoming) return@on
            if (result.isFailure) return@on fail(file, result.exceptionOrNull())
            file.written += data.size
            showBytes(file.id, file.written)
            // On a new connection the place to go on from is in the answer to the offer.
            if (link === this.link) link.send(Message.FileProgressMsg(FilePosition(file.id, file.written)))
        }
    }

    private fun onEnd(end: FileEnd) {
        val file = incoming?.takeIf { it.id == end.id } ?: return
        if (end.size != file.taken || end.size != (file.size ?: end.size)) return fail(file, null)
        on(writing, {
            // After a failed write, too: that chunk isn't in the digest.
            if (file.digest.digest().toHex() != end.sha256) throw IOException("hash mismatch")
            if (file.fate.compareAndSet(Fate.OPEN, Fate.COMMITTING)) commit(file) else null
        }) { result ->
            if (file !== incoming) return@on
            val location = result.getOrElse { return@on fail(file, it) }
            incoming = null
            finished.add(file.id)
            show(file.id, FileTransfer.State.Finished(location))
            link?.send(Message.FileDoneMsg(FileDone(file.id)))
        }
    }

    private fun commit(file: Incoming): String = try {
        storing { file.sink.commit() }
    } catch (e: Exception) {
        file.fate.set(Fate.OPEN) // nothing was put in its place, so it can be dropped after all
        throw e
    }

    /** Something went wrong on this side, or what came doesn't fit together. */
    private fun fail(file: Incoming, cause: Throwable?) {
        if (drop(file)) refuse(file.id, cause)
    }

    private fun refuse(id: String, cause: Throwable?) {
        if (offer?.id == id) offer = null // offered again meanwhile: this is the answer
        val noSpace = cause is NoSpaceException
        link?.send(cancelled(id, if (noSpace) FileCancel.Reason.NO_SPACE else FileCancel.Reason.FAILED))
        show(id, FileTransfer.State.Failed(if (noSpace) FileTransfer.Failure.NO_SPACE else FileTransfer.Failure.FAILED))
    }

    /** The sender doesn't go on with this file. */
    private fun giveUp(file: Incoming, failure: FileTransfer.Failure) {
        if (drop(file)) show(file.id, FileTransfer.State.Failed(failure))
    }

    /** Deletes an unfinished file. Returns false if it's too late for that: it's complete and on its way to its place. */
    private fun drop(file: Incoming): Boolean {
        if (!file.fate.compareAndSet(Fate.OPEN, Fate.DROPPED)) return false
        incoming = null
        on(writing, { file.sink.discard() })
        return true
    }

    /** Writing fails in many ways when the disk is full; how much is left tells it from the rest. */
    private inline fun <T> storing(work: () -> T): T = try {
        work()
    } catch (e: Exception) {
        throw if (sinks.freeBytes() < SPARE_BYTES) NoSpaceException() else e
    }

    // The user's list

    private var publishedAt = 0L
    private var publishing: Job? = null

    private fun show(transfer: FileTransfer) {
        over.remove(transfer.id) // received again from the start
        underWay[transfer.id] = transfer
        publish()
    }

    private fun show(id: String, state: FileTransfer.State) {
        val transfer = underWay[id]?.copy(state = state) ?: return
        if (transfer.isOver) {
            underWay.remove(id)
            over[id] = transfer
            if (over.size > REMEMBERED) over.remove(over.keys.first())
        } else {
            underWay[id] = transfer
        }
        publish()
    }

    /** Progress is shown a few times a second, however fast the chunks come. */
    private fun showBytes(id: String, bytes: Long) {
        underWay[id] = underWay[id]?.copy(bytes = bytes) ?: return
        if (publishing == null) publishing = after((publishedAt + limits.uiMs - clock()).coerceIn(0, limits.uiMs)) { publish() }
    }

    private fun publish() {
        publishing?.cancel()
        publishing = null
        publishedAt = clock()
        _transfers.value = underWay.values + over.values
    }

    // Contexts

    private fun change(block: () -> Unit) { scope.launch(serial) { block() } }

    private fun after(ms: Long, block: () -> Unit): Job = scope.launch(serial) { delay(ms); block() }

    /** Does [work] on a lane, then [done] with its result back in the [serial] context. */
    private fun <T> on(lane: CoroutineDispatcher, work: () -> T, done: (Result<T>) -> Unit = {}) {
        scope.launch(lane) {
            val result = runCatching(work)
            change { done(result) }
        }
    }

    private fun cancelled(id: String, reason: FileCancel.Reason) = Message.FileCancelMsg(FileCancel(id, reason))

    companion object {
        /** How many ended transfers are kept, here and in [transfers]. */
        const val REMEMBERED = 32
        /** Left free on the disk, whatever the size of the file. */
        const val SPARE_BYTES = 50L * 1_048_576
        private const val MAX_STALLS = 3
    }

    private class RecentIds {
        private val ids = LinkedHashSet<String>()
        operator fun contains(id: String) = id in ids
        fun add(id: String) {
            ids += id
            if (ids.size > REMEMBERED) ids.remove(ids.first())
        }
    }
}

private class FileChangedException : IOException("the file changed while it was being sent")
private class NoSpaceException : IOException("no space left")

/** Reads a file front to back and hashes it on the way. Used on the file's reading lane only. */
private class HashingReader(private val source: FileSource) {
    /** [sha256] of the whole file comes with its last piece. */
    class Piece(val data: ByteArray, val sha256: String?)

    private var opened: FileSource.Version? = null
    private var digest = MessageDigest.getInstance("SHA-256")
    private var position = 0L
    /** The digest at every place the Mac may still ask to go on from, so that resuming needs no reading from the start. */
    private val marks = TreeMap<Long, MessageDigest>()

    /** Notes what the file looks like now, long before its turn comes: a change while it waits is a change, too. */
    fun open(): FileSource.Version = opened ?: source.version().also { opened = it }

    /** The next chunk at [from]. Null if [isStale] turned true meanwhile: hashing a big file again can take a while. */
    fun read(from: Long, confirmed: Long, isStale: () -> Boolean): Piece? {
        val version = open()
        marks.headMap(confirmed).clear()
        if (position != from) {
            val mark = marks[from]
            digest = mark?.copy() ?: MessageDigest.getInstance("SHA-256")
            position = if (mark != null) from else 0
        }
        while (position < from) {
            if (isStale()) return null
            if (next(minOf(CHUNK_SIZE.toLong(), from - position).toInt()).isEmpty()) throw FileChangedException()
        }
        val left = source.size?.let { it - from }
        val wanted = minOf(CHUNK_SIZE.toLong(), left ?: Long.MAX_VALUE).toInt()
        val data = next(wanted)
        if (left != null && data.size < wanted || source.version() != version) throw FileChangedException()
        marks[position] = digest.copy()
        val isLast = if (left != null) left == data.size.toLong() else data.size < wanted
        return Piece(data, if (isLast) digest.copy().digest().toHex() else null)
    }

    private fun next(length: Int): ByteArray {
        val buffer = ByteArray(length)
        var filled = 0
        while (filled < length) {
            val n = source.read(position + filled, buffer, filled, length - filled)
            if (n < 0) break
            filled += n
        }
        val data = if (filled == length) buffer else buffer.copyOf(filled)
        digest.update(data)
        position += filled
        return data
    }

    private fun MessageDigest.copy() = clone() as MessageDigest
}
