package dev.syncr.prototype.notes

import androidx.compose.runtime.mutableStateListOf
import dev.syncr.prototype.editor.EditHistory

/**
 * The owner's changes to answers (x, Fold, Open, a drag, Put back) in one order with the steps of the typing field, so that
 * Undo takes back the newest thing whatever it was, and Redo the same. The note's own Undo (handwriting) holds them
 * already; this is for the typing bar, which otherwise knows only the field.
 */
internal class AnswerHistory {
    class Change(val noteId: String, val undo: suspend () -> Unit, val redo: suspend () -> Unit) {
        val stamp = EditHistory.next()
    }
    private val done = mutableStateListOf<Change>()
    /** What Undo took back, the newest last; null: a step of the field. */
    private val undone = mutableStateListOf<Change?>()

    fun add(noteId: String, undo: suspend () -> Unit, redo: suspend () -> Unit) {
        done += Change(noteId, undo, redo)
        undone.clear()
    }

    fun canUndo(noteId: String) = done.any { it.noteId == noteId }
    fun canRedo(noteId: String) = undone.lastOrNull()?.noteId == noteId

    /** The answer change to take back, for the caller to run; null: it is the field's turn (or there is nothing). */
    fun undo(noteId: String, typed: EditHistory?): (suspend () -> Unit)? {
        val change = done.lastOrNull { it.noteId == noteId }
        if (change != null && (typed == null || !typed.canUndo || change.stamp > typed.stamp)) {
            done.remove(change)
            undone += change
            return change.undo
        }
        if (typed?.canUndo == true) undone += null
        return null
    }

    /** As [undo]. Typing after an Undo ends what can be done again. */
    fun redo(noteId: String, typed: EditHistory?): (suspend () -> Unit)? {
        if (undone.isEmpty()) return null
        val change = undone.last()
        val stale = if (change == null) typed?.canRedo != true else typed != null && typed.stamp > change.stamp
        if (stale) { undone.clear(); return null }
        undone.removeAt(undone.lastIndex)
        if (change == null || change.noteId != noteId) return null
        done += change
        return change.redo
    }
}
