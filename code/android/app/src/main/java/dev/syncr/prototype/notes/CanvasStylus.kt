package dev.syncr.prototype.notes

import android.content.Context
import android.view.MotionEvent
import android.view.PointerIcon
import android.view.View
import dev.syncr.prototype.ui.theme.DustyRose
import dev.syncr.prototype.ui.theme.PaperPalette
import androidx.compose.ui.graphics.toArgb

/**
 * The S Pen's button and hover over [NoteCanvasView]: the tool fan, the temporary eraser and the hover pointer. The view says
 * which events these are; this keeps the state between them and tells the screen through [CanvasCallbacks].
 */
internal class CanvasStylus(
    private val context: Context,
    private val props: () -> CanvasProps,
    private val callbacks: () -> CanvasCallbacks,
) {
    private val density = context.resources.displayMetrics.density
    private val fan = Fan(density)
    /** The open fan, null while closed. */
    private var layout: Fan.Layout? = null
    /** The side button as last seen, so each press acts once; the pen is hovering (not touching); a touch that met the open fan is swallowed to its end. */
    private var buttonDown = false
    private var hovering = false
    private var fanTouching = false
    private var aim = -1
    private var x = 0f
    private var y = 0f
    private var temporaryEraser = false
    private val hoverIcon = StylusHoverIcon(density)

    /** First look at every touch: true when it belongs to the fan (open, or one that met it open), which draws nothing. */
    fun takesTouch(event: MotionEvent): Boolean {
        if (layout != null || fanTouching) { fanTouch(event); return true }
        if (event.actionMasked == MotionEvent.ACTION_DOWN) hovering = false
        updateTemporaryEraser(event)
        return false
    }

    /** A pen hovering over [view]. */
    fun hover(event: MotionEvent, view: View) {
        hovering = event.actionMasked != MotionEvent.ACTION_HOVER_EXIT
        // The open fan takes the hover: the pen aims at the tools, not the paper. Aimed first, so a release in this event picks where
        // the pen is. The pen leaving the screen's reach with the button held closes it with nothing changed.
        if (layout != null) {
            if (!hovering) { closeFan(null); buttonDown = false; return }
            fanHover(event.x, event.y)
        }
        button(event, view)
        if (layout != null) return
        if (event.actionMasked == MotionEvent.ACTION_HOVER_EXIT) setTemporaryEraser(false)
        else updateTemporaryEraser(event)
    }

    /** The side button pressed or released away from a touch. */
    fun buttonEvent(event: MotionEvent, view: View) {
        if (isPenTool(event.getToolType(0))) button(event, view)
        updateTemporaryEraser(event)
    }

    /**
     * The side button held while the pen hovers opens the fan round it, at once; letting go chooses the tool aimed at (a tap, or
     * letting go in the middle, is the default pen; sliding towards a tool and letting go is that tool).
     */
    private fun button(event: MotionEvent, view: View) {
        val down = (event.buttonState and MotionEvent.BUTTON_STYLUS_PRIMARY) != 0
        if (down == buttonDown) return
        buttonDown = down
        if (!down) { layout?.let { closeFan(fanTool(it.aim(x, y))) }; return }
        if (layout != null || !props().sideButtonFan || props().reading || !hovering) return
        x = event.getX(0); y = event.getY(0)
        val opened = fan.openIn(view, x, y, FAN_TOOLS.size)
        layout = opened
        aim = -1
        callbacks().onFan(FanEvent.Opened(opened))
    }

    /** The hovering pen over the open fan: what letting go would choose follows it. */
    private fun fanHover(hx: Float, hy: Float) {
        x = hx; y = hy
        val next = layout?.aim(hx, hy) ?: return
        if (next != aim) { aim = next; callbacks().onFan(FanEvent.Aim(aim)) }
    }

    fun closeFan(chosen: FanTool?) {
        if (layout == null) return
        layout = null
        callbacks().onFan(FanEvent.Closed(chosen))
    }

    /** A touch while the fan is open picks with the pen (the disc it aims at, the default pen in the middle) when it is on the fan, or dismisses with a finger or away from it. */
    private fun fanTouch(event: MotionEvent) {
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                fanTouching = true; hovering = false
                closeFan(layout?.takeIf { isPenTool(event.getToolType(0)) && it.reaches(event.x, event.y) }?.let { fanTool(it.aim(event.x, event.y)) })
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> fanTouching = false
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
        // No pen cursor while the fan is open: only the tools show.
        if (layout != null) return PointerIcon.getSystemIcon(context, PointerIcon.TYPE_NULL)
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
