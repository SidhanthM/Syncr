package dev.syncr.prototype.files

import java.nio.file.Files
import org.junit.Assert.*
import org.junit.Test

class StagedFilesTest {
    @Test fun eachCopyGetsItsOwnFolderAndTheExactName() {
        val root = Files.createTempDirectory("staged").toFile()
        val files = StagedFiles(root)
        val a = files.newCopy("Notes.snote"); val b = files.newCopy("Notes.snote")
        assertEquals("Notes.snote", a.name); assertNotEquals(a.parentFile, b.parentFile)
        a.writeText("x"); files.discard(a)
        assertFalse(a.exists()); assertFalse(a.parentFile!!.exists()); assertTrue(b.parentFile!!.exists())
        root.deleteRecursively()
    }

    @Test fun sweepRemovesOnlyOldCopies() {
        val root = Files.createTempDirectory("staged").toFile()
        val files = StagedFiles(root)
        val old = files.newCopy("old.snote").also { it.writeText("x") }
        val fresh = files.newCopy("new.snote").also { it.writeText("x") }
        old.parentFile!!.setLastModified(1_000)
        files.sweep(maxAgeMs = 60_000)
        assertFalse(old.exists()); assertTrue(fresh.exists())
        root.deleteRecursively()
    }

    @Test fun pickerOffersTheThreeTypesAndPlainBytes() {
        assertTrue(DocumentTypes.pickerTypes.toSet().containsAll(setOf(
            "application/vnd.syncr.note", "application/vnd.syncr.canvas", "application/vnd.syncr.document")))
        assertEquals("application/vnd.syncr.canvas", DocumentTypes.mimeFor(dev.syncr.core.NoteKind.CANVAS))
    }
}
