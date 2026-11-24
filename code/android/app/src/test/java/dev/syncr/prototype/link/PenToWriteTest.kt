package dev.syncr.prototype.link

import dev.syncr.core.Brush
import dev.syncr.core.BrushFamily
import dev.syncr.core.BrushSize
import dev.syncr.core.CoordinateSpace
import dev.syncr.core.InkColour
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** Pen event to socket write is timed in microseconds from nanosecond stamps (deepen-link-v2 H.2). */
class PenToWriteTest {
    private class NsClock(var ns: Long) : Clock {
        override fun nowMs() = ns / 1_000_000
        override fun nowNs() = ns
    }

    private val clock = NsClock(5_000_000_000L)
    private val feed = PenFeed(clock).also { it.enabled = true }
    private val pump = FeedPump(feed, FakeOut(), clock)
    /** The frame body kind of a samples frame (`FeedPump`'s private BODY_SAMPLES). */
    private val SAMPLES = 2
    private val brush = Brush(BrushFamily.PEN, BrushSize.MEDIUM, InkColour.INK)

    @Test fun theDelayIsMeasuredToTheMicrosecondNotRoundedToAMillisecond() {
        feed.begin("n", "s", "id", brush, CoordinateSpace.CANVAS, 0, false, false, false)
        feed.sample(1f, 2f, .5f, 0f, 0f, 4_999, 4_999_250_000L) // the event, 750 us before the write below
        feed.flush()
        pump.pump()
        clock.ns = 5_000_000_000L
        assertEquals(750L, pump.onFrameWritten(SAMPLES, 0))
    }

    @Test fun aCallerWithOnlyMillisecondsStillGetsAMeasurement() {
        feed.begin("n", "s", "id", brush, CoordinateSpace.CANVAS, 0, false, false, false)
        feed.sample(1f, 2f, .5f, 0f, 0f, 4_998) // no ns stamp: the ms one, scaled
        feed.flush()
        pump.pump()
        clock.ns = 5_000_000_000L
        assertEquals(2_000L, pump.onFrameWritten(SAMPLES, 0))
    }

    @Test fun onlySampleFramesAreTimed() {
        assertNull(pump.onFrameWritten(SAMPLES + 1, 0))
    }

    @Test fun theSummaryKeepsTheMicroseconds() {
        val s = LatencyStats()
        s.add(812); s.add(1_250); s.add(2_104)
        assertEquals("n=3 p50=1.250ms p95=1.250ms max=2.104ms", s.summary())
    }
}
