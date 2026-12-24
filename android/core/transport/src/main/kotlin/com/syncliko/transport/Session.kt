package com.syncliko.transport

import com.syncliko.protocol.Ack
import com.syncliko.protocol.Clip
import com.syncliko.protocol.ClipAssembler
import com.syncliko.protocol.ClipAssemblyException
import com.syncliko.protocol.Frame
import com.syncliko.protocol.Message
import com.syncliko.protocol.Ping
import com.syncliko.protocol.ProtocolError
import com.syncliko.protocol.SynclikoProtocol
import com.syncliko.protocol.UnknownFrameTypeException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.selects.select
import kotlinx.coroutines.withTimeoutOrNull
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.FilterInputStream
import java.io.InputStream
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import javax.net.ssl.SSLSocket

/**
 * One established TLS connection: framing, clip reassembly, ping/pong and acks.
 * Higher-level events arrive on [events]; the channel closes when the connection ends.
 */
class Session(
    private val socket: SSLSocket,
    scope: CoroutineScope,
    /** Monotonic clock that keeps counting in deep sleep (Android: SystemClock.elapsedRealtime). */
    private val clock: () -> Long = System::currentTimeMillis,
    /** Called for every incoming frame (e.g. to hold a short wake lock while data arrives). */
    private val onFrame: () -> Unit = {},
) {
    sealed interface Event {
        data class Received(val message: Message) : Event
        data class ClipReceived(val clip: Clip) : Event
        data class Closed(val reason: String?) : Event
    }

    val host: String = socket.inetAddress.hostAddress
    private val output = BufferedOutputStream(socket.outputStream, 64 * 1024)
    private val input = DataInputStream(BufferedInputStream(Listener(socket.inputStream), 64 * 1024))
    private val closed = AtomicBoolean(false)
    private val channel = Channel<Event>(Channel.UNLIMITED)
    private val assembler = ClipAssembler()

    private sealed interface Outgoing {
        class Control(val bytes: ByteArray) : Outgoing
        class Content(val clip: Clip) : Outgoing
        class FileData(val message: Message) : Outgoing
    }

    private val outgoing = Channel<Outgoing>(Channel.UNLIMITED)
    /** Pieces of a file. They go only when there's nothing else to send. */
    private val fileData = Channel<Outgoing.FileData>(Channel.UNLIMITED)
    private val reader: Job
    private val writer: Job
    private val pinger: Job

    private val acks = AckWatch()
    /** When the write in progress started; 0 while none is. A write that hangs means the link is gone. */
    @Volatile private var writingSince = 0L
    @Volatile internal var lastWrittenAt = 0L
        private set
    @Volatile private var writingBigClip = false
    @Volatile private var fileWrittenAt: Long? = null
    private val pendingPong = AtomicReference<CompletableDeferred<Unit>?>(null)

    /** Counts bytes, not frames: over a slow link a single chunk can take longer than anyone here is ready to wait. */
    @Volatile var lastReceivedAt: Long = clock()
        private set

    private inner class Listener(stream: InputStream) : FilterInputStream(stream) {
        override fun read(): Int = super.read().also { if (it >= 0) lastReceivedAt = clock() }
        override fun read(b: ByteArray, off: Int, len: Int): Int = super.read(b, off, len).also { if (it > 0) lastReceivedAt = clock() }
    }

    val events: Flow<Event> = channel.receiveAsFlow()
    val isOpen: Boolean get() = !closed.get()

    init {
        // Created first and started together below: the peer may hang up at once, and close() needs all of them.
        reader = scope.launch(Dispatchers.IO, CoroutineStart.LAZY) { readLoop() }
        writer = scope.launch(Dispatchers.IO, CoroutineStart.LAZY) {
            try {
                writeLoop()
            } catch (e: Exception) {
                // A refused certificate breaks the write too, but only the reader hears why. Let it speak first.
                delay(500)
                close(e.message ?: "write failed")
            }
        }
        pinger = scope.launch(Dispatchers.IO, CoroutineStart.LAZY) {
            var sinceLastPing = 0L
            while (isActive && isOpen) {
                delay(5_000)
                sinceLastPing += 5_000
                if (sinceLastPing >= SynclikoProtocol.PING_INTERVAL_MS) {
                    sinceLastPing = 0
                    send(Message.PingMsg(Ping(System.currentTimeMillis())))
                }
                val now = clock()
                if (acks.isOverdue(now, lastReceivedAt)) close("ack timeout")
                if (writingSince.let { it != 0L && now - it > WRITE_STALL_MS }) close("write stalled")
            }
        }
        reader.start()
        writer.start()
        pinger.start()
    }

    /**
     * Writes messages in order, and big clips chunk by chunk between them, so pongs and acks don't wait behind
     * 20 MB. Only the newest copy matters: any newer clip takes the place of a big one still on its way. Files are last.
     */
    private suspend fun writeLoop() {
        var big: Clip? = null
        var next = 0
        while (true) {
            writingBigClip = big != null
            // Queued messages first; with none, the next chunk of the big clip, then of a file; with nothing at all, wait.
            var item = outgoing.tryReceive().getOrNull()
            if (item == null && big == null) item = fileData.tryReceive().getOrNull() ?: flushAndWait() ?: return
            when (item) {
                is Outgoing.Control -> write(item.bytes)
                is Outgoing.FileData -> {
                    write(SynclikoProtocol.encode(item.message).encode())
                    fileWrittenAt = clock()
                }
                is Outgoing.Content -> if (item.clip.messageCount() == 1) {
                    big = null
                    expectAck(item.clip)
                    write(SynclikoProtocol.encode(item.clip.message(0)).encode())
                } else {
                    big = item.clip
                    next = 0
                }
                null -> {
                    val clip = big ?: continue
                    val last = next == clip.messageCount() - 1
                    if (last) expectAck(clip) // before writing it: the ack can be faster than the next line
                    write(SynclikoProtocol.encode(clip.message(next++)).encode())
                    if (last) big = null
                }
            }
        }
    }

    private suspend fun flushAndWait(): Outgoing? {
        guarded { output.flush() }
        return select {
            outgoing.onReceiveCatching { it.getOrNull() }
            fileData.onReceiveCatching { it.getOrNull() }
        }
    }

    private fun write(bytes: ByteArray) = guarded { output.write(bytes) }

    private inline fun guarded(block: () -> Unit) {
        writingSince = clock()
        block()
        writingSince = 0
        lastWrittenAt = clock()
    }

    /** What the system buffered for sending (a few MB at most) may still be on its way at a slow link's speed. */
    private fun expectAck(clip: Clip) {
        acks.expect(clip.id, clock(), minOf(clip.content.size, 4 * 1_048_576) / SLOWEST_LINK_BYTES_PER_MS)
    }

    /** Queues a message; safe from any thread, including Android's main thread. Returns false if closed. */
    fun send(message: Message): Boolean =
        isOpen && outgoing.trySend(Outgoing.Control(SynclikoProtocol.encode(message).encode())).isSuccess

    fun send(clip: Clip): Boolean = isOpen && outgoing.trySend(Outgoing.Content(clip)).isSuccess

    /** Queues a fileChunk or fileEnd. They keep their order, but everything else overtakes them. */
    internal fun sendFileData(message: Message) { fileData.trySend(Outgoing.FileData(message)) }

    /** Forgets what [sendFileData] queued and wasn't written yet. Only one file is on its way at a time. */
    internal fun dropFileData() {
        do { val dropped = fileData.tryReceive() } while (dropped.isSuccess)
    }

    /**
     * Checks the connection is really alive (after sleep, a Wi-Fi roam, …): sends a ping and waits for
     * the pong. Closes the session and returns false if nothing at all moves in time. Overlapping probes share a
     * pong, and one that is only late behind a big clip or a file doesn't count against the connection.
     */
    suspend fun probe(timeoutMs: Long = 3_000): Boolean {
        if (!isOpen) return false
        val startedAt = clock()
        val pong = pendingPong.updateAndGet { it ?: CompletableDeferred() }!!
        if (!send(Message.PingMsg(Ping(System.currentTimeMillis())))) return false
        val answered = withTimeoutOrNull(timeoutMs) {
            pong.join() // completes on the pong, or cancelled when the session closes
            !pong.isCancelled
        } == true
        pendingPong.compareAndSet(pong, null)
        val busy = writingBigClip || fileWrittenAt.let { it != null && startedAt - it < WRITE_STALL_MS }
        val ok = isOpen && (answered || lastReceivedAt > startedAt || (busy && lastWrittenAt >= startedAt))
        if (!ok) close("no pong (stale connection)")
        return ok
    }

    /** Returns at once, so it can be called from any thread. */
    fun close(reason: String? = null) {
        if (!closed.compareAndSet(false, true)) return
        // Hanging up includes a goodbye, which waits for the write in progress. On a dead connection that one is stuck
        // for many minutes; then there's nobody to say goodbye to. Not in `scope`: that one may be cancelled already.
        CoroutineScope(Dispatchers.IO).launch {
            runCatching {
                if (writingSince != 0L) socket.setSoLinger(true, 0)
                socket.close()
            }
        }
        outgoing.close()
        fileData.cancel()
        pinger.cancel()
        pendingPong.getAndSet(null)?.cancel()
        channel.trySend(Event.Closed(reason))
        channel.close()
    }

    private fun readLoop() {
        try {
            while (isOpen) {
                val frame = Frame.read(input)
                onFrame()
                val message = try {
                    SynclikoProtocol.decode(frame)
                } catch (e: UnknownFrameTypeException) {
                    trySendError(ProtocolError.Code.UNKNOWN_TYPE, e.message ?: "")
                    continue
                } catch (e: Exception) {
                    trySendError(ProtocolError.Code.BAD_FRAME, e.message ?: "")
                    continue
                }
                handle(message)
            }
        } catch (e: Exception) {
            close(if (closed.get()) null else (e.message ?: e.javaClass.simpleName))
        } catch (e: OutOfMemoryError) {
            // A clip too big for what's left of the heap: drop the connection, not the app.
            close("out of memory")
        }
    }

    private fun handle(message: Message) {
        when (message) {
            is Message.PingMsg -> send(Message.PongMsg(message.ping))
            is Message.PongMsg -> pendingPong.getAndSet(null)?.complete(Unit)
            is Message.AckMsg -> {
                acks.arrived(message.ack.id)
                channel.trySend(Event.Received(message))
            }
            is Message.ClipMsg -> reassemble { assembler.begin(message.header, message.data) }
            is Message.ClipChunkMsg -> reassemble { assembler.append(message.chunk, message.data) }
            else -> channel.trySend(Event.Received(message))
        }
    }

    private fun reassemble(step: () -> Clip?) {
        try {
            val clip = step() ?: return
            send(Message.AckMsg(Ack(clip.id)))
            channel.trySend(Event.ClipReceived(clip))
        } catch (e: ClipAssemblyException) {
            trySendError(ProtocolError.Code.HASH_MISMATCH, e.message ?: "")
        } catch (e: IllegalArgumentException) {
            trySendError(ProtocolError.Code.BAD_FRAME, e.message ?: "")
        }
    }

    private fun trySendError(code: ProtocolError.Code, text: String) {
        send(Message.ErrorMsg(ProtocolError(code, text)))
    }

    private companion object {
        const val WRITE_STALL_MS = 30_000L
        /** 50 KB/s: a clip that moves slower than this isn't going to make it anyway. */
        const val SLOWEST_LINK_BYTES_PER_MS = 50
    }
}

/** Clips on their way to being acknowledged, and when to give up on the connection for it. */
internal class AckWatch {
    private class Deadline(val usual: Long, val last: Long)

    private val deadlines = ConcurrentHashMap<String, Deadline>()

    /** Called once the clip is written, not when it's queued. [transferMs] is how long it may take to get there. */
    fun expect(id: String, now: Long, transferMs: Int) {
        val usual = now + TIMEOUT_MS + transferMs
        deadlines[id] = Deadline(usual, maxOf(usual, now + PATIENCE_MS))
    }

    fun arrived(id: String) { deadlines.remove(id) }

    /** As long as something keeps coming, the ack is only late (behind a file, on a slow link), up to a point. */
    fun isOverdue(now: Long, lastReceivedAt: Long): Boolean =
        deadlines.values.any { now > it.last || (now > it.usual && now - lastReceivedAt > TIMEOUT_MS) }

    private companion object {
        const val TIMEOUT_MS = 15_000L
        const val PATIENCE_MS = 120_000L
    }
}
