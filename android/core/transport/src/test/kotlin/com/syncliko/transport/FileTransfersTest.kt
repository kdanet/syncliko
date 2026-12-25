package com.syncliko.transport

import com.syncliko.protocol.Ack
import com.syncliko.protocol.Clip
import com.syncliko.protocol.ClipAssembler
import com.syncliko.protocol.ClipKind
import com.syncliko.protocol.Endpoint
import com.syncliko.protocol.Feature
import com.syncliko.protocol.FileCancel
import com.syncliko.protocol.FileDone
import com.syncliko.protocol.FileEnd
import com.syncliko.protocol.FileOffer
import com.syncliko.protocol.FilePosition
import com.syncliko.protocol.Frame
import com.syncliko.protocol.Hello
import com.syncliko.protocol.Message
import com.syncliko.protocol.Platform
import com.syncliko.protocol.SynclikoProtocol
import com.syncliko.protocol.SynclikoProtocol.CHUNK_SIZE
import com.syncliko.protocol.SynclikoProtocol.FILE_WINDOW
import com.syncliko.protocol.sha256Hex
import com.syncliko.transport.FileTransfer.Direction
import com.syncliko.transport.FileTransfer.Failure
import com.syncliko.transport.FileTransfer.State
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.net.SocketTimeoutException
import java.nio.file.Files
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import javax.net.ssl.SSLSocket
import kotlin.random.Random
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertTrue

/** The Mac's end of one connection, played step by step. It checks what the protocol promises (PROTOCOL.md §7). */
private class Wire(private val socket: SSLSocket) {
    private val input = DataInputStream(BufferedInputStream(socket.inputStream, 64 * 1024))
    var isHungUp = false
        private set

    fun send(message: Message) = synchronized(this) {
        socket.outputStream.write(SynclikoProtocol.encode(message).encode())
        socket.outputStream.flush()
    }

    fun hello(paused: Boolean? = null, features: List<String>? = listOf(Feature.FILES)) =
        send(Message.HelloMsg(Hello("test", "mac", "Mac", features, paused = paused, platform = Platform.MACOS)))
    fun offer(id: String, size: Long?, name: String = "$id.bin") = send(Message.FileOfferMsg(FileOffer(id, "application/octet-stream", name, size)))
    fun accept(id: String, offset: Long = 0) = send(Message.FileAcceptMsg(FilePosition(id, offset)))
    fun progress(id: String, offset: Long) = send(Message.FileProgressMsg(FilePosition(id, offset)))
    fun chunk(id: String, offset: Long, data: ByteArray) = send(Message.FileChunkMsg(FilePosition(id, offset), data))
    fun end(id: String, content: ByteArray) = send(Message.FileEndMsg(FileEnd(id, content.sha256Hex(), content.size.toLong())))
    fun done(id: String) = send(Message.FileDoneMsg(FileDone(id)))
    fun cancel(id: String, reason: FileCancel.Reason) = send(Message.FileCancelMsg(FileCancel(id, reason)))

    /** The next message that has to do with clips or files. */
    fun read(): Message {
        while (true) when (val m = SynclikoProtocol.decode(Frame.read(input))) {
            is Message.PingMsg -> send(Message.PongMsg(m.ping))
            is Message.HelloMsg, Message.RequestLatest -> Unit
            else -> return m
        }
    }

    inline fun <reified T : Message> expect(): T {
        val m = read()
        return m as? T ?: throw AssertionError("expected ${T::class.simpleName}, got $m")
    }

    fun skipTo(what: (Message) -> Boolean) { while (!what(read())) continue }
    fun expectOffer(id: String) = expect<Message.FileOfferMsg>().offer.also { assertEquals(id, it.id) }
    fun expectAccept(id: String, offset: Long) = assertEquals(FilePosition(id, offset), expect<Message.FileAcceptMsg>().position)
    fun expectCancel(id: String, reason: FileCancel.Reason) = assertEquals(FileCancel(id, reason), expect<Message.FileCancelMsg>().cancel)
    fun expectDone(id: String) = assertEquals(id, expect<Message.FileDoneMsg>().done.id)

    /** Nothing more about files comes for a while. */
    fun expectSilence(ms: Int = 300) {
        socket.soTimeout = ms
        try {
            throw AssertionError("unexpected ${read()}")
        } catch (_: SocketTimeoutException) {
        } finally {
            socket.soTimeout = 0
        }
    }

    /** Receives what's sent, up to [stopAt] bytes or to the end of the file, and confirms every chunk up to [confirmTo]. */
    fun take(id: String, into: ByteArrayOutputStream, stopAt: Long = Long.MAX_VALUE, confirmTo: Long = Long.MAX_VALUE): FileEnd? {
        var confirmed = into.size().toLong()
        while (into.size() < stopAt) when (val m = read()) {
            is Message.FileChunkMsg -> {
                assertEquals(FilePosition(id, into.size().toLong()), m.position)
                assertTrue(m.data.size in 1..CHUNK_SIZE)
                into.write(m.data)
                assertTrue(into.size() - confirmed <= FILE_WINDOW, "ran ${into.size() - confirmed} bytes ahead")
                if (into.size() <= confirmTo) progress(id, into.size().toLong().also { confirmed = it })
            }
            is Message.FileEndMsg -> {
                assertEquals(id, m.end.id)
                assertEquals(into.size().toLong(), m.end.size)
                assertEquals(into.toByteArray().sha256Hex(), m.end.sha256)
                return m.end
            }
            else -> throw AssertionError("unexpected $m")
        }
        return null
    }

    /** Sends [content] from [from] on, as far as the phone's confirmations allow. */
    fun give(id: String, content: ByteArray, from: Int = 0, to: Int = content.size) {
        var sent = from
        var confirmed = from
        while (confirmed < to) {
            while (sent < to && sent + CHUNK_SIZE - confirmed <= FILE_WINDOW) {
                val next = minOf(sent + CHUNK_SIZE, to)
                chunk(id, sent.toLong(), content.copyOfRange(sent, next))
                sent = next
            }
            val position = expect<Message.FileProgressMsg>().position
            assertEquals(id, position.id)
            assertTrue(position.offset in confirmed + 1..sent)
            confirmed = position.offset.toInt()
        }
    }

    fun hangUp() { isHungUp = true; socket.close() }
    /** Listens until the phone hangs up. */
    fun stay() { while (true) read() }
}

/** A file on this disk. */
class DiskSource(val file: File, override val size: Long? = file.length()) : FileSource {
    override val id = UUID.randomUUID().toString().uppercase()
    override val name = file.name
    override val mime = "application/octet-stream"
    private val content = RandomAccessFile(file, "r")
    @Volatile var isClosed = false
    @Volatile var beforeRead: (Long) -> Unit = {}
    override fun read(position: Long, buffer: ByteArray, offset: Int, length: Int): Int {
        beforeRead(position)
        content.seek(position)
        return content.read(buffer, offset, length)
    }
    override fun version() = FileSource.Version(file.length(), file.lastModified())
    override fun close() { isClosed = true; content.close() }
}

class DiskSinks(val folder: File) : FileSinks {
    @Volatile var free = Long.MAX_VALUE
    @Volatile var beforeWrite: () -> Unit = {}
    @Volatile var beforeCommit: () -> Unit = {}
    val names get() = folder.list().orEmpty().sorted()

    override fun freeBytes() = free
    override fun create(offer: FileOffer) = object : FileSink {
        private val partial = File(folder, "${offer.id}.part")
        private val out = partial.outputStream()
        override fun write(data: ByteArray) { beforeWrite(); out.write(data) }
        override fun commit(): String {
            out.close()
            beforeCommit()
            val place = File(folder, offer.name)
            check(partial.renameTo(place))
            return place.path
        }
        override fun discard() { out.close(); partial.delete() }
    }
}

