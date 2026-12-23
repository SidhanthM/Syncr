package dev.syncr.prototype.link

/** Pointer values stay within plus or minus this (the core's `wire_limits()`; the Mac refuses a packet outside it). */
val POINTER_BOUND: Double = Messages.limits.pointerBound

/** Pointer extension v1 is negotiated independently of note-sync/pen link versions. */
data class PointerStatus(
    val version: Int = 0, val ready: Boolean = false, val message: String = "Waiting for the Mac.",
    /** Width over height of the Mac screen the pen acts on (the one the cursor is on); null until the Mac says. */
    val aspect: Double? = null,
)

/**
 * Relative logical-point motion; buttons is the current left-button state, not a toggle.
 * [scrollEnd] closes a two-finger scroll (the Mac sends its "ended" phase); it travels as an optional `se` key.
 * The S Pen is [ax], [ay] instead (both or neither): where it is, 0 to 1 across and down the Mac screen the pad stands for, with
 * [dx], [dy] 0; [buttons] says whether it touches.
 */
data class PointerInput(val dx: Double = 0.0, val dy: Double = 0.0, val sx: Double = 0.0, val sy: Double = 0.0,
    val buttons: Int = 0, val click: Int = 0, val scrollEnd: Boolean = false, val ax: Double? = null, val ay: Double? = null) {
    val pen get() = ax != null
    fun valid() = inBound(dx) && inBound(dy) && inBound(sx) && inBound(sy) && buttons in 0..1 && click in 0..3 &&
        (ax == null) == (ay == null) && (ax == null || (ax in 0.0..1.0 && ay!! in 0.0..1.0))
    private fun inBound(v: Double) = v.isFinite() && kotlin.math.abs(v) <= POINTER_BOUND
}
