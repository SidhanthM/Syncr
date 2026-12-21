package dev.syncr.prototype.notes

import dev.syncr.core.Brush
import dev.syncr.core.BrushFamily
import dev.syncr.core.BrushSize
import dev.syncr.core.InkColour
import dev.syncr.core.SampleChannels
import dev.syncr.core.decodeSamples
import org.junit.Assert.*
import org.junit.Test

/** The pens' timing: the starts come from the real core (opt-in -PsyncrNativeHost=true). */
class SketchPenHostTest {
    /** A line from ([x], 0) to ([x] + 20, 0) in three samples over [ms]. */
    private fun ink(id: String, x: Float, ms: UInt = 100u) = InkPreview(id, "s", SampleChannels(listOf(x, x + 10, x + 20), listOf(0f, 0f, 0f),
        listOf(.5f, .5f, .5f), listOf(0u, ms / 2u, ms), null, null), Brush(BrushFamily.PEN, BrushSize.MEDIUM, InkColour.INK))
    private fun place(ink: InkPreview, i: Int) = ink.channels.x[i] to ink.channels.y[i]

    @Test fun oneHandPlaysEachStrokeAfterItsPauseAtItsOwnSampleTimes() {
        val strokes = listOf(PenStroke(ink("a", 0f), 0, 1), PenStroke(ink("b", 100f), 40, 2, lane = 1))
        val sketch = PlayingSketch("k", "n", -50f to 0f, strokes, listOf("one", "two"))
        val pen = PenPlayback(1)
        fun tips() = pen.tips(strokes, sketch.anchor, sketch.complete, ::place)
        pen.advance(strokes, 60f)
        assertEquals(2, pen.partials(strokes).single().channels.x.size)
        assertEquals(listOf(10f to 0f), tips())
        assertEquals("one", pen.caption(sketch))
        pen.advance(strokes, 60f) // 20 ms into the 40 ms hop from (20, 0) to (100, 0)
        assertTrue(pen.done(strokes, 0))
        assertTrue(pen.partials(strokes).isEmpty())
        assertEquals(listOf(60f to 0f), tips())
        assertEquals("two", pen.caption(sketch))
        pen.advance(strokes, 120f)
        assertTrue(pen.allDone(strokes))
        assertEquals("more may still arrive, so the hand rests", listOf(120f to 0f), tips())
        assertFalse(pen.finished(sketch))
        assertTrue(pen.finished(sketch.copy(complete = true)))
        assertTrue(pen.tips(strokes, sketch.anchor, true, ::place).isEmpty())
    }

    @Test fun threeHandsDrawAtOnceAndOneDoesNot() {
        val strokes = List(3) { PenStroke(ink("$it", it * 100f, 500u), 0, 1, lane = it) }
        val sketch = PlayingSketch("k", "n", 0f to 0f, strokes, listOf("one"), complete = true)
        val one = PenPlayback(1).also { it.advance(strokes, 200f) }
        assertEquals(1, one.partials(strokes).size)
        assertEquals(1, one.tips(strokes, sketch.anchor, true, ::place).size)
        val three = PenPlayback(3).also { it.advance(strokes, 200f) }
        assertEquals(3, three.partials(strokes).size)
        assertEquals(3, three.tips(strokes, sketch.anchor, true, ::place).size)
        three.advance(strokes, 500f)
        assertTrue(three.finished(sketch))
        one.advance(strokes, 500f)
        assertFalse(one.finished(sketch))
    }

    @Test fun doneIsNotAPrefixAndTheCaptionIsTheHighestStepStarted() {
        val long = InkPreview("long", "s", SampleChannels(listOf(0f, 20f), listOf(0f, 0f), listOf(.5f, .5f), listOf(0u, 900u),
            null, null), Brush(BrushFamily.PEN, BrushSize.MEDIUM, InkColour.INK))
        val strokes = listOf(PenStroke(long, 0, 1), PenStroke(ink("short", 100f), 0, 1, lane = 1),
            PenStroke(ink("next", 200f), 0, 2, lane = 1))
        val sketch = PlayingSketch("k", "n", 0f to 0f, strokes, listOf("one", "two"), complete = true)
        val pen = PenPlayback(3)
        pen.advance(strokes, 500f)
        assertFalse(pen.done(strokes, 0)); assertTrue(pen.done(strokes, 1))
        assertEquals("the new step waits for every stroke before it", "one", pen.caption(sketch))
        assertEquals("the second hand rests", 2, pen.tips(strokes, sketch.anchor, true, ::place).size)
        pen.advance(strokes, 450f)
        assertEquals("two", pen.caption(sketch))
        assertEquals("the first hand has nothing more", 1, pen.tips(strokes, sketch.anchor, true, ::place).size)
        assertFalse(pen.finished(sketch))
        pen.advance(strokes, 100f)
        assertTrue(pen.finished(sketch))
    }

