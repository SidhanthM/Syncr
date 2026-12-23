package dev.syncr.prototype.notes

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class CanvasViewportTest {
    /** Portrait phone: fit scale 1080 / 1600 = 0.675; pinch range 0.3375..4.05. */
    private fun portrait(lowestInk: Float = 10_000f) = CanvasViewport().apply {
        resize(1080, 2340, oldWidth = 0)
        setGeometry(OpenPageGeometry(lowestInk))
    }

    @Test fun noMappingUntilSizedThenTheDefaultViewShowsTheLeftColumn() {
        val viewport = CanvasViewport()
        viewport.setGeometry(OpenPageGeometry(500f))
        assertNull(viewport.mapping)
        viewport.resize(1080, 2340, oldWidth = 0)
        assertEquals(SheetMapping(0.675f, 0f, 0f), viewport.mapping)
    }

    @Test fun retainedViewportKeepsZoomAndRowButStartsAtTheLeftEdge() {
        val viewport = CanvasViewport()
        viewport.reset(SheetMapping(1.3f, -900f, -400f))
        viewport.resize(2000, 1000, oldWidth = 0) // first size: no previous mapping is kept
        assertEquals(1000f / 1600f, viewport.mapping!!.scale, 1e-6f)
        viewport.reset(SheetMapping(1.3f, -900f, -400f))
        viewport.setGeometry(OpenPageGeometry(10_000f))
        assertEquals(SheetMapping(1.3f, 0f, -400f), viewport.mapping)
        viewport.resize(1000, 2000, oldWidth = 2000)
        assertEquals(1.3f, viewport.mapping!!.scale)
        assertEquals(0f, viewport.mapping!!.tx)
    }

    @Test fun aNoteTypedOnTheMacStaysWholeWhenThePhoneTurnsAndWhenItsTextGetsWider() {
        val wide = OpenPageGeometry(10_000f, textRight = 2300f, textWidth = 2300f)
        val viewport = CanvasViewport()
        viewport.resize(2340, 1080, oldWidth = 0)
        viewport.setGeometry(wide)
        viewport.scrollTo(0f, -675f) // row 1,000 is at the top
        viewport.resize(1080, 2340, oldWidth = 2340)
        assertEquals(1080 / 2300f, viewport.mapping!!.scale, 1e-6f)
        assertEquals(-1000 * 1080 / 2300f, viewport.mapping!!.ty, 0.5f)
        // The Mac types in a note that is open here.
        val open = portrait()
        open.setGeometry(wide)
        assertEquals(1080 / 2300f, open.mapping!!.scale, 1e-6f)
        // A zoom of the person's own stays theirs, and the keyboard changes nothing.
        open.resize(1080, 900, oldWidth = 1080)
        assertEquals(1080 / 2300f, open.mapping!!.scale, 1e-6f)
        viewport.zoomTo(1.5f, 0f, 0f)
        viewport.resize(2340, 1080, oldWidth = 1080); viewport.setGeometry(OpenPageGeometry(10_000f))
        assertEquals(1.5f, viewport.mapping!!.scale, 1e-6f)
    }

    @Test fun aHeightOnlyChangeKeepsTheHorizontalPlaceSoAnOpenKeyboardDoesNotShiftTheColumn() {
        val viewport = CanvasViewport()
        viewport.resize(1000, 2000, oldWidth = 0)
        viewport.setGeometry(OpenPageGeometry(10_000f))
        viewport.fitText(1.2f, -90f, 0f, 0f)
        assertEquals(-90f, viewport.mapping!!.tx, 1e-3f)
        viewport.resize(1000, 1200, oldWidth = 1000) // the keyboard opens
        assertEquals(-90f, viewport.mapping!!.tx, 1e-3f)
        viewport.resize(1200, 1000, oldWidth = 1000) // a rotation
        assertEquals(0f, viewport.mapping!!.tx, 1e-3f)
    }

    @Test fun navigateKeepsTheFocusPointStillAndClampsToThePinchRange() {
        val viewport = portrait()
        viewport.navigate(0f, 0f, 2f, 500f, 1000f)
        val zoomed = viewport.mapping!!
        assertEquals(1.35f, zoomed.scale, 1e-5f)
        val before = SheetMapping(0.675f, 0f, 0f).toSheet(500f, 1000f)
        val after = zoomed.toSheet(500f, 1000f)
        assertEquals(before.first, after.first, 1e-3f)
        assertEquals(before.second, after.second, 1e-3f)
        viewport.navigate(0f, 0f, 100f, 500f, 1000f)
        assertEquals(Xn.scaleOf(16f), viewport.mapping!!.scale, 1e-5f) // the core's 1600%
        viewport.navigate(0f, 0f, 0.001f, 500f, 1000f)
        assertEquals(1080f / 4800f, viewport.mapping!!.scale, 1e-5f) // the core's 12% is below the 4,800-unit width the clamp keeps
        // Zoomed out the 1600-unit width is narrower than the view, so it stays centred and a sideways pan does not move it.
        assertEquals((1080f - 1600f * 1080f / 4800f) / 2, viewport.mapping!!.tx, 1e-3f)
        viewport.navigate(-100f, -50f, 1f, 0f, 0f)
        assertEquals((1080f - 1600f * 1080f / 4800f) / 2, viewport.mapping!!.tx, 1e-3f)
        assertEquals(-50f, viewport.mapping!!.ty, 1e-3f)
    }

    @Test fun zoomToIgnoresThePinchRangeButNotTheCanvasWidth() {
        val viewport = portrait()
        viewport.zoomTo(8f, 0f, 0f)
        assertEquals(8f, viewport.mapping!!.scale, 1e-5f)
        viewport.zoomTo(0.01f, 0f, 0f)
        assertEquals(1080f / 4800f, viewport.mapping!!.scale, 1e-6f)
    }

    private fun CanvasViewport.settle() { snapTarget()?.let { zoomTo(it, 0f, 0f) } }

    @Test fun pinchEndSnapsToFitOrActualSizeOnlyWhenClose() {
        val viewport = portrait()
        viewport.zoomTo(0.7f, 0f, 0f)
        viewport.settle()
        assertEquals(0.675f, viewport.mapping!!.scale, 1e-6f)
        viewport.zoomTo(1.05f, 0f, 0f)
        viewport.settle()
        assertEquals(1f, viewport.mapping!!.scale, 1e-6f)
        viewport.zoomTo(1.5f, 0f, 0f)
        viewport.settle()
        assertEquals(1.5f, viewport.mapping!!.scale, 1e-6f)
    }

    @Test fun aCanvasSettlesAtAHundredPercentOnlyWhenWithinThreePercent() {
        val viewport = CanvasViewport().apply { resize(1080, 1920, oldWidth = 0); setGeometry(CanvasGeometry) }
        viewport.zoomTo(Xn.scaleOf(1.02f), 0f, 0f)
        assertEquals(Xn.scaleOf(1f), viewport.snapTarget()!!, 1e-6f)
        viewport.zoomTo(Xn.scaleOf(1.2f), 0f, 0f)
        assertNull(viewport.snapTarget())
        viewport.zoomTo(Xn.scaleOf(1f), 0f, 0f)
        assertNull(viewport.snapTarget())
    }

    @Test fun doubleTapZoomsInFromFitOtherwiseTheCallerFits() {
        val viewport = portrait()
        assertTrue(viewport.zoomInFromFit(100f, 100f))
        assertEquals(1.35f, viewport.mapping!!.scale, 1e-5f)
        assertFalse(viewport.zoomInFromFit(100f, 100f))
        assertEquals(1.35f, viewport.mapping!!.scale, 1e-5f)
        viewport.fitColumn()
        assertEquals(0.675f, viewport.mapping!!.scale, 1e-6f)
        assertEquals(0f, viewport.mapping!!.tx)
    }

    @Test fun flingTravelsWithinTheCanvasWidthAndDownToTheLowestInk() {
        val viewport = portrait(lowestInk = 9000f)
        viewport.navigate(-100f, -200f, 1f, 0f, 0f)
        // At the fit the view is exactly the note's width: no sideways travel, only down to the lowest ink.
        assertEquals(FlingBounds(0, -200, 0, (-9000 * 0.675f).toInt(), 0), viewport.flingBounds())
        viewport.scrollTo(-1e7f, -1e7f)
        assertEquals(0f, viewport.mapping!!.tx, 1e-3f)
        assertEquals(-9000f * 0.675f, viewport.mapping!!.ty, 1e-3f)
        assertNull(CanvasViewport().flingBounds())
    }

    @Test fun containsOnlyPointsOnTheCanvas() {
        val viewport = portrait()
        assertTrue(viewport.contains(10f, 10f))
        viewport.navigate(0f, 0f, 0.001f, 0f, 0f)
        val right = 4800f * viewport.mapping!!.scale
        assertTrue(viewport.contains(right + 5f, 10f)) // a one-page column's margins are paper
        assertFalse(viewport.contains(10f, -5f))
        assertFalse(CanvasViewport().contains(10f, 10f))
    }
}

