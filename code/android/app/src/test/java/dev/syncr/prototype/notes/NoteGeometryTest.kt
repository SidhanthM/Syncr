package dev.syncr.prototype.notes

import org.junit.Assert.*
import org.junit.Test

class NoteGeometryTest {
    @Test fun theLegacyColumnClipsInkOnlyAboveItsTop() {
        val clip = OpenPageGeometry(500f).inkClip(10f, 10f)!!
        assertEquals(CanvasRect(Float.NEGATIVE_INFINITY, 0f, Float.POSITIVE_INFINITY, Float.POSITIVE_INFINITY), clip)
        assertEquals(listOf(clip), OpenPageGeometry().paper)
        assertEquals(LegacyPage.WIDTH, OpenPageGeometry().thumbnailWidth); assertEquals(LegacyPage.VIEW_HEIGHT, OpenPageGeometry().thumbnailHeight)
    }
    @Test fun inkInMarginsOffBoundsNewInkButStillReachesInkAlreadyThere() {
        val off = OpenPageGeometry(inkInMargins = false)
        assertEquals(0f..LegacyPage.WIDTH, off.newInkAcross)
        assertEquals(CanvasRect(0f, 0f, 4800f, Float.POSITIVE_INFINITY), off.inkClip(10f, 10f))
        assertEquals(0f, off.clamp(SheetMapping(0.5f, 1e9f, 0f), 1000, 1800).tx, 0f)
        assertEquals(-1400f, off.clamp(SheetMapping(0.5f, -1e9f, 0f), 1000, 1800).tx, 0f)
        val inked = OpenPageGeometry(inkLeft = -3000f, inkRight = 6000f, inkInMargins = false)
        assertEquals(1500f, inked.clamp(SheetMapping(0.5f, 1e9f, 0f), 1000, 1800).tx, 0f)
        assertEquals(-2000f, inked.clamp(SheetMapping(0.5f, -1e9f, 0f), 1000, 1800).tx, 0f)
        assertNull(OpenPageGeometry().newInkAcross); assertNull(CanvasGeometry.newInkAcross)
    }
    @Test fun aClipTurnsIntoPixelsClampedToTheView() {
        val px = canvasClip(SheetMapping(2f, 40f, -100f), CanvasRect(0f, 0f, 100f, 400f), 1000, 1800)
        assertEquals(PxRect(40, 0, 240, 700), px)
        assertEquals(PxRect(0, 0, 1000, 1800), canvasClip(SheetMapping(2f, 40f, -100f), null, 1000, 1800))
    }
    @Test fun theLegacyColumnsClipHasNoBottomOnScreen() {
        val px = canvasClip(SheetMapping(2f, 40f, -100f), OpenPageGeometry().inkClip(0f, 0f), 1000, 1800)
        assertEquals(PxRect(0, 0, 1000, 1800), px)
    }
    @Test fun theLegacyColumnsMarginsAreReachedByPanAndPen() {
        // At scale 0.5 a 1000 px view shows 2000 units: one view past either edge of the column, and past ink further out.
        val g = OpenPageGeometry()
        assertEquals(1000f, g.clamp(SheetMapping(0.5f, 1e9f, 0f), 1000, 1800).tx, 0f)
        assertEquals(-2400f, g.clamp(SheetMapping(0.5f, -1e9f, 0f), 1000, 1800).tx, 0f)
        val inked = OpenPageGeometry(inkLeft = -3000f, inkRight = 6000f)
        assertEquals(2500f, inked.clamp(SheetMapping(0.5f, 1e9f, 0f), 1000, 1800).tx, 0f)
        assertEquals(-3000f, inked.clamp(SheetMapping(0.5f, -1e9f, 0f), 1000, 1800).tx, 0f)
        val fling = inked.flingBounds(SheetMapping(0.5f, 0f, 0f), 1000, 1800)
        assertEquals(-3000, fling.minX); assertEquals(2500, fling.maxX); assertEquals(0, fling.maxY)
        assertTrue(g.contains(-900f, 10f) && g.contains(9000f, 10f))
        assertFalse(g.contains(10f, -1f))
    }
    @Test fun theCanvasHasNoEdges() {
        val g = CanvasGeometry
        val m = SheetMapping(3f, -1e6f, 1e6f)
        assertEquals(m, g.clamp(m, 1080, 2000))
        assertTrue(g.contains(-1e9f, 1e9f)); assertNull(g.inkClip(-5f, -5f)); assertTrue(g.paper.isEmpty())
        val b = g.flingBounds(m, 1080, 2000)
        assertTrue(b.minX < -1_000_000_000 && b.maxX > 1_000_000_000)
    }
}
