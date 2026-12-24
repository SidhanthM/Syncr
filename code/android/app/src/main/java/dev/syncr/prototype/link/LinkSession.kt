package dev.syncr.prototype.link

import dev.syncr.core.GoneNote
import dev.syncr.core.LinkMessage
import dev.syncr.core.LinkRole
import dev.syncr.core.LinkWatch
import dev.syncr.core.PadPath
import dev.syncr.core.PadToolMessage
import dev.syncr.core.WatchAction
import dev.syncr.core.WatchPass

/**
 * Everything the link tells the app, as one stream (deepen-link-v2 R.4): the session emits the first group, [LinkClient] acts on the
 * second and passes the rest on, and the app's one callback gets what is left. Called on the link thread.
 */
sealed interface LinkEvent {
    // From the session; the client calms [Status] (see its StatusGate) before the app sees it.
    data class Status(val status: SessionStatus) : LinkEvent
    data class Target(val target: StreamTarget) : LinkEvent
    data class Pointer(val status: PointerStatus) : LinkEvent
    /** The Mac changed the tool state (tablet-tools-v1 W.1): adopt it, do not send it back. */
    data class Tool(val tool: PadToolMessage) : LinkEvent
    /** Where the Mac put the text lines and cards of the sheet it shows (native pad v1 N.3). */
    data class Layout(val layout: LinkMessage.Layout) : LinkEvent
    /** What the Mac has selected on [note]; empty: nothing. */
    data class Selection(val note: String, val ids: List<String>) : LinkEvent
    /** The Mac said whether its page is dark, and the store has it (themes-v1). */
    data object Paper : LinkEvent
    /** Bluetooth only: the strokes of the shown note that are not where this phone last saw them, all of them each time. */
    data class Gone(val ids: Set<String>) : LinkEvent

    // For the client alone: it acts on these and does not pass them on.
    /** The session is over on the Mac's say-so or ours. [fatal]: reconnecting cannot help until the user acts. */
    data class Close(val reason: String, val fatal: Boolean) : LinkEvent
    /** The Mac also takes preview frames as datagrams on [port], each starting with [key]. */
    data class Datagrams(val port: Int, val key: Long) : LinkEvent
    /** The Mac also takes preview frames by Bluetooth LE: it advertises [service] for this connection; payloads start with [key]. */
    data class Bluetooth(val service: String, val key: Long) : LinkEvent
    /** One line for the link's log. */
    data class Log(val line: String) : LinkEvent

    // Made by the client for the app.
    /** A session reached `welcome` on [endpoint]. */
    data class Connected(val endpoint: Endpoint) : LinkEvent
    /** The Mac asked for these notes (`want`). */
    data class Wanted(val ids: List<String>) : LinkEvent
    /** The Mac confirmed a note with `have`. */
    data class Delivered(val id: String, val seq: Long) : LinkEvent
}

/**
 * The client side of one connection, as a state machine (wifi-link-v0 §3). Link thread only; it never touches a socket:
 * it queues control messages on the [SendScheduler] and reacts to what [onControl] is given.
 *
 * hello, then either `welcome` (token accepted) or `pair`, a four-digit [submitCode], `paired` and `welcome`. After
 * welcome: the manifest, ping every 2 s, and what the app wants ([wishes]: `viewing`, `pad`, `padmode`, `tool`, `frame`,
 * `pointermode`), all of it at welcome and what changed after ([wishesChanged]). Over Bluetooth only there is no note sync: strokes go to
 * the Mac, and this phone's copy of a note waits for Wi-Fi.
 */
