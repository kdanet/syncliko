package com.syncliko.transport

import com.syncliko.protocol.Ack
import com.syncliko.protocol.Clip
import com.syncliko.protocol.ClipAssembler
import com.syncliko.protocol.ClipKind
import com.syncliko.protocol.Endpoint
import com.syncliko.protocol.Endpoints
import com.syncliko.protocol.FilePosition
import com.syncliko.protocol.Frame
import com.syncliko.protocol.Hello
import com.syncliko.protocol.Message
import com.syncliko.protocol.PairingInvite
import com.syncliko.protocol.Platform
import com.syncliko.protocol.ProtocolError
import com.syncliko.protocol.SynclikoProtocol
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineExceptionHandler
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.bouncycastle.asn1.x500.X500Name
import org.bouncycastle.cert.jcajce.JcaX509CertificateConverter
import org.bouncycastle.cert.jcajce.JcaX509v3CertificateBuilder
import org.bouncycastle.operator.jcajce.JcaContentSignerBuilder
import org.junit.Assume.assumeTrue
import java.io.DataInputStream
import java.io.File
import java.math.BigInteger
import java.net.InetAddress
import java.nio.file.Files
import java.security.KeyPairGenerator
import java.security.spec.ECGenParameterSpec
import java.util.Date
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import kotlin.concurrent.thread
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertIs
import kotlin.test.assertTrue

/** Self-signed P-256 identity, like the one Android Keystore generates on the phone. */
fun testIdentity(cn: String): DeviceIdentity {
    val pair = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()
    val name = X500Name("CN=$cn")
    val now = System.currentTimeMillis()
    val holder = JcaX509v3CertificateBuilder(name, BigInteger.valueOf(now), Date(now - 86_400_000), Date(now + 86_400_000L * 365), name, pair.public)
        .build(JcaContentSignerBuilder("SHA256withECDSA").build(pair.private))
    return Tls.identityOf(pair.private, JcaX509CertificateConverter().getCertificate(holder))
}

/** On 127.0.0.1 itself: a wildcard socket can get a port some other program already serves there. */
private fun SSLContext.loopbackServer() =
    serverSocketFactory.createServerSocket(0, 50, InetAddress.getByName("127.0.0.1")) as SSLServerSocket

/** Minimal JVM stand-in for the Mac server: hello exchange, endpoints, then echoes one clip back. */
class FakeMacServer(val identity: DeviceIdentity, trustedClient: ByteArray) {
    val server: SSLServerSocket = Tls.context(identity) { it.contentEquals(trustedClient) }.loopbackServer().apply {
        needClientAuth = true
        enabledProtocols = arrayOf("TLSv1.3")
    }
    val port get() = server.localPort
    val received = AtomicReference<Clip?>()

    init {
        thread(isDaemon = true) {
            runCatching {
                val socket = server.accept() as SSLSocket
                val input = DataInputStream(socket.inputStream)
                val out = socket.outputStream
                fun send(m: Message) = out.write(SynclikoProtocol.encode(m).encode()).also { out.flush() }
                val hello = SynclikoProtocol.decode(Frame.read(input))
                check(hello is Message.HelloMsg)
                send(Message.HelloMsg(Hello("test", "mac-1", "Fake Mac", platform = Platform.MACOS)))
                send(Message.EndpointsMsg(Endpoints(listOf(Endpoint(host = "127.0.0.1", kind = Endpoint.Kind.LAN, port = port)))))
                while (true) {
                    when (val m = SynclikoProtocol.decode(Frame.read(input))) {
                        is Message.ClipMsg -> {
                            received.set(Clip(m.header, m.data))
                            // Reply with a large chunked image to exercise reassembly.
                            val image = Clip.make(ClipKind.IMAGE, "image/png", ByteArray(600_000) { (it % 249).toByte() }, "mac-1")
                            image.messages().forEach(::send)
                        }
                        else -> Unit
                    }
                }
            }
        }
    }
}

