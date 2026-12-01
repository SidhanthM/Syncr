package dev.syncr.prototype.notes

import android.graphics.Canvas
import android.graphics.DashPathEffect
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.Path
import androidx.compose.ui.graphics.asAndroidPath
import dev.syncr.prototype.stipple.Strands
import dev.syncr.prototype.ui.PenShapes

/**
 * Draws the selection box (flow-v1 S.2, R1.8): its outline is a dashed line written in ink out of feathered strands, its handles round,
 * and nothing inside it. The dashes are built
 * once for the resting box and only moved by a gesture in progress, so nothing is allocated per frame while one runs. A freeform lasso's
 * selection keeps the shape that was drawn: its own dotted line in [accent] (as the lasso was drawn) instead of the box's, handles in [accent].
 */
internal class SelectionPaint(private val density: Float, private val accent: Int) {
    private val outlinePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.ROUND
        strokeWidth = 1.5f * density
        pathEffect = DashPathEffect(floatArrayOf(1.5f * density, 4.5f * density), 0f)
    }
    private val outlinePath = Path()
    private val handleFill = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
    private val handleLine = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeWidth = 1.3f * density; strokeCap = Paint.Cap.ROUND }
    private val inkFill = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
    private val toScreen = Matrix()
    private val toCanvas = Matrix()
    private val gestureMatrix = Matrix()
    private val total = Matrix()
    private val values = FloatArray(9)

    private var shapesKey = 0L
    private var shapes: PenShapes? = null

    fun draw(canvas: Canvas, frame: SelectionFrame, dark: Boolean) {
        val m = frame.mapping
        val outline = frame.outline
        val ink = if (outline != null) accent else if (dark) 0xfff0efea.toInt() else 0xff1b1b1b.toInt()
        val paper = if (dark) 0xff1e1e1e.toInt() else 0xffffffff.toInt()
        // A freeform selection is only its shape: no box and no handles (it is moved by a drag and scaled by a pinch).
        if (outline != null) { drawOutline(canvas, outline, frame); return }
        drawBox(canvas, frame, ink)
        drawHandles(canvas, frame, ink, paper)
    }

    /** The freeform lasso's shape, moved by the gesture's transform, dotted in the accent. */
    private fun drawOutline(canvas: Canvas, outline: List<Pt>, frame: SelectionFrame) {
        val m = frame.mapping
        val g = frame.affine
        outlinePath.rewind()
        for (i in outline.indices) {
            val (x, y) = outline[i]
            val gx = (g.a * x + g.c * y + g.tx).toFloat(); val gy = (g.b * x + g.d * y + g.ty).toFloat()
            val sx = m.tx + gx * m.scale; val sy = m.ty + gy * m.scale
            if (i == 0) outlinePath.moveTo(sx, sy) else outlinePath.lineTo(sx, sy)
        }
        outlinePath.close()
        outlinePaint.color = accent
        canvas.drawPath(outlinePath, outlinePaint)
    }

    private fun drawBox(canvas: Canvas, frame: SelectionFrame, ink: Int) {
        val m = frame.mapping
        // The written outline: strands for the resting box, carried by the gesture's transform.
        val (l, t) = m.toScreen(frame.resting.left, frame.resting.top)
        val w = frame.resting.width * m.scale; val h = frame.resting.height * m.scale
        val strands = shapesFor(w, h)
        toScreen.setValues(floatArrayOf(m.scale, 0f, m.tx, 0f, m.scale, m.ty, 0f, 0f, 1f))
        toScreen.invert(toCanvas)
        val g = frame.affine
        gestureMatrix.setValues(floatArrayOf(g.a.toFloat(), g.c.toFloat(), g.tx.toFloat(), g.b.toFloat(), g.d.toFloat(), g.ty.toFloat(), 0f, 0f, 1f))
        total.set(toScreen); total.preConcat(gestureMatrix); total.preConcat(toCanvas)
        canvas.save()
        canvas.concat(total)
        canvas.translate(l, t)
        inkFill.color = ink
        for (i in strands.outlines.indices) canvas.drawPath(strands.of(i, 1f).asAndroidPath(), inkFill)
        canvas.restore()
    }

    private fun drawHandles(canvas: Canvas, frame: SelectionFrame, ink: Int, paper: Int) {
        val m = frame.mapping

        // Round handles, upright: four corners, four edge midpoints, and the turn handle on a short stem above the top edge.
        val q = frame.quad.map { m.toScreen(it.first, it.second) }
        handleFill.color = paper; handleLine.color = ink
        fun dot(x: Float, y: Float) { canvas.drawCircle(x, y, 5f * density, handleFill); canvas.drawCircle(x, y, 5f * density, handleLine) }
        q.forEach { dot(it.first, it.second) }
        for (i in 0 until 4) { val a = q[i]; val b = q[(i + 1) % 4]; dot((a.first + b.first) / 2, (a.second + b.second) / 2) }
        val topMid = (q[0].first + q[1].first) / 2 to (q[0].second + q[1].second) / 2
        val cx = (q[0].first + q[2].first) / 2; val cy = (q[0].second + q[2].second) / 2
        val dx = topMid.first - cx; val dy = topMid.second - cy
        val d = kotlin.math.hypot(dx, dy).let { if (it < 1e-3f) 1f else it }
        val reach = frame.rotateOffset * m.scale
        val rx = topMid.first + dx / d * reach; val ry = topMid.second + dy / d * reach
        canvas.drawLine(topMid.first, topMid.second, rx, ry, handleLine)
        dot(rx, ry)
    }

    /** The screen rectangle around the box as it is now (a turned box included), or null. */
    fun bounds(frame: SelectionFrame, out: android.graphics.RectF): android.graphics.RectF {
        val m = frame.mapping
        var l = Float.MAX_VALUE; var t = Float.MAX_VALUE; var r = -Float.MAX_VALUE; var b = -Float.MAX_VALUE
        for ((x, y) in frame.quad) {
            val (sx, sy) = m.toScreen(x, y)
            if (sx < l) l = sx; if (sx > r) r = sx; if (sy < t) t = sy; if (sy > b) b = sy
        }
        out.set(l, t, r, b)
        return out
    }

    private fun shapesFor(w: Float, h: Float): PenShapes {
        val key = (Math.round(w).toLong() shl 32) or Math.round(h).toLong()
        shapes?.takeIf { key == shapesKey }?.let { return it }
        return PenShapes(dashedBox(w, h, density)).also { shapes = it; shapesKey = key }
    }

    companion object {
        /** Strands cover a stretch of line this long in one go (the recipe samples at most 90 points a call). */
        private const val STRETCH_DP = 90f

        /**
         * The box's outline as uneven dashes of feathered strands, in pixels: each side is cut into stretches of about 90 dp, each
         * dashed on its own (so the rhythm restarts a little, which suits a written line), seeded from the box's name so it is the same every time.
         */
        fun dashedBox(w: Float, h: Float, density: Float): List<dev.syncr.prototype.ui.PenStrand> {
            val look = Strands.Look(unit = 1.4f * density)
            val seed = Strands.seedOf("selection-box")
            val out = ArrayList<dev.syncr.prototype.ui.PenStrand>()
            var n = 0L
            fun side(x0: Float, y0: Float, x1: Float, y1: Float) {
                val len = kotlin.math.hypot(x1 - x0, y1 - y0)
                val pieces = kotlin.math.ceil(len / (STRETCH_DP * density)).toInt().coerceAtLeast(1)
                for (i in 0 until pieces) {
                    val a = i / pieces.toFloat(); val b = (i + 1) / pieces.toFloat()
                    out += Strands.dashes(floatArrayOf(x0 + (x1 - x0) * a, y0 + (y1 - y0) * a, x0 + (x1 - x0) * b, y0 + (y1 - y0) * b),
                        7f * density, 4f * density, seed + n++, look)
                }
            }
            side(0f, 0f, w, 0f); side(w, 0f, w, h); side(w, h, 0f, h); side(0f, h, 0f, 0f)
            return out
        }
    }
}
