package dev.syncr.prototype.tablet

/**
 * Who draws the pad pen's own stroke, pad or copy, never both or neither. Pure, main thread only.
 *
 * [Stage.WET] pen down, wet layer; [Stage.FINISHING] pen up, until [handedOver]; [Stage.KEPT] dry ink in the note.
 *
 * It leaves when the copy holds its ID, the Mac refuses it, after [boundMs] of connected time since pen-up (restarting on link
 * changes; no copies when down or Bluetooth only, and kept strokes are re-sent), or past [cap] (oldest first). While the wet
 * layer holds a stroke the copy has, [hidesCopy] hides the copy's.
 */
internal class PadInkHandover<T>(private val boundMs: Long = BOUND_MS, private val cap: Int = CAP) {
    enum class Stage { WET, FINISHING, KEPT }

    private class Entry<T>(val id: String, val noteId: String) {
        var stage = Stage.WET
        var payload: T? = null
        /** When the bound's clock started: pen-up, or the link's last change. */
        var since = 0L
        /** The copy holds it while the wet layer still draws it. */
        var inCopy = false
        /** Refused while the wet layer still draws it: it goes when the layer lets it go. */
        var gone = false
    }

    /** In pen-down order. */
    private val entries = LinkedHashMap<String, Entry<T>>()
    private var connected = true

    /** Pen-down of a stroke sent to the Mac under [id], into note [noteId]. */
    fun down(id: String, noteId: String) {
        entries.remove(id)
        entries[id] = Entry(id, noteId)
    }

    /** The stroke ended unsaved (cancel, palm, a changed target): it leaves at once. */
    fun cancel(id: String) {
        if (entries[id]?.stage == Stage.WET) entries.remove(id)
    }

    /** Pen-up of a whole stroke; [payload] is what the pad will draw it from once it is kept. */
    fun up(id: String, payload: T, now: Long) {
        val e = entries[id]?.takeIf { it.stage == Stage.WET } ?: return
        e.stage = Stage.FINISHING
        e.payload = payload
        e.since = now
    }

    /** The wet layer let the stroke go (or can no longer show it). True when the pad now draws it itself. */
    fun handedOver(id: String): Boolean {
        val e = entries[id] ?: return false
        if (e.stage != Stage.FINISHING) return e.stage == Stage.KEPT
        if (e.inCopy || e.gone) { entries.remove(id); return false }
        e.stage = Stage.KEPT
        var over = entries.values.count { it.stage == Stage.KEPT } - cap
        if (over > 0) {
            val it = entries.values.iterator()
            while (over > 0 && it.hasNext()) if (it.next().stage == Stage.KEPT) { it.remove(); over-- }
        }
        return entries.containsKey(id)
    }

    /** A copy holding the stroke IDs [ids] is now shown: a kept stroke it holds is the copy's to draw from this frame. */
    fun copy(ids: Set<String>) {
        val it = entries.values.iterator()
        while (it.hasNext()) {
            val e = it.next()
            if (e.id !in ids) continue
            if (e.stage == Stage.KEPT) it.remove() else e.inCopy = true
        }
    }

    /** The Mac refused [id]: it leaves the pad (at once if kept, else when the wet layer lets it go). */
    fun refused(id: String) {
        val e = entries[id] ?: return
        if (e.stage == Stage.KEPT) entries.remove(id) else e.gone = true
    }

    /** A link that brings copies went up or down: the bound's clock starts again for every finished stroke, and runs only while [up]. */
    fun linkChanged(up: Boolean, now: Long) {
        connected = up
        for (e in entries.values) if (e.stage != Stage.WET) e.since = now
    }

    /** Drops kept strokes past the bound. True when one went. */
    fun tick(now: Long): Boolean {
        if (!connected) return false
        val before = entries.size
        entries.values.removeAll { it.stage == Stage.KEPT && now - it.since >= boundMs }
        return entries.size != before
    }

    /** When [tick] next has something to drop; null when nothing can expire now. */
    fun nextExpiry(): Long? = if (!connected) null else entries.values.filter { it.stage == Stage.KEPT }.minOfOrNull { it.since + boundMs }

    /** The copy's own stroke [id] is not drawn: the wet layer still shows it. */
    fun hidesCopy(id: String): Boolean = entries[id]?.let { it.stage != Stage.KEPT } == true

    fun stage(id: String): Stage? = entries[id]?.stage

    fun payload(id: String): T? = entries[id]?.payload

    /** The strokes the pad draws as dry ink in note [noteId], oldest first. */
    fun kept(noteId: String?): List<T> =
        if (noteId == null) emptyList() else entries.values.mapNotNull { e -> e.payload.takeIf { e.stage == Stage.KEPT && e.noteId == noteId } }

    /** Strokes the wet layer still holds after pen-up. */
    fun finishing(): List<String> = entries.values.filter { it.stage == Stage.FINISHING }.map { it.id }

    companion object {
        /**
         * Connected time a kept stroke may wait for the copy (worst: 205 ms, plus 5 s busy and 2.5 s large copies). Only a
         * stroke the Mac will never confirm reaches two minutes.
         */
        const val BOUND_MS = 120_000L
        /** At most this many kept strokes (an hour of writing by Bluetooth only); the oldest goes first. */
        const val CAP = 4_000
    }
}