/** A server whose connections run [talk]; accepts any number of them. */
class ScriptedMac(val identity: DeviceIdentity, private val accept: (ByteArray) -> Boolean, private val talk: ScriptedMac.(SSLSocket) -> Unit) : AutoCloseable {
    val server: SSLServerSocket = Tls.context(identity, accept).loopbackServer().apply {
        needClientAuth = true
        enabledProtocols = arrayOf("TLSv1.3")
    }
    val port get() = server.localPort
    private val sockets = CopyOnWriteArrayList<SSLSocket>()

    init {
        thread(isDaemon = true) {
            runCatching {
                while (true) {
                    val socket = server.accept() as SSLSocket
                    sockets += socket
                    thread(isDaemon = true) { runCatching { talk(socket) }; runCatching { socket.close() } }
                }
            }
        }
    }

    fun SSLSocket.send(m: Message) = synchronized(this) { outputStream.write(SynclikoProtocol.encode(m).encode()); outputStream.flush() }
    fun target(name: String, id: String) = MacTarget(id, name, identity.fingerprint, listOf(HostPort("127.0.0.1", port, Endpoint.Kind.LAN)))
    fun invite() = PairingInvite(1, "mac", "Mac", identity.fingerprint, ByteArray(16), port, listOf("127.0.0.1"))

    override fun close() {
        server.close()
        sockets.forEach { runCatching { it.close() } }
    }
}

class TransportTest {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val phone = testIdentity("Phone")
    private val hello = Hello("test", "android-1", "Test Phone", platform = Platform.ANDROID)

    @AfterTest fun tearDown() = scope.cancel()

    @Test
    fun connectsSyncsAndReassembles() = runBlocking {
        val mac = testIdentity("Mac")
        val server = FakeMacServer(mac, phone.fingerprint)
        val client = SyncClient(phone, hello, scope)
        // A dead address first: the race must still pick the live one.
        client.start(MacTarget("mac-1", "Fake Mac", mac.fingerprint, listOf(HostPort("10.255.255.1", 9, Endpoint.Kind.LAN), HostPort("127.0.0.1", server.port, Endpoint.Kind.LAN))))
        val connected = withTimeout(10_000) { client.state.first { it is SyncClient.State.Connected } }
        assertIs<SyncClient.State.Connected>(connected)
        assertEquals("Fake Mac", connected.peer.deviceName)
        assertEquals(server.port, withTimeout(5_000) { client.endpoints.first() }.single().port)

        val text = Clip.text("Привет с телефона", "android-1")
        assertTrue(client.send(text))
        val image = withTimeout(5_000) { client.clips.first() }
        assertEquals(text, server.received.get())
        assertEquals(ClipKind.IMAGE, image.kind)
        assertEquals(600_000, image.content.size)
        client.stop()
    }

    private fun macNamed(name: String) = ScriptedMac(testIdentity(name), { true }) { socket ->
        val input = DataInputStream(socket.inputStream)
        while (true) if (SynclikoProtocol.decode(Frame.read(input)) is Message.HelloMsg) socket.send(Message.HelloMsg(Hello("test", name, name, platform = Platform.MACOS)))
    }

    @Test
    fun startingWithAnotherMacLeavesTheOldOne() = runBlocking {
        macNamed("Old").use { old ->
            macNamed("New").use { new ->
                val client = SyncClient(phone, hello, scope)
                client.start(old.target("Old", "old"))
                withTimeout(10_000) { client.state.first { (it as? SyncClient.State.Connected)?.peer?.deviceName == "Old" } }
                client.start(new.target("New", "new"))
                withTimeout(10_000) { client.state.first { (it as? SyncClient.State.Connected)?.peer?.deviceName == "New" } }
                client.stop()
            }
        }
    }

    /** The Mac only trusts unknown phones while its pairing window is open; otherwise TLS refuses the certificate. */
    @Test
    fun expiredCodeIsReportedAsSuch() = runBlocking {
        ScriptedMac(testIdentity("Mac"), { false }) { socket -> socket.startHandshake() }.use { mac ->
            var asked = false
            val outcome = withTimeout(10_000) { SyncClient.pair(phone, hello, mac.invite(), scope) { asked = true } }
            assertEquals(PairFailure.EXPIRED, assertIs<PairOutcome.Failed>(outcome).reason)
            assertEquals(false, asked, "must not ask to compare codes")
        }
    }

