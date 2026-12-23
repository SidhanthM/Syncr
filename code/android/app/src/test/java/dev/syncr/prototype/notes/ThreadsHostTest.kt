package dev.syncr.prototype.notes

import dev.syncr.core.*
import dev.syncr.prototype.companion.PhoneCompanion
import dev.syncr.prototype.ui.saveAskFound
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import java.nio.file.Files

/** Threads on the page: their glyph controls, folding, the margin, and what pin and reply store (opt-in -PsyncrNativeHost=true). */
class ThreadsHostTest {
    private val fixtures = TextSceneTest()
    private val text = "question\nlater"

    private fun asked(state: MarginState = MarginState.OPEN, question: String = "How?") = with(fixtures) {
        listOf(
            item("anchor", CompanionBody.Anchor(AnchorTarget.Text("tb", 0u, 8u, false))),
            item("root", CompanionBody.MarginNote("anchor", MarginKind.QUESTION, "Question", "You", state, emptyList())),
            item("q", CompanionBody.ThreadMessage("root", 0u, MessageWho.YOU, question, emptyList())),
            item("a", CompanionBody.ThreadMessage("root", 1u, MessageWho.COMPANION, "Use a map.", emptyList())),
        )
    }
    private fun scene(items: List<CompanionItemView>, folded: Set<String>? = emptySet()) =
        with(fixtures) { NoteTextSceneBuilder(shaper).build(note(listOf(block(text)), items), folded = folded) }
    private fun NoteTextScene.baseline(words: String) = prims.filterIsInstance<Prim.Text>().first { it.text == words }.baseline

    @Test fun aThreadHasItsGlyphsAndFoldsToOneLine() {
        val open = scene(asked())
        assertEquals(listOf(CardAction.REPLY, CardAction.PIN, CardAction.FOLD, CardAction.MORE, CardAction.DISMISS), open.controls.map { it.action })
        assertTrue(open.controls.all { it.id == "root" && it.x < 1500f })
        assertEquals(open.controls.size, open.prims.filterIsInstance<Prim.Glyph>().size)
        val folded = scene(asked(), setOf("root"))
        assertEquals(listOf(CardAction.FOLD, CardAction.DISMISS), folded.controls.map { it.action })
        assertTrue(folded.controls.first().on)
        assertEquals(1, folded.prims.filterIsInstance<Prim.Text>().count { "Use a map." in it.text })
        assertTrue(folded.baseline("later") < open.baseline("later") - 100f)
        // Without the notes screen (the pad, a card) there are none.
        assertTrue(scene(asked(), null).run { controls.isEmpty() && prims.none { it is Prim.Glyph } })
    }

    @Test fun pinnedAndChallengeThreadsSitInTheMargin() {
        val plain = with(fixtures) { NoteTextSceneBuilder(shaper).build(note(listOf(block(text)))) }
        for (items in listOf(asked(MarginState.PINNED), asked(question = PhoneCompanion.CHALLENGE_QUESTION))) {
            val s = scene(items)
            assertEquals(plain.baseline("later"), s.baseline("later"), 0.01f)
            assertTrue(s.controls.isNotEmpty() && s.controls.all { it.x > 1600f })
            assertTrue(s.marginRight > 1600f)
        }
        assertEquals(0f, scene(asked()).marginRight, 0f)
        assertTrue(scene(asked(MarginState.PINNED)).controls.single { it.action == CardAction.PIN }.on)
    }

    @Test fun aCompanionsNoteAndItsRepliesAreOneMarginCard() = with(fixtures) {
        val items = listOf(
            item("anchor", CompanionBody.Anchor(AnchorTarget.Text("tb", 0u, 8u, false))),
            item("root", CompanionBody.MarginNote("anchor", MarginKind.FLAG, "Check this.", "staff", MarginState.OPEN, emptyList())),
            item("q", CompanionBody.ThreadMessage("root", 0u, MessageWho.YOU, "Why?", emptyList())),
            item("a", CompanionBody.ThreadMessage("root", 1u, MessageWho.COMPANION, "Because.", emptyList())),
        )
        val s = scene(items)
        assertEquals(scene(emptyList()).baseline("later"), s.baseline("later"), 0.01f)
        assertEquals("one set of controls", 1, s.controls.count { it.action == CardAction.FOLD })
        val words = s.prims.filterIsInstance<Prim.Text>().filter { it.text in listOf("Check this.", "Why?", "Because.") }
        assertEquals(3, words.size)
        assertTrue(words.all { it.x > 1600f } && s.marginRight > 1600f)

        // On a canvas, where the card hangs beside the box, the same.
        val free = block("floating", width = 600f, role = TextRole.FREE, x = 2000f, y = 500f).copy(id = "tb")
        val canvas = NoteTextSceneBuilder(shaper).buildCanvas(note(listOf(free), items), folded = emptySet())
        val drawn = canvas.prims.filterIsInstance<Prim.Text>()
        for (said in listOf("Check this.", "Why?", "Because.")) assertEquals(said, 1, drawn.count { it.text == said })
        assertEquals(1, canvas.controls.count { it.action == CardAction.FOLD })
    }