class FileTransfersTest {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val phone = testIdentity("Phone")
    private val hello = Hello("test", "android-1", "Test Phone", platform = Platform.ANDROID)
    private val temp: File = Files.createTempDirectory("syncliko-files").toFile()
    private val sinks = DiskSinks(File(temp, "received").apply { mkdir() })
    private val problems = CopyOnWriteArrayList<Throwable>()
    private val macs = CopyOnWriteArrayList<ScriptedMac>()
    private val connections = AtomicInteger()

    @AfterTest
    fun tearDown() {
        scope.cancel()
        macs.forEach { it.close() }
        temp.deleteRecursively()
        problems.firstOrNull()?.let { throw AssertionError("the Mac saw something wrong: ${it.message}", it) }
    }

    /** A Mac that plays one script per connection, and then listens unless the script hung up. */
    private fun mac(vararg scripts: Wire.() -> Unit) = ScriptedMac(testIdentity("Mac"), { true }) { socket ->
        val script = scripts.getOrNull(connections.getAndIncrement())
        val wire = Wire(socket)
        try {
            if (script == null) throw AssertionError("one connection too many")
            wire.script()
            if (!wire.isHungUp) wire.stay()
        } catch (_: IOException) {
            // the phone hung up
        } catch (e: Throwable) {
            problems += e
            runCatching { wire.stay() } // the phone would only come back again and again
        }
    }.also {
        it.server.receiveBufferSize = 64 * 1024 // so that what the Mac doesn't read stays on the phone
        macs += it
    }

    private fun client(hello: Hello = this.hello, limits: FileLimits = FileLimits()) =
        SyncClient(phone, hello, scope, fileSinks = sinks).also { client ->
            client.queue.limits = limits
            // Connections are lost on purpose here; no need to sit out the backoff.
            scope.launch { client.state.collect { if (it is SyncClient.State.Waiting) client.reconnectNow() } }
        }

    private val SyncClient.queue: FileTransfers get() = files!!
    private fun SyncClient.start(mac: ScriptedMac) = start(mac.target("Mac", "mac"))

    private fun content(size: Int) = Random(size).nextBytes(size)
    private fun source(content: ByteArray, name: String = "f${content.size}.bin", knowsSize: Boolean = true): DiskSource {
        val file = File(temp, name).apply { writeBytes(content) }
        return if (knowsSize) DiskSource(file) else DiskSource(file, null)
    }

    private suspend fun FileTransfers.await(id: String, what: (FileTransfer) -> Boolean): FileTransfer = try {
        withTimeout(20_000) { transfers.first { list -> list.any { it.id == id && what(it) } } }.first { it.id == id }
    } catch (e: Exception) {
        throw AssertionError("$id never got there: ${transfers.value}, ${problems.firstOrNull()}", e)
    }
    private suspend fun FileTransfers.awaitEnd(id: String) = await(id) { it.isOver }
    private suspend fun until(what: () -> Boolean) = withTimeout(10_000) { while (!what()) delay(5) }
    private fun CountDownLatch.go() = check(await(20, TimeUnit.SECONDS)) { "timed out" }

    // Sending

    @Test
    fun sendsFilesOfAnySizeOneAfterAnother() = runBlocking<Unit> {
        val contents = listOf(1_000, 0, CHUNK_SIZE, 60_000_000, 2 * CHUNK_SIZE + 1).map(::content)
        val sources = contents.map { source(it) }
        val received = contents.map { ByteArrayOutputStream(it.size) }
        val client = client()
        client.start(mac({
            hello()
            sources.forEachIndexed { i, source ->
                val offer = expectOffer(source.id)
                assertEquals(contents[i].size.toLong(), offer.size)
                assertEquals(source.name, offer.name)
                if (i == 0) expectSilence() // the others wait for their turn
                accept(offer.id)
                assertEquals(offer.id, take(offer.id, received[i])?.id)
                done(offer.id)
            }
        }))
        sources.forEach { client.queue.send(it) }
        sources.forEach { client.queue.awaitEnd(it.id) }
        val shown = client.queue.transfers.value
        assertEquals(sources.map { it.id }, shown.map { it.id })
        assertTrue(shown.all { it.state == State.Finished(null) && it.direction == Direction.SENDING && it.bytes == it.size })
        contents.zip(received).forEach { (sent, got) -> assertEquals(sent.sha256Hex(), got.toByteArray().sha256Hex()) }
        until { sources.all { it.isClosed } }
    }

    @Test
    fun sendsFilesOfUnknownSize() = runBlocking<Unit> {
        // The last one ends exactly where a chunk does.
        val sources = listOf(0, 300_000, 2 * CHUNK_SIZE).map { source(content(it), knowsSize = false) }
        val client = client()
        client.start(mac({
            hello()
            sources.forEach {
                assertEquals(null, expectOffer(it.id).size)
                accept(it.id)
                val received = ByteArrayOutputStream()
                take(it.id, received)
                assertEquals(it.file.readBytes().sha256Hex(), received.toByteArray().sha256Hex())
                done(it.id)
            }
        }))
        sources.forEach { client.queue.send(it) }
        sources.forEach { assertEquals(State.Finished(null), client.queue.awaitEnd(it.id).state) }
    }

    @Test
    fun neverRunsFurtherAheadThanTheWindow() = runBlocking<Unit> {
        val source = source(content(5_000_000))
        val client = client()
        client.start(mac({
            hello()
            accept(expectOffer(source.id).id)
            val received = ByteArrayOutputStream()
            take(source.id, received, stopAt = FILE_WINDOW.toLong(), confirmTo = 0)
            expectSilence()
            progress(source.id, 4_000_000) // it can't have that yet
            expectSilence()
            progress(source.id, CHUNK_SIZE.toLong())
            assertEquals(FILE_WINDOW.toLong(), expect<Message.FileChunkMsg>().position.offset)
            expectSilence()
            done(source.id)
        }))
        client.queue.send(source)
        client.queue.awaitEnd(source.id)
    }

    /** What's copied meanwhile doesn't wait for the file. */
    @Test
    fun clipsOvertakeAFile() = runBlocking<Unit> {
        val source = source(content(10_000_000))
        val clips = listOf(Clip.text("quick", "android-1"), Clip.make(ClipKind.IMAGE, "image/png", content(3_000_000), "android-1"))
        val client = client()
        val clipsSent = CountDownLatch(1)
        client.start(mac({
            hello()
            accept(expectOffer(source.id).id)
            clipsSent.go() // nothing is read meanwhile, so most of the window is still waiting on the phone
            val file = ByteArrayOutputStream()
            val assembler = ClipAssembler()
            val arrived = ArrayList<String>()
            while (arrived.size < clips.size) when (val m = read()) {
                is Message.ClipMsg -> assembler.begin(m.header, m.data)
                is Message.ClipChunkMsg -> assembler.append(m.chunk, m.data)
                is Message.FileChunkMsg -> { file.write(m.data); null }
                else -> null
            }?.let { arrived += it.id; send(Message.AckMsg(Ack(it.id))) }
            assertEquals(clips.map { it.id }, arrived)
            assertTrue(file.size() < FILE_WINDOW, "clips waited behind ${file.size()} bytes of the file")
            progress(source.id, file.size().toLong())
            take(source.id, file)
            assertEquals(source.file.readBytes().sha256Hex(), file.toByteArray().sha256Hex())
            done(source.id)
        }))
        client.queue.send(source)
        client.queue.await(source.id) { it.state == State.Moving }
        delay(500)
        clips.forEach { assertTrue(client.send(it)) }
        clipsSent.countDown()
        assertEquals(State.Finished(null), client.queue.awaitEnd(source.id).state)
    }

