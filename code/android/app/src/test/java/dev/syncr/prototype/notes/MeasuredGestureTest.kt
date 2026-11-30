package dev.syncr.prototype.notes

import org.junit.Assert.*
import org.junit.Test

/** Pins what a measured gesture keeps, value for value, whatever it stores them in. */
class MeasuredGestureTest {
    private val halfPi = (Math.PI / 2).toFloat()
    private val pi = Math.PI.toFloat()

    @Test fun clampsPressureTiltAndOrientationAndMapsWithTheFrozenMapping() {
        val g = MeasuredGesture(SheetMapping(1.7f, -13.25f, 401.5f), hasTilt = true, hasOrientation = true)
        assertTrue(g.add(100.3f, 200.7f, -.5f, 5_000, -1f, -4f))
        assertTrue(g.add(101.9f, 199.1f, 1.5f, 5_004, 2f, 4f))
        assertTrue(g.add(102.2f, 198.4f, .4375f, 5_004, .3f, -.7f))
        val c = g.channels()!!
        assertEquals(listOf((100.3f + 13.25f) / 1.7f, (101.9f + 13.25f) / 1.7f, (102.2f + 13.25f) / 1.7f), c.x)
        assertEquals(listOf((200.7f - 401.5f) / 1.7f, (199.1f - 401.5f) / 1.7f, (198.4f - 401.5f) / 1.7f), c.y)
        assertEquals(listOf(0f, 1f, .4375f), c.pressure)
        assertEquals(listOf(0u, 4u, 4u), c.elapsedMs)
        assertEquals(listOf(0f, halfPi, .3f), c.tilt)
        assertEquals(listOf(-pi, pi, -.7f), c.orientation)
    }

    @Test fun channelsAreThereOnlyWhenTheDeviceHasThem() {
        val none = MeasuredGesture(SheetMapping(1f, 0f, 0f))
        // Without the channel, its value is not judged: a NaN tilt is ignored, not a reason to cancel.
        assertTrue(none.add(1f, 2f, .5f, 10, Float.NaN, Float.NaN))
        assertNull(none.channels()!!.tilt); assertNull(none.channels()!!.orientation)
        val tiltOnly = MeasuredGesture(SheetMapping(1f, 0f, 0f), hasTilt = true)
        assertTrue(tiltOnly.add(1f, 2f, .5f, 10, .25f, Float.NaN))
        assertEquals(listOf(.25f), tiltOnly.channels()!!.tilt); assertNull(tiltOnly.channels()!!.orientation)
        val orientationOnly = MeasuredGesture(SheetMapping(1f, 0f, 0f), hasOrientation = true)
        assertFalse(orientationOnly.add(1f, 2f, .5f, 10, 0f, Float.POSITIVE_INFINITY)); assertNull(orientationOnly.channels())
        val tilted = MeasuredGesture(SheetMapping(1f, 0f, 0f), hasTilt = true)
        assertFalse(tilted.add(1f, 2f, .5f, 10, Float.NaN, 0f)); assertTrue(tilted.cancelled)
    }

    @Test fun elapsedTimeFitsAUIntToTheLastMillisecondAndAnEmptyGestureHasNoChannels() {
        assertNull(MeasuredGesture(SheetMapping(1f, 0f, 0f)).channels())
        val g = MeasuredGesture(SheetMapping(1f, 0f, 0f))
        assertTrue(g.add(0f, 0f, 1f, 1_000L))
        assertTrue(g.add(0f, 0f, 1f, 1_000L + UInt.MAX_VALUE.toLong()))
        assertEquals(listOf(0u, UInt.MAX_VALUE), g.channels()!!.elapsedMs)
        assertFalse(g.add(0f, 0f, 1f, 1_001L + UInt.MAX_VALUE.toLong())); assertNull(g.channels())
        // Back past the start, or behind the previous sample, cancels; the same time again is fine.
        val back = MeasuredGesture(SheetMapping(1f, 0f, 0f))
        assertTrue(back.add(0f, 0f, 1f, 50)); assertTrue(back.add(0f, 0f, 1f, 50)); assertFalse(back.add(0f, 0f, 1f, 49))
        assertNull(back.channels())
    }

    @Test fun aLongStrokeKeepsEveryValueExactlyAndTheCapCancelsAtOneMore() {
        val m = SheetMapping(.37f, 12.5f, -88f)
        val n = 5_000
        val g = MeasuredGesture(m, limit = n, hasTilt = true, hasOrientation = true)
        val xs = FloatArray(n) { 3f + it * 0.731f }; val ys = FloatArray(n) { 900f - it * 0.113f }
        for (i in 0 until n) assertTrue(g.add(xs[i], ys[i], (i % 97) / 96f, 7_000L + i * 3L, (i % 13) / 9f, (i % 29) / 4f - 3.5f))
        val c = g.channels()!!
        assertEquals(List(n) { (xs[it] - m.tx) / m.scale }, c.x)
        assertEquals(List(n) { (ys[it] - m.ty) / m.scale }, c.y)
        assertEquals(List(n) { ((it % 97) / 96f).coerceIn(0f, 1f) }, c.pressure)
        assertEquals(List(n) { (it * 3).toUInt() }, c.elapsedMs)
        assertEquals(List(n) { ((it % 13) / 9f).coerceIn(0f, halfPi) }, c.tilt)
        assertEquals(List(n) { ((it % 29) / 4f - 3.5f).coerceIn(-pi, pi) }, c.orientation)
        // The channels are a copy: more samples do not change what was handed out.
        assertFalse(g.add(0f, 0f, 1f, 7_000L + n * 3L))
        assertEquals(n, c.x.size); assertNull(g.channels()); assertFalse(g.add(0f, 0f, 1f, 99_999))
    }

