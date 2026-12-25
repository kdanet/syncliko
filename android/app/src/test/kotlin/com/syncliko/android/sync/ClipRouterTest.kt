package com.syncliko.android.sync

import com.syncliko.protocol.Clip
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The phone with two Macs, "office" and "home", without the network and without Android. */
class ClipRouterTest {
    private var now = 1_000_000L
    private val router = ClipRouter(PHONE) { now }
    private var recorded = 0

    private inner class FakeMac(val id: String) {
        var online = true
        var paused = false
        val got = mutableListOf<Clip>()
        var handledCopyAt = 0L
        val outbox = Outbox(id, 0, { now }, transmit = { online && !paused && got.add(it) }, pausedThere = { online && paused }, onHandled = { handledCopyAt = it })

        fun texts() = got.map { it.text }
        fun confirm(clip: Clip = got.last()) = outbox.acknowledged(clip.id)

        fun connect() {
            online = true
            outbox.connected()
            outbox.flush()
        }

        /** [lost] didn't get through. */
        fun disconnect(lost: Clip? = null) {
            online = false
            lost?.let(outbox::returned)
        }
    }

    private val office = FakeMac("office")
    private val home = FakeMac("home")
    private val macs = listOf(office, home).onEach { it.connect() }

    init {
        now += HOUR // both have been connected for long
    }

    private fun clip(text: String, origin: String = PHONE, createdAt: Long = now) =
        Clip.text(text, origin).let { Clip(it.header.copy(createdAt = createdAt), it.content) }

    private fun send(clip: Clip, copiedAt: Long = now, force: Boolean = false, to: List<FakeMac> = macs): List<Fate> {
        val fates = router.send(clip, copiedAt, force, to.map { it.outbox }) { recorded++ }
        return to.map { fates.getValue(it.outbox) }
    }

    private fun send(text: String, force: Boolean = false, to: List<FakeMac> = macs) = send(clip(text), force = force, to = to)

    /** What the controller does with a clip that arrives. */
    private fun FakeMac.sends(text: String, createdAt: Long = now): Incoming {
        val clip = clip(text, origin = id, createdAt)
        return router.receive(clip, outbox).also { if (it == Incoming.TAKE) router.taken(clip, outbox) }
    }

    // region Phone → Macs

    @Test
    fun aCopyGoesToEveryMac() {
        assertEquals(listOf(Fate.SENT, Fate.SENT), send("one"))
        assertEquals(listOf("one"), office.texts())
        assertEquals(listOf("one"), home.texts())
        assertEquals(1, recorded)
    }

    @Test
    fun onlyMacsThatLackItGetIt() {
        home.disconnect()
        val copiedAt = now
        assertEquals(listOf(Fate.SENT, Fate.WAITING), send(clip("one"), copiedAt))
        office.confirm()
        assertEquals("remembered for the next start", copiedAt, office.handledCopyAt)
        assertEquals(0L, home.handledCopyAt)

        // Too late for home. Opening the app finds the same copy on the clipboard once more.
        now += 5 * MINUTE
        home.connect()
        assertEquals(emptyList<String>(), home.texts())
        assertTrue(office.outbox.hasCopy(copiedAt))
        assertFalse(home.outbox.hasCopy(copiedAt))
        assertEquals(listOf(Fate.HAS_IT, Fate.SENT), send(clip("one", createdAt = copiedAt), copiedAt))
        assertEquals(1, office.got.size)
        assertEquals(listOf("one"), home.texts())

        home.confirm()
        assertEquals("a duplicate only when no Mac lacks it", listOf(Fate.HAS_IT, Fate.HAS_IT), send(clip("one", createdAt = copiedAt), copiedAt))
    }

    @Test
    fun sentOnPurposeItGoesEverywhere() {
        send("one")
        macs.forEach { it.confirm() }
        assertEquals(listOf(Fate.HAS_IT, Fate.HAS_IT), send("one"))
        assertEquals(listOf(Fate.SENT, Fate.SENT), send("one", force = true))
        assertEquals(2, office.got.size)
    }

    @Test
    fun copiedTwiceInARowItIsSentOnce() {
        send("one")
        office.confirm()
        now += 2_000
        val again = now
        assertEquals(listOf(Fate.HAS_IT, Fate.HAS_IT), send("one"))
        assertEquals("nothing to send when the app is opened", again, office.handledCopyAt)
        assertEquals("not confirmed yet, so not certain", 0L, home.handledCopyAt)
        now += 20_000
        assertEquals("later it's a new copy", listOf(Fate.SENT, Fate.SENT), send("one"))
    }

