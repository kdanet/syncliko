package com.syncliko.android.sync

import com.syncliko.android.core.PairedMac
import com.syncliko.protocol.Endpoint
import com.syncliko.protocol.Hello
import com.syncliko.protocol.Platform
import com.syncliko.transport.HostPort
import com.syncliko.transport.MacTarget
import com.syncliko.transport.SyncClient.State
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SyncStatusTest {
    private fun mac(
        id: String = "a",
        state: State = State.Idle,
        problem: ConnectionProblem = ConnectionProblem.NONE,
        enabled: Boolean = true,
    ) = MacState(PairedMac(MacTarget(id, "Mac $id", ByteArray(32), emptyList()), enabled), connection = state, problem = problem)

    private fun connected(paused: Boolean? = null) =
        State.Connected(Hello("1", "mac", "Mac", paused = paused, platform = Platform.MACOS), HostPort("h", 1, Endpoint.Kind.LAN))

    private val away = State.Waiting(1_000, null)

    private fun overall(vararg macs: MacState, paused: Boolean = false, keyBroken: Boolean = false) = overallStatus(macs.toList(), paused, keyBroken)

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
            assertEquals(MacStatus.AWAY, mac(state = state).status)
            assertEquals(SyncStatus.OFFLINE, overall(mac(state = state)))
        }
    }

    @Test
    fun oneMac() {
        assertEquals(SyncStatus.CONNECTED, overall(mac(state = connected())))
        assertEquals(SyncStatus.PAUSED, overall(mac(state = connected()), paused = true))
        assertEquals(SyncStatus.PAUSED_ON_MAC, overall(mac(state = connected(paused = true))))
        assertEquals(SyncStatus.NEEDS_PAIRING, overall(mac(state = away, problem = ConnectionProblem.MAC_FORGOT_PHONE)))
        // The card about the problem stays while the client tries again.
        assertEquals(SyncStatus.NEEDS_PAIRING, overall(mac(state = State.Connecting(1), problem = ConnectionProblem.MAC_FORGOT_PHONE)))
        assertEquals(SyncStatus.PHONE_KEY_BROKEN, overall(mac(), keyBroken = true))
        assertEquals(SyncStatus.ALL_OFF, overall(mac(enabled = false)))
    }

    @Test
    fun oneWorkingMacIsEnough() {
        val works = mac("a", connected())
        assertEquals(SyncStatus.CONNECTED, overall(works, mac("b", away)))
        assertEquals(SyncStatus.CONNECTED, overall(mac("b", away, ConnectionProblem.MAC_IDENTITY_CHANGED), works))
        assertEquals(SyncStatus.CONNECTED, overall(mac("b", connected(paused = true)), works))
        assertEquals(SyncStatus.CONNECTED, overall(mac("b", enabled = false), works))
    }

    @Test
    fun aProblemComesUpOnlyWhenNothingIsConnected() {
        val broken = mac("b", away, ConnectionProblem.MAC_FORGOT_PHONE)
        assertEquals(SyncStatus.NEEDS_PAIRING, overall(mac("a", away), broken))
        assertEquals(SyncStatus.PAUSED_ON_MAC, overall(mac("a", connected(paused = true)), broken))
        // The other one is just about to connect: no error card for half a second whenever the app is opened.
        assertEquals(SyncStatus.CONNECTING, overall(mac("a", State.Connecting(1)), broken))
        // What's switched off doesn't bother anyone.
        assertEquals(SyncStatus.OFFLINE, overall(mac("a", away), broken.copy(mac = broken.mac.copy(enabled = false))))
    }

    @Test
    fun allOff() {
        assertEquals(SyncStatus.ALL_OFF, overall(mac("a", enabled = false), mac("b", enabled = false)))
        assertEquals(SyncStatus.PAUSED, overall(mac("a", enabled = false), paused = true))
        assertEquals(SyncStatus.OFFLINE, overall(mac("a", enabled = false), mac("b", away)))
    }

    @Test
    fun aReplacedKeyIsAProblemFromTheStart() {
        val mac = MacState(mac().mac.copy(needsPairing = true))
        assertEquals(MacStatus.NEEDS_PAIRING, mac.status)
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
        val broken = mac("b", away, ConnectionProblem.MAC_FORGOT_PHONE)
        fun alerts(vararg macs: MacState, notification: Boolean = true, shown: Set<String> = emptySet()) = alertedMacs(macs.toList(), notification, shown)

        // One Mac: the status notification says it, unless there is none.
        assertEquals(emptySet<String>(), alerts(broken))
        assertEquals(setOf("b"), alerts(broken, notification = false))
        // The accessibility service went away, and the notification took over.
        assertEquals(emptySet<String>(), alerts(broken, shown = setOf("b")))

        assertEquals("the notification speaks for the Mac that works", setOf("b"), alerts(works, broken))
        assertEquals(emptySet<String>(), alerts(mac("a", away), broken))
        assertEquals("the other Mac's connection comes and goes, the alert doesn't", setOf("b"), alerts(mac("a", away), broken, shown = setOf("b")))
        assertEquals("solved", emptySet<String>(), alerts(works, mac("b", connected()), shown = setOf("b")))
        assertEquals("switched off", emptySet<String>(), alerts(works, broken.copy(mac = broken.mac.copy(enabled = false)), shown = setOf("b")))
        assertEquals("said on the spot", emptySet<String>(), alerts(works, broken.copy(problem = ConnectionProblem.PHONE_KEY_REPLACED)))
    }

    @Test
    fun sendReports() {
        fun result(vararg fates: Fate) = SendReport.of(fates.withIndex().associate { "Mac ${it.index}" to it.value }).result
        assertEquals(SendResult.SENT, result(Fate.SENT))
        assertEquals(SendResult.SENT, result(Fate.WAITING, Fate.PAUSED, Fate.HAS_IT, Fate.SENT))
        assertEquals(SendResult.QUEUED, result(Fate.PAUSED, Fate.HAS_IT, Fate.WAITING))
        assertEquals(SendResult.PAUSED_ON_MAC, result(Fate.HAS_IT, Fate.PAUSED))
        assertEquals(SendResult.DUPLICATE, result(Fate.HAS_IT, Fate.HAS_IT))

        val report = SendReport.of(mapOf("A" to Fate.SENT, "B" to Fate.WAITING, "C" to Fate.SENT))
        assertEquals(listOf("A", "C"), report.macs(Fate.SENT))
        assertEquals(listOf("B"), report.macs(Fate.WAITING))
    }
}
