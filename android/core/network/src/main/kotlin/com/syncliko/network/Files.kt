package com.syncliko.network

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeoutOrNull
import java.io.Closeable
import java.io.IOException
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicLong

/** A file to send, already open. It's read on a background thread, and closed once the transfer is over. */
interface FileSource : Closeable {
    val name: String
    val mime: String
    /** Null if there's no telling; then it's read to its end. */
    val size: Long?

    /** Reads up to [length] bytes at [position] into the beginning of [buffer]. Returns how many, or -1 at the end of the file. */
    fun read(position: Long, buffer: ByteArray, length: Int): Int
}

/** Where received files go. Called on background threads; anything may throw, and then the transfer fails. */
interface FileSinks {
    fun freeBytes(): Long
    /** Starts a file that isn't visible to the user yet. [name] is safe to use as a file name, but may be taken. */
    fun create(name: String, mime: String, size: Long?): FileSink
}

/** One file being received. It ends with [commit] or [discard]; a [commit] that failed is followed by [discard]. */
interface FileSink {
    fun write(data: ByteArray)
    /** Puts the complete file in its place and returns where that is (a path or a content URI). */
    fun commit(): String
    fun discard()
}

/** A file on its way, as the user sees it. */
data class Transfer(
    val id: String,
    val peer: Id,
    val name: String,
    val size: Long?,
    /** Confirmed by the other side when sending, written when receiving. */
    val bytes: Long,
    val sending: Boolean,
    val state: State,
) {
    sealed interface State {
        /** For its turn or for a connection. It goes on by itself. */
        data object Waiting : State
        /** From a limited device: needs an OK, [Node.allowFile]. */
        data object Asking : State
        data object Moving : State
        /** [location] is what [FileSink.commit] returned; null for a file we sent. */
        data class Done(val location: String?) : State
        data class Failed(val why: Failure) : State
    }

    enum class Failure { CANCELLED, /** On the receiving side. */ NO_SPACE, UNREADABLE, /** What arrived isn't what was sent. */ DAMAGED, FAILED }

    val isOver: Boolean get() = state is State.Done || state is State.Failed
}

private class TransferFailed(val why: Transfer.Failure, /** The other side knows already. */ val told: Boolean = false) : IOException(why.name)

/**
 * The files to and from one device (v1 §7). They outlive its connections. Everything here runs in the node's own order;
 * each file has a job besides, so that slow storage holds up nothing else. It speaks
 * through [report], from its own thread, and the node hands that back to [reported]; what happens at once goes to [emit].
 */
