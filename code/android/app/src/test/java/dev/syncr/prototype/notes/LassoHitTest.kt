package dev.syncr.prototype.notes

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test
import kotlin.math.cos
import kotlin.math.sin

class LassoHitTest {
    /** A concave, many-pointed star: the shape a scribbled lasso makes hard. */
    private val star: List<Pt> = (0 until 240).map { i ->
        val a = i * 2 * Math.PI / 240
        val r = if (i % 2 == 0) 300.0 else 140.0 + 40 * sin(a * 7)
        (500 + r * cos(a)).toFloat() to (400 + r * sin(a)).toFloat()
    }

    @Test fun answersExactlyAsRayCastingDoes() {
        val hit = LassoHit(star)
        var y = 80f
        while (y <= 720f) {
            var x = 180f
            while (x <= 820f) {
                assertEquals("($x, $y)", pointInPolygon(x, y, star), hit.contains(x, y))
                x += 3.7f
            }
            y += 3.3f
        }
    }

    @Test fun fewerThanThreePointsEnclosesNothing() {
        assertFalse(LassoHit(listOf(0f to 0f, 10f to 10f)).contains(5f, 5f))
    }
}
