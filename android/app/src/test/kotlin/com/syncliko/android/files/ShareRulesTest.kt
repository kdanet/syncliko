package com.syncliko.android.files

import com.syncliko.protocol.SynclikoProtocol
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.LocalDateTime

class ShareRulesTest {
    /** A browser shares a link as text and adds a picture of the page: the link is what the user means. With a log or a table it's the file. */
    @Test
    fun textWinsOnlyOverItsPreview() {
        assertEquals(SharedAs.TEXT_OR_FILE, sharedAs(isSingle = true, type = "text/plain", hasText = true, streams = 1))
        assertEquals(SharedAs.TEXT_OR_FILE, sharedAs(isSingle = true, type = "text/csv", hasText = true, streams = 1))
        assertTrue(isPreview("image/png", "page.png"))
        assertFalse(isPreview("text/plain", "notes.txt"))
        assertFalse(isPreview("text/csv", null))
        assertFalse(isPreview("application/octet-stream", "debug.log"))
        // No idea what it is: at least the text arrives.
        assertTrue(isPreview("application/octet-stream", "1234"))
        assertTrue(isPreview("application/octet-stream", null))
        assertTrue(isPreview(null, "page"))
    }

    @Test
    fun textAlone() {
        assertEquals(SharedAs.TEXT, sharedAs(isSingle = true, type = "text/plain", hasText = true, streams = 0))
        // Whatever its type says, there's nothing else to send.
        assertEquals(SharedAs.TEXT, sharedAs(isSingle = true, type = "image/png", hasText = true, streams = 0))
        assertEquals(SharedAs.TEXT, sharedAs(isSingle = false, type = null, hasText = true, streams = 0))
    }

    @Test
    fun aCaptionDoesNotReplaceTheFile() {
        assertEquals(SharedAs.STREAMS, sharedAs(isSingle = true, type = "image/jpeg", hasText = true, streams = 1))
        assertEquals(SharedAs.STREAMS, sharedAs(isSingle = true, type = "application/pdf", hasText = true, streams = 1))
        assertEquals(SharedAs.STREAMS, sharedAs(isSingle = true, type = null, hasText = true, streams = 1))
        // Several files with a note: the note would be all that's left of them.
        assertEquals(SharedAs.STREAMS, sharedAs(isSingle = false, type = "text/plain", hasText = true, streams = 2))
    }

    @Test
    fun aTextFileIsAFile() {
        assertEquals(SharedAs.STREAMS, sharedAs(isSingle = true, type = "text/x-vcard", hasText = false, streams = 1))
        assertFalse(isClipImage("text/plain", "text/plain", 10))
    }

    @Test
    fun nothingShared() = assertEquals(SharedAs.NOTHING, sharedAs(isSingle = true, type = "image/png", hasText = false, streams = 0))

    @Test
    fun anImageGoesToTheClipboardIfItMayFit() {
        val limit = SynclikoProtocol.MAX_CLIP_SIZE.toLong()
        assertTrue(isClipImage("image/jpeg", null, limit))
        assertTrue(isClipImage("image/jpeg", null, size = null))
        assertFalse(isClipImage("image/jpeg", null, limit + 1))
        assertFalse(isClipImage("video/mp4", "image/*", 10))
    }

    @Test
    fun theHintCountsOnlyIfTheProviderHasNoIdea() {
        assertEquals("image/png", imageType("image/png", "image/*"))
        assertEquals("image/*", imageType(null, "image/*"))
        assertEquals("image/jpeg", imageType("application/octet-stream", "image/jpeg"))
        assertEquals(null, imageType("application/pdf", "image/jpeg"))
        assertEquals(null, imageType(null, "*/*"))
        assertEquals(null, imageType(null, null))
    }

    private val extensions = mapOf("image/jpeg" to "jpg", "application/pdf" to "pdf", "application/octet-stream" to "bin")

    private fun name(displayName: String?, lastSegment: String? = null, type: String? = null) =
        sharedFileName(displayName, lastSegment, type, extensions::get)

    @Test
    fun aNameGetsAnExtensionOnlyIfItHasNone() {
        assertEquals("photo.jpeg", name("photo.jpeg", type = "image/jpeg"))
        assertEquals("IMG_1.jpg", name("IMG_1", type = "image/jpeg"))
        // Not one, even with a dot in it.
        assertEquals("Letter to Mr. Smith.pdf", name("Letter to Mr. Smith", type = "application/pdf"))
        // Unknown on this phone, but the Mac may know better.
        assertEquals("scene.blend", name("scene.blend", type = "application/pdf"))
        assertEquals("README", name("README", type = "text/unknown"))
        assertEquals("README", name("README", type = "application/octet-stream"))
        assertEquals("README", name("README"))
    }

    @Test
    fun aMissingNameComesFromTheAddress() {
        assertEquals("report.pdf", name(null, "primary:Documents/report.pdf", "application/pdf"))
        assertEquals("1234.jpg", name("  ", "1234", "image/jpeg"))
        assertEquals("file.pdf", name(null, null, "application/pdf"))
    }

    /** It's shown here as it will be called there. */
    @Test
    fun aNameIsMadeSafe() {
        assertEquals("etcpasswd.pdf", name("../etc/passwd", type = "application/pdf"))
        assertEquals("a b.txt", name(" a\u0000 b.txt"))
    }

    @Test
    fun theTypeOfAReceivedFileComesFromItsName() {
        val types = mapOf("pdf" to "application/pdf", "jpg" to "image/jpeg")
        assertEquals("application/pdf", typeByName("Report.final.PDF", types::get))
        assertEquals("application/octet-stream", typeByName("scene.blend", types::get))
        assertEquals("application/octet-stream", typeByName("pdf", types::get))
    }

    @Test
    fun aTimeInTheNameKeepsTheExtension() {
        val now = LocalDateTime.of(2026, 1, 2, 3, 4, 5)
        assertEquals("report 2026-01-02 03.04.05.pdf", timestampedName("report.pdf", now))
        assertEquals("README 2026-01-02 03.04.05", timestampedName("README", now))
    }
}
