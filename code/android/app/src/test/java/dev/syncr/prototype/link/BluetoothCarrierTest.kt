package dev.syncr.prototype.link

import dev.syncr.core.Brush
import dev.syncr.core.BrushFamily
import dev.syncr.core.BrushSize
import dev.syncr.core.InkColour
import dev.syncr.core.LinkMessage
import dev.syncr.core.decodeBluetoothInk
import dev.syncr.core.encodeBluetoothInk
import dev.syncr.core.encodePreviewFrame
import dev.syncr.core.PreviewBody
import dev.syncr.core.PreviewFrame
import dev.syncr.core.newId
import java.io.File
import java.nio.ByteBuffer
import java.nio.file.Files
import java.util.concurrent.CopyOnWriteArrayList
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Bluetooth ink v1 B.2 on the host: a real LinkClient and the real core against [FakeMac], with a fake carrier in place of the
 * radio. The Mac's `bluetooth` message opens the carrier; once it says it is ready, each live frame's payload (the core's, key
 * first, that frame alone) is offered before the frame's write; a carrier that pauses turns the path off; closing ends it.
 */
class BluetoothCarrierTest {
    private class FakeCarrier : InkCarrier {
        @Volatile override var payload = 0
        val offers = CopyOnWriteArrayList<ByteArray>()
        @Volatile var closed = false
        override fun offer(bytes: ByteArray, offset: Int, length: Int): Boolean {
            offers += bytes.copyOfRange(offset, offset + length)
            return true
        }
        override val status get() = "fake payload $payload"
        override fun close() { closed = true }
    }

    private val mac = FakeMac()
    private val store = MemoryStore()
    private val notes = NotesFixture()
    private val feed = PenFeed()
    private val pool = IdPool({ newId() }) // the core takes only real IDs
    private val note = newId()
    private val sheet = newId()
    private val temp: File = Files.createTempDirectory("syncr-bt-").toFile()
    private val statuses = CopyOnWriteArrayList<SessionStatus>()
    private val logs = CopyOnWriteArrayList<String>()
    private val services = CopyOnWriteArrayList<String>()
    private val seals = CopyOnWriteArrayList<InkSeal>()
    private val carrier = FakeCarrier()
    private lateinit var client: LinkClient
    private val brush = Brush(BrushFamily.PEN, BrushSize.SMALL, InkColour.INK)
    private val key = 0x00ff10aabbccdd01L
    private val service = "5c1d7e4f-0a1b-4c2d-9e3f-53796e637201"

    private fun start(factory: InkCarrierFactory?) {
        val config = ClientConfig("Test phone", store, notes, Clock.SYSTEM, temp, CorePreviewOut(), feed, { logs += it }, ids = pool,
            datagrams = false, bluetooth = factory)
        client = LinkClient(config, { p -> Endpoint("127.0.0.1", mac.port, p.macName, p.macId) }, { event ->
            if (event is LinkEvent.Status) statuses += event.status
        })
        client.start()
        mac.pair(client, { statuses.lastOrNull()?.phase })
    }

    @After fun tearDown() {
        if (::client.isInitialized) client.stop(wait = true)
        mac.close()
        temp.deleteRecursively()
    }

    private fun stroke(x: Float) {
        val mirror = CanvasMirror(feed, pool)
        mirror.begin(note, sheet, brush, 1f, 0f, 0f, false, false)!!
        for (k in 0 until 3) { mirror.sample(x + k, 20f, .5f, 0f, 0f, 100L + k * 8); mirror.flush() }
        mirror.end()
    }

    /** The frames of a payload, as the Mac's core rebuilds them: the first one's number, then each frame as the connection carries it. */
    private fun frames(payload: ByteArray): Pair<Int, List<ByteArray>> {
        val read = decodeBluetoothInk(payload) ?: error("a payload the core does not read")
        assertEquals("the connection's key", key, read.key.toLong())
        return read.first.toInt() to read.frames
    }

    @Test fun theMacsOfferOpensTheCarrierAndEachFrameIsOfferedOnce() {
        start { s, _, _ -> services += s; carrier }
        mac.send(LinkMessage.Bluetooth(service, "%016x".format(key)))
        assertTrue("opened", mac.await { services.isNotEmpty() })
        assertEquals(service, services.single())

        stroke(10f)
        assertTrue(mac.await { mac.previews.size == 5 })
        assertTrue("not ready: nothing offered", carrier.offers.isEmpty())

        carrier.payload = 512
        assertTrue(mac.await { logs.any { it == "third path on: preview frames also go by Bluetooth, payload 512" } })
        val before = mac.previews.size
        stroke(40f)
        assertTrue(mac.await { mac.previews.size == before + 5 && carrier.offers.size == 5 })
        val written = mac.previews.toList().drop(before)
        for ((i, payload) in carrier.offers.withIndex()) {
            assertTrue(payload.size <= 512)
            val (first, fs) = frames(payload)
            assertArrayEquals("each payload ends with the frame written to the connection", written[i], fs.last())
            assertEquals("numbered from welcome, consecutive", before + i, first + fs.size - 1)
            assertEquals("one frame a payload: the carrier packs consecutive ones into a write", 1, fs.size)
        }

        carrier.payload = 0
        assertTrue(mac.await { logs.any { it.startsWith("third path paused") } })
        val offered = carrier.offers.size
        stroke(70f)
        assertTrue(mac.await { mac.previews.size == before + 10 })
        assertEquals("paused: nothing offered", offered, carrier.offers.size)

        client.stop(wait = true)
        assertTrue("closed with the connection", carrier.closed)
    }