    /** Syncliko 0.3 on the Mac answers a phone it still trusts with "unauthorized". That's not an expired code. */
    @Test
    fun oldMacThatStillKnowsThePhoneIsNotAnExpiredCode() = runBlocking {
        ScriptedMac(testIdentity("Mac"), { true }) { socket ->
            Frame.read(DataInputStream(socket.inputStream))
            socket.send(Message.ErrorMsg(ProtocolError(ProtocolError.Code.UNAUTHORIZED, "not authenticated")))
        }.use { mac ->
            val outcome = withTimeout(10_000) { SyncClient.pair(phone, hello, mac.invite(), scope) }
            assertEquals(PairFailure.ALREADY_KNOWN, assertIs<PairOutcome.Failed>(outcome).reason)
        }
    }

    /** "Delivered" means the Mac said so; a clip it never confirmed comes back to be sent again. */
    /** While its pairing window is open, a Mac lets unknown phones in, and only then says that it doesn't know them. */
    @Test
    fun aRefusalCountsEvenIfTheMacHangsUpRightAfterIt() = runBlocking {
        ScriptedMac(testIdentity("Mac"), { true }) { socket ->
            socket.send(Message.ErrorMsg(ProtocolError(ProtocolError.Code.UNAUTHORIZED, "not authenticated")))
        }.use { mac ->
            repeat(20) {
                val client = SyncClient(phone, hello, scope)
                client.start(mac.target("Mac", "mac"))
                val waiting = withTimeout(10_000) { client.state.first { it is SyncClient.State.Waiting } }
                assertEquals(ConnectionProblem.MAC_FORGOT_PHONE, (waiting as SyncClient.State.Waiting).problem, waiting.error)
                client.stop()
            }
        }
    }

    @Test
    fun onlyConfirmedClipsCountAsDelivered() = runBlocking {
        var confirm = true
        ScriptedMac(testIdentity("Mac"), { true }) { socket ->
            val input = DataInputStream(socket.inputStream)
            socket.send(Message.HelloMsg(Hello("test", "mac", "Mac", platform = Platform.MACOS)))
            while (true) (SynclikoProtocol.decode(Frame.read(input)) as? Message.ClipMsg)?.let {
                if (confirm) socket.send(Message.AckMsg(Ack(it.header.id))) else socket.close()
            }
        }.use { mac ->
            val client = SyncClient(phone, hello, scope)
            val delivered = CopyOnWriteArrayList<String>()
            val returned = CopyOnWriteArrayList<String>()
            val watchers = listOf(scope.launch { client.delivered.collect { delivered += it } }, scope.launch { client.undelivered.collect { returned += it.id } })
            client.start(mac.target("Mac", "mac"))
            withTimeout(10_000) { client.state.first { it is SyncClient.State.Connected } }
            val first = Clip.text("confirmed", "android-1")
            assertTrue(client.send(first))
            withTimeout(5_000) { while (first.id !in delivered) delay(10) }
            confirm = false
            val second = Clip.text("lost", "android-1")
            assertTrue(client.send(second))
            withTimeout(5_000) { while (second.id !in returned) delay(10) }
            assertEquals(listOf(first.id), delivered.toList())
            assertEquals(listOf(second.id), returned.toList())
            watchers.forEach { it.cancel() }
            client.stop()
        }
    }

    /** Nothing is sent to a Mac that says it's paused, and the caller is told so. */
    @Test
    fun pausedMacGetsNoClips() = runBlocking {
        val clips = CopyOnWriteArrayList<String>()
        ScriptedMac(testIdentity("Mac"), { true }) { socket ->
            val input = DataInputStream(socket.inputStream)
            socket.send(Message.HelloMsg(Hello("test", "mac", "Mac", paused = true, platform = Platform.MACOS)))
            while (true) (SynclikoProtocol.decode(Frame.read(input)) as? Message.ClipMsg)?.let { clips += it.header.id }
        }.use { mac ->
            val client = SyncClient(phone, hello, scope)
            client.start(mac.target("Mac", "mac"))
            withTimeout(10_000) { client.state.first { it is SyncClient.State.Connected } }
            assertEquals(false, client.send(Clip.text("no", "android-1")))
            delay(300)
            assertEquals(emptyList(), clips.toList())
            client.stop()
        }
    }