    @Test fun pinningIsTheWriteOfWhoeverWroteTheNote() = runBlocking {
        val root = Files.createTempDirectory("syncr-author-").toFile()
        var repo = NotesRepository(root.absolutePath)
        try {
            repo.create("Authors"); repo.saveText(repo.textDraft(), text)
            val noteId = repo.state.value.snapshot!!.noteId
            repo.leave(discard = false); repo.releaseLibrary()
            // A note the companion wrote, as a pause on the Mac would.
            val library = openLibrary(root.absolutePath)
            val handle = library.openNote(noteId)
            var next = 0
            val before = handle.snapshot()
            handle.submitAgent(TextCommands.explanation(before, TextCommands.draft(before), 0, 8, "Think.") { next++; newId() })
            handle.closeNote(); handle.close(); library.close()

            repo = NotesRepository(root.absolutePath)
            repo.loadLibrary(); repo.open(noteId)
            fun snapshot() = repo.state.value.snapshot!!
            fun mine() = snapshot().companionItems.single { (it.body as? CompanionBody.MarginNote)?.reader == "Companion" }
            val undo = snapshot().undoTarget
            repo.setResponseState(noteId, mine().id, mine().head.operationId, MarginState.PINNED)
            assertNull(repo.state.value.error)
            assertEquals(MarginState.PINNED, (mine().body as CompanionBody.MarginNote).state)
            assertEquals("not on the owner's undo", undo, snapshot().undoTarget)

            repo.saveAsk(repo.textDraft(), PhoneCompanion.Span(9, 14), "How?", "So.")
            val asked = snapshot().companionItems.single { (it.body as? CompanionBody.MarginNote)?.reader == "You" }
            val had = snapshot().undoTarget
            repo.setResponseState(noteId, asked.id, asked.head.operationId, MarginState.DISMISSED)
            assertNull(repo.state.value.error)
            assertNotEquals("the owner's own thread is the owner's write", had, snapshot().undoTarget)
        } finally {
            repo.leave(discard = true); repo.releaseLibrary(); root.deleteRecursively()
        }
    }

    @Test fun aFingerTakesTheNearestGlyphWithinFortyEightDp() {
        val controls = listOf(CardControl("a", CardAction.PIN, 100f, 100f), CardControl("a", CardAction.FOLD, 100f + CardControl.PITCH, 100f))
        assertEquals(CardAction.FOLD, CardControl.hit(controls, 250f, 100f, 40f)?.action)
        assertNull(CardControl.hit(controls, 100f, 300f, 40f))
        // Zoomed out, 24 dp is more canvas, and the target grows with it.
        assertEquals(CardAction.PIN, CardControl.hit(controls, 100f, 300f, 220f)?.action)
    }

    @Test fun aReplyGoesOnTheEndOfTheThreadAndPinningIsStored() = runBlocking {
        val root = Files.createTempDirectory("syncr-thread-").toFile()
        val repo = NotesRepository(root.absolutePath)
        try {
            repo.create("Threads"); repo.saveText(repo.textDraft(), text)
            repo.saveAsk(repo.textDraft(), PhoneCompanion.Span(0, 8), "How?", "Use a map.")
            fun note() = repo.state.value.snapshot!!
            fun thread() = note().companionItems.single { it.body is CompanionBody.MarginNote }
            repo.saveReply(note().noteId, thread().id, "Why a map?", "It is quick.")
            val said = note().companionItems.mapNotNull { it.body as? CompanionBody.ThreadMessage }.sortedBy { it.order }
            assertEquals(listOf(0u, 1u, 2u, 3u), said.map { it.order })
            assertEquals(listOf("How?", "Use a map.", "Why a map?", "It is quick."), said.map { it.text })
            repo.setResponseState(note().noteId, thread().id, thread().head.operationId, MarginState.PINNED)
            assertEquals(MarginState.PINNED, (thread().body as CompanionBody.MarginNote).state)
            assertNull(repo.state.value.error)
        } finally {
            repo.leave(discard = true); repo.releaseLibrary(); root.deleteRecursively()
        }
    }

