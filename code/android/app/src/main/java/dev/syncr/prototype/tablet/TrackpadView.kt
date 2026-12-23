package dev.syncr.prototype.tablet

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.os.SystemClock
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import dev.syncr.prototype.link.PointerInput
import dev.syncr.prototype.notes.isPenTool
import dev.syncr.prototype.ui.theme.PaperColours

/**
 * Local contact feedback never waits for Wi-Fi and is never saved as note ink. Fingers are a relative trackpad ([TrackpadGesture]); the
 * S Pen is a drawing tablet over the whole of one Mac screen ([TrackpadPen]) and a palm never acts while it is near.
 */
class TrackpadView(context: Context) : View(context) {

    var onInput: (PointerInput) -> Unit = {}
    var onArea: (PadRect) -> Unit = {}
    var enabledForInput = false
        set(value) { if (!value) releaseAll(); field = value }
    var trailMs = TabletSettings.TRAIL_DEFAULT_MS
    /** The theme's line colour: the pen's active area is outlined in it while the pen is near. */
    var outlineColour = Color.TRANSPARENT
    /** Width over height of the Mac screen the pen acts on; the active area takes its shape. Null: the pen does nothing. */
    var aspect: Double? = null
        set(value) { if (value != field) { field = value; updateArea(); invalidate() } }
    private val response = TrackpadResponse()
    var tuning: TrackpadTuning
        get() = response.tuning
        set(value) { response.tuning = value }
    private var inputTime = 0L
    private val density = resources.displayMetrics.density
    private val gesture = TrackpadGesture(ViewConfiguration.get(context).scaledTouchSlop / density,
        ViewConfiguration.getDoubleTapTimeout().toLong()) { onInput(response.apply(it, inputTime)) }
    private val pen = TrackpadPen { onInput(it) }.also { it.onArrive = ::fingersAway }
    /** Fingers that landed while the pen was near, or were there when it arrived: palms, ignored until they lift. */
    private val ignored = mutableSetOf<Int>()
    private val outline = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeWidth = density }
    private data class Point(val x: Float, val y: Float, val t: Long)
    private class Trail(val id: Int) { val points = ArrayDeque<Point>(); var down = true }
    private val trails = ArrayDeque<Trail>()
    private val active = mutableMapOf<Int, Trail>()
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply { strokeCap = Paint.Cap.ROUND; strokeWidth = 2.5f * density }
    private val heartbeat = object : Runnable {
        override fun run() { if (active.isNotEmpty() && enabledForInput) { gesture.heartbeat(); pen.heartbeat(); postDelayed(this, 150) } }
    }

    init {
        contentDescription = "Mac trackpad. One finger moves; tap clicks; two fingers scroll or tap to right-click. Double tap and hold to drag. " +
            "The pen is a drawing tablet over the Mac screen."
        isFocusable = true
    }

    /** The fingers down, less the pen and the palms, less the pointer at index [except]. */
    private fun contacts(e: MotionEvent, except: Int = -1) = (0 until e.pointerCount)
        .filter { it != except && !isPenTool(e.getToolType(it)) && e.getPointerId(it) !in ignored }
        .map { PadContact(e.getPointerId(it), e.getX(it) / density, e.getY(it) / density) }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        if (!enabledForInput) return true
        parent?.requestDisallowInterceptTouchEvent(true)
        val now = event.eventTime
        inputTime = now
        val action = event.actionMasked
        val index = event.actionIndex
        val id = event.getPointerId(index)
        val byPen = isPenTool(event.getToolType(index))
        when (action) {
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_POINTER_DOWN -> {
                // Moves at the touch rate, not batched once per display frame (deepen-link-v2 T.4; TrackpadRateTest checks travel and clicks).
                if (action == MotionEvent.ACTION_DOWN) requestUnbufferedDispatch(event)
                if (byPen) penDown(event, index, id, now) else fingerDown(event, id, now)
            }
            MotionEvent.ACTION_MOVE -> {
                record(event, now)
                for (i in 0 until event.pointerCount) if (isPenTool(event.getToolType(i)) && pen.touching) pen.move(event.getX(i), event.getY(i))
                if (!pen.blocks(now)) gesture.move(contacts(event))
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_POINTER_UP -> {
                if (byPen) {
                    record(event, now)
                    pen.up(event.getX(index), event.getY(index), now)
                    active.remove(id)?.down = false
                    if (active.isEmpty()) removeCallbacks(heartbeat)
                } else fingerUp(event, id, now)
                if (action == MotionEvent.ACTION_UP) performClick()
            }
            MotionEvent.ACTION_CANCEL -> releaseAll()
        }
        invalidate()
        return true
    }

    private fun startTrail(event: MotionEvent, id: Int, now: Long) {
        val trail = Trail(id)
        trails += trail; active[id] = trail
        while (trails.size > 24) trails.removeFirst()
        record(event, now)
        removeCallbacks(heartbeat); postDelayed(heartbeat, 150)
    }

    private fun fingerDown(event: MotionEvent, id: Int, now: Long) {
        if (pen.blocks(now)) { ignored += id; return }
        response.reset(now)
        startTrail(event, id, now)
        gesture.down(contacts(event), now)
    }

    private fun fingerUp(event: MotionEvent, id: Int, now: Long) {
        if (ignored.remove(id)) return
        record(event, now)
        gesture.move(contacts(event))
        gesture.up(contacts(event, event.actionIndex), now)
        response.reset(now)
        active.remove(id)?.down = false
        if (active.isEmpty()) removeCallbacks(heartbeat)
    }

    private fun penDown(event: MotionEvent, index: Int, id: Int, now: Long) {
        pen.down(event.getX(index), event.getY(index))
        startTrail(event, id, now)
    }

    /** The pen came into range: a finger gesture in progress ends, and the fingers still down are palms until they lift. */
    private fun fingersAway() {
        gesture.cancel(); response.reset()
        for (id in active.keys.toList()) { ignored += id; active.remove(id)?.down = false }
    }

    override fun onHoverEvent(event: MotionEvent): Boolean {
        if (!enabledForInput || !isPenTool(event.getToolType(0))) return super.onHoverEvent(event)
        when (event.actionMasked) {
            MotionEvent.ACTION_HOVER_ENTER, MotionEvent.ACTION_HOVER_MOVE -> pen.hover(event.x, event.y)
            MotionEvent.ACTION_HOVER_EXIT -> pen.hoverEnd(event.eventTime)
        }
        invalidate()
        return true
    }

    private fun record(e: MotionEvent, time: Long) {
        for (i in 0 until e.pointerCount) {
            val trail = active[e.getPointerId(i)] ?: continue
            trail.points += Point(e.getX(i), e.getY(i), time)
            while (trail.points.size > 128) trail.points.removeFirst()
        }
    }

    fun releaseAll() {
        inputTime = SystemClock.uptimeMillis()
        gesture.cancel(); pen.cancel(inputTime); response.reset(); removeCallbacks(heartbeat)
        trails.clear(); active.clear(); ignored.clear(); invalidate()
    }

    /** The pen's active area: the Mac screen's shape, as large as fits, centred. */
    private fun updateArea() {
        pen.reshape(aspect?.takeIf { it > 0 && it.isFinite() && width > 0 && height > 0 }
            ?.let { TabletMapper.letterbox(PadRect(0.0, 0.0, width.toDouble(), height.toDouble()), it, 1.0) }, SystemClock.uptimeMillis())
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        releaseAll()
        updateArea()
        onArea(PadRect(0.0, 0.0, w.toDouble(), h.toDouble()))
    }
    override fun onDetachedFromWindow() { releaseAll(); super.onDetachedFromWindow() }
    override fun performClick(): Boolean { super.performClick(); return true }

    override fun onDraw(canvas: Canvas) {
        canvas.drawColor(Color.BLACK)
        val now = SystemClock.uptimeMillis()
        drawOutline(canvas, now)
        val iterator = trails.iterator()
        while (iterator.hasNext()) {
            val trail = iterator.next()
            while (trail.points.size > 1 && now - trail.points.first().t > trailMs) trail.points.removeFirst()
            if (!trail.down && (trail.points.lastOrNull()?.let { now - it.t > trailMs } != false)) { iterator.remove(); continue }
            val colour = CONTACT_COLOURS[Math.floorMod(trail.id, CONTACT_COLOURS.size)]
            var before: Point? = null
            for (point in trail.points) {
                val alpha = ((1f - (now - point.t).toFloat() / trailMs).coerceIn(0f, 1f) * 200).toInt()
                paint.color = colour; paint.alpha = alpha
                before?.let { canvas.drawLine(it.x, it.y, point.x, point.y, paint) }
                before = point
            }
            trail.points.lastOrNull()?.let {
                paint.color = colour
                paint.alpha = if (trail.down) 230 else ((1f - (now - it.t).toFloat() / trailMs).coerceIn(0f, 1f) * 230).toInt()
                canvas.drawCircle(it.x, it.y, 7f * density, paint)
            }
        }
        if (trails.isNotEmpty()) postInvalidateOnAnimation()
    }

    /** A thin quiet outline of the pen's active area while the pen is near; it fades once it has gone. */
    private fun drawOutline(canvas: Canvas, now: Long) {
        val a = pen.area ?: return
        val fade = if (pen.near) 1f else (1f - (now - pen.awayAt).toFloat() / OUTLINE_FADE_MS).coerceIn(0f, 1f)
        if (fade <= 0f) return
        outline.color = outlineColour
        outline.alpha = (Color.alpha(outlineColour) * fade).toInt()
        canvas.drawRect(a.left.toFloat(), a.top.toFloat(), a.right.toFloat(), a.bottom.toFloat(), outline)
        if (!pen.near) postInvalidateOnAnimation()
    }

    companion object {
        private const val OUTLINE_FADE_MS = 400L
        // Contacts on the black ground: the dark paper's marks, one a finger.
        private val CONTACT_COLOURS = intArrayOf(PaperColours.accent(true), PaperColours.connected(true), PaperColours.needsYou(true),
            PaperColours.soft(true), PaperColours.disconnected(true))
    }
}
