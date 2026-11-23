package dev.syncr.prototype.link

import dev.syncr.core.CoreException
import dev.syncr.core.DecodedMessage
import dev.syncr.core.LinkMessage
import dev.syncr.core.NoteEntry
import dev.syncr.core.WireLimits
import dev.syncr.core.WireRect
import dev.syncr.core.decodeLinkMessage
import dev.syncr.core.encodeLinkMessage
import dev.syncr.core.wireLimits

/** Anything the wire or a message refuses: bad length, unknown kind, malformed JSON or a wrong field type. The connection closes. */
class LinkProtocolException(message: String) : Exception(message)

/** One note in a manifest, as the core's codec defines it: ID, `local_sequence`, title, and (link v1) the operation-set digest and count. */
typealias NoteMeta = NoteEntry

/**
 * Control messages of wifi-link-v0 §3 are the core's [LinkMessage]: one definition, one writer and one reader for both ends
 * (deepen-link C). This is only the phone's door to it. Calls go to the core, so they belong on the link and reader threads,
 * never on the UI thread.
 */
object Messages {
    /** Sent in hello. A Mac that answers `welcome` with version 0 is an older app: the phone then syncs one way only. */
    const val VERSION = 1
    const val OLDEST = 0

    /** Every limit both ends use, read once. */
    val limits: WireLimits = wireLimits()

    /**
     * Reads a whole `0x4A` message. A [DecodedMessage.message] of null is "ignore it" ([DecodedMessage.ignored] names it);
     * [DecodedMessage.skipped] counts list entries dropped as malformed. A refusal is a [LinkProtocolException].
     */
    fun decode(message: ByteArray): DecodedMessage = try {
        decodeLinkMessage(message)
    } catch (e: CoreException.InvalidInput) {
        throw LinkProtocolException(e.detail)
    } catch (e: CoreException) {
        throw LinkProtocolException("unreadable")
    }

    /** [decode], keeping only the message: null when it is to be ignored. */
    fun parse(message: ByteArray): LinkMessage? = decode(message).message
}

/** `0x4A` plus the JSON, unframed (the stream framing is [Wire.frame]). */
fun LinkMessage.encode(): ByteArray = try {
    encodeLinkMessage(this)
} catch (e: CoreException) {
    throw IllegalArgumentException("cannot encode ${this::class.simpleName}: ${(e as? CoreException.InvalidInput)?.detail}")
}

fun WireRect.toCanvas() = CanvasRect(x, y, w, h)

fun CanvasRect.toWire() = WireRect(x, y, w, h)
