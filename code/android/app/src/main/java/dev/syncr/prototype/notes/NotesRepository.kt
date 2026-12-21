package dev.syncr.prototype.notes

import android.content.Context
import dev.syncr.core.AuthorHead
import dev.syncr.core.CommandBody
import dev.syncr.core.CompanionBody
import dev.syncr.core.CoreException
import dev.syncr.core.CreateNoteRequest
import dev.syncr.core.NoteKind
import dev.syncr.core.NoteSummary
import dev.syncr.core.documentFileName
import dev.syncr.prototype.files.DocumentTypes
import dev.syncr.prototype.files.StagedDocument
import dev.syncr.prototype.files.StagedFiles
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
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
    now: () -> Long = System::currentTimeMillis,
    private val id: () -> String = ReadyIds::next,
) {
    private val session = CoreSession(root, core, io)
    private val editor = OpenNoteEditor(session, core, id)
    private val drafts = DraftQueue(session, core, editor, id)
    private val library = LibraryOperations(session, core, thumbnailDir, now)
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
        library.purgeExpired()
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

    /** The core refuses while any note uses the name; the UI explains that before asking. */
    suspend fun deleteNotebook(name: String) = session.work {
        session.library().deleteNotebook(name)
        session.reloadLibrary()
    }

    suspend fun renameNotebook(oldName: String, newName: String) =
        startTask(LibraryTask.RenameNotebook(oldName, newName))

    suspend fun moveNote(noteId: String, notebook: String?) =
        startTask(LibraryTask.EditNote(noteId, id(), NoteChange.Move(notebook)))

    suspend fun renameNote(noteId: String, title: String) =
        startTask(LibraryTask.EditNote(noteId, id(), NoteChange.Rename(title)))

    suspend fun archiveNote(noteId: String, archived: Boolean) =
        startTask(LibraryTask.EditNote(noteId, id(), NoteChange.Archive(archived)))

    /** No dialog: the note goes to Recently deleted and the library offers Undo. */
    suspend fun deleteNote(noteId: String) = startTask(LibraryTask.DeleteNote(noteId))

    suspend fun restoreNote(noteId: String) = startTask(LibraryTask.RestoreNote(noteId))

    /** Caller confirms first: this is permanent. */
    suspend fun purgeNote(noteId: String) = startTask(LibraryTask.PurgeNote(noteId))

    /** "Undo" on the snackbar: restore the note that was just deleted. */
    suspend fun undoDelete() {
        val noteId = state.value.recentlyDeleted ?: return
        session.update { it.copy(recentlyDeleted = null) }
        restoreNote(noteId)
    }

    fun dismissDeleted() = session.update { it.copy(recentlyDeleted = null) }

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

    /** Opens [noteId], unless it has fixed pages: then nothing opens and [NotesState.refused] says so (nothing is changed or deleted). */
    suspend fun open(noteId: String) = session.work {
        check(session.note == null && !session.current.unsaved)
        session.update { it.copy(refused = null) }
        session.openNote(noteId)
        val snapshot = checkNotNull(session.note).snapshot()
        if (OpenPage.hasFixedPages(snapshot)) {
            session.closeNote()
            session.update { it.copy(refused = RefusedNote(noteId, snapshot.title)) }
            return@work
        }
        editor.refresh()
    }

    fun dismissRefused() = session.update { it.copy(refused = null) }

    /** The refused note's Delete button: it goes to Recently deleted like any note, and the library offers Undo. */
    suspend fun deleteRefused() {
        val id = state.value.refused?.noteId ?: return
        dismissRefused()
        deleteNote(id)
    }

    /**
     * Every note in the library whose pages are not one open page, read through a side handle each (the library does not list pages).
     * Silent, on the worker; empty while a note is open or anything is unsaved. Deletes nothing.
     */
    suspend fun notesWithFixedPages(): List<NoteSummary> {
        var found = emptyList<NoteSummary>()
        session.background {
            if (session.note != null || session.current.unsaved) return@background
            try {
                found = session.current.notes.filter { it.kind == NoteKind.NOTE && OpenPage.hasFixedPages(session.openSide(it.id).snapshot()) }
            } finally { session.closeSide() }
        }
        return found
    }

    /** Moves [noteIds] to Recently deleted, once the owner has confirmed the list; restorable there. Stops at the first failure (Retry repeats it). */
    suspend fun deleteNotes(noteIds: List<String>) {
        for (id in noteIds) {
            deleteNote(id)
            if (state.value.libraryTask != null) return
        }
        dismissDeleted() // an Undo for only the last of several would mislead
    }

    /** Retains the complete measured stroke before any asynchronous codec or submit. */
    fun stageStroke(preview: InkPreview): Boolean = editor.stageStroke(preview)

    fun stageErase(ids: Set<String>): Boolean = stageMarks(MarkEdit.Delete(ids))

    /** Stages one atomic Marks command for a whole selection or eraser gesture. */
    fun stageMarks(edit: MarkEdit): Boolean = editor.stageMarks(edit).also { staged ->
        // A sketch that has just been edited is no longer replayed over it.
        val replaying = playing.value?.replayOf
        if (staged && replaying != null && replaying in edit.sketches) playing.value = null
    }

    fun textDraft(blockId: String? = null, place: FreePlace? = null): TextDraft = TextCommands.draft(requireNotNull(state.value.snapshot), blockId, place)

    suspend fun saveText(draft: TextDraft, text: String) {
        if (editor.stageContent(draft.noteId) { TextCommands.save(it, draft, text, id) }) retry()
        check(!state.value.unsaved) { state.value.error ?: "Text is queued but not yet saved. Retry saving from the note." }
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

    /** The owner's tap, written by whoever wrote the note: the companion's own stay on its history, as on the Mac. */
    suspend fun setResponseState(noteId: String, itemId: String, head: String, value: dev.syncr.core.MarginState) {
        val companion = companionAuthor()
        val theirs = state.value.snapshot?.companionItems?.firstOrNull { it.id == itemId }?.authorId == companion
        if (editor.stageContent(noteId, agent = theirs) { TextCommands.state(it, itemId, head, value, id) }) retry()
        check(!state.value.unsaved) { state.value.error ?: "Response change is queued but not yet saved." }
    }

    /**
     * Saves an answered ask under its passage. With no passage (a note without words) the question itself becomes the
     * note's next paragraph and the answer goes under it.
     */
    suspend fun saveAsk(draft: TextDraft, span: dev.syncr.prototype.companion.PhoneCompanion.Span?, question: String,
        answer: String) {
        val asked = question.trim().ifEmpty { dev.syncr.prototype.companion.PhoneCompanion.DEFAULT_QUESTION }
        var d = draft
        var start = span?.start ?: 0; var end = span?.end ?: 0
        if (span == null) {
            val text = d.text.trimEnd().let { if (it.isEmpty()) asked else it + "\n\n" + asked }
            saveText(d, text)
            d = textDraft(d.blockId)
            start = text.length - asked.length; end = text.length
        }
        check(answer.isNotBlank()) { "The answer was empty. Nothing was saved." }
        if (editor.stageContent(d.noteId) { TextCommands.ask(it, d, start, end, asked, answer, id).command }) retry()
        check(!state.value.unsaved) { state.value.error ?: "The answer is queued but not yet saved." }
    }

    /** Saves an answered reply at the end of its thread. */
    suspend fun saveReply(noteId: String, threadId: String, question: String, answer: String) {
        check(answer.isNotBlank()) { "The answer was empty. Nothing was saved." }
        if (editor.stageContent(noteId) { TextCommands.reply(it, threadId, question.trim(), answer, id) }) retry()
        check(!state.value.unsaved) { state.value.error ?: "The reply is queued but not yet saved." }
    }

    suspend fun saveExplanation(draft: TextDraft, start: Int, end: Int, answer: String) {
        if (editor.stageContent(draft.noteId) { TextCommands.explanation(it, draft, start, end, answer, id) }) retry()
        check(!state.value.unsaved) { state.value.error ?: "Response is queued but not yet saved." }
    }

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
        val current = snap.companionSettings?.settings
            ?: dev.syncr.core.CompanionSettings("", dev.syncr.core.CompanionMode.WHEN_ASKED, false, "staff-engineer", dev.syncr.core.InkColour.INK)
        val next = current.copy(mode = mode)
        val head = snap.companionSettings?.head?.operationId ?: snap.sheets.firstOrNull()?.creationOperationId ?: return
        if (editor.stageContent(snap.noteId) {
            dev.syncr.core.Command(id(), listOf(head), dev.syncr.core.CommandBody.SetCompanionSettings(next, dev.syncr.core.Base.Operation(head)))
        }) retry()
        check(!state.value.unsaved) { state.value.error ?: "The companion setting is queued but not yet saved." }
    }

    /**
     * Asks about [span] of [draft] with the answer arriving on the page: [source] reports the words so far and returns the
     * whole answer, which is then stored under the passage as any ask is. A stop or a failure leaves nothing in the note.
     */
    suspend fun askInPlace(draft: TextDraft, span: dev.syncr.prototype.companion.PhoneCompanion.Span, question: String,
        source: suspend (onText: (String) -> Unit) -> String) = coroutineScope {
        if (!companionEnabled()) { message("Companion is off for this note."); return@coroutineScope }
        cancelAsk()
        val live = LiveAsk(id(), draft.noteId, requireNotNull(draft.blockId), draft.text.substring(span.start, span.end), span.start, question)
        askRun = coroutineContext.job
        asked.value = live
        try {
            val words = source { soFar -> asked.update { if (it?.key == live.key) it.copy(answer = soFar) else it } }.trim()
            check(words.isNotBlank()) { "The answer was empty. Nothing was saved." }
            state.first { (!it.unsaved && !it.busy) || it.error != null }
            check(state.value.snapshot?.noteId == live.noteId) { "The note was closed before the answer arrived. Nothing was saved." }
            val fresh = textDraft(live.blockId)
            val start = checkNotNull(nearest(fresh.text, live.passage, live.start)) { "The passage changed while the answer was being written. Nothing was saved." }
            if (editor.stageContent(live.noteId) { TextCommands.ask(it, fresh, start, start + live.passage.length, question, words, id, live.key).command }) {
                retry()
                check(!state.value.unsaved) { state.value.error ?: "The answer is queued but not yet saved." }
            } else message("The answer was not kept: this note is in read mode.")
        } catch (e: CancellationException) { throw e }
        catch (e: Exception) { message(e.message ?: "The request did not complete. Nothing was saved.") }
        finally { asked.update { if (it?.key == live.key) null else it } }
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

    private class SketchRun(val key: String, val job: Job, val again: suspend (String) -> Unit,
        val played: CompletableDeferred<Unit> = CompletableDeferred()) {
        /** A redirect came too late: said once the sketch is in the note. */
        @Volatile var tooLate = false
    }

    private val playing = MutableStateFlow<PlayingSketch?>(null)
    /** What the companion's pen is playing on the open note. */
    val sketch: StateFlow<PlayingSketch?> = playing
    @Volatile private var run: SketchRun? = null

    /**
     * Draws one sketch. [source] hands over the ink item's bytes as they arrive and returns when the stream ended whole;
     * the pen plays the strokes as they are made; once the item is whole and has been played ([sketchPlayed]) it is
     * stored by one companion command. A cancel or a failure leaves nothing in the note. When the core refuses the item,
     * [inWords] answers instead, with the pen still waiting at the passage. [again] starts this sketch over with what
     * the owner typed under Change… ([redirectSketch]).
     */
    suspend fun drawSketch(target: SketchTarget, source: suspend (feed: (ByteArray) -> Unit) -> Unit, inWords: suspend (String) -> Unit = {},
        again: suspend (String) -> Unit = {}) = coroutineScope {
        if (!companionEnabled()) { message("Companion is off for this note."); return@coroutineScope }
        cancelSketch()
        InkDraft(target, id(), id(), kotlin.random.Random.nextInt().toUInt(), core::decode).use { draft ->
            val mine = SketchRun(draft.key, coroutineContext.job, again)
            run = mine
            playing.value = draft.sketch
            fun publish() = playing.update { if (it?.key == draft.key) draft.sketch.copy(held = it.held) else it }
            suspend fun released() { playing.first { it?.key != draft.key || !it.held } }
            try {
                try {
                    withContext(Dispatchers.Default) {
                        source { bytes -> draft.feed(bytes); publish() }
                        draft.finish()
                        publish()
                    }
                } catch (refused: InkRefused) {
                    playing.update { if (it?.key == draft.key)
                        PlayingSketch(draft.key, target.noteId, it.anchor, slot = it.slot, held = it.held, refused = true) else it }
                    released()
                    inWords(refused.reason)
                    return@use
                }
                mine.played.await()
                // One step against holdSketch, so the redirect field is never open over a sketch being stored.
                do { released(); state.first { !it.unsaved && !it.busy } }
                while (playing.getAndUpdate { if (it == null || it.held) it else it.copy(storing = true) }?.held == true)
                if (editor.stageContent(target.noteId, agent = true) { SketchCommands.keep(it, draft, id) }) {
                    retry()
                    state.first { !it.unsaved || it.error != null } // the pen's strokes stay on screen until the note holds them or saving fails
                    if (mine.tooLate && !state.value.unsaved) message("The sketch was already saved.")
                } else message("The sketch was not kept: this note is in read mode.")
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) {
                released() // the open redirect field keeps what was typed; the failure is said once it closes
                message(e.message ?: "The sketch did not complete. Nothing was saved.")
            }
            finally {
                playing.update { if (it?.key == draft.key) null else it }
                if (run === mine) run = null
            }
        }
    }

    /** The pen has played everything of [key]. */
    fun sketchPlayed(key: String) {
        val live = run
        if (live?.key == key) live.played.complete(Unit) else playing.update { if (it?.key == key) null else it }
    }

    /** Opens or closes the redirect field over the sketch being drawn: while open nothing draws and nothing is stored. */
    fun holdSketch(held: Boolean) = playing.update { if (it != null && it.replayOf == null && !it.storing) it.copy(held = held) else it }

    /** Drops the sketch being drawn, strokes and all, and asks for a new one of the same thing with [instruction]. */
    suspend fun redirectSketch(instruction: String) {
        val live = run ?: return
        // Not said now: a message would end the wait for the save, and could cover its failure.
        if (playing.value?.storing == true) { live.tooLate = true; return }
        cancelSketch()
        live.again(instruction)
    }

    /** The owner's Stop. Nothing once the sketch is being stored: cancelling then could leave its command unsaved. */
    fun stopSketch() { if (playing.value?.storing != true) cancelSketch() }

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
        val strokes = SketchCommands.replay(body, sheetId, decode = core::decode)
        if (strokes.isEmpty()) return
        val first = strokes.first().ink.channels
        playing.value = PlayingSketch(id(), note.noteId, first.x.first() to first.y.first(), strokes, body.captions,
            complete = true, replayOf = sketchId,
            frame = runCatching { org.json.JSONObject(body.itemJson).getString("frame") }.getOrDefault(""))
    }

    /** Removes a sketch as one undoable step. */
    suspend fun removeSketch(noteId: String, sketchId: String) {
        if (playing.value?.replayOf == sketchId) playing.value = null
        try {
            if (editor.stageContent(noteId) { SketchCommands.remove(it, sketchId, id) }) retry()
        } catch (e: IllegalArgumentException) { message(e.message ?: "The sketch was not removed.") }
    }

    /** Converts a parametric sketch into editable owner strokes at [place], in one undoable step. */
    suspend fun explodeSketch(noteId: String, sketchId: String, place: Pt = 0f to 0f) {
        if (playing.value?.replayOf == sketchId) playing.value = null
        try {
            if (editor.stageContent(noteId) { SketchCommands.explode(it, sketchId, place, id) }) retry()
        } catch (e: IllegalArgumentException) { message(e.message ?: "The sketch could not be exploded.") }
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
        val gesture = editor.historyTarget(redo)?.let(editor::gestureOf)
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
                if (current.unsaved && !discard && !current.recoveryExported) return@work
                // The card comes from the durable snapshot only, never from drafts, and needs no extra FFI.
                val closing = current.snapshot
                val thumbnail = closing?.let { buildThumbnail(it, current.samples::get, geometry = geometryOf(it)) }
                cancelSketch()
                session.closeNote()
                editor.forgetGestures()
                session.update {
                    it.copy(
                        snapshot = null,
                        samples = emptyMap(),
                        pending = emptyList(),
                        creation = null,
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
                session.update { it.copy(error = "Couldn't make a copy of that note. Nothing was shared or saved.") }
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
                session.update { it.copy(error = "That document is already in your library (or in Recently deleted), so nothing was imported.") }
            } catch (_: CoreException.UnsupportedVersion) {
                session.update { it.copy(error = "That document was made by an older or newer Syncr that this app can't read. Nothing was imported.") }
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
    suspend fun exportDelta(noteId: String, base: Map<String, String>, path: String): Long? {
        var sequence: Long? = null
        session.background {
            val open = session.note?.takeIf { session.current.snapshot?.noteId == noteId }
            val handle = open ?: session.openSide(noteId)
            try {
                val receipt = handle.exportDelta(base.map { AuthorHead(it.key, it.value) }, path)
                if (receipt.anchored) sequence = receipt.exportedLocalSequence.toLong()
            } finally {
                if (open == null) session.closeSide()
            }
        }
        return sequence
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

    /** Link v1: IDs in Recently deleted, read from the core. */
    suspend fun trashIds(): List<String> {
        var ids = emptyList<String>()
        session.background { ids = session.library().listDeletedNotes().map { it.id } }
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
