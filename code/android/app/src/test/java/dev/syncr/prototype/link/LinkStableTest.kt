package dev.syncr.prototype.link

import dev.syncr.core.LinkMessage
import dev.syncr.core.Brush
import dev.syncr.core.BrushFamily
import dev.syncr.core.BrushSize
import dev.syncr.core.CoordinateSpace
import dev.syncr.core.InkColour
import java.io.File
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import dev.syncr.prototype.link.FakeClock.Companion.LINK
import dev.syncr.prototype.link.FakeClock.Companion.READER
import dev.syncr.prototype.link.FakeClock.Companion.WATCH
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Link part K on the host: a real [LinkClient] over loopback against [FakeMac], with short limits, on a [FakeClock]: time passes
 * only where a test moves it, so a retry or a close that happens with the clock still did not wait for any. The limits themselves (5 s active, 12 s idle) are what the joined fault test (FaultTest) runs against the real Mac.
 */
class LinkStableTest {
    private val mac = FakeMac()
    private val clock = FakeClock()
    private val store = MemoryStore()
    private val notes = NotesFixture()
    private val out = FakeOut()
    private val feed = PenFeed(clock)
    private val delivery = StrokeDelivery.scratch()
    private val ids = AtomicInteger()
    private val pool = IdPool({ dev.syncr.core.newId() })
    private val temp: File = Files.createTempDirectory("syncr-stable-").toFile()
    private val statuses = CopyOnWriteArrayList<Pair<Long, SessionStatus>>()
    private val logs = CopyOnWriteArrayList<String>()
    private val targets = CopyOnWriteArrayList<StreamTarget>()
    private val connects = CopyOnWriteArrayList<Long>()
    private val clients = ArrayList<LinkClient>()
    private val brush = Brush(BrushFamily.PEN, BrushSize.SMALL, InkColour.INK)

    private fun client(
        staleMs: Long = 12_000, staleActiveMs: Long = 5_000, backoff: Backoff = Backoff { 0.5 }, hold: Long = 2_000, gap: Long = 1_000,
        statusHook: (SessionStatus) -> Unit = {}, version: Int = 1,
    ): LinkClient {
        val config = ClientConfig(
            "Test phone", store, notes, clock, temp, out, feed, { logs += it }, transport = mac.path, ids = pool,
            staleMs = staleMs, staleActiveMs = staleActiveMs, backoff = backoff, statusHoldMs = hold, statusGapMs = gap, delivery = delivery, linkVersion = version,
        )
        val c = LinkClient(config, { p -> Endpoint("127.0.0.1", mac.port, p.macName, p.macId) }, { event ->
            when (event) {
                is LinkEvent.Status -> { statuses += clock.now to event.status; statusHook(event.status) }
                is LinkEvent.Target -> targets += event.target
                is LinkEvent.Connected -> connects += clock.now
                else -> Unit
            }
        })
        clients += c
        return c
    }

    @After fun tearDown() {
        clients.forEach { it.stop(wait = true) }
        mac.close()
        temp.deleteRecursively()
    }

    private fun phase() = statuses.lastOrNull()?.second?.phase

    private fun watchdogClosed() = logs.any { it.startsWith("disconnect cause=watchdog") }
    private fun disconnects() = logs.count { it.startsWith("disconnect cause=") }
    /** The waits the client said it would make before a retry. */
    private fun waits() = logs.filter { it.startsWith("reconnect in") }

    private fun pair(c: LinkClient) {
        c.start()
        mac.pair(c, ::phase)
    }

    // ---- K.1: noticing a dead link, never a slow one

