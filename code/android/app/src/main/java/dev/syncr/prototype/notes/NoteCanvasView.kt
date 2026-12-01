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
import dev.syncr.core.PullInput
import dev.syncr.core.pullThresholds
import dev.syncr.core.Brush
import dev.syncr.core.BrushFamily
import dev.syncr.core.BrushSize
import dev.syncr.core.InkColour
import dev.syncr.core.SampleChannels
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
 * the core, and new samples go out through [onStroke].
 *
 * This view routes input and draws; the work is in its collaborators: [CanvasScene] (what to show),
 * [CanvasViewport] and [PanZoomTracker] (navigation), [PenCapture] (pen gestures), [CanvasSelection],
 * [DryInkLayer] (rendering cache) and [WetInkBridge] (front-buffer wet ink).
 */
class NoteCanvasView(context: Context) : FrameLayout(context) {
    /** A finished stroke; returns the staged preview, or null when it was not staged. */
    var onStroke: (sheetId: String, SampleChannels, Brush) -> InkPreview? = { _, _, _ -> null }

    /** An eraser or selection edit; returns whether it was staged. */
    var onMarks: (MarkEdit) -> Boolean = { false }
    var onError: (String) -> Unit = {}

    /** Finger-tap commands (undo/redo). FIT is handled here and also reported. */
    var onTap: (TapCommand) -> Unit = {}
    var onContent: (ContentTarget) -> Unit = {}
    /** A tap on a rendered task box: the text block and the line to flip. */
    var onTask: (String, Int) -> Unit = { _, _ -> }
    private val textInput = CanvasTextInput(this)
    private var lastTextTap: Pair<Float, Float>? = null
    /** Where a tap on empty paper (or the Type tool) wants the caret; read once when the field opens. */
    private var caretWish: CaretWish? = null
    /** The field opened on a newline the tap added itself: nothing is stored unless something is typed. */
    internal var startedOnNewLine = false
        private set
    /** Where the caret was when typing last ended, for the Type tool to return to. */
    private var lastCaret: Int? = null
    private var editingBlock: String? = null
    private var editorBottom = 0f
    private var textSnapshot: dev.syncr.core.NoteSnapshot? = null
    /** Where the text sits on the paper (its sheet's page place), and the other sheets' places relative to it, for free text. */
    private var textOffset: Placement = 0f to 0f
    private var textOffsets: Map<String, Placement> = emptyMap()

    /** Reading settings for this note on this device (Single, Double, Cover; scroll or flip); setting them lays the pages out again. */
    var viewSettings = PageViewSettings()
        set(value) {
            if (field == value) return
            val before = currentPage()?.sheetId
            field = value
            shown.forget() // the text and ink move with their pages: the next [update] rebuilds them
            layoutPages(); refreshGeometry()
            // A new layout shows the whole row of the page you were on (both pages of a pair), fitted to the width.
            before?.let { id ->
                goToPage(id)
                val spot = pages.spot(id)
                if (spot != null && width > 0) viewport.setMapping(PageNav.fitRow(spots.filter { it.row == spot.row }, width, height))
            }
        }
    /** The note's pages as laid out for these settings, and where the reader is among them. */
    private val pages = PageNavigation()
    private val spots: List<PageSpot> get() = pages.spots
    /** Hears the page in view (index, count, sheet ID) whenever it changes. */
    var onPages: (Int, Int, String?) -> Unit = { _, _, _ -> }
    /** The page after which a new one goes; the core sizes it like that page (A4 under the legacy column). */
    var onAddPage: (after: String?) -> Unit = { _ -> }
    private var inkSheet: String? = null
    private var inkShift: Placement = 0f to 0f
    private var padShift: Placement = 0f to 0f
    /** A finger pulling past the end, judged by numbers taken from the core when the finger goes down and kept for the gesture. */
    private val pull = PagePull { pullThresholds(width.toFloat(), Xn.zoomOf(viewport.mapping?.scale ?: 1f) * 100f, PullInput.TOUCH, density) }
    /** Paginated with pages: a pull sideways flips. Otherwise a pull down past the end adds a page. */
    private fun flipMode() = viewSettings.flip && spots.isNotEmpty()
    private fun lastRow() = pages.onLastRow()
    private var pullAnimator: android.animation.ValueAnimator? = null
    private val hintPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { textAlign = Paint.Align.CENTER; textSize = 14f * context.resources.displayMetrics.scaledDensity }
    private var titleDisplay: TitleDisplay? = null