    /** Four ways to lose a connection: the Mac has what we know of, more than that, less, or an odd part of it. */
    @Test
    fun resumesWhereTheMacSays() = runBlocking<Unit> {
        val source = source(content(8_000_000))
        val received = ByteArrayOutputStream()
        val reads = CopyOnWriteArrayList<Long>()
        fun keep(bytes: Int) { val all = received.toByteArray(); received.reset(); received.write(all, 0, bytes) }
        val client = client()
        client.start(mac(
            { hello(); accept(expectOffer(source.id).id); take(source.id, received, stopAt = 4L * CHUNK_SIZE); hangUp() },
            {
                hello(); expectOffer(source.id); accept(source.id, received.size().toLong())
                take(source.id, received, stopAt = 10L * CHUNK_SIZE, confirmTo = 6L * CHUNK_SIZE)
                hangUp()
            },
            {
                hello(); expectOffer(source.id)
                reads.clear()
                accept(source.id, received.size().toLong())
                take(source.id, received, stopAt = 14L * CHUNK_SIZE)
                // It was hashed on the way: resuming at a chunk doesn't read the file from the start.
                assertEquals(10L * CHUNK_SIZE, reads.min())
                keep(5 * CHUNK_SIZE)
                hangUp()
            },
            {
                hello(); expectOffer(source.id); accept(source.id, received.size().toLong())
                take(source.id, received, stopAt = 7L * CHUNK_SIZE)
                keep(1_000_001)
                hangUp()
            },
            { hello(); expectOffer(source.id); accept(source.id, received.size().toLong()); take(source.id, received); hangUp() },
            // Only the answer got lost: nothing is sent again but the end.
            { hello(); expectOffer(source.id); accept(source.id, received.size().toLong()); take(source.id, received); done(source.id) },
        ))
        source.beforeRead = { reads += it }
        client.queue.send(source)
        assertEquals(State.Finished(null), client.queue.awaitEnd(source.id).state)
        assertEquals(source.file.readBytes().sha256Hex(), received.toByteArray().sha256Hex())
        assertEquals(6, connections.get())
    }

    /** A file that waits for the connection looks like that, and keeps its place in the queue. */
    @Test
    fun waitsForTheMacAndGoesOnAfterStopAndStart() = runBlocking<Unit> {
        val first = source(content(3_000_000))
        val second = source(content(10))
        val received = ByteArrayOutputStream()
        val client = client()
        val files = client.files!!
        files.send(first)
        files.send(second)
        assertEquals(State.Waiting, files.await(second.id) { true }.state)
        val mac = mac(
            { hello(); accept(expectOffer(first.id).id); take(first.id, received, stopAt = 1_000_000) },
            {
                hello(); expectOffer(first.id); accept(first.id, received.size().toLong()); take(first.id, received); done(first.id)
                accept(expectOffer(second.id).id); take(second.id, ByteArrayOutputStream()); done(second.id)
            },
        )
        client.start(mac)
        assertEquals(State.Moving, files.await(first.id) { it.bytes >= 1_000_000 }.state)
        client.stop()
        val waiting = files.await(first.id) { it.state == State.Waiting }
        assertTrue(waiting.bytes >= 1_000_000)
        client.start(mac)
        files.awaitEnd(second.id)
        assertEquals(listOf(first.id to State.Finished(null), second.id to State.Finished(null)), files.transfers.value.map { it.id to it.state })
        assertEquals(first.file.readBytes().sha256Hex(), received.toByteArray().sha256Hex())
    }

    @Test
    fun cancellingAMovingFileTellsTheMacAndGoesOnWithTheNext() = runBlocking<Unit> {
        val sources = List(3) { source(content(4_000_000), "$it.bin") }
        val client = client()
        val files = client.files!!
        val cancelled = CountDownLatch(1)
        client.start(mac({
            hello()
            accept(expectOffer(sources[0].id).id)
            cancelled.go() // most of the window hasn't left the phone yet
            var chunks = 0
            var m = read()
            while (m is Message.FileChunkMsg) { chunks++; m = read() }
            assertEquals(FileCancel(sources[0].id, FileCancel.Reason.CANCELLED), assertIs<Message.FileCancelMsg>(m).cancel)
            assertTrue(chunks < FILE_WINDOW / CHUNK_SIZE, "queued chunks of a cancelled file are dropped")
            // The one after it was cancelled while it waited: it's never heard of.
            accept(expectOffer(sources[2].id).id)
            // Late answers about the first one change nothing.
            progress(sources[0].id, 1_000_000)
            accept(sources[0].id)
            done(sources[0].id)
            take(sources[2].id, ByteArrayOutputStream())
            done(sources[2].id)
        }))
        sources.forEach { files.send(it) }
        files.await(sources[0].id) { it.state == State.Moving }
        delay(500)
        files.cancel(sources[1].id)
        files.cancel(sources[0].id)
        until { sources[0].isClosed && sources[1].isClosed }
        cancelled.countDown()
        files.awaitEnd(sources[2].id)
        assertEquals(listOf(sources[2].id), files.transfers.value.map { it.id })
        files.cancel(sources[2].id)
        until { files.transfers.value.isEmpty() }
    }

    /** The Mac holds a part of a file that was cancelled while it was away: it's told before anything else. */
    @Test
    fun cancellingWhileDisconnectedIsSaidOnTheNextConnection() = runBlocking<Unit> {
        val source = source(content(3_000_000))
        val next = source(content(5))
        val client = client()
        val files = client.files!!
        val mac = mac(
            { hello(); accept(expectOffer(source.id).id); take(source.id, ByteArrayOutputStream(), stopAt = 1_000_000) },
            {
                hello(); expectCancel(source.id, FileCancel.Reason.CANCELLED)
                accept(expectOffer(next.id).id); take(next.id, ByteArrayOutputStream()); done(next.id); hangUp()
            },
            { hello(); expectSilence() }, // said once
        )
        client.start(mac)
        files.send(source)
        files.await(source.id) { it.bytes >= 1_000_000 }
        client.stop()
        files.await(source.id) { it.state == State.Waiting }
        files.cancel(source.id)
        files.send(next)
        client.start(mac)
        files.awaitEnd(next.id)
        until { connections.get() == 3 }
        delay(500)
    }

    @Test
    fun theMacCanEndATransfer() = runBlocking<Unit> {
        val (moving, offered, refused) = List(3) { source(content(4_000_000), "$it") }
        val client = client()
        client.start(mac({
            hello()
            accept(expectOffer(moving.id).id)
            take(moving.id, ByteArrayOutputStream(), stopAt = 500_000, confirmTo = 0)
            cancel(moving.id, FileCancel.Reason.CANCELLED)
            // What was on its way already still comes, then the next offer.
            var m = read()
            while (m is Message.FileChunkMsg) m = read()
            assertEquals(offered.id, assertIs<Message.FileOfferMsg>(m).offer.id)
            cancel(offered.id, FileCancel.Reason.NO_SPACE)
            expectOffer(refused.id)
            cancel(refused.id, FileCancel.Reason.FAILED)
        }))
        val files = client.files!!
        listOf(moving, offered, refused).forEach { files.send(it) }
        assertEquals(State.Failed(Failure.CANCELLED), files.awaitEnd(moving.id).state)
        assertEquals(State.Failed(Failure.NO_SPACE), files.awaitEnd(offered.id).state)
        assertEquals(State.Failed(Failure.FAILED), files.awaitEnd(refused.id).state)
        until { moving.isClosed && offered.isClosed && refused.isClosed }
    }

    @Test
    fun macBefore05GetsNoFiles() = runBlocking<Unit> {
        val sources = List(2) { source(content(10), "$it") }
        val client = client()
        client.queue.send(sources[0])
        client.start(mac({ hello(features = null); expectSilence(800) }))
        assertEquals(State.Failed(Failure.UNSUPPORTED), client.queue.awaitEnd(sources[0].id).state)
        client.queue.send(sources[1])
        assertEquals(State.Failed(Failure.UNSUPPORTED), client.queue.awaitEnd(sources[1].id).state)
        until { sources.all { it.isClosed } }
        delay(800)
    }

