package dev.syncr.prototype.notes

import android.content.Context
import dev.syncr.core.AuthorHead
import dev.syncr.core.Began
import dev.syncr.core.Command
import dev.syncr.core.standCommand
import dev.syncr.core.companionAnswers
import dev.syncr.core.Standing
import dev.syncr.core.StandTo
import dev.syncr.core.NoteSnapshot
import dev.syncr.core.CompanionItemView
import dev.syncr.core.CommandBody
import dev.syncr.core.CompanionBody
import dev.syncr.core.earlierSketch
import dev.syncr.core.CoreException
import dev.syncr.core.CreateNoteRequest
import dev.syncr.core.DeltaReceipt
import dev.syncr.core.GoneNote
import dev.syncr.core.NoteKind
import dev.syncr.core.NoteSummary
import dev.syncr.core.PeerDelete
import dev.syncr.core.documentFileName
import dev.syncr.prototype.files.DocumentTypes
import dev.syncr.prototype.files.StagedDocument
import dev.syncr.prototype.files.StagedFiles
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.getAndUpdate
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/**
 * The app's only door to the Rust core. Every blocking call runs on one serialized IO worker
 * ([CoreSession]); nothing is reported saved until a durable core receipt is represented in a
 * snapshot, and retained commands keep their IDs and payloads across retry and export.
 *
 * Parts: [OpenNoteEditor] stages edits to the open note, [DraftQueue] delivers and exports them,
 * [LibraryOperations] runs library tasks and thumbnails.
 */
