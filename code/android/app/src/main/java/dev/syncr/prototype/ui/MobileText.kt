package dev.syncr.prototype.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.Alignment
import androidx.compose.runtime.collectAsState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.unit.dp
import dev.syncr.core.*
import dev.syncr.prototype.companion.PhoneCompanion
import dev.syncr.prototype.editor.*
import dev.syncr.prototype.notes.*
import androidx.compose.ui.graphics.graphicsLayer
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/**
 * When typed text is stored. A throttle, not a debounce (which stores nothing until a pause): first key at once, then at most
 * per [MIN_GAP_MS], none waiting over [MAX_WAIT_MS].
 */
internal object TypingThrottle {
    private val numbers by lazy { dev.syncr.core.typingThrottle() }
    val MIN_GAP_MS: Long get() = numbers.minGapMs.toLong()
    val MAX_WAIT_MS: Long get() = numbers.maxWaitMs.toLong()

    /**
     * How long to wait before storing, at [now]. [dirtySince] is when the oldest unsaved keystroke arrived and
     * [lastStore] when the text was last stored (0 for never); all in the same millisecond clock.
     */
    fun delayMs(now: Long, dirtySince: Long, lastStore: Long): Long {
        val gap = lastStore + MIN_GAP_MS - now
        val cap = dirtySince + MAX_WAIT_MS - now
        return maxOf(0L, minOf(gap, cap))
    }
}

/** Saves which text the field is on, not the words: re-read from the note, so rotation brings no stale text or false conflict. */
internal fun draftSaver(repo: NotesRepository) = listSaver<TextDraft, String>(
    save = { listOf(it.noteId, it.blockId.orEmpty()) + (it.place?.let { p -> listOf(p.sheetId, p.x.toString(), p.y.toString(), p.width.toString(), p.blockId) } ?: emptyList()) },
    restore = { v ->
        val place = if (v.size >= 7) FreePlace(v[2], v[3].toFloat(), v[4].toFloat(), v[5].toFloat(), v[6]) else null
        // Null (start again) when another note is open now or the text is gone.
        runCatching { repo.state.value.snapshot?.takeIf { s -> s.noteId == v[0] }?.let { repo.textDraft(v[1].ifEmpty { null }, place) } }.getOrNull()
    })

