package com.syncliko.network

import kotlinx.coroutines.CoroutineExceptionHandler
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import java.io.ByteArrayInputStream
import java.io.File
import java.io.RandomAccessFile
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.Signature
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate
import java.security.spec.ECGenParameterSpec
import kotlin.test.fail

/** A key in memory, with a certificate like the one Android Keystore makes. */
class SoftIdentity(private val pair: KeyPair = newKey()) : Identity {
    override val privateKey get() = pair.private
    override val certificate: X509Certificate = CertificateFactory.getInstance("X.509").generateCertificate(ByteArrayInputStream(selfSigned(pair))) as X509Certificate
    /** Fails to sign as Android Keystore does now and then. */
    @Volatile var isBroken = false
    override fun sign(message: ByteArray) = if (isBroken) throw java.security.ProviderException("not now") else super.sign(message)

    private companion object {
        fun newKey(): KeyPair = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp384r1")) }.generateKeyPair()

        fun der(tag: Int, vararg parts: ByteArray): ByteArray {
            val body = parts.fold(ByteArray(0), ByteArray::plus)
            val n = body.size
            val length = when { n < 0x80 -> intArrayOf(n); n < 0x100 -> intArrayOf(0x81, n); else -> intArrayOf(0x82, n shr 8, n and 0xFF) }
            return byteArrayOf(tag.toByte()) + length.map { it.toByte() }.toByteArray() + body
        }

        fun bytes(vararg b: Int) = b.map { it.toByte() }.toByteArray()

        fun selfSigned(pair: KeyPair): ByteArray {
            val algorithm = der(0x30, der(0x06, bytes(0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x03))) // ecdsa-with-SHA384
            val name = der(0x30, der(0x31, der(0x30, der(0x06, bytes(0x55, 0x04, 0x03)), der(0x0c, "Syncliko".encodeToByteArray()))))
            val validity = der(0x30, der(0x17, "260101000000Z".encodeToByteArray()), der(0x18, "20760101000000Z".encodeToByteArray()))
            val tbs = der(0x30, der(0xa0, der(0x02, bytes(2))), der(0x02, bytes(1)), algorithm, name, validity, name, pair.public.encoded)
            val signature = Signature.getInstance("SHA384withECDSA").run { initSign(pair.private); update(tbs); sign() }
            return der(0x30, tbs, algorithm, der(0x03, bytes(0), signature))
        }
    }
}

class MemoryStorage : Storage {
    @Volatile var text: String? = null
    override fun load() = text
    override fun save(state: String) { text = state }
}

class DiskFile(private val file: File, override val name: String = file.name) : FileSource {
    private val input = RandomAccessFile(file, "r")
    @Volatile var isClosed = false
    override val mime = "application/octet-stream"
    override val size = file.length()
    override fun read(position: Long, buffer: ByteArray, length: Int): Int { input.seek(position); return input.read(buffer, 0, length) }
    override fun close() { isClosed = true; input.close() }
}

class FolderSinks(private val folder: File) : FileSinks {
    @Volatile var free = Long.MAX_VALUE
    /** Called before a piece is written, and before a finished file gets its name. */
    @Volatile var onWrite: () -> Unit = {}
    @Volatile var onCommit: () -> Unit = {}
    override fun freeBytes() = free
    override fun create(name: String, mime: String, size: Long?): FileSink = object : FileSink {
        private val temporary = File.createTempFile("part", null, folder.apply { mkdirs() })
        private val output = temporary.outputStream()
        override fun write(data: ByteArray) { onWrite(); output.write(data) }
        override fun commit(): String {
            onCommit()
            output.close()
            val dot = name.lastIndexOf('.').takeIf { it > 0 } ?: name.length
            val place = generateSequence(1) { it + 1 }.map { File(folder, if (it == 1) name else name.substring(0, dot) + " $it" + name.substring(dot)) }.first { !it.exists() }
            check(temporary.renameTo(place))
            return place.path
        }
        override fun discard() { output.close(); temporary.delete() }
    }
}

const val WAIT_MS = 40_000L // the machine that runs this may be busy

/** Checks again and again. For what no event tells. */
suspend fun until(what: String, check: suspend () -> Boolean) {
    withTimeoutOrNull(WAIT_MS) { while (!check()) kotlinx.coroutines.delay(50) } ?: fail("not $what")
}

