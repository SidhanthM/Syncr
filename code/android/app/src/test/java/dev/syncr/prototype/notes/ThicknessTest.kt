package dev.syncr.prototype.notes

import dev.syncr.core.Brush
import dev.syncr.core.BrushFamily
import dev.syncr.core.BrushSize
import dev.syncr.core.InkColour
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** Flow R1.7: the thickness slider's scale mapping, and R1.9's single-ink summary. */
class ThicknessTest {
    @Test fun theSliderRunsFromAQuarterToFourTimesWithOneInTheMiddleByRatio() {
        assertEquals(0.25f, Thickness.factor(0f), 1e-5f)
        assertEquals(1f, Thickness.factor(0.5f), 1e-5f)
        assertEquals(4f, Thickness.factor(1f), 1e-5f)
        assertEquals(0.5f, Thickness.factor(0.25f), 1e-5f) // equal steps multiply by the same ratio
        assertEquals(2f, Thickness.factor(0.75f), 1e-5f)
        assertEquals(0.25f, Thickness.factor(-3f), 1e-5f); assertEquals(4f, Thickness.factor(9f), 1e-5f)
    }
    @Test fun positionIsTheInverseOfFactor() {
        for (t in listOf(0f, 0.1f, 0.5f, 0.9f, 1f)) assertEquals(t, Thickness.position(Thickness.factor(t)), 1e-4f)
    }
    @Test fun theScaledWidthPicksTheNearestOfTheThreeBrushSizesByRatio() {
        assertEquals(BrushSize.MEDIUM, Thickness.sizeFor(BrushSize.MEDIUM, 1f))
        assertEquals(BrushSize.LARGE, Thickness.sizeFor(BrushSize.MEDIUM, 2f))
        assertEquals(BrushSize.LARGE, Thickness.sizeFor(BrushSize.MEDIUM, 4f))
        assertEquals(BrushSize.SMALL, Thickness.sizeFor(BrushSize.MEDIUM, 0.5f))
        assertEquals(BrushSize.SMALL, Thickness.sizeFor(BrushSize.MEDIUM, 0.25f))
        assertEquals(BrushSize.SMALL, Thickness.sizeFor(BrushSize.LARGE, 0.25f)) // 8 x 0.25 = 2
        assertEquals(BrushSize.MEDIUM, Thickness.sizeFor(BrushSize.SMALL, 2f))
        assertEquals(BrushSize.LARGE, Thickness.sizeFor(BrushSize.SMALL, 4f))
        assertEquals(BrushSize.SMALL, Thickness.sizeFor(BrushSize.SMALL, 1.2f))
    }
    @Test fun theScaleChangeTouchesOnlyTheSize() {
        val b = Brush(BrushFamily.PEN, BrushSize.MEDIUM, InkColour.RED)
        assertEquals(b.copy(size = BrushSize.LARGE), StyleRules.brush(b, StyleChange.Scale(2f)))
        assertEquals(b, StyleRules.brush(b, StyleChange.Scale(1f)))
    }
    @Test fun theSelectionsInkIsOneColourOrMixed() {
        val strokes = listOf(CanvasFixtures.stroke("a", brush = CanvasFixtures.pen.copy(colour = InkColour.RED)),
            CanvasFixtures.stroke("b", brush = CanvasFixtures.pen.copy(colour = InkColour.RED)), CanvasFixtures.stroke("c"))
        val samples = mapOf("a" to CanvasFixtures.line(10f to 10f, 20f to 20f), "b" to CanvasFixtures.line(30f to 30f, 40f to 40f), "c" to CanvasFixtures.line(50f to 50f, 60f to 60f))
        val scene = CanvasFixtures.scene(CanvasFixtures.state(strokes, samples))
        val selection = CanvasSelection(scene, 1f, 10f, { true }, {})
        selection.selectLasso(listOf(0f to 0f, 45f to 0f, 45f to 45f, 0f to 45f))
        assertEquals(InkColour.RED, selection.ink!!.colour)
        selection.selectLasso(listOf(0f to 0f, 100f to 0f, 100f to 100f, 0f to 100f))
        assertNull(selection.ink)
    }
}
