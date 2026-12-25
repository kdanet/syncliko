package com.syncliko.network

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.Closeable
import java.io.File
import java.net.InetAddress
import java.net.ServerSocket
import java.net.SocketAddress
import java.nio.ByteBuffer
import java.nio.channels.ClosedChannelException
import java.nio.channels.SocketChannel
import java.nio.file.Files
import java.util.Base64
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread
import kotlin.test.assertEquals
import kotlin.test.assertNotNull

/** The Rust implementation as a separate device, driven through its local socket (linux/crates/cli/src/api.rs). */
class Reference(private val name: String, private val headless: Boolean = false) : Computer {
    // A short path: that of a Unix socket has at most 104 characters.
    private val home = Files.createTempDirectory(File("/tmp").toPath(), "slk.").toFile()
    private val received = File(home, "received")
    override val port = ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { it.localPort }
    private var process = start()
    private var events = watch()
    override val key: Id
    private var pairing: Client? = null
    private var answered = false

    init { key = Id.parse(status().text("key"))!! }

    private inner class Client : Closeable {
        // java.net.UnixDomainSocketAddress is newer than the API we compile against.
        private val channel = SocketChannel.open(Class.forName("java.net.UnixDomainSocketAddress").getMethod("of", String::class.java).invoke(null, "$home/syncliko.sock") as SocketAddress)
        private val lines = LinkedBlockingQueue<String>()

        init {
            thread(isDaemon = true) {
                val pending = java.io.ByteArrayOutputStream()
                val buffer = ByteBuffer.allocate(65_536)
                try {
                    while (channel.read(buffer) >= 0) {
                        for (i in 0 until buffer.position()) buffer[i].let { b -> if (b == '\n'.code.toByte()) { lines += pending.toString("UTF-8"); pending.reset() } else pending.write(b.toInt()) }
                        buffer.clear()
                    }
                } catch (_: ClosedChannelException) {
                } catch (_: java.io.IOException) {
                }
            }
        }

        fun say(what: String, vararg fields: Pair<String, Any>) {
            val request = buildJsonObject {
                put("do", JsonPrimitive(what))
                for ((k, v) in fields) put(k, when (v) { is Boolean -> JsonPrimitive(v); is List<*> -> JsonArray(v.map { JsonPrimitive("$it") }); else -> JsonPrimitive("$v") })
            }
            val bytes = ByteBuffer.wrap("$request\n".encodeToByteArray())
            while (bytes.hasRemaining()) channel.write(bytes)
        }

        fun next(what: String): JsonObject = Message.json.parseToJsonElement(assertNotNull(lines.poll(WAIT_MS, TimeUnit.MILLISECONDS), "$name: no $what")).jsonObject
        fun next(what: String, check: (JsonObject) -> Boolean): JsonObject { while (true) next(what).let { if (check(it)) return it } }
        override fun close() = channel.close()
    }

    private fun JsonObject.text(name: String) = getValue(name).jsonPrimitive.content
    private val JsonObject.kind get() = text("is")

    private fun ask(what: String, vararg fields: Pair<String, Any>): JsonObject = Client().use { it.say(what, *fields); it.next(what) }.also { if (it.kind == "error") error("$name: $it") }
    private fun status() = ask("status")

    private fun start(): Process {
        val socket = File(home, "syncliko.sock")
        socket.delete()
        val arguments = mutableListOf(binary.path, "run", "--no-discovery", "--port", "$port", "--name", name)
        if (headless) arguments += "--headless"
        val process = ProcessBuilder(arguments).redirectErrorStream(true).redirectOutput(File(home, "log")).apply {
            environment()["SYNCLIKO_HOME"] = home.path
            environment()["SYNCLIKO_RECEIVED"] = received.path
        }.start()
        val end = System.nanoTime() + WAIT_MS * 1_000_000
        // For a moment the file is there, but nobody listens yet.
        while (runCatching { Client().close() }.isFailure) {
            check(process.isAlive && System.nanoTime() < end) { "the reference doesn't start: ${File(home, "log").readText()}" }
            Thread.sleep(50)
        }
        return process
    }

