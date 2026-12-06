package dev.syncr.prototype.notes

import android.view.MotionEvent
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * The samples each view reads out of one touch event. A `MotionEvent` cannot be made on the host, so [RecordedPen] stands in for
 * one: the same getters, a pen at pointer 1 behind a finger at pointer 0, and the platform's rule that the millisecond time is the
 * nanosecond time divided down. [ViewsAt9140124] copies each view's reads as they were before the shared sampler, so these numbers
 * are what both views fed their two consumers.
 */
class PenSamplesTest {
    data class Sample(val x: Float, val y: Float, val pressure: Float, val tilt: Float, val orientation: Float, val timeMs: Long, val timeNs: Long)

    class RecordedPen(
        /** Per pointer: its samples, history oldest first, then the current one last. */
        private val pointers: List<List<Sample>>,
        val tiltRange: Boolean = true,
        val orientationRange: Boolean = true,
        val actionMasked: Int = MotionEvent.ACTION_MOVE,
        val flags: Int = 0,
    ) : PenInput {
        override val historySize get() = pointers[0].size - 1
        private fun now(i: Int) = pointers[i].last()
        private fun at(i: Int, h: Int) = pointers[i][h]
        fun getX(i: Int) = now(i).x
        fun getY(i: Int) = now(i).y
        fun getPressure(i: Int) = now(i).pressure
        fun getAxisValue(axis: Int, i: Int) = axis(now(i), axis)
        val eventTime get() = now(0).timeNs / 1_000_000L
        fun getHistoricalX(i: Int, h: Int) = at(i, h).x
        fun getHistoricalY(i: Int, h: Int) = at(i, h).y
        fun getHistoricalPressure(i: Int, h: Int) = at(i, h).pressure
        fun getHistoricalAxisValue(axis: Int, i: Int, h: Int) = axis(at(i, h), axis)
        fun getHistoricalEventTime(h: Int) = at(0, h).timeNs / 1_000_000L
        /** `penTimeNanos` on API 34 and later (the S23). */
        fun penTimeNanos(history: Int = -1) = if (history >= 0) at(0, history).timeNs else now(0).timeNs
        fun getMotionRange(axis: Int): Any? = when (axis) {
            MotionEvent.AXIS_TILT -> if (tiltRange) Unit else null
            MotionEvent.AXIS_ORIENTATION -> if (orientationRange) Unit else null
            else -> null
        }
        // PenInput, by the same getters.
        override fun x(index: Int, history: Int) = if (history >= 0) getHistoricalX(index, history) else getX(index)
        override fun y(index: Int, history: Int) = if (history >= 0) getHistoricalY(index, history) else getY(index)
        override fun pressure(index: Int, history: Int) = if (history >= 0) getHistoricalPressure(index, history) else getPressure(index)
        override fun axis(axis: Int, index: Int, history: Int) =
            if (history >= 0) getHistoricalAxisValue(axis, index, history) else getAxisValue(axis, index)
        override fun timeNanos(history: Int) = penTimeNanos(history)
        override fun hasAxis(axis: Int) = getMotionRange(axis) != null

        private fun axis(s: Sample, axis: Int) = when (axis) {
            MotionEvent.AXIS_TILT -> s.tilt
            MotionEvent.AXIS_ORIENTATION -> s.orientation
            else -> 0f
        }
    }

    /** The reads as the two views wrote them at 9140124 (bodies copied, the consumers replaced by a list). */
    object ViewsAt9140124 {
        private const val CURRENT = -1

        private fun axisValue(event: RecordedPen, axis: Int, index: Int, history: Int) =
            if (history != CURRENT) event.getHistoricalAxisValue(axis, index, history) else event.getAxisValue(axis, index)

        /** `NoteCanvasView.sample`, ink: what `PenCapture.addInkSample` got (no nanoseconds: -1). */
        private fun noteLocal(event: RecordedPen, index: Int, history: Int): Sample {
            val historical = history != CURRENT
            val x = if (historical) event.getHistoricalX(index, history) else event.getX(index)
            val y = if (historical) event.getHistoricalY(index, history) else event.getY(index)
            return Sample(x, y,
                pressure = if (historical) event.getHistoricalPressure(index, history) else event.getPressure(index),
                tilt = axisValue(event, MotionEvent.AXIS_TILT, index, history),
                orientation = axisValue(event, MotionEvent.AXIS_ORIENTATION, index, history),
                timeMs = if (historical) event.getHistoricalEventTime(history) else event.eventTime, timeNs = -1)
        }

