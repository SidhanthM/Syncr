package dev.syncr.prototype.stipple

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Brand-handwritten M1: the soft front's maths (the design page's `softFront()`). */
class SoftFrontTest {
    private val w = 200f; private val h = 360f
    private val fronts = listOf(Front.Down, Front.Writing, Front.From(0.5f, 0.5f), Front.From(1f, 0f), Front.From(0f, 0.3f))

    @Test fun nothingShowsAtTheStartAndEverythingAtTheEnd() {
        for (f in fronts) for (y in listOf(0f, 100f, 359f)) for (x in listOf(0f, 100f, 199f)) {
            assertEquals("$f at ($x, $y) before", 0f, SoftFront.alphaAt(f, w, h, x, y, 0f), 0f)
            assertEquals("$f at ($x, $y) after", 1f, SoftFront.alphaAt(f, w, h, x, y, 1f), 0f)
        }
    }

    @Test fun behindTheFrontIsWholeAndTheLastQuarterFadesToNothing() {
        // 100 away at progress p: the front is at 1.3 p far.
        val axis = SoftFront.axis(Front.From(0f, 0f), w, h)
        val at = axis.front(0.5f)
        assertEquals(1f, SoftFront.alpha(at * 0.77f, at), 1e-4f)
        assertEquals(1f, SoftFront.alpha(0f, at), 0f)
        assertEquals(0.5f, SoftFront.alpha(at * (1f - SoftFront.SOFT / 2), at), 1e-4f)
        assertEquals(0f, SoftFront.alpha(at, at), 0f)
        assertEquals(0f, SoftFront.alpha(at * 2, at), 0f)
    }

    @Test fun theSoftEdgeIsAShareOfTheDistanceTravelled() {
        // The page's radial-gradient: opaque to 0.77 of the radius, clear at the radius.
        val early = SoftFront.axis(Front.Down, w, h).front(0.2f); val late = SoftFront.axis(Front.Down, w, h).front(0.8f)
        assertEquals(early * 0.77f, early - SoftFront.SOFT * early, 1e-3f)
        assertTrue("the band grows as the front travels", SoftFront.SOFT * late > SoftFront.SOFT * early)
    }

    @Test fun aFrontOnlyGrows() {
        for (f in fronts) for (y in listOf(0f, 180f, 359f)) for (x in listOf(0f, 100f, 199f)) {
            var before = 0f
            for (k in 0..20) {
                val a = SoftFront.alphaAt(f, w, h, x, y, k / 20f)
                assertTrue("$f ($x, $y) at $k", a >= before); before = a
            }
        }
    }

    @Test fun aFrontFromAPointReachesNearThingsBeforeFarOnes() {
        val f = Front.From(0.25f, 0.25f)
        assertTrue(SoftFront.alphaAt(f, w, h, 50f, 90f, 0.2f) > SoftFront.alphaAt(f, w, h, 190f, 350f, 0.2f))
        assertEquals(1f, SoftFront.alphaAt(f, w, h, 50f, 90f, 0.5f), 0f)
    }

    @Test fun downTravelsDownAndWritingLeftToRightAndSlightlyDown() {
        assertTrue(SoftFront.alphaAt(Front.Down, w, h, 100f, 20f, 0.3f) > SoftFront.alphaAt(Front.Down, w, h, 100f, 300f, 0.3f))
        assertEquals(SoftFront.alphaAt(Front.Down, w, h, 3f, 100f, 0.3f), SoftFront.alphaAt(Front.Down, w, h, 190f, 100f, 0.3f), 0f)
        val axis = SoftFront.axis(Front.Writing, w, h)
        assertTrue(axis.reach(0f, 0f) < axis.reach(199f, 0f))
        assertEquals(0.35f, (axis.reach(0f, 20f) - axis.reach(0f, 0f)) / (axis.reach(20f, 0f) - axis.reach(0f, 0f)), 1e-4f)
        assertEquals(w + 0.35f * h, axis.far, 1e-3f)
    }

    @Test fun aLinearGradientPlacesAPointWhereTheFrontDoes() {
        for (f in listOf(Front.Down, Front.Writing)) {
            val axis = SoftFront.axis(f, w, h); val at = axis.front(0.6f)
            val (ex, ey) = axis.gradientEnd(at)
            for ((x, y) in listOf(10f to 20f, 150f to 300f, 199f to 0f)) {
                val along = (x * ex + y * ey) / (ex * ex + ey * ey)
                assertEquals("$f ($x, $y)", axis.reach(x, y) / at, along, 1e-4f)
            }
        }
    }
}
