package dev.syncr.prototype.tablet

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.os.Build
import android.os.SystemClock
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.ViewGroup
import android.widget.FrameLayout
import androidx.ink.strokes.Stroke
import dev.syncr.core.Brush
import dev.syncr.core.CoordinateSpace
import dev.syncr.prototype.link.CanvasRect
import dev.syncr.prototype.link.PadPaths
import dev.syncr.prototype.link.FrameMapping
import dev.syncr.prototype.link.StreamMapping
import dev.syncr.prototype.link.StreamPen
import dev.syncr.prototype.link.StreamTarget
import dev.syncr.prototype.link.android.PadPicture
import dev.syncr.prototype.link.android.penTimeNanos
import dev.syncr.prototype.notes.InkBrushes
import dev.syncr.prototype.notes.InkPreferencesStore
import dev.syncr.prototype.notes.InkPreview
import dev.syncr.prototype.notes.MeasuredGesture
import dev.syncr.prototype.notes.NoteCopy
import dev.syncr.prototype.notes.SheetMapping
import dev.syncr.prototype.notes.WetInkBridge
import dev.syncr.prototype.notes.CanvasRect as SheetRect

/**
 * The Tablet mode pad (design §8.7, the `tablet-screen` mock): pure black, one thin solid outline round the
 * active area, the note drawn from the phone's copy, and a one-line caption in the area's bottom-right
 * corner. The pen's hover is the system's own S Pen cursor (nothing here draws or hides one). Nothing else is drawn; settings live in the tool bubble, which sits in the right margin.
 * Pen-only: the stylus writes into the Mac's note over the Wi-Fi link. The only finger input on the pad
 * is a two-finger drag (Local mode: moves and, pinched, resizes the pen frame) and a tap on the picture of what
 * the pad covers.
 *
 * Stream in Local mode (rework-v1 §V): the active area is the pen frame, a rectangle of the Mac's page with the pad's
 * shape. The Mac owns it; fingers ask for a new one and the view shows the asked-for frame at once. The note under the pen
 * is the phone's own copy of it, drawn by the notes screen's renderer ([PadNoteLayer], native pad v1 N.2). The pen's own stroke
 * is drawn wet with the brush it is sent with, by the notes screen's wet layer ([WetInkBridge]), stays as dry ink in the note
 * after pen-up, and becomes the copy's stroke in the frame the copy holds it ([PadInkHandover]), so what is on the pad never waits
 * for the Mac. The picture the Mac used to send is still decoded and drawn when one arrives, but the pad no longer asks for one.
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
    private val tapSlop = ViewConfiguration.get(context).scaledTouchSlop
    /** A finger tap in progress on the picture; 0 when there is none. */
    private var tap = 0
    private var tapX = 0f
    private var tapY = 0f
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
    /** The frame the stroke in progress began with: a stroke keeps its mapping whatever the Mac scrolls meanwhile. */
    private var strokeFrame: CanvasRect? = null
    private var picture: PadPicture? = null
    private var pictureLarge = true
    private val pictureBounds = RectF()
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
    private val expire = Runnable { val now = SystemClock.uptimeMillis(); handover.tick(now); eraseHide.tick(now); syncKept(); invalidate() }
    private var copy: NoteCopy? = null
    private val noteBounds = RectF()
    /** When the target note was first seen with no copy on the phone (uptime ms); 0 while there is one, or no target. */
    private var copyMissingSince = 0L

    // Read on the pad: the picture of the Mac's view is scrolled and pinched, nothing is written.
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
    /** The picture was tapped: now large (true) or in the corner. */
    var onPictureLarge: (Boolean) -> Unit = {}

    private val frame: CanvasRect? get() {
        if (!localWanted) return null
        val asked = askedFrame
        return if (asked != null && (gesturing || SystemClock.uptimeMillis() < askedUntil)) asked else target.frame
    }

    // Sizes follow the mock's 528 × 238 screen, one unit = height / 238, kept within comfortable limits.
    private var unit = dp(1.7f)
    private fun u(v: Float, min: Float, max: Float) = (v * unit).coerceIn(dp(min), dp(max))

    private val outlinePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE; strokeWidth = dp(1f); color = Color.argb(41, 255, 255, 255) // white at 16%
    }
    private val picturePaint = Paint(Paint.FILTER_BITMAP_FLAG)
    private val mapPaint = Paint(Paint.ANTI_ALIAS_FLAG)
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

    /** Read on the pad (true) or write (false). A stroke in progress is released and the picture waits for one of the right kind. */
    fun setRead(on: Boolean) {
        if (on == readMode) return
        releaseAll()
        readMode = on
        readN = 0; pendDx = 0f; pendDy = 0f; pendZoom = 1.0
        picture = null
        invalidate()
    }

    fun setPicture(next: PadPicture?) {
        if (next != null && (next.kind == 3) != readMode) return
        picture = next
        if (next != null) pathPen.pictureArrived()
        invalidate()
    }

    fun setPictureLarge(large: Boolean) { pictureLarge = large; invalidate() }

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
        // Mock: 12 of 238 above and below; at least the bubble's zone on each side so the area stays centred
        // and the bubble docks in the right margin, outside it.
        val edge = 12f * unit
        val side = maxOf(edge, dp(BUBBLE_ZONE_DP))
        val top = maxOf(edge, dp(40f)) // Room for the destination line.
        val bounds = PadRect(side.toDouble(), top.toDouble(), (width - 2 * side).toDouble(), (height - top - edge).toDouble())
        if (bounds.width <= 0 || bounds.height <= 0) return
        // The pad maps onto the Mac's 4800 x 3000 view: one scale, letterboxed. In Local mode the shape is the pen
        // frame's, which the Mac made the pad's own shape, so the area fills the pad.
        val local = if (localWanted) target.frame else null
        val m = if (local != null) TabletMapper(bounds, local.w, local.h) else TabletMapper(bounds, StreamMapping.WIDTH, StreamMapping.HEIGHT)
        onPadShape(bounds.width / bounds.height)
        mapper = m
        onMapperChanged(m)
        invalidate()
    }

    // ---- input ----

    private fun isPen(e: MotionEvent, i: Int): Boolean {
        val t = e.getToolType(i)
        return t == MotionEvent.TOOL_TYPE_STYLUS || t == MotionEvent.TOOL_TYPE_ERASER
    }

    @SuppressLint("ClickableViewAccessibility")
    override fun onTouchEvent(e: MotionEvent): Boolean {
        if (!inputEnabled) return true
        if (readMode) return readTouch(e)
        if (e.actionMasked == MotionEvent.ACTION_DOWN && !isPen(e, 0) && tabletCaptionTapAllowed(penId != -1, e.eventTime, lastPenUp)) {
            val hit = when {
                picture != null && pictureBounds.contains(e.x, e.y) -> TAP_PICTURE
                else -> 0
            }
            if (hit != 0) { tap = hit; tapX = e.x; tapY = e.y; return true }
        }
        if (tap != 0) {
            when (e.actionMasked) {
                MotionEvent.ACTION_UP -> {
                    val which = tap
                    tap = 0
                    if (which == TAP_PICTURE && pictureBounds.contains(e.x, e.y)) { pictureLarge = !pictureLarge; onPictureLarge(pictureLarge); invalidate() }
                    return true
                }
                MotionEvent.ACTION_CANCEL, MotionEvent.ACTION_POINTER_DOWN -> tap = 0
                MotionEvent.ACTION_MOVE -> {
                    if (kotlin.math.abs(e.x - tapX) > tapSlop || kotlin.math.abs(e.y - tapY) > tapSlop) tap = 0
                    return true
                }
            }
        }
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
                val (n, cx, cy, span) = readGrip(e, -1)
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

    private fun readGrip(e: MotionEvent, exclude: Int): Grip {
        var n = 0; var sx = 0f; var sy = 0f
        for (i in 0 until e.pointerCount) { if (i == exclude) continue; n++; sx += e.getX(i); sy += e.getY(i) }
        if (n == 0) return Grip(0, 0f, 0f, 0f)
        val cx = sx / n; val cy = sy / n
        var d = 0f
        for (i in 0 until e.pointerCount) { if (i == exclude) continue; d += kotlin.math.hypot(e.getX(i) - cx, e.getY(i) - cy) }
        return Grip(n, cx, cy, if (n >= 2) 2 * d / n else 0f)
    }

    private fun readAnchor(e: MotionEvent, exclude: Int) {
        val g = readGrip(e, exclude)
        readN = g.n; readX = g.x; readY = g.y; readSpan = g.span
    }

    private fun sendScroll(now: Long = SystemClock.uptimeMillis()) {
        val dx = pendDx; val dy = pendDy; val zoom = pendZoom
        if (dx == 0f && dy == 0f && zoom == 1.0) return
        pendDx = 0f; pendDy = 0f; pendZoom = 1.0
        val region = picture?.region ?: target.view ?: return
        val k = region.w / readRect.width().coerceAtLeast(1f)
        lastScrollMs = now
        // The page follows the fingers: dragging right shows what is to the left, so the Mac's view moves the other way.
        onScroll(-dx * k, -dy * k, zoom)
    }

    private fun isCanceled(e: MotionEvent) = Build.VERSION.SDK_INT >= 33 && (e.flags and MotionEvent.FLAG_CANCELED) != 0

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

    /** Drops the stroke in progress and stops any gesture. Called on cancel, pause, focus loss, bubble and panel open. */
    fun releaseAll() {
        tap = 0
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
        val send = if (t.usable) PathTarget(t.noteId!!, t.sheetId!!, if (f != null) "canvas" else "view", if (f != null) null else t.rev,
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
        val device = e.device
        val f = frame
        strokeFrame = f
        val x = streamX(m, f, e.getX(i)); val y = streamY(m, f, e.getY(i))
        val timeNs = e.penTimeNanos() // one read: the millisecond stamp is derived from it
        val sent = pen.down(
            x, y, e.getPressure(i),
            e.getAxisValue(MotionEvent.AXIS_TILT, i), e.getAxisValue(MotionEvent.AXIS_ORIENTATION, i), timeNs / 1_000_000L,
            hasTilt = device?.getMotionRange(MotionEvent.AXIS_TILT) != null,
            hasOrientation = device?.getMotionRange(MotionEvent.AXIS_ORIENTATION) != null,
            space = if (f != null) CoordinateSpace.CANVAS else CoordinateSpace.VIEW_RELATIVE,
            timeNs = timeNs,
        )
        pen.flush()
        // The pen ring has the sample; only now the pad's own ink.
        if (sent && f != null) wetDown(pen, e, i, m, f)
    }

    /**
     * Starts the wet stroke under the pen with the brush it is sent with, mapped through the stroke's pen frame [f] into its sheet's
     * own units (the copy's units), so the kept stroke and the copy's stroke lie exactly where the wet one was drawn. Local mode only,
     * as the plain line was: in whole view the pad's samples are the Mac's view units, not the note's.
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
        val device = e.device
        val samples = MeasuredGesture(frozen, hasTilt = device?.getMotionRange(MotionEvent.AXIS_TILT) != null,
            hasOrientation = device?.getMotionRange(MotionEvent.AXIS_ORIENTATION) != null)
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

    private fun recordWet(e: MotionEvent, i: Int) {
        val g = wetStroke?.samples ?: return
        for (h in 0 until e.historySize) g.add(e.getHistoricalX(i, h), e.getHistoricalY(i, h), e.getHistoricalPressure(i, h), e.getHistoricalEventTime(h),
            e.getHistoricalAxisValue(MotionEvent.AXIS_TILT, i, h), e.getHistoricalAxisValue(MotionEvent.AXIS_ORIENTATION, i, h))
        g.add(e.getX(i), e.getY(i), e.getPressure(i), e.eventTime, e.getAxisValue(MotionEvent.AXIS_TILT, i), e.getAxisValue(MotionEvent.AXIS_ORIENTATION, i))
    }

    /** Every historical sample, oldest first, then the current one: one batch, one frame. */
    private fun streamMove(pen: StreamPen, e: MotionEvent, i: Int) {
        val m = mapper ?: return
        val f = strokeFrame
        for (h in 0 until e.historySize) {
            lastX = e.getHistoricalX(i, h); lastY = e.getHistoricalY(i, h)
            val x = streamX(m, f, lastX); val y = streamY(m, f, lastY)
            val historyNs = e.penTimeNanos(h)
            pen.move(x, y, e.getHistoricalPressure(i, h),
                e.getHistoricalAxisValue(MotionEvent.AXIS_TILT, i, h), e.getHistoricalAxisValue(MotionEvent.AXIS_ORIENTATION, i, h),
                historyNs / 1_000_000L, historyNs)
        }
        lastX = e.getX(i); lastY = e.getY(i)
        val x = streamX(m, f, lastX); val y = streamY(m, f, lastY)
        val nowNs = e.penTimeNanos()
        pen.move(x, y, e.getPressure(i),
            e.getAxisValue(MotionEvent.AXIS_TILT, i), e.getAxisValue(MotionEvent.AXIS_ORIENTATION, i), nowNs / 1_000_000L, nowNs)
        pen.flush()
        wetMove(e, i)
    }

    // Pad pixel to what Stream sends: canvas units through the pen frame [f], or view-relative units without one. The
    // same maths as [FrameMapping.toCanvas] and [StreamMapping.toView], without their allocation per sample.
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

    private fun fingerSpan(e: MotionEvent, excludeIndex: Int, cx: Float, cy: Float): Float {
        var n = 0; var sum = 0f
        for (i in 0 until e.pointerCount) {
            if (i == excludeIndex || e.getToolType(i) != MotionEvent.TOOL_TYPE_FINGER) continue
            n++; sum += kotlin.math.hypot(e.getX(i) - cx, e.getY(i) - cy)
        }
        return if (n == 0) 0f else 2 * sum / n
    }

    private fun updateFrameGesture(e: MotionEvent, excludeIndex: Int, n: Int, cx: Float, cy: Float) {
        val start = frame
        if (start == null || !tabletFrameGestureAllowed(true, penId != -1, e.eventTime, lastPenUp, n)) { endFrameGesture(); return }
        // The set of fingers changed: carry on from the frame as it is now.
        gestureStart = start; gestureX0 = cx; gestureY0 = cy
        gestureSpan0 = fingerSpan(e, excludeIndex, cx, cy)
        askedFrame = start
        gesturing = true
    }

    private fun frameMove(e: MotionEvent) {
        val m = mapper ?: return
        val start = gestureStart ?: return
        val (n, cx, cy) = fingerCentroid(e, -1)
        if (n != 2) return
        val span = fingerSpan(e, -1, cx, cy)
        val ratio = if (gestureSpan0 > dp(32f) && span > dp(16f)) (span / gestureSpan0).toDouble() else 1.0
        val next = FrameMapping.gesture(m.activeArea, start, gestureX0.toDouble(), gestureY0.toDouble(), cx.toDouble(), cy.toDouble(), ratio, target.view, unbounded = target.pageHeight == null)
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

    private fun fingerCentroid(e: MotionEvent, excludeIndex: Int): Triple<Int, Float, Float> {
        var n = 0; var sx = 0f; var sy = 0f
        for (i in 0 until e.pointerCount) {
            if (i == excludeIndex || e.getToolType(i) != MotionEvent.TOOL_TYPE_FINGER) continue
            n++; sx += e.getX(i); sy += e.getY(i)
        }
        return if (n == 0) Triple(0, 0f, 0f) else Triple(n, sx / n, sy / n)
    }

    /** Starts, re-anchors or ends the frame gesture whenever the set of fingers changes. */
    private fun updateDrag(e: MotionEvent, excludeIndex: Int) {
        val (n, cx, cy) = fingerCentroid(e, excludeIndex)
        updateFrameGesture(e, excludeIndex, n, cx, cy)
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
        val r = u(10f, 8f, 16f)
        val inset = outlinePaint.strokeWidth / 2
        drawNote(canvas, a)
        drawPicture(canvas, a)
        canvas.drawRoundRect(a.left.toFloat() + inset, a.top.toFloat() + inset, a.right.toFloat() - inset, a.bottom.toFloat() - inset,
            r, r, outlinePaint)
        if (!readMode) drawMap(canvas, a)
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

    /**
     * The Mac's picture of what the pad covers. Large: under the pen, placed by the canvas region it shows, so a frame
     * that has moved since slides the old picture until the next arrives. Small: a thumbnail in the top-left corner.
     * A tap on the thumbnail, or on the corner mark of the large picture, switches between the two.
     */
    private fun drawPicture(canvas: Canvas, a: PadRect) {
        val p = picture ?: run { pictureBounds.setEmpty(); return }
        val edge = u(8f, 8f, 14f)
        if (readMode) {
            // The whole of the Mac's view, as large as the pad allows, nothing else on it.
            val s = minOf(a.width / p.bitmap.width, a.height / p.bitmap.height).toFloat()
            val w = p.bitmap.width * s; val h = p.bitmap.height * s
            val x = (a.left + (a.width - w) / 2).toFloat(); val y = (a.top + (a.height - h) / 2).toFloat()
            readRect.set(x, y, x + w, y + h)
            pictureBounds.setEmpty()
            picturePaint.alpha = 255
            canvas.drawBitmap(p.bitmap, null, readRect, picturePaint)
            return
        }
        if (pictureLarge) {
            val f = frame
            val dest = if (f != null) RectF(
                FrameMapping.toPadX(a, f, p.region.x), FrameMapping.toPadY(a, f, p.region.y),
                FrameMapping.toPadX(a, f, p.region.right), FrameMapping.toPadY(a, f, p.region.bottom))
            else RectF(a.left.toFloat(), a.top.toFloat(), a.right.toFloat(), a.bottom.toFloat())
            canvas.save()
            canvas.clipRect(a.left.toFloat(), a.top.toFloat(), a.right.toFloat(), a.bottom.toFloat())
            picturePaint.alpha = 215
            canvas.drawBitmap(p.bitmap, null, dest, picturePaint)
            canvas.restore()
            // The corner mark: a small frame within a frame, "make this small".
            val s = dp(18f)
            val x = a.left.toFloat() + edge; val y = a.top.toFloat() + edge
            mapPaint.style = Paint.Style.STROKE; mapPaint.strokeWidth = dp(1.2f); mapPaint.color = Color.argb(150, 255, 255, 255)
            canvas.drawRoundRect(x, y, x + s, y + s * 0.7f, dp(2f), dp(2f), mapPaint)
            canvas.drawRoundRect(x, y, x + s * 0.5f, y + s * 0.35f, dp(1f), dp(1f), mapPaint)
            pictureBounds.set(x - dp(16f), y - dp(16f), x + s + dp(20f), y + s + dp(20f))
        } else {
            val w = (a.width * 0.3).toFloat().coerceIn(dp(120f), dp(260f))
            val h = w * p.bitmap.height / p.bitmap.width.coerceAtLeast(1)
            val x = a.left.toFloat() + edge; val y = a.top.toFloat() + edge
            pictureBounds.set(x, y, x + w, y + h)
            picturePaint.alpha = 235
            canvas.drawBitmap(p.bitmap, null, pictureBounds, picturePaint)
            mapPaint.style = Paint.Style.STROKE; mapPaint.strokeWidth = dp(1f); mapPaint.color = Color.argb(90, 255, 255, 255)
            canvas.drawRect(pictureBounds, mapPaint)
        }
    }

    /** Local: where the pen frame sits in the Mac's window, bottom-left. The window is the outline, the frame the fill. */
    private fun drawMap(canvas: Canvas, a: PadRect) {
        val f = frame ?: return
        val view = target.view ?: return
        if (view.w <= 0 || view.h <= 0) return
        val edge = u(8f, 8f, 14f)
        val w = u(40f, 56f, 96f)
        val k = w / view.w.toFloat()
        val h = view.h.toFloat() * k
        val left = a.left.toFloat() + edge; val top = a.bottom.toFloat() - edge - h
        mapPaint.style = Paint.Style.FILL; mapPaint.color = Color.argb(150, 0, 0, 0)
        canvas.drawRect(left, top, left + w, top + h, mapPaint)
        mapPaint.style = Paint.Style.STROKE; mapPaint.strokeWidth = dp(1f); mapPaint.color = Color.argb(70, 255, 255, 255)
        canvas.drawRect(left, top, left + w, top + h, mapPaint)
        val fl = (left + (f.x - view.x).toFloat() * k).coerceIn(left, left + w); val ft = (top + (f.y - view.y).toFloat() * k).coerceIn(top, top + h)
        val fr = (left + (f.right - view.x).toFloat() * k).coerceIn(left, left + w); val fb = (top + (f.bottom - view.y).toFloat() * k).coerceIn(top, top + h)
        mapPaint.style = Paint.Style.FILL; mapPaint.color = Color.argb(90, 0xd3, 0x99, 0x99)
        canvas.drawRect(fl, ft, fr, fb, mapPaint)
        mapPaint.style = Paint.Style.STROKE; mapPaint.color = ACCENT
        canvas.drawRect(fl, ft, fr, fb, mapPaint)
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
        /** Room kept free on each side of the active area; the tool bubble docks in the right one. */
        const val BUBBLE_ZONE_DP = 88f
        private const val TAP_PICTURE = 2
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