        /** `NoteCanvasView.mirrorSample`: what `InkMirror.sample` got. */
        private fun noteMirror(event: RecordedPen, index: Int, history: Int): Sample {
            val historical = history != CURRENT
            val timeNs = event.penTimeNanos(if (historical) history else -1)
            return Sample(
                if (historical) event.getHistoricalX(index, history) else event.getX(index),
                if (historical) event.getHistoricalY(index, history) else event.getY(index),
                if (historical) event.getHistoricalPressure(index, history) else event.getPressure(index),
                axisValue(event, MotionEvent.AXIS_TILT, index, history),
                axisValue(event, MotionEvent.AXIS_ORIENTATION, index, history),
                timeNs / 1_000_000L, timeNs,
            )
        }

        /** The note's pen-down (current only) or a move or up (history, then current): local and mirror lists. */
        fun note(event: RecordedPen, index: Int, down: Boolean): Pair<List<Sample>, List<Sample>> {
            val local = mutableListOf<Sample>(); val mirror = mutableListOf<Sample>()
            if (!down) for (h in 0 until event.historySize) { local += noteLocal(event, index, h); mirror += noteMirror(event, index, h) }
            local += noteLocal(event, index, CURRENT); mirror += noteMirror(event, index, CURRENT)
            return local to mirror
        }

        /** `NoteCanvasView.penDown` and `startMirror`: the channels each looked up. */
        fun noteChannels(event: RecordedPen) = Pair(event.getMotionRange(MotionEvent.AXIS_TILT) != null, event.getMotionRange(MotionEvent.AXIS_ORIENTATION) != null)

        /** `TabletPadView.streamDown`: what `StreamPen.down` got, before `streamX/Y` (unchanged) mapped x and y. */
        fun padStreamDown(e: RecordedPen, i: Int): Sample {
            val timeNs = e.penTimeNanos()
            return Sample(e.getX(i), e.getY(i), e.getPressure(i),
                e.getAxisValue(MotionEvent.AXIS_TILT, i), e.getAxisValue(MotionEvent.AXIS_ORIENTATION, i), timeNs / 1_000_000L, timeNs)
        }

        /** `TabletPadView.streamMove`: what `StreamPen.move` got, before `streamX/Y`. */
        fun padStreamMove(e: RecordedPen, i: Int): List<Sample> {
            val out = mutableListOf<Sample>()
            for (h in 0 until e.historySize) {
                val historyNs = e.penTimeNanos(h)
                out += Sample(e.getHistoricalX(i, h), e.getHistoricalY(i, h), e.getHistoricalPressure(i, h),
                    e.getHistoricalAxisValue(MotionEvent.AXIS_TILT, i, h), e.getHistoricalAxisValue(MotionEvent.AXIS_ORIENTATION, i, h),
                    historyNs / 1_000_000L, historyNs)
            }
            val nowNs = e.penTimeNanos()
            out += Sample(e.getX(i), e.getY(i), e.getPressure(i),
                e.getAxisValue(MotionEvent.AXIS_TILT, i), e.getAxisValue(MotionEvent.AXIS_ORIENTATION, i), nowNs / 1_000_000L, nowNs)
            return out
        }

        /** `TabletPadView.recordWet`: what the kept wet samples' `MeasuredGesture.add` got (no nanoseconds: -1). */
        fun padWet(e: RecordedPen, i: Int): List<Sample> {
            val out = mutableListOf<Sample>()
            for (h in 0 until e.historySize) out += Sample(e.getHistoricalX(i, h), e.getHistoricalY(i, h), e.getHistoricalPressure(i, h),
                e.getHistoricalAxisValue(MotionEvent.AXIS_TILT, i, h), e.getHistoricalAxisValue(MotionEvent.AXIS_ORIENTATION, i, h), e.getHistoricalEventTime(h), -1)
            out += Sample(e.getX(i), e.getY(i), e.getPressure(i), e.getAxisValue(MotionEvent.AXIS_TILT, i), e.getAxisValue(MotionEvent.AXIS_ORIENTATION, i), e.eventTime, -1)
            return out
        }

