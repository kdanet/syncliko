package com.syncliko.android.core

import com.syncliko.protocol.Clip
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ClipSearchTest {
    private fun fold(text: String) = ClipSearch.fold(ClipSearch.oneLine(text))

    @Test
    fun matchesWhateverTheCaseAndTheAccents() {
        val item = HistoryItem.of(Clip.text("Ёлка и Café", "mac-1"), "MacBook")
        for (words in listOf("елка", "ЁЛКА", " cafe ", "macbook")) assertTrue(words, ClipSearch.matches(item, fold(words)))
        assertFalse(ClipSearch.matches(item, fold("нет")))
        assertFalse(item.isLong)
    }

    @Test
    fun showsWhatIsAroundTheWords() {
        val text = "сено ".repeat(5_000) + "начало\nконца й🙂 ИГЛА\tв стоге " + "сено ".repeat(5_000)
        assertTrue(HistoryItem.of(Clip.text(text, "mac-1"), null).isLong)
        val found = ClipSearch.excerpt(text, fold("игла"))!!
        assertTrue(found, found.startsWith("…") && "конца й🙂 ИГЛА в стоге сено" in found && found.length <= 222)
        // Across the end of a line
        assertTrue("начало конца" in ClipSearch.excerpt(text, fold("начало  конца"))!!)
        assertEquals("игла", ClipSearch.excerpt("игла", "игла"))
        assertNull(ClipSearch.excerpt(text, fold("иголка")))
    }
}