class PanZoomTrackerTest {
    private fun viewport() = CanvasViewport().apply {
        resize(1000, 2000, oldWidth = 0)
        setGeometry(OpenPageGeometry(100_000f))
        navigate(-200f, -500f, 1f, 0f, 0f) // somewhere in the middle, so pans aren't clamped
    }

    @Test fun aFingerWithinTapSlopNeverPansThenPansByTheDeltaFromTheLastAnchor() {
        val viewport = viewport()
        viewport.navigate(0f, 0f, 2f, 540f, 0f) // zoomed in, so the view has room to pan sideways within the note's width
        val start = viewport.mapping!!
        val tracker = PanZoomTracker()
        tracker.start()
        tracker.move(floatArrayOf(100f), floatArrayOf(100f), withinTapSlop = true, viewport)
        tracker.move(floatArrayOf(105f), floatArrayOf(103f), withinTapSlop = true, viewport)
        assertEquals(start, viewport.mapping)
        tracker.move(floatArrayOf(125f), floatArrayOf(143f), withinTapSlop = false, viewport)
        assertEquals(start.tx + 20f, viewport.mapping!!.tx, 1e-3f)
        assertEquals(start.ty + 40f, viewport.mapping!!.ty, 1e-3f)
    }

    @Test fun twoFingersZoomBySpreadAboutThePreviousCentroidOnceTheyHavePinched() {
        val viewport = viewport()
        val start = viewport.mapping!!
        val tracker = PanZoomTracker(zoomSlop = 50f)
        tracker.start()
        tracker.secondPointerDown()
        tracker.move(floatArrayOf(400f, 600f), floatArrayOf(1000f, 1000f), withinTapSlop = false, viewport)
        assertEquals(start, viewport.mapping) // the first move only anchors
        // Past the slop: the zoom engages from this spread, so nothing jumps.
        tracker.move(floatArrayOf(350f, 650f), floatArrayOf(1000f, 1000f), withinTapSlop = false, viewport)
        assertTrue(tracker.zooming)
        assertEquals(start.scale, viewport.mapping!!.scale, 1e-6f)
        // Then it follows the spread, smoothed: 300 -> 600 takes 0.6 of the way on the first reading.
        tracker.move(floatArrayOf(200f, 800f), floatArrayOf(1000f, 1000f), withinTapSlop = false, viewport)
        assertEquals(start.scale * (480f / 300f), viewport.mapping!!.scale, 1e-4f)
        val focus = start.toSheet(500f, 1000f)
        val after = viewport.mapping!!.toSheet(500f, 1000f)
        assertEquals(focus.first, after.first, 1e-2f)
        assertEquals(focus.second, after.second, 1e-2f)
        assertTrue(tracker.pinched)
        assertTrue(tracker.zoomed)
        assertEquals(500f to 1000f, tracker.focus)
    }

