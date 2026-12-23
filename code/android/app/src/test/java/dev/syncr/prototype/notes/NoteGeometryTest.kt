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
        // The view is held to the same width either way: at 0.5 a 1000 px view shows more than the 1600 units, so it is centred.
        assertEquals(100f, off.clamp(SheetMapping(0.5f, 1e9f, 0f), 1000, 1800).tx, 0f)
        assertEquals(100f, off.clamp(SheetMapping(0.5f, -1e9f, 0f), 1000, 1800).tx, 0f)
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
    @Test fun theFitShowsWholeLinesWhileTheyCanBeRead() {
        fun fit(textWidth: Float, w: Int = 1080, h: Int = 2316) = OpenPageGeometry(textWidth = textWidth).fitScale(w, h)
        assertEquals(1080 / 1600f, fit(0f), 1e-6f); assertEquals(1080 / 1600f, fit(1600f), 1e-6f) // the phone's own column
        for (width in listOf(2300f, 2615f, 2930f)) assertEquals(1080 / width, fit(width), 1e-6f) // typed on the Mac, at each of its text sizes: shown whole, with nothing left to scroll to
        val g = OpenPageGeometry(textRight = 2300f, textWidth = 2300f)
        assertEquals(0f, g.clamp(SheetMapping(g.fitScale(1080, 2316), -1e9f, 0f), 1080, 2316).tx, 0.01f)
        assertEquals(1080 / 1600f, fit(2300f, 2316, 1080), 1e-6f) // on its side the phone has room for the line as it is
        assertEquals(1080 / 1600f, fit(4320f), 1e-6f) // as wide as a Mac window: whole, it could not be read
        assertEquals(0.001f, fit(0f, 0, 0), 1e-6f); assertEquals(0.001f, fit(2300f, 0, 0), 1e-6f) // before the view has a size
    }

    @Test fun theNoteDoesNotScrollSidewaysPastItsWidth() {
        // A 1000 px view fits the 1600-unit phone column at 0.625: no sideways movement at all.
        val g = OpenPageGeometry()
        assertEquals(0f, g.clamp(SheetMapping(0.625f, 1e9f, 0f), 1000, 1800).tx, 0f)
        assertEquals(0f, g.clamp(SheetMapping(0.625f, -1e9f, 0f), 1000, 1800).tx, 0f)
        // Zoomed in it pans from edge to edge of that width; zoomed out it stays centred.
        assertEquals(0f, g.clamp(SheetMapping(1.25f, 1e9f, 0f), 1000, 1800).tx, 0f)
        assertEquals(-1000f, g.clamp(SheetMapping(1.25f, -1e9f, 0f), 1000, 1800).tx, 0f)
        assertEquals(100f, g.clamp(SheetMapping(0.5f, -1e9f, 0f), 1000, 1800).tx, 0f)
        // Text wider than the column (a Mac-written block) and ink beyond it widen the width, so both stay reachable.
        assertEquals(-437.5f, OpenPageGeometry(textRight = 2300f).clamp(SheetMapping(0.625f, -1e9f, 0f), 1000, 1800).tx, 0f)
        val inked = OpenPageGeometry(inkLeft = -3000f, inkRight = 6000f)
        assertEquals(1500f, inked.clamp(SheetMapping(0.5f, 1e9f, 0f), 1000, 1800).tx, 0f)
        assertEquals(-2000f, inked.clamp(SheetMapping(0.5f, -1e9f, 0f), 1000, 1800).tx, 0f)
        val fling = inked.flingBounds(SheetMapping(0.5f, 0f, 0f), 1000, 1800)
        assertEquals(-2000, fling.minX); assertEquals(1500, fling.maxX); assertEquals(0, fling.maxY)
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