        /** `NoteCanvasView.isCancelled`: checked on every event. */
        fun noteCancels(action: Int, flags: Int) = action == MotionEvent.ACTION_CANCEL || action == MotionEvent.ACTION_OUTSIDE ||
            (flags and MotionEvent.FLAG_CANCELED) != 0

        /** `TabletPadView.isCanceled` on API 33 and later, read only at the pen's up; `ACTION_CANCEL` releases on its own branch. */
        fun padCancelsAtUp(flags: Int) = (flags and MotionEvent.FLAG_CANCELED) != 0

        /** `TabletPadView.streamDown` and `wetDown`: the channels each looked up. */
        fun padChannels(e: RecordedPen) = Pair(e.getMotionRange(MotionEvent.AXIS_TILT) != null, e.getMotionRange(MotionEvent.AXIS_ORIENTATION) != null)
    }

    companion object {
        /** A pen at pointer 1 (three historical samples and the current one) behind a finger at pointer 0. */
        val pen = listOf(
            Sample(10.5f, 20.25f, .1f, .2f, -1f, 1_000L, 1_000_123_456L),
            Sample(11.5f, 21.25f, .2f, .3f, -.5f, 1_004L, 1_004_999_999L),
            Sample(12.5f, 22.25f, .3f, .4f, 0f, 1_009L, 1_009_000_000L),
            Sample(13.5f, 23.25f, .4f, .5f, .5f, 1_012L, 1_012_500_001L),
        )
        val finger = pen.map { it.copy(x = it.x + 500f, y = it.y + 300f, pressure = 1f, tilt = 0f, orientation = 0f) }
        fun move(tilt: Boolean = true, orientation: Boolean = true) = RecordedPen(listOf(finger, pen), tilt, orientation)
        fun down() = RecordedPen(listOf(finger.takeLast(1), pen.takeLast(1)), actionMasked = MotionEvent.ACTION_DOWN)
        fun noNanos(s: Sample) = s.copy(timeNs = -1)
    }

    /** What the shared sampler reads, as a view loops it: history oldest first then current, or current only. */
    private fun sampled(event: RecordedPen, index: Int, currentOnly: Boolean): List<Sample> {
        val s = PenSampler(); val out = mutableListOf<Sample>()
        s.begin(event)
        fun take() { out += Sample(s.x, s.y, s.pressure, s.tilt, s.orientation, s.timeMs, s.timeNs) }
        if (!currentOnly) for (h in 0 until event.historySize) { s.read(event, index, h); take() }
        s.read(event, index, PenSampler.CURRENT); take()
        return out
    }

    @Test fun theSharedSamplerReadsWhatEachViewReadForBothOfItsConsumers() {
        for (down in listOf(false, true)) {
            val event = if (down) down() else move()
            val shared = sampled(event, 1, currentOnly = down)
            val (local, mirror) = ViewsAt9140124.note(event, 1, down)
            assertEquals(mirror, shared)
            assertEquals(local, shared.map(::noNanos)) // the local gesture never took nanoseconds; its milliseconds are the same
            assertEquals(ViewsAt9140124.padWet(event, 1), sampled(event, 1, currentOnly = false).map(::noNanos))
        }
        assertEquals(ViewsAt9140124.padStreamMove(move(), 1), sampled(move(), 1, currentOnly = false))
        assertEquals(listOf(ViewsAt9140124.padStreamDown(down(), 1)), sampled(down(), 1, currentOnly = true))
        for (t in listOf(true, false)) for (o in listOf(true, false)) {
            val s = PenSampler(); s.begin(move(t, o))
            assertEquals(ViewsAt9140124.noteChannels(move(t, o)), s.hasTilt to s.hasOrientation)
            assertEquals(ViewsAt9140124.padChannels(move(t, o)), s.hasTilt to s.hasOrientation)
        }
    }