    /** What is shown, in order, as a three-part drawing with a step each arrives in 16-byte pieces. [parts] are its strokes' parts. */
    private fun captions(vararg parts: Int): List<String> {
        val steps = listOf("ONE", "TWO", "THREE").mapIndexed { i, c -> """{"show":["p$i"],"caption":"$c"}""" }.joinToString()
        val strokes = parts.joinToString { """{"part":$it,"pts":[10,${20 + 30 * it},90,${20 + 30 * it}]}""" }
        val item = """{"frame":"freehand","skeleton":{"parts":["a","b","c"]},"steps":[$steps],"strokes":[$strokes]}"""
        val target = SketchTarget("n", "s", "b", "words", 0, 5u, 100f, 1400f, 340f)
        return InkDraft(target, "k", "01J00000000000000000000000", 1u, ::decodeSamples).use { draft ->
            val pen = PenPlayback(3)
            val shown = ArrayList<String>()
            fun frame() {
                pen.advance(draft.sketch.strokes, 16f)
                pen.caption(draft.sketch)?.let { if (it != shown.lastOrNull()) shown += it }
            }
            item.toByteArray().toList().chunked(16).forEach { draft.feed(it.toByteArray()); frame() }
            draft.finish()
            var frames = 0
            do frame() while (!pen.allDone(draft.sketch.strokes) && ++frames < 10_000)
            assertTrue(pen.allDone(draft.sketch.strokes))
            shown
        }
    }

    @Test fun captionsGoByStepNumberWhateverOrderTheStepsArriveIn() {
        assertEquals("in order", listOf("ONE", "TWO", "THREE"), captions(0, 1, 2))
        assertEquals("step 2 first", listOf("TWO", "THREE"), captions(1, 0, 2))
        assertEquals("step 3 first", listOf("THREE"), captions(2, 0, 1))
        assertEquals("step 2 draws nothing", listOf("ONE", "THREE"), captions(0, 2))
        assertEquals("step 1 draws nothing", listOf("TWO", "THREE"), captions(1, 2))
    }

    @Test fun aStepWithoutItsCaptionShowsTheLastOne() {
        val strokes = listOf(PenStroke(ink("a", 0f), 0, 1), PenStroke(ink("b", 100f), 0, 2))
        val sketch = PlayingSketch("k", "n", 0f to 0f, strokes, listOf("one", null))
        val pen = PenPlayback(1)
        pen.advance(strokes, 50f)
        assertEquals("one", pen.caption(sketch))
        pen.advance(strokes, 100f)
        assertEquals("one", pen.caption(sketch))
    }

    @Test fun theTipWaitsAtTheAnchorAndAStrokeArrivingLateStartsWhenItArrives() {
        val pen = PenPlayback(3)
        pen.advance(emptyList(), 5000f)
        assertEquals(listOf(7f to 8f), pen.tips(emptyList(), 7f to 8f, false, ::place))
        val late = listOf(PenStroke(ink("a", 0f), 30, 1))
        pen.advance(late, 20f)
        assertTrue("still in its whole pause", pen.partials(late).isEmpty())
        pen.advance(late, 20f)
        assertEquals(1, pen.partials(late).size)
        assertFalse(pen.done(late, 0))
    }

    @Test fun reducedMotionHasTheWholeSketchAtOnce() {
        val sketch = PlayingSketch("k", "n", 0f to 0f, listOf(PenStroke(ink("a", 0f), 40, 1)))
        assertFalse(PenPlayback().finished(sketch, reduced = true))
        assertTrue(PenPlayback().finished(sketch.copy(complete = true), reduced = true))
        assertFalse(PenPlayback().finished(sketch.copy(complete = true), reduced = false))
    }
}