    @Test fun aQuietLinkWithAPadOpenIsClosedSoonerThanAnIdleOne() {
        val c = client(staleMs = 3_000, staleActiveMs = 800)
        pair(c)
        val before = mac.connections.get()
        // Idle: 1.5 s of silence (the fake Mac pings no one) is not yet a dead link.
        clock.advance(1_500, WATCH)
        clock.awaitSeen(WATCH, 2)
        assertEquals("an idle link silent for 1.5 s stays", before, mac.connections.get())
        assertFalse(watchdogClosed())
        // A byte from the Mac now, so the pad's limit is counted from here.
        mac.send(LinkMessage.Ping(7, 1))
        assertTrue(mac.await { mac.controls.any { it is LinkMessage.Pong && it.id == 7L } })
        // The phone's own pings are answered by the fake Mac, so silence needs the Mac to stop talking: it does not answer from here.
        mac.mute = true
        c.wishes.pad(true)
        assertTrue(mac.await { mac.controls.contains(LinkMessage.Pad(true)) })
        clock.advance(500, WATCH)
        clock.awaitSeen(WATCH, 2)
        assertFalse("half a second of silence is inside the pad's limit", watchdogClosed())
        assertTrue("a pad link silent for a second is closed, well inside the idle limit", clock.advanceUntil(500, WATCH) { watchdogClosed() })
    }

    @Test fun anyInboundByteIsLifeEvenHalfAMessage() {
        val c = client(staleMs = 3_000, staleActiveMs = 700)
        pair(c)
        c.wishes.pad(true)
        assertTrue(mac.await { mac.controls.contains(LinkMessage.Pad(true)) })
        mac.mute = true
        val before = mac.connections.get()
        // A long message arrives a few bytes at a time: no whole message for 1.8 s, but bytes every 300 ms.
        val message = Wire.frame(LinkMessage.Ping(1, 1).encode())
        mac.rawWrite(message.copyOfRange(0, 3))
        clock.awaitSeen(READER)
        for (i in 3 until 9) {
            clock.advance(300, WATCH)
            mac.rawWrite(byteArrayOf(message[i]))
            clock.awaitSeen(READER)
        }
        clock.awaitSeen(WATCH, 2)
        assertEquals("slow bytes kept the link alive", before, mac.connections.get())
        assertFalse(watchdogClosed())
    }

    @Test fun aPingIsAnsweredWhileTheLinkThreadIsBlocked() {
        val blocked = CountDownLatch(1)
        val release = CountDownLatch(1)
        val c = client(statusHook = { s -> if (s.phase == Phase.CONNECTED && blocked.count > 0) { blocked.countDown(); release.await(10, TimeUnit.SECONDS) } })
        c.start(); c.connect(mac.endpoint)
        assertTrue(mac.await { phase() == Phase.NEEDS_CODE })
        c.submitCode("4242")
        // The listener is now blocking the link thread (it runs the status callback). The Mac pings: the pong comes from the reader.
        assertTrue("the link thread is in the callback", blocked.await(5, TimeUnit.SECONDS))
        mac.send(LinkMessage.Ping(99, 5))
        assertTrue("a pong while the link thread was blocked", mac.await { mac.controls.any { it is LinkMessage.Pong && it.id == 99L } })
        release.countDown()
    }

    // ---- K.2: coming back fast

    @Test fun theFirstRetryIsAtOnceThenAFlappingLinkWaitsHalfASecond() {
        val c = client(backoff = Backoff { 0.5 })
        pair(c)
        mac.drop()
        assertTrue("the first retry is at once: no time passes", mac.await(4_000) { connects.size >= 2 })
        assertEquals(emptyList<String>(), waits())
        // Dropped again straight away (the second session did not last): the next wait is the ladder's 0.5 s, not the first's none.
        mac.drop()
        assertTrue(mac.await { waits() == listOf("reconnect in 500ms") })
        val n = mac.connections.get()
        clock.advance(499, LINK)
        clock.awaitSeen(LINK, 2)
        assertEquals("not a millisecond early", n, mac.connections.get())
        clock.advance(1, LINK)
        assertTrue("the second retry comes after half a second", mac.await(4_000) { connects.size >= 3 })
    }

    @Test fun aNetworkChangeCutsThroughTheBackoffAndAnUnansweredProbeClosesAConnection() {
        val c = client(backoff = Backoff { 0.5 })
        pair(c)
        // The Wi-Fi goes: every attempt fails. After a few the wait is seconds long.
        mac.path.down = true
        mac.drop()
        assertTrue(mac.await { disconnects() >= 1 })
        assertTrue(clock.advanceUntil(20_000, LINK) { mac.path.attempts.size >= 4 })
        assertTrue(mac.await { waits().lastOrNull() == "reconnect in 2000ms" })
        mac.path.down = false
        c.networkChanged()
        assertTrue("connected as soon as the network is back, with no time passing", mac.await(1_500) { connects.size >= 2 })
    }