    /** The Mac hangs up right after the handshake (it forgot this phone): that's an event, never a crash. */
    @Test
    fun survivesImmediateHangUps() = runBlocking {
        val crashes = CopyOnWriteArrayList<Throwable>()
        val guarded = CoroutineScope(SupervisorJob() + Dispatchers.IO + CoroutineExceptionHandler { _, e -> crashes += e })
        val mac = testIdentity("Mac")
        ScriptedMac(mac, { true }) { socket -> socket.startHandshake() }.use { server ->
            repeat(60) { i ->
                val socket = Tls.connect(phone, "127.0.0.1", server.port, mac.fingerprint)
                delay((i % 6).toLong())
                val session = Session(socket, guarded)
                session.send(Message.HelloMsg(hello))
                withTimeout(5_000) { session.events.first { it is Session.Event.Closed } }
            }
        }
        guarded.cancel()
        assertEquals(emptyList(), crashes.toList())
    }

    @Test
    fun cancelledPairingHangsUp() = runBlocking {
        val hungUp = CompletableDeferred<Unit>()
        ScriptedMac(testIdentity("Mac"), { true }) { socket ->
            val input = DataInputStream(socket.inputStream)
            try { while (true) Frame.read(input) } finally { hungUp.complete(Unit) }
        }.use { mac ->
            val waiting = CompletableDeferred<Unit>()
            val job = scope.launch { SyncClient.pair(phone, hello, mac.invite(), scope) { waiting.complete(Unit) } }
            withTimeout(10_000) { waiting.await() }
            job.cancel()
            withTimeout(5_000) { hungUp.await() }
            assertTrue(job.isCancelled)
        }
    }

    @Test
    fun reportsAPausedMacAndItsReturn() = runBlocking {
        lateinit var toPhone: (Message) -> Unit
        ScriptedMac(testIdentity("Mac"), { true }) { socket ->
            toPhone = { socket.send(it) }
            socket.send(Message.HelloMsg(Hello("test", "mac", "Mac", paused = true, platform = Platform.MACOS)))
            val input = DataInputStream(socket.inputStream)
            while (true) Frame.read(input)
        }.use { mac ->
            val client = SyncClient(phone, hello, scope)
            client.start(mac.target("Mac", "mac"))
            withTimeout(10_000) { client.state.first { (it as? SyncClient.State.Connected)?.peer?.paused == true } }
            toPhone(Message.HelloMsg(Hello("test", "mac", "Mac", paused = false, platform = Platform.MACOS)))
            withTimeout(5_000) { client.state.first { (it as? SyncClient.State.Connected)?.peer?.paused == false } }
            client.stop()
        }
    }

    /** The network comes back while an attempt on the dead one is still running: the next one mustn't wait out the backoff. */
    @Test
    fun wakeDuringAFailingAttemptIsNotLost() = runBlocking {
        val closed = java.net.ServerSocket(0).use { it.localPort }
        val client = SyncClient(phone, hello, scope, discover = { delay(300); emptyList() })
        client.start(MacTarget("mac", "Mac", ByteArray(32), listOf(HostPort("127.0.0.1", closed, Endpoint.Kind.LAN))))
        // Let the backoff grow past a few seconds, then wake it in the middle of an attempt.
        withTimeout(30_000) { client.state.first { it is SyncClient.State.Waiting && it.retryInMs > 5_000 } }
        client.reconnectNow()
        val running = withTimeout(5_000) { client.state.first { it is SyncClient.State.Connecting } } as SyncClient.State.Connecting
        client.reconnectNow()
        withTimeout(3_000) { client.state.first { it is SyncClient.State.Connecting && it.attempt > running.attempt } }
        client.stop()
    }

