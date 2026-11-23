package dev.syncr.prototype.notes

import kotlin.math.abs
import kotlin.math.hypot

/**
 * The canvas-to-screen mapping and every navigation that changes it, applying the [Viewport] rules.
 * Pure (no Android types): the view feeds it sizes and gestures and draws with [mapping].
 */
internal class CanvasViewport {
    /** Canvas units to view pixels; null until the view has a size or a retained viewport. */
    var mapping: SheetMapping? = null
        private set

    var geometry: NoteGeometry = PagedGeometry()
        private set

    var width = 0
        private set

    var height = 0
        private set

    val fitScale: Float get() = geometry.fitScale(width, height)

    /** A newly opened note starts from its retained viewport, if any, at the left edge. */
    fun reset(retained: SheetMapping?) {
        mapping = retained?.copy(tx = 0f)
    }

    /** New paper: re-clamp, or place the default view once the size is known. */
    fun setGeometry(next: NoteGeometry) {
        geometry = next
        if (width > 0 && height > 0) mapping = mapping?.let(::clamp) ?: Viewport.defaultView(geometry, width, height)
    }

    /** Rotation and width changes keep the zoom but return to the left edge; a change of height alone (the keyboard) keeps the place. */
    fun resize(newWidth: Int, newHeight: Int, oldWidth: Int) {
        val oldW = width
        val oldH = height
        width = newWidth
        height = newHeight
        val m = mapping
        if (geometry === CanvasGeometry && m != null && oldW > 0 && oldH > 0) {
            // No left edge to return to: a rotation or the keyboard keeps whatever was at the centre.
            val cx = (oldW / 2f - m.tx) / m.scale
            val cy = (oldH / 2f - m.ty) / m.scale
            mapping = m.copy(tx = newWidth / 2f - cx * m.scale, ty = newHeight / 2f - cy * m.scale)
            return
        }
        mapping = Viewport.resized(geometry, m?.takeIf { oldWidth > 0 }, newWidth, newHeight, keepLeft = newWidth == oldWidth)
    }

    /** Back to the phone column at the fit scale, keeping the top canvas row. */
    fun fitColumn() {
        mapping = Viewport.fitColumn(geometry, mapping, width, height)
    }

    /** Jumps to [m] (a page, a fit), kept on the paper. */
    fun setMapping(m: SheetMapping) { mapping = clamp(m) }

    /** Zooms to [scale] about a screen point, without the pinch scale limits. */
    fun zoomTo(scale: Float, focusX: Float, focusY: Float) {
        val m = mapping ?: return
        mapping = clamp(m.navigate(0f, 0f, scale / m.scale, focusX, focusY, if (geometry === CanvasGeometry) CanvasGeometry.scaleRange(1f) else 0.001f..100f))
    }

    /** Zooms to [scale] with the sheet's left edge [tx] pixels in, keeping the sheet point at height [anchorSheetY] where it is on screen (the text column fills the width). */
    fun fitText(scale: Float, tx: Float, anchorSheetY: Float, anchorScreenY: Float) {
        mapping = clamp(SheetMapping(scale, tx, anchorScreenY - anchorSheetY * scale))
    }

    /**
     * How far (px) the finger has dragged past the end of the paper without the paper following: [pullX] is positive toward
     * the end (the next page), negative toward the start; [pullY] is positive past the bottom. Only a pan with no zoom adds to
     * them, and dragging back takes them off first. They feed the pull-to-add and the page flip, and are drawn as a stretch.
     */
    var pullX = 0f
        private set
    var pullY = 0f
        private set

    fun setPull(x: Float, y: Float) { pullX = x; pullY = y }

    /** Pan by ([dx], [dy]) and zoom by [factor] about a screen point, within the geometry's scale range. */
    fun navigate(dx: Float, dy: Float, factor: Float, focusX: Float, focusY: Float, track: Boolean = false) {
        val m = mapping ?: return
        var mx = dx; var my = dy
        if (factor == 1f && track) {
            // Dragging back from a pull first takes the pull off.
            if (pullX > 0f && mx > 0f) { val a = minOf(pullX, mx); pullX -= a; mx -= a }
            if (pullX < 0f && mx < 0f) { val a = minOf(-pullX, -mx); pullX += a; mx += a }
            if (pullY > 0f && my > 0f) { val a = minOf(pullY, my); pullY -= a; my -= a }
        }
        val next = (m.scale * factor).coerceIn(geometry.scaleRange(fitScale))
        val moved = m.navigate(mx, my, next / m.scale, focusX, focusY)
        val clamped = clamp(moved)
        if (factor == 1f && track) {
            // What the paper refused to move is the finger's pull past its end.
            pullX -= moved.tx - clamped.tx
            if (moved.ty < clamped.ty) pullY += clamped.ty - moved.ty
        }
        mapping = clamped
    }

    /**
     * Where a pinch that ends here settles: fit-width (and, on a legacy column, 100%) when close. Pages settle at fit-width
     * within 5%; a canvas, which has no fit, at 100% within 3%. Null when it stays put.
     */
    fun snapTarget(): Float? {
        val m = mapping ?: return null
        if (geometry === CanvasGeometry) {
            val whole = Xn.scaleOf(1f)
            val off = abs(Xn.zoomOf(m.scale) - 1f)
            return whole.takeIf { off > 1e-4f && off <= CANVAS_SNAP }
        }
        val paged = (geometry as? PagedGeometry)?.spots?.isNotEmpty() == true
        val target = if (paged) PageNav.snapToFit(m.scale, fitScale) else Viewport.snapScale(m.scale, fitScale)
        return target.takeIf { it != m.scale }
    }