    @Test fun twoFingersScrollingNeverZoomWhileTheirSpreadOnlyWobbles() {
        val viewport = viewport()
        val start = viewport.mapping!!
        val tracker = PanZoomTracker(zoomSlop = 50f)
        tracker.start()
        tracker.secondPointerDown()
        var y = 1000f
        tracker.move(floatArrayOf(400f, 600f), floatArrayOf(y, y), withinTapSlop = false, viewport)
        // A long drag whose spread wanders by up to 40 px each way, and drifts wider the further it goes.
        for (i in 1..40) {
            y -= 10f
            val wobble = (if (i % 2 == 0) 40f else -40f) / 2f + i * 0.5f
            tracker.move(floatArrayOf(400f - wobble, 600f + wobble), floatArrayOf(y, y), withinTapSlop = false, viewport)
        }
        assertFalse(tracker.zooming)
        assertFalse(tracker.zoomed)
        assertEquals(start.scale, viewport.mapping!!.scale, 0f)
        assertEquals(start.ty - 400f, viewport.mapping!!.ty, 1e-2f)
    }

    @Test fun aLongDragNeedsABiggerPinchButNeverMoreThanThreeSlops() {
        val viewport = viewport()
        val tracker = PanZoomTracker(zoomSlop = 50f)
        tracker.start()
        tracker.secondPointerDown()
        tracker.move(floatArrayOf(400f, 600f), floatArrayOf(1000f, 1000f), withinTapSlop = false, viewport)
        tracker.move(floatArrayOf(400f, 600f), floatArrayOf(200f, 200f), withinTapSlop = false, viewport) // 800 px together
        tracker.move(floatArrayOf(340f, 660f), floatArrayOf(200f, 200f), withinTapSlop = false, viewport) // +120: under 150
        assertFalse(tracker.zooming)
        tracker.move(floatArrayOf(320f, 680f), floatArrayOf(200f, 200f), withinTapSlop = false, viewport) // +160: over
        assertTrue(tracker.zooming)
    }

