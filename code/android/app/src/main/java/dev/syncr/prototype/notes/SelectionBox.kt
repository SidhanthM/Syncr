package dev.syncr.prototype.notes

import dev.syncr.core.Affine
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min
import kotlin.math.round
import kotlin.math.sin

/** The handles of the selection box (flow-v1 S.2): four corners, four edge midpoints, a rotate handle, and the inside. */
enum class BoxHandle { TOP_LEFT, TOP_RIGHT, BOTTOM_RIGHT, BOTTOM_LEFT, TOP, RIGHT, BOTTOM, LEFT, ROTATE, MOVE }

/** One gesture on the box: the canvas-space transform it makes so far, and whether a rotation sits on a snap angle. */
data class BoxGesture(val affine: Affine, val snapped: Boolean = false)

/**
 * The selection box's geometry, in canvas units and pure. The box is the bounding rectangle of what was taken, padded; it
 * is axis-aligned between gestures, and turns only while a gesture is in progress. Every gesture comes out as one
 * [Affine], which is what is committed.
 */
object SelectionBox {
    const val MIN_SCALE = 0.1f
    const val MAX_SCALE = 20f
    /** Rotation snaps to multiples of this, within [SNAP_WITHIN]. */
    const val SNAP_STEP_DEG = 45.0
    const val SNAP_WITHIN_DEG = 4.0

    /** The box around [content]: padded by [pad] (8 dp at the page's zoom, in canvas units). */
    fun around(content: Bounds, pad: Float): Bounds = content.inflate(pad)

    /** Where [handle] sits on [rect]; the rotate handle is [rotateOffset] above the top edge, centred. */
    fun point(rect: Bounds, handle: BoxHandle, rotateOffset: Float): Pt {
        val cx = (rect.left + rect.right) / 2; val cy = (rect.top + rect.bottom) / 2
        return when (handle) {
            BoxHandle.TOP_LEFT -> rect.left to rect.top
            BoxHandle.TOP_RIGHT -> rect.right to rect.top
            BoxHandle.BOTTOM_RIGHT -> rect.right to rect.bottom
            BoxHandle.BOTTOM_LEFT -> rect.left to rect.bottom
            BoxHandle.TOP -> cx to rect.top
            BoxHandle.RIGHT -> rect.right to cy
            BoxHandle.BOTTOM -> cx to rect.bottom
            BoxHandle.LEFT -> rect.left to cy
            BoxHandle.ROTATE -> cx to rect.top - rotateOffset
            BoxHandle.MOVE -> cx to cy
        }
    }

    /**
     * What a touch at ([x], [y]) takes hold of: the rotate handle, the nearest handle within [reach] (half the touch target),
     * or the inside of the box (a move); null outside. Corners win ties against edge midpoints.
     */
    fun hit(rect: Bounds, x: Float, y: Float, reach: Float, rotateOffset: Float): BoxHandle? {
        val rotate = point(rect, BoxHandle.ROTATE, rotateOffset)
        if (abs(x - rotate.first) <= reach && abs(y - rotate.second) <= reach) return BoxHandle.ROTATE
        var best: BoxHandle? = null; var bestDistance = Float.MAX_VALUE
        for (handle in HANDLES) {
            val p = point(rect, handle, rotateOffset)
            if (abs(x - p.first) > reach || abs(y - p.second) > reach) continue
            val d = hypot(x - p.first, y - p.second)
            if (d < bestDistance - 1e-3f) { best = handle; bestDistance = d }
        }
        if (best != null) return best
        return if (rect.contains(x, y)) BoxHandle.MOVE else null
    }

