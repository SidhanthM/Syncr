package dev.syncr.prototype.link

import dev.syncr.core.Brush
import dev.syncr.core.BrushFamily
import dev.syncr.core.BrushSize
import dev.syncr.core.InkColour
import dev.syncr.core.LinkMessage
import dev.syncr.core.newId
import java.io.File
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.file.Files
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Bluetooth only on the host: a real LinkClient and the real core against [FakeMac], with a loopback socket in place of the sealed channel. */
class BluetoothOnlyTest {
    private val mac = FakeMac()
    private val store = MemoryStore()
    private val notes = NotesFixture()
    private val feed = PenFeed()
    private val pool = IdPool({ newId() })
    private val temp: File = Files.createTempDirectory("syncr-only-").toFile()
    private val events = CopyOnWriteArrayList<LinkEvent>()
    private val offers = CopyOnWriteArrayList<ByteArray>()
    private val brush = Brush(BrushFamily.PEN, BrushSize.SMALL, InkColour.INK)
    private val note = newId()
    private val sheet = newId()
    private lateinit var client: LinkClient

    private fun status() = events.filterIsInstance<LinkEvent.Status>().lastOrNull()?.status

    private fun start(transport: Transport) {
        val token = "ab".repeat(32)
        mac.tokens += token
        store.save(Pairing(MAC_ID, "Fake Mac", token))
        notes.notes += NoteMeta(note, 3, "On the phone")
        notes.contents[note] = ByteArray(1_000)
        notes.headsOf[note] = mapOf("me" to "op9")
        val carrier = object : InkCarrier {
            override val payload = 512
            override fun offer(bytes: ByteArray, offset: Int, length: Int): Boolean { offers += bytes.copyOfRange(offset, offset + length); return true }
            override val status = "fake"
            override fun close() = Unit
        }
        val config = ClientConfig("Test phone", store, notes, Clock.SYSTEM, temp, CorePreviewOut(), feed, { }, ids = pool, transport = transport, bluetooth = { _, _, _ -> carrier })
        client = LinkClient(config, { p -> Endpoint.bluetooth(p) }, { events += it })
        client.notesChanged(notes.notes)
        client.start()
    }

    @After fun tearDown() {
        client.stop(wait = true)
        mac.close()
        temp.deleteRecursively()
    }

    @Test fun strokesGoToTheMacAndNoNotesGoEitherWay() {
        start { endpoint, _ ->
            assertTrue(endpoint.bluetooth)
            Socket().apply { connect(InetSocketAddress("127.0.0.1", mac.port)) }
        }
        assertTrue(mac.await { status()?.phase == Phase.CONNECTED })
        mac.send(LinkMessage.Bluetooth("5c1d7e4f-0a1b-4c2d-9e3f-53796e637201", "00ff10aabbccdd01"))
        client.wishes.pad(true)
        assertTrue(mac.await { mac.controls.contains(LinkMessage.Pad(true)) })
        mac.send(testTarget(note, sheet, true))
        assertTrue(mac.await { events.any { it is LinkEvent.Target && it.target.usable } })
        val said = LinkMessage.Want(listOf(note), mapOf(note to mapOf("me" to "op9")))
        assertTrue("the Mac hears how far this phone's copy goes", mac.await { mac.controls.contains(said) })
        mac.send(testTarget(note, sheet, true))

        val pen = StreamPen(feed, pool, { StreamTarget(note, sheet, true) }, { brush })
        assertTrue(pen.down(100f, 100f, .5f, 0f, 0f, 1000, false, false)); pen.flush()
        pen.move(200f, 200f, .6f, 0f, 0f, 1008); pen.flush()
        pen.up()
        assertTrue("the whole stroke goes on the stream", mac.await { mac.strokeChunks.isNotEmpty() })
        assertTrue("its live frames go by the carrier", mac.await { offers.size == 4 })
        assertTrue("and never on the stream", mac.previews.isEmpty())
        assertEquals("kept until the Mac says it has it", 1, client.keptStrokes)
        mac.send(LinkMessage.StrokeAck(pen.lastStrokeId!!, true, null))
        assertTrue(mac.await { client.keptStrokes == 0 })

        // A note changes here, and the Mac asks for one: nothing about notes leaves the phone.
        notes.notes[0] = NoteMeta(note, 4, "On the phone")
        client.notesChanged(notes.notes)
        mac.send(LinkMessage.Want(listOf(note), null))
        mac.send(LinkMessage.StrokesGone(listOf(pen.lastStrokeId!!)))
        assertTrue("told what is gone", mac.await { events.any { it is LinkEvent.Gone && it.ids == setOf(pen.lastStrokeId!!) } })
        assertTrue(mac.controls.none { it is LinkMessage.Notes || it is LinkMessage.File })
        assertEquals("said once for a note", 1, mac.controls.count { it is LinkMessage.Want })
    }

    @Test fun aStopIsTakenWhileTheMacIsStillLookedFor() {
        val looking = CountDownLatch(1)
        val interrupted = CountDownLatch(1)
        start { _, _ ->
            looking.countDown()
            try { Thread.sleep(60_000) } catch (_: InterruptedException) { interrupted.countDown() }
            throw IOException("No Mac found by Bluetooth.")
        }
        looking.await()
        assertTrue(mac.await { status()?.message == "Looking for Fake Mac by Bluetooth…" })
        client.stop()
        assertTrue("the search is given up", mac.await { interrupted.count == 0L })
    }
}