    @Test
    fun waitsTwoMinutesAndOnlyTheNewestCopy() {
        home.disconnect()
        send("old")
        now += MINUTE
        send("new")
        now += MINUTE + 50_000
        home.connect()
        assertEquals(listOf("new"), home.texts())
        assertEquals(listOf("old", "new"), office.texts())

        home.disconnect()
        send("late")
        now += 2 * MINUTE + 1
        home.connect()
        assertEquals(listOf("new"), home.texts())
    }

    @Test
    fun anUnconfirmedCopyIsSentAgain() {
        send("one")
        office.confirm()
        home.disconnect(lost = home.got.single())
        now += 1_000
        home.connect()
        assertEquals(listOf("one", "one"), home.texts())
        assertEquals(1, office.got.size)

        // Its age counts from the beginning: it isn't tried forever.
        home.disconnect(lost = home.got.last())
        now += 2 * MINUTE
        home.connect()
        assertEquals(2, home.got.size)
    }

    /** The Mac has come over to its network while a copy waited for it. */
    @Test
    fun aWaitingCopyMovesOnWithItsMac() {
        val node = FakeMac("node")
        home.disconnect()
        send("one")
        home.outbox.moveTo(node.outbox)
        assertTrue(node.outbox.flush())
        assertEquals(listOf("one"), node.texts())
        home.connect()
        assertTrue("not twice", home.got.isEmpty())

        // The node has it already, for the others there.
        home.disconnect()
        now += 1_000
        send("two", to = listOf(home, node))
        home.outbox.moveTo(node.outbox)
        assertFalse(node.outbox.flush())
        // Too late to be of use.
        now += 1_000
        send("three", to = listOf(home))
        now += 3 * MINUTE
        home.outbox.moveTo(node.outbox)
        assertFalse(node.outbox.flush())
        assertEquals(listOf("one", "two"), node.texts())
    }

    @Test
    fun aNewerCopyTakesThePlaceOfALostOne() {
        send("one")
        home.disconnect()
        now += 1_000
        send("two")
        home.outbox.returned(home.got.single())
        home.connect()
        assertEquals(listOf("one", "two"), home.texts())
    }

    @Test
    fun pausedOnOneMac() {
        office.paused = true
        assertEquals(listOf(Fate.PAUSED, Fate.SENT), send("one"))
        // The user was told it isn't sent there, so it doesn't turn up later either.
        office.paused = false
        office.outbox.flush()
        assertEquals(emptyList<String>(), office.texts())
        // Copied again, it goes to the one that lacks it.
        assertEquals(listOf(Fate.SENT, Fate.HAS_IT), send("one"))
    }

    @Test
    fun whatBecameOfAWaitingCopy() {
        home.disconnect()
        val clip = clip("one")
        val fates = router.send(clip, now, true, macs.map { it.outbox }) {}
        fun review(mac: FakeMac) = router.review(clip, mac.outbox, fates.getValue(mac.outbox))
        assertEquals(Fate.WAITING, review(home))
        home.online = true
        home.paused = true
        assertEquals(Fate.PAUSED, review(home))
        home.paused = false
        assertEquals(Fate.SENT, review(home))
        assertEquals(Fate.SENT, review(home))
        assertEquals(1, home.got.size)
        assertEquals(Fate.SENT, review(office))
    }

    @Test
    fun acknowledgements() {
        send("one")
        val one = office.got.single()
        now += 20_000
        send("two")
        assertNull("superseded", office.confirm(one))
        assertEquals("two", office.confirm()?.text)
        assertNull("only once", office.confirm())
        assertEquals("one Mac's word doesn't count for the other", "two", home.confirm()?.text)
    }

    // endregion

    // region Removing and pausing

    @Test
    fun deletingACopyKeepsItFromMacsThatHaveNotGotIt() {
        home.disconnect()
        val copiedAt = now
        send("secret")
        office.confirm()
        router.removed(setOf(office.got.single().header.sha256), macs.map { it.outbox })
        home.connect()
        assertEquals(emptyList<String>(), home.texts())
        // It's still on the clipboard, but opening the app doesn't bring it back.
        assertTrue(macs.all { it.outbox.hasCopy(copiedAt) })
        // Copied once more, it's meant to be sent after all.
        now += 1_000
        assertEquals(listOf(Fate.SENT, Fate.SENT), send("secret"))
    }

    @Test
    fun deletingSomethingElseChangesNothing() {
        home.disconnect()
        send("one")
        router.removed(setOf(clip("other").header.sha256), macs.map { it.outbox })
        home.connect()
        assertEquals(listOf("one"), home.texts())
    }

