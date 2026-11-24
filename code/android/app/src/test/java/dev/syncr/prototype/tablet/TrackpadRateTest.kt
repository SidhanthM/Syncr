package dev.syncr.prototype.tablet

import dev.syncr.prototype.link.PointerInput
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.sin

/**
 * Deepen link v2 T.4: the trackpad's touch moves arrive at the touch rate once dispatch is unbuffered, not once per display frame.
 * One recorded path (a slow-fast-slow swipe, a tap, a double-tap drag, a two-finger scroll, a two-finger tap) is fed to
 * [TrackpadGesture] and [TrackpadResponse] at 60, 120 and 240 events a second, with whole-millisecond event times as Android gives;
 * cursor travel, scroll travel and the click sequence must agree within 2%.
 */
class TrackpadRateTest {
    private data class Out(val travel: Double, val net: Pair<Double, Double>, val scroll: Double, val clicks: List<Int>, val buttons: List<Int>, val packets: Int)

    /** Time in ms from the start; a step happens at each sample of [hz]. Contacts in dp, as `TrackpadView` passes them. */
    private fun run(hz: Int): Out {
        val response = TrackpadResponse()
        val emitted = ArrayList<PointerInput>()
        var now = 0L
        val gesture = TrackpadGesture(8f, 300L) { emitted += response.apply(it, now) }
        fun at(ms: Double) = ms.toLong() // MotionEvent.eventTime: whole ms
        val step = 1000.0 / hz
        fun down(t: Double, pts: List<PadContact>) { now = at(t); response.reset(now); gesture.down(pts, now) }
        fun up(t: Double, remaining: List<PadContact>, last: List<PadContact>) { now = at(t); gesture.move(last); gesture.up(remaining, now); response.reset(now) }
        fun moves(t0: Double, ms: Double, path: (Double) -> List<PadContact>) {
            var t = t0 + step
            while (t <= t0 + ms + 1e-9) { now = at(t); gesture.move(path((t - t0) / ms)); t += step }
        }
        // 1. A swipe: slow start, fast middle, slow end, 600 ms, along a curve.
        fun swipe(f: Double): List<PadContact> {
            val s = (1 - cos(PI * f)) / 2 // eased
            return listOf(PadContact(1, (40 + 260 * s).toFloat(), (300 - 120 * sin(PI * s) - 60 * s).toFloat()))
        }
        down(0.0, swipe(0.0)); moves(0.0, 600.0, ::swipe); up(600.0 + step, emptyList(), swipe(1.0))
        // 2. A tap (click), then later a double-tap drag: tap, then down again within the double-tap time and move.
        val tapAt = listOf(PadContact(2, 200f, 200f))
        down(1000.0, tapAt); up(1060.0, emptyList(), tapAt)
        down(1500.0, tapAt); up(1550.0, emptyList(), tapAt)
        fun drag(f: Double) = listOf(PadContact(3, (200 + 150 * f).toFloat(), (200 + 40 * f).toFloat()))
        down(1700.0, drag(0.0)); moves(1700.0, 300.0, ::drag); up(2000.0 + step, emptyList(), drag(1.0))
        // 3. Two-finger scroll, 400 ms, then a two-finger tap (right click).
        fun two(f: Double): List<PadContact> { val y = (400 - 250 * (1 - cos(PI * f)) / 2).toFloat(); return listOf(PadContact(4, 150f, y), PadContact(5, 220f, y)) }
        down(3000.0, two(0.0).take(1)); down(3005.0, two(0.0)); moves(3005.0, 400.0, ::two)
        up(3405.0 + step, two(1.0).take(1), two(1.0)); up(3410.0 + step, emptyList(), two(1.0).take(1))
        val pair = listOf(PadContact(6, 150f, 300f), PadContact(7, 220f, 300f))
        down(4000.0, pair.take(1)); down(4004.0, pair); up(4060.0, pair.take(1), pair); up(4064.0, emptyList(), pair.take(1))

        return Out(emitted.sumOf { hypot(it.dx, it.dy) }, emitted.sumOf { it.dx } to emitted.sumOf { it.dy },
            emitted.sumOf { hypot(it.sx, it.sy) }, emitted.map { it.click }.filter { it != 0 },
            emitted.map { it.buttons }.fold(listOf()) { acc, b -> if (acc.lastOrNull() == b) acc else acc + b }, emitted.size)
    }

    private fun within(a: Double, b: Double, what: String) {
        val d = abs(a - b) / maxOf(abs(a), abs(b), 1e-9)
        assertTrue("$what differs by ${"%.2f".format(d * 100)}% ($a against $b)", d <= 0.02)
    }

    @Test fun travelAndClicksAgreeAt60120And240EventsASecond() {
        val runs = listOf(60, 120, 240).associateWith(::run)
        runs.forEach { (hz, o) -> println("TRACKPAD-RATE hz=$hz packets=${o.packets} travel=%.1f net=(%.1f, %.1f) scroll=%.1f clicks=${o.clicks} buttons=${o.buttons}".format(o.travel, o.net.first, o.net.second, o.scroll)) }
        val ref = runs.getValue(60)
        for (hz in listOf(120, 240)) {
            val o = runs.getValue(hz)
            within(ref.travel, o.travel, "cursor travel at $hz Hz")
            within(ref.scroll, o.scroll, "scroll travel at $hz Hz")
            assertEquals("clicks at $hz Hz", ref.clicks, o.clicks)
            assertEquals("button changes at $hz Hz", ref.buttons, o.buttons)
        }
        assertEquals(listOf(1, 1, 3, 2), ref.clicks) // click, click (too late for a double), drag start, right click
        // Where the cursor ends: the acceleration curve is sampled more finely at a higher rate (it converges: 1490 at 500 Hz), so
        // 60 against 240 is about 2.1% apart in x. The phone's real change is display rate (120 Hz) to touch rate (240 Hz).
        val (a, b) = runs.getValue(120) to runs.getValue(240)
        within(a.net.first, b.net.first, "net x, 120 against 240 Hz"); within(a.net.second, b.net.second, "net y, 120 against 240 Hz")
    }
}
