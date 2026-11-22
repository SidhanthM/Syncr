package dev.syncr.prototype.stipple

import dev.syncr.prototype.ui.theme.Motion
import org.junit.Assert.*
import org.junit.Test

class StippleTest {
    /** The Mac's `Dither.threshold(x, y)` values, from `code/mac/Sources/SyncrMac/Dither.swift` (a 4 x 4 Bayer, plus a half step, over 16). */
    private val mac = listOf(
        0, 8, 2, 10,
        12, 4, 14, 6,
        3, 11, 1, 9,
        15, 7, 13, 5,
    ).map { (it + 0.5) / 16 }

    @Test fun thresholdsEqualTheMacs() {
        for (y in 0 until 4) for (x in 0 until 4) assertEquals("($x,$y)", mac[y * 4 + x], Stipple.threshold(x, y), 0.0)
    }

    @Test fun thePatternRepeatsEveryFourCells() {
        for (y in 0 until 12) for (x in 0 until 12) assertEquals(Stipple.threshold(x % 4, y % 4), Stipple.threshold(x, y), 0.0)
    }

    @Test fun everyThresholdIsUsedOnceAndStaysInsideZeroToOne() {
        val all = (0 until 16).map { Stipple.threshold(it % 4, it / 4) }
        assertEquals(16, all.toSet().size)
        assertTrue(all.all { it > 0.0 && it < 1.0 })
    }

    @Test fun aDissolveRunsFromNothingToEverythingFromTheTopDown() {
        val c = 12; val r = 20
        assertTrue(Stipple.mask(c, r, 0).none { it })
        assertTrue(Stipple.mask(c, r, Motion.STIPPLE_FRAMES).all { it })
        val half = Stipple.mask(c, r, Motion.STIPPLE_FRAMES / 2)
        val top = (0 until c * 4).count { half[it] }; val bottom = (c * (r - 4) until c * r).count { half[it] }
        assertTrue("top rows show before bottom rows: $top vs $bottom", top > bottom)
        // Cells only ever appear: each step shows everything the one before showed.
        for (k in 1..Motion.STIPPLE_FRAMES) {
            val before = Stipple.mask(c, r, k - 1); val after = Stipple.mask(c, r, k)
            for (i in before.indices) if (before[i]) assertTrue(after[i])
        }
    }

    @Test fun leavingIsTheSameFramesBackwardsInTwoThirdsOfTheTime() {
        assertEquals(Motion.REVEAL_MS * 2 / 3, Motion.LEAVE_MS)
        for (k in 0..10) {
            val p = k / 10f
            assertEquals(Stipple.frame(1f - p), Stipple.frame(p, leaving = true))
        }
        assertEquals(Motion.STIPPLE_FRAMES, Stipple.frame(0f, leaving = true))
        assertEquals(0, Stipple.frame(1f, leaving = true))
    }

    @Test fun aCellIsAboutThreeDpWhateverTheZoom() {
        // 3 dp at density 3.5 is 10.5 px; at 0.5 px per canvas unit that is 21 units, at 2 px per unit 5.25.
        assertEquals(21f, Stipple.cellUnits(0.5f, 3.5f), 0.01f)
        assertEquals(5.25f, Stipple.cellUnits(2f, 3.5f), 0.01f)
        assertEquals(64f, Stipple.cellUnits(0.001f, 3.5f), 0f)
    }

    @Test fun theWaitingBandIsDensestAtItsMiddleAndLoops() {
        assertTrue(Stipple.band(0.5) > Stipple.band(0.2))
        assertEquals(Stipple.band(0.3), Stipple.band(1.3), 1e-9)
        assertEquals(0.0, Stipple.band(0.0), 1e-9)
    }
}

/** Flow-v1 A.5: the front's maths. */
class FrontTest {
    private val cols = 40; private val rows = 60

    @Test fun downIsTheOldBehaviour() {
        for (y in 0 until rows step 7) for (x in 0 until cols step 5)
            assertEquals(Stipple.arrival(x, y, rows), Stipple.arrival(x, y, cols, rows, Front.Down), 1e-12)
        assertArrayEquals(Stipple.mask(cols, rows, 6), Stipple.mask(cols, rows, 6, Front.Down))
    }

    @Test fun everyFrontStartsEmptyAndEndsFull() {
        for (f in listOf(Front.Down, Front.Writing, Front.From(0.5f, 0.5f), Front.From(1f, 0f))) {
            assertTrue("$f empty at 0", Stipple.mask(cols, rows, 0, f).none { it })
            assertTrue("$f full at end", Stipple.mask(cols, rows, Motion.STIPPLE_FRAMES, f).all { it })
        }
    }

    @Test fun aFrontFromAPointReachesNearCellsBeforeFarOnes() {
        val f = Front.From(0.25f, 0.25f)
        assertTrue(Stipple.reach(10, 15, cols, rows, f) < 0.05)
        assertTrue(Stipple.reach(39, 59, cols, rows, f) > 0.95)
        assertTrue(Stipple.reach(12, 15, cols, rows, f) < Stipple.reach(30, 40, cols, rows, f))
    }

    @Test fun aFrontOnlyGrows() {
        for (f in listOf(Front.Down, Front.Writing, Front.From(0.3f, 0.7f))) {
            var before = 0
            for (k in 0..Motion.STIPPLE_FRAMES) {
                val shown = Stipple.mask(cols, rows, k, f).count { it }
                assertTrue(shown >= before); before = shown
            }
        }
    }

    @Test fun writingTravelsLeftToRightAndSlightlyDown() {
        assertTrue(Stipple.reach(0, 0, cols, rows, Front.Writing) < Stipple.reach(39, 0, cols, rows, Front.Writing))
        val right = Stipple.reach(20, 0, cols, rows, Front.Writing) - Stipple.reach(0, 0, cols, rows, Front.Writing)
        val down = Stipple.reach(0, 20, cols, rows, Front.Writing) - Stipple.reach(0, 0, cols, rows, Front.Writing)
        assertEquals(0.35, down / right, 0.001)
    }

    @Test fun aGrainPatchNeverPassesItsDensity() {
        val full = Stipple.mask(cols, rows, Motion.STIPPLE_FRAMES, Front.From(0.5f, 0.5f), 0.14)
        val share = full.count { it }.toDouble() / full.size
        assertTrue("share $share", share in 0.10..0.18)
    }

    @Test fun anOriginIsRoundedToEighthsForCaching() {
        assertEquals(Front.From(0.5f, 0.5f).key, Front.From(0.52f, 0.49f).key)
        assertNotEquals(Front.From(0.1f, 0.5f).key, Front.From(0.9f, 0.5f).key)
        assertNotEquals(Front.Down.key, Front.Writing.key)
    }

    @Test fun anEdgeBreaksUpIntoGrainAndTheMiddleIsWhole() {
        val cols = 50; val rows = 60
        for (y in 10 until rows - 10) for (x in 10 until cols - 10) assertTrue(Stipple.edgeShown(x, y, cols, rows))
        var corner = 0; var next = 0
        for (y in 0 until rows) for (x in 0 until cols) {
            val d = minOf(minOf(x, cols - 1 - x), minOf(y, rows - 1 - y))
            if (d == 0 && Stipple.edgeShown(x, y, cols, rows)) corner++
            if (d == 3 && Stipple.edgeShown(x, y, cols, rows)) next++
        }
        assertTrue("the border row is nearly bare, $corner", corner < 40)
        assertTrue("grain thickens inward", next > corner)
    }
}
