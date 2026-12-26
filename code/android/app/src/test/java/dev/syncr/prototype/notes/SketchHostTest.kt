package dev.syncr.prototype.notes

import dev.syncr.core.AnchorTarget
import dev.syncr.core.Base
import dev.syncr.core.ClearSpotInput
import dev.syncr.core.Command
import dev.syncr.core.CommandBody
import dev.syncr.core.CompanionBody
import dev.syncr.core.CompanionMutation
import dev.syncr.core.InkColour
import dev.syncr.core.MarginState
import dev.syncr.core.MarkMutation
import dev.syncr.core.SketchRect
import dev.syncr.core.StandTo
import dev.syncr.core.companionAnswers
import dev.syncr.core.freeSketch
import dev.syncr.core.newId
import dev.syncr.core.openLibrary
import dev.syncr.core.sketchStandsFree
import dev.syncr.core.standCommand
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.*
import org.junit.Test
import java.nio.file.Files

/** A sketch through the repository against the real Rust core (opt-in -PsyncrNativeHost=true). */
class SketchHostTest {
    private val item = """
        SAY Start at f(3).
        T 500 40 28 f(3)
        O 500 40 62 34
        SAY It asks twice.
        L 468 72 330 160
        L 532 72 670 160
        T 320 200 28 f(2)
        T 680 200 28 f(1)
    """.trimIndent().toByteArray()
    private val passage = "The call tree of f(3)."

    private fun withNote(block: suspend CoroutineScope.(NotesRepository, SketchTarget) -> Unit) = runBlocking {
        val root = Files.createTempDirectory("syncr-sketch-").toFile()
        val repo = NotesRepository(root.absolutePath)
        try {
            repo.create("Sketch"); assertNull(repo.state.value.error)
            repo.saveText(repo.textDraft(), passage)
            val note = repo.state.value.snapshot!!
            val text = note.textBlocks.single()
            withTimeout(20_000) { block(repo, SketchTarget(note.noteId, text.sheetId, text.id, passage, 0, passage.length.toUInt(), 100f, 1400f, 340f)) }
        } finally {
            repo.leave(discard = true); repo.releaseLibrary(); root.deleteRecursively()
        }
    }

    private fun NotesRepository.live() = state.value.snapshot!!.let { n -> n.strokes.count { !it.tombstone } to n.companionItems.count { !it.tombstone } }
    private fun feeding(bytes: ByteArray): suspend ((ByteArray) -> Unit) -> Unit = { feed -> bytes.toList().chunked(7).forEach { feed(it.toByteArray()) } }

    private suspend fun CoroutineScope.draw(repo: NotesRepository, target: SketchTarget, bytes: ByteArray = item, before: suspend () -> Unit = {}) {
        val job = launch { repo.drawSketch(target, feeding(bytes)) }
        val whole = repo.sketch.filterNotNull().first { it.complete }
        before()
        repo.sketchPlayed(whole.key)
        job.join()
    }

    @Test fun nothingIsStoredUntilPlayedThenOneCompanionCommandHoldsItAll() = withNote { repo, target ->
        val sequence = repo.state.value.snapshot!!.localSequence
        draw(repo, target) {
            assertEquals(0 to 0, repo.live())
            assertTrue(repo.sketch.value!!.strokes.isNotEmpty())
            assertEquals(listOf("Start at f(3).", "It asks twice."), repo.sketch.value!!.captions)
        }
        assertNull(repo.state.value.error); assertNull(repo.sketch.value)
        val note = repo.state.value.snapshot!!
        assertEquals(sequence + 1u, note.localSequence)
        assertTrue("parametric sketches add zero raw strokes to s.strokes", note.strokes.isEmpty())
        assertEquals(2, note.companionItems.size) // its anchor and its parametric record
        val sketch = note.companionItems.mapNotNull { it.body as? CompanionBody.Sketch }.single()
        assertTrue(sketch.lines.isNotEmpty())
        assertEquals(listOf("Start at f(3).", "It asks twice."), dev.syncr.core.synthesizeSketch(sketch, 0f, 0f).captions)
    }

