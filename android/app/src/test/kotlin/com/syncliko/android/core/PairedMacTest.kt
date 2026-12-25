package com.syncliko.android.core

import com.syncliko.protocol.Endpoint
import com.syncliko.protocol.base64UrlEncode
import com.syncliko.transport.HostPort
import com.syncliko.transport.MacTarget
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class PairedMacTest {
    private fun target(id: String, name: String = "Mac $id", key: Byte = 1) = MacTarget(
        id, name, ByteArray(32) { key }, listOf(HostPort("192.168.1.5", 47823, Endpoint.Kind.LAN), HostPort("100.64.0.1", 47823, Endpoint.Kind.TAILSCALE)),
    )

    @Test
    fun everythingSurvivesAStart() {
        val macs = listOf(
            PairedMac(target("a", "Danil’s \"MacBook\""), handledCopyAt = 123, usedInvite = "beef"),
            PairedMac(target("b", key = 2), enabled = false, needsPairing = true, netKey = "K"),
        )
        assertEquals(macs, SavedMacs.decode(SavedMacs.encode(macs)))
        assertEquals(emptyList<PairedMac>(), SavedMacs.decode(SavedMacs.encode(emptyList())))
    }

    /** As 0.4.0 wrote it. */
    @Test
    fun theOnlyMacOfOldIsKept() {
        val fingerprint = base64UrlEncode(ByteArray(32) { 1 })
        val old = """{"deviceId":"a","name":"Mac a","fingerprint":"$fingerprint","endpoints":[""" +
            """{"host":"192.168.1.5","port":47823,"kind":"LAN"},{"host":"100.64.0.1","port":47823,"kind":"TAILSCALE"}]}"""
        assertEquals(listOf(PairedMac(target("a"), enabled = true, handledCopyAt = 42, usedInvite = "beef")), SavedMacs.migrate(old, 42, "beef"))
        assertEquals(emptyList<PairedMac>(), SavedMacs.migrate("{", 42, null))
    }

    @Test
    fun aDamagedEntryDoesNotTakeTheOthersAlong() {
        val good = SavedMacs.encode(listOf(PairedMac(target("a")))).removeSurrounding("[", "]")
        val badKey = good.replace(Regex(""""fingerprint":"[^"]*""""), """"fingerprint":"***"""")
        val later = good.replaceFirst("{", """{"fromAFutureVersion":true,""")
        assertEquals(listOf(PairedMac(target("a"))), SavedMacs.decode("""[{"deviceId":"x"},$badKey,$later]"""))
        assertTrue(SavedMacs.decode("not json").isEmpty())
    }

    @Test
    fun pairingAddsAMac() {
        val old = listOf(PairedMac(target("a"), handledCopyAt = 7), PairedMac(target("b"), handledCopyAt = 5))
        val macs = old.paired(target("c"), usedInvite = "new", replacing = null, unpairedCopyAt = 0)
        assertEquals(old, macs.dropLast(1))
        // What was copied before it was paired isn't meant for it.
        assertEquals(PairedMac(target("c"), handledCopyAt = 7, usedInvite = "new"), macs.last())
        assertEquals(listOf(PairedMac(target("a"), usedInvite = "x")), emptyList<PairedMac>().paired(target("a"), "x", null, unpairedCopyAt = 0))
        assertEquals("a copy for a Mac that's gone", 9L, emptyList<PairedMac>().paired(target("a"), "x", null, unpairedCopyAt = 9).single().handledCopyAt)
        assertEquals("the same Mac again", 9L, old.paired(target("c"), "x", null, unpairedCopyAt = 9).last().handledCopyAt)
    }

    @Test
    fun pairingAgainUpdatesInPlace() {
        val old = listOf(PairedMac(target("a"), enabled = false, handledCopyAt = 7, usedInvite = "old", needsPairing = true), PairedMac(target("b")))
        val macs = old.paired(target("a", "Renamed", key = 9), usedInvite = "new", replacing = null, unpairedCopyAt = 0)
        assertEquals(PairedMac(target("a", "Renamed", key = 9), enabled = true, handledCopyAt = 7, usedInvite = "new"), macs[0])
        assertEquals(old[1], macs[1])
        assertEquals(2, macs.size)
    }

    @Test
    fun replacing() {
        val old = listOf(PairedMac(target("a")), PairedMac(target("b")))
        assertEquals("a reinstalled Mac has another id", listOf("c", "b"), old.paired(target("c"), "new", replacing = "a", unpairedCopyAt = 0).map { it.id })
        // The code of a Mac that's in the list already: the one with the problem stays.
        assertEquals(listOf("a", "b"), old.paired(target("b"), "new", replacing = "a", unpairedCopyAt = 0).map { it.id })
        assertEquals("removed meanwhile", listOf("a", "b", "c"), old.paired(target("c"), "new", replacing = "gone", unpairedCopyAt = 0).map { it.id })
    }
}
