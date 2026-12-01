package dev.syncr.prototype.notes

import dev.syncr.core.InkColour
import dev.syncr.prototype.notes.CanvasFixtures.line
import dev.syncr.prototype.notes.CanvasFixtures.scene
import dev.syncr.prototype.notes.CanvasFixtures.state
import dev.syncr.prototype.notes.CanvasFixtures.stroke
import dev.syncr.prototype.notes.CanvasFixtures.text
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class CanvasSelectionTest {
    private val square = listOf(0f to 0f, 100f to 0f, 100f to 100f, 0f to 100f)
    private val samples = mapOf("a" to line(20f to 20f, 80f to 80f), "b" to line(500f to 500f))
    private val strokes = listOf(stroke("a"), stroke("b"))

    /** Screen = canvas × 2: a 10 px slop is 5 canvas units; density 1 makes 8 dp of padding 4 canvas units. */
    private val mapping = SheetMapping(2f, 0f, 0f)

    private class Harness(state: NotesState, var accept: Boolean = true, rects: Map<String, Bounds> = emptyMap()) {
        val scene = scene(state)
        val marks = mutableListOf<MarkEdit>()
        val counts = mutableListOf<Int>()
        val snaps = mutableListOf<Unit>()
        val selection = CanvasSelection(scene, density = 1f, slop = 10f, onMarks = { marks += it; accept }, onCount = { counts += it },
            words = { rects }, onSnap = { snaps += Unit })
    }

    private fun selected(accept: Boolean = true) = Harness(state(strokes, samples), accept).apply { selection.selectLasso(square) }

    @Test fun lassoSelectsAndReportsTheCountAndAnEmptyLassoClears() {
        val harness = selected()
        assertEquals(setOf("a"), harness.selection.ids)
        harness.selection.selectLasso(listOf(300f to 300f, 400f to 300f, 400f to 400f))
        assertTrue(harness.selection.ids.isEmpty())
        assertEquals(listOf(1, 0), harness.counts)
        harness.selection.clear() // nothing selected: no second report
        assertEquals(listOf(1, 0), harness.counts)
    }

    @Test fun whateverWasTakenBecomesTheBoundingBoxPaddedBy8dp() {
        val harness = selected()
        val box = harness.selection.box(mapping)!!
        // The stroke runs 20..80 with a 2-unit half width; 8 dp at scale 2 is 4 units.
        assertEquals(14f, box.left, 1e-3f); assertEquals(86f, box.right, 1e-3f)
        assertEquals(14f, box.top, 1e-3f); assertEquals(86f, box.bottom, 1e-3f)
        assertNull(Harness(state(strokes, samples)).selection.box(mapping))
    }

    @Test fun aBoxLassoTakesAWholeStrokeOnlyWhenHalfItsPointsAreInside() {
        val harness = Harness(state(listOf(stroke("a"), stroke("b")), mapOf("a" to line(10f to 10f, 20f to 10f, 150f to 10f, 160f to 10f), "b" to line(10f to 60f, 20f to 60f, 30f to 60f, 160f to 60f))))
        harness.selection.selectLasso(listOf(0f to 0f, 100f to 0f, 100f to 100f, 0f to 100f))
        assertEquals(setOf("a", "b"), harness.selection.ids) // two of four inside, three of four inside
        val more = Harness(state(listOf(stroke("a")), mapOf("a" to line(10f to 10f, 150f to 10f, 160f to 10f, 170f to 10f))))
        more.selection.selectLasso(square)
        assertTrue(more.selection.ids.isEmpty()) // one of four
    }

    @Test fun freeTextIsTakenWhenItsCentreIsInsideAndNoteBodyTextNever() {
        val texts = listOf(text("t1", 10f, 10f), text("t2", 90f, 10f))
        val rects = mapOf("t1" to Bounds(10f, 10f, 60f, 40f), "t2" to Bounds(90f, 10f, 190f, 40f))
        val harness = Harness(state(emptyList(), emptyMap(), texts = texts), rects = rects)
        harness.selection.selectLasso(square)
        assertEquals(setOf("t1"), harness.selection.ids) // t2's centre is at 140
    }

    @Test fun aFreeformSelectionHasNoHandlesAndIsGrabbedInsideItsShape() {
        val band = listOf(10f to 20f, 20f to 10f, 90f to 80f, 80f to 90f) // a narrow lasso along the stroke
        val harness = Harness(state(strokes, samples)).apply { selection.selectLasso(band, keepShape = true) }
        assertEquals(setOf("a"), harness.selection.ids)
        assertNotNull(harness.selection.frame(mapping)?.outline)
        // Canvas (94, 6) is within reach of where the box's top-right handle would be, but outside the shape and the ink: nothing.
        assertFalse(harness.selection.beginGesture(188f, 12f, mapping))
        assertTrue(harness.selection.beginGesture(100f, 100f, mapping))
    }

    @Test fun aPinchScalesAboutTheFingersMiddleAndCommitsOnce() {
        val harness = Harness(state(strokes, samples)).apply { selection.selectLasso(square, keepShape = true) }
        assertTrue(harness.selection.pinchable(100f, 100f, mapping))
        assertTrue(harness.selection.beginPinch(60f, 100f, 140f, 100f, mapping)) // canvas 30..70 at y 50, middle (50, 50)
        harness.selection.updatePinch(20f, 100f, 180f, 100f) // twice as far apart
        val g = harness.selection.gesture!!
        assertEquals(2.0, g.a, 1e-6); assertEquals(2.0, g.d, 1e-6)
        assertEquals(-50.0, g.tx, 1e-3); assertEquals(-50.0, g.ty, 1e-3) // (50, 50) stays put
        harness.selection.commitGesture()
        assertEquals(1, harness.marks.size)
        // The shape went with the content.
        val outline = harness.selection.frame(mapping)!!.outline!!
        assertEquals(-50f to -50f, outline[0])
    }

    @Test fun aTwistTurnsTheSelectionAboutTheFingersMiddleAndSnapsToTheQuarter() {
        val harness = Harness(state(strokes, samples)).apply { selection.selectLasso(square, keepShape = true) }
        assertTrue(harness.selection.beginPinch(60f, 100f, 140f, 100f, mapping)) // middle canvas (50, 50)
        harness.selection.updatePinch(102f, 60f, 98f, 140f) // a quarter turn, a degree or so off: snaps to 90
        val g = harness.selection.gesture!!
        // The tilted fingers are a hair further apart, so the turn carries a 0.1% scale.
        assertEquals(0.0, g.a, 1e-9); assertEquals(1.0, g.b, 2e-3); assertEquals(-1.0, g.c, 2e-3); assertEquals(0.0, g.d, 1e-9)
        assertEquals(50.0, g.c * 50 + g.tx, 1e-3); assertEquals(50.0, g.b * 50 + g.ty, 1e-3) // (50, 50) stays put
        assertEquals(1, harness.snaps.size)
        // A plain pinch with a slight wobble stays upright.
        val plain = Harness(state(strokes, samples)).apply { selection.selectLasso(square, keepShape = true) }
        plain.selection.beginPinch(60f, 100f, 140f, 100f, mapping)
        plain.selection.updatePinch(20f, 98f, 180f, 102f)
        assertEquals(0.0, plain.selection.gesture!!.b, 1e-9)
    }

    @Test fun aDragWithinSlopCommitsNothing() {
        val harness = selected()
        assertTrue(harness.selection.beginGesture(100f, 100f, mapping))
        assertEquals(IDENTITY, harness.selection.gesture)
        harness.selection.updateGesture(108f, 100f)
        harness.selection.commitGesture()
        assertTrue(harness.marks.isEmpty())
        assertNull(harness.selection.gesture)
    }

    @Test fun aMoveIsOneTransformInCanvasUnitsHandedOffUntilTheStateHasIt() {
        val harness = selected()
        assertFalse(harness.selection.beginGesture(1000f, 1000f, mapping)) // outside the box
        assertTrue(harness.selection.beginGesture(100f, 100f, mapping))
        harness.selection.updateGesture(200f, 160f)
        assertEquals(translation(50.0, 30.0), harness.selection.gesture)
        val frame = harness.selection.frame(SheetMapping(1f, 0f, 0f))!!
        assertEquals(mapping, frame.mapping) // drawn with the mapping frozen when the gesture began
        assertEquals(64f to 44f, frame.quad.first()) // the box (14, 14) moved by (50, 30)
        assertTrue(frame.dragging)
        harness.selection.commitGesture()
        assertEquals(listOf<MarkEdit>(MarkEdit.Transform(setOf("a"), translation(50.0, 30.0))), harness.marks)
        assertEquals(translation(50.0, 30.0), harness.scene.transformOf("a"))
        val after = harness.selection.box(mapping)!!
        assertEquals(64f, after.left, 1e-3f); assertEquals(44f, after.top, 1e-3f)
    }

    @Test fun aRefusedMoveSnapsBack() {
        val harness = selected(accept = false)
        harness.selection.beginGesture(100f, 100f, mapping)
        harness.selection.updateGesture(200f, 160f)
        harness.selection.commitGesture()
        assertEquals(1, harness.marks.size)
        assertEquals(IDENTITY, harness.scene.transformOf("a"))
        assertEquals(14f, harness.selection.box(mapping)!!.left, 1e-3f)
    }

    @Test fun aCornerHandleScalesUniformlyAboutTheOppositeCorner() {
        val harness = selected()
        // The box is 14..86; its bottom-right handle is at canvas (86, 86) = screen (172, 172); the anchor is (14, 14).
        assertTrue(harness.selection.beginGesture(172f, 172f, mapping))
        harness.selection.updateGesture(172f + 144f, 172f + 144f) // 72 units further along the diagonal: x2
        assertEquals(scaleAbout(2.0, 14.0, 14.0), harness.selection.gesture)
    }

    @Test fun anEdgeHandleStretchesAlongOneAxis() {
        val harness = selected()
        // The right edge's midpoint (86, 50) = screen (172, 100).
        assertTrue(harness.selection.beginGesture(172f, 100f, mapping))
        harness.selection.updateGesture(172f + 144f, 100f + 30f)
        val g = harness.selection.gesture!!
        assertEquals(1.0, g.d, 1e-9); assertEquals(0.0, g.b, 1e-9)
        assertEquals(2.0, g.a, 1e-9) // 72 wide becomes 144
        assertEquals(14.0, transformedPoint(14f, 50f, g).first.toDouble(), 1e-4) // the left edge stays
    }

    @Test fun theRotateHandleTurnsAboutTheCentreAndTicksOnASnapAngle() {
        val harness = selected()
        // The handle is 28 dp above the top edge: (50, 14 - 14) = (50, 0) canvas, screen (100, 0).
        assertTrue(harness.selection.beginGesture(100f, 0f, mapping))
        harness.selection.updateGesture(100f + 60f, 100f) // to the right of the centre: a quarter turn clockwise
        assertTrue(harness.selection.snapped)
        assertEquals(1, harness.snaps.size)
        val g = harness.selection.gesture!!
        assertEquals(0.0, g.a, 1e-6); assertEquals(1.0, g.b, 1e-6)
        harness.selection.commitGesture()
        assertEquals(1, harness.marks.size)
        assertEquals(false, harness.selection.snapped)
    }

    @Test fun aTapOutsideTheBoxClearsAndInsideKeeps() {
        val harness = selected()
        harness.selection.tap(100f, 100f, mapping)
        assertEquals(setOf("a"), harness.selection.ids)
        harness.selection.tap(1000f, 1000f, mapping)
        assertTrue(harness.selection.ids.isEmpty())
    }

    @Test fun deleteHidesAtOnceAndClearsRestylesStageOneCommandEach() {
        val harness = selected()
        val blue = StyleChange.Ink(Ink.Named(InkColour.BLUE))
        harness.selection.style(blue)
        assertEquals(MarkEdit.Style(setOf("a"), blue), harness.marks.last())
        harness.selection.style(StyleChange.Thicker)
        assertEquals(MarkEdit.Style(setOf("a"), StyleChange.Thicker), harness.marks.last())
        assertEquals(setOf("a"), harness.selection.ids)
        harness.selection.delete()
        assertEquals(MarkEdit.Delete(setOf("a")), harness.marks.last())
        assertTrue(harness.scene.isHidden("a"))
        assertTrue(harness.selection.ids.isEmpty())
    }

    @Test fun aSelectionWhoseStrokeIsDeletedDropsAway() {
        val harness = selected()
        harness.scene.load(state(listOf(stroke("a", tombstone = true), stroke("b")), samples))
        harness.selection.dropIfStale()
        assertTrue(harness.selection.ids.isEmpty())
        assertEquals(listOf(1, 0), harness.counts)
    }

    @Test fun longPressSelectsOneStrokeIntoTheSameBox() {
        val harness = Harness(state(strokes, samples))
        assertTrue(harness.selection.selectStroke("a", mapping))
        assertFalse(harness.selection.selectStroke("missing", mapping))
        val box = harness.selection.box(mapping)!!
        assertEquals(14f, box.left, 1e-3f); assertEquals(86f, box.right, 1e-3f)
        assertEquals(listOf(1), harness.counts)
    }

    @Test fun copyPutsSamplesBrushAndTransformOnTheClipboardAndCutDeletes() {
        SelectionClipboard.clip = null
        val harness = Harness(state(listOf(stroke("a", transform = translation(5.0, 0.0))), mapOf("a" to line(20f to 20f, 80f to 80f))))
        harness.selection.selectLasso(listOf(0f to 0f, 200f to 0f, 200f to 200f, 0f to 200f))
        assertTrue(harness.selection.copy())
        val item = SelectionClipboard.clip!!.items.single() as ClipStroke
        assertEquals(translation(5.0, 0.0), item.canvas)
        assertEquals(2, item.samples.x.size)
        assertTrue(harness.marks.isEmpty())
        SelectionClipboard.clip = null
        harness.selection.cut()
        assertNotNull(SelectionClipboard.clip)
        assertEquals(MarkEdit.Delete(setOf("a")), harness.marks.last())
        SelectionClipboard.clip = null
    }

    @Test fun duplicateStagesACopyShiftedBy24AndWaitsForTheSavedNoteToSelectIt() {
        val harness = selected()
        var n = 0
        harness.selection.duplicate { "copy${n++}" }
        val add = harness.marks.last() as MarkEdit.Add
        assertEquals(24f to 24f, add.shift)
        assertEquals(listOf("copy0"), add.newIds)
        assertEquals(setOf("copy0"), add.ids)
        assertTrue(harness.selection.isEmpty) // the copy is not saved yet: nothing selected
        harness.scene.load(state(strokes + stroke("copy0"), samples + ("copy0" to line(44f to 44f, 104f to 104f))))
        harness.selection.dropIfStale()
        assertEquals(setOf("copy0"), harness.selection.ids)
    }

    @Test fun theBoxRefitsWhenTheSavedNoteCatchesUpWithACopysTransform() {
        val harness = selected()
        var n = 0
        harness.selection.duplicate { "copy${n++}" }
        harness.scene.load(state(strokes + stroke("copy0"), samples + ("copy0" to line(20f to 20f, 80f to 80f)))) // added, transform not there yet
        harness.selection.dropIfStale()
        assertEquals(14f, harness.selection.box(mapping)!!.left, 1e-3f)
        harness.scene.load(state(strokes + stroke("copy0", transform = translation(24.0, 24.0)), samples + ("copy0" to line(20f to 20f, 80f to 80f))))
        harness.selection.dropIfStale()
        assertEquals(38f, harness.selection.box(mapping)!!.left, 1e-3f)
    }

    @Test fun pasteCentresTheClipAtThePointAndKeepsItOnThePage() {
        val harness = Harness(state(strokes, samples))
        SelectionClipboard.clip = Clip(listOf(ClipStroke("sheet", line(0f to 0f, 100f to 100f), CanvasFixtures.pen, IDENTITY, Bounds(0f, 0f, 100f, 100f))))
        var n = 0
        assertTrue(harness.selection.paste(500f to 500f, "sheet", null) { "p${n++}" })
        assertEquals(450f to 450f, (harness.marks.last() as MarkEdit.Add).shift)
        // On a page 300 wide the paste is held inside it.
        assertTrue(harness.selection.paste(290f to 150f, "sheet", Bounds(0f, 0f, 300f, 400f)) { "q${n++}" })
        assertEquals(200f to 100f, (harness.marks.last() as MarkEdit.Add).shift) // right edge at 300
        SelectionClipboard.clip = null
        assertFalse(harness.selection.paste(0f to 0f, "sheet", null) { "x" })
    }
}
