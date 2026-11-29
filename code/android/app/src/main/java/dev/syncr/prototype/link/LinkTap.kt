package dev.syncr.prototype.link

/**
 * A listener on the live ink writes, for development builds' instruments. Nothing in this source set installs
 * one: [LinkTaps.tap] stays null in a release build and every call site is one null check. [pass] is called on the link thread;
 * the rest on the stream's writer thread ([StreamWriter]), around the socket write, in frame order.
 */
interface LinkTap {
    /** The top of each pass of the link thread's loop ([nowNs]); [parked]: the pass began by returning from a park. */
    fun pass(nowNs: Long, parked: Boolean)

    /** A live ink frame ([body] 1 Begin, 2 Samples, 3 End, 4 Cancel, 5 Hover; [number] from welcome, -1 for none) is about to be written. */
    fun writing(body: Int, number: Int, startNs: Long)

    /** It was written ([datagram]: a datagram went first). Returns messages to write now (after a stroke's End), or null. */
    fun written(body: Int, number: Int, startNs: Long, endNs: Long, datagram: Boolean): List<ByteArray>?

    /** Bluetooth ink v1: this frame's Bluetooth payload was offered on the link thread ([sent]: the carrier took it), from [startNs] to [endNs]; told just before [written]. */
    fun bluetooth(number: Int, sent: Boolean, startNs: Long, endNs: Long) {}
}

object LinkTaps {
    @JvmField @Volatile var tap: LinkTap? = null
}