    @Test fun wordsAskedUnderAnOlderSketchSendItsLines() = withNote { repo, target ->
        assertEquals("", repo.earlierLines(target))
        draw(repo, target)
        val lines = repo.state.value.snapshot!!.companionItems.mapNotNull { it.body as? CompanionBody.Sketch }.single().lines
        val earlier = repo.earlierLines(target)
        // The model is not told which pen drew it.
        assertEquals(lines.removePrefix("PEN FINE\n"), earlier)
        fun message(words: String) = dev.syncr.prototype.companion.PhoneCompanion.sketchInput("Sketch", passage,
            dev.syncr.prototype.companion.PhoneCompanion.Span(0, passage.length), words, target.request(), earlier)
        assertTrue("Earlier drawing in this note (data):\n${earlier.trim()}" in message("bigger letters"))
        assertFalse("nothing asked, nothing earlier", "Earlier drawing" in message(""))
        // Marks on handwriting are never a change of a drawing.
        val crop = TaggedCrop(target.noteId, target.sheetId, Bounds(0f, 0f, 200f, 80f), 100f, 1400f, emptyList(), emptyList(), emptyMap(), ByteArray(0))
        assertEquals("", repo.earlierLines(SketchTarget.over(crop)))
    }

    @Test fun oneAskGivesWordsAndADrawingOnOneAnchorThatXRemovesAndUndoBringsBack() = withNote { repo, target ->
        val span = dev.syncr.prototype.companion.PhoneCompanion.Span(0, passage.length)
        val said = "It calls itself twice."
        val job = launch {
            repo.askInPlace(repo.textDraft(), span, "Why?", draw = { NotesRepository.Drawing(target, feeding(item)) { "unused" } }) { onText ->
                val whole = "{\"type\":\"sketch\",\"about\":\"Drawing the call tree\"}\n$said"
                onText(whole.take(10)); assertEquals("a first line still arriving shows nothing", "", repo.asking.value!!.answer)
                onText(whole)
                assertEquals(said, repo.asking.value!!.answer)
                whole
            }
        }
        val playing = repo.sketch.filterNotNull().first { it.complete && !it.waits }
        assertEquals("Drawing the call tree", playing.brief)
        assertEquals("the pen waited for the last word", true, repo.asking.value!!.done)
        assertEquals(0 to 0, repo.live())
        repo.sketchPlayed(playing.key); job.join()
        assertNull(repo.state.value.error)
        fun alive() = repo.state.value.snapshot!!.companionItems.filter { !it.tombstone }
        val note = alive().single { it.body is CompanionBody.MarginNote }
        val anchor = (note.body as CompanionBody.MarginNote).anchorId
        assertEquals(anchor, (alive().single { it.body is CompanionBody.Sketch }.body as CompanionBody.Sketch).anchorId)
        assertEquals(1, alive().count { it.body is CompanionBody.Anchor })
        val held = heldAnswer(repo.state.value.snapshot!!, note.id)!!
        assertEquals(said, held.words)
        assertEquals(alive().single { it.body is CompanionBody.Sketch }.id, held.drawing)

        repo.removeAnswer(target.noteId, note.id)
        assertNull(repo.state.value.error)
        assertTrue(alive().none { it.body is CompanionBody.Sketch })
        assertEquals(MarginState.DISMISSED, (alive().single { it.body is CompanionBody.MarginNote }.body as CompanionBody.MarginNote).state)
        repo.history(redo = false)
        assertNull(repo.state.value.error)
        assertEquals(1, alive().count { it.body is CompanionBody.Sketch })
        assertEquals(MarginState.OPEN, (alive().single { it.body is CompanionBody.MarginNote }.body as CompanionBody.MarginNote).state)
    }

