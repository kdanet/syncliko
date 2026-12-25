package com.syncliko.network

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.junit.After
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Rule
import org.junit.rules.TemporaryFolder
import org.junit.rules.Timeout
import java.io.File
import java.net.InetAddress
import java.net.ServerSocket
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** What a phone and a computer do together, the same with our own small computer and with the reference implementation. */
abstract class Scenarios {
    @get:Rule val folder = TemporaryFolder()
    @get:Rule val limit: Timeout = Timeout.seconds(240)
    private val open = mutableListOf<AutoCloseable>()

    protected abstract fun make(name: String): Computer
    protected fun computer(name: String) = make(name).also { open += it }
    protected suspend fun phone(name: String, headless: Boolean = false, links: Int = 3, identity: SoftIdentity = SoftIdentity(), storage: MemoryStorage = MemoryStorage()) =
        Phone.open(name, folder.root, headless, links, identity, storage).also { p -> open += AutoCloseable { p.kill() } }

    @After fun closeAll() = open.reversed().forEach { it.close() }

    protected fun bytes(size: Int) = ByteArray(size) { (it * 7 shr 3).toByte() }
    protected fun file(name: String, size: Int) = File(folder.root, name).apply { writeBytes(ByteArray(size) { (it xor (it shr 9)).toByte() }) }
    protected suspend fun Phone.getsFile(): File = File(assertNotNull(wait("file") { e ->
        val t = (e as? Event.File)?.transfer?.takeIf { !it.sending }
        check(t?.state !is Transfer.State.Failed) { "$t" }
        t?.state as? Transfer.State.Done
    }.location))

    @Test fun pairsAndCopiesBothWays() = runBlocking {
        val mac = computer("Mac")
        val phone = phone("Pixel")
        val compare = phone.pair(mac)
        assertEquals("Mac", compare.name)
        assertEquals(false to 2, compare.adds to compare.devices)
        phone.sees(1); mac.sees(1)

        mac.copyText("от Mac: 😀")
        val got = phone.gets("от Mac: 😀")
        assertEquals("${mac.key}", got.header.origin)
        assertEquals(1, phone.node.copy(Clip.text("с телефона\r\nдве строки")))
        mac.getsText("с телефона\nдве строки")
        phone.wait("the confirmation") { (it as? Event.Delivered)?.takeIf { d -> d.to == "Mac" } }
        assertEquals("url", phone.node.run { copy(Clip.text("https://a.example")); mac.getsText("https://a.example").header.kind })

        val image = bytes(5_000_000)
        mac.copyImage(image)
        assertContentEquals(image, phone.wait("the image") { e -> (e as? Event.Received)?.clip?.takeIf { it.header.kind == "image" } }.content)
        image.reverse()
        phone.node.copy(Clip.image("image/jpeg", image, sensitive = true))
        val there = mac.gets("the image") { it.header.kind == "image" }
        assertContentEquals(image, there.content)
        assertEquals("image/jpeg" to true, there.header.mime to there.header.sensitive)
    }

    @Test fun phonesReachEachOtherThroughAComputer() = runBlocking {
        val mac = computer("Mac")
        val (pixel, tablet) = phone("Pixel") to phone("Tablet")
        pixel.pair(mac)
        mac.sees(1) // our small computer tells only those that are through with comparing
        tablet.pair(mac)
        val s = pixel.until("told of the tablet") { it.devices.size == 2 }
        assertEquals("Mac", s.devices.first { it.name == "Tablet" }.addedBy)
        assertEquals("Mac", pixel.wait("news of the tablet") { it as? Event.Joined }.by)
        mac.sees(2); tablet.sees(1)

        assertEquals(1, pixel.node.copy(Clip.text("через Mac")))
        mac.getsText("через Mac")
        assertEquals("${pixel.node.key}", tablet.gets("через Mac").header.origin)
        val image = bytes(3_000_000)
        tablet.node.copy(Clip.image("image/png", image))
        assertContentEquals(image, pixel.wait("the image") { e -> (e as? Event.Received)?.clip?.takeIf { it.header.kind == "image" && e.from == "Tablet" } }.content)

        // The tablet is lost, and removed on the other phone.
        assertNull(pixel.node.remove(setOf(tablet.node.key)))
        assertEquals("Pixel", tablet.wait("the news") { it as? Event.Removed }.by)
        mac.sees(1); tablet.sees(0)
        mac.copyText("после удаления")
        pixel.gets("после удаления")
        assertEquals(0, tablet.node.copy(Clip.text("я ещё тут")))
        assertTrue(tablet.node.state.value.devices.isEmpty())
        assertEquals(Refused.NO_SUCH_DEVICE, pixel.node.remove(setOf(tablet.node.key)))
    }

    @Test fun removedOnTheComputer() = runBlocking {
        val mac = computer("Mac")
        val phone = phone("Pixel")
        phone.pair(mac)
        phone.sees(1); mac.sees(1)
        mac.remove(phone.node.key)
        assertEquals("Mac", phone.wait("the news") { it as? Event.Removed }.by)
        phone.until("alone") { it.devices.isEmpty() && it.nets.isEmpty() }
        // Paired again, it's in again.
        phone.pair(mac)
        phone.sees(1); mac.sees(1)
        mac.copyText("снова вместе")
        phone.gets("снова вместе")
        // Leaving is the phone's own removal.
        assertNull(phone.node.leave())
        mac.sees(0)
        assertTrue(phone.node.state.value.nets.isEmpty())
    }

    @Test fun survivesRestartsAndBringsWhatWasMissed() = runBlocking {
        val mac = computer("Mac")
        val first = phone("Pixel")
        first.pair(mac)
        first.sees(1); mac.sees(1)
        first.node.stop()
        mac.sees(0)
        assertEquals(false, first.node.state.value.running)
        mac.copyText("пока тебя не было")
        first.kill()

        val phone = phone("Pixel", identity = first.identity, storage = first.storage)
        phone.gets("пока тебя не было")
        phone.node.copy(Clip.text("и обратно"))
        mac.getsText("и обратно")

        // It says goodbye, so nobody calls it until it announces itself.
        mac.restart()
        phone.hearsOf(mac)
        phone.sees(1); mac.sees(1)
        mac.copyText("после перезапуска")
        phone.gets("после перезапуска")
        // Copied while the screen is off, by whatever means, and brought along when it's on again.
        phone.node.stop()
        mac.sees(0)
        assertEquals(0, phone.node.copy(Clip.text("без связи")))
        phone.node.start()
        mac.getsText("без связи")
        Unit
    }

