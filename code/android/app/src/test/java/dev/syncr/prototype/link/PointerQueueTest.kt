package dev.syncr.prototype.link

import dev.syncr.core.LinkMessage
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Deepen link v2 T.1.2 to T.1.4: one trackpad queue, one rule at its drain, `ts` from the call, merged waiting motion. */
class PointerQueueTest {
    private val clock = FakeClock(10_000)
    private val out = FakeOut()
    private val scheduler = SendScheduler(out, FeedPump(PenFeed(clock), out, clock), clock)

    private class Gate(var open: Boolean = true) : PointerGate {
        var seq = 0L
        var expired = 0
        override fun nextPointerSeq() = if (open) ++seq else 0
        override fun pointerExpired(): Boolean { expired++; val was = open; open = false; return was }
    }
    private val gate = Gate().also { scheduler.pointerGate = it }

    private fun sent(): List<LinkMessage> = generateSequence { scheduler.next() }.map { Messages.parse(it)!! }.toList()
    private fun pointers(list: List<LinkMessage>) = list.filterIsInstance<LinkMessage.Pointer>()

    @Test fun aPacketCarriesTheTimeItWasHandedOverNotTheTimeItWasWritten() {
        scheduler.queuePointer(PointerInput(click = 1))
        clock.now += 150
        val p = pointers(sent()).single()
        assertEquals(10_000L, p.ts)
        assertEquals(1L, p.seq)
    }

    @Test fun aPacketOlderThanTheLimitStopsPointerModeAndTakesEveryWaitingPacketWithIt() {
        scheduler.queuePointer(PointerInput(click = 1))
        clock.now += 50
        scheduler.queuePointer(PointerInput(click = 1))
        clock.now += SendScheduler.POINTER_MAX_AGE_NS / 1_000_000 - 49 // the first is now one ms past the limit
        assertEquals(listOf<LinkMessage>(LinkMessage.PointerMode(1, false)), sent())
        assertEquals(1, gate.expired)
        // Packets after the rule fired are refused by the session until the app asks for pointer mode again.
        scheduler.queuePointer(PointerInput(click = 1))
        assertTrue(sent().isEmpty())
    }

    @Test fun exactlyTheLimitStillGoes() {
        scheduler.queuePointer(PointerInput(click = 1))
        clock.now += SendScheduler.POINTER_MAX_AGE_NS / 1_000_000
        assertEquals(1, pointers(sent()).size)
        assertEquals(0, gate.expired)
    }

    @Test fun moreThanTheCapWaitingStopsPointerMode() {
        repeat(SendScheduler.POINTER_QUEUE_MAX) { scheduler.queuePointer(PointerInput(click = 1)) }
        assertEquals(SendScheduler.POINTER_QUEUE_MAX, pointers(sent()).size) // the cap itself is fine (clicks are never merged)
        repeat(SendScheduler.POINTER_QUEUE_MAX + 1) { scheduler.queuePointer(PointerInput(click = 1)) }
        assertEquals(listOf<LinkMessage>(LinkMessage.PointerMode(1, false)), sent())
        assertEquals(1, gate.expired)
    }

    @Test fun byBluetoothOnlyPacketsKeepAGapAndWhatWaitsIsMerged() {
        scheduler.pointerGapNs = 11_000_000
        scheduler.queuePointer(PointerInput(dx = 1.0))
        assertEquals(1.0, pointers(sent()).single().dx, 0.0)
        clock.now += 4
        scheduler.queuePointer(PointerInput(dx = 2.0))
        assertTrue("too soon", sent().isEmpty())
        assertEquals("and the link thread knows for how long", 7_000_000L, scheduler.holdNs)
        clock.now += 4
        scheduler.queuePointer(PointerInput(dx = 3.0))
        clock.now += 3
        assertEquals("both moves in one packet", 5.0, pointers(sent()).single().dx, 0.0)
        assertEquals(0L, scheduler.holdNs)
        scheduler.sendControl(LinkMessage.Ping(1, 1))
        assertEquals("nothing else waits for it", 1, sent().size)
    }

    @Test fun theRuleSendsNoOffWhenPointerModeWasNotOn() {
        gate.open = false
        scheduler.queuePointer(PointerInput(click = 1))
        clock.now += 1_000
        assertTrue(sent().isEmpty())
    }

