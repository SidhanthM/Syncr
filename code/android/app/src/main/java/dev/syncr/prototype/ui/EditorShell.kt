package dev.syncr.prototype.ui

import android.graphics.RectF
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.Saver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import dev.syncr.prototype.notes.PillSubject
import dev.syncr.core.Brush
import dev.syncr.prototype.canvas.CanvasMode
import dev.syncr.prototype.notes.BackLadder
import dev.syncr.prototype.notes.BackState
import dev.syncr.prototype.notes.BackStep
import dev.syncr.prototype.notes.CanvasCallbacks
import dev.syncr.prototype.notes.NoteCanvasView
import dev.syncr.prototype.notes.NotesState
import dev.syncr.prototype.notes.SelectionTarget
import dev.syncr.prototype.notes.TextCommands
import dev.syncr.prototype.notes.TypingBar
import dev.syncr.prototype.ui.theme.Motion
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

/** What an open editor holds around its canvas view. All but the view starts again with each note. */
internal class EditorState(view: MutableState<NoteCanvasView?>, content: MutableState<String?>, reply: MutableState<String?>) {
    var view by view
    /** The content open: a text block's ID, "" for the document; null when nothing is. */
    var contentId by content
    /** A text field is open. */
    val typingText get() = contentId != null
    var selected by mutableIntStateOf(0)
    var box by mutableStateOf<RectF?>(null)
    var dragging by mutableStateOf(false)
    var ink by mutableStateOf<Brush?>(null)
    var styleOpen by mutableStateOf(false)
    var barShown by mutableStateOf(false)
    var paste by mutableStateOf<Pair<Float, Float>?>(null)
    var temporaryEraser by mutableStateOf(false)
    /** The answer being replied to. */
    var reply by reply
    /** The answer a finger is held on, and where in the view. */
    var held by mutableStateOf<Pair<String, androidx.compose.ui.geometry.Offset>?>(null)
    /** The title was touched. */
    var renaming by mutableStateOf(false)
    /** What is chosen on the page and where it is on screen, which the Ask pill sits by. */
    var pill by mutableStateOf<Pair<PillSubject, RectF>?>(null)
    /** Stores what is typed in the open field; false when it could not be. */
    var flush: (suspend () -> Boolean)? = null
}

@Composable
internal fun rememberEditorState(noteId: String): EditorState {
    val view = remember { mutableStateOf<NoteCanvasView?>(null) }
    // Saved with its note: after the app was killed, the first note opened must not take another note's open field.
    val ofNote = Saver<MutableState<String?>, List<String>>(
        save = { v -> v.value?.let { listOf(noteId, it) } },
        restore = { mutableStateOf(if (it[0] == noteId) it[1] else null) })
    val content = rememberSaveable(noteId, saver = ofNote) { mutableStateOf<String?>(null) }
    val reply = rememberSaveable(noteId, saver = ofNote) { mutableStateOf<String?>(null) }
    return remember(noteId) { EditorState(view, content, reply) }
}

/**
 * Shared by note and canvas editors: canvas view, selection actions, text field, bubble, Back rules and response. [chrome] is
 * over the canvas, under selection actions; [over] above them.
 */
