package dev.syncr.prototype.link

import dev.syncr.prototype.tablet.PadRect

/**
 * Tablet Stream (wifi-link-v0 §3.5): the pad maps onto the Mac's view with one scale: view-relative units 0..4800 across and
 * 0..3000 down, letterboxed on the pad.
 */
object StreamMapping {
    val WIDTH = Messages.limits.referenceWidth
    val HEIGHT = Messages.limits.referenceHeight
}

/**
 * Local mode (rework-v1 §V.1): the pad's active area is the pen frame, a rectangle on the Mac's canvas with the pad's
 * shape. The phone maps pad pixels to canvas units itself, with one scale. Pure maths, unit tested.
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
     * Two fingers on the pad, as on a touch screen: the page follows them, and spreading them magnifies it. So a drag
     * moves the frame the other way across the page, and [spanRatio] above 1 (fingers apart) makes the frame smaller.
     * [start] is the frame when the fingers landed with their centre at ([x0], [y0]); the canvas point under that centre
     * stays under the centre now at ([x], [y]). [view] is the Mac's visible canvas, the largest the frame may be.
     * [unbounded] is a canvas: it has no edges, so nothing holds the frame to 0..4800 across or 0 down (the Mac still
     * limits it to its view and the Mac's answer is the frame that counts).
     */
    fun gesture(area: PadRect, start: CanvasRect, x0: Double, y0: Double, x: Double, y: Double, spanRatio: Double, view: CanvasRect?, unbounded: Boolean = false,
        paper: CanvasRect? = null): CanvasRect {
        val aspect = start.w / start.h
        // The paper across (the pages' bounds, else the old 0..4800) and from its top down; a canvas has no edge.
        val lo = paper?.x ?: 0.0
        val hi = paper?.let { it.x + it.w } ?: CANVAS_WIDTH
        val wide = if (unbounded) Double.MAX_VALUE else hi - lo
        val across = view?.let { if (unbounded) it.w else (minOf(it.x + it.w, hi) - maxOf(it.x, lo)).coerceAtLeast(1.0) }
        val most = minOf(wide, view?.let { minOf(across!!, it.h * aspect) } ?: wide)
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
