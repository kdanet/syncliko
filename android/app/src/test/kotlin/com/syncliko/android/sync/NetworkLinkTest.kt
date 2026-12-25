package com.syncliko.android.sync

import com.syncliko.android.core.KeyVault
import com.syncliko.android.core.NetDevice
import com.syncliko.android.core.NetworkIdentity
import com.syncliko.android.core.NetworkMemory
import com.syncliko.network.Event
import com.syncliko.network.Id
import com.syncliko.network.Node
import com.syncliko.network.Storage
import com.syncliko.protocol.Clip
import com.syncliko.protocol.ClipAssembler
import com.syncliko.protocol.ClipKind
import com.syncliko.protocol.FileOffer
import com.syncliko.transport.FileSink
import com.syncliko.transport.FileSinks
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.bouncycastle.asn1.x500.X500Name
import org.bouncycastle.cert.jcajce.JcaX509CertificateConverter
import org.bouncycastle.cert.jcajce.JcaX509v3CertificateBuilder
import org.bouncycastle.operator.jcajce.JcaContentSignerBuilder
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.math.BigInteger
import java.security.KeyPairGenerator
import java.security.PrivateKey
import java.security.UnrecoverableKeyException
import java.security.cert.X509Certificate
import java.security.spec.ECGenParameterSpec
import java.util.Date
import java.util.concurrent.CopyOnWriteArrayList

/** A key for networks in memory. */
internal class Vault : KeyVault {
    var isLocked = false
    private var key: PrivateKey? = null
    private var issued: X509Certificate? = null
    override fun key() = if (isLocked) throw UnrecoverableKeyException("not now") else key
    override fun certificate() = issued
    override fun generate() {
        val pair = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp384r1")) }.generateKeyPair()
        val (name, now) = X500Name("CN=Test") to System.currentTimeMillis()
        val holder = JcaX509v3CertificateBuilder(name, BigInteger.ONE, Date(now), Date(now + 86_400_000L), name, pair.public).build(JcaContentSignerBuilder("SHA384withECDSA").build(pair.private))
        issued = JcaX509CertificateConverter().getCertificate(holder)
        key = pair.private
    }
    override fun delete() { key = null; issued = null }
}

internal class Memory(override var devices: List<NetDevice> = emptyList()) : NetworkMemory {
    override var ownKey: String? = null
    override var copyAt = 0L
}

internal class Saved(@Volatile var text: String? = null) : Storage {
    override fun load() = text
    override fun save(state: String) { text = state }
}

/** With a real node, but nobody to talk to: that's for [NetworkLinkWithComputerTest]. */
class NetworkLinkTest {
    private object NoSinks : FileSinks {
        override fun freeBytes() = 0L
        override fun create(offer: FileOffer): FileSink = throw UnsupportedOperationException()
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val vault = Vault()
    private val memory = Memory()
    private val saved = Saved()
    private val events = CopyOnWriteArrayList<Event>()
    private var conversions = 0
    private var converted: Pair<String, ByteArray>? = "image/jpeg" to byteArrayOf(1, 2, 3)

    @After fun tearDown() = scope.cancel()

    private fun link(memory: Memory = this.memory) = NetworkLink(
        NetworkIdentity(vault) {}, Node.Config("Phone", "android", "0"), saved, memory, NoSinks, scope, { System.nanoTime() / 1_000_000 }, {},
        convert = { conversions++; converted }, log = {}, onChange = {}, onEvent = { events += it },
    )

    private suspend fun until(what: () -> Boolean) = withTimeout(10_000) { while (!what()) delay(10) }
    private val mac = NetDevice("${Id(ByteArray(32) { 1 })}", "Mac", "macos", nets = listOf("${Id(ByteArray(32) { 2 })}"))

