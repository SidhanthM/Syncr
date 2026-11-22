package dev.syncr.prototype.stipple

import dev.syncr.prototype.ui.PenOutline
import dev.syncr.prototype.ui.PenStrand
import org.junit.Assert.*
import org.junit.Test

/** Flow-v1 A.5: feathered strands are deterministic, stay near their line, and come longest first. */
class StrandsTest {
    private fun same(a: List<PenStrand>, b: List<PenStrand>) {
        assertEquals(a.size, b.size)
        a.zip(b).forEach { (x, y) -> assertEquals(x.length, y.length, 0f); assertArrayEquals(x.xyh, y.xyh, 0f) }
    }

    private fun bounds(strands: List<PenStrand>): FloatArray {
        var x0 = Float.MAX_VALUE; var y0 = Float.MAX_VALUE; var x1 = -Float.MAX_VALUE; var y1 = -Float.MAX_VALUE
        strands.forEach { s ->
            val o = PenOutline(s)
            for (e in listOf(o.left, o.right)) for (i in 0 until o.count) {
                x0 = minOf(x0, e[i * 2]); x1 = maxOf(x1, e[i * 2]); y0 = minOf(y0, e[i * 2 + 1]); y1 = maxOf(y1, e[i * 2 + 1])
            }
        }
        return floatArrayOf(x0, y0, x1, y1)
    }

    private val margin = Strands.STRAY_GRID * Strands.DEFAULT.unit

    @Test fun theSameIdGivesTheSameStrands() {
        val seed = Strands.seedOf("note-42")
        same(Strands.roundedRect(0f, 0f, 160f, 200f, 8f, seed), Strands.roundedRect(0f, 0f, 160f, 200f, 8f, seed))
        same(Strands.rule(0f, 4f, 300f, seed), Strands.rule(0f, 4f, 300f, seed))
        val path = Strands.rectPath(0f, 0f, 100f, 60f)
        same(Strands.dashes(path, 14f, 8f, seed), Strands.dashes(path, 14f, 8f, seed))
    }

    @Test fun differentIdsLookDifferent() {
        val a = Strands.rule(0f, 0f, 200f, Strands.seedOf("a")); val b = Strands.rule(0f, 0f, 200f, Strands.seedOf("b"))
        assertFalse(a.first().xyh.contentEquals(b.first().xyh))
    }

    @Test fun aRuleStaysNearItsLineAndFlicksPastItsEnds() {
        val s = Strands.rule(10f, 50f, 310f, Strands.seedOf("rule"))
        assertTrue(s.size in 2..3)
        val b = bounds(s)
        assertTrue("left ${b[0]}", b[0] >= 10f - margin && b[0] <= 10f + 1f)
        assertTrue("right ${b[2]}", b[2] <= 310f + margin && b[2] >= 310f - 1f)
        assertTrue("y ${b[1]}..${b[3]}", b[1] >= 50f - margin && b[3] <= 50f + margin)
    }

    @Test fun aRoundedRectStaysInsideItsBoundsPlusTheOvershoot() {
        val b = bounds(Strands.roundedRect(20f, 30f, 150f, 190f, 10f, Strands.seedOf("card")))
        assertTrue(b[0] >= 20f - margin && b[1] >= 30f - margin && b[2] <= 170f + margin && b[3] <= 220f + margin)
        assertTrue(b[0] <= 21f && b[1] <= 31f && b[2] >= 169f && b[3] >= 219f)
    }

    @Test fun dashesAreSeveralAndStayOnThePath() {
        val d = Strands.dashes(Strands.rectPath(0f, 0f, 120f, 80f), 14f, 8f, Strands.seedOf("lasso"))
        assertTrue(d.size > 8)
        val b = bounds(d)
        assertTrue(b[0] >= -margin && b[1] >= -margin && b[2] <= 120f + margin && b[3] <= 80f + margin)
    }

    @Test fun strandsComeLongestFirstAndAreWholeTriples() {
        val s = Strands.roundedRect(0f, 0f, 150f, 190f, 10f, Strands.seedOf("order"))
        for (i in 1 until s.size) assertTrue(s[i - 1].length >= s[i].length - 0.07f)
        s.forEach { assertEquals(0, it.xyh.size % 3); assertTrue(it.count >= 3); assertTrue(it.length > 0f) }
    }

    @Test fun halfWidthsAreThinAndTaperAtBothEnds() {
        Strands.rule(0f, 0f, 200f, Strands.seedOf("w")).forEach { s ->
            val h = s.xyh
            for (i in 0 until s.count) assertTrue(h[i * 3 + 2] in 0.02f..1.2f)
            assertTrue(h[2] < h[(s.count / 2) * 3 + 2]); assertTrue(h[(s.count - 1) * 3 + 2] < h[(s.count / 2) * 3 + 2])
        }
    }

    @Test fun theSeedIsStable() { assertEquals(Strands.seedOf("x"), Strands.seedOf("x")); assertNotEquals(Strands.seedOf("x"), Strands.seedOf("y")) }
}