    /**
     * Starts typing in block [draft] (the note's document when it has no ID). Like Obsidian's reading view, the page is
     * zoomed so the text column fills the screen when the text would otherwise be under 15 sp; the zoom stays.
     */
    internal fun beginTextEditing(draft: TextDraft, value: String, state: (dev.syncr.prototype.editor.TextSel, Boolean, Boolean) -> Unit) {
        textInput.onState = state
        textInput.onPan = { dy -> viewport.navigate(0f, dy, 1f, 0f, 0f); invalidate() }
        textInput.onFling = { vy -> fling(0f, vy) }
        textInput.onExtent = { bottom -> editorBottom = if (bottom > 0f) bottom + 900f else 0f; refreshGeometry() }
        val block = textSnapshot?.textBlocks?.firstOrNull { it.id == draft.blockId }
        val document = block == null || block.role == dev.syncr.core.TextRole.DOCUMENT
        val place = draft.place?.takeIf { draft.blockId == null }
        val rect = draft.blockId?.let(text::bounds) ?: if (place != null) {
            // A new free block: its field sits where the tap was, the text 45 units below the block's origin as drawn.
            val (dx, dy) = textOffsets[place.sheetId] ?: (0f to 0f)
            RectF(place.x + dx, place.y + dy + 45f, place.x + dx + place.width, place.y + dy + 45f + 64f)
        } else if (document) {
            RectF(100f, 260f, (block?.width ?: 1600f) - 100f, 324f)
        } else {
            RectF(block!!.originX + block.transform.tx.toFloat(), block.originY + block.transform.ty.toFloat(),
                block.originX + block.transform.tx.toFloat() + block.width, block.originY + block.transform.ty.toFloat() + 64f)
        }
        editingBlock = draft.blockId ?: place?.blockId ?: textSnapshot?.textBlocks?.firstOrNull { it.role == dev.syncr.core.TextRole.DOCUMENT && !it.tombstone }?.id
        // Where the tap landed on the page, kept in canvas units so a zoom changes nothing about it.
        val sheetTap = lastTextTap?.let { textMapping()?.toSheet(it.first, it.second) } ?: (rect.left to rect.top)
        legibleZoom(rect, sheetTap)
        val extras = text.extras()?.takeIf { it.third == value }
        val placed = caretWish?.let { TapRouter.place(it, value) }
        startedOnNewLine = placed?.third == true
        textInput.begin(placed?.first ?: value, rect, sheetTap, dev.syncr.prototype.editor.EditorExtras(extras?.first.orEmpty(), extras?.second.orEmpty()), contentDark, placed?.second)
        lastTextTap = null; caretWish = null
        text.show(textSnapshot, contentDark, editingBlock, titleDisplay, textOffsets)
    }

    /** Zooms so the text column fills the width with a 16 dp gutter when body text would be under 15 sp (§5.3). */
    private fun legibleZoom(rect: RectF, anchor: Pair<Float, Float>) {
        val m = viewport.mapping ?: return
        val tm = textMapping() ?: return
        if (MacMetrics.BODY * m.scale / density >= LEGIBLE_SP) return
        val target = (width - 2f * GUTTER_DP * density) / rect.width()
        if (target <= m.scale) return
        viewport.fitText(target, GUTTER_DP * density - (rect.left + textOffset.first) * target, anchor.second + textOffset.second, tm.toScreen(anchor.first, anchor.second).second)
        invalidate()
    }

    internal fun applyText(next: dev.syncr.prototype.editor.TextSel, step: Boolean = true) = textInput.apply(next, step)
    internal fun currentText() = textInput.current()
    internal fun undoText() = textInput.undo()
    internal fun redoText() = textInput.redo()
    internal fun resetText(value: String) = textInput.reset(value)
    internal fun setTextInset(px: Int) { textInput.bottomInset = px }
    /** Puts the keyboard away; the field, its caret and the editing session stay. */
    internal fun hideKeyboard() = textInput.hideKeyboard()

    /** A new free text block the next editor opens on (set by a tap on a page other than the one the document lives on). */
    private var freePlace: FreePlace? = null
    private var pendingFreeTap: FreePlace? = null
    internal fun takeFreePlace(): FreePlace? = freePlace.also { freePlace = null }

    /** Where a tap on empty paper makes a free block: on a page that does not hold the document, at the tap. */
    private fun freePlaceAt(x: Float, y: Float): FreePlace? {
        val snapshot = textSnapshot ?: return null
        val (cx, cy) = viewport.mapping?.toSheet(x, y) ?: return null
        val page = pages.pageAt(cx, cy) ?: return null
        if (page.sheetId == PageNav.textSheet(snapshot, spots)) return null
        val ox = (cx - page.x).coerceIn(40f, maxOf(40f, page.width - 340f))
        val oy = (cy - page.y - 45f).coerceIn(0f, maxOf(0f, page.height - 140f))
        return FreePlace(page.sheetId, ox, oy, minOf(900f, page.width - ox - 40f).coerceAtLeast(300f), dev.syncr.core.newId())
    }

    /** The Type tool: typing starts where the caret was last, or on a new line at the end of the document. */
    fun startTyping() {
        if (reading) return
        if (canvasMode != null) {
            val m = viewport.mapping ?: return
            val (cx, cy) = m.toSheet(width * 0.1f, height * 0.3f)
            newFreeText(cx, cy)
            return
        }
        caretWish = lastCaret?.let { CaretWish.At(it) } ?: CaretWish.EndOfDocumentNewLine
        onContent(ContentTarget("", false))
    }

    fun endTextEditing() { if (textInput.active) lastCaret = textInput.current().end; textInput.end(); editingBlock = null; editorBottom = 0f; textSnapshot?.let { text.show(it, contentDark, null, titleDisplay, textOffsets) }
        refreshGeometry() }
    fun setTextEditingEnabled(enabled: Boolean) = textInput.setEnabled(enabled)

    /** Any new touch on the paper, e.g. to collapse floating tool chrome. */
    var onTouchStart: () -> Unit = {}

    /** Transient viewport retained by the ViewModel across Activity recreation, never note data. */
    var restoredViewport: Pair<String, SheetMapping>? = null
    var onViewportChanged: (String, SheetMapping) -> Unit = { _, _ -> }

    /** Number of selected strokes; 0 when nothing is selected. */
    var onSelection: (Int) -> Unit = {}

    /**
     * The live mirror to the Mac (wifi-link-v0 §3.4), or null. The pen thread only hands it samples; it never waits
     * (see [dev.syncr.prototype.link.PenFeed]).
     */
    var mirror: InkMirror? = null

    /** The ID the mirrored stroke in progress will be saved under, valid while [onStroke] runs; null if it is not mirrored. */
    var mirroredStrokeId: String? = null
        private set