    @Test fun filesArriveWholeAndGoOnAfterABreak() = runBlocking {
        val mac = computer("Mac")
        val phone = phone("Pixel")
        phone.pair(mac)
        phone.sees(1); mac.sees(1)
        val up = file("отчёт.bin", 30_000_000)
        val source = DiskFile(up)
        val id = phone.node.sendFile(mac.key, source)
        phone.wait("a part") { e -> (e as? Event.File)?.transfer?.takeIf { it.bytes > 3_000_000 } }
        phone.node.switch(mac.key, false) // hangs up in the middle
        phone.sees(0)
        phone.node.switch(mac.key, true)
        val there = mac.file()
        assertEquals("отчёт.bin", there.name)
        assertContentEquals(up.readBytes(), there.readBytes())
        phone.wait("the confirmation") { e -> (e as? Event.File)?.transfer?.takeIf { it.id == id && it.state is Transfer.State.Done } }
        until("closed") { source.isClosed }

        val down = file("с Mac.bin", 20_000_000)
        mac.sendFile(phone.node.key, down)
        phone.wait("a part") { e -> (e as? Event.File)?.transfer?.takeIf { !it.sending && it.bytes > 3_000_000 } }
        phone.node.stop()
        phone.node.start()
        val here = phone.getsFile()
        assertEquals("с Mac.bin", here.name)
        assertContentEquals(down.readBytes(), here.readBytes())
        mac.sendFile(phone.node.key, down)
        assertEquals("с Mac 2.bin", phone.getsFile().name)

        phone.sinks.free = 1_000
        mac.sendFile(phone.node.key, down)
        assertEquals(Transfer.Failure.NO_SPACE, phone.wait("a failure") { e -> ((e as? Event.File)?.transfer?.state as? Transfer.State.Failed)?.why })
    }

    @Test fun refusesUsedCodesAndTakesNoForAnAnswer() = runBlocking {
        val mac = computer("Mac")
        val (a, b) = phone("A") to phone("B")
        suspend fun Phone.refusal() = wait("a refusal") { it as? Event.PairingFailed }.why
        val invite = mac.invite()
        a.node.join(invite)
        a.wait("digits") { it as? Event.Compare }
        mac.digits()
        mac.answer(false)
        assertEquals(PairError.DECLINED, a.refusal())
        b.node.join(invite)
        assertEquals(PairError.EXPIRED, b.refusal())
        b.node.join("syncliko://pair/AAAA")
        assertEquals(PairError.BAD_INVITE, b.refusal())
        // The key in the code is another one than the computer has.
        b.node.join(Invite.parse(mac.invite())!!.let { Invite(SoftIdentity().key, it.token, it.port, it.hosts) }.url())
        assertEquals(PairError.UNREACHABLE, b.refusal())
        // A wrong token.
        b.node.join(Invite.parse(mac.invite())!!.let { Invite(it.key, ByteArray(16), it.port, it.hosts) }.url())
        assertEquals(PairError.EXPIRED, b.refusal())
        // No on the phone.
        b.node.join(mac.invite())
        b.wait("digits") { it as? Event.Compare }
        mac.digits()
        b.node.answer(false)
        assertEquals(PairError.DECLINED, b.refusal())
        assertTrue(a.node.state.value.devices.isEmpty() && b.node.state.value.devices.isEmpty())
        assertTrue(mac.connected().isEmpty())
        // And after all that it still works.
        delay(300)
        b.pair(mac)
        b.sees(1)
        Unit
    }

    @Test fun bringsASecondComputerIntoItsNetwork() = runBlocking {
        val (mac, pc) = computer("Mac") to computer("PC")
        val phone = phone("Pixel")
        phone.pair(mac)
        phone.sees(1)
        val compare = phone.pair(pc)
        assertEquals(true to 3, compare.adds to compare.devices)
        val s = phone.sees(2)
        assertEquals(1, s.nets.size)
        assertEquals("Pixel", s.devices.first { it.name == "PC" }.addedBy)
        assertEquals(2, phone.node.copy(Clip.text("обоим")))
        mac.getsText("обоим"); pc.getsText("обоим")
        pc.copyText("от PC")
        phone.gets("от PC")
        Unit
    }

    @Test fun keepsAComputerAtWorkApart() = runBlocking {
        val (mac, work) = computer("Mac") to computer("Work")
        val phone = phone("Pixel")
        phone.pair(mac)
        phone.sees(1)
        val compare = phone.pair(work, separate = true)
        assertEquals(false to 2, compare.adds to compare.devices)
        val s = phone.sees(2)
        assertEquals(2, s.nets.size)
        assertEquals(1, s.devices.first { it.name == "Work" }.nets.size)
        // What is copied on the phone goes to both, but nothing passes from one to the other.
        assertEquals(2, phone.node.copy(Clip.text("с телефона")))
        mac.getsText("с телефона"); work.getsText("с телефона")
        mac.copyText("домашнее")
        phone.gets("домашнее")
        delay(300) // the phone tells the other one what is newest, or a copy made there in the same millisecond may lose
        work.copyText("рабочее")
        phone.gets("рабочее")
        delay(500)
        phone.node.copy(Clip.text("конец"))
        assertEquals("конец", mac.gets("anything") { true }.text)
        assertEquals("конец", work.gets("anything") { true }.text)
        // Both have a network now, so this one can't bring them together.
        phone.node.join(work.invite())
        assertEquals(PairError.TWO_NETWORKS, phone.wait("a refusal") { it as? Event.PairingFailed }.why)
        assertNull(phone.node.leave(s.devices.first { it.name == "Work" }.nets.single()))
        phone.sees(1); mac.sees(1); work.sees(0)
        Unit
    }