    /** Paused while the connection was being made: the Mac must still hear about it. */
    @Test
    fun pausingDuringTheHelloExchangeIsAnnounced() = runBlocking {
        val paused = CompletableDeferred<Unit>()
        ScriptedMac(testIdentity("Mac"), { true }) { socket ->
            val input = DataInputStream(socket.inputStream)
            Frame.read(input)
            Thread.sleep(600)
            socket.send(Message.HelloMsg(Hello("test", "mac", "Mac", platform = Platform.MACOS)))
            while (true) (SynclikoProtocol.decode(Frame.read(input)) as? Message.HelloMsg)?.let { if (it.hello.paused == true) paused.complete(Unit) }
        }.use { mac ->
            val client = SyncClient(phone, hello, scope)
            client.start(mac.target("Mac", "mac"))
            delay(400)
            client.setPaused(true)
            withTimeout(5_000) { paused.await() }
            client.stop()
        }
    }

    /** The Mac answers the phone's key for networks with its own, once it has let the phone in: in one more hello. */
    @Test
    fun theWayToANetworkComesInARepeatedHello() = runBlocking {
        val own = Hello("test", "mac", "Mac", platform = Platform.MACOS)
        ScriptedMac(testIdentity("Mac"), { true }) { socket ->
            val input = DataInputStream(socket.inputStream)
            Frame.read(input)
            socket.send(Message.HelloMsg(own))
            while (true) (SynclikoProtocol.decode(Frame.read(input)) as? Message.HelloMsg)?.let {
                if (it.hello.netKey == "phone") socket.send(Message.HelloMsg(own.copy(net = "n", netKey = "mac", netPort = 47833)))
            }
        }.use { mac ->
            val client = SyncClient(phone, hello, scope)
            client.start(mac.target("Mac", "mac"))
            withTimeout(10_000) { client.state.first { it is SyncClient.State.Connected } }
            client.setNetKey("phone")
            val told = withTimeout(5_000) { client.state.first { (it as? SyncClient.State.Connected)?.peer?.net != null } } as SyncClient.State.Connected
            assertEquals("mac" to 47833, told.peer.netKey to told.peer.netPort)
            client.stop()
        }
    }

    /** A big clip may be cut short by a newer one, but the newest always arrives, and arrives last. */
    @Test
    fun newestClipWins() = runBlocking {
        val received = CopyOnWriteArrayList<String>()
        ScriptedMac(testIdentity("Mac"), { true }) { socket ->
            val input = DataInputStream(socket.inputStream)
            val assembler = ClipAssembler()
            socket.send(Message.HelloMsg(Hello("test", "mac", "Mac", platform = Platform.MACOS)))
            while (true) {
                val clip = when (val m = SynclikoProtocol.decode(Frame.read(input))) {
                    is Message.ClipMsg -> assembler.begin(m.header, m.data)
                    is Message.ClipChunkMsg -> assembler.append(m.chunk, m.data).also { Thread.sleep(5) }
                    else -> null
                } ?: continue
                received += clip.id
                socket.send(Message.AckMsg(Ack(clip.id)))
            }
        }.use { mac ->
            val client = SyncClient(phone, hello, scope)
            client.start(mac.target("Mac", "mac"))
            withTimeout(10_000) { client.state.first { it is SyncClient.State.Connected } }
            val alone = Clip.make(ClipKind.IMAGE, "image/png", ByteArray(5_000_000), "android-1")
            assertTrue(client.send(alone))
            withTimeout(20_000) { while (alone.id !in received) delay(20) }
            assertTrue(client.send(Clip.make(ClipKind.IMAGE, "image/png", ByteArray(SynclikoProtocol.MAX_CLIP_SIZE), "android-1")))
            delay(50)
            val word = Clip.text("newest", "android-1")
            assertTrue(client.send(word))
            withTimeout(20_000) { while (word.id !in received) delay(20) }
            delay(500)
            assertEquals(word.id, received.last())
            assertIs<SyncClient.State.Connected>(client.state.value)
            client.stop()
        }
    }

