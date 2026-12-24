package dev.syncr.prototype.notes

import dev.syncr.core.decodeSamples
import dev.syncr.prototype.companion.PhoneCompanion
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.*
import org.junit.Test
import java.nio.file.Files

/** The strip, Stop, Change… and the hands against the real Rust core (opt-in -PsyncrNativeHost=true). */
class SketchStopHostTest {
    private val tree = """
        SAY Start at f(3).
        T 500 40 28 f(3)
        O 500 40 62 34
        SAY It asks twice.
        L 468 72 330 160
        L 532 72 670 160
    """.trimIndent()
    /** The bytes of [tree] up to its second stage: a stage and one element of it, drawn. */
    private val begun = tree.substringBefore("O 500")
    private val passage = "The call tree of f(3)."

    private fun target(noteId: String = "n", sheet: String = "s", block: String = "b") =
        SketchTarget(noteId, sheet, block, passage, 0, passage.length.toUInt(), 100f, 1400f, 340f)

    private fun draft(item: String = tree) = InkDraft(target(), "k", "01J00000000000000000000000", 1u, ::decodeSamples)
        .also { d -> item.toByteArray().toList().chunked(7).forEach { d.feed(it.toByteArray()) }; d.finish() }

    private fun withNote(block: suspend CoroutineScope.(NotesRepository, SketchTarget) -> Unit) = runBlocking {
        val root = Files.createTempDirectory("syncr-strip-").toFile()
        val repo = NotesRepository(root.absolutePath)
        try {
            repo.create("Sketch"); assertNull(repo.state.value.error)
            repo.saveText(repo.textDraft(), passage)
            val note = repo.state.value.snapshot!!
            val text = note.textBlocks.single()
            withTimeout(20_000) { block(repo, target(note.noteId, text.sheetId, text.id)) }
        } finally {
            repo.leave(discard = true); repo.releaseLibrary(); root.deleteRecursively()
        }
    }

    private fun NotesRepository.untouched() {
        val note = state.value.snapshot!!
        assertNull(sketch.value) // no strip, no line, no pen, no wet stroke and no room kept
        assertTrue(note.strokes.isEmpty()); assertTrue(note.companionItems.isEmpty()); assertFalse(state.value.unsaved)
    }

    @Test fun theCoresHandsDrawAndTheDebugChoiceOnlyChangesHowMany() {
        fun played(wanted: Int?): Pair<UInt, String?> = draft().use { d ->
            val pen = PenPlayback(wanted)
            pen.advance(d.sketch.strokes, 100_000f)
            pen.advance(d.sketch.strokes, 0f)
            pen.pens to pen.caption(d.sketch)
        }
        assertEquals(dev.syncr.core.sketchPens() to "It asks twice.", played(null))
        assertEquals(1u to "It asks twice.", played(1))
    }

    /** Waiting is inside the first line with nothing drawn; drawing is a whole drawing the pen has not finished playing. */
    private fun source(drawing: Boolean): suspend ((ByteArray) -> Unit) -> Unit = { feed ->
        if (drawing) feed(tree.toByteArray()) else { feed("SAY Start".toByteArray()); awaitCancellation() }
    }
    private suspend fun NotesRepository.reached(drawing: Boolean): PlayingSketch {
        val now = sketch.filterNotNull().first { !drawing || it.complete }
        assertEquals(drawing, now.strokes.isNotEmpty())
        assertTrue("the waiting line has its room from the first moment", now.room != null)
        return now
    }

    @Test fun aStopWhileWaitingOrDrawingLeavesNothingAndCanBeAskedAgain() = withNote { repo, target ->
        for (drawing in listOf(false, true)) {
            val job = launch { repo.drawSketch(target, source(drawing)) }
            val first = repo.reached(drawing)
            repo.stopSketch(); job.join()
            repo.untouched()
            val stopped = checkNotNull(repo.asking.value)
            assertTrue(stopped.stopped != null && stopped.key == first.key)
            val again = launch { repo.askAgain() }
            repo.reached(drawing)
            assertNull(repo.asking.value)
            repo.cancelSketch(); again.join()
        }
    }
}
