package com.syncliko.network

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.File
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** What all implementations are held to: protocol/network-vectors.json. */
class VectorsTest {
    private val all = Json.parseToJsonElement(File(System.getProperty("syncliko.vectors")).readText()).jsonObject
    private fun list(name: String) = all.getValue(name).jsonArray.map { it.jsonObject }
    private fun JsonObject.text(name: String) = getValue(name).jsonPrimitive.content
    private fun JsonObject.bytes(name: String) = assertNotNull(unb64(text(name)))
    private fun JsonObject.id(name: String) = assertNotNull(Id.parse(text(name)))

    @Test fun networks() {
        assertEquals(24, list("networks").size)
        for (case in list("networks")) {
            val name = case.text("name")
            val statements = case.getValue("statements").jsonArray.map { it.jsonObject }.map { s ->
                val read = assertNotNull(Statement.parse(s.bytes("payload"), s.bytes("signature")))
                assertEquals(s.id("id"), read.id)
                read to s.getValue("kept").jsonPrimitive.boolean
            }
            val want = case.getValue("members").jsonObject.mapValues { it.value.jsonPrimitive.content }
            fun check(n: Network) {
                assertEquals(want, n.view.members.values.associate { it.name to it.role.name.lowercase() }, name)
                assertEquals(case.id("digest"), n.digest, name)
                assertEquals(statements.filter { it.second }.map { it.first.id }.toSet(), n.statements.map { it.id }.toSet(), name)
            }
            val all = statements.map { it.first }
            for (order in listOf(all, all.reversed(), all.shuffled())) check(Network.unknown(case.id("network")).apply { take(order) })
            // One by one, again and again, as from many devices.
            check(Network.unknown(case.id("network")).apply { repeat(all.size) { all.reversed().forEach { take(listOf(it)) } } })
        }
    }

    @Test fun pairing() {
        assertEquals(2, list("pairing").size)
        for (p in list("pairing")) {
            val (j, i) = p.id("joiner") to p.id("inviter")
            assertContentEquals(p.bytes("commit"), PairMath.commit(j, i, p.bytes("joinerNonce")))
            val t = PairMath.transcript(
                p.getValue("how").jsonPrimitive.int, j, i, p.text("startHeader").encodeToByteArray(), p.text("answerHeader").encodeToByteArray(), p.bytes("joinerNonce"), p.bytes("inviterNonce"),
            )
            assertContentEquals(p.bytes("transcript"), t)
            assertEquals(p.text("digits"), PairMath.digits(t))
            assertContentEquals(p.bytes("joinerProof"), PairMath.joinerProof(p.bytes("token"), t))
            assertContentEquals(p.bytes("inviterProof"), PairMath.inviterProof(p.bytes("token"), t))
        }
    }

    @Test fun invites() {
        for (i in list("invites")) {
            val invite = assertNotNull(Invite.parse(" " + i.text("url") + "\n"))
            assertEquals(i.id("key"), invite.key)
            assertContentEquals(i.bytes("token"), invite.token)
            assertEquals(i.getValue("port").jsonPrimitive.int, invite.port)
            assertEquals(i.getValue("hosts").jsonArray.map { it.jsonPrimitive.content }, invite.hosts)
            assertEquals(i.text("url"), invite.url())
            assertNull(Invite.parse(i.text("url").dropLast(1)))
        }
        for (bad in listOf("", "syncliko://pair/", "syncliko://pair/AAAA", "syncliko://pair?v=1&id=x", "https://a.example")) assertNull(Invite.parse(bad))
    }

    @Test fun links() = list("links").forEach { assertEquals(it.getValue("isLink").jsonPrimitive.boolean, isLink(it.text("text")), it.text("text")) }

    @Test fun strictWhereOthersAre() {
        // Another signature for the same statement, with a number in a form that Java would take and Rust wouldn't.
        val me = SoftIdentity()
        fun form(s: Statement, change: (ByteArray) -> ByteArray) = Statement.parse(s.bytes, change(s.signature))!!
        var padded = Statement.start(me, "a", "b")
        // Until the first number starts with a zero byte, which it needs because it would be negative without.
        while (padded.signature[3].toInt() != 0x31) padded = Statement.start(me, "a", "b")
        assertTrue(padded.isSignedBy(me.spki))
        assertFalse(form(padded) { s -> s.filterIndexed { i, _ -> i != 4 }.toByteArray().also { it[1]--; it[3]-- } }.isSignedBy(me.spki))
        assertFalse(form(padded) { it + 0 }.isSignedBy(me.spki))
        assertFalse(form(padded) { s -> s.clone().also { it[20]++ } }.isSignedBy(me.spki))
        // Base64 with stray bits, and JSON that a generous parser reads.
        assertNotNull(unb64("AQ"))
        for (bad in listOf("AR", "AQ==", "A", "A+")) assertNull(unb64(bad), bad)
        val spki = b64(me.spki)
        assertNotNull(Statement.parse("""[ "start","$spki","n","o","x" ] """.encodeToByteArray(), ByteArray(0)))
        for (bad in listOf("""["start","$spki","n\u0020","o","x"]""", "[\"start\",\"$spki\",\"n\n\",\"o\",\"x\"]", """["start","$spki","n","o","x"],""", """["start","$spki","n","o",x]""", """["start","$spki","n","o","x",]""", "[]", ""))
            assertNull(Statement.parse(bad.encodeToByteArray(), ByteArray(0)), bad)
        assertNull(Statement.parse("[\"start\",\"$spki\",\"".encodeToByteArray() + 0xC3.toByte() + "\",\"o\",\"x\"]".encodeToByteArray(), ByteArray(0)))
    }

    @Test fun aFullNetworkStillRemoves() {
        val (mac, old, x) = List(3) { SoftIdentity() }
        val network = Network.start(mac, "Mac", "macos")
        network.add(mac, old.spki, Role.FULL, "Old", "")
        while (!network.isFull) network.add(mac, x.spki, Role.LIMITED, "X", "")
        val other = Network.unknown(network.id).apply { take(network.statements) }
        network.remove(mac, setOf(old.key))
        assertEquals(Refused.FULL, assertFailsWith<RefusedException> { network.add(mac, x.spki, Role.FULL, "Y", "") }.why)
        // The other devices hear of it, and so does this one after a restart.
        assertEquals(1, other.take(network.statements).size)
        for (n in listOf(other, Network.unknown(network.id).apply { take(network.statements) })) assertNull(n.view.role(old.key))
    }

    @Test fun names() {
        assertEquals("Mac 'mini'", cleanName(" Mac \"mini\"\n"))
        assertEquals("a/b", cleanName("a\\b"))
        assertEquals("?", cleanName(" \u0007 "))
        assertEquals("я".repeat(32), cleanName("я".repeat(40)))
        assertEquals("😀".repeat(16), cleanName("😀".repeat(17)))
        assertEquals("_.._etc_passwd", safeName("../../etc/passwd"))
        assertEquals("_CON.txt", safeName("CON.txt"))
        assertEquals("file", safeName(" .. "))
        val long = safeName("ж".repeat(300) + ".pdf")
        assertTrue(long.endsWith("ж.pdf") && long.encodeToByteArray().size <= 200)
    }
}