    @Test
    fun refusesWrongServerPin() = runBlocking {
        val mac = testIdentity("Mac")
        val server = FakeMacServer(mac, phone.fingerprint)
        val client = SyncClient(phone, hello, scope)
        client.start(MacTarget("mac-1", "Fake Mac", testIdentity("Impostor").fingerprint, listOf(HostPort("127.0.0.1", server.port, Endpoint.Kind.LAN))))
        val waiting = withTimeout(10_000) { client.state.first { it is SyncClient.State.Waiting } }
        assertIs<SyncClient.State.Waiting>(waiting)
        assertEquals(ConnectionProblem.MAC_IDENTITY_CHANGED, waiting.problem, waiting.error)
        client.stop()
    }

    /** The router gave our Mac's address to the user's other Mac: that's no reason to call ours changed, or to wait for long. */
    @Test
    fun anAddressOfAnotherPairedMacIsOnlyDropped() = runBlocking {
        val attempts = AtomicInteger()
        ScriptedMac(testIdentity("Other"), { attempts.incrementAndGet(); true }) { socket -> socket.startHandshake() }.use { other ->
            macNamed("Mac").use { mac ->
                var found = emptyList<HostPort>()
                val stray = HostPort("127.0.0.1", other.port, Endpoint.Kind.LAN)
                val client = SyncClient(phone, hello, scope, discover = { found }, isAnotherMac = { it.contentEquals(other.identity.fingerprint) })
                val reported = CopyOnWriteArrayList<HostPort>()
                val problems = CopyOnWriteArrayList<ConnectionProblem>()
                val watchers = listOf(
                    scope.launch(Dispatchers.Unconfined) { client.foreignEndpoints.collect { reported += it } },
                    scope.launch(Dispatchers.Unconfined) { client.state.collect { (it as? SyncClient.State.Waiting)?.problem?.let(problems::add) } },
                )
                client.start(MacTarget("mac", "Mac", mac.identity.fingerprint, listOf(stray)))
                // Every further attempt has no address at all, and the backoff is the usual one, not a quarter of an hour.
                val waiting = withTimeout(10_000) { client.state.first { it is SyncClient.State.Waiting && it.error == "no known address for the Mac" } }
                assertTrue(assertIs<SyncClient.State.Waiting>(waiting).retryInMs < 5_000)
                assertEquals(listOf(stray), reported.toList())
                found = listOf(HostPort("127.0.0.1", mac.port, Endpoint.Kind.BONJOUR))
                client.reconnectNow()
                withTimeout(10_000) { client.state.first { (it as? SyncClient.State.Connected)?.peer?.deviceName == "Mac" } }
                assertEquals(emptyList(), problems.toList())
                watchers.forEach { it.cancel() }
                client.stop()
            }
        }
    }

    /** One address went to the other Mac, but at the remaining one there's somebody nobody knows. */
    @Test
    fun anUnknownCertificateIsStillAProblem() = runBlocking {
        ScriptedMac(testIdentity("Other"), { true }) { socket -> socket.startHandshake() }.use { other ->
            ScriptedMac(testIdentity("Reinstalled"), { true }) { socket -> socket.startHandshake() }.use { changed ->
                val client = SyncClient(phone, hello, scope, isAnotherMac = { it.contentEquals(other.identity.fingerprint) })
                val addresses = listOf(other, changed).map { HostPort("127.0.0.1", it.port, Endpoint.Kind.LAN) }
                client.start(MacTarget("mac", "Mac", testIdentity("Mac").fingerprint, addresses))
                val waiting = withTimeout(10_000) { client.state.first { (it as? SyncClient.State.Waiting)?.problem != null } }
                assertEquals(ConnectionProblem.MAC_IDENTITY_CHANGED, assertIs<SyncClient.State.Waiting>(waiting).problem)
                assertTrue(waiting.retryInMs > 60_000)
                client.stop()
            }
        }
    }

