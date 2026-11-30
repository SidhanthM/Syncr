package dev.syncr.prototype.link

import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.locks.LockSupport

/** A loopback socket whose writes wait while [heldUntil] (`System.nanoTime`) is ahead: a Wi-Fi that holds the phone's stream. */
class HeldSocket : Socket() {
    @Volatile var heldUntil = 0L

    fun hold(ms: Long) { heldUntil = System.nanoTime() + ms * 1_000_000L }

    override fun getOutputStream(): OutputStream {
        val inner = super.getOutputStream()
        return object : OutputStream() {
            override fun write(b: Int) = write(byteArrayOf(b.toByte()), 0, 1)
            override fun write(b: ByteArray, off: Int, len: Int) {
                while (System.nanoTime() < heldUntil) LockSupport.parkNanos(1_000_000)
                inner.write(b, off, len)
            }
            override fun flush() = inner.flush()
        }
    }

    companion object {
        /** A transport that makes held sockets and keeps each one in [made]. */
        fun transport(made: MutableList<HeldSocket>) = Transport { e, timeout ->
            HeldSocket().also { made += it; it.tcpNoDelay = true; it.connect(InetSocketAddress(e.host, e.port), timeout) }
        }
    }
}
