package dev.syncr.prototype.link.android

import android.os.ParcelFileDescriptor
import android.system.Os
import android.system.OsConstants
import android.util.Log
import dev.syncr.prototype.link.LinkTuning
import dev.syncr.prototype.link.Transport
import java.net.Socket

/**
 * The TCP transport with a cap on unsent data ([LinkTuning.NOTSENT_LOWAT]), so a note copy cannot queue far ahead of the next
 * pen frame. A refusal to set the cap is only logged once.
 */
internal val TunedTcp = Transport { endpoint, timeoutMs -> Transport.TCP.connect(endpoint, timeoutMs).also(::capUnsent) }

private fun capUnsent(socket: Socket) {
    try {
        ParcelFileDescriptor.fromSocket(socket).use { pfd ->
            Os.setsockoptInt(pfd.fileDescriptor, OsConstants.IPPROTO_TCP, TCP_NOTSENT_LOWAT, LinkTuning.NOTSENT_LOWAT)
            Log.i(LinkController.TAG, "socket notsent-lowat=${LinkTuning.NOTSENT_LOWAT} set")
        }
    } catch (e: Exception) {
        Log.i(LinkController.TAG, "socket notsent-lowat unavailable reason=${e.javaClass.simpleName}")
    }
}

/** Linux's TCP_NOTSENT_LOWAT (include/uapi/linux/tcp.h); android.system.OsConstants does not name it. */
private const val TCP_NOTSENT_LOWAT = 25