    @Test fun parametricSketchReplaysRemovesAndExplodesIntoEditableInk() = withNote { repo, target ->
        draw(repo, target)
        assertEquals(0 to 2, repo.live())
        val record = repo.state.value.snapshot!!.companionItems.single { it.body is CompanionBody.Sketch }

        // Replay synthesizes in-memory with zero stored raw strokes.
        repo.replaySketch(record.id)
        val replayCount = repo.sketch.value!!.strokes.size
        assertTrue(replayCount > 0)
        repo.sketchPlayed(repo.sketch.value!!.key)
        assertNull(repo.sketch.value)

        // Remove is a single-mutation undoable step.
        repo.removeAnswer(target.noteId, record.id)
        assertNull(repo.state.value.error); assertEquals(0 to 1, repo.live())
        repo.history(redo = false)
        assertNull(repo.state.value.error); assertEquals(0 to 2, repo.live())

    }

    @Test fun erasingMovingRecolouringAndResizingAreEditsOfTheOneRecord() = withNote { repo, target ->
        draw(repo, target)
        val at: Pt = 100f to 340f
        val scene = CanvasScene()
        fun show() {
            scene.load(repo.state.value)
            scene.sketchPlaces = repo.state.value.snapshot!!.companionItems
                .mapNotNull { (it.body as? CompanionBody.Sketch)?.anchorId }.associateWith { at }
        }
        fun note() = repo.state.value.snapshot!!
        fun record() = note().companionItems.single { it.body is CompanionBody.Sketch }
        show()
        val drawn = record()
        val strokes = scene.sketches.single().strokes
        val count = strokes.size
        var sequence = note().localSequence
        /** One command since the last look, still one record and no stroke rows. */
        fun oneRecordEdit(rows: Int = 0) {
            assertNull(repo.state.value.error)
            assertEquals(++sequence, note().localSequence)
            assertEquals(drawn.id, record().id)
            assertFalse(record().tombstone)
            assertEquals(rows, note().strokes.size)
            show()
        }
        suspend fun undone() {
            repo.history(redo = false)
            assertNull(repo.state.value.error)
            assertEquals(drawn.body, record().body)
            show()
            assertEquals(count, scene.sketchStrokeIds.size)
            assertTrue(scene.sketchStrokeIds.none(scene::isHidden))
            sequence = note().localSequence
        }
        val everything = listOf(-5000f to -5000f, 9000f to -5000f, 9000f to 9000f, -5000f to 9000f)
        assertEquals(scene.sketchStrokeIds, scene.strokesInLasso(everything))

        // The eraser finds a stroke where it is drawn and takes it out of the record.
        val first = strokes.first()
        val on = first.channels.x[0] + at.first to first.channels.y[0] + at.second
        assertTrue(first.id in scene.strokesSwept(on, on, emptySet()))
        assertTrue(repo.stageMarks(MarkEdit.Delete(setOf(first.id), sketches = scene.sketchesTouched(setOf(first.id)))))
        scene.handOffErase(setOf(first.id))
        show()
        assertEquals("drawn without it while the write is saving", count - 1, scene.sketchStrokeIds.size)
        repo.retry()
        oneRecordEdit()
        assertEquals(count - 1, scene.sketchStrokeIds.size)
        undone()

        // Erasing all of it removes the record, and undo brings it back.
        val all = scene.sketchStrokeIds.toSet()
        assertTrue(repo.stageMarks(MarkEdit.Delete(all, sketches = scene.sketchesTouched(all)))); repo.retry()
        assertNull(repo.state.value.error); assertEquals(0 to 1, repo.live())
        undone()

        // Lasso one stroke and drag it: the selection goes on holding it, and nothing is applied twice.
        val part = strokes[1]
        val selection = CanvasSelection(scene, density = 1f, slop = 0f, onMarks = { repo.stageMarks(it) }, onCount = {})
        fun lassoPart() {
            val points = part.channels.x.indices.map { part.channels.x[it] + at.first to part.channels.y[it] + at.second }
            selection.selectLasso(Bounds.of(points)!!.inflate(1f).corners(), keepShape = true) // a freeform selection only moves: no handle to catch by mistake
            assertTrue(part.id in selection.ids)
        }
        fun now() = scene.ink(part.id)!!
        fun drag(dx: Float, dy: Float) {
            val (x, y) = selection.box(SheetMapping(1f, 0f, 0f))!!.let { (it.left + it.right) / 2 to (it.top + it.bottom) / 2 }
            assertTrue(selection.beginGesture(x, y, SheetMapping(1f, 0f, 0f)))
            selection.updateGesture(x + dx, y + dy)
            selection.commitGesture()
        }
        lassoPart()
        drag(40f, 0f)
        show()
        assertEquals("drawn moved while the write is saving", part.channels.x[0] + 40f, now().channels.x[0], 0.5f)
        repo.retry()
        oneRecordEdit()
        selection.dropIfStale()
        assertTrue(part.id in selection.ids)
        assertEquals(translation(at.first.toDouble(), at.second.toDouble()), scene.transformOf(part.id))
        assertEquals(part.channels.x[0] + 40f, now().channels.x[0], 0.5f)

        // Recolour, and resize (which steps the nib): one record edit each.
        selection.style(StyleChange.Ink(Ink.Named(InkColour.RED))); repo.retry()
        oneRecordEdit()
        assertEquals(InkColour.RED, now().brush.colour)
        val selected = setOf(part.id)
        assertTrue(repo.stageMarks(MarkEdit.Transform(selected, scaleAbout(2.0, 0.0, 0.0), sketches = scene.sketchesTouched(selected)))); repo.retry()
        oneRecordEdit()
        assertTrue(brushWidth(now().brush) > brushWidth(part.brush))
        selection.clear()
        repo.history(redo = false); repo.history(redo = false); repo.history(redo = false)
        undone()

        // A duplicate is ordinary ink and leaves the sketch alone; a selection of both is one command.
        lassoPart()
        val before = selection.ids
        selection.duplicate(ReadyIds::next); repo.retry()
        assertNull(repo.state.value.error); assertEquals(drawn.body, record().body)
        assertEquals(before.size, note().strokes.size)
        show(); selection.dropIfStale()
        val copy = selection.ids.first()
        val mixed = setOf(copy, part.id)
        val rowHead = note().strokes.single { it.id == copy }.head
        sequence = note().localSequence
        assertTrue(repo.stageMarks(MarkEdit.Transform(mixed, translation(0.0, 30.0), sketches = scene.sketchesTouched(mixed)))); repo.retry()
        oneRecordEdit(rows = before.size)
        assertNotEquals(rowHead, note().strokes.single { it.id == copy }.head)
        assertEquals(part.channels.y[0] + 30f, now().channels.y[0], 0.5f)
        undone()
    }