    @Test
    fun saysThatItTakesFilesOnlyIfItDoes() = runBlocking<Unit> {
        val heard = CopyOnWriteArrayList<List<String>?>()
        ScriptedMac(testIdentity("Mac"), { true }) { socket ->
            heard += assertIs<Message.HelloMsg>(SynclikoProtocol.decode(Frame.read(socket.inputStream))).hello.features
            Wire(socket).run { hello(); stay() }
        }.use { mac ->
            val without = SyncClient(phone, hello, scope)
            assertEquals(null, without.files)
            for (client in listOf(client(), without)) {
                client.start(mac)
                withTimeout(5_000) { client.state.first { it is SyncClient.State.Connected } }
                client.stop()
            }
        }
        assertEquals(listOf(listOf(Feature.FILES), null), heard.toList())
    }

    /** Written to while it waited, cut short while it's read, or gone unreadable: the Mac never gets a mix. */
    @Test
    fun aSourceThatChangesOrBreaksFails() = runBlocking<Unit> {
        val edited = source(content(1_000), "edited")
        val cut = source(content(5_000_000), "cut")
        val touched = source(content(5_000_000), "touched")
        val broken = source(content(5_000_000), "broken")
        val expected = listOf(edited to Failure.CHANGED, cut to Failure.CHANGED, touched to Failure.CHANGED, broken to Failure.UNREADABLE)
        cut.beforeRead = { if (it >= 1_000_000) RandomAccessFile(cut.file, "rw").use { f -> f.setLength(1_500_000) } }
        touched.beforeRead = { if (it >= 4_800_000) touched.file.setLastModified(1_000_000_000) }
        broken.beforeRead = { if (it >= 1_000_000) throw IOException("the disk is gone") }
        val client = client()
        val files = client.files!!
        expected.forEach { files.send(it.first) }
        files.await(broken.id) { true }
        delay(200)
        edited.file.writeBytes(content(2_000))
        client.start(mac({
            hello()
            expected.forEach { (source, _) ->
                accept(expectOffer(source.id).id)
                while (true) when (val m = read()) {
                    is Message.FileChunkMsg -> progress(source.id, m.position.offset + m.data.size)
                    else -> { assertEquals(FileCancel(source.id, FileCancel.Reason.FAILED), assertIs<Message.FileCancelMsg>(m).cancel); break }
                }
            }
        }))
        expected.forEach { (source, failure) -> assertEquals(State.Failed(failure), files.awaitEnd(source.id).state, source.name) }
        until { expected.all { it.first.isClosed } }
    }

    /** The app that provides the file is frozen, or its server doesn't answer. */
    @Test
    fun aReadThatHangsHoldsUpNothingElse() = runBlocking<Unit> {
        val (cancelled, hung, next) = List(3) { source(content(1_000_000), "$it") }
        val over = CountDownLatch(1)
        listOf(cancelled, hung).forEach { it.beforeRead = { at -> if (at > 0) over.await() } }
        val client = client(limits = FileLimits(silenceMs = 300, finishMs = 1_500))
        val files = client.files!!
        listOf(cancelled, hung, next).forEach { files.send(it) }
        client.start(mac({
            hello()
            for ((source, reason) in listOf(cancelled to FileCancel.Reason.CANCELLED, hung to FileCancel.Reason.FAILED)) {
                accept(expectOffer(source.id).id)
                take(source.id, ByteArrayOutputStream(), stopAt = CHUNK_SIZE.toLong())
                expectCancel(source.id, reason)
            }
            accept(expectOffer(next.id).id)
            take(next.id, ByteArrayOutputStream())
            done(next.id)
        }))
        files.await(cancelled.id) { it.bytes > 0 }
        files.cancel(cancelled.id)
        assertEquals(State.Failed(Failure.UNREADABLE), files.awaitEnd(hung.id).state)
        assertEquals(State.Finished(null), files.awaitEnd(next.id).state)
        assertEquals(1, connections.get())
        over.countDown()
        until { cancelled.isClosed && hung.isClosed }
    }

    @Test
    fun nonsenseFromTheMacIsHarmless() = runBlocking<Unit> {
        val sources = List(2) { source(content(1_000_000), "$it") }
        val client = client()
        client.start(mac({
            hello()
            expectOffer(sources[0].id)
            progress(sources[0].id, 500_000) // before the answer
            accept("someone-else", 3)
            accept(sources[0].id, 1_000_001) // beyond the end
            expectCancel(sources[0].id, FileCancel.Reason.FAILED)
            accept(expectOffer(sources[1].id).id)
            accept(sources[1].id, 700_000) // a second answer
            progress(sources[1].id, 2_000_000) // more than there is
            take(sources[1].id, ByteArrayOutputStream())
            done(sources[1].id)
        }))
        sources.forEach { client.queue.send(it) }
        assertEquals(State.Failed(Failure.FAILED), client.queue.awaitEnd(sources[0].id).state)
        assertEquals(State.Finished(null), client.queue.awaitEnd(sources[1].id).state)
    }

    /** A connection that swallows everything is replaced; a file that never gets anywhere fails, and the Mac is told. */
    @Test
    fun silenceMeansTheConnectionIsDead() = runBlocking<Unit> {
        val source = source(content(5_000_000))
        val swallow: Wire.() -> Unit = { hello(); accept(expectOffer(source.id).id); take(source.id, ByteArrayOutputStream(), confirmTo = 0) }
        val ignore: Wire.() -> Unit = { hello(); expectOffer(source.id) }
        val client = client(limits = FileLimits(silenceMs = 500))
        client.queue.send(source)
        client.start(mac(swallow, ignore, swallow, { hello(); expectCancel(source.id, FileCancel.Reason.FAILED); expectSilence(1_000) }))
        assertEquals(State.Failed(Failure.FAILED), client.queue.awaitEnd(source.id).state)
        until { connections.get() == 4 }
        delay(1_200)
    }

    /** The Mac is out of reach and the buffers are full: a write that's stuck must not hold up the next connection. */
    @Test
    fun aStuckWriteDoesNotHoldUpTheNextConnection() = runBlocking<Unit> {
        val source = source(content(30_000_000))
        val received = ByteArrayOutputStream()
        val over = CountDownLatch(1)
        val client = client(limits = FileLimits(silenceMs = 500))
        client.queue.send(source)
        client.start(mac(
            { hello(); accept(expectOffer(source.id).id); over.go() },
            { hello(); expectOffer(source.id); accept(source.id); take(source.id, received); done(source.id) },
        ))
        assertEquals(State.Finished(null), client.queue.awaitEnd(source.id).state)
        over.countDown()
        assertEquals(source.file.readBytes().sha256Hex(), received.toByteArray().sha256Hex())
    }

    @Test
    fun aFileThatGetsSomewhereIsNotGivenUp() = runBlocking<Unit> {
        val source = source(content(2_000_000))
        val received = ByteArrayOutputStream()
        val oneMore: Wire.() -> Unit = {
            hello(); expectOffer(source.id); accept(source.id, received.size().toLong())
            val chunk = expect<Message.FileChunkMsg>()
            received.write(chunk.data)
            progress(source.id, received.size().toLong())
        }
        val client = client(limits = FileLimits(silenceMs = 400))
        client.queue.send(source)
        client.start(mac(oneMore, oneMore, oneMore, oneMore, {
            hello(); expectOffer(source.id); accept(source.id, received.size().toLong()); take(source.id, received); done(source.id)
        }))
        assertEquals(State.Finished(null), client.queue.awaitEnd(source.id).state)
        assertEquals(source.file.readBytes().sha256Hex(), received.toByteArray().sha256Hex())
    }

