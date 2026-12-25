package com.syncliko.network

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** The same tests as in linux/crates/protocol. */
class NetworkTest {
    private fun copy(n: Network) = Network.unknown(n.id).apply { take(n.statements) }
    private fun names(n: Network) = n.view.members.values.map { it.name }.sorted()

    @Test fun aNetworkMadeWithTheApi() {
        val (mac, phone, pc, x, y) = List(5) { SoftIdentity() }
        val onMac = Network.start(mac, "Mac \"mini\"", "macos")
        onMac.add(mac, phone.spki, Role.FULL, "Pixel", "android")
        val onPhone = copy(onMac)
        onPhone.add(phone, pc.spki, Role.FULL, "PC", "linux")
        val onPc = copy(onPhone)
        // The PC shows the Mac, which has never heard of it, why it belongs.
        onMac.take(onPc.proof(pc.key, mac.key))
        assertEquals(Role.FULL, onMac.view.role(pc.key))
        // The phone is stolen and adds a laptop, which adds another one and is hidden by a removal.
        onPhone.add(phone, x.spki, Role.FULL, "X", "?")
        val onX = copy(onPhone)
        val hidden = onX.add(x, y.spki, Role.FULL, "Y", "?")
        onPc.take(onPhone.statements)
        val removal = onPc.remove(pc, setOf(phone.key, x.key))
        onPc.take(onX.statements.filter { it.id == hidden })
        assertEquals(listOf("Mac 'mini'", "PC"), names(onPc))
        assertEquals(pc.key, onPc.view.removedBy(phone.key))
        // Told to the phone, it knows that it's out, and by whom.
        assertTrue(onPc.proof(pc.key, phone.key).any { it.id == removal })
        assertEquals(Role.FULL, onPhone.view.role(phone.key))
        onPhone.take(onPc.proof(pc.key, phone.key))
        assertNull(onPhone.view.role(phone.key))
        assertEquals(Refused.NOT_ALLOWED, assertFailsWith<RefusedException> { onPhone.add(phone, y.spki, Role.FULL, "Y", "?") }.why)
        // A changed byte isn't signed.
        val s = onPc.statements.first { it.id == removal }
        val forged = Statement.parse(s.bytes.clone().also { it[it.size - 5] = if (it[it.size - 5] == 'A'.code.toByte()) 'B'.code.toByte() else 'A'.code.toByte() }, s.signature)
        assertTrue(onMac.take(listOf(assertNotNull(forged))).isEmpty())
    }

    @Test fun aLimitedDeviceChangesNothingButCanLeave() {
        val (mac, vps, other) = List(3) { SoftIdentity() }
        val net = Network.start(mac, "Mac", "macos")
        net.add(mac, vps.spki, Role.LIMITED, "vps", "linux")
        assertFailsWith<RefusedException> { net.add(vps, other.spki, Role.FULL, "X", "") }
        assertFailsWith<RefusedException> { net.remove(vps, setOf(mac.key)) }
        net.remove(vps, setOf(vps.key))
        assertEquals(listOf("Mac"), names(net))
    }

    @Test fun orphansComeBack() {
        val (mac, phone, tv) = List(3) { SoftIdentity() }
        val net = Network.start(mac, "Mac", "macos")
        net.add(mac, phone.spki, Role.FULL, "Pixel", "android")
        val onPhone = copy(net)
        onPhone.add(phone, tv.spki, Role.FULL, "TV", "linux")
        net.remove(mac, setOf(phone.key)) // without having heard of the TV
        net.take(onPhone.statements)
        assertEquals(listOf("Mac"), names(net))
        assertEquals(listOf("TV"), net.view.orphans.map { it.name })
        net.add(mac, tv.spki, Role.FULL, "TV", "linux")
        assertEquals(listOf("Mac", "TV"), names(net))
        assertTrue(net.view.orphans.isEmpty())
    }

    @Test fun theOrderOfClips() {
        val hour = 3_600_000L
        val (mac, phone, pc) = List(3) { Order() }
        pc.copied("X", "pc", 5 * hour, 1_000) // its clock is five hours ahead
        val y = phone.copied("Y", "phone", 60_000, 60_000)
        assertTrue(mac.received(y, "phone", "Y", 0, 60_000))
        val (a, b) = phone.current(61_000) to pc.current(61_000)
        assertTrue(phone.learn(pc.highest) && pc.learn(phone.highest))
        val raised = assertNotNull(phone.settle(b, 61_000), "the younger copy moves up")
        assertNull(pc.settle(a, 61_000))
        assertTrue(pc.received(raised, "phone", "Y", 1_000, 61_000))
        mac.learn(phone.highest) // told at once
        val w = mac.copied("W", "mac", 70_000, 70_000)
        assertTrue(phone.received(w, "mac", "W", 0, 70_000) && pc.received(w, "mac", "W", 0, 70_000))
        assertFalse(mac.received(y, "phone", "Y", 0, 70_000), "an old copy that arrives late goes to Recent only")
        assertFalse(mac.learn(Long.MAX_VALUE))
        assertFalse(mac.learn(-1))
        // Copied before this device was started: the clock began later.
        assertEquals(100_500, Order().apply { received(1, "a", "A", 100_000, 500) }.current(1_000)?.age)
    }
}
