package dev.syncr.prototype.link

import dev.syncr.core.LinkMessage
import java.io.File
import java.io.OutputStream
import java.nio.file.Files
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import dev.syncr.prototype.link.FakeClock.Companion.READER
import dev.syncr.prototype.link.FakeClock.Companion.WATCH

/**
 * Merge of remaining-v1 parts K and L. The reader stops reading while this phone's disk is 4 MB behind on an incoming note (L.5),
 * and the watchdog counts inbound bytes as life with a short limit (K.1). A disk stuck that long must not make a live Mac look dead,
 * and the phone must keep proving itself alive to the Mac meanwhile (its pings leave the link thread, never behind the disk).
 * A real [LinkClient] against [FakeMac]; the disk is a [BulkDisk] that blocks until released.
 */
class SlowDiskLinkTest {
    private val mac = FakeMac(version = 1, queuedWrites = true)
    private val clock = FakeClock()
    private val temp: File = Files.createTempDirectory("syncr-slowdisk-").toFile()
    private val logs = CopyOnWriteArrayList<String>()
    private val statuses = CopyOnWriteArrayList<SessionStatus>()
    private val clients = ArrayList<LinkClient>()
    private val release = CountDownLatch(1)

    /** Writes of an incoming note wait here (reads are not used: nothing is sent). */
    private val stuckDisk = object : BulkDisk {
        override fun write(out: OutputStream, data: ByteArray) { release.await(30, TimeUnit.SECONDS); out.write(data) }
    }

    @After fun tearDown() {
        release.countDown()
        clients.forEach { it.stop(wait = true) }
        mac.close()
        temp.deleteRecursively()
    }

    private fun client(staleMs: Long, staleActiveMs: Long, forgivenMs: Long = 30_000): LinkClient {
        val config = ClientConfig(
            "Test phone", MemoryStore(), NotesFixture(), clock, temp, FakeOut(), PenFeed(clock), { logs += it },
            datagrams = false, staleMs = staleMs, staleActiveMs = staleActiveMs, disk = stuckDisk, diskForgivenMs = forgivenMs,
            backoff = Backoff { 0.5 },
        )
        val c = LinkClient(config, { p -> Endpoint("127.0.0.1", mac.port, p.macName, p.macId) }, { event -> if (event is LinkEvent.Status) statuses += event.status })
        clients += c
        c.start()
        mac.pair(c, { statuses.lastOrNull()?.phase })
        return c
    }

    /** The Mac sends a note the phone's disk cannot take: more than the 4 MB the reader allows to wait. */
    private fun macSendsNote(size: Int = 6_000_000) {
        mac.sendNote(size)
        clock.awaitQuiet(READER) // the reader has filled the backlog and stopped
    }

    private fun pings() = mac.controls.count { it is LinkMessage.Ping }
    private fun watchdogClosed() = logs.any { it.startsWith("disconnect cause=watchdog") }

    @Test fun aLiveMacIsNotDeadBecauseThisPhonesDiskIsBehind() {
        // Limits of 3 s (the fake Mac answers the phone's 2 s pings): the disk is stuck for 5.5 s, past both.
        val c = client(staleMs = 3_000, staleActiveMs = 3_000)
        val connections = mac.connections.get()
        macSendsNote()
        val pingsAtStart = pings()
        clock.advance(5_000, WATCH)
        clock.awaitSeen(WATCH, 2)
        assertTrue("the phone keeps pinging the Mac from the link thread meanwhile", mac.await { pings() - pingsAtStart >= 2 })
        assertTrue("no watchdog close while only the disk is slow: $logs", !watchdogClosed())
        assertEquals("the same connection, not a new one", connections, mac.connections.get())
        assertEquals(Phase.CONNECTED, statuses.last().phase)
        // The disk wakes up: the note finishes and the phone is still on the same connection.
        release.countDown()
        assertTrue("the note is in", mac.await { mac.controls.any { it is LinkMessage.Have } || logs.any { it.contains("note-in") } })
        clock.advance(1_000, WATCH)
        clock.awaitSeen(WATCH, 2)
        assertEquals(connections, mac.connections.get())
        assertTrue(!watchdogClosed())
        // The excuse ends with the stall: a Mac that now goes silent is closed within the usual limit.
        mac.mute = true
        assertTrue("a silent Mac is closed as before once the disk is not the reason", clock.advanceUntil(6_000, WATCH) { watchdogClosed() })
        c.stop(wait = true)
    }

    @Test fun aDiskStuckForeverDoesNotKeepALinkUpForEver() {
        client(staleMs = 3_000, staleActiveMs = 3_000, forgivenMs = 1_500)
        macSendsNote()
        assertTrue("the cap ends the excuse: $logs", clock.advanceUntil(9_000, WATCH) { watchdogClosed() })
    }
}