    @Test fun aLinkThatFlapsIsRetriedHalfASecondApartAtMostAndNeverBacksOff() {
        val c = client(backoff = Backoff { 0.5 })
        pair(c)
        // Quick sessions in a row: each was welcomed, so the path works. Each retry waits half a second and the wait never climbs.
        // Each drop waits for the phone to have taken the last session's welcome: a drop on the Mac's accept, before the hello is
        // read, is a failed attempt, which rightly climbs the ladder.
        repeat(4) { i ->
            val welcomed = connects.size
            mac.drop()
            if (i > 0) {
                assertTrue(mac.await { waits().size == i })
                clock.advance(500, LINK)
            }
            assertTrue("session ${i + 2} was welcomed", mac.await(4_000) { connects.size > welcomed })
        }
        assertEquals(List(3) { "reconnect in 500ms" }, waits())
    }

    @Test fun onlyFailedAttemptsClimbTheLadder() {
        val b = Backoff { 0.5 }
        b.afterWelcomedSession(stable = true)
        assertEquals(0L, b.nextMs())
        b.afterWelcomedSession(stable = false) // the first drop straight after a welcome: at once
        assertEquals(0L, b.nextMs())
        b.afterWelcomedSession(stable = false) // and again: half a second
        assertEquals(500L, b.nextMs())
        assertEquals(1_000L, b.nextMs()) // that attempt failed: now it climbs
        b.afterWelcomedSession(stable = false) // a welcome in between starts it again
        assertEquals(500L, b.nextMs())
        b.afterWelcomedSession(stable = true)
        assertEquals(0L, b.nextMs())
    }

    // ---- K.5: calm status

    @Test fun aDropThatHealsAtOnceChangesNothingTheOwnerSees() {
        val c = client(hold = 1_500)
        pair(c)
        val shown = statuses.size
        mac.drop()
        assertTrue(mac.await(3_000) { connects.size >= 2 })
        clock.advance(2_000, WATCH) // past the hold
        c.settle()
        assertEquals("no status change for a quick reconnect: ${statuses.drop(shown).map { it.second }}", shown, statuses.size)
    }

    @Test fun aLongOutageShowsOneReconnectingAndNeverFlaps() {
        val c = client(hold = 600, gap = 400)
        pair(c)
        val shown = statuses.size
        mac.path.down = true
        mac.drop()
        assertTrue(mac.await { disconnects() >= 1 })
        clock.advance(2_500, LINK)
        clock.awaitSeen(LINK, 2)
        mac.path.down = false
        c.networkChanged()
        assertTrue(mac.await(3_000) { phase() == Phase.CONNECTED && statuses.size > shown })
        val after = statuses.drop(shown)
        assertEquals("one Reconnecting, then connected: ${after.map { it.second }}", 2, after.size)
        assertTrue(after[0].second.message!!.startsWith("Reconnecting"))
        assertEquals(Phase.CONNECTING, after[0].second.phase)
    }

    // ---- K.7: one line per disconnect

    @Test fun aDisconnectLeavesOneLineWithItsCauseAndNoContent() {
        val c = client()
        pair(c)
        val n = mac.connections.get()
        mac.drop()
        assertTrue(mac.await(3_000) { mac.connections.get() > n })
        val line = logs.first { it.startsWith("disconnect cause=") }
        assertTrue(line, Regex("""disconnect cause=\S+( \S+)* since-inbound=\d+ms up=\d+ms queued=control/\d+ preview/\d+B file/\d+chunks stream/\d+msgs deepest/\d+ kept-strokes=\d+""").containsMatchIn(line))
        assertEquals(1, logs.count { it.startsWith("disconnect cause=") })
        assertFalse(line.contains(store.current!!.token))
    }

    // ---- K.4 and K.3: strokes kept until confirmed, and the pad's state resumes

