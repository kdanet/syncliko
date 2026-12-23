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
import kotlinx.coroutines.withTimeoutOrNull
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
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
    private val input = DataInputStream(BufferedInputStream(socket.inputStream, 64 * 1024))
    private val closed = AtomicBoolean(false)
    private val channel = Channel<Event>(Channel.UNLIMITED)
    private val assembler = ClipAssembler()

    private sealed interface Outgoing {
        class Control(val bytes: ByteArray) : Outgoing
        class Content(val clip: Clip) : Outgoing
    }

    private val outgoing = Channel<Outgoing>(Channel.UNLIMITED)
    private val reader: Job
    private val writer: Job
    private val pinger: Job

    /** Clip id → when to give up on its ack. Set once the clip is written, not when it's queued. */
    private val ackDeadlines = ConcurrentHashMap<String, Long>()
    /** When the write in progress started; 0 while none is. A write that hangs means the link is gone. */
    @Volatile private var writingSince = 0L
    @Volatile private var lastWrittenAt = 0L
    @Volatile private var writingBigClip = false
    private val pendingPong = AtomicReference<CompletableDeferred<Unit>?>(null)

    @Volatile var lastReceivedAt: Long = clock()
        private set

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
                if (ackDeadlines.values.any { now > it }) close("ack timeout")
                if (writingSince.let { it != 0L && now - it > WRITE_STALL_MS }) close("write stalled")
            }
        }
        reader.start()
        writer.start()
        pinger.start()
    }

    /**
     * Writes messages in order, and big clips chunk by chunk between them, so pongs and acks don't wait behind
     * 20 MB. Only the newest copy matters: any newer clip takes the place of a big one still on its way.
     */
    private suspend fun writeLoop() {
        var big: Clip? = null
        var next = 0
        while (true) {
            writingBigClip = big != null
            // Queued messages first; with none, the next chunk of the big clip; with neither, wait.
            var item = outgoing.tryReceive().getOrNull()
            if (item == null && big == null) item = flushAndWait() ?: return
            when (item) {
                is Outgoing.Control -> write(item.bytes)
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
        return outgoing.receiveCatching().getOrNull()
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
        ackDeadlines[clip.id] = clock() + ACK_TIMEOUT_MS + minOf(clip.content.size, 4 * 1_048_576) / SLOWEST_LINK_BYTES_PER_MS
    }

    /** Queues a message; safe from any thread, including Android's main thread. Returns false if closed. */
    fun send(message: Message): Boolean =
        isOpen && outgoing.trySend(Outgoing.Control(SynclikoProtocol.encode(message).encode())).isSuccess

    fun send(clip: Clip): Boolean = isOpen && outgoing.trySend(Outgoing.Content(clip)).isSuccess

    /**
     * Checks the connection is really alive (after sleep, a Wi-Fi roam, …): sends a ping and waits for
     * the pong. Closes the session and returns false if nothing at all moves in time. Overlapping probes share a
     * pong, and one that is only late behind a big clip doesn't count against the connection.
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
        val ok = isOpen && (answered || lastReceivedAt > startedAt || (writingBigClip && lastWrittenAt > startedAt))
        if (!ok) close("no pong (stale connection)")
        return ok
    }

    fun close(reason: String? = null) {
        if (!closed.compareAndSet(false, true)) return
        runCatching { socket.close() }
        outgoing.close()
        pinger.cancel()
        pendingPong.getAndSet(null)?.cancel()
        channel.trySend(Event.Closed(reason))
        channel.close()
    }

    private fun readLoop() {
        try {
            while (isOpen) {
                val frame = Frame.read(input)
                lastReceivedAt = clock()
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
                ackDeadlines.remove(message.ack.id)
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
        const val ACK_TIMEOUT_MS = 15_000L
        const val WRITE_STALL_MS = 30_000L
        /** 50 KB/s: a clip that moves slower than this isn't going to make it anyway. */
        const val SLOWEST_LINK_BYTES_PER_MS = 50
    }
}
