package dev.syncr.prototype.notes

/**
 * Which answers show their button row: new ones until the owner writes on, then the last tapped. Answers already there when
 * the note opened are not new.
 */
internal class AnswerRows {
    private var note: String? = null
    private var known = emptySet<String>()
    private var writing: Any? = null
    var shown = emptySet<String>()
        private set

    /** [written] changes when the owner writes: the heads of the text, the number of strokes. */
    fun see(noteId: String?, answers: Set<String>, written: Any) {
        shown = if (noteId != note) emptySet() else (if (written != writing) emptySet() else shown) + (answers - known)
        note = noteId; known = answers; writing = written
    }

    fun tapped(id: String) { shown = setOf(id) }
}
