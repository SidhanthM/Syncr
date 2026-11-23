package dev.syncr.prototype.link

import dev.syncr.core.Brush
import dev.syncr.core.BrushFamily
import dev.syncr.core.BrushSize
import dev.syncr.core.CoordinateSpace
import dev.syncr.core.InkColour
import dev.syncr.core.InkStroke
import dev.syncr.core.PreviewBody
import dev.syncr.core.PreviewFrame
import dev.syncr.core.SampleChannels
import dev.syncr.core.StrokeCommit
import dev.syncr.core.decodePreviewFrame
import dev.syncr.core.encodePreviewFrame
import dev.syncr.core.newId
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Deepen-link I.1 on the phone: one core call per pen batch, packed; frames come back ready for the socket and the second path. */
class InkSeamTest {
    private val note = newId()
    private val sheet = newId()
    private val brush = Brush(BrushFamily.PEN, BrushSize.MEDIUM, InkColour.BLUE)

    @Test fun aPackedBatchIsTheFrameTheCoreWouldEncode() {
        val out = CorePreviewOut()
        val id = newId()
        val stroke = InkStroke(note, sheet, id, brush, CoordinateSpace.VIEW_RELATIVE, 4u, 9u, true, true)
        val n = 5
        val x = FloatArray(PenFeed.MAX_BATCH) { it * 1.5f }; val y = FloatArray(PenFeed.MAX_BATCH) { 3000f - it }
        val p = FloatArray(PenFeed.MAX_BATCH) { it / 10f }; val e = IntArray(PenFeed.MAX_BATCH) { it * 4 }
        val tilt = FloatArray(PenFeed.MAX_BATCH) { .1f * it }; val orientation = FloatArray(PenFeed.MAX_BATCH) { -.2f * it }
        val batch = BatchPacker().pack(7, n, x, y, p, e, tilt, orientation)
        assertTrue(out.samples(stroke, batch, 3, 1234, preview = true, collect = false))
        val sent = out.pop()!!
        assertEquals(0u, sent.datagramLen)
        assertEquals(2.toUByte(), sent.body)
        val message = sent.bytes.copyOfRange(4, sent.streamLen.toInt())
        assertArrayEquals(Wire.frame(message), sent.bytes.copyOf(sent.streamLen.toInt())) // the length is already in front
        val channels = SampleChannels(x.take(n), y.take(n), p.take(n), e.take(n).map { it.toUInt() }, tilt.take(n), orientation.take(n))
        val expected = PreviewFrame(9u, note, sheet, id, 3u, 1234uL, PreviewBody.Samples(7u, channels))
        assertArrayEquals(encodePreviewFrame(expected), message)
        assertEquals(channels, unpack(batch))
    }

    @Test fun framesAreNumberedFromWelcomeAndCarryTheOneBeforeThemAsADatagram() {
        val out = CorePreviewOut()
        fun hover(i: Long) = assertTrue(out.hover(9, note, sheet, i, i.toFloat(), 1f, 100 + i))
        hover(0)
        assertEquals("before welcome: no number, no datagram", 0u, out.pop()!!.datagramLen)
        out.welcomed()
        out.secondPath(0x00ff10aabbccdd01)
        hover(1)
        val first = out.pop()!!
        hover(2)
        val second = out.pop()!!
        for ((sent, number, frames) in listOf(Triple(first, 0, 1), Triple(second, 0, 2))) {
            val d = java.nio.ByteBuffer.wrap(sent.bytes, sent.streamLen.toInt(), sent.datagramLen.toInt())
            assertEquals(0x00ff10aabbccdd01, d.long)
            assertEquals(number, d.int)
            var count = 0
            while (d.hasRemaining()) { val len = d.short.toInt(); d.position(d.position() + len); count++ }
            assertEquals(frames, count)
        }
        // The datagram's last frame is the frame written to the connection.
        val tail = second.bytes.copyOfRange(second.bytes.size - (second.streamLen.toInt() - 4), second.bytes.size)
        assertArrayEquals(second.bytes.copyOfRange(4, second.streamLen.toInt()), tail)
        assertEquals(PreviewBody.Hover(2f, 1f), decodePreviewFrame(tail).body)
    }

    @Test fun eachPenBatchIsOneCallIntoTheCore() {
        val calls = ArrayList<String>()
        val fake = FakeOut()
        val counting = object : PreviewOut by fake {
            override fun begin(stroke: InkStroke, sequence: Long, sentMs: Long) = fake.begin(stroke, sequence, sentMs).also { calls += "begin" }
            override fun samples(stroke: InkStroke, batch: ByteArray, sequence: Long, sentMs: Long, preview: Boolean, collect: Boolean) =
                fake.samples(stroke, batch, sequence, sentMs, preview, collect).also { calls += "samples preview=$preview collect=$collect" }
            override fun end(stroke: InkStroke, sequence: Long, total: Int, sentMs: Long) = fake.end(stroke, sequence, total, sentMs).also { calls += "end" }
            override fun commit(commit: StrokeCommit) = fake.commit(commit).also { calls += "commit" }
        }
        val clock = FakeClock()
        val feed = PenFeed(clock).also { it.enabled = true }
        val pump = FeedPump(feed, counting, clock)
        pump.goOnline(keep = false)
        val id = newId()
        assertTrue(feed.begin(note, sheet, id, brush, CoordinateSpace.VIEW_RELATIVE, 2, commit = true, hasTilt = false, hasOrientation = false))
        for (batch in 0 until 3) {
            repeat(4) { feed.sample(batch * 4f + it, 1f, .5f, 0f, 0f, 10L + batch * 4 + it) }
            feed.flush()
        }
        feed.end()
        pump.pump()
        assertEquals(listOf("begin") + List(3) { "samples preview=true collect=true" } + listOf("end", "commit"), calls)
        assertEquals((0 until 12).map { it.toFloat() }, dev.syncr.core.decodeSamples(fake.commits.single().samples).x)
    }
}
