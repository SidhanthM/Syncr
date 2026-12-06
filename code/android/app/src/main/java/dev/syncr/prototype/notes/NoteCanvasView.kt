package dev.syncr.prototype.notes

import android.content.Context
import android.graphics.Canvas
import android.graphics.DashPathEffect
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.PointerIcon
import android.view.VelocityTracker
import android.view.ViewConfiguration
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.OverScroller
import androidx.compose.ui.graphics.toArgb
import dev.syncr.prototype.canvas.CanvasMode
import dev.syncr.prototype.canvas.UnitRect
import dev.syncr.core.Affine
import dev.syncr.core.Brush
import dev.syncr.prototype.link.InkMirror
import dev.syncr.prototype.ui.theme.DustyRose
import dev.syncr.prototype.ui.theme.PaperPalette
import kotlin.math.hypot
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/**
 * One continuous note canvas. Fingers navigate; the pen draws, erases or lassos. New ink freezes the
 * canvas mapping at pen-down and goes on the page under the pen (the first sheet where there is none);
 * existing ink keeps its sheet-local samples. AndroidX Ink strokes are disposable caches: canonical samples and sheet origins come from
 * the core, and new samples go out through [CanvasCallbacks.onStroke].
 *
 * This view routes input and draws; the screen sets it with [props] and [callbacks]. The work is in its collaborators:
 * [CanvasScene] (what to show), [CanvasViewport] and [PanZoomTracker] (navigation), [PenCapture] (pen gestures),
 * [CanvasSelection], [DryInkLayer] (rendering cache), [WetInkBridge] (front-buffer wet ink), [CanvasTyping] (typing on the
 * page), [CanvasPull] (pulling past the end) and [CanvasStylus] (the pen's button and hover).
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
            if (!value.sideButtonWheel) stylus.closeWheel(null)
            if (value.reading && !before.reading) { cancelGesture(); selection.clear(); stylus.closeWheel(null); if (typer.input.active) endTextEditing() }
            if (value.viewSettings != before.viewSettings) relayout()
            if (value.reading != before.reading || value.lassoBox != before.lassoBox) invalidate()
        }

    /** Where the text sits on the paper (its sheet's page place), and the other sheets' places relative to it, for free text. */
    internal var textOffset: Placement = 0f to 0f
        private set
    internal var textOffsets: Map<String, Placement> = emptyMap()
        private set
    internal var textSnapshot: dev.syncr.core.NoteSnapshot? = null
        private set

    /** The note's pages as laid out for these settings, and where the reader is among them. */
    internal val pages = PageNavigation()
    private val spots: List<PageSpot> get() = pages.spots
    private var inkSheet: String? = null
    private var inkShift: Placement = 0f to 0f
    private var titleDisplay: TitleDisplay? = null

    private val typer = CanvasTyping(this)
    private val stylus = CanvasStylus(context, { props }, { callbacks })
    /** The wheel's geometry, for the overlay that draws it. */
    val toolWheel: ToolWheel get() = stylus.wheel

    private fun relayout() {
        val before = currentPage()?.sheetId
        shown.forget() // the text and ink move with their pages: the next [update] rebuilds them
        layoutPages(); refreshGeometry()
        // A new layout shows the whole row of the page you were on (both pages of a pair), fitted to the width.
        before?.let { id ->
            goToPage(id)
            val spot = pages.spot(id)
            if (spot != null && width > 0) viewport.setMapping(PageNav.fitRow(spots.filter { it.row == spot.row }, width, height))
        }
    }

    /** Starts typing in block [draft] (see [CanvasTyping.begin]). */
    internal fun beginTextEditing(draft: TextDraft, value: String, state: (dev.syncr.prototype.editor.TextSel, Boolean, Boolean) -> Unit) = typer.begin(draft, value, state)
    internal val startedOnNewLine get() = typer.startedOnNewLine
    internal fun applyText(next: dev.syncr.prototype.editor.TextSel, step: Boolean = true) = typer.input.apply(next, step)
    internal fun currentText() = typer.input.current()
    internal fun undoText() = typer.input.undo()
    internal fun redoText() = typer.input.redo()
    internal fun resetText(value: String) = typer.input.reset(value)
    internal fun setTextInset(px: Int) { typer.input.bottomInset = px }
    /** Puts the keyboard away; the field, its caret and the editing session stay. */
    internal fun hideKeyboard() = typer.input.hideKeyboard()
    internal fun takeFreePlace(): FreePlace? = typer.takeFreePlace()
    /** The Type tool: typing starts where the caret was last, or on a new line at the end of the document. */
    fun startTyping() = typer.start()
    fun endTextEditing() = typer.end()
    fun setTextEditingEnabled(enabled: Boolean) = typer.input.setEnabled(enabled)

    /** The text layer shows the note as it is, leaving out the words of [editing], which the field above it shows. */
    internal fun showText(editing: String?) { textSnapshot?.let { text.show(it, contentDark, editing, titleDisplay, textOffsets) } }

    /** Transient viewport retained by the ViewModel across Activity recreation, never note data. */
    var restoredViewport: Pair<String, SheetMapping>? = null

    /** The ID the mirrored stroke in progress will be saved under, valid while [CanvasCallbacks.onStroke] runs; null if it is not mirrored. */
    var mirroredStrokeId: String? = null
        private set

    private var titleVisible = true
    private var underTop = false
    private var lastTy = Float.NaN
    private var penTouching = false
    /** Screen y of the last pen contact or typing tap: where the writer's attention was, for the title band to keep clear. */
    var lastWriteY = -1f
        private set
    private fun penContact(down: Boolean) { if (penTouching != down) { penTouching = down; callbacks.onPenContact(down) } }
    private var chromeAtDown = false
    private var selectionAtDown = false

    private val density = context.resources.displayMetrics.density
    private val slop = ViewConfiguration.get(context).scaledTouchSlop.toFloat()
    private val accent = DustyRose.toArgb()
    private var dark = false
    /** Whether what is written on the paper (ink and text) uses the dark theme's colours: the theme's, unless a page has a custom paper colour, which decides. */
    internal var contentDark = false
        private set

    private val scene = CanvasScene()
    private val shown = CanvasInputs()
    internal val viewport = CanvasViewport()

    /** The note's text and the companion's comments under the ink, built and recorded off the main thread. */
    private var textBottom = 0f
    internal val text: TextLayer = TextLayer(invalidate = ::invalidate, onExtent = { bottom ->
        textBottom = bottom
        refreshGeometry()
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
            for (block in blocks) text.bounds(block.id)?.let { put(block.id, Bounds(it.left + textOffset.first, it.top + textOffset.second, it.right + textOffset.first, it.bottom + textOffset.second)) }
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
        isHandedOff = scene::hasStrokeHandoff,
        invalidate = ::invalidate,
    )
    private val frame = NoteFrame()
    private val renderer = NoteRenderer(scene, text, dry, requestFrame = ::postInvalidateOnAnimation)
    /** The layer drawing the stroke under the pen. */
    private val wet = WetInkBridge(context, onFinished = dry::adoptWetStroke, invalidate = ::invalidate)

    /** What [renderer] asks of this view while it draws the note: the field's cut-out, the pen's and selection's changes to the ink, and the live stroke. */
    private val overlay = object : NoteOverlay {
        override val fieldBounds: RectF? get() = typer.input.bounds
        override val editingBlock: String? get() = typer.editingBlock
        override val inkMoving: Boolean get() = selection.gesture != null
        override val moving: Set<String> get() = if (selection.gesture != null) selection.ids else emptySet()
        override val movingBy: Affine? get() = selection.gesture
        override fun restyled(drawn: InkPreview): InkPreview = if (thicknessPreview.isEmpty()) drawn else thicknessPreview[drawn.id] ?: drawn
        override fun hidden(id: String): Boolean = id in pen.erased || wet.isFinishing(id)
        override fun placed(id: String, affine: Affine): Affine {
            var placed = affine
            selection.gesture?.let { gesture -> if (id in selection.ids) placed = compose(gesture, placed) }
            return placed
        }
        override fun drawLive(canvas: Canvas, sheetId: String?, scale: Float) {
            if (pen.mode == PenMode.INK && !wet.isDrawing && !wet.isAttached) {
                if (sheetId == null) pen.inkChannels()?.let { dry.drawLive(canvas, it, pen.brush, scale) }
                else if (inkSheet == sheetId) {
                    pen.inkChannels()?.let {
                        canvas.save()
                        canvas.translate(inkShift.first, inkShift.second)
                        dry.drawLive(canvas, it, pen.brush, scale)
                        canvas.restore()
                    }
                }
            }
        }
    }
    // Touch routing
    private enum class FingerMode { NONE, PAN, SELECTION, PINCH }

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
    private val pull: CanvasPull = CanvasPull(this, viewport, pages, scroller, { props.viewSettings.flip }, ::refreshGeometry, ::addPageAtEnd)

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
        addView(wet.view, LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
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
        val title = state.snapshot?.let { snap -> NoteLayout.titleDisplay(context, snap.title, snap.notebook, state.notes.firstOrNull { it.id == snap.noteId }?.modifiedAtMs) }
        if (!shown.changed(state, night, title)) return
        val noteId = state.snapshot?.noteId
        if (noteId != scene.noteId) startNote(noteId)
        dark = night
        textSnapshot = state.snapshot
        layoutPages()
        contentDark = NoteLayout.contentDark(spots, night)
        titleDisplay = title
        scene.load(state)
        selection.dropIfStale()
        refreshGeometry()
        goToPending()
        text.penBusy = { activePointer != -1 || android.os.SystemClock.uptimeMillis() - lastPenUp < dev.syncr.prototype.ui.theme.Motion.PEN_QUIET_MS }
        text.reduced = runCatching { dev.syncr.prototype.ui.theme.Motion.reducedMotion(context) }.getOrDefault(false)
        text.cellUnits = dev.syncr.prototype.stipple.Stipple.cellUnits(viewport.mapping?.scale ?: 1f, density)
        text.show(state.snapshot, contentDark, typer.editingBlock, titleDisplay, textOffsets)
        dry.show(scene.previews, contentDark)
        canvasMode?.let {
            canvasContentChanged()
            placeInitialView()
        }
        invalidate()
    }

    // ---- Pages ----

    /** Places the note's pages (the core's layout) and every sheet's offset. Cheap; the geometry follows in [refreshGeometry]. */
    private fun layoutPages() {
        val snapshot = textSnapshot
        pages.layout(snapshot, props.viewSettings)
        val layout = NoteLayout.of(snapshot, spots)
        scene.placement = layout.placement
        textOffset = layout.textOffset
        text.paper = layout.paper
        textOffsets = layout.textOffsets
    }

    /** The paper's rules for the viewport: the legacy column, the page list, or the canvas, whichever the note is. */
    internal fun refreshGeometry() {
        val next = when {
            textSnapshot?.kind == dev.syncr.core.NoteKind.CANVAS -> CanvasGeometry
            spots.isEmpty() -> scene.inkReach().let { PagedGeometry(maxOf(it.bottom, textBottom, typer.editorBottom), inkLeft = it.left, inkRight = it.right, inkInMargins = prefs.inkInMargins) }
            else -> PagedGeometry(0f, spots, pages.closedRow(props.viewSettings.flip))
        }
        viewport.setGeometry(next)
    }

    /** Text space (the text's own coordinates) to screen. */
    internal fun textMapping(m: SheetMapping? = viewport.mapping): SheetMapping? =
        m?.let { SheetMapping(it.scale, it.tx + textOffset.first * it.scale, it.ty + textOffset.second * it.scale) }

    private fun SheetMapping.shifted(by: Placement) = SheetMapping(scale, tx + by.first * scale, ty + by.second * scale)

    /** The page in view, or null on a legacy column or a canvas. */
    fun currentPage(): PageSpot? = viewport.mapping?.let { pages.currentPage(it, width, height) }

    /** Shows page [sheetId] from its top at the current zoom. */
    fun goToPage(sheetId: String) {
        val m = viewport.mapping ?: return
        val target = pages.goTo(sheetId, m.scale, props.viewSettings.flip, width, height) ?: return
        scroller.forceFinished(true)
        if (props.viewSettings.flip) refreshGeometry()
        viewport.setMapping(target)
        invalidate()
    }

    /** Asks for the page to be shown once the next snapshot has it (a page that was just added). */
    fun goToWhenAdded(sheetId: String) { pages.goToWhenAdded(sheetId); goToPending() }

    private fun goToPending() {
        val id = pages.takeArrived(hasSize = width != 0) ?: return
        goToPage(id)
    }

    fun fitPage(fit: PageFit) {
        val page = currentPage() ?: run { fit(); return }
        if (activePointer != -1) return
        scroller.forceFinished(true)
        viewport.setMapping(PageNav.showing(page, PageNav.fitScale(page, fit, width, height), width, height))
        invalidate()
    }

    /** One zoom button (on a canvas: the canvas's own step): ×1.25 about the view's centre, within 12%..1600%, snapping to fit-width within 5%. */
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
        var target = (m.scale * (if (up) Xn.ZOOM_STEP else 1f / Xn.ZOOM_STEP)).coerceIn(range)
        if (spots.isNotEmpty()) target = PageNav.snapToFit(target, viewport.fitScale)
        viewport.zoomTo(target, width / 2f, height / 2f)
        invalidate()
    }

    /** Zoom as xnotes percent, for the label. */
    fun zoomPercent(): Int = Math.round(Xn.zoomOf(viewport.mapping?.scale ?: 1f) * 100f)

    /** Adds a page after the current one, sized like it (A4 under a legacy column). */
    fun addPage() = requestAddPage(currentPage())

    private fun requestAddPage(after: PageSpot?) {
        if (props.reading) return
        val last = after ?: spots.lastOrNull()
        val sheet = last?.sheetId ?: scene.firstSheet ?: return
        callbacks.onAddPage(sheet)
    }

    private fun addPageAtEnd() = requestAddPage(spots.lastOrNull())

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
        if (pen.mode == PenMode.ERASE && !pen.rejected) commitErase(android.os.SystemClock.uptimeMillis(), force = true)
        eraseGesture = null
        wet.cancel()
        pen.cancel()
        cancelMirror()
        penContact(false)
        activePointer = -1
        selection.cancelGesture()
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
        val byId = scene.previews.filter { it.id in ids }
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

    /** Pastes Syncr's clipboard centred at a screen point, on the page there (kept on it when it fits). */
    fun pasteAt(sx: Float, sy: Float) {
        val m = viewport.mapping ?: return
        val at = m.toSheet(sx, sy)
        val page = if (canvasMode == null) pageAt(sx, sy) else null
        val sheet = page?.sheetId ?: scene.firstSheet ?: return
        val clamp = page?.let { Bounds(it.x, it.y, it.x + it.width, it.y + it.height) }
        selection.paste(at, sheet, clamp, ReadyIds::next)
        callbacks.onPasteOffer(null)
        invalidate()
    }

    /** Test hook: canvas units to view pixels. */
    internal fun canvasMapping(): SheetMapping? = viewport.mapping

    private fun startNote(noteId: String?) {
        cancelGesture()
        wet.clear()
        scene.clearHandoffs()
        dry.clearHandoffInk()
        deselect()
        viewport.reset(if (canvasMode != null) null else restoredViewport?.takeIf { it.first == noteId }?.second)
        if (canvasMode != null) { initialViewPending = true; autoMapping = null; viewSaved = null }
    }

    // ---- Lifecycle ----

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        cancelGesture()
        pull.forgetNumbers()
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
        pull.cancelAnimation()
        text.clear()
        shown.forget() // the text and, after a re-attach, the dry ink are rebuilt by the next [update]
        cancelGesture()
        wet.clear()
        dry.cancel()
        scope.cancel()
        super.onDetachedFromWindow()
    }

    override fun computeScroll() {
        if (scroller.computeScrollOffset()) {
            viewport.scrollTo(scroller.currX.toFloat(), scroller.currY.toFloat())
            postInvalidateOnAnimation()
        } else if (pages.glideEnded()) {
            refreshGeometry()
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
        val titleShown = real.toScreen(textOffset.first, textOffset.second + MacMetrics.TITLE_Y + 100f).second > 24f * density
        if (titleShown != titleVisible) { titleVisible = titleShown; post { callbacks.onTitleVisible(titleShown) } }
        if (!lastTy.isNaN() && real.ty != lastTy) callbacks.onScrolled(lastTy - real.ty)
        lastTy = real.ty
        val under = real.ty < -1f
        if (under != underTop) { underTop = under; post { callbacks.onContentUnderTop(under) } }
        }
        // A finger pulling past the end of the paper stretches what is drawn; the real mapping stays put.
        val m = pull.stretched(real)
        typer.input.position(m.shifted(textOffset), contentDark)
        frame.mapping = m; frame.width = width; frame.height = height; frame.density = density; frame.dark = dark
        frame.spots = spots; frame.textOffset = textOffset; frame.columnPaper = if (mode == null && spots.isEmpty()) viewport.geometry.paper else emptyList(); frame.canvasMode = mode
        renderer.draw(canvas, frame, overlay)
        if (mode != null) {
            drawLassoAndSelection(canvas, m)
            mode.drawMinimap(canvas, width, height, m, dark)
            return
        }
        drawLassoAndSelection(canvas, m)
        pull.drawHint(canvas, dark)
        reportPage(real)
    }

    private fun reportPage(real: SheetMapping) {
        val now = pages.pageChange(real, width, height) ?: return
        post { callbacks.onPages(now.first, now.second, now.third) }
    }

    /** What changed in the view since the last frame: the zoom for the toolbar, and a kept view once the finger rests. */
    private fun viewChanged(m: SheetMapping) {
        val mode = canvasMode ?: return
        val percent = mode.percent(m)
        if (percent != shownPercent) { shownPercent = percent; post { callbacks.onZoomPercent(percent) } }
        if (m != viewSaved) { removeCallbacks(saveView); postDelayed(saveView, SAVE_VIEW_MS) }
        autoMapping?.let { if (it != m) autoMapping = null }
    }

    /** What the lasso has taken so far: the path as drawn, or in Box mode the rectangle from where it began to where it is. */
    private fun lassoPolygon(): List<Pt> {
        val points = pen.lassoPoints
        if (!props.lassoBox || points.size < 2) return points.toList()
        val a = points.first(); val b = points.last()
        return listOf(a, b.first to a.second, b, a.first to b.second)
    }

    private fun drawLassoAndSelection(canvas: Canvas, m: SheetMapping) {
        if (pen.mode == PenMode.LASSO && pen.lassoPoints.size > 1) {
            if (props.lassoBox) canvas.drawPath(screenPath(lassoPolygon(), pen.frozen, close = true), dottedPaint)
            else canvas.drawPath(screenPath(pen.lassoPoints, pen.frozen, close = false), dottedPaint)
        }
        val frame = selection.frame(m)
        if (frame == null) { reportBox(null, false, null); return }
        selectionPaint.draw(canvas, frame, contentDark)
        reportBox(selectionPaint.bounds(frame, boxScratch), frame.dragging, selection.ink)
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
        // Finger selection/caret/IME gestures belong to the inline editor; a stylus still draws.
        if (typer.input.active && event.pointerCount == 1 && !isPenTool(event.getToolType(0))) return false
        return true
    }

    override fun onInterceptHoverEvent(event: MotionEvent) = true

    override fun onHoverEvent(event: MotionEvent): Boolean {
        if (isPenTool(event.getToolType(0))) PenPresence.shared.stylusSeen()
        if (props.reading || !isPenTool(event.getToolType(0))) return super.onHoverEvent(event)
        stylus.hover(event, width, height)
        return true
    }

    override fun onGenericMotionEvent(event: MotionEvent): Boolean {
        if (event.actionMasked == MotionEvent.ACTION_BUTTON_PRESS || event.actionMasked == MotionEvent.ACTION_BUTTON_RELEASE) {
            stylus.buttonEvent(event, width, height)
        }
        return super.onGenericMotionEvent(event)
    }

    override fun onWindowFocusChanged(hasWindowFocus: Boolean) {
        super.onWindowFocusChanged(hasWindowFocus)
        if (!hasWindowFocus) { stylus.setTemporaryEraser(false); stylus.closeWheel(null) }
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
            fingerMode = FingerMode.NONE
            tapCandidate = false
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
        if (mode == PenMode.LASSO && selection.beginGesture(x, y, viewport.mapping)) {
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
        if (!props.lasso) selection.clear()
        penInput.event = event
        sampler.begin(penInput) // the device's channels, once for the gesture
        // Ink is recorded in the local space of the page under the pen: the frozen mapping is shifted to that page, so the
        // wet layers, the mirror and the samples all work in sheet units, and the paper clip is that page's rect.
        val page = if (mode == PenMode.INK) pageAt(x, y) else null
        inkSheet = page?.sheetId ?: scene.firstSheet
        inkShift = page?.let { it.x to it.y } ?: (0f to 0f)
        pen.start(
            mode,
            if (mode == PenMode.INK) viewport.mapping!!.shifted(inkShift) else viewport.mapping!!,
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
            val clip = viewport.geometry.inkClip(penX, penY)?.let { CanvasRect(it.left - inkShift.first, it.top - inkShift.second, it.right - inkShift.first, it.bottom - inkShift.second) }
            wet.start(event, event.getPointerId(index), pen.frozen, width, height, clip, inkBrush, contentDark, prefs)
            startMirror(index)
        }
    }

    /** After the local wet ink has started: opens the mirrored stroke and sends the pen-down sample. */
    private fun startMirror(index: Int) {
        val target = props.mirror ?: return
        val note = scene.noteId ?: return
        // The page under the pen, in its own units: the Mac places the live ink on that page (or drops it while it has no such page yet).
        val sheet = inkSheet ?: scene.firstSheet ?: return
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
                        inkSheet?.let { sheet -> callbacks.onStroke(sheet, channels, pen.brush)?.also(scene::handOffStroke) }
                    }
                    wet.finish(event, preview)
                }
                PenMode.ERASE -> commitErase(event.eventTime, force = true)
                PenMode.LASSO -> selection.selectLasso(lassoPolygon(), keepShape = !props.lassoBox)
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
        selection.cancelGesture()
    }

    /**
     * Deletes what the eraser has swept so far, without waiting for the pen to lift: at most every
     * [ERASE_COMMIT_MS] while it moves, and once more at pen-up. Each commit is one Marks command in the
     * gesture's group. A refused commit keeps its strokes hidden and is retried on the next one.
     */
    private fun commitErase(now: Long, force: Boolean) {
        val ids = pen.uncommitted
        if (ids.isEmpty() || (!force && now - lastEraseCommit < ERASE_COMMIT_MS)) return
        val batch = ids.take(MAX_ERASE_BATCH).toSet()
        lastEraseCommit = now
        if (callbacks.onMarks(MarkEdit.Delete(batch, eraseGesture))) {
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
                pull.fingerDown()
                if (canvasMode?.hitsMinimap(event.x, event.y, width, height) == true) {
                    // The minimap: a touch (and a drag) centres the view on that spot, and is nothing else.
                    minimapDrag = true; tapCandidate = false; fingerMode = FingerMode.NONE
                    jumpFromMinimap(event.x, event.y)
                    return
                }
                tapStart = Triple(event.x, event.y, event.eventTime)
                tapCandidate = true
                velocity?.recycle()
                velocity = VelocityTracker.obtain().also { it.addMovement(event) }
                fingerMode = if (!props.reading && selection.beginGesture(event.x, event.y, viewport.mapping)) {
                    FingerMode.SELECTION
                } else {
                    if (!props.reading) postDelayed(longPress, ViewConfiguration.getLongPressTimeout().toLong())
                    FingerMode.PAN
                }
            }
            MotionEvent.ACTION_POINTER_DOWN -> {
                if (minimapDrag) return
                removeCallbacks(longPress)
                tapCandidate = false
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
                velocity?.addMovement(event)
                val start = tapStart
                if (start != null && hypot(event.x - start.first, event.y - start.second) > slop) {
                    removeCallbacks(longPress)
                    tapCandidate = false
                }
                when (fingerMode) {
                    FingerMode.SELECTION -> selection.updateGesture(event.x, event.y)
                    FingerMode.PINCH -> if (event.pointerCount >= 2) selection.updatePinch(event.getX(0), event.getY(0), event.getX(1), event.getY(1))
                    FingerMode.PAN -> { pan(event); pull.panned(event.eventTime) }
                    FingerMode.NONE -> Unit
                }
            }
            MotionEvent.ACTION_UP -> {
                if (minimapDrag) { minimapDrag = false; return }
                removeCallbacks(longPress)
                if (fingerMode == FingerMode.SELECTION || fingerMode == FingerMode.PINCH) {
                    selection.commitGesture()
                } else if (fingerMode == FingerMode.PAN) {
                    if (panZoom.zoomed) {
                        val (fx, fy) = panZoom.focus ?: (width / 2f to height / 2f)
                        viewport.setPull(0f, 0f)
                        settleZoom(fx, fy)
                    } else if (!tapCandidate) {
                        // One finger, or two that only scrolled: the page carries on at the speed it was let go.
                        velocity?.let { v ->
                            v.addMovement(event)
                            v.computeCurrentVelocity(1000)
                            val pair = pairVelocity?.takeIf { event.eventTime - it.third <= PAIR_LIFT_MS }
                            val vx = pair?.first ?: v.xVelocity
                            val vy = pair?.second ?: v.yVelocity
                            if (!pull.lift(vx, event.eventTime)) fling(vx, vy)
                        }
                    }
                }
                val start = tapStart
                if (tapCandidate && !props.reading && start != null && event.eventTime - start.third < ViewConfiguration.getTapTimeout() * 3L) {
                    viewport.mapping?.let { mapping ->
                        val (cx, cy) = mapping.toSheet(event.x, event.y)
                        val x = cx - textOffset.first; val y = cy - textOffset.second
                        val textTools = props.typing || (!props.lasso && !props.eraser)
                        val onStroke = strokeAt(event.x, event.y) != null
                        val action = TapRouter.route(y, TapContext(
                            palm = false, // fingers that land in the palm window never reach here
                            selection = selectionAtDown, chrome = chromeAtDown,
                            task = if (textTools) text.task(x, y) else null,
                            content = if (textTools && !onStroke) text.hit(x, y) else null,
                            onStroke = onStroke, typingAllowed = textTools, lines = text.lines(),
                            penOut = PenPresence.shared.out(), typingTool = props.typing,
                            lassoTool = props.lasso && !props.eraser, clipboard = SelectionClipboard.hasContent))
                        when (action) {
                            TapAction.Ignored -> Unit
                            is TapAction.Task -> callbacks.onTask(action.block, action.line)
                            is TapAction.Content -> { typer.tappedContent(event.x, event.y); lastWriteY = event.y; callbacks.onContent(action.target) }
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
        val id = strokeAt(start.first, start.second) ?: return
        val m = viewport.mapping ?: return
        if (!selection.selectStroke(id, m)) return
        performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
        // Keep holding and drag: the long-pressed stroke moves.
        if (selection.beginGesture(start.first, start.second, m)) fingerMode = FingerMode.SELECTION
        invalidate()
    }

    private fun isOnCanvas(x: Float, y: Float) = scene.firstSheet != null && viewport.contains(x, y)

    /** The page under a screen point, or null (a legacy column, a canvas, or the desk). */
    private fun pageAt(x: Float, y: Float): PageSpot? {
        if (spots.isEmpty()) return null
        val (cx, cy) = viewport.mapping?.toSheet(x, y) ?: return null
        return pages.pageAt(cx, cy)
    }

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

        /** Strokes per eraser command; the core's batch limit is 1,024. */
        private const val MAX_ERASE_BATCH = 1024
    }
}
