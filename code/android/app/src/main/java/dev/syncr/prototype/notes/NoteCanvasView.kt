package dev.syncr.prototype.notes

import android.content.Context
import android.graphics.Canvas
import android.graphics.DashPathEffect
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.view.accessibility.AccessibilityNodeProvider
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.PointerIcon
import android.view.VelocityTracker
import android.view.ViewConfiguration
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.OverScroller
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import dev.syncr.prototype.canvas.CanvasMode
import dev.syncr.prototype.canvas.UnitRect
import dev.syncr.core.NoteSnapshot
import dev.syncr.core.companionAnswers
import dev.syncr.core.Standing
import dev.syncr.core.Affine
import dev.syncr.core.Brush
import dev.syncr.core.CompanionBody
import dev.syncr.core.MarginState
import dev.syncr.prototype.link.InkMirror
import dev.syncr.prototype.ui.TITLE_BAND_HEIGHT
import dev.syncr.prototype.canvas.MinimapColours
import dev.syncr.prototype.ui.theme.PaperPalette
import kotlin.math.hypot
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.async
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * One continuous note canvas. Fingers navigate; the pen draws, erases or lassos. New ink freezes the
 * canvas mapping at pen-down and goes on the note's first sheet;
 * existing ink keeps its sheet-local samples. AndroidX Ink strokes are disposable caches: canonical samples and sheet origins come from
 * the core, and new samples go out through [CanvasCallbacks.onStroke].
 *
 * This view routes input and draws; the screen sets it with [props] and [callbacks]. The work is in its collaborators:
 * [CanvasScene] (what to show), [CanvasViewport] and [PanZoomTracker] (navigation), [PenCapture] (pen gestures),
 * [CanvasSelection], [DryInkLayer] (rendering cache), [WetInkBridge] (front-buffer wet ink), [CanvasTyping] (typing on the
 * page), [CanvasStylus] (the pen's button and hover) and [ScrollBarView] (a note's scrollbar).
 */
class NoteCanvasView(context: Context) : FrameLayout(context) {
    /** What the view reports to the screen and asks of it. Set it after [props], so what a new setting ends is still reported to the old ones. */
    var callbacks = CanvasCallbacks()

    /** The tool and the settings. */
    var props = CanvasProps()
        set(value) {
            val before = field
            if (value == before) return
            field = value
            if (!value.sideButtonErases) stylus.setTemporaryEraser(false)
            if (!value.sideButtonFan) stylus.closeFan(null)
            if (value.reading && !before.reading) { cancelGesture(); selection.clear(); stylus.closeFan(null); if (typer.input.active) endTextEditing() }
            if (value.lasso != before.lasso || value.aiLasso != before.aiLasso || value.eraser != before.eraser || value.typing != before.typing) forgetChosen()
            if (value.reading != before.reading || value.lassoBox != before.lassoBox) invalidate()
        }

    internal var textSnapshot: dev.syncr.core.NoteSnapshot? = null
        private set

    private var titleDisplay: TitleDisplay? = null

    private val typer = CanvasTyping(this)
    private val stylus = CanvasStylus(context, { props }, { callbacks })

    /** Starts typing in block [draft] (see [CanvasTyping.begin]). */
    internal fun beginTextEditing(draft: TextDraft, value: String, caret: Int?, state: (dev.syncr.prototype.editor.TextSel, Boolean, Boolean) -> Unit) = typer.begin(draft, value, caret, state)
    internal val startedOnNewLine get() = typer.startedOnNewLine
    internal fun applyText(next: dev.syncr.prototype.editor.TextSel, step: Boolean = true) = typer.input.apply(next, step)
    internal fun currentText() = typer.input.current()
    /** What the open field holds; null when none is open. */
    internal fun typedText(): String? = if (typer.input.active) typer.input.current().text else null
    /** The open field's own steps, to order them against the changes to answers. */
    internal fun typingHistory() = typer.input.history
    internal fun undoText() = typer.input.undo()
    internal fun redoText() = typer.input.redo()
    internal fun resetText(value: String, caret: Int = value.length) = typer.input.reset(value, caret)
    internal fun setTextInset(px: Int) { typer.input.bottomInset = px }
    /** Puts the keyboard away; the field, its caret and the editing session stay. */
    internal fun hideKeyboard() = typer.input.hideKeyboard()
    internal fun takeFreePlace(): FreePlace? = typer.takeFreePlace()
    /** The Type tool: typing starts where the caret was last, or on a new line at the end of the document. */
    fun startTyping() = typer.start()
    /** Closes the field and gives what it held: null when it was already closed, which is not the same as empty. */
    fun endTextEditing(): String? = typedText().also { typer.end() }
    fun setTextEditingEnabled(enabled: Boolean) = typer.input.setEnabled(enabled)

    /** The text layer shows the note as it is, leaving out the words of [editing], which the field above it shows. */
    internal fun showText(editing: String?) {
        textSnapshot?.let { text.show(it, contentDark, editing, shownTitle(), sketches = sketchRooms(), folded = folded, live = asking, rows = shownRows(), syncr = syncr, ink = scene.inkBoxes()) }
    }

    private val answerRows = AnswerRows()
    /** The companion's author in the open note: what it wrote by itself offers "Only when I ask". */
    private var syncr: String? = null

    /** The rows that show; all of them while TalkBack explores, which has no tap to bring one back. */
    private fun shownRows(): Set<String>? = answerRows.shown.takeUnless {
        (context.getSystemService(Context.ACCESSIBILITY_SERVICE) as android.view.accessibility.AccessibilityManager).isTouchExplorationEnabled
    }

    /** A tap on an answer brings its buttons. */
    private fun showRow(id: String) {
        answerRows.tapped(id)
        sketches.rows = shownRows()
        showText(typer.editingBlock)
        invalidate()
    }

    private var asking: LiveAsk? = null
    /** More of an answer arrived while the pen was down: it is laid out once the pen lifts. */
    private var askHeld = false
    /** An ask just begun, to be brought into view if its thread is in the margin. */
    private var askToReveal: String? = null

    /** The answer arriving on the page. Nothing of it is laid out or drawn while the owner's pen is down. */
    internal fun stream(ask: LiveAsk?) {
        if (ask == (arriving ?: asking)) return
        if (ask != null && ask.key == arriving?.key) { arriving = ask; return }
        // The first words wait while the waiting pen's line runs into them.
        val first = ask != null && ask.stopped == null && ask.key == asking?.key && asking?.answer?.isBlank() == true &&
            ask.answer.isNotBlank() && !reducedMotion
        arriving = ask.takeIf { first }
        if (!first) { take(ask); return }
        waitView.arrive()
        postDelayed({ arriving?.takeIf { it.key == ask?.key }?.let { arriving = null; take(it) } }, dev.syncr.core.waitHopMs().toLong())
    }

    private var arriving: LiveAsk? = null

    private fun take(ask: LiveAsk?) {
        if (ask != null && ask.key != asking?.key) askToReveal = ask.key
        asking = ask
        if (activePointer != -1) askHeld = true else showText(typer.editingBlock)
    }

    private fun releaseAsk() {
        if (!askHeld) return
        askHeld = false
        showText(typer.editingBlock)
    }

    /** Scrolls across to a new thread in the margin, which the page at its fit does not show. */
    private fun revealAsk() {
        val stop = text.controls().firstOrNull { it.action == CardAction.STOP } ?: return
        val m = viewport.mapping ?: return
        askToReveal = null
        // The card stands to the right of Stop.
        val right = m.toScreen(stop.x - stop.w / 2 + NoteTextSceneBuilder.MARGIN_CARD_WIDTH, stop.y).first
        if (canvasMode == null && right > width) viewport.navigate(width - right, 0f, 1f, 0f, 0f)
    }

    private var foldedOf: Pair<NoteSnapshot?, Set<String>> = null to emptySet()
    /** The parts of the answers the note stores as folded, on both devices. */
    private val folded: Set<String> get() {
        val note = textSnapshot
        if (note !== foldedOf.first) foldedOf = note to note?.companionItems?.let(::companionAnswers).orEmpty()
            .filter { it.stand is Standing.Folded }.flatMap { it.words + it.drawings }.toSet()
        return foldedOf.second
    }

    private fun controls(): List<CardControl> = text.controls() + sketches.controls + listOfNotNull(ringControl())

    private fun controlAt(sx: Float, sy: Float): CardControl? {
        val m = viewport.mapping ?: return null
        val (x, y) = m.toSheet(sx, sy)
        val control = CardControl.hit(controls(), x, y, 24f * density / m.scale) ?: return null
        // A button's reach ends where the owner's own words begin: a tap on those always goes to them.
        val onWords = control.away(x, y) > 0f && text.lines().any { y >= it.top && y < it.bottom } && x >= MacMetrics.TEXT_X
        return control.takeUnless { onWords }
    }

    fun captionOf(id: String): String? = sketches.captionOf(id)

    private fun drawingAt(sx: Float, sy: Float): String? = viewport.mapping?.toSheet(sx, sy)?.let { (x, y) -> sketches.answerAt(x, y) }

    private fun press(control: CardControl) {
        if (control.action == CardAction.MOVE) {
            viewport.mapping?.toScreen(control.x, control.y)?.let { (x, y) -> callbacks.onAnswerHeld(control.id, x, y) }
            return
        }
        if (control.action == CardAction.ASK) {
            forgetChosen()
            chosen = ring()?.let { (passage, box) -> Chosen(passage, box, crop = if (passage == null) prepare(box) else null) }
            invalidate()
            return
        }
        callbacks.onControl(control)
        if (control.action == CardAction.FOLD) showRow(control.id)
    }

    private val nodes = ControlNodes(this, { controls().filterNot { it.quiet } + loops() }, spot = { c -> viewport.mapping?.toScreen(c.x, c.y) },
        hold = { c -> (c.action != CardAction.ASK && c.action != CardAction.RENAME && c.action != CardAction.STOP).also {
            if (it) viewport.mapping?.toScreen(c.x, c.y)?.let { (x, y) -> callbacks.onAnswerHeld(c.id, x, y) }
        } }, more = { named(it) }) { control ->
        (!props.reading || control.action == CardAction.FOLD).also { if (it) press(control) }
    }

    override fun getAccessibilityNodeProvider(): AccessibilityNodeProvider = nodes

    private fun updateDrags() {
        drags.painter = dev.syncr.prototype.notes.TextPainter(contentDark)
        drags.paper = dev.syncr.prototype.ui.theme.PaperPalette.paper(contentDark)
        drags.accent = themeAccent
        drags.show(text.answers(), text.drops())
    }