    @Test fun aLimitedPhoneGetsNothingByItself() = runBlocking {
        val mac = computer("Mac")
        val phone = phone("Kiosk", headless = true)
        assertTrue(phone.pair(mac).limited)
        assertTrue(phone.sees(1).limited)
        mac.copyText("секрет")
        phone.node.copy(Clip.text("вывод"))
        mac.getsText("вывод")
        assertNull(phone.node.current()?.takeIf { it.text == "секрет" })
        assertEquals(Refused.NOT_ALLOWED, phone.node.remove(setOf(mac.key)))
    }
}

class DeskTest : Scenarios() {
    override fun make(name: String) = Desk(name, folder.root)
    private fun desk(name: String) = computer(name) as Desk

    /** A phone paired with all of them, each of which it has added itself but the first. */
    private suspend fun Phone.pairAll(vararg desks: Desk) = desks.forEach { pair(it); it.sees(1) }

    @Test fun keepsAFewConnectionsAndOneMoreForAFile() = runBlocking {
        val desks = List(4) { desk("Desk $it") }.toTypedArray()
        val phone = phone("Pixel", links = 2)
        phone.pairAll(*desks)
        phone.sees(2)
        delay(2_500) // time enough to change its mind
        phone.sees(2)
        suspend fun away() = desks.first { phone.node.key !in it.connected() }
        val far = away()
        val f = file("файл.bin", 3_000_000)
        phone.node.sendFile(far.key, DiskFile(f))
        assertContentEquals(f.readBytes(), far.file().readBytes())
        phone.sees(2)
        phone.node.setLinks(1)
        phone.sees(1)
        // The one that is left goes away, and another takes its place.
        desks.first { phone.node.key in it.connected() }.stop()
        phone.sees(1)
        phone.node.setLinks(3)
        phone.sees(3)
        Unit
    }

    @Test fun letsSleepersSleep() = runBlocking {
        val mac = desk("Mac")
        val phone = phone("Pixel")
        phone.pair(mac)
        mac.sees(1)
        mac.sayGoodbye()
        phone.sees(0)
        phone.node.networkChanged()
        delay(2_500)
        assertTrue(mac.connected().isEmpty())
        // Somebody else's announcement changes nothing, its own does.
        phone.node.found("x", Node.tag(SoftIdentity().key, "x"), listOf("127.0.0.1"), mac.port)
        delay(1_000)
        assertTrue(mac.connected().isEmpty())
        phone.hearsOf(mac)
        phone.sees(1)
        // And with the screen on again it's worth a try in any case.
        mac.sayGoodbye()
        phone.sees(0)
        phone.node.stop()
        phone.node.start()
        phone.sees(1)
        Unit
    }

    @Test fun hearsOfANewDeviceFromItself() = runBlocking {
        val (mac, pc) = desk("Mac") to desk("PC")
        val (pixel, tablet) = phone("Pixel") to phone("Tablet")
        pixel.pair(mac)
        mac.sees(1) // our small computer tells only those that are through with comparing
        tablet.pair(mac)
        tablet.sees(1); pixel.until("told of the tablet") { it.devices.size == 2 }
        pixel.node.stop()
        tablet.pair(pc)
        tablet.sees(2)
        mac.stop()
        pixel.node.start()
        delay(500)
        assertEquals(2, pixel.node.state.value.devices.size)
        pixel.hearsOf(pc)
        pixel.sees(1)
        assertEquals("Tablet", pixel.wait("news of the PC") { e -> (e as? Event.Joined)?.takeIf { it.name == "PC" } }.by)
        pc.copyText("я новый")
        pixel.gets("я новый")
        Unit
    }

    @Test fun hearsOfItsRemovalLater() = runBlocking {
        val mac = desk("Mac")
        val (pixel, tablet) = phone("Pixel") to phone("Tablet")
        pixel.pair(mac)
        mac.sees(1) // our small computer tells only those that are through with comparing
        tablet.pair(mac)
        tablet.sees(1); pixel.sees(1)
        pixel.until("told of the tablet") { it.devices.size == 2 }
        tablet.node.stop()
        assertNull(pixel.node.remove(setOf(tablet.node.key)))
        tablet.node.copy(Clip.text("украдено"))
        tablet.node.start()
        assertEquals("Pixel", tablet.wait("the news") { it as? Event.Removed }.by)
        delay(1_500)
        assertTrue(mac.gotNothing() && tablet.node.state.value.devices.isEmpty())
    }

    @Test fun finishesAPairingThatWasCutOff() = runBlocking {
        val mac = desk("Mac")
        val first = phone("Pixel")
        // The connection breaks after both have agreed, before the phone gets to see a single statement.
        mac.onMessage = { h, _ -> (h is NetState).also { if (it) mac.stop() } }
        first.pair(mac)
        assertTrue(first.node.state.value.nets.isEmpty())
        first.node.stop()
        first.kill()
        mac.onMessage = { _, _ -> false }
        mac.restart()
        val phone = phone("Pixel", identity = first.identity, storage = first.storage)
        phone.sees(1); mac.sees(1)
        assertEquals(1, phone.node.copy(Clip.text("всё-таки")))
        mac.getsText("всё-таки")
        Unit
    }

    @Test fun fetchesFromAnotherOneIfTheFirstHasItNoMore() = runBlocking {
        val (mac, pc) = desk("Mac") to desk("PC")
        val phone = phone("Pixel")
        phone.pairAll(mac, pc)
        phone.sees(2)
        // Both have the same big copy; the first one asked says that it's gone.
        val clip = Clip.image("image/png", bytes(1_000_000))
        val asked = AtomicInteger()
        for (d in listOf(mac, pc)) d.onMessage = { h, reply -> (h is Want && asked.getAndIncrement() == 0).also { if (it) reply(ErrorMessage("gone", (h as Want).id)) } }
        mac.copy(clip); pc.copy(clip)
        assertContentEquals(clip.content, phone.wait("the image") { (it as? Event.Received)?.clip }.content)
        assertEquals(1, mac.wants + pc.wants)
    }

