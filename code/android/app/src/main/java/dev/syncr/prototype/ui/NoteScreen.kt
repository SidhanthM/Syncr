package dev.syncr.prototype.ui

import androidx.compose.foundation.clickable
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.isImeVisible
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import android.os.SystemClock
import kotlinx.coroutines.delay
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.viewinterop.AndroidView
import dev.syncr.core.StandTo
import dev.syncr.core.Standing
import dev.syncr.core.Brush
import dev.syncr.core.BrushFamily
import dev.syncr.core.BrushSize
import dev.syncr.core.InkColour
import dev.syncr.prototype.notes.InkShown
import dev.syncr.prototype.notes.CardAction
import dev.syncr.prototype.notes.CardControl
import dev.syncr.prototype.notes.ReadyIds
import dev.syncr.prototype.link.android.LinkController
import dev.syncr.prototype.notes.Ink
import dev.syncr.prototype.notes.InkPreferencesStore
import dev.syncr.prototype.notes.InkTool
import dev.syncr.prototype.notes.strokeArgb
import dev.syncr.core.Oklch
import dev.syncr.prototype.notes.InkPreview
import dev.syncr.prototype.notes.CanvasCallbacks
import dev.syncr.prototype.notes.CanvasProps
import dev.syncr.prototype.notes.NoteCanvasView
import dev.syncr.prototype.notes.NotesState
import dev.syncr.prototype.notes.TapCommand
import dev.syncr.prototype.notes.inkColour
import dev.syncr.prototype.ui.theme.Motion
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr

/** Tool choice and floating-chrome visibility, hoisted so it survives leaving and reopening notes. */
data class ToolState(
    val brush: Brush = Brush(BrushFamily.PEN, BrushSize.MEDIUM, InkColour.INK),
    val eraser: Boolean = false,
    val lasso: Boolean = false,
    /** With [lasso]: the loop is the AI Lasso's. Every table that knows only the lasso still treats it as one. */
    val ai: Boolean = false,
    val barOpen: Boolean = false,
    val optionsOpen: Boolean = false,
    /** The Type tool: finger taps type. The pen tool fields keep the last pen tool, which the bubble returns to. */
    val typing: Boolean = false,
) {
    val aiLasso get() = lasso && ai
    val pen get() = !typing && !eraser && !lasso && brush.family == BrushFamily.PEN
    val highlighter get() = !typing && !eraser && !lasso && brush.family == BrushFamily.HIGHLIGHTER
    /** The pen went into (true) or came out of (false) its holster. */
    fun holster(inserted: Boolean) = copy(typing = inserted, optionsOpen = optionsOpen && !inserted)
    /** Whether [other] is the same tool (a bar or options change does not count). */
    fun sameTool(other: ToolState) = typing == other.typing && eraser == other.eraser && lasso == other.lasso && aiLasso == other.aiLasso &&
        brush.family == other.brush.family && brush.look == other.brush.look
    /** Folds the bar and its options back into the bubble. */
    fun folded() = copy(barOpen = false, optionsOpen = false)
}

/** What the note's chrome can ask for; the canvas itself talks to the repository directly. */
class NoteActions(
    val onTools: (ToolState) -> Unit,
    val onPaper: (NoteCanvasView) -> Unit,
    val onUndo: () -> Unit,
    val onRedo: () -> Unit,
    val onMore: () -> Unit,
)