    @Test fun aStrokeDrawnWithNoConnectionIsKeptAndSentOnceTheLinkIsBack() {
        mac.keepStrokes = true
        val c = client()
        pair(c)
        c.wishes.pad(true)
        mac.send(testTarget(dev.syncr.core.newId(), dev.syncr.core.newId(), true, 5))
        assertTrue(mac.await { targets.lastOrNull()?.usable == true })
        assertTrue("the Mac is told strokes are kept", mac.hellos.last().keep)
        // The link goes; strokes drawn meanwhile are not refused.
        mac.path.down = true
        mac.drop()
        assertTrue(mac.await(3_000) { logs.any { it.startsWith("disconnect cause=") } })
        val pen = StreamPen(feed, pool, { targets.last() }, { brush })
        assertTrue("the pad still takes a stroke with no connection", pen.down(100f, 100f, .5f, 0f, 0f, 1000, false, false, CoordinateSpace.VIEW_RELATIVE))
        pen.flush(); pen.move(200f, 200f, .6f, 0f, 0f, 1008); pen.flush(); pen.up()
        assertTrue("kept for later", mac.await { logs.any { it.startsWith("stream stroke kept id=") } })
        assertEquals(1, c.keptStrokes)
        mac.path.down = false
        c.networkChanged()
        assertTrue("sent again with its revision after the link is back", mac.await(4_000) { mac.controls.any { it is LinkMessage.StrokeRev && (it as LinkMessage.StrokeRev).rev == 5L } })
        assertTrue(mac.await(4_000) { mac.strokeChunks.isNotEmpty() })
        // The Mac confirms: the phone lets go, and nothing is sent again on the next reconnect.
        val id = (mac.controls.first { it is LinkMessage.StrokeRev } as LinkMessage.StrokeRev).id
        mac.send(LinkMessage.StrokeAck(id, true))
        assertTrue(mac.await { c.keptStrokes == 0 })
        val chunks = mac.strokeChunks.size
        val n = mac.connections.get()
        mac.drop()
        assertTrue(mac.await(3_000) { mac.connections.get() > n && connects.size >= 3 })
        mac.send(testTarget(dev.syncr.core.newId(), dev.syncr.core.newId(), true, 6))
        assertTrue(mac.await { targets.lastOrNull()?.rev == 6L && targets.last().usable })
        // A new stroke goes behind anything kept, so once it is in, a resend of the confirmed one would be in too.
        assertTrue(pen.down(100f, 100f, .5f, 0f, 0f, 2000, false, false, CoordinateSpace.VIEW_RELATIVE))
        pen.flush(); pen.up()
        assertTrue(mac.await { mac.controls.any { it is LinkMessage.StrokeRev && it.rev == 6L } && mac.strokeChunks.size > chunks })
        assertEquals("a confirmed stroke is not sent again", chunks + 1, mac.strokeChunks.size)
        assertEquals(1, mac.controls.count { it is LinkMessage.StrokeRev && it.id == id })
    }

    @Test fun thePadFrameComesBackWithTheConnection() {
        mac.keepStrokes = true
        val c = client()
        pair(c)
        c.wishes.pad(true)
        c.wishes.padWish(PadWish(local = true, aspect = 1.6))
        mac.send(testTarget("mac-note", "mac-sheet", true, 1, frame = CanvasRect(900.0, 700.0, 1600.0, 1000.0)))
        assertTrue(mac.await { targets.lastOrNull()?.frame != null })
        val n = mac.connections.get()
        mac.drop()
        assertTrue(mac.await(3_000) { mac.connections.get() > n })
        assertTrue("the pad is opened again with its mode and frame", mac.await(3_000) {
            val tail = mac.controls.toList().takeLast(16)
            tail.contains(LinkMessage.Pad(true)) && tail.any { it is LinkMessage.PadMode } && tail.contains(LinkMessage.Frame(CanvasRect(900.0, 700.0, 1600.0, 1000.0).toWire()))
        })
    }

    @Test fun aMacThatDoesNotKeepStrokesGetsTodaysBehaviour() {
        val c = client(version = 0)
        pair(c)
        assertFalse(mac.hellos.last().keep)
        assertFalse(delivery.peerKeeps)
    }
}
