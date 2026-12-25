package com.syncliko.network

import com.syncliko.protocol.Frame
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.selects.select
import kotlinx.coroutines.withTimeoutOrNull
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.IOException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/** One connection: a job that reads frames, and one that writes them with small messages first, then clips, then files. */
internal class Wire(
    private val secured: Secured,
    private val scope: CoroutineScope,
    private val clock: () -> Long,
    /** Called for every incoming frame, for instance to hold a short wake lock while data arrives. */
    private val onFrame: () -> Unit,
    /** Called in order. The next frame isn't read before it returns, so whoever sends faster than we work has to wait. */
    private val received: suspend (Message) -> Unit,
    /** Called once, with the reason. */
    private val closed: (String) -> Unit,
) {
    private sealed interface Out {
        class Plain(val message: Message) : Out
        /** A clip whose `age` is filled in when it's written. [at] is when it was copied. */
        class Copy(val header: ClipHeader, val content: ByteArray, val at: Long) : Out
        data object Close : Out
    }

    private val control = Channel<Out>(Channel.UNLIMITED)
    /** How many wait in [control]. */
    private val waiting = AtomicInteger()
    private val clips = Channel<Message>(2)
    private val files = Channel<Message>(2)
    /** When the write in progress started; 0 while none is. */
    @Volatile private var writingSince = 0L
    @Volatile private var isClosing = false
    private val ended = AtomicBoolean()

    /** When the last frame came. */
    @Volatile var heard = clock()
        private set

    private val reader: Job = scope.launch(Dispatchers.IO, CoroutineStart.LAZY) {
        val why = try { read() } catch (e: Exception) { e.message ?: e.javaClass.simpleName } catch (_: OutOfMemoryError) { "out of memory" }
        end(why)
    }
    private val writer: Job = scope.launch(Dispatchers.IO, CoroutineStart.LAZY) {
        try {
            write()
            // Whoever hangs up with something still unread cuts off its own last words, so the other side goes first.
            withTimeoutOrNull(1_000) { reader.join() }
        } catch (e: Exception) { // Android's TLS doesn't throw only what it should
            if (e is CancellationException) throw e
            // The reader hears the reason, for instance a refused certificate. It isn't kept waiting long.
            withTimeoutOrNull(500) { reader.join() }
        } finally {
            end("closed here")
            runCatching { secured.tls.close() }
        }
    }

    init {
        reader.start()
        writer.start()
    }

    private fun end(why: String) {
        secured.abort()
        // Not close(): whoever waits to send a piece of a file has to hear of it.
        clips.cancel()
        files.cancel()
        if (!ended.compareAndSet(false, true)) return
        closed(why)
        control.trySend(Out.Close)
    }

    fun send(header: Header, payload: ByteArray = Frame.EMPTY) = send(Message(header, payload))
    fun send(message: Message) = queue(Out.Plain(message))
    fun send(header: ClipHeader, content: ByteArray, copiedAt: Long) = queue(Out.Copy(header, content, copiedAt))
    fun fail(code: String, message: String) = send(ErrorMessage(code, message))

    /** Whoever asks and asks but never reads the answers would fill the memory with them. */
    private fun queue(out: Out) {
        if (waiting.incrementAndGet() > MAX_WAITING) end("the other side doesn't listen") else control.trySend(out)
    }

    /** Waits for its turn. Throws a CancellationException when the connection ends. */
    suspend fun sendClipChunk(chunk: ClipChunk, data: ByteArray) = clips.send(Message(chunk, data))
    /** Like [sendClipChunk]. */
    suspend fun sendFilePart(part: Header, data: ByteArray = Frame.EMPTY) = files.send(Message(part, data))

    /** Hangs up once everything queued is written, or after [LINGER_MS]: a peer that doesn't read would hold two threads for ever. */
    fun close() {
        if (isClosing) return
        isClosing = true
        queue(Out.Close)
        scope.launch {
            if (withTimeoutOrNull(LINGER_MS) { writer.join() } == null) secured.abort()
        }
    }

    /** Hangs up now, whatever is under way. */
    fun abort() { isClosing = true; secured.abort() }

    suspend fun join() = writer.join()

    /** A write that doesn't get anywhere means that the link is gone. */
    fun isStuck(now: Long) = writingSince.let { it != 0L && now - it > 30_000 }

    private suspend fun read(): String {
        val input = DataInputStream(BufferedInputStream(secured.tls.inputStream, 64 * 1024))
        while (true) {
            val frame = Frame.read(input)
            heard = clock()
            if (isClosing) continue
            onFrame()
            val message = try { Message.decode(frame) } catch (e: BadMessage) { fail(e.code, e.message.orEmpty()); continue }
            if (message.header is Ping) send(Pong(message.header.t)) else received(message)
        }
    }

    private suspend fun write() {
        val output = BufferedOutputStream(secured.tls.outputStream, 64 * 1024)
        while (true) {
            val next = control.tryReceive().getOrNull()?.also { waiting.decrementAndGet() } ?: run {
                guarded { output.flush() }
                // The first one that has something, in this order.
                select {
                    control.onReceive { waiting.decrementAndGet(); it }
                    clips.onReceive { Out.Plain(it) }
                    files.onReceive { Out.Plain(it) }
                }
            }
            val message = when (next) {
                is Out.Plain -> next.message
                is Out.Copy -> Message(
                    next.header.copy(age = maxOf(0, clock() - next.at)),
                    // Anything bigger is only announced; whoever lacks it asks for it.
                    if (next.content.size <= Protocol.CHUNK_SIZE) next.content else Frame.EMPTY,
                )
                Out.Close -> return guarded { output.flush() }
            }
            guarded { output.write(message.encode().encode()) }
        }
    }

    private inline fun guarded(block: () -> Unit) {
        writingSince = maxOf(1, clock())
        block()
        writingSince = 0
    }

    internal companion object {
        /** More than all the statements there can be in a few networks. */
        const val MAX_WAITING = 10_000
        const val LINGER_MS = 10_000L
    }
}
