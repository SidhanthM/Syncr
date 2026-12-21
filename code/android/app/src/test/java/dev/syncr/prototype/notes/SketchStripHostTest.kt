package dev.syncr.prototype.notes

import dev.syncr.core.decodeSamples
import dev.syncr.prototype.companion.PhoneCompanion
import dev.syncr.prototype.ui.sketchStripLine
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

/** The plan strip, Stop, Change… and the pace against the real Rust core (opt-in -PsyncrNativeHost=true). */
class SketchStripHostTest {
    private val graph = """{"frame":"graph","skeleton":{"shape":"tree","nodes":["f(3)","f(2)","f(1)"],"edges":[[0,1],[0,2]]},"steps":[{"show":["n0"],"caption":"Start at f(3)."},{"show":["e0","n1","e1","n2"],"caption":"It asks twice."}],"callouts":[]}"""
    private val freehand = """{"frame":"freehand","skeleton":{"parts":["a","b","c"]},"steps":[{"show":["p0","p1","p2"],"caption":"All of it."}],"strokes":[{"part":0,"pts":[10,20,90,20]},{"part":1,"pts":[10,50,90,50]},{"part":2,"pts":[10,80,90,80]}]}"""
    private val passage = "The call tree of f(3)."

    private fun target(noteId: String = "n", sheet: String = "s", block: String = "b") =
        SketchTarget(noteId, sheet, block, passage, 0, passage.length.toUInt(), 100f, 1400f, 340f)

    private fun draft(item: String) = InkDraft(target(), "k", "01J00000000000000000000000", 1u, ::decodeSamples)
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

    @Test fun theStripReadsThenNamesThenListsBeforeTheFirstStroke() {
        InkDraft(target(), "k", "01J00000000000000000000000", 1u, ::decodeSamples).use { draft ->
            val seen = ArrayList<Pair<String, List<String>>>()
            fun look() {
                if (draft.sketch.strokes.isNotEmpty()) return
                val now = sketchStripLine(draft.sketch) to draft.sketch.header?.parts.orEmpty()
                if (now != seen.lastOrNull()) seen += now
            }
            look()
            graph.toByteArray().toList().chunked(3).forEach { draft.feed(it.toByteArray()); look() }
            draft.finish()
            assertEquals("Reading passage…" to emptyList<String>(), seen.first())
            assertEquals(listOf("Reading passage…", "Diagram", "Tree"), seen.map { it.first }.distinct())
            assertEquals(listOf(emptyList(), listOf("f(3)"), listOf("f(3)", "f(2)"), listOf("f(3)", "f(2)", "f(1)")), seen.map { it.second }.distinct())
            assertTrue(draft.sketch.strokes.isNotEmpty())
        }
    }

    @Test fun handwritingSaysSoWhateverWordsWereCaughtWithIt() {
        // Typed words caught with the writing are not part of the target, so this is the only marks target there is.
        val crop = TaggedCrop("n", "s", Bounds(0f, 0f, 200f, 80f), 100f, 340f, emptyList(), emptyList(), emptyMap(), ByteArray(0))
        InkDraft(SketchTarget.over(crop), "k", "01J00000000000000000000000", 1u, ::decodeSamples).use {
            assertEquals("Reading your writing…", sketchStripLine(it.sketch))
        }
    }

    @Test fun onceStoringBeganThereIsNoStopOrFieldAndALateRedirectIsSaid() = withNote { repo, target ->
        var tried = false
        var redrawn = false
        // Unconfined: runs inside the step that marks the sketch as storing, before its command is staged.
        val watch = launch(Dispatchers.Unconfined) {
            repo.sketch.first { it?.storing == true }
            repo.holdSketch(true)
            assertFalse(repo.sketch.value!!.held)
            repo.stopSketch()
            assertNotNull(repo.sketch.value)
            repo.redirectSketch("as a table")
            tried = true
        }
        val job = launch { repo.drawSketch(target, { it(graph.toByteArray()) }, again = { redrawn = true }) }
        repo.sketchPlayed(repo.sketch.filterNotNull().first { it.complete }.key)
        job.join(); watch.join()
        assertTrue(tried); assertFalse(redrawn)
        assertEquals("The sketch was already saved.", repo.state.value.error)
        assertNull(repo.sketch.value); assertFalse(repo.state.value.unsaved)
        assertEquals(2, repo.state.value.snapshot!!.companionItems.size)
    }

    @Test fun aDiagramHasOnePenAndCaptionsFreehandThreeAndNoneAndTheOverrideOnlyPens() {
        fun played(item: String, wanted: Int?): Pair<UInt, String?> = draft(item).use { d ->
            val pen = PenPlayback(wanted)
            pen.advance(d.sketch.strokes, 100_000f, d.sketch.frame)
            pen.advance(d.sketch.strokes, 0f, d.sketch.frame)
            pen.pens to pen.caption(d.sketch)
        }
        assertEquals(1u to "It asks twice.", played(graph, null))
        assertEquals(3u to null, played(freehand, null))
        assertEquals(3u to "It asks twice.", played(graph, 3))
        assertEquals(1u to null, played(freehand, 1))
    }

