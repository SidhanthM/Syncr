package dev.syncr.prototype.link

/**
 * Bluetooth ink v1 B.2: a third carrier of live preview frames beside the connection and the datagrams. The connection still
 * carries every frame; this only races it, so a carrier that is off, out of range or refused only means one carrier fewer.
 * The link thread calls [offer] right after the datagram send and never waits on it.
 */
interface InkCarrier {
    /** The largest payload the carrier takes now; 0 until it is ready (or after it dropped). Read on the link thread each pass. */
    val payload: Int

    /**
     * One frame's payload ([length] bytes of [bytes] from [offset]: key, frame number, the frame with its length), copied and queued.
     * The carrier writes from its own thread, packing consecutive waiting frames into one write. False when it was not taken (not
     * ready). Never blocks on the radio.
     */
    fun offer(bytes: ByteArray, offset: Int, length: Int): Boolean

    /** One line for the link status and the log: state, connection interval, counts. */
    val status: String

    fun close()
}

/** Opens the carrier for one connection when the Mac offers it (`bluetooth`): null when it is off on this phone or cannot run. */
fun interface InkCarrierFactory {
    fun open(service: String, log: (String) -> Unit): InkCarrier?
}

/** The characteristic the Mac takes payloads on (write without response), inside the per-connection service. Same in both apps. */
const val BLUETOOTH_INK_CHARACTERISTIC = "53796e63-0001-4b8a-9c1e-6c6976652d69"

/**
 * Packs the frames waiting for the radio into one write: the first payload whole (key, number, its frame with its length), then
 * the frame of each payload after it while the numbers run on and the write stays within [limit]. Takes what it packs off
 * [queue]; returns the write and how many frames it holds, or null when nothing waits. Each payload is one frame (the core's).
 */
fun packInkPayloads(queue: ArrayDeque<ByteArray>, limit: Int): Pair<ByteArray, Int>? {
    val first = queue.removeFirstOrNull() ?: return null
    val out = java.io.ByteArrayOutputStream(maxOf(limit, first.size))
    out.write(first)
    var number = inkPayloadNumber(first)
    var n = 1
    while (true) {
        val p = queue.firstOrNull() ?: break
        if (inkPayloadNumber(p) != number + 1 || out.size() + p.size - INK_PAYLOAD_HEADER > limit) break
        out.write(p, INK_PAYLOAD_HEADER, p.size - INK_PAYLOAD_HEADER)
        queue.removeFirst(); number++; n++
    }
    return out.toByteArray() to n
}

/** Key u64 and first frame number u32 (big-endian) in front of a payload's frames. */
const val INK_PAYLOAD_HEADER = 12

/** The first frame number of a payload. */
fun inkPayloadNumber(p: ByteArray): Int =
    ((p[8].toInt() and 0xff) shl 24) or ((p[9].toInt() and 0xff) shl 16) or ((p[10].toInt() and 0xff) shl 8) or (p[11].toInt() and 0xff)

/**
 * The Bluetooth carrier's queue (Bluetooth ink v1): one-frame payloads waiting for the radio, with the two limits that keep them
 * fresh. A frame that waited longer than [staleNs] is dropped (a late Bluetooth copy is no use: the other paths have it by then).
 * Writes are paced to [rate] bytes a second, because the phone's stack takes writes faster than the air carries them and holds the
 * excess in a queue of its own, where frames would grow late unseen. Not thread-safe: the carrier holds its lock around it.
 */
class InkSendQueue(
    private val capacity: Int = 64,
    private val staleNs: Long = 40_000_000L,
) {
    private val frames = ArrayDeque<ByteArray>()
    private val times = ArrayDeque<Long>()
    private var tokens = 0.0
    private var lastNs = Long.MIN_VALUE
    /** Frames dropped because the queue was full, or because they went stale waiting. */
    var overflowed = 0L
        private set
    var stale = 0L
        private set
    val size get() = frames.size

    fun add(payload: ByteArray, nowNs: Long) {
        if (frames.size >= capacity) { frames.removeFirst(); times.removeFirst(); overflowed++ }
        frames.addLast(payload); times.addLast(nowNs)
    }

    fun clear() { frames.clear(); times.clear() }

    sealed interface Next
    /** Write [bytes]: [count] frames packed. */
    class Write(val bytes: ByteArray, val count: Int) : Next
    /** The budget is short: look again in [ns]. */
    class Wait(val ns: Long) : Next
    data object Empty : Next

    /** At [nowNs], what to write within [limit] bytes at [rate] bytes a second. */
    fun next(nowNs: Long, limit: Int, rate: Int): Next {
        while (times.isNotEmpty() && nowNs - times.first() > staleNs) { frames.removeFirst(); times.removeFirst(); stale++ }
        val head = frames.firstOrNull() ?: return Empty
        val burst = 2.0 * limit
        tokens = if (lastNs == Long.MIN_VALUE) burst else minOf(burst, tokens + (nowNs - lastNs) * rate / 1e9)
        lastNs = nowNs
        if (tokens < head.size) return Wait(((head.size - tokens) * 1e9 / rate).toLong().coerceAtLeast(500_000L))
        val before = frames.size
        val (bytes, n) = packInkPayloads(frames, minOf(limit, tokens.toInt()))!!
        repeat(before - frames.size) { times.removeFirst() }
        tokens -= bytes.size
        return Write(bytes, n)
    }
}
