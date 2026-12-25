package dev.syncr.prototype.link

import dev.syncr.prototype.tablet.PadRect

/**
 * Local mode: the pad's active area is the pen frame, a rectangle on the Mac's canvas with the pad's shape. The phone maps pad
 * pixels to canvas units with one scale.
 */
object FrameMapping {
    const val MIN_WIDTH = 400.0
    val CANVAS_WIDTH = Messages.limits.referenceWidth

    /** Pad pixel to canvas units. A point outside [area] clamps to the frame's edge. */
    fun toCanvas(area: PadRect, frame: CanvasRect, x: Double, y: Double): Pair<Float, Float> = Pair(
        (frame.x + ((x - area.left) / area.width).coerceIn(0.0, 1.0) * frame.w).toFloat(),
        (frame.y + ((y - area.top) / area.height).coerceIn(0.0, 1.0) * frame.h).toFloat(),
    )

    /**
     * Handles two-finger pan and pinch: the page follows the fingers, so the frame moves the opposite way, and [spanRatio]
     * above 1 shrinks it. [start] is the frame when the fingers landed at ([x0], [y0]), and ([x], [y]) is their centre now.
     * Only the paper limits the result (an [unbounded] canvas has no edges), and the Mac's answer is the one that counts.
     */
    fun gesture(area: PadRect, start: CanvasRect, x0: Double, y0: Double, x: Double, y: Double, spanRatio: Double, unbounded: Boolean = false,
        paper: CanvasRect? = null): CanvasRect {
        val aspect = start.w / start.h
        // The paper across (the pages' bounds, else the old 0..4800) and from its top down; a canvas has no edge.
        val lo = paper?.x ?: 0.0
        val hi = paper?.let { it.x + it.w } ?: CANVAS_WIDTH
        val wide = if (unbounded) Double.MAX_VALUE else hi - lo
        val most = wide
        val ratio = if (spanRatio.isFinite() && spanRatio > 0) spanRatio else 1.0
        val w = (start.w / ratio).coerceIn(minOf(MIN_WIDTH, most), most)
        val h = w / aspect
        val px = start.x + (x0 - area.left) / area.width * start.w
        val py = start.y + (y0 - area.top) / area.height * start.h
        val left = (px - (x - area.left) / area.width * w).let { if (unbounded) it else it.coerceIn(lo, maxOf(lo, hi - w)) }
        val top = (py - (y - area.top) / area.height * h).let { if (unbounded) it else maxOf(paper?.y ?: 0.0, it) }
        return CanvasRect(left, top, w, h)
    }
}
