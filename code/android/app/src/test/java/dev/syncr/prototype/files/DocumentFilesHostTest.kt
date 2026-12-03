package dev.syncr.prototype.files

import dev.syncr.core.*
import dev.syncr.prototype.notes.GeneratedCoreAdapter
import dev.syncr.prototype.notes.NotesRepository
import java.io.File
import java.nio.file.Files
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

/** Real generated bindings/core, temporary libraries only; opt-in -PsyncrNativeHost=true. */
class DocumentFilesHostTest {
    private fun temp(name: String) = Files.createTempDirectory("syncr-files-$name-").toFile()
    private fun create(root: File, title: String, kind: NoteKind): CreateNoteRequest {
        val request = CreateNoteRequest(newId(), newId(), newId(), title, null, kind)
        val library = GeneratedCoreAdapter().open(root.absolutePath)
        try { library.create(request) } finally { library.release() }
        return request
    }
    private fun names(root: File) = root.listFiles()!!.map { it.name }.filter { it.substringAfterLast('.') in setOf("snote", "scanvas") }

    @Test fun shareSaveAndImportCarryNoteAndCanvasThroughTheirOwnFileTypes() = runBlocking {
        val from = temp("from"); val to = temp("to"); val staging = temp("staging")
        val note = create(from, "Physics: week/1", NoteKind.NOTE)
        val canvas = create(from, "Ideas", NoteKind.CANVAS)
        assertEquals(setOf("${note.noteId}.snote", "${canvas.noteId}.scanvas"), names(from).toSet())
        val source = NotesRepository(from.absolutePath)
        val target = NotesRepository(to.absolutePath)
        try {
            source.loadLibrary(); target.loadLibrary()
            val files = StagedFiles(staging)
            val sharedNote = source.stageDocument(note.noteId, files)!!
            val sharedCanvas = source.stageDocument(canvas.noteId, files)!!
            assertEquals("Physics week 1.snote", sharedNote.name)
            assertEquals(sharedNote.name, sharedNote.file.name)
            assertEquals(DocumentTypes.NOTE_MIME, sharedNote.mime)
            assertEquals("Ideas.scanvas", sharedCanvas.name)
            assertEquals(DocumentTypes.CANVAS_MIME, sharedCanvas.mime)
            assertNull(source.state.value.error)

            assertEquals(note.noteId, target.importDocument(sharedNote.file.absolutePath))
            assertEquals(canvas.noteId, target.importDocument(sharedCanvas.file.absolutePath))
            assertEquals(setOf("${note.noteId}.snote", "${canvas.noteId}.scanvas"), names(to).toSet())
            assertEquals(2, target.state.value.notes.size)

            // Importing again never replaces anything; the banner says so in words.
            val before = File(to, "${note.noteId}.snote").readBytes()
            assertNull(target.importDocument(sharedNote.file.absolutePath))
            assertTrue(target.state.value.error!!.contains("already in your library"))
            assertArrayEquals(before, File(to, "${note.noteId}.snote").readBytes())

            // A file that is not a document is refused in plain words.
            val junk = File(staging, "junk.snote").also { it.writeText("not a database") }
            assertNull(target.importDocument(junk.absolutePath))
            assertTrue(target.state.value.error!!.startsWith("That file isn't a Syncr note or canvas"))
            assertEquals(2, names(to).size)

            // A copy takes its name from the kind inside, not from the file's name.
            val renamed = File(sharedCanvas.file.parentFile, "Mislabelled.snote").also { sharedCanvas.file.copyTo(it) }
            val third = temp("third")
            val other = NotesRepository(third.absolutePath)
            try {
                other.loadLibrary()
                assertEquals(canvas.noteId, other.importDocument(renamed.absolutePath))
                assertEquals(listOf("${canvas.noteId}.scanvas"), names(third))
            } finally { other.releaseLibrary(); third.deleteRecursively() }
        } finally {
            source.releaseLibrary(); target.releaseLibrary()
            from.deleteRecursively(); to.deleteRecursively(); staging.deleteRecursively()
        }
    }
}