    @Test fun packetsKeepTheirPlaceAmongControlMessages() {
        scheduler.queuePointer(PointerInput(click = 1))
        scheduler.sendControl(LinkMessage.Ping(1, 1))
        scheduler.queuePointer(PointerInput(click = 2))
        val list = sent()
        assertEquals(3, list.size)
        assertEquals(1, (list[0] as LinkMessage.Pointer).click)
        assertEquals(LinkMessage.Ping(1, 1), list[1])
        assertEquals(2, (list[2] as LinkMessage.Pointer).click)
    }

    @Test fun pointerModeOffNeverTrailsAPacketQueuedBeforeIt() {
        scheduler.sendControl(LinkMessage.Pad(true))
        scheduler.queuePointer(PointerInput(dx = 3.0))
        scheduler.sendControl(LinkMessage.PointerMode(1, false))
        assertEquals(listOf(LinkMessage.Pad(true), LinkMessage.PointerMode(1, false)), sent())
        // Nothing counted twice: the cap still allows a full queue afterwards.
        repeat(SendScheduler.POINTER_QUEUE_MAX) { scheduler.queuePointer(PointerInput(click = 1)) }
        assertEquals(SendScheduler.POINTER_QUEUE_MAX, pointers(sent()).size)
    }

    @Test fun motionThatWaitedGoesAsOnePacketWithTheSameTravelAndTheNewestStamp() {
        scheduler.queuePointer(PointerInput(dx = 1.5, dy = -2.0))
        clock.now += 8
        scheduler.queuePointer(PointerInput(dx = 2.0, dy = 4.0, sx = 0.0))
        clock.now += 8
        scheduler.queuePointer(PointerInput(dx = -0.5, dy = 1.0))
        val p = pointers(sent()).single()
        assertEquals(3.0, p.dx, 0.0); assertEquals(3.0, p.dy, 0.0)
        assertEquals(10_016L, p.ts)
        assertEquals(1L, p.seq) // one packet, one seq
    }

    @Test fun aClickAButtonChangeOrAScrollEndIsNeverMergedOrMoved() {
        val inputs = listOf(
            PointerInput(dx = 1.0), PointerInput(dx = 1.0),
            PointerInput(click = 1),
            PointerInput(dx = 2.0), PointerInput(dx = 2.0, buttons = 1), PointerInput(dx = 2.0, buttons = 1),
            PointerInput(dx = 1.0, buttons = 0),
            PointerInput(sy = 3.0), PointerInput(sy = 3.0, scrollEnd = true), PointerInput(sy = 1.0),
        )
        inputs.forEach(scheduler::queuePointer)
        val got = pointers(sent())
        assertEquals(listOf(2.0, 0.0, 2.0, 2.0, 2.0, 1.0, 0.0, 0.0, 0.0), got.map { it.dx })
        assertEquals(listOf(0, 0, 0, 1, 1, 0, 0, 0, 0), got.map { it.buttons })
        assertEquals(listOf(0, 1, 0, 0, 0, 0, 0, 0, 0), got.map { it.click })
        assertEquals(listOf(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 3.0, 3.0, 1.0), got.map { it.sy })
        assertEquals(listOf(false, false, false, false, false, false, false, true, false), got.map { it.scrollEnd })
        assertEquals((1L..9L).toList(), got.map { it.seq })
        assertEquals(inputs.sumOf { it.dx }, got.sumOf { it.dx }, 0.0)
        assertEquals(inputs.sumOf { it.sy }, got.sumOf { it.sy }, 0.0)
    }

    @Test fun aSumPastTheBoundIsSplitAndKeepsTheTravel() {
        val big = POINTER_BOUND * 0.6
        repeat(3) { scheduler.queuePointer(PointerInput(dx = big, dy = -big)) }
        val got = pointers(sent())
        assertEquals(3, got.size)
        assertTrue(got.all { kotlin.math.abs(it.dx) <= POINTER_BOUND })
        assertEquals(3 * big, got.sumOf { it.dx }, 1e-9)
        assertEquals(-3 * big, got.sumOf { it.dy }, 1e-9)
    }

