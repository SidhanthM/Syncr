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