    /** A paused Mac answers when it's resumed, and a complete file takes a while to be put in its place. */
    @Test
    fun someSilencesAreFine() = runBlocking<Unit> {
        val source = source(content(100_000))
        val client = client(limits = FileLimits(silenceMs = 300, finishMs = 5_000))
        client.queue.send(source)
        client.start(mac({
            hello(paused = true)
            expectOffer(source.id)
            expectSilence(1_200) // offered once
            hello()
            accept(source.id)
            take(source.id, ByteArrayOutputStream())
            Thread.sleep(1_200)
            done(source.id)
        }))
        assertEquals(State.Finished(null), client.queue.awaitEnd(source.id).state)
        assertEquals(1, connections.get())
    }

    /** A big clip that overtakes a file takes its time on a slow link, and the Mac says nothing until all of it is there. */
    @Test
    fun aSlowClipInFrontOfAFileIsNotSilence() = runBlocking<Unit> {
        val source = source(content(4_000_000))
        val clip = Clip.make(ClipKind.IMAGE, "image/png", content(6_000_000), "android-1")
        val client = client(limits = FileLimits(silenceMs = 500))
        val clipSent = CountDownLatch(1)
        client.queue.send(source)
        client.start(mac({
            hello(); accept(expectOffer(source.id).id)
            clipSent.go()
            val file = ByteArrayOutputStream()
            var left = clip.content.size
            while (left > 0) when (val m = read()) {
                is Message.FileChunkMsg -> file.write(m.data)
                is Message.ClipMsg -> left -= m.data.size
                is Message.ClipChunkMsg -> { left -= m.data.size; Thread.sleep(80) }
                else -> throw AssertionError("unexpected $m")
            }
            send(Message.AckMsg(Ack(clip.id)))
            progress(source.id, file.size().toLong())
            take(source.id, file)
            done(source.id)
        }))
        client.queue.await(source.id) { it.state == State.Moving }
        assertTrue(client.send(clip))
        clipSent.countDown()
        assertEquals(State.Finished(null), client.queue.awaitEnd(source.id).state)
        assertEquals(1, connections.get())
    }

    @Test
    fun aCompleteFileIsNotWaitedForForever() = runBlocking<Unit> {
        val source = source(content(100_000))
        val client = client(limits = FileLimits(silenceMs = 300, finishMs = 600))
        client.queue.send(source)
        client.start(mac(
            { hello(); accept(expectOffer(source.id).id); take(source.id, ByteArrayOutputStream()) },
            { hello(); expectOffer(source.id); done(source.id) },
        ))
        assertEquals(State.Finished(null), client.queue.awaitEnd(source.id).state)
    }

    // Receiving

    @Test
    fun receivesFilesOfAnySize() = runBlocking<Unit> {
        val contents = listOf(1_000, 0, 60_000_000, 2 * CHUNK_SIZE).map(::content)
        val client = client()
        client.start(mac({
            hello()
            contents.forEachIndexed { i, content ->
                offer("file-$i", content.size.toLong().takeIf { i != 3 })
                expectAccept("file-$i", 0)
                give("file-$i", content)
                end("file-$i", content)
                expectDone("file-$i")
            }
        }))
        contents.forEachIndexed { i, content ->
            val transfer = client.queue.awaitEnd("file-$i")
            val place = File(sinks.folder, "file-$i.bin")
            assertEquals(State.Finished(place.path), transfer.state)
            assertEquals(Direction.RECEIVING, transfer.direction)
            assertEquals(content.size.toLong(), transfer.bytes)
            assertEquals(content.sha256Hex(), place.readBytes().sha256Hex())
        }
        assertEquals(contents.size, sinks.names.size)
    }

    @Test
    fun aClipInTheMiddleOfAFileArrives() = runBlocking<Unit> {
        val content = content(3_000_000)
        val clip = Clip.make(ClipKind.IMAGE, "image/png", content(700_000), "mac")
        val client = client()
        val seen = CompletableDeferred<String>()
        scope.launch { seen.complete(client.clips.first().id) }
        client.start(mac({
            hello()
            offer("f", content.size.toLong())
            expectAccept("f", 0)
            give("f", content, to = CHUNK_SIZE)
            val parts = clip.messages()
            send(parts[0])
            give("f", content, from = CHUNK_SIZE, to = 2 * CHUNK_SIZE)
            parts.drop(1).forEach { send(it) }
            assertEquals(clip.id, expect<Message.AckMsg>().ack.id)
            give("f", content, from = 2 * CHUNK_SIZE)
            end("f", content)
            expectDone("f")
        }))
        assertIs<State.Finished>(client.queue.awaitEnd("f").state)
        assertEquals(clip.id, withTimeout(5_000) { seen.await() })
        assertEquals(content.sha256Hex(), File(sinks.folder, "f.bin").readBytes().sha256Hex())
    }

    @Test
    fun goesOnReceivingAfterADropAndSaysWhenItWasDoneBefore() = runBlocking<Unit> {
        val content = content(5_000_000)
        val client = client()
        val writing = CountDownLatch(1)
        client.start(mac(
            {
                hello(); offer("f", content.size.toLong()); expectAccept("f", 0)
                give("f", content, to = 4 * CHUNK_SIZE)
                // These are still on their way to the disk when the next connection comes: they count all the same.
                sinks.beforeWrite = { writing.go() }
                repeat(3) { chunk("f", (4L + it) * CHUNK_SIZE, content.copyOfRange((4 + it) * CHUNK_SIZE, (5 + it) * CHUNK_SIZE)) }
                Thread.sleep(300)
                hangUp()
            },
            {
                hello()
                offer("f", content.size.toLong())
                expectSilence()
                sinks.beforeWrite = {}
                writing.countDown()
                expectAccept("f", 7L * CHUNK_SIZE)
                give("f", content, from = 7 * CHUNK_SIZE)
                // The answer gets lost, and comes on the next connection.
                sinks.beforeCommit = { Thread.sleep(700) }
                end("f", content)
                Thread.sleep(100)
                hangUp()
            },
            { hello(); offer("f", content.size.toLong()); expectDone("f"); while (true) expectDone("f") },
        ))
        assertEquals(State.Finished(File(sinks.folder, "f.bin").path), client.queue.awaitEnd("f").state)
        delay(300)
        assertEquals(listOf("f.bin"), sinks.names)
        assertEquals(content.sha256Hex(), File(sinks.folder, "f.bin").readBytes().sha256Hex())
        assertEquals(1, client.queue.transfers.value.size)
    }

    /** Our answer got lost, and the file was edited before the Mac offered it again. */
    @Test
    fun aFileMayBeOfferedAgainWithAnotherSize() = runBlocking<Unit> {
        val contents = mapOf("longer" to content(2_000), "shorter" to content(500), "unknown" to content(1_500))
        val client = client()
        client.start(mac(*contents.flatMap { (id, content) ->
            listOf<Wire.() -> Unit>(
                { hello(); offer(id, 1_000); expectAccept(id, 0); hangUp() },
                {
                    hello(); offer(id, content.size.toLong().takeIf { id != "unknown" }); expectAccept(id, 0)
                    give(id, content); end(id, content); expectDone(id); hangUp()
                },
            )
        }.toTypedArray(), { hello() }))
        contents.forEach { (id, content) ->
            val transfer = client.queue.awaitEnd(id)
            assertIs<State.Finished>(transfer.state, id)
            assertEquals(content.size.toLong().takeIf { id != "unknown" }, transfer.size)
            assertEquals(content.sha256Hex(), File(sinks.folder, "$id.bin").readBytes().sha256Hex())
        }
    }

    /** The Mac is back and has offered the file again by the time it turns out that it can't be saved: one answer is enough. */
    @Test
    fun aFileThatFailsWhileItIsOfferedAgainIsOver() = runBlocking<Unit> {
        val content = content(1_000)
        val client = client()
        val saving = CountDownLatch(1)
        sinks.beforeCommit = { saving.go(); throw IOException("no") }
        client.start(mac(
            { hello(); offer("f", 1_000); expectAccept("f", 0); give("f", content); end("f", content); Thread.sleep(200); hangUp() },
            {
                hello(); offer("f", 1_000); expectSilence()
                saving.countDown()
                expectCancel("f", FileCancel.Reason.FAILED)
                expectSilence()
            },
        ))
        assertEquals(State.Failed(Failure.FAILED), client.queue.awaitEnd("f").state)
        delay(500)
        assertEquals(State.Failed(Failure.FAILED), client.queue.transfers.value.single().state)
        assertEquals(emptyList(), sinks.names)
    }