    /**
     * The transform a drag from [start] to [now] makes with [handle] held: a move; a uniform scale about the opposite corner;
     * a stretch along one axis about the opposite edge; or a turn about the centre that snaps to multiples of 45 degrees.
     */
    fun gesture(rect: Bounds, handle: BoxHandle, start: Pt, now: Pt): BoxGesture {
        val dx = now.first - start.first; val dy = now.second - start.second
        return when (handle) {
            BoxHandle.MOVE -> BoxGesture(translation(dx.toDouble(), dy.toDouble()))
            BoxHandle.TOP_LEFT, BoxHandle.TOP_RIGHT, BoxHandle.BOTTOM_RIGHT, BoxHandle.BOTTOM_LEFT -> {
                val corners = rect.corners()
                val index = handle.ordinal
                val from = corners[index]; val anchor = corners[(index + 2) % 4]
                val scale = handleScale(anchor, from, (from.first + dx) to (from.second + dy), MIN_SCALE, MAX_SCALE).toDouble()
                BoxGesture(scaleAbout(scale, anchor.first.toDouble(), anchor.second.toDouble()))
            }
            BoxHandle.LEFT, BoxHandle.RIGHT -> {
                val anchor = if (handle == BoxHandle.LEFT) rect.right else rect.left
                val from = if (handle == BoxHandle.LEFT) rect.left else rect.right
                val s = axisScale(anchor, from, from + dx).toDouble()
                BoxGesture(Affine(s, 0.0, 0.0, 1.0, anchor - s * anchor, 0.0))
            }
            BoxHandle.TOP, BoxHandle.BOTTOM -> {
                val anchor = if (handle == BoxHandle.TOP) rect.bottom else rect.top
                val from = if (handle == BoxHandle.TOP) rect.top else rect.bottom
                val s = axisScale(anchor, from, from + dy).toDouble()
                BoxGesture(Affine(1.0, 0.0, 0.0, s, 0.0, anchor - s * anchor))
            }
            BoxHandle.ROTATE -> {
                val cx = (rect.left + rect.right) / 2.0; val cy = (rect.top + rect.bottom) / 2.0
                val turn = atan2(now.second - cy, now.first - cx) - atan2(start.second - cy, start.first - cx)
                val (angle, snapped) = snapAngle(wrap(turn))
                BoxGesture(rotateAbout(angle, cx, cy), snapped)
            }
        }
    }

    /** [angle] in radians, pulled onto the nearest multiple of 45 degrees when within 4 degrees of it. */
    fun snapAngle(angle: Double): Pair<Double, Boolean> {
        val degrees = Math.toDegrees(angle)
        val nearest = round(degrees / SNAP_STEP_DEG) * SNAP_STEP_DEG
        return if (abs(degrees - nearest) <= SNAP_WITHIN_DEG) Math.toRadians(nearest) to true else angle to false
    }

    fun rotateAbout(angle: Double, x: Double, y: Double): Affine {
        val c = cos(angle); val s = sin(angle)
        return Affine(c, s, -s, c, x - (c * x - s * y), y - (s * x + c * y))
    }

    /** The box's four corners after [affine]: a turned rectangle while a rotation is in progress. */
    fun quad(rect: Bounds, affine: Affine): List<Pt> = transformPolygon(rect.corners(), affine)

    private fun axisScale(anchor: Float, from: Float, now: Float): Float {
        val length = from - anchor
        if (abs(length) < 1e-6f) return 1f
        return ((now - anchor) / length).coerceIn(MIN_SCALE, MAX_SCALE)
    }

    private fun wrap(a: Double): Double {
        var r = a
        while (r > PI) r -= 2 * PI
        while (r < -PI) r += 2 * PI
        return r
    }

    private val HANDLES = listOf(BoxHandle.TOP_LEFT, BoxHandle.TOP_RIGHT, BoxHandle.BOTTOM_RIGHT, BoxHandle.BOTTOM_LEFT,
        BoxHandle.TOP, BoxHandle.RIGHT, BoxHandle.BOTTOM, BoxHandle.LEFT)
}

/** Where the pill of actions goes (flow-v1 S.3). Pure. */
object PillPlacement {
    /**
     * A pill [width] by [height] centred [gapAbove] (8 dp, plus the room the turn handle needs) above [box], [gap] (8 dp) below it, kept inside [screen] by [margin]; below the box when
     * there is no room above, and inside the box's top edge when there is room in neither place. [preferBelow] tries below
     * first. Returns its top-left.
     */
    fun place(box: Bounds, width: Float, height: Float, screen: Bounds, gap: Float, margin: Float, gapAbove: Float = gap,
        preferBelow: Boolean = false): Pt {
        val x = ((box.left + box.right) / 2 - width / 2)
            .coerceIn(screen.left + margin, max(screen.left + margin, screen.right - margin - width))
        val above = box.top - gapAbove - height
        val below = box.bottom + gap
        val fitsBelow = below + height <= screen.bottom - margin
        val y = when {
            preferBelow && fitsBelow -> below
            above >= screen.top + margin -> above
            fitsBelow -> below
            else -> max(box.top + gap, screen.top + margin).coerceAtMost(max(screen.top + margin, screen.bottom - margin - height))
        }
        return x to y
    }

    /** The Paste pill: centred on the tapped point, kept on screen. */
    fun pasteAt(point: Pt, width: Float, height: Float, screen: Bounds, margin: Float): Pt = Pair(
        (point.first - width / 2).coerceIn(screen.left + margin, max(screen.left + margin, screen.right - margin - width)),
        (point.second - height / 2).coerceIn(screen.top + margin, max(screen.top + margin, screen.bottom - margin - height)),
    )
}
