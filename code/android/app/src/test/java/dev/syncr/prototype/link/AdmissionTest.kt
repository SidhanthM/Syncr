package dev.syncr.prototype.link

import dev.syncr.core.Brush
import dev.syncr.core.BrushFamily
import dev.syncr.core.BrushSize
import dev.syncr.core.InkColour
import dev.syncr.core.LinkMessage
import dev.syncr.core.newId
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.locks.LockSupport
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Improve v1 P3: the scheduler takes a message from where it waits only when the stream writer has room in its lane, so the link
 * thread never waits on the stream and a frame the core numbered is always written. With no room nothing is taken, nothing behind a
 * waiting control overtakes it, and what is judged when it goes (a trackpad packet's age, a large file's wait for a quiet pen) is
 * judged when it is taken.
 */
class AdmissionTest {
    private val clock = FakeClock(10_000)
    private val out = FakeOut()
    private val feed = PenFeed(clock)
    private val pump = FeedPump(feed, out, clock)
    private val scheduler = SendScheduler(out, pump, clock)
    private val full = HashSet<StreamWriter.Lane>()
    init { scheduler.room = { lane -> lane !in full } }

    private class Gate : PointerGate {
        var seq = 0L
        var expired = 0
        override val pointerStamped = false
        override fun nextPointerSeq() = ++seq
        override fun pointerExpired(): Boolean { expired++; return true }
    }

    private fun preview() { out.hover(1, "n", "s", 0, 1f, 1f, 0) }
    private fun durable() = out.durableChunk()

    private class Chunks(var n: Int = 3, override val small: Boolean = false) : FileSource {
        var taken = 0
        override fun next(): ByteArray? { if (taken >= n) return null; taken++; return byteArrayOf(Wire.KIND_FILE.toByte(), taken.toByte()) }
        override val finished get() = taken >= n
        override fun close() {}
    }

    @Test fun aControlWithNoRoomHoldsBackEverythingBehindIt() {
        scheduler.sendControl(LinkMessage.Viewing("n1"))
        preview(); durable()
        val f = Chunks().also { scheduler.file = it }
        full += StreamWriter.Lane.CONTROL
        assertNull(scheduler.poll())
        assertEquals("no preview overtook the control", 1, out.queuedPreviewBytes() / 3)
        assertEquals(0, f.taken)
        full.clear()
        assertEquals(LinkMessage.Viewing("n1"), Messages.parse(scheduler.next()!!))
        assertEquals(5, scheduler.next()!![2].toInt()) // then the preview frame
    }

    @Test fun previewGoesWhileTheDurableLaneIsFullAndTheChunkWaitsInTheCore() {
        durable(); preview()
        full += StreamWriter.Lane.DURABLE
        assertEquals("the preview frame", 5, scheduler.next()!![2].toInt())
        assertNull("the chunk stays in the core while its lane is full", scheduler.poll())
        full.clear()
        assertEquals(Wire.KIND_STROKE, Wire.kind(scheduler.next()!!))
    }

    @Test fun nothingIsTakenFromTheCoreWhileThePreviewLaneIsFull() {
        preview(); preview()
        full += StreamWriter.Lane.PREVIEW
        assertNull(scheduler.poll())
        assertEquals("both frames are still in the core, unnumbered", 6, out.queuedPreviewBytes())
    }

    @Test fun aFileChunkIsNotTakenWhileTheWriterIsBusy() {
        val f = Chunks(small = true).also { scheduler.file = it }
        full += StreamWriter.Lane.ALONE
        assertNull(scheduler.poll())
        assertEquals("the chunk index did not move", 0, f.taken)
        full.clear()
        assertEquals(Wire.KIND_FILE, Wire.kind(scheduler.next()!!))
        assertEquals(1, f.taken)
    }