    /** What isn't written yet waits in memory. A full window of it is fine, also after a reconnect, but not a byte more. */
    @Test
    fun theMacCannotRunFurtherAheadThanTheWindow() = runBlocking<Unit> {
        val content = content(3 * FILE_WINDOW)
        val client = client()
        fun Wire.fillWindow(id: String, from: Int) = repeat(FILE_WINDOW / CHUNK_SIZE) {
            val at = from + it * CHUNK_SIZE
            chunk(id, at.toLong(), content.copyOfRange(at, at + CHUNK_SIZE))
        }
        val disk = List(3) { CountDownLatch(1) }
        client.start(mac(
            {
                hello(); offer("f", content.size.toLong()); expectAccept("f", 0)
                sinks.beforeWrite = { disk[0].go() }
                fillWindow("f", 0)
                expectSilence()
                hangUp()
            },
            {
                hello(); offer("f", content.size.toLong()); expectSilence()
                disk[0].countDown()
                expectAccept("f", FILE_WINDOW.toLong())
                sinks.beforeWrite = { disk[1].go() }
                fillWindow("f", FILE_WINDOW)
                expectSilence()
                disk[1].countDown()
                repeat(FILE_WINDOW / CHUNK_SIZE) { expect<Message.FileProgressMsg>() }
                give("f", content, from = 2 * FILE_WINDOW)
                end("f", content)
                expectDone("f")
                offer("greedy", content.size.toLong()); expectAccept("greedy", 0)
                sinks.beforeWrite = { disk[2].go() }
                fillWindow("greedy", 0)
                chunk("greedy", FILE_WINDOW.toLong(), ByteArray(1))
                expectCancel("greedy", FileCancel.Reason.FAILED)
                disk[2].countDown()
            },
        ))
        assertIs<State.Finished>(client.queue.awaitEnd("f").state)
        assertEquals(State.Failed(Failure.FAILED), client.queue.awaitEnd("greedy").state)
        assertEquals(content.sha256Hex(), File(sinks.folder, "f.bin").readBytes().sha256Hex())
    }

    @Test
    fun cancellingAnIncomingFile() = runBlocking<Unit> {
        val content = content(3_000_000)
        val client = client()
        val files = client.files!!
        val part = CHUNK_SIZE
        val mac = mac(
            {
                hello()
                // By the user of the phone while it's moving. A chunk that crosses it is ignored, and so is another offer.
                offer("a", content.size.toLong()); expectAccept("a", 0); give("a", content, to = part)
                expectCancel("a", FileCancel.Reason.CANCELLED)
                chunk("a", part.toLong(), content.copyOfRange(part, 2 * part))
                offer("a", content.size.toLong())
                expectCancel("a", FileCancel.Reason.CANCELLED)
                // By the Mac.
                offer("b", content.size.toLong()); expectAccept("b", 0); give("b", content, to = part)
                cancel("b", FileCancel.Reason.CANCELLED)
                offer("c", content.size.toLong()); expectAccept("c", 0); give("c", content, to = part)
            },
            // "c" was cancelled in between.
            { hello(); offer("c", content.size.toLong()); expectCancel("c", FileCancel.Reason.CANCELLED); expectSilence() },
        )
        client.start(mac)
        files.await("a") { it.bytes == part.toLong() }
        files.cancel("a")
        assertEquals(State.Failed(Failure.CANCELLED), files.awaitEnd("b").state)
        files.await("c") { it.bytes == part.toLong() }
        client.stop()
        files.await("c") { it.state == State.Waiting }
        files.cancel("c")
        until { files.transfers.value.map { it.id } == listOf("b") }
        client.start(mac)
        until { connections.get() == 2 }
        delay(600)
        assertEquals(emptyList(), sinks.names)
    }

    @Test
    fun aPausedPhoneStartsNothingNewButFinishesWhatItBegan() = runBlocking<Unit> {
        val content = content(1_000_000)
        val own = source(content(10))
        val client = client()
        val files = client.files!!
        val paused = CountDownLatch(1)
        val held = CountDownLatch(1)
        client.start(mac(
            {
                hello(); offer("begun", content.size.toLong()); expectAccept("begun", 0); give("begun", content, to = CHUNK_SIZE)
                paused.go()
                give("begun", content, from = CHUNK_SIZE, to = 2 * CHUNK_SIZE)
                hangUp()
            },
            {
                hello(); offer("begun", content.size.toLong()); expectAccept("begun", 2L * CHUNK_SIZE)
                give("begun", content, from = 2 * CHUNK_SIZE); end("begun", content); expectDone("begun")
                hangUp()
            },
            {
                hello(); expectSilence()
                offer("new", 3); expectSilence()
                held.countDown()
                // Resumed: the one held is answered, and the phone's own file is offered.
                val answers = listOf(read(), read())
                assertEquals(FilePosition("new", 0), answers.filterIsInstance<Message.FileAcceptMsg>().single().position)
                assertEquals(own.id, answers.filterIsInstance<Message.FileOfferMsg>().single().offer.id)
                give("new", byteArrayOf(1, 2, 3)); end("new", byteArrayOf(1, 2, 3)); expectDone("new")
                accept(own.id); take(own.id, ByteArrayOutputStream()); done(own.id)
            },
        ))
        files.await("begun") { it.bytes >= CHUNK_SIZE }
        client.setPaused(true)
        files.send(own)
        delay(100)
        paused.countDown()
        withTimeout(20_000) { while (held.count > 0) delay(10) }
        client.setPaused(false)
        files.awaitEnd("new")
        assertEquals(State.Finished(null), files.awaitEnd(own.id).state)
        assertEquals(listOf("begun.bin", "new.bin"), sinks.names)
    }

    @Test
    fun aPausedPhoneFinishesSendingWhatItBegan() = runBlocking<Unit> {
        val (begun, next) = List(2) { source(content(1_000_000), "$it") }
        val received = ByteArrayOutputStream()
        val paused = CountDownLatch(1)
        val waited = CountDownLatch(1)
        val client = client()
        client.start(mac(
            { hello(); accept(expectOffer(begun.id).id); take(begun.id, received, stopAt = 500_000); paused.go(); hangUp() },
            {
                hello(); expectOffer(begun.id); accept(begun.id, received.size().toLong()); take(begun.id, received); done(begun.id)
                expectSilence()
                waited.countDown()
                accept(expectOffer(next.id).id); take(next.id, ByteArrayOutputStream()); done(next.id)
            },
        ))
        client.queue.send(begun)
        client.queue.send(next)
        client.queue.await(begun.id) { it.bytes >= 500_000 }
        client.setPaused(true)
        delay(100)
        paused.countDown()
        until { waited.count == 0L }
        assertEquals(State.Waiting, client.queue.await(next.id) { true }.state)
        client.setPaused(false)
        assertEquals(State.Finished(null), client.queue.awaitEnd(next.id).state)
    }

    /** Resuming answers an offer that was held, but not one the Mac took back or that went away with its connection. */
    @Test
    fun anOfferThatIsGoneIsNotAnswered() = runBlocking<Unit> {
        val client = client(hello.copy(paused = true))
        val steps = List(4) { CountDownLatch(1) }
        client.start(mac(
            {
                hello(); offer("cancelled", 3); expectSilence(); cancel("cancelled", FileCancel.Reason.CANCELLED); expectSilence()
                steps[0].countDown()
                expectSilence(500)
                steps[1].go()
                offer("lost", 3); expectSilence(); hangUp()
            },
            { hello(); expectSilence(); steps[2].countDown(); expectSilence(500); steps[3].countDown() },
        ))
        until { steps[0].count == 0L }
        client.setPaused(false)
        delay(600)
        client.setPaused(true)
        steps[1].countDown()
        until { steps[2].count == 0L }
        client.setPaused(false)
        until { steps[3].count == 0L }
        assertEquals(emptyList(), client.queue.transfers.value)
    }

