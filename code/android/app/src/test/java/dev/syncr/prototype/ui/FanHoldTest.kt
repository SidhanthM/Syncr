package dev.syncr.prototype.ui

import androidx.compose.ui.geometry.Offset
import dev.syncr.prototype.notes.Fan
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Brand-handwritten F1: what the held finger leaving a note's open fan does. */
class FanHoldTest {
    private fun held() = FanHold { at, n -> Fan(1f).open(at.x, at.y, n, 400f, 800f) }.apply { count = 6; show(Offset(200f, 400f)) }
    private fun FanHold.aimAt(i: Int) { val s = layout!!.slots[i]; aim(Offset(s.x, s.y)) }

    @Test fun aCancelledTouchClosesTheFanAndDoesNothingEvenOnDelete() {
        val h = held(); h.aimAt(5)
        assertEquals(5, h.aimed)
        assertEquals(-1, h.lift(cancelled = true))
        assertFalse(h.open)
    }

    @Test fun aLiftOnAnAimedDiscClosesTheFanAndPicksIt() {
        val h = held(); h.aimAt(2)
        assertEquals(2, h.lift(cancelled = false))
        assertFalse(h.open)
    }

    @Test fun aWarmedHoldThatEndsAsATapLeavesNothingOpenOrWarm() {
        val h = FanHold { at, n -> Fan(1f).open(at.x, at.y, n, 400f, 800f) }.apply { count = 6 }
        h.warmUp()
        assertTrue(h.warm); assertFalse(h.open)
        h.close()
        assertFalse(h.warm); assertFalse(h.open)
    }

    @Test fun aWarmedHoldThatCompletesOpensTheFanAndClosingClearsBoth() {
        val h = FanHold { at, n -> Fan(1f).open(at.x, at.y, n, 400f, 800f) }.apply { count = 6 }
        h.warmUp(); h.show(Offset(200f, 400f))
        assertTrue(h.open)
        h.close()
        assertFalse(h.warm); assertFalse(h.open)
    }

    @Test fun aLiftInTheMiddleLeavesTheFanOpen() {
        val h = held(); h.aim(Offset(200f, 400f))
        assertEquals(-1, h.lift(cancelled = false))
        assertTrue(h.open)
    }
}