    /** Takes [box] in the hand at a point of the view; the page gets room beside it while it is held. */
    private fun lift(box: AnswerBox, sx: Float, sy: Float, loop: Boolean): Boolean {
        if (!drags.lift(box, sx, sy)) return false
        fromLoop = loop
        fingerMode = FingerMode.DRAG
        tapCandidate = false
        dragHome = viewport.mapping?.tx ?: 0f
        refreshGeometry()
        return true
    }

    /** Lets the answer go, or with [keep] false puts it back. */
    private fun endDrag(keep: Boolean) {
        var moved = true
        if (keep) drags.release(held = { box ->
            moved = false
            val m = viewport.mapping
            // Held and let go: what else can be done with it. A tap on the loop brings the answer into view.
            if (!fromLoop) tapStart?.let { callbacks.onAnswerHeld(box.id, it.first, it.second) }
            else if (m != null) viewport.scrollTo(width / 2f - (box.x + box.width / 2) * m.scale, m.ty)
        }, drop = { box, to -> callbacks.onStand(box.id, to) }) else drags.cancel()
        refreshGeometry()
        if (moved) viewport.mapping?.let { viewport.scrollTo(dragHome, it.ty) }
        fingerMode = FingerMode.NONE
        invalidate()
    }

    /** Whether [id] is a dragged answer, which can only be removed from its menu. */
    fun isAside(id: String): Boolean = drags.answers.any { it.id == id && it.aside }

    /** The loops of the handles, as controls for TalkBack. */
    private fun loops(): List<CardControl> = drags.loops().map { (box, at) -> CardControl(box.id, CardAction.MOVE, at.first, at.second) }

    /** What can be done with a control's answer by a gesture, by name. */
    private fun named(control: CardControl): List<Pair<String, () -> Unit>> {
        val box = drags.answers.firstOrNull { it.id == control.id }
            ?.takeIf { control.action == CardAction.REPLY || control.action == CardAction.FOLD || control.action == CardAction.DISMISS || control.action == CardAction.MOVE }
            ?: return emptyList()
        val words = textSnapshot?.let { heldAnswer(it, box.id)?.words }.orEmpty()
        val out = ArrayList<Pair<String, () -> Unit>>()
        if (words.isNotEmpty()) out += "Copy" to { dev.syncr.prototype.ui.copyText(context, words) }
        if (!props.reading) {
            for ((name, left) in listOf("Move to the left side" to true, "Move to the right side" to false))
                out += name to { drags.beside(box, left)?.let { callbacks.onStand(box.id, it) }; Unit }
            if (box.aside) out += "Put back in the text" to { callbacks.onStand(box.id, dev.syncr.core.StandTo.InText) }
        }
        return out
    }

    /** The waiting line: of an ask whose answer has not begun, or of a drawing alone before its first stroke. */
    private fun updateWait() {
        val playing = sketches.playingSketch?.takeIf { it.noteId == textSnapshot?.noteId && it.replayOf == null && !it.storing && it.strokes.isEmpty() }
        val next = text.waiting()?.copy(decision = playing?.brief) ?: playing?.takeIf { !it.waits && it.room?.answer == null }?.let { pen ->
            val decision = if (pen.refused) "Answering in words" else pen.brief
            val marked = pen.marked
            if (marked != null) Wait(pen.key, listOf(dev.syncr.core.SketchRect(marked.left, marked.top, marked.width, marked.height)), true,
                marked.left, marked.bottom + WaitView.TEXT + 24f, marked.width, decision)
            else pen.room?.let { text.sketchPlaces()[it.id] }?.let { (x, y) ->
                Wait(pen.key, listOf(dev.syncr.core.SketchRect(x, y - 60f, pen.underline, 60f)), false, x, y + WaitView.TEXT, pen.underline, decision)
            }
        }
        waitView.still = reducedMotion
        waitView.ink = dev.syncr.prototype.notes.TextPainter(contentDark).colour(Tok.INK)
        waitView.paper = dev.syncr.prototype.ui.theme.PaperPalette.paper(contentDark)
        waitView.accent = themeAccent
        waitView.show(next)
        waitView.invalidate()
    }

    /** The room under paragraphs: the stored sketches', and the one being drawn. */
    private fun sketchRooms(): List<SketchRoom> {
        val stored = scene.sketchRooms()
        return stored + listOfNotNull(sketches.room()?.takeIf { live -> stored.none { it.id == live.id } })
    }

    /** Sketches follow their text: their live anchor places update directly from the page layout. */
    private fun followText() {
        // Ink moves in the same frame as the words it belongs to.
        scene.inkShifts = text.inkShifts()
        val extras = text.extras()
        textSnapshot?.noteId?.let { if (extras != null) callbacks.onInkShown(it, extras.first, text.inkFeet(), scene.inkShifts) }
        // Words and room change together in the field too.
        if (extras != null && extras.second == typedText()) typer.input.follow(dev.syncr.prototype.editor.EditorExtras(extras.first, text.inkCovered()))
        val places = text.sketchPlaces()
        post(::updateWait)
        post(::updateDrags)
        sketches.joined = text.joinedDrawings()
        sketches.hiddenDrawings = text.foldedDrawings()
        sketches.follow(places)
        if (places == scene.sketchPlaces) return
        scene.sketchPlaces = places
        sketches.show(textSnapshot)
    }

    /** Transient viewport retained by the ViewModel across Activity recreation, never note data. */
    var restoredViewport: Pair<String, SheetMapping>? = null

    /** The ID the mirrored stroke in progress will be saved under, valid while [CanvasCallbacks.onStroke] runs; null if it is not mirrored. */
    var mirroredStrokeId: String? = null
        private set

    private var titleRow: Triple<Float, Float, Float>? = null
    /** Screen px the control at the right end of the title's row takes, and a line to show under the title in place of its meta. */
    private var controlWidth = 0f
    private var titleNotice: String? = null
    private var controlUnits = 0f
    /** The title's words at full length, in canvas units. */
    private var titleWords: Pair<String, Float>? = null

    fun titleRoom(width: Float, notice: String?) {
        if (width == controlWidth && notice == titleNotice) return
        controlWidth = width; titleNotice = notice
        controlUnits = controlUnitsAt(viewport.mapping?.scale)
        showText(typer.editingBlock)
        invalidate()
    }

    private fun controlUnitsAt(scale: Float?) = if (scale == null || controlWidth == 0f) 0f else kotlin.math.ceil(controlWidth / scale / 40f) * 40f
    private fun shownTitle() = titleDisplay?.let { it.copy(meta = titleNotice ?: it.meta, taken = controlUnits) }

    private fun titleWidth(words: String): Float = titleWords?.takeIf { it.first == words }?.second ?: run {
        val attr = Attr(size = MacMetrics.PHONE_TITLE_SIZE, weight = 600, kern = -0.03f)
        val width = AndroidShaper().shape(words + "x", listOf(Run(0, words.length, attr), Run(words.length, words.length + 1, Attr())), NO_WRAP)
            .flatMap { it.segments }.lastOrNull { it.start == words.length }?.x ?: 0f
        titleWords = words to width
        width
    }

    /** The title's row on screen, told to the screen when it moves. */
    private fun followTitle(m: SheetMapping) {
        val units = controlUnitsAt(m.scale)
        // Zoomed: the title is cut again for the control's size at this zoom.
        if (units != controlUnits) { controlUnits = units; post { showText(typer.editingBlock) } }
        val document = textSnapshot?.textBlocks?.firstOrNull { it.role == dev.syncr.core.TextRole.DOCUMENT && !it.tombstone }
        val words = titleDisplay?.text
        val middle = 56f + MacMetrics.lineHeight(MacMetrics.PHONE_TITLE_SIZE) / 2f
        val next = if (document == null || words.isNullOrEmpty()) null else {
            val (right, y) = m.toScreen(MacMetrics.TEXT_X + maxOf(200f, document.width - 200f), middle)
            // Half a button (14 dp) must fit between the row's middle and the text below.
            if (right > width + 1f || (MacMetrics.TEXT_Y - middle) * m.scale < 14f * density) null
            else Triple(right, y, m.toScreen(MacMetrics.TEXT_X + titleWidth(words), middle).first)
        }
        if (next == titleRow) return
        titleRow = next
        post { callbacks.onTitleRow(next?.first ?: Float.NaN, next?.second ?: Float.NaN, next?.third ?: Float.NaN) }
    }
    private var titleVisible = true
    private var underTop = false
    private var lastTy = Float.NaN
    private var penTouching = false
    /** The pen is on the glass. */
    val penDown get() = penTouching
    /** Screen y of the last pen contact or typing tap: where the writer's attention was, for the title band to keep clear. */
    var lastWriteY = -1f
        private set
    private fun penContact(down: Boolean) { if (penTouching != down) { penTouching = down; callbacks.onPenContact(down) } }
    private var chromeAtDown = false
    private var selectionAtDown = false

    private val density = context.resources.displayMetrics.density
    private val slop = ViewConfiguration.get(context).scaledTouchSlop.toFloat()
    private val accent = PaperPalette.accent(false) // the same on dark and light paper
    /** The minimap floats on its own surface, so it takes the theme's colours. */
    internal var minimapColours = MinimapColours(PaperPalette.paper(false), PaperPalette.hairline(false), PaperPalette.quiet(false), accent)
        set(value) { if (value != field) { field = value; invalidate() } }
    private var dark = false
    /** Whether what is written on the paper (ink and text) uses the dark theme's colours. */
    internal var contentDark = false
        private set

    private val scene = CanvasScene()
    private val shown = CanvasInputs()
    internal val viewport = CanvasViewport()

