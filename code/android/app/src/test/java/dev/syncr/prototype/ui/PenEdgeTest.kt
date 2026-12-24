package dev.syncr.prototype.ui

import kotlin.math.hypot
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** The button's edge: a whole number of dots, and the pen's line thin at both ends and just past its own start. */
class PenEdgeTest {
    private fun points(loop: FloatArray) = (0 until loop.size / 2).map { loop[it * 2] to loop[it * 2 + 1] }

    @Test fun dotsAreAWholeNumberNearTheirPitch() {
        for (length in listOf(60f, 133.3f, 250f, 901.7f)) {
            val pitch = dotPitch(length)
            val count = length / pitch
            assertEquals(Math.round(count).toFloat(), count, 0.001f)
            assertTrue("pitch $pitch for $length", pitch in 4f..4.8f)
        }
        assertEquals(1f, dotPitch(1f), 0f)  // never no dot, never a division by zero
    }

    @Test fun theLoopStaysInItsBoxAndCloses() {
        for ((w, h) in listOf(96f to 34f, 24f to 24f, 38f to 22f, 300f to 96f)) {
            val loop = points(penLoop(w, h))
            loop.forEach { (x, y) -> assertTrue("($x, $y) outside $w x $h", x in 0f..w && y in 0f..h) }
            assertEquals(loop.first().first, loop.last().first, 0.001f)
            assertEquals(loop.first().second, loop.last().second, 0.001f)
            // No jump the eye would see, so the dots and the line follow one path.
            loop.zipWithNext { a, b -> assertTrue(hypot(b.first - a.first, b.second - a.second) < 1.5f) }
        }
    }

    @Test fun thePensLinePassesItsStartAndIsThinAtBothEnds() {
        val loop = penLoop(96f, 34f, past = 1f)
        val passed = loop[0] - loop[loop.size - 2]
        assertTrue("passes its start by $passed", passed > 0f && passed <= 16f)
        val line = points(penLine(loop))
        val n = loop.size / 2
        assertEquals(2 * n, line.size)
        /** How thick the shape is at point [i] of the loop: its two sides are mirrored in the outline. */
        fun width(i: Int) = hypot(line[i].first - line[2 * n - 1 - i].first, line[i].second - line[2 * n - 1 - i].second)
        assertTrue(width(0) < width(n / 2) / 2)
        assertTrue(width(n - 1) < width(n / 2) / 2)
    }
}
