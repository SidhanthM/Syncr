package dev.syncr.prototype.link

import dev.syncr.core.PadPath

/**
 * The pad's pen under Eraser, Lasso or Typing, as `path` messages (tablet-tools-v1 W.2). Main thread only (the pad view's touch
 * handler); it queues on [send], which hops to the link thread, so nothing here waits on the core, disk or network.
 *
 * Points are batched: [add] sends at most every [BATCH_MS]; [flush] sends what is waiting (the pad calls it from a short timer
 * as well, so a pen held still does not keep its last points back). A select gesture is held back until the pen leaves the tap slop,
 * so a tap with the Lasso is one `tap` message (a Paste offer) and a drag is a lasso or a move.
 */
class PadPaths(private val send: (PadPath) -> Unit, private val now: () -> Long, private val tapSlop: Float) {
    private val session = java.lang.Long.toHexString(now() xor System.nanoTime()).takeLast(8)
    private var counter = 0L

    private class Gesture(
        val kind: String, val id: String, val note: String, val sheet: String, val space: String, val rev: Long?,
        val x0: Float, val y0: Float, val holdUntilSlop: Boolean,
    ) {
        var begun = false
        var moved = false
        val pts = ArrayList<Double>(64)
        var flushedAt = 0L
    }

    private var g: Gesture? = null

    /** True between [begin] and [end] or [cancel]. */
    val active get() = g != null

    /**
     * Pen down at ([x], [y]) in the units [space] names (`canvas` or `view`). [kind] is `erase`, `select` or `tap`; a `tap` is sent
     * when the pen comes up, a `select` that never leaves the slop is sent as one too.
     */
    fun begin(kind: String, note: String, sheet: String, space: String, rev: Long?, x: Float, y: Float) {
        if (g != null) cancel()
        val gesture = Gesture(kind, "p$session${++counter}", note, sheet, space, rev, x, y, holdUntilSlop = kind != "erase")
        g = gesture
        gesture.pts += round(x); gesture.pts += round(y)
        if (!gesture.holdUntilSlop) { emit(gesture, "begin"); gesture.begun = true }
    }

    /** One more sample. The pad passes every historical sample, so the path is as fine as the pen's own. */
    fun add(x: Float, y: Float) {
        val gesture = g ?: return
        gesture.pts += round(x); gesture.pts += round(y)
        if (!gesture.moved && Math.hypot((x - gesture.x0).toDouble(), (y - gesture.y0).toDouble()) > tapSlop) gesture.moved = true
    }

    /** Sends what is waiting, if a batch is due (or [force]). */
    fun flush(force: Boolean = false) {
        val gesture = g ?: return
        if (gesture.kind == "tap") return
        if (gesture.holdUntilSlop && !gesture.begun) {
            if (!gesture.moved) return
            emit(gesture, "begin"); gesture.begun = true; return
        }
        if (gesture.pts.isEmpty()) return
        if (!force && now() - gesture.flushedAt < BATCH_MS) return
        emit(gesture, "move")
    }

    /** Pen up. Sends the last points with `end`, or the one `tap`. */
    fun end() {
        val gesture = g ?: return
        g = null
        if (gesture.kind == "tap" && gesture.moved) return // Typing wants a tap, not a drag.
        if (!gesture.begun && !gesture.moved) {
            // A tap: one message, one point, phase end. (Typing's and the Lasso's.)
            send(PadPath("tap", gesture.id, gesture.note, gesture.sheet, gesture.space, gesture.rev, listOf(gesture.pts[0], gesture.pts[1]), "end"))
            return
        }
        if (!gesture.begun) { emit(gesture, "begin"); gesture.begun = true }
        emitChunks(gesture, "end")
    }

    /** Palm, cancel, pause, a second pen, the bar opening: the Mac puts things back. */
    fun cancel() {
        val gesture = g ?: return
        g = null
        // A gesture the Mac never heard of needs no cancel.
        if (gesture.begun) send(PadPath(gesture.kind, gesture.id, gesture.note, gesture.sheet, gesture.space, gesture.rev, emptyList(), "cancel"))
    }

    private fun emit(gesture: Gesture, phase: String) {
        gesture.flushedAt = now()
        val take = gesture.pts.size.coerceAtMost(MAX_NUMBERS)
        val chunk = ArrayList(gesture.pts.subList(0, take))
        gesture.pts.subList(0, take).clear()
        send(PadPath(gesture.kind, gesture.id, gesture.note, gesture.sheet, gesture.space, gesture.rev, chunk, phase))
    }

    /** `end` may carry the last points, but a long wait could hold more than a message may: the rest go as `move` first. */
    private fun emitChunks(gesture: Gesture, last: String) {
        while (gesture.pts.size > MAX_NUMBERS) emit(gesture, "move")
        emit(gesture, last)
    }

    /** Hundredths of a canvas unit are far finer than the pen, and keep the JSON short. */
    private fun round(v: Float): Double = Math.round(v * 100.0) / 100.0

    companion object {
        const val BATCH_MS = 16L
        /** At most this many numbers (not points) in one message; the parser accepts 4096. */
        const val MAX_NUMBERS = 4000
    }
}
