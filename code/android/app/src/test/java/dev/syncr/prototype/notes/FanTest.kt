package dev.syncr.prototype.notes

import androidx.core.graphics.Insets
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.sin
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class FanTest {
    private val fan = Fan(1f)
    private fun open(x: Float, y: Float, n: Int, w: Float = 400f, h: Float = 800f) = fan.open(x, y, n, w, h)
    private fun deg(rad: Float) = rad * 180f / PI.toFloat()

    @Test fun fourOptionsSitAboveThePointThirtyEightDegreesApart() {
        val l = open(200f, 400f, 4)
        assertEquals(4, l.slots.size)
        l.slots.forEach { assertEquals(92f, hypot(it.x - 200f, it.y - 400f), 0.01f) }
        for (i in 1 until 4) assertEquals(38f, deg(l.slots[i].angle - l.slots[i - 1].angle), 0.01f)
        // Centred on straight up: the middle two are mirrored, all above the point.
        assertEquals(l.slots[0].x - 200f, -(l.slots[3].x - 200f), 0.01f)
        assertTrue(l.slots.all { it.y < 400f })
    }

    @Test fun sixOptionsNarrowTheStepSoTheArcStaysUnder170() {
        val l = open(200f, 400f, 6)
        for (i in 1 until 6) assertEquals(34f, deg(l.slots[i].angle - l.slots[i - 1].angle), 0.01f)
        assertEquals(170f, deg(l.slots[5].angle - l.slots[0].angle), 0.01f)
    }

    @Test fun oneOptionHasNoStepAndSitsStraightAbove() {
        val l = open(200f, 400f, 1)
        assertEquals(200f, l.slots[0].x, 0.01f); assertEquals(308f, l.slots[0].y, 0.01f)
    }

    @Test fun aPointNearTheTopTurnsTheFanDown() {
        val l = open(200f, 40f, 4)
        assertTrue(l.slots.all { it.y > 40f })
        assertSafe(l.slots)
    }

    @Test fun aPointAtTheRightEdgeTurnsTheFanToTheLeft() {
        val l = open(395f, 400f, 4)
        assertTrue(l.slots.all { it.x < 395f })
        assertSafe(l.slots)
    }

    @Test fun aCornerTurnsTowardsTheMiddleOfTheScreen() {
        val l = open(300f, 700f, 6) // near the bottom right: up fails on the right, so it opens up and to the left
        assertTrue(l.slots.any { it.y > 700f }) // not the straight-up fan
        assertTrue(l.slots.all { it.x < 366f && it.y < 762f })
        assertSafe(l.slots)
    }

    @Test fun whenNoDirectionIsClearTheLeastOutsideWins() {
        // A view too small for the arc anywhere: still a layout, and the one that leaves least outside the first tried.
        val l = open(50f, 50f, 4, w = 100f, h = 100f)
        assertEquals(4, l.slots.size)
    }

    @Test fun nothingIsAimedInTheDeadZone() {
        val l = open(200f, 400f, 4)
        assertEquals(-1, l.aim(200f, 400f))
        assertEquals(-1, l.aim(200f + 20f, 400f - 10f))
        assertEquals(-1, l.aim(200f, 400f - 24f)) // exactly on the edge of the dead zone is still the middle
        assertEquals(1, l.aim(200f - 5f, 400f - 25f)) // just past it, up-left of straight up, is the second disc
    }

    @Test fun theDirectionAimsHoweverFarTheFingerWent() {
        val l = open(200f, 400f, 4)
        val s = l.slots[3]
        assertEquals(3, l.aim(s.x, s.y))
        assertEquals(3, l.aim(200f + (s.x - 200f) * 5f, 400f + (s.y - 400f) * 5f))
        assertEquals(3, l.aim(200f + (s.x - 200f) * 0.4f, 400f + (s.y - 400f) * 0.4f))
    }

    @Test fun betweenTwoDiscsTheNearerDirectionWins() {
        val l = open(200f, 400f, 4)
        val a = l.slots[1].angle; val b = l.slots[2].angle
        fun at(angle: Float) = l.aim(200f + 60f * cos(angle), 400f + 60f * sin(angle))
        assertEquals(1, at(a + (b - a) * 0.4f))
        assertEquals(2, at(a + (b - a) * 0.6f))
    }

    @Test fun pastTheEndOfTheArcNothingIsAimedAtOnceFarEnough() {
        val l = open(200f, 400f, 4)
        val last = l.slots[3].angle
        fun at(angle: Float) = l.aim(200f + 60f * cos(angle), 400f + 60f * sin(angle))
        assertEquals(3, at(last + 0.45f))
        assertEquals(-1, at(last + 0.55f))
        assertEquals(-1, at(last + PI.toFloat())) // straight back
    }

    @Test fun theFanIsOnWhatIsWithinADiscsReachOfThePoint() {
        val l = open(200f, 400f, 4)
        assertTrue(l.reaches(200f, 400f - 110f))
        assertFalse(l.reaches(200f, 400f - 120f))
    }

    @Test fun densityScalesEveryDistance() {
        val l = Fan(2f).open(400f, 800f, 4, 800f, 1600f)
        l.slots.forEach { assertEquals(184f, hypot(it.x - 400f, it.y - 800f), 0.02f) }
        assertEquals(-1, l.aim(400f + 40f, 800f)) // 20 dp
    }

    private fun assertSafe(slots: List<Fan.Slot>, w: Float = 400f, h: Float = 800f) = slots.forEach {
        assertTrue("${it.x},${it.y}", it.x >= 34f && it.x <= w - 34f && it.y >= 24f && it.y <= h - 38f)
    }

    @Test fun anAngleDifferenceIsAlwaysTheShortWayRound() {
        // At the right edge the fan opens to the left, its middle disc at +/-180 degrees: aiming just across the seam still reaches it.
        val l = open(395f, 400f, 3)
        assertEquals(PI.toFloat(), l.slots[1].angle, 1e-4f)
        assertEquals(1, l.aim(l.x - 100f, l.y - 0.01f))
        assertEquals(1, l.aim(l.x - 100f, l.y + 0.01f))
    }

    @Test fun thePenFansDiscsAreTheFourToolsAndTheMiddleIsTheDefaultPen() {
        assertEquals(FanTool.HIGHLIGHTER, fanTool(0))
        assertEquals(FanTool.ERASER, fanTool(1))
        assertEquals(FanTool.LASSO, fanTool(2))
        assertEquals(FanTool.AI_LASSO, fanTool(3))
        assertEquals(FanTool.TYPE, fanTool(4))
        assertEquals(FanTool.PEN, fanTool(-1))
        // A tap of the button (no move) and letting go in the middle both land on the default pen.
        val l = open(200f, 400f, FAN_TOOLS.size)
        assertEquals(FanTool.PEN, fanTool(l.aim(205f, 395f)))
    }

    @Test fun theSystemBarsShrinkTheSafeArea() {
        assertTrue(open(200f, 150f, 4).slots.all { it.y < 150f }) // clear of the top: opens up
        val l = fan.open(200f, 150f, 4, 400f, 800f, Insets.of(0, 100, 0, 0))
        assertTrue(l.slots.all { it.y >= 100f + Fan.TOP_DP })
    }
}