    /** The phone's screen goes off and on again: the loop that was stopped must not take the new connection down with it. */
    @Test
    fun stoppingAndStartingLeavesOneLivingConnection() = runBlocking {
        val open = AtomicInteger()
        val most = AtomicInteger()
        ScriptedMac(testIdentity("Mac"), { true }) { socket ->
            val input = DataInputStream(socket.inputStream)
            Frame.read(input)
            val now = open.incrementAndGet()
            most.updateAndGet { maxOf(it, now) }
            try {
                socket.send(Message.HelloMsg(Hello("test", "mac", "Mac", platform = Platform.MACOS)))
                while (true) Frame.read(input)
            } finally {
                open.decrementAndGet()
            }
        }.use { mac ->
            val client = SyncClient(phone, hello, scope)
            repeat(40) { i ->
                client.start(mac.target("Mac", "mac"))
                // At any point: before, during and after the handshake.
                if (i % 4 == 0) withTimeout(10_000) { client.state.first { it is SyncClient.State.Connected } } else delay(i % 10L)
                client.stop()
                assertEquals(SyncClient.State.Idle, client.state.value)
            }
            delay(200)
            assertEquals(SyncClient.State.Idle, client.state.value)
            client.start(mac.target("Mac", "mac"))
            withTimeout(10_000) { client.state.first { it is SyncClient.State.Connected } }
            val states = CopyOnWriteArrayList<SyncClient.State>()
            val watcher = scope.launch { client.state.collect { states += it } }
            delay(700)
            assertEquals(1, states.size, "$states")
            assertEquals(1, open.get())
            assertTrue(most.get() <= 2, "${most.get()} connections at once")
            watcher.cancel()
            client.stop()
        }
    }

    /** The loop that was stopped is stuck somewhere, and finishes when the next one has long been started. */
    @Test
    fun aLateLoopLeavesTheNewConnectionAlone() = runBlocking {
        val connections = AtomicInteger()
        ScriptedMac(testIdentity("Mac"), { true }) { socket ->
            connections.incrementAndGet()
            socket.send(Message.HelloMsg(Hello("test", "mac", "Mac", platform = Platform.MACOS)))
            val input = DataInputStream(socket.inputStream)
            while (true) Frame.read(input)
        }.use { mac ->
            val searches = AtomicInteger()
            val isStuck = CountDownLatch(1)
            val goOn = CountDownLatch(1)
            val client = SyncClient(phone, hello, scope, discover = {
                if (searches.getAndIncrement() == 0) { isStuck.countDown(); goOn.await() }
                emptyList()
            })
            client.start(mac.target("Mac", "mac"))
            isStuck.await()
            client.stop()
            client.start(mac.target("Mac", "mac"))
            delay(300)
            goOn.countDown()
            withTimeout(10_000) { client.state.first { it is SyncClient.State.Connected } }
            delay(300)
            assertIs<SyncClient.State.Connected>(client.state.value)
            assertEquals(1, connections.get())
            client.stop()
        }
    }

    /** However busy the connection was, nothing it still had to say may bring it back to life in the app's eyes. */
    @Test
    fun stoppedMeansStopped() = runBlocking {
        ScriptedMac(testIdentity("Mac"), { true }) { socket ->
            Frame.read(DataInputStream(socket.inputStream))
            while (true) socket.send(Message.HelloMsg(Hello("test", "mac", "Mac", platform = Platform.MACOS)))
        }.use { mac ->
            val client = SyncClient(phone, hello, scope)
            repeat(10) {
                client.start(mac.target("Mac", "mac"))
                withTimeout(10_000) { client.state.first { it is SyncClient.State.Connected } }
                delay(20)
                client.stop()
                delay(50)
                assertEquals(SyncClient.State.Idle, client.state.value)
            }
        }
    }

    @Test
    fun anAckMayBeLateWhileSomethingKeepsComing() {
        val acks = AckWatch()
        acks.expect("a", now = 0, transferMs = 1_000)
        assertEquals(false, acks.isOverdue(16_000, lastReceivedAt = 0))
        assertEquals(true, acks.isOverdue(16_001, lastReceivedAt = 0))
        assertEquals(false, acks.isOverdue(16_001, lastReceivedAt = 1_001))
        assertEquals(false, acks.isOverdue(120_000, lastReceivedAt = 119_999))
        assertEquals(true, acks.isOverdue(120_001, lastReceivedAt = 120_000)) // not for ever
        acks.arrived("a")
        assertEquals(false, acks.isOverdue(500_000, lastReceivedAt = 0))
        // A clip that takes longer than that to get there has its time.
        acks.expect("b", now = 0, transferMs = 200_000)
        assertEquals(false, acks.isOverdue(215_000, lastReceivedAt = 0))
    }

