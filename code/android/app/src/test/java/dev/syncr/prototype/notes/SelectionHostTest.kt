package dev.syncr.prototype.notes

import dev.syncr.core.*
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import java.nio.file.Files

/** Selection edits (move, restyle, delete, paste and duplicate) against the real core (opt-in: -PsyncrNativeHost=true). */
class SelectionHostTest {
    private fun samples(x: Float, y: Float) = SampleChannels(listOf(x, x + 100f), listOf(y, y + 50f), listOf(.5f, .6f), listOf(0u, 8u), null, null)

    private suspend fun fresh(block: suspend (NotesRepository) -> Unit) {
        val root = Files.createTempDirectory("syncr-selection-").toFile()
        val repo = NotesRepository(root.absolutePath)
        try {
            repo.loadLibrary()
            repo.create("Selection", null, NoteKind.NOTE, NewNoteLayout(1600f, 2262.9f))
            assertNull(repo.state.value.error)
            block(repo)
        } finally { repo.leave(discard = true); repo.releaseLibrary(); root.deleteRecursively() }
    }

    private fun NotesRepository.snap() = state.value.snapshot!!

    private suspend fun NotesRepository.settle() { retry(); assertNull(state.value.error); assertFalse(state.value.unsaved) }

    private suspend fun seed(repo: NotesRepository): Pair<String, String> {
        val sheet = repo.snap().sheets.first().id
        val stroke = newId()
        assertTrue(repo.stageStroke(InkPreview(stroke, sheet, samples(300f, 300f), Brush(BrushFamily.PEN, BrushSize.MEDIUM, InkColour.INK))))
        repo.settle()
        val block = newId()
        repo.saveText(repo.textDraft(null, FreePlace(sheet, 600f, 300f, 400f, block)), "hello free text")
        assertNull(repo.state.value.error)
        return stroke to block
    }

    @Test fun moveRestyleAndDeleteTouchStrokesAndFreeTextAndUndoTakesEachAsOneStep() = runBlocking {
        fresh { repo ->
            val (stroke, block) = seed(repo)
            val ids = setOf(stroke, block)
            assertTrue(repo.stageMarks(MarkEdit.Transform(ids, translation(10.0, 20.0), emptyMap()))); repo.settle()
            assertEquals(10.0, repo.snap().strokes.single().transform.tx, 1e-9)
            assertEquals(20.0, repo.snap().textBlocks.single { it.id == block }.transform.ty, 1e-9)
            // Free text keeps its size and shape: a scale or a turn moves its corner only.
            assertTrue(repo.stageMarks(MarkEdit.Transform(setOf(block), scaleAbout(2.0, 0.0, 0.0), emptyMap()))); repo.settle()
            val text = repo.snap().textBlocks.single { it.id == block }
            assertEquals(1.0, text.transform.a, 1e-9)
            assertEquals((600.0 + 10.0) * 2 - 600.0, text.transform.tx, 1e-6)

            assertTrue(repo.stageMarks(MarkEdit.Style(ids, StyleChange.Ink(Ink.Named(InkColour.RED))))); repo.settle()
            assertEquals(InkColour.RED, repo.snap().strokes.single().brush.colour)
            assertEquals(InkColour.RED, repo.snap().textBlocks.single { it.id == block }.style.colour)
            assertTrue(repo.stageMarks(MarkEdit.Style(ids, StyleChange.Thicker))); repo.settle()
            assertEquals(BrushSize.LARGE, repo.snap().strokes.single().brush.size)
            assertEquals(BrushSize.MEDIUM, repo.snap().textBlocks.single { it.id == block }.style.size) // text takes colour only
            assertTrue(repo.stageMarks(MarkEdit.Style(ids, StyleChange.Pen(InkTool.BALLPOINT)))); repo.settle()
            assertEquals(PenLook.BALLPOINT, repo.snap().strokes.single().brush.look)
            assertTrue(repo.stageMarks(MarkEdit.Style(ids, StyleChange.Pen(InkTool.HIGHLIGHTER)))); repo.settle()
            assertEquals(BrushFamily.HIGHLIGHTER, repo.snap().strokes.single().brush.family)
            assertNull(repo.snap().strokes.single().brush.look)

            repo.history(false); repo.settle() // one undo step per Style change
            assertEquals(BrushFamily.PEN, repo.snap().strokes.single().brush.family)

            assertTrue(repo.stageMarks(MarkEdit.Delete(ids))); repo.settle()
            assertTrue(repo.snap().strokes.single().tombstone)
            assertTrue(repo.snap().textBlocks.single { it.id == block }.tombstone)
        }
    }

    @Test fun pasteAndDuplicateCarryTheTransformAndTextAndInkPastesUndoInOneStep() = runBlocking {
        fresh { repo ->
            val (stroke, _) = seed(repo)
            val sheet = repo.snap().sheets.first()
            assertTrue(repo.stageMarks(MarkEdit.Transform(setOf(stroke), SelectionBox.rotateAbout(Math.PI / 2, 350.0, 325.0), emptyMap()))); repo.settle()
            val saved = repo.snap().strokes.single()
            val ink = ClipStroke(sheet.id, repo.state.value.samples.getValue(stroke), saved.brush, canvasTransform(sheet, saved.transform), Bounds(0f, 0f, 1f, 1f))
            val words = ClipText(sheet.id, "hello free text", 400f, TextStyle(BrushSize.MEDIUM, InkColour.INK), 600f, 300f, Bounds(600f, 300f, 1000f, 360f))

            // A paste of ink: two commands (add, then its transform), one undo step.
            val inkIds = listOf(newId())
            assertTrue(repo.stageMarks(MarkEdit.Add(Clip(listOf(ink)), 24f to 24f, sheet.id, emptyMap(), inkIds))); repo.settle()
            val copy = repo.snap().strokes.single { it.id == inkIds[0] }
            val expected = compose(translation(24.0, 24.0), saved.transform)
            assertEquals(expected.a, copy.transform.a, 1e-6); assertEquals(expected.b, copy.transform.b, 1e-6)
            assertEquals(expected.tx, copy.transform.tx, 1e-6); assertEquals(expected.ty, copy.transform.ty, 1e-6)
            assertEquals(repo.state.value.samples.getValue(stroke), repo.state.value.samples.getValue(inkIds[0]))
            repo.history(false); repo.settle()
            assertTrue(repo.snap().strokes.single { it.id == inkIds[0] }.tombstone)
            assertFalse(repo.snap().strokes.single { it.id == stroke }.tombstone)

            // Ink and free text together are accepted by the core, text with its words, style and place.
            val both = listOf(newId(), newId())
            assertTrue(repo.stageMarks(MarkEdit.Add(Clip(listOf(ink, words)), 24f to 24f, sheet.id, emptyMap(), both))); repo.settle()
            val text = repo.snap().textBlocks.single { it.id == both[1] }
            assertEquals(624f, text.originX); assertEquals(324f, text.originY)
            assertEquals("hello free text", text.text); assertEquals(400f, text.width)
            assertFalse(repo.snap().strokes.single { it.id == both[0] }.tombstone)
        }
    }
}
