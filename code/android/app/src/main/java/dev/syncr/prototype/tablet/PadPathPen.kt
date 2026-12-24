package dev.syncr.prototype.tablet

import android.graphics.Canvas
import android.graphics.DashPathEffect
import android.graphics.Paint
import android.graphics.Path
import android.os.SystemClock
import android.view.View
import dev.syncr.core.PadPathKind
import dev.syncr.prototype.link.PadPaths

/** Where a path goes: the Mac's note and sheet, and the map from pad pixels into its canvas units. */
internal class PathTarget(val note: String, val sheet: String, val x: (Float) -> Float, val y: (Float) -> Float)

/**
 * The pad's pen under Eraser, Lasso and Typing (tablet-tools-v1 P.4): what it does goes to the Mac as `path` messages through
 * [paths], never as ink, and the pad draws its own trail for it: the eraser nothing (the system's hover cursor, and the pad hides what it
 * touches, [PadEraseHide]), the lasso a dashed trail that stays for [LASSO_HOLD_MS], Typing a small ring at the
 * tap. Main thread only; nothing here waits on the link.
 */
internal class PadPathPen(private val view: View, private val density: Float) {
    /** Set while connected. */
    var paths: PadPaths? = null
    /** The gesture in progress is being sent (the Mac had a writable note when the pen came down). */
    private var sending = false
    private var target: PathTarget? = null
    private val flush = Runnable { paths?.flush(); if (paths?.active == true) scheduleFlush() }
    /** The lasso's dotted trail, in pad pixels; with [boxed] it shows the rectangle from where it began to where it is. */
    private val lasso = ArrayList<Float>()
    private var lassoEndedAt = 0L
    private val lassoPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE; strokeCap = Paint.Cap.ROUND; strokeJoin = Paint.Join.ROUND
        strokeWidth = dp(1.5f)
        pathEffect = DashPathEffect(floatArrayOf(dp(1.5f), dp(4.5f)), 0f)
    }
    private val lassoPath = Path()
    /** The Lasso is in Box mode, as the phone's notes screen and the Mac then draw it. */
    var boxed = false
    /** False while the pen is on the Mac's selection: it drags the box, and no lasso is drawn. */
    var trail = true
    private val ringPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeWidth = dp(1.5f) }

    private fun dp(v: Float) = v * density

    /** Pen down with [tool] at pad pixel ([x], [y]); [send] is null when the Mac has nothing writable (the pad shows the pen, nothing is sent). */
    fun down(tool: TabletPadView.PenTool, x: Float, y: Float, send: PathTarget?) {
        sending = false
        target = send
        if (tool == TabletPadView.PenTool.SELECT) { lasso.clear(); lasso += x; lasso += y; lassoEndedAt = 0L }
        val p = paths ?: return
        val t = send ?: return
        val kind = when (tool) { TabletPadView.PenTool.ERASE -> PadPathKind.ERASE; TabletPadView.PenTool.SELECT -> PadPathKind.SELECT; else -> PadPathKind.TAP }
        p.begin(kind, t.note, t.sheet, t.x(x), t.y(y))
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
        if (!trail) { lasso.clear(); trail = true }
        val p = paths
        if (sending) { if (canceled) p?.cancel() else p?.end() }
        sending = false
        target = null
        view.removeCallbacks(flush)
        if (tool == TabletPadView.PenTool.SELECT) {
            // A tap leaves no lasso behind; a drawn one stays a moment, for the Mac's selection to show.
            if (canceled || lasso.size <= 4) lasso.clear() else { lassoEndedAt = SystemClock.uptimeMillis(); view.postInvalidateDelayed(LASSO_HOLD_MS + 20) }
        }
    }

    /** The tool changed while no pen is down: a lasso trail belongs to the Lasso only. */
    fun toolChanged(next: TabletPadView.PenTool) { if (next != TabletPadView.PenTool.SELECT) lasso.clear() }

    /** The Mac's selection box takes over from the trail that asked for it. */
    fun clearTrail() { lasso.clear() }

    /**
     * Draws [tool]'s trail with the pen at ([x], [y]) (NaN: not over the pad); [down] while it touches. The Lasso has no mark at the pen
     * (the system's hover cursor shows it): only its dashed trail.
     */
    fun draw(canvas: Canvas, tool: TabletPadView.PenTool, x: Float, y: Float, down: Boolean, accent: Int, ring: Int) {
        val now = SystemClock.uptimeMillis()
        if (lassoEndedAt != 0L && now - lassoEndedAt > LASSO_HOLD_MS) { lasso.clear(); lassoEndedAt = 0L }
        if (trail && (tool == TabletPadView.PenTool.SELECT || lasso.isNotEmpty())) {
            lassoPaint.color = accent
            if (lasso.size >= 4) {
                lassoPath.rewind()
                if (boxed) {
                    val ax = lasso[0]; val ay = lasso[1]; val bx = lasso[lasso.size - 2]; val by = lasso[lasso.size - 1]
                    lassoPath.addRect(minOf(ax, bx), minOf(ay, by), maxOf(ax, bx), maxOf(ay, by), Path.Direction.CW)
                } else {
                    lassoPath.moveTo(lasso[0], lasso[1])
                    var i = 2
                    while (i + 1 < lasso.size) { lassoPath.lineTo(lasso[i], lasso[i + 1]); i += 2 }
                }
                canvas.drawPath(lassoPath, lassoPaint)
            }
            if (lassoEndedAt != 0L) view.postInvalidateDelayed(LASSO_HOLD_MS - (now - lassoEndedAt) + 20)
        }
        if (!x.isNaN()) {
            ringPaint.color = ring
            ringPaint.alpha = if (down) 230 else 130
            when (tool) {
                TabletPadView.PenTool.TYPE -> canvas.drawCircle(x, y, dp(7f), ringPaint)
                else -> Unit // the Eraser and the Lasso have no mark at the pen: the system's hover cursor
            }
        }
        if (down && tool == TabletPadView.PenTool.SELECT) view.postInvalidateOnAnimation()
    }

    private fun scheduleFlush() { view.removeCallbacks(flush); view.postDelayed(flush, PadPaths.BATCH_MS) }

    companion object {
        /** The lasso's dashed trail stays this long after the pen lifts, for the Mac's selection to show. */
        const val LASSO_HOLD_MS = 2_000L
    }
}