    /** Early after the start Android may not give out the key. The devices are there all the same, and nothing asked for is lost. */
    @Test
    fun knowsItsDevicesBeforeTheKeyIsThere() = runBlocking {
        val memory = Memory(listOf(mac))
        vault.isLocked = true
        val link = link(memory)
        assertEquals(listOf("Mac"), link.with(emptyList()).map { it.label })
        assertNull(link.netKey)
        assertTrue(runCatching { link.open() }.exceptionOrNull() is UnrecoverableKeyException)
        assertFalse(link.isOpen)
        assertFalse("a copy waits in the outbox meanwhile", link.outbox.run { queue(Clip.text("one", "phone"), 5); flush() })
        val key = Id(ByteArray(32) { 3 })
        link.expect(key, Id(ByteArray(32) { 4 }), "Office", listOf("192.0.2.1"), 47833)
        link.start()

        vault.isLocked = false
        link.open()
        assertTrue(link.isOpen)
        assertNotNull(link.netKey)
        assertTrue(link.outbox.flush())
        // What was asked for has reached the node.
        until { saved.text?.contains("$key") == true }
        link.stop()
    }

    /** Unpaired while the key isn't there: the Mac that was to let this phone in must not bring itself back later. */
    @Test
    fun whoeverIsDroppedBeforeTheKeyIsThereStaysOut() = runBlocking {
        val (key, net) = Id(ByteArray(32) { 3 }) to Id(ByteArray(32) { 4 })
        val before = link()
        before.open()
        before.expect(key, net, "Office", listOf("192.0.2.1"), 47833)
        until { saved.text?.contains("$net") == true }
        // The next start.
        vault.isLocked = true
        val link = link()
        assertTrue(runCatching { link.open() }.isFailure)
        link.drop("$key")
        vault.isLocked = false
        link.open()
        until { saved.text?.contains("$net") == false }
        assertTrue(saved.text!!.contains("$key"))
    }

    /** The key is a new one, for example after the data of Keystore was lost: this phone is a stranger to its devices now. */
    @Test
    fun withANewKeyTheDevicesHaveToBePairedAgain() = runBlocking {
        val memory = Memory(listOf(mac)).apply { ownKey = "another one" }
        val link = link(memory)
        link.open()
        val state = link.with(emptyList()).single()
        assertEquals(DeviceStatus.NEEDS_PAIRING to ConnectionProblem.PHONE_KEY_REPLACED, state.status to state.problem)
        assertEquals("remembered for the next start", NetDevice.Lost.NEW_KEY, memory.devices.single().lost)
        assertNull("just off the list", link.remove(setOf(mac.id)))
        assertTrue(link.with(emptyList()).isEmpty() && memory.devices.isEmpty())
    }

    @Test
    fun aStateThatCantBeReadIsNotThrownAwayByItself() = runBlocking {
        saved.text = "{broken"
        val link = link()
        assertTrue(runCatching { link.open() }.isFailure)
        assertEquals("{broken", saved.text)
        // The user is pairing, so there's nothing left to save.
        link.open(mayReplace = true, setAside = { saved.text = null })
        assertTrue(link.isOpen)
        // Whatever comes of the pairing, it's told.
        link.join("syncliko://pair/AAAA", separate = null)
        until { events.any { it is Event.PairingFailed } }
    }

    @Test
    fun imagesAreConvertedForEverybody() = runBlocking {
        val link = link()
        link.open()
        fun image(mime: String) = Clip.make(ClipKind.IMAGE, mime, byteArrayOf(9), "phone")
        assertTrue(link.canSend(image("image/png")) && link.canSend(image("image/jpeg")))
        assertEquals(0, conversions)
        val photo = image("image/heic")
        assertTrue(link.canSend(photo))
        link.outbox.queue(photo, 0)
        assertTrue(link.outbox.flush())
        assertEquals("once for each", 1, conversions)
        until { runBlocking { link.current() } != null }
        val sent = link.current()!!
        assertEquals("image/jpeg" to photo.id, sent.header.mime to sent.id)
        assertArrayEquals(byteArrayOf(1, 2, 3), sent.content)
        converted = null
        assertFalse(link.canSend(image("image/svg+xml")))
    }

    /** Its id becomes the name of a file here. */
    @Test
    fun idsOfOthersAreMadeSafe() {
        val clip = com.syncliko.network.Clip.text("https://a.example")
        for (id in listOf("a_b", "../../x", clip.id)) {
            val here = com.syncliko.network.Clip(clip.header.copy(id = id), clip.content).toApp()!!
            assertTrue(here.id, ClipAssembler.ID_PATTERN.matches(here.id))
            assertEquals(ClipKind.URL to "https://a.example", here.kind to here.text)
        }
        assertNull(com.syncliko.network.Clip(clip.header.copy(kind = "hologram"), clip.content).toApp())
    }
}
