package dev.syncr.prototype.tablet

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.os.SystemClock
import android.view.MotionEvent
import android.view.ViewConfiguration
import android.view.ViewGroup
import android.widget.FrameLayout
import androidx.ink.strokes.Stroke
import dev.syncr.core.Brush
import dev.syncr.core.CoordinateSpace
import dev.syncr.core.PadPathSpace
import dev.syncr.prototype.link.CanvasRect
import dev.syncr.prototype.link.PadPaths
import dev.syncr.prototype.link.FrameMapping
import dev.syncr.prototype.link.StreamMapping
import dev.syncr.prototype.link.StreamPen
import dev.syncr.prototype.link.StreamTarget
import dev.syncr.prototype.notes.InkBrushes
import dev.syncr.prototype.notes.InkPreferencesStore
import dev.syncr.prototype.notes.InkPreview
import dev.syncr.prototype.notes.MeasuredGesture
import dev.syncr.prototype.notes.MotionPenInput
import dev.syncr.prototype.notes.PenSampler
import dev.syncr.prototype.notes.isPenTool
import dev.syncr.prototype.notes.MacLayout
import dev.syncr.prototype.notes.NoteCopy
import dev.syncr.prototype.notes.SheetMapping
import dev.syncr.prototype.notes.FingerTapClassifier
import dev.syncr.prototype.notes.TapCommand
import dev.syncr.prototype.notes.WetInkBridge
import dev.syncr.prototype.notes.CanvasRect as SheetRect

/**
 * The Tablet mode pad (design §8.7, the `tablet-screen` mock): pure black, one thin solid outline round the
 * active area, the note drawn from the phone's copy, and a one-line caption in the area's bottom-right
 * corner. The pen's hover is the system's own S Pen cursor (nothing here draws or hides one). Nothing else is drawn: no outline and no
 * map, edge to edge as the trackpad is; the pad's buttons ([PadRail]) float over it on the right, and the tools are chosen on the Mac's tool bar.
 * Pen-only: the stylus writes into the Mac's note over the Wi-Fi link. Fingers never write: in Local mode a two-finger
 * drag moves and, pinched, resizes the pen frame; in Read ([setRead]) fingers or the pen scroll and zoom the Mac's view.
 *
 * Stream in Local mode (rework-v1 §V): the active area is the pen frame, a rectangle of the Mac's page with the pad's
 * shape. The Mac owns it; fingers ask for a new one and the view shows the asked-for frame at once. The note under the pen
 * is the phone's own copy of it, drawn by the notes screen's renderer ([PadNoteLayer], native pad v1 N.2). The pen's own stroke
 * is drawn wet with the brush it is sent with, by the notes screen's wet layer ([WetInkBridge]), stays as dry ink in the note
 * after pen-up, and becomes the copy's stroke in the frame the copy holds it ([PadInkHandover]), so what is on the pad never waits
 * for the Mac. The Mac sends no picture of the note: the pad draws it itself.
 */
