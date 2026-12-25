package dev.syncr.prototype.notes

/**
 * Remembers the inputs of the last rebuild, so that only a new state (compared by identity), theme or masthead redraws the dry
 * ink. Anything else that makes the build stale must call [forget].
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