class LinkSession internal constructor(
    private val device: String,
    private val store: PairingStore,
    private val target: Endpoint,
    private val scheduler: SendScheduler,
    private val sync: SyncEngine,
    private val pump: FeedPump,
    private val feed: PenFeed,
    private val clock: Clock,
    private val latency: LatencyLog,
    private val source: NoteSource,
    private val events: (LinkEvent) -> Unit,
    /** The core's dead-link watch for this connection (deepen-link P.2): when to ping and when to give up. The client's watchdog drives it. */
    val watch: LinkWatch = LinkWatch(LinkRole.PHONE, clock.nowMs().toULong()),
    /** What the app wants from the link (improve-v1 A1): the app's one store, read here, never copied. */
    private val wishes: LinkWishes = LinkWishes(),
) : PointerGate {
    init { scheduler.pointerGate = this }

    @Volatile var phase = Phase.CONNECTING
        private set
    private val syncs get() = phase == Phase.CONNECTED && !target.bluetooth

    /** What this connection's Mac was told of [wishes] (pointer mode aside); null until welcome. */
    private var told: Wishes? = null
    /** This connection's Mac was told `pointermode` on, and not off since. */
    private var pointerTold = false
    private var pointerStatus = PointerStatus()
    private var pointerSeq = 0L
    /** The tool state the Mac last held (sent by us or received), so a state is never sent back. */
    private var toolPeer: PadToolMessage? = null
    private var toolSent = 0L
    private var toolTaken = -1L
    private var sentToken: String? = null
    private var pendingToken: String? = null
    /** The owner typed a code this connection has not refused: only then is a `paired` believed, and the `welcome` after it. */
    private var codeSubmitted = false
    private var macName: String? = null
    /** Bluetooth only: the note the Mac shows, which it was told how far this phone's copy of goes. */
    private var shown: String? = null

    fun start() {
        // A stored token goes only to the Mac it was issued by; a Mac that is not known yet gets a chance to say so.
        val stored = store.pairing()?.takeIf { target.macId == null || it.macId == target.macId }
        sentToken = stored?.token
        codeSubmitted = false
        watch.helloSent(clock.nowMs().toULong())
        scheduler.sendControl(LinkMessage.Hello(device.take(Messages.limits.maxDevice.toInt()), store.phoneId(), stored?.token, Messages.limits.version))
        events(LinkEvent.Status(SessionStatus(Phase.CONNECTING, stored?.macName ?: target.name)))
    }

    /**
     * The one place every message the Mac can send is sorted (deepen-link-v2 R.3), with no `else`: a new `LinkMessage` variant does
     * not build until it is put under one of the three headings. (1) Acted on here, or by what the session owns (sync, the feed pump,
     * the watch); (2) handed to the app as a [LinkEvent], after the checks that belong to the session; (3) not something a Mac sends:
     * logged once per kind and ignored.
     */
    fun onControl(c: LinkMessage, readNs: Long = 0L) {
        when (c) {
            // 1. Handled by the session.
            is LinkMessage.Welcome -> onWelcome(c)
            LinkMessage.PairRequest -> {
                if (phase == Phase.CONNECTED) return
                watch.helloDone()
                // A token we sent was unknown: the Mac forgot this phone. Ours is useless now.
                if (sentToken != null) { store.forget(); sentToken = null }
                phase = Phase.NEEDS_CODE
                codeSubmitted = false
                events(LinkEvent.Status(SessionStatus(Phase.NEEDS_CODE, target.name)))
            }
            is LinkMessage.Paired -> if (phase == Phase.NEEDS_CODE && codeSubmitted && c.token.isNotEmpty()) pendingToken = c.token
            is LinkMessage.Denied -> {
                if (phase != Phase.NEEDS_CODE) return
                codeSubmitted = false
                if (c.left <= 0) {
                    events(LinkEvent.Close("Too many wrong codes. Start again for a new code.", fatal = true))
                } else {
                    events(LinkEvent.Status(SessionStatus(Phase.NEEDS_CODE, target.name, c.left, "That code was wrong.")))
                }
            }
            is LinkMessage.Bye -> onBye(c)
            // The reader's read time when it handed the ping over; the send time is filled in when the pong is written (SendScheduler).
            is LinkMessage.Ping -> scheduler.sendControl(pong(c, if (readNs != 0L) readNs else clock.nowNs(), clock.nowNs()))
            is LinkMessage.Pong -> watch.pong(c.id.toULong(), c.now.toULong(), clock.nowMs().toDouble())?.let { latency.roundTrip.add((it * 1000).toLong()) }
            is LinkMessage.Want -> if (syncs) sync.onWant(c.ids, c.base)
            is LinkMessage.Gone -> if (syncs) sync.onGone(c.notes)
            is LinkMessage.Kept -> if (syncs) sync.onKept(c.ids)
            is LinkMessage.Have -> if (syncs) sync.onHave(c.id, c.seq, c.digest)
            is LinkMessage.Notes -> if (syncs) sync.receiver.onNotes(c.notes)
            is LinkMessage.File -> if (syncs) sync.receiver.onFile(c.offer)
            is LinkMessage.FileEnd -> if (syncs) sync.receiver.onFileEnd(c.xfer)
            is LinkMessage.FileError -> if (syncs) sync.onFileError(c.xfer, c.id, c.reason)
            is LinkMessage.StrokeAck -> if (phase == Phase.CONNECTED) pump.onAck(c.id, c.ok, c.why)
            // 2. Handed to the app.
            is LinkMessage.Target -> if (phase == Phase.CONNECTED) {
                val t = c.info
                if (target.bluetooth && t?.note != shown) { shown = t?.note; shown?.let(sync::tellHeads) }
                if (t == null) events(LinkEvent.Target(StreamTarget()))
                else {
                    val frame = t.frame?.toCanvas()
                    // Asked for again after a reconnect, so the pad resumes where it was.
                    frame?.let { wishes.macFrame(it) }
                    events(LinkEvent.Target(StreamTarget(t.note, t.sheet, t.writable, frame, t.view?.toCanvas(), t.pageHeight, t.paper?.toCanvas())))
                }
            }
            is LinkMessage.Layout -> if (phase == Phase.CONNECTED) events(LinkEvent.Layout(c))
            is LinkMessage.Selection -> if (phase == Phase.CONNECTED) events(LinkEvent.Selection(c.note, c.ids))
            // Only a link with no note sync has to say it.
            is LinkMessage.StrokesGone -> if (!target.bluetooth) notExpected(c) else if (phase == Phase.CONNECTED) events(LinkEvent.Gone(c.ids.toHashSet()))
            is LinkMessage.Paper -> if (phase == Phase.CONNECTED) { store.savePaper(c.dark); events(LinkEvent.Paper) }
            is LinkMessage.Udp -> if (phase == Phase.CONNECTED) {
                events(LinkEvent.Datagrams(c.port, java.lang.Long.parseUnsignedLong(c.key, 16)))
            }
            is LinkMessage.Bluetooth -> if (phase == Phase.CONNECTED) {
                events(LinkEvent.Bluetooth(c.service, java.lang.Long.parseUnsignedLong(c.key, 16)))
            }
            is LinkMessage.PointerState -> if (phase == Phase.CONNECTED) {
                val discovered = pointerStatus.version == 0
                pointerStatus = PointerStatus(c.v, c.ready && c.v == 1, c.message, c.aspect)
                events(LinkEvent.Log("trackpad ready=${c.ready} wanted=${wishes.now.pointer} asked=$pointerTold: ${c.message}"))
                events(LinkEvent.Pointer(pointerStatus))
                if (discovered && wishes.now.pointer && c.v == 1) { scheduler.sendControl(LinkMessage.PointerMode(1, true)); pointerTold = true }
            }
            is LinkMessage.Tool -> if (phase == Phase.CONNECTED && c.tool.n > toolTaken) {
                toolTaken = c.tool.n
                toolPeer = c.tool.copy(n = 0, ack = null)
                events(LinkEvent.Tool(c.tool))
            }
            // 3. Not expected from a Mac (a phone's own messages, or sent in the wrong direction): a confused or hostile one is not trusted.
            is LinkMessage.Hello, is LinkMessage.Code, is LinkMessage.Viewing, is LinkMessage.Pad, is LinkMessage.PadMode, is LinkMessage.Frame,
            is LinkMessage.Path, is LinkMessage.History, is LinkMessage.PointerMode, is LinkMessage.Pointer -> notExpected(c)
        }
    }

    /** One line per kind of message and session, with the kind's name and nothing of what it carried. */
    private val notExpectedSeen = HashSet<String>()
    private fun notExpected(c: LinkMessage) {
        val kind = c::class.simpleName ?: "unknown"
        if (notExpectedSeen.add(kind)) events(LinkEvent.Log("not-expected-from-mac kind=$kind"))
    }

    private fun onWelcome(c: LinkMessage.Welcome) {
        if (phase == Phase.CONNECTED) return
        if (c.v != Messages.limits.version) {
            events(LinkEvent.Close("Update Syncr on your Mac and on this phone, then connect again.", fatal = true))
            return
        }
        // Welcome is what hands over the notes: it counts only from a Mac this phone gave its stored token, or one just paired by a code
        // the owner typed. Anything else on the network (or an app behind a `syncr://pair` link) may send it.
        val known = when (phase) {
            Phase.CONNECTING -> sentToken != null
            Phase.NEEDS_CODE -> pendingToken != null
            else -> false
        }
        if (!known) {
            events(LinkEvent.Close("The Mac skipped pairing, so nothing was shared.", fatal = true))
            return
        }
        watch.helloDone()
        toolTaken = -1; toolSent = 0; toolPeer = null
        val token = pendingToken
        val existing = store.pairing()
        if (token != null) store.save(Pairing(c.macId, c.mac, token))
        else if (existing != null && sentToken != null) store.save(existing.copy(macId = c.macId, macName = c.mac))
        pendingToken = null
        codeSubmitted = false
        macName = c.mac
        phase = Phase.CONNECTED
        pump.epoch = c.epoch
        // Strokes the Mac has not confirmed go again; the pen is let in only after that, so a new stroke queues behind them.
        pump.goOnline()
        feed.enabled = true
        watch.welcome(clock.nowMs().toULong())
        events(LinkEvent.Status(SessionStatus(Phase.CONNECTED, c.mac)))
        if (!target.bluetooth) { sync.welcome(source.list()); sync.sendDeletes() }
        // Everything the app wants, in the order the Mac reads it; pointer mode waits for the Mac's `pointerstate`.
        val w = wishes.now
        pointerTold = false
        w.viewing?.let { scheduler.sendControl(LinkMessage.Viewing(it)) }
        if (w.pad) {
            scheduler.sendControl(LinkMessage.Pad(true)); sendPadWish(w); sendTool(w, force = true)
            // The same pen frame as before the drop (the Mac's own default would put it back at the start).
            val frame = w.frame
            if (frame != null && w.padWish?.local == true) scheduler.sendControl(LinkMessage.Frame(frame.toWire()))
        }
        told = w
    }

    /**
     * Link thread: the app's wishes changed. The Mac is told what differs from what it was told, in the order welcome tells it all:
     * `viewing`, `pad` (opening also sends `padmode` and `tool`), `padmode`, `tool`, `pointermode`. The pen frame is only ever asked
     * for again at welcome: it is the Mac's own report, never echoed.
     */
    fun wishesChanged() {
        val t = told ?: return
        if (phase != Phase.CONNECTED) return
        val w = wishes.now
        if (t.viewing != w.viewing) scheduler.sendControl(LinkMessage.Viewing(w.viewing))
        if (t.pad != w.pad) {
            scheduler.sendControl(LinkMessage.Pad(w.pad))
            if (w.pad) { sendPadWish(w); sendTool(w, force = true) }
        } else if (w.pad && t.padWish != w.padWish) sendPadWish(w)
        if (t.tool != w.tool) sendTool(w, force = false)
        if (pointerStatus.version == 1) {
            val again = w.pointer && t.pointerAsks != w.pointerAsks
            if (again) scheduler.sendControl(LinkMessage.PointerMode(1, false))
            if (again || w.pointer != pointerTold) { scheduler.sendControl(LinkMessage.PointerMode(1, w.pointer)); pointerTold = w.pointer }
        }
        told = w
    }

    private fun sendPadWish(w: Wishes) {
        val wish = w.padWish ?: return
        scheduler.sendControl(LinkMessage.PadMode(wish.local, wish.aspect))
    }

    private fun onBye(c: LinkMessage.Bye) {
        when (c.reason) {
            "unpaired" -> {
                store.forget()
                events(LinkEvent.Close("The Mac forgot this phone. Connect again to pair.", fatal = true))
            }
            "version" -> events(LinkEvent.Close("Update Syncr on your Mac and on this phone, then connect again.", fatal = true))
            else -> {
                events(LinkEvent.Log("bye reason=${c.reason}"))
                events(LinkEvent.Close("The Mac closed the link.", fatal = false))
            }
        }
    }

    /** The user typed the four digits the Mac shows. False if the session is not asking, or the code is not four digits. */
    fun submitCode(code: String): Boolean {
        if (phase != Phase.NEEDS_CODE || code.length != 4 || !code.all { it in '0'..'9' }) return false
        codeSubmitted = true
        scheduler.sendControl(LinkMessage.Code(code))
        return true
    }

    /**
     * One watchdog pass (any thread: the client's watchdog). The core's watch decides whether to ping or close; a ping is queued
     * here, a close is for the caller to carry out.
     */
    fun watchPass(input: WatchPass): WatchAction {
        val action = watch.pass(input)
        if (action is WatchAction.SendPing) scheduler.sendControl(LinkMessage.Ping(action.id.toLong(), input.nowMs.toLong()))
        return action
    }

    /** A file chunk from the Mac (a note it sends the phone). */
    fun onFileChunk(message: ByteArray) {
        if (syncs) sync.receiver.onChunk(message)
    }

    /** A note was deleted here; over Bluetooth only, it goes at the next Wi-Fi connection. */
    fun deleted(note: GoneNote) { if (syncs) sync.deleted(note) }

    /** The app's notes changed. */
    fun notesChanged(notes: List<NoteMeta>) { if (!target.bluetooth) sync.update(notes) }

    /** The tool state the app holds: sent when it differs from what the Mac holds, and first when the pad opens. */
    private fun sendTool(w: Wishes, force: Boolean) {
        val wish = w.tool ?: return
        if (phase != Phase.CONNECTED || !w.pad) return
        if (!force && wish == toolPeer) return
        toolPeer = wish
        // `ack` lets the Mac see a change that crossed one of its own; the Mac's then stands, and this side takes it when it arrives.
        scheduler.sendControl(LinkMessage.Tool(wish.copy(n = ++toolSent, ack = toolTaken.coerceAtLeast(0))))
    }

    /** A path of the pad's pen under Eraser, Lasso or Typing (W.2). Dropped unless the link is up and the pad open. */
    fun sendPath(path: PadPath) {
        if (phase == Phase.CONNECTED && told?.pad == true) scheduler.sendControl(LinkMessage.Path(path))
    }

    /** The pad's Undo or Redo (W.3). */
    fun sendHistory(redo: Boolean) {
        if (phase == Phase.CONNECTED && told?.pad == true) scheduler.sendControl(LinkMessage.History(redo))
    }

    override fun nextPointerSeq(): Long = if (phase == Phase.CONNECTED && pointerTold && pointerStatus.ready) ++pointerSeq else 0

    /** The trackpad queue fell behind: pointer mode ends as if the app had left it (a Retry asks again; nothing old is replayed). */
    override fun pointerExpired(): Boolean {
        val was = pointerTold && phase == Phase.CONNECTED && pointerStatus.version == 1
        pointerTold = false
        // The app's wish goes too, so no later connection turns it back on (POINTER.md): only the app's own ask does.
        wishes.pointerExpired()
        return was
    }

    /** Asks the Mac for this pen frame (a finger gesture on the pad). */
    fun requestFrame(rect: CanvasRect) {
        if (phase == Phase.CONNECTED && told?.pad == true) scheduler.sendControl(LinkMessage.Frame(rect.toWire()))
    }
}

/**
 * The answer to [ping], read at [gotNs] and written at [sentNs] (this phone's clock): `now` in whole ms, and both times in µs, so
 * the Mac can leave the time the ping waited here out of its round trip and clock offset (deepen-link-v2 L.0).
 */
internal fun pong(ping: LinkMessage.Ping, gotNs: Long, sentNs: Long) =
    LinkMessage.Pong(ping.id, ping.at, sentNs / 1_000_000, gotUs = gotNs / 1_000, nowUs = sentNs / 1_000)
