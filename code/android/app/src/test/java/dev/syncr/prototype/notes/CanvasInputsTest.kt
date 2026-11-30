package dev.syncr.prototype.notes

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** What gets past the check at the top of [NoteCanvasView.update], which is where all of its work and its dry redraw sit. */
class CanvasInputsTest {
    private val state = NotesState()
    private fun title(meta: String = "Inbox · Edited just now") = TitleDisplay("Title", meta)
    private val shown = CanvasInputs()
    private var work = 0
    private fun update(next: NotesState = state, dark: Boolean = false, title: TitleDisplay = title()) {
        if (shown.changed(next, dark, title)) work++
    }

    @Test fun repeatedCallsWithAnUnchangedStateDoNoWork() {
        update()
        work = 0
        // The pen lands and folds the open bar, the chrome animates frame by frame, the pen lifts: each may call update again, with the
        // same state and a masthead built afresh but equal.
        repeat(1 + 60 + 1) { update() }
        assertEquals(0, work)
    }

    @Test fun everythingUpdateDrawsFromRebuilds() {
        update()
        work = 0
        val next = state.copy() // equal, but a new publication: identity decides
        update(next)
        update(next, dark = true)
        update(next, dark = true, title = title("Inbox · Edited 1 min ago"))
        assertEquals(3, work)
    }

    @Test fun forgettingRebuildsOnceFromTheSameInputs() {
        assertTrue(shown.changed(state, false, null))
        assertFalse(shown.changed(state, false, null))
        shown.forget()
        assertTrue(shown.changed(state, false, null))
        assertFalse(shown.changed(state, false, null))
    }
}
