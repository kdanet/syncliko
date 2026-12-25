package com.syncliko.android.sync

import com.syncliko.android.core.NetworkIdentity
import com.syncliko.network.Event
import com.syncliko.network.Invite
import com.syncliko.network.Node
import com.syncliko.network.Transfer
import com.syncliko.protocol.Clip
import com.syncliko.protocol.FileOffer
import com.syncliko.transport.FileSink
import com.syncliko.transport.FileSinks
import com.syncliko.transport.FileSource
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.io.Closeable
import java.io.File
import java.net.InetAddress
import java.net.ServerSocket
import java.net.SocketAddress
import java.nio.ByteBuffer
import java.nio.channels.Channels
import java.nio.channels.SocketChannel
import java.nio.file.Files
import java.util.Base64
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit

/** What the app does with its node, against the reference implementation (linux/) as a computer. Skipped if that isn't built. */
class NetworkLinkWithComputerTest {
    private val binary = File("../../linux/target/debug/syncliko")
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val computers = mutableListOf<Computer>()

    @After fun tearDown() { scope.cancel(); computers.forEach { it.close() } }

    /** Its service in a folder of its own, driven through its socket (linux/crates/cli/src/api.rs). No Bonjour, and no clipboard but its own. */
    private inner class Computer(name: String) : Closeable {
        // A short path: that of a Unix socket has at most 104 characters.
        private val home = Files.createTempDirectory(File("/tmp").toPath(), "slk.").toFile()
        val received = File(home, "received")
        private val port = ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { it.localPort }
        private val process = ProcessBuilder(binary.path, "run", "--no-discovery", "--port", "$port", "--name", name)
            .redirectErrorStream(true).redirectOutput(File(home, "log")).apply { environment() += mapOf("SYNCLIKO_HOME" to home.path, "SYNCLIKO_RECEIVED" to received.path) }.start()

        init {
            computers += this
            val end = System.nanoTime() + 20_000_000_000
            // For a moment the socket is there, but nobody listens yet.
            while (runCatching { Talk("status").use { it.next() } }.isFailure) { check(System.nanoTime() < end) { File(home, "log").readText() }; Thread.sleep(50) }
        }

        inner class Talk(what: String, vararg fields: Pair<String, Any>) : Closeable {
            private val channel = SocketChannel.open(Class.forName("java.net.UnixDomainSocketAddress").getMethod("of", String::class.java).invoke(null, "$home/syncliko.sock") as SocketAddress)
            private val lines = Channels.newInputStream(channel).bufferedReader()
            init { say(what, *fields) }
            fun say(what: String, vararg fields: Pair<String, Any>) {
                val request = buildJsonObject {
                    put("do", JsonPrimitive(what))
                    for ((k, v) in fields) put(k, when (v) { is Boolean -> JsonPrimitive(v); is List<*> -> JsonArray(v.map { JsonPrimitive("$it") }); else -> JsonPrimitive("$v") })
                }
                channel.write(ByteBuffer.wrap("$request\n".encodeToByteArray()))
            }
            fun next(): JsonObject = Json.parseToJsonElement(lines.readLine()).jsonObject
            override fun close() = channel.close()
        }

        /** Both users say yes. */
        suspend fun pair(link: NetworkLink, events: List<Event>, separate: Boolean? = null) {
            val talk = Talk("pair")
            // Not the addresses of this machine in the network around it.
            val all = checkNotNull(Invite.parse(talk.next().text("url")))
            val before = events.size
            link.join(Invite(all.key, all.token, all.port, listOf("127.0.0.1")).url(), separate)
            until("asked to compare") { events.drop(before).any { it is Event.Compare } }
            assertEquals(talk.next().text("digits"), (events.last { it is Event.Compare } as Event.Compare).digits)
            talk.say("answer", "yes" to true)
            link.answer(true)
            until("paired") { events.drop(before).any { it is Event.Paired } }
        }

        fun devices() = Talk("status").use { it.next() }.getValue("devices").jsonArray.map { it.jsonObject.text("name") }
        fun copy(text: String) = Talk("copy", "data" to Base64.getEncoder().encodeToString(text.encodeToByteArray())).use { it.next() }

        override fun close() {
            process.destroy()
            if (!process.waitFor(5, TimeUnit.SECONDS)) process.destroyForcibly().waitFor()
            home.deleteRecursively()
        }
    }

    private fun JsonObject.text(name: String) = getValue(name).jsonPrimitive.content
    private suspend fun until(what: String, check: () -> Boolean) = checkNotNull(withTimeoutOrNull(20_000) { while (!check()) delay(20) }) { "not $what" }

