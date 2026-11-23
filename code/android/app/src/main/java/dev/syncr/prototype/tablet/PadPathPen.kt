package dev.syncr.prototype.tablet

import android.graphics.Canvas
import android.graphics.Color
import android.graphics.DashPathEffect
import android.graphics.Paint
import android.graphics.Path
import android.os.SystemClock
import android.view.View
import dev.syncr.prototype.link.PadPaths
import dev.syncr.prototype.notes.CanvasScene

/** Where a path goes: the Mac's note and sheet, its units (`canvas` in Local mode, else `view` at target revision [rev]) and the map into them. */
internal class PathTarget(val note: String, val sheet: String, val space: String, val rev: Long?, val x: (Float) -> Float, val y: (Float) -> Float)

/**
 * The pad's pen under Eraser, Lasso and Typing (tablet-tools-v1 P.4): what it does goes to the Mac as `path` messages through
 * [paths], never as ink, and the pad draws its own trail for it: the eraser a hollow ring at the pen as wide as the Mac erases at the
 * current mapping, the lasso a dashed trail that stays until the Mac's next picture or [LASSO_HOLD_MS], Typing a small ring at the
 * tap. Main thread only; nothing here waits on the link.
 */
internal class PadPathPen(private val view: View, private val density: Float) {
    /** Set while the connection carries `tools`. */
    var paths: PadPaths? = null
    /** Pad pixels per canvas unit at the current mapping, for the eraser's ring; 0 when the Mac has not said what the pad covers. */
    var pixelsPerUnit = 0f
    /** The gesture in progress is being sent (the Mac had a writable note when the pen came down). */
    private var sending = false
    private var target: PathTarget? = null
    private val flush = Runnable { paths?.flush(); if (paths?.active == true) scheduleFlush() }
    /** The lasso's dashed trail, in pad pixels. */
    private val lasso = ArrayList<Float>()
    private var lassoEndedAt = 0L
    private val lassoPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE; strokeCap = Paint.Cap.ROUND; strokeJoin = Paint.Join.ROUND
        pathEffect = DashPathEffect(floatArrayOf(dp(7f), dp(6f)), 0f)
    }
    private val lassoPath = Path()
    private val ringPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; color = Color.WHITE; strokeWidth = dp(1.5f) }

    private fun dp(v: Float) = v * density

    private val eraserRing: Float get() = eraserRing(pixelsPerUnit, density)

    /** Pen down with [tool] at pad pixel ([x], [y]); [send] is null when the Mac has nothing writable (the pad shows the pen, nothing is sent). */
    fun down(tool: TabletPadView.PenTool, x: Float, y: Float, send: PathTarget?) {
        sending = false
        target = send
        if (tool == TabletPadView.PenTool.SELECT) { lasso.clear(); lasso += x; lasso += y; lassoEndedAt = 0L }
        val p = paths ?: return
        val t = send ?: return
        val kind = when (tool) { TabletPadView.PenTool.ERASE -> "erase"; TabletPadView.PenTool.SELECT -> "select"; else -> "tap" }
        p.begin(kind, t.note, t.sheet, t.space, t.rev, t.x(x), t.y(y))
        sending = true
        p.flush()
        scheduleFlush()
    }

    /** One more sample of the gesture (every historical one is passed, so the path is as fine as the pen's own). */
    fun point(tool: TabletPadView.PenTool, x: Float, y: Float) {
        if (tool == TabletPadView.PenTool.SELECT) { lasso += x; lasso += y }
        val t = target
        if (sending && t != null) paths?.add(t.x(x), t.y(y))
    }

    /** After a batch of samples: what is due goes out. */
    fun moved() { if (sending) paths?.flush() }

    fun up(tool: TabletPadView.PenTool, canceled: Boolean) {
        val p = paths
        if (sending) { if (canceled) p?.cancel() else p?.end() }
        sending = false
        target = null
        view.removeCallbacks(flush)
        if (tool == TabletPadView.PenTool.SELECT) {
            // A tap leaves no lasso behind; a drawn one stays a moment, until the Mac's picture shows the selection.
            if (canceled || lasso.size <= 4) lasso.clear() else { lassoEndedAt = SystemClock.uptimeMillis(); view.postInvalidateDelayed(LASSO_HOLD_MS + 20) }
        }
    }

    /** A picture of the Mac's arrived: a finished lasso's trail has done its job. */
    fun pictureArrived() { if (lassoEndedAt != 0L) { lasso.clear(); lassoEndedAt = 0L } }

    /** The tool changed while no pen is down: a lasso trail belongs to the Lasso only. */
    fun toolChanged(next: TabletPadView.PenTool) { if (next != TabletPadView.PenTool.SELECT) lasso.clear() }

    /**
     * Draws [tool]'s trail with the pen at ([x], [y]) (NaN: not over the pad); [down] while it touches. Under the Lasso the pen itself
     * is the ink trail's dot, drawn by [dot].
     */
    fun draw(canvas: Canvas, tool: TabletPadView.PenTool, x: Float, y: Float, down: Boolean, accent: Int, lassoWidth: Float, dot: (Float, Float) -> Unit) {
        val now = SystemClock.uptimeMillis()
        if (lassoEndedAt != 0L && now - lassoEndedAt > LASSO_HOLD_MS) { lasso.clear(); lassoEndedAt = 0L }
        if (tool == TabletPadView.PenTool.SELECT || lasso.isNotEmpty()) {
            lassoPaint.color = accent
            lassoPaint.strokeWidth = lassoWidth
            if (lasso.size >= 4) {
                lassoPath.rewind()
                lassoPath.moveTo(lasso[0], lasso[1])
                var i = 2
                while (i + 1 < lasso.size) { lassoPath.lineTo(lasso[i], lasso[i + 1]); i += 2 }
                canvas.drawPath(lassoPath, lassoPaint)
            }
            if (lassoEndedAt != 0L) view.postInvalidateDelayed(LASSO_HOLD_MS - (now - lassoEndedAt) + 20)
        }
        if (!x.isNaN()) {
            ringPaint.alpha = if (down) 230 else 130
            when (tool) {
                TabletPadView.PenTool.ERASE -> canvas.drawCircle(x, y, eraserRing, ringPaint)
                TabletPadView.PenTool.TYPE -> canvas.drawCircle(x, y, dp(7f), ringPaint)
                else -> dot(x, y)
            }
        }
        if (down && tool == TabletPadView.PenTool.SELECT) view.postInvalidateOnAnimation()
    }

    fun release() { view.removeCallbacks(flush) }

    private fun scheduleFlush() { view.removeCallbacks(flush); view.postDelayed(flush, PadPaths.BATCH_MS) }

    companion object {
        /** The lasso's dashed trail stays this long after the pen lifts when no picture of the Mac's comes sooner. */
        const val LASSO_HOLD_MS = 2_000L
        /** The eraser's ring before the Mac has said what the pad covers, and the sizes it is kept within. */
        const val ERASER_RING_DP = 14f
        const val ERASER_RING_MIN_DP = 4f
        const val ERASER_RING_MAX_DP = 48f

        /** The eraser's ring in pad pixels: the Mac's reach beyond a stroke's edge at the mapping, within what a pen tip can sensibly show. */
        fun eraserRing(pixelsPerUnit: Float, density: Float): Float =
            if (pixelsPerUnit > 0f) (CanvasScene.ERASER_RADIUS * pixelsPerUnit).coerceIn(ERASER_RING_MIN_DP * density, ERASER_RING_MAX_DP * density)
            else ERASER_RING_DP * density
    }
}
