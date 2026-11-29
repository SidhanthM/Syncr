package dev.syncr.prototype.link

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.IOException
import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** Decision 44: the link thread hands stream messages to the writer thread and goes on; a stalled write holds up only the stream. */
class StreamWriterTest {
    private fun item(n: Int, len: Int = 100, alone: Boolean = false, body: Int = 2) =
        StreamWriter.Item(ByteArray(len), len, framed = true, body = body, number = n, alone = alone)

    @Test(timeout = 10_000) fun aStalledWriteDoesNotHoldUpTheLinkThread() {
        val release = CountDownLatch(1)
        val order = Collections.synchronizedList(mutableListOf<Int>())
        val w = StreamWriter({ it -> if (it.number == 0) release.await(); order.add(it.number); it.writtenNs = System.nanoTime() })
        try {
            val t0 = System.nanoTime()
            for (n in 0 until 500) w.put(item(n))
            val handOffMs = (System.nanoTime() - t0) / 1_000_000
            assertTrue("500 frames took $handOffMs ms to hand over behind a stalled write", handOffMs < 100)
            Thread.sleep(263)
            release.countDown()
            assertTrue(w.flush(2_000))
            assertEquals((0 until 500).toList(), order.toList())
            var seen = 0
            w.drainWritten { assertEquals(seen++, it.number); assertTrue(it.writtenNs >= t0) }
            assertEquals(500, seen)
        } finally { w.stop() }
    }

    @Test(timeout = 10_000) fun aFullQueueWaitsAsTheBlockingWriteDid() {
        val release = CountDownLatch(1)
        val w = StreamWriter({ release.await() }, maxItems = 4)
        try {
            for (n in 0 until 4) w.put(item(n)) // one being written (it still counts), three waiting
            val blocked = Thread { w.put(item(4)) }.apply { start() }
            blocked.join(100)
            assertTrue("a fifth frame went into a full queue", blocked.isAlive)
            release.countDown()
            blocked.join(1_000)
            assertTrue(!blocked.isAlive)
        } finally { w.stop() }
    }

    @Test(timeout = 10_000) fun theByteBoundCountsAndOneLargeMessageStillGoes() {
        val release = CountDownLatch(1)
        val w = StreamWriter({ release.await() }, maxBytes = 1_000)
        try {
            w.put(item(0, len = 100)) // being written: its bytes still count
            w.put(item(1, len = 800))
            val blocked = Thread { w.put(item(2, len = 600)) }.apply { start() }
            blocked.join(100)
            assertTrue("bytes over the bound went into the queue", blocked.isAlive)
            release.countDown()
            blocked.join(1_000)
            assertTrue(!blocked.isAlive)
            assertTrue(w.flush(1_000))
            w.put(item(3, len = 5_000)) // larger than the bound, into an empty queue
            assertTrue(w.flush(1_000))
        } finally { w.stop() }
    }

    @Test(timeout = 10_000) fun anAloneMessageWaitsUntilEverythingAheadIsWritten() {
        val release = CountDownLatch(1)
        val order = Collections.synchronizedList(mutableListOf<Int>())
        val w = StreamWriter({ if (it.number == 0) release.await(); order.add(it.number) })
        try {
            w.put(item(0)); w.put(item(1))
            val chunk = Thread { w.put(item(2, alone = true, body = 0)) }.apply { start() }
            chunk.join(100)
            assertTrue("a file chunk queued behind a stalled write", chunk.isAlive)
            release.countDown()
            chunk.join(1_000)
            assertTrue(w.flush(1_000))
            assertEquals(listOf(0, 1, 2), order.toList())
            var lives = 0
            w.drainWritten { lives++ }
            assertEquals("only live ink frames are handed back", 2, lives)
        } finally { w.stop() }
    }

    @Test(timeout = 10_000) fun aFailedWriteEndsTheQueueAndTheNextPutThrows() {
        val failed = CountDownLatch(1)
        val w = StreamWriter({ if (it.number == 1) { failed.countDown(); throw IOException("broken pipe") } })
        try {
            w.put(item(0)); w.put(item(1))
            assertTrue(failed.await(1, TimeUnit.SECONDS))
            val until = System.nanoTime() + 1_000_000_000L
            while (w.failure == null && System.nanoTime() < until) Thread.sleep(1)
            assertEquals("broken pipe", w.failure?.message)
            try { w.put(item(2)); fail("put after a failed write") } catch (_: IOException) { }
            assertTrue(!w.flush(100))
        } finally { w.stop() }
    }

    @Test(timeout = 10_000) fun stopDropsWhatWaitsAndCountsIt() {
        val release = CountDownLatch(1)
        val w = StreamWriter({ release.await() })
        for (n in 0 until 10) w.put(item(n))
        Thread.sleep(20)
        w.stop()
        release.countDown()
        assertTrue("dropped ${w.dropped}", w.dropped in 9..10)
        try { w.put(item(10)); fail("put after stop") } catch (_: IOException) { }
    }

    @Test(timeout = 10_000) fun aRestampedMessageIsEncodedAtItsWrite() {
        val seen = Collections.synchronizedList(mutableListOf<Int>())
        val w = StreamWriter({ it.restamp?.invoke()?.let { b -> seen.add(b.size) } })
        try {
            var calls = 0
            w.put(StreamWriter.Item(ByteArray(3), 3, framed = false, restamp = { calls++; ByteArray(7) }))
            assertTrue(w.flush(1_000))
            assertEquals(listOf(7), seen.toList())
            assertEquals(1, calls)
        } finally { w.stop() }
    }
}
