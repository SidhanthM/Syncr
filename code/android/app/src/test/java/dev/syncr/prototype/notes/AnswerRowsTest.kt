package dev.syncr.prototype.notes

import org.junit.Assert.assertEquals
import org.junit.Test

class AnswerRowsTest {
    @Test fun aNewAnswerShowsItsRowUntilTheOwnerWritesOnAndATapBringsItBack() {
        val rows = AnswerRows()
        rows.see("n", setOf("old"), 1)
        assertEquals("there when the note opened", emptySet<String>(), rows.shown)
        rows.see("n", setOf("old", "new"), 1)
        assertEquals(setOf("new"), rows.shown)
        rows.see("n", setOf("old", "new"), 1)
        assertEquals(setOf("new"), rows.shown)
        rows.see("n", setOf("old", "new"), 2)
        assertEquals("written on", emptySet<String>(), rows.shown)
        rows.tapped("old")
        assertEquals(setOf("old"), rows.shown)
        rows.see("other", setOf("there"), 2)
        assertEquals(emptySet<String>(), rows.shown)
    }
}
