package com.syncliko.android.core

import com.syncliko.android.core.NetDevice.Lost
import com.syncliko.network.Device
import com.syncliko.network.Id
import com.syncliko.network.Link
import com.syncliko.network.Status
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.IOException

class NetDeviceTest {
    @get:Rule val folder = TemporaryFolder()

    private fun id(n: Int) = Id(ByteArray(32) { n.toByte() })
    private val home = id(100)
    private val work = id(101)

    private fun device(n: Int, net: Id = home, name: String = "Device $n", os: String = "linux", limited: Boolean = false, off: Boolean = false) =
        Device(id(n), name, os, limited, null, null, Link.AWAY, 0, off, listOf(net), false)

    private fun status(nets: List<Id>, vararg devices: Device) = Status(id(0), "Phone", nets = nets, devices = devices.toList())
    private fun List<NetDevice>.after(status: Status, left: Set<String> = emptySet()) = updated(status, left, Lost.REMOVED)
    private val List<NetDevice>.ids get() = map { it.id }

    @Test
    fun everythingSurvivesAStart() {
        val devices = listOf(device(1), device(2, limited = true, off = true)).map { it.remembered() } + device(3).remembered().copy(lost = Lost.NEW_KEY, adder = "x", addedBy = "Mac")
        assertEquals(devices, NetDevice.decode(NetDevice.encode(devices)))
        assertEquals("a damaged entry", devices.drop(1), NetDevice.decode(NetDevice.encode(devices).replaceFirst("\"name\"", "\"nom\"")))
        assertTrue(NetDevice.decode("").isEmpty())
    }

    @Test
    fun knownDevicesKeepTheirPlace() {
        val before = emptyList<NetDevice>().after(status(listOf(home), device(5), device(3)))
        val after = before.after(status(listOf(home), device(1), device(3, name = "New name"), device(5)))
        assertEquals(listOf(id(5), id(3), id(1)).map { "$it" }, after.ids)
        assertEquals("New name", after[1].name)
    }

    @Test
    fun aRemovedDeviceIsGone() {
        val before = emptyList<NetDevice>().after(status(listOf(home), device(1), device(2)))
        assertEquals(listOf("${id(2)}"), before.after(status(listOf(home), device(2))).ids)
    }

    /** Somebody removed this phone. That's something to see, not an empty list. */
    @Test
    fun outOfANetworkItsComputersHaveToBePairedAgain() {
        val before = emptyList<NetDevice>().after(status(listOf(home, work), device(1), device(2, os = "android"), device(3, limited = true), device(4, work)))
        val out = before.after(status(listOf(work), device(4, work)))
        assertEquals(listOf("${id(1)}" to Lost.REMOVED, "${id(4)}" to null), out.map { it.id to it.lost })
        assertEquals("it stays that way", out, out.after(status(listOf(work), device(4, work))))
        // Paired with it again, or with another one of that network.
        assertNull(out.after(status(listOf(home, work), device(1), device(4, work))).first().lost)
        assertEquals("left on purpose", listOf("${id(4)}"), before.after(status(listOf(work), device(4, work)), left = setOf("$home")).ids)
    }

    @Test
    fun theStateIsReplacedAsAWhole() {
        val file = File(folder.root, "network.json")
        val state = StateFile(file)
        assertNull("nothing saved yet", state.load())
        state.save("один")
        state.save("два")
        assertEquals("два", StateFile(file).load())
        assertEquals(listOf("network.json"), folder.root.list()!!.toList())
        // Can't be written: the old one stays, and whoever saves hears of it.
        File(folder.root, "network.json.tmp").mkdir()
        assertThrows(IOException::class.java) { state.save("три") }
        assertEquals("два", state.load())
        state.setAside()
        assertNull(state.load())
    }

    @Test
    fun hugePhotosAreScaledDown() {
        assertEquals(1, sampleSize(4000, 3000))
        assertEquals(1, sampleSize(8160, 6120))
        assertEquals(2, sampleSize(16320, 12240))
        assertEquals(1, sampleSize(1, 1))
    }
}