    var brush = Brush(BrushFamily.PEN, BrushSize.MEDIUM, InkColour.INK)
    var eraser = false
    var lasso = false
    /** The Type tool is active: finger taps type whatever the last pen tool was, and the pen still draws with it. */
    var typing = false
    /** The tool bar, its options or a menu is open (set by the screen); a tap that lands while it is only dismisses it. */
    var chromeOpen = false
    /** Hears whether the page's own title is on screen (the title chip hides while it is). */
    var onTitleVisible: (Boolean) -> Unit = {}
    private var titleVisible = true
    /** Hears whether the page is scrolled, so that content sits under the status bar. */
    var onContentUnderTop: (Boolean) -> Unit = {}
    private var underTop = false
    /** Hears the page scroll: positive pixels when it moves toward the end of the note (reading down), negative back up. */
    var onScrolled: (Float) -> Unit = {}
    private var lastTy = Float.NaN
    /** Hears the pen touch down or lift, so the sticky title can step aside. */
    var onPenContact: (down: Boolean) -> Unit = {}
    /**
     * Read mode: the pen pans and zooms like a finger and nothing is written, erased, selected, typed or flipped. Set by the screen
     * from the note's per-device choice; turning it on abandons whatever gesture, selection or open field there was.
     */
    var reading = false
        set(value) {
            if (field == value) return
            field = value
            if (value) { cancelGesture(); selection.clear(); closeWheel(null); if (textInput.active) endTextEditing() }
            invalidate()
        }
    private var penTouching = false
    /** Screen y of the last pen contact or typing tap: where the writer's attention was, for the title band to keep clear. */
    var lastWriteY = -1f
        private set
    private fun penContact(down: Boolean) { if (penTouching != down) { penTouching = down; onPenContact(down) } }
    private var chromeAtDown = false
    private var selectionAtDown = false
    private var fitTookTap = false
    private val startTypingNow = Runnable { startTypingPending() }
    private var pendingWish: CaretWish? = null

    // Settings → Pen & gestures (ui/AppPreferences.kt), pushed in by NoteScreen.
    var sideButtonErases = true
        set(value) {
            field = value
            if (!value) setTemporaryEraser(false)
        }
    /** The side button opens the tool wheel (Settings → Pen & gestures) instead of erasing while held. */
    var sideButtonWheel = false
        set(value) {
            field = value
            if (!value) closeWheel(null)
        }
    /** The tool wheel's moves, for the overlay that draws it; [WheelEvent.Closed] carries the tool chosen. */
    var onWheel: (WheelEvent) -> Unit = {}
    /** The wheel's geometry, for the overlay that draws it. */
    val toolWheel: ToolWheel get() = wheel
    private val wheel by lazy { ToolWheel(arm = 88 * density, slotRadius = 26 * density, centreRadius = 28 * density, outerRadius = 128 * density) }
    /** The side button as last seen, so each press acts once; the pen is hovering (not touching); a touch that met the open wheel is swallowed to its end. */
    private var wheelButtonDown = false
    private var penHovering = false
    private var wheelTouch = false
    private var wheelAim = WheelTool.PEN
    private var wheelX = 0f
    private var wheelY = 0f

    /**
     * The side button held while the pen hovers opens the wheel round it; letting go chooses the tool aimed at, at once (a tap is the
     * pen, a flick towards a tool and let go is that tool).
     */
    private fun wheelButton(event: MotionEvent) {
        val down = (event.buttonState and MotionEvent.BUTTON_STYLUS_PRIMARY) != 0
        if (down == wheelButtonDown) return
        wheelButtonDown = down
        if (!down) { if (wheel.open) closeWheel(wheel.aim(wheelX, wheelY)); return }
        if (wheel.open || !sideButtonWheel || reading || !penHovering) return
        wheelX = event.getX(0); wheelY = event.getY(0)
        wheel.open(wheelX, wheelY, width.toFloat(), height.toFloat())
        wheelAim = wheel.aim(wheelX, wheelY)
        onWheel(WheelEvent.Opened(wheel.cx, wheel.cy, wheelX, wheelY))
        onWheel(WheelEvent.Aim(wheelAim))
    }

    /** The hovering pen over the open wheel: what letting go would choose follows it. */
    private fun wheelHover(x: Float, y: Float) {
        wheelX = x; wheelY = y
        onWheel(WheelEvent.Moved(x, y))
        val aim = wheel.aim(x, y)
        if (aim != wheelAim) { wheelAim = aim; onWheel(WheelEvent.Aim(aim)) }
    }

    private fun closeWheel(chosen: WheelTool?) {
        if (!wheel.open) return
        wheel.close()
        onWheel(WheelEvent.Closed(chosen))
    }

