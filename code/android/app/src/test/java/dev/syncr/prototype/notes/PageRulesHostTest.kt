package dev.syncr.prototype.notes

import dev.syncr.core.pageRules
import org.junit.Assert.assertEquals
import org.junit.Test

/** The phone's page constants are read from the core's page rules. The numbers, the flip and the strip layouts are tested in the core. */
class PageRulesHostTest {
    @Test fun thePhonesPageConstantsAreTheCores() {
        val r = pageRules()
        assertEquals(r.sideMargin, Xn.SIDE_MARGIN, 0f); assertEquals(r.legacyPhoneColumn, LegacyPage.PHONE_COLUMN, 0f)
    }
}