    @Test fun aLargeFileWaitingForTheWriterStillWaitsForThePenWhenItCouldGo() {
        val f = Chunks().also { scheduler.file = it }
        full += StreamWriter.Lane.ALONE
        assertNull(scheduler.poll())
        // The pen starts while the chunk waits for the writer: when the writer is free the pen is judged again, and wins.
        feed.enabled = true
        CanvasMirror(feed, IdPool({ newId() }).also { it.topUp() }).begin(newId(), newId(), Brush(BrushFamily.PEN, BrushSize.SMALL, InkColour.INK), 1f, 0f, 0f, false, false)
        full.clear()
        assertEquals(1, scheduler.next()!![2].toInt()) // the Begin
        assertNull("the large file waits for the pen to go quiet", scheduler.poll())
        assertEquals(0, f.taken)
    }

    @Test fun aTrackpadPacketIsJudgedWhenItCanGoNotBefore() {
        val gate = Gate().also { scheduler.pointerGate = it }
        scheduler.queuePointer(PointerInput(click = 1))
        full += StreamWriter.Lane.ALONE
        clock.now += SendScheduler.POINTER_MAX_AGE_NS / 1_000_000 + 1 // it waits behind a held write past the age limit
        assertNull(scheduler.poll())
        assertEquals("not judged while it cannot go", 0, gate.expired)
        full.clear()
        assertEquals(LinkMessage.PointerMode(1, false), Messages.parse(scheduler.next()!!))
        assertEquals(1, gate.expired)
    }

    @Test fun theRealWriterSaysNoRoomWithoutWaitingAndWakesTheLinkThreadWhenThereIs() {
        val release = CountDownLatch(1)
        val w = StreamWriter({ release.await() }, maxItems = 2, maxBytes = 1_000)
        try {
            val me = Thread.currentThread()
            w.onRoom = Runnable { LockSupport.unpark(me) }
            fun item(body: Int, len: Int = 10, framed: Boolean = true, alone: Boolean = false) = StreamWriter.Item(ByteArray(len), len, framed, body, alone = alone)
            assertTrue(w.room(StreamWriter.Lane.PREVIEW)); w.put(item(2))
            assertTrue(w.room(StreamWriter.Lane.PREVIEW)); w.put(item(2))
            val t0 = System.nanoTime()
            assertFalse("two frames fill a lane of two", w.room(StreamWriter.Lane.PREVIEW))
            assertTrue("a refusal does not wait", System.nanoTime() - t0 < 5_000_000)
            assertFalse("the writer is busy", w.room(StreamWriter.Lane.ALONE))
            assertTrue("the durable lane has its own room", w.room(StreamWriter.Lane.DURABLE)); w.put(item(0, len = 2_000))
            assertFalse("one chunk past the bound fills it", w.room(StreamWriter.Lane.DURABLE))
            assertTrue("controls have their own room", w.room(StreamWriter.Lane.CONTROL)); w.put(item(0, framed = false))
            release.countDown()
            val until = System.nanoTime() + 2_000_000_000L
            while (!w.room(StreamWriter.Lane.ALONE) && System.nanoTime() < until) LockSupport.parkNanos(until - System.nanoTime())
            assertTrue("woken when the writer went idle", w.room(StreamWriter.Lane.ALONE))
        } finally { w.stop() }
    }

    @Test(timeout = 30_000) fun noWakeIsLostBetweenARefusalAndTheWriteThatMakesRoom() {
        val w = StreamWriter({ LockSupport.parkNanos((it.number % 3) * 20_000L) }, maxItems = 1)
        try {
            val me = Thread.currentThread()
            w.onRoom = Runnable { LockSupport.unpark(me) }
            var parks = 0
            for (n in 0 until 10_000) {
                while (!w.room(StreamWriter.Lane.PREVIEW)) {
                    val t = System.nanoTime()
                    LockSupport.parkNanos(2_000_000_000L)
                    assertTrue("frame $n: a park ran its full 2 s, the wake was lost", System.nanoTime() - t < 1_500_000_000L)
                    parks++
                }
                w.put(StreamWriter.Item(ByteArray(8), 8, true, 2, number = n))
            }
            assertTrue(w.flush(5_000))
            println("ADMISSION 10000 frames through a one-frame lane, $parks parks, none lost")
        } finally { w.stop() }
    }

    @Test fun withoutAWriterEveryLaneHasRoom() {
        val plain = SendScheduler(out, pump, clock)
        preview()
        assertEquals(5, plain.next()!![2].toInt())
    }
}