    @Test fun theNewestCopyWins() = runBlocking {
        val mac = desk("Mac")
        val phone = phone("Pixel")
        phone.pair(mac)
        mac.sees(1); phone.sees(1)
        suspend fun next() = phone.wait("a clip") { it as? Event.Received }
        // More than two minutes old: only for Recent.
        mac.copy(Clip.text("старое"), age = 130_000)
        assertEquals("старое" to false, next().let { it.clip.text to it.apply })
        mac.copy(Clip.text("новое"))
        assertEquals("новое" to true, next().let { it.clip.text to it.apply })
        // The clock of the computer is an hour ahead. What is copied here afterwards is newer all the same.
        mac.copy(Clip.text("из будущего"), stamp = System.currentTimeMillis() + 3_600_000)
        assertTrue(next().apply)
        phone.node.copy(Clip.text("после"))
        mac.getsText("после")
        assertTrue(assertNotNull(phone.node.current()).header.stamp > System.currentTimeMillis() + 3_500_000)
        // A computer at work hears of that stamp, too, or its copies would count as old here.
        val work = desk("Work")
        phone.pair(work, separate = true)
        phone.sees(2); work.sees(1)
        mac.copy(Clip.text("ещё позже"), stamp = System.currentTimeMillis() + 7_200_000)
        phone.gets("ещё позже")
        delay(500)
        work.copyText("на работе")
        phone.gets("на работе")
        // Beyond what a stamp may be, the connection ends, and nothing of it stays.
        mac.copy(Clip.text("сломано"), stamp = MAX_STAMP + 5)
        phone.sees(1)
        assertEquals("на работе", phone.node.current()?.text)
        phone.node.setMode(Mode.PAUSED)
        assertEquals(Mode.PAUSED, phone.until("paused") { it.mode == Mode.PAUSED }.mode)
        assertEquals(0, phone.node.copy(Clip.text("не для всех")))
        assertTrue(assertNotNull(phone.storage.text).contains("\"paused\":true"))
    }

    @Test fun cancelledFilesAreGone() = runBlocking {
        val mac = desk("Mac")
        val phone = phone("Pixel")
        phone.pair(mac)
        phone.sees(1)
        val sources = List(2) { DiskFile(file("$it.bin", 20_000_000)) }
        val ids = sources.map { phone.node.sendFile(mac.key, it) }
        phone.wait("a part") { e -> (e as? Event.File)?.transfer?.takeIf { it.bytes > 1_000_000 } }
        phone.node.cancelFile(ids[0])
        assertEquals(Transfer.Failure.CANCELLED, phone.wait("the end") { e -> (e as? Event.File)?.transfer?.takeIf { it.id == ids[0] }?.state as? Transfer.State.Failed }.why)
        assertEquals("1.bin", mac.file().name)
        until("closed") { sources.all { it.isClosed } }
    }

    // ---- what a review found

    @Test fun sayingYesTwiceIsSayingItOnce() = runBlocking {
        val mac = desk("Mac")
        val phone = phone("Pixel")
        val yes = AtomicInteger()
        mac.onMessage = { h, _ -> if (h is PairConfirm) yes.incrementAndGet(); false }
        phone.node.join(mac.invite())
        phone.wait("digits") { it as? Event.Compare }
        mac.digits()
        repeat(3) { phone.node.answer(true) }
        delay(500)
        mac.answer(true)
        phone.wait("pairing") { it as? Event.Paired }
        phone.sees(1)
        assertEquals(1, yes.get())
    }

    @Test fun aGoodbyeWhilePairingIsNoAttack() = runBlocking {
        val mac = desk("Mac")
        val phone = phone("Pixel")
        phone.node.join(mac.invite())
        phone.wait("digits") { it as? Event.Compare }
        mac.sayGoodbye()
        assertEquals(PairError.LOST, phone.wait("the end") { it as? Event.PairingFailed }.why)
    }

    /** The upgrade from version 1: the Mac has let the phone in and said so over the old connection. */
    @Test fun goesWhereItIsExpected() = runBlocking {
        val (mac, office) = desk("Mac") to desk("Office")
        val phone = phone("Pixel")
        // It can't be reached yet, and the phone is closed meanwhile. The phone goes there all the same.
        val net = mac.letIn(phone)
        phone.node.expect(mac.key, net, "Mac", listOf("127.0.0.1"), 1)
        phone.until("still alone") { it.devices.isEmpty() && it.nets.isEmpty() }
        delay(300)
        phone.kill()
        val again = phone("Pixel", identity = phone.identity, storage = phone.storage)
        again.node.expect(mac.key, net, "Mac", listOf("127.0.0.1"), mac.port)
        again.sees(1); mac.sees(1)
        assertEquals(1, again.node.copy(Clip.text("по-новому")))
        mac.getsText("по-новому")

        // Another Mac has a network of its own. Nobody joined anything, so there's no news of that.
        again.node.expect(office.key, office.letIn(again), "Office", listOf("127.0.0.1"), office.port)
        assertEquals(2, again.sees(2).nets.size)
        // Said once more, for instance after a reconnect, it changes nothing.
        again.node.expect(office.key, office.letIn(again), "Office", listOf("127.0.0.1"), office.port)
        again.node.copy(Clip.text("обоим"))
        office.getsText("обоим")
        val news = mutableListOf<Event>()
        again.wait("the confirmation") { e -> news += e; (e as? Event.Delivered)?.takeIf { it.to == "Office" } }
        assertTrue(news.none { it is Event.Joined || it is Event.PairingFailed }, "$news")
    }

