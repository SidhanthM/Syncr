package dev.syncr.prototype.link

import dev.syncr.core.Brush
import dev.syncr.core.BrushFamily
import dev.syncr.core.BrushSize
import dev.syncr.core.CoordinateSpace
import dev.syncr.core.InkColour
import dev.syncr.core.InkOut
import dev.syncr.core.InkStroke
import dev.syncr.core.LinkMessage
import dev.syncr.core.newId
import java.io.File
import java.io.RandomAccessFile
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.nio.ByteBuffer
import java.nio.file.Files
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.locks.LockSupport
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Ignore
import org.junit.Test

/**
 * Improve v1 P3: the datagrams (and Bluetooth, fed by the same link thread) keep carrying a stroke while the phone's stream write is
 * held, whatever waits on the stream. A real [LinkClient] and the real core against [FakeMac], over a socket the test can hold, with
 * the Mac's datagram port a socket of the test's own. Each case prints one `CARRIER` line: how many datagrams came during the hold,
 * the longest gap between them while the pen wrote, and how old each pen batch handed over during the hold was when its frame's
 * first datagram arrived.
 */
class CarrierIndependenceTest {
    private val mac = FakeMac(version = 1)
    private val notes = NotesFixture()
    private val feed = PenFeed()
    private val pool = IdPool({ newId() })
    private val ink = InkOut()
    private val temp: File = Files.createTempDirectory("syncr-carrier-").toFile()
    private val statuses = CopyOnWriteArrayList<SessionStatus>()
    private val logs = CopyOnWriteArrayList<String>()
    private val sockets = CopyOnWriteArrayList<HeldSocket>()
    private val brush = Brush(BrushFamily.PEN, BrushSize.SMALL, InkColour.INK)
    private val note = newId()
    private val sheet = newId()
    private val key = 0x00ff10aabbccdd01L
    private lateinit var client: LinkClient

    private val udp = DatagramSocket(0, InetAddress.getByName("127.0.0.1"))
    /** Each frame number's first datagram arrival (nanoTime) and its bytes. */
    private val arrived = ConcurrentHashMap<Int, Pair<Long, ByteArray>>()
    private val arrivals = CopyOnWriteArrayList<Long>()

    init {
        Thread({
            val buf = ByteArray(2048)
            while (!udp.isClosed) {
                val p = DatagramPacket(buf, buf.size)
                try { udp.receive(p) } catch (_: Exception) { return@Thread }
                val now = System.nanoTime()
                val b = ByteBuffer.wrap(p.data, p.offset, p.length)
                if (p.length < 12 || b.long != key) continue
                var number = b.int
                arrivals += now
                while (b.remaining() >= 2) {
                    val n = b.short.toInt() and 0xffff
                    if (n > b.remaining()) break
                    val f = ByteArray(n).also { b.get(it) }
                    arrived.putIfAbsent(number, now to f)
                    number++
                }
            }
        }, "test-udp").apply { isDaemon = true; start() }
    }

    private fun start(disk: BulkDisk = BulkDisk.REAL) {
        val config = ClientConfig("Test phone", MemoryStore(), notes, Clock.SYSTEM, temp, CorePreviewOut(ink), feed, { logs += it }, ids = pool,
            transport = HeldSocket.transport(sockets), staleMs = 30_000, staleActiveMs = 30_000, disk = disk)
        client = LinkClient(config, { p -> Endpoint("127.0.0.1", mac.port, p.macName, p.macId) }, { if (it is LinkEvent.Status) statuses += it.status })
        client.start()
        mac.pair(client, { statuses.lastOrNull()?.phase })
        mac.send(LinkMessage.Udp(udp.localPort, "%016x".format(key)))
        assertTrue("the second path is on", mac.await { logs.any { it.startsWith("second path on") } })
    }

    @After fun tearDown() {
        if (::client.isInitialized) client.stop(wait = true)
        mac.close(); udp.close()
        temp.deleteRecursively()
    }

    /** When each frame of the strokes drawn was handed over, in the order the core numbers them (Begin, each batch, End). */
    private val handed = ArrayList<Long>()

    /** One mirror stroke of [batches] batches of [perBatch] samples, [gapNs] apart, on the calling thread. */
    private fun stroke(batches: Int, perBatch: Int = 4, gapNs: Long = 1_000_000_000L / 60, during: (Int) -> Unit = {}) {
        val mirror = CanvasMirror(feed, pool)
        mirror.begin(note, sheet, brush, 1f, 0f, 0f, false, false) ?: error("no stroke")
        handed += System.nanoTime()
        val start = System.nanoTime()
        for (b in 0 until batches) {
            val due = start + (b + 1) * gapNs
            while (System.nanoTime() < due) LockSupport.parkNanos(due - System.nanoTime())
            during(b)
            for (i in 0 until perBatch) mirror.sample(10f + b, 20f + i, .5f, 0f, 0f, (b * perBatch + i).toLong())
            handed += System.nanoTime()
            mirror.flush()
        }
        mirror.end()
        handed += System.nanoTime()
    }

    private class Figures(val inHold: Int, val maxGapMs: Double, val p95AgeMs: Double, val maxAgeMs: Double, val n: Int)