    @Test fun strokesWrittenAfterAnAskGetOperationIdsAfterIt() = withNote { repo ->
        // IDs made ahead (the pen's pool) are older than the ask; sync takes the newest ID per author as "has everything before it".
        ReadyIds.warm(); Thread.sleep(300)
        repo.saveAsk(repo.textDraft(), PhoneCompanion.Span(0, 8), "How?", "Use a map.")
        val ask = repo.state.value.snapshot!!.companionItems.single { it.body is CompanionBody.MarginNote }.head.operationId
        val channels = SampleChannels(listOf(10f, 20f), listOf(20f, 30f), listOf(.5f, 1f), listOf(0u, 10u), null, null)
        val sheet = repo.state.value.snapshot!!.sheets.first().id
        repeat(3) { n ->
            assertTrue(repo.stageStroke(InkPreview(ReadyIds.next(), sheet, channels, Brush(BrushFamily.PEN, BrushSize.MEDIUM, InkColour.INK))))
            assertTrue("stroke $n after the ask", repo.state.value.pending.last().id > ask)
        }
    }

    @Test fun anAnswerInWordsFindsItsPassageAgainAfterTypingElsewhere() = withNote { repo ->
        val old = repo.textDraft()
        repo.saveText(old, "Typed before. " + old.text)
        // The draft the sketch started from is stale now; the passage moved by 14 characters.
        repo.saveAskFound(old, PhoneCompanion.Span(0, 8), "How?", "Use a map.")
        val items = repo.state.value.snapshot!!.companionItems
        assertEquals(1, items.count { it.body is CompanionBody.MarginNote })
        assertTrue(items.mapNotNull { it.body as? CompanionBody.ThreadMessage }.any { it.text == "Use a map." })
    }

    @Test fun anAnswerOverTheMessageLimitIsKeptWholeAsSeveralMessages() = withNote { repo ->
        val long = (1..900).joinToString("\n") { "नमस्ते दुनिया $it" }
        repo.saveAsk(repo.textDraft(), PhoneCompanion.Span(0, 8), "How?", long)
        fun said() = repo.state.value.snapshot!!.companionItems.mapNotNull { it.body as? CompanionBody.ThreadMessage }.sortedBy { it.order }
        assertNull(repo.state.value.error)
        assertTrue(said().size > 2); assertEquals(said().indices.map { it.toUInt() }, said().map { it.order })
        assertEquals(long.replace("\n", ""), said().drop(1).joinToString("") { it.text }.replace("\n", ""))
        val thread = repo.state.value.snapshot!!.companionItems.single { it.body is CompanionBody.MarginNote }.id
        repo.saveReply(repo.state.value.snapshot!!.noteId, thread, "More?", long)
        assertNull(repo.state.value.error); assertTrue(said().size > 5)
    }

    private fun withNote(block: suspend kotlinx.coroutines.CoroutineScope.(NotesRepository) -> Unit) = runBlocking {
        val root = Files.createTempDirectory("syncr-ask-").toFile()
        val repo = NotesRepository(root.absolutePath)
        try {
            repo.create("Ask"); repo.saveText(repo.textDraft(), text)
            kotlinx.coroutines.withTimeout(20_000) { block(repo) }
        } finally {
            repo.leave(discard = true); repo.releaseLibrary(); root.deleteRecursively()
        }
    }
    private val later = PhoneCompanion.Span(9, 14)

    @Test fun anAnswerOnThePageIsStoredOnlyWhenWholeUnderItsPassage() = withNote { repo ->
        var key = ""
        repo.askInPlace(repo.textDraft(), later, PhoneCompanion.CHALLENGE_QUESTION) { onText ->
            onText("What")
            key = repo.asking.value!!.key
            assertEquals("What", repo.asking.value!!.answer)
            assertTrue(repo.state.value.snapshot!!.companionItems.isEmpty())
            // Words typed above the passage meanwhile move it; the answer follows.
            repo.saveText(repo.textDraft(), "New line.\n$text")
            "What is later than what?"
        }
        assertNull(repo.state.value.error); assertNull(repo.asking.value)
        val items = repo.state.value.snapshot!!.companionItems
        assertEquals(key, items.single { it.body is CompanionBody.MarginNote }.id)
        assertEquals(PhoneCompanion.CHALLENGE_QUESTION, items.mapNotNull { it.body as? CompanionBody.ThreadMessage }.single { it.order == 0u }.text)
        val anchor = (items.mapNotNull { it.body as? CompanionBody.Anchor }.single().target as AnchorTarget.Text)
        assertEquals(19u to 24u, anchor.start to anchor.end)
    }