/** A node with all that happens to it. */
class Phone private constructor(val name: String, val node: Node, val identity: SoftIdentity, val storage: MemoryStorage, val sinks: FolderSinks, private val scope: CoroutineScope) {
    private val events = Channel<Event>(Channel.UNLIMITED)
    /** How far its clock is ahead of the real one, in ms. */
    @Volatile var ahead = 0L

    suspend fun <T : Any> wait(what: String, take: (Event) -> T?): T {
        val skipped = mutableListOf<String>()
        return withTimeoutOrNull(WAIT_MS) {
            while (true) { val e = events.receive(); take(e)?.let { return@withTimeoutOrNull it }; skipped += "$e" }
            @Suppress("UNREACHABLE_CODE") null
        } ?: fail("$name: no $what, but $skipped; ${node.state.value}")
    }

    suspend fun gets(text: String): Clip = wait("“$text”") { e -> (e as? Event.Received)?.clip?.takeIf { it.text == text && e.apply } }

    suspend fun until(what: String, check: (Status) -> Boolean): Status =
        withTimeoutOrNull(WAIT_MS) { node.state.first(check) } ?: fail("$name is not $what: ${node.state.value}")

    suspend fun sees(count: Int) = until("connected to $count") { s -> s.devices.count { it.link == Link.CONNECTED || it.link == Link.OVERLAY } == count }

    /** What the app hears from Bonjour when [computer] announces itself in the network [net]. */
    fun hearsOf(computer: Computer, net: Id = node.state.value.nets.first(), instance: String = "x${computer.port}") =
        node.found(instance, "somebodyelse," + Node.tag(net, instance), listOf("fe80::1", "127.0.0.1"), computer.port)

    /** Neither says goodbye nor saves anything more, like a process that is killed. */
    fun kill() { scope.coroutineContext[kotlinx.coroutines.Job]!!.cancel() }

    companion object {
        suspend fun open(
            name: String, folder: File, headless: Boolean = false, links: Int = 3, identity: SoftIdentity = SoftIdentity(), storage: MemoryStorage = MemoryStorage(),
        ): Phone {
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default + CoroutineExceptionHandler { _, e -> e.printStackTrace() })
            val sinks = FolderSinks(File(folder, "$name received"))
            val log = System.getenv("SYNCLIKO_LOG") != null
            var phone: Phone? = null
            val node = Node.open(identity, Node.Config(name, "test", "0", headless, links), storage, sinks, scope, { System.nanoTime() / 1_000_000 + (phone?.ahead ?: 0) }) { if (log) println("$name: $it") }
            return Phone(name, node, identity, storage, sinks, scope).also { phone = it }.listen()
        }
    }

    private suspend fun listen(): Phone {
        val listening = kotlinx.coroutines.CompletableDeferred<Unit>()
        scope.launch(Dispatchers.Unconfined) { listening.complete(Unit); node.events.collect { events.trySend(it) } }
        listening.await()
        node.start()
        return this
    }
}

/** What the scenarios need of a computer. Clips and files it gets are kept until asked for. */
interface Computer : AutoCloseable {
    val key: Id
    val port: Int
    /** An invite to 127.0.0.1, in a pairing window that closes with the next pairing. */
    suspend fun invite(): String
    /** The digits of the pairing under way. */
    suspend fun digits(): String
    suspend fun answer(yes: Boolean)
    suspend fun copyText(text: String)
    suspend fun copyImage(content: ByteArray)
    suspend fun gets(what: String, check: (Clip) -> Boolean): Clip
    suspend fun connected(): Set<Id>
    suspend fun remove(key: Id)
    suspend fun sendFile(to: Id, file: File)
    /** The next file that arrived completely. */
    suspend fun file(): File
    /** Ends it, and starts it again with the same key, port and networks. */
    suspend fun restart()
}

suspend fun Computer.getsText(text: String) = gets("“$text”") { it.text == text }
suspend fun Computer.sees(count: Int) = until("connected to $count") { connected().size == count }

/** Both users say yes. */
suspend fun Phone.pair(computer: Computer, separate: Boolean = false, limited: Boolean? = null): Event.Compare {
    node.join(computer.invite(), separate)
    val compare = wait("digits") { if (it is Event.PairingFailed) fail("$it") else it as? Event.Compare }
    kotlin.test.assertEquals(computer.digits(), compare.digits)
    computer.answer(true)
    node.answer(true, limited)
    wait("pairing") { it as? Event.Paired }
    return compare
}

fun local(url: String) = Invite.parse(url)!!.let { Invite(it.key, it.token, it.port, listOf("127.0.0.1")).url() }
