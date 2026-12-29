package dev.syncr.prototype.notes

import dev.syncr.prototype.editor.TextSel
import dev.syncr.prototype.editor.EditHistory
import dev.syncr.core.companionAnswers
import dev.syncr.core.Standing
import dev.syncr.core.StandTo
import dev.syncr.core.Began
import dev.syncr.core.*
import dev.syncr.prototype.companion.PhoneCompanion
import dev.syncr.prototype.companion.ReadAlong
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

    /** The answers' own controls: the drawn title has one too. */
    private val NoteTextScene.row get() = controls.filter { it.action != CardAction.RENAME && !it.quiet }
    private fun NoteTextScene.words() = prims.filterIsInstance<Prim.Text>().map { it.text }
    private fun NoteTextScene.buttons() = prims.filterIsInstance<Prim.Button>().map { it.label }

    @Test fun messagesGivenOneOrderOnTwoDevicesReadByTheirId() = with(fixtures) {
        fun message(id: String, order: UInt) = item(id, CompanionBody.ThreadMessage("root", order, MessageWho.YOU, id, emptyList()))
        assertEquals(listOf("a", "b", "c"), threadMessages(listOf(message("c", 1u), message("b", 0u), message("a", 0u)), "root").map { it.text })
    }

    @Test fun aThreadHasItsRowAndFoldsToOneLine() {
        val open = scene(asked())
        assertEquals(listOf(CardAction.REPLY, CardAction.FOLD, CardAction.DISMISS), open.row.map { it.action })
        assertTrue(open.row.all { it.id == "root" && it.x < 1500f })
        assertEquals(listOf("Reply", "Fold", "×"), open.buttons())
        assertTrue("the answer, not what was asked or who said it", "Use a map." in open.words() && open.words().none { it in listOf("How?", "You", "Companion") })
        val folded = scene(asked(), setOf("root"))
        assertEquals(listOf(CardAction.FOLD), folded.row.map { it.action })
        assertTrue(folded.row.single().on)
        assertEquals(listOf("Open"), folded.buttons())
        assertEquals(1, folded.words().count { "Use a map." in it })
        assertTrue(folded.baseline("later") < open.baseline("later"))
        // A row not shown keeps its room: the text never jumps.
        val quiet = with(fixtures) { NoteTextSceneBuilder(shaper).build(note(listOf(block(text)), asked()), folded = emptySet(), rows = emptySet()) }
        assertTrue(quiet.row.isEmpty() && quiet.buttons().isEmpty())
        assertEquals(open.baseline("later"), quiet.baseline("later"), 0.01f)
        // Without the notes screen (the pad, a card) there are none.
        assertTrue(scene(asked(), null).run { controls.isEmpty() && buttons().isEmpty() })
    }

    @Test fun whatSyncrBeganByItselfStandsUnderItsPassageAndSaysWhy() = with(fixtures) {
        fun build(began: Began?, mode: CompanionMode = CompanionMode.THINKS_WITH_YOU, folded: Set<String> = emptySet()): NoteTextScene {
            val items = listOf(
                item("anchor", CompanionBody.Anchor(AnchorTarget.Text("tb", 0u, 8u, false), began)),
                item("root", CompanionBody.MarginNote("anchor", MarginKind.EXPLANATION, "Think.", "Companion", MarginState.OPEN, emptyList())),
            )
            return NoteTextSceneBuilder(shaper).build(note(listOf(block(text)), items).copy(companionSettings = CompanionSettingsView(items.last().head,
                companionWords().defaultSettings.copy(mode = mode))), folded = folded)
        }
        val sum = build(Began.SUM)
        assertEquals(listOf(CardAction.FOLD, CardAction.DISMISS, CardAction.QUIET), sum.row.map { it.action })
        assertTrue("in the column, not the margin", sum.row.all { it.x < 1500f })
        assertTrue(sum.baseline("Think.") < sum.baseline("later"))
        assertTrue("Saw your =" in sum.words())
        assertEquals(1, sum.words().count { it == "Think." })
        assertEquals(listOf(CardAction.REPLY, CardAction.FOLD, CardAction.DISMISS), build(Began.QUESTION, CompanionMode.WHEN_ASKED).row.map { it.action })
        assertTrue(build(Began.NOTICED, folded = setOf("root")).words().any { it.startsWith("Syncr noticed") })
        assertTrue(build(Began.NOTICED).words().none { it.startsWith("Syncr noticed") })
        assertTrue("asked for: beside, as before", build(null).row.none { it.action == CardAction.QUIET })
    }

    @Test fun wordsAndADrawingOnOneAnchorAreOneAnswerWithOneRow() {
        val room = SketchRoom("anchor", "tb", 8u, 400f, "sketch")
        fun build(folded: Set<String>) = with(fixtures) {
            NoteTextSceneBuilder(shaper).build(note(listOf(block(text)), asked()), sketches = listOf(room), folded = folded)
        }
        val one = build(emptySet())
        assertEquals(setOf("anchor"), one.joined)
        assertEquals(listOf("Reply", "Fold", "×"), one.buttons())
        val drawing = one.sketchPlaces.getValue("anchor").second
        assertTrue("words, then the drawing", drawing > one.baseline("Use a map."))
        assertTrue("then the row", one.row.all { it.y - it.h / 2 >= drawing + 400f })
        assertTrue(one.baseline("later") > drawing + 400f + CardControl.ROW)
        val folded = build(setOf("root"))
        assertEquals(setOf("sketch"), folded.foldedDrawings)
        assertTrue(folded.sketchPlaces.isEmpty())
        // A drawing on another anchor stays a thing of its own, above the words.
        val apart = with(fixtures) {
            NoteTextSceneBuilder(shaper).build(note(listOf(block(text)), asked()), sketches = listOf(room.copy(id = "other")), folded = emptySet())
        }
        assertTrue(apart.joined.isEmpty() && apart.sketchPlaces.getValue("other").second < apart.baseline("Use a map."))
    }

    @Test fun pinnedAndChallengeThreadsSitInTheMargin() {
        val plain = with(fixtures) { NoteTextSceneBuilder(shaper).build(note(listOf(block(text)))) }
        for (items in listOf(asked(MarginState.PINNED), asked(question = dev.syncr.core.companionWords().challengeQuestion))) {
            val s = scene(items)
            assertEquals(plain.baseline("later"), s.baseline("later"), 0.01f)
            assertTrue(s.row.isNotEmpty() && s.row.all { it.x > 1600f })
            assertTrue(s.marginRight > 1600f)
        }
        assertEquals(0f, scene(asked()).marginRight, 0f)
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
        assertEquals("one set of controls", 1, s.row.count { it.action == CardAction.FOLD })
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

    @Test fun whatSyncrNoticedArrivesFoldedUntilTheOwnerOpensIt() = runBlocking {
        val root = Files.createTempDirectory("syncr-noticed-").toFile()
        val repo = NotesRepository(root.absolutePath)
        try {
            repo.create("Noticed"); repo.saveText(repo.textDraft(), text)
            val noteId = repo.state.value.snapshot!!.noteId
            repo.saveByItself(noteId, repo.textDraft(), PhoneCompanion.Span(0, 8), null, "Think.", Began.NOTICED)
            repo.state.first { !it.unsaved && !it.busy }
            val items = repo.state.value.snapshot!!.companionItems
            val answer = companionAnswers(items).single()
            assertEquals(Began.NOTICED, answer.began)
            assertEquals(Standing.Folded, answer.stand)
            assertTrue(ReadAlong.unopened(items))
            // Writing is kept only where "when I pause" will read it.
            repo.wrote(noteId) { typed("", "Why?", 1.0) }
            assertFalse(repo.written(noteId).anything)
            repo.setCompanionMode(CompanionMode.THINKS_WITH_YOU)
            repo.state.first { !it.unsaved && !it.busy }
            repo.wrote(noteId) { typed("", "Why?", 2.0) }
            assertTrue(repo.written(noteId).anything)
            repo.setCompanionMode(CompanionMode.WHEN_ASKED)
            assertFalse(repo.written(noteId).anything)
        } finally { repo.leave(discard = false); repo.releaseLibrary(); root.deleteRecursively() }
    }

    @Test fun xIsTheOwnersChangeWhoeverBeganTheAnswer() = runBlocking {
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
            handle.submitAgent(TextCommands.draft(before).let { d -> TextCommands.response(d.head!!, AnchorTarget.Text(d.blockId!!, 0u, 8u, false), "Think.", null) { next++; newId() } })
            handle.closeNote(); handle.close(); library.close()

            repo = NotesRepository(root.absolutePath)
            repo.loadLibrary(); repo.open(noteId)
            fun snapshot() = repo.state.value.snapshot!!
            fun mine() = snapshot().companionItems.single { (it.body as? CompanionBody.MarginNote)?.reader == "Companion" }
            repo.removeAnswer(noteId, mine().id)
            assertNull(repo.state.value.error)
            assertEquals(MarginState.DISMISSED, (mine().body as CompanionBody.MarginNote).state)
            repo.history(redo = false)
            assertNull(repo.state.value.error)
            assertEquals("the owner's Undo brings it back", MarginState.OPEN, (mine().body as CompanionBody.MarginNote).state)
        } finally {
            repo.leave(discard = true); repo.releaseLibrary(); root.deleteRecursively()
        }
    }

    @Test fun undoTakesBackTheNewestThingTypedOrDoneToAnAnswer() = runBlocking {
        val root = Files.createTempDirectory("syncr-undo-").toFile()
        val repo = NotesRepository(root.absolutePath)
        try {
            repo.create("Undo"); repo.saveText(repo.textDraft(), text)
            val noteId = repo.state.value.snapshot!!.noteId
            val field = EditHistory(TextSel(text, text.length))
            suspend fun type(value: String) { field.record(TextSel(value, value.length), coalesce = true, now = 0); repo.saveText(repo.textDraft(), value) }
            fun typed() = repo.state.value.snapshot!!.textBlocks.single { !it.tombstone }.text
            fun answer() = repo.state.value.snapshot!!.companionItems.single { it.body is CompanionBody.MarginNote }
            fun shown() = (answer().body as CompanionBody.MarginNote).state != MarginState.DISMISSED
            suspend fun undo() { repo.answers.undo(noteId, field)?.invoke() ?: field.undo()?.let { repo.saveText(repo.textDraft(), it.text) } }
            suspend fun redo() { repo.answers.redo(noteId, field)?.invoke() ?: field.redo()?.let { repo.saveText(repo.textDraft(), it.text) } }
            type("$text typed")
            repo.saveByItself(noteId, repo.textDraft(), dev.syncr.prototype.companion.PhoneCompanion.Span(0, 8), null, "Think.", Began.SUM)
            repo.removeAnswer(noteId, answer().id)
            assertFalse(shown())
            undo()
            assertTrue("the x first", shown()); assertEquals("$text typed", typed())
            undo()
            assertEquals(text, typed())
            redo()
            assertEquals("$text typed", typed()); assertTrue(shown())
            redo()
            assertFalse(shown())
            assertNull(repo.state.value.error)
            // Folded, then more typed at once: the typing goes first, then the fold, and neither swallows the other.
            undo()
            repo.standAnswer(noteId, answer().id) { StandTo.Folded }
            fun stand() = companionAnswers(repo.state.value.snapshot!!.companionItems).single().stand
            assertEquals(Standing.Folded, stand())
            type("$text typed more")
            undo()
            assertEquals("$text typed", typed()); assertEquals(Standing.Folded, stand())
            undo()
            assertEquals(Standing.InText, stand()); assertEquals("$text typed", typed())
            assertNull(repo.state.value.error)
        } finally {
            repo.leave(discard = true); repo.releaseLibrary(); root.deleteRecursively()
        }
    }

    @Test fun openingWhatSyncrNoticedIsTheOwnersChangeNotSyncrs() = runBlocking {
        val root = Files.createTempDirectory("syncr-noticed-").toFile()
        var repo = NotesRepository(root.absolutePath)
        try {
            repo.create("Noticed"); repo.saveText(repo.textDraft(), text)
            val noteId = repo.state.value.snapshot!!.noteId
            repo.leave(discard = false); repo.releaseLibrary()
            // As the companion leaves one: its words and the fold, both its own.
            val library = openLibrary(root.absolutePath)
            val handle = library.openNote(noteId)
            val before = handle.snapshot()
            handle.submitAgent(TextCommands.draft(before).let { d -> TextCommands.response(d.head!!, AnchorTarget.Text(d.blockId!!, 0u, 8u, false), "Think.", Began.NOTICED, ::newId) })
            handle.closeNote(); handle.close(); library.close()

            repo = NotesRepository(root.absolutePath)
            repo.loadLibrary(); repo.open(noteId)
            fun stored() = repo.state.value.snapshot!!.companionItems
            val words = stored().single { it.body is CompanionBody.MarginNote }
            val folded = stored().single { it.body is CompanionBody.Stand }
            assertEquals("folded by Syncr as it arrives", words.authorId, folded.authorId)
            assertEquals(Standing.Folded, companionAnswers(stored()).single().stand)
            repo.standAnswer(noteId, words.id) { if (it is Standing.Folded) StandTo.InText else StandTo.Folded }
            assertNull(repo.state.value.error)
            assertEquals(Standing.InText, companionAnswers(stored()).single().stand)
            val opened = stored().single { it.body is CompanionBody.Stand && it.id != folded.id }
            assertNotEquals("opened by the owner: Syncr may speak here again", words.authorId, opened.authorId)
        } finally {
            repo.leave(discard = true); repo.releaseLibrary(); root.deleteRecursively()
        }
    }

    @Test fun aFingerTakesTheNearestButtonAndXNeverReachesOverFold() {
        val controls = listOf(CardControl("a", CardAction.FOLD, 100f, 100f, w = 200f), CardControl("a", CardAction.DISMISS, 288f, 100f))
        // The right end of Fold, though x's centre is nearer.
        assertEquals(CardAction.FOLD, CardControl.hit(controls, 199f, 100f, 107f)?.action)
        assertEquals(CardAction.DISMISS, CardControl.hit(controls, 300f, 100f, 107f)?.action)
        assertNull(CardControl.hit(controls, 100f, 300f, 40f))
        // Zoomed out, 24 dp is more canvas, and the target grows with it.
        assertEquals(CardAction.FOLD, CardControl.hit(controls, 100f, 300f, 220f)?.action)
    }

    @Test fun aReplyGoesOnTheEndOfTheThread() = runBlocking {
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
        repo.askInPlace(repo.textDraft(), later, PhoneCompanion.DEFAULT_QUESTION) { onText ->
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
        assertEquals(PhoneCompanion.DEFAULT_QUESTION, items.mapNotNull { it.body as? CompanionBody.ThreadMessage }.single { it.order == 0u }.text)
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

    @Test fun askingWhileAnAnswerIsComingIsRefusedAndTheAnswerStillArrives() = withNote { repo ->
        val rest = kotlinx.coroutines.CompletableDeferred<String>()
        suspend fun arriving(source: suspend () -> String) = launch {
            repo.askInPlace(repo.textDraft(), later, PhoneCompanion.DEFAULT_QUESTION) { onText -> onText("Half"); source() }
        }.also { repo.asking.filterNotNull().first { it.answer == "Half" && it.stopped == null } }
        val first = arriving { rest.await() }
        repo.askInPlace(repo.textDraft(), later, PhoneCompanion.DEFAULT_QUESTION) { error("a second request went out") }
        assertEquals(STILL_WRITING, repo.state.value.error)
        rest.complete("Half and the rest"); first.join()
        assertEquals(1, repo.state.value.snapshot!!.companionItems.count { it.body is CompanionBody.MarginNote })
        // A stopped answer is not one that is coming.
        val second = arriving { kotlinx.coroutines.awaitCancellation() }
        repo.stopAnswer(); second.join()
        assertFalse(repo.refusedWhileWriting())
    }

    @Test fun anArrivingAnswerHasOnlyStopAndStandsWhereItsThreadWill() = with(fixtures) {
        val note = note(listOf(block(text)))
        fun live(question: String) = NoteTextSceneBuilder(shaper).build(note, folded = emptySet(),
            live = LiveAsk("k", note.noteId, "tb", "question", 0, question))
        val under = live(PhoneCompanion.DEFAULT_QUESTION)
        assertEquals(listOf(CardAction.STOP), under.row.map { it.action })
        // The waiting line stands over Stop, under the passage, and a touch on it stops too.
        val line = checkNotNull(under.wait)
        val touch = under.controls.single { it.quiet }
        assertTrue(line.asked.isNotEmpty() && line.y > line.asked.last().y && line.y < under.row.single().y)
        assertTrue(touch.action == CardAction.STOP && touch.y < under.row.single().y)
        assertNull("words are here: no waiting line", NoteTextSceneBuilder(shaper).build(note, folded = emptySet(),
            live = LiveAsk("k", note.noteId, "tb", "question", 0, "Why?", "Half")).wait)
        // The cursor waits for the first letter and leaves once the last one has settled.
        fun cursors(done: Boolean) = NoteTextSceneBuilder(shaper).build(note, folded = emptySet(),
            live = LiveAsk("k", note.noteId, "tb", "question", 0, "Why?", "Half", done = done)).prims.count { it is Prim.Fill && it.tok == Tok.ACCENT }
        assertEquals(cursors(true) + 1, cursors(false))
        assertTrue(under.row.single().x < 1500f && under.marginRight == 0f)
        assertTrue(under.baseline("later") > scene(emptyList()).baseline("later") + 100f)
    }

    @Test fun thePillGoesBelowTheSelectionAndAboveItWhenThereIsNoRoom() {
        val screen = Bounds(0f, 0f, 400f, 800f)
        assertEquals(328f, PillPlacement.place(Bounds(100f, 200f, 300f, 300f), 100f, 50f, screen, 28f, 8f, 8f, preferBelow = true).second, 0f)
        assertEquals(642f, PillPlacement.place(Bounds(100f, 700f, 300f, 780f), 100f, 50f, screen, 28f, 8f, 8f, preferBelow = true).second, 0f)
    }

    @Test fun aSelectionAsksAboutItsWordsThenItsWritingThenItsDrawing() {
        val texts = mapOf("t" to "  words here  ", "blank" to " ")
        fun of(vararg ids: String, reply: String? = "sketch") = selectionTarget(ids.toSet(), texts::get, setOf("d1", "d2")) { reply }
        assertEquals(SelectionTarget.Words(Passage("t", 2, "words here")), of("s", "d1", "t"))
        assertEquals(SelectionTarget.Writing(setOf("s")), of("s", "d1", "blank"))
        assertEquals(SelectionTarget.Drawing("sketch"), of("d1", "d2"))
        assertNull(of("d1", reply = null))
        assertNull(of("blank", "d1"))
        assertNull(of())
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
