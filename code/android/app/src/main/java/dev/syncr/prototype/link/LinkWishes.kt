package dev.syncr.prototype.link

import dev.syncr.core.PadToolMessage
import java.util.concurrent.atomic.AtomicReference

/** What the pad asks of the Mac with `padmode`. */
data class PadWish(val local: Boolean, val aspect: Double)

/** What the app wants from the link, whichever connection is up (improve-v1 A1). One immutable value; [LinkWishes] holds the newest. */
data class Wishes(
    /** The note open on the phone (`viewing`). */
    val viewing: String? = null,
    /** The Tablet pad is open in Pen (`pad`). */
    val pad: Boolean = false,
    /** How the pad maps (`padmode`), while it asks. */
    val padWish: PadWish? = null,
    /** The pen frame the Mac last reported while the pad was open: asked for again after a reconnect (`frame`), never echoed live. */
    val frame: CanvasRect? = null,
    /** The tool state the phone holds (`tool`), with `n` 0 and no `ack`. */
    val tool: PadToolMessage? = null,
    /** The trackpad wants pointer mode (`pointermode`). */
    val pointer: Boolean = false,
    /** How often the app has asked for it again ("Ask again"): each ask is told, though [pointer] stays as it was. */
    val pointerAsks: Int = 0,
)

/**
 * The one store of what the app wants from the link (improve-v1 A1). The app keeps one for its life and hands it to every client,
 * as it does the stroke outbox, so nothing is copied from one connection to the next: each session tells its Mac the whole of it at
 * welcome and the difference after ([LinkSession.wishesChanged]). Any thread writes; the link thread reads.
 */
class LinkWishes {
    private val state = AtomicReference(Wishes())

    /** The newest wishes. */
    val now: Wishes get() = state.get()

    /** Set by the running client: run after every change the Mac should hear about (it wakes the link thread). */
    @Volatile var changed: Runnable? = null

    fun viewing(id: String?) = update { it.copy(viewing = id) }

    /** The pad opened or closed; closing forgets its pen frame. */
    fun pad(on: Boolean) = update { it.copy(pad = on, frame = if (on) it.frame else null) }

    fun padWish(wish: PadWish?) = update { it.copy(padWish = wish) }

    fun tool(tool: PadToolMessage) = update { it.copy(tool = tool.copy(n = 0, ack = null)) }

    fun pointer(on: Boolean) = update { it.copy(pointer = on) }

    /** "Ask again": the Mac is told off, then on, though the wish is the same. */
    fun pointerAgain() = update { it.copy(pointer = true, pointerAsks = it.pointerAsks + 1) }

    /** The Mac reported the pen frame (link thread). Kept while the pad is open; nothing goes back to the Mac for it. */
    internal fun macFrame(frame: CanvasRect) = update(tell = false) { if (it.pad) it.copy(frame = frame) else it }

    /** The trackpad queue fell behind (link thread): pointer mode stays off until the app asks for it again. */
    internal fun pointerExpired() = update { it.copy(pointer = false) }

    private inline fun update(tell: Boolean = true, change: (Wishes) -> Wishes) {
        while (true) {
            val old = state.get()
            val new = change(old)
            if (new == old) return
            if (state.compareAndSet(old, new)) break
        }
        if (tell) changed?.run()
    }
}
