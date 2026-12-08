package dev.syncr.prototype.notes

import dev.syncr.core.CompanionBody
import dev.syncr.core.MarginState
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
    private val item = """{"frame":"graph",
        "skeleton":{"shape":"tree","nodes":["f(3)","f(2)","f(1)"],"edges":[[0,1],[0,2]]},
        "steps":[{"show":["n0"],"caption":"Start at f(3)."},{"show":["e0","n1","e1","n2"],"caption":"It asks twice."}],
        "callouts":[]}""".toByteArray()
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

    private suspend fun CoroutineScope.draw(repo: NotesRepository, target: SketchTarget, before: suspend () -> Unit = {}) {
        val job = launch { repo.drawSketch(target, feeding(item)) }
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
        assertTrue(note.strokes.isNotEmpty() && note.strokes.all { it.authorId != repo.state.value.authorId })
        assertEquals(2, note.companionItems.size) // its anchor and its record
        assertTrue(note.companionItems.any { it.body is CompanionBody.Sketch })
    }

    @Test fun itsStrokesAreOrdinaryInkAndRemoveIsOneUndoableStep() = withNote { repo, target ->
        draw(repo, target)
        val (strokes, items) = repo.live()
        val first = repo.state.value.snapshot!!.strokes.first().id
        // Move one and erase one as any ink, and take both back.
        assertTrue(repo.stageMarks(MarkEdit.Transform(setOf(first), translation(30.0, 0.0)))); repo.retry()
        assertTrue(repo.stageErase(setOf(first))); repo.retry()
        assertNull(repo.state.value.error); assertEquals(strokes - 1 to items, repo.live())
        val record = repo.state.value.snapshot!!.companionItems.single { it.body is CompanionBody.Sketch }

        // The record still names the erased stroke: replay and remove pass over it.
        repo.replaySketch(record.id)
        assertEquals(strokes - 1, repo.sketch.value!!.strokes.size)
        repo.sketchPlayed(repo.sketch.value!!.key)
        assertNull(repo.sketch.value)

        repo.removeSketch(target.noteId, record.id)
        assertNull(repo.state.value.error); assertEquals(0 to items - 1, repo.live())
        repo.history(redo = false)
        assertNull(repo.state.value.error); assertEquals(strokes - 1 to items, repo.live())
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
        val room = scene.sketchRooms().single()
        assertEquals(live!!.id, room.id)
        assertTrue("the whole drawing is inside", scene.lowestInk() <= under + room.height)
        // The paragraph after it moves down by the room, and the strokes stay where they were drawn.
        assertEquals(before.lines.last().top + room.height, kept.lines.last().top, 0.01f)
        assertEquals(repo.state.value.snapshot!!.strokes.size, kept.shifts.size)
        assertTrue(kept.shifts.values.all { it == 0f to 0f })
        assertEquals(under + room.height, kept.sketchUnder[0], 0.01f)

        // A paragraph typed above: every stroke is drawn that much lower, and hit there; nothing stored changes.
        val first = repo.state.value.snapshot!!.strokes.first()
        val (x, y) = repo.state.value.samples.getValue(first.id).let { it.x.first() to it.y.first() }
        repo.saveText(repo.textDraft(), "Above.\n$passage\nAfter.")
        val moved = layout()
        val down = moved.sketchUnder[1] - kept.sketchUnder[0]
        assertTrue(down > 0f)
        assertTrue(moved.shifts.values.all { kotlin.math.abs(it.second - down) < 0.01f && it.first == 0f })
        assertEquals(first.head, repo.state.value.snapshot!!.strokes.first().head)
        scene.shifts = moved.shifts
        assertTrue(first.id in scene.strokesSwept(x to y + down, x to y + down, emptySet()))
        assertFalse(first.id in scene.strokesSwept(x to y, x to y, emptySet()))

        // Scaling it as drawn leaves it where the gesture put it, though it is stored higher up.
        val about = y + down
        val doubled = dev.syncr.core.Affine(1.0, 0.0, 0.0, 2.0, 0.0, -about.toDouble())
        assertTrue(repo.stageMarks(MarkEdit.Transform(setOf(first.id), doubled, shifts = scene.shifts))); repo.retry()
        scene.load(repo.state.value)
        assertEquals(about, transformedPoint(x, y, scene.canvasTransformOf(first.id, first.sheetId)).second, 0.01f)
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
        repo.drawSketch(target, feeding("""{"frame":"graph","skeleton":{"shape":"chain","nodes":[],"edges":[]},"steps":[],"callouts":[]}""".toByteArray()),
            inWords = { asked = it; assertTrue("the pen waits", repo.sketch.value!!.strokes.isEmpty()) })
        assertNotNull(asked); assertNull(repo.sketch.value); assertEquals(0 to 0, repo.live())

        // Refused after strokes were staged: a stream cut short resets to an empty waiting sketch under the same key.
        asked = null
        var sawStrokes = false
        repo.drawSketch(target, { feed ->
            feed(item.copyOf(item.size - 20))
            sawStrokes = repo.sketch.value?.strokes?.isNotEmpty() == true
        }, inWords = {
            asked = it
            assertTrue("strokes had been staged before refusal", sawStrokes)
            assertTrue("refusal clears staged strokes before words arrive", repo.sketch.value!!.strokes.isEmpty())
        })
        assertNotNull(asked); assertEquals(0 to 0, repo.live())

        val started = CompletableDeferred<Unit>()
        val job = launch {
            repo.drawSketch(target, { feed -> feed(item); started.complete(Unit); awaitCancellation() })
        }
        started.await()
        assertTrue(repo.sketch.value!!.strokes.isNotEmpty())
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
}
