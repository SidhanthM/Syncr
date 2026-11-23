package dev.syncr.prototype.link

import dev.syncr.core.FileOffer
import dev.syncr.core.LinkMessage
import dev.syncr.core.TargetInfo

// Short forms of the generated LinkMessage for the tests, in the argument order the tests were written in before the core's codec.

internal fun testOffer(xfer: Long, id: String, seq: Long, size: Long, sha256: String, chunks: Long, delta: Boolean = false, heads: Map<String, String>? = null) =
    FileOffer(xfer, id, seq, size, sha256, chunks, delta, heads)

internal fun testHello(
    device: String, phoneId: String, token: String?, v: Int = Messages.VERSION, delta: Boolean = false, push: Boolean = false, keep: Boolean = false,
    ptime: Boolean = false, tools: Boolean = false,
) = LinkMessage.Hello(device, phoneId, token, v, delta, push, keep, ptime, tools)

internal fun testFile(xfer: Long, id: String, seq: Long, size: Long, sha256: String, chunks: Long, delta: Boolean = false, heads: Map<String, String>? = null) =
    LinkMessage.File(FileOffer(xfer, id, seq, size, sha256, chunks, delta, heads))

internal fun testTarget(
    note: String?, sheet: String?, writable: Boolean, rev: Long, frame: CanvasRect? = null, view: CanvasRect? = null, pageHeight: Double? = null,
    vp: List<Double>? = null,
) = LinkMessage.Target(if (note == null) null else TargetInfo(note, sheet ?: "S", writable, rev, frame?.toWire(), view?.toWire(), pageHeight, vp))

internal fun testPointer(seq: Long, input: PointerInput, ts: Long? = null) =
    LinkMessage.Pointer(seq, input.dx, input.dy, input.sx, input.sy, input.buttons, input.click, input.scrollEnd, ts)

internal fun testPointerMode(on: Boolean, v: Int = 1) = LinkMessage.PointerMode(v, on)

/** What the codec wrote, as the plain JSON values the tests' own reader gives. */
@Suppress("UNCHECKED_CAST")
internal fun LinkMessage.json(): Map<String, Any?> = Json.parse(encode(), 1) as Map<String, Any?>