    /** The figures for frames handed over in [fromNs, toNs], with [base] frames numbered before the first stroke. */
    private fun figures(case: String, fromNs: Long, toNs: Long, base: Int = 0): Figures {
        Thread.sleep(300)
        val inHold = arrivals.count { it in fromNs..toNs }
        val during = arrivals.filter { it in handed.first()..handed.last() }.sorted()
        val maxGap = during.zipWithNext { a, b -> b - a }.maxOrNull() ?: Long.MAX_VALUE
        val ages = handed.withIndex().filter { it.value in fromNs..toNs }.map { (k, at) -> (arrived[base + k]?.first ?: Long.MAX_VALUE) - at }.sorted()
        val p95 = if (ages.isEmpty()) Long.MAX_VALUE else ages[minOf(ages.size - 1, (ages.size * 0.95).toInt())]
        val f = Figures(inHold, maxGap / 1e6, p95 / 1e6, (ages.maxOrNull() ?: Long.MAX_VALUE) / 1e6, ages.size)
        println("CARRIER case=$case hold=${(toNs - fromNs) / 1_000_000}ms datagrams-in-hold=${f.inHold} max-gap=%.1fms batches-in-hold=${f.n} age-p95=%.1fms age-max=%.1fms"
            .format(java.util.Locale.ROOT, f.maxGapMs, f.p95AgeMs, f.maxAgeMs))
        return f
    }

    private fun assertCarried(f: Figures) {
        assertTrue("only ${f.n} batches were handed over during the hold", f.n >= 10)
        assertTrue("the datagrams stopped for %.1f ms while the stream was held".format(f.maxGapMs), f.maxGapMs < 100)
        assertTrue("pen batches waited for the stream: p95 %.1f ms".format(f.p95AgeMs), f.p95AgeMs < 60)
    }

    /** A stroke of [samples] samples, collected and finished by the core: the commit that follows a long Stream stroke. */
    private fun bigCommit(samples: Int): dev.syncr.core.StrokeCommit {
        val s = InkStroke(note, sheet, newId(), brush, CoordinateSpace.CANVAS, 0u, 0u, false, false)
        val packer = BatchPacker()
        var at = 0
        while (at < samples) {
            val n = minOf(16_384, samples - at)
            val x = FloatArray(n) { (at + it) * 0.01f }; val y = FloatArray(n) { 5f }; val p = FloatArray(n) { .5f }
            val e = IntArray(n) { at + it }
            assertTrue(s.collect(packer.pack(at, n, x, y, p, e, null, null)))
            at += n
        }
        return s.finish().commit!!.also { s.destroy() }
    }

    /** (a) A long stroke's commit (about 640 KiB, ten chunks of 64 KiB) is queued just before the next stroke, and the stream is held 300 ms. */
    @Ignore("P3: fails on the code before it (the link thread waits on the stream); un-ignored by the P3 commit")
    @Test fun aStrokeCommitAheadOfTheNextStrokeDoesNotStopItsDatagrams() {
        start()
        val commit = bigCommit(40_000)
        sockets.last().hold(300)
        val from = System.nanoTime()
        ink.commit(commit)
        feed.wake?.run()
        stroke(60)
        val f = figures("a-commit-ahead", from + 20_000_000, from + 300_000_000)
        assertTrue("the commit reached the Mac whole", mac.await(5_000) { mac.strokeChunks.size >= 9 })
        assertCarried(f)
    }

    /** A disk that takes [ms] for every chunk read: a note's one chunk becomes ready while the stroke goes on. */
    private class SlowRead(private val ms: Long) : BulkDisk {
        override fun read(file: RandomAccessFile, buffer: ByteArray, offset: Int, length: Int): Int { Thread.sleep(ms); return file.read(buffer, offset, length) }
    }

    /** (b) A note change of one chunk (typed words) goes out mid-stroke, its chunk ready while the stream is held 400 ms. */
    @Ignore("P3: fails on the code before it (the link thread waits on the stream); un-ignored by the P3 commit")
    @Test fun aSmallNoteChangeMidStrokeDoesNotStopTheDatagrams() {
        start(SlowRead(100))
        var from = 0L
        stroke(70) { b ->
            if (b == 10) {
                notes.notes += NoteMeta("typed", 2, "Typed")
                notes.contents["typed"] = ByteArray(2_000) { (it % 251).toByte() }
                client.notesChanged(notes.notes)
            }
            if (from == 0L && mac.controls.any { it is LinkMessage.File }) { sockets.last().hold(400); from = System.nanoTime() }
        }
        assertTrue("the note was offered mid-stroke", from != 0L)
        val f = figures("b-small-file", from + 20_000_000, from + 400_000_000)
        assertTrue("the note reached the Mac", mac.await(5_000) { mac.files.containsKey("typed") })
        assertCarried(f)
    }

    /**
     * The stream held 3 s while the pen writes one sample a frame (the writer's queue fills): afterwards every frame a datagram
     * numbered is on the stream once, at its number, byte for byte, and nothing is on the stream twice. The Mac matches the stream's
     * count against the datagrams' numbers, so a frame dropped or doubled after it was numbered would shift every later one.
     */
    @Test fun aLongHoldDropsNoNumberedFrameFromTheStream() {
        start()
        sockets.last().hold(3_000)
        stroke(1_800, perBatch = 1, gapNs = 1_000_000_000L / 600)
        assertTrue("the stream caught up", mac.await(10_000) { mac.previews.size >= arrived.keys.maxOrNull()!! + 1 })
        Thread.sleep(300)
        val stream = mac.previews.toList()
        val numbered = arrived.keys.maxOrNull()!!
        assertEquals("the stream carries exactly the frames that were numbered", numbered + 1, stream.size)
        for ((n, got) in arrived) assertArrayEquals("frame $n", got.second, stream[n])
        val ids = stream.map { ByteBuffer.wrap(it, 48, 4).order(java.nio.ByteOrder.LITTLE_ENDIAN).int } // each frame's sequence
        assertEquals("a frame is on the stream twice", ids.size, ids.toSet().size)
        println("CARRIER case=long-hold hold=3000ms numbered=${numbered + 1} on-stream=${stream.size} by-datagram=${arrived.size} pen-frames=${handed.size}")
    }
}
