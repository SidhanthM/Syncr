package dev.syncr.prototype.link

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class LinkPolicyTest {
    @Test fun theLinkRunsOnlyWhenOnAndInFront() {
        assertTrue(LinkPolicy.shouldRun(enabled = true, startedActivities = 1))
        assertFalse(LinkPolicy.shouldRun(enabled = true, startedActivities = 0))
        assertFalse(LinkPolicy.shouldRun(enabled = false, startedActivities = 2))
    }

    @Test fun switchedOffStopsAtOnceAndLeavingTheFrontWaits() {
        assertTrue(LinkPolicy.stopsAtOnce(enabled = false))
        assertFalse(LinkPolicy.stopsAtOnce(enabled = true))
        // Longer than a screen being made again (well under a second), shorter than anyone leaving the app expects it held.
        assertEquals(3_000L, LinkPolicy.STOP_GRACE_MS)
    }
}