    private fun connect(mac: ScriptedMac, clock: () -> Long = System::currentTimeMillis) =
        Session(Tls.connect(phone, "127.0.0.1", mac.port, mac.identity.fingerprint), scope, clock)

    /** Behind a file the pong comes late; without one its absence means that the connection is dead. */
    @Test
    fun aProbeAllowsForAMovingFile() = runBlocking {
        ScriptedMac(testIdentity("Mac"), { true }) { socket ->
            val input = DataInputStream(socket.inputStream)
            while (true) Frame.read(input) // and never a pong
        }.use { mac ->
            val busy = connect(mac)
            busy.sendFileData(Message.FileChunkMsg(FilePosition("f", 0), ByteArray(1_000)))
            delay(200)
            assertTrue(busy.probe(300))
            assertTrue(busy.isOpen)
            busy.close()
            val idle = connect(mac)
            assertEquals(false, idle.probe(300))
            assertEquals(false, idle.isOpen)
        }
    }

    /** On a slow link a chunk takes a while. Its bytes are a sign of life long before it's complete. */
    @Test
    fun everyByteReceivedCounts() = runBlocking {
        val now = AtomicLong(1)
        val sendHalf = CountDownLatch(1)
        ScriptedMac(testIdentity("Mac"), { true }) { socket ->
            socket.startHandshake()
            sendHalf.await()
            val frame = SynclikoProtocol.encode(Message.FileChunkMsg(FilePosition("f", 0), ByteArray(100_000))).encode()
            socket.outputStream.write(frame, 0, 50_000)
            socket.outputStream.flush()
            Thread.sleep(5_000)
        }.use { mac ->
            val session = connect(mac, now::get)
            now.set(100)
            sendHalf.countDown()
            withTimeout(4_000) { while (session.lastReceivedAt != 100L) delay(5) }
            session.close()
        }
    }

    /**
     * Interop with the real Swift server. Run `swift run syncliko-probe serve --port 47999` in
     * mac/Packages/SynclikoCore, then: SYNCLIKO_INVITE='<url it prints>' SYNCLIKO_HOST=127.0.0.1 ./gradlew :core:transport:test
     */
    @Test
    fun interopWithSwiftServer() = runBlocking<Unit> {
        val url = System.getProperty("syncliko.invite")
        assumeTrue("set SYNCLIKO_INVITE to run", url != null)
        val invite = PairingInvite.parse(url!!)!!
        val host = System.getProperty("syncliko.host")
        val effective = if (host != null) invite.copy(hosts = listOf(host)) else invite
        val outcome = SyncClient.pair(phone, hello, effective, scope)
        assertIs<PairOutcome.Paired>(outcome, (outcome as? PairOutcome.Failed)?.detail)
        println("paired with ${outcome.target.name}")

        val folder = Files.createTempDirectory("syncliko-interop").toFile()
        val client = SyncClient(phone, hello, scope, fileSinks = DiskSinks(folder))
        client.start(outcome.target)
        val connected = withTimeout(10_000) { client.state.first { it is SyncClient.State.Connected } }
        println("connected: $connected")
        val endpoints = withTimeout(5_000) { client.endpoints.first() }
        println("endpoints from Mac: $endpoints")
        assertTrue(client.send(Clip.text("Hello from Kotlin 🤖 ${System.currentTimeMillis()}", "android-1")))
        assertTrue(client.send(Clip.make(ClipKind.IMAGE, "image/png", ByteArray(700_000) { (it % 247).toByte() }, "android-1")))
        val file = File(folder, "interop.bin").apply { writeBytes(ByteArray(5_000_000) { (it % 241).toByte() }) }
        val files = client.files!!
        files.send(DiskSource(file))
        val sent = withTimeout(20_000) { files.transfers.first { list -> list.any { it.isOver } } }.single()
        assertEquals(FileTransfer.State.Finished(null), sent.state)
        client.stop()
        folder.deleteRecursively()
    }
}
