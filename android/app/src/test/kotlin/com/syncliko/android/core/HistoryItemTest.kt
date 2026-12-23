package com.syncliko.android.core

import com.syncliko.protocol.Clip
import com.syncliko.protocol.ClipKind
import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class HistoryItemTest {
    @Test
    fun previewIsShortAndOnOneLine() {
        assertEquals("a b c", HistoryItem.previewOf(ClipKind.TEXT, "  a\n\tb   c \n".encodeToByteArray()))
        assertEquals("", HistoryItem.previewOf(ClipKind.IMAGE, ByteArray(10)))
        val huge = "слово ".repeat(1_000_000).encodeToByteArray()
        val preview = HistoryItem.previewOf(ClipKind.TEXT, huge)
        assertTrue(preview.length <= 300)
        assertTrue(preview.startsWith("слово слово"))
    }

    @Test
    fun previewNeverEndsInHalfACharacter() {
        for (pad in 0..3) {
            val text = "x".repeat(1_990 + pad) + "🙂🙂🙂🙂"
            assertFalse(HistoryItem.previewOf(ClipKind.TEXT, text.encodeToByteArray()).contains('\uFFFD'))
        }
    }

    /** History written by 0.3.x must survive the update. */
    @Test
    fun readsTheOldIndex() {
        val clip = Clip.text("hello", "mac-1")
        val old = """[{"header":${Json.encodeToString(clip.header)},"received":true,"at":123}]"""
        val item = Json.decodeFromString<List<HistoryItem>>(old).single()
        assertEquals(clip.header, item.header)
        assertTrue(item.received && item.delivered && !item.pinned)
    }
}