    @Test fun fingersHeldCloseTogetherZoomGently() {
        val viewport = viewport()
        val start = viewport.mapping!!
        val tracker = PanZoomTracker(zoomSlop = 5f, minSpan = 100f)
        tracker.start()
        tracker.secondPointerDown()
        tracker.move(floatArrayOf(495f, 505f), floatArrayOf(1000f, 1000f), withinTapSlop = false, viewport)
        tracker.move(floatArrayOf(490f, 510f), floatArrayOf(1000f, 1000f), withinTapSlop = false, viewport) // engages at 20
        tracker.move(floatArrayOf(480f, 520f), floatArrayOf(1000f, 1000f), withinTapSlop = false, viewport) // 20 -> 40, both under 100
        assertEquals(start.scale, viewport.mapping!!.scale, 1e-6f)
    }

    @Test fun aLiftedFingerEndsTheZoomUntilTheNextPinch() {
        val viewport = viewport()
        val tracker = PanZoomTracker(zoomSlop = 50f)
        tracker.start()
        tracker.secondPointerDown()
        tracker.move(floatArrayOf(400f, 600f), floatArrayOf(1000f, 1000f), withinTapSlop = false, viewport)
        tracker.move(floatArrayOf(300f, 700f), floatArrayOf(1000f, 1000f), withinTapSlop = false, viewport)
        assertTrue(tracker.zooming)
        tracker.reanchor()
        assertFalse(tracker.zooming)
        assertTrue(tracker.zoomed) // lifting still settles the zoom
        val scale = viewport.mapping!!.scale
        tracker.move(floatArrayOf(300f, 700f), floatArrayOf(1000f, 1000f), withinTapSlop = false, viewport)
        tracker.move(floatArrayOf(290f, 710f), floatArrayOf(900f, 900f), withinTapSlop = false, viewport)
        assertEquals(scale, viewport.mapping!!.scale, 0f)
    }

    @Test fun reanchoringAfterAPointerChangePreventsAJump() {
        val viewport = viewport()
        val tracker = PanZoomTracker()
        tracker.start()
        tracker.move(floatArrayOf(100f), floatArrayOf(100f), withinTapSlop = false, viewport)
        val before = viewport.mapping
        tracker.reanchor()
        tracker.move(floatArrayOf(900f, 950f), floatArrayOf(900f, 950f), withinTapSlop = false, viewport)
        assertEquals(before, viewport.mapping)
        tracker.start()
        assertFalse(tracker.pinched)
        assertNull(tracker.focus)
    }
}
