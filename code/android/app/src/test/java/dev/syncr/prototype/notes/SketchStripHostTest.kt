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

/** The strip, Stop, Change… and the hands against the real Rust core (opt-in -PsyncrNativeHost=true). */
class SketchStripHostTest {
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

    @Test fun theStripReadsUntilTheFirstSayThenSaysItIsDrawing() {
        InkDraft(target(), "k", "01J00000000000000000000000", 1u, ::decodeSamples).use { draft ->
            val seen = ArrayList<Pair<String, Boolean>>()
            fun look() {
                val now = sketchStripLine(draft.sketch) to draft.sketch.strokes.isNotEmpty()
                if (now != seen.lastOrNull()) seen += now
            }
            look()
            tree.toByteArray().toList().chunked(3).forEach { draft.feed(it.toByteArray()); look() }
            draft.finish()
            assertEquals(listOf("Reading passage…" to false, "Drawing…" to false, "Drawing…" to true), seen)
            assertEquals(listOf("Start at f(3).", "It asks twice."), draft.sketch.captions)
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
        val job = launch { repo.drawSketch(target, { it(tree.toByteArray()) }, again = { _, _ -> redrawn = true }) }
        repo.sketchPlayed(repo.sketch.filterNotNull().first { it.complete }.key)
        job.join(); watch.join()
        assertTrue(tried); assertFalse(redrawn)
        assertEquals("The sketch was already saved.", repo.state.value.error)
        assertNull(repo.sketch.value); assertFalse(repo.state.value.unsaved)
        assertEquals(2, repo.state.value.snapshot!!.companionItems.size)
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
        assertEquals(if (drawing) "Drawing…" else "Reading passage…", sketchStripLine(now))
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
        val job = launch { repo.drawSketch(target, { feed -> feed(begun.toByteArray()); more.await(); feed(tree.removePrefix(begun).toByteArray()) }) }
        repo.sketch.first { !it?.lines.isNullOrEmpty() }
        repo.holdSketch(true)
        more.complete(Unit)
        val whole = repo.sketch.filterNotNull().first { it.complete }
        assertTrue("events arriving do not close the field", whole.held)
        assertEquals("Held while you type a redirect", sketchStripLine(whole))
        val pen = PenPlayback(1)
        pen.advance(whole.strokes, 10_000f, held = true)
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
                repo.drawSketch(target, source(drawing), again = { words, _ ->
                    assertNull("every stroke of the first is gone", repo.sketch.value)
                    asked = PhoneCompanion.sketchInput("Sketch", passage, PhoneCompanion.Span(0, passage.length), words, target.request())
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

    @Test fun aRedirectSendsTheLinesDrawnSoFarOrElseTheOnesTheSketchWasAskedOver() = withNote { repo, target ->
        val older = "SAY Before.\nO 500 40 62 34\n"
        // A caption alone is no drawing yet.
        for ((fed, sent) in listOf("" to older, "SAY Start at f(3).\n" to older, begun to "SAY Start at f(3).\nT 500 40 28 f(3)\n")) {
            var earlier: String? = null
            val job = launch {
                repo.drawSketch(target, { feed -> feed(fed.toByteArray()); awaitCancellation() },
                    again = { _, lines -> earlier = lines }, earlier = older)
            }
            repo.sketch.first { it != null && it.lines.isEmpty() == fed.isEmpty() }
            repo.redirectSketch("bigger")
            job.join()
            assertEquals(sent, earlier)
            val message = PhoneCompanion.sketchInput("Sketch", passage, PhoneCompanion.Span(0, passage.length), "bigger", target.request(), earlier!!)
            assertTrue("Earlier drawing in this note (data):\n${sent.trim()}" in message)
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
                repo.drawSketch(target, { feed -> feed(begun.toByteArray()); cut.await(); throw java.io.IOException("The stream was cut.") },
                    again = { words, _ -> asked = words })
            }
            repo.sketch.first { !it?.lines.isNullOrEmpty() }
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
        val job = launch { repo.drawSketch(target, { it(tree.toByteArray()) }) }
        repo.sketchPlayed(repo.sketch.filterNotNull().first { it.complete }.key)
        job.join()
        assertNull("the strip goes once stored", repo.sketch.value)
        repo.replaySketch(repo.state.value.snapshot!!.companionItems.single { it.body is dev.syncr.core.CompanionBody.Sketch }.id)
        assertNotNull("a replay has no strip", repo.sketch.value!!.replayOf)
        assertEquals(listOf("Start at f(3).", "It asks twice."), repo.sketch.value!!.captions)
        repo.holdSketch(true)
        assertFalse(repo.sketch.value!!.held)
    }
}