/**
 * The note (design "Canvas, resting"): one continuous canvas, and at rest only your writing and the tool dot.
 * Once the page's masthead scrolls off, a sticky title band keeps the note's name in reach and steps aside while
 * writing ([TitleBand]); a banner only when something needs attention, and the selection's actions only while strokes are selected.
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
fun NoteScreen(vm: NotesViewModel, state: NotesState, dark: Boolean, tools: ToolState, actions: NoteActions,
    banner: @Composable () -> Unit, reading: Boolean = false, onReading: (Boolean) -> Unit = {}) {
    val snapshot = state.snapshot ?: return
    val editor = rememberEditorState(snapshot.noteId)
    var band by remember(snapshot.noteId) { mutableStateOf(TitleBand()) }
    var underTop by remember(snapshot.noteId) { mutableStateOf(false) }
    val bandBottom = with(LocalDensity.current) { (WindowInsets.statusBars.getTop(this) + TITLE_BAND_HEIGHT.toPx()) }
    // The keyboard or the text field opening sends the band away; it returns a beat after both are gone.
    val typingNow = editor.typingText || WindowInsets.isImeVisible
    LaunchedEffect(typingNow) {
        if (typingNow) band = band.typingOpened()
        else if (band.typing) band = band.typingClosed(SystemClock.uptimeMillis(), editor.view?.lastWriteY.underBand(bandBottom))
    }
    LaunchedEffect(band) {
        val wait = band.wakeInMs(SystemClock.uptimeMillis()) ?: return@LaunchedEffect
        delay(wait)
        band = band.tick(SystemClock.uptimeMillis())
    }
    var titleRow by remember(snapshot.noteId) { mutableStateOf<TitleRow?>(null) }
    val screen = CanvasCallbacks(
        onTitleRow = { right, middle, wordsEnd -> titleRow = if (right.isNaN()) null else TitleRow(right, middle, wordsEnd) },
        onInkShown = { id, gaps, feet, shifts -> vm.repository.inkShown = InkShown(id, gaps, shifts, feet) },
        onTitleVisible = { band = band.masthead(it) }, onContentUnderTop = { underTop = it },
        onScrolled = { dy -> if (dy > TitleBand.SCROLL_SLOP_PX) band = band.scrolledDown() else if (dy < -TitleBand.SCROLL_SLOP_PX) band = band.scrolledUp() },
        onPenContact = { down -> band = if (down) band.penDown() else band.penUp(SystemClock.uptimeMillis(), editor.view?.lastWriteY.underBand(bandBottom)) },
    )
    EditorShell(vm, state, dark, tools, actions, editor, screen, reading = reading, onReading = onReading,
        chrome = {
            StatusBarScrim(underTop && !band.visible, Modifier.align(Alignment.TopCenter))
            val bandPad by animateDpAsState(if (band.visible) TITLE_BAND_HEIGHT else 0.dp, Motion.fade(Syncr.reducedMotion), label = "title band space")
            Column(Modifier.align(Alignment.TopCenter).fillMaxWidth().safeDrawingPadding().padding(top = bandPad)
                .padding(horizontal = Space.l, vertical = Space.s), verticalArrangement = Arrangement.spacedBy(Space.s)) {
                banner()
            }
        },
        over = {
            val density = LocalDensity.current
            val statusBar = WindowInsets.statusBars.getTop(density)
            val half = with(density) { 14.dp.toPx() }
            if (!reading) Answers(vm, snapshot, editor, Modifier.align(Alignment.TopStart), row = titleRow, titled = true,
                shown = titleRow?.let { it.middle - half > statusBar } == true)
            StickyTitle(band, snapshot.title, snapshot.notebook ?: "Inbox", Modifier.align(Alignment.TopCenter),
                onRename = if (reading) null else ({ editor.renaming = true })) { band = band.statusTapped() }
        })
}

/** Height of the sticky title band below the status bar. */
internal val TITLE_BAND_HEIGHT = 52.dp

/** True when [this] (a screen y) lies under the band, where a sticky title would cover it. Unknown counts as clear. */
private fun Float?.underBand(bottom: Float) = this != null && this >= 0f && this < bottom

/**
 * The sticky title: the note's name in the display style and the quiet notebook line, on the desk colour under the status
 * bar. It comes and goes behind a soft front ([Motion.TITLE_MS]); while hidden, a tap on the status strip brings it back.
 */