    private fun watch() = Client().apply { say("watch"); assertEquals("ok", next("watch").text("is")) }

    override suspend fun invite(): String = withContext(Dispatchers.IO) {
        pairing?.let { old ->
            // The reference closes whatever window is open when it notices that a client is gone, a newer one, too. After a
            // pairing it has nothing to close.
            if (answered) old.next("the end of the last pairing")
            old.close()
            if (!answered) delay(500)
            answered = false
        }
        repeat(100) {
            val c = Client()
            c.say("pair")
            val answer = c.next("invite")
            if (answer.kind == "invite") { pairing = c; return@withContext local(answer.text("url")) }
            c.close()
            delay(50)
        }
        error("$name doesn't invite")
    }
    override suspend fun digits(): String = withContext(Dispatchers.IO) { assertNotNull(pairing).next("digits").also { assertEquals("compare", it.kind, "$it") }.text("digits") }
    override suspend fun answer(yes: Boolean) = withContext(Dispatchers.IO) { assertNotNull(pairing).say("answer", "yes" to yes); answered = true }

    private suspend fun copy(content: ByteArray, vararg more: Pair<String, Any>) { withContext(Dispatchers.IO) { ask("copy", "data" to Base64.getEncoder().encodeToString(content), *more) } }
    override suspend fun copyText(text: String) = copy(text.encodeToByteArray())
    override suspend fun copyImage(content: ByteArray) = copy(content, "mime" to "image/png")

    private fun clipOf(j: JsonObject): Clip {
        val content = Base64.getDecoder().decode(j.text("data"))
        return Clip(ClipHeader(createdAt = 0, id = j.text("id"), kind = j.text("kind"), mime = j.text("mime"), sensitive = j.getValue("secret").jsonPrimitive.boolean, sha256 = "", size = content.size.toLong()), content)
    }
    override suspend fun gets(what: String, check: (Clip) -> Boolean): Clip =
        withContext(Dispatchers.IO) { clipOf(events.next(what) { it.kind in setOf("clip", "offered") && check(clipOf(it)) }) }
    suspend fun event(kind: String): JsonObject = withContext(Dispatchers.IO) { events.next(kind) { it.kind == kind } }
    suspend fun give(key: Id, yes: Boolean) = withContext(Dispatchers.IO) { ask("give", "key" to key, "yes" to yes); Unit }
    /** Asks for the clipboard, and waits for the answer. */
    fun paste() = ask("paste", "ask" to true)

    override suspend fun connected(): Set<Id> = withContext(Dispatchers.IO) {
        status().getValue("devices").jsonArray.map { it.jsonObject }.filter { it.text("state") in setOf("connected", "overlay") }.map { Id.parse(it.text("key"))!! }.toSet()
    }
    suspend fun members(): Map<String, String?> = withContext(Dispatchers.IO) { status().getValue("devices").jsonArray.map { it.jsonObject }.associate { it.text("name") to it["addedBy"]?.jsonPrimitive?.content } }
    override suspend fun remove(key: Id) = withContext(Dispatchers.IO) { ask("remove", "keys" to listOf(key)); Unit }
    override suspend fun sendFile(to: Id, file: File) = withContext(Dispatchers.IO) { ask("send", "path" to file.path, "to" to to); Unit }
    override suspend fun file(): File = withContext(Dispatchers.IO) { File(events.next("file") { it.kind == "file" && it.text("state") == "done" && !it.getValue("sending").jsonPrimitive.boolean }.text("path")) }

    override suspend fun restart() = withContext(Dispatchers.IO) {
        stop()
        process = start()
        events = watch()
    }

    fun stop() {
        events.close()
        pairing?.close()
        pairing = null
        answered = false
        process.destroy()
        if (!process.waitFor(5, TimeUnit.SECONDS)) process.destroyForcibly().waitFor()
    }

    override fun close() { stop(); home.deleteRecursively() }

    companion object {
        val binary = File(System.getProperty("syncliko.reference"))
    }
}
