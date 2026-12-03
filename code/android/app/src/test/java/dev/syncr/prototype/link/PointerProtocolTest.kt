package dev.syncr.prototype.link

import dev.syncr.core.LinkMessage
import org.junit.Assert.*
import org.junit.Test

class PointerProtocolTest {
    @Test fun waitsForCapabilityAndApprovalAndStopsOnModeExit() {
        val h = SessionHarness()
        try {
            h.wishes.pointer(true)
            h.scheduler.queuePointer(PointerInput(click = 1))
            assertTrue(h.controls().isEmpty())
            h.session.start(); h.drain(); h.welcome(); h.drain()
            h.scheduler.queuePointer(PointerInput(click = 1))
            assertTrue(h.controls().isEmpty()) // no extension advertisement yet: no input
            h.mac(LinkMessage.PointerState(1, false, "Allow on Mac"))
            assertEquals(testPointerMode(true), h.controls().single())
            h.scheduler.queuePointer(PointerInput(click = 1))
            assertTrue(h.controls().isEmpty()) // capability alone is not approval
            h.mac(LinkMessage.PointerState(1, true, "Ready"))
            h.scheduler.queuePointer(PointerInput(dx = 5.0))
            assertEquals(testPointer(1, PointerInput(dx = 5.0), h.clock.now), h.controls().single())
            h.wishes.pointer(false)
            h.scheduler.queuePointer(PointerInput(click = 1))
            assertEquals(listOf(testPointerMode(false)), h.controls())
        } finally { h.cleanup() }
    }

    @Test fun packetsCarryThePhoneClock() {
        val h = SessionHarness()
        try {
            h.wishes.pointer(true)
            h.session.start(); h.drain(); h.welcome(); h.drain()
            h.mac(LinkMessage.PointerState(1, true, "Ready"))
            h.drain()
            h.clock.now = 5_000
            h.scheduler.queuePointer(PointerInput(dx = 5.0))
            assertEquals(5_000L, (h.controls().single() as LinkMessage.Pointer).ts) // the phone's own clock when the packet was made
        } finally { h.cleanup() }
    }

    @Test fun aQueueThatFellBehindEndsPointerModeUntilTheAppAsksAgain() {
        val h = SessionHarness()
        try {
            h.wishes.pointer(true)
            h.session.start(); h.drain(); h.welcome(); h.drain()
            h.mac(LinkMessage.PointerState(1, true, "Ready"))
            h.drain()
            h.scheduler.queuePointer(PointerInput(dx = 5.0))
            h.clock.now += SendScheduler.POINTER_MAX_AGE_NS / 1_000_000 + 1
            assertEquals(listOf(testPointerMode(false)), h.controls())
            h.scheduler.queuePointer(PointerInput(dx = 5.0))
            assertTrue(h.controls().isEmpty()) // nothing trails the off
            h.wishes.pointer(true) // Retry
            assertEquals(listOf(testPointerMode(true)), h.controls())
        } finally { h.cleanup() }
    }

    @Test fun aPointerInputThatIsNotFiniteIsNotValid() {
        assertFalse(PointerInput(dx = Double.NaN).valid())
    }
}
