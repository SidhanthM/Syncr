package dev.syncr.prototype.ui

import androidx.compose.runtime.saveable.SaverScope
import dev.syncr.prototype.notes.NotesRepository
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.nio.file.Files

class DraftSaverHostTest {
    @Test fun aTurnOfThePhoneBringsBackTheCurrentWordsNotTheOnesTheFieldOpenedWith() = runBlocking {
        val root = Files.createTempDirectory("syncr-saver-").toFile()
        val repo = NotesRepository(root.absolutePath)
        try {
            repo.create("Saver"); repo.saveText(repo.textDraft(), "opened with")
            val opened = repo.textDraft()
            val saver = draftSaver(repo)
            val saved = with(saver) { SaverScope { true }.save(opened) }!!
            repo.saveText(opened, "opened with, then typed")
            assertEquals("opened with, then typed", saver.restore(saved)!!.text)
            assertEquals(repo.textDraft().head, saver.restore(saved)!!.head)
            // Another note is open when the app comes back: the field starts again.
            @Suppress("UNCHECKED_CAST") val other = ArrayList(saved as List<String>).also { it[0] = "another-note" }
            assertNull(saver.restore(other))
        } finally {
            repo.leave(discard = true); repo.releaseLibrary(); root.deleteRecursively()
        }
    }
}
