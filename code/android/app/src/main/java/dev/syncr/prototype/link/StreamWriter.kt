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
 * The link thread never waits here (improve-v1 P3). It asks [room] for a message's [Lane] before it takes the message from where it
 * waits (the control queue, the core's live ink queue, the transfer's file), and hands it over with [put] only when there is room;
 * with none, the message stays where it was and the link thread goes on (a preview frame is numbered when the core hands it out, so
 * one must never be taken that cannot be written). Each lane has its own bound, so a stroke's commit cannot use up the room the pen's
 * frames need:
 *
 * | Lane | Bound |
 * |---|---|
 * | [Lane.PREVIEW] live ink frames | [maxItems] frames and [maxBytes] bytes (about 2.5 s of pen frames) |
 * | [Lane.DURABLE] stroke chunks | [maxBytes] bytes |
 * | [Lane.CONTROL] control messages | [MAX_CONTROL] messages and [MAX_CONTROL_BYTES] bytes |
 * | [Lane.ALONE] a file chunk or `file_end`, a trackpad packet | written only once nothing is queued or being written ahead of it |
 *
 * A lane takes a message while it is under its bound or empty, so one larger than the bound still goes. The most held at once is
 * about 1.1 MiB, plus one message over the bound in each lane.
 *
 * The first write that fails ends the queue: [put] then throws, which ends the connection as the failed write did.
 */
internal class StreamWriter(
    private val sink: Sink,
    private val maxItems: Int = MAX_ITEMS,
    private val maxBytes: Int = MAX_BYTES,
    name: String = "syncr-link-writer",
    /** What [flush] counts its timeout on. */
    private val clock: Clock = Clock.SYSTEM,
) {
    /** Writes one message to the socket (writer thread); throws when the connection is gone. */
    fun interface Sink { @Throws(IOException::class) fun write(item: Item) }

    /** Where a message waits its turn, each with its own bound (see the class). */
    enum class Lane { CONTROL, PREVIEW, DURABLE, ALONE }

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
        val lane: Lane get() = when {
            alone -> Lane.ALONE
            body != 0 -> Lane.PREVIEW
            framed -> Lane.DURABLE
            else -> Lane.CONTROL
        }
    }

    private val lock = ReentrantLock()
    private val changed = lock.newCondition()
    private val queue = ArrayDeque<Item>()
    private var stopped = false
    @Volatile var failure: IOException? = null
        private set
    /** Live ink frames written, for the link thread's pen-to-write record ([drainWritten]). */
    private val written = ConcurrentLinkedQueue<Item>()

    // Each lane's count and bytes, written under [lock] and read by [room] without it: the writer only lowers them meanwhile, so
    // a stale read can only say "no room" too early, and the wake after the next write corrects that.
    @Volatile private var size = 0
    @Volatile private var writing = false
    @Volatile private var previewItems = 0
    @Volatile private var previewBytes = 0
    @Volatile private var durableBytes = 0
    @Volatile private var controlItems = 0
    @Volatile private var controlBytes = 0
    /** The link thread found no room: the writer runs [onRoom] after its next write. */
    @Volatile private var wanted = false

    /** Run by the writer thread after a write when the link thread was refused room (the link thread's wake). */
    @Volatile var onRoom: Runnable? = null

    /** The most messages that ever waited, and how many were still waiting at [stop], for the disconnect line. */
    @Volatile var deepest = 0
        private set
    @Volatile var dropped = 0
        private set

    private val thread = Thread(::run, name).apply { isDaemon = true; priority = Thread.MAX_PRIORITY; start() }

    /**
     * Link thread. Whether a message of [lane] may be handed over now. Never waits and takes no lock. False also asks the writer to
     * run [onRoom] after its next write.
     */
    fun room(lane: Lane): Boolean {
        if (fits(lane)) return true
        // Asked for, then looked at again: the writer lowers the counts before it reads [wanted], so a write that ends in between is
        // seen here or wakes the link thread. Only the writer clears it.
        wanted = true
        return fits(lane)
    }

    private fun fits(lane: Lane): Boolean = when (lane) {
        Lane.ALONE -> size == 0 && !writing
        Lane.PREVIEW -> previewItems == 0 || (previewItems < maxItems && previewBytes < maxBytes)
        Lane.DURABLE -> durableBytes == 0 || durableBytes < maxBytes
        Lane.CONTROL -> controlItems == 0 || (controlItems < MAX_CONTROL && controlBytes < MAX_CONTROL_BYTES)
    }

    /** Link thread. Queues [item], whose lane [room] said had room. Never waits; throws once the queue has ended. */
    @Throws(IOException::class)
    fun put(item: Item) {
        lock.withLock {
            failure?.let { throw IOException("stream write failed earlier", it) }
            if (stopped) throw IOException("stream writer stopped")
            queue.addLast(item)
            count(item, +1)
            size = queue.size
            if (queue.size > deepest) deepest = queue.size
            changed.signalAll()
        }
    }

    /** Under [lock]: [item]'s lane counts [sign] times its bytes and one message. */
    private fun count(item: Item, sign: Int) {
        val n = sign * item.streamLen
        when (item.lane) {
            Lane.PREVIEW -> { previewItems += sign; previewBytes += n }
            Lane.DURABLE -> durableBytes += n
            Lane.CONTROL -> { controlItems += sign; controlBytes += n }
            Lane.ALONE -> Unit
        }
    }

    /** Link thread: hands every live ink frame written since the last call to [each], in order. */
    fun drainWritten(each: (Item) -> Unit) {
        while (true) each(written.poll() ?: return)
    }

    /** Waits up to [timeoutMs] for everything queued to be written; false when it was not (or the queue ended). Only at a stop. */
    fun flush(timeoutMs: Long): Boolean {
        val until = clock.nowNs() + timeoutMs * 1_000_000L
        lock.withLock {
            while (queue.isNotEmpty() || writing) {
                if (failure != null || stopped) return false
                val left = until - clock.nowNs()
                if (left <= 0) return false
                changed.awaitNanos(minOf(left, WAIT_SLICE_MS * 1_000_000L))
            }
        }
        return failure == null
    }

    /** Ends the queue; what is still waiting is dropped. A write in flight ends when the socket is closed. */
    fun stop() {
        lock.withLock {
            if (!stopped) dropped = queue.size
            stopped = true; queue.clear(); size = 0
            previewItems = 0; previewBytes = 0; durableBytes = 0; controlItems = 0; controlBytes = 0
            changed.signalAll()
        }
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
                if (queue.isNotEmpty() && queue.first() === item) { queue.removeFirst(); count(item, -1); size = queue.size }
                writing = false
                if (!ok) stopped = true
                changed.signalAll()
            }
            if (wanted) { wanted = false; onRoom?.run() }
            if (!ok) return
            if (item.body != 0) written.add(item)
        }
    }

    companion object {
        /** About 2.5 s of pen frames at the S Pen's ~470 a second. */
        const val MAX_ITEMS = 1200
        /** The preview lane's bytes, and the durable lane's. */
        const val MAX_BYTES = 512 * 1024
        /** Control messages waiting: far more than a link ever queues (pings, the pad's state, pointer packets go ALONE). */
        const val MAX_CONTROL = 256
        const val MAX_CONTROL_BYTES = 64 * 1024
        private const val WAIT_SLICE_MS = 20L
    }
}
