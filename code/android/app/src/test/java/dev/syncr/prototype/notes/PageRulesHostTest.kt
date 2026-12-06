package dev.syncr.prototype.notes

import dev.syncr.core.pageRules
import org.junit.Assert.assertEquals
import org.junit.Test

/** The phone reads the open page numbers from the core. */
class PageRulesHostTest {
    @Test fun thePhonesPageConstantsAreTheCores() {
        val r = pageRules()
        assertEquals(r.unitsPerXnotesPx, Xn.UNITS, 0f); assertEquals(r.legacyPhoneColumn, LegacyPage.PHONE_COLUMN, 0f)
    }
}