    /** Waiting is mid-item with no stroke yet; drawing is a whole diagram the pen has not finished playing. */
    private fun source(drawing: Boolean): suspend ((ByteArray) -> Unit) -> Unit = { feed ->
        if (drawing) feed(graph.toByteArray()) else { feed(graph.take(70).toByteArray()); awaitCancellation() }
    }
    private suspend fun NotesRepository.reached(drawing: Boolean): PlayingSketch {
        val now = sketch.filterNotNull().first { if (drawing) it.complete else it.header != null }
        assertEquals("Tree", sketchStripLine(now))
        assertEquals(drawing, now.strokes.isNotEmpty())
        assertEquals(drawing, now.room != null)
        return now
    }

    @Test fun stopWhileWaitingOrDrawingLeavesNothing() = withNote { repo, target ->
        for (drawing in listOf(false, true)) {
            val job = launch { repo.drawSketch(target, source(drawing)) }
            repo.reached(drawing)
            repo.cancelSketch(); job.join()
            repo.untouched()
        }
    }

    @Test fun theOpenFieldHoldsTheDrawingAndClosingItFinishesIt() = withNote { repo, target ->
        val more = CompletableDeferred<Unit>()
        val job = launch { repo.drawSketch(target, { feed -> feed(graph.take(70).toByteArray()); more.await(); feed(graph.drop(70).toByteArray()) }) }
        repo.sketch.first { it?.header != null }
        repo.holdSketch(true)
        more.complete(Unit)
        val whole = repo.sketch.filterNotNull().first { it.complete }
        assertTrue("events arriving do not close the field", whole.held)
        assertEquals("Held while you type a redirect", sketchStripLine(whole))
        val pen = PenPlayback(1)
        pen.advance(whole.strokes, 10_000f, whole.frame, held = true)
        assertTrue(pen.partials(whole.strokes).isEmpty()); assertEquals(0, pen.seen)
        repo.sketchPlayed(whole.key)
        delay(200)
        assertTrue("nothing is stored while the field is open", repo.state.value.snapshot!!.companionItems.isEmpty())
        repo.holdSketch(false)
        job.join()
        assertNull(repo.state.value.error); assertNull(repo.sketch.value)
        assertEquals(2, repo.state.value.snapshot!!.companionItems.size)
    }

    @Test fun redirectingWhileWaitingOrDrawingDropsTheSketchAndCarriesTheWords() = withNote { repo, target ->
        for (drawing in listOf(false, true)) {
            var asked: String? = null
            val job = launch {
                repo.drawSketch(target, source(drawing), again = { words ->
                    assertNull("every stroke of the first is gone", repo.sketch.value)
                    asked = PhoneCompanion.sketchInput("Sketch", passage, PhoneCompanion.Span(0, passage.length), words)
                })
            }
            repo.reached(drawing)
            repo.holdSketch(true)
            repo.redirectSketch("as a table")
            job.join()
            assertTrue(asked!!.endsWith("User request: as a table"))
            repo.untouched()
        }
    }

    @Test fun aRefusedItemSaysSoAndIsNotAnsweredWhileTheFieldIsOpen() = withNote { repo, target ->
        val more = CompletableDeferred<Unit>()
        var answered = false
        val job = launch { repo.drawSketch(target, { more.await() }, inWords = {
            assertEquals("Answering in words…", sketchStripLine(repo.sketch.value!!))
            answered = true
        }) }
        repo.sketch.first { it != null }
        repo.holdSketch(true); more.complete(Unit)
        repo.sketch.first { it?.refused == true }
        delay(100); assertFalse(answered)
        repo.holdSketch(false); job.join()
        assertTrue(answered); repo.untouched()
    }

    @Test fun aFailureBehindTheOpenFieldIsSaidOnCloseAndDroppedOnRedirect() = withNote { repo, target ->
        for (redirect in listOf(false, true)) {
            val cut = CompletableDeferred<Unit>()
            var asked: String? = null
            val job = launch {
                repo.drawSketch(target, { feed -> feed(graph.take(70).toByteArray()); cut.await(); throw java.io.IOException("The stream was cut.") },
                    again = { asked = it })
            }
            repo.sketch.first { it?.header != null }
            repo.holdSketch(true); cut.complete(Unit)
            delay(200)
            assertTrue("the field stays", repo.sketch.value!!.held); assertNull(repo.state.value.error)
            if (redirect) repo.redirectSketch("as a table") else repo.holdSketch(false)
            job.join()
            assertEquals(if (redirect) "as a table" else null, asked)
            assertEquals(if (redirect) null else "The stream was cut.", repo.state.value.error)
            repo.untouched()
            repo.dismissMessage()
        }
    }

    @Test fun nothingButAnExplicitSketchShowsAStripLineOrPen() = withNote { repo, target ->
        repo.askInPlace(repo.textDraft(), PhoneCompanion.Span(0, passage.length), "Why?") { assertNull(repo.sketch.value); "Because." }
        assertNull(repo.state.value.error); assertNull(repo.sketch.value)
        val job = launch { repo.drawSketch(target, { it(graph.toByteArray()) }) }
        repo.sketchPlayed(repo.sketch.filterNotNull().first { it.complete }.key)
        job.join()
        assertNull("the strip goes once stored", repo.sketch.value)
        repo.replaySketch(repo.state.value.snapshot!!.companionItems.single { it.body is dev.syncr.core.CompanionBody.Sketch }.id)
        assertNotNull("a replay has no strip", repo.sketch.value!!.replayOf)
        assertEquals("graph", repo.sketch.value!!.frame)
        repo.holdSketch(true)
        assertFalse(repo.sketch.value!!.held)
    }
}
