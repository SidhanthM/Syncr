package dev.syncr.prototype.link

import dev.syncr.core.LinkMessage
import org.junit.Assert.*
import org.junit.Test

class PointerProtocolTest {
    @Test fun extensionRoundTripsWithoutChangingTheNoteLinkVersion() {
        for (control in listOf(testPointerMode(true), LinkMessage.PointerState(1, false, "Allow on Mac"),
            testPointer(7, PointerInput(dx = -1.25, dy = 9.0, sx = 2.0, sy = -8.5, buttons = 1, click = 3)),
            testPointer(8, PointerInput(scrollEnd = true)))) {
            assertEquals(control, Messages.parse(control.encode()))
        }
        assertEquals(1, Messages.VERSION)
    }

    @Test fun scrollEndIsAnOptionalKeyAbsentFromOrdinaryPackets() {
        val plain = String(testPointer(1, PointerInput(dx = 1.0)).encode())
        assertFalse(plain.contains("\"se\""))
        assertTrue(String(testPointer(2, PointerInput(scrollEnd = true)).encode()).contains("\"se\":true"))
    }

    @Test fun waitsForCapabilityAndApprovalAndStopsOnModeExit() {
        val h = SessionHarness()
        try {
            h.session.setPointer(true)
            h.scheduler.queuePointer(PointerInput(click = 1))
            assertTrue(h.controls().isEmpty())
            h.session.start(); h.drain(); h.mac(LinkMessage.Welcome(1, "Test Mac", MAC_ID, 7)); h.drain()
            h.scheduler.queuePointer(PointerInput(click = 1))
            assertTrue(h.controls().isEmpty()) // old Mac: no extension advertisement, no input
            h.mac(LinkMessage.PointerState(1, false, "Allow on Mac"))
            assertEquals(testPointerMode(true), h.controls().single())
            h.scheduler.queuePointer(PointerInput(click = 1))
            assertTrue(h.controls().isEmpty()) // capability alone is not approval
            h.mac(LinkMessage.PointerState(1, true, "Ready"))
            h.scheduler.queuePointer(PointerInput(dx = 5.0))
            assertEquals(testPointer(1, PointerInput(dx = 5.0)), h.controls().single())
            h.session.setPointer(false)
            h.scheduler.queuePointer(PointerInput(click = 1))
            assertEquals(listOf(testPointerMode(false)), h.controls())
        } finally { h.cleanup() }
    }

    @Test fun packetsCarryThePhoneClockOnlyWhenTheMacSaidItReadsIt() {
        val stamped = testPointer(3, PointerInput(dx = 2.0), ts = 123_456L)
        assertEquals(stamped, Messages.parse(stamped.encode()))
        assertFalse(String(testPointer(1, PointerInput(dx = 1.0)).encode()).contains("\"ts\""))
        assertEquals(true, (testHello("x", "p".repeat(32), null, 1, ptime = true).json())["ptime"])
        assertFalse(testHello("x", "p".repeat(32), null, 0).json().containsKey("ptime"))
        assertFalse(LinkMessage.Welcome(1, "Mac", MAC_ID, 1).json().containsKey("ptime"))
        assertTrue((Messages.parse(LinkMessage.Welcome(1, "Mac", MAC_ID, 1, ptime = true).encode()) as LinkMessage.Welcome).ptime)

        fun run(welcome: LinkMessage.Welcome): LinkMessage.Pointer {
            val h = SessionHarness()
            try {
                h.session.setPointer(true)
                h.session.start(); h.drain(); h.mac(welcome); h.drain()
                h.mac(LinkMessage.PointerState(1, true, "Ready"))
                h.drain()
                h.clock.now = 5_000
                h.scheduler.queuePointer(PointerInput(dx = 5.0))
                return h.controls().single() as LinkMessage.Pointer
            } finally { h.cleanup() }
        }
        val told = run(LinkMessage.Welcome(1, "Test Mac", MAC_ID, 7, ptime = true))
        assertEquals(5_000L, told.ts) // the phone's own clock at the moment the packet was made
        assertNull(run(LinkMessage.Welcome(1, "Test Mac", MAC_ID, 7)).ts)           // an old Mac: today's packet
    }

    @Test fun aQueueThatFellBehindEndsPointerModeUntilTheAppAsksAgain() {
        val h = SessionHarness()
        try {
            h.session.setPointer(true)
            h.session.start(); h.drain(); h.mac(LinkMessage.Welcome(1, "Test Mac", MAC_ID, 7, ptime = true)); h.drain()
            h.mac(LinkMessage.PointerState(1, true, "Ready"))
            h.drain()
            h.scheduler.queuePointer(PointerInput(dx = 5.0))
            h.clock.now += SendScheduler.POINTER_MAX_AGE_NS / 1_000_000 + 1
            assertEquals(listOf(testPointerMode(false)), h.controls())
            h.scheduler.queuePointer(PointerInput(dx = 5.0))
            assertTrue(h.controls().isEmpty()) // nothing trails the off
            h.session.setPointer(true) // Retry
            assertEquals(listOf(testPointerMode(true)), h.controls())
        } finally { h.cleanup() }
    }

    @Test fun helloAsksForPointerStampsOnlyAtLinkV1() {
        val h = SessionHarness()
        try {
            h.session.start()
            val hello = h.controls().filterIsInstance<LinkMessage.Hello>().single()
            assertEquals(hello.v >= 1, hello.ptime)
        } finally { h.cleanup() }
    }

    @Test fun rejectsUnboundedOrAmbiguousInput() {
        val base = """{"t":"pointer","v":1,"seq":1,"dx":0,"dy":0,"sx":0,"sy":0,"buttons":0,"click":0}"""
        for (bad in listOf(base.replace("\"v\":1", "\"v\":2"), base.replace("\"seq\":1", "\"seq\":0"),
            base.replace("\"dx\":0", "\"dx\":2049"), base.replace("\"dy\":0", "\"dy\":true"),
            base.replace("\"buttons\":0", "\"buttons\":4294967296"), base.replace("\"click\":0", "\"click\":4"))) {
            assertThrows(LinkProtocolException::class.java) { Messages.parse(byteArrayOf(Wire.KIND_CONTROL.toByte()) + bad.toByteArray()) }
        }
        assertFalse(PointerInput(dx = Double.NaN).valid())
    }
}