    @Test fun aStopOrAFailureLeavesNothing() = withNote { repo ->
        val job = launch {
            repo.askInPlace(repo.textDraft(), later, PhoneCompanion.DEFAULT_QUESTION) { onText -> onText("Half"); kotlinx.coroutines.awaitCancellation() }
        }
        repo.asking.filterNotNull().first { it.answer == "Half" }
        repo.cancelAsk(); job.join()
        repo.askInPlace(repo.textDraft(), later, PhoneCompanion.DEFAULT_QUESTION) { error("The request did not complete.") }
        assertEquals("The request did not complete.", repo.state.value.error)
        repo.askInPlace(repo.textDraft(), later, PhoneCompanion.DEFAULT_QUESTION) { repo.saveText(repo.textDraft(), "other"); "Answer" }
        assertNull(repo.asking.value)
        assertTrue(repo.state.value.snapshot!!.companionItems.isEmpty())
    }

    @Test fun anArrivingAnswerHasOnlyStopAndStandsWhereItsThreadWill() = with(fixtures) {
        val note = note(listOf(block(text)))
        fun live(question: String) = NoteTextSceneBuilder(shaper).build(note, folded = emptySet(),
            live = LiveAsk("k", note.noteId, "tb", "question", 0, question))
        val under = live(PhoneCompanion.DEFAULT_QUESTION)
        assertEquals(listOf(CardAction.STOP), under.controls.map { it.action })
        assertTrue(under.controls.single().x < 1500f && under.marginRight == 0f)
        assertTrue(under.baseline("later") > scene(emptyList()).baseline("later") + 100f)
        val challenge = live(PhoneCompanion.CHALLENGE_QUESTION)
        assertTrue(challenge.controls.single().x > 1600f && challenge.marginRight > 1600f)
    }

    @Test fun thePillGoesBelowTheSelectionAndAboveItWhenThereIsNoRoom() {
        val screen = Bounds(0f, 0f, 400f, 800f)
        assertEquals(328f, PillPlacement.place(Bounds(100f, 200f, 300f, 300f), 100f, 50f, screen, 28f, 8f, 8f, preferBelow = true).second, 0f)
        assertEquals(642f, PillPlacement.place(Bounds(100f, 700f, 300f, 780f), 100f, 50f, screen, 28f, 8f, 8f, preferBelow = true).second, 0f)
    }

    @Test fun theRingTakesTheWholeParagraph() {
        assertEquals(Passage("tb", 4, "two words"), paragraphAt("tb", "a\n  two words  \n\nb", 6))
        assertNull(paragraphAt("tb", "a\n\nb", 2))
    }

    @Test fun theAiLassoTakesTheWordsInsideTheLoop() {
        val shaper = fixtures.shaper
        val area = TextArea("tb", "alpha beta gamma\ndelta epsilon", 100f, 260f, 1400f)
        // Every glyph of the fixed shaper is this wide.
        val em = 1400f / 60f
        fun loop(left: Float, top: Float, right: Float, bottom: Float) = listOf(left to top, right to top, right to bottom, left to bottom)
        assertEquals(Passage("tb", 6, "beta"), lassoPassage(listOf(area), loop(100f + 6 * em, 260f, 100f + 10 * em, 320f), shaper))
        // A loop round the end of one line and all of the next takes from its first word to its last.
        assertEquals(Passage("tb", 6, "beta gamma\ndelta epsilon"), lassoPassage(listOf(area),
            listOf(100f + 5 * em to 250f, 1500f to 250f, 1500f to 440f, 100f to 440f, 100f to 330f, 100f + 5 * em to 330f), shaper))
        assertNull(lassoPassage(listOf(area), loop(900f, 600f, 1200f, 800f), shaper))
        // The first block that has words inside gives them.
        val free = TextArea("free", "margin words", 2000f, 260f, 600f)
        assertEquals("free", lassoPassage(listOf(area, free), loop(1990f, 250f, 2600f, 330f), shaper)?.blockId)
    }

    @Test fun aReplyCarriesWhatWasSaid() {
        val request = PhoneCompanion.request("t", text, PhoneCompanion.Span(0, 8), "Why?", listOf("You" to "How?", "Companion" to "Use a map."))
        assertTrue("The thread so far:\n<<<\nYou: How?\nCompanion: Use a map.\n>>>\nQuestion: Why?" in request)
    }
}
