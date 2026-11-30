package dev.syncr.prototype.notes

/**
 * What [NoteCanvasView.update] last rebuilt and redrew from. The screen calls `update` on every recomposition that reaches the
 * canvas (a tool chosen, the bar folded by the pen landing, new callbacks), and none of those may redraw dry ink: only a new state
 * (by identity; hashing or comparing one walks every stroke), theme or masthead does. Anything else that makes the last build stale
 * calls [forget].
 */
internal class CanvasInputs {
    private var state: NotesState? = null
    private var dark = false
    /** Carries the "Edited …" time and the clock format, which move without a new state. */
    private var title: TitleDisplay? = null

    /** Whether these differ from the last call's, which they then replace. */
    fun changed(nextState: NotesState, nextDark: Boolean, nextTitle: TitleDisplay?): Boolean {
        if (nextState === state && nextDark == dark && nextTitle == title) return false
        state = nextState; dark = nextDark; title = nextTitle
        return true
    }

    fun forget() {
        state = null
    }
}