    @Test fun removedBeforeItGotThere() = runBlocking {
        val mac = desk("Mac")
        val phone = phone("Pixel")
        // Removed on the Mac in between: the phone finds out and stops calling.
        val net = mac.letIn(phone)
        mac.remove(phone.node.key)
        phone.node.expect(mac.key, net, "Mac", listOf("127.0.0.1"), mac.port)
        assertEquals(PairError.LOST, phone.wait("a refusal") { it as? Event.PairingFailed }.why)
        assertTrue(phone.node.state.value.run { devices.isEmpty() && nets.isEmpty() })
        assertTrue(mac.connected().isEmpty())

        // Removed on the phone before it ever got through: it doesn't go there any more.
        mac.letIn(phone)
        phone.node.expect(mac.key, net, "Mac", listOf("127.0.0.1"), 1)
        assertNull(phone.node.remove(setOf(mac.key)))
        phone.hearsOf(mac, net)
        delay(1_500)
        assertTrue(mac.connected().isEmpty())
        // It knows the network from before, but isn't in it.
        assertEquals(Refused.NOT_ALLOWED, phone.node.remove(setOf(mac.key)))

        // Expected after all, it's in.
        phone.node.expect(mac.key, net, "Mac", listOf("127.0.0.1"), mac.port)
        phone.sees(1); mac.sees(1)
        // Removed by the phone, and the Mac doesn't know: it speaks for a network it's no longer in, and is told so.
        mac.stop()
        phone.sees(0)
        assertNull(phone.node.remove(setOf(mac.key)))
        mac.restart()
        phone.node.expect(mac.key, net, "Mac", listOf("127.0.0.1"), mac.port)
        until("told") { mac.role(mac.key) == null }
        assertTrue(phone.node.state.value.devices.isEmpty())
    }

    /** One Mac doesn't let the phone in any more, while the user is pairing with another. That pairing has nothing to do with it. */
    @Test fun aBrokenPromiseDoesntDisturbAPairing() = runBlocking {
        val (mac, pc) = desk("Mac") to desk("PC")
        val phone = phone("Pixel")
        val net = mac.letIn(phone)
        mac.remove(phone.node.key)
        phone.node.join(pc.invite())
        val asked = phone.wait("digits") { it as? Event.Compare }
        assertEquals(pc.digits(), asked.digits)
        val refused = CountDownLatch(1)
        mac.onMessage = { h, _ -> if (h is NetDone) refused.countDown(); false }
        phone.node.expect(mac.key, net, "Mac", listOf("127.0.0.1"), mac.port)
        withContext(Dispatchers.IO) { assertTrue(refused.await(WAIT_MS, TimeUnit.MILLISECONDS)) }
        delay(500)
        pc.answer(true)
        phone.node.answer(true)
        assertEquals("PC", phone.wait("the pairing") { e -> assertTrue(e !is Event.PairingFailed, "$e"); e as? Event.Paired }.name)
        phone.sees(1)
        Unit
    }

    /** The app may know it in another way, too, and has to end that as well. */
    @Test fun tellsWhoWasRemoved() = runBlocking {
        val mac = desk("Mac")
        val (pixel, tablet) = phone("Pixel") to phone("Tablet")
        pixel.pairAll(mac)
        tablet.pairAll(mac)
        pixel.until("told of the tablet") { it.devices.size == 2 }
        assertTrue(pixel.node.state.value.removed.isEmpty())
        mac.remove(tablet.node.key)
        val net = pixel.node.state.value.nets.single()
        pixel.until("told of the removal") { it.removed == mapOf(net to setOf(tablet.node.key)) }
        // In again, it's nobody who was removed. (Not knowing yet that it's out, it would think that it needn't be added.)
        tablet.wait("the news") { it as? Event.Removed }
        tablet.pair(mac)
        pixel.until("told that it's back") { it.removed.isEmpty() && it.devices.size == 2 }
        Unit
    }

    /** Android Keystore doesn't sign at that moment. Nobody is added, and the user hears what it was. */
    @Test fun aKeyThatDoesntSignAddsNobody() = runBlocking {
        val (mac, pc) = desk("Mac") to desk("PC")
        val identity = SoftIdentity()
        val phone = phone("Pixel", identity = identity)
        phone.pairAll(mac)
        phone.node.join(pc.invite())
        assertTrue(phone.wait("digits") { it as? Event.Compare }.adds)
        pc.digits()
        pc.answer(true)
        identity.isBroken = true
        phone.node.answer(true)
        assertEquals(PairError.KEY_FAILED, phone.wait("the reason") { it as? Event.PairingFailed }.why)
        identity.isBroken = false
        assertEquals(1, phone.node.state.value.devices.size)
        assertEquals(Refused.NO_SUCH_DEVICE, phone.node.remove(setOf(pc.key)))
    }

    /** Pausing forgets our own copies, but not those of others. */
    @Test fun pausedItGivesNothing() = runBlocking {
        val mac = desk("Mac")
        val phone = phone("Pixel")
        phone.pairAll(mac)
        mac.copyText("секрет")
        phone.gets("секрет")
        val answers = kotlinx.coroutines.channels.Channel<Header>(100)
        mac.onMessage = { h, _ -> if (h is ErrorMessage || h is ClipHeader) answers.trySend(h); false }
        phone.node.setMode(Mode.PAUSED)
        phone.until("paused") { it.mode == Mode.PAUSED }
        mac.say(AskClip())
        assertEquals("rejected", (withTimeoutOrNull(WAIT_MS) { answers.receive() } as? ErrorMessage)?.code)
        phone.node.setMode(Mode.AUTO)
        phone.until("back") { it.mode == Mode.AUTO }
        mac.say(AskClip())
        assertTrue(withTimeoutOrNull(WAIT_MS) { answers.receive() } is ClipHeader)
    }

    @Test fun asksWhichNetworkOnlyIfThereIsAChoice() = runBlocking {
        val (mac, pc, work) = Triple(desk("Mac"), desk("PC"), desk("Work"))
        val phone = phone("Pixel")
        suspend fun first(what: String) = phone.wait(what) { e -> e.takeIf { it is Event.Compare || it is Event.Choice || it is Event.PairingFailed } }
        // The first one: nothing to choose.
        phone.node.join(mac.invite(), separate = null)
        assertTrue(first("digits") is Event.Compare)
        mac.digits(); mac.answer(true); phone.node.answer(true)
        phone.sees(1)
        // The computer has no network, so the user says which one it's for. Its code is still good.
        val invite = pc.invite()
        phone.node.join(invite, separate = null)
        assertEquals(Event.Choice("PC", "test", limited = false), first("the question"))
        phone.node.join(invite, net = phone.node.state.value.nets.single())
        assertEquals(true, (first("digits") as Event.Compare).adds)
        assertEquals(6 + 1, pc.digits().length)
        pc.answer(true); phone.node.answer(true)
        assertEquals(1, phone.sees(2).nets.size)
        // This one has devices of its own: only this phone can join them.
        val tablet = phone("Tablet")
        tablet.pair(work)
        phone.node.join(work.invite(), separate = null)
        val compare = first("digits") as Event.Compare
        assertEquals(false to 3, compare.adds to compare.devices)
        work.digits(); work.answer(true); phone.node.answer(true)
        assertEquals(2, phone.sees(3).nets.size)
    }