    /** Pinch end, at once: see [snapTarget]. */
    fun snapAfterPinch(focusX: Float, focusY: Float) {
        snapTarget()?.let { zoomTo(it, focusX, focusY) }
    }

    /** Double-tap at fit zooms in to at least 100%. Returns false when not at fit, so the caller fits instead. */
    fun zoomInFromFit(x: Float, y: Float): Boolean {
        val m = mapping ?: return false
        val fit = fitScale
        if (!Viewport.isFit(m.scale, fit)) return false
        zoomTo(maxOf(1f, fit * 2f), x, y)
        return true
    }

    /** One fling animation step. */
    fun scrollTo(tx: Float, ty: Float) {
        mapping?.let { mapping = clamp(it.copy(tx = tx, ty = ty)) }
    }

    /** Where a fling starts and how far it may travel (a bounded paper's max offsets are both 0). */
    fun flingBounds(): FlingBounds? {
        val m = mapping ?: return null
        return geometry.flingBounds(m, width, height)
    }

    /** Whether a screen point lies on the canvas. */
    fun contains(x: Float, y: Float): Boolean {
        val m = mapping ?: return false
        val (cx, cy) = m.toSheet(x, y)
        return geometry.contains(cx, cy)
    }

    private fun clamp(m: SheetMapping) = geometry.clamp(m, width, height)

    private companion object { const val CANVAS_SNAP = 0.03f }
}

data class FlingBounds(val startX: Int, val startY: Int, val minX: Int, val minY: Int, val maxX: Int = 0, val maxY: Int = 0)

/**
 * Finger pan and pinch. One finger pans. Two fingers pan by the movement of the point between them, and zoom only once
 * they have clearly pinched: their spread has to change by [zoomSlop], and by more the further the pair has travelled, so
 * two fingers that drift apart while scrolling never zoom. From then on the zoom follows the spread, lightly smoothed,
 * about that point, until a finger lifts. Forgetting the focus whenever a pointer goes down or up makes the next move
 * re-anchor instead of jumping.
 */
internal class PanZoomTracker(private val zoomSlop: Float = 0f, private val minSpan: Float = 1f) {
    /** The previous centroid, or null when the next move only re-anchors. */
    var focus: Pt? = null
        private set

    /** The spread the next zoom step is measured from (smoothed while zooming). */
    private var span = 0f

    /** The spread when the two fingers settled, and how far the pair has travelled since. */
    private var restSpan = 0f
    private var travel = 0f

    /** A second finger touched during this sequence. */
    var pinched = false
        private set

    /** The spread is driving the zoom right now. */
    var zooming = false
        private set

    /** The zoom changed during this sequence: lifting settles it. */
    var zoomed = false
        private set

    /** First finger down. */
    fun start() {
        focus = null
        pinched = false
        zooming = false
        zoomed = false
    }

    fun secondPointerDown() {
        pinched = true
    }

    /** Any pointer down or up, a pen contact or a cancel. The fingers that remain have to pinch afresh to zoom. */
    fun reanchor() {
        focus = null
        zooming = false
    }

    /**
     * [xs] and [ys] are the current pointer positions. A single finger still within tap slop
     * ([withinTapSlop]) only moves the anchor, so a tap never pans.
     */
    fun move(xs: FloatArray, ys: FloatArray, withinTapSlop: Boolean, viewport: CanvasViewport) {
        val x = xs.average().toFloat()
        val y = ys.average().toFloat()
        val two = xs.size >= 2
        val spread = if (two) hypot(xs[0] - xs[1], ys[0] - ys[1]) else 0f
        val previous = focus
        if (previous == null || !two) { span = spread; restSpan = spread; travel = 0f }
        if (!(xs.size == 1 && withinTapSlop) && previous != null) {
            val dx = x - previous.first
            val dy = y - previous.second
            var factor = 1f
            if (two && spread > 0f && span > 0f) {
                if (!zooming) {
                    travel += hypot(dx, dy)
                    val need = (zoomSlop + PAN_BIAS * travel).coerceAtMost(zoomSlop * MAX_SLOPS)
                    // The zoom starts from the spread at this moment, so engaging never jumps.
                    if (abs(spread - restSpan) > need) { zooming = true; zoomed = true; span = spread }
                } else {
                    // Fingers held close together make a noisy ratio: below [minSpan] the spread counts as that.
                    val next = span + (spread - span) * SMOOTH
                    factor = maxOf(next, minSpan) / maxOf(span, minSpan)
                    span = next
                }
            }
            viewport.navigate(dx, dy, factor, previous.first, previous.second, track = true)
        }
        focus = x to y
        if (!zooming) span = spread
    }

    private companion object {
        /** How much of the pair's travel is added to the spread change a zoom needs, up to [MAX_SLOPS] slops. */
        const val PAN_BIAS = 0.25f
        const val MAX_SLOPS = 3f
        /** The share of each new spread reading the zoom takes: enough to follow the fingers, not their tremor. */
        const val SMOOTH = 0.6f
    }
}
