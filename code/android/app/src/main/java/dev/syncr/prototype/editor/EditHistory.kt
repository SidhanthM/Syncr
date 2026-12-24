package dev.syncr.prototype.editor

/**
 * Undo and redo for one editing session (§5.3 toolbar). Typing runs coalesce while they are plain, close in time and
 * unbroken; a command, a rule's rewrite or a paste is a step of its own, so undoing a slash command restores the token
 * as typed (S20).
 */
internal class EditHistory(initial: TextSel, private val gapMs: Long = 1000, private val limit: Int = 400) {
    private val states = arrayListOf(initial)
    private var at = 0
    /** When each state was made, on the clock the answer changes use too; 0 the field as it was opened. */
    private val stamps = arrayListOf(0L)
    private var lastCoalescible = false
    private var lastAt = 0L

    val canUndo get() = at > 0
    val canRedo get() = at < states.lastIndex
    val stamp get() = stamps[at]

    /** Records the state after a change. [coalesce] marks plain typing, which merges into the previous such step. */
    fun record(next: TextSel, coalesce: Boolean, now: Long) {
        if (next == states[at]) return
        while (states.lastIndex > at) { states.removeAt(states.lastIndex); stamps.removeAt(stamps.lastIndex) }
        // Nothing may have happened between two steps that merge: an answer folded or removed there keeps its place in Undo.
        if (coalesce && lastCoalescible && at > 0 && now - lastAt <= gapMs && stamps[at] == last) { states[at] = next; stamps[at] = next() }
        else { states += next; stamps += next(); at++ }
        lastCoalescible = coalesce; lastAt = now
        if (states.size > limit) { states.removeAt(0); stamps.removeAt(0); at-- }
    }

    fun undo(): TextSel? { if (!canUndo) return null; lastCoalescible = false; at--; return states[at] }
    fun redo(): TextSel? { if (!canRedo) return null; lastCoalescible = false; at++; return states[at] }

    /** The selection moved without a change: keep it with the state, so undo returns the caret where it was. */
    fun moved(selection: TextSel) { if (selection.text == states[at].text) states[at] = selection }

    companion object {
        private var last = 0L
        fun next() = ++last
    }
}
