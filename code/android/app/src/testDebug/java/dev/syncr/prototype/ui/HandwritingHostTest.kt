package dev.syncr.prototype.ui

import dev.syncr.core.*
import dev.syncr.prototype.companion.PhoneCompanion
import dev.syncr.prototype.companion.SubscriptionProtocol
import dev.syncr.prototype.companion.SubscriptionTransport
import dev.syncr.prototype.notes.*
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.RequestBody.Companion.toRequestBody
import org.junit.Assert.*
import org.junit.Test
import java.nio.file.Files

/** The new frames and marks on handwriting through the repository and the real core (opt-in -PsyncrNativeHost=true). */
class HandwritingHostTest {
    private val pen = Brush(BrushFamily.PEN, BrushSize.MEDIUM, InkColour.INK)

    private fun withNote(block: suspend CoroutineScope.(NotesRepository) -> Unit) = runBlocking {
        val root = Files.createTempDirectory("syncr-marks-").toFile()
        val repo = NotesRepository(root.absolutePath)
        try {
            repo.create("Marks"); repo.saveText(repo.textDraft(), "A passage to draw.")
            withTimeout(30_000) { block(repo) }
        } finally {
            repo.leave(discard = true); repo.releaseLibrary(); root.deleteRecursively()
        }
    }

    private fun NotesRepository.note() = state.value.snapshot!!
    private fun NotesRepository.live() = note().strokes.count { !it.tombstone } to note().companionItems.count { !it.tombstone }
    private fun feeding(item: String): suspend ((ByteArray) -> Unit) -> Unit = { feed -> item.toByteArray().toList().chunked(7).forEach { feed(it.toByteArray()) } }

    private suspend fun CoroutineScope.draw(repo: NotesRepository, target: SketchTarget, item: String, before: suspend () -> Unit = {}) {
        val job = launch { repo.drawSketch(target, feeding(item), inWords = { fail("refused: $it") }) }
        val whole = repo.sketch.filterNotNull().first { it.complete }
        before()
        repo.sketchPlayed(whole.key)
        job.join()
    }

    /** Two made-up words of three upright strokes each, far apart on one line, stored as the owner's ink. */
    private suspend fun write(repo: NotesRepository): HandInk {
        val sheet = repo.note().sheets.first().id
        val ids = listOf(200f, 240f, 280f, 600f, 640f, 680f).map { x ->
            val channels = SampleChannels(List(8) { x }, List(8) { 600f + it * 10f }, List(8) { 0.6f }, List(8) { (it * 8).toUInt() }, null, null)
            val id = newId()
            assertTrue(repo.stageStroke(InkPreview(id, sheet, channels, pen))); repo.retry()
            id
        }
        val stored = repo.note().strokes.associateBy { it.id }
        val strokes = ids.map { id ->
            val view = stored.getValue(id)
            val channels = repo.state.value.samples.getValue(id)
            InkCopy(InkPreview(id, sheet, channels, pen), view.transform, StrokeBounds.of(channels, 4f)!!, view.head.operationId, view.authorId, own = true)
        }
        return HandInk(repo.note().noteId, sheet, Bounds(180f, 580f, 700f, 700f), strokes, 100f, 1400f, 0f to 0f)
    }

    private suspend fun crop(repo: NotesRepository, hand: HandInk) = taggedCrop(hand, repo.companionAuthor(), { _, _, _ -> byteArrayOf(1) })!!

    @Test fun theNewFramesPlayStoreReplayAndRemove() = withNote { repo ->
        for ((name, item) in listOf("table" to CannedSketch.TABLE, "sequence" to CannedSketch.SEQUENCE, "axes" to CannedSketch.AXES)) {
            val block = repo.note().textBlocks.single()
            draw(repo, SketchTarget(repo.note().noteId, block.sheetId, block.id, block.text, 0, block.text.length.toUInt(), 100f, 1400f, 340f), item)
            assertNull(name, repo.state.value.error)
            val record = repo.note().companionItems.single { !it.tombstone && it.body is CompanionBody.Sketch }
            assertFalse(name, sketchPinned(record.body))
            assertEquals(name, 0, repo.live().first) // parametric: zero raw strokes in s.strokes
            repo.replaySketch(record.id)
            assertTrue(name, repo.sketch.value!!.strokes.isNotEmpty())
            repo.sketchPlayed(repo.sketch.value!!.key)
            repo.removeSketch(repo.note().noteId, record.id)
            assertTrue(name, repo.note().companionItems.none { !it.tombstone && it.body is CompanionBody.Sketch })
        }
    }

