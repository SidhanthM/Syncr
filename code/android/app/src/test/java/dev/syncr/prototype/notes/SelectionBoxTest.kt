package dev.syncr.prototype.notes

import dev.syncr.core.Affine
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SelectionBoxTest {
    private val rect = Bounds(100f, 100f, 300f, 200f)
    private val offset = 56f

    private fun apply(g: Affine, p: Pt) = transformedPoint(p.first, p.second, g)

    @Test fun handlesAreAtTheCornersTheEdgeMidpointsAndAboveTheTopEdge() {
        assertEquals(100f to 100f, SelectionBox.point(rect, BoxHandle.TOP_LEFT, offset))
        assertEquals(300f to 200f, SelectionBox.point(rect, BoxHandle.BOTTOM_RIGHT, offset))
        assertEquals(200f to 100f, SelectionBox.point(rect, BoxHandle.TOP, offset))
        assertEquals(300f to 150f, SelectionBox.point(rect, BoxHandle.RIGHT, offset))
        assertEquals(200f to 44f, SelectionBox.point(rect, BoxHandle.ROTATE, offset))
    }

    @Test fun hitTestingPicksTheHandleThenTheInsideThenNothing() {
        assertEquals(BoxHandle.TOP_LEFT, SelectionBox.hit(rect, 105f, 95f, 20f, offset))
        assertEquals(BoxHandle.RIGHT, SelectionBox.hit(rect, 296f, 150f, 20f, offset))
        assertEquals(BoxHandle.ROTATE, SelectionBox.hit(rect, 210f, 50f, 20f, offset))
        assertEquals(BoxHandle.MOVE, SelectionBox.hit(rect, 150f, 140f, 20f, offset))
        assertNull(SelectionBox.hit(rect, 500f, 500f, 20f, offset))
        assertNull(SelectionBox.hit(rect, 200f, 300f, 20f, offset))
    }

    @Test fun aCornerWinsATieAgainstAnEdgeOnATinyBox() {
        val tiny = Bounds(0f, 0f, 10f, 10f)
        assertEquals(BoxHandle.TOP_LEFT, SelectionBox.hit(tiny, 1f, 1f, 20f, 28f))
    }

    @Test fun aMoveIsATranslation() {
        assertEquals(translation(30.0, -10.0), SelectionBox.gesture(rect, BoxHandle.MOVE, 150f to 150f, 180f to 140f).affine)
    }

    @Test fun aCornerScalesUniformlyAboutTheOppositeCornerAndIsClamped() {
        val g = SelectionBox.gesture(rect, BoxHandle.BOTTOM_RIGHT, 300f to 200f, 500f to 300f).affine // doubles the diagonal
        assertEquals(100f to 100f, apply(g, 100f to 100f))
        assertEquals(500f to 300f, apply(g, 300f to 200f))
        val small = SelectionBox.gesture(rect, BoxHandle.BOTTOM_RIGHT, 300f to 200f, 90f to 90f).affine
        assertEquals(0.1, small.a, 1e-6)
        val big = SelectionBox.gesture(rect, BoxHandle.TOP_LEFT, 100f to 100f, -9000f to -9000f).affine
        assertEquals(20.0, big.a, 1e-6)
    }

    @Test fun anEdgeStretchesOneAxisAboutTheOppositeEdge() {
        val right = SelectionBox.gesture(rect, BoxHandle.RIGHT, 300f to 150f, 500f to 170f).affine
        assertEquals(2.0, right.a, 1e-9); assertEquals(1.0, right.d, 1e-9)
        assertEquals(100f to 123f, apply(right, 100f to 123f))
        val top = SelectionBox.gesture(rect, BoxHandle.TOP, 200f to 100f, 210f to 0f).affine
        assertEquals(2.0, top.d, 1e-9); assertEquals(1.0, top.a, 1e-9)
        assertEquals(150f to 200f, apply(top, 150f to 200f)) // the bottom edge stays
        assertEquals(0.1, SelectionBox.gesture(rect, BoxHandle.LEFT, 100f to 150f, 400f to 150f).affine.a, 1e-6)
    }

    @Test fun rotationTurnsAboutTheCentre() {
        val centre = 200f to 150f
        // A quarter turn: from straight above to the right of the centre.
        val g = SelectionBox.gesture(rect, BoxHandle.ROTATE, 200f to 44f, 400f to 150f)
        assertTrue(g.snapped)
        val (x, y) = apply(g.affine, 200f to 100f) // 50 above the centre goes to 50 right of it
        assertEquals(250f, x, 1e-3f); assertEquals(150f, y, 1e-3f)
        assertEquals(centre, apply(g.affine, centre).let { it.first.round() to it.second.round() })
    }

    @Test fun rotationSnapsToMultiplesOf45WithinFourDegrees() {
        fun deg(d: Double) = Math.toRadians(d)
        assertEquals(deg(45.0), SelectionBox.snapAngle(deg(48.9)).first, 1e-9)
        assertTrue(SelectionBox.snapAngle(deg(48.9)).second)
        assertEquals(deg(51.0), SelectionBox.snapAngle(deg(51.0)).first, 1e-9)
        assertFalse(SelectionBox.snapAngle(deg(51.0)).second)
        assertEquals(deg(0.0), SelectionBox.snapAngle(deg(-3.5)).first, 1e-9)
        assertEquals(deg(-90.0), SelectionBox.snapAngle(deg(-93.9)).first, 1e-9)
        assertFalse(SelectionBox.snapAngle(deg(20.0)).second)
    }

    @Test fun anyGestureIsOneAffineThatCarriesTheBoxToItsQuad() {
        val g = SelectionBox.gesture(rect, BoxHandle.BOTTOM_RIGHT, 300f to 200f, 500f to 300f).affine
        val quad = SelectionBox.quad(rect, g)
        assertEquals(100f to 100f, quad[0]); assertEquals(500f to 300f, quad[2])
        // Composing a move after a turn is the single affine the committed command carries.
        val turn = SelectionBox.rotateAbout(Math.PI / 2, 200.0, 150.0)
        val both = compose(translation(10.0, 0.0), turn)
        val (x, y) = apply(both, 200f to 100f)
        assertEquals(260f, x, 1e-3f); assertEquals(150f, y, 1e-3f)
    }

    @Test fun thePillSitsAboveTheBoxCentredAndStaysOnScreen() {
        val screen = Bounds(0f, 0f, 1000f, 2000f)
        val box = Bounds(400f, 600f, 600f, 800f)
        assertEquals((500f - 150f) to (600f - 8f - 50f), PillPlacement.place(box, 300f, 50f, screen, 8f, 8f))
        // Near the left edge the pill is held inside the margin.
        assertEquals(8f, PillPlacement.place(Bounds(0f, 600f, 40f, 800f), 300f, 50f, screen, 8f, 8f).first, 0f)
        assertEquals(1000f - 8f - 300f, PillPlacement.place(Bounds(960f, 600f, 1000f, 800f), 300f, 50f, screen, 8f, 8f).first, 0f)
    }

    @Test fun thePillGoesBelowWhenThereIsNoRoomAboveAndInsideWhenNeitherFits() {
        val screen = Bounds(0f, 0f, 1000f, 2000f)
        val high = Bounds(400f, 20f, 600f, 300f)
        assertEquals(300f + 8f, PillPlacement.place(high, 300f, 50f, screen, 8f, 8f).second, 0f)
        val whole = Bounds(0f, 0f, 1000f, 2000f)
        val inside = PillPlacement.place(whole, 300f, 50f, screen, 8f, 8f)
        assertEquals(8f, inside.second, 0f) // inside its top edge
    }

    @Test fun theTurnHandleKeepsTheRoomAboveTheBoxClearOfThePill() {
        val screen = Bounds(0f, 0f, 1000f, 2000f)
        val box = Bounds(400f, 600f, 600f, 800f)
        // 41 above the top edge (28 for the handle, 5 for its radius, 8 gap), 8 below the bottom edge.
        assertEquals(600f - 41f - 50f, PillPlacement.place(box, 300f, 50f, screen, 8f, 8f, 41f).second, 0f)
        val high = Bounds(400f, 60f, 600f, 300f)
        assertEquals(300f + 8f, PillPlacement.place(high, 300f, 50f, screen, 8f, 8f, 41f).second, 0f)
    }

    @Test fun thePastePillIsCentredOnTheTapAndKeptOnScreen() {
        val screen = Bounds(0f, 0f, 1000f, 2000f)
        assertEquals(350f to 975f, PillPlacement.pasteAt(500f to 1000f, 300f, 50f, screen, 8f))
        assertEquals(8f to 8f, PillPlacement.pasteAt(0f to 0f, 300f, 50f, screen, 8f))
    }

    @Test fun theGrainTileSetsFourPercentOfItsCellsEachOnce() {
        val values = (0 until 16).flatMap { y -> (0 until 16).map { x -> dev.syncr.prototype.notes.SelectionPaint.bayer16(x, y) } }
        assertEquals((0 until 256).toList(), values.sorted())
        assertEquals(10, values.count { it < dev.syncr.prototype.notes.SelectionPaint.GRAIN_CELLS })
    }

    private fun Float.round() = Math.round(this * 10f) / 10f
}

class SelectionOutlineTest {
    @Test fun theBoxOutlineIsSeveralDashesAlongEverySideAndTheSameEveryTime() {
        val a = SelectionPaint.dashedBox(1300f, 400f, 3f)
        val b = SelectionPaint.dashedBox(1300f, 400f, 3f)
        assertTrue(a.size > 40)
        assertEquals(a.size, b.size)
        assertEquals(a.map { it.length }, b.map { it.length })
        // Every strand stays near the box (the flick past a dash end is a few units).
        val stray = 40f
        a.forEach { s -> for (i in 0 until s.count) { val x = s.xyh[i * 3]; val y = s.xyh[i * 3 + 1]
            assertTrue(x in -stray..1300f + stray && y in -stray..400f + stray) } }
        // A small box still gets a line on each side.
        assertTrue(SelectionPaint.dashedBox(60f, 40f, 3f).isNotEmpty())
    }
}