    private object Shelf : FileSinks {
        val content = java.io.ByteArrayOutputStream()
        override fun freeBytes() = Long.MAX_VALUE
        override fun create(offer: FileOffer) = object : FileSink {
            override fun write(data: ByteArray) = content.write(data)
            override fun commit() = "shelf/${offer.name}"
            override fun discard() = Unit
        }
    }

    private class Note(private val text: ByteArray) : FileSource {
        @Volatile var isClosed = false
        override val id = "unused"
        override val name = "note.txt"
        override val mime = "text/plain"
        override val size = text.size.toLong()
        override fun version() = FileSource.Version(size, 0)
        override fun read(position: Long, buffer: ByteArray, offset: Int, length: Int): Int {
            val n = minOf(length, text.size - position.toInt())
            if (n > 0) text.copyInto(buffer, offset, position.toInt(), position.toInt() + n)
            return if (n > 0) n else -1
        }
        override fun close() { isClosed = true }
    }

    @Test
    fun fromPairingToRemoval() = runBlocking {
        assumeTrue("the reference isn't built", binary.canExecute())
        val events = CopyOnWriteArrayList<Event>()
        val (vault, memory, saved) = Triple(Vault(), Memory(), Saved())
        fun open() = NetworkLink(
            NetworkIdentity(vault) {}, Node.Config("Pixel", "android", "0"), saved, memory, Shelf, scope, { System.nanoTime() / 1_000_000 }, {},
            convert = { null }, log = {}, onChange = {}, onEvent = { events += it },
        )
        var link = open()
        fun statuses() = link.with(emptyList()).associate { it.label to it.status }
        link.open()

        val pc = Computer("PC")
        pc.pair(link, events)
        until("connected") { statuses() == mapOf("PC" to DeviceStatus.CONNECTED) }
        until("known there") { pc.devices() == listOf("Pixel") }
        assertEquals("shown before the next start has a key", listOf("PC"), memory.devices.map { it.name })

        // Copies, there and back.
        val clip = Clip.text("с телефона", "phone")
        link.outbox.queue(clip, 5)
        assertTrue(link.outbox.flush())
        until("delivered") { events.any { it is Event.Delivered && it.id == clip.id } }
        pc.copy("от PC")
        until("there") { events.any { it is Event.Received && it.apply && it.clip.toApp()?.text == "от PC" } }

        // A file.
        val note = Note(ByteArray(700_000) { it.toByte() })
        link.sendFiles(memory.devices.single().id, listOf(note))
        until("sent") { events.any { (it as? Event.File)?.transfer?.state is Transfer.State.Done } }
        until("closed") { note.isClosed }
        assertEquals(700_000L, File(pc.received, "note.txt").length())

        // The screen goes off and on, as fast as it can: the last word counts.
        link.start()
        link.stop()
        link.start()
        link.stop()
        until("gone") { statuses() == mapOf("PC" to DeviceStatus.AWAY) }
        link.start()
        until("back") { statuses() == mapOf("PC" to DeviceStatus.CONNECTED) }

        // A computer at work, which has a colleague's phone: only this phone joins it.
        val work = Computer("Work")
        work.pair(link, events, separate = true)
        until("connected to both") { statuses() == mapOf("PC" to DeviceStatus.CONNECTED, "Work" to DeviceStatus.CONNECTED) }
        assertEquals(2, link.devices.value.flatMap { it.device.nets }.distinct().size)
        assertTrue("nobody was added to our devices", events.none { it is Event.Joined })

        // Removed there: that has to be seen here.
        val key = pc.Talk("status").use { it.next() }.getValue("devices").jsonArray.single().jsonObject.text("key")
        pc.Talk("remove", "keys" to listOf(key)).use { it.next() }
        until("removed") { statuses()["PC"] == DeviceStatus.NEEDS_PAIRING }
        assertEquals(DeviceStatus.CONNECTED, statuses()["Work"])

        // Leaving is our own doing: nothing to pair again.
        assertNull(link.leave(link.devices.value.first { it.device.name == "Work" }.device.nets.single()))
        until("left") { statuses().keys == setOf("PC") }
        assertNull(link.remove(setOf(memory.devices.single().id)))
        assertTrue(statuses().isEmpty())
        link.stop()

        // Paired again after a restart of the app, it's one of ours again.
        link = open()
        link.open()
        pc.pair(link, events)
        until("connected") { statuses() == mapOf("PC" to DeviceStatus.CONNECTED) }
        link.stop()
    }
}