    @Test
    fun aFileThatDoesNotFitIsRefused() = runBlocking<Unit> {
        sinks.free = FileTransfers.SPARE_BYTES + 1_000
        val client = client()
        client.start(mac({
            hello()
            offer("big", 1_001); expectCancel("big", FileCancel.Reason.NO_SPACE)
            offer("huge", Long.MAX_VALUE); expectCancel("huge", FileCancel.Reason.NO_SPACE)
            offer("fits", 1_000); expectAccept("fits", 0)
            // Something else fills the disk meanwhile.
            sinks.free = 10
            sinks.beforeWrite = { throw IOException("ENOSPC") }
            chunk("fits", 0, ByteArray(10))
            expectCancel("fits", FileCancel.Reason.NO_SPACE)
        }))
        listOf("big", "huge", "fits").forEach { assertEquals(State.Failed(Failure.NO_SPACE), client.queue.awaitEnd(it).state) }
        until { sinks.names.isEmpty() }
    }

    @Test
    fun whatCannotBeWrittenOrDoesNotFitTogetherFails() = runBlocking<Unit> {
        val content = content(3 * CHUNK_SIZE)
        val client = client()
        fun Wire.begin(id: String, size: Long? = content.size.toLong()) { offer(id, size); expectAccept(id, 0); give(id, content, to = CHUNK_SIZE) }
        val cases = listOf<Pair<String, Wire.() -> Unit>>(
            "write" to {
                begin("write")
                sinks.beforeWrite = { sinks.beforeWrite = {}; throw IOException("no") } // only this once: the rest must not be saved, either
                chunk("write", CHUNK_SIZE.toLong(), content.copyOfRange(CHUNK_SIZE, 2 * CHUNK_SIZE))
                chunk("write", 2L * CHUNK_SIZE, content.copyOfRange(2 * CHUNK_SIZE, 3 * CHUNK_SIZE))
                end("write", content)
            },
            "commit" to {
                begin("commit")
                give("commit", content, from = CHUNK_SIZE)
                sinks.beforeCommit = { sinks.beforeCommit = {}; throw IOException("no") }
                end("commit", content)
            },
            "gap" to { begin("gap"); chunk("gap", 2L * CHUNK_SIZE, ByteArray(10)) },
            "too-much" to { begin("too-much", CHUNK_SIZE + 5L); chunk("too-much", CHUNK_SIZE.toLong(), ByteArray(6)) },
            "too-big-a-chunk" to { begin("too-big-a-chunk"); chunk("too-big-a-chunk", CHUNK_SIZE.toLong(), ByteArray(CHUNK_SIZE + 1)) },
            "short" to { begin("short"); end("short", content.copyOf(CHUNK_SIZE)) },
            "hash" to { begin("hash", CHUNK_SIZE.toLong()); end("hash", ByteArray(CHUNK_SIZE)) },
        )
        client.start(mac({
            hello()
            offer("../bad id", 3); expectCancel("../bad id", FileCancel.Reason.FAILED)
            offer("negative", -1); expectCancel("negative", FileCancel.Reason.FAILED)
            cases.forEach { (id, script) ->
                script()
                expectCancel(id, FileCancel.Reason.FAILED)
            }
            // Nothing of it stands in the way of the next one.
            offer("good", content.size.toLong()); expectAccept("good", 0); give("good", content); end("good", content); expectDone("good")
        }))
        cases.forEach { (id, _) -> assertEquals(State.Failed(Failure.FAILED), client.queue.awaitEnd(id).state, id) }
        assertIs<State.Finished>(client.queue.awaitEnd("good").state)
        assertEquals(listOf("good.bin"), sinks.names)
    }

    /** The Mac app was restarted and knows nothing of the file it was sending. */
    @Test
    fun partialsNobodyAsksForAreDropped() = runBlocking<Unit> {
        val content = content(1_000_000)
        val client = client(limits = FileLimits(partialMs = 500))
        client.start(mac(
            { hello(); offer("a", content.size.toLong()); expectAccept("a", 0); give("a", content, to = CHUNK_SIZE); hangUp() },
            // Offered again in time: it stays, however long the rest takes.
            {
                hello(); Thread.sleep(200); offer("a", content.size.toLong()); expectAccept("a", CHUNK_SIZE.toLong())
                Thread.sleep(700); give("a", content, CHUNK_SIZE, 2 * CHUNK_SIZE); hangUp()
            },
            {
                hello(); Thread.sleep(800)
                assertEquals(emptyList(), sinks.names)
                offer("b", content.size.toLong()); expectAccept("b", 0); give("b", content, to = CHUNK_SIZE)
                // Another file means the Mac has given up on this one.
                offer("c", 0); expectAccept("c", 0); end("c", ByteArray(0)); expectDone("c")
            },
        ))
        assertEquals(State.Failed(Failure.FAILED), client.queue.awaitEnd("a").state)
        assertEquals(State.Failed(Failure.FAILED), client.queue.awaitEnd("b").state)
        assertIs<State.Finished>(client.queue.awaitEnd("c").state)
        assertEquals(listOf("c.bin"), sinks.names)
    }

    @Test
    fun receivedNamesAreSafe() = runBlocking<Unit> {
        val client = client()
        client.start(mac({
            hello(); offer("f", 1, "../../.ssh/keys"); expectAccept("f", 0); give("f", ByteArray(1)); end("f", ByteArray(1)); expectDone("f")
        }))
        val transfer = client.queue.awaitEnd("f")
        assertEquals("sshkeys", transfer.name)
        assertEquals(listOf("sshkeys"), sinks.names)
    }

    /** Once the file is being put in its place, a cancel comes too late: it must not leave the two sides disagreeing. */
    @Test
    fun cancellingAFinishedFileComesTooLate() = runBlocking<Unit> {
        val client = client()
        val committing = CountDownLatch(1)
        val asked = CountDownLatch(1)
        sinks.beforeCommit = { committing.countDown(); asked.go() }
        client.start(mac({ hello(); offer("f", 1); expectAccept("f", 0); give("f", ByteArray(1)); end("f", ByteArray(1)); expectDone("f") }))
        withTimeout(10_000) { while (committing.count > 0) delay(5) }
        client.queue.cancel("f")
        delay(100)
        asked.countDown()
        assertIs<State.Finished>(client.queue.awaitEnd("f").state)
        assertEquals(listOf("f.bin"), sinks.names)
    }

    // The whole thing

    @Test
    fun filesGoBothWaysAtOnce() = runBlocking<Unit> {
        val source = source(content(6_000_000))
        val content = content(5_000_000)
        val received = ByteArrayOutputStream()
        val client = client()
        client.queue.send(source)
        client.start(mac({
            hello()
            expectOffer(source.id)
            accept(source.id)
            offer("in", content.size.toLong())
            var sent = 0
            while (sent < content.size || received.size() < source.size!!) when (val m = read()) {
                is Message.FileChunkMsg -> { received.write(m.data); progress(source.id, received.size().toLong()) }
                is Message.FileAcceptMsg, is Message.FileProgressMsg -> if (sent < content.size) {
                    val next = minOf(sent + CHUNK_SIZE, content.size)
                    chunk("in", sent.toLong(), content.copyOfRange(sent, next))
                    sent = next
                }
                else -> assertIs<Message.FileEndMsg>(m)
            }
            end("in", content)
            done(source.id)
        }))
        assertEquals(State.Finished(null), client.queue.awaitEnd(source.id).state)
        assertIs<State.Finished>(client.queue.awaitEnd("in").state)
        assertEquals(source.file.readBytes().sha256Hex(), received.toByteArray().sha256Hex())
        assertEquals(content.sha256Hex(), File(sinks.folder, "in.bin").readBytes().sha256Hex())
    }

