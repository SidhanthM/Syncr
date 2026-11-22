package dev.syncr.prototype.notes

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Flow I.1: the two sources of "pen out" and the rule that inserted always wins. */
class PenPresenceTest {
    private var now = 1_000_000L
    private val presence = PenPresence { now }

    @Test fun nothingSeenMeansIn() = assertFalse(presence.out())

    @Test fun aStylusEventMakesItOutFor120Seconds() {
        presence.stylusSeen()
        now += 119_999; assertTrue(presence.out())
        now += 1; assertTrue(presence.out())
        now += 1; assertFalse(presence.out())
    }

    @Test fun aNewStylusEventRestartsTheWindow() {
        presence.stylusSeen(); now += 100_000
        presence.stylusSeen(); now += 100_000
        assertTrue(presence.out())
    }

    @Test fun removedFromTheHolsterIsOutWithoutAnyStylusEvent() {
        presence.holster(false)
        assertTrue(presence.out())
        now += 10 * 60_000; assertTrue(presence.out())
    }

    @Test fun insertedAlwaysWinsOverRecentStylusEvents() {
        presence.stylusSeen()
        presence.holster(true)
        assertFalse(presence.out())
        presence.stylusSeen()
        assertFalse(presence.out())
    }

    @Test fun onceAHolsterBroadcastWasSeenStylusEventsAloneNoLongerDecide() {
        presence.holster(true); presence.holster(false)
        now += 10 * 60_000
        assertTrue(presence.holsterKnown); assertTrue(presence.out())
    }
}
