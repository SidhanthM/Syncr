package dev.syncr.prototype.tablet

import dev.syncr.prototype.link.PointerInput

/**
 * The S Pen as a drawing tablet in Trackpad: where it is on the pad's active area (the shape of one Mac screen) is where the Mac's
 * cursor is. Hover moves it, touching presses the left button, moving draws, lifting lets go. X and Y only: no pressure.
 * A point outside the area is held at its edge. Times are event times in ms.
 */
internal class TrackpadPen(private val emit: (PointerInput) -> Unit) {
    /** The active area in pad pixels; null until the Mac has said which screen the pen acts on. The pen does nothing without it. */
    var area: PadRect? = null

    /** Called when the pen comes into range with nothing of it before: the fingers' gesture in progress ends. */
    var onArrive: () -> Unit = {}

    var touching = false
        private set
    private var hovering = false
    /** When the pen last left (lifted or went out of range); the palm rule counts from here. */
    var awayAt = Long.MIN_VALUE / 2
        private set
    private var last: PointerInput? = null

    /** The pen is in range, touching or not. */
    val near get() = touching || hovering

    /** Fingers are palms now: the pen is near, or was within [PALM_MS]. */
    fun blocks(time: Long) = near || time - awayAt < PALM_MS

    /**
     * The Mac screen the pen acts on changed (the cursor moved to another display). Only a touching pen is let go: the fingers'
     * gesture is what moved the cursor there, so it goes on.
     */
    fun reshape(next: PadRect?, time: Long) {
        if (touching) cancel(time)
        area = next
    }

    fun hover(x: Float, y: Float) { arrive(); hovering = true; send(x, y, 0) }

    fun hoverEnd(time: Long) { if (hovering) { hovering = false; awayAt = time } }

    fun down(x: Float, y: Float) { arrive(); hovering = false; touching = true; send(x, y, 1) }

    fun move(x: Float, y: Float) { if (touching) send(x, y, 1) }

    fun up(x: Float, y: Float, time: Long) {
        if (!touching) return
        touching = false; awayAt = time
        send(x, y, 0)
    }

    /** Touching: the last packet again, so the Mac does not end a drag it hears nothing of for 1.2 s. */
    fun heartbeat() { if (touching) last?.let(emit) }

    /** A cancel, focus loss, pause or panel: the button is let go where the pen was. */
    fun cancel(time: Long) {
        if (touching) last?.let { emit(it.copy(buttons = 0)) }
        touching = false; hovering = false; awayAt = time; last = null
    }

    private fun arrive() { if (!near) onArrive() }

    private fun send(x: Float, y: Float, buttons: Int) {
        val a = area ?: return
        val p = PointerInput(buttons = buttons, ax = part((x - a.left) / a.width), ay = part((y - a.top) / a.height))
        last = p
        emit(p)
    }

    /** 0 to 1, five decimals, as the link carries it. */
    private fun part(v: Double) = Math.round(v.coerceIn(0.0, 1.0) * 100_000.0) / 100_000.0

    companion object { const val PALM_MS = 300L }
}