    @Test
    fun unpairingLeavesNothingBehind() = runBlocking<Unit> {
        val content = content(1_000_000)
        val sources = List(2) { source(content(4_000_000), "$it") }
        val client = client()
        val files = client.files!!
        val goodbye = CountDownLatch(2)
        client.start(mac({
            hello()
            expectOffer(sources[0].id)
            offer("in", content.size.toLong()); expectAccept("in", 0); give("in", content, to = CHUNK_SIZE)
            assertEquals(setOf(sources[0].id, "in"), setOf(expect<Message.FileCancelMsg>().cancel.id, expect<Message.FileCancelMsg>().cancel.id))
            offer("late", 3)
            expectSilence()
            goodbye.countDown()
        }, { hello(); expectSilence(); goodbye.countDown() }))
        sources.forEach { files.send(it) }
        files.await("in") { it.bytes == CHUNK_SIZE.toLong() }
        files.discard()
        until { files.transfers.value.isEmpty() && sources.all { it.isClosed } && sinks.names.isEmpty() }
        until { goodbye.count == 1L }
        client.dropConnection("test")
        until { goodbye.count == 0L }
    }

    /** The Mac moves on to protocol 2: what it hasn't got goes there. */
    @Test
    fun unfinishedFilesAreHandedOver() = runBlocking<Unit> {
        val sources = listOf(source(content(10)), source(content(5_000_000)), source(content(20)))
        val client = client()
        val files = client.queue
        client.start(mac({
            hello()
            accept(expectOffer(sources[0].id).id)
            take(sources[0].id, ByteArrayOutputStream())
            done(sources[0].id)
            accept(expectOffer(sources[1].id).id)
            take(sources[1].id, ByteArrayOutputStream(), stopAt = CHUNK_SIZE.toLong())
        }))
        sources.forEach { files.send(it) }
        files.await(sources[1].id) { it.bytes == CHUNK_SIZE.toLong() }
        val handed = CompletableDeferred<List<FileSource>>()
        files.handOver(handed::complete)
        assertEquals(sources.drop(1), withTimeout(5_000) { handed.await() })
        until { files.transfers.value.isEmpty() }
        delay(200)
        assertEquals(listOf(true, false, false), sources.map { it.isClosed })
        assertEquals(1, sources[1].read(4_999_999, ByteArray(10), 0, 10))
    }

    /** The Mac sends that one again the other way, unless it's told that nobody wants it. */
    @Test
    fun aFileFromAMacThatMovesOnIsNotCancelled() = runBlocking<Unit> {
        val content = content(1_000_000)
        val client = client()
        val files = client.queue
        val isQuiet = CountDownLatch(1)
        client.start(mac({
            hello()
            offer("in", content.size.toLong()); expectAccept("in", 0); give("in", content, to = CHUNK_SIZE)
            expectSilence(1_000)
            isQuiet.countDown()
        }))
        files.await("in") { it.bytes == CHUNK_SIZE.toLong() }
        files.handOver { assertEquals(emptyList(), it) }
        until { files.transfers.value.isEmpty() && sinks.names.isEmpty() }
        until { isQuiet.count == 0L }
    }

    /** What was meant for one Mac doesn't go to another. */
    @Test
    fun startingWithAnotherMacDropsTheQueue() = runBlocking<Unit> {
        val source = source(content(10))
        val client = client()
        val away = java.net.ServerSocket(0).use { it.localPort }
        client.start(MacTarget("old", "Old", ByteArray(32), listOf(HostPort("127.0.0.1", away, Endpoint.Kind.LAN))))
        client.queue.send(source)
        client.queue.await(source.id) { true }
        client.start(mac({ hello(); expectSilence(500) }))
        until { source.isClosed && client.queue.transfers.value.isEmpty() }
        delay(800)
        assertEquals(1, connections.get())
    }

    /** Two connections at once, as when the old one hasn't noticed yet that it's dead. */
    @Test
    fun aNewSessionReplacesTheOldOne() = runBlocking<Unit> {
        val source = source(content(3_000_000))
        val received = ByteArrayOutputStream()
        val content = content(1_000_000)
        val files = FileTransfers(sinks, scope, System::currentTimeMillis, paused = false)
        val peer = Hello("test", "mac", "Mac", listOf(Feature.FILES), platform = Platform.MACOS)
        val replaced = CountDownLatch(1)
        val lateIsOver = CountDownLatch(1)
        val mac = mac(
            {
                expectOffer(source.id); accept(source.id); take(source.id, received, stopAt = 1_000_000)
                offer("in", content.size.toLong())
                skipTo { it is Message.FileAcceptMsg }
                chunk("in", 0, content.copyOf(CHUNK_SIZE))
                skipTo { it is Message.FileProgressMsg }
                replaced.go()
                // Nothing said here counts any more.
                accept(source.id, 5)
                cancel(source.id, FileCancel.Reason.FAILED)
                cancel("in", FileCancel.Reason.FAILED)
                chunk("in", CHUNK_SIZE.toLong(), ByteArray(9))
                offer("other", 1)
                Thread.sleep(300)
                lateIsOver.countDown()
            },
            {
                expectOffer(source.id)
                lateIsOver.go()
                offer("in", content.size.toLong()); expectAccept("in", CHUNK_SIZE.toLong())
                give("in", content, from = CHUNK_SIZE); end("in", content); expectDone("in")
                accept(source.id, received.size().toLong()); take(source.id, received); done(source.id)
            },
        )
        fun connect(): Session {
            val session = Session(Tls.connect(phone, "127.0.0.1", mac.port, mac.identity.fingerprint), scope)
            scope.launch { session.events.collect { if (it is Session.Event.Received) files.received(session, it.message) } }
            files.attach(session, peer)
            return session
        }
        files.send(source)
        val old = connect()
        files.await("in") { it.bytes == CHUNK_SIZE.toLong() }
        val new = connect()
        files.await(source.id) { it.state == State.Waiting }
        replaced.countDown()
        files.detach(old) // late as well
        assertIs<State.Finished>(files.awaitEnd("in").state)
        assertEquals(State.Finished(null), files.awaitEnd(source.id).state)
        assertEquals(source.file.readBytes().sha256Hex(), received.toByteArray().sha256Hex())
        assertEquals(content.sha256Hex(), File(sinks.folder, "in.bin").readBytes().sha256Hex())
        old.close()
        new.close()
    }

    @Test
    fun progressIsShownAFewTimesASecond() = runBlocking<Unit> {
        val source = source(content(20_000_000))
        val client = client(limits = FileLimits(uiMs = 400))
        val updates = CopyOnWriteArrayList<List<FileTransfer>>()
        scope.launch(Dispatchers.Unconfined) { client.queue.transfers.collect { updates += it } }
        val startedAt = System.currentTimeMillis()
        client.queue.send(source)
        client.start(mac({
            hello(); accept(expectOffer(source.id).id)
            var at = 0L
            while (at < source.size!!) { at += expect<Message.FileChunkMsg>().data.size; Thread.sleep(10); progress(source.id, at) }
            expect<Message.FileEndMsg>()
            done(source.id)
        }))
        client.queue.awaitEnd(source.id)
        val most = (System.currentTimeMillis() - startedAt) / 400 + 2
        val moving = updates.mapNotNull { it.singleOrNull() }.filter { it.state == State.Moving }
        assertTrue(moving.size in 2..most, "${moving.size} updates for 77 chunks")
        assertTrue(moving.zipWithNext().all { (a, b) -> a.bytes <= b.bytes })
    }
}