internal class Files(
    private val peer: Id,
    private val sinks: FileSinks,
    private val scope: CoroutineScope,
    private val emit: (Transfer) -> Unit,
    /** Syncing is paused here: no new file starts meanwhile, one that has begun is finished. */
    private val isPaused: () -> Boolean = { false },
    private val report: (Transfer) -> Unit,
) {
    private class Sending(val transfer: Transfer, val source: FileSource) {
        /** While it's offered or moving on a connection. */
        var inbox: Channel<Header>? = null
        var hasBegun = false
        /** The job of an earlier connection may still be reading. */
        val turn = Mutex()
    }
    private class Arrival(val transfer: Transfer) {
        /** Pieces of the file, and every connection it goes on over. */
        val inbox = Channel<Any>(Channel.UNLIMITED)
        /** Bytes in [inbox]. */
        val waiting = AtomicLong()
    }

    private val queue = ArrayDeque<Sending>()
    private val incoming = mutableMapOf<String, Arrival>()
    private val held = mutableMapOf<String, FileOffer>()
    /** Those of [held] the user wants, but the sender wasn't there to be told. It offers them again. */
    private val allowed = mutableSetOf<String>()
    /** Offers that wait until syncing is resumed. On a new connection they are made again. */
    private val postponed = mutableMapOf<String, FileOffer>()
    private val finished = ArrayDeque<String>()
    /** Files the user didn't want, while the sender was away and couldn't be told. */
    private val unwanted = ArrayDeque<String>()

    /** Something is waiting for a connection or using one. */
    val isBusy: Boolean get() = queue.isNotEmpty() || incoming.isNotEmpty()

    fun send(source: FileSource, wire: Wire?): String {
        val transfer = Transfer(b64(randomBytes(16)), peer, source.name, source.size, 0, true, Transfer.State.Waiting)
        emit(transfer)
        queue += Sending(transfer, source)
        wire?.let(::next)
        return transfer.id
    }

    /** Offers the first file in the queue, unless one is on its way. */
    private fun next(wire: Wire) {
        val s = queue.firstOrNull()?.takeIf { it.inbox == null && (it.hasBegun || !isPaused()) } ?: return
        s.hasBegun = true
        // There are never more answers on their way than pieces, and those are few.
        val inbox = Channel<Header>(ANSWERS).also { s.inbox = it }
        wire.send(FileOffer(s.transfer.id, s.source.mime, s.source.name, s.source.size))
        scope.launch(Dispatchers.IO) { s.turn.withLock { sendFile(s.transfer, s.source, inbox, wire) } }
    }

    fun attached(wire: Wire) { detached(); next(wire) }
    fun detached() { postponed.clear(); queue.forEach { it.inbox?.close(); it.inbox = null } }

    /** Syncing goes on here. */
    fun resumed(wire: Wire) {
        postponed.values.toList().also { postponed.clear() }.forEach { accept(it, wire) }
        next(wire)
    }

    /** What a job says about its file. False if that's old news. */
    fun reported(t: Transfer, wire: Wire?): Boolean {
        if (if (t.sending) queue.none { it.transfer.id == t.id } else t.id !in incoming) return false
        if (!t.isOver) return true
        if (t.sending) {
            // If it was offered once more in the meantime, a second job is waiting for an answer that won't come.
            queue.firstOrNull { it.transfer.id == t.id }?.let { queue.remove(it); it.inbox?.close() }
            wire?.let(::next)
        } else {
            val arrival = incoming.remove(t.id)
            val isDone = t.state is Transfer.State.Done
            if (isDone) finished.addLimited(t.id)
            // Offered again over a new connection while the file was being put in its place: the job didn't look any more.
            while (true) (arrival?.inbox?.tryReceive()?.getOrNull() ?: break).let { if (it is Wire) it.send(if (isDone) FileDone(t.id) else FileCancel(t.id, "failed")) }
        }
        return true
    }

    private fun ArrayDeque<String>.addLimited(id: String) { add(id); if (size > 64) removeFirst() }

    /** False if there's no such file. */
    fun cancel(id: String, wire: Wire?): Boolean {
        val sending = queue.firstOrNull { it.transfer.id == id }
        val arrival = incoming.remove(id)
        val offer = held.remove(id)
        allowed -= id
        val transfer = offer?.let(::asking) ?: sending?.transfer ?: arrival?.transfer ?: return false
        if (wire == null && (offer != null || arrival != null)) unwanted.addLimited(id)
        arrival?.inbox?.close()
        if (sending != null) {
            queue.remove(sending)
            sending.inbox?.close()
            scope.launch(Dispatchers.IO) { sending.turn.withLock { runCatching { sending.source.close() } } }
        }
        emit(transfer.copy(state = Transfer.State.Failed(Transfer.Failure.CANCELLED)))
        wire?.send(FileCancel(id, "cancelled"))
        wire?.let(::next)
        return true
    }

    /** The device is out: nothing of this goes on. */
    fun cancelAll() = (queue.map { it.transfer.id } + incoming.keys + held.keys).forEach { cancel(it, null) }

    private fun asking(o: FileOffer) = Transfer(o.id, peer, safeName(o.name), o.size, 0, false, Transfer.State.Asking)

    /** [trusted]: files may come without asking. */
    fun received(message: Message, wire: Wire, trusted: Boolean) {
        when (val h = message.header) {
            is FileOffer -> when {
                h.id in finished -> wire.send(FileDone(h.id))
                h.id in unwanted -> wire.send(FileCancel(h.id, "cancelled"))
                h.id.length !in 1..64 || (h.size ?: 0) < 0 || incoming.size >= 4 && h.id !in incoming -> wire.send(FileCancel(h.id, "failed"))
                h.id in incoming || trusted && !isPaused() -> accept(h, wire)
                allowed.remove(h.id) -> { held -= h.id; accept(h, wire) }
                trusted -> if (postponed.size < 4) postponed[h.id] = h else wire.send(FileCancel(h.id, "failed"))
                held.size >= 4 && h.id !in held -> wire.send(FileCancel(h.id, "failed"))
                else -> if (held.put(h.id, h) == null) emit(asking(h))
            }
            is FileAccept -> toSender(h.id, h)
            is FileProgress -> toSender(h.id, h)
            is FileDone -> toSender(h.id, h)
            is FileCancel -> if (!toSender(h.id, h) && postponed.remove(h.id) == null) incoming[h.id]?.inbox?.trySend(message) ?: held.remove(h.id)?.let {
                allowed -= h.id
                emit(asking(it).copy(state = Transfer.State.Failed(failure(h.reason))))
            }
            is FileChunk, is FileEnd -> incoming[idOf(h)]?.let { a ->
                // Somebody who doesn't wait for our confirmations would fill the memory if the storage is slow.
                if (a.waiting.addAndGet(PIECE_BYTES + message.payload.size) <= 4 * WINDOW) a.inbox.trySend(message)
                else if (a.inbox.close(TransferFailed(Transfer.Failure.FAILED, told = true))) wire.send(FileCancel(a.transfer.id, "failed"))
            }
            else -> Unit
        }
    }

    private fun idOf(h: Header) = if (h is FileChunk) h.id else (h as? FileEnd)?.id

    private fun toSender(id: String, h: Header) = queue.firstOrNull { it.transfer.id == id }?.inbox?.trySend(h)?.isSuccess == true

    /** Without a connection it's taken as soon as the sender is back. */
    fun allow(id: String, wire: Wire?) {
        if (wire == null) { if (id in held) allowed += id } else held.remove(id)?.let { accept(it, wire) }
    }

    private fun accept(offer: FileOffer, wire: Wire) {
        val arrival = incoming.getOrPut(offer.id) {
            Arrival(asking(offer).copy(state = Transfer.State.Moving)).also { a -> scope.launch(Dispatchers.IO) { receiveFile(a.transfer, offer.mime, a.inbox, a.waiting) } }
        }
        arrival.inbox.trySend(wire)
    }

    private suspend fun sendFile(started: Transfer, source: FileSource, inbox: Channel<Header>, wire: Wire) {
        var t = started
        var paused = false
        try {
            paused = !move(source, inbox, wire, t.id) { bytes -> t = t.copy(bytes = bytes, state = Transfer.State.Moving); report(t) }
            // Without a connection it's offered again on the next one.
            if (paused) return
            t = t.copy(bytes = t.size ?: t.bytes, state = Transfer.State.Done(null))
        } catch (e: IOException) {
            val failed = e as? TransferFailed
            if (failed?.told != true) wire.send(FileCancel(t.id, "failed"))
            t = t.copy(state = Transfer.State.Failed(failed?.why ?: Transfer.Failure.UNREADABLE))
        } catch (e: RuntimeException) {
            if (e is CancellationException) throw e
            // The app behind a content URI may throw anything.
            wire.send(FileCancel(t.id, "failed"))
            t = t.copy(state = Transfer.State.Failed(Transfer.Failure.UNREADABLE))
        } finally {
            if (!paused) runCatching { source.close() }
        }
        report(t)
    }

    /** False if the connection ended first. */
    private suspend fun move(source: FileSource, inbox: Channel<Header>, wire: Wire, id: String, progress: (Long) -> Unit): Boolean {
        /** The next answer that says something new: null at the end of the connection or if the user cancelled. */
        suspend fun answer(): Header? = inbox.receiveCatching().getOrNull()?.also { if (it is FileCancel) throw TransferFailed(failure(it.reason), told = true) }
        var offset: Long
        while (true) when (val a = answer()) {
            is FileAccept -> { offset = a.offset; break }
            is FileDone -> return true
            null -> return false
            else -> Unit
        }
        if (offset < 0 || source.size?.let { offset > it } == true) throw TransferFailed(Transfer.Failure.FAILED)
        val hash = MessageDigest.getInstance("SHA-256")
        val buffer = ByteArray(Protocol.CHUNK_SIZE)
        var at = 0L
        while (at < offset) {
            val n = source.read(at, buffer, minOf(offset - at, buffer.size.toLong()).toInt())
            if (n <= 0) throw TransferFailed(Transfer.Failure.UNREADABLE)
            hash.update(buffer, 0, n)
            at += n
        }
        var confirmed = offset
        var ended = false
        progress(offset)
        while (true) {
            while (!ended && offset - confirmed < WINDOW) {
                val n = source.read(offset, buffer, buffer.size)
                try {
                    if (n <= 0) {
                        ended = true
                        wire.sendFilePart(FileEnd(id, hex(hash.digest()), offset))
                    } else {
                        hash.update(buffer, 0, n)
                        wire.sendFilePart(FileChunk(id, offset), buffer.copyOf(n))
                        offset += n
                    }
                } catch (_: CancellationException) {
                    currentCoroutineContext().ensureActive()
                    return false // it was the connection
                }
            }
            when (val a = answer()) {
                is FileProgress -> { confirmed = a.offset.coerceIn(confirmed, offset); progress(confirmed) }
                is FileDone -> return true
                null -> return false
                else -> Unit
            }
        }
    }

    private suspend fun receiveFile(started: Transfer, mime: String, inbox: Channel<Any>, waiting: AtomicLong) {
        var t = started
        var wire: Wire? = null
        var sink: FileSink? = null
        try {
            if ((t.size ?: 0) > sinks.freeBytes()) throw TransferFailed(Transfer.Failure.NO_SPACE)
            val file = sinks.create(t.name, mime, t.size).also { sink = it }
            val hash = MessageDigest.getInstance("SHA-256")
            var location: String? = null
            while (location == null) {
                // A sender that doesn't come back within a day has given up. A closed inbox: cancelled here.
                val m = withTimeoutOrNull(DAY_MS) { inbox.receiveCatching().run { getOrNull() ?: throw exceptionOrNull() ?: TransferFailed(Transfer.Failure.CANCELLED, told = true) } }
                    ?: throw TransferFailed(Transfer.Failure.FAILED)
                if (m is Wire) {
                    wire = m
                    m.send(FileAccept(t.id, t.bytes))
                    report(t)
                    continue
                }
                val message = m as Message
                if (message.header is FileChunk) waiting.addAndGet(-PIECE_BYTES - message.payload.size)
                when (val h = message.header) {
                    // A piece from before a reconnect; what's missing comes again.
                    is FileChunk -> if (h.offset == t.bytes) {
                        val data = message.payload
                        if (t.size?.let { t.bytes + data.size > it } == true) throw TransferFailed(Transfer.Failure.FAILED)
                        file.write(data)
                        hash.update(data)
                        t = t.copy(bytes = t.bytes + data.size)
                        wire?.send(FileProgress(t.id, t.bytes))
                        report(t)
                    }
                    is FileEnd -> {
                        if (h.size != t.bytes || h.sha256 != hex(hash.digest())) throw TransferFailed(Transfer.Failure.DAMAGED)
                        location = file.commit()
                    }
                    is FileCancel -> throw TransferFailed(failure(h.reason), told = true)
                    else -> Unit
                }
            }
            sink = null
            wire?.send(FileDone(t.id))
            t = t.copy(state = Transfer.State.Done(location))
        } catch (e: Exception) {
            if (e is CancellationException) throw e
            val why = (e as? TransferFailed)?.why
                ?: if (generateSequence<Throwable>(e) { it.cause }.any { "ENOSPC" in it.message.orEmpty() || "No space left" in it.message.orEmpty() }) Transfer.Failure.NO_SPACE else Transfer.Failure.FAILED
            // If it failed before it was accepted, the connection to say so on is still in the inbox.
            val to = wire ?: inbox.tryReceive().getOrNull() as? Wire
            if ((e as? TransferFailed)?.told != true) to?.send(FileCancel(t.id, if (why == Transfer.Failure.NO_SPACE) "noSpace" else "failed"))
            t = t.copy(state = Transfer.State.Failed(why))
        } finally {
            sink?.let { runCatching { it.discard() } }
        }
        report(t)
    }

    private companion object {
        /** How far a sender runs ahead of what is confirmed, so that a clip or a pong never waits behind more. */
        const val WINDOW = 2L * 1_048_576
        const val DAY_MS = 86_400_000L
        const val ANSWERS = 256
        /** About what a piece takes besides its content. */
        const val PIECE_BYTES = 256L

        fun failure(reason: String) = when (reason) { "cancelled" -> Transfer.Failure.CANCELLED; "noSpace" -> Transfer.Failure.NO_SPACE; else -> Transfer.Failure.FAILED }
    }
}

/** A name from another device as a file name here: no path, nothing a system would act on. At most 200 bytes, with its extension. */
internal fun safeName(name: String): String {
    val clean = name.encodeToByteArray().decodeToString().map { if (it.isISOControl() || it in "/\\<>:\"|?*") '_' else it }.joinToString("")
        .trimStart('.', ' ').trimEnd('.', ' ')
    if (clean.isEmpty()) return "file"
    val stem = clean.substringBefore('.').uppercase()
    val isDevice = stem in setOf("CON", "PRN", "AUX", "NUL") || stem.length == 4 && (stem.startsWith("COM") || stem.startsWith("LPT")) && stem[3] in '0'..'9'
    val safe = if (isDevice) "_$clean" else clean
    val dot = safe.lastIndexOf('.').takeIf { it > 0 && safe.length - it <= 20 } ?: safe.length
    val extension = safe.substring(dot)
    var end = dot
    while ((safe.substring(0, end) + extension).encodeToByteArray().size > 200) end -= if (end > 1 && safe[end - 1].isLowSurrogate()) 2 else 1
    return safe.substring(0, end) + extension
}