    @Test fun pausedMeansFilesToo() = runBlocking {
        val mac = desk("Mac")
        val phone = phone("Pixel")
        phone.pairAll(mac)
        phone.sees(1)
        phone.node.setMode(Mode.PAUSED)
        val (up, down) = file("туда.bin", 600_000) to file("сюда.bin", 600_000)
        phone.node.sendFile(mac.key, DiskFile(up))
        mac.sendFile(phone.node.key, down)
        delay(1_000)
        phone.node.setMode(Mode.AUTO)
        val before = mutableListOf<Transfer.State>()
        phone.wait("the file") { e -> (e as? Event.File)?.transfer?.takeIf { !it.sending }?.let { before += it.state; it.state as? Transfer.State.Done } }
        assertEquals("туда.bin", mac.file().name)
    }

    @Test fun aDeletedCopyIsNotSentLater() = runBlocking {
        val mac = desk("Mac")
        val phone = phone("Pixel")
        phone.pairAll(mac)
        phone.node.stop()
        mac.sees(0)
        val clip = Clip.text("секрет")
        phone.node.copy(clip)
        phone.node.forgetCopies(setOf("something else", clip.id))
        phone.node.start()
        mac.sees(1)
        phone.node.copy(Clip.text("другое"))
        assertEquals("другое", mac.gets("anything") { true }.text)
    }

    @Test fun takingTimeToCompareTheDigitsIsFine() = runBlocking {
        val mac = desk("Mac")
        val phone = phone("Pixel")
        val calls = AtomicInteger()
        mac.onMessage = { h, _ -> if (h is NetState) { calls.incrementAndGet(); Thread.sleep(1_500) }; false } // a slow link
        phone.node.join(mac.invite())
        phone.wait("digits") { it as? Event.Compare }
        phone.ahead += 25_000
        phone.node.answer(true)
        mac.digits()
        mac.answer(true)
        phone.sees(1)
        assertEquals(1, calls.get())
    }

    @Test fun joinsOnlyTheNetworkItWasTold() = runBlocking {
        val mac = desk("Mac")
        val phone = phone("Pixel")
        phone.node.join(mac.invite(), net = SoftIdentity().key)
        assertEquals(PairError.NOT_ALLOWED, phone.wait("a refusal") { it as? Event.PairingFailed }.why)
    }

    @Test fun aRemovalSignedWhileComparingArrives() = runBlocking {
        val mac = desk("Mac")
        val (pixel, tablet) = phone("Pixel") to phone("Tablet")
        pixel.pair(mac)
        mac.sees(1) // our small computer tells only those that are through with comparing
        tablet.pair(mac)
        pixel.sees(1); pixel.until("told of the tablet") { it.devices.size == 2 }
        tablet.node.stop()
        pixel.node.stop()
        val calls = AtomicInteger()
        val (called, go) = CountDownLatch(1) to CountDownLatch(1)
        mac.onMessage = { h, _ -> if (h is NetState && calls.incrementAndGet() == 1) { called.countDown(); go.await() }; false }
        pixel.node.start()
        withContext(Dispatchers.IO) { called.await() }
        assertNull(pixel.node.remove(setOf(tablet.node.key)))
        go.countDown()
        pixel.sees(1)
        until("told of the removal") { mac.role(tablet.node.key) == null }
        assertEquals(1, calls.get())
    }

    @Test fun aDeviceRemovedWhileComparingIsTold() = runBlocking {
        val mac = desk("Mac")
        val phone = phone("Pixel")
        phone.pair(mac)
        phone.sees(1); mac.sees(1)
        phone.node.stop()
        val (called, go) = CountDownLatch(1) to CountDownLatch(1)
        mac.onMessage = { h, _ -> if (h is NetState) { called.countDown(); go.await() }; false }
        phone.node.start()
        withContext(Dispatchers.IO) { called.await() }
        // It's no member any more, so nobody calls it again: this connection is the only chance.
        assertNull(phone.node.remove(setOf(mac.key)))
        go.countDown()
        until("told") { mac.role(mac.key) == null }
    }

    @Test fun announcementsDontTakeAllThreads() = runBlocking {
        val mac = desk("Mac")
        val phone = phone("Pixel")
        phone.pair(mac)
        phone.sees(1)
        val calls = AtomicInteger()
        ServerSocket(0, 50, InetAddress.getByName("127.0.0.1")).use { silent ->
            kotlin.concurrent.thread(isDaemon = true) { runCatching { while (true) { silent.accept(); calls.incrementAndGet() } } }
            // Somebody repeats our tag under many names and never answers.
            val net = phone.node.state.value.nets.first()
            repeat(20) { phone.node.found("x$it", Node.tag(net, "x$it"), listOf("127.0.0.1"), silent.localPort) }
            delay(3_000)
            assertEquals(4, calls.get())
        }
    }

    @Test fun theNewestBigCopyIsFetchedHoweverLongAgoItWasMade() = runBlocking {
        val (mac, pc) = desk("Mac") to desk("PC")
        val phone = phone("Pixel")
        phone.pairAll(mac, pc)
        phone.sees(2)
        val asked = CountDownLatch(1)
        mac.onMessage = { h, _ -> (h is Want).also { if (it) asked.countDown() } }
        val now = System.currentTimeMillis()
        val image = bytes(1_000_000)
        mac.copy(Clip.image("image/png", image), age = 40_000, stamp = now - 40_000)
        withContext(Dispatchers.IO) { asked.await() }
        // Another one has an older copy. It must not take the place of the newer one, which is on its way.
        pc.copy(Clip.image("image/png", bytes(900_000)), age = 50_000, stamp = now - 50_000)
        delay(1_000)
        assertEquals(0, pc.wants)
        // Paused in the meantime: what still comes is nobody's business any more.
        phone.node.setMode(Mode.PAUSED)
        phone.until("paused") { it.mode == Mode.PAUSED }
        val id = assertNotNull(mac.heldId())
        for (at in image.indices step Protocol.CHUNK_SIZE) mac.say(ClipChunk(id, at.toLong()), image.copyOfRange(at, minOf(at + Protocol.CHUNK_SIZE, image.size)))
        delay(500)
        assertNull(phone.node.current())
    }

