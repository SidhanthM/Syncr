package dev.syncr.prototype.link

import dev.syncr.core.Brush
import dev.syncr.core.BrushFamily
import dev.syncr.core.BrushSize
import dev.syncr.core.InkColour
import dev.syncr.core.LinkMessage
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
 * first, ending with that frame) is offered before the frame's write; a carrier that pauses turns the path off; closing ends it.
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

    private val mac = FakeMac(version = 1)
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
        client.connect(mac.endpoint)
        assertTrue(mac.await { statuses.lastOrNull()?.phase == Phase.NEEDS_CODE })
        client.submitCode("4242")
        assertTrue("connected", mac.await { statuses.lastOrNull()?.phase == Phase.CONNECTED })
    }

    @After fun tearDown() {
        client.stop(wait = true)
        mac.close()
        temp.deleteRecursively()
    }

    private fun stroke(x: Float) {
        val mirror = CanvasMirror(feed, pool)
        mirror.begin(note, sheet, brush, 1f, 0f, 0f, false, false)!!
        for (k in 0 until 3) { mirror.sample(x + k, 20f, .5f, 0f, 0f, 100L + k * 8); mirror.flush() }
        mirror.end()
    }

    /** The frames of a payload (the datagram layout): key, first number, then each frame with its u16 length. */
    private fun frames(payload: ByteArray): Pair<Int, List<ByteArray>> {
        val b = ByteBuffer.wrap(payload)
        assertEquals("the connection's key", key, b.long)
        val first = b.int
        val out = ArrayList<ByteArray>()
        while (b.hasRemaining()) { val n = b.short.toInt() and 0xffff; out += ByteArray(n).also { b.get(it) } }
        return first to out
    }

    @Test fun theMacsOfferOpensTheCarrierAndEachFrameIsOfferedWithTheLatestFramesThatFit() {
        start { s, _ -> services += s; carrier }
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
            assertTrue("it repeats the frames before it that fit: ${fs.size}", fs.size in minOf(i + 1, 2)..(i + 1))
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

    @Test fun withNoCarrierOnThisPhoneTheOfferIsLoggedAndWiFiCarriesOn() {
        start(null)
        mac.send(LinkMessage.Bluetooth(service, "%016x".format(key)))
        assertTrue(mac.await { logs.any { it == "Mac offers Bluetooth for live ink; off on this phone" } })
        stroke(10f)
        assertTrue("previews ${mac.previews.size} logs ${logs.takeLast(8)}", mac.await { mac.previews.size == 5 })
    }
}
