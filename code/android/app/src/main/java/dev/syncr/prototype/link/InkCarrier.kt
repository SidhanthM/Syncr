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
     * The newest payload ([length] bytes of [bytes] from [offset], key first): written at once when the carrier is idle, else kept
     * in place of any older one still waiting (each payload repeats the latest frames, so the newest covers the one it replaces).
     * False when it was not taken (not ready). Never blocks on the radio.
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