    @Test
    fun aDeletedCopyOnItsWayIsNotSentAgainOrConfirmed() {
        send("one")
        val sent = home.got.single()
        router.removed(setOf(sent.header.sha256), macs.map { it.outbox })
        assertNull(home.confirm(sent))
        home.disconnect(lost = sent)
        home.connect()
        assertEquals(1, home.got.size)
    }

    @Test
    fun pausingForgetsWhatWaits() {
        home.disconnect()
        send("one")
        router.reset(macs.map { it.outbox })
        home.connect()
        assertEquals(emptyList<String>(), home.texts())
        assertEquals("copied again after resuming", listOf(Fate.SENT, Fate.SENT), send("one"))
    }

    // endregion

    // region Macs → phone

    @Test
    fun aMacsCopyIsNotPassedOn() {
        assertEquals(Incoming.TAKE, office.sends("from the office"))
        // Some Androids drop the mark we put on what we write, and it looks like a copy made here.
        assertEquals(listOf(Fate.HAS_IT, Fate.HAS_IT), send("from the office"))
        assertEquals(emptyList<Clip>(), home.got + office.got)
        assertTrue("nor when the app is opened", macs.all { it.handledCopyAt == now })
    }

    @Test
    fun theSameClipIsTakenOnce() {
        val clip = clip("one", origin = "office")
        assertEquals(Incoming.TAKE, router.receive(clip, office.outbox))
        now += HOUR
        assertEquals("offered again after a reconnect", Incoming.IGNORE, router.receive(clip, office.outbox))
        assertEquals("our own, coming back", Incoming.IGNORE, router.receive(clip("mine"), office.outbox))
    }

    /** Universal Clipboard puts a copy made on one Mac on the other one, too, and both send it. */
    @Test
    fun theTwinFromAnotherMacIsIgnored() {
        assertEquals(Incoming.TAKE, office.sends("one"))
        now += 500
        assertEquals(Incoming.IGNORE, home.sends("one"))
        // However late it is: home was asleep, and catches up.
        office.sends("two")
        now += 3 * MINUTE
        assertEquals(Incoming.IGNORE, home.sends("two"))
        // After an hour it's a copy of its own.
        office.sends("three")
        now += HOUR
        assertEquals(Incoming.TAKE, home.sends("three"))
    }

    @Test
    fun theTwinOfOurOwnCopyIsIgnored() {
        send("one")
        now += 1_000
        send(clip("two"), to = listOf(office))
        now += 3 * MINUTE
        assertEquals(Incoming.IGNORE, home.sends("two"))
    }

    /** With auto-capture off the phone may hold something else by now, and nobody told us. */
    @Test
    fun copiedAgainOnTheSameMacItIsTakenAgain() {
        office.sends("one")
        now += 5_000
        assertEquals("an echo", Incoming.IGNORE, office.sends("one"))
        now += 20_000
        assertEquals(Incoming.TAKE, office.sends("one"))
        assertEquals("and its twin still isn't", Incoming.IGNORE, home.sends("one"))
    }

    @Test
    fun rightAfterReconnectingTheNewerCopyWins() {
        home.disconnect()
        send("ours")
        val copiedAt = now
        now += 30_000
        home.connect()
        assertEquals(Incoming.RECENT_ONLY, home.sends("older", createdAt = copiedAt - 1_000))
        assertEquals(Incoming.TAKE, home.sends("newer", createdAt = copiedAt + 1_000))
    }

    @Test
    fun clocksCountOnlyRightAfterReconnecting() {
        send("ours")
        now += 1_000
        assertEquals("connected all along: it just arrived, so it's the newest", Incoming.TAKE, home.sends("fresh", createdAt = now - HOUR))
    }

    @Test
    fun aMacThatHadOursIsTrustedWhateverItsClockSays() {
        send("ours")
        macs.forEach { it.confirm() }
        now += 1_000
        home.disconnect()
        now += 1_000
        home.connect()
        assertEquals(Incoming.TAKE, home.sends("copied after that", createdAt = now - HOUR))
    }

    @Test
    fun anotherMacsCopyCountsAsOurs() {
        home.disconnect()
        assertEquals(Incoming.TAKE, office.sends("office"))
        val copiedAt = now
        now += 30_000
        home.connect()
        assertEquals(Incoming.RECENT_ONLY, home.sends("home, before that", createdAt = copiedAt - 1_000))
        // But a Mac's own earlier copy is always older than what it sends now.
        office.disconnect()
        office.connect()
        assertEquals(Incoming.TAKE, office.sends("office again", createdAt = copiedAt - 1_000))
    }