@Composable
private fun StickyTitle(band: TitleBand, title: String, notebook: String, modifier: Modifier, onRename: (() -> Unit)?, onStatusTap: () -> Unit) {
    val c = Syncr.colors
    val reduced = Syncr.reducedMotion
    val progress = remember { Animatable(0f) }
    LaunchedEffect(band.visible, reduced) {
        val target = if (band.visible) 1f else 0f
        if (reduced) progress.snapTo(target) else progress.animateTo(target, Motion.linear(Motion.TITLE_MS))
    }
    val top = WindowInsets.statusBars.asPaddingValues().calculateTopPadding()
    if (band.visible || progress.value > 0f) {
        val shown = rememberDisplayTitle(title)
        Row(modifier.fillMaxWidth().dissolve { progress.value }.background(c.desk.copy(alpha = 0.94f)).padding(top = top)
            .height(top + TITLE_BAND_HEIGHT).padding(horizontal = Space.l),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Space.s)) {
            Column(Modifier.weight(1f).then(if (onRename == null) Modifier else Modifier.clickable(onClickLabel = "Rename the note", onClick = onRename))
                .semantics(mergeDescendants = true) { contentDescription = "$shown, in $notebook" }, verticalArrangement = Arrangement.Center) {
                Text(shown, style = Syncr.type.noteTitle, color = c.ink, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(notebook.uppercase(), style = Syncr.type.meta, color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
            LinkMark()
        }
    } else if (!band.titleOnScreen) {
        Box(modifier.fillMaxWidth().height(top).pointerInput(Unit) { detectTapGestures { onStatusTap() } }
            .semantics { contentDescription = "Show the note's title" })
    }
}

/** The canvas view, wired to the repository, the tool state and [editor]. [screen] holds what only this editor listens for. */
@Composable
internal fun NoteCanvas(vm: NotesViewModel, state: NotesState, dark: Boolean, tools: ToolState, actions: NoteActions,
    editor: EditorState, screen: CanvasCallbacks, reading: Boolean = false,
    /** Set for a canvas: the view is then unbounded (see the canvas editor). */
    canvasMode: dev.syncr.prototype.canvas.CanvasMode? = null) {
    val repo = vm.repository
    val context = LocalContext.current
    val gestures by remember(context) { AppPreferencesStore.state(context) }.collectAsState()
    val link = remember(context) { LinkController.get(context) }
    val inkPrefs by remember(context) { InkPreferencesStore.state(context) }.collectAsState()
    val mirror = link.mirror
    LaunchedEffect(tools.brush) { link.usePen(tools.brush) }
    val fanUi = remember { PenFanUi() }
    val sketch by repo.sketch.collectAsState()
    Box(Modifier.fillMaxSize()) {
    val c = Syncr.colors
    AndroidView(factory = { ctx -> NoteCanvasView(ctx).also { canvas ->
        if (canvasMode != null) canvas.attachCanvas(canvasMode)
        canvas.restoredViewport = vm.canvasViewport
        editor.view = canvas; actions.onPaper(canvas)
    } }, modifier = Modifier.fillMaxSize(),
        update = { canvas ->
            // The settings first: what a new one ends (read mode, a gesture in progress) is still reported to the old callbacks.
            canvas.props = CanvasProps(
                reading = reading, brush = tools.brush, eraser = tools.eraser, lasso = tools.lasso, aiLasso = tools.aiLasso, typing = tools.typing,
                chromeOpen = tools.barOpen, sideButtonErases = gestures.sideButton == SideButtonAction.ERASE,
                sideButtonFan = gestures.sideButton == SideButtonAction.FAN, doubleTapFit = gestures.doubleTapFit,
                palmMs = gestures.palmDelay.millis, lassoBox = inkPrefs.lassoBox, mirror = mirror)
            val looking = screen.copy(
                onViewportChanged = { id, mapping -> vm.canvasViewport = id to mapping },
                onTemporaryEraser = { editor.temporaryEraser = it },
                onFan = { event ->
                    fanUi.on(event)
                    // As from the bubble: another tool ends a typing session.
                    if (event is dev.syncr.prototype.notes.FanEvent.Closed) event.chosen?.let {
                        val next = tools.chosen(it, inkPrefs)
                        if (editor.typingText && !next.sameTool(tools)) editor.contentId = null
                        actions.onTools(next)
                    }
                },
                onError = repo::message,
                onContent = { if (editor.contentId == null) editor.contentId = it.id },
                onSketchPlayed = repo::sketchPlayed,
                onSelection = { editor.selected = it },
                onSelectionBox = { r, d, i -> editor.box = r; editor.dragging = d; editor.ink = i },
                onPasteOffer = { editor.paste = it },
                onAnswerHeld = { id, x, y -> editor.held = id to androidx.compose.ui.geometry.Offset(x, y) },
                onPill = { subject, box -> editor.pill = if (subject != null && box != null) subject to box else null },
                companionAuthor = repo::companionAuthor,
                onTouchStart = { if (tools.barOpen) actions.onTools(tools.folded()) },
            )
            // The one read-mode guard of the screen: the callbacks that edit are left empty. The repository refuses edits besides.
            canvas.callbacks = if (reading) looking else looking.copy(
                onStroke = { sheetId, channels, usedBrush ->
                    // A mirrored stroke is saved under the ID the Mac's preview already carries.
                    val preview = InkPreview(canvas.mirroredStrokeId ?: ReadyIds.next(), sheetId, channels, usedBrush)
                    if (repo.stageStroke(preview)) {
                        state.snapshot?.let { repo.wrote(it.noteId) { stroke(sheetId, channels, seconds()) } }
                        vm.run { repo.retry() }; preview
                    } else null
                },
                onMarks = { edit -> repo.stageMarks(edit).also { staged -> if (staged) vm.run { repo.retry() } } },
                onControl = { pressed(vm, editor, it, canvas.context) },
                onEndTyping = { editor.contentId = null },
                onStand = { id, to -> repo.state.value.snapshot?.noteId?.let { note -> vm.run { repo.standAnswer(note, id) { to } } } },
                onTap = { command ->
                    when (command) {
                        TapCommand.UNDO -> if (gestures.twoFingerUndo) { canvas.deselect(); vm.run { repo.history(false) } }
                        TapCommand.REDO -> { canvas.deselect(); vm.run { repo.history(true) } }
                        TapCommand.FIT -> Unit // already handled by the view
                    }
                },
                onTask = { block, line -> vm.run { try { repo.flipTask(block, line) } catch (e: Exception) { repo.message(e.message ?: "Could not change the box.") } } },
            )
            canvas.minimapColours = dev.syncr.prototype.canvas.MinimapColours(c.surface2.copy(alpha = 0.9f).toArgb(), c.lineStrong.toArgb(), c.muted.toArgb(), c.accent.toArgb())
            canvas.themeAccent = c.accent.toArgb()
            canvas.update(state, dark)
            canvas.play(sketch)
        })
    PenFanOverlay(fanUi, InkTool.of(inkPrefs.penLook).head())
    }
}

/** What a button on the page does, other than folding and the gutter ring (the view's own). */
private fun pressed(vm: NotesViewModel, editor: EditorState, control: CardControl, context: android.content.Context) {
    val repo = vm.repository
    val note = repo.state.value.snapshot ?: return
    when (control.action) {
        CardAction.DISMISS -> vm.run { repo.removeAnswer(note.noteId, control.id) }
        CardAction.REPLY -> editor.reply = control.id
        CardAction.QUIET -> vm.run { repo.setCompanionMode(dev.syncr.core.CompanionMode.WHEN_ASKED) }
        CardAction.STOP -> if (repo.asking.value?.let { control.id == it.key || control.id == it.reply } == true) repo.stopAnswer() else repo.stopSketch()
        CardAction.RENAME -> editor.renaming = true
        CardAction.FOLD -> vm.run { repo.standAnswer(note.noteId, control.id) { if (it is Standing.Folded) StandTo.InText else StandTo.Folded } }
        CardAction.ASK_AGAIN -> vm.run { dev.syncr.prototype.companion.SubscriptionClient.get(context).allow(); repo.askAgain() }
        CardAction.ASK, CardAction.MOVE -> Unit // the view's own
    }
}

/** The ring is a signal, so a highlighter's ring is stronger than its stroke (still translucent) to read against the surface. */
private const val RING_HIGHLIGHTER_ALPHA = 0.9f

/** The note's bubble: [ToolBubble] with the note's save state on its ring and the note's own Undo, Redo and More. */
@Composable
internal fun NoteBubble(state: NotesState, tools: ToolState, actions: NoteActions, temporaryEraser: Boolean, onType: () -> Unit) {
    val snapshot = state.snapshot ?: return
    val status = saveStatus(state)
    val canUndo = dev.syncr.prototype.notes.handwritingHistoryAvailable(snapshot, false) && !state.unsaved && !state.busy
    val canRedo = dev.syncr.prototype.notes.handwritingHistoryAvailable(snapshot, true) && !state.unsaved && !state.busy
    ToolBubble(tools, actions.onTools, BubbleHost(status.headline, status.ring.kind(), canUndo, canRedo, actions.onUndo, actions.onRedo, actions.onMore),
        temporaryEraser, onType)
}

/**
 * What a [ToolBubble] reports and does besides choosing tools: what its ring says ([headline], [ring]: a note's save state, the
 * pad's link), its Undo, Redo and More, and where it rests ([spot]).
 */
class BubbleHost(
    val headline: String, val ring: RingKind, val canUndo: Boolean, val canRedo: Boolean,
    val onUndo: () -> Unit, val onRedo: () -> Unit, val onMore: () -> Unit, val spot: BubbleSpot = BubbleSpot.Note,
)

/**
 * The draggable tool bubble and its bar, the same in a note and on the Tablet pad. Choosing a tool folds the bar; tapping the active
 * tool (or a long press) opens its options.
 */
@Composable
internal fun ToolBubble(tools: ToolState, onTools: (ToolState) -> Unit, host: BubbleHost, temporaryEraser: Boolean = false, onType: () -> Unit = {}) {
    val c = Syncr.colors
    val headline = host.headline
    val context = LocalContext.current
    fun choose(next: ToolState) = onTools(next.folded())
    val ink by remember(context) { InkPreferencesStore.state(context) }.collectAsState()
    val penTool = InkTool.of(ink.penLook)
    val activeTool = if (tools.highlighter) InkTool.HIGHLIGHTER else penTool
    // Every head keeps its own ink and size: choosing a tool puts that tool's remembered brush on the bar.
    fun options(family: BrushFamily) = onTools(tools.copy(eraser = false, lasso = false, typing = false,
        brush = ink.brushFor(if (family == BrushFamily.PEN) penTool else InkTool.HIGHLIGHTER), optionsOpen = true))
    var pickerOpen by remember { mutableStateOf(false) }
    LaunchedEffect(tools.optionsOpen) { if (!tools.optionsOpen) pickerOpen = false }
    LaunchedEffect(Unit) { val remembered = ink.brushFor(activeTool); if (remembered != tools.brush) onTools(tools.copy(brush = remembered)) }
    fun pickCustom(oklch: Oklch) {
        InkPreferencesStore.update(context) { it.withInk(activeTool, Ink.Custom(oklch)) }
        onTools(tools.copy(brush = tools.brush.copy(colour = InkColour.INK, customInk = oklch)))
    }
    val displayed = if (temporaryEraser) tools.copy(eraser = true, lasso = false, typing = false) else tools
    // The ring wears the tool's ink (a highlighter at its own alpha over the surface); tools without ink get the neutral line colour.
    val ringInk = if (displayed.eraser || displayed.lasso || displayed.typing) c.lineStrong
        else c.onChrome { inkColour(displayed.brush, it) }.let { if (displayed.brush.family == BrushFamily.HIGHLIGHTER) it.copy(alpha = RING_HIGHLIGHTER_ALPHA) else it }.compositeOver(c.surface2)
    FloatingChrome(open = tools.barOpen, optionsOpen = tools.optionsOpen && !displayed.eraser && !displayed.aiLasso,
        optionsAnchorDp = if (displayed.lasso && tools.optionsOpen) BarLayout.edges(LocalConfiguration.current.screenWidthDp.toFloat())[3].let { (it.start + it.endInclusive) / 2f } else null,
        spot = host.spot,
        description = bubbleDescription(displayed.brush, displayed.eraser, displayed.lasso, headline, displayed.typing, displayed.aiLasso), stateDescription = headline,
        onOpen = { onTools(tools.copy(barOpen = true, optionsOpen = false)) },
        ring = { BubbleRing(host.ring, ringInk) },
        glyph = { TemporaryEraserGlyph(tools, temporaryEraser) },
        bar = { drag, release -> NoteToolBar(displayed.brush, displayed.eraser, displayed.typing,
            canUndo = host.canUndo, canRedo = host.canRedo, penHead = penTool.head(),
            onPen = { if (tools.pen) onTools(tools.copy(optionsOpen = !tools.optionsOpen))
                else choose(tools.copy(eraser = false, lasso = false, typing = false, brush = ink.brushFor(penTool))) },
            onHighlighter = { if (tools.highlighter) onTools(tools.copy(optionsOpen = !tools.optionsOpen))
                else choose(tools.copy(eraser = false, lasso = false, typing = false, brush = ink.brushFor(InkTool.HIGHLIGHTER))) },
            onEraser = { choose(tools.copy(eraser = true, lasso = false, typing = false)) },
            onTyping = { choose(tools.copy(typing = true)); onType() },
            onUndo = host.onUndo, onRedo = host.onRedo, onMore = host.onMore,
            lasso = displayed.lasso, onLasso = {
                if (tools.lasso && !tools.ai && !tools.typing) onTools(tools.copy(optionsOpen = !tools.optionsOpen))
                else choose(tools.copy(lasso = true, ai = false, eraser = false, typing = false)) },
            aiLasso = displayed.aiLasso, onAiLasso = { choose(tools.copy(lasso = true, ai = true, eraser = false, typing = false)) },
            onPenOptions = { options(BrushFamily.PEN); pickerOpen = true },
            onHighlighterOptions = { options(BrushFamily.HIGHLIGHTER); pickerOpen = true },
            onDrag = drag, onRelease = release) },
        options = {
            if (displayed.lasso) LassoOptions(ink.lassoBox) { box -> InkPreferencesStore.update(context) { it.copy(lassoBox = box) } }
            else if (pickerOpen) InkPicker(ink.pickerStart(activeTool), ink.recentInks, (ink.inkFor(activeTool) as? Ink.Named)?.colour,
                onCommit = ::pickCustom,
                onNamed = { colour ->
                    InkPreferencesStore.update(context) { it.withInk(activeTool, Ink.Named(colour)) }
                    onTools(tools.copy(brush = tools.brush.copy(colour = colour, customInk = null)))
                }, onClose = { pickerOpen = false })
            else ToolOptions(tools.brush, penLook = ink.penLook, recentInks = ink.recentInks, onCustomInk = ::pickCustom,
                onPenLook = { look ->
                    InkPreferencesStore.update(context) { it.copy(penLook = look) }
                    onTools(tools.copy(brush = ink.brushFor(InkTool.of(look))))
                },
                onOpenPicker = { pickerOpen = true },
                onSize = { size ->
                    InkPreferencesStore.update(context) { it.withSize(activeTool, size) }
                    onTools(tools.copy(brush = tools.brush.copy(size = size)))
                },
                onColour = { colour ->
                    InkPreferencesStore.update(context) { it.withInk(activeTool, Ink.Named(colour)) }
                    onTools(tools.copy(brush = tools.brush.copy(colour = colour, customInk = null)))
                }) })
}

/**
 * The desk colour at 90% behind the status bar, so scrolled text never draws under the clock. It fades in on the
 * [Motion] fade only while [visible] (content sits beneath it). It takes no touches.
 */
@Composable
fun StatusBarScrim(visible: Boolean, modifier: Modifier = Modifier) {
    val alpha by animateFloatAsState(if (visible) 1f else 0f, Motion.fade(Syncr.reducedMotion), label = "status scrim")
    val top = WindowInsets.statusBars.asPaddingValues().calculateTopPadding()
    androidx.compose.foundation.layout.Box(modifier.fillMaxWidth().height(top).graphicsLayer { this.alpha = alpha }
        .background(Syncr.colors.paperDesk.copy(alpha = 0.9f)))
}