    @Test fun marksAreTaggedByWordAndStoredPinnedToTheCanvas() = withNote { repo ->
        val hand = write(repo)
        val crop = crop(repo, hand)
        assertEquals(listOf(1u, 2u), crop.clusters.map { it.number })
        assertEquals(hand.strokes.take(3).map { it.preview.id }.toSet(), crop.clusters.first().strokes.toSet())
        val before = repo.note().strokes.associate { it.id to it.head.operationId }

        draw(repo, SketchTarget.over(crop), CannedSketch.MARKS) { assertEquals(6 to 0, repo.live()); assertNull(repo.sketch.value!!.room) }
        assertNull(repo.state.value.error)
        val items = repo.note().companionItems.filter { !it.tombstone }
        val record = items.single { it.body is CompanionBody.Sketch }
        assertTrue(sketchPinned(record.body))
        val anchor = (items.mapNotNull { it.body as? CompanionBody.Anchor }.single().target as AnchorTarget.Canvas)
        assertEquals(180.0, anchor.x, 0.01)
        assertEquals("owner strokes only in s.strokes", 6, repo.live().first)
        val synth = synthesizeSketch(record.body, 0f, 0f)
        assertTrue(synth.pinned)
        assertTrue(synth.strokes.isNotEmpty())
        // The owner's strokes are as they were, and no text makes room for pinned marks.
        assertTrue(before.all { (id, head) -> repo.note().strokes.single { it.id == id }.head.operationId == head })
        assertTrue(sketchRooms(repo.note(), emptyList()).isEmpty())
        repo.removeSketch(repo.note().noteId, record.id)
        assertEquals(6, repo.live().first)
        assertTrue(repo.note().companionItems.none { !it.tombstone && it.body is CompanionBody.Sketch })
    }

    /** The phone's route but for the sign-in: the request with its picture to a fake server, whose stream draws the marks. */
    @Test fun marksComeBackFromTheFakeServerThatGotThePicture() = withNote { repo ->
        val crop = crop(repo, write(repo))
        okhttp3.mockwebserver.MockWebServer().use { server ->
            server.start()
            val events = CannedSketch.MARKS.chunked(40).joinToString("") { piece ->
                "data: " + org.json.JSONObject().put("type", "response.output_text.delta").put("delta", piece) + "\n\n"
            } + "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n"
            server.enqueue(okhttp3.mockwebserver.MockResponse().setChunkedBody(events, 64))
            val body = SubscriptionProtocol.sketchBody("gpt-6-luna", inkMarksPrompt().bytes.decodeToString(), inkMarksSchema().bytes.decodeToString(),
                PhoneCompanion.marksInput("", "", null, crop.clusters.map { it.number.toInt() }, ""), crop.png)
            val request = okhttp3.Request.Builder().url(server.url("/responses")).post(body.toByteArray().toRequestBody()).build()
            val job = launch {
                repo.drawSketch(SketchTarget.over(crop), source = { feed ->
                    SubscriptionTransport().exchange(request) { SubscriptionTransport.stream(it, null) { piece -> feed(piece.toByteArray()) } }
                }, inWords = { fail("refused: $it") })
            }
            repo.sketchPlayed(repo.sketch.filterNotNull().first { it.complete }.key)
            job.join()
            val sent = server.takeRequest().body.readUtf8()
            assertTrue("data:image/png;base64,AQ==" in sent && "Tagged clusters: m1, m2" in sent)
        }
        assertNull(repo.state.value.error)
        assertTrue(sketchPinned(repo.note().companionItems.single { it.body is CompanionBody.Sketch }.body))
    }

    @Test fun aMarkedStrokeChangedWhileDrawingStoresNothing() = withNote { repo ->
        val hand = write(repo)
        val crop = crop(repo, hand)
        draw(repo, SketchTarget.over(crop), CannedSketch.MARKS) {
            assertTrue(repo.stageMarks(MarkEdit.Delete(setOf(hand.strokes.first().preview.id)))); repo.retry()
        }
        assertEquals("The handwriting changed while it was being marked. Nothing was saved.", repo.state.value.error)
        assertEquals(5 to 0, repo.live())
    }