    /** The Mac's switch off and on sends a new offer; the phone's own switch opens the newest one again. Both on the open connection. */
    @Test fun aNewOfferOrTheSwitchReplacesTheCarrierOnTheOpenConnection() {
        val opened = CopyOnWriteArrayList<FakeCarrier>()
        var on = true
        start { s, seal, _ -> services += s; seals += seal; if (on) FakeCarrier().also { it.payload = 512; opened += it } else null }
        mac.send(LinkMessage.Bluetooth(service, "%016x".format(key)))
        assertTrue(mac.await { logs.any { it.startsWith("third path on") } })
        val second = "5c1d7e4f-0a1b-4c2d-9e3f-53796e637202"
        mac.send(LinkMessage.Bluetooth(second, "%016x".format(key)))
        assertTrue("the newest offer is taken", mac.await { opened.size == 2 })
        assertTrue("the old carrier is closed", opened[0].closed)

        on = false
        client.bluetoothChanged()
        assertTrue("turned off: closed", mac.await { opened[1].closed })
        val before = mac.previews.size
        stroke(10f)
        assertTrue("ink goes on by the connection", mac.await { mac.previews.size == before + 5 })
        assertTrue("and not by a closed carrier", opened.all { it.offers.isEmpty() })

        on = true
        client.bluetoothChanged()
        assertTrue(mac.await { opened.size == 3 })
        assertEquals("the same connection's newest offer", listOf(service, second, second, second), services.toList())
        assertEquals("one seal for the connection's key, whose count never starts over", 1, seals.toSet().size)
        stroke(40f)
        assertTrue("and it carries ink again", mac.await { opened[2].offers.size == 5 })
    }

    /** Frame [n] of [stroke] as the connection carries it (a Cancel: the packer never reads past the head). */
    private fun cancelFrame(stroke: String, n: Int): ByteArray =
        encodePreviewFrame(PreviewFrame(7u, note, sheet, stroke, n.toUInt(), 1_000uL + n.toULong(), PreviewBody.Cancel))

    /** The one-frame payload the core would hand the carrier for frame [n] (a write of that frame alone). */
    private fun one(stroke: String, n: Int): ByteArray = encodeBluetoothInk(key.toULong(), n.toUInt(), listOf(cancelFrame(stroke, n)))!!

    /** The carrier's packing: consecutive one-frame payloads of one stroke become one write within the limit; a gap, another stroke or the limit starts the next. */
    @Test fun waitingFramesArePackedIntoOneWriteInOrderUpToTheLimit() {
        val (a, b) = newId() to newId()
        val item = one(a, 5).size - INK_PAYLOAD_HEAD
        // These payloads are each made to stand alone, so their times do not run on from each other as the core's own do (the
        // next test packs those and reads them back). The packer only ever copies the bytes past the head.
        val queue = ArrayDeque(listOf(one(a, 5), one(a, 6), one(a, 7), one(a, 8), one(a, 10), one(a, 11), one(b, 12), one(b, 13)))
        val (first, n1) = packInkPayloads(queue, INK_PAYLOAD_HEAD + 3 * item)!!
        assertEquals("three fit", 3, n1)
        assertEquals("the first payload whole, then two frames' own bytes", INK_PAYLOAD_HEAD + 3 * item, first.size)
        assertEquals(5, inkPayloadNumber(first))
        val (second, n2) = packInkPayloads(queue, 512)!!
        assertEquals("frame 9 is missing: 8 goes alone", 1, n2)
        assertEquals(8, inkPayloadNumber(second))
        val (third, n3) = packInkPayloads(queue, 512)!!
        assertEquals("frame 12 is another stroke's: 10 and 11 go without it", 2, n3)
        assertEquals(10, inkPayloadNumber(third))
        val (fourth, n4) = packInkPayloads(queue, 512)!!
        assertEquals(2, n4)
        assertEquals(12, inkPayloadNumber(fourth))
        assertEquals(null, packInkPayloads(queue, 512))
    }