    /** A touch while the wheel is open picks with the pen (the tool under it, or the nearest), or dismisses with a finger; it draws nothing. */
    private fun wheelTouch(event: MotionEvent) {
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                wheelTouch = true; penHovering = false
                closeWheel(if (isPenTool(event.getToolType(0))) wheel.pick(event.x, event.y) else null)
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> wheelTouch = false
        }
    }

    /** Transient hardware override only; never changes the owner's selected tool. */
    var onTemporaryEraser: (Boolean) -> Unit = {}
    private var temporaryEraser = false
    private fun setTemporaryEraser(active: Boolean) {
        if (temporaryEraser == active) return
        temporaryEraser = active
        onTemporaryEraser(active)
    }
    private fun updateTemporaryEraser(event: MotionEvent) {
        if (reading) return
        val pen = (0 until event.pointerCount).any { isPenTool(event.getToolType(it)) }
        if (pen) setTemporaryEraser(sideButtonErases &&
            (event.buttonState and MotionEvent.BUTTON_STYLUS_PRIMARY) != 0)
    }
    var doubleTapFit = true
    var palmMs = PALM_MS

    private val density = context.resources.displayMetrics.density
    private val slop = ViewConfiguration.get(context).scaledTouchSlop.toFloat()
    private val accent = DustyRose.toArgb()
    private var dark = false
    /** Whether what is written on the paper (ink and text) uses the dark theme's colours: the theme's, unless a page has a custom paper colour, which decides. */
    private var contentDark = false

    private val scene = CanvasScene()
    private val shown = CanvasInputs()
    private val viewport = CanvasViewport()

    /** The note's text and the companion's comments under the ink, built and recorded off the main thread. */
    private var textBottom = 0f
    private val text = TextLayer(invalidate = ::invalidate, onExtent = { bottom ->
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
        onMarks = { onMarks(it) },
        onCount = { onSelection(it) },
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
    /** The Lasso tool selects by dragging a rectangle instead of drawing a path (remembered by the tool's options). */
    var lassoBox = false
    /** Hears the selection box's place on screen (null when nothing is selected) and whether a gesture is moving it. */
    var onSelectionBox: (RectF?, Boolean, dev.syncr.core.Brush?) -> Unit = { _, _, _ -> }
    /** Hears where the Paste pill should appear (screen pixels), or null when it should go. */
    var onPasteOffer: (Pair<Float, Float>?) -> Unit = {}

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
    private val wetBridge = WetInkBridge(context, onFinished = dry::adoptWetStroke, invalidate = ::invalidate)
    private val pad = FrontInkPad(context, onFinished = dry::adoptWetStroke, invalidate = ::invalidate)

    /** The layer drawing the stroke under the pen: chosen at each pen-down, the bridge until the first one. */
    private var wet: WetInk = wetBridge

    /** What [renderer] asks of this view while it draws the note: the field's cut-out, the pen's and selection's changes to the ink, and the live stroke. */
    private val overlay = object : NoteOverlay {
        override val fieldBounds: RectF? get() = textInput.bounds
        override val editingBlock: String? get() = this@NoteCanvasView.editingBlock
        override val inkMoving: Boolean get() = selection.gesture != null
        override val moving: Set<String> get() = if (selection.gesture != null) selection.ids else emptySet()
        override val movingBy: Affine? get() = selection.gesture
        override fun restyled(drawn: InkPreview): InkPreview = if (thicknessPreview.isEmpty()) drawn else thicknessPreview[drawn.id] ?: drawn
        override fun hidden(id: String): Boolean = id in pen.erased || wetBridge.isFinishing(id) || pad.isFinishing(id)
        override fun placed(id: String, affine: Affine): Affine {
            var placed = affine
            selection.gesture?.let { gesture -> if (id in selection.ids) placed = compose(gesture, placed) }
            return placed
        }
        override fun drawLive(canvas: Canvas, sheetId: String?, scale: Float) {
            if (pen.mode == PenMode.INK && !wet.isDrawing && !wetBridge.isAttached) {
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
    private val hoverIcon = StylusHoverIcon(density)

    // Touch routing
    private enum class FingerMode { NONE, PAN, SELECTION, PINCH }

    /** Pointer ID of the pen in contact, or -1. */
    private var activePointer = -1

    /** An ink stroke is being sent to [mirror]. */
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
        setWillNotDraw(false)
        addView(wetBridge.view, LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        // Hidden until the setting is on, so with it off there is no second surface at all.
        addView(pad.view, LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        contentDescription = "Note canvas. Stylus draws; one finger scrolls, pinch zooms. " +
            "Two-finger tap undoes, three-finger tap redoes, double-tap empty paper to fit the page, long-press selects a stroke."
        isFocusable = true
    }

    // ---- The unbounded canvas (canvas kind) ----

    /** Set once by the canvas editor: this view then has no page, no clip and no navigation limits (see [CanvasMode]). */
    internal var canvasMode: CanvasMode? = null
        private set
    /** Hears the zoom as a percentage whenever it changes, for the toolbar. */
    var onZoomPercent: (Int) -> Unit = {}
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
        doubleTapFit = false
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
        text.show(state.snapshot, contentDark, editingBlock, titleDisplay, textOffsets)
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
        pages.layout(snapshot, viewSettings)
        val layout = NoteLayout.of(snapshot, spots)
        scene.placement = layout.placement
        textOffset = layout.textOffset
        text.paper = layout.paper
        textOffsets = layout.textOffsets
    }

    /** The paper's rules for the viewport: the legacy column, the page list, or the canvas, whichever the note is. */
    private fun refreshGeometry() {
        val next = when {
            textSnapshot?.kind == dev.syncr.core.NoteKind.CANVAS -> CanvasGeometry
            spots.isEmpty() -> PagedGeometry(maxOf(scene.lowestInk(), textBottom, editorBottom))
            else -> PagedGeometry(0f, spots, pages.closedRow(viewSettings.flip))
        }
        viewport.setGeometry(next)
    }

    /** Text space (the text's own coordinates) to screen. */
    private fun textMapping(m: SheetMapping? = viewport.mapping): SheetMapping? =
        m?.let { SheetMapping(it.scale, it.tx + textOffset.first * it.scale, it.ty + textOffset.second * it.scale) }

    private fun SheetMapping.shifted(by: Placement) = SheetMapping(scale, tx + by.first * scale, ty + by.second * scale)

    /** The page in view, or null on a legacy column or a canvas. */
    fun currentPage(): PageSpot? = viewport.mapping?.let { pages.currentPage(it, width, height) }

    /** Shows page [sheetId] from its top at the current zoom. */
    fun goToPage(sheetId: String) {
        val m = viewport.mapping ?: return
        val target = pages.goTo(sheetId, m.scale, viewSettings.flip, width, height) ?: return
        scroller.forceFinished(true)
        if (viewSettings.flip) refreshGeometry()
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
        if (reading) return
        val last = after ?: spots.lastOrNull()
        val sheet = last?.sheetId ?: scene.firstSheet ?: return
        onAddPage(sheet)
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
        setTemporaryEraser(false)
        if (pen.mode == PenMode.ERASE && !pen.rejected) commitErase(android.os.SystemClock.uptimeMillis(), force = true)
        eraseGesture = null
        cancelWet()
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
    fun duplicateSelection() { selection.duplicate { dev.syncr.core.newId() }; invalidate() }

    /** Pastes Syncr's clipboard centred at a screen point, on the page there (kept on it when it fits). */
    fun pasteAt(sx: Float, sy: Float) {
        val m = viewport.mapping ?: return
        val at = m.toSheet(sx, sy)
        val page = if (canvasMode == null) pageAt(sx, sy) else null
        val sheet = page?.sheetId ?: scene.firstSheet ?: return
        val clamp = page?.let { Bounds(it.x, it.y, it.x + it.width, it.y + it.height) }
        selection.paste(at, sheet, clamp) { dev.syncr.core.newId() }
        onPasteOffer(null)
        invalidate()
    }

    /** Test hook: canvas units to view pixels. */
    internal fun canvasMapping(): SheetMapping? = viewport.mapping

    private fun startNote(noteId: String?) {
        cancelGesture()
        clearWet()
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
        if (textInput.active) post { textInput.ensureCaretVisible() }
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        if (!scope.isActive) {
            scope = mainScope()
            dry.forgetPreviews()
        }
        scope.launch { InkPreferencesStore.state(context).collect { prefs = it; pad.settingOn = it.frontBufferInk } }
        post { wetBridge.eagerInit() } // children attach after this callback
    }

    override fun onDetachedFromWindow() {
        removeCallbacks(saveView); saveViewNow()
        removeCallbacks(startTypingNow)
        text.clear()
        shown.forget() // the text and, after a re-attach, the dry ink are rebuilt by the next [update]
        cancelGesture()
        clearWet()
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

    /** Haptic tick when a pull crosses the point where letting go will act. */
    private fun checkPullHaptic() {
        if (pull.arm(flipMode(), viewport.pullX, viewport.pullY)) performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
    }

    /**
     * The finger lifted after a pan. Past the end of the document, a deep enough pull adds a page (vertical), and in paginated
     * mode a pull past the row's edge flips ([PagePull.lift]); either way the stretch springs back. True when the lift was used
     * that way, so no fling follows.
     */
    private fun liftPull(vx: Float, now: Long): Boolean {
        val flip = flipMode()
        when (pull.lift(flip, viewport.pullX, viewport.pullY, vx, now, flip && lastRow())) {
            PagePull.Lift.UNUSED -> { viewport.setPull(0f, 0f); return false }
            PagePull.Lift.NEXT -> { flipRow(+1); return true }
            PagePull.Lift.PREVIOUS -> { flipRow(-1); return true }
            PagePull.Lift.ADD -> addPageAtEnd()
            PagePull.Lift.SPRING -> Unit
        }
        springBack()
        return true
    }

    private fun springBack() {
        pullAnimator?.cancel()
        val x0 = viewport.pullX; val y0 = viewport.pullY
        if (x0 == 0f && y0 == 0f) return
        if (dev.syncr.prototype.ui.theme.Motion.reducedMotion(context)) { viewport.setPull(0f, 0f); invalidate(); return }
        pullAnimator = android.animation.ValueAnimator.ofFloat(1f, 0f).apply {
            duration = 180
            addUpdateListener { viewport.setPull(x0 * it.animatedValue as Float, y0 * it.animatedValue as Float); invalidate() }
            start()
        }
    }

    /** Paginated mode: to the next or previous row of pages, the page's top-left in view, with a short glide. */
    private fun flipRow(delta: Int) {
        val real = viewport.mapping ?: return
        val shown = stretched(real)
        viewport.setPull(0f, 0f)
        val end = pages.flip(delta, shown.scale, width, height)
        if (end == null) { viewport.setMapping(shown); springBack(); return }
        refreshGeometry() // the whole strip while gliding
        viewport.setMapping(shown)
        scroller.forceFinished(true)
        scroller.startScroll(shown.tx.toInt(), shown.ty.toInt(), (end.tx - shown.tx).toInt(), (end.ty - shown.ty).toInt(), 260)
        postInvalidateOnAnimation()
    }

    // ---- Drawing ----

    override fun onDraw(canvas: Canvas) {
        val mode = canvasMode
        if (mode == null) renderer.drawDesk(canvas, dark)
        val real = viewport.mapping ?: return
        scene.noteId?.let { onViewportChanged(it, real) }
        pad.viewMayHaveChanged(real.shifted(padShift), width, height) // a moved canvas hands the pad's strokes to dry ink first
        if (mode != null) viewChanged(real)
        else {
        // The page's own title (canvas y 70 to about 165) hides the floating title chip while any of it is on screen.
        val titleShown = real.toScreen(textOffset.first, textOffset.second + MacMetrics.TITLE_Y + 100f).second > 24f * density
        if (titleShown != titleVisible) { titleVisible = titleShown; post { onTitleVisible(titleShown) } }
        if (!lastTy.isNaN() && real.ty != lastTy) onScrolled(lastTy - real.ty)
        lastTy = real.ty
        val under = real.ty < -1f
        if (under != underTop) { underTop = under; post { onContentUnderTop(under) } }
        }
        // A finger pulling past the end of the paper stretches what is drawn; the real mapping stays put.
        val m = stretched(real)
        textInput.position(m.shifted(textOffset), contentDark)
        frame.mapping = m; frame.width = width; frame.height = height; frame.density = density; frame.dark = dark
        frame.spots = spots; frame.textOffset = textOffset; frame.columnPaper = if (mode == null && spots.isEmpty()) viewport.geometry.paper else emptyList(); frame.canvasMode = mode
        renderer.draw(canvas, frame, overlay)
        if (mode != null) {
            drawLassoAndSelection(canvas, m)
            mode.drawMinimap(canvas, width, height, m, dark)
            return
        }
        drawLassoAndSelection(canvas, m)
        drawPullHint(canvas)
        reportPage(real)
    }

    /** The mapping as drawn: the real one, stretched by a finger pulling past the end (vertical scroll) or flipping (paginated). */
    private fun stretched(m: SheetMapping): SheetMapping {
        val px = viewport.pullX; val py = viewport.pullY
        if (px == 0f && py <= 0f) return m
        return pull.stretched(m, flipMode(), px, py)
    }

    /** What the stretch is for, said in the space it opens at the bottom (or the side): pull to add, release to add. */
    private fun drawPullHint(canvas: Canvas) {
        val flip = flipMode()
        val armed = pull.hint(flip, viewport.pullX, viewport.pullY, flip && lastRow()) ?: return
        hintPaint.color = if (armed) accent else PaperPalette.quiet(dark)
        val text = if (armed) "Release to add a page" else "Pull to add a page"
        if (!flip) canvas.drawText(text, width / 2f, height - 20f * density, hintPaint)
        else canvas.drawText(text, width - 90f * density, height / 2f, hintPaint)
    }

    private fun reportPage(real: SheetMapping) {
        val now = pages.pageChange(real, width, height) ?: return
        post { onPages(now.first, now.second, now.third) }
    }

    /** What changed in the view since the last frame: the zoom for the toolbar, and a kept view once the finger rests. */
    private fun viewChanged(m: SheetMapping) {
        val mode = canvasMode ?: return
        val percent = mode.percent(m)
        if (percent != shownPercent) { shownPercent = percent; post { onZoomPercent(percent) } }
        if (m != viewSaved) { removeCallbacks(saveView); postDelayed(saveView, SAVE_VIEW_MS) }
        autoMapping?.let { if (it != m) autoMapping = null }
    }

    /** What the lasso has taken so far: the path as drawn, or in Box mode the rectangle from where it began to where it is. */
    private fun lassoPolygon(): List<Pt> {
        val points = pen.lassoPoints
        if (!lassoBox || points.size < 2) return points.toList()
        val a = points.first(); val b = points.last()
        return listOf(a, b.first to a.second, b, a.first to b.second)
    }

    private fun drawLassoAndSelection(canvas: Canvas, m: SheetMapping) {
        if (pen.mode == PenMode.LASSO && pen.lassoPoints.size > 1) {
            if (lassoBox) canvas.drawPath(screenPath(lassoPolygon(), pen.frozen, close = true), dottedPaint)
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
        post { onSelectionBox(sent, dragging, ink) }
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
        if (textInput.active && event.pointerCount == 1 && !isPenTool(event.getToolType(0))) return false
        return true
    }

    override fun onInterceptHoverEvent(event: MotionEvent) = true

    override fun onHoverEvent(event: MotionEvent): Boolean {
        if (isPenTool(event.getToolType(0))) PenPresence.shared.stylusSeen()
        if (reading || !isPenTool(event.getToolType(0))) return super.onHoverEvent(event)
        penHovering = event.actionMasked != MotionEvent.ACTION_HOVER_EXIT
        // The open wheel takes the hover: the pen aims at the tools, not the paper. Moved first, so a release in this event picks where
        // the pen is. The pen leaving the screen's reach with the button held closes it with nothing changed.
        if (wheel.open) {
            if (!penHovering) { closeWheel(null); wheelButtonDown = false; return true }
            wheelHover(event.x, event.y)
        }
        wheelButton(event)
        if (wheel.open) return true
        if (event.actionMasked == MotionEvent.ACTION_HOVER_EXIT) setTemporaryEraser(false)
        else updateTemporaryEraser(event)
        return true
    }

    override fun onGenericMotionEvent(event: MotionEvent): Boolean {
        if (event.actionMasked == MotionEvent.ACTION_BUTTON_PRESS || event.actionMasked == MotionEvent.ACTION_BUTTON_RELEASE) {
            if (isPenTool(event.getToolType(0))) wheelButton(event)
            updateTemporaryEraser(event)
        }
        return super.onGenericMotionEvent(event)
    }

    override fun onWindowFocusChanged(hasWindowFocus: Boolean) {
        super.onWindowFocusChanged(hasWindowFocus)
        if (!hasWindowFocus) { setTemporaryEraser(false); closeWheel(null) }
    }

    override fun onResolvePointerIcon(event: MotionEvent, pointerIndex: Int): PointerIcon? {
        if (reading || !isPenTool(event.getToolType(pointerIndex))) return super.onResolvePointerIcon(event, pointerIndex)
        // No pen cursor while the wheel is open: only the tools show.
        if (wheel.open) return PointerIcon.getSystemIcon(context, PointerIcon.TYPE_NULL)
        val scale = viewport.mapping?.scale ?: return super.onResolvePointerIcon(event, pointerIndex)
        val units = when {
            eraser || temporaryEraser -> ERASER_HOVER_UNITS
            lasso -> 0f
            else -> brushWidth(brush)
        }
        val selecting = lasso && !eraser && !temporaryEraser
        val colour = if (selecting) accent else PaperPalette.quiet(dark)
        return hoverIcon.icon(units * scale, colour, dashed = selecting)
    }

    override fun onTouchEvent(event: MotionEvent): Boolean = trace(TraceNames.TOUCH_INPUT) { handleTouch(event) }

    private fun handleTouch(event: MotionEvent): Boolean {
        if (wheel.open || wheelTouch) { wheelTouch(event); return true }
        if (event.actionMasked == MotionEvent.ACTION_DOWN) penHovering = false
        updateTemporaryEraser(event)
        if (isPenTool(event.getToolType(0))) PenPresence.shared.stylusSeen()
        if (scene.closing) {
            cancelGesture()
            return true
        }
        val action = event.actionMasked
        if (action == MotionEvent.ACTION_DOWN) {
            // What was open when the finger landed decides whether its tap only dismisses; landing folds it.
            chromeAtDown = chromeOpen; selectionAtDown = selection.ids.isNotEmpty(); fitTookTap = false
            onPasteOffer(null)
            removeCallbacks(startTypingNow); pendingWish = null // a second touch within the double-tap window cancels typing
            onTouchStart()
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
            palmBlocked = !reading && isRestingPalm(isPenTool(event.getToolType(0)), event.eventTime, lastPenUp, palmMs)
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
        if (down && !reading && isPenTool(event.getToolType(actionIndex))) {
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
                if (mirroring) mirror?.flush() // one frame per input batch, after the local ink has drawn
                if (pen.mode == PenMode.ERASE && action == MotionEvent.ACTION_MOVE) commitErase(event.eventTime, force = false)
            }
            if (penLifted) {
                lastWriteY = event.getY(index)
                penUp(event)
                penContact(false)
                lastPenUp = event.eventTime
            }
        } else if (!palmBlocked && (reading || (0 until event.pointerCount).all { event.getToolType(it) == MotionEvent.TOOL_TYPE_FINGER })) {
            pad.forceHandover() // a pan, zoom or selection move is coming: the pad's strokes go to dry ink first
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
            eraserSelected = eraser,
            lassoSelected = lasso,
            eraserEnd = event.getToolType(index) == MotionEvent.TOOL_TYPE_ERASER,
            sideButtonHeld = (event.buttonState and MotionEvent.BUTTON_STYLUS_PRIMARY) != 0,
            sideButtonErases = sideButtonErases,
        )
        pen.begin(prefs.drawn(brush)) // the stroke is stored with this look and feel; later settings never restyle it
        if (mode == PenMode.LASSO && selection.beginGesture(x, y, viewport.mapping)) {
            pen.startSelectionGesture()
            return
        }
        if (!isOnCanvas(x, y)) {
            pen.ignore()
            return
        }
        if (!lasso) selection.clear()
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
            val solid = pen.brush.family != BrushFamily.HIGHLIGHTER && (inkBrush.colorIntArgb ushr 24) == 0xff
            padShift = inkShift
            pad.viewMayHaveChanged(pen.frozen, width, height)
            wet = if (chooseWetPath(prefs.frontBufferInk, FrontInkPad.available != false, rotation == 0f, solid, pad.canStart(pen.frozen, width, height)) == WetPath.PAD) pad else wetBridge
            val (penX, penY) = viewport.mapping!!.toSheet(x, y)
            val clip = viewport.geometry.inkClip(penX, penY)?.let { CanvasRect(it.left - inkShift.first, it.top - inkShift.second, it.right - inkShift.first, it.bottom - inkShift.second) }
            wet.start(event, event.getPointerId(index), pen.frozen, width, height, clip, inkBrush, contentDark, prefs)
            startMirror(index)
        }
    }

    /** After the local wet ink has started: opens the mirrored stroke and sends the pen-down sample. */
    private fun startMirror(index: Int) {
        val target = mirror ?: return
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

    private fun cancelWet() {
        wetBridge.cancel()
        pad.cancel()
    }

    private fun clearWet() {
        wetBridge.clear()
        pad.clear()
    }

    private fun cancelMirror() {
        if (mirroring) mirror?.cancel()
        mirroring = false
    }

    private fun penUp(event: MotionEvent) {
        if (!pen.rejected) {
            when (pen.mode) {
                PenMode.INK -> {
                    val preview = pen.inkChannels()?.let { channels ->
                        inkSheet?.let { sheet -> onStroke(sheet, channels, pen.brush)?.also(scene::handOffStroke) }
                    }
                    wet.finish(event, preview)
                }
                PenMode.ERASE -> commitErase(event.eventTime, force = true)
                PenMode.LASSO -> selection.selectLasso(lassoPolygon(), keepShape = !lassoBox)
                PenMode.SELECTION -> selection.commitGesture()
                PenMode.NONE, PenMode.IGNORED -> Unit
            }
        }
        if (mirroring) {
            if (pen.mode == PenMode.INK && !pen.rejected) mirror?.end() else mirror?.cancel()
            mirroring = false
        }
        mirroredStrokeId = null
        eraseGesture = null
        cancelWet()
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
        if (onMarks(MarkEdit.Delete(batch, eraseGesture))) {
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
                    .also { if (it == null && mirroring) { val m = mirror; if (m != null) mirrorSample(m) } }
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
            cancelWet()
            selection.cancelGesture()
            onError(rejection)
        }
    }

    private fun finger(event: MotionEvent) {
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                pullAnimator?.cancel(); viewport.setPull(0f, 0f); pull.fingerDown()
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
                fingerMode = if (!reading && selection.beginGesture(event.x, event.y, viewport.mapping)) {
                    FingerMode.SELECTION
                } else {
                    if (!reading) postDelayed(longPress, ViewConfiguration.getLongPressTimeout().toLong())
                    FingerMode.PAN
                }
            }
            MotionEvent.ACTION_POINTER_DOWN -> {
                if (minimapDrag) return
                removeCallbacks(longPress)
                tapCandidate = false
                // Two fingers on a selection scale it (from where a drag had moved it); anywhere else they navigate.
                val mx = (event.getX(0) + event.getX(1)) / 2; val my = (event.getY(0) + event.getY(1)) / 2
                if (event.pointerCount == 2 && !reading && (fingerMode == FingerMode.SELECTION || selection.pinchable(mx, my, viewport.mapping)) &&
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
                    FingerMode.PAN -> { pan(event); pull.moved(event.eventTime); checkPullHaptic() }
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
                            if (!liftPull(vx, event.eventTime)) fling(vx, vy)
                        }
                    }
                }
                val start = tapStart
                if (tapCandidate && !reading && start != null && event.eventTime - start.third < ViewConfiguration.getTapTimeout() * 3L) {
                    viewport.mapping?.let { mapping ->
                        val (cx, cy) = mapping.toSheet(event.x, event.y)
                        val x = cx - textOffset.first; val y = cy - textOffset.second
                        val textTools = typing || (!lasso && !eraser)
                        val onStroke = strokeAt(event.x, event.y) != null
                        val action = TapRouter.route(y, TapContext(
                            palm = false, // fingers that land in the palm window never reach here
                            selection = selectionAtDown, chrome = chromeAtDown,
                            task = if (textTools) text.task(x, y) else null,
                            content = if (textTools && !onStroke) text.hit(x, y) else null,
                            onStroke = onStroke, typingAllowed = textTools, lines = text.lines(),
                            penOut = PenPresence.shared.out(), typingTool = typing,
                            lassoTool = lasso && !eraser, clipboard = SelectionClipboard.hasContent))
                        when (action) {
                            TapAction.Ignored -> Unit
                            is TapAction.Task -> onTask(action.block, action.line)
                            is TapAction.Content -> { lastTextTap = event.x to event.y; lastWriteY = event.y; onContent(action.target) }
                            is TapAction.Type -> if (canvasMode != null) {
                                lastTextTap = event.x to event.y; lastWriteY = event.y
                                newFreeText(x, y)
                            } else {
                                pendingFreeTap = freePlaceAt(event.x, event.y)
                                lastTextTap = event.x to event.y
                                val wait = typingWaitMs(doubleTapFit, typing, ViewConfiguration.getDoubleTapTimeout().toLong())
                                if (fitTookTap) Unit
                                else if (wait == 0L) { pendingWish = action.wish; startTypingPending() }
                                else { pendingWish = action.wish; postDelayed(startTypingNow, wait) }
                            }
                            TapAction.Paste -> onPasteOffer(event.x to event.y)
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

    /** A new free text block whose editor opens at ([x], [y]) in canvas units. */
    private fun newFreeText(x: Float, y: Float) {
        if (textInput.active) return
        val scale = viewport.mapping?.scale ?: return
        // As wide as 80% of the screen at this zoom, within what a text card is comfortable at.
        val width = (this.width * 0.8f / scale).coerceIn(FREE_MIN_WIDTH, FREE_MAX_WIDTH)
        val sheet = textSnapshot?.sheets?.firstOrNull() ?: return
        // The block is made with its first words, in the one sheet of a canvas, under the ID chosen here.
        freePlace = FreePlace(sheet.id, x, y - NoteTextSceneBuilder.FREE_TEXT_DROP, width, dev.syncr.core.newId())
        caretWish = null
        onContent(ContentTarget("", false))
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

    private fun fling(vx: Float, vy: Float) {
        val bounds = viewport.flingBounds() ?: return
        scroller.fling(bounds.startX, bounds.startY, vx.toInt(), vy.toInt(), bounds.minX, bounds.maxX, bounds.minY, bounds.maxY)
        postInvalidateOnAnimation()
    }

    /** Feeds the tap classifier only; never changes stroke capture or the frozen mapping. */
    private fun trackTaps(event: MotionEvent) {
        val i = event.actionIndex
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_POINTER_DOWN -> taps.down(
                event.getPointerId(i),
                event.getX(i),
                event.getY(i),
                event.eventTime,
                finger = event.getToolType(i) == MotionEvent.TOOL_TYPE_FINGER && activePointer == -1,
                first = event.actionMasked == MotionEvent.ACTION_DOWN,
            )
            MotionEvent.ACTION_MOVE -> {
                if (activePointer != -1) taps.penContact()
                for (p in 0 until event.pointerCount) taps.move(event.getPointerId(p), event.getX(p), event.getY(p), event.eventTime)
            }
            MotionEvent.ACTION_POINTER_UP -> taps.up(event.getPointerId(i), event.getX(i), event.getY(i), event.eventTime)
            MotionEvent.ACTION_UP -> {
                val tap = taps.up(event.getPointerId(i), event.getX(i), event.getY(i), event.eventTime) ?: return
                if (activePointer != -1) return
                if (tap.command == TapCommand.FIT) {
                    if (!doubleTapFit) return
                    textMapping()?.toSheet(tap.x, tap.y)?.let { (x, y) -> if (text.hit(x, y) != null) return }
                    if (strokeAt(tap.x, tap.y) != null) return // design §8.4: double-tap acts on empty paper only
                    if (viewport.mapping == null) return
                    if (!viewport.zoomInFromFit(tap.x, tap.y)) fit()
                    fitTookTap = true; removeCallbacks(startTypingNow); pendingWish = null
                }
                if (!reading) onTap(tap.command)
            }
        }
    }

    /** The tap's wait is over (or there was none): open the field with the caret where the wish says. */
    private fun startTypingPending() {
        val wish = pendingWish ?: return
        pendingWish = null
        if (textInput.active) return
        freePlace = pendingFreeTap; pendingFreeTap = null
        caretWish = if (freePlace != null) null else wish
        onContent(ContentTarget("", false))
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
        /** A new free text block's width in canvas units, at the narrowest and the widest. */
        private const val FREE_MIN_WIDTH = 400f
        private const val FREE_MAX_WIDTH = 1200f
        private const val LEGIBLE_SP = 15f
        private const val GUTTER_DP = 16f

        /** How often a moving eraser commits what it has swept. */
        private const val ERASE_COMMIT_MS = 40L

        /** Strokes per eraser command; the core's batch limit is 1,024. */
        private const val MAX_ERASE_BATCH = 1024

        /** Hover ring for the whole-stroke eraser, in canvas units. */
        private const val ERASER_HOVER_UNITS = 24f
    }
}
