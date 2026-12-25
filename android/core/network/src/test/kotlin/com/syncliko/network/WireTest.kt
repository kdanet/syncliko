package com.syncliko.network

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Rule
import org.junit.rules.Timeout
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.atomic.AtomicInteger
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import kotlin.concurrent.thread
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** One connection whose other end doesn't behave. */
class WireTest {
    @get:Rule val limit: Timeout = Timeout.seconds(120)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val open = mutableListOf<AutoCloseable>()
    private val local = InetAddress.getByName("127.0.0.1")

    @After fun closeAll() { open.forEach { runCatching { it.close() } }; scope.cancel() }

    private fun now() = System.nanoTime() / 1_000_000

    /** Our end, and the bare socket at the other one. */
    private suspend fun connection(): Pair<Secured, SSLSocket> {
        val other = SoftIdentity()
        val server = Tls.context(other, null).serverSocketFactory.createServerSocket(0, 1, local) as SSLServerSocket
        open += server
        server.sslParameters = Tls.parameters(server.sslParameters).apply { needClientAuth = true }
        val there = scope.async(Dispatchers.IO) { (server.accept() as SSLSocket).apply { startHandshake() } }
        val here = Tls.connect(SoftIdentity(), Socket(), "127.0.0.1", server.localPort, other.key)
        return here to there.await().also { open += it }
    }

    private fun wire(secured: Secured, received: suspend (Message) -> Unit = {}, closed: (String) -> Unit = {}) = Wire(secured, scope, ::now, {}, received, closed)

    @Test fun hangsUpOnSomebodyWhoDoesntRead() = runBlocking {
        val (here, _) = connection()
        val wire = wire(here)
        repeat(50) { wire.send(NetStatement(), ByteArray(1_000_000)) }
        delay(500)
        wire.close()
        withTimeout(Wire.LINGER_MS + 10_000) { wire.join() }
    }

    @Test fun answersDontPileUp() = runBlocking {
        val (here, there) = connection()
        val why = CompletableDeferred<String>()
        wire(here, closed = { why.complete(it) })
        // Asks and asks, and never reads.
        val pings = ByteArray(1_000).let { Message(Ping(1)).encode().encode() }.let { one -> ByteArray(one.size * 1_000) { one[it % one.size] } }
        thread(isDaemon = true) { runCatching { while (true) there.outputStream.write(pings) } }
        assertEquals("the other side doesn't listen", withTimeout(25_000) { why.await() })
    }

    @Test fun readsNoFasterThanItsMessagesAreTaken() = runBlocking {
        val (here, there) = connection()
        val (taken, go) = AtomicInteger() to CompletableDeferred<Unit>()
        wire(here, received = { taken.incrementAndGet(); go.await() })
        val piece = Message(ClipChunk("a", 0), ByteArray(1_000)).encode().encode()
        thread(isDaemon = true) { runCatching { repeat(100) { there.outputStream.write(piece) } } }
        until("there") { taken.get() > 0 }
        delay(500)
        assertEquals(1, taken.get())
        go.complete(Unit)
        until("all there") { taken.get() == 100 }
    }

    @Test fun aCallThatDripsComesToAnEnd() = runBlocking {
        val server = ServerSocket(0, 1, local).also { open += it }
        // The beginning of a very long handshake message, a byte now and then.
        thread(isDaemon = true) {
            runCatching {
                val s = server.accept()
                s.outputStream.write(byteArrayOf(0x16, 3, 3, 0x40, 0))
                while (true) { s.outputStream.write(2); Thread.sleep(1_000) }
            }
        }
        val race = Race(SoftIdentity(), listOf(Endpoint("127.0.0.1", "lan", server.localPort)), null)
        assertNull(withTimeout(30_000) { race.run(scope) })
        assertEquals("too slow", race.problem)
    }

    @Test fun placesAreReadWithoutAsking() {
        val overlay = listOf("100.64.0.1", "100.127.255.1", "fd7a:115c:a1e0::1", "fc00::1", "mac.tail1234.ts.net")
        // Those that are almost addresses would be looked up in the DNS.
        val lan = listOf("192.168.1.2", "100.63.0.1", "100.128.0.1", "2001:db8::1", "::1", "999.1.1.1", "x:y", "100.64.example.com", "mac.local", "")
        overlay.forEach { assertEquals("overlay", endpoint(it, 1).kind, it) }
        val started = now()
        lan.forEach { assertEquals("lan", endpoint(it, 1).kind, it) }
        assertTrue(now() - started < 1_000)
    }
}
