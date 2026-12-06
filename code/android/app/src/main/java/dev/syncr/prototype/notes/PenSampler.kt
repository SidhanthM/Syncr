package dev.syncr.prototype.notes

import android.annotation.SuppressLint
import android.view.MotionEvent
import dev.syncr.prototype.link.android.penTimeNanos

/** What [PenSampler] reads of one touch event. [history] is a historical sample's index, or [PenSampler.CURRENT]. */
internal interface PenInput {
    val historySize: Int
    fun x(index: Int, history: Int): Float
    fun y(index: Int, history: Int): Float
    fun pressure(index: Int, history: Int): Float
    fun axis(axis: Int, index: Int, history: Int): Float
    fun timeNanos(history: Int): Long
    /** Whether the event's device reports [axis] at all. */
    fun hasAxis(axis: Int): Boolean
}

/** A [PenInput] over the event being handled: one per view, pointed at each event in turn, so reading allocates nothing. */
internal class MotionPenInput : PenInput {
    lateinit var event: MotionEvent

    override val historySize: Int get() = event.historySize
    override fun x(index: Int, history: Int) = if (history != PenSampler.CURRENT) event.getHistoricalX(index, history) else event.getX(index)
    override fun y(index: Int, history: Int) = if (history != PenSampler.CURRENT) event.getHistoricalY(index, history) else event.getY(index)
    override fun pressure(index: Int, history: Int) =
        if (history != PenSampler.CURRENT) event.getHistoricalPressure(index, history) else event.getPressure(index)
    override fun axis(axis: Int, index: Int, history: Int) =
        if (history != PenSampler.CURRENT) event.getHistoricalAxisValue(axis, index, history) else event.getAxisValue(axis, index)
    override fun timeNanos(history: Int) = event.penTimeNanos(history)
    override fun hasAxis(axis: Int) = event.device?.getMotionRange(axis) != null
}

/**
 * Reads the pen's samples out of a touch event for both the note ([NoteCanvasView]) and the Tablet pad
 * ([dev.syncr.prototype.tablet.TabletPadView]): each axis once per sample, and the device's channels once per gesture, into plain
 * fields both of a view's consumers read. It knows nothing of coordinates: the values are the view's pixels, and each consumer maps
 * them as it always has (the note through its frozen sheet mapping, the pad through its pen frame). Nor does it decide what else
 * ends a stroke; [cancels] is only what the event itself says.
 *
 * A view reads a batch oldest first: `for (h in 0 until input.historySize) read(input, i, h)`, then `read(input, i, CURRENT)`.
 */
internal class PenSampler {
    /** The device reports tilt / orientation: set at pen-down by [begin], for the whole gesture. */
    var hasTilt = false
        private set
    var hasOrientation = false
        private set

    /** The view pixels x is held to, for a stroke bounded to its page's width; null leaves it as the pen gave it. */
    var heldAcross: ClosedFloatingPointRange<Float>? = null

    // The sample [read] last read.
    var x = 0f
        private set
    var y = 0f
        private set
    var pressure = 0f
        private set
    var tilt = 0f
        private set
    var orientation = 0f
        private set
    var timeNs = 0L
        private set
    /** The platform's millisecond time is its nanosecond time divided down, so this equals `eventTime` exactly. */
    val timeMs: Long get() = timeNs / 1_000_000L

    /** Pen-down: looks up which channels the device has, once for the gesture. */
    fun begin(input: PenInput) {
        hasTilt = input.hasAxis(MotionEvent.AXIS_TILT)
        hasOrientation = input.hasAxis(MotionEvent.AXIS_ORIENTATION)
    }

    /** Reads every axis of pointer [index]'s sample [history] (or [CURRENT]). */
    fun read(input: PenInput, index: Int, history: Int) {
        x = input.x(index, history).let { raw -> heldAcross?.let(raw::coerceIn) ?: raw }
        y = input.y(index, history)
        pressure = input.pressure(index, history)
        tilt = input.axis(MotionEvent.AXIS_TILT, index, history)
        orientation = input.axis(MotionEvent.AXIS_ORIENTATION, index, history)
        timeNs = input.timeNanos(history)
    }

    companion object {
        /** [read]'s history index for the event's current position. */
        const val CURRENT = -1

        /**
         * The event says the gesture is cancelled: cancel, outside, or an up the system flags as cancelled (e.g. an accidental palm
         * touch). `FLAG_CANCELED` is public from API 33; the constant is inlined and older platforms never set the bit.
         */
        @SuppressLint("InlinedApi")
        fun cancels(actionMasked: Int, flags: Int): Boolean =
            actionMasked == MotionEvent.ACTION_CANCEL || actionMasked == MotionEvent.ACTION_OUTSIDE ||
                (flags and MotionEvent.FLAG_CANCELED) != 0
    }
}