/**
 * Typing on the page: the field is in [canvas]; this holds what's around it. Stored on a throttle ([TypingThrottle]) and at
 * end, never over a newer synced revision (typed text stays; Copy my text / Reload).
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun MobileTextEditor(repo: NotesRepository, block: String?, canvas: NoteCanvasView?,
    /** Runs the last save in a scope that outlives this composition (the view model's). */
    afterwards: (suspend () -> Unit) -> Unit, onBarShown: (Boolean) -> Unit = {},
    /** Hears how to store what is typed, for the Ask pill, and null when this editor goes. */
    onFlusher: ((suspend () -> Boolean)?) -> Unit = {}, dismiss: () -> Unit) {
    val context = LocalContext.current
    val initial = rememberSaveable(saver = remember(repo) { draftSaver(repo) }) { repo.textDraft(block, canvas?.takeFreePlace()) }
    var draft by remember { mutableStateOf(initial) }
    var state by remember { mutableStateOf(TextSel(initial.text, 0)) }
    // The caret comes back after a turn of the phone; until then -1, and the tap that opened the field says where it goes.
    var caret by rememberSaveable { mutableIntStateOf(-1) }
    val caretBefore = remember { caret }
    var canUndo by remember { mutableStateOf(false) }
    var canRedo by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf("") }
    var conflict by remember { mutableStateOf(false) }
    // Saved: the ask sheet comes back after a turn of the phone, on the passage as the note holds it now.
    var asking by rememberSaveable { mutableStateOf(false) }
    var passage by remember { mutableStateOf(initial.takeIf { asking }) }
    var askFrom by rememberSaveable { mutableIntStateOf(0) }
    var askTo by rememberSaveable { mutableIntStateOf(0) }
    var tick by remember { mutableIntStateOf(0) }
    var wikiClosed by remember { mutableStateOf<Int?>(null) }
    val menu = remember { SlashMenu() }
    // [0]: this editor is over. The canvas has one field for all text boxes, so from then on another's words may be in it.
    val over = remember { booleanArrayOf(false) }
    val saving = lastSaves
    val scope = rememberCoroutineScope()
    val notes by repo.state.collectAsState()

    /** Stores what is typed as a splice of the draft when it differs. False when it could not be stored. */
    suspend fun store(typed: String): Boolean = saving.withLock {
        if (conflict) return@withLock false
        // The field as it is now that it is this save's turn, as the one before may have changed it; [typed] once this editor is over.
        val text = (if (over[0]) null else canvas?.typedText()) ?: typed
        val t0 = System.nanoTime(); var t1 = t0; var t2 = t0
        try {
            repo.settle()
            t1 = System.nanoTime()
            // What is stored now: the same words under a newer head is only this editor's own last save arriving; other
            // words are another device's edit, which this one must never overwrite.
            val current = repo.textDraft(draft.blockId, draft.place)
            if (current.text == draft.text) draft = current
            else { conflict = true; error = "changed"; return@withLock false }
            if (text == draft.text) return@withLock true
            // The tap's own new last line, with nothing typed on it, is not an edit.
            if (canvas?.startedOnNewLine == true && text == draft.text + "\n") return@withLock true
            try { repo.saveText(draft, text) }
            catch (e: CancellationException) { throw e }
            catch (e: IllegalStateException) { repo.settle() } // staged but not delivered yet: delivery goes on in the background
            repo.wrote(draft.noteId) { typed(draft.text, text, seconds()) }
            t2 = System.nanoTime()
            draft = repo.textDraft(draft.blockId, draft.place)
            if (draft.text != text) { error = "Could not save. Your text is still here."; return@withLock false }
            error = ""
            dev.syncr.prototype.link.TextTrace.commit()
            dev.syncr.prototype.link.TextTrace.store((t1 - t0) / 1000, (t2 - t1) / 1000, (System.nanoTime() - t0) / 1000)
            true
        } catch (e: CancellationException) { throw e }
        catch (e: IllegalArgumentException) { conflict = TextCommands.isConflict(e.message); error = e.message.orEmpty(); false }
        catch (e: Exception) { error = e.message ?: "Could not save. Your text is still here."; false }
    }
    suspend fun flush(): Boolean = store(canvas?.typedText() ?: draft.text)
    SideEffect { onFlusher(::flush) }
    DisposableEffect(Unit) { onDispose { onFlusher(null) } }

    SideEffect { canvas?.setTextEditingEnabled(!asking) }
    DisposableEffect(canvas, initial.noteId) {
        canvas?.beginTextEditing(initial, initial.text, caretBefore.takeIf { it >= 0 }) { next, undo, redo ->
            if (next.text != state.text) dev.syncr.prototype.link.TextTrace.key()
            state = next; canUndo = undo; canRedo = redo; caret = next.end
        }
        val lifecycle = (context as? androidx.lifecycle.LifecycleOwner)?.lifecycle
        val observer = androidx.lifecycle.LifecycleEventObserver { _, event -> if (event == androidx.lifecycle.Lifecycle.Event.ON_STOP) scope.launch { flush() } }
        lifecycle?.addObserver(observer)
        onDispose {
            lifecycle?.removeObserver(observer)
            over[0] = true
            // The note is closing or editing ended elsewhere: store what is typed, outside this composition's scope.
            val addedLine = canvas?.startedOnNewLine == true
            // Reading view closes the field before this runs, and a closed field has no words to store.
            val last = canvas?.endTextEditing()
            if (last != null && !conflict) afterwards { storeLast(repo, saving, { draft }, last, addedLine) { copyText(context, it) } }
            else if (last != null && last != draft.text) keepWords(repo, draft, last) { copyText(context, it) }
        }
    }
    // After rotation the last save may be in flight: re-read once it lands and apply what was typed meanwhile.
    LaunchedEffect(canvas) {
        if (canvas == null) return@LaunchedEffect
        saving.withLock {
            repo.settle()
            val fresh = runCatching { repo.textDraft(draft.blockId, draft.place) }.getOrNull() ?: return@withLock
            val typed = canvas.currentText()
            if (fresh.text != draft.text) {
                // At the end of the older text, which may have been too short for the place it had.
                if (typed.text == draft.text) canvas.resetText(fresh.text, if (typed.end == typed.text.length) maxOf(caretBefore, typed.end) else typed.end)
                else {
                    // Undo goes back to what was saved last, not to the older text this field began with.
                    canvas.resetText(fresh.text)
                    canvas.applyText(TextCommands.rebased(draft.text, typed, fresh.text))
                }
            }
            draft = fresh
        }
    }
    EditorDebugHooks(repo, canvas, initial.noteId) { draft }
    // The Mac removed the box this field is on: it closes, and closing keeps the unsaved words.
    // Read from the repository: a box just made can be in [draft] a frame before the collected [notes] has it.
    val removed = notes.snapshot != null && repo.state.value.snapshot?.let { it.noteId == initial.noteId && TextCommands.removed(it, draft.blockId) } == true
    LaunchedEffect(removed) { if (removed) dismiss() }
    // [0] is when the oldest unsaved keystroke arrived and [1] when the text was last stored; a keystroke restarts the effect
    // below but not these, so the deadline stays where it was and a long burst is still stored every ~150 ms.
    val clock = remember { longArrayOf(0L, 0L) }
    LaunchedEffect(state.text) {
        if (!conflict && state.text != draft.text) {
            val now = android.os.SystemClock.uptimeMillis()
            if (clock[0] == 0L) clock[0] = now
            delay(TypingThrottle.delayMs(now, clock[0], clock[1]))
            // The next keystroke restarts this effect; a save already begun must still finish.
            withContext(NonCancellable) { clock[0] = 0L; clock[1] = android.os.SystemClock.uptimeMillis(); flush() }
        }
    }

    // What the caret is in: a slash token, or a `[[` link.
    val slash = remember(tick, state) { menu.update(state) }
    val wiki = remember(state) { if (state.caret) Wiki.token(state.text, state.start)?.takeIf { it.start != wikiClosed } else null }
    val titles = remember(notes.notes, wiki) { if (wiki == null) emptyList() else Wiki.matches(wiki.query, notes.notes.filter { it.id != initial.noteId }.map { it.title }) }
    val rows = when { slash != null -> slashRows(slash.rows); wiki != null -> titles.map { PanelRow("[[", it, "") }; else -> emptyList() }
    val selected = slash?.selected ?: 0

    fun startAsk(sketch: Boolean = false) {
        scope.launch {
            if (!flush()) return@launch
            val saved = repo.textDraft(draft.blockId, draft.place)
            if (!sketch) { passage = saved; askFrom = state.lo; askTo = state.hi; asking = true; return@launch }
            // /sketch draws at once: there is nothing to type.
            val view = canvas ?: return@launch
            val title = repo.state.value.snapshot?.title.orEmpty()
            val span = PhoneCompanion.passage(saved.text, state.lo, state.hi)
            afterwards { sketchOnPage(repo, context, view, title, saved, span, "") }
            dismiss()
        }
    }
    fun pick(index: Int) {
        val live = canvas?.currentText() ?: return
        // Rows come from the text as it is now, not from the last frame the panel drew.
        val liveSlash = if (live.caret) Slash.token(live.text, live.start) else null
        val liveWiki = if (live.caret) Wiki.token(live.text, live.start) else null
        if (liveSlash != null) {
            val command = Slash.matches(liveSlash.query).getOrNull(index) ?: return
            val now = java.time.LocalTime.now()
            val result = Slash.run(live, liveSlash, command, java.time.LocalDate.now().toString(), "%02d:%02d".format(now.hour, now.minute))
            canvas.applyText(result.edit)
            when (result.action) { SlashAction.ASK -> startAsk(); SlashAction.SKETCH -> startAsk(sketch = true); else -> Unit }
        } else if (liveWiki != null) {
            val others = notes.notes.filter { it.id != initial.noteId }.map { it.title }
            Wiki.matches(liveWiki.query, others).getOrNull(index)?.let { canvas.applyText(Wiki.complete(live, liveWiki, it)) }
        }
    }
    fun apply(next: (TextSel) -> TextSel) { canvas?.let { it.applyText(next(it.currentText())) } }
    fun openSlash() {
        val live = canvas?.currentText() ?: return
        val lead = if (live.lo > 0 && !live.text[live.lo - 1].isWhitespace()) " /" else "/"
        canvas.applyText(TextSel(live.text.substring(0, live.lo) + lead + live.text.substring(live.hi), live.lo + lead.length))
    }
    fun finish() { scope.launch { if (flush()) dismiss() } }

    // The typing bar shows only with the soft or a hardware keyboard and moves with it; text is stored when the keyboard goes.
    val imeVisible = WindowInsets.isImeVisible
    val imeBottom = WindowInsets.ime.getBottom(androidx.compose.ui.platform.LocalDensity.current)
    var imeMax by remember { mutableIntStateOf(0) }
    if (imeBottom > imeMax) imeMax = imeBottom
    val configuration = androidx.compose.ui.platform.LocalConfiguration.current
    val softOnly = remember { softKeyboardOnly(context) }
    val hardware = !softOnly && configuration.keyboard != android.content.res.Configuration.KEYBOARD_NOKEYS &&
        configuration.hardKeyboardHidden == android.content.res.Configuration.HARDKEYBOARDHIDDEN_NO
    val barShown = TypingBar.visible(true, imeVisible, hardware)
    val reportBar by rememberUpdatedState(onBarShown)
    LaunchedEffect(barShown) { reportBar(barShown) }
    DisposableEffect(Unit) { onDispose { reportBar(false) } }
    val lift = TypingBar.lift(imeBottom, imeMax, hardware)
    var wasVisible by remember { mutableStateOf(false) }
    LaunchedEffect(imeVisible) {
        if (TypingBar.flushOnHide(wasVisible, imeVisible, true) && !conflict) flush()
        wasVisible = imeVisible
    }
    SideEffect { if (!barShown) canvas?.setTextInset(0) }
    fun hideKeyboard() { canvas?.hideKeyboard(); scope.launch { if (!conflict) flush() } }

    // Back: menu, then keyboard, then editing session (stored); the note stays open.
    val back = BackLadder.next(BackState(menu = rows.isNotEmpty() && !asking, keyboard = imeVisible, editing = true))
    androidx.activity.compose.BackHandler(enabled = !asking) {
        when (back) {
            BackStep.CLOSE_MENU -> if (slash != null) { menu.escape(); tick++ } else if (wiki != null) wikiClosed = wiki.start
            BackStep.HIDE_KEYBOARD -> hideKeyboard()
            else -> if (conflict) dismiss() else finish()
        }
    }

    // Undo and Redo take the newest thing, typed or done to an answer.
    fun newest(redo: Boolean) {
        val typed = canvas?.typingHistory()
        val change = if (redo) repo.answers.redo(initial.noteId, typed) else repo.answers.undo(initial.noteId, typed)
        if (change != null) scope.launch { change() } else if (redo) canvas?.redoText() else canvas?.undoText()
    }
    val formatOn = { f: Typing.Format -> Typing.active(state, f) }
    val buttons = listOf(
        ToolButton(PenArtData.UNDO, "Undo", enabled = canUndo || repo.answers.canUndo(initial.noteId)) { newest(redo = false) },
        ToolButton(PenArtData.REDO, "Redo", enabled = canRedo || repo.answers.canRedo(initial.noteId)) { newest(redo = true) },
        ToolButton(PenArtData.SLASH, "Slash commands") { openSlash() },
        ToolButton(PenArtData.HEADING, "Heading") { apply(Typing::cycleHeading) },
        ToolButton(PenArtData.BOLD, "Bold", on = formatOn(Typing.Format.BOLD)) { apply { Typing.toggle(it, Typing.Format.BOLD) } },
        ToolButton(PenArtData.ITALIC, "Italic", on = formatOn(Typing.Format.ITALIC)) { apply { Typing.toggle(it, Typing.Format.ITALIC) } },
        ToolButton(PenArtData.BULLETS, "Bulleted list") { apply(Typing::toggleBullet) },
        ToolButton(PenArtData.TODO, "To-do") { apply(Typing::toggleTask) },
        ToolButton(PenArtData.OUTDENT, "Outdent") { apply { Typing.tab(it, outdent = true) } },
        ToolButton(PenArtData.INDENT, "Indent") { apply { Typing.tab(it, outdent = false) } },
        ToolButton(PenArtData.AILASSO, "Ask Syncr") { startAsk() },
        // With no soft keyboard up the bar is there for a hardware one, and this ends the typing that holds it.
        ToolButton(PenArtData.HIDEKEYS, "Hide keyboard") { if (imeVisible) hideKeyboard() else finish() },
    )
    val c = Syncr.colors
    Column(Modifier.fillMaxWidth().onSizeChanged { if (barShown) canvas?.setTextInset(it.height) }) {
        if (conflict) Row(Modifier.fillMaxWidth().background(c.attentionSoft).padding(horizontal = Space.l), verticalAlignment = Alignment.CenterVertically) {
            Text("This text changed on another device. Yours is still here.", style = Syncr.type.caption, color = c.ink, modifier = Modifier.weight(1f).padding(vertical = Space.s))
            TextAction("Copy my text", { copyText(context, canvas?.currentText()?.text.orEmpty()) })
            TextAction("Reload", {
                scope.launch {
                    val fresh = runCatching { repo.textDraft(draft.blockId, draft.place) }.getOrElse { dismiss(); return@launch }
                    draft = fresh; conflict = false; error = ""; canvas?.resetText(fresh.text)
                }
            })
        } else if (error.isNotEmpty()) Text(error, style = Syncr.type.caption, color = c.attention, modifier = Modifier.fillMaxWidth().background(c.attentionSoft).padding(horizontal = Space.l, vertical = Space.s))
        // The bar is drawn only while the keyboard is up; during its rise and fall it moves with it, never ahead or behind.
        if (barShown) Column(Modifier.graphicsLayer { translationY = size.height * (1f - lift) }) {
            EditorPanel(rows.isNotEmpty() && !asking, rows, selected, grouped = slash != null && slash.token.query.isEmpty(), onPick = ::pick)
            EditorToolbar(buttons)
        }
    }
    if (asking) passage?.let { saved ->
        val span = remember(saved) { PhoneCompanion.passage(saved.text, askFrom, askTo) }
        AskSheet(repo, span?.let { saved.text.substring(it.start, it.end) }, reply = false, companionOn = repo.companionEnabled(), dismiss = { asking = false }) { question ->
            asking = false
            val view = canvas ?: return@AskSheet
            val title = repo.state.value.snapshot?.title.orEmpty()
            // The answer comes on the page: the typing session ends, so the field never lies over it.
            afterwards { askOnPage(repo, context, view, title, saved, span, question) }
            dismiss()
        }
    }
}

