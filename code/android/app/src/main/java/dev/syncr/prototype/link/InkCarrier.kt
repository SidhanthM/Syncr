package dev.syncr.prototype.link

import dev.syncr.core.bluetoothInkLayout

/**
 * Bluetooth ink v1 B.2: a third carrier of live preview frames beside the connection and the datagrams. The connection still
 * carries every frame; this only races it, so a carrier that is off, out of range or refused only means one carrier fewer.
 * The link thread calls [offer] right after the datagram send and never waits on it.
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
 * Packs the frames waiting for the radio into one write: the first payload whole, then each payload after it without its head
 * (the part past [INK_PAYLOAD_HEAD]: that frame's own bytes), while the numbers run on, the frames share their epoch and IDs, and
 * the write stays within [limit]. Takes what it packs off [queue]; returns the write and how many frames it holds, or null when
 * nothing waits. Each payload is one frame (the core's `InkOut.pop`); the Mac's core rebuilds every frame from the write.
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
 * The Bluetooth carrier's queue (Bluetooth ink v1): one-frame payloads waiting for the radio, with the limits that keep them
 * fresh. A frame that waited longer than [staleNs] is dropped (a late Bluetooth copy is no use: the other paths have it by then).
 * Writes are paced to a rate in bytes a second, because the phone's stack takes writes faster than the air carries them and holds
 * the excess in a queue of its own, where frames would grow late unseen. And a write starts no sooner than a gather time after the
 * one before it, so the frames of that time share one write and its 81-byte head: the radio sends once a connection interval
 * anyway, and a write for each frame would spend three quarters of the air on heads. The carrier gathers for half an interval, so
 * every radio slot has a write waiting. Not thread-safe: the carrier holds its lock around it.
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
 * Guards a Bluetooth GATT write against a lost `onCharacteristicWrite` callback (ble-ink-v1): each accepted write arms a
 * tokened timeout for a few connection intervals; a normal arrival cancels it, while a lost callback fires [onTimeout] once
 * so the carrier resumes draining instead of stalling until disconnect. Single-threaded (the carrier's handler thread).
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
