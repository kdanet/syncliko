package com.syncliko.android.sync

import com.syncliko.android.core.NetDevice
import com.syncliko.android.core.PairedMac
import com.syncliko.network.Id
import com.syncliko.network.Link
import com.syncliko.protocol.Endpoint
import com.syncliko.protocol.Hello
import com.syncliko.protocol.Platform
import com.syncliko.protocol.base64UrlEncode
import com.syncliko.transport.HostPort
import com.syncliko.transport.MacTarget
import com.syncliko.transport.SyncClient.State
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SyncStatusTest {
    private fun mac(
        id: String = "a",
        state: State = State.Idle,
        problem: ConnectionProblem = ConnectionProblem.NONE,
        enabled: Boolean = true,
    ) = old(id, state, problem, enabled).device()

    private fun old(id: String, state: State = State.Idle, problem: ConnectionProblem = ConnectionProblem.NONE, enabled: Boolean = true, netKey: String? = null) =
        MacState(PairedMac(MacTarget(id, "Mac $id", ByteArray(32), emptyList()), enabled, netKey = netKey), connection = state, problem = problem)

    private fun connected(paused: Boolean? = null) =
        State.Connected(Hello("1", "mac", "Mac", paused = paused, platform = Platform.MACOS), HostPort("h", 1, Endpoint.Kind.LAN))

    private val away = State.Waiting(1_000, null)

    private fun overall(vararg macs: DeviceState, paused: Boolean = false, keyBroken: Boolean = false) = overallStatus(macs.toList(), paused, keyBroken)

    /** Nothing is known about a Mac that's away; files wait for it. */
    @Test
    fun onlyAConnectedMacIsKnownToBeTooOldForFiles() {
        fun peer(features: List<String>?) =
            State.Connected(Hello("1", "mac", "Mac", features, platform = Platform.MACOS), HostPort("h", 1, Endpoint.Kind.LAN))
        assertTrue(mac(state = peer(null)).takesNoFiles)
        assertTrue(mac(state = peer(listOf("something else"))).takesNoFiles)
        assertFalse(mac(state = peer(listOf("files"))).takesNoFiles)
        assertFalse(mac(state = away).takesNoFiles)
    }

    /** The client goes back and forth between Connecting and Waiting while the Mac is away; the card must not. */
    @Test
    fun retriesLookLikeOneOfflineState() {
        assertEquals(SyncStatus.CONNECTING, overall(mac(state = State.Connecting(1))))
        for (state in listOf(State.Waiting(500, null), State.Connecting(2), State.Waiting(1000, null), State.Connecting(3))) {
            assertEquals(DeviceStatus.AWAY, mac(state = state).status)
            assertEquals(SyncStatus.OFFLINE, overall(mac(state = state)))
        }
    }

    @Test
    fun oneMac() {
        assertEquals(SyncStatus.CONNECTED, overall(mac(state = connected())))
        assertEquals(SyncStatus.PAUSED, overall(mac(state = connected()), paused = true))
        assertEquals(SyncStatus.PAUSED_THERE, overall(mac(state = connected(paused = true))))
        assertEquals(SyncStatus.NEEDS_PAIRING, overall(mac(state = away, problem = ConnectionProblem.FORGOT_PHONE)))
        // The card about the problem stays while the client tries again.
        assertEquals(SyncStatus.NEEDS_PAIRING, overall(mac(state = State.Connecting(1), problem = ConnectionProblem.FORGOT_PHONE)))
        assertEquals(SyncStatus.PHONE_KEY_BROKEN, overall(mac(), keyBroken = true))
        assertEquals(SyncStatus.ALL_OFF, overall(mac(enabled = false)))
    }

    @Test
    fun oneWorkingMacIsEnough() {
        val works = mac("a", connected())
        assertEquals(SyncStatus.CONNECTED, overall(works, mac("b", away)))
        assertEquals(SyncStatus.CONNECTED, overall(mac("b", away, ConnectionProblem.IDENTITY_CHANGED), works))
        assertEquals(SyncStatus.CONNECTED, overall(mac("b", connected(paused = true)), works))
        assertEquals(SyncStatus.CONNECTED, overall(mac("b", enabled = false), works))
    }

    @Test
    fun aProblemComesUpOnlyWhenNothingIsConnected() {
        val broken = mac("b", away, ConnectionProblem.FORGOT_PHONE)
        assertEquals(SyncStatus.NEEDS_PAIRING, overall(mac("a", away), broken))
        assertEquals(SyncStatus.PAUSED_THERE, overall(mac("a", connected(paused = true)), broken))
        // The other one is just about to connect: no error card for half a second whenever the app is opened.
        assertEquals(SyncStatus.CONNECTING, overall(mac("a", State.Connecting(1)), broken))
        // What's switched off doesn't bother anyone.
        assertEquals(SyncStatus.OFFLINE, overall(mac("a", away), mac("b", away, ConnectionProblem.FORGOT_PHONE, enabled = false)))
    }

    @Test
    fun allOff() {
        assertEquals(SyncStatus.ALL_OFF, overall(mac("a", enabled = false), mac("b", enabled = false)))
        assertEquals(SyncStatus.PAUSED, overall(mac("a", enabled = false), paused = true))
        assertEquals(SyncStatus.OFFLINE, overall(mac("a", enabled = false), mac("b", away)))
    }

    @Test
    fun aReplacedKeyIsAProblemFromTheStart() {
        val mac = MacState(old("a").mac.copy(needsPairing = true)).device()
        assertEquals(DeviceStatus.NEEDS_PAIRING, mac.status)
        assertEquals(ConnectionProblem.PHONE_KEY_REPLACED, mac.problem)
    }

    @Test
    fun namesAreToldApart() {
        assertEquals(listOf("Air", "Pro"), uniqueNames(listOf("Air", "Pro")))
        assertEquals(listOf("Air", "Air (2)", "Pro", "Air (3)"), uniqueNames(listOf("Air", "Air", "Pro", "Air")))
        assertEquals(listOf("Air", "Air (3)", "Air (2)"), uniqueNames(listOf("Air", "Air", "Air (2)")))
    }

    @Test
    fun alerts() {
        val works = mac("a", connected())
        val broken = mac("b", away, ConnectionProblem.FORGOT_PHONE)
        fun alerts(vararg macs: DeviceState, notification: Boolean = true, shown: Set<String> = emptySet()) = alertedDevices(macs.toList(), notification, shown)

        // One Mac: the status notification says it, unless there is none.
        assertEquals(emptySet<String>(), alerts(broken))
        assertEquals(setOf("b"), alerts(broken, notification = false))
        // The accessibility service went away, and the notification took over.
        assertEquals(emptySet<String>(), alerts(broken, shown = setOf("b")))

        assertEquals("the notification speaks for the Mac that works", setOf("b"), alerts(works, broken))
        assertEquals(emptySet<String>(), alerts(mac("a", away), broken))
        assertEquals("the other Mac's connection comes and goes, the alert doesn't", setOf("b"), alerts(mac("a", away), broken, shown = setOf("b")))
        assertEquals("solved", emptySet<String>(), alerts(works, mac("b", connected()), shown = setOf("b")))
        assertEquals("switched off", emptySet<String>(), alerts(works, broken.copy(status = DeviceStatus.OFF), shown = setOf("b")))
        assertEquals("said on the spot", emptySet<String>(), alerts(works, broken.copy(problem = ConnectionProblem.PHONE_KEY_REPLACED)))
    }

    @Test
    fun sendReports() {
        fun result(vararg fates: Fate) = SendReport.of(fates.withIndex().associate { "Mac ${it.index}" to it.value }).result
        assertEquals(SendResult.SENT, result(Fate.SENT))
        assertEquals(SendResult.SENT, result(Fate.WAITING, Fate.PAUSED, Fate.HAS_IT, Fate.SENT))
        assertEquals(SendResult.QUEUED, result(Fate.PAUSED, Fate.HAS_IT, Fate.WAITING))
        assertEquals(SendResult.PAUSED_THERE, result(Fate.HAS_IT, Fate.PAUSED))
        assertEquals(SendResult.DUPLICATE, result(Fate.HAS_IT, Fate.HAS_IT))

        val report = SendReport.of(mapOf("A" to Fate.SENT, "B" to Fate.WAITING, "C" to Fate.SENT))
        assertEquals(listOf("A", "C"), report.devices(Fate.SENT))
        assertEquals(listOf("B"), report.devices(Fate.WAITING))
    }

    // Networks

    private fun net(
        id: String,
        link: Link = Link.AWAY,
        os: String = "linux",
        limited: Boolean = false,
        off: Boolean = false,
        lost: NetDevice.Lost? = null,
        net: String = "home",
        adder: String? = null,
        name: String = "Net $id",
    ) = NetState(NetDevice(id, name, os, limited, adder, adder, off, listOf(net), lost), link)

    private fun statuses(vararg devices: NetState, isSearching: Boolean = false) = devices.toList().devices(isSearching).map { it.status }

    /** It doesn't call everybody, so "away" would be wrong for a device that gets its copies through another one. */
    @Test
    fun reachedThroughAnotherDevice() {
        val mac = net("mac", Link.CONNECTED)
        assertEquals(listOf(DeviceStatus.CONNECTED, DeviceStatus.INDIRECT, DeviceStatus.INDIRECT), statuses(mac, net("pc"), net("pixel", os = "android")))
        assertEquals("Net mac", allDevices(emptyList(), listOf(mac, net("pc")), false)[1].through)
        assertEquals("in another network", DeviceStatus.AWAY, statuses(mac, net("work", net = "work"))[1])
        assertEquals("a server gets nothing by itself", DeviceStatus.AWAY, statuses(mac, net("vps", limited = true))[1])
        assertEquals("nor does it pass anything on", DeviceStatus.AWAY, statuses(net("vps", Link.CONNECTED, limited = true), net("pc"))[1])
        assertEquals("nor one that's paused", DeviceStatus.AWAY, statuses(net("mac", Link.PAUSED), net("pc"))[1])
        assertEquals(DeviceStatus.OFF, statuses(mac, net("pc", off = true))[1])
    }

    @Test
    fun rightAfterTheStartNobodyIsAway() {
        assertEquals(listOf(DeviceStatus.CONNECTING, DeviceStatus.AWAY), statuses(net("pc"), net("pixel", os = "android"), isSearching = true))
        assertEquals(SyncStatus.CONNECTING, overallStatus(listOf(net("pc")).devices(true), paused = false, phoneKeyBroken = false))
        assertEquals(SyncStatus.OFFLINE, overallStatus(listOf(net("pc")).devices(false), paused = false, phoneKeyBroken = false))
    }

    @Test
    fun aServerIsNoCompany() {
        val server = net("vps", Link.CONNECTED, limited = true)
        assertEquals("copies go nowhere", SyncStatus.OFFLINE, overallStatus(listOf(server, net("pc")).devices(false), paused = false, phoneKeyBroken = false))
        assertEquals("there's nothing else", SyncStatus.CONNECTED, overallStatus(listOf(server).devices(false), paused = false, phoneKeyBroken = false))
    }

    @Test
    fun outOfANetwork() {
        val removed = listOf(net("pc", lost = NetDevice.Lost.REMOVED)).devices(false).single()
        assertEquals(DeviceStatus.NEEDS_PAIRING to ConnectionProblem.FORGOT_PHONE, removed.status to removed.problem)
        assertEquals(ConnectionProblem.PHONE_KEY_REPLACED, listOf(net("pc", lost = NetDevice.Lost.NEW_KEY)).devices(false).single().problem)
        assertEquals(setOf("pc"), alertedDevices(listOf(removed, mac("a", connected())), hasStatusNotification = true, emptySet()))
    }

    /** To the user the old and the new look the same: one list, and nobody is in it twice. */
    @Test
    fun aMacOnItsWayToItsNetworkIsListedOnce() {
        val moving = old("a", connected(), netKey = "K")
        val member = net("K", name = "Mac a")
        assertEquals(listOf("a"), allDevices(listOf(moving), listOf(member), false).map { it.id })
        // Others of that network are there already, reached through it once it's connected.
        val others = allDevices(listOf(moving), listOf(member.copy(link = Link.CONNECTED), net("pc")), false)
        assertEquals(listOf("a", "pc"), others.map { it.id })
        assertEquals("Mac a", others[1].through)
        // It has arrived there, but this phone missed it: the Mac has closed the old way, which is no reason to pair again.
        val closed = old("a", away, ConnectionProblem.FORGOT_PHONE, netKey = "K")
        assertEquals(listOf("K"), allDevices(listOf(closed), listOf(member), false).map { it.id })
        assertEquals("removed there, it's out", listOf("a"), allDevices(listOf(closed), emptyList(), false).map { it.id })
        assertEquals(listOf("Mac b", "Mac b (2)"), allDevices(listOf(old("b")), listOf(net("X", name = "Mac b")), false).map { it.label })
    }

    /** A Mac with 0.6 says where it expects this phone. Anything incomplete or unreadable is as good as nothing. */
    @Test
    fun whereAMacExpectsThisPhone() {
        val (spki, net) = ByteArray(120) { 7 } to Id(ByteArray(32) { 2 })
        val said = Hello("0.6", "mac", "Mac", net = "$net", netKey = base64UrlEncode(spki), netPort = 47833, platform = Platform.MACOS)
        val promise = said.promise()!!
        assertEquals(Triple(Id.ofKey(spki), net, 47833), Triple(promise.key, promise.net, promise.port))
        for (other in listOf(said.copy(net = null), said.copy(netKey = null), said.copy(netPort = null), said.copy(net = "x"), said.copy(netKey = "*"), said.copy(netPort = 70_000))) {
            assertNull("$other", other.promise())
        }

        // Removed there by another device, it isn't one of ours here either. In a network of its own it is.
        val mac = old("a", State.Connected(said, HostPort("h", 1, Endpoint.Kind.LAN)))
        assertTrue(mac.isRemoved(mapOf(net to setOf(Id.ofKey(spki)))))
        assertFalse(mac.isRemoved(mapOf(Id(ByteArray(32)) to setOf(Id.ofKey(spki)))))
        assertFalse(mac.isRemoved(mapOf(net to setOf(net))))
        assertFalse("a Mac with 0.5", old("a", connected()).isRemoved(mapOf(net to setOf(Id.ofKey(spki)))))
    }

    @Test
    fun filesWaitForAPausedDevice() {
        assertEquals(listOf(true, false), listOf(net("mac", Link.PAUSED), net("pc", Link.CONNECTED)).devices(false).map { it.holdsFiles })
    }

    @Test
    fun whatBecomesOfACopyInANetwork() {
        fun fates(vararg devices: NetState) = devices.toList().devices(false).netFates().mapKeys { it.key.id }
        assertEquals(mapOf("mac" to Fate.SENT), fates(net("mac", Link.CONNECTED), net("pc"), net("pixel", os = "android"), net("vps", Link.CONNECTED, limited = true)))
        assertEquals(mapOf("mac" to Fate.PAUSED, "pc" to Fate.WAITING), fates(net("mac", Link.PAUSED), net("pc"), net("pixel", os = "android")))
        assertEquals("two networks", mapOf("mac" to Fate.SENT, "work" to Fate.WAITING), fates(net("mac", Link.CONNECTED), net("work", net = "work")))
        assertEquals(emptyMap<String, Fate>(), fates(net("mac", off = true), net("old", lost = NetDevice.Lost.REMOVED)))
        assertEquals("nobody but a phone", mapOf("pixel" to Fate.WAITING), fates(net("pixel", os = "android")))
    }

    /** Whoever has a stolen phone may have added a computer with it, and with that one another. */
    @Test
    fun whatAStolenDeviceBroughtIn() {
        val devices = listOf(net("mac"), net("pixel", adder = "mac"), net("pc", adder = "pixel"), net("vps", adder = "pc"), net("tablet", adder = "mac")).devices(false)
        assertEquals(setOf("pc", "vps"), suspects("pixel", devices))
        assertEquals(emptySet<String>(), suspects("tablet", devices))
    }
}
