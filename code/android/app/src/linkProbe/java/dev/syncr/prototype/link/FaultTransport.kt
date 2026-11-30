package dev.syncr.prototype.link

import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.locks.LockSupport

/**
 * The phone's end of a bad path: a [Transport] of real sockets that a test or a runner can switch off ([down]), and cut or hold
 * one at a time ([FaultSocket]). With a [Throttle] every socket is also a slow link with a bounded send queue.
 */
class FaultTransport(private val throttle: Throttle? = null) : Transport {
    /**
     * A link of [rate] bytes a second that holds at most [limit] bytes the other end has not read: a full queue blocks the writer,
     * as a full kernel send queue does. Nothing moves while [stalledUntil] (`System.nanoTime`) is ahead.
     */
    class Throttle(val rate: Long, val limit: Int) { val stalledUntil = AtomicLong() }

    /** Every connect fails at once, as with the Wi-Fi off. */
    @Volatile var down = false
    /** When each connect was asked for, failed ones too (`System.nanoTime` in ms). */
    val attempts = CopyOnWriteArrayList<Long>()
    private val made = CopyOnWriteArrayList<FaultSocket>()
    /** The socket of the newest connection. */
    val current: FaultSocket? get() = made.lastOrNull()

    override fun connect(endpoint: Endpoint, timeoutMs: Int): Socket {
        attempts += System.nanoTime() / 1_000_000
        if (down) throw IOException("network is unreachable")
        return FaultSocket(throttle).also {
            it.tcpNoDelay = true
            it.connect(InetSocketAddress(endpoint.host, endpoint.port), timeoutMs)
            made += it
        }
    }
}

/** A socket that can be held, or cut on cue: now, or after so many more bytes (to land in the middle of a file transfer). */
class FaultSocket internal constructor(private val throttle: FaultTransport.Throttle?) : Socket() {
    private val written = AtomicLong()
    private val read = AtomicLong()
    @Volatile private var cutAt = Long.MAX_VALUE
    @Volatile private var readCutAt = Long.MAX_VALUE
    @Volatile private var heldUntil = 0L

    /** Writes wait for [ms] from now: a Wi-Fi that holds the phone's stream. */
    fun hold(ms: Long) { heldUntil = System.nanoTime() + ms * 1_000_000L }
    /** Cuts after this many more bytes have been written. */
    fun armIn(bytes: Long) { cutAt = written.get() + bytes }
    /** Cuts after this many more bytes have been read (to land in the middle of a file the Mac sends). */
    fun armReadIn(bytes: Long) { readCutAt = read.get() + bytes }
    fun cutNow() { try { close() } catch (_: IOException) { } }

    override fun getInputStream(): InputStream {
        val inner = super.getInputStream()
        return object : InputStream() {
            override fun read(): Int = inner.read().also { if (it >= 0) count(1) }
            override fun read(b: ByteArray, off: Int, len: Int): Int = inner.read(b, off, len).also { if (it > 0) count(it) }
            override fun available(): Int = inner.available()
            private fun count(n: Int) { if (read.addAndGet(n.toLong()) >= readCutAt) { cutNow(); throw IOException("cut on cue") } }
        }
    }

    override fun getOutputStream(): OutputStream {
        val socket = super.getOutputStream()
        val inner = if (throttle == null) socket else Queue(throttle, socket).also { queue = it }
        return object : OutputStream() {
            override fun write(b: Int) = write(byteArrayOf(b.toByte()), 0, 1)
            override fun write(b: ByteArray, off: Int, len: Int) {
                if (written.get() >= cutAt) { cutNow(); throw IOException("cut on cue") }
                while (System.nanoTime() < heldUntil) LockSupport.parkNanos(1_000_000)
                inner.write(b, off, len)
                written.addAndGet(len.toLong())
            }
            override fun flush() = inner.flush()
        }
    }

    @Volatile private var queue: Queue? = null

    override fun close() { queue?.end(); super.close() }

    /** The throttled link's send queue; a pump moves it to the real socket at the link's rate. */
    private class Queue(private val link: FaultTransport.Throttle, private val out: OutputStream) : OutputStream() {
        private val lock = Object()
        private val pending = java.util.ArrayDeque<ByteArray>()
        private var queued = 0
        @Volatile private var dead = false

        init { Thread(::pump, "throttle-pump").apply { isDaemon = true; start() } }

        override fun write(b: Int) = write(byteArrayOf(b.toByte()), 0, 1)
        override fun write(b: ByteArray, off: Int, len: Int) {
            var at = off; var left = len
            while (left > 0) synchronized(lock) {
                while (queued >= link.limit && !dead) lock.wait()
                if (dead) throw IOException("closed")
                val n = minOf(left, link.limit - queued)
                pending.addLast(b.copyOfRange(at, at + n)); queued += n
                at += n; left -= n
                lock.notifyAll()
            }
        }

        fun end() = synchronized(lock) { dead = true; lock.notifyAll() }

        private fun pump() {
            var free = System.nanoTime()
            try {
                while (!dead) {
                    val piece = synchronized(lock) {
                        while (pending.isEmpty() && !dead) lock.wait()
                        if (dead) return
                        val head = pending.removeFirst()
                        if (head.size > SLICE) { pending.addFirst(head.copyOfRange(SLICE, head.size)); head.copyOf(SLICE) } else head
                    }
                    while (link.stalledUntil.get() > System.nanoTime()) LockSupport.parkNanos(1_000_000)
                    free = maxOf(free, System.nanoTime()) + piece.size * 1_000_000_000L / link.rate
                    while (System.nanoTime() < free) LockSupport.parkNanos(free - System.nanoTime())
                    out.write(piece); out.flush()
                    synchronized(lock) { queued -= piece.size; lock.notifyAll() }
                }
            } catch (_: Exception) { }
            finally { end() }
        }

        private companion object { const val SLICE = 1024 }
    }
}
