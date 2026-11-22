package dev.syncr.prototype.notes

/**
 * Two short presses of the S Pen's side button (flow-v1 I.2): each shorter than [pressMs], the second starting within
 * [gapMs] of the first's start, with the tip off the screen throughout. Fed the button's state from every source the
 * platform gives (hover buttonState, button press events, stylus keys); only changes of state count, so the same press
 * reported twice is one press. Pure: times are the events' own.
 */
class DoublePressDetector(private val pressMs: Long = 300, private val gapMs: Long = 400) {
    private var down = false
    private var downAt = 0L
    private var tainted = false
    private var firstAt = NONE

    /** Returns true when this update completes a double press. */
    fun update(timeMs: Long, buttonDown: Boolean, tipDown: Boolean): Boolean {
        if (tipDown) {
            // A tip on the screen is writing or erasing, not pressing: the press in hand and any first press are void.
            firstAt = NONE
            if (down) tainted = true
        }
        if (buttonDown && !down) {
            down = true; downAt = timeMs; tainted = tipDown
            if (firstAt != NONE && timeMs - firstAt > gapMs) firstAt = NONE
            return false
        }
        if (!buttonDown && down) {
            down = false
            if (tainted || timeMs - downAt >= pressMs) { firstAt = NONE; return false }
            if (firstAt == NONE) { firstAt = downAt; return false }
            firstAt = NONE
            return true
        }
        return false
    }

    fun reset() { down = false; tainted = false; firstAt = NONE }

    private companion object { const val NONE = Long.MIN_VALUE }
}