    @Test fun aSketchesOwnStrokesAreNeverClustered() = withNote { repo ->
        val hand = write(repo)
        val none = HandInk(hand.noteId, hand.sheetId, hand.chosen,
            hand.strokes.map { InkCopy(it.preview, it.affine, it.box, it.head, it.author, own = false) }, 100f, 1400f, 0f to 0f)
        assertNull(taggedCrop(none, repo.companionAuthor(), { _, _, _ -> byteArrayOf(1) }))
    }

    @Test fun onlyWhatTheLoopTookIsTaggedAndPictured() = withNote { repo ->
        // The chosen box holds both words; the loop took only the first.
        val hand = write(repo)
        val taken = hand.strokes.take(3).map { it.preview.id }.toSet()
        var pictured = emptyList<String>()
        val crop = taggedCrop(hand.only(taken), repo.companionAuthor(), { h, _, _ -> pictured = h.pictured.map { it.preview.id }; byteArrayOf(1) })!!
        assertEquals(taken, crop.clusters.flatMap { it.strokes }.toSet())
        assertEquals(taken, pictured.toSet())
        assertEquals(taken, crop.heads.keys)
        assertEquals("labels still keep off the others", 3, crop.obstacles.size)
    }

    @Test fun aRefusedMarksItemNeverSavesAnEmptyQuestion() = withNote { repo ->
        val crop = crop(repo, write(repo))
        val draft = repo.textDraft()
        repo.drawSketch(SketchTarget.over(crop), feeding(CannedSketch.REFUSED), inWords = {
            answerRefusedMarks(repo, "Marks", draft, PhoneCompanion.Span(2, 9), "") { request -> assertTrue(PhoneCompanion.MARK_INSTRUCTION in request); "In words." }
        })
        val said = repo.note().companionItems.mapNotNull { it.body as? CompanionBody.ThreadMessage }.sortedBy { it.order }
        assertEquals(listOf(PhoneCompanion.MARK_INSTRUCTION, "In words."), said.map { it.text })
        repo.drawSketch(SketchTarget.over(crop), feeding(CannedSketch.REFUSED), inWords = {
            answerRefusedMarks(repo, "Marks", null, null, "") { error("handwriting alone asks nothing") }
        })
        assertEquals("Syncr could not mark that.", repo.state.value.error)
        assertEquals(6, repo.live().first)
    }

    @Test fun blocksOfWritingAreSplitByTheGapDownThePage() {
        val blocks = inkBlocks(listOf(Bounds(0f, 400f, 10f, 440f), Bounds(0f, 0f, 10f, 40f), Bounds(50f, 100f, 90f, 150f)))
        assertEquals(listOf(Bounds(0f, 0f, 90f, 150f), Bounds(0f, 400f, 10f, 440f)), blocks)
    }

    @Test fun theRequestCarriesThePictureTheClusterLineAndTheFrozenBytes() {
        val input = PhoneCompanion.marksInput("Algebra", "2x = 10\nnext", PhoneCompanion.Span(0, 7), listOf(1, 2, 3), PhoneCompanion.MARK_INSTRUCTION)
        assertTrue("Passage (data):\n2x = 10\n" in input)
        assertTrue("\nTagged clusters: m1, m2, m3\nUser request: Explain this: mark what matters, and what is wrong if anything is." in input)
        assertEquals("Tagged clusters: m1", PhoneCompanion.marksInput("", "", null, listOf(1), ""))
        val schema = inkSchema().bytes.decodeToString()
        val body = SubscriptionProtocol.sketchBody("gpt-6-luna", inkPrompt().bytes.decodeToString(), schema, input, byteArrayOf(1, 2, 3))
        assertTrue(schema in body)
        val content = org.json.JSONObject(body).getJSONArray("input").getJSONObject(1).getJSONArray("content")
        assertEquals("input_text", content.getJSONObject(0).getString("type"))
        assertEquals(input, content.getJSONObject(0).getString("text"))
        assertEquals("input_image", content.getJSONObject(1).getString("type"))
        assertEquals("data:image/png;base64,AQID", content.getJSONObject(1).getString("image_url"))
    }
}
