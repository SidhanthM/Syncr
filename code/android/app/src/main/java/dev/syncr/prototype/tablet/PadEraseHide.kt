package dev.syncr.prototype.tablet

/**
 * Which strokes the pad hides while its Eraser moves (native pad v1, fixes after the first look). The Mac erases live and the phone's
 * copy only changes when the Mac's commit syncs back after pen-up, so the pad hides, as the pen moves, each stroke the eraser's sweep
 * touches. Pure (no Android types), main thread only.
 *
 * The hit rule is [sweep]'s: the notes screen's own eraser (`CanvasScene.strokesSwept`), which is the Mac's (`InkGeometry.hitsSweep`
 * with `eraserRadius` plus half the brush width), in the shown note's canvas units. A hidden stroke stays hidden:
 * - until the copy no longer holds it live after holding it (the Mac's erase has synced; nothing draws it any more, so the entry goes);
 * - or, [boundMs] after pen-up, whatever the copy says: the Mac did not erase it (refused, other note, too many in one gesture, the link
 *   went), so it is shown again;
 * - at once when the gesture is canceled (the Mac puts back what a canceled erase had hidden), or the target note changes.
 * While the pen is down nothing is shown again. A stroke the pass hits that is already hidden stays hidden with the bound it has.
 *
 * [live] is the IDs of the strokes the shown copy holds that are not erased; it is read only when a stroke is first hidden and when
 * [copy] runs with something hidden.
 */
internal class PadEraseHide(
    private val sweep: (from: Pair<Float, Float>, to: Pair<Float, Float>) -> List<String>,
    private val live: () -> Set<String>,
    private val boundMs: Long = BOUND_MS,
) {
    private class Entry(var seen: Boolean) {
        /** When it is shown again if the copy still holds it; 0 while the pen that hid it is down. */
        var deadline = 0L
    }

    private val entries = LinkedHashMap<String, Entry>()
    private var noteId: String? = null
    private var last: Pair<Float, Float>? = null
    private var down = false

    /** Whether the pad leaves the copy's stroke [id] out. */
    fun hides(id: String): Boolean = entries.containsKey(id)

    val isEmpty: Boolean get() = entries.isEmpty()

    /** Pen down with the Eraser on note [noteId] at [at]. A new note clears what the last one hid. True when a stroke was hidden. */
    fun down(noteId: String, at: Pair<Float, Float>): Boolean {
        if (noteId != this.noteId) entries.clear()
        this.noteId = noteId
        down = true
        last = at
        return hit(at, at)
    }

    /** The pen reached [to]. True when a stroke was hidden. */
    fun move(to: Pair<Float, Float>): Boolean {
        val from = last
        if (!down || from == null) return false
        last = to
        return hit(from, to)
    }

    /** Pen up: what this gesture hid is shown again at [now] + the bound if the copy still holds it. */
    fun up(now: Long) {
        if (!down) return
        down = false; last = null
        for (e in entries.values) if (e.deadline == 0L) e.deadline = now + boundMs
    }

    /** The gesture was canceled: what it hid comes back at once. True when something did. */
    fun cancel(): Boolean {
        down = false; last = null
        return entries.values.removeAll { it.deadline == 0L }
    }

    /** The target note is [noteId] (null: none): what another note's gesture hid goes. True when something did. */
    fun noteChanged(noteId: String?): Boolean {
        if (noteId == this.noteId) return false
        this.noteId = noteId
        val had = entries.isNotEmpty()
        entries.clear()
        return had
    }

    /** A copy arrived: a hidden stroke it held and no longer holds was erased, so its entry has done its job. True when one went. */
    fun copy(): Boolean {
        if (entries.isEmpty()) return false
        val now = live()
        var gone = false
        val it = entries.iterator()
        while (it.hasNext()) {
            val (id, e) = it.next()
            if (id in now) e.seen = true else if (e.seen) { it.remove(); gone = true }
        }
        return gone
    }

    /** Drops what is past its bound. True when one went (the stroke is shown again). */
    fun tick(now: Long): Boolean = entries.values.removeAll { it.deadline != 0L && now >= it.deadline }

    /** When [tick] next has something to show again; null when nothing can expire now. */
    fun nextExpiry(): Long? = entries.values.filter { it.deadline != 0L }.minOfOrNull { it.deadline }

    private fun hit(from: Pair<Float, Float>, to: Pair<Float, Float>): Boolean {
        val ids = sweep(from, to)
        if (ids.isEmpty()) return false
        var added = false
        var held: Set<String>? = null
        for (id in ids) {
            if (entries.containsKey(id)) continue
            entries[id] = Entry((held ?: live().also { held = it }).contains(id))
            added = true
        }
        return added
    }

    companion object {
        /**
         * How long after pen-up a hidden stroke the copy still holds waits for the Mac's erase to sync before it is shown again. The
         * copy was measured at 205 ms worst on the joined test (N.0); the app adds up to 5 s while its editor is busy and the Mac holds
         * a large copy 2.5 s after the pen rests. Ten seconds is twice the longest of those, so a slow sync does not flash the stroke
         * back, and a stroke the Mac did not erase is only out of sight that long.
         */
        const val BOUND_MS = 10_000L
    }
}