    @Test fun mergeRefusesWhatMustStayApart() {
        assertNull(SendScheduler.merge(PointerInput(dx = 1.0), PointerInput(click = 1)))
        assertNull(SendScheduler.merge(PointerInput(click = 3), PointerInput(dx = 1.0)))
        assertNull(SendScheduler.merge(PointerInput(dx = 1.0, buttons = 1), PointerInput(dx = 1.0)))
        assertNull(SendScheduler.merge(PointerInput(sx = 1.0, scrollEnd = true), PointerInput(sx = 1.0)))
        assertNull(SendScheduler.merge(PointerInput(dx = 1.0), PointerInput(sy = 1.0))) // motion and scroll stay in their order
        assertNull(SendScheduler.merge(PointerInput(sy = 1.0), PointerInput(dx = 1.0)))
        assertEquals(PointerInput(dx = 2.0, dy = 1.0, buttons = 1), SendScheduler.merge(PointerInput(dx = 1.0, buttons = 1), PointerInput(dx = 1.0, dy = 1.0, buttons = 1)))
        assertEquals(PointerInput(sx = 1.0, sy = 3.0), SendScheduler.merge(PointerInput(sy = 1.0), PointerInput(sx = 1.0, sy = 2.0)))
    }

    @Test fun penPacketsMergeToTheLaterOneAndNeverWithAFingers() {
        val hover1 = PointerInput(ax = 0.1, ay = 0.2); val hover2 = PointerInput(ax = 0.3, ay = 0.4)
        val touch = PointerInput(buttons = 1, ax = 0.5, ay = 0.6)
        assertEquals(hover2, SendScheduler.merge(hover1, hover2))
        assertEquals(touch, SendScheduler.merge(PointerInput(buttons = 1, ax = 0.4, ay = 0.4), touch))
        assertNull(SendScheduler.merge(hover1, touch)) // the press and the lift stay where they were
        assertNull(SendScheduler.merge(touch, hover1))
        assertNull(SendScheduler.merge(hover1, PointerInput(dx = 1.0))) // a pen's place is not a finger's motion
        assertNull(SendScheduler.merge(PointerInput(dx = 1.0), hover1))
        assertNull(SendScheduler.merge(PointerInput(sy = 1.0), hover1))
    }

    @Test fun aPenPressAndLiftStayWhereTheyHappenedAndWhatMovedBetweenIsOnePacket() {
        fun pen(buttons: Int, x: Double) = PointerInput(buttons = buttons, ax = x, ay = x)
        listOf(pen(0, 0.05), pen(1, 0.1), pen(1, 0.2), pen(1, 0.3), pen(0, 0.4), pen(0, 0.5), pen(0, 0.6)).forEach(scheduler::queuePointer)
        val got = pointers(sent())
        assertEquals(listOf(0.05, 0.1, 0.3, 0.4, 0.6), got.map { it.ax })
        assertEquals(listOf(0, 1, 1, 0, 0), got.map { it.buttons })
        assertTrue(got.all { it.dx == 0.0 && it.dy == 0.0 })
    }

    @Test fun aFingerReleaseDoesNotDragTheMotionThatFollowsIt() {
        scheduler.queuePointer(PointerInput(buttons = 1))
        assertEquals(1, pointers(sent()).size)
        listOf(PointerInput(dx = 1.0), PointerInput(dx = 2.0), PointerInput(dx = 3.0)).forEach(scheduler::queuePointer)
        assertEquals(listOf(1.0, 5.0), pointers(sent()).map { it.dx }) // the release alone, then the motion as one
    }

    @Test fun aButtonLeftDownWhenPointerModeChangesIsForgotten() {
        scheduler.queuePointer(PointerInput(buttons = 1, ax = 0.1, ay = 0.1))
        assertEquals(1, pointers(sent()).size)
        scheduler.sendControl(LinkMessage.PointerMode(1, false))
        scheduler.sendControl(LinkMessage.PointerMode(1, true))
        scheduler.queuePointer(PointerInput(buttons = 1, ax = 0.2, ay = 0.2))
        scheduler.queuePointer(PointerInput(buttons = 1, ax = 0.3, ay = 0.3))
        assertEquals(listOf(0.2, 0.3), pointers(sent()).map { it.ax }) // a press again, so it goes alone
    }

    @Test fun aPenPacketNeedsBothPlacesWithinTheScreen() {
        assertTrue(PointerInput(ax = 0.0, ay = 1.0).valid())
        assertFalse(PointerInput(ax = 0.5).valid())
        assertFalse(PointerInput(ax = 1.1, ay = 0.5).valid())
        assertFalse(PointerInput(ax = Double.NaN, ay = 0.5).valid())
    }

    @Test fun aClosedGateDropsThePacketAndWritesNothing() {
        gate.open = false
        scheduler.queuePointer(PointerInput(dx = 1.0))
        assertNull(scheduler.next())
    }
}
