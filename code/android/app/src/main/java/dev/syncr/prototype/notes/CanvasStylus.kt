package dev.syncr.prototype.notes

import android.content.Context
import android.view.MotionEvent
import android.view.PointerIcon
import dev.syncr.prototype.ui.theme.DustyRose
import dev.syncr.prototype.ui.theme.PaperPalette
import androidx.compose.ui.graphics.toArgb

/**
 * The S Pen's button and hover over [NoteCanvasView]: the tool wheel, the temporary eraser and the hover pointer. The view says
 * which events these are; this keeps the state between them and tells the screen through [CanvasCallbacks].
 */
internal class CanvasStylus(
    private val context: Context,
    private val props: () -> CanvasProps,
    private val callbacks: () -> CanvasCallbacks,
) {
    private val density = context.resources.displayMetrics.density
    /** The wheel's geometry, for the overlay that draws it. */
    val wheel by lazy { ToolWheel(arm = 88 * density, slotRadius = 26 * density, centreRadius = 28 * density, outerRadius = 128 * density) }
    /** The side button as last seen, so each press acts once; the pen is hovering (not touching); a touch that met the open wheel is swallowed to its end. */
    private var buttonDown = false
    private var hovering = false
    private var wheelTouching = false
    private var aim = WheelTool.PEN
    private var x = 0f
    private var y = 0f
    private var temporaryEraser = false
    private val hoverIcon = StylusHoverIcon(density)

    /** First look at every touch: true when it belongs to the wheel (open, or one that met it open), which draws nothing. */
    fun takesTouch(event: MotionEvent): Boolean {
        if (wheel.open || wheelTouching) { wheelTouch(event); return true }
        if (event.actionMasked == MotionEvent.ACTION_DOWN) hovering = false
        updateTemporaryEraser(event)
        return false
    }

    /** A pen hovering over the view, of [width] by [height]. */
    fun hover(event: MotionEvent, width: Int, height: Int) {
        hovering = event.actionMasked != MotionEvent.ACTION_HOVER_EXIT
        // The open wheel takes the hover: the pen aims at the tools, not the paper. Moved first, so a release in this event picks where
        // the pen is. The pen leaving the screen's reach with the button held closes it with nothing changed.
        if (wheel.open) {
            if (!hovering) { closeWheel(null); buttonDown = false; return }
            wheelHover(event.x, event.y)
        }
        button(event, width, height)
        if (wheel.open) return
        if (event.actionMasked == MotionEvent.ACTION_HOVER_EXIT) setTemporaryEraser(false)
        else updateTemporaryEraser(event)
    }

    /** The side button pressed or released away from a touch. */
    fun buttonEvent(event: MotionEvent, width: Int, height: Int) {
        if (isPenTool(event.getToolType(0))) button(event, width, height)
        updateTemporaryEraser(event)
    }

    /**
     * The side button held while the pen hovers opens the wheel round it; letting go chooses the tool aimed at, at once (a tap is the
     * pen, a flick towards a tool and let go is that tool).
     */
    private fun button(event: MotionEvent, width: Int, height: Int) {
        val down = (event.buttonState and MotionEvent.BUTTON_STYLUS_PRIMARY) != 0
        if (down == buttonDown) return
        buttonDown = down
        if (!down) { if (wheel.open) closeWheel(wheel.aim(x, y)); return }
        if (wheel.open || !props().sideButtonWheel || props().reading || !hovering) return
        x = event.getX(0); y = event.getY(0)
        wheel.open(x, y, width.toFloat(), height.toFloat())
        aim = wheel.aim(x, y)
        callbacks().onWheel(WheelEvent.Opened(wheel.cx, wheel.cy, x, y))
        callbacks().onWheel(WheelEvent.Aim(aim))
    }

    /** The hovering pen over the open wheel: what letting go would choose follows it. */
    private fun wheelHover(hx: Float, hy: Float) {
        x = hx; y = hy
        callbacks().onWheel(WheelEvent.Moved(hx, hy))
        val next = wheel.aim(hx, hy)
        if (next != aim) { aim = next; callbacks().onWheel(WheelEvent.Aim(aim)) }
    }

    fun closeWheel(chosen: WheelTool?) {
        if (!wheel.open) return
        wheel.close()
        callbacks().onWheel(WheelEvent.Closed(chosen))
    }

    /** A touch while the wheel is open picks with the pen (the tool under it, or the nearest), or dismisses with a finger. */
    private fun wheelTouch(event: MotionEvent) {
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                wheelTouching = true; hovering = false
                closeWheel(if (isPenTool(event.getToolType(0))) wheel.pick(event.x, event.y) else null)
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> wheelTouching = false
        }
    }

    fun setTemporaryEraser(active: Boolean) {
        if (temporaryEraser == active) return
        temporaryEraser = active
        callbacks().onTemporaryEraser(active)
    }

    private fun updateTemporaryEraser(event: MotionEvent) {
        if (props().reading) return
        val pen = (0 until event.pointerCount).any { isPenTool(event.getToolType(it)) }
        if (pen) setTemporaryEraser(props().sideButtonErases && (event.buttonState and MotionEvent.BUTTON_STYLUS_PRIMARY) != 0)
    }

    /** The hover pointer for a pen over the paper drawn at [scale]; null leaves the platform's own. */
    fun pointerIcon(scale: Float?, dark: Boolean): PointerIcon? {
        // No pen cursor while the wheel is open: only the tools show.
        if (wheel.open) return PointerIcon.getSystemIcon(context, PointerIcon.TYPE_NULL)
        if (scale == null) return null
        val p = props()
        val units = when {
            p.eraser || temporaryEraser -> ERASER_HOVER_UNITS
            p.lasso -> 0f
            else -> brushWidth(p.brush)
        }
        val selecting = p.lasso && !p.eraser && !temporaryEraser
        val colour = if (selecting) DustyRose.toArgb() else PaperPalette.quiet(dark)
        return hoverIcon.icon(units * scale, colour, dashed = selecting)
    }

    private companion object {
        /** Hover ring for the whole-stroke eraser, in canvas units. */
        const val ERASER_HOVER_UNITS = 24f
    }
}
