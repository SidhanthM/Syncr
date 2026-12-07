package dev.syncr.prototype.stipple

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Brand-handwritten M2: the sonar grid's values (the design page's `sonarDots()`), in dp. */
class SonarTest {
    private val band = Sonar.BAND_DP; private val diag = 100f

    @Test fun theRippleCrossesTheDiagonalInThreeHundredTwentyMilliseconds() {
        assertEquals(0f, Sonar.ripple(0f, diag), 0f)
        assertEquals(diag, Sonar.ripple(Sonar.CROSS_MS.toFloat(), diag), 1e-3f)
        assertEquals(diag / 2, Sonar.ripple(Sonar.CROSS_MS / 2f, diag), 1e-3f)
    }

    @Test fun aDotUnderTheRippleIsAtFullStrengthAndFadesToEitherSide() {
        assertEquals(1f, Sonar.value(50f, 50f, 0f, diag, band), 1e-6f)
        assertEquals(Math.exp(-1.0).toFloat(), Sonar.value(50f + band, 50f, 0f, diag, band), 1e-6f)
        assertEquals(Sonar.value(50f - 10f, 50f, 0f, diag, band), Sonar.value(50f + 10f, 50f, 0f, diag, band), 1e-6f)
        assertEquals(0f, Sonar.value(50f + 2.5f * band, 50f, 0f, diag, band), 0f)
    }

    @Test fun behindTheRippleDotsSettleLargestUnderTheFinger() {
        val under = Sonar.value(0f, 400f, Sonar.SETTLED, diag, band)
        val near = Sonar.value(20f, 400f, Sonar.SETTLED, diag, band)
        val far = Sonar.value(60f, 400f, Sonar.SETTLED, diag, band)
        assertEquals(Sonar.SETTLED, under, 1e-6f)
        assertTrue("$under > $near > $far", under > near && near > far && far > 0f)
        assertEquals(Sonar.SETTLED * Math.exp(-20.0 / (0.28 * diag)).toFloat(), near, 1e-5f)
    }

    @Test fun aDotTheRippleHasNotReachedIsEmptyAndAWeakDotIsNotDrawn() {
        assertEquals(0f, Sonar.value(90f, 20f, Sonar.SETTLED, diag, band), 0f)
        // 0.8 * exp(-d / 28) = 0.04 at d of about 84: past it, nothing.
        assertEquals(0f, Sonar.value(0.84f * diag + 10f, 1000f, Sonar.SETTLED, diag, band), 0f)
    }

    @Test fun withoutARippleOnlyTheSettledDotsShow() {
        assertEquals(Sonar.value(30f, 400f, Sonar.SETTLED, diag, band), Sonar.value(30f, Float.POSITIVE_INFINITY, Sonar.SETTLED, diag, band), 1e-6f)
        assertTrue(Sonar.value(30f, Float.POSITIVE_INFINITY, Sonar.SETTLED, diag, band) > 0f)
    }

    @Test fun aRingHasNoSettledDots() {
        assertEquals(0f, Sonar.value(10f, 400f, 0f, diag, band), 0f)
        assertEquals(1f, Sonar.value(400f, 400f, 0f, diag, band), 1e-6f)
    }

    @Test fun sizeAndStrengthGrowWithTheValue() {
        assertEquals(0.45f + 1.8f, Sonar.radiusDp(1f), 1e-6f)
        assertEquals(0.45f + 1.8f * Sonar.FLOOR, Sonar.radiusDp(Sonar.FLOOR), 1e-6f)
        assertEquals(0.16f + 0.6f, Sonar.alpha(1f), 1e-6f)
        assertTrue(Sonar.alpha(0.5f) in Sonar.alpha(Sonar.FLOOR)..Sonar.alpha(1f))
    }

    @Test fun theAnimationEndsOnceTheRippleHasPassedTheFarthestDot() {
        val end = Sonar.endMs(diag, band)
        assertTrue(end > Sonar.CROSS_MS)
        assertEquals(0f, Sonar.value(diag, Sonar.ripple(end, diag), 0f, diag, band), 0f)
    }

    /** Every lit dot of a [w] by [h] grid for this ripple, by walking all of it. */
    private fun lit(w: Float, h: Float, ox: Float, oy: Float, ripple: Float, hold: Float): Set<Pair<Float, Float>> {
        val out = HashSet<Pair<Float, Float>>()
        var y = Sonar.PITCH_DP / 2
        while (y < h) {
            var x = Sonar.PITCH_DP / 2
            while (x < w) { if (Sonar.value(Math.hypot((x - ox).toDouble(), (y - oy).toDouble()).toFloat(), ripple, hold, Math.hypot(w.toDouble(), h.toDouble()).toFloat(), band) > 0f) out += x to y; x += Sonar.PITCH_DP }
            y += Sonar.PITCH_DP
        }
        return out
    }

    private fun walked(w: Float, h: Float, ox: Float, oy: Float, inner: Float, outer: Float): Set<Pair<Float, Float>> {
        val out = HashSet<Pair<Float, Float>>()
        Sonar.forEachDot(w, h, Sonar.PITCH_DP, ox, oy, inner, outer) { x, y -> assertTrue("visited twice", out.add(x to y)) }
        return out
    }

    @Test fun theOpeningRingVisitsOnlyTheBandRoundItsRadiusAndEveryDotLitThere() {
        val w = 400f; val h = 860f; val ripple = 300f
        val visited = walked(w, h, 120f, 500f, ripple - 2 * band, ripple + 2 * band)
        val lit = lit(w, h, 120f, 500f, ripple, 0f)
        assertTrue(lit.isNotEmpty())
        assertTrue(visited.containsAll(lit))
        val grid = (w / Sonar.PITCH_DP).toInt() * (h / Sonar.PITCH_DP).toInt()
        assertTrue("${visited.size} of $grid", visited.size < grid / 3)
    }

    @Test fun aPressVisitsTheDiscTheRippleHasReachedAndTheSettledDotsBehindIt() {
        val w = 120f; val h = 150f; val ripple = 40f
        val visited = walked(w, h, 30f, 30f, 0f, ripple + 2 * band)
        val lit = lit(w, h, 30f, 30f, ripple, Sonar.SETTLED)
        assertTrue(visited.containsAll(lit))
        assertTrue(visited.size < lit(w, h, 30f, 30f, Float.POSITIVE_INFINITY, Sonar.SETTLED).size)
    }

    @Test fun noRippleVisitsTheWholeGrid() {
        assertEquals(100, walked(70f, 70f, 10f, 10f, 0f, Float.POSITIVE_INFINITY).size) // 10 by 10 at a 7 pitch
    }
}