class NotesRepository(
    root: String,
    private val core: CoreAdapter = GeneratedCoreAdapter(),
    io: CoroutineDispatcher = Dispatchers.IO,
    thumbnailDir: File? = null,
    private val id: () -> String = ReadyIds::fresh,
) {
    private val session = CoreSession(root, core, io)
    private val homing = InkHoming(session, id)
    private val editor = OpenNoteEditor(session, core, id) { homing.shown?.shifts?.get(it) }
    private val drafts = DraftQueue(session, core, editor, id, homing)
    /** The page as the view last laid it out, for ink's homes. */
    internal var inkShown: InkShown? by homing::shown
    private val told = MutableSharedFlow<GoneNote>(extraBufferCapacity = 64)
    /** Deletes made here, as they are made: the link tells the Mac. Those made while nobody listens go at the next connection. */
    val deletes: SharedFlow<GoneNote> = told
    private val library = LibraryOperations(session, core, thumbnailDir, id) { told.tryEmit(it) }
    private val sync = SyncOperations(session, editor)

    val state: StateFlow<NotesState> = session.state

    /** Read mode for the open note: no edit of it is staged while this is set (see [OpenNoteEditor.readOnly]). */
    var readOnly: Boolean
        get() = editor.readOnly
        set(value) { editor.readOnly = value }

    // ---- Library ----

    suspend fun loadLibrary() = session.work {
        session.reloadLibrary()
        session.update { it.copy(error = null) }
        library.dropStaleThumbnails()
    }

    /** Reloads the open note, or the library when no note is open and nothing is unsaved. */
    suspend fun refresh() = session.work {
        if (session.note != null) {
            editor.refresh()
        } else if (!session.current.unsaved) {
            session.reloadLibrary()
            session.update { it.copy(error = if (it.libraryTask != null) it.error else null) }
        }
    }

    suspend fun createNotebook(name: String, glyph: String? = null) = session.work {
        session.library().createNotebook(name)
        if (glyph != null) session.library().setNotebookGlyph(name, glyph)
        session.reloadLibrary()
    }

    /** Which glyph the notebook wears, kept on this device only. */
    suspend fun setNotebookGlyph(name: String, glyph: String) = session.work {
        session.library().setNotebookGlyph(name, glyph)
        session.reloadLibrary()
    }

    /** Its notes move to the Inbox. Caller asks first. */
    suspend fun deleteNotebook(name: String) = startTask(LibraryTask.DeleteNotebook(name))

    suspend fun renameNotebook(oldName: String, newName: String) =
        startTask(LibraryTask.RenameNotebook(oldName, newName))

    suspend fun moveNote(noteId: String, notebook: String?) =
        startTask(LibraryTask.EditNote(noteId, id(), NoteChange.Move(notebook)))

    suspend fun renameNote(noteId: String, title: String) =
        startTask(LibraryTask.EditNote(noteId, id(), NoteChange.Rename(title)))

    suspend fun archiveNote(noteId: String, archived: Boolean) =
        startTask(LibraryTask.EditNote(noteId, id(), NoteChange.Archive(archived)))

    /** For good. Caller asks first. */
    suspend fun deleteNote(noteId: String) = startTask(LibraryTask.DeleteNote(noteId))

    // ---- Deletes that travel ----

    /** Set by the screen that shows a note: returns once the pen is up and what is being typed is stored. */
    @Volatile var settleScreen: (suspend () -> Unit)? = null

    suspend fun deletesToSend(): List<GoneNote> {
        var notes = emptyList<GoneNote>()
        session.background { notes = session.library().deletesToSend() }
        return notes
    }

    /**
     * The Mac's delete. A note on screen is first saved and closed, then judged again, so that what was just written keeps it.
     * [PeerDelete.OPEN]: it could not be saved, and stays; the Mac says it again at the next connection.
     */
    suspend fun applyPeerDelete(delete: GoneNote): PeerDelete {
        val first = judge(delete)
        if (first != PeerDelete.OPEN) return first
        settleScreen?.invoke()
        awaitSaved()
        // Writing that is not saved is never closed over, exported or not.
        val onScreen = state.value.snapshot?.noteId == delete.id
        return if (onScreen && (state.value.atRisk || !leave())) first else judge(delete)
    }

    private suspend fun judge(delete: GoneNote): PeerDelete {
        var outcome = Result.failure<PeerDelete>(IllegalStateException("not run"))
        session.background {
            outcome = runCatching {
                // A thumbnail read is no reason to call the note open.
                session.closeSide()
                session.library().applyPeerDelete(delete).also {
                    if (it == PeerDelete.REMOVED) { library.forgetThumbnail(delete.id); session.reloadLibrary() }
                }
            }.recoverCatching { throw IllegalStateException(diagnostic(it)) }
        }
        return outcome.getOrThrow()
    }

    /** The Mac kept a note deleted here: true when its record is taken back, so that the Mac's copy can be taken. */
    suspend fun takeBack(noteId: String): Boolean {
        var taken = false
        session.background { taken = session.library().takeBackNote(noteId) }
        return taken
    }

    /** The "Kept" line has been seen. */
    suspend fun dismissKept(noteId: String) = session.work {
        session.library().dismissKept(noteId)
        session.update { it.copy(kept = it.kept - noteId) }
    }

    /** Fills missing or stale card thumbnails one note at a time, so user actions interleave on the worker. */
    suspend fun loadThumbnails() {
        val current = state.value
        val wanted = current.notes.filter { current.thumbnails[it.id]?.localSequence != it.localSequence }
        for (summary in wanted) {
            var keepGoing = true
            session.background { keepGoing = library.loadThumbnail(summary) }
            if (!keepGoing) break
        }
    }

    /** Library tasks run only from the library: never while a note is open or anything is unsaved. */
    private suspend fun startTask(task: LibraryTask) {
        val current = state.value
        if (current.libraryTask != null || current.snapshot != null || current.unsaved) return
        session.update { it.copy(libraryTask = task, error = null) }
        retry()
    }

    // ---- Open note ----

    suspend fun create(title: String, notebook: String? = null, kind: NoteKind = NoteKind.NOTE) {
        // IDs are allocated once, before dispatch, so a failed or lost reply retries the same request.
        if (state.value.creation == null) {
            session.update {
                val request = CreateNoteRequest(id(), id(), id(), title, notebook, kind)
                it.copy(creation = request, error = null, recoveryExported = false)
            }
        }
        retry()
    }

    /** Opens [noteId], unless it has fixed pages: then nothing opens and [NotesState.refused] says so (nothing is changed). */
    suspend fun open(noteId: String) = session.work {
        check(session.note == null && !session.current.unsaved)
        session.update { it.copy(refused = null) }
        session.openNote(noteId)
        if (noteId in session.current.kept) {
            session.library().dismissKept(noteId)
            session.update { it.copy(kept = it.kept - noteId) }
        }
        val snapshot = checkNotNull(session.note).snapshot()
        if (OpenPage.hasFixedPages(snapshot)) {
            session.closeNote()
            session.update { it.copy(refused = RefusedNote(noteId, snapshot.title)) }
            return@work
        }
        editor.refresh()
    }

    fun dismissRefused() = session.update { it.copy(refused = null) }

    /** Retains the complete measured stroke before any asynchronous codec or submit. */
    fun stageStroke(preview: InkPreview): Boolean = editor.stageStroke(preview)

    /** Stages one atomic Marks command for a whole selection or eraser gesture. */
    fun stageMarks(edit: MarkEdit): Boolean = editor.stageMarks(edit).also { staged ->
        // A sketch that has just been edited is no longer replayed over it.
        val replaying = playing.value?.replayOf
        if (staged && replaying != null && replaying in edit.sketches) playing.value = null
    }

    fun textDraft(blockId: String? = null, place: FreePlace? = null): TextDraft = TextCommands.draft(requireNotNull(state.value.snapshot), blockId, place)

    /** Where the anchors stood under each text a block lately held: words typed back, by Undo or Redo, take their answers again. */
    private val stood = LinkedHashMap<Pair<String?, String>, List<dev.syncr.core.CompanionItemView>>()

    suspend fun saveText(draft: TextDraft, text: String) {
        fun anchors(detached: Boolean) = state.value.snapshot?.companionItems.orEmpty().filter {
            val at = (it.body as? dev.syncr.core.CompanionBody.Anchor)?.target as? dev.syncr.core.AnchorTarget.Text
            at != null && !it.tombstone && at.blockId == draft.blockId && at.detached == detached
        }
        anchors(detached = false).takeIf { it.isNotEmpty() }?.let {
            stood[draft.blockId to draft.text] = it
            if (stood.size > 32) stood.remove(stood.keys.first())
        }
        if (editor.stageContent(draft.noteId) { TextCommands.save(it, draft, text, id) }) retry()
        check(!state.value.unsaved) { state.value.error ?: "Text is queued but not yet saved. Retry saving from the note." }
        val before = stood[draft.blockId to text] ?: return
        val lost = anchors(detached = true).mapTo(HashSet()) { it.id }
        val again = before.filter { it.id in lost }
        if (again.isNotEmpty() && editor.stageContent(draft.noteId) { note ->
                // It names the words as they are now, or the core would carry the old place through the deletion once more.
                val words = note.textBlocks.firstOrNull { it.id == draft.blockId }?.head?.operationId
                TextCommands.putBack(note, again, id)?.let { c -> c.copy(dependencies = (c.dependencies + listOfNotNull(words)).distinct().sorted()) }
            }) retry()
    }

    /** Stores the canvas's whole waypoint list. */
    suspend fun saveWaypoints(noteId: String, items: List<dev.syncr.core.Waypoint>) {
        if (editor.stageContent(noteId) { dev.syncr.prototype.canvas.CanvasCommands.waypoints(it, items, id) }) retry()
        check(!state.value.unsaved) { state.value.error ?: "The waypoints are queued but not yet saved." }
    }

    /** A tap on a rendered task box: flips `[ ]` and `[x]` on [line] of block [blockId] and nothing else. */
    suspend fun flipTask(blockId: String, line: Int) {
        val draft = textDraft(blockId)
        val flipped = dev.syncr.prototype.editor.Typing.flipTask(draft.text, line) ?: return
        saveText(draft, flipped.text)
    }

    /**
     * The owner's x: the answer [itemId], words and drawing, or the drawing alone. Always the owner's change, whoever began
     * the answer, so plain Undo brings it back.
     */
    suspend fun removeAnswer(noteId: String, itemId: String) {
        if (playing.value?.replayOf != null) playing.value = null
        var before = emptyList<CompanionItemView>()
        val removed = answerEdit(noteId) { before = TextCommands.parts(it, itemId); TextCommands.remove(it, itemId, id) }
        if (removed) answers.add(noteId, undo = { answerEdit(noteId) { TextCommands.putBack(it, before, id) } },
            redo = { answerEdit(noteId) { TextCommands.remove(it, itemId, id) } })
    }

    /** Folds, opens, drags or puts back the answer [itemId] is part of. */
    suspend fun standAnswer(noteId: String, itemId: String, to: (Standing) -> StandTo) {
        var anchor = ""
        var was: Standing = Standing.InText
        var now: Standing = Standing.InText
        fun put(standing: Standing): suspend () -> Unit = {
            answerEdit(noteId) { standCommand(it.companionItems, anchor, TextCommands.standTo(it, standing)) }
        }
        val changed = answerEdit(noteId) { note ->
            val answer = companionAnswers(note.companionItems).firstOrNull { itemId in it.words || itemId in it.drawings } ?: return@answerEdit null
            anchor = answer.anchorId
            was = answer.stand
            standCommand(note.companionItems, anchor, to(was))
        }
        if (!changed) return
        session.current.snapshot?.let { note -> companionAnswers(note.companionItems).firstOrNull { it.anchorId == anchor }?.let { now = it.stand } }
        answers.add(noteId, undo = put(was), redo = put(now))
    }

    /** The typing bar's and the answers' changes, in one order. */
    internal val answers = AnswerHistory()

    private suspend fun answerEdit(noteId: String, build: (NoteSnapshot) -> Command?): Boolean = try {
        editor.stageContent(noteId, build = build).also { if (it) retry() }
    } catch (e: IllegalArgumentException) {
        message(e.message ?: "The answer didn't change. Try again.")
        false
    }

    /**
     * Saves an answered ask under its passage. With no passage (a note without words) the question itself becomes the
     * note's next paragraph and the answer goes under it.
     */
    suspend fun saveAsk(draft: TextDraft, span: dev.syncr.prototype.companion.PhoneCompanion.Span?, question: String,
        answer: String) {
        val asked = TextCommands.plain(question.trim()).ifEmpty { dev.syncr.prototype.companion.PhoneCompanion.DEFAULT_QUESTION }
        var d = draft
        var start = span?.start ?: 0; var end = span?.end ?: 0
        if (span == null) {
            val text = d.text.trimEnd().let { if (it.isEmpty()) asked else it + "\n\n" + asked }
            saveText(d, text)
            d = textDraft(d.blockId)
            start = text.length - asked.length; end = text.length
        }
        check(answer.isNotBlank()) { "The answer was empty. Nothing was saved." }
        val parts = TextCommands.pieces(answer); val thread = id()
        if (editor.stageContent(d.noteId) { TextCommands.ask(it, d, start, end, asked, parts.first(), id, thread).command }) retry()
        check(!state.value.unsaved) { state.value.error ?: "The answer is queued but not yet saved." }
        storeMore(d.noteId, thread, parts.drop(1))
    }

    /** What a long answer holds beyond the first message, saved after it as more messages of the thread. */
    private suspend fun storeMore(noteId: String, thread: String, rest: List<String>) {
        if (rest.isEmpty()) return
        if (editor.stageContent(noteId) { TextCommands.more(it, thread, rest, id) }) retry()
        check(!state.value.unsaved) { state.value.error ?: "The rest of the answer is queued but not yet saved." }
    }

    /** Saves an answered reply at the end of its thread. */
    suspend fun saveReply(noteId: String, threadId: String, question: String, answer: String) {
        check(answer.isNotBlank()) { "The answer was empty. Nothing was saved." }
        if (editor.stageContent(noteId) { TextCommands.reply(it, threadId, question.trim(), answer, id) }) retry()
        check(!state.value.unsaved) { state.value.error ?: "The reply is queued but not yet saved." }
    }

    suspend fun saveExplanation(draft: TextDraft, start: Int, end: Int, answer: String, agent: Boolean = false, began: Began? = null) {
        if (editor.stageContent(draft.noteId, agent) { TextCommands.explanation(it, draft, start, end, answer, id, began) }) retry()
        check(!state.value.unsaved) { state.value.error ?: "Response is queued but not yet saved." }
    }

    /**
     * Stores what Syncr said by itself as the companion's: under [passage] of [draft] as the note holds those words now, or
     * over [region] of the page when the note has no words. Dropped when the passage is gone or another note is open.
     */
    suspend fun saveByItself(noteId: String, draft: TextDraft?, passage: dev.syncr.prototype.companion.PhoneCompanion.Span?,
        region: dev.syncr.core.AnchorTarget.Canvas?, words: String, began: dev.syncr.core.Began) {
        state.first { (!it.unsaved && !it.busy) || it.error != null }
        val note = state.value.snapshot?.takeIf { it.noteId == noteId } ?: return
        val (after, target) = if (draft != null && passage != null) {
            val fresh = textDraft(draft.blockId, draft.place)
            val quoted = draft.text.substring(passage.start, passage.end)
            val start = nearest(fresh.text, quoted, passage.start) ?: return
            checkNotNull(fresh.head) to dev.syncr.core.AnchorTarget.Text(checkNotNull(fresh.blockId),
                fresh.text.substring(0, start).toByteArray().size.toUInt(),
                fresh.text.substring(0, start + quoted.length).toByteArray().size.toUInt(), false)
        } else {
            val on = region ?: return
            (note.sheets.firstOrNull { it.id == on.sheetId } ?: return).creationOperationId to on
        }
        if (editor.stageContent(noteId, agent = true) { TextCommands.response(after, target, words, began, id) }) retry()
    }

    // ---- What Syncr may read by itself ----

    private val writing = HashMap<String, dev.syncr.prototype.companion.Written>()
    /** What was written on this phone in [noteId] since Syncr last read it. Main thread. */
    fun written(noteId: String) = writing.getOrPut(noteId) { dev.syncr.prototype.companion.Written() }
    /** Records writing made here in the open note [noteId], only where "when I pause" will read it. */
    fun wrote(noteId: String, record: dev.syncr.prototype.companion.Written.() -> Unit) {
        val note = state.value.snapshot?.takeIf { it.noteId == noteId } ?: return
        if (note.companionSettings?.settings?.mode != dev.syncr.core.CompanionMode.THINKS_WITH_YOU) writing.remove(noteId)
        else written(noteId).record()
    }
    /** When the last read or ask went out, in the clock of `seconds()`. */
    var lastRead: Double? = null

    // ---- Asks answered on the page ----

    private val asked = MutableStateFlow<LiveAsk?>(null)
    /** The ask whose answer is arriving on the open note. */
    val asking: StateFlow<LiveAsk?> = asked
    @Volatile private var askRun: Job? = null

    /** Whether the companion may read or act on [snapshot] (defaults to enabled when unset). */
    fun companionEnabled(snapshot: dev.syncr.core.NoteSnapshot? = state.value.snapshot): Boolean =
        snapshot?.companionSettings?.settings?.mode != dev.syncr.core.CompanionMode.OFF

    /** Stores the note's companion mode (e.g. turning the companion off or back on for this note). */
    suspend fun setCompanionMode(mode: dev.syncr.core.CompanionMode) {
        val snap = state.value.snapshot ?: return
        if (mode == dev.syncr.core.CompanionMode.OFF) { cancelAsk(); cancelSketch() }
        if (mode != dev.syncr.core.CompanionMode.THINKS_WITH_YOU) writing.remove(snap.noteId)
        val current = snap.companionSettings?.settings
            ?: dev.syncr.core.companionWords().defaultSettings
        val next = current.copy(mode = mode)
        val head = snap.companionSettings?.head?.operationId ?: snap.sheets.firstOrNull()?.creationOperationId ?: return
        if (editor.stageContent(snap.noteId) {
            dev.syncr.core.Command(id(), listOf(head), dev.syncr.core.CommandBody.SetCompanionSettings(next, dev.syncr.core.Base.Operation(head)))
        }) retry()
        check(!state.value.unsaved) { state.value.error ?: "The companion setting is queued but not yet saved." }
    }

    /** A drawing an answer's first line asked for, and [inWords], which answers without it when the core refuses it and there are no words. */
    class Drawing(val target: SketchTarget, val source: suspend (feed: (ByteArray) -> Unit) -> Unit, val inWords: suspend () -> String)

    /**
     * Asks about [span] of [draft] with the answer arriving on the page: [source] reports the words so far and returns the
     * whole answer, which is then stored under the passage as any ask is. A first line that names a drawing has [draw] make
     * it beside the words; the pen waits for the last word, and both are stored on one anchor. A [reply] goes on the end of
     * that thread instead. A stop or a failure leaves nothing in the note.
     */
    suspend fun askInPlace(draft: TextDraft, span: dev.syncr.prototype.companion.PhoneCompanion.Span, question: String,
        draw: (suspend (about: String) -> Drawing?)? = null, reply: String? = null,
        source: suspend (onText: (String) -> Unit) -> String): Unit = coroutineScope {
        if (!companionEnabled()) { message("Companion is off for this note."); return@coroutineScope }
        cancelAsk()
        val live = LiveAsk(id(), draft.noteId, requireNotNull(draft.blockId), draft.text.substring(span.start, span.end), span.start, question, reply = reply)
        askRun = coroutineContext.job
        asked.value = live
        stoppable = live to suspend {
            val fresh = textDraft(live.blockId)
            val at = nearest(fresh.text, live.passage, live.start)
            if (at == null) message("The passage changed. Choose it again.")
            else askInPlace(fresh, dev.syncr.prototype.companion.PhoneCompanion.Span(at, at + live.passage.length), question, draw, reply, source)
        }
        fun show(change: (LiveAsk) -> LiveAsk) = asked.update { if (it?.key == live.key) change(it) else it }
        /** The passage as the note holds it now: words typed meanwhile move it. */
        fun passageNow(): Pair<TextDraft, Int> {
            val fresh = textDraft(live.blockId)
            return fresh to checkNotNull(nearest(fresh.text, live.passage, live.start)) { "The passage changed while the answer was being written. Nothing was saved." }
        }
        val said = CompletableDeferred<String>()
        var drawing: Deferred<Boolean>? = null
        var parts = emptyList<String>()
        var instead = ""
        fun begin(about: String) {
            if (drawing != null || draw == null) return
            drawing = async {
                val made = draw(about) ?: return@async false
                drawSketch(made.target, made.source, inWords = { if (said.await().isEmpty()) instead = made.inWords() },
                    words = said, brief = about, answer = live.key) { note, ink ->
                    val words = parts.firstOrNull() ?: return@drawSketch SketchCommands.keep(note, ink, id)
                    val (fresh, start) = passageNow()
                    TextCommands.ask(note, fresh, start, start + live.passage.length, question, words, id, live.key, ink.record as CompanionBody.Sketch).command
                }
            }
        }
        try {
            val whole = source { soFar ->
                val now = dev.syncr.prototype.companion.PhoneCompanion.decided(soFar, whole = false)
                now.about?.let(::begin)
                show { it.copy(answer = now.words) }
            }
            val decided = dev.syncr.prototype.companion.PhoneCompanion.decided(whole, whole = true)
            decided.about?.let(::begin)
            var words = decided.words.trim()
            check(words.isNotEmpty() || drawing != null) { "The answer was empty. Nothing was saved." }
            parts = TextCommands.pieces(words)
            if (words.isNotEmpty()) {
                show { it.copy(answer = words) }
                delay(CURSOR_LINGERS_MS)
                show { it.copy(done = true) }
            }
            said.complete(words)
            var kept = drawing?.await() == true
            if (!kept) {
                if (words.isEmpty()) { words = instead.trim(); parts = TextCommands.pieces(words) }
                if (words.isEmpty()) return@coroutineScope // the drawing was all there was, and it has said why it did not finish
            }
            state.first { (!it.unsaved && !it.busy) || it.error != null }
            check(state.value.snapshot?.noteId == live.noteId) { "The note was closed before the answer arrived. Nothing was saved." }
            if (reply != null) { saveReply(live.noteId, reply, question, words); return@coroutineScope }
            if (!kept) {
                val (fresh, start) = passageNow()
                kept = editor.stageContent(live.noteId) { TextCommands.ask(it, fresh, start, start + live.passage.length, question, parts.first(), id, live.key).command }
                if (kept) retry() else message("The answer was not kept: this note is in read mode.")
            }
            if (kept) {
                check(!state.value.unsaved) { state.value.error ?: "The answer is queued but not yet saved." }
                storeMore(live.noteId, live.key, parts.drop(1))
            }
        } catch (e: CancellationException) { throw e }
        catch (e: Exception) { message(e.message ?: "Syncr couldn't finish the answer. Nothing was saved. Try again.") }
        finally {
            drawing?.cancel()
            asked.update { if (it?.key == live.key && it.stopped == null) null else it }
        }
    }

    /** The owner's Stop: the words and the drawing still arriving. Nothing once they are being stored. */
    fun stopAnswer() {
        if (playing.value?.storing == true) return
        val left = stoppable
        cancelAsk()
        cancelSketch()
        sayStopped(left)
    }

    /** "Stopped" stands where the answer would have, with Ask again, until the owner writes on. */
    private fun sayStopped(left: Pair<LiveAsk, suspend () -> Unit>?) {
        stoppable = null
        val written = state.value.snapshot?.takeIf { it.noteId == left?.first?.noteId }?.written() ?: return
        again = left!!.second
        asked.value = left.first.copy(answer = "", done = true, stopped = written)
    }

    suspend fun askAgain() {
        val ask = again ?: return
        again = null
        asked.value = null
        ask()
    }

    /** Stops the answer arriving: nothing of it is kept. */
    fun cancelAsk() {
        askRun?.cancel()
        askRun = null
        asked.value = null
    }

    /** The companion's author in the open note, for what must leave its strokes out. Empty with no note open. */
    suspend fun companionAuthor(): String {
        var author = ""
        session.background { author = session.note?.agentAuthorId().orEmpty() }
        return author
    }

    // ---- Sketches ----

    private class SketchRun(val key: String, val job: Job, val played: CompletableDeferred<Unit> = CompletableDeferred())

    /** What a Stop would leave behind, and how to ask it again. */
    private var stoppable: Pair<LiveAsk, suspend () -> Unit>? = null
    private var again: (suspend () -> Unit)? = null

    private val playing = MutableStateFlow<PlayingSketch?>(null)
    /** What the companion's pen is playing on the open note. */
    val sketch: StateFlow<PlayingSketch?> = playing
    @Volatile private var run: SketchRun? = null

    /**
     * Plays the drawing [source] streams for [target], and stores it once it is whole and played. A drawing the core
     * refuses is answered by [inWords]. True when it is in the note.
     */
    internal suspend fun drawSketch(target: SketchTarget, source: suspend (feed: (ByteArray) -> Unit) -> Unit, inWords: suspend (String) -> Unit = {},
        /** The words this drawing stands under, when they are still arriving: the pen waits for them, and it is the owner's answer. */
        words: Deferred<String>? = null, brief: String? = null, answer: String? = null,
        keep: (dev.syncr.core.NoteSnapshot, InkDraft) -> dev.syncr.core.Command = { note, ink -> SketchCommands.keep(note, ink, id) }): Boolean = coroutineScope {
        if (!companionEnabled()) { message("Companion is off for this note."); return@coroutineScope false }
        cancelSketch()
        var stored = false
        InkDraft(target, id(), id(), kotlin.random.Random.nextInt().toUInt(), core::decode).use { draft ->
            val mine = SketchRun(draft.key, coroutineContext.job)
            if (words == null) stoppable = target.takeIf { it.marks == null }?.let {
                LiveAsk(draft.key, it.noteId, it.blockId, it.passage, it.start, "", done = true) to
                    suspend { drawSketch(it, source, inWords, brief = brief, keep = keep); Unit }
            }
            run = mine
            playing.value = draft.sketch.copy(waits = words != null, brief = brief, room = draft.sketch.room?.copy(answer = answer))
            fun publish() = playing.update {
                if (it?.key == draft.key) draft.sketch.copy(waits = it.waits, brief = brief, room = draft.sketch.room?.copy(answer = answer)) else it
            }
            val waiting = words?.let { launch { it.await(); playing.update { p -> if (p?.key == draft.key) p.copy(waits = false) else p } } }
            try {
                try {
                    withContext(Dispatchers.Default) {
                        source { bytes -> draft.feed(bytes); publish() }
                        draft.finish()
                        publish()
                    }
                } catch (refused: InkRefused) {
                    playing.update { if (it?.key == draft.key)
                        PlayingSketch(draft.key, target.noteId, it.anchor, refused = true) else it }
                    inWords(refused.reason)
                    return@use
                }
                mine.played.await()
                state.first { !it.unsaved && !it.busy }
                playing.update { if (it?.key == draft.key) it.copy(storing = true) else it }
                if (editor.stageContent(target.noteId, agent = words == null) { keep(it, draft) }) {
                    stored = true
                    retry()
                    state.first { !it.unsaved || it.error != null } // the pen's strokes stay on screen until the note holds them or saving fails
                } else message("The sketch was not kept: this note is in read mode.")
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) { message(e.message ?: "The sketch didn't finish. Nothing was saved. Try again.") }
            finally {
                waiting?.cancel()
                playing.update { if (it?.key == draft.key) null else it }
                if (run === mine) run = null
            }
        }
        stored
    }

    /** The pen has played everything of [key]. */
    fun sketchPlayed(key: String) {
        val live = run
        if (live?.key == key) live.played.complete(Unit) else playing.update { if (it?.key == key) null else it }
    }

    /** The lines of the sketch above [target]'s passage, so that "bigger ears" has something to change; none for marks. */
    fun earlierLines(target: SketchTarget): String = state.value.snapshot
        ?.takeIf { target.marks == null && it.noteId == target.noteId }
        ?.let { earlierSketch(it.companionItems, target.blockId, target.end) }.orEmpty()

    /** The owner's Stop. Nothing once the sketch is being stored: cancelling then could leave its command unsaved. */
    fun stopSketch() {
        if (playing.value?.storing == true) return
        val left = stoppable
        cancelSketch()
        sayStopped(left)
    }

    /** Stops the pen: a sketch not yet stored is dropped whole. */
    fun cancelSketch() {
        run?.job?.cancel()
        run = null
        playing.value = null
    }

    /** Plays a stored parametric sketch again in-memory (zero SQLite reads). Not while a new one is being drawn. */
    fun replaySketch(sketchId: String) {
        if (run != null) return
        val current = state.value
        val note = current.snapshot ?: return
        val item = note.companionItems.firstOrNull { it.id == sketchId && !it.tombstone } ?: return
        val body = item.body as? CompanionBody.Sketch ?: return
        val sheetId = note.sheets.firstOrNull()?.id ?: ""
        val (strokes, captions) = SketchCommands.replay(body, sheetId, decode = core::decode) ?: return
        if (strokes.isEmpty()) return
        val first = strokes.first().ink.channels
        playing.value = PlayingSketch(id(), note.noteId, first.x.first() to first.y.first(), strokes, captions,
            complete = true, replayOf = sketchId)
    }

    /** Moves the OPEN note; like rename it waits for saved changes. */
    suspend fun moveOpenNote(notebook: String?) {
        if (editor.stageMetadata { base -> CommandBody.SetNotebook(notebook, base) }) retry()
    }

    /** Archives or unarchives the OPEN note; like move it waits for saved changes. */
    suspend fun archiveOpenNote(archived: Boolean) {
        if (editor.stageMetadata { base -> CommandBody.SetArchived(archived, base) }) retry()
    }

    suspend fun rename(title: String) {
        if (editor.stageMetadata { base -> CommandBody.RenameNote(title, base) }) retry()
    }

    /**
     * Undoes or redoes one step. An eraser gesture is several commands, one per stretch of the sweep, so
     * its commands are undone (or redone) together, each saved before the next is staged.
     */
    suspend fun history(redo: Boolean) {
        val target = editor.historyTarget(redo) ?: return
        var gesture = editor.gestureOf(target)
        val note = state.value.snapshot
        if (!redo && note != null) {
            // A stroke's home is saved after it: one step takes both. Read from the note, so after a restart too.
            val tied = homedBy(note, target)
            val written = note.strokes.filter { it.id in tied }.map { it.head.operationId }
            if (written.isNotEmpty()) gesture = editor.group(written + target)
        }
        do {
            if (!editor.stageHistory(redo)) return
            retry()
        } while (gesture != null && editor.historyTarget(redo)?.let(editor::gestureOf) == gesture)
    }

    // ---- Delivery, recovery and closure ----

    /** Delivers everything retained: the pending creation, a library task, then the open note's edits. */
    suspend fun retry() = session.work {
        session.update { it.copy(error = null) }
        drafts.submitCreation()
        if (session.note == null) session.current.libraryTask?.let(library::run)
        drafts.submitPending()
    }

    fun message(text: String) = editor.message(text)

    /** Clears a plain message. Never hides a save failure: while anything is unsaved the error stays. */
    fun dismissMessage() = session.update { if (it.unsaved) it else it.copy(error = null, libraryTask = null) }

    /**
     * Closes the open note durably. Unsaved work blocks this unless it was exported or the user
     * confirmed [discard]. If the durable close fails, drafts and the handle are kept, even after a
     * confirmed discard. Returns whether the note was closed.
     */
    suspend fun leave(discard: Boolean = false): Boolean {
        var closed = false
        session.update { it.copy(closing = true) }
        try {
            session.work {
                val current = session.current
                if (current.atRisk && !discard && !current.recoveryExported) return@work
                // The card comes from the durable snapshot only, never from drafts, and needs no extra FFI.
                val closing = current.snapshot
                val thumbnail = closing?.let { buildThumbnail(it, current.samples::get, geometry = geometryOf(it),
                    shifts = inkShown?.takeIf { shown -> shown.noteId == it.noteId }?.shifts.orEmpty()) }
                cancelSketch()
                session.closeNote()
                editor.forgetGestures()
                session.update {
                    it.copy(
                        snapshot = null,
                        samples = emptyMap(),
                        pending = emptyList(),
                        creation = null,
                        setAside = emptyList(),
                        error = null,
                        recoveryExported = false,
                    )
                }
                closed = true
                if (closing != null && thumbnail != null) library.storeThumbnail(closing.noteId, thumbnail)
                // A listing failure after this point reports an error, but the close already succeeded.
                session.reloadLibrary()
            }
            return closed
        } finally {
            session.update { it.copy(closing = false) }
        }
    }

    /** Destination write and close must finish successfully before closure is authorized. */
    suspend fun exportRecovery(write: (RecoveryData) -> Unit) = session.work { drafts.exportRecovery(write) }

    /**
     * The core's own `export_copy` of [noteId] into [path], for the Mac link. Silent (no busy flag, no user-facing error) and
     * serialized with every other core call on the worker, so it never runs on the pen's thread. The open note is exported
     * through its open handle, any other through a side handle. Returns the exported sequence, or null if it failed.
     */
    suspend fun exportCopy(noteId: String, path: String): Long? {
        var sequence: Long? = null
        session.background {
            val open = session.note?.takeIf { session.current.snapshot?.noteId == noteId }
            val handle = open ?: session.openSide(noteId)
            try {
                sequence = handle.export(path).exportedLocalSequence.toLong()
            } finally {
                if (open == null) session.closeSide()
            }
        }
        return sequence
    }

    // ---- File types: share, save a copy, import ----

    /**
     * A copy of [noteId] made by the core's own export, named `<Title>.snote` or `.scanvas` by the core's naming rule, for the
     * share sheet or a picked file. Null (with a plain-words problem on the banner) when it could not be made.
     */
    suspend fun stageDocument(noteId: String, staging: StagedFiles): StagedDocument? {
        var staged: StagedDocument? = null
        session.work {
            var file: File? = null
            try {
                val summary = session.library().listNotes().first { it.id == noteId }
                val name = documentFileName(summary.title, summary.kind)
                val copy = staging.newCopy(name).also { file = it }
                val open = session.note?.takeIf { session.current.snapshot?.noteId == noteId }
                val handle = open ?: session.openSide(noteId)
                try { handle.export(copy.absolutePath) } finally { if (open == null) session.closeSide() }
                staged = StagedDocument(copy, name, DocumentTypes.mimeFor(summary.kind))
            } catch (_: Exception) {
                file?.let(staging::discard)
                session.update { it.copy(error = "Couldn't make a copy of that note. Nothing was shared or saved. Try again.") }
            }
        }
        return staged
    }

    /**
     * Puts the document in [path] (the kind inside decides, never the name) into the library through the core's
     * install, which never replaces a document that is already there. Returns the new document's ID, or null with a
     * plain-words problem on the banner.
     */
    suspend fun importDocument(path: String): String? {
        var imported: String? = null
        session.work {
            try {
                imported = session.library().installCopy(path).id
                session.reloadLibrary()
            } catch (_: CoreException.IdCollision) {
                session.update { it.copy(error = "That document is already in your library, or was deleted here, so nothing was imported.") }
            } catch (_: CoreException.UnsupportedVersion) {
                session.update { it.copy(error = "That file was made by a different version of Syncr, so nothing was imported. Update Syncr on both devices and save a new copy.") }
            } catch (_: Exception) {
                session.update { it.copy(error = "That file isn't a Syncr note or canvas, or it is damaged. Nothing was imported.") }
            }
        }
        return imported
    }

    /** A plain-words problem for the banner, for failures outside the core (a file that could not be read or written). */
    fun showProblem(message: String) = session.update { it.copy(error = message) }

    /** Operation-set digests of [ids] (notes that are gone are left out). Silent, serialized on the worker. */
    suspend fun syncDigests(ids: List<String>): Map<String, dev.syncr.core.SyncDigest> {
        val out = HashMap<String, dev.syncr.core.SyncDigest>()
        session.background { for (id in ids) sync.digest(id)?.let { out[id] = it } }
        return out
    }

    /** Delta sync: the newest operation ID per author of [noteId] (author to ID); null when the note is gone. Silent, on the worker. */
    suspend fun syncHeads(noteId: String): Map<String, String>? {
        var heads: Map<String, String>? = null
        session.background { heads = sync.heads(noteId)?.associate { it.authorId to it.newestId } }
        return heads
    }

    /**
     * Delta sync: writes the operations a peer holding [base] lacks into [path], through the open handle or a side handle
     * like [exportCopy]. The exported sequence, or null when no delta should be sent (no common ground, not smaller than a copy).
     */
    suspend fun exportDelta(noteId: String, base: Map<String, String>, path: String): DeltaReceipt? {
        var delta: DeltaReceipt? = null
        session.background {
            val open = session.note?.takeIf { session.current.snapshot?.noteId == noteId }
            val handle = open ?: session.openSide(noteId)
            try {
                val receipt = handle.exportDelta(base.map { AuthorHead(it.key, it.value) }, path)
                if (receipt.anchored) delta = receipt
            } finally {
                if (open == null) session.closeSide()
            }
        }
        return delta
    }

    /** Delta sync: merges the Mac's delta for [noteId]. Waits a few seconds for the open note's own saves first, like [applyCopy]. */
    suspend fun applyDelta(noteId: String, path: String): AppliedCopy {
        awaitSaved()
        var result: Result<AppliedCopy> = Result.failure(IllegalStateException("not run"))
        session.background { result = runCatching { sync.applyDelta(noteId, path) }.recoverCatching { throw IllegalStateException(diagnostic(it)) } }
        return result.getOrThrow()
    }

    /**
     * A read-only copy of [noteId] for a view that is not the editor (the Tablet pad): the open note's own snapshot, or the closed
     * note read through a side handle that is closed again at once. Opens nothing for the editor and changes no state. Strokes the
     * caller already decoded are passed in [known] and not decoded again. Null when the phone has no such note. Silent, on the worker.
     */
    suspend fun peek(noteId: String, known: Map<String, dev.syncr.core.SampleChannels> = emptyMap()): NoteCopy? {
        var copy: NoteCopy? = null
        session.background {
            val now = session.current
            val open = session.note?.takeIf { now.snapshot?.noteId == noteId }
            if (open != null) {
                val snapshot = now.snapshot ?: return@background
                copy = NoteCopy(snapshot, now.samples, now.notes.firstOrNull { it.id == noteId }?.modifiedAtMs)
                return@background
            }
            val summary = session.library().listNotes().firstOrNull { it.id == noteId } ?: return@background
            val handle = session.openSide(noteId)
            try {
                val snapshot = handle.snapshot()
                val samples = buildMap {
                    for (stroke in snapshot.strokes) {
                        if (stroke.tombstone) continue
                        put(stroke.id, known[stroke.id] ?: core.decode(handle.samples(stroke.id)))
                    }
                }
                copy = NoteCopy(snapshot, samples, summary.modifiedAtMs)
            } finally {
                session.closeSide()
            }
        }
        return copy
    }

    /** Link v1: IDs of the notes this phone deleted: the Mac's copy of one is not asked for. */
    suspend fun trashIds(): List<String> {
        var ids = emptyList<String>()
        session.background { ids = session.library().goneNotes() }
        return ids
    }

    /**
     * Link v1: puts the Mac's copy of [noteId], staged at [path], into the library (installs, merges, or rebases when the
     * merge rejects operations). Waits a few seconds for the open note's own saves first; fails with a message, never
     * silently. The library and the open note's snapshot are read back when it succeeds.
     */
    suspend fun applyCopy(noteId: String, path: String): AppliedCopy {
        awaitSaved()
        var result: Result<AppliedCopy> = Result.failure(IllegalStateException("not run"))
        session.background { result = runCatching { sync.apply(noteId, path) }.recoverCatching { throw IllegalStateException(diagnostic(it)) } }
        return result.getOrThrow()
    }

    /** Waits a few seconds for the open note's own saves, so a merge from the Mac is not refused while they are on their way. */
    private suspend fun awaitSaved() { withTimeoutOrNull(SAVE_WAIT_MS) { state.first { !it.unsaved } } }

    /** The notes screen is gone for good: close the note it had open (unsaved work keeps it open). */
    fun screenGone() { appScope.launch { leave() } }

    /** Called only after screen closure; no note handle may be released here. */
    suspend fun releaseLibrary() = session.work {
        check(session.note == null && !session.current.unsaved)
        session.releaseLibrary()
    }

    companion object {
        private const val SAVE_WAIT_MS = 5_000L
        /** The cursor stays this long after the last letter, and the pen starts after it. */
        private const val CURSOR_LINGERS_MS = 500L
        private val appScope by lazy { CoroutineScope(SupervisorJob() + Dispatchers.Default) }
        @Volatile private var shared: NotesRepository? = null

        /**
         * The app's one repository, made once and kept for the app's life, with the Mac link on or off: the notes screen, the pad
         * and the link's sync all use it. Its library is read at once, since the link answers the Mac from that list.
         */
        fun get(context: Context): NotesRepository = shared ?: synchronized(this) {
            shared ?: context.applicationContext.let { app ->
                NotesRepository(File(app.filesDir, "syncr-library").absolutePath, thumbnailDir = File(app.cacheDir, "thumbnails"))
            }.also { made ->
                shared = made
                appScope.launch { made.loadLibrary() }
            }
        }
    }
}
