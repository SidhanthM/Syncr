package dev.syncr.prototype.tablet

import dev.syncr.prototype.link.CanvasRect
import dev.syncr.prototype.link.FrameMapping
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** One coordinate space: the pad stands for one rectangle of the note's canvas, in its own shape, and the pen maps through it. */
class PadMappingTest {
    private val pad = PadRect(0.0, 0.0, 2000.0, 1000.0)
    private val wide = CanvasRect(1000.0, 500.0, 3200.0, 1000.0)
    private val tall = CanvasRect(-200.0, 100.0, 800.0, 2400.0)
    private val sixteenTen = CanvasRect(0.0, 40.0, 1600.0, 1000.0)

    @Test fun wholeViewIsCentredInItsOwnShapeAtOneScale() {
        for (rect in listOf(wide, tall, sixteenTen)) {
            val a = padMapper(pad, rect, local = false).activeArea
            assertEquals("shape of $rect", rect.w / rect.h, a.width / a.height, 1e-9)
            assertEquals("centred", (pad.width - a.width) / 2, a.left, 1e-9)
            assertEquals((pad.height - a.height) / 2, a.top, 1e-9)
            assertEquals("as large as fits", true, a.width >= pad.width - 1e-9 || a.height >= pad.height - 1e-9)
        }
    }

    @Test fun localFillsThePadWhenTheFrameHasThePadsShape() {
        val frame = CanvasRect(900.0, 700.0, 1600.0, 800.0)
        assertEquals(pad, padMapper(pad, frame, local = true).activeArea)
    }

    @Test fun penMapsThroughTheRectangleAndClampsToItsEdge() {
        for (rect in listOf(wide, tall, sixteenTen)) {
            val a = padMapper(pad, rect, local = false).activeArea
            assertEquals(Pair((rect.x + rect.w / 2).toFloat(), (rect.y + rect.h / 2).toFloat()), FrameMapping.toCanvas(a, rect, a.left + a.width / 2, a.top + a.height / 2))
            assertEquals(Pair(rect.x.toFloat(), rect.y.toFloat()), FrameMapping.toCanvas(a, rect, a.left, a.top))
            // On the pad but outside the area (the letterbox), or off the pad: held at the edge.
            assertEquals(Pair(rect.x.toFloat(), (rect.y + rect.h).toFloat()), FrameMapping.toCanvas(a, rect, -50.0, 9_000.0))
        }
    }

    @Test fun withNoRectangleTheAreaIsThePad() {
        assertEquals(pad, padMapper(pad, null, local = false).activeArea)
    }

    @Test fun anotherShapeThanTheMapperWasMadeForRemaps() {
        val built = 1600.0 / 1000.0
        assertFalse(needsRemap(built, CanvasRect(0.0, 0.0, 1600.0, 1000.0)))
        assertFalse("scrolled and zoomed, same shape", needsRemap(built, CanvasRect(40.0, 90.0, 800.0, 500.0)))
        assertTrue(needsRemap(built, CanvasRect(0.0, 0.0, 1300.0, 1000.0)))
        assertTrue(needsRemap(built, null))
        assertTrue(needsRemap(null, CanvasRect(0.0, 0.0, 1600.0, 1000.0)))
        assertFalse(needsRemap(null, null))
    }
}
