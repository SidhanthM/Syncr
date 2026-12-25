package dev.syncr.prototype.link

import dev.syncr.core.bluetoothInkLayout

/**
 * A third carrier of live preview frames beside the connection and datagrams. The connection still carries every frame, so a
 * missing carrier costs nothing else. The link thread calls [offer] after the datagram send and never waits.
 */
interface InkCarrier {
    /** The largest payload the carrier takes now; 0 until it is ready (or after it dropped). Read on the link thread each pass. */
    val payload: Int

    /**
     * One frame's payload ([length] bytes of [bytes] from [offset]: the core's compact layout, see [INK_PAYLOAD_HEAD]), copied and
     * queued. The carrier writes from its own thread, packing consecutive waiting frames into one write. False when it was not
     * taken (not ready). Never blocks on the radio.
     */
    fun offer(bytes: ByteArray, offset: Int, length: Int): Boolean

    /** One line for the link status and the log: state, connection interval, counts. */
    val status: String

    fun close()
}

/** Where the Bluetooth carrier stands on this phone, for the status lines. No state at all: the Mac has not offered it. */
enum class BluetoothInk { OFF, UNSUPPORTED, NOT_ALLOWED, RADIO_OFF, SEARCHING, NOT_FOUND, CONNECTED }

/**
 * Opens the carrier for one connection when the Mac offers it (`bluetooth`): null when it is off on this phone or cannot run. Everything it
 * writes goes through [InkSeal.close].
 */
fun interface InkCarrierFactory {
    fun open(service: String, seal: InkSeal, log: (String) -> Unit): InkCarrier?
}

/** The core's Bluetooth layout (`ink/ink_compact.rs`) and characteristic, the same in both apps, read once. */
private val LAYOUT = bluetoothInkLayout()

/** The characteristic the Mac takes payloads on (write without response), inside the per-connection service. */
val BLUETOOTH_INK_CHARACTERISTIC = LAYOUT.characteristic

/**
 * Packs waiting frames into one write and removes them from [queue], sending later frames without their head when the numbers,
 * epoch and IDs allow it and the write fits [limit]. It returns the write and the frame count, or null if nothing is waiting.
 */
fun packInkPayloads(queue: ArrayDeque<ByteArray>, limit: Int): Pair<ByteArray, Int>? {
    val first = queue.removeFirstOrNull() ?: return null
    val out = java.io.ByteArrayOutputStream(maxOf(limit, first.size))
    out.write(first)
    var number = inkPayloadNumber(first)
    var n = 1
    while (true) {
        val p = queue.firstOrNull() ?: break
        if (inkPayloadNumber(p) != number + 1 || !sameInk(first, p) || out.size() + p.size - INK_PAYLOAD_HEAD > limit) break
        out.write(p, INK_PAYLOAD_HEAD, p.size - INK_PAYLOAD_HEAD)
        queue.removeFirst(); number++; n++
    }
    return out.toByteArray() to n
}

/** Key u64 and first frame number u32 (big-endian) in front of a payload. */
private val INK_PAYLOAD_HEADER = LAYOUT.header.toInt()

/** After the header: the epoch and the note, sheet and stroke IDs. Frames go in one write only when these are the same. */
private val INK_PAYLOAD_SAME = LAYOUT.shared.toInt()

/**
 * Everything in front of a payload's own frame: the header, the shared part, and the running values (where the frame before it
 * left off), which a frame packed after that one does not need.
 */
val INK_PAYLOAD_HEAD = LAYOUT.head.toInt()

/** The first frame number of a payload. */
fun inkPayloadNumber(p: ByteArray): Int = java.nio.ByteBuffer.wrap(p).getInt(INK_PAYLOAD_HEADER - 4)

private fun sameInk(a: ByteArray, b: ByteArray): Boolean {
    if (a.size < INK_PAYLOAD_HEAD || b.size < INK_PAYLOAD_HEAD) return false
    for (i in INK_PAYLOAD_HEADER until INK_PAYLOAD_HEADER + INK_PAYLOAD_SAME) if (a[i] != b[i]) return false
    return true
}

/**
 * Queues one-frame payloads for the radio and drops any frame older than [staleNs]. Writes are limited in bytes per second and
 * wait a short gather time so that frames share one 81-byte head. It is not thread-safe, so the carrier must hold its lock.
 */
class InkSendQueue(
    private val capacity: Int = 64,
    private val staleNs: Long = 40_000_000L,
) {
    private val frames = ArrayDeque<ByteArray>()
    private val times = ArrayDeque<Long>()
    private var tokens = 0.0
    private var lastNs = Long.MIN_VALUE
    private var wroteNs = Long.MIN_VALUE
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
    /** The budget is short, or the last write was less than the gather time ago: look again in [ns]. */
    class Wait(val ns: Long) : Next
    data object Empty : Next

    /** At [nowNs], what to write within [limit] bytes at [rate] bytes a second, no sooner than [gatherNs] after the last write. */
    fun next(nowNs: Long, limit: Int, rate: Int, gatherNs: Long = 0): Next {
        while (times.isNotEmpty() && nowNs - times.first() > staleNs) { frames.removeFirst(); times.removeFirst(); stale++ }
        val head = frames.firstOrNull() ?: return Empty
        if (wroteNs != Long.MIN_VALUE && nowNs - wroteNs < gatherNs) return Wait(gatherNs - (nowNs - wroteNs))
        val burst = 2.0 * limit
        tokens = if (lastNs == Long.MIN_VALUE) burst else minOf(burst, tokens + (nowNs - lastNs) * rate / 1e9)
        lastNs = nowNs
        if (tokens < head.size) return Wait(((head.size - tokens) * 1e9 / rate).toLong().coerceAtLeast(500_000L))
        val before = frames.size
        val (bytes, n) = packInkPayloads(frames, minOf(limit, tokens.toInt()))!!
        repeat(before - frames.size) { times.removeFirst() }
        tokens -= bytes.size
        wroteNs = nowNs
        return Write(bytes, n)
    }
}

/**
 * Guards a GATT write against a lost `onCharacteristicWrite`: each accepted write arms a tokened timeout; arrival cancels it,
 * else [onTimeout] fires once so draining resumes. Single-threaded (the carrier's handler thread).
 */
class BleWriteWatchdog(
    private val schedule: (delayMs: Long, action: () -> Unit) -> Unit,
    private val cancel: () -> Unit,
    private val onTimeout: () -> Unit,
) {
    private var token = 0L
    private var armed = false
    @Volatile var timeouts = 0L
        private set

    fun arm(delayMs: Long) {
        val mine = ++token
        armed = true
        cancel()
        schedule(delayMs) {
            if (!armed || token != mine) return@schedule
            armed = false
            timeouts++
            onTimeout()
        }
    }

    /** Called when `onCharacteristicWrite` arrives. Returns true if it matched an armed write. */
    fun completed(): Boolean {
        if (!armed) return false
        armed = false
        token++
        cancel()
        return true
    }

    fun reset() {
        armed = false
        token++
        cancel()
    }
}