    @Test fun aSketchOfMoreThan1024StrokesIsMovedAndErasedWhole() = withNote { repo, target ->
        val heavy = List(20) { "T 500 ${40 + it * 60} 28 ${"#".repeat(18)}" }.joinToString("\n").toByteArray()
        draw(repo, target, heavy)
        val scene = CanvasScene()
        scene.load(repo.state.value)
        scene.sketchPlaces = repo.state.value.snapshot!!.companionItems
            .mapNotNull { (it.body as? CompanionBody.Sketch)?.anchorId }.associateWith { 100f to 340f }
        val all = scene.sketchStrokeIds.toSet()
        assertTrue("over the gesture limit", all.size > 1024)
        assertTrue(repo.stageMarks(MarkEdit.Transform(all, translation(0.0, 10.0), sketches = scene.sketchesTouched(all)))); repo.retry()
        assertNull(repo.state.value.error)
        assertTrue(repo.stageMarks(MarkEdit.Delete(all, sketches = scene.sketchesTouched(all)))); repo.retry()
        assertNull(repo.state.value.error); assertEquals(0 to 1, repo.live())
    }

    /** One fixed line height per paragraph is enough to see the room and the shift. */
    private object Lines : Shaper {
        override fun shape(text: String, runs: List<Run>, width: Float) = listOf(ShapedLine(0, text.length, emptyList()))
    }

    @Test fun theSketchFollowsItsTextAndKeepsItsHeightFree() = withNote { repo, target ->
        val builder = NoteTextSceneBuilder(Lines)
        val scene = CanvasScene()
        fun layout(): NoteTextScene { scene.load(repo.state.value); return builder.build(repo.state.value.snapshot!!, sketches = scene.sketchRooms()) }
        repo.saveText(repo.textDraft(), "$passage\nAfter.")
        val before = layout()
        val under = before.sketchUnder[0]
        var live: SketchRoom? = null
        draw(repo, target.copy(anchorY = under)) { live = repo.sketch.value!!.room }

        val kept = layout()
        val record = repo.state.value.snapshot!!.companionItems.single { it.body is CompanionBody.Sketch }
        val room = scene.sketchRooms().single()
        assertEquals(live!!.id, room.id)
        scene.sketchPlaces = kept.sketchPlaces
        assertEquals(under, kept.sketchPlaces.getValue(room.id).second, 0.01f)
        assertTrue("the whole drawing is inside", scene.lowestInk() <= under + room.alone(null))
        // The paragraph after it moves down by the room.
        assertEquals(before.lines.last().top + room.alone(null), kept.lines.last().top, 0.01f)
        assertEquals(under + room.alone(null), kept.sketchUnder[0], 0.01f)

        // A part dragged below the drawing: the record keeps the room for it.
        val part = setOf(scene.sketches.single().strokes.first().id)
        assertTrue(repo.stageMarks(MarkEdit.Transform(part, translation(0.0, 500.0), sketches = scene.sketchesTouched(part)))); repo.retry()
        assertNull(repo.state.value.error)
        val edited = layout()
        val taller = scene.sketchRooms().single()
        assertTrue(taller.alone(null) > room.alone(null))
        scene.sketchPlaces = edited.sketchPlaces
        assertTrue("the moved part is inside", scene.lowestInk() <= under + taller.alone(null))
        assertEquals(before.lines.last().top + taller.alone(null), edited.lines.last().top, 0.01f)

        // A paragraph typed above: the edited sketch moves down with its anchor; nothing stored changes.
        val beforeHead = repo.state.value.snapshot!!.companionItems.single { it.id == record.id }.head
        val beforeLowest = scene.lowestInk()
        repo.saveText(repo.textDraft(), "Above.\n$passage\nAfter.")
        val moved = layout()
        val down = moved.sketchUnder[1] - edited.sketchUnder[0]
        assertTrue(down > 0f)
        assertEquals(under + down, moved.sketchPlaces.getValue(room.id).second, 0.01f)
        assertEquals(beforeHead, repo.state.value.snapshot!!.companionItems.single { it.id == record.id }.head)
        scene.sketchPlaces = moved.sketchPlaces
        assertEquals(beforeLowest + down, scene.lowestInk(), 0.01f)
    }

    @Test fun wordsTypedWhileItDrawsDoNotLoseItsPassage() = withNote { repo, target ->
        draw(repo, target) { repo.saveText(repo.textDraft(), "Above: é.\n$passage") }
        assertNull(repo.state.value.error)
        val anchor = repo.state.value.snapshot!!.companionItems.mapNotNull { it.body as? CompanionBody.Anchor }.single().target
        assertEquals("Above: é.\n".toByteArray().size.toUInt(), (anchor as dev.syncr.core.AnchorTarget.Text).start)
    }

    @Test fun aChangedPassageARefusalACancelAndABrokenStreamLeaveNothing() = withNote { repo, target ->
        draw(repo, target) { repo.saveText(repo.textDraft(), "Something else.") }
        assertEquals(0 to 0, repo.live()); assertNotNull(repo.state.value.error)

        var asked: String? = null
        repo.drawSketch(target, feeding("NONE".toByteArray()),
            inWords = { asked = it; assertTrue("the pen waits", repo.sketch.value!!.strokes.isEmpty()) })
        assertNotNull(asked); assertNull(repo.sketch.value); assertEquals(0 to 0, repo.live())

        // An answer that ends before it has drawn anything is refused at finish, leaving nothing staged or saved.
        asked = null
        repo.drawSketch(target, { feed -> feed("SAY Start at f(3).\n".toByteArray()) }, inWords = {
            asked = it
            assertTrue("refusal leaves no staged strokes", repo.sketch.value!!.strokes.isEmpty())
        })
        assertNotNull(asked); assertEquals(0 to 0, repo.live())

        val started = CompletableDeferred<Unit>()
        val job = launch {
            repo.drawSketch(target, { feed -> feed(item); started.complete(Unit); awaitCancellation() })
        }
        started.await()
        assertNotNull(repo.sketch.value)
        repo.cancelSketch(); job.join()
        assertNull(repo.sketch.value); assertEquals(0 to 0, repo.live()); assertFalse(repo.state.value.unsaved)

        repo.drawSketch(target, { feed -> feed(item.copyOf(60)); error("Connection failed") })
        assertEquals("Connection failed", repo.state.value.error); assertNull(repo.sketch.value); assertEquals(0 to 0, repo.live())
    }

    @Test fun readModeDoesNotHangOrSaveASketch() = withNote { repo, target ->
        draw(repo, target) { repo.readOnly = true }
        assertNull(repo.sketch.value)
        assertEquals(0 to 0, repo.live())
        assertTrue(repo.state.value.error?.contains("read mode") == true)
    }

    @Test fun aDrawingThatStandsFreeIsInThePagesInkAtItsPlaceWithOnlyX() = runBlocking {
        val root = Files.createTempDirectory("syncr-free-").toFile()
        var repo = NotesRepository(root.absolutePath)
        try {
            repo.create("Free"); repo.saveText(repo.textDraft(), passage)
            val sheet = repo.state.value.snapshot!!.sheets.single()
            val noteId = repo.state.value.snapshot!!.noteId
            repo.leave(discard = false); repo.releaseLibrary()
            // As the Mac stores what a session draws where no text is.
            val anchor = newId()
            val free = freeSketch(anchor, "R 400 40 200 100\nT 500 90 40 kite", 1u, 600f, 196f,
                ClearSpotInput(0f, 0f, SketchRect(300f, 900f, 1f, 1f), emptyList(), 24f, 100f, 1500f, null))
            val library = openLibrary(root.absolutePath)
            val handle = library.openNote(noteId)
            val at = free.bounds
            handle.submitAgent(Command(newId(), listOf(sheet.creationOperationId), CommandBody.Marks(listOf(
                CompanionBody.Anchor(AnchorTarget.Canvas(sheet.id, at.x.toDouble(), at.y.toDouble(), at.width.toDouble(), at.height.toDouble()), null) to anchor,
                free.record to newId(),
            ).map { (body, id) -> MarkMutation.SetCompanionItem(CompanionMutation(id, Base.Absent, false, body)) })))
            // A fold stored for it, as the Mac's button could before.
            handle.submitAgent(standCommand(handle.snapshot().companionItems, anchor, StandTo.Folded))
            handle.closeNote(); handle.close(); library.close()

            repo = NotesRepository(root.absolutePath)
            repo.loadLibrary(); repo.open(noteId)
            fun note() = repo.state.value.snapshot!!
            fun scene() = CanvasScene().also { it.load(repo.state.value); it.sketchPlaces = mapOf(anchor to (50f to 50f)) }
            val drawn = scene().sketches.single()
            assertTrue(drawn.pinned && sketchStandsFree(note().companionItems.single { it.id == drawn.id }.body))
            assertTrue("the page's own ink", drawn.strokes.isNotEmpty() && drawn.strokes.all { it.brush.customInk == null })
            // At its place: it follows no words and keeps no room under them.
            assertEquals(0f to 0f, scene().sketchPlaceOf(drawn))
            assertTrue(sketchRooms(note(), listOf(drawn)).isEmpty())
            assertEquals(at.x, drawn.bounds.left, 1f); assertEquals(at.y, drawn.bounds.top, 1f)
            // The stored fold is not obeyed: what folds is read from the answers, and none holds a pinned drawing.
            assertTrue(note().companionItems.any { it.body is CompanionBody.Stand })
            assertTrue(companionAnswers(note().companionItems).isEmpty())
            assertEquals("free and marks alike", listOf(CardAction.DISMISS), drawingActions(drawn.pinned))
            assertEquals("under words", listOf(CardAction.REPLY, CardAction.FOLD, CardAction.DISMISS), drawingActions(pinned = false))
            repo.removeAnswer(noteId, drawn.id)
            assertNull(repo.state.value.error); assertTrue(scene().sketches.isEmpty())
        } finally {
            repo.leave(discard = true); repo.releaseLibrary(); root.deleteRecursively()
        }
    }

    @Test fun askingWhileADrawingIsComingIsRefusedAndTheDrawingStillArrives() = withNote { repo, target ->
        val job = launch { repo.drawSketch(target, feeding(item)) }
        val whole = repo.sketch.filterNotNull().first { it.complete }
        var sent = 0
        assertFalse(repo.drawSketch(target, source = { sent++ }))
        assertEquals(STILL_WRITING, repo.state.value.error)
        repo.askInPlace(repo.textDraft(), dev.syncr.prototype.companion.PhoneCompanion.Span(0, passage.length), "Explain") { sent++; "no" }
        assertEquals(0, sent)
        repo.sketchPlayed(whole.key); job.join()
        assertEquals(0 to 2, repo.live())
    }

    @Test fun aSignInOfferGoesWithItsMessage() = withNote { repo, _ ->
        fun offered() = repo.state.value.signIn != null
        repo.message("Sign in.", signIn = true); assertTrue(offered())
        repo.message("Sign in.", signIn = true); assertTrue("asked twice, still offered", offered())
        repo.message("Something else."); assertFalse(offered())
        repo.message("Sign in.", signIn = true); repo.dismissMessage(); assertFalse(offered())
        // Writing clears the line without naming the offer.
        repo.message("Sign in.", signIn = true); repo.saveText(repo.textDraft(), "$passage More.")
        assertNull(repo.state.value.error); assertFalse(offered())
    }

    @Test fun companionOffBlocksAskAndSketch() = withNote { repo, target ->
        assertTrue(repo.companionEnabled())
        repo.setCompanionMode(dev.syncr.core.CompanionMode.OFF)
        assertFalse(repo.companionEnabled())

        var asked = 0
        val draft = repo.textDraft()
        repo.askInPlace(draft, dev.syncr.prototype.companion.PhoneCompanion.Span(0, passage.length), "Explain") {
            asked++; "should not run"
        }
        assertEquals(0, asked)
        assertEquals("Companion is off for this note.", repo.state.value.error)

        var sketched = 0
        var fallback = 0
        repo.drawSketch(target, source = { sketched++ }, inWords = { fallback++ })
        assertEquals(0, sketched)
        assertEquals(0, fallback)
        assertNull(repo.sketch.value)
        assertEquals(0 to 0, repo.live())
        assertEquals("Companion is off for this note.", repo.state.value.error)

        repo.setCompanionMode(dev.syncr.core.CompanionMode.WHEN_ASKED)
        assertTrue(repo.companionEnabled())
    }
}
