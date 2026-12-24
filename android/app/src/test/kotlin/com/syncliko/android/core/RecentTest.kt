package com.syncliko.android.core

import com.syncliko.protocol.Clip
import com.syncliko.protocol.ClipHeader
import com.syncliko.protocol.ClipKind
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class RecentTest {
    private val phone = "phone"
    private fun clip(text: String, createdAt: Long = 1) = Clip.text(text, phone).let { Clip(it.header.copy(createdAt = createdAt), it.content) }
    private fun mine(clip: Clip) = HistoryItem.of(clip, from = null)
    private fun List<HistoryItem>.confirmed(clip: Clip, mac: String) = confirmed(clip.id, clip.header, mac, now = 99)

    @Test
    fun everyMacThatConfirmsIsListed() {
        val clip = clip("one")
        var list = emptyList<HistoryItem>().adding(mine(clip))
        assertFalse(list.single().delivered)
        list = list.confirmed(clip, "Office").confirmed(clip, "Home").confirmed(clip, "Office")
        assertTrue(list.single().delivered)
        assertEquals(listOf("Office", "Home"), list.single().deliveredTo)
    }

    @Test
    fun aLateConfirmationWithoutTheClipStillCounts() {
        val clip = clip("one")
        val list = listOf(mine(clip)).confirmed(clip.id, null, "Office", now = 99)
        assertEquals(listOf("Office"), list.single().deliveredTo)
    }

    @Test
    fun aConfirmationDoesNotBringBackWhatTheUserRemoved() {
        val other = mine(clip("other"))
        assertEquals(listOf(other), listOf(other).confirmed(clip("removed"), "Office"))
    }

    /** The Mac that was away gets the copy later, read from the clipboard anew: another id, but the same moment. */
    @Test
    fun theSameCopySentAgainToOneMacIsOneEntry() {
        val first = clip("one", createdAt = 5)
        val again = clip("one", createdAt = 5)
        val newer = mine(clip("two"))
        val list = listOf(newer, mine(first)).confirmed(first, "Office").confirmed(again, "Home")
        assertEquals(listOf(newer.key, first.id), list.map { it.key })
        assertEquals(listOf("Office", "Home"), list[1].deliveredTo)
    }

    @Test
    fun copiedAgainItMovesUpWhenItArrives() {
        val received = HistoryItem.of(clip("one"), from = "Home").copy(pinned = true)
        val newer = mine(clip("two"))
        val again = clip("one", createdAt = 50)
        val top = listOf(newer, received).confirmed(again, "Office").confirmed(again, "Home").first()
        assertEquals(again.id, top.key)
        assertEquals(listOf("Office", "Home"), top.deliveredTo)
        assertEquals(99L, top.at)
        assertTrue(top.pinned && top.delivered && !top.received)
        assertNull(top.from)
    }

    @Test
    fun theSameContentIsListedOnce() {
        val pinned = mine(clip("one")).copy(pinned = true)
        val list = listOf(mine(clip("two")), pinned).adding(HistoryItem.of(clip("one"), from = "Home"))
        assertEquals(listOf("Home", null), list.map { it.from })
        assertTrue(list[0].pinned && list[0].received && list[0].delivered)
    }

    @Test
    fun theOldestGoFirstButNotPinnedOnes() {
        var list = listOf(mine(clip("pinned")).copy(pinned = true))
        repeat(40) { list = list.adding(mine(clip("clip $it"))) }
        assertEquals(31, list.size)
        assertEquals("clip 39", list.first().preview)
        assertEquals("pinned", list.last().preview)

        val header = clip("big").header
        fun big(id: String) = HistoryItem(header.copy(id = id, sha256 = id, size = 90 * 1_048_576), received = true, at = 0)
        assertEquals(listOf("c", "b"), listOf(big("b"), big("a")).adding(big("c")).map { it.key })
    }

    // region The file

    /** What 0.4.0 knows of an entry. */
    @Serializable
    private data class Item040(
        val header: ClipHeader,
        val received: Boolean,
        val at: Long,
        val pinned: Boolean = false,
        val delivered: Boolean = true,
        val preview: String = "",
    )

    private val json = Json { ignoreUnknownKeys = true }

    @Test
    fun readsTheListOf040() {
        val header = ClipHeader(7, "ID-1", ClipKind.TEXT, "text/plain;charset=utf-8", "mac-1", false, "aa", 5)
        val raw = """{"createdAt":7,"id":"ID-1","kind":"text","mime":"text/plain;charset=utf-8","origin":"mac-1","sensitive":false,"sha256":"aa","size":5}"""
        val items = json.decodeFromString<List<HistoryItem>>(
            """[{"header":$raw,"received":true,"at":123,"pinned":true,"preview":"hello"},{"header":$raw,"received":false,"at":5,"delivered":false},""" +
                """{"header":$raw,"received":false,"at":5}]""",
        )
        assertEquals(HistoryItem(header, received = true, at = 123, pinned = true, delivered = true, preview = "hello"), items[0])
        assertFalse(items[1].delivered)
        // It arrived, but nobody wrote down where.
        assertTrue(items[2].delivered)
        assertEquals(emptyList<String>(), items[2].deliveredTo)
        assertNull(items[0].from)
    }

    @Test
    fun version040CouldReadOurs() {
        val clip = clip("one")
        val waiting = mine(clip("two"))
        val list = listOf(mine(clip)).confirmed(clip, "Office") + waiting + HistoryItem.of(clip("three"), from = "Home")
        val old = json.decodeFromString<List<Item040>>(json.encodeToString(list))
        assertEquals(list.map { it.header }, old.map { it.header })
        assertEquals(listOf(false, false, true), old.map { it.received })
        assertEquals(listOf(true, false, true), old.map { it.delivered })
        assertEquals(list, json.decodeFromString<List<HistoryItem>>(json.encodeToString(list)))
    }

    // endregion
}
