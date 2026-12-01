package dev.syncr.prototype.notes

import kotlin.math.abs
import kotlin.math.hypot

/** The tools on the S Pen's wheel: the pen in the middle, the others round it. */
enum class WheelTool { PEN, HIGHLIGHTER, ERASER, LASSO, TYPE }

/** What the wheel tells whoever draws it. Positions are the canvas view's pixels. */
sealed interface WheelEvent {
    /** The wheel opened, centred on ([cx], [cy]) (kept on screen), with the pen at ([x], [y]). */
    data class Opened(val cx: Float, val cy: Float, val x: Float, val y: Float) : WheelEvent
    /** The hovering pen moved. */
    data class Moved(val x: Float, val y: Float) : WheelEvent
    /** The tool letting go now would choose changed. */
    data class Aim(val tool: WheelTool) : WheelEvent
    /** The wheel closed; [chosen] is the tool picked, or null when it was dismissed. */
    data class Closed(val chosen: WheelTool?) : WheelEvent
}

/**
 * The S Pen tool wheel's geometry and choice rules, in view pixels (the owner's sketch, 2026-12-01). Holding the side button while
 * the pen hovers opens it round the pen; letting go chooses the tool aimed at, at once. Aiming is by direction, as a marking menu: near
 * the middle it is the pen (so a tap of the button is the pen), further out the spoke nearest the pen's direction (so a flick left
 * and let go is the eraser, however far it went). Pure: the view feeds it points.
 */
class ToolWheel(val arm: Float, val slotRadius: Float, val centreRadius: Float, val outerRadius: Float) {
    var open = false
        private set
    var cx = 0f
        private set
    var cy = 0f
        private set

    /** Opens round ([x], [y]), moved in as needed so the whole wheel is inside a view of [width] by [height]. */
    fun open(x: Float, y: Float, width: Float, height: Float) {
        cx = inside(x, width); cy = inside(y, height)
        open = true
    }

    fun close() { open = false }

    private fun inside(v: Float, size: Float) = if (size <= 2 * outerRadius) size / 2 else v.coerceIn(outerRadius, size - outerRadius)

    /** Where [tool]'s circle is centred. */
    fun slotX(tool: WheelTool) = cx + when (tool) { WheelTool.ERASER -> -arm; WheelTool.LASSO -> arm; else -> 0f }
    fun slotY(tool: WheelTool) = cy + when (tool) { WheelTool.HIGHLIGHTER -> -arm; WheelTool.TYPE -> arm; else -> 0f }
    fun radius(tool: WheelTool) = if (tool == WheelTool.PEN) centreRadius else slotRadius
    private fun distance(tool: WheelTool, x: Float, y: Float) = hypot(x - slotX(tool), y - slotY(tool))

    /**
     * The tool letting go at ([x], [y]) chooses: the pen within the middle circle (a little enlarged), else the spoke nearest the
     * pen's direction from the middle.
     */
    fun aim(x: Float, y: Float): WheelTool {
        val dx = x - cx; val dy = y - cy
        if (hypot(dx, dy) <= centreRadius * MIDDLE) return WheelTool.PEN
        return if (abs(dx) > abs(dy)) { if (dx < 0) WheelTool.ERASER else WheelTool.LASSO }
        else { if (dy < 0) WheelTool.HIGHLIGHTER else WheelTool.TYPE }
    }

    /** How near the pen is to [tool], 0 (as far as the middle is from a slot) to 1 (on its edge): drives its size. */
    fun proximity(tool: WheelTool, x: Float, y: Float): Float =
        ((arm - distance(tool, x, y)) / (arm - radius(tool))).coerceIn(0f, 1f)

    /** A touch-down at ([x], [y]) while the wheel is open: the tool aimed at inside the wheel; null outside it (dismiss). */
    fun pick(x: Float, y: Float): WheelTool? = if (hypot(x - cx, y - cy) > outerRadius) null else aim(x, y)

    private companion object {
        /** The middle takes the pen a little outside its drawn circle, so hover jitter on a tap stays the pen. */
        const val MIDDLE = 1.25f
    }
}