    @Test fun theSharedCancelRuleIsTheNotesAndAgreesWithThePadAtEveryUp() {
        val actions = listOf(MotionEvent.ACTION_DOWN, MotionEvent.ACTION_MOVE, MotionEvent.ACTION_UP, MotionEvent.ACTION_POINTER_UP,
            MotionEvent.ACTION_CANCEL, MotionEvent.ACTION_OUTSIDE)
        for (a in actions) for (f in listOf(0, MotionEvent.FLAG_CANCELED, MotionEvent.FLAG_CANCELED or 1)) {
            assertEquals(ViewsAt9140124.noteCancels(a, f), PenSampler.cancels(a, f))
            if (a == MotionEvent.ACTION_UP || a == MotionEvent.ACTION_POINTER_UP) assertEquals(ViewsAt9140124.padCancelsAtUp(f), PenSampler.cancels(a, f))
        }
    }

    @Test fun theNoteFeedsItsGestureAndItsMirrorTheSameSamplesOldestFirst() {
        val (local, mirror) = ViewsAt9140124.note(move(), index = 1, down = false)
        assertEquals(pen.map(::noNanos), local)
        assertEquals(pen, mirror)
        val (downLocal, downMirror) = ViewsAt9140124.note(down(), index = 1, down = true)
        assertEquals(listOf(noNanos(pen.last())), downLocal); assertEquals(listOf(pen.last()), downMirror)
    }

    @Test fun thePadFeedsTheStreamAndItsKeptInkTheSameSamplesOldestFirst() {
        assertEquals(pen, ViewsAt9140124.padStreamMove(move(), 1))
        assertEquals(pen.map(::noNanos), ViewsAt9140124.padWet(move(), 1))
        assertEquals(pen.last(), ViewsAt9140124.padStreamDown(down(), 1))
        assertEquals(listOf(noNanos(pen.last())), ViewsAt9140124.padWet(down(), 1))
    }

    @Test fun aSamplerHeldToAPageKeepsXInsideItAndNothingElse() {
        val pen = RecordedPen(listOf(listOf(Sample(0f, 0f, 0f, 0f, 0f, 0L, 0L)), listOf(Sample(-40f, 7f, 0.5f, 0f, 0f, 1L, 1_000_000L))))
        val s = PenSampler().apply { heldAcross = 10f..90f }
        s.read(pen, 1, PenSampler.CURRENT)
        assertEquals(10f, s.x, 0f); assertEquals(7f, s.y, 0f)
        s.heldAcross = null; s.read(pen, 1, PenSampler.CURRENT)
        assertEquals(-40f, s.x, 0f)
    }

    @Test fun bothViewsLookUpTheSameChannels() {
        for (t in listOf(true, false)) for (o in listOf(true, false)) {
            assertEquals(t to o, ViewsAt9140124.noteChannels(move(t, o)))
            assertEquals(t to o, ViewsAt9140124.padChannels(move(t, o)))
        }
    }

    @Test fun anUpFlaggedCancelledCancelsInBothViewsAndOnlyTheNoteReadsOutside() {
        for (up in listOf(MotionEvent.ACTION_UP, MotionEvent.ACTION_POINTER_UP)) {
            assertEquals(true, ViewsAt9140124.noteCancels(up, MotionEvent.FLAG_CANCELED)); assertEquals(true, ViewsAt9140124.padCancelsAtUp(MotionEvent.FLAG_CANCELED))
            assertEquals(false, ViewsAt9140124.noteCancels(up, 0)); assertEquals(false, ViewsAt9140124.padCancelsAtUp(0))
        }
        assertEquals(true, ViewsAt9140124.noteCancels(MotionEvent.ACTION_CANCEL, 0))
        assertEquals(true, ViewsAt9140124.noteCancels(MotionEvent.ACTION_OUTSIDE, 0))
        assertEquals(false, ViewsAt9140124.noteCancels(MotionEvent.ACTION_MOVE, 0))
    }

    @Test fun theSameSamplesMakeTheSameGestureInEitherView() {
        val mapping = SheetMapping(1.25f, 4f, -9f)
        fun gesture(samples: List<Sample>) = MeasuredGesture(mapping, hasTilt = true, hasOrientation = true).apply {
            samples.forEach { add(it.x, it.y, it.pressure, it.timeMs, it.tilt, it.orientation) }
        }.channels()
        val note = gesture(ViewsAt9140124.note(move(), 1, down = false).first)
        assertEquals(note, gesture(ViewsAt9140124.padWet(move(), 1)))
        assertEquals(listOf(0u, 4u, 9u, 12u), note!!.elapsedMs)
    }
}