    // endregion

    // region Networks

    /** The node: takes every clip, whoever is there, and delivers it within two minutes or not at all. */
    private val given = mutableListOf<Clip>()
    private var netHandledCopyAt = 0L
    private val node = Outbox(
        NetworkLink.ID, 0, { now }, transmit = { given.add(it) }, pausedThere = { false }, onHandled = { netHandledCopyAt = it }, isKept = true,
    )
    private val everybody = macs.map { it.outbox } + node

    private fun fromNet(text: String, net: String = "home", isNewest: Boolean = true, age: Long = 0, createdAt: Long = now - age): Incoming {
        val clip = clip(text, origin = "somebody", createdAt)
        return router.receive(clip, node, NetCopy(net, isNewest, age)).also { if (it == Incoming.TAKE) router.taken(clip, node) }
    }

    @Test
    fun theNodeGetsACopyOnce() {
        val copiedAt = now
        assertEquals(Fate.SENT, router.send(clip("one"), copiedAt, false, everybody) {}[node])
        assertEquals("handed over, it isn't handed over again", Fate.HAS_IT, router.send(clip("one"), copiedAt, false, everybody) {}[node])
        assertEquals("one", node.acknowledged(given.single().id)?.text)
        assertEquals(copiedAt, netHandledCopyAt)
        assertNull("the second device that confirms it", node.acknowledged(given.single().id))
    }

    @Test
    fun aCopyNobodyInTheNetworkGotIsSentWhenTheAppIsOpenedLater() {
        val copiedAt = now
        router.send(clip("one"), copiedAt, false, everybody) {}
        now += MINUTE
        assertTrue("the node still has it", node.hasCopy(copiedAt))
        now += MINUTE + 1
        assertFalse(node.hasCopy(copiedAt))
        assertEquals(Fate.SENT, router.send(clip("one", createdAt = copiedAt), copiedAt, false, everybody) {}[node])
    }

    @Test
    fun aCopyFromANetworkIsNotPassedOn() {
        assertEquals(Incoming.TAKE, fromNet("from the PC"))
        assertEquals(setOf(Fate.HAS_IT), router.send(clip("from the PC"), now, false, everybody) {}.values.toSet())
        assertEquals(emptyList<Clip>(), given + office.got + home.got)
        now += 1_000
        assertEquals("nor one from an old Mac", Incoming.TAKE, office.sends("from the Mac"))
        assertEquals(setOf(Fate.HAS_IT), router.send(clip("from the Mac"), now, false, everybody) {}.values.toSet())
    }

    @Test
    fun theNodeSaysWhatIsNewest() {
        router.send(clip("ours"), now, false, everybody) {}
        now += 1_000
        assertEquals(Incoming.RECENT_ONLY, fromNet("older", isNewest = false))
        assertEquals("whatever the clocks say", Incoming.TAKE, fromNet("newer", createdAt = now - HOUR))
    }

    /** Of an old Mac's copy the node knows nothing. */
    @Test
    fun aNetworksCopyAgainstAnOldMacs() {
        assertEquals(Incoming.TAKE, office.sends("from the Mac"))
        now += 10_000
        assertEquals("copied before that", Incoming.RECENT_ONLY, fromNet("older", age = 60_000))
        assertEquals("copied after that, by a clock that is behind", Incoming.TAKE, fromNet("newer", age = 5_000, createdAt = now - HOUR))
        // And the other way round.
        home.disconnect()
        now += 1_000
        home.connect()
        assertEquals(Incoming.RECENT_ONLY, home.sends("even older", createdAt = now - 2 * HOUR))
    }

    /** Two Macs, each with a network of its own, share a clipboard through Universal Clipboard. */
    @Test
    fun theTwinFromAnotherNetworkIsIgnored() {
        assertEquals(Incoming.TAKE, fromNet("one", net = "home"))
        now += 3 * MINUTE
        assertEquals("the other one was asleep", Incoming.IGNORE, fromNet("one", net = "office"))
        assertEquals("one that is connected the old way", Incoming.IGNORE, office.sends("one"))
        now += 20_000
        assertEquals("copied once more there", Incoming.TAKE, fromNet("one", net = "home"))
        // The same after an upgrade in the middle: the Mac sent it the old way, and its network brings it again.
        assertEquals(Incoming.TAKE, home.sends("two"))
        now += 20_000
        assertEquals(Incoming.IGNORE, fromNet("two", net = "home"))
    }

    // endregion

    private companion object {
        const val PHONE = "phone"
        const val MINUTE = 60_000L
        const val HOUR = 60 * MINUTE
    }
}