    @Test fun cancelForgetsEverything() {
        val g = MeasuredGesture(SheetMapping(1f, 0f, 0f), hasTilt = true)
        repeat(10) { assertTrue(g.add(it.toFloat(), 0f, 1f, it.toLong(), .1f)) }
        g.cancel()
        assertTrue(g.cancelled); assertNull(g.channels()); assertFalse(g.add(0f, 0f, 1f, 20, .1f))
    }

    /**
     * The JVM's own count of bytes this thread allocated. It bounds the host, not the phone: only the phone can measure ART's
     * allocations and its collector (Android Studio's allocation tracker, or `dumpsys meminfo` across a long stroke).
     */
    @Test fun addingSamplesWithinTheArraysAllocatesNothingOnTheJvm() {
        // By reflection: the unit tests compile against android.jar, which has no java.lang.management.
        val threads = Class.forName("java.lang.management.ManagementFactory").getMethod("getThreadMXBean").invoke(null)
        val allocated = Class.forName("com.sun.management.ThreadMXBean").getMethod("getCurrentThreadAllocatedBytes")
        fun allocatedBytes() = allocated.invoke(threads) as Long
        val n = 4_000
        fun stroke(g: MeasuredGesture) { for (i in 0 until n) g.add(i * .5f, i * .25f, .5f, i.toLong(), .3f, .2f) }
        repeat(20) { stroke(MeasuredGesture(SheetMapping(2f, 1f, 1f), hasTilt = true, hasOrientation = true)) } // warm the JIT
        val g = MeasuredGesture(SheetMapping(2f, 1f, 1f), hasTilt = true, hasOrientation = true)
        stroke(g) // grows once to hold n
        val grown = g.capacity
        val more = MeasuredGesture(SheetMapping(2f, 1f, 1f), limit = 2 * n, hasTilt = true, hasOrientation = true)
        stroke(more); more.cancel() // the same shape of work, then measured on a gesture with room
        val roomy = MeasuredGesture(SheetMapping(2f, 1f, 1f), limit = 1_000_000, hasTilt = true, hasOrientation = true)
        var added = 0
        while (roomy.capacity < n) { roomy.add(0f, 0f, .5f, 0, .3f, .2f); added++ }
        val filled = roomy.capacity
        val room = filled - added
        allocatedBytes()
        val before = allocatedBytes()
        for (i in 0 until room) roomy.add(i * .5f, i * .25f, .5f, i.toLong(), .3f, .2f)
        val bytes = allocatedBytes() - before
        assertEquals(filled, roomy.capacity) // no growth within the arrays
        assertTrue(room > 1_000)
        assertTrue("allocated $bytes bytes for $room samples", bytes < 4_096)
        // Growth only doubles, up to the cap, and never past it.
        assertTrue("grew to $grown for $n", grown in n..2 * n)
        val capped = MeasuredGesture(SheetMapping(1f, 0f, 0f), limit = 700)
        repeat(700) { assertTrue(capped.add(0f, 0f, 1f, it.toLong())) }
        assertEquals(700, capped.capacity); assertFalse(capped.add(0f, 0f, 1f, 701))
    }

    @Test fun resetReusesTheArraysAndForgetsTheLastGesture() {
        val g = MeasuredGesture(SheetMapping(1f, 0f, 0f))
        repeat(2_000) { g.add(it.toFloat(), 0f, 1f, it.toLong()) } // no tilt: only the four channels grow
        val grown = g.capacity
        val handedOut = g.channels()!!
        g.reset(SheetMapping(2f, 0f, 0f), hasTilt = true, hasOrientation = true)
        assertEquals(grown, g.capacity); assertFalse(g.cancelled); assertNull(g.channels())
        repeat(grown) { assertTrue(g.add(2f * it, 4f, .5f, 9_000L + it, .2f, .3f)) } // the tilt arrays were sized to the others
        val c = g.channels()!!
        assertEquals(grown, c.x.size); assertEquals(1f, c.x[1]); assertEquals(0u, c.elapsedMs[0]); assertEquals(List(grown) { .2f }, c.tilt)
        assertEquals(2_000, handedOut.x.size); assertEquals(1f, handedOut.x[1]); assertNull(handedOut.tilt)
        g.cancel()
        g.reset(SheetMapping(1f, 0f, 0f), hasTilt = false, hasOrientation = false)
        assertTrue(g.add(0f, 0f, 1f, 3)) // after a cancel, and with a time before the last gesture's
        assertNull(g.channels()!!.tilt)
    }
}