    /** The note's text and the companion's comments under the ink, built and recorded off the main thread. */
    private var textBottom = 0f
    internal val text: TextLayer = TextLayer(invalidate = ::invalidate, onExtent = { bottom ->
        textBottom = bottom
        followText()
        refreshGeometry()
        revealAsk()
        canvasContentChanged()
        invalidate()
    })
    private val panZoom = PanZoomTracker(zoomSlop = ZOOM_SLOP_DP * density, minSpan = MIN_SPAN_DP * density)
    /** The speed of two fingers scrolling together, taken when the first of them lifts, and when. */
    private var pairVelocity: Triple<Float, Float, Long>? = null
    private var zoomAnimator: android.animation.ValueAnimator? = null
    private val pen = PenCapture(scene, lassoStepPx = density)
    /** Reads the pen's samples out of each event; both hold per-gesture state in fields, so the pen's path allocates nothing. */
    private val penInput = MotionPenInput()
    private val sampler = PenSampler()
    private val selection = CanvasSelection(
        scene,
        density,
        slop,
        onMarks = { callbacks.onMarks(it) },
        onCount = { callbacks.onSelection(it) },
        words = ::textRects,
        onSnap = { performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK) },
    )
    private val selectionPaint = SelectionPaint(density, accent)
    private val boxScratch = RectF()
    private var reportedBox: RectF? = null
    private var reportedDragging = false
    private var reportedInk: dev.syncr.core.Brush? = null
    /** Strokes drawn thicker or thinner while the Style panel's slider is held, by id; empty otherwise. Never stored until released. */
    private var thicknessPreview: Map<String, InkPreview> = emptyMap()
    /** Where free text sits, in canvas units, for the selection to take it (the note's body text never is selectable). */
    private fun textRects(): Map<String, Bounds> {
        val blocks = scene.liveTexts()
        if (blocks.isEmpty()) return emptyMap()
        return buildMap {
            for (block in blocks) text.bounds(block.id)?.let { put(block.id, Bounds(it.left, it.top, it.right, it.bottom)) }
        }
    }
    private val taps = ViewConfiguration.get(context).let {
        FingerTapClassifier(
            it.scaledTouchSlop.toFloat(),
            it.scaledDoubleTapSlop.toFloat(),
            doubleTapMs = ViewConfiguration.getDoubleTapTimeout().toLong(),
        )
    }
    private var scope = mainScope()
    private var prefs = InkPreferencesStore.state(context).value
    private val dry = DryInkLayer(
        scope = { scope },
        isHandedOff = { scene.hasStrokeHandoff(it) || sketches.holds(it) },
        invalidate = ::invalidate,
    )
    private val sketches: SketchLayer by lazy {
        SketchLayer(scene, dry, accent, context.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0)
    }
    private var reducedMotion = false

    /** The sketch the companion's pen is playing, from the repository. */
    internal fun play(sketch: PlayingSketch?) {
        if (!sketches.play(sketch)) return
        showText(typer.editingBlock)
        followText()
        invalidate()
    }

    /**
     * Where a sketch of [passage] (at [start] of block [blockId]) goes: under the passage's paragraph, in the note's text
     * column, or under a free block. Null until the page's text is laid out.
     */
    internal fun sketchTarget(blockId: String, passage: String, start: Int): SketchTarget? {
        val note = textSnapshot ?: return null
        val block = note.textBlocks.firstOrNull { it.id == blockId && !it.tombstone } ?: return null
        if (start < 0 || passage.isEmpty() || start + passage.length > block.text.length) return null
        val ink = scene.inkRects(DoubleArray(0))
        val obstacles = (0 until scene.previews.size).mapNotNull { i ->
            if (ink[4 * i].isNaN()) null else Bounds(ink[4 * i].toFloat(), ink[4 * i + 1].toFloat(), ink[4 * i + 2].toFloat(), ink[4 * i + 3].toFloat())
        }
        val x: Float; val width: Float; val under: Float
        if (block.role == dev.syncr.core.TextRole.DOCUMENT) {
            val paragraph = block.text.substring(0, start + passage.length - 1).count { it == '\n' }
            under = text.sketchUnder().getOrNull(paragraph) ?: return null
            x = MacMetrics.TEXT_X
            width = maxOf(200f, block.width - 200f)
        } else {
            val box = text.bounds(blockId) ?: return null
            under = box.bottom + sketchRooms().filter { it.blockId == blockId }.sumOf { it.alone(folded).toDouble() }.toFloat()
            x = box.left; width = maxOf(box.width(), SKETCH_WIDTH)
        }
        val end = block.text.substring(0, start + passage.length).toByteArray().size.toUInt()
        return SketchTarget(note.noteId, block.sheetId, blockId, passage, start, end, x, width, under, obstacles)
    }

    private val frame = NoteFrame()
    private val renderer = NoteRenderer(scene, text, dry, requestFrame = ::postInvalidateOnAnimation)
    /** The layer drawing the stroke under the pen. */
    private val wet = WetInkBridge(context, onFinished = dry::adoptWetStroke, invalidate = ::invalidate)
    /** A note's scrollbar, over the ink; a canvas has none. */
    private val bar = ScrollBarView(context, accent)
    private val waitView = WaitView(context, { viewport.mapping }, { text.penBusy() })
    private val drags = DragView(context, scene, dry, viewport).also { it.slid = { invalidate() } }
    /** Where the view was across when a drag began, and whether it began on a handle's loop. */
    private var dragHome = 0f
    private var fromLoop = false
    private val windowSpot = IntArray(2)

    /** What [renderer] asks of this view while it draws the note: the field's cut-out, the pen's and selection's changes to the ink, and the live stroke. */
    private val overlay = object : NoteOverlay {
        override val fieldBounds: RectF? get() = typer.input.bounds
        override val editingBlock: String? get() = typer.editingBlock
        override val inkMoving: Boolean get() = selection.gesture != null
        override val moving: Set<String> get() = if (selection.gesture != null) selection.ids else emptySet()
        override val movingBy: Affine? get() = selection.gesture
        override fun restyled(drawn: InkPreview): InkPreview = if (thicknessPreview.isEmpty()) drawn else thicknessPreview[drawn.id] ?: drawn
        override fun hidden(id: String): Boolean = id in pen.erased || wet.isFinishing(id) || sketches.hidden(id)
        override fun sketchHidden(id: String): Boolean = sketches.isHidden(id)
        override fun placed(id: String, affine: Affine): Affine {
            var placed = affine
            selection.gesture?.let { gesture -> if (id in selection.ids) placed = compose(gesture, placed) }
            return placed
        }
        override fun drawLive(canvas: Canvas, scale: Float) {
            val penBusy = activePointer != -1 || android.os.SystemClock.uptimeMillis() - lastPenUp < dev.syncr.prototype.ui.theme.Motion.PEN_QUIET_MS
            // While the pen is down nothing here asks for a frame; after it lifts, the wait for quiet does.
            sketches.draw(canvas, scale, scene.noteId, contentDark, density, penBusy, reducedMotion,
                frame = { if (activePointer == -1) postInvalidateOnAnimation() }, played = { key -> post { callbacks.onSketchPlayed(key) } })
            if (pen.mode == PenMode.INK && !wet.isDrawing && !wet.isAttached) {
                pen.inkChannels()?.let { dry.drawLive(canvas, it, pen.brush, scale) }
            }
        }
    }
    // Touch routing
    private enum class FingerMode { NONE, PAN, SELECTION, PINCH, DRAG }

    /** Pointer ID of the pen in contact, or -1. */
    private var activePointer = -1

    /** An ink stroke is being sent to [CanvasProps.mirror]. */
    private var mirroring = false
    private var lastPenUp = Long.MIN_VALUE / 2
    /** The eraser gesture in progress (its commands undo as one step) and when it last committed. */
    private var eraseGesture: String? = null
    private var lastEraseCommit = 0L

    /** Fingers are ignored until they all lift (palm rule, pen contact, cancel). */
    private var palmBlocked = false
    private var fingerMode = FingerMode.NONE
    private var tapStart: Triple<Float, Float, Long>? = null

    /** The finger is still within tap slop and time: not a pan yet. */
    private var tapCandidate = false
    private var velocity: VelocityTracker? = null
    private val scroller = OverScroller(context)
    private val longPress = Runnable { onLongPress() }
    private val ANSWER_HOLD_MS = 333L

    // Drawing: the note itself is drawn by [renderer]; what stays here is the pen's, selection's and lasso's.
    private val outlinePath = Path()
    private val dottedPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.ROUND
        strokeWidth = 1.5f * density
        pathEffect = DashPathEffect(floatArrayOf(1.5f * density, 4.5f * density), 0f)
        color = accent
    }

    init {
        ReadyIds.warm()
        setWillNotDraw(false)
        addView(waitView, LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        addView(drags, LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        addView(wet.view, LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        addView(bar, LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        contentDescription = "Note canvas. Stylus draws; one finger scrolls, pinch zooms. " +
            "Two-finger tap undoes, three-finger tap redoes, double-tap empty paper to fit the page, long-press selects a stroke."
        isFocusable = true
    }

    // ---- The unbounded canvas (canvas kind) ----

    /** Set once by the canvas editor: this view then has no page, no clip and no navigation limits (see [CanvasMode]). */
    internal var canvasMode: CanvasMode? = null
        private set
    private var initialViewPending = false
    private var autoMapping: SheetMapping? = null
    private var autoBounds: UnitRect? = null
    private var shownPercent = -1
    private var minimapDrag = false
    private var viewSaved: SheetMapping? = null
    private val saveView = Runnable { saveViewNow() }

    internal fun attachCanvas(mode: CanvasMode) {
        canvasMode = mode
        viewport.setGeometry(CanvasGeometry)
        text.canvasMode = true
    }

    /** "Fit all": the content plus 48 xnotes px of padding; an empty canvas goes to 100% at the origin. */
    fun fitAll() {
        val mode = canvasMode ?: return
        if (activePointer != -1 || width == 0) return
        val m = viewport.mapping ?: SheetMapping(1f, 0f, 0f)
        scroller.forceFinished(true)
        viewport.setMapping(mode.fitAll(m, width, height))
        invalidate()
    }

    /** The current view as a waypoint called [name]. */
    fun currentWaypoint(name: String): dev.syncr.core.Waypoint? {
        val m = viewport.mapping ?: return null
        return canvasMode?.waypoint(m, width, height, name)
    }

    fun goTo(waypoint: dev.syncr.core.Waypoint) {
        val mode = canvasMode ?: return
        val m = viewport.mapping ?: return
        scroller.forceFinished(true)
        viewport.setMapping(mode.goTo(m, width, height, waypoint))
        invalidate()
    }

    fun setMinimap(on: Boolean) { canvasMode?.minimapOn = on; invalidate() }

    /** The first view of an opened canvas: the one kept on this device, else all the content, else the origin. */
    private fun placeInitialView() {
        val mode = canvasMode ?: return
        val id = scene.noteId ?: return
        if (!initialViewPending || width == 0 || height == 0 || textSnapshot?.noteId != id) return
        initialViewPending = false
        val saved = mode.savedView(id, width, height)
        val placed = saved ?: mode.fitAll(SheetMapping(1f, 0f, 0f), width, height)
        viewport.setMapping(placed)
        // With nothing kept, the first fit is redone when the words arrive (they are laid out off the main thread).
        autoMapping = if (saved == null) viewport.mapping else null
        autoBounds = mode.contentBounds()
    }

    /** Ink or text changed: rebuild the item boxes, and redo the first fit while the view is still the one it made. */
    private fun canvasContentChanged() {
        val mode = canvasMode ?: return
        mode.sync(scene, text.boxes(), text.version)
        val auto = autoMapping
        if (auto != null && auto == viewport.mapping && mode.contentBounds() != autoBounds) {
            autoBounds = mode.contentBounds()
            viewport.setMapping(mode.fitAll(auto, width, height))
            autoMapping = viewport.mapping
        }
    }

    private fun saveViewNow() {
        val id = scene.noteId ?: return
        val m = viewport.mapping ?: return
        if (m == viewSaved) return
        viewSaved = m
        canvasMode?.saveView(id, m, width, height)
    }

    // ---- API ----

    fun update(state: NotesState, night: Boolean) {
        val title = state.snapshot?.let { snap -> NoteTitle.display(context, snap.title, snap.notebook, state.notes.firstOrNull { it.id == snap.noteId }?.modifiedAtMs) }
        if (!shown.changed(state, night, title)) return
        val noteId = state.snapshot?.noteId
        if (noteId != scene.noteId) startNote(noteId)
        dark = night
        textSnapshot = state.snapshot
        contentDark = night
        titleDisplay = title
        scene.load(state)
        hovered = null
        blocks = null
        selection.dropIfStale()
        refreshGeometry()
        text.penBusy = { activePointer != -1 || android.os.SystemClock.uptimeMillis() - lastPenUp < dev.syncr.prototype.ui.theme.Motion.PEN_QUIET_MS }
        reducedMotion = runCatching { dev.syncr.prototype.ui.theme.Motion.reducedMotion(context) }.getOrDefault(false)
        text.reduced = reducedMotion
        text.cellUnits = dev.syncr.prototype.stipple.Stipple.cellUnits(viewport.mapping?.scale ?: 1f, density)
        state.snapshot?.let { note ->
            val answers = note.companionItems.filter { !it.tombstone && ((it.body as? CompanionBody.MarginNote)?.state.let { s -> s != null && s != MarginState.DISMISSED } || it.body is CompanionBody.Sketch) }
            answerRows.see(note.noteId, answers.map { it.id }.toSet(), note.textBlocks.map { it.head.operationId } to note.strokes.size)
        }
        sketches.folded = folded
        sketches.rows = shownRows()
        text.show(state.snapshot, contentDark, typer.editingBlock, shownTitle(), sketches = sketchRooms(), folded = folded, live = asking, rows = shownRows(), syncr = syncr, ink = scene.inkBoxes())
        dry.show(scene.previews, contentDark)
        sketches.show(state.snapshot)
        canvasMode?.let {
            canvasContentChanged()
            placeInitialView()
        }
        invalidate()
    }

    /** The paper's rules for the viewport: the open page or the canvas, whichever the note is. */
    internal fun refreshGeometry() {
        val next = if (textSnapshot?.kind == dev.syncr.core.NoteKind.CANVAS) CanvasGeometry
            else scene.inkReach().let {
                val textWidth = textSnapshot?.textBlocks?.firstOrNull { b -> b.role == dev.syncr.core.TextRole.DOCUMENT && !b.tombstone }?.width ?: 0f
                val room = if (drags.dragging) DRAG_ROOM else 0f
                OpenPageGeometry(maxOf(it.bottom, textBottom, typer.editorBottom), inkLeft = minOf(it.left, text.marginLeft()) - room, inkRight = it.right,
                    inkInMargins = prefs.inkInMargins, textRight = maxOf(textWidth, text.marginRight(), if (room > 0f) LegacyPage.PHONE_COLUMN + room else 0f),
                    textWidth = textWidth)
            }
        viewport.setGeometry(next)
    }

    /** Text space (the text's own coordinates) to screen. */
    internal fun textMapping(m: SheetMapping? = viewport.mapping): SheetMapping? = m

    /** One zoom button (on a canvas: the canvas's own step): about the view's centre, within the geometry's range. */
    fun zoomStep(up: Boolean) {
        val m = viewport.mapping ?: return
        canvasMode?.let { mode ->
            // A canvas: one step about the centre, within the canvas's own range, with no snap to a fit.
            scroller.forceFinished(true)
            viewport.setMapping(mode.step(m, width, height, up))
            invalidate()
            return
        }
        if (activePointer != -1) return
        scroller.forceFinished(true)
        val range = viewport.geometry.scaleRange(viewport.fitScale)
        val target = (m.scale * (if (up) Xn.ZOOM_STEP else 1f / Xn.ZOOM_STEP)).coerceIn(range)
        viewport.zoomTo(target, width / 2f, height / 2f)
        invalidate()
    }

    /** Back to the phone column. Ignored while the pen is down. */
    fun fit() {
        if (canvasMode != null) { fitAll(); return }
        if (activePointer != -1 || width == 0) return
        scroller.forceFinished(true)
        viewport.fitColumn()
        invalidate()
    }

    /**
     * Ends any gesture without committing it (pause, undo, leaving). Fingers stay blocked until they lift.
     * The eraser is the exception: what it already swept has visibly gone, so that is committed too.
     */
    fun cancelGesture() {
        stylus.setTemporaryEraser(false)
        bar.release()
        if (pen.mode == PenMode.ERASE && !pen.rejected) commitErase(android.os.SystemClock.uptimeMillis(), force = true)
        eraseGesture = null
        wet.cancel()
        pen.cancel()
        cancelMirror()
        penContact(false)
        activePointer = -1
        releaseAsk()
        selection.cancelGesture()
        if (fingerMode == FingerMode.DRAG) endDrag(keep = false)
        fingerMode = FingerMode.NONE
        removeCallbacks(longPress)
        panZoom.reanchor()
        palmBlocked = true
        taps.cancel()
        scroller.forceFinished(true)
        tapCandidate = false
        velocity?.recycle()
        velocity = null
        invalidate()
    }

    fun deselect() {
        selection.clear()
        invalidate()
    }

    fun deleteSelection() {
        selection.delete()
        invalidate()
    }

    fun styleSelection(change: StyleChange) { thicknessPreview = emptyMap(); selection.style(change); invalidate() }

    /** Shows the selected strokes at [factor] times their size while the slider is held; null puts them back. Nothing is stored. */
    fun previewThickness(factor: Float?) {
        if (factor == null) { if (thicknessPreview.isNotEmpty()) { thicknessPreview = emptyMap(); invalidate() }; return }
        val ids = selection.ids
        val byId = ids.mapNotNull(scene::ink)
        val next = HashMap<String, InkPreview>(byId.size)
        for (p in byId) {
            val size = Thickness.sizeFor(p.brush.size, factor)
            if (size == p.brush.size) continue
            next[p.id] = thicknessPreview[p.id]?.takeIf { it.brush.size == size && it.channels === p.channels } ?: p.copy(brush = p.brush.copy(size = size))
        }
        if (next.keys != thicknessPreview.keys || next.any { (k, v) -> thicknessPreview[k] !== v }) { thicknessPreview = next; invalidate() }
    }
    fun copySelection() { selection.copy() }
    fun cutSelection() { selection.cut(); invalidate() }
    fun duplicateSelection() { selection.duplicate(ReadyIds::next); invalidate() }

    /** Pastes Syncr's clipboard centred at a screen point. */
    fun pasteAt(sx: Float, sy: Float) {
        val m = viewport.mapping ?: return
        val at = m.toSheet(sx, sy)
        val sheet = scene.firstSheet ?: return
        selection.paste(at, sheet, null, ReadyIds::next)
        callbacks.onPasteOffer(null)
        invalidate()
    }

    private fun startNote(noteId: String?) {
        cancelGesture()
        bar.reset()
        wet.clear()
        scene.clearHandoffs()
        dry.clearHandoffInk()
        deselect()
        forgetChosen()
        hovered = null
        syncr = null
        if (noteId != null) scope.launch { syncr = callbacks.companionAuthor().takeIf { it.isNotEmpty() }; showText(typer.editingBlock) }
        viewport.reset(if (canvasMode != null) null else restoredViewport?.takeIf { it.first == noteId }?.second)
        if (canvasMode != null) { initialViewPending = true; autoMapping = null; viewSaved = null }
    }

    // ---- Lifecycle ----

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        // A keyboard sliding away changes only the height, frame after frame; a stroke under the pen keeps the mapping it started with.
        if (w != oldw || activePointer == -1) cancelGesture()
        viewport.resize(w, h, oldw)
        placeInitialView()
        if (typer.input.active) post { typer.input.ensureCaretVisible() }
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        if (!scope.isActive) {
            scope = mainScope()
            dry.forgetPreviews()
        }
        scope.launch {
            InkPreferencesStore.state(context).collect {
                val margins = prefs.inkInMargins != it.inkInMargins
                prefs = it
                if (margins) { refreshGeometry(); invalidate() } // at once on the open note
            }
        }
        post { wet.eagerInit() } // children attach after this callback
    }

    override fun onDetachedFromWindow() {
        removeCallbacks(saveView); saveViewNow()
        typer.detached()
        zoomAnimator?.cancel()
        text.clear()
        shown.forget() // the text and, after a re-attach, the dry ink are rebuilt by the next [update]
        cancelGesture()
        bar.reset()
        wet.clear()
        dry.cancel()
        scope.cancel()
        super.onDetachedFromWindow()
    }

    override fun computeScroll() {
        if (scroller.computeScrollOffset()) {
            viewport.scrollTo(scroller.currX.toFloat(), scroller.currY.toFloat())
            postInvalidateOnAnimation()
        }
    }

    // ---- Drawing ----

    override fun onDraw(canvas: Canvas) {
        val mode = canvasMode
        if (mode == null) renderer.drawDesk(canvas, dark)
        val real = viewport.mapping ?: return
        scene.noteId?.let { callbacks.onViewportChanged(it, real) }
        if (mode != null) viewChanged(real)
        else {
        // The page's own title (canvas y 70 to about 165) hides the floating title chip while any of it is on screen.
        val titleShown = real.toScreen(0f, MacMetrics.TITLE_Y + 100f).second > 24f * density
        if (titleShown != titleVisible) { titleVisible = titleShown; post { callbacks.onTitleVisible(titleShown) } }
        followTitle(real)
        if (!lastTy.isNaN() && real.ty != lastTy) callbacks.onScrolled(lastTy - real.ty)
        lastTy = real.ty
        showBar(real)
        val under = real.ty < -1f
        if (under != underTop) { underTop = under; post { callbacks.onContentUnderTop(under) } }
        }
        val m = real
        typer.input.position(m, contentDark)
        frame.mapping = m; frame.width = width; frame.height = height; frame.density = density; frame.dark = dark
        frame.columnPaper = if (mode == null) viewport.geometry.paper else emptyList(); frame.canvasMode = mode
        frame.background(textSnapshot)
        renderer.draw(canvas, frame, overlay)
        drawLassoAndSelection(canvas, m)
        drawRing(canvas, m)
        showPill(m)
        mode?.drawMinimap(canvas, width, height, m, minimapColours)
    }

    /** What the gutter ring or the AI Lasso chose: its words, if any, its box in canvas units, the loop and the crop of its ink. */
    private class Chosen(val passage: Passage?, val box: RectF, val loop: List<Pt>? = null, val crop: Deferred<TaggedCrop?>? = null)
    private var chosen: Chosen? = null
    /** Counts what makes a loop's words, still being found, no longer wanted. */
    private var choosing = 0
    /** The paragraph, or with no words the block of handwriting, last under the hovering pen. */
    private var hovered: Pair<Passage?, RectF>? = null
    /** The blocks of handwriting, made when the pen first hovers over a note as it now is. */
    private var blocks: List<Bounds>? = null

    /** What the Ask pill is for: the words selected in the field, else what the ring or the AI Lasso chose. */
    private fun chosenSubject(): Pair<PillSubject, RectF>? {
        if (props.reading) return null
        typer.selection()?.let { (passage, box) -> return PillSubject(passage) to box }
        return chosen?.let { PillSubject(it.passage, it.crop) to it.box }
    }

    private fun forgetChosen() {
        choosing++
        val was = chosen ?: return
        was.crop?.cancel() // the pill closed: what was made ahead is thrown away
        chosen = null
        invalidate()
    }

    /** The crop of the handwriting chosen last, for the debug hook. */
    internal fun chosenInk(): Deferred<TaggedCrop?>? = chosen?.crop

    /** What the gutter ring is beside: the caret's paragraph, else what the pen last hovered over. */
    private fun ring(): Pair<Passage?, RectF>? = if (props.reading) null else typer.caretParagraph() ?: hovered.takeIf { !typer.input.active }

    private fun ringControl(): CardControl? = ring()?.let { (passage, box) -> CardControl(RING, CardAction.ASK, box.left - RING_OUT, box.top + RING_DOWN, on = passage == null) }

    private val ringPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeWidth = 2f * density; color = accent }

    private fun drawRing(canvas: Canvas, m: SheetMapping) {
        chosen?.let { c ->
            val around = c.loop ?: if (c.crop == null) null else
                listOf(c.box.left to c.box.top, c.box.right to c.box.top, c.box.right to c.box.bottom, c.box.left to c.box.bottom)
            around?.let { canvas.drawPath(screenPath(it, m, close = true), dottedPaint) }
        }
        val ring = ringControl() ?: return
        val (x, y) = m.toScreen(ring.x, ring.y)
        canvas.drawCircle(x, y, 7f * density, ringPaint)
    }

    /** The document's paragraph at canvas height [y], and its box. */
    private fun paragraphUnder(y: Float): Pair<Passage?, RectF>? {
        val block = textSnapshot?.textBlocks?.firstOrNull { it.role == dev.syncr.core.TextRole.DOCUMENT && !it.tombstone } ?: return null
        val lines = text.lines()
        val line = lines.firstOrNull { y >= it.top && y < it.bottom } ?: return null
        val passage = paragraphAt(block.id, block.text, line.start) ?: return null
        val from = block.text.lastIndexOf('\n', passage.start - 1) + 1
        val within = lines.filter { it.start >= from && it.start < passage.start + passage.text.length }
        if (within.isEmpty()) return null
        return passage to RectF(MacMetrics.TEXT_X, within.first().top, MacMetrics.TEXT_X + maxOf(200f, block.width - 200f), within.last().top + 2 * RING_DOWN)
    }

    /** The owner's strokes on show, each with its box in canvas units. */
    private fun ownerInk(): Map<String, Bounds> {
        val ink = scene.inkRects(DoubleArray(0))
        // Parametric sketches live outside s.strokes, so all strokes in scene.previews are owner strokes.
        return buildMap {
            scene.previews.forEachIndexed { i, p ->
                if (!ink[4 * i].isNaN()) put(p.id, Bounds(ink[4 * i].toFloat(), ink[4 * i + 1].toFloat(), ink[4 * i + 2].toFloat(), ink[4 * i + 3].toFloat()))
            }
        }
    }

    /** The block of handwriting at a canvas point, or just right of the gutter it is over. */
    private fun blockUnder(x: Float, y: Float): Pair<Passage?, RectF>? {
        val all = blocks ?: inkBlocks(ownerInk().values.toList()).also { blocks = it }
        val block = all.firstOrNull { x >= it.left - 2 * RING_OUT && x <= it.right && y >= it.top && y <= it.bottom } ?: return null
        return null to RectF(block.left, block.top, block.right, block.bottom)
    }

    /** The handwriting in [box] (canvas units) with the sheet's strokes, copied for the companion. Copies no samples. */
    private fun handInk(box: RectF): HandInk? {
        val note = textSnapshot ?: return null
        val sheet = scene.firstSheet ?: return null
        val stored = note.strokes.associateBy { it.id }
        val ink = scene.inkRects(DoubleArray(0))
        val strokes = scene.previews.mapIndexedNotNull { i, p ->
            val view = stored[p.id]
            if (ink[4 * i].isNaN() || p.sheetId != sheet || view == null) return@mapIndexedNotNull null
            InkCopy(p, scene.transformOf(p.id),
                Bounds(ink[4 * i].toFloat(), ink[4 * i + 1].toFloat(), ink[4 * i + 2].toFloat(), ink[4 * i + 3].toFloat()),
                view.head.operationId, view.authorId, true)
        }
        val document = note.textBlocks.firstOrNull { it.role == dev.syncr.core.TextRole.DOCUMENT && !it.tombstone }
        // A canvas has no column: a diagram the model draws after all goes under what was chosen.
        val columnX = if (canvasMode != null) box.left else MacMetrics.TEXT_X
        val width = if (canvasMode != null) maxOf(box.width(), SKETCH_WIDTH) else maxOf(200f, (document?.width ?: MacMetrics.DEFAULT_PAGE_WIDTH) - 200f)
        return HandInk(note.noteId, sheet, Bounds(box.left, box.top, box.right, box.bottom), strokes, columnX, width, 0f to 0f)
    }

    /**
     * The clusters and the tagged picture of the handwriting in [box] (only the strokes [taken], when a loop took them),
     * made now, off the main thread, before Ask or Sketch is pressed.
     */
    private fun prepare(box: RectF, taken: Set<String>? = null): Deferred<TaggedCrop?>? {
        val note = textSnapshot ?: return null
        val hand = handInk(box)?.let { if (taken == null) it else it.only(taken) } ?: return null
        val author = callbacks.companionAuthor
        val rooms = sketchRooms()
        val folds = folded
        return scope.async(Dispatchers.Default) { taggedCrop(hand, author(), { h, region, clusters -> cropPicture(note, rooms, folds, h, region, clusters) }) }
    }

    /** Not between the strokes of writing: a ring that came and went with each would redraw the page under the pen. */
    private fun hoverParagraph(event: MotionEvent) {
        if (event.actionMasked == MotionEvent.ACTION_HOVER_EXIT || typer.input.active) return
        if (event.eventTime - lastPenUp < dev.syncr.prototype.ui.theme.Motion.PEN_QUIET_MS) return
        val m = viewport.mapping ?: return
        val (x, y) = m.toSheet(event.x, event.y)
        if (hovered?.second?.let { y >= it.top && y < it.bottom } == true) return
        val next = paragraphUnder(y) ?: blockUnder(x, y)
        if (next == hovered) return
        hovered = next
        invalidate()
    }

    /**
     * The AI Lasso closed: the owner's writing and the words inside the loop become what is chosen. The words are found off
     * the main thread, and the writing's crop is made there too.
     */
    private fun chooseInside(loop: List<Pt>) {
        val note = textSnapshot ?: return
        if (loop.size < 3) return
        val taken = scene.strokesInLasso(loop) - scene.sketchStrokeIds
        val writing = if (taken.isEmpty()) null else ownerInk().filterKeys { it in taken }.values.reduceOrNull(::union)
        val gaps = text.extras()?.first.orEmpty()
        val areas = note.textBlocks.filter { !it.tombstone }.map { b ->
            if (b.role == dev.syncr.core.TextRole.DOCUMENT) TextArea(b.id, b.text, MacMetrics.TEXT_X, MacMetrics.TEXT_Y, maxOf(200f, b.width - 200f), gaps)
            else TextArea(b.id, b.text, b.originX + b.transform.tx.toFloat(), b.originY + b.transform.ty.toFloat() + NoteTextSceneBuilder.FREE_TEXT_DROP, b.width)
        }
        val mine = ++choosing
        scope.launch {
            val passage = withContext(Dispatchers.Default) { lassoPassage(areas, loop, AndroidShaper()) }
            if (mine != choosing || props.reading) return@launch
            if (passage == null && writing == null) { callbacks.onError("Loop some writing or words to ask about them."); return@launch }
            val box = RectF(loop.minOf { it.first }, loop.minOf { it.second }, loop.maxOf { it.first }, loop.maxOf { it.second })
            chosen = Chosen(passage, box, loop, writing?.let { prepare(RectF(it.left, it.top, it.right, it.bottom), taken) })
            invalidate()
        }
    }

    private var reportedPill: Pair<PillSubject, RectF>? = null

    /** Lets go of the chosen passage, so the pill goes. */
    internal fun dismissChosen() {
        forgetChosen()
        typer.input.collapse()
        invalidate()
    }

    /** Tells the screen where the pill belongs, once per change and after this draw (it is Compose state). */
    private fun showPill(m: SheetMapping) {
        val next = chosenSubject()?.let { (subject, box) ->
            val (left, top) = m.toScreen(box.left, box.top)
            val (right, bottom) = m.toScreen(box.right, box.bottom)
            subject to RectF(left, top, right, bottom)
        }
        if (next == reportedPill) return
        reportedPill = next
        post { callbacks.onPill(next?.first, next?.second) }
    }

    /**
     * The bar's track is the part of this view clear of the status bar and the title band's place (so the band never covers it,
     * and it does not jump as the band comes and goes) and of the navigation bar.
     */
    private fun showBar(m: SheetMapping) {
        val system = ViewCompat.getRootWindowInsets(this)?.getInsets(WindowInsetsCompat.Type.systemBars())
        getLocationInWindow(windowSpot)
        val below = ((system?.bottom ?: 0) - (rootView.height - windowSpot[1] - height)).coerceAtLeast(0)
        val end = ScrollBarView.END_INSET_DP * density
        val range = ((viewport.geometry as? OpenPageGeometry)?.lowestInk ?: 0f) * m.scale
        waitView.invalidate()
        drags.invalidate()
        bar.show(scrollThumb(range, height, (system?.top ?: 0) + TITLE_BAND_HEIGHT.value * density + end, height - below - end,
            m.ty, ScrollBarView.MIN_LENGTH_DP * density), m.ty, m.scale)
    }

    /** What changed in the view since the last frame: the zoom for the toolbar, and a kept view once the finger rests. */
    private fun viewChanged(m: SheetMapping) {
        val mode = canvasMode ?: return
        val percent = mode.percent(m)
        if (percent != shownPercent) { shownPercent = percent; post { callbacks.onZoomPercent(percent) } }
        if (m != viewSaved) { removeCallbacks(saveView); postDelayed(saveView, SAVE_VIEW_MS) }
        autoMapping?.let { if (it != m) autoMapping = null }
    }

    /** The AI Lasso is always a path, whatever the ordinary lasso is set to. */
    private val boxLasso get() = props.lassoBox && !props.aiLasso

    /** What the lasso has taken so far: the path as drawn, or in Box mode the rectangle from where it began to where it is. */
    private fun lassoPolygon(): List<Pt> {
        val points = pen.lassoPoints
        if (!boxLasso || points.size < 2) return points.toList()
        val a = points.first(); val b = points.last()
        return listOf(a, b.first to a.second, b, a.first to b.second)
    }

    private fun drawLassoAndSelection(canvas: Canvas, m: SheetMapping) {
        if (pen.mode == PenMode.LASSO && pen.lassoPoints.size > 1) {
            if (boxLasso) canvas.drawPath(screenPath(lassoPolygon(), pen.frozen, close = true), dottedPaint)
            else canvas.drawPath(screenPath(pen.lassoPoints, pen.frozen, close = false), dottedPaint)
        }
        val frame = selection.frame(m)
        if (frame == null) { reportBox(null, false, null); return }
        selectionPaint.draw(canvas, frame, contentDark)
        reportBox(selectionPaint.bounds(frame, boxScratch), frame.dragging, selection.ink)
    }

    /** The theme's accent, which the lasso, the selection box and the scrollbar are drawn in. */
    internal var themeAccent = accent
        set(value) {
            if (value == field) return
            field = value
            dottedPaint.color = value; selectionPaint.accent = value; bar.recolour(value)
            invalidate()
        }

    /** Tells the screen where the box is, once per change and after this draw (it is Compose state). */
    private fun reportBox(box: RectF?, dragging: Boolean, ink: dev.syncr.core.Brush?) {
        val before = reportedBox
        val same = if (box == null) before == null else before != null && before == box
        if (same && reportedDragging == dragging && reportedInk == ink) return
        reportedBox = box?.let { RectF(it) }; reportedDragging = dragging; reportedInk = ink
        val sent = reportedBox
        post { callbacks.onSelectionBox(sent, dragging, ink) }
    }

    private fun screenPath(points: List<Pt>, mapping: SheetMapping, close: Boolean): Path = outlinePath.apply {
        rewind()
        points.forEachIndexed { i, (x, y) ->
            val (sx, sy) = mapping.toScreen(x, y)
            if (i == 0) moveTo(sx, sy) else lineTo(sx, sy)
        }
        if (close) close()
    }

    // ---- Input ----

    // Every touch and hover is ours; the wet-ink overlay only draws.
    override fun onInterceptTouchEvent(event: MotionEvent): Boolean {
        // Finger selection/caret/IME gestures belong to the inline editor, except on the scrollbar; a stylus still draws.
        if (typer.input.active && event.pointerCount == 1 && !isPenTool(event.getToolType(0)) && !bar.hits(event.x, event.y) &&
            controlAt(event.x, event.y) == null &&
            // An answer's room is not the owner's text: a finger that goes down on it is the page's, so a hold can lift it.
            !(event.actionMasked == MotionEvent.ACTION_DOWN && answerUnder(event.x, event.y) != null)) return false
        return true
    }

    override fun onInterceptHoverEvent(event: MotionEvent) = true

    /** The pen is over the page: Syncr does not read while it is. */
    var penNear = false
        private set

    override fun onHoverEvent(event: MotionEvent): Boolean {
        if (isPenTool(event.getToolType(0))) { PenPresence.shared.stylusSeen(); penNear = event.actionMasked != MotionEvent.ACTION_HOVER_EXIT }
        if (nodes.explore(event)) return true
        if (props.reading || !isPenTool(event.getToolType(0))) return super.onHoverEvent(event)
        stylus.hover(event, this)
        hoverParagraph(event)
        return true
    }

    override fun onGenericMotionEvent(event: MotionEvent): Boolean {
        if (event.actionMasked == MotionEvent.ACTION_BUTTON_PRESS || event.actionMasked == MotionEvent.ACTION_BUTTON_RELEASE) {
            stylus.buttonEvent(event, this)
        }
        return super.onGenericMotionEvent(event)
    }

    override fun onWindowFocusChanged(hasWindowFocus: Boolean) {
        super.onWindowFocusChanged(hasWindowFocus)
        if (!hasWindowFocus) { stylus.setTemporaryEraser(false); stylus.closeFan(null) }
    }

    override fun onResolvePointerIcon(event: MotionEvent, pointerIndex: Int): PointerIcon? {
        if (props.reading || !isPenTool(event.getToolType(pointerIndex))) return super.onResolvePointerIcon(event, pointerIndex)
        return stylus.pointerIcon(viewport.mapping?.scale, dark) ?: super.onResolvePointerIcon(event, pointerIndex)
    }

    override fun onTouchEvent(event: MotionEvent): Boolean = trace(TraceNames.TOUCH_INPUT) { handleTouch(event) }

    private fun handleTouch(event: MotionEvent): Boolean {
        if (stylus.takesTouch(event)) return true
        if (isPenTool(event.getToolType(0))) PenPresence.shared.stylusSeen()
        if (scene.closing) {
            cancelGesture()
            return true
        }
        val action = event.actionMasked
        if (action == MotionEvent.ACTION_DOWN) {
            // What was open when the finger landed decides whether its tap only dismisses; landing folds it.
            chromeAtDown = props.chromeOpen; selectionAtDown = selection.ids.isNotEmpty()
            callbacks.onPasteOffer(null)
            forgetChosen()
            if (isPenTool(event.getToolType(0))) hovered = null
            typer.newTouch()
            callbacks.onTouchStart()
            scroller.forceFinished(true)
            zoomAnimator?.cancel()
            pairVelocity = null
        }
        if (pen.requireLift) {
            // A rejected gesture: ignore everything until all pointers lift.
            taps.cancel()
            if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL) {
                pen.requireLift = false
                cancelGesture()
                palmBlocked = false
            }
            return true
        }
        parent?.requestDisallowInterceptTouchEvent(true)
        if (action == MotionEvent.ACTION_DOWN) {
            panZoom.start()
            fingerMode = FingerMode.NONE
            palmBlocked = !props.reading && isRestingPalm(isPenTool(event.getToolType(0)), event.eventTime, lastPenUp, props.palmMs)
        }
        if (PenSampler.cancels(action, event.flags)) {
            cancelGesture()
            palmBlocked = action != MotionEvent.ACTION_CANCEL
            return true
        }
        if (palmBlocked) taps.cancel() else trackTaps(event)

        val down = action == MotionEvent.ACTION_DOWN || action == MotionEvent.ACTION_POINTER_DOWN
        val up = action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_POINTER_UP
        val actionIndex = event.actionIndex
        if (down && !props.reading && isPenTool(event.getToolType(actionIndex))) {
            if (activePointer != -1) {
                // A second pen: drop both rather than guess.
                cancelGesture()
                pen.refuse()
                return true
            }
            // Pen contact wins: abandon any finger gesture (its temporary selection move or pinch is reverted).
            removeCallbacks(longPress)
            if (fingerMode == FingerMode.SELECTION || fingerMode == FingerMode.PINCH) selection.cancelGesture()
            if (fingerMode == FingerMode.DRAG) endDrag(keep = false)
            fingerMode = FingerMode.NONE
            tapCandidate = false
            bar.release()
            activePointer = event.getPointerId(actionIndex)
            lastWriteY = event.getY(actionIndex)
            penContact(true)
            palmBlocked = true
            panZoom.reanchor()
            requestUnbufferedDispatch(event)
            penDown(event, actionIndex)
        } else if (activePointer != -1) {
            val index = event.findPointerIndex(activePointer)
            if (index < 0) {
                cancelGesture()
                return true
            }
            val penLifted = up && event.getPointerId(actionIndex) == activePointer
            if (action == MotionEvent.ACTION_MOVE || penLifted) {
                penInput.event = event
                for (h in 0 until event.historySize) sample(index, h)
                sample(index, PenSampler.CURRENT)
                if (action == MotionEvent.ACTION_MOVE) wet.add(event)
                if (mirroring) props.mirror?.flush() // one frame per input batch, after the local ink has drawn
                if (pen.mode == PenMode.ERASE && action == MotionEvent.ACTION_MOVE) commitErase(event.eventTime, force = false)
            }
            if (penLifted) {
                lastWriteY = event.getY(index)
                penUp(event)
                penContact(false)
                lastPenUp = event.eventTime
            }
        } else if (!palmBlocked && (props.reading || (0 until event.pointerCount).all { event.getToolType(it) == MotionEvent.TOOL_TYPE_FINGER })) {
            finger(event)
        }
        if (down || up) panZoom.reanchor()
        if (action == MotionEvent.ACTION_UP) {
            palmBlocked = false
            performClick()
        }
        // The wet overlay draws a moving ink stroke, so the dry canvas has nothing new to show.
        // Everything else (finger pan/zoom, eraser feedback, lasso, selection, down/up) redraws it.
        val inkMoving = action == MotionEvent.ACTION_MOVE && activePointer != -1 && pen.mode == PenMode.INK && wet.isDrawing
        if (!inkMoving) invalidate()
        return true
    }

    override fun performClick(): Boolean {
        super.performClick()
        return true
    }

    private fun penDown(event: MotionEvent, index: Int) {
        val x = event.getX(index)
        val y = event.getY(index)
        val mode = penModeFor(
            eraserSelected = props.eraser,
            lassoSelected = props.lasso,
            eraserEnd = event.getToolType(index) == MotionEvent.TOOL_TYPE_ERASER,
            sideButtonHeld = (event.buttonState and MotionEvent.BUTTON_STYLUS_PRIMARY) != 0,
            sideButtonErases = props.sideButtonErases,
        )
        pen.begin(prefs.drawn(props.brush)) // the stroke is stored with this look and feel; later settings never restyle it
        if (mode == PenMode.LASSO && !props.aiLasso && selection.beginGesture(x, y, viewport.mapping)) {
            pen.startSelectionGesture()
            return
        }
        // Ink bounded to the page's width starts only inside it; erasing and selecting still reach what is already beyond.
        val bounded = if (mode == PenMode.INK) viewport.geometry.newInkAcross else null
        val across = viewport.mapping?.let { m -> bounded?.let { (m.tx + it.start * m.scale)..(m.tx + it.endInclusive * m.scale) } }
        if (!isOnCanvas(x, y) || (across != null && x !in across)) {
            pen.ignore()
            return
        }
        sampler.heldAcross = across
        if (!props.lasso || props.aiLasso) selection.clear()
        penInput.event = event
        sampler.begin(penInput) // the device's channels, once for the gesture
        pen.start(
            mode,
            viewport.mapping!!,
            hasTilt = sampler.hasTilt,
            hasOrientation = sampler.hasOrientation,
        )
        if (mode == PenMode.ERASE) {
            eraseGesture = java.util.UUID.randomUUID().toString()
            lastEraseCommit = event.eventTime
        }
        sample(index, PenSampler.CURRENT)
        if (mode == PenMode.INK && !pen.rejected) {
            val inkBrush = InkBrushes.brush(pen.brush, contentDark)
            val (penX, penY) = viewport.mapping!!.toSheet(x, y)
            val clip = viewport.geometry.inkClip(penX, penY)
            wet.start(event, event.getPointerId(index), pen.frozen, width, height, clip, inkBrush, contentDark, prefs)
            startMirror(index)
        }
    }

    /** After the local wet ink has started: opens the mirrored stroke and sends the pen-down sample. */
    private fun startMirror(index: Int) {
        val target = props.mirror ?: return
        val note = scene.noteId ?: return
        val sheet = scene.firstSheet ?: return
        val id = target.begin(
            note, sheet, pen.brush, pen.frozen.scale, pen.frozen.tx, pen.frozen.ty,
            hasTilt = sampler.hasTilt,
            hasOrientation = sampler.hasOrientation,
        )
        mirroredStrokeId = id
        mirroring = id != null
        if (!mirroring || pen.rejected) return
        sampler.read(penInput, index, PenSampler.CURRENT) // the pen-down sample again: the wet layer started in between
        mirrorSample(target)
        target.flush()
    }

    /** Hands the mirror the sample [sampler] last read, with the same values the local gesture took. */
    private fun mirrorSample(m: InkMirror) {
        val s = sampler
        m.sample(s.x, s.y, s.pressure, s.tilt, s.orientation, s.timeMs, s.timeNs)
    }

    private fun cancelMirror() {
        if (mirroring) props.mirror?.cancel()
        mirroring = false
    }

    private fun penUp(event: MotionEvent) {
        if (!pen.rejected) {
            when (pen.mode) {
                PenMode.INK -> {
                    val preview = pen.inkChannels()?.let { channels ->
                        scene.firstSheet?.let { sheet -> callbacks.onStroke(sheet, channels, pen.brush)?.also(scene::handOffStroke) }
                    }
                    wet.finish(event, preview)
                }
                PenMode.ERASE -> commitErase(event.eventTime, force = true)
                PenMode.LASSO -> if (props.aiLasso) chooseInside(lassoPolygon()) else selection.selectLasso(lassoPolygon(), keepShape = !props.lassoBox)
                PenMode.SELECTION -> selection.commitGesture()
                PenMode.NONE, PenMode.IGNORED -> Unit
            }
        }
        if (mirroring) {
            if (pen.mode == PenMode.INK && !pen.rejected) props.mirror?.end() else props.mirror?.cancel()
            mirroring = false
        }
        mirroredStrokeId = null
        eraseGesture = null
        wet.cancel()
        pen.finish()
        activePointer = -1
        releaseAsk()
        selection.cancelGesture()
    }

    /**
     * Deletes what the eraser has swept so far, without waiting for the pen to lift: at most every
     * [ERASE_COMMIT_MS] while it moves, and once more at pen-up. Each commit is one Marks command in the
     * gesture's group. A refused commit keeps its strokes hidden and is retried on the next one.
     */
    private fun commitErase(now: Long, force: Boolean) {
        // A sketch's record is written once per sweep: what the eraser took of one waits for the pen to lift.
        val ids = if (force) pen.uncommitted else pen.uncommitted.filterNot(scene::isSketchInk)
        if (ids.isEmpty() || (!force && now - lastEraseCommit < ERASE_COMMIT_MS)) return
        val (sketched, plain) = ids.partition(scene::isSketchInk)
        val batch = (sketched + plain.take(MAX_ERASE_BATCH)).toSet()
        lastEraseCommit = now
        if (callbacks.onMarks(MarkEdit.Delete(batch, eraseGesture, scene.sketchesTouched(batch)))) {
            scene.handOffErase(batch)
            pen.committed(batch)
            if (force && pen.uncommitted.isNotEmpty()) commitErase(now, force = true)
        }
    }

    /**
     * Feeds one pen sample of the event in [penInput], historical ([history] ≥ 0) or [PenSampler.CURRENT], oldest first. Ink reads
     * every axis once, for the local gesture and then the mirror; the other tools read only the position.
     */
    private fun sample(index: Int, history: Int) {
        if (pen.rejected) return
        val rejection = when (pen.mode) {
            PenMode.ERASE -> pen.addErasePoint(penInput.x(index, history), penInput.y(index, history))
            PenMode.INK -> {
                val s = sampler
                s.read(penInput, index, history)
                pen.addInkSample(s.x, s.y, pressure = s.pressure, time = s.timeMs, tilt = s.tilt, orientation = s.orientation)
                    .also { if (it == null && mirroring) { val m = props.mirror; if (m != null) mirrorSample(m) } }
            }
            PenMode.LASSO -> {
                pen.addLassoPoint(penInput.x(index, history), penInput.y(index, history))
                null
            }
            PenMode.SELECTION -> {
                selection.updateGesture(penInput.x(index, history), penInput.y(index, history))
                null
            }
            PenMode.NONE, PenMode.IGNORED -> null
        }
        if (rejection != null) {
            cancelMirror()
            wet.cancel()
            selection.cancelGesture()
            callbacks.onError(rejection)
        }
    }

    private fun finger(event: MotionEvent) {
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                // The scrollbar, for a finger only (in read mode the pen comes here too): a drag on it is nothing else.
                if (event.getToolType(0) == MotionEvent.TOOL_TYPE_FINGER && bar.grab(event.x, event.y)) {
                    tapCandidate = false; tapStart = null; fingerMode = FingerMode.NONE; taps.cancel()
                    return
                }
                if (canvasMode?.hitsMinimap(event.x, event.y, width, height) == true) {
                    // The minimap: a touch (and a drag) centres the view on that spot, and is nothing else.
                    minimapDrag = true; tapCandidate = false; fingerMode = FingerMode.NONE
                    jumpFromMinimap(event.x, event.y)
                    return
                }
                tapStart = Triple(event.x, event.y, event.eventTime)
                tapCandidate = true
                // The loop of a handle moves at once.
                if (!props.reading) drags.loopAt(event.x, event.y)?.let { if (lift(it, event.x, event.y, loop = true)) return }
                velocity?.recycle()
                velocity = VelocityTracker.obtain().also { it.addMovement(event) }
                fingerMode = if (!props.reading && selection.beginGesture(event.x, event.y, viewport.mapping)) {
                    FingerMode.SELECTION
                } else {
                    // An answer is picked up after a third of a second.
                    if (!props.reading) postDelayed(longPress, if (answerUnder(event.x, event.y) != null) ANSWER_HOLD_MS else ViewConfiguration.getLongPressTimeout().toLong())
                    FingerMode.PAN
                }
            }
            MotionEvent.ACTION_POINTER_DOWN -> {
                if (minimapDrag || bar.held) return
                removeCallbacks(longPress)
                tapCandidate = false
                if (fingerMode == FingerMode.DRAG) { endDrag(keep = false); return }
                // Two fingers on a selection scale it (from where a drag had moved it); anywhere else they navigate.
                val mx = (event.getX(0) + event.getX(1)) / 2; val my = (event.getY(0) + event.getY(1)) / 2
                if (event.pointerCount == 2 && !props.reading && (fingerMode == FingerMode.SELECTION || selection.pinchable(mx, my, viewport.mapping)) &&
                    selection.beginPinch(event.getX(0), event.getY(0), event.getX(1), event.getY(1), viewport.mapping)) {
                    fingerMode = FingerMode.PINCH
                    return
                }
                if (fingerMode == FingerMode.SELECTION || fingerMode == FingerMode.PINCH) selection.cancelGesture()
                fingerMode = FingerMode.PAN
                panZoom.secondPointerDown()
            }
            MotionEvent.ACTION_POINTER_UP -> {
                if (bar.held) { if (event.actionIndex == 0) bar.release(); return } // the first finger down holds the bar
                // The pinch ends when either finger lifts; the other does nothing more until it lifts too.
                if (fingerMode == FingerMode.PINCH) { selection.commitGesture(); fingerMode = FingerMode.NONE; return }
                // Two fingers scrolling lift one after the other: the fling takes the pair's speed, not the straggler's.
                if (event.pointerCount == 2 && fingerMode == FingerMode.PAN && !panZoom.zoomed) velocity?.let { v ->
                    v.addMovement(event)
                    v.computeCurrentVelocity(1000)
                    val a = event.getPointerId(0); val b = event.getPointerId(1)
                    pairVelocity = Triple((v.getXVelocity(a) + v.getXVelocity(b)) / 2f, (v.getYVelocity(a) + v.getYVelocity(b)) / 2f, event.eventTime)
                }
            }
            MotionEvent.ACTION_MOVE -> {
                if (minimapDrag) { jumpFromMinimap(event.x, event.y); return }
                if (bar.held) {
                    val ty = bar.dragTo(event.y); val m = viewport.mapping
                    if (ty != null && m != null) viewport.scrollTo(m.tx, ty)
                    return
                }
                velocity?.addMovement(event)
                val start = tapStart
                if (start != null && hypot(event.x - start.first, event.y - start.second) > slop) {
                    removeCallbacks(longPress)
                    tapCandidate = false
                }
                when (fingerMode) {
                    FingerMode.SELECTION -> selection.updateGesture(event.x, event.y)
                    FingerMode.PINCH -> if (event.pointerCount >= 2) selection.updatePinch(event.getX(0), event.getY(0), event.getX(1), event.getY(1))
                    FingerMode.PAN -> pan(event)
                    FingerMode.DRAG -> drags.move(event.x, event.y)
                    FingerMode.NONE -> Unit
                }
            }
            MotionEvent.ACTION_UP -> {
                if (minimapDrag) { minimapDrag = false; return }
                if (bar.held) { bar.release(); return }
                removeCallbacks(longPress)
                if (fingerMode == FingerMode.DRAG) endDrag(keep = true)
                if (fingerMode == FingerMode.SELECTION || fingerMode == FingerMode.PINCH) {
                    selection.commitGesture()
                } else if (fingerMode == FingerMode.PAN) {
                    if (panZoom.zoomed) {
                        val (fx, fy) = panZoom.focus ?: (width / 2f to height / 2f)
                        settleZoom(fx, fy)
                    } else if (!tapCandidate) {
                        // One finger, or two that only scrolled: the page carries on at the speed it was let go.
                        velocity?.let { v ->
                            v.addMovement(event)
                            v.computeCurrentVelocity(1000)
                            val pair = pairVelocity?.takeIf { event.eventTime - it.third <= PAIR_LIFT_MS }
                            val vx = pair?.first ?: v.xVelocity
                            val vy = pair?.second ?: v.yVelocity
                            fling(vx, vy)
                        }
                    }
                }
                val start = tapStart
                val tapped = tapCandidate && start != null && event.eventTime - start.third < ViewConfiguration.getTapTimeout() * 3L
                // A glyph takes its tap first; in read mode only folding, which changes nothing in the note.
                val control = if (tapped && !selectionAtDown && !chromeAtDown) controlAt(event.x, event.y)
                    ?.takeIf { !props.reading || it.action == CardAction.FOLD } else null
                val drawing = if (tapped && control == null && !selectionAtDown && !chromeAtDown && strokeAt(event.x, event.y) == null) drawingAt(event.x, event.y) else null
                if (control != null) press(control)
                else if (drawing != null) showRow(drawing)
                else if (tapped && !props.reading) {
                    viewport.mapping?.let { mapping ->
                        val (cx, cy) = mapping.toSheet(event.x, event.y)
                        val x = cx; val y = cy
                        val textTools = props.typing || (!props.lasso && !props.eraser)
                        val onStroke = strokeAt(event.x, event.y) != null
                        val action = TapRouter.route(y, TapContext(
                            palm = false, // fingers that land in the palm window never reach here
                            selection = selectionAtDown, chrome = chromeAtDown,
                            task = if (textTools) text.task(x, y) else null,
                            content = if (textTools && !onStroke) text.hit(x, y) else null,
                            onStroke = onStroke, typingAllowed = textTools, lines = text.lines(),
                            penOut = PenPresence.shared.out(), typingTool = props.typing,
                            lassoTool = props.lasso && !props.aiLasso && !props.eraser, clipboard = SelectionClipboard.hasContent))
                        when (action) {
                            TapAction.Ignored -> Unit
                            is TapAction.Task -> callbacks.onTask(action.block, action.line)
                            is TapAction.Content -> if (action.target.response) showRow(action.target.id)
                                else { typer.tappedContent(event.x, event.y); lastWriteY = event.y; callbacks.onContent(action.target) }
                            is TapAction.Type -> {
                                if (canvasMode != null) lastWriteY = event.y
                                typer.tappedEmpty(event.x, event.y, x, y, action.wish)
                            }
                            TapAction.Paste -> callbacks.onPasteOffer(event.x to event.y)
                            TapAction.Dismiss, TapAction.Selection -> selection.tap(event.x, event.y, mapping)
                        }
                    }
                }
                fingerMode = FingerMode.NONE
                tapCandidate = false
                velocity?.recycle()
                velocity = null
            }
        }
    }

    /** Centres the view on the canvas point a touch on the minimap means. */
    private fun jumpFromMinimap(x: Float, y: Float) {
        val mode = canvasMode ?: return
        val m = viewport.mapping ?: return
        val (cx, cy) = mode.minimapTarget(x, y, m, width, height)
        scroller.forceFinished(true)
        viewport.setMapping(mode.jump(m, width, height, cx, cy))
        invalidate()
    }

    private fun pan(event: MotionEvent) {
        val xs = FloatArray(event.pointerCount) { event.getX(it) }
        val ys = FloatArray(event.pointerCount) { event.getY(it) }
        panZoom.move(xs, ys, withinTapSlop = tapCandidate, viewport)
    }

    /** Pinch end: glides to the fit (or 100%) when the zoom is close to it, rather than jumping there. */
    private fun settleZoom(fx: Float, fy: Float) {
        val from = viewport.mapping?.scale ?: return
        val to = viewport.snapTarget() ?: return
        zoomAnimator?.cancel()
        if (dev.syncr.prototype.ui.theme.Motion.reducedMotion(context)) { viewport.zoomTo(to, fx, fy); invalidate(); return }
        zoomAnimator = android.animation.ValueAnimator.ofFloat(from, to).apply {
            duration = dev.syncr.prototype.ui.theme.Motion.QUICK_MS.toLong()
            interpolator = android.view.animation.DecelerateInterpolator()
            addUpdateListener { viewport.zoomTo(it.animatedValue as Float, fx, fy); invalidate() }
            start()
        }
    }

    internal fun fling(vx: Float, vy: Float) {
        val bounds = viewport.flingBounds() ?: return
        scroller.fling(bounds.startX, bounds.startY, vx.toInt(), vy.toInt(), bounds.minX, bounds.maxX, bounds.minY, bounds.maxY)
        postInvalidateOnAnimation()
    }

    /** Feeds the tap classifier only; never changes stroke capture or the frozen mapping. */
    private fun trackTaps(event: MotionEvent) {
        val tap = taps.feed(event, penDown = activePointer != -1) ?: return
        if (tap.command == TapCommand.FIT) {
            if (!props.doubleTapFit) return
            textMapping()?.toSheet(tap.x, tap.y)?.let { (x, y) -> if (text.hit(x, y) != null) return }
            if (strokeAt(tap.x, tap.y) != null) return // design §8.4: double-tap acts on empty paper only
            if (viewport.mapping == null) return
            if (!viewport.zoomInFromFit(tap.x, tap.y)) fit()
            typer.doubleTapFitted()
        }
        if (!props.reading) callbacks.onTap(tap.command)
    }

    private fun onLongPress() {
        val start = tapStart ?: return
        if (fingerMode != FingerMode.PAN || !tapCandidate || activePointer != -1) return
        tapCandidate = false
        val m = viewport.mapping ?: return
        val id = strokeAt(start.first, start.second)
        val answer = answerUnder(start.first, start.second)
        val box = drags.answers.firstOrNull { it.id == answer }
        // A drawing's own lines are its answer's to drag; any other stroke under the finger is selected.
        if (id == null || (box != null && scene.sketches.any { s -> s.id == box.sketch && s.strokes.any { it.id == id } })) {
            // One hold on an answer: move, and it is dragged; let go, and what else can be done with it.
            if (answer == null) return
            performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
            if (typer.input.active) callbacks.onEndTyping()
            if (box == null || !lift(box, start.first, start.second, loop = false)) callbacks.onAnswerHeld(answer, start.first, start.second)
            return
        }
        if (!selection.selectStroke(id, m)) return
        performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
        // Keep holding and drag: the long-pressed stroke moves.
        if (selection.beginGesture(start.first, start.second, m)) fingerMode = FingerMode.SELECTION
        invalidate()
    }

    private fun answerUnder(sx: Float, sy: Float): String? = viewport.mapping?.toSheet(sx, sy)?.let { (x, y) ->
        text.hit(x, y)?.takeIf { it.response }?.id ?: sketches.answerAt(x, y)
    }

    private fun isOnCanvas(x: Float, y: Float) = scene.firstSheet != null && viewport.contains(x, y)

    /** Topmost visible stroke near a screen point. */
    private fun strokeAt(x: Float, y: Float): String? {
        if (!isOnCanvas(x, y)) return null
        val m = viewport.mapping ?: return null
        val (cx, cy) = m.toSheet(x, y)
        return scene.strokeAt(cx, cy, radius = 20f * density / m.scale)
    }

    private fun mainScope() = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    companion object {
        const val PALM_MS = 300L
        /** How far two fingers' spread must change before they zoom, and the spread below which it is too noisy to trust. */
        private const val ZOOM_SLOP_DP = 24f
        private const val MIN_SPAN_DP = 48f
        /** The second of two scrolling fingers lifts within this long of the first for the pair's speed to count. */
        private const val PAIR_LIFT_MS = 150L
        /** A moved canvas view is kept on the device this long after it stops changing. */
        private const val SAVE_VIEW_MS = 600L
        /** How often a moving eraser commits what it has swept. */
        private const val ERASE_COMMIT_MS = 40L

        /** A canvas sketch is laid out this wide at least: the most the core draws. */
        private const val SKETCH_WIDTH = 1400f

        /** The gutter ring: left of its column and down from its paragraph's top, in canvas units. */
        private const val RING = "ring"
        private const val RING_OUT = 50f
        private const val RING_DOWN = 30f

        /** Strokes per eraser command; the core's batch limit is 1,024. */
        private const val MAX_ERASE_BATCH = 1024
    }
}