@SuppressLint("ViewConstructor")
class TabletPadView(
    context: Context,
    private val onMapperChanged: (TabletMapper) -> Unit,
) : FrameLayout(context) {
    private val density = resources.displayMetrics.density
    private fun dp(v: Float) = v * density

    // Configuration, set by the activity.
    private var caption = ""
    private var link = LinkState.NOT_CONNECTED
    var inputEnabled = true
        set(value) { if (!value) releaseAll(); field = value }

    /** What the pen does now (tablet-tools-v1): ink as always, or a path sent to the Mac. A stroke in progress keeps the tool it began with. */
    enum class PenTool { INK, ERASE, SELECT, TYPE }
    private var penTool = PenTool.INK
    /** The tool of the gesture in progress. */
    private var gestureTool = PenTool.INK
    /** The pen under Eraser, Lasso and Typing: its paths and its trail. */
    private val pathPen = PadPathPen(this, density)
    /** Set when the connection carries `tools`; null: the pad is pen-only, as before. */
    var paths: PadPaths?
        get() = pathPen.paths
        set(value) { pathPen.paths = value }

    /** The tool the next pen-down uses. A stroke or path in progress is not touched. */
    fun setPenTool(next: PenTool) {
        if (next == penTool) return
        penTool = next
        if (penId == -1) pathPen.toolChanged(next)
        invalidate()
    }

    private var mapper: TabletMapper? = null
    val activeArea: PadRect? get() = mapper?.activeArea

    /** Reads the pen's samples out of each event, with the note's own sampler; per-gesture state lives in its fields. */
    private val penInput = MotionPenInput()
    private val sampler = PenSampler()

    /** Pen strokes go to the Mac as view-relative preview and a stroke-commit; null until the link is bound. */
    private var stream: StreamPen? = null

    // Pen stroke.
    private var penId = -1
    private var lastPenUp = -1000L
    private var lastX = 0f
    private var lastY = 0f
    private var hoverX = Float.NaN
    private var hoverY = Float.NaN

    // Stream, Local mode.
    private var localWanted = false
    private var target = StreamTarget()
    /** The frame this pad asked for with a gesture, shown until the Mac's answer has had time to arrive. */
    private var askedFrame: CanvasRect? = null
    private var askedUntil = 0L
    private var lastAskMs = 0L
    private var gesturing = false
    private var gestureStart: CanvasRect? = null
    private var gestureX0 = 0f
    private var gestureY0 = 0f
    private var gestureSpan0 = 0f
    /** The fingers have gone past touch slop since the frame gesture began, so a two-finger tap (undo) never nudges the frame. */
    private var frameMoved = false
    private val touchSlop = ViewConfiguration.get(context).scaledTouchSlop.toFloat()
    /** The frame the stroke in progress began with: a stroke keeps its mapping whatever the Mac scrolls meanwhile. */
    private var strokeFrame: CanvasRect? = null
    /** The pen Stream writes with ([LinkController.penBrush]); the wet stroke is drawn with it. Null: no wet stroke. */
    var penBrush: (() -> Brush)? = null

    /** Who draws the pen's own stroke: the wet layer, the pad's kept dry ink, or the copy. */
    private val handover = PadInkHandover<PadKeptInk>()
    /** The note under the pen: the phone's own copy, drawn by the notes screen's renderer. */
    private val noteLayer: PadNoteLayer = PadNoteLayer(context, ::invalidate, hidden = { id -> handover.hidesCopy(id) || eraseHide.hides(id) })
    /** The strokes the Eraser has touched in the gesture, hidden until the Mac's erase reaches the copy (or the bound passes). */
    private val eraseHide: PadEraseHide = PadEraseHide(sweep = { a, b -> noteLayer.sweep(a, b) }, live = { copy?.takeIf { it.noteId == target.noteId }?.liveStrokeIds.orEmpty() })
    /** The Eraser's pad pixels in the shown note's canvas units, frozen at pen-down like the path's own mapping; null: nothing is hidden. */
    private var eraseSource: CanvasRect? = null
    private var erasePlace = 0f to 0f
    /** The notes screen's wet layer: the pen's stroke under the pen, on the front buffer, until Ink hands it over. */
    private val wet = WetInkBridge(context, onFinished = { preview, _, stroke -> wetHandedOver(preview.id, stroke) }, invalidate = ::invalidate)
    /** The stroke on the wet layer now, with its samples in its sheet's units (for the kept stroke). */
    private class WetStroke(val id: String, val sheetId: String, val brush: Brush, val dark: Boolean, val samples: MeasuredGesture)
    private var wetStroke: WetStroke? = null
    /** The kept wet samples every stroke reuses: [finishWet] takes the finished stroke's copy before the next pen-down resets them. */
    private val wetSamples = MeasuredGesture(SheetMapping(1f, 0f, 0f))
    private val expire = Runnable { val now = SystemClock.uptimeMillis(); handover.tick(now); eraseHide.tick(now); syncKept(); invalidate() }
    private var copy: NoteCopy? = null
    private val noteBounds = RectF()
    /** When the target note was first seen with no copy on the phone (uptime ms); 0 while there is one, or no target. */
    private var copyMissingSince = 0L

    // Read on the pad: the note's view is scrolled and pinched, nothing is written.
    private var readMode = false
    private var readN = 0
    private var readX = 0f
    private var readY = 0f
    private var readSpan = 0f
    private var pendDx = 0f
    private var pendDy = 0f
    private var pendZoom = 1.0
    private var lastScrollMs = 0L
    private val readRect = RectF()
    /** Read: the Mac's view should move by this many canvas units (right, down) and have its zoom multiplied. */
    var onScroll: (Double, Double, Double) -> Unit = { _, _, _ -> }

    /** Local: fingers asked for this frame (canvas units). */
    var onFrameRequest: (CanvasRect) -> Unit = {}
    /** The pad's usable shape (width over height) is known or changed. */
    var onPadShape: (Double) -> Unit = {}
    /** Fingers tapped as in a note: two for undo ([redo] false), three for redo. The activity sends them to the Mac. */
    var onHistory: (redo: Boolean) -> Unit = {}
    private val taps = ViewConfiguration.get(context).let {
        FingerTapClassifier(it.scaledTouchSlop.toFloat(), it.scaledDoubleTapSlop.toFloat(), doubleTapMs = ViewConfiguration.getDoubleTapTimeout().toLong())
    }

    /** Feeds the finger-tap classifier (the notes screen's): a clean two- or three-finger tap with no pen down is undo or redo. */
    private fun trackTaps(e: MotionEvent) {
        val i = e.actionIndex
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_POINTER_DOWN -> taps.down(e.getPointerId(i), e.getX(i), e.getY(i), e.eventTime,
                finger = e.getToolType(i) == MotionEvent.TOOL_TYPE_FINGER && penId == -1, first = e.actionMasked == MotionEvent.ACTION_DOWN)
            MotionEvent.ACTION_MOVE -> {
                if (penId != -1) taps.penContact()
                for (p in 0 until e.pointerCount) taps.move(e.getPointerId(p), e.getX(p), e.getY(p), e.eventTime)
            }
            MotionEvent.ACTION_POINTER_UP -> taps.up(e.getPointerId(i), e.getX(i), e.getY(i), e.eventTime)
            MotionEvent.ACTION_UP -> when (taps.up(e.getPointerId(i), e.getX(i), e.getY(i), e.eventTime)?.command) {
                TapCommand.UNDO -> onHistory(false)
                TapCommand.REDO -> onHistory(true)
                else -> Unit
            }
            MotionEvent.ACTION_CANCEL -> taps.cancel()
        }
    }

    private val frame: CanvasRect? get() {
        if (!localWanted) return null
        val asked = askedFrame
        return if (asked != null && (gesturing || SystemClock.uptimeMillis() < askedUntil)) asked else target.frame
    }

    // Sizes follow the mock's 528 × 238 screen, one unit = height / 238, kept within comfortable limits.
    private var unit = dp(1.7f)
    private fun u(v: Float, min: Float, max: Float) = (v * unit).coerceIn(dp(min), dp(max))

    private val captionPaint = android.text.TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.argb(140, 255, 255, 255) // white at 55%
        typeface = Typeface.DEFAULT
    }

    init {
        setWillNotDraw(false)
        addView(wet.view, LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
    }

    // Every touch and hover is the pad's; the wet layer only draws. The pad sets no pointer icon and overrides no icon resolution, so
    // the system shows its own S Pen hover cursor over it (consuming the hover event does not hide that cursor).
    override fun onInterceptTouchEvent(e: MotionEvent) = true
    override fun onInterceptHoverEvent(e: MotionEvent) = true

    /** Sets the pen that writes over the link (null: none). A stroke in progress is released first. */
    fun setStream(pen: StreamPen?) {
        if (pen === stream) return
        releaseAll()
        stream = pen
        rebuildMapper()
    }

    /** The caption's words and the status dot's state. [description] is the spoken version. */
    fun setCaption(text: String, state: LinkState, description: String) {
        caption = text; link = state
        contentDescription = description
        invalidate()
    }

    /** Stream: write inside the pen frame (Local) or over the whole view. A stroke in progress is released first. */
    fun setLocal(wanted: Boolean) {
        if (wanted == localWanted) return
        releaseAll()
        localWanted = wanted
        askedFrame = null
        rebuildMapper()
    }

    /** The Mac's target, with its pen frame and visible view. */
    fun setTarget(next: StreamTarget) {
        val shape = target.frame?.let { it.w / it.h }
        val note = target.noteId
        target = next
        if (next.noteId != note) { eraseHide.noteChanged(next.noteId); syncKept() }
        val now = next.frame?.let { it.w / it.h }
        // The area follows the frame's shape; never change the mapping under a stroke (it keeps its own frame anyway).
        if (shape != now && (shape == null || now == null || kotlin.math.abs(shape - now) > 0.001)) { if (penId == -1) rebuildMapper() }
        trackCopy()
        invalidate()
    }

    /**
     * The phone's copy of the target note, or null while it has none. Redraws at once from it. A pen stroke the copy now holds is the
     * copy's to draw (matched by ID), so the pad's own kept stroke goes in the same frame; nothing is drawn twice or left out between them.
     */
    fun setCopy(next: NoteCopy?, night: Boolean) {
        copy = next
        noteLayer.show(next, night)
        if (next != null) handover.copy(next.strokeIds)
        eraseHide.copy()
        syncKept()
        trackCopy()
        invalidate()
    }

    /** The Mac told the pad where it put its text lines and cards (or took that back: null): the note's text is set by it where the words agree. */
    internal fun setMacLayout(mac: MacLayout?) { noteLayer.show(copy, noteLayer.night, mac); invalidate() }

    /** The theme the note is shown in changed (the phone's appearance setting). */
    fun setNight(night: Boolean) { noteLayer.show(copy, night); syncKept(); invalidate() }

    /** The Mac refused stroke [id] (its reason is logged by the link): it leaves the pad. */
    fun strokeRefused(id: String) { handover.refused(id); syncKept(); invalidate() }

    /** The link to the Mac is up or down: a kept stroke's wait for the copy only counts while it is up. */
    fun setConnected(up: Boolean) { handover.linkChanged(up, SystemClock.uptimeMillis()); syncKept() }

    /** The note layer draws exactly the kept strokes of the target note; the next expiry is scheduled. */
    private fun syncKept() {
        noteLayer.setKept(handover.kept(target.noteId))
        removeCallbacks(expire)
        listOfNotNull(handover.nextExpiry(), eraseHide.nextExpiry()).minOrNull()?.let { postDelayed(expire, (it - SystemClock.uptimeMillis()).coerceAtLeast(0L)) }
    }

    private fun hasCopy() = copy?.let { it.noteId == target.noteId } == true

    /** "Catching up" shows once a target note has had no copy for a second. */
    private fun trackCopy() {
        if (target.noteId == null || hasCopy()) { copyMissingSince = 0L; return }
        if (copyMissingSince == 0L) { copyMissingSince = SystemClock.uptimeMillis(); postInvalidateDelayed(CATCHING_UP_MS + 20) }
    }

    /** Read on the pad (true) or write (false). A stroke in progress is released. */
    fun setRead(on: Boolean) {
        if (on == readMode) return
        releaseAll()
        readMode = on
        readN = 0; pendDx = 0f; pendDy = 0f; pendZoom = 1.0
        invalidate()
    }

    /**
     * A new connection. With a Mac that keeps strokes ([keepsStrokes]) the kept ones are sent again and stay until the copy has them;
     * otherwise the session that could confirm them is over and they leave the pad.
     */
    fun linkReset(keepsStrokes: Boolean) {
        if (!keepsStrokes) { handover.endSession(); syncKept() }
        askedFrame = null
        invalidate()
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        noteLayer.attach()
        post { wet.eagerInit() } // children attach after this callback
    }

    override fun onDetachedFromWindow() {
        // The wet layer has left the window: what it still held after pen-up is the pad's to draw now (built from its samples).
        for (id in handover.finishing()) handover.handedOver(id)
        wet.clear()
        syncKept()
        removeCallbacks(expire)
        noteLayer.release()
        super.onDetachedFromWindow()
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        releaseAll() // Never change the pad mapping in a stroke.
        rebuildMapper()
    }

    private fun rebuildMapper() {
        if (width == 0 || height == 0) return
        unit = height / 238f
        // The whole view, edge to edge; the buttons float over it (PadRail).
        val bounds = PadRect(0.0, 0.0, width.toDouble(), height.toDouble())
        if (bounds.width <= 0 || bounds.height <= 0) return
        // The pad maps onto the Mac's 4800 x 3000 view: one scale, letterboxed against the left (spare width falls by the buttons).
        // In Local mode the shape is the pen frame's, which the Mac made the pad's own shape, so the area fills the pad.
        val local = if (localWanted) target.frame else null
        val m = if (local != null) TabletMapper(bounds, local.w, local.h, startAligned = true)
            else TabletMapper(bounds, StreamMapping.WIDTH, StreamMapping.HEIGHT, startAligned = true)
        onPadShape(bounds.width / bounds.height)
        mapper = m
        onMapperChanged(m)
        invalidate()
    }

    // ---- input ----

    private fun isPen(e: MotionEvent, i: Int) = isPenTool(e.getToolType(i))

    @SuppressLint("ClickableViewAccessibility")
    override fun onTouchEvent(e: MotionEvent): Boolean {
        if (!inputEnabled) return true
        if (readMode) return readTouch(e)
        trackTaps(e)
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_POINTER_DOWN -> {
                val i = e.actionIndex
                if (isPen(e, i)) {
                    if (penId == -1) {
                        // Deliver pen samples as they are measured, not once per display frame.
                        requestUnbufferedDispatch(e)
                        penDown(e.getPointerId(i), e.getX(i), e.getY(i), e, i)
                    } else releaseAll() // A second pen cancels, never completes the first stroke.
                    endFrameGesture()
                } else updateDrag(e, excludeIndex = -1)
            }
            MotionEvent.ACTION_MOVE -> {
                if (penId != -1) penMove(e)
                else if (gesturing) frameMove(e)
            }
            MotionEvent.ACTION_POINTER_UP -> {
                val i = e.actionIndex
                if (e.getPointerId(i) == penId) { if (!isCanceled(e)) penMove(e); penUp(e, canceled = isCanceled(e)) }
                else updateDrag(e, excludeIndex = i)
            }
            MotionEvent.ACTION_UP -> {
                if (e.getPointerId(0) == penId) { if (!isCanceled(e)) penMove(e); penUp(e, canceled = isCanceled(e)) }
                endFrameGesture()
            }
            MotionEvent.ACTION_CANCEL -> {
                releaseAll()
            }
        }
        return true
    }

    /** Read: one finger or the pen scrolls the Mac's view, two fingers also pinch it. Never draws, never writes. */
    private fun readTouch(e: MotionEvent): Boolean {
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_POINTER_DOWN -> readAnchor(e, -1)
            MotionEvent.ACTION_POINTER_UP -> { sendScroll(); readAnchor(e, e.actionIndex) }
            MotionEvent.ACTION_MOVE -> {
                val (n, cx, cy, span) = grip(e, -1)
                if (n != readN) { readAnchor(e, -1); return true }
                pendDx += cx - readX; pendDy += cy - readY
                if (n >= 2 && readSpan > dp(16f) && span > dp(16f)) pendZoom *= (span / readSpan).toDouble()
                readX = cx; readY = cy; readSpan = span
                if (e.eventTime - lastScrollMs >= 33) sendScroll(e.eventTime)
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> { sendScroll(); readN = 0 }
        }
        return true
    }

    private data class Grip(val n: Int, val x: Float, val y: Float, val span: Float)

    /** The pointers down (only the fingers with [fingersOnly]) less the one at index [exclude]: how many, their centre and their span. */
    private fun grip(e: MotionEvent, exclude: Int, fingersOnly: Boolean = false): Grip {
        fun skipped(i: Int) = i == exclude || (fingersOnly && e.getToolType(i) != MotionEvent.TOOL_TYPE_FINGER)
        var n = 0; var sx = 0f; var sy = 0f
        for (i in 0 until e.pointerCount) { if (skipped(i)) continue; n++; sx += e.getX(i); sy += e.getY(i) }
        if (n == 0) return Grip(0, 0f, 0f, 0f)
        val cx = sx / n; val cy = sy / n
        var d = 0f
        for (i in 0 until e.pointerCount) { if (skipped(i)) continue; d += kotlin.math.hypot(e.getX(i) - cx, e.getY(i) - cy) }
        return Grip(n, cx, cy, if (n >= 2) 2 * d / n else 0f)
    }

    private fun readAnchor(e: MotionEvent, exclude: Int) {
        val g = grip(e, exclude)
        readN = g.n; readX = g.x; readY = g.y; readSpan = g.span
    }

    private fun sendScroll(now: Long = SystemClock.uptimeMillis()) {
        val dx = pendDx; val dy = pendDy; val zoom = pendZoom
        if (dx == 0f && dy == 0f && zoom == 1.0) return
        pendDx = 0f; pendDy = 0f; pendZoom = 1.0
        val region = target.view ?: return
        val k = region.w / readRect.width().coerceAtLeast(1f)
        lastScrollMs = now
        // The page follows the fingers: dragging right shows what is to the left, so the Mac's view moves the other way.
        onScroll(-dx * k, -dy * k, zoom)
    }

    /** Read at the pen's up; `ACTION_CANCEL` releases on its own branch. */
    private fun isCanceled(e: MotionEvent) = PenSampler.cancels(e.actionMasked, e.flags)

    private fun penDown(id: Int, x: Float, y: Float, e: MotionEvent, index: Int) {
        penId = id; lastX = x; lastY = y
        hoverX = Float.NaN
        gestureTool = if (paths != null) penTool else PenTool.INK
        if (gestureTool != PenTool.INK) pathDown(e, index)
        if (gestureTool != PenTool.INK) { invalidate(); return }
        val pen = stream ?: return
        streamDown(pen, e, index)
    }

    private fun penMove(e: MotionEvent) {
        val i = e.findPointerIndex(penId)
        if (i < 0) { releaseAll(); return }
        if (gestureTool != PenTool.INK) { pathMove(e, i); return }
        val pen = stream ?: return
        streamMove(pen, e, i)
    }

    /** Pen lifted: the stroke is committed, or dropped when the pointer was canceled. */
    private fun penUp(e: MotionEvent, canceled: Boolean) {
        lastPenUp = SystemClock.uptimeMillis()
        if (gestureTool != PenTool.INK) { pathUp(canceled); penId = -1; return }
        val pen = stream
        val whole = if (pen == null) false else if (canceled) { pen.cancel(); false } else pen.up()
        finishWet(if (whole) e else null)
        penId = -1
    }

    /** Drops the stroke in progress and stops any gesture. Called on cancel, pause, focus loss, More and panel open. */
    fun releaseAll() {
        taps.cancel()
        if (penId != -1) {
            lastPenUp = SystemClock.uptimeMillis()
            if (gestureTool != PenTool.INK) pathUp(canceled = true) else {
                stream?.cancel()
                finishWet(null)
            }
            penId = -1
        }
        endFrameGesture()
    }

    /**
     * The ink stroke ended. Whole ([up] is its pen-up event, after the commit is on its way): it stays on the wet layer until Ink hands
     * it over, then as the pad's kept dry ink. Otherwise (null) it leaves the pad at once.
     */
    private fun finishWet(up: MotionEvent?) {
        strokeFrame = null
        val s = wetStroke ?: return
        wetStroke = null
        val channels = if (up != null) s.samples.channels() else null
        if (up == null || channels == null) { wet.cancel(); handover.cancel(s.id); invalidate(); return }
        val preview = InkPreview(s.id, s.sheetId, channels, s.brush)
        handover.up(s.id, PadKeptInk(preview, s.dark), SystemClock.uptimeMillis())
        wet.finish(up, preview)
        invalidate()
    }

    /** Ink let the finished stroke go: the pad keeps it as dry ink with Ink's own stroke, or the copy already draws it. Same frame either way. */
    private fun wetHandedOver(id: String, stroke: Stroke) {
        if (handover.handedOver(id)) handover.payload(id)?.stroke = stroke
        syncKept()
    }

    // ---- Paths: Eraser, Lasso and Typing send what the pen does, not ink (tablet-tools-v1 W.2) ----

    /** Pen down under a path tool: the gesture keeps the pen frame it began with, as a stroke does. */
    private fun pathDown(e: MotionEvent, i: Int) {
        val m = mapper ?: return
        val t = target
        val f = frame
        strokeFrame = f
        val send = if (t.usable) PathTarget(t.noteId!!, t.sheetId!!, if (f != null) PadPathSpace.CANVAS else PadPathSpace.VIEW, if (f != null) null else t.rev,
            { streamX(m, f, it) }, { streamY(m, f, it) }) else null
        pathPen.down(gestureTool, e.getX(i), e.getY(i), send) // the path goes first; the hiding below only reads
        eraseSource = null
        val src = f ?: t.view
        if (send != null && gestureTool == PenTool.ERASE && src != null && src.w > 0 && src.h > 0 && (noteLayer.noteId == null || noteLayer.noteId == t.noteId)) {
            eraseSource = src
            erasePlace = noteLayer.placeOf(if (hasCopy()) t.sheetId else null)
            if (eraseHide.down(t.noteId!!, erasePoint(m, src, e.getX(i), e.getY(i)))) invalidate()
        }
    }

    /** A pad pixel in the shown note's canvas units: the path's own coordinates (the pen frame's, or the Mac's view's) plus the sheet's place. */
    private fun erasePoint(m: TabletMapper, src: CanvasRect, x: Float, y: Float): Pair<Float, Float> =
        (streamX(m, src, x) + erasePlace.first) to (streamY(m, src, y) + erasePlace.second)

    private fun pathMove(e: MotionEvent, i: Int) {
        for (h in 0 until e.historySize) pathPen.point(gestureTool, e.getHistoricalX(i, h), e.getHistoricalY(i, h))
        pathPen.point(gestureTool, e.getX(i), e.getY(i))
        lastX = e.getX(i); lastY = e.getY(i)
        pathPen.moved()
        hideErased(e, i) // after the path is on its way
        invalidate()
    }

    /** Eraser: hides what each sample's sweep touches, every historical sample first, as the Mac feeds its own. */
    private fun hideErased(e: MotionEvent, i: Int) {
        val src = eraseSource ?: return
        val m = mapper ?: return
        for (h in 0 until e.historySize) eraseHide.move(erasePoint(m, src, e.getHistoricalX(i, h), e.getHistoricalY(i, h)))
        eraseHide.move(erasePoint(m, src, e.getX(i), e.getY(i)))
    }

    private fun pathUp(canceled: Boolean) {
        pathPen.up(gestureTool, canceled)
        strokeFrame = null
        if (eraseSource != null) {
            eraseSource = null
            if (canceled) eraseHide.cancel() else eraseHide.up(SystemClock.uptimeMillis())
            syncKept() // schedules when what the Eraser hid is shown again
        }
        invalidate()
    }

    // ---- Stream ----

    private fun streamDown(pen: StreamPen, e: MotionEvent, i: Int) {
        val m = mapper ?: return
        penInput.event = e
        val s = sampler
        s.begin(penInput) // the device's channels, once for the gesture: the stream and the kept wet samples share them
        val f = frame
        strokeFrame = f
        s.read(penInput, i, PenSampler.CURRENT)
        val sent = pen.down(
            streamX(m, f, s.x), streamY(m, f, s.y), s.pressure, s.tilt, s.orientation, s.timeMs,
            hasTilt = s.hasTilt,
            hasOrientation = s.hasOrientation,
            space = if (f != null) CoordinateSpace.CANVAS else CoordinateSpace.VIEW_RELATIVE,
            timeNs = s.timeNs,
        )
        pen.flush()
        // The pen ring has the sample; only now the pad's own ink.
        if (sent && f != null) wetDown(pen, e, i, m, f)
    }

    /**
     * Starts the wet stroke under the pen with the brush it is sent with, mapped through the stroke's pen frame [f] into its sheet's
     * own units (the copy's units), so the kept stroke and the copy's stroke lie exactly where the wet one was drawn. Local mode only:
     * in whole view the pad's samples are the Mac's view units, not the note's.
     */
    private fun wetDown(pen: StreamPen, e: MotionEvent, i: Int, m: TabletMapper, f: CanvasRect) {
        val id = pen.lastStrokeId ?: return
        val noteId = target.noteId ?: return
        val sheetId = target.sheetId ?: return
        val brushOf = penBrush ?: return
        if (!wet.isAttached) return
        val a = m.activeArea
        val k = a.width / f.w
        // The area takes the frame's shape when the mapper is rebuilt; until then the note is stretched and the ink would not match.
        if (kotlin.math.abs(a.height / f.h / k - 1.0) > STRETCH_LIMIT) return
        val (ox, oy) = noteLayer.sheetOrigin(noteId, sheetId)
        val frozen = SheetMapping(k.toFloat(), (a.left + (ox - f.x) * k).toFloat(), (a.top + (oy - f.y) * k).toFloat())
        val clip = SheetRect((f.x - ox).toFloat(), (f.y - oy).toFloat(), (f.right - ox).toFloat(), (f.bottom - oy).toFloat())
        val brush = brushOf()
        val dark = noteLayer.contentDark
        val samples = wetSamples.also { it.reset(frozen, hasTilt = sampler.hasTilt, hasOrientation = sampler.hasOrientation) }
        wet.start(e, e.getPointerId(i), frozen, width, height, clip, InkBrushes.brush(brush, dark), dark, InkPreferencesStore.state(context).value)
        if (!wet.isDrawing) return
        handover.down(id, noteId)
        wetStroke = WetStroke(id, sheetId, brush, dark, samples)
        recordWet(e, i)
    }

    /** After the pen ring has the batch: the wet layer draws it, and its samples are kept for the finished stroke. */
    private fun wetMove(e: MotionEvent, i: Int) {
        if (wetStroke == null) return
        if (e.actionMasked == MotionEvent.ACTION_MOVE) wet.add(e) // a pen-up event is the wet layer's in [finishWet]
        recordWet(e, i)
    }

    /** Reads the batch again, after the pen ring has it, rather than holding the stream's reads back from the ring. */
    private fun recordWet(e: MotionEvent, i: Int) {
        val g = wetStroke?.samples ?: return
        val s = sampler
        for (h in 0 until e.historySize) { s.read(penInput, i, h); g.add(s.x, s.y, s.pressure, s.timeMs, s.tilt, s.orientation) }
        s.read(penInput, i, PenSampler.CURRENT)
        g.add(s.x, s.y, s.pressure, s.timeMs, s.tilt, s.orientation)
    }

    /** Every historical sample, oldest first, then the current one: one batch, one frame. */
    private fun streamMove(pen: StreamPen, e: MotionEvent, i: Int) {
        val m = mapper ?: return
        val f = strokeFrame
        penInput.event = e
        val s = sampler
        for (h in 0 until e.historySize) {
            s.read(penInput, i, h)
            lastX = s.x; lastY = s.y
            pen.move(streamX(m, f, s.x), streamY(m, f, s.y), s.pressure, s.tilt, s.orientation, s.timeMs, s.timeNs)
        }
        s.read(penInput, i, PenSampler.CURRENT)
        lastX = s.x; lastY = s.y
        pen.move(streamX(m, f, s.x), streamY(m, f, s.y), s.pressure, s.tilt, s.orientation, s.timeMs, s.timeNs)
        pen.flush()
        wetMove(e, i)
    }

    // Pad pixel to what Stream sends: canvas units through the pen frame [f] (the maths of [FrameMapping.toCanvas], without its
    // allocation per sample), or view-relative units without one. A point outside the active area clamps to its edge.
    private fun streamX(m: TabletMapper, f: CanvasRect?, x: Float): Float {
        val a = m.activeArea
        val u = ((x - a.left) / a.width).coerceIn(0.0, 1.0)
        return (if (f != null) f.x + u * f.w else u * StreamMapping.WIDTH).toFloat()
    }

    private fun streamY(m: TabletMapper, f: CanvasRect?, y: Float): Float {
        val a = m.activeArea
        val v = ((y - a.top) / a.height).coerceIn(0.0, 1.0)
        return (if (f != null) f.y + v * f.h else v * StreamMapping.HEIGHT).toFloat()
    }

    // ---- Local mode: two fingers move and resize the pen frame ----

    private fun frameMove(e: MotionEvent) {
        val m = mapper ?: return
        val start = gestureStart ?: return
        val (n, cx, cy, span) = grip(e, -1, fingersOnly = true)
        if (n != 2) return
        if (!frameMoved) {
            if (kotlin.math.hypot(cx - gestureX0, cy - gestureY0) < touchSlop && kotlin.math.abs(span - gestureSpan0) < touchSlop) return
            frameMoved = true
        }
        val ratio = if (gestureSpan0 > dp(32f) && span > dp(16f)) (span / gestureSpan0).toDouble() else 1.0
        val next = FrameMapping.gesture(m.activeArea, start, gestureX0.toDouble(), gestureY0.toDouble(), cx.toDouble(), cy.toDouble(), ratio, target.view, unbounded = target.pageHeight == null, paper = target.paper)
        askedFrame = next
        if (e.eventTime - lastAskMs >= 33) { lastAskMs = e.eventTime; onFrameRequest(next) }
        invalidate()
    }

    private fun endFrameGesture() {
        if (!gesturing) return
        gesturing = false
        gestureStart = null
        // The last position always goes; the asked-for frame stays on the pad until the Mac's answer has had time to arrive.
        askedFrame?.let(onFrameRequest)
        askedUntil = SystemClock.uptimeMillis() + ASKED_HOLD_MS
        postInvalidateDelayed(ASKED_HOLD_MS + 20)
    }

    /** Starts, re-anchors or ends the frame gesture whenever the set of fingers changes. */
    private fun updateDrag(e: MotionEvent, excludeIndex: Int) {
        val (n, cx, cy, span) = grip(e, excludeIndex, fingersOnly = true)
        val start = frame
        if (start == null || !tabletFrameGestureAllowed(penId != -1, e.eventTime, lastPenUp, n)) { endFrameGesture(); return }
        // The set of fingers changed: carry on from the frame as it is now.
        if (!gesturing) frameMoved = false
        gestureStart = start; gestureX0 = cx; gestureY0 = cy
        gestureSpan0 = span
        askedFrame = start
        gesturing = true
    }

    override fun onHoverEvent(e: MotionEvent): Boolean {
        if (!inputEnabled || readMode || !isPen(e, 0)) return super.onHoverEvent(e)
        when (e.actionMasked) {
            MotionEvent.ACTION_HOVER_ENTER, MotionEvent.ACTION_HOVER_MOVE -> {
                if (penId == -1) {
                    hoverX = e.x; hoverY = e.y
                    // Every tool, so the Mac shows where the pen hovers whatever it is about to do (the owner, 2026-11-29).
                    val pen = stream
                    val m = mapper
                    if (pen != null && m != null) { val f = frame; pen.hover(streamX(m, f, e.x), streamY(m, f, e.y), e.eventTime) }
                    if (penTool == PenTool.TYPE) invalidate() // only Typing's ring follows the hover
                }
            }
            MotionEvent.ACTION_HOVER_EXIT -> { hoverX = Float.NaN; if (penTool == PenTool.TYPE) invalidate() }
        }
        return true
    }

    // ---- drawing ----

    override fun onDraw(canvas: Canvas) {
        canvas.drawColor(Color.BLACK)
        val m = mapper ?: return
        val a = m.activeArea
        // Edge to edge, as the trackpad is: no outline round the area and no map of the Mac's window, only the note.
        drawNote(canvas, a)
        if (paths != null && gestureOrToolIsPath()) drawPathTool(canvas)
        drawCatchingUp(canvas, a)
        drawCaption(canvas, a)
    }

    /**
     * The note itself, from the phone's own copy (native pad v1 N.2): in Edit the pen frame (the whole Mac view while the Mac has not
     * sent one), in Read the Mac's whole view, as large as the pad allows. It is drawn from the frame being shown, asked-for or
     * answered, so a frame moved or resized with two fingers redraws at once with no wait for the Mac. With no copy it is blank paper.
     */
    private fun drawNote(canvas: Canvas, a: PadRect) {
        val t = target
        val source = (if (readMode) t.view else frame ?: t.view)
        if (t.noteId == null || source == null || source.w <= 0 || source.h <= 0) { if (readMode) readRect.setEmpty(); return }
        if (readMode) {
            val s = minOf(a.width / source.w, a.height / source.h).toFloat()
            val w = (source.w * s).toFloat(); val h = (source.h * s).toFloat()
            val x = (a.left + (a.width - w) / 2).toFloat(); val y = (a.top + (a.height - h) / 2).toFloat()
            readRect.set(x, y, x + w, y + h)
            noteBounds.set(readRect)
        } else noteBounds.set(a.left.toFloat(), a.top.toFloat(), a.right.toFloat(), a.bottom.toFloat())
        noteLayer.draw(canvas, noteBounds, source, t.sheetId, hasCopy())
    }

    /** One quiet line, top left, once the target note has had no copy here for a second. */
    private fun drawCatchingUp(canvas: Canvas, a: PadRect) {
        if (copyMissingSince == 0L || SystemClock.uptimeMillis() - copyMissingSince < CATCHING_UP_MS) return
        captionPaint.textSize = u(8.5f, 10f, 13f)
        val edge = u(8f, 8f, 14f)
        val resting = captionPaint.color
        captionPaint.color = Color.argb(150, 120, 120, 120)
        canvas.drawText("catching up", a.left.toFloat() + edge, a.top.toFloat() + edge + captionPaint.textSize, captionPaint)
        captionPaint.color = resting
    }

    private fun gestureOrToolIsPath() = if (penId != -1) gestureTool != PenTool.INK else penTool != PenTool.INK

    /** What the pad shows of a path tool's pen ([PadPathPen.draw]). The ink pen shows nothing of its own: the wet stroke, and the system's hover cursor. */
    private fun drawPathTool(canvas: Canvas) {
        val down = penId != -1
        pathPen.draw(canvas, if (down) gestureTool else penTool, if (down) lastX else hoverX, if (down) lastY else hoverY, down, ACCENT, u(2.5f, 2f, 3.5f))
    }

    /**
     * One line inside the area's bottom-right corner, e.g. "Mac · Stream · Wi-Fi". Its colour is the link's state (there is
     * no separate dot): green = connected, red = not connected, amber with the problem named in the words = needs attention.
     */
    private fun drawCaption(canvas: Canvas, a: PadRect) {
        captionPaint.textSize = u(8.5f, 10f, 13f)
        val pad = u(8f, 8f, 14f)
        val baseline = a.bottom.toFloat() - pad
        val visible = android.text.TextUtils.ellipsize(caption, captionPaint,
            (a.width.toFloat() - 2 * pad - dp(16f)).coerceAtLeast(1f), android.text.TextUtils.TruncateAt.MIDDLE).toString()
        val textLeft = a.right.toFloat() - pad - captionPaint.measureText(visible)
        val resting = captionPaint.color
        captionPaint.color = when (link) {
            LinkState.CONNECTED -> GREEN
            LinkState.NOT_CONNECTED -> RED
            LinkState.ATTENTION -> AMBER
        }
        canvas.drawText(visible, textLeft, baseline, captionPaint)
        captionPaint.color = resting
    }

    companion object {
        /** How long the asked-for frame stays on the pad after a gesture, for the Mac's answer to arrive. */
        private const val ASKED_HOLD_MS = 450L
        /** The wet stroke is drawn only while the active area has the pen frame's shape to within this (it always has, outside a resize). */
        private const val STRETCH_LIMIT = 0.01
        /** A target note with no copy on the phone says "catching up" after this long. */
        private const val CATCHING_UP_MS = 1_000L
        private val ACCENT = Color.rgb(0xd3, 0x99, 0x99) // --accent
        private val GREEN = Color.rgb(0x7a, 0xd1, 0x9c) // dark linked
        private val RED = Color.rgb(0xee, 0x8a, 0x82) // dark destructive
        private val AMBER = Color.rgb(0xe0, 0xb2, 0x5c) // dark --amber
    }
}