    /** What the core hands over packs into writes the core reads back as the frames written to the connection. */
    @Test fun packedWritesOfTheCoresPayloadsReadBackAsTheFramesWritten() {
        start { _, _, _ -> carrier }
        mac.send(LinkMessage.Bluetooth(service, "%016x".format(key)))
        carrier.payload = 512
        assertTrue(mac.await { logs.any { it == "third path on: preview frames also go by Bluetooth, payload 512" } })
        val before = mac.previews.size
        stroke(40f)
        assertTrue(mac.await { mac.previews.size == before + 5 && carrier.offers.size == 5 })
        val queue = ArrayDeque(carrier.offers.toList())
        val (write, n) = packInkPayloads(queue, 512)!!
        assertEquals("one stroke's five frames in one write", 5, n)
        val (first, fs) = frames(write)
        assertEquals(before, first)
        val written = mac.previews.toList().drop(before)
        for (i in 0 until 5) assertArrayEquals("frame $i as the connection carries it", written[i], fs[i])
        assertTrue("smaller than the frames alone: ${write.size} against ${written.sumOf { it.size }}", write.size < written.sumOf { it.size } / 2)
    }

    /** The carrier's queue keeps Bluetooth fresh: writes paced to the air's rate, a frame that waited over 40 ms dropped. */
    @Test fun theSendQueuePacesWritesAndDropsStaleFrames() {
        fun one(n: Int, own: Int) = ByteBuffer.allocate(INK_PAYLOAD_HEAD + own).putLong(key).putInt(n).array()
        val q = InkSendQueue()
        val ms = 1_000_000L
        for (n in 0 until 12) q.add(one(n, 85), 0) // 166-byte payloads, 85 bytes each when packed after the first
        // The budget starts full (two writes' worth, 1,024 bytes): a write of at most 512 takes five frames (166 + 4 x 85 = 506).
        assertEquals(5, (q.next(0, 512, 14_000) as InkSendQueue.Write).count)
        // 518 left, plus 14 bytes for 1 ms: five more.
        assertEquals(5, (q.next(1 * ms, 512, 14_000) as InkSendQueue.Write).count)
        // 40 at 2 ms, short of a 166-byte payload: wait about the 9 ms the air needs for the rest.
        val wait = q.next(2 * ms, 512, 14_000) as InkSendQueue.Wait
        assertTrue("about the time 126 bytes take: ${wait.ns}", wait.ns in 8 * ms..10 * ms)
        // The last two frames waited past 40 ms by then: dropped, nothing to write.
        assertEquals(InkSendQueue.Empty, q.next(41 * ms, 512, 14_000))
        assertEquals(2L, q.stale)
        // A full queue drops its oldest.
        repeat(70) { q.add(one(100 + it, 10), 50 * ms) }
        assertEquals(64, q.size)
        assertEquals(6L, q.overflowed)
    }

    /** One write a gather time (half a connection interval): the frames that came meanwhile share it, and the first frame after a quiet spell goes at once. */
    @Test fun writesAreGatheredTwiceAConnectionInterval() {
        fun one(n: Int) = ByteBuffer.allocate(INK_PAYLOAD_HEAD + 27).putLong(key).putInt(n).array()
        val q = InkSendQueue()
        val ms = 1_000_000L
        val gather = 7_500_000L
        var n = 0
        var writes = 0
        var bytes = 0
        val counts = ArrayList<Int>()
        // A pen frame about every 2 ms for a second. As the carrier does, look when a frame is queued while idle, and again when
        // a wait runs out; a write's callback (here: at once) looks for the next.
        val step = 2_128_000L // 470 frames a second
        var frameAt = 0L
        var wakeAt = Long.MAX_VALUE
        var busy = false
        fun look(t: Long) {
            when (val next = q.next(t, 512, 28_000, gather)) {
                is InkSendQueue.Write -> { writes++; bytes += next.bytes.size; counts += next.count; look(t) }
                is InkSendQueue.Wait -> { assertTrue("waits no longer than the gather time: ${next.ns}", next.ns in 1..gather); wakeAt = t + next.ns }
                InkSendQueue.Empty -> busy = false
            }
        }
        while (frameAt < 1_000 * ms) {
            if (wakeAt <= frameAt) { val t = wakeAt; wakeAt = Long.MAX_VALUE; look(t); continue }
            q.add(one(n++), frameAt)
            if (!busy) { busy = true; look(frameAt) }
            frameAt += step
        }
        assertEquals("the first frame goes at once, alone", 1, counts.first())
        assertTrue("two writes an interval: $writes", writes in 132..135)
        assertTrue("every later write carries the frames of its 7.5 ms: ${counts.drop(1).distinct()}", counts.drop(1).all { it in 3..4 })
        assertEquals("nothing stale, nothing dropped", 0L, q.stale + q.overflowed)
        assertTrue("about 23 KB/s, under the 28 KB/s budget: $bytes", bytes in 22_000..25_000)
    }

    @Test fun withNoCarrierOnThisPhoneTheOfferIsLoggedAndWiFiCarriesOn() {
        start(null)
        mac.send(LinkMessage.Bluetooth(service, "%016x".format(key)))
        assertTrue(mac.await { logs.any { it == "Mac offers Bluetooth for live ink; off on this phone" } })
        stroke(10f)
        assertTrue("previews ${mac.previews.size} logs ${logs.takeLast(8)}", mac.await { mac.previews.size == 5 })
    }
}