@Composable
internal fun EditorShell(vm: NotesViewModel, state: NotesState, dark: Boolean, tools: ToolState,
    actions: NoteActions, editor: EditorState, screen: CanvasCallbacks = CanvasCallbacks(), canvasMode: CanvasMode? = null,
    reading: Boolean = false, onReading: (Boolean) -> Unit = {},
    chrome: @Composable BoxScope.() -> Unit, over: @Composable BoxScope.() -> Unit = {}) {
    val snapshot = state.snapshot ?: return
    LaunchedEffect(editor.selected) { if (editor.selected == 0) editor.styleOpen = false }
    // Read mode closes an open text field (the view has already let go of its gesture and selection).
    LaunchedEffect(reading) { if (reading) editor.contentId = null }
    Box(Modifier.fillMaxSize().background(Syncr.colors.paperDesk).imePadding()) {
        NoteCanvas(vm, state, dark, tools, actions, editor, screen, reading, canvasMode)
        chrome()
        val context = LocalContext.current
        val mayAsk = !reading && vm.repository.companionEnabled(snapshot)
        // Memoized across unrelated recompositions; a tap still reads the live selection afresh.
        val target = remember(mayAsk, editor.selected, editor.box, editor.dragging, editor.view) {
            if (mayAsk && editor.box != null && !editor.dragging) editor.view?.selectionTarget() else null
        }
        val askSelected = remember(vm, editor, context) {
            { draw: Boolean ->
                val view = editor.view
                val now = view?.selectionTarget()
                if (view != null && now != null) {
                    if (now is SelectionTarget.Drawing) { view.deselect(); editor.reply = now.id }
                    else view.subjectOf(now)?.let { ask(it, vm, editor, context, draw) }
                }
            }
        }
        val onAskSelection = remember(askSelected) { { askSelected(false) } }
        val onDrawSelection = remember(askSelected) { { askSelected(true) } }
        SelectionOverlay(editor.view, editor.box, editor.dragging, editor.ink, editor.styleOpen, { editor.styleOpen = it }, editor.paste,
            { editor.paste = null }, dark, onAsk = if (target != null) onAskSelection else null,
            onDraw = if (target != null && target !is SelectionTarget.Drawing) onDrawSelection else null)
        over()
        editor.held?.let { (id, at) ->
            AnswerMenu(snapshot, id, at, editor.view?.captionOf(id), replay = vm.repository::replaySketch,
                remove = if (editor.view?.isAside(id) == true) ({ vm.run { vm.repository.removeAnswer(snapshot.noteId, id) } }) else null) { editor.held = null }
        }
        if (mayAsk) editor.pill?.let { (subject, box) ->
            CompanionPill(box, onAsk = { ask(subject, vm, editor, context) }, onDraw = { ask(subject, vm, editor, context, draw = true) })
        }
        LaunchedEffect(editor.view) { vm.repository.asking.collect { editor.view?.stream(it) } }
        // Before a note on screen is closed for the Mac's delete: the pen lifts, and what is typed is stored.
        DisposableEffect(editor) {
            val settle: suspend () -> Unit = {
                withContext(Dispatchers.Main) {
                    while (editor.view?.penDown == true) delay(50)
                    editor.flush?.invoke()
                }
            }
            vm.repository.settleScreen = settle
            onDispose { if (vm.repository.settleScreen === settle) vm.repository.settleScreen = null }
        }
        // A box removed on another device: the field must not be built on it. One already open closes and keeps its words.
        val removed = TextCommands.removed(snapshot, editor.contentId?.ifEmpty { null })
        LaunchedEffect(removed) { if (removed) editor.contentId = null }
        if (reading) {
            androidx.compose.animation.AnimatedVisibility(true, Modifier.align(Alignment.BottomCenter).safeDrawingPadding().padding(bottom = Space.l),
                enter = Motion.fadeInOnly(Syncr.reducedMotion), exit = Motion.fadeOutOnly(Syncr.reducedMotion)) {
                ReadingPill(onEdit = { onReading(false) })
            }
        } else if (editor.typingText && !removed) {
            Box(Modifier.align(Alignment.BottomCenter).fillMaxWidth().safeDrawingPadding()) {
                key(snapshot.noteId, editor.contentId) {
                    MobileTextEditor(vm.repository, editor.contentId?.ifEmpty { null }, editor.view, vm::run,
                        onBarShown = { editor.barShown = it }, onFlusher = { editor.flush = it }) { editor.contentId = null }
                }
            }
        }
        // The bubble is back whenever the typing bar is away, even with the editing session alive; choosing another tool from it ends the session.
        val editing = editor.typingText
        if (!reading && TypingBar.bubbleVisible(editing, editor.barShown)) {
            val bubbleActions = remember(actions, tools, editing, editor) {
                NoteActions(onTools = { next -> if (editing && !next.sameTool(tools)) editor.contentId = null; actions.onTools(next) },
                    onPaper = actions.onPaper, onUndo = actions.onUndo, onRedo = actions.onRedo, onMore = actions.onMore)
            }
            NoteBubble(state, tools, bubbleActions, editor.temporaryEraser, onType = { editor.view?.startTyping() })
        }
        EditorInput(tools, actions, editor.view, editor.selected > 0, style = editor.styleOpen, onCloseStyle = { editor.styleOpen = false })
    }
    editor.reply?.let { id -> ReplyCompanion(vm, snapshot, id, editor.view) { editor.reply = null } }
    SketchDebugHooks(vm, editor.view)
    if (editor.renaming) RenameDialog(snapshot.title, onDismiss = { editor.renaming = false },
        onSave = { title -> editor.renaming = false; vm.run { vm.repository.rename(title) } })
}

/** Pen and Back rules for the whole editor, field open or not: holster listener and Back rungs above the keyboard. */
@Composable
private fun EditorInput(tools: ToolState, actions: NoteActions, view: NoteCanvasView?, selection: Boolean,
    style: Boolean = false, onCloseStyle: () -> Unit = {}) {
    PenHolsterEffect { inserted -> actions.onTools(tools.holster(inserted)) }

    val step = BackLadder.next(BackState(style = style, selection = selection, tools = tools.barOpen || tools.optionsOpen))
    BackHandler(enabled = step != BackStep.LEAVE) {
        when (step) {
            BackStep.CLOSE_STYLE -> onCloseStyle()
            BackStep.DESELECT -> view?.deselect()
            BackStep.FOLD_TOOLS -> actions.onTools(tools.folded())
            else -> Unit
        }
    }
}