/** One save at a time, across the field a turn of the phone ends and the one it makes. */
private val lastSaves = Mutex()

/** Words that cannot be stored over another device's change: put on the clipboard, and said, so they are never only on a closed field. */
private fun keepWords(repo: NotesRepository, draft: TextDraft, text: String, copy: (String) -> Unit) {
    copy(text)
    val removed = repo.state.value.snapshot?.let { TextCommands.removed(it, draft.blockId) } == true
    repo.message((if (removed) "This text was removed on another device, so your last words were not saved."
        else "This text changed on another device, so your last words were not saved over it.") + " They are on your clipboard.")
}

/** Waits for the repository to finish with what is already staged: it takes one edit at a time. */
private suspend fun NotesRepository.settle() { withTimeoutOrNull(5000) { state.first { !it.unsaved && !it.busy } } }

/**
 * Stores the session's last words after composition is gone: no Compose state, failures on the banner. [draft] is read after
 * running saves. Never over another device's newer words.
 */
internal suspend fun storeLast(repo: NotesRepository, saving: Mutex, draft: () -> TextDraft, text: String, addedLine: Boolean,
    copy: (String) -> Unit) = saving.withLock {
    try {
        repo.settle()
        val mine = draft()
        // The tap's own new last line, with nothing typed on it, is not an edit.
        if (text == mine.text || (addedLine && text == mine.text + "\n") || repo.state.value.snapshot?.noteId != mine.noteId) return@withLock
        if (repo.state.value.snapshot?.let { TextCommands.removed(it, mine.blockId) } == true) return@withLock keepWords(repo, mine, text, copy)
        val current = repo.textDraft(mine.blockId, mine.place)
        if (current.text == text) return@withLock
        if (current.text != mine.text) keepWords(repo, mine, text, copy)
        else repo.saveText(current, text)
    } catch (e: CancellationException) { throw e }
    catch (e: Exception) { repo.message(e.message ?: "The last words typed could not be saved.") }
}