    @Test fun tellsTheOthersWhereANewDeviceIs() = runBlocking {
        val (mac, vps) = desk("Mac") to desk("vps")
        val phone = phone("Pixel")
        phone.pair(mac)
        phone.sees(1)
        val heard = CountDownLatch(1)
        mac.onMessage = { h, _ -> if (h is Peers && h.peers.any { p -> p.key == "${vps.key}" && p.endpoints.any { it.port == vps.port } }) heard.countDown(); false }
        phone.pair(vps, limited = true)
        assertTrue(withContext(Dispatchers.IO) { heard.await(20, TimeUnit.SECONDS) })
    }

    @Test fun aServerCantMisplaceTheOthers() = runBlocking {
        val (mac, vps) = desk("Mac") to desk("vps")
        val phone = phone("Pixel")
        phone.pair(mac); phone.sees(1)
        phone.pair(vps, limited = true); phone.sees(2)
        assertTrue(phone.node.state.value.devices.first { it.name == "vps" }.limited)
        val false_ = List(8) { Endpoint("nowhere$it.example", "lan", 1) }
        vps.say(Peers(listOf(Peer(false_, "${mac.key}", "Mac", "?", Long.MAX_VALUE), Peer(false_.take(1), "${vps.key}", "vps", "?", 1))))
        until("told") { "nowhere0.example" in phone.storage.text.orEmpty() }
        assertTrue("nowhere1.example" !in phone.storage.text.orEmpty())
    }

    @Test fun aCopyForOneIsNotGivenToOthers() = runBlocking {
        val (mac, pc) = desk("Mac") to desk("PC")
        val phone = phone("Pixel")
        phone.pairAll(mac, pc)
        phone.sees(2)
        assertEquals(1, phone.node.copy(Clip.text("только для Mac"), only = setOf(mac.key)))
        mac.getsText("только для Mac")
        val no = CountDownLatch(1)
        pc.onMessage = { h, _ -> if (h is ErrorMessage && h.code == "rejected") no.countDown(); false }
        pc.say(AskClip())
        assertTrue(withContext(Dispatchers.IO) { no.await(20, TimeUnit.SECONDS) })
        assertTrue(pc.gotNothing())
        mac.say(AskClip())
        mac.getsText("только для Mac")
        Unit
    }

    @Test fun usedUpStampsDontCutTheConnection() = runBlocking {
        val mac = desk("Mac")
        val phone = phone("Pixel")
        phone.pair(mac)
        phone.sees(1); mac.sees(1)
        mac.copy(Clip.text("последний"), stamp = MAX_STAMP)
        phone.gets("последний")
        phone.node.copy(Clip.text("и ещё один"))
        assertEquals(MAX_STAMP, mac.getsText("и ещё один").header.stamp)
        phone.sees(1)
        Unit
    }

    @Test fun manyRequestsForOneCopyAreNotServedAtOnce() = runBlocking {
        val mac = desk("Mac")
        val phone = phone("Pixel")
        phone.pair(mac)
        phone.sees(1); mac.sees(1)
        val id = CompletableDeferred<String>()
        val refused = AtomicInteger()
        val first = AtomicBoolean(true)
        mac.onMessage = { h, _ ->
            if (h is ClipChunk && first.getAndSet(false)) Thread.sleep(2_000) // reads nothing, so that all of them pile up
            if (h is ErrorMessage && h.code == "gone") refused.incrementAndGet()
            if (h is ClipHeader) id.complete(h.id)
            h !is Hello
        }
        phone.node.copy(Clip.image("image/png", bytes(20_000_000)))
        val want = Want(id.await(), 0)
        repeat(50) { mac.say(want) }
        until("refused") { refused.get() >= 40 }
    }

    @Test fun tooManyStatementsEndTheConnection() = runBlocking {
        val mac = desk("Mac")
        val phone = phone("Pixel")
        phone.pair(mac)
        phone.sees(1)
        phone.node.stop()
        val (net, calls) = "${mac.network!!.id}" to AtomicInteger()
        // Statements of a kind from the future, each as long as they may be.
        val bulk = "[\"later\",\"$net\",\"${mac.key}\",\"$net\",\"${"x".repeat(65_000)}\"]".encodeToByteArray()
        mac.onMessage = { h, reply ->
            if (h is NetState && calls.incrementAndGet() == 1) {
                reply(NetState(listOf(NetSummary(1, net, net))))
                repeat(200) { mac.say(NetStatement("AAAA"), bulk) }
                true
            } else false
        }
        phone.node.start()
        // It hangs up and calls again, sooner than it would if this were just too slow.
        assertNotNull(withTimeoutOrNull(12_000) { while (calls.get() < 2) delay(20) })
        phone.sees(1)
        Unit
    }

    @Test fun aFileOfferedAgainWhileItIsPutInItsPlace() = runBlocking {
        val mac = desk("Mac")
        val phone = phone("Pixel")
        phone.pair(mac)
        phone.sees(1); mac.sees(1)
        val (finishing, go) = CountDownLatch(1) to CountDownLatch(1)
        phone.sinks.onCommit = { finishing.countDown(); go.await() }
        val source = DiskFile(file("a.bin", 600_000))
        mac.send(phone.node.key, source)
        withContext(Dispatchers.IO) { finishing.await() }
        phone.node.switch(mac.key, false); phone.sees(0)
        phone.node.switch(mac.key, true); phone.sees(1); mac.sees(1)
        delay(500) // the offer
        go.countDown()
        assertEquals("a.bin", phone.getsFile().name)
        until("closed: the sender knows") { source.isClosed }
    }

