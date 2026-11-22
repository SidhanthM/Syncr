package dev.syncr.prototype.notes

import android.view.KeyEvent
import android.view.MotionEvent

/**
 * Feeds the S Pen button to a [DoublePressDetector] from the activity's event dispatch, so it works whatever has focus
 * (the open text field included). The editors set [onDouble] while they are on screen and allowed to act on it.
 */
object PenButtons {
    private val detector = DoublePressDetector()
    private var tip = false

    /** Called on the main thread when the pen's button is double-pressed; null when nothing is listening. */
    @Volatile var onDouble: (() -> Unit)? = null

    /** Every touch and hover event the activity is about to dispatch. Cheap for anything that is not a stylus. */
    fun motion(event: MotionEvent) {
        val tool = event.getToolType(0)
        if (tool != MotionEvent.TOOL_TYPE_STYLUS && tool != MotionEvent.TOOL_TYPE_ERASER) return
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_MOVE -> tip = true
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> tip = false
            MotionEvent.ACTION_HOVER_ENTER, MotionEvent.ACTION_HOVER_MOVE, MotionEvent.ACTION_HOVER_EXIT -> tip = false
        }
        feed(event.eventTime, (event.buttonState and MotionEvent.BUTTON_STYLUS_PRIMARY) != 0)
    }

    /** Stylus key codes, where the platform delivers the button that way. */
    fun key(event: KeyEvent) {
        if (event.keyCode != KEYCODE_STYLUS_BUTTON_PRIMARY || event.repeatCount > 0) return
        feed(event.eventTime, event.action == KeyEvent.ACTION_DOWN)
    }

    private fun feed(time: Long, button: Boolean) {
        if (detector.update(time, button, tip)) onDouble?.invoke()
    }

    private const val KEYCODE_STYLUS_BUTTON_PRIMARY = 308
}
