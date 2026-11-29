package dev.syncr.prototype.link

import java.io.IOException
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

/**
 * The connection's own writer thread (decision 44). The link thread hands each stream message here and goes straight on to the
 * next pen frame, so a socket write the Wi-Fi holds up (263 ms in the 2026-11-28 trial) no longer stops the datagrams and the
 * Bluetooth carrier getting new frames. The stream still carries every message, in the order handed over.
 *
 * Bounds: at most [maxItems] messages or [maxBytes] bytes wait (about 2.5 s of pen frames); a full queue makes [put] wait, as the
 * blocking write did, so the core's own queue backs up and merges as before. A message that is [Item.alone] (a file chunk, a
 * trackpad packet: each judged by its own rules at the moment it goes) is handed over only once everything before it is written,
 * so it never waits behind a backlog and a note copy never queues far ahead of the next pen frame (remaining-v1 L.5).
 *
 * The first write that fails ends the queue: [put] then throws, which ends the connection as the failed write did.
 */
internal class StreamWriter(
    private val sink: Sink,
    private val maxItems: Int = MAX_ITEMS,
    private val maxBytes: Int = MAX_BYTES,
    name: String = "syncr-link-writer",
) {
    /** Writes one message to the socket (writer thread); throws when the connection is gone. */
    fun interface Sink { @Throws(IOException::class) fun write(item: Item) }

    /** One stream message as the link thread handed it over. [writtenNs] is set by the sink when the write returned. */
    class Item(
        val bytes: ByteArray,
        val streamLen: Int,
        val framed: Boolean,
        /** Live ink body kind (1 Begin … 5 Hover); 0 for any other message. */
        val body: Int = 0,
        val number: Int = -1,
        val queuedPreview: Long = 0,
        val poppedNs: Long = 0,
        val datagram: Boolean = false,
        /** The hitch tap's Bluetooth offer for this frame: 0 none, 1 taken, 2 not taken, with its start and end. */
        val bluetooth: Byte = 0,
        val bluetoothStartNs: Long = 0,
        val bluetoothEndNs: Long = 0,
        /** Written only once nothing is queued or being written ahead of it. */
        val alone: Boolean = false,
        /** Encodes the message again when it is written (a pong says when it was written). */
        val restamp: (() -> ByteArray)? = null,
    ) {
        @Volatile var writtenNs = 0L
    }

    private val lock = ReentrantLock()
    private val changed = lock.newCondition()
    private val queue = ArrayDeque<Item>()
    private var bytes = 0
    private var writing = false
    private var stopped = false
    @Volatile var failure: IOException? = null
        private set
    /** Live ink frames written, for the link thread's pen-to-write record ([drainWritten]). */
    private val written = ConcurrentLinkedQueue<Item>()

    /** The most messages that ever waited, and how many were still waiting at [stop], for the disconnect line. */
    @Volatile var deepest = 0
        private set
    @Volatile var dropped = 0
        private set

    private val thread = Thread(::run, name).apply { isDaemon = true; priority = Thread.MAX_PRIORITY; start() }

    /** Link thread. Queues [item]; waits only while the queue is full, or for an [Item.alone] until it is empty. */
    @Throws(IOException::class)
    fun put(item: Item) {
        lock.withLock {
            while (true) {
                failure?.let { throw IOException("stream write failed earlier", it) }
                if (stopped) throw IOException("stream writer stopped")
                val room = if (item.alone) queue.isEmpty() && !writing
                else queue.isEmpty() || (queue.size < maxItems && bytes + item.streamLen <= maxBytes)
                if (room) break
                changed.await(WAIT_SLICE_MS, TimeUnit.MILLISECONDS)
            }
            queue.addLast(item)
            bytes += item.streamLen
            if (queue.size > deepest) deepest = queue.size
            changed.signalAll()
        }
    }

    /** Link thread: hands every live ink frame written since the last call to [each], in order. */
    fun drainWritten(each: (Item) -> Unit) {
        while (true) each(written.poll() ?: return)
    }

    /** Waits up to [timeoutMs] for everything queued to be written; false when it was not (or the queue ended). */
    fun flush(timeoutMs: Long): Boolean {
        val until = System.nanoTime() + timeoutMs * 1_000_000L
        lock.withLock {
            while (queue.isNotEmpty() || writing) {
                if (failure != null || stopped) return false
                val left = until - System.nanoTime()
                if (left <= 0) return false
                changed.awaitNanos(minOf(left, WAIT_SLICE_MS * 1_000_000L))
            }
        }
        return failure == null
    }

    /** Ends the queue; what is still waiting is dropped. A write in flight ends when the socket is closed. */
    fun stop() {
        lock.withLock { if (!stopped) dropped = queue.size; stopped = true; queue.clear(); bytes = 0; changed.signalAll() }
        thread.interrupt()
    }

    private fun run() {
        while (true) {
            val item = lock.withLock {
                while (queue.isEmpty() && !stopped) {
                    try { changed.await() } catch (_: InterruptedException) { }
                }
                if (stopped) return
                writing = true
                queue.first()
            }
            val ok = try {
                sink.write(item)
                true
            } catch (e: IOException) {
                failure = e
                false
            } catch (e: RuntimeException) {
                failure = IOException("stream write failed: ${e.javaClass.simpleName}", e)
                false
            }
            lock.withLock {
                writing = false
                if (queue.isNotEmpty() && queue.first() === item) { queue.removeFirst(); bytes -= item.streamLen }
                if (!ok) stopped = true
                changed.signalAll()
            }
            if (!ok) return
            if (item.body != 0) written.add(item)
        }
    }

    companion object {
        /** About 2.5 s of pen frames at the S Pen's ~470 a second. */
        const val MAX_ITEMS = 1200
        /** Durable stroke chunks and controls count by their bytes. */
        const val MAX_BYTES = 512 * 1024
        private const val WAIT_SLICE_MS = 20L
    }
}