    @Test fun aFileCancelledWithoutAConnectionStaysCancelled() = runBlocking {
        val mac = desk("Mac")
        val phone = phone("Pixel")
        phone.pair(mac)
        phone.sees(1); mac.sees(1)
        val source = DiskFile(file("b.bin", 20_000_000))
        phone.sinks.onWrite = { Thread.sleep(50) }
        mac.send(phone.node.key, source)
        val id = phone.wait("a part") { e -> (e as? Event.File)?.transfer?.takeIf { it.bytes > 500_000 } }.id
        phone.node.switch(mac.key, false); phone.sees(0)
        phone.node.cancelFile(id)
        phone.wait("the end") { e -> (e as? Event.File)?.transfer?.state as? Transfer.State.Failed }
        phone.node.switch(mac.key, true); phone.sees(1)
        until("closed: the sender knows") { source.isClosed }
        assertTrue(File(folder.root, "Pixel received").listFiles().orEmpty().none { it.name == "b.bin" })
    }

    @Test fun aSenderThatDoesntWaitIsCutOff() = runBlocking {
        val mac = desk("Mac")
        val phone = phone("Pixel")
        phone.pair(mac)
        phone.sees(1); mac.sees(1)
        val go = CountDownLatch(1)
        phone.sinks.onWrite = { go.await() } // a slow disk
        val told = CountDownLatch(1)
        mac.onMessage = { h, _ -> if (h is FileCancel) told.countDown(); false }
        mac.say(FileOffer("flood", "", "c.bin", null))
        phone.wait("the file") { e -> (e as? Event.File)?.transfer?.takeIf { it.state == Transfer.State.Moving } }
        val piece = bytes(1_000_000)
        for (i in 0 until 12) mac.say(FileChunk("flood", i * 1_000_000L), piece)
        assertTrue(withContext(Dispatchers.IO) { told.await(20, TimeUnit.SECONDS) })
        go.countDown()
        assertEquals(Transfer.Failure.FAILED, phone.wait("the end") { e -> (e as? Event.File)?.transfer?.state as? Transfer.State.Failed }.why)
    }
}

class ReferenceTest : Scenarios() {
    @Before fun isBuilt() = assumeTrue("the reference isn't built: ${Reference.binary}", Reference.binary.canExecute())
    override fun make(name: String) = Reference(name)

    @Test fun computersMeetThroughThePhone() = runBlocking {
        val (mac, pc) = computer("Mac") to computer("PC")
        val phone = phone("Pixel")
        phone.pair(mac)
        phone.sees(1)
        phone.pair(pc)
        // Each hears of the other from the phone alone, with its address, and calls it.
        mac.sees(2); pc.sees(2); phone.sees(2)
        mac as Reference
        pc as Reference
        assertEquals("Pixel", mac.members()["PC"])
        // On mobile data the phone keeps one, and gets everything through it.
        phone.node.setLinks(1)
        phone.sees(1)
        mac.copyText("всем")
        pc.getsText("всем"); phone.gets("всем")
        pc.copyText("и всем")
        mac.getsText("и всем"); phone.gets("и всем")
        assertEquals(1, phone.node.copy(Clip.text("через один")))
        mac.getsText("через один"); pc.getsText("через один")
        // Both get their file, whoever is connected.
        val f = file("файл.bin", 3_000_000)
        phone.node.sendFile(mac.key, DiskFile(f))
        phone.node.sendFile(pc.key, DiskFile(f))
        assertContentEquals(f.readBytes(), mac.file().readBytes())
        assertContentEquals(f.readBytes(), pc.file().readBytes())
        phone.sees(1)
        // Removed on one computer, unknown to the other from then on.
        mac.remove(pc.key)
        phone.until("rid of the PC") { it.devices.size == 1 }
        phone.sees(1)
        pc.event("removed")
        Unit
    }

    @Test fun aServerAsksFirst() = runBlocking {
        val vps = Reference("vps-1", headless = true)
        vps.use {
            val mac = computer("Mac")
            val phone = phone("Pixel")
            phone.pair(mac)
            phone.sees(1)
            assertTrue(phone.pair(vps).limited)
            phone.sees(2)
            phone.node.copy(Clip.text("секрет"))
            mac.getsText("секрет")
            val asking = kotlin.concurrent.thread(isDaemon = true) { runCatching { vps.paste() } }
            val question = phone.wait("the question") { it as? Event.Asked }
            assertEquals("vps-1", question.name)
            phone.node.give(question.key, true)
            vps.getsText("секрет")
            asking.join(5_000)
            vps.copyText("вывод команды")
            assertEquals("vps-1", phone.wait("an offer") { e -> (e as? Event.Offered)?.takeIf { it.clip.text == "вывод команды" } }.from)
            assertEquals("секрет", phone.node.current()?.text)
            vps.sendFile(phone.node.key, file("журнал.txt", 1_000))
            val offer = phone.wait("a file") { e -> (e as? Event.File)?.transfer?.takeIf { it.state == Transfer.State.Asking } }
            phone.node.allowFile(offer.id)
            assertEquals("журнал.txt", phone.getsFile().name)
            // The user says yes while the server can't be told: the phone has only just come back, for instance.
            vps.sendFile(phone.node.key, file("второй.txt", 1_000))
            val second = phone.wait("a file") { e -> (e as? Event.File)?.transfer?.takeIf { it.state == Transfer.State.Asking } }
            phone.node.stop()
            phone.node.allowFile(second.id)
            phone.node.start()
            assertEquals("второй.txt", phone.getsFile().name)
        }
    }

    @Test fun aLimitedPhoneAsks() = runBlocking {
        val mac = computer("Mac") as Reference
        val phone = phone("Kiosk", headless = true)
        phone.pair(mac)
        phone.sees(1)
        mac.copyText("секрет")
        assertTrue(phone.node.ask())
        assertEquals("Kiosk", mac.event("asked").getValue("name").let { (it as kotlinx.serialization.json.JsonPrimitive).content })
        mac.give(phone.node.key, false)
        assertEquals("Mac", phone.wait("a no") { it as? Event.Declined }.by)
        phone.node.ask()
        mac.event("asked")
        mac.give(phone.node.key, true)
        phone.gets("секрет")
        Unit
    }
}
