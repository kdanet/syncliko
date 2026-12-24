package com.syncliko.transport

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/** The same cases as on the Mac. */
class FileNameTest {
    @Test
    fun staysWhatItIsWhenHarmless() {
        listOf("photo.jpg", "Отчёт за май.pdf", "a..b", "no extension", "👩‍👩‍👧.png", "archive.tar.gz")
            .forEach { assertEquals(it, safeFileName(it)) }
    }

    @Test
    fun cannotLeadAnywhereElse() {
        assertEquals("etcpasswd", safeFileName("../../etc/passwd"))
        assertEquals("CWindowsx.exe", safeFileName("C:\\Windows\\x.exe"))
        assertEquals("bashrc", safeFileName(".bashrc"))
        assertEquals("hidden", safeFileName(" . .hidden "))
        assertEquals("ab.txt", safeFileName("a\n\u0000\u007Fb.txt"))
    }

    @Test
    fun isNeverEmpty() {
        listOf("", "   ", "..", "/", ":\\", "\u0001").forEach { assertEquals("file", safeFileName(it), it) }
    }

    @Test
    fun isCutToTwoHundredBytesButKeepsTheExtension() {
        val ascii = safeFileName("a".repeat(500) + ".jpeg")
        assertEquals("a".repeat(195) + ".jpeg", ascii)
        val cyrillic = safeFileName("ж".repeat(300) + ".pdf")
        assertEquals("ж".repeat(98) + ".pdf", cyrillic)
        // A character outside the BMP is kept whole or not at all.
        val emoji = safeFileName("x" + "😀".repeat(100) + ".png")
        assertEquals("x" + "😀".repeat(48) + ".png", emoji)
        assertTrue(emoji.encodeToByteArray().size <= 200)
        // What follows the last dot here is no extension.
        assertEquals(200, safeFileName("Dr. " + "b".repeat(300)).length)
        assertEquals("a".repeat(200), safeFileName("a".repeat(200)))
    }
}
